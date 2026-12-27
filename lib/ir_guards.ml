(* GitHub issue #2136: what may run while a guard is held, computed on the
   common IR. Each finding is an error of the compiler (lib/ir_check.ml); the
   list of them can be written to a file. docs/GUARD_LIST.md has the forms and
   the rules.

   Four kinds of value are followed: the guard of a lock class, a guard that
   restores the interrupt mask, a PreemptOff token, and a witness that a call
   may change. Which types they are comes from the checker (Expr_types). A
   value of one of these types is in a part of a local or is the result of an
   instruction, and [held] says where one may be. So an operand that waits for
   its operation needs no list of its own, and a loop needs no rule: states are
   joined where paths meet and computed until they are stable.

   What a call may reach is a closure over the calls of the program. *)

open Ir
module Parts = Ir_ownership.Parts

(* ---- What a type holds -------------------------------------------------- *)

(* [direct]: a value of the type surely has it. Otherwise a variant may. *)
type kinds = {
  locks : (string * Effect_rules.lock_annotation * bool) list;
  masks : (string * bool) list;
  span : bool;
  witnesses : string list;
}

let nothing = { locks = []; masks = []; span = false; witnesses = [] }

let both a b =
  if a == nothing then b else if b == nothing then a
  else { locks = a.locks @ b.locks; masks = a.masks @ b.masks;
         span = a.span || b.span; witnesses = List.sort_uniq compare (a.witnesses @ b.witnesses) }

type program = {
  owners : Ir_ownership.program;
  witness_kinds : string list;
  known : (Ast.type_expr, kinds) Hashtbl.t;
  loose : (string, Ir_saved_mask.loose) Hashtbl.t Lazy.t;
}

(* What a struct or view of this name is by itself. A struct that only stores a
   guard is none. *)
let itself p ~direct name =
  let locks = match Hashtbl.find_opt Expr_types.lock_guards name with
    | Some lock when not (Hashtbl.mem Expr_types.guard_holders name) -> [(name, lock, direct)]
    | _ -> [] in
  let masks = if Hashtbl.mem Expr_types.irq_guards name
                 && not (Hashtbl.mem Expr_types.guard_holders name)
    then [(name, direct)] else [] in
  let span = name = Per_cpu_registry.preempt_token_name in
  let witnesses = if List.mem name p.witness_kinds then [name] else [] in
  if locks = [] && masks = [] && not span && witnesses = [] then nothing
  else { locks; masks; span; witnesses }

let payloads (p : program) name args =
  match Hashtbl.find_opt p.owners.variants name with
  | None -> []
  | Some (types, cases) ->
      let concrete payload = if List.compare_lengths types args = 0
        then Generic_variant.substitute (List.combine types args) payload else payload in
      List.filter_map (fun (_, payload) -> Option.map concrete payload) cases

let fields (p : program) name =
  Option.value (Hashtbl.find_opt p.owners.structs name) ~default:[]

(* Everything inside of a value of the type. *)
let content p t =
  let rec visit direct seen t =
    if Ir_ownership.is_borrow t then nothing else
    match Ir_lower.shape t with
    | TypeTuple ts -> all direct seen ts
    | TypeArray (t, _) -> visit direct seen t
    | TypeVariant (name, _, args) as t when not (List.mem t seen) ->
        all false (t :: seen) (payloads p name args)
    | (TypeNamed name | TypeIndexed (name, _) | TypeView (name, _)) as t
      when not (List.mem t seen) ->
        both (itself p ~direct name)
          (all direct (t :: seen) (List.map snd (fields p name)))
    | _ -> nothing
  and all direct seen = List.fold_left (fun found t -> both found (visit direct seen t)) nothing in
  match t with
  | Ast.TypeBool | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8 | TypeU16 | TypeU32
  | TypeU64 | TypeUsize | TypeIsize | TypeVoid | TypePtr _ | TypeSlice _ | TypeRefined _
  | TypeRef _ | TypeRefMut _ | TypeBorrow _ | TypeBorrowMut _ -> nothing
  | _ ->
      match Hashtbl.find_opt p.known t with
      | Some found -> found
      | None ->
          let found = visit true [] t in
          Hashtbl.replace p.known t found; found

(* A part of a local: what is in it, and the guards around it, which last as
   long as any of their parts is there. *)
let rec part_content p t = function
  | [] -> content p t
  | field :: rest ->
      match Ir_lower.struct_name t with
      | None -> nothing
      | Some name -> both (itself p ~direct:true name)
          (match List.assoc_opt field (fields p name) with
           | Some t -> part_content p t rest | None -> nothing)

(* The most guards of the interrupt mask that one value can hold. *)
let mask_count p t =
  let rec count seen t =
    if Ir_ownership.is_borrow t then 0 else
    match Ir_lower.shape t with
    | TypeTuple ts -> sum seen ts
    | TypeVariant (name, _, args) as t when not (List.mem t seen) ->
        List.fold_left (fun n part -> max n (count (t :: seen) part)) 0 (payloads p name args)
    | (TypeNamed name | TypeIndexed (name, _) | TypeView (name, _)) as t
      when not (List.mem t seen) ->
        max (List.length (itself p ~direct:true name).masks)
          (sum (t :: seen) (List.map snd (fields p name)))
    | _ -> 0
  and sum seen = List.fold_left (fun n t -> n + count seen t) 0 in
  if (content p t).masks = [] then 0 else count [] t

(* The lock guard types that a value of a type can hold, for
   lib/ir_irq_facts.ml. *)
let locks_in program =
  let p = { owners = Ir_ownership.tables program; witness_kinds = [];
            known = Hashtbl.create 64; loose = lazy (Hashtbl.create 1) } in
  fun t -> List.sort_uniq compare
    (List.map (fun (name, _, _) -> name) (content p t).locks)

(* ---- What a call may reach ---------------------------------------------- *)

let unknown = "<indirect call>"

(* The callee as a node of the call graph. A scoped callback parameter stands
   for the functions that the callers give. *)
let scoped_node (f : func) name = f.key ^ "#scoped:" ^ name

let node (f : func) locals defs (i : instr) = match i.op with
  | Call { callee = Indirect (Value v); _ } ->
      (match Hashtbl.find_opt defs v with
       | Some { op = Load ({ root = Local id; path = []; _ }, _, _); _ } ->
           let node = scoped_node f (Hashtbl.find locals id : local).name in
           Some (if Hashtbl.mem Expr_types.scoped_targets node then node else unknown)
       | _ -> Some unknown)
  | Machine { spec; _ } -> Some spec.name
  | op -> (match runs op with
      | Some (Direct key | Extern key) -> Some key
      | Some (Indirect _) -> Some unknown
      | None -> None)

let definitions (f : func) =
  let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
  List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals;
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i) b.instrs) f.blocks;
  (locals, defs)

type graph = {
  callees : (string, string list) Hashtbl.t;
  callers : (string, string) Hashtbl.t;           (* one binding for each caller *)
  words : (string * string list) list;            (* the declared effects *)
}

let graph (program : Ir.program) =
  let callees = Hashtbl.create 1024 and callers = Hashtbl.create 1024 in
  let edges key targets =
    let targets = List.sort_uniq compare targets in
    Hashtbl.replace callees key targets;
    List.iter (fun target -> Hashtbl.add callers target key) targets in
  Hashtbl.iter edges Expr_types.scoped_targets;
  List.iter (fun (f : func) ->
    let locals, defs = match Hashtbl.length Expr_types.scoped_targets with
      | 0 -> (Hashtbl.create 1, Hashtbl.create 1) | _ -> definitions f in
    edges f.key (List.fold_left (fun found (b : block) ->
      List.fold_left (fun found i ->
        match node f locals defs i with Some n -> n :: found | None -> found)
        found b.instrs) [] f.blocks)) program.functions;
  { callees; callers;
    words = List.map (fun (f : func) -> (f.key, f.effects)) program.functions
      @ List.filter_map (function
          | External_function { name; effects; _ } -> Some (name, effects)
          | External_symbol _ -> None) program.externals }

let declaring graph word =
  List.filter_map (fun (key, words) -> if List.mem word words then Some key else None) graph.words

(* The functions from which one of [seeds] is reached, those included. No path
   goes through a caller that [skip] names. *)
let reaching ?(skip = fun _ -> false) graph seeds =
  let found = Hashtbl.create 64 in
  let rec visit key =
    List.iter (fun caller -> if not (Hashtbl.mem found caller || skip caller) then begin
      Hashtbl.replace found caller (); visit caller end)
      (Hashtbl.find_all graph.callers key) in
  List.iter (fun key -> Hashtbl.replace found key ()) seeds;
  List.iter visit seeds;
  found

(* The lowest lock class that each function may acquire. With equal ranks a
   function's own word names it. *)
let lowest graph =
  let found = Hashtbl.create 256 in
  let seeds = List.concat_map (fun (key, words) ->
    match List.find_map Effect_rules.lock_acquire_annotation words with
    | Some lock -> [(lock, key)] | None -> []) graph.words in
  let rank (l : Effect_rules.lock_annotation) = l.rank in
  List.iter (fun wanted ->
    let here = List.filter (fun (lock, key) ->
      rank lock = wanted && not (Hashtbl.mem found key)) seeds in
    List.iter (fun (lock, key) -> Hashtbl.replace found key lock) here;
    let rec visit lock key = List.iter (fun caller ->
      if not (Hashtbl.mem found caller) then begin
        Hashtbl.replace found caller lock; visit lock caller end)
      (List.sort_uniq compare (Hashtbl.find_all graph.callers key)) in
    List.iter (fun (lock, key) -> visit lock key) here)
    (List.sort_uniq compare (List.map (fun (lock, _) -> rank lock) seeds));
  found

(* The shortest way from [start] to a function of [goal], both included. *)
let path ?(skip = fun _ -> false) graph start goal =
  let rec search frontier seen = match frontier with
    | [] -> None
    | (key, path) :: rest ->
        if goal key then Some (List.rev (key :: path))
        else
          let next = List.filter (fun k -> not (List.mem k seen || skip k))
              (Option.value (Hashtbl.find_opt graph.callees key) ~default:[]) in
          search (rest @ List.map (fun k -> (k, key :: path)) next) (next @ seen) in
  Option.value (search [(start, [])] [start]) ~default:[]

(* " (a -> b -> c)" *)
let chain_text = function
  | _ :: _ :: _ as keys ->
      " (" ^ String.concat " -> " (List.map Ir_ownership.source_name keys) ^ ")"
  | _ -> ""

let chain ?skip graph start goal = chain_text (path ?skip graph start goal)

type reach = {
  graph : graph;
  lowest : (string, Effect_rules.lock_annotation) Hashtbl.t Lazy.t;
  single : string -> (string, unit) Hashtbl.t;     (* by lock class *)
  through_pointer : (string, unit) Hashtbl.t Lazy.t;
  given_back : string list;     (* restores_saved_irq and masks_irq: no restore *)
  restorers : string list;     (* declared restores_saved_irq *)
  masking : string list;     (* declared masks_irq *)
  unmasks : (string, unit) Hashtbl.t Lazy.t;
  needs_open : string list * (string, unit) Hashtbl.t Lazy.t;
  interrupt : string list;
  changes : (string * (string, unit) Hashtbl.t Lazy.t) list;   (* by witness kind *)
}

let reach_of program =
  let graph = graph program in
  let once f =
    let known = Hashtbl.create 8 in
    fun x -> match Hashtbl.find_opt known x with
      | Some y -> y | None -> let y = f x in Hashtbl.replace known x y; y in
  let masking = declaring graph Effect_rules.masks_irq_annotation in
  let restorers = declaring graph Effect_rules.restores_saved_irq_annotation in
  let given_back = restorers @ masking in
  let open_seeds = declaring graph "requires_irq_unmasked" in
  let kinds_of word = List.sort_uniq compare
      (List.concat_map (fun (_, words) -> List.filter_map word words) graph.words) in
  { graph; lowest = lazy (lowest graph);
    single = once (fun label -> reaching graph (List.filter_map (fun (key, words) ->
      if List.mem Effect_rules.single_instance_lock_annotation words
         && List.exists (fun w -> match Effect_rules.lock_acquire_annotation w with
              | Some l -> l.label = label | None -> false) words
      then Some key else None) graph.words));
    through_pointer = lazy (reaching graph [unknown]);
    given_back; restorers; masking;
    unmasks = lazy (reaching graph Instr_spec.unmasking
      ~skip:(fun key -> List.mem key given_back));
    needs_open = (open_seeds, lazy (reaching graph open_seeds));
    interrupt = declaring graph "interrupt";
    changes = List.map (fun kind ->
      let with_word word = List.filter_map (fun (key, words) ->
        if List.exists (fun w -> word w = Some kind) words then Some key else None) graph.words in
      let preserves = with_word Effect_rules.witness_preserve_annotation in
      (kind, lazy (reaching graph (with_word Effect_rules.witness_change_annotation)
         ~skip:(fun key -> List.mem key preserves))))
      (kinds_of Effect_rules.witness_change_annotation) }

(* ---- State -------------------------------------------------------------- *)

module Pairs = Set.Make (struct
  type t = Ir_ownership.Part.t * Ir_ownership.Part.t
  let compare = compare
end)

type state = {
  held : bool Parts.t;     (* where one may be; true: on every path to here *)
  newer : Pairs.t;
      (* (b, a): b may have been taken while a was held. Only for guards of the
         interrupt mask, which are given back newest first (#2227). [a] is also
         a call that saved the mask in a plain integer (#2472). *)
  opened : bool;
      (* interrupts may have been unmasked since the function began. Asked for
         only where the declaration says that it begins masked. *)
}

let start = { held = Parts.empty; newer = Pairs.empty; opened = false }

let join a b = {
  held = Parts.merge (fun _ a b -> match a, b with
    | Some a, Some b -> Some (a && b)
    | Some _, None | None, Some _ -> Some false
    | None, None -> None) a.held b.held;
  newer = Pairs.union a.newer b.newer;
  opened = a.opened || b.opened }

let same a b = Parts.equal (=) a.held b.held && Pairs.equal a.newer b.newer
  && a.opened = b.opened

let drop key s =
  if not (Parts.mem key s.held) then s
  else { s with held = Parts.remove key s.held;
         newer = if Pairs.is_empty s.newer then s.newer
           else Pairs.filter (fun (b, a) -> b <> key && a <> key) s.newer }

type form =
  | Lock_order
  | Taken_twice           (* a lock class with one instance *)
  | Unknown_call          (* what it acquires cannot be seen *)
  | Mask_restored
  | Plain_restore         (* of a saved mask that no guard holds *)
  | Needs_open
  | Not_masked            (* an interrupt function called with interrupts open *)
  | Given_back_early      (* a guard of the mask while a newer one is held *)
  | Several_masks         (* in one value, call or signature *)
  | Mask_in_place
  | May_block             (* under a PreemptOff *)
  | Witness_changed

let form_text = function
  | Lock_order -> "lock order"
  | Taken_twice -> "single-instance lock taken again"
  | Unknown_call -> "unknown call under a lock"
  | Mask_restored -> "interrupts restored under a mask guard"
  | Plain_restore -> "plain saved mask given back under a mask guard"
  | Needs_open -> "needs interrupts open"
  | Not_masked -> "interrupt function called unmasked"
  | Given_back_early -> "mask guard given back before a newer one"
  | Several_masks -> "several mask guards in one value"
  | Mask_in_place -> "mask guard in a place"
  | May_block -> "may block under PreemptOff"
  | Witness_changed -> "witness changed while held"

type finding = {
  func : string;
  form : form;
  loc : Ast.loc;
  guard : string;          (* what is held, as a message names it; or "-" *)
  callee : string;         (* or "-" *)
  message : string;
}

(* The lock guards at one call, for --facts heldguards.tsv. A guard that the
   call is given is still listed. *)
type held = {
  name : string;
  local : int;             (* tells apart two bindings of one name; or -1 *)
  guard_type : string;
  lock : Effect_rules.lock_annotation;
  sure : bool;
}
(* [masked_by]: the guards of the interrupt mask that may be held there, for
   lib/ir_irq_may.ml. *)
type site = { at : Ast.loc; caller : string; called : string; guards : held list;
              masked_by : string list }

(* ---- One function ------------------------------------------------------- *)

let analyse p reach (f : func) ~report ~visit =
  let locals, defs = definitions f in
  let parts_of = Hashtbl.create 16 and kinds = Hashtbl.create 16 in
  let note key found = if found != nothing then Hashtbl.replace kinds key found in
  List.iter (fun (l : local) ->
    match Ir_ownership.parts p.owners l.local_ty with
    | [] -> ()
    | parts ->
        Hashtbl.replace parts_of l.local_id parts;
        List.iter (fun (path, _) ->
          note (l.local_id, path) (part_content p l.local_ty path)) parts) f.locals;
  (* A tuple is taken apart by one instruction for each component. *)
  let last_component = Hashtbl.create 4 in
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    let result = Ir_ownership.value_part i.id in
    Option.iter (fun t -> note result (content p t)) i.ty;
    match i.op with
    (* A field of a guard, maybe its last: the lock is held until the field is
       given away, too. *)
    | Load (({ root = Local _; _ } as place), _, Move) ->
        (match Ir_ownership.covered (fun id ->
           Option.value (Hashtbl.find_opt parts_of id) ~default:[]) place with
         | [((_, _ :: _) as key, _, true)] ->
             Option.iter (note result) (Hashtbl.find_opt kinds key)
         | _ -> ())
    | Component (Value v, _) -> Hashtbl.replace last_component v i.id
    | _ -> ()) b.instrs) f.blocks;
  let kinds key = Option.value (Hashtbl.find_opt kinds key) ~default:nothing in
  let follows key = kinds key != nothing in
  let covered = Ir_ownership.covered (fun id ->
    Option.value (Hashtbl.find_opt parts_of id) ~default:[]) in
  let whole place = List.filter_map (fun (key, _, exact) ->
    if exact && follows key then Some key else None) (covered place) in

  (* GitHub issue #2472: the saved masks that a call gives back and no guard
     holds, and the calls of this function that such a mask comes from. *)
  let sources = lazy (Ir_saved_mask.tracer f
    ~is_guard:(fun t -> (content p t).masks <> [])) in
  let plain_masks (i : instr) callee =
    match Hashtbl.find_opt (Lazy.force p.loose) callee with
    | None -> []
    | Some loose -> Lazy.force sources loose i.op in
  let saves = lazy (
    let found = Hashtbl.create 4 in
    if Hashtbl.length (Lazy.force p.loose) > 0 then
      List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
        Option.iter (fun callee ->
          List.iter (fun (s : Ir_saved_mask.source) ->
            List.iter (fun id -> Hashtbl.replace found (Ir_ownership.value_part id) ()) s.calls)
            (plain_masks i callee)) (node f locals defs i)) b.instrs) f.blocks;
    found) in
  let is_save key = Hashtbl.mem (Lazy.force saves) key in

  (* ---- Changes of the state ---- *)
  (* A new value: the newest guard of the mask. *)
  let fresh key s =
    let s = drop key s in
    if not (follows key) then s else
    { s with held = Parts.add key true s.held;
      newer = if (kinds key).masks = [] then s.newer
        else Parts.fold (fun other _ newer ->
          if (kinds other).masks = [] && not (is_save other) then newer
          else Pairs.add (key, other) newer)
          s.held s.newer } in
  (* From here on, what is taken is newer than this save. *)
  let saved key s =
    let s = drop key s in { s with held = Parts.add key true s.held } in
  (* What was in [from] is now in each of [into], and keeps its age. *)
  let carry ?(keep = false) from into s =
    let from = List.filter (fun key -> Parts.mem key s.held) from in
    let before = s in
    let s = List.fold_left (fun s key -> drop key s) s
        (if keep then into else from @ into) in
    let into = List.filter follows into in
    if from = [] then s else
    let sure = List.for_all (fun key -> Parts.find key before.held) from in
    let held = List.fold_left (fun held key -> Parts.add key sure held) s.held into in
    let masked = List.filter (fun key -> (kinds key).masks <> []) into in
    let newer = if masked = [] then s.newer
      else Pairs.fold (fun (b, a) newer ->
        let add newer pair = if Parts.mem (fst pair) held && Parts.mem (snd pair) held
          then Pairs.add pair newer else newer in
        let newer = if List.mem b from && not (List.mem a from)
          then List.fold_left (fun n key -> add n (key, a)) newer masked else newer in
        if List.mem a from && not (List.mem b from)
        then List.fold_left (fun n key -> add n (b, key)) newer masked else newer)
        before.newer s.newer in
    { s with held; newer } in

  (* ---- The words of the errors ---- *)
  let local_name id = Binding_name.source_name (Hashtbl.find locals id : local).name in
  let callee_name (i : instr) = match i.op with
    | Machine { spec; _ } -> spec.name
    | Cpu_event Wait -> "interrupt_wait"
    | Call { callee = Indirect (Value v); _ } ->
        (match Hashtbl.find_opt defs v with
         | Some { op = Load ({ root = Local id; _ }, _, _); _ } -> local_name id
         | Some { op = Load ({ root = Global name; _ }, _, _); _ } -> name
         | _ -> unknown)
    | op -> (match runs op with
        | Some (Direct key | Extern key) -> Ir_ownership.source_name key
        | _ -> unknown) in
  let rec name_of (id, _) =
    if id >= 0 then local_name id
    else match Hashtbl.find_opt defs (-1 - id) with
      | Some { op = Load ({ root = Local id; _ }, _, _); _ } -> local_name id
      | Some { op = (Convert { operand = Value v; _ } | Component (Value v, _)); _ } ->
          name_of (Ir_ownership.value_part v)
      | Some ({ op = Call _ | Pool _ | Protocol _; _ } as i) ->
          Printf.sprintf "result of '%s'" (callee_name i)
      | _ -> "a value" in

  (* ---- What a call may not do ---- *)
  let rec lent = function
    | Value v -> (match Hashtbl.find_opt defs v with
        | Some { op = (Borrow (_, _, place) | Load (place, _, _)); _ } ->
            List.map (fun (key, _, _) -> key) (covered place)
        | Some { op = Convert { operand; _ }; _ } -> lent operand
        | _ -> [])
    | Const _ -> [] in
  let values = List.filter_map (function
    | Value v when follows (Ir_ownership.value_part v) -> Some (Ir_ownership.value_part v)
    | _ -> None) in
  let mask_context = List.exists (fun w -> List.mem w f.effects)
      ["interrupt"; "exception"; "nmi"] in
  let rec local_of (id, _) =
    if id >= 0 then id
    else match Hashtbl.find_opt defs (-1 - id) with
      | Some { op = Load ({ root = Local id; _ }, _, _); _ } -> id
      | Some { op = Convert { operand = Value v; _ }; _ } -> local_of (Ir_ownership.value_part v)
      | _ -> -1 in
  let judge s (i : instr) callee arguments =
    let name = lazy (callee_name i) in
    visit (fun () -> { at = i.loc; caller = f.key;
      called = if callee = unknown then Lazy.force name else callee;
      guards = List.sort compare (List.concat_map (fun (key, sure) ->
        List.map (fun (guard_type, lock, direct) ->
          { name = name_of key; local = local_of key; guard_type; lock; sure = sure && direct })
          (kinds key).locks) (Parts.bindings s.held));
      masked_by = List.sort_uniq compare (List.concat_map (fun (key, _) ->
        List.map fst (kinds key).masks) (Parts.bindings s.held)) });
    let add form guard fmt = Printf.ksprintf (fun message ->
      report { func = f.key; form; loc = i.loc; guard; callee = Lazy.force name; message }) fmt in
    let given = List.filter (fun key -> Parts.mem key s.held) (values arguments) in
    let handed = lazy (given @ List.concat_map lent arguments) in
    let held = List.map fst (Parts.bindings s.held) in
    let across = lazy (List.filter (fun key -> not (List.mem key (Lazy.force handed))) held) in
    (* A guard that the call is given counts for these: the callee holds it. *)
    let locks = List.concat_map (fun key ->
      List.map (fun (_, lock, _) -> (key, lock)) (kinds key).locks) held in
    if locks <> [] then begin
      (match Hashtbl.find_opt (Lazy.force reach.lowest) callee with
       | None -> ()
       | Some acquired ->
           match List.find_opt (fun (_, (lock : Effect_rules.lock_annotation)) ->
             acquired.rank < lock.rank) locks with
           | Some (key, lock) -> add Lock_order (name_of key)
               "lock order violation: cannot acquire '%s' (rank %d) while holding '%s' (rank %d)"
               acquired.label acquired.rank lock.label lock.rank
           | None -> ());
      (match List.find_opt (fun (_, (lock : Effect_rules.lock_annotation)) ->
         Hashtbl.mem (reach.single lock.label) callee) locks with
       | Some (key, lock) -> add Taken_twice (name_of key)
           "lock order violation: '%s' re-acquires single-instance lock '%s' while '%s' holds it"
           (Lazy.force name) lock.label (name_of key)
       | None -> ());
      if Hashtbl.mem (Lazy.force reach.through_pointer) callee then
        let key, lock = List.hd locks in
        add Unknown_call (name_of key)
          "lock order violation: %s while '%s' holds lock '%s'; the lock-order and \
           single-instance checks cannot see what it acquires. Release the guard first, \
           or call the target directly"
          (if callee = unknown then "a call through a function pointer"
           else Printf.sprintf "'%s', which may reach a call through a function pointer%s"
               (Lazy.force name) (chain reach.graph callee ((=) unknown)))
          (name_of key) lock.label end;
    let first_across f = List.find_map (fun key ->
      Option.map (fun found -> (key, found)) (f (kinds key))) (Lazy.force across) in
    let mask k = match k.masks with (name, _) :: _ -> Some name | [] -> None in
    if held <> [] then begin
      let pointer = Hashtbl.mem (Lazy.force reach.through_pointer) callee
        && not (List.mem callee reach.given_back) in
      if pointer || Hashtbl.mem (Lazy.force reach.unmasks) callee then
        (match first_across mask with
         | Some (key, guard) -> add Mask_restored (name_of key)
             "cannot restore IRQs while '%s' (%s) is live: its acquire masked IRQs and it \
              still owns the interrupt state it saved, and '%s'%s. Release the guard first, \
              or restore through a function marked restores_saved_irq"
             (name_of key) guard (Lazy.force name)
             (if pointer then " may reach an unknown indirect call"
              else
                let keys = path reach.graph callee Instr_spec.may_unmask
                    ~skip:(fun k -> List.mem k reach.given_back) in
                let instruction = match List.rev keys with
                  | last :: _ -> last | [] -> List.hd Instr_spec.unmasking in
                " reaches " ^ instruction ^ chain_text keys)
         | None -> ());
      if first_across mask <> None then
        List.iter (fun (source : Ir_saved_mask.source) ->
          let in_order key =
            (* The file of a guard's type reads the saved state back, or knows
               it, and gives it back in the function that ends the guard. *)
            let id = local_of key in
            let kind = Option.map (fun (l : local) -> l.kind) (Hashtbl.find_opt locals id) in
            let ends = List.mem callee reach.restorers && (match kind with
              | Some (Param (Borrowed | Borrowed_mut)) | None -> false
              | Some (Param (Owned | Sunk)) ->
                  List.mem id source.guards || source = Ir_saved_mask.outside
              | Some (Binding | Slot) -> List.mem id source.guards) in
            ends || (source.from = Ir_saved_mask.none && source.guards = []
                     && not (List.exists (fun call ->
                          Pairs.mem (key, Ir_ownership.value_part call) s.newer) source.calls)) in
          match List.find_opt (fun key -> (kinds key).masks <> [] && not (in_order key))
                  (Lazy.force across) with
          | None -> ()
          | Some key -> add Plain_restore (name_of key)
              "'%s' gives back a saved interrupt mask that no guard holds, while '%s' (%s) \
               is held: '%s' may have been taken after the mask was saved, and then \
               interrupts are unmasked under it. Keep the saved mask in a guard too (a \
               function marked irq_masking_guard returns one) and give the guards back \
               newest first (#2472)"
              (Lazy.force name) (name_of key) (Option.get (mask (kinds key))) (name_of key))
          (plain_masks i callee);
      let seeds, needs = reach.needs_open in
      if seeds <> [] && Hashtbl.mem (Lazy.force needs) callee then
        (match first_across (fun k -> match mask k, k.locks with
           | Some name, _ | None, (name, _, _) :: _ -> Some name | None, [] -> None) with
         | Some (key, guard) -> add Needs_open (name_of key)
             "'%s' requires IRQs unmasked: it reaches a world-stop back-off%s, and '%s' (%s) \
              is live, so IRQs are masked or a lock is held here, and two cores retrying \
              this way time each other out forever (#809). Release the guard first"
             (Lazy.force name) (chain reach.graph callee (fun k -> List.mem k seeds))
             (name_of key) guard
         | None -> ())
    end;
    if List.mem callee reach.interrupt
       && not (Parts.exists (fun key sure ->
            sure && List.exists snd (kinds key).masks) s.held) then
      if not mask_context then add Not_masked "-"
        "'%s' is an interrupt function, which runs with IRQs masked, but function '%s' \
         declares neither interrupt nor exception and holds no irq_masking_guard guard \
         here; call it only from a masked context (#638)"
        (Lazy.force name) (Ir_ownership.source_name f.key)
      else if s.opened then add Not_masked "-"
        "'%s' is an interrupt function, which runs with IRQs masked, but '%s' may have \
         unmasked them earlier on this path; mask them again or hold an irq_masking_guard \
         guard (#638)" (Lazy.force name) (Ir_ownership.source_name f.key);
    (match first_across (fun k -> if k.span then Some () else None) with
     | Some (key, ()) ->
         Option.iter (add May_block (name_of key)
           "function '%s' calls '%s' while PreemptOff '%s' is %s; a PreemptOff span keeps \
            the task on its CPU, so nothing called in it may block (%s)"
           (Ir_ownership.source_name f.key) (Lazy.force name) (name_of key)
           (if Parts.find key s.held then "held" else "possibly held"))
           (!Expr_types.blocking_path i.loc
              (match i.op with
               | Call { callee = Direct _; _ } | Pool _ | Protocol _ -> callee
               | _ -> Lazy.force name))
     | None -> ());
    let kept = lazy (List.filter (fun key -> not (List.mem key given)) held) in
    if held <> [] then List.iter (fun (kind, targets) ->
      match List.find_opt (fun key -> List.mem kind (kinds key).witnesses) (Lazy.force kept) with
      | Some key when Hashtbl.mem (Lazy.force targets) callee ->
          add Witness_changed (name_of key)
            "witness change '%s' cannot run while '%s' contains a live %s witness"
            (Lazy.force name) (name_of key) kind
      | _ -> ()) reach.changes;
    List.iter (fun key -> if (kinds key).masks <> [] then
      match List.find_opt (fun other ->
        Pairs.mem (other, key) s.newer) (Lazy.force kept) with
      | Some other ->
          let older = name_of key and newer = name_of other in
          add Given_back_early older
            "'%s' cannot be given back while '%s' is held: '%s' may have been taken later, \
             both restore the interrupt mask they found, and giving '%s' back first can \
             unmask interrupts under '%s'. Give them back newest first (#2227)"
            older newer newer older newer
      | None -> ()) given;
    given in

  (* ---- Instructions ---- *)
  let step s (i : instr) =
    let result = Ir_ownership.value_part i.id in
    let taken = lazy (List.concat_map (function
      | Ir_events.Takes o -> values [o] | _ -> []) (Ir_events.of_op i.op)) in
    let nowhere = List.fold_left (fun s key -> drop key s) in
    match i.op with
    | Storage_live id | Storage_dead id ->
        List.fold_left (fun s (part, _) -> drop (id, part) s) s
          (Option.value (Hashtbl.find_opt parts_of id) ~default:[])
    | Load (place, _, _) ->
        let out = List.concat_map (function
          | Ir_events.Moves_out place -> whole place | _ -> []) (Ir_ownership.events p.owners i.op) in
        (* What is taken out of a case was there. *)
        let present s = if not (List.exists (function Case _ -> true | _ -> false) place.path)
             || not (Parts.mem result s.held) then s
          else { s with held = Parts.add result true s.held } in
        if out <> [] then present (carry out [result] s)
        else (match place.root, i.op with
          (* A guard that comes from storage that is not followed. *)
          | (Global _ | Pointee _), Load (_, _, Move) -> fresh result s
          | _ -> s)
    | Store (place, _, value) -> carry (values [value]) (whole place) s
    | Exchange (_, value) ->
        (match values [value] with
         | key :: _ when Parts.mem key s.held && (kinds key).masks <> [] ->
             report { func = f.key; form = Mask_in_place; loc = i.loc; guard = name_of key;
               callee = "-"; message =
               "a guard that restores the interrupt mask cannot be kept in a place: the \
                order to give it back in would be lost (#2227)" }
         | _ -> ());
        fresh result (nowhere s (values [value]))
    | Component (Value v, _) ->
        let from = Ir_ownership.value_part v in
        let last = Hashtbl.find_opt last_component v = Some i.id in
        if follows result || last then carry ~keep:(not last) [from] [result] s else s
    | Mint (what, _) ->
        let name = match what with
          | Struct_mint name | View_mint name | Cpu_mint name -> name in
        let own = itself p ~direct:true name in
        let old = List.exists (fun key -> Parts.mem key s.held && (kinds key).masks <> [])
            (Lazy.force taken) in
        if own == nothing || (old && own.masks <> []) then carry (Lazy.force taken) [result] s
        else fresh result (nowhere s (Lazy.force taken))
    | Aggregate _ | Convert _ -> carry (Lazy.force taken) [result] s
    (* The call that follows takes it. *)
    | Consume _ -> s
    | Call _ | Pool _ | Protocol _ | Machine _ | Cpu_event Wait ->
        let callee = Option.value (node f locals defs i) ~default:"interrupt_wait" in
        let given = judge s i callee (op_operands i.op) in
        let s = nowhere s given in
        let s = if not mask_context then s
          else if Instr_spec.is_irq_mask callee || List.mem callee reach.masking then
            { s with opened = false }
          else if Instr_spec.may_unmask callee
               || Hashtbl.mem (Lazy.force reach.unmasks) callee then { s with opened = true }
          else s in
        if follows result then fresh result s
        else if is_save result then saved result s else s
    | _ ->
        let s = nowhere s (Lazy.force taken) in
        if follows result && not (match i.op with Borrow _ | Subslice _ -> true | _ -> false)
        then fresh result s else s in

  let along s b target = match Ir_ownership.emptied_subject p.owners defs b target with
    | None -> s
    | Some place -> List.fold_left (fun s key -> drop key s) s (whole place) in

  (* ---- One value, one guard of the mask ---- *)
  let several loc fmt = Printf.ksprintf (fun what ->
    report { func = f.key; form = Several_masks; loc; guard = "-"; callee = "-";
      message = what ^ " more than one guard that restores the interrupt mask; the order \
        to give them back in would be lost. Pass or keep them one at a time (#2227)" }) fmt in
  let forms () =
    if Hashtbl.length Expr_types.irq_guards > 0 then begin
      let sum = List.fold_left (fun n t -> n + mask_count p t) 0 in
      let owned = List.filter_map (fun (l : local) -> match l.kind with
        | Param (Owned | Sunk) -> Some l.local_ty | _ -> None) f.locals in
      let name = Ir_ownership.source_name f.key in
      if sum owned > 1 then several f.def_loc "function '%s' would be given" name;
      if mask_count p f.ret > 1 then several f.def_loc "function '%s' would return" name;
      List.iter (fun (l : local) ->
        if l.kind = Binding && mask_count p l.local_ty > 1 then
          several l.local_loc "'%s' would hold" (Binding_name.source_name l.name)) f.locals;
      List.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.op with
        | Component (Value v, _) when Hashtbl.find_opt last_component v = Some i.id ->
            (match Hashtbl.find_opt defs v with
             | Some { ty = Some t; _ } when mask_count p t > 1 ->
                 several i.loc "this tuple holds"
             | _ -> ())
        | op when runs op <> None ->
            let types = List.filter_map (function
              | Value v -> Option.bind (Hashtbl.find_opt defs v) (fun d -> d.ty)
              | Const _ -> None) (op_operands op) in
            if sum types > 1 then several i.loc "one call would be given"
        | _ -> ()) b.instrs) f.blocks
    end in

  let blocks = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace blocks b.label b) f.blocks;
  let incoming = Hashtbl.create 16 and pending = Queue.create () in
  let entry = (List.hd f.blocks).label in
  let held = List.fold_left (fun held (l : local) -> match l.kind with
    | Param _ -> List.fold_left (fun held (part, _) ->
        let key = (l.local_id, part) in
        if follows key then Parts.add key true held else held) held
        (Option.value (Hashtbl.find_opt parts_of l.local_id) ~default:[])
    | Binding | Slot -> held) Parts.empty f.locals in
  Hashtbl.replace incoming entry { start with held };
  Queue.add entry pending;
  (* What may be held and the order only grow, what is sure only shrinks. *)
  while not (Queue.is_empty pending) do
    let b = Hashtbl.find blocks (Queue.pop pending) in
    let s = List.fold_left step (Hashtbl.find incoming b.label) b.instrs in
    List.iter (fun target ->
      let s = along s b target in
      let old = Hashtbl.find_opt incoming target in
      let next = match old with None -> s | Some old -> join old s in
      if not (match old with Some old -> same old next | None -> false) then begin
        Hashtbl.replace incoming target next; Queue.add target pending end)
      (List.sort_uniq compare (successors b.term))
  done;
  (incoming, step, forms)

(* ---- The program -------------------------------------------------------- *)

(* Whether there is anything to ask in the function. *)
let concerns p reach (f : func) =
  List.exists (fun (l : local) -> content p l.local_ty != nothing) f.locals
  || content p f.ret != nothing
  || List.exists (fun (b : block) -> List.exists (fun (i : instr) ->
       (match i.ty with Some t -> content p t != nothing | None -> false)
       || match i.op with
       | Call { callee = Direct key; _ } -> List.mem key reach.interrupt
       | _ -> false) b.instrs) f.blocks

type result = {
  findings : finding list;
  sites : site list;
  changes : (string * (string, unit) Hashtbl.t Lazy.t) list;
      (* what may change a witness: the borrow list asks, too *)
}

let witness_changes program = (reach_of program).changes

(* [sites]: list every call, too, with the lock guards that are held there. *)
let check ?(sites = false) (program : Ir.program) =
  let owners = Ir_ownership.tables program in
  let reach = reach_of program in
  let known = Hashtbl.create 256 and witness_kinds = List.map fst reach.changes in
  let graph = reach.graph in
  let rec p = { owners; witness_kinds; known; loose = lazy (
    if Hashtbl.length Expr_types.irq_guards = 0 then Hashtbl.create 1
    else Ir_saved_mask.table program ~restorers:reach.restorers
      ~is_guard:(fun t -> (content p t).masks <> [])
      ~node:(fun f -> let locals, defs = definitions f in node f locals defs)
      ~callers:(Hashtbl.find_all graph.callers)
      ~scoped:(fun key -> Option.value ~default:[]
        (Hashtbl.find_opt Expr_types.scoped_targets key))) } in
  let found = Hashtbl.create 16 and calls = ref [] in
  List.iter (fun (f : func) -> if f.blocks <> [] && (sites || concerns p reach f) then begin
    let final = ref false in
    let report x = if !final then Hashtbl.replace found x () in
    let visit site = if sites && !final then calls := site () :: !calls in
    let incoming, step, forms = analyse p reach f ~report ~visit in
    (* Every block that is reached, once more, from its final state. *)
    final := true;
    forms ();
    List.iter (fun (b : block) -> match Hashtbl.find_opt incoming b.label with
      | None -> ()
      | Some state -> ignore (List.fold_left step state b.instrs)) f.blocks
    end) program.functions;
  { findings = List.sort compare (Hashtbl.fold (fun x () all -> x :: all) found []);
    sites = List.sort_uniq compare !calls; changes = reach.changes }

let errors result =
  List.sort_uniq compare (List.map (fun x -> (x.loc, x.message)) result.findings)

let write_sites file result =
  Out_channel.with_open_bin file (fun out ->
    output_string out "file\tline\tcolumn\tcaller\tcallee\tguard\tbinding_id\tguard_type\trank\tlock\tstate\n";
    List.iter (fun site ->
      let row = Printf.fprintf out "%s\t%d\t%d\t%s\t%s\t%s\n"
          (Ast.source_file_of_loc site.at) site.at.pos_lnum
          (site.at.pos_cnum - site.at.pos_bol + 1) site.caller site.called in
      if site.guards = [] then row "\t\t\t\t\tnone"
      else List.iter (fun held -> row (Printf.sprintf "%s\t%d\t%s\t%d\t%s\t%s"
        held.name held.local held.guard_type held.lock.rank held.lock.label
        (if held.sure then "held" else "maybe-held"))) site.guards) result.sites)

let write file result =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  Out_channel.with_open_bin file (fun out ->
    output_string out "form\tat\tguard\tcallee\tfunction\n";
    List.iter (fun x -> Printf.fprintf out "%s\t%s\t%s\t%s\t%s\n" (form_text x.form)
      (at x.loc) x.guard x.callee x.func) result.findings)
