(* GitHub issue #2139: which storage is initialized, computed on the common
   IR. docs/INIT_LIST.md describes it, and docs/MEMORY_MODEL.md (S3) has the
   rule: a slot that a pool or a table hands out still holds what its last
   user left, so it is uninitialized until it is zeroed or every field of it
   is written. Each finding is an error of the compiler (lib/ir_check.ml).

   What is followed is a piece of storage, named by where it came from: an
   allocation, a slot parameter, or a call that gives a slot. Its state is
   the set of its paths that are written on every path to here. A read of a
   path needs all of that path. The rules know nothing of pools but which
   operation gives storage and which one needs it whole; locals are still
   judged by lib/init_flow.ml. *)

open Ir

(* ---- Paths of a storage -------------------------------------------------- *)

type step = Named of string | At of int64

module Paths = Set.Make (struct type t = step list let compare = compare end)
module Path_map = Map.Make (struct type t = step list let compare = compare end)
module Int_map = Map.Make (Int)

(* What is written; [Whole] also for a type that this file cannot look into. *)
type content = Whole | Written of Paths.t

let nothing = Written Paths.empty

type program = {
  structs : (string, (string * Ast.type_expr) list) Hashtbl.t;
  variants : (string, string list * Ast.type_expr list) Hashtbl.t;
  functions : (string, func) Hashtbl.t;
  slots : (Ast.type_expr, int) Hashtbl.t;        (* see [slots_in] *)
  pointers : (Ast.type_expr, bool) Hashtbl.t;    (* see [has_pointer] *)
  summaries : (string, summary) Hashtbl.t;
}

(* What a function that handles slots does, for its callers. *)
and need = { path_ty : Ast.type_expr; at : Ast.loc (* what in the body needs it *) }
and summary = {
  needs : need Path_map.t Int_map.t;   (* what has to be written of a slot argument *)
  sets : bool Int_map.t;         (* whether it is, at every return *)
  passes : Ints.t;               (* the slot arguments that the result may hold *)
  gives : content option;        (* the result may hold a slot in this state *)
}

let rec prefix a b = match a, b with
  | [], _ -> true
  | x :: a, y :: b -> x = y && prefix a b
  | _ :: _, [] -> false

(* The parts that a value of the type is made of. Larger arrays count only as
   a whole. *)
let parts p t = match Ir_lower.shape t with
  | Ast.TypeNamed name | TypeIndexed (name, _) ->
      Option.map (List.map (fun (field, t) -> (Named field, t)))
        (Hashtbl.find_opt p.structs name)
  | TypeArray (t, n) when n <= 256 ->
      Some (List.init n (fun i -> (At (Int64.of_int i), t)))
  | _ -> None

(* The first part below [path] that is not written, if there is one. *)
let missing p content path ty = match content with
  | Whole -> None
  | Written written ->
      let rec first path ty =
        if Paths.exists (fun w -> prefix w path) written then None
        else if not (Paths.exists (prefix path) written) then Some path
        else match parts p ty with
          | None -> Some path
          | Some parts -> List.find_map (fun (step, t) -> first (path @ [step]) t) parts in
      first path ty

let write path = function
  | Whole -> Whole
  | Written _ when path = [] -> Whole
  | Written w -> Written (Paths.add path w)

(* Written on both ways. *)
let meet a b = match a, b with
  | Whole, x | x, Whole -> x
  | Written a, Written b ->
      let in_other w = Paths.filter (fun path -> Paths.exists (fun x -> prefix x path) w) in
      Written (Paths.union (in_other b a) (in_other a b))

let same_content a b = match a, b with
  | Whole, Whole -> true
  | Written a, Written b -> Paths.equal a b
  | _ -> false

(* ---- Types ---------------------------------------------------------------- *)

let slot_prefixes = ["RegionSlot__"; "RegionReleaseSlot__"]

let slot_record name = List.find_map (fun prefix ->
  if String.starts_with ~prefix name then
    let n = String.length prefix in
    Some (Ast.TypeNamed (String.sub name n (String.length name - n)))
  else None) slot_prefixes

(* The most slots that a value of the type holds by itself, not behind a
   pointer. *)
let rec slots_in p t = match Hashtbl.find_opt p.slots t with
  | Some n -> n
  | None ->
      Hashtbl.replace p.slots t 0;     (* a type that leads to itself *)
      let sum f ts = List.fold_left (fun n t -> n + f t) 0 ts in
      let most f ts = List.fold_left (fun n t -> max n (f t)) 0 ts in
      let n = match Ir_lower.shape t with
        | TypeNamed name | TypeIndexed (name, _) when slot_record name <> None -> 1
        | TypeNamed name | TypeIndexed (name, _) ->
            sum (fun (_, t) -> slots_in p t)
              (Option.value (Hashtbl.find_opt p.structs name) ~default:[])
        | TypeTuple ts -> sum (slots_in p) ts
        | TypeArray (t, n) -> min n 2 * slots_in p t
        | TypeVariant (name, _, args) ->
            max (most (slots_in p) args)
              (most (slots_in p) (Option.fold ~none:[] ~some:snd (Hashtbl.find_opt p.variants name)))
        | _ -> 0 in
      Hashtbl.replace p.slots t n; n

let rec has_pointer p t = match Hashtbl.find_opt p.pointers t with
  | Some known -> known
  | None ->
      Hashtbl.replace p.pointers t false;
      let found = match Ir_lower.shape t with
        | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
        | TypeNamed name | TypeIndexed (name, _) ->
            List.exists (fun (_, t) -> has_pointer p t)
              (Option.value (Hashtbl.find_opt p.structs name) ~default:[])
        | TypeTuple ts -> List.exists (has_pointer p) ts
        | TypeArray (t, _) -> has_pointer p t
        | TypeVariant (name, _, args) ->
            List.exists (has_pointer p) args
            || List.exists (has_pointer p)
                 (Option.fold ~none:[] ~some:snd (Hashtbl.find_opt p.variants name))
        | _ -> false in
      Hashtbl.replace p.pointers t found; found

let is_pointer t = match Ir_lower.shape t with
  | Ast.TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
  | _ -> false

(* ---- What a value has to do with a storage -------------------------------- *)

(* A pointer to a path of a storage. [exact]: to all of it; otherwise to
   something inside, and a write through it counts for nothing. *)
type reference = { storage : int; path : step list; ty : Ast.type_expr; exact : bool }

(* [owners]: the slots that the value is or holds. *)
type held = { owners : Ints.t; refs : reference list }

let no_storage = { owners = Ints.empty; refs = [] }
let same_held a b = Ints.equal a.owners b.owners && a.refs = b.refs
let both a b =
  if a == b || b = no_storage then a else if a = no_storage then b
  else { owners = Ints.union a.owners b.owners;
         refs = List.sort_uniq compare (a.refs @ b.refs) }

module Counted = Set.Make (struct
  type t = int * (int * step list)     (* the counter, and an array's path *)
  let compare = compare
end)

(* A loop that fills an array: [i = 0; while (i < n) { a[i] = e; i = i + 1; }],
   which is also what a counted `for` is on the IR. [upto]: the elements below
   the counter are written. [next]: so is the one at the counter. With a
   counter of zero the first holds for every array. *)
type counting = {
  zero : Ints.t;
  upto : Counted.t;
  next : Counted.t;
  reads : int Int_map.t;        (* a value that is what a counter is now *)
  copies : int Int_map.t;       (* a local that is *)
  steps : int Int_map.t;        (* a value that is one more *)
}

type state = {
  contents : content Int_map.t;
  locals : held Int_map.t;
  many : Ints.t;                (* one name for more than one slot *)
  counting : counting;
}

let start = { contents = Int_map.empty; locals = Int_map.empty; many = Ints.empty;
              counting = { zero = Ints.empty; upto = Counted.empty; next = Counted.empty;
                           reads = Int_map.empty; copies = Int_map.empty;
                           steps = Int_map.empty } }

let join a b =
  let same = Int_map.merge (fun _ x y -> if x = y then x else None) in
  let ca = a.counting and cb = b.counting in
  let below c = Counted.filter (fun (counter, _ as x) ->
    Ints.mem counter c.zero || Counted.mem x c.upto) in
  { contents = Int_map.union (fun _ a b -> Some (meet a b)) a.contents b.contents;
    locals = Int_map.union (fun _ a b -> Some (both a b)) a.locals b.locals;
    many = Ints.union a.many b.many;
    counting = {
      zero = Ints.inter ca.zero cb.zero;
      upto = Counted.union (below cb ca.upto) (below ca cb.upto);
      next = Counted.inter ca.next cb.next;
      reads = same ca.reads cb.reads;
      copies = same ca.copies cb.copies;
      steps = same ca.steps cb.steps } }

let equal a b = Int_map.equal same_content a.contents b.contents
  && Int_map.equal same_held a.locals b.locals
  && Ints.equal a.many b.many
  && Ints.equal a.counting.zero b.counting.zero
  && Counted.equal a.counting.upto b.counting.upto
  && Counted.equal a.counting.next b.counting.next
  && Int_map.equal (=) a.counting.reads b.counting.reads
  && Int_map.equal (=) a.counting.copies b.counting.copies
  && Int_map.equal (=) a.counting.steps b.counting.steps

(* The locals that count up from 0 by one and are not written through a
   pointer. *)
let counters (f : func) defs =
  let instrs g = List.iter (fun (b : block) -> List.iter g b.instrs) f.blocks in
  let zeroed = ref Ints.empty and stepped = ref Ints.empty and lent = ref Ints.empty in
  instrs (fun i -> match i.op with
    | Store ({ root = Local c; path = []; _ }, Plain, Const (Int 0L, _)) ->
        zeroed := Ints.add c !zeroed
    | Store ({ root = Local c; path = []; _ }, Plain, Value v) ->
        (match Hashtbl.find_opt defs v with
         | Some { op = Binary { operator = Add; right = Const (Int 1L, _); _ }; _ } ->
             stepped := Ints.add c !stepped
         | _ -> ())
    | Borrow (_, _, { root = Local c; _ }) | Exchange ({ root = Local c; _ }, _) ->
        lent := Ints.add c !lent
    | _ -> ());
  Ints.diff (Ints.inter !zeroed !stepped) !lent

(* A counter gets another value: nothing said about it is true any more. *)
let forget_counter c counting =
  let other = Int_map.filter (fun _ x -> x <> c) in
  let others = Counted.filter (fun (x, _) -> x <> c) in
  { zero = Ints.remove c counting.zero; upto = others counting.upto;
    next = others counting.next; reads = other counting.reads;
    copies = Int_map.remove c (other counting.copies); steps = other counting.steps }

let step_counter c counting =
  let done_ = Counted.filter (fun (x, _ as fact) ->
    x = c && (Ints.mem c counting.zero || Counted.mem fact counting.upto)) counting.next in
  let rest = forget_counter c counting in
  { rest with upto = Counted.union done_ rest.upto }

(* ---- One function --------------------------------------------------------- *)

(* What the error says; [part] is the first path that is not written. *)
type finding = { loc : Ast.loc; made : Ast.loc; use : string; part : step list }

let written_reference t = match Ir_lower.shape t with
  | Ast.TypeRefMut t | TypePtr t | TypeAlignedPtr (_, t) -> Some t
  | _ -> None

let no_summary = { needs = Int_map.empty; sets = Int_map.empty; passes = Ints.empty; gives = None }

let params_of (f : func) = List.filter_map (fun (l : local) -> match l.kind with
  | Param _ -> Some l | Binding | Slot -> None) f.locals

(* A function's parameters are its first locals, in order. *)
let analyse p (f : func) ~report =
  let defs = Hashtbl.create 64 and locals = Hashtbl.create 16 in
  List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals;
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i) b.instrs) f.blocks;
  let counters = counters f defs in
  (* A storage: the instruction that made it, or -1-n for parameter n. *)
  let record_of = Hashtbl.create 8 in
  let rec slot_type t = match Ir_lower.shape t with
    | Ast.TypeNamed name | TypeIndexed (name, _) ->
        (match slot_record name with
         | Some t -> Some t
         | None -> List.find_map (fun (_, t) -> slot_type t)
             (Option.value (Hashtbl.find_opt p.structs name) ~default:[]))
    | TypeTuple ts -> List.find_map slot_type ts
    | TypeArray (t, _) -> slot_type t
    | TypeVariant (name, _, args) ->
        (match List.find_map slot_type args with
         | Some t -> Some t
         | None -> List.find_map (fun t -> if slots_in p t > 0 then slot_type t else None)
             (Option.fold ~none:[] ~some:snd (Hashtbl.find_opt p.variants name)))
    | _ -> None in
  let note_storage id t = if not (Hashtbl.mem record_of id) then
    Hashtbl.replace record_of id
      (Option.value (Option.bind t slot_type) ~default:Ast.TypeVoid) in
  let params = List.mapi (fun n l -> (n, l)) (params_of f) in
  let summary = ref { no_summary with sets = List.fold_left (fun sets (n, (l : local)) ->
    if slots_in p l.local_ty = 0 then sets else Int_map.add n true sets)
      Int_map.empty params } in
  let entry_state = List.fold_left (fun state (n, (l : local)) ->
    let count = slots_in p l.local_ty in
    if count = 0 then state else begin
      let id = -1 - n in
      note_storage id (Some l.local_ty);
      { state with contents = Int_map.add id nothing state.contents;
        locals = Int_map.add l.local_id { no_storage with owners = Ints.singleton id } state.locals;
        many = if count > 1 then Ints.add id state.many else state.many }
    end) start params in
  let values = Hashtbl.create 64 and changed = ref false in
  let held = function
    | Const _ -> no_storage
    | Value id -> Option.value (Hashtbl.find_opt values id) ~default:no_storage in
  (* What a value of the type can still have of it. *)
  let kept ty h = if h = no_storage then h else match ty with
    | None -> no_storage
    | Some t ->
        let pointer = has_pointer p t in
        { owners = if pointer || slots_in p t > 0 then h.owners else Ints.empty;
          refs = if pointer then h.refs else [] } in
  let give (i : instr) h =
    let h = kept i.ty h in
    if h <> no_storage then begin
      let old = held (Value i.id) in
      let now = both old h in
      if not (same_held now old) then begin Hashtbl.replace values i.id now; changed := true end
    end in
  let content state id = Option.value (Int_map.find_opt id state.contents) ~default:nothing in
  let need state ~loc ~use h =
    let one id path ty = match missing p (content state id) path ty with
      | None -> ()
      | Some part ->
          if id < 0 then begin
            let n = -1 - id in
            let known = Option.value (Int_map.find_opt n !summary.needs)
                ~default:Path_map.empty in
            if not (Path_map.mem path known) then
              summary := { !summary with needs = Int_map.add n
                (Path_map.add path { path_ty = ty; at = loc } known) !summary.needs }
          end else
            report { loc; made = (Hashtbl.find defs id : instr).loc; use; part } in
    Ints.iter (fun id -> one id [] (Hashtbl.find record_of id)) h.owners;
    List.iter (fun r -> one r.storage r.path r.ty) h.refs in
  let set state id path =
    if Ints.mem id state.many then state
    else { state with contents = Int_map.add id (write path (content state id)) state.contents } in
  (* All that a pointer points to is written. *)
  let set_behind state h = match h with
    | { refs = [{ storage; path; exact = true; _ }]; owners } when Ints.is_empty owners ->
        set state storage path
    | _ -> state in
  let set_slot state h = match h with
    | { refs = []; owners } when Ints.cardinal owners = 1 -> set state (Ints.choose owners) []
    | _ -> state in

  (* Where a place behind a pointer is, and the counter that selects its last
     element. *)
  let behind state (place : place) = match place.root with
    | Local _ | Global _ -> ([], None)
    | Pointee o ->
        let counter = function
          | Value v -> Int_map.find_opt v state.counting.reads
          | Const _ -> None in
        let step (refs, _) = function
          | Under _ -> (refs, None)
          | Field { owner; field } ->
              (List.map (fun r -> match Option.bind (Hashtbl.find_opt p.structs owner)
                  (List.assoc_opt field) with
                | Some ty when r.exact -> { r with path = r.path @ [Named field]; ty }
                | _ -> { r with exact = false }) refs, None)
          | Index { index; _ } ->
              let by_counter = if List.for_all (fun r -> r.exact) refs then counter index else None in
              (List.map (fun r -> match index, Ir_lower.shape r.ty with
                | Const (Int n, _), TypeArray (ty, _) when r.exact ->
                    { r with path = r.path @ [At n]; ty }
                | _ -> { r with exact = false }) refs, by_counter)
          | Case _ | View_as _ -> (List.map (fun r -> { r with exact = false }) refs, None) in
        List.fold_left step ((held o).refs, None) place.path in
  let place_held state (place : place) = match place.root with
    | Local id -> Option.value (Int_map.find_opt id state.locals) ~default:no_storage
    | Global _ -> no_storage
    | Pointee _ -> { no_storage with refs = fst (behind state place) } in
  let read state loc use (place : place) = match place.root with
    | Pointee _ -> need state ~loc ~use (place_held state place)
    | Local _ | Global _ -> () in

  (* A value goes into a place. What is stored where this function cannot
     follow it has to be initialized. *)
  let store state (i : instr) (place : place) o =
    let h = held o in
    match place.root with
    | Local id ->
        (match (Hashtbl.find locals id : local).kind with
         | Param Borrowed_mut -> need state ~loc:i.loc ~use:"stored here" h
         | Param _ | Binding | Slot -> ());
        let h = if place.path = [] then h
          else both h (Option.value (Int_map.find_opt id state.locals) ~default:no_storage) in
        let state = { state with locals = if h = no_storage then Int_map.remove id state.locals
          else Int_map.add id h state.locals } in
        if place.path <> [] then state else
        let c = state.counting in
        let counting = match o with
          | Const (Int 0L, _) when Ints.mem id counters ->
              let c = forget_counter id c in { c with zero = Ints.add id c.zero }
          | Value v when Ints.mem id counters && Int_map.find_opt v c.steps = Some id ->
              step_counter id c
          | _ when Ints.mem id counters -> forget_counter id c
          | Value v when Int_map.mem v c.reads ->
              { c with copies = Int_map.add id (Int_map.find v c.reads) c.copies }
          | _ -> if Int_map.mem id c.copies then { c with copies = Int_map.remove id c.copies }
                 else c in
        { state with counting }
    | Global _ -> need state ~loc:i.loc ~use:"stored here" h; state
    | Pointee _ ->
        need state ~loc:i.loc ~use:"stored here" h;
        let refs, counter = behind state place in
        (match refs, counter with
         | [{ storage; path; exact = false; _ }], Some c when not (Ints.mem storage state.many) ->
             { state with counting = { state.counting with
                 next = Counted.add (c, (storage, path)) state.counting.next } }
         | _ -> set_behind state { no_storage with refs }) in

  (* New storage from this instruction, which may have made one before. *)
  let fresh state (i : instr) content =
    note_storage i.id i.ty;
    let again = Int_map.exists (fun _ h -> Ints.mem i.id h.owners) state.locals in
    let c = state.counting in
    let others = Counted.filter (fun (_, (id, _)) -> id <> i.id) in
    { state with contents = Int_map.add i.id
        (if again then meet content (Option.value (Int_map.find_opt i.id state.contents)
           ~default:content) else content) state.contents;
      many = if again || Option.fold ~none:0 ~some:(slots_in p) i.ty > 1 then Ints.add i.id state.many
        else state.many;
      counting = if Counted.is_empty c.upto && Counted.is_empty c.next then c
        else { c with upto = others c.upto; next = others c.next } } in
  let owner id = { no_storage with owners = Ints.singleton id } in
  let need_all state ~loc ~use os = List.iter (fun o -> need state ~loc ~use (held o)) os in

  let call state (i : instr) key arguments =
    let callee = Hashtbl.find_opt p.functions key in
    let name = Ir_ownership.source_name key in
    let passed = Printf.sprintf "passed to '%s' here" name in
    let summary = Option.value (Hashtbl.find_opt p.summaries key) ~default:no_summary in
    let params = Option.fold ~none:[] ~some:params_of callee in
    let state = List.fold_left (fun state (n, o) ->
      let h = held o in
      if h = no_storage then state else
      match List.nth_opt params n, callee with
      | Some (param : local), Some _ when slots_in p param.local_ty > 0 ->
          Option.iter (Path_map.iter (fun path { path_ty; at } ->
            let use = Printf.sprintf "passed to '%s' here, which reads it (%s)" name
                (Ir_lower.seen_from i.loc at) in
            need state ~loc:i.loc ~use { no_storage with refs =
              List.map (fun storage -> { storage; path; exact = true;
                ty = if path = [] then Hashtbl.find record_of storage else path_ty })
                (Ints.elements h.owners) }))
            (Int_map.find_opt n summary.needs);
          if Int_map.find_opt n summary.sets = Some true then set_slot state h else state
      | Some param, Some callee
        when Init_state.param_qual callee.def_loc param.name = Some Init_state.Uninit ->
          (* An output parameter: whole at the return unless a contract says
             something else. *)
          if Init_state.contracts_of callee.def_loc = [] then set_behind state h else state
      | _ -> need state ~loc:i.loc ~use:passed h; state)
      state (List.mapi (fun n o -> (n, o)) arguments) in
    let passes = Ints.fold (fun n h -> match List.nth_opt arguments n with
      | Some o -> both h { (held o) with refs = [] } | None -> h) summary.passes no_storage in
    let state, given = match summary.gives, i.ty with
      | Some content, Some _ -> (fresh state i content, owner i.id)
      | _ -> (state, no_storage) in
    give i (both passes given); state in

  let step state (i : instr) =
    let loc = i.loc in
    let all_of os = List.fold_left (fun h o -> both h (held o)) no_storage os in
    match i.op with
    | Storage_live id | Storage_dead id ->
        { state with locals = Int_map.remove id state.locals;
          counting = if Ints.mem id counters then forget_counter id state.counting
            else if Int_map.mem id state.counting.copies then
              { state.counting with copies = Int_map.remove id state.counting.copies }
            else state.counting }
    | Load (place, _, use) ->
        read state loc "read here" place;
        (match place.root with
         | Local id ->
             give i (place_held state place);
             let c = state.counting in
             let counter = if place.path <> [] then None
               else if Ints.mem id counters then Some id else Int_map.find_opt id c.copies in
             let state = match counter with
               | Some n -> { state with counting = { c with reads = Int_map.add i.id n c.reads } }
               | None -> state in
             if use = Move && List.for_all (function Case _ | Under _ -> true | _ -> false) place.path
             then { state with locals = Int_map.remove id state.locals } else state
         | Global _ | Pointee _ -> state)
    | Store (place, _, o) -> store state i place o
    | Borrow (_, _, place) -> give i (place_held state place); state
    | Subslice { base; lo; hi; _ } ->
        let whole r = match lo, hi, Ir_lower.shape r.ty with
          | Const (Int 0L, _), Const (Int n, _), TypeArray (_, m) -> n = Int64.of_int m
          | _ -> false in
        let h = place_held state base in
        give i { h with refs = List.map (fun r ->
          if whole r then r else { r with exact = false }) h.refs };
        state
    | Discriminant place -> read state loc "read here" place; state
    | Exchange (place, o) ->
        read state loc "read here" place;
        give i (place_held state place);
        store state i place o
    | Convert { operand; _ } ->
        let h = held operand in
        (match i.ty with
         | Some t when h.refs <> [] && not (has_pointer p t) ->
             need state ~loc ~use:"made into a number here" { h with owners = Ints.empty }
         | _ -> ());
        (* The same memory as another type: a write of that type may be less. *)
        let same r = match Option.map Ir_lower.shape i.ty, Ir_lower.shape r.ty with
          | Some (TypeSlice (t, _, _)), TypeArray (u, _) -> Ir_lower.bare t = Ir_lower.bare u
          | Some t, u -> (match Ir_lower.pointee t with
              | Some t -> Ir_lower.bare t = Ir_lower.bare u | None -> true)
          | None, _ -> false in
        give i { h with refs = List.map (fun r ->
          if same r then r else { r with exact = false }) h.refs };
        state
    | Aggregate (_, os) | Mint (_, os) -> give i (all_of os); state
    | Component (o, _) -> give i (held o); state
    | Zero_range o | Assume_init o -> set_behind state (held o)
    | Copy_range { source; _ } -> need_all state ~loc ~use:"copied here" [source]; state
    | Atomic_op { spec = { operation = Store; _ }; address; operands } ->
        need_all state ~loc ~use:"stored here" operands;
        set_behind state (held address)
    | Binary { operator = Add; left = Value v; right = Const (Int 1L, _); _ }
      when Int_map.mem v state.counting.reads ->
        let c = state.counting in
        { state with counting = { c with steps = Int_map.add i.id (Int_map.find v c.reads) c.steps } }
    | Pool { spec; arguments; body; _ } ->
        let h = all_of arguments in
        let whole use = need state ~loc ~use h in
        (match spec.action with
         | Allocate ->
             let state = fresh state i nothing in
             give i (owner i.id); state
         | Zero -> set_slot state h
         | Element _ ->
             let ty = Option.value (Option.bind i.ty Ir_lower.pointee) ~default:Ast.TypeVoid in
             give i { no_storage with refs = List.map (fun storage ->
               { storage; path = []; ty; exact = true }) (Ints.elements h.owners) };
             state
         | Adopt -> give i { h with refs = [] }; state
         | Store -> whole "given to the pool here"; state
         | Query | Free | Give_up -> state
         | _ -> whole (Printf.sprintf "passed to '%s' here" (Ir_ownership.source_name body)); state)
    | Call { callee = Direct key; arguments; _ } -> call state i key arguments
    | Call { callee = Extern _ | Indirect _; arguments; _ } ->
        need_all state ~loc ~use:"passed to a call here" arguments;
        (match i.ty, i.op with
         | Some t, Call { callee = Indirect _; _ } when slots_in p t > 0 ->
             let state = fresh state i nothing in give i (owner i.id); state
         | _ -> state)
    (* Nothing here looks at what a pointer points to, or the instruction that
       follows does and names the pointer again. *)
    | Activate _ | Consume _ | Expect_case _ | Length _ | Binary _ | Bitnot _ | Compute _
    | Cpu_begin _ | Cpu_end _ | Fence _ | Cpu_event _ -> state
    | Slice_equal _ | Machine _ | Atomic_op _ | Protocol _ | Publish _ | Dma _ | Io_span _ ->
        need_all state ~loc ~use:"read here" (op_operands i.op); state in

  let leave state (b : block) = match b.term with
    | Return o ->
        let h = Option.fold ~none:no_storage ~some:held o in
        need state ~loc:b.term_loc ~use:"returned by reference here" { h with owners = Ints.empty };
        let whole id = missing p (content state id) [] (Hashtbl.find record_of id) = None in
        let s = !summary in
        let s = { s with sets = Int_map.mapi (fun n set -> set && whole (-1 - n)) s.sets } in
        summary := Ints.fold (fun id s ->
          if id < 0 then { s with passes = Ints.add (-1 - id) s.passes }
          else if whole id then s
          else { s with gives = Some (match s.gives with
            | None -> content state id | Some old -> meet old (content state id)) })
          h.owners s
    | Goto _ | Branch _ | Switch _ | Unreachable -> () in
  (* Where `i < n` is false, all elements below [n] are written. The first look
     at a loop has a counter of zero, and does not leave it: this way must not
     be joined, for it says that nothing is written. *)
  let after_loop state (b : block) target = match b.term with
    | Branch (Value v, yes, no) when target = no && yes <> no ->
        (match Hashtbl.find_opt defs v with
         | Some { op = Binary { operator = Lt; left = Value left; right = Const (Int n, _); _ }; _ } ->
             (match Int_map.find_opt left state.counting.reads with
              | None -> Some state
              | Some c when Ints.mem c state.counting.zero && n > 0L -> None
              | Some c -> Some (Counted.fold (fun (x, (id, path)) state ->
                  let rec type_at t = function
                    | [] -> Some t
                    | step :: rest -> Option.bind (Option.bind (parts p t) (List.assoc_opt step))
                        (fun t -> type_at t rest) in
                  match type_at (Hashtbl.find record_of id) path with
                  | Some t when x = c -> (match Ir_lower.shape t with
                      | TypeArray (_, m) when Int64.of_int m <= n -> set state id path
                      | _ -> state)
                  | _ -> state) state.counting.upto state))
         | _ -> Some state)
    | _ -> Some state in
  let incoming = Hashtbl.create 16 in
  (match f.blocks with
   | b :: _ -> Hashtbl.replace incoming b.label entry_state | [] -> ());
  changed := true;
  while !changed do
    changed := false;
    List.iter (fun (b : block) -> match Hashtbl.find_opt incoming b.label with
      | None -> ()
      | Some state ->
          let state = List.fold_left step state b.instrs in
          leave state b;
          List.iter (fun label ->
            match after_loop state b label, Hashtbl.find_opt incoming label with
            | None, _ -> ()
            | Some state, None -> Hashtbl.replace incoming label state; changed := true
            | Some state, Some old ->
                let now = join old state in
                if not (equal old now) then begin
                  Hashtbl.replace incoming label now; changed := true end)
            (successors b.term)) f.blocks
  done;
  !summary

(* ---- The program ---------------------------------------------------------- *)

let tables (program : Ir.program) =
  let table n = Hashtbl.create n in
  let p = { structs = table 256; variants = table 64; functions = table 1024;
            slots = table 256; pointers = table 256; summaries = table 64 } in
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace p.structs name fields
    | Variant { name; types; cases; _ } ->
        Hashtbl.replace p.variants name (types, List.filter_map snd cases)
    | Enum _ | View _ | Opaque _ -> ()) program.declarations;
  List.iter (fun (f : func) -> Hashtbl.replace p.functions f.key f) program.functions;
  p

let handles_slots p (f : func) =
  slots_in p f.ret > 0
  || List.exists (fun (l : local) -> slots_in p l.local_ty > 0) f.locals
  || List.exists (fun (b : block) -> List.exists (fun (i : instr) -> match i.op with
       | Pool { spec = { action = Allocate; _ }; _ } -> true
       | _ -> Option.fold ~none:false ~some:(fun t -> slots_in p t > 0) i.ty) b.instrs) f.blocks

let findings (program : Ir.program) =
  let p = tables program in
  let functions = List.filter (fun (f : func) ->
    f.blocks <> [] && Ir_ownership.is_written f && handles_slots p f) program.functions in
  (* A summary starts as what asks the least and gives the most, so that a
     recursive call says nothing of its own. *)
  List.iter (fun (f : func) -> Hashtbl.replace p.summaries f.key
    { no_summary with sets = List.fold_left (fun s n -> Int_map.add n true s) Int_map.empty
        (List.init (List.length (params_of f)) Fun.id) }) functions;
  let same a b = Int_map.equal (Path_map.equal (fun _ _ -> true)) a.needs b.needs
    && Int_map.for_all (fun n set -> Int_map.find_opt n b.sets = Some set) a.sets
    && Ints.equal a.passes b.passes
    && Option.equal same_content a.gives b.gives in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun (f : func) ->
      let old = Hashtbl.find p.summaries f.key in
      let now = analyse p f ~report:ignore in
      if not (same now old) then begin
        Hashtbl.replace p.summaries f.key now; changed := true end) functions
  done;
  let found = Hashtbl.create 8 in
  List.iter (fun (f : func) ->
    (* The values are complete only at the end, so the reports of the last
       look at each block are the ones that count; an earlier one can only
       have reported less. *)
    ignore (analyse p f ~report:(fun x -> Hashtbl.replace found (x.loc, x.made) x))) functions;
  List.sort compare (Hashtbl.fold (fun _ x acc -> x :: acc) found [])

let error x =
  let part = match x.part with
    | [] -> "it"
    | path -> "its field '" ^ String.concat "" (List.mapi (fun n step -> match step with
        | Named f -> if n = 0 then f else "." ^ f
        | At i -> Printf.sprintf "[%Ld]" i) path) ^ "'" in
  (x.loc, Printf.sprintf
    "the slot from %s is %s, but %s is not written on every path to here: a slot that is \
     handed out still holds what its last user left; zero it with region_slot_zero, or \
     write all of it first"
    (Ir_lower.seen_from x.loc x.made) x.use part)

let errors program = List.sort_uniq compare (List.map error (findings program))
