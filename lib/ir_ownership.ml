(* GitHub issue #2136, step 1: is every linear value consumed exactly once, and
   every affine one at most once, on every path? Computed on the common IR. It
   reports and rejects nothing: the ownership rules of lib/type_inf.ml still
   decide, and this list is compared with them (docs/OWNERSHIP_LIST.md).

   What is tracked is a part of a local that holds an owner: the local itself,
   or a field of it. A part is empty, full, or either, and the state is joined
   where paths meet. So a loop needs no rule of its own: its condition and its
   body are blocks like any other, and the state is computed until it is
   stable.

   A handle, the copyable name of an object that a call may destroy (GitHub
   issue #493), is tracked the same way: such a call empties it, unless the
   authority that vouches for it is still held. *)

open Ir

(* ---- Types -------------------------------------------------------------- *)

let is_borrow = function
  | Ast.TypeBorrow _ | TypeBorrowMut _ -> true
  | _ -> false

let rec is_must_use t = match Ir_lower.shape t with
  | TypeVariant (name, _, _) -> Hashtbl.mem Type_inf.must_use_variants name
  | TypeTuple ts -> List.exists is_must_use ts
  | _ -> false

(* Whether it must be consumed on every path. An affine value may be dropped. *)
let must_end t =
  not (is_borrow t) && (Type_inf.is_linear_type t || is_must_use t)

let owns t = must_end t || (not (is_borrow t) && Type_inf.is_affine_type t)

(* What can end the object that a handle names. *)
type handles = {
  ends : (string * string, unit) Hashtbl.t;   (* a handle type, a function *)
  kinds : string list;                        (* the types with such functions *)
  accessors : (string, unit) Hashtbl.t;       (* !{handle_of_witness} *)
}

type program = {
  handles : handles;
  places : Ir_places.program;
  stops : (string, unit) Hashtbl.t;   (* the functions declared kernel_stop *)
  structs : (string, (string * Ast.type_expr) list) Hashtbl.t;
  variants : (string, string list * (string * Ast.type_expr option) list) Hashtbl.t;
}

(* The parts of a value that hold an owner, as field names from the outside
   in. A struct that stores linear fields is discharged when all of them are
   taken; any other owner is a part itself. *)
let rec parts p t =
  let own = if owns t then [([], must_end t)] else [] in
  match if is_borrow t then None else Ir_lower.struct_name t with
  | None -> own
  | Some name ->
      let fields = Option.value (Hashtbl.find_opt p.structs name) ~default:[] in
      let inner = List.concat_map (fun (field, ty) ->
        List.map (fun (path, strict) -> (field :: path, strict)) (parts p ty)) fields in
      if List.exists snd inner then inner else own @ inner

(* Whether a case of a variant type carries an owner. *)
let case_owns p t case = match Ir_lower.shape t with
  | TypeVariant (name, _, args) ->
      (match Hashtbl.find_opt p.variants name with
       | None -> true
       | Some (types, cases) ->
           match List.assoc_opt case cases with
           | Some None | None -> false
           | Some (Some payload) ->
               owns (if List.compare_lengths types args = 0
                     then Generic_variant.substitute (List.combine types args) payload
                     else payload))
  | _ -> true

let case_names p t = match Ir_lower.shape t with
  | TypeVariant (name, _, _) ->
      List.map fst (Option.fold ~none:[] ~some:snd (Hashtbl.find_opt p.variants name))
  | _ -> []

(* A call through a pointer may end the object of any handle. *)
let handles_of (program : Ir.program) =
  let ends = Hashtbl.create 64 and accessors = Hashtbl.create 8 in
  let seeds = List.concat_map (fun (f : func) ->
    if List.mem Effect_rules.handle_of_witness_annotation f.effects then
      Hashtbl.replace accessors f.key ();
    List.filter_map (fun word -> Option.map (fun kind -> (kind, f.key))
      (Effect_rules.invalidation_annotation word)) f.effects) program.functions in
  let kinds = List.sort_uniq compare (List.map fst seeds) in
  if kinds <> [] then begin
    let callers = Hashtbl.create 1024 in
    let rec reach kind key =
      if not (Hashtbl.mem ends (kind, key)) then begin
        Hashtbl.replace ends (kind, key) ();
        List.iter (reach kind) (Hashtbl.find_all callers key) end in
    let indirect = ref [] in
    List.iter (fun (f : func) -> List.iter (fun b -> List.iter (fun (i : instr) ->
      match i.op with
      | Call { callee = Direct key; _ } | Pool { body = key; _ }
      | Protocol { body = key; _ } -> Hashtbl.add callers key f.key
      | Call { callee = Indirect _; _ } -> indirect := f.key :: !indirect
      | _ -> ()) b.instrs) f.blocks) program.functions;
    List.iter (fun (kind, key) -> reach kind key) seeds;
    List.iter (fun kind -> List.iter (reach kind) !indirect) kinds end;
  { ends; kinds; accessors }

(* ---- State -------------------------------------------------------------- *)

module Part = struct
  (* The local, and the fields. A value that is a handle is [value_part]. *)
  type t = int * string list
  let compare = compare
end
module Parts = Map.Make (Part)
let value_part id : Part.t = (-1 - id, [])

(* What can be true of a part, over all paths to here. *)
type status = {
  full : bool;
  moved : Ast.loc option;   (* it was moved out there, the first place found *)
  unset : bool;             (* it was never filled *)
  witness : Part.t list;
      (* a handle: the authority that keeps its object alive. It is the one
         that is held now; a new one in the same local is another. *)
}

let filled = { full = true; moved = None; unset = false; witness = [] }
let untouched = { filled with full = false; unset = true }
let emptied loc = { filled with full = false; moved = Some loc }

let join = Parts.union (fun _ a b -> Some {
  full = a.full || b.full;
  moved = (match a.moved, b.moved with
    | Some x, Some y -> Some (min x y) | None, m | m, None -> m);
  unset = a.unset || b.unset;
  witness = if a.witness = b.witness then a.witness else [] })

type form =
  | Used_after_move
  | Stale_handle              (* its object may be destroyed *)
  | Lent_value_moved          (* a `borrow` parameter is given away *)
  | Lost_overwritten
  | Lost_at_scope_end
  | Lost_at_return
  | Lost_result               (* a value that nothing takes *)
  | Held_without_return
      (* at a call that does not return and is no declared stop of the kernel *)
  | Held_in_endless_loop      (* no path leads from there to a return *)
  | Place_may_be_full         (* a put that claims to displace nothing *)

let form_text = function
  | Used_after_move -> "used after move"
  | Stale_handle -> "handle used after its object may be gone"
  | Lent_value_moved -> "borrowed value moved"
  | Lost_overwritten -> "lost: overwritten"
  | Lost_at_scope_end -> "lost: scope ends"
  | Lost_at_return -> "lost: return"
  | Lost_result -> "lost: result not used"
  | Held_without_return -> "held at a call that does not return"
  | Held_in_endless_loop -> "held in a loop without an exit"
  | Place_may_be_full -> "put into a place that may be full"

type finding = {
  func : string;
  form : form;
  certain : bool;             (* false: on some of the paths *)
  loc : Ast.loc;
  name : string;
  moved_at : Ast.loc option;
}

(* ---- One function ------------------------------------------------------- *)

(* A linear value may be ended only in the file that declares its type. A
   `sink` parameter elsewhere still has to give it to someone. *)
let rec ended_elsewhere (at : Ast.loc) t = match Ir_lower.shape t with
  | TypeTuple ts -> List.exists (ended_elsewhere at) ts
  | TypeIndexed (name, _) | TypeNamed name | TypeView (name, _)
  | TypeVariant (name, _, _) when Type_inf.is_linear_type t ->
      (match Hashtbl.find_opt Type_inf.type_decl_files name with
       | Some file -> not (Module_scope.visible ~decl_file:file at)
       | None -> false)
  | _ -> false

(* What holds at one point of a function. *)
type flow = { parts : status Parts.t; places : Ir_places.state }

let analyse p (f : func) ~report =
  let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
  let parts_of = Hashtbl.create 16 in
  let handle_kind t = match Ir_lower.shape t with
    | TypeNamed kind when List.mem kind p.handles.kinds -> Some kind
    | _ -> None in
  let kind_of = Hashtbl.create 16 in   (* of a handle's part *)
  List.iter (fun (l : local) ->
    Hashtbl.replace locals l.local_id l;
    Option.iter (Hashtbl.replace kind_of (l.local_id, [])) (handle_kind l.local_ty);
    let found = if handle_kind l.local_ty <> None then [([], false)]
      else parts p l.local_ty in
    if found <> [] then Hashtbl.replace parts_of l.local_id found) f.locals;
  List.iter (fun b -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i;
    Option.iter (Hashtbl.replace kind_of (value_part i.id))
      (Option.bind i.ty handle_kind)) b.instrs) f.blocks;
  let parts_of id = Option.value (Hashtbl.find_opt parts_of id) ~default:[] in

  let name_of (id, path) =
    let id = if id >= 0 then Some id
      else match Hashtbl.find_opt defs (-1 - id) with
        | Some { op = Load ({ root = Local id; _ }, _, _); _ } -> Some id
        | _ -> None in
    match id with
    | Some id -> String.concat "." ((Hashtbl.find locals id : local).name :: path)
    | None -> "a value" in
  let add form ~certain ?moved_at loc name =
    report { func = f.key; form; certain; loc; name; moved_at } in

  (* The tracked parts that a place covers, and whether the place is a whole
     part or something inside of one. *)
  let covered (place : place) = match place.root with
    | Global _ | Pointee _ -> []
    | Local id ->
        let rec fields = function
          | Field { field; _ } :: rest ->
              let path, exact = fields rest in (field :: path, exact)
          | Under _ :: rest -> fields rest
          | [] -> ([], true)
          (* A payload is all that its variant owns. *)
          | Case _ :: _ -> ([], true)
          | (Index _ | View_as _) :: _ -> ([], false) in
        let path, exact = fields place.path in
        let rec prefix a b = match a, b with
          | [], _ -> true | x :: a, y :: b -> x = y && prefix a b | _ -> false in
        let all = parts_of id in
        let found = List.filter_map (fun (part, strict) ->
          if prefix path part then Some ((id, part), strict, exact)
          else if prefix part path then Some ((id, part), strict, false)
          else None) all in
        (* An ordinary field belongs to its holder, which is not to be used
           while one of its owners is out. *)
        let rec holder path = match List.rev path with
          | [] -> []
          | _ :: rest ->
              let path = List.rev rest in
              match List.filter (fun (part, _) -> prefix path part) all with
              | [] -> holder path
              | parts -> List.map (fun (part, strict) -> ((id, part), strict, false)) parts in
        if found = [] then holder path else found in

  let use loc state key = match Parts.find_opt key state with
    | Some ({ moved = Some at; _ } as s) ->
        add (if Hashtbl.mem kind_of key then Stale_handle else Used_after_move)
          ~certain:(not s.full) ~moved_at:at loc (name_of key)
    | _ -> () in
  let read loc state place =
    List.iter (fun (key, _, _) -> use loc state key) (covered place) in
  let lose form loc state keep =
    Parts.iter (fun ((id, _) as key) s ->
      if s.full && id >= 0 then match keep id with
        | Some parts when List.exists (fun (part, strict) ->
            strict && (id, part) = key) parts ->
            add form ~certain:(s.moved = None && not s.unset)
              ?moved_at:s.moved loc (name_of key)
        | _ -> ()) state in
  let is_lent id = match (Hashtbl.find locals id : local).kind with
    | Param (Borrowed | Borrowed_mut) -> true | _ -> false in
  (* What the function has to consume before it returns. *)
  let owed id =
    let l : local = Hashtbl.find locals id in
    match l.kind with
    | Param (Borrowed | Borrowed_mut) -> None
    | Param Sunk ->
        let stored = List.exists (fun (part, _) -> part <> []) (parts_of id) in
        if stored || ended_elsewhere f.def_loc l.local_ty then Some (parts_of id) else None
    | Param Owned | Binding | Slot -> Some (parts_of id) in

  (* An authority left its local, so the handles that it vouches for are on
     their own. What is stored there later is another authority (#1779). *)
  let unvouch key state =
    if p.handles.kinds = [] then state
    else Parts.map (fun s ->
      if List.mem key s.witness then { s with witness = [] } else s) state in
  let event loc state = function
    | Ir_events.Reads place -> read loc state place; state
    | Moves_out place ->
        read loc state place;
        List.fold_left (fun state ((id, _) as key, _, exact) ->
          if not exact then state else begin
            if is_lent id then
              add Lent_value_moved ~certain:true loc (name_of key);
            unvouch key (Parts.add key (emptied loc) state) end) state (covered place)
    | Writes place ->
        let parts = covered place in
        (* A store into a part, not over it, uses it. *)
        if not (List.exists (fun (_, _, exact) -> exact) parts) then
          read loc state place;
        List.fold_left (fun state (key, strict, exact) ->
          if not exact then state else begin
            (match Parts.find_opt key state with
             | Some s when s.full && strict ->
                 add Lost_overwritten ~certain:(s.moved = None && not s.unset)
                   ?moved_at:s.moved loc (name_of key)
             | _ -> ());
            unvouch key (Parts.add key filled state) end) state parts
    | Starts id ->
        List.fold_left (fun state (part, _) ->
          Parts.add (id, part) untouched state) state (parts_of id)
    | Stops id ->
        lose Lost_at_scope_end loc state
          (fun other -> if other = id then Some (parts_of id) else None);
        let state = List.fold_left (fun state (part, _) ->
          unvouch (id, part) state) state (parts_of id) in
        Parts.filter (fun (other, _) _ -> other <> id) state
    | Takes (Value id) ->
        (* A handle that an earlier operand read is used here; so is one
           whose address it took. *)
        use loc state (value_part id);
        (match Hashtbl.find_opt defs id with
         | Some { op = Borrow (_, _, { root = Local l; path; _ }); _ }
           when Hashtbl.mem kind_of (l, []) && path = [] -> use loc state (l, [])
         | _ -> ());
        state
    | Takes _ -> state in
  (* After its operands are used, a call may destroy objects. *)
  let destroy loc state op =
    let ends kind = match op with
      | Call { callee = Direct key; _ } | Pool { body = key; _ }
      | Protocol { body = key; _ } -> Hashtbl.mem p.handles.ends (kind, key)
      | Call { callee = Indirect _; _ } -> true
      | _ -> false in
    if not (List.exists ends p.handles.kinds) then state
    else Parts.mapi (fun key s -> match Hashtbl.find_opt kind_of key with
      | Some kind when s.full && ends kind
          && not (s.witness <> [] && List.for_all (fun w ->
               match Parts.find_opt w state with
               | Some w -> w.full && w.moved = None && not w.unset
               | None -> false) s.witness) -> { (emptied loc) with witness = [] }
      | _ -> s) state in
  (* The handle that an instruction gives, or puts into a local. *)
  let name_handle state (i : instr) =
    let from_value v = match v with
      | Value id -> Option.value (Parts.find_opt (value_part id) state) ~default:filled
      | _ -> filled in
    let state = match i.op with
      | Store ({ root = Local id; path = []; _ }, _, v) when Hashtbl.mem kind_of (id, []) ->
          Parts.add (id, []) (from_value v) state
      (* Another handle may be written through the address. *)
      | Borrow ((Exclusive | Raw), _, { root = Local id; _ })
        when Hashtbl.mem kind_of (id, []) ->
          Parts.update (id, []) (Option.map (fun s -> { s with witness = [] })) state
      | _ -> state in
    if not (Hashtbl.mem kind_of (value_part i.id)) then state
    else Parts.add (value_part i.id) (match i.op with
      | Load ({ root = Local id; path = []; _ }, _, _) ->
          let s = Option.value (Parts.find_opt (id, []) state) ~default:filled in
          (* A stale one is reported where it is read, once. *)
          if s.moved = None then s else filled
      | Call { callee = Direct key; arguments; _ } when Hashtbl.mem p.handles.accessors key ->
          { filled with witness = List.concat_map (function
              | Value id -> (match Hashtbl.find_opt defs id with
                  | Some { op = (Borrow (_, _, place) | Load (place, _, _)); _ } ->
                      List.map (fun (key, _, _) -> key) (covered place)
                  | _ -> [])
              | _ -> []) arguments }
      | _ -> filled) state in
  let step state (i : instr) =
    (* The IR loads a must_use value, or a struct with an owner in it, as a
       copy. For the owner that is a move. A copy of a linear pointer is only
       the address that the next access goes through. *)
    let events = match i.op with
      | Load (place, _, Copy) when parts p place.place_ty <> []
            && handle_kind place.place_ty = None
            && not (Type_inf.is_linear_type place.place_ty
                    || Type_inf.is_affine_type place.place_ty) ->
          List.map (function
            | Ir_events.Reads place -> Ir_events.Moves_out place
            | e -> e) (Ir_events.of_op i.op)
      | op -> Ir_events.of_op op in
    let state = List.fold_left (event i.loc) state events in
    if p.handles.kinds = [] then state
    else name_handle (destroy i.loc state i.op) i in

  (* The case that a match found says what is left in its subject. Without an
     owner in it, nothing is; what else the case holds can still be read. *)
  let along state (b : block) target = match b.term with
    | Switch { on = Value id; cases; default } ->
        (match Hashtbl.find_opt defs id with
         | Some { op = Discriminant place; _ } ->
             let named = List.concat_map (fun (labels, block) ->
               List.filter_map (function
                 | Case_name (_, case) -> Some (case, block)
                 | Case_int _ -> None) labels) cases in
             let all = case_names p place.place_ty in
             let here = List.filter_map (fun (case, block) ->
               if block = target then Some case else None) named
               @ (if default = Some target then
                    List.filter (fun c -> not (List.mem_assoc c named)) all
                  else []) in
             if here = [] || List.exists (case_owns p place.place_ty) here then state
             else List.fold_left (fun state (key, _, exact) ->
               if exact then Parts.add key untouched state else state)
               state (covered place)
         | _ -> state)
    | _ -> state in

  let places = Ir_places.context p.places f in
  let step flow (i : instr) =
    let known = match places with
      | None -> flow.places
      | Some ctx ->
          (match i.op with
           | Expect_case { value = Value id as o; _ } ->
               (match Ir_places.displaced flow.places o, Hashtbl.find_opt defs id with
                | Unknown ended, Some { op = Exchange (place, _); _ } ->
                    add Place_may_be_full ~certain:false ?moved_at:ended i.loc
                      (Ir_places.text ctx locals place)
                | _ -> ())
           | _ -> ());
          Ir_places.step ctx flow.places i in
    { parts = step flow.parts i; places = known } in
  let join a b = { parts = join a.parts b.parts; places = Ir_places.join a.places b.places } in
  let same a b = Parts.equal (=) a.parts b.parts && Ir_places.equal a.places b.places in
  let blocks = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace blocks b.label b) f.blocks;
  let incoming = Hashtbl.create 16 and pending = Queue.create () in
  let entry = (List.hd f.blocks).label in
  Hashtbl.replace incoming entry { places = Ir_places.start; parts =
    (List.fold_left (fun state (l : local) -> match l.kind with
      | Param _ -> List.fold_left (fun state (part, _) ->
          Parts.add (l.local_id, part) filled state) state (parts_of l.local_id)
      | Binding | Slot -> state) Parts.empty f.locals) };
  Queue.add entry pending;
  (* The state only grows, over the parts of the function's locals; what is
     known of places only shrinks. *)
  while not (Queue.is_empty pending) do
    let b = Hashtbl.find blocks (Queue.pop pending) in
    let state = List.fold_left step (Hashtbl.find incoming b.label) b.instrs in
    List.iter (fun target ->
      let state = { state with parts = along state.parts b target } in
      let next = match Hashtbl.find_opt incoming target with
        | None -> state | Some old -> join old state in
      if Option.fold ~none:true ~some:(fun old -> not (same old next))
           (Hashtbl.find_opt incoming target) then begin
        Hashtbl.replace incoming target next; Queue.add target pending end)
      (List.sort_uniq compare (successors b.term))
  done;
  (incoming, step, lose, owed, add)

(* Values that no instruction takes. Every use of an unnamed owner is in the
   expression that made it, so whether one exists does not depend on a path. *)
let unused reached (f : func) add =
  let taken = Hashtbl.create 64 in
  let note = List.iter (function
    | Ir_events.Takes (Value id) -> Hashtbl.replace taken id () | _ -> ()) in
  List.iter (fun (b : block) ->
    List.iter (fun (i : instr) -> note (Ir_events.of_op i.op)) b.instrs;
    note (Ir_events.of_term b.term)) f.blocks;
  List.iter (fun (b : block) -> if Hashtbl.mem reached b.label then
    List.iter (fun (i : instr) -> match i.ty with
      | Some t when must_end t && not (Hashtbl.mem taken i.id) ->
          add Lost_result ~certain:true ?moved_at:None i.loc (Ir.type_text t)
      | _ -> ()) b.instrs) f.blocks

(* The blocks where a path comes into a loop that no path leaves. *)
let endless_entries (f : func) reached =
  let blocks = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace blocks b.label b) f.blocks;
  let after label =
    let seen = Hashtbl.create 16 in
    let rec visit label = List.iter (fun next ->
      if not (Hashtbl.mem seen next) then begin
        Hashtbl.replace seen next (); visit next end)
      (successors (Hashtbl.find blocks label).term) in
    visit label; seen in
  let endless = List.filter_map (fun (b : block) ->
    let seen = after b.label in
    let leaves label = match (Hashtbl.find blocks label).term with
      | Return _ | Unreachable -> true | _ -> false in
    if Hashtbl.mem reached b.label && Hashtbl.mem seen b.label
       && not (Hashtbl.fold (fun label () acc -> acc || leaves label) seen false)
    then Some (b, seen) else None) f.blocks in
  List.filter_map (fun ((b : block), seen) ->
    let from_outside = List.exists (fun (a : block) ->
      Hashtbl.mem reached a.label && List.mem b.label (successors a.term)
      && not (Hashtbl.mem seen a.label)) f.blocks in
    if from_outside || b == List.hd f.blocks then Some b else None) endless

(* ---- The program -------------------------------------------------------- *)

(* Whether the block ends in a call of a declared stop of the kernel. *)
let is_stop p (b : block) = match List.rev b.instrs with
  | { op = Call { callee = Direct key | Extern key; _ }; _ } :: _ -> Hashtbl.mem p.stops key
  | _ -> false

(* The bodies that the compiler writes for regions, pools and protocols are
   part of the operations; the instructions say what those do. *)
let is_written (f : func) =
  let file = Ast.source_file_of_loc f.def_loc in
  not (Ir_lower.is_generated file)

let findings (program : Ir.program) =
  let p = { handles = handles_of program; places = Ir_places.program_of program; stops = Hashtbl.create 8; structs = Hashtbl.create 256; variants = Hashtbl.create 64 } in
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace p.structs name fields
    | Variant { name; types; cases; _ } -> Hashtbl.replace p.variants name (types, cases)
    | Enum _ | View _ | Opaque _ -> ()) program.declarations;
  let note_stop key effects =
    if List.mem "kernel_stop" effects then Hashtbl.replace p.stops key () in
  List.iter (fun (f : func) -> note_stop f.key f.effects) program.functions;
  List.iter (function
    | External_function { name; effects; _ } -> note_stop name effects
    | External_symbol _ -> ()) program.externals;
  let found = Hashtbl.create 64 in
  List.iter (fun (f : func) -> if f.blocks <> [] && is_written f then begin
    let reporting = ref false in
    let report x = if !reporting then Hashtbl.replace found x () in
    let incoming, step, lose, owed, add = analyse p f ~report in
    reporting := true;
    List.iter (fun (b : block) -> match Hashtbl.find_opt incoming b.label with
      | None -> ()
      | Some state ->
          let state = (List.fold_left step state b.instrs).parts in
          match b.term with
          | Return _ -> lose Lost_at_return b.term_loc state owed
          (* Nobody needs the value after a stop of the kernel (#2136). *)
          | Unreachable when is_stop p b -> ()
          | Unreachable -> lose Held_without_return b.term_loc state owed
          | Goto _ | Branch _ | Switch _ -> ()) f.blocks;
    List.iter (fun (b : block) ->
      lose Held_in_endless_loop b.term_loc (Hashtbl.find incoming b.label).parts owed)
      (endless_entries f incoming);
    unused incoming f add end) program.functions;
  List.sort compare (Hashtbl.fold (fun x () acc -> x :: acc) found [])

let write file program =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  Out_channel.with_open_bin file (fun out ->
    output_string out "form\tpaths\tat\tvalue\tmoved\tfunction\n";
    List.iter (fun x ->
      Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\n" (form_text x.form)
        (if x.certain then "all" else "some") (at x.loc) x.name
        (Option.fold ~none:"-" ~some:at x.moved_at) x.func) (findings program))
