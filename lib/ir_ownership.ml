(* GitHub issue #2136: is every linear value consumed exactly once, and
   every affine one at most once, on every path? Computed on the common IR.
   Each finding is an error of the compiler (lib/ir_check.ml); the list of them
   can be written to a file (docs/OWNERSHIP_LIST.md). The rules for values
   derived from an owner are in check_affine_func, lib/type_inf.ml.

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

(* Whether it must be consumed on every path. An affine value may be dropped. *)
let must_end t =
  not (is_borrow t) && (Type_inf.is_linear_type t || Ir_lower.is_must_use t)

let owns t = must_end t || (not (is_borrow t) && Type_inf.is_affine_type t)

(* How a function can end an object: it is declared to, it calls through a
   pointer, or it calls a function that can. *)
type cause = Declared | Through_pointer | Calls of string

(* What can end the object that a handle names. *)
type handles = {
  ends : (string * string, cause) Hashtbl.t;  (* a handle type, a function *)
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

(* ---- Places and parts, for every analysis of owners ---------------------- *)

(* The tracked parts that a place covers, and whether the place is a whole
   part or something inside of one. [parts_of] gives the parts of a local. *)
let covered parts_of (place : place) = match place.root with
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
      if found = [] then holder path else found

let handle_kind p t = match Ir_lower.shape t with
  | TypeNamed kind when List.mem kind p.handles.kinds -> Some kind
  | _ -> None

(* The IR loads a must_use value, or a struct with an owner in it, as a copy.
   For the owner that is a move. A copy of a linear pointer is only the address
   that the next access goes through. *)
let owner_leaves p = function
  | Load (_, _, Move) -> true
  | Load (place, _, Copy) -> parts p place.place_ty <> []
      && handle_kind p place.place_ty = None
      && not (Type_inf.is_linear_type place.place_ty
              || Type_inf.is_affine_type place.place_ty)
  | _ -> false

let events p op = match op with
  | Load (_, _, Copy) when owner_leaves p op ->
      List.map (function
        | Ir_events.Reads place -> Ir_events.Moves_out place
        | e -> e) (Ir_events.of_op op)
  | op -> Ir_events.of_op op

(* The subject of a match whose case, on the way to [target], has no owner in
   it: nothing is left there, though what else the case holds can be read. *)
let emptied_subject p defs (b : block) target = match b.term with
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
           if here = [] || List.exists (case_owns p place.place_ty) here then None
           else Some place
       | _ -> None)
  | _ -> None

(* A call through a pointer may end the object of any handle. *)
let handles_of (program : Ir.program) =
  let ends = Hashtbl.create 64 and accessors = Hashtbl.create 8 in
  let seeds_of key effects = List.filter_map (fun word ->
    Option.map (fun kind -> (kind, key)) (Effect_rules.invalidation_annotation word)) effects in
  let seeds = List.concat_map (fun (f : func) ->
    if List.mem Effect_rules.handle_of_witness_annotation f.effects then
      Hashtbl.replace accessors f.key ();
    seeds_of f.key f.effects) program.functions
    @ List.concat_map (function
      | External_function { name; effects; _ } -> seeds_of name effects
      | External_symbol _ -> []) program.externals in
  let kinds = List.sort_uniq compare (List.map fst seeds) in
  if kinds <> [] then begin
    let callers = Hashtbl.create 1024 and indirect = ref [] in
    List.iter (fun (f : func) -> List.iter (fun b -> List.iter (fun (i : instr) ->
      match i.op with
      | Call { callee = Direct key | Extern key; _ } | Pool { body = key; _ }
      | Protocol { body = key; _ } -> Hashtbl.add callers key f.key
      | Call { callee = Indirect _; _ } -> indirect := f.key :: !indirect
      | _ -> ()) b.instrs) f.blocks) program.functions;
    (* Breadth first, so an error names a shortest chain of calls. *)
    let pending = Queue.create () in
    let reach cause (kind, key) =
      if not (Hashtbl.mem ends (kind, key)) then begin
        Hashtbl.replace ends (kind, key) cause; Queue.add (kind, key) pending end in
    let spread () = while not (Queue.is_empty pending) do
      let kind, key = Queue.pop pending in
      List.iter (fun caller -> reach (Calls key) (kind, caller))
        (List.sort_uniq compare (Hashtbl.find_all callers key)) done in
    List.iter (reach Declared) seeds; spread ();
    List.iter (fun kind -> List.iter (fun key -> reach Through_pointer (kind, key)) !indirect)
      kinds;
    spread () end;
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
  | Moved_out_of_memory       (* read from a place that nothing here follows *)
  | Array_lent_twice          (* to a callee that lends an element of it *)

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
  | Moved_out_of_memory -> "moved out of memory"
  | Array_lent_twice -> "one array lent twice"

type finding = {
  func : string;
  form : form;
  certain : bool;             (* false: on some of the paths *)
  loc : Ast.loc;
  name : string;
  moved_at : Ast.loc option;
  error : Ast.loc * string;   (* as the compiler reports it *)
}

(* A function as the program spells it: an overload's key adds its types. *)
let source_name key =
  if not (String.starts_with ~prefix:"_TK_" key) then key
  else match Text_search.find_sub key 5 "__" with
    | -1 -> key | i -> String.sub key 4 (i - 4)

(* ---- One function ------------------------------------------------------- *)

(* A linear value may be ended only in the file that declares its type. A
   `sink` parameter elsewhere still has to give it to someone. *)
let rec ended_elsewhere (at : Ast.loc) t = match Ir_lower.shape t with
  | TypeTuple ts -> List.find_map (ended_elsewhere at) ts
  | TypeIndexed (name, _) | TypeNamed name | TypeView (name, _)
  | TypeVariant (name, _, _) when Type_inf.is_linear_type t ->
      (match Hashtbl.find_opt Type_inf.type_decl_files name with
       | Some file when not (Module_scope.visible ~decl_file:file at) -> Some (name, file)
       | _ -> None)
  | _ -> None

(* What holds at one point of a function. *)
type flow = { parts : status Parts.t; places : Ir_places.state }

let analyse p (f : func) ~report =
  let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
  let parts_of = Hashtbl.create 16 in
  let handle_kind = handle_kind p in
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
    | Some id ->
        (* A second local of one name has a number: `t%2`. *)
        let name = (Hashtbl.find locals id : local).name in
        String.concat "." (List.hd (String.split_on_char '%' name) :: path)
    | None -> "a value" in
  let add form ~certain ?moved_at loc name error =
    report { func = f.key; form; certain; loc; name; moved_at; error } in

  (* ---- The words of the errors ---- *)
  let kind_of_part ((id, path) as key) = match path with
    | [] -> (match Hashtbl.find_opt locals id with
        | Some (l : local) -> Ir_lower.kind_word l.local_ty | None -> "affine")
    | _ -> if List.mem (path, true) (parts_of id) && id = fst key then "linear" else "affine" in
  let where loc = function
    | None -> ""
    | Some at when at = loc -> " here, in an earlier turn of a loop"
    | Some at -> " at " ^ Ir_lower.seen_from loc at in
  let on_some_path certain = if certain then "" else " on some path" in
  let holder name = match String.index_opt name '.' with
    | Some i -> String.sub name 0 i | None -> name in
  (* Whether the holder went away there, not only one of its fields. *)
  let gave_whole id at = List.exists (fun (b : block) ->
    List.exists (fun (i : instr) -> Some i.loc = at
      && List.exists (function
        | Ir_events.Moves_out { root = Local x; path = []; _ } -> x = id
        | _ -> false) (Ir_events.of_op i.op)) b.instrs) f.blocks in
  let moved_error ((id, path) as key) ~certain ~moved_at loc =
    let path = if gave_whole id moved_at then [] else path in
    let key = if path = [] then (id, []) else key in
    let name = name_of key in
    (loc, if path = []
     then Printf.sprintf "%s value '%s' was already consumed%s%s"
         (kind_of_part key) name (where loc moved_at) (on_some_path certain)
     else Printf.sprintf
         "'%s' was already taken out%s%s: put a value back with field_put before \
          it or '%s' is used" name (where loc moved_at) (on_some_path certain) (holder name)) in
  (* What made a value that nothing takes, for "result of". *)
  let rec result_error loc t = function
    | Some ({ op = Call { callee = Direct key | Extern key; _ } | Pool { body = key; _ }
             | Protocol { body = key; _ }; _ } : instr) ->
        let name = source_name key in
        (loc, if Ir_lower.kind_word t = "must-use" then Printf.sprintf
            "must-use result of '%s' must be handled, returned, or moved into a binding" name
         else Printf.sprintf
            "linear result of '%s' must be moved into an owning binding or consumer" name)
    | Some { op = Convert { operand = Value id; _ }; _ } ->
        result_error loc t (Hashtbl.find_opt defs id)
    | _ -> (loc, Printf.sprintf
        "%s value of type %s must be handled, returned, or moved into an owning \
         binding or consumer" (Ir_lower.kind_word t) (Ir.type_text t)) in
  let returns_at loc = loc <> f.def_loc && List.exists (fun (b : block) ->
    match b.term with Return _ -> b.term_loc = loc | _ -> false) f.blocks in
  (* A scope ends where its block starts, or at the jump that leaves it. *)
  let jumps_at (l : local) (loc : Ast.loc) = l.kind = Binding
    && loc.pos_fname = l.local_loc.pos_fname && loc.pos_cnum > l.local_loc.pos_cnum in
  let lost_error ((id, path) as key) ~whole ~certain ~moved_at loc =
    let l : local = Hashtbl.find locals id in
    let owner = if whole then (id, []) else key in
    let name = name_of owner and kind = kind_of_part owner in
    let handled = if kind = "must-use" then "handled" else "consumed" in
    match l.kind with
    (* A payload that an arm names has a binding of its own. *)
    | Slot when l.name = "match" && not certain -> (l.local_loc, Printf.sprintf
        "%s variant '%s' cannot use a wildcard arm because it could hide an \
         unconsumed payload" kind (Ir.type_text l.local_ty))
    | Slot ->
        let stored = List.find_map (fun (b : block) -> List.find_map (fun (i : instr) ->
          match i.op with
          | Store ({ root = Local x; path = []; _ }, _, Value v) when x = id ->
              Hashtbl.find_opt defs v
          | _ -> None) b.instrs) f.blocks in
        result_error l.local_loc l.local_ty stored
    | Param Sunk when path <> [] -> (f.def_loc, Printf.sprintf
        "parameter '%s' holds a stored owner: move its owner field out on every \
         path, even as `sink` ('%s' is still there)" l.name (name_of key))
    | Param Sunk ->
        let type_name, file = Option.value (ended_elsewhere f.def_loc l.local_ty)
            ~default:(Ir.type_text l.local_ty, "") in
        (f.def_loc, Printf.sprintf
          "`sink` parameter '%s' would end a linear '%s' outside '%s': only the file \
           declaring a linear type may end one; pass it on to a function of that file \
           on every path (GitHub issue #1693)" name type_name file)
    | _ when returns_at loc || jumps_at l loc -> (loc, Printf.sprintf
        "%s value '%s' is still pending at this %s (it must be %s on every path)"
        kind name (if returns_at loc then "return" else "break or continue") handled)
    | Param _ -> (f.def_loc, if kind = "must-use"
        then Printf.sprintf
          "must-use parameter '%s' is not handled on every path of this function" name
        else Printf.sprintf
          "linear parameter '%s' is not consumed on every path of this function \
           (forward it on every path, or take it as `sink` if this function is meant \
           to be its terminal consumer)" name)
    | Binding -> (l.local_loc, match moved_at with
        | Some _ -> Printf.sprintf "%s value '%s' is %s on some paths but not on every path%s"
            kind name handled
            (match moved_at with Some at when at <> l.local_loc ->
               Printf.sprintf " (%s at %s)" handled (Ir_lower.seen_from l.local_loc at)
             | _ -> "")
        | None -> Printf.sprintf "%s value '%s' is never %s%s" kind name handled
            (on_some_path certain)) in
  let held_error form key loc =
    let l : local = Hashtbl.find locals (fst key) in
    (loc, Printf.sprintf "%s value '%s' (%s) is still held %s"
      (kind_of_part key) (name_of key) (Ir_lower.seen_from loc l.local_loc)
      (if form = Held_without_return
       then "at this call, which does not return and is no declared stop of the kernel \
             (kernel_stop): consume it first"
       else "in this loop, which has no exit: consume it first")) in
  let handle_error key kind loc moved_at =
    let name_of_key = source_name in
    let rec chain key = match Hashtbl.find_opt p.handles.ends (kind, key) with
      | Some (Calls next) -> let names, cause = chain next in (name_of_key key :: names, cause)
      | Some cause -> ([name_of_key key], cause)
      | None -> ([name_of_key key], Declared) in
    let ending = List.find_map (fun (b : block) -> List.find_map (fun (i : instr) ->
      if Some i.loc <> moved_at then None else match i.op with
      | Call { callee = Direct key | Extern key; _ } | Pool { body = key; _ }
      | Protocol { body = key; _ } when Hashtbl.mem p.handles.ends (kind, key) ->
          Some (chain key)
      | Call { callee = Indirect _; _ } -> Some (["a call through a pointer"], Through_pointer)
      | _ -> None) b.instrs) f.blocks in
    let names, cause = Option.value ending ~default:(["an earlier call"], Declared) in
    (loc, Printf.sprintf
      "'%s' (%s) may name a destroyed object: '%s'%s%s %s, and no live witness vouches \
       for this handle. Re-derive it after that call, or take it from a \
       handle_of_witness accessor and keep the witness live across the call"
      (name_of key) kind (List.hd names) (where loc moved_at)
      (if List.length names > 1 then " (" ^ String.concat " -> " names ^ ")" else "")
      (if cause = Through_pointer then "may reach an unknown indirect call"
       else "reaches a function marked invalidates_" ^ kind)) in

  let covered = covered parts_of in
  let use loc state key = match Parts.find_opt key state with
    | Some ({ moved = Some at; _ } as s) ->
        let certain = not s.full in
        (match Hashtbl.find_opt kind_of key with
         | Some kind -> add Stale_handle ~certain ~moved_at:at loc (name_of key)
             (handle_error key kind loc (Some at))
         | None -> add Used_after_move ~certain ~moved_at:at loc (name_of key)
             (moved_error key ~certain ~moved_at:(Some at) loc))
    | _ -> () in
  let read loc state place =
    List.iter (fun (key, _, _) -> use loc state key) (covered place) in
  let lose form loc state keep =
    (* A holder that still has all that it owns is lost as one value. *)
    let whole id = List.for_all (fun (part, _) ->
      match Parts.find_opt (id, part) state with
      | Some s -> s.moved = None && s.full | None -> false) (parts_of id) in
    Parts.iter (fun ((id, _) as key) s ->
      if s.full && id >= 0 then match keep id with
        | Some parts when List.exists (fun (part, strict) ->
            strict && (id, part) = key) parts ->
            let certain = s.moved = None && not s.unset in
            add form ~certain ?moved_at:s.moved loc (name_of key)
              (match form with
               | Held_without_return | Held_in_endless_loop -> held_error form key loc
               | _ -> lost_error key ~whole:(whole id) ~certain ~moved_at:s.moved loc)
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
        if stored || ended_elsewhere f.def_loc l.local_ty <> None then Some (parts_of id) else None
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
              add Lent_value_moved ~certain:true loc (name_of key) (loc,
                let name = name_of key in
                if snd key = [] then Printf.sprintf
                  "cannot move borrowed value '%s'; borrow permits non-consuming \
                   access only" name
                else Printf.sprintf
                  "cannot take '%s' out of a borrowed '%s'; it can only be borrowed"
                  name (holder name));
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
                 let certain = s.moved = None && not s.unset in
                 add Lost_overwritten ~certain ?moved_at:s.moved loc (name_of key) (loc,
                   if place.path <> [] then Printf.sprintf
                     "field_put into '%s', which may still hold its value: take it \
                      out first" (name_of key)
                   else Printf.sprintf
                     "assigning over %s value '%s' would discard its obligation%s \
                      (consume it first)" (kind_of_part key) (name_of key)
                     (on_some_path certain))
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
      (* A new field makes it the name of another object, and another handle
         may be written through the address. *)
      | Store ({ root = Local id; _ }, _, _)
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
  (* A second read of a global, of an element or through a pointer would give
     the same owner again: only a part of a local remembers that it is gone
     (GitHub issue #2104). *)
  let read_out (i : instr) = match i.op with
    | Load ({ root = Local _; path = []; _ }, _, _) -> ()
    | Load (place, _, _) when owner_leaves p i.op
          && not (List.exists (fun (_, _, exact) -> exact) (covered place)) ->
        let name = Ir_places.place_text defs locals place in
        let element = List.exists (function Index _ -> true | _ -> false) place.path in
        add Moved_out_of_memory ~certain:true i.loc name (i.loc, Printf.sprintf
          "%s value '%s' cannot be moved out of %s: it would stay there and could \
           be read again. Keep it in a local or in a field of a local, or lend it \
           to a `borrow` parameter (GitHub issue #2104)"
          (Ir_lower.kind_word place.place_ty) name
          (match place.root with
           | _ when element -> "an array or slice element"
           | Global _ -> "a global"
           | Pointee _ -> "what a pointer or reference leads to"
           | Local _ -> "this place"))
    | _ -> () in
  let step state (i : instr) =
    read_out i;
    let state = List.fold_left (event i.loc) state (events p i.op) in
    if p.handles.kinds = [] then state
    else name_handle (destroy i.loc state i.op) i in

  let along state b target = match emptied_subject p defs b target with
    | None -> state
    | Some place -> List.fold_left (fun state (key, _, exact) ->
        if exact then Parts.add key untouched state else state)
        state (covered place) in

  let places = Ir_places.context p.places f in
  let step flow (i : instr) =
    let known = match places with
      | None -> flow.places
      | Some ctx ->
          (match i.op with
           | Expect_case { value = Value id as o; _ } ->
               (match Ir_places.displaced flow.places o, Hashtbl.find_opt defs id with
                | Unknown ended, Some { op = Exchange (place, _); _ } ->
                    let text = Ir_places.place_text defs locals place in
                    let lent = match Hashtbl.find_opt defs id with
                      | Some put -> put.loc.pos_cnum < 0 | None -> false in
                    add Place_may_be_full ~certain:false ?moved_at:ended i.loc text (i.loc,
                      if lent then
                        "place_borrow lends the content for its Full arm only: inside \
                         the arm the guard cannot be given to another call, nothing \
                         else may fill the place, and the place must be named the same \
                         way on every path"
                      else Printf.sprintf
                        "`let Place::Empty = place_put(...)` needs the place known \
                         empty: '%s' was not taken under this same guard on every \
                         path since%s. Otherwise bind the result and match Place::Full"
                        text (match ended with
                          | Some at -> Printf.sprintf " (what was known ended at %s)"
                              (Ir_lower.seen_from i.loc at)
                          | None -> ""))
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
  (incoming, step, lose, owed, add, result_error)

(* Values that no instruction takes. Every use of an unnamed owner is in the
   expression that made it, so whether one exists does not depend on a path. *)
let unused reached (f : func) add result_error =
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
            (result_error i.loc t (Some i))
      | _ -> ()) b.instrs) f.blocks

(* The blocks where a path comes into a loop that no path leaves. *)
let endless_entries (f : func) reached =
  let blocks = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace blocks b.label b) f.blocks;
  (* Most functions have no such loop: every block leads to an exit. *)
  let leaves (b : block) = match b.term with
    | Return _ | Unreachable -> true | _ -> false in
  let escapes = Hashtbl.create 16 and changed = ref true in
  let backward = List.rev f.blocks in
  while !changed do
    changed := false;
    List.iter (fun (b : block) ->
      if not (Hashtbl.mem escapes b.label)
         && (leaves b || List.exists (Hashtbl.mem escapes) (successors b.term)) then begin
        Hashtbl.replace escapes b.label (); changed := true end) backward
  done;
  let after label =
    let seen = Hashtbl.create 16 in
    let rec visit label = List.iter (fun next ->
      if not (Hashtbl.mem seen next) then begin
        Hashtbl.replace seen next (); visit next end)
      (successors (Hashtbl.find blocks label).term) in
    visit label; seen in
  let endless = List.filter_map (fun (b : block) ->
    if Hashtbl.mem escapes b.label || not (Hashtbl.mem reached b.label) then None
    else
      let seen = after b.label in
      if Hashtbl.mem seen b.label then Some (b, seen) else None) f.blocks in
  List.filter_map (fun ((b : block), seen) ->
    let from_outside = List.exists (fun (a : block) ->
      Hashtbl.mem reached a.label && List.mem b.label (successors a.term)
      && not (Hashtbl.mem seen a.label)) f.blocks in
    if from_outside || b == List.hd f.blocks then Some b else None) endless

(* The bodies that the compiler writes for regions, pools and protocols are
   part of the operations; the instructions say what those do. *)
let is_written (f : func) =
  let file = Ast.source_file_of_loc f.def_loc in
  not (Ir_lower.is_generated file)

(* ---- One array of places in two arguments ------------------------------- *)

(* `match place_borrow(a[i])` empties element i for its arm and fills it again
   after it. The arm cannot use the name `a`, but it could reach the array by
   another parameter and fill the element, and the value stored there would be
   lost (GitHub issue #2251). So the two parameters must not be one array.

   What an argument lends: the parameter or other storage it starts from, and
   the steps to it. A step through a pointer is [None]. *)
type origin = { from : root; steps : projection option list }

let origins (f : func) =
  let defs = Hashtbl.create 64 in
  List.iter (fun (b : block) ->
    List.iter (fun (i : instr) -> Hashtbl.replace defs i.id i) b.instrs) f.blocks;
  let rec of_place (p : place) =
    let steps = List.filter_map (function
      | Under _ -> None | step -> Some (Some step)) p.path in
    match p.root with
    | Local _ | Global _ -> { from = p.root; steps }
    | Pointee o ->
        match of_value o with
        | Some o -> { o with steps = o.steps @ (None :: steps) }
        | None -> { from = p.root; steps }
  and of_value = function
    | Const _ -> None
    | Value id ->
        match Hashtbl.find_opt defs id with
        | Some { op = Load (p, _, _); _ } -> Some (of_place p)
        | Some { op = Borrow (_, _, p); _ } ->
            (* `&p.x` leads to the place, as the pointer in a local does. *)
            let o = of_place p in
            Some { o with steps = o.steps @ [None] }
        | Some { op = Convert { operand; _ }; _ } -> of_value operand
        | _ -> None in
  of_value

(* Whether one argument is, or holds, what the other one is. Two indices are
   taken as equal, unless both are constants. *)
let may_share a b =
  let rec go a b = match a, b with
    | Some (Field { field = x; owner = s }) :: a, Some (Field { field = y; owner = t }) :: b ->
        s <> t || x = y && go a b
    | Some (Index { index = Const (x, _); _ }) :: a, Some (Index { index = Const (y, _); _ }) :: b ->
        x = y && go a b
    | _ :: a, _ :: b -> go a b
    | [], _ | _, [] -> true in
  a.from = b.from && go a.steps b.steps

(* The pairs of parameters of each function that have to be two arrays: the
   function lends an element of the first one, or gives both to a function
   that does. *)
let distinct_parameters (program : Ir.program) =
  let found : (string, (int * int) list) Hashtbl.t = Hashtbl.create 8 in
  let calls = Hashtbl.create 64 and pending = Queue.create () in
  let positions (f : func) =
    let params = List.filter (fun (l : local) ->
      match l.kind with Param _ -> true | _ -> false) f.locals in
    (List.length params, fun id ->
      List.find_index (fun (l : local) -> l.local_id = id) params) in
  let argument position origin o = match origin o with
    | Some { from = Local id; _ } -> position id | _ -> None in
  let add key pairs =
    let old = Option.value (Hashtbl.find_opt found key) ~default:[] in
    let all = List.sort_uniq compare (pairs @ old) in
    if List.compare_lengths all old > 0 then begin
      Hashtbl.replace found key all; Queue.add key pending end in
  List.iter (fun (f : func) -> if is_written f then
    List.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.op with
      | Call { callee = Direct key; arguments = _ :: _ :: _; _ } ->
          Hashtbl.add calls key f
      | Pool { spec = { name = "__places_restore"; _ }; arguments = array :: _; _ } ->
          let count, position = positions f in
          Option.iter (fun p -> add f.key (List.filter_map (fun q ->
            if q = p then None else Some (min p q, max p q)) (List.init count Fun.id)))
            (argument position (origins f) array)
      | _ -> ()) b.instrs) f.blocks) program.functions;
  (* Pairs of positions are finite, so this ends. *)
  while not (Queue.is_empty pending) do
    let key = Queue.pop pending in
    let pairs = Hashtbl.find found key in
    List.iter (fun (f : func) ->
      let _, position = positions f in
      let origin = origins f in
      List.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.op with
        | Call { callee = Direct k; arguments; _ } when k = key ->
            add f.key (List.filter_map (fun (p, q) ->
              match argument position origin (List.nth arguments p),
                    argument position origin (List.nth arguments q) with
              | Some p, Some q when p <> q -> Some (min p q, max p q)
              | _ -> None) pairs)
        | _ -> ()) b.instrs) f.blocks) (List.sort_uniq compare (Hashtbl.find_all calls key))
  done;
  found

let is_place_array t = match Ir_lower.struct_name t with
  | Some name -> List.exists (fun prefix -> String.starts_with ~prefix name)
      Region_builtin.place_array_prefixes
  | None -> false

(* The calls that give one array to such a pair. A callee whose body is not
   known may be any function. *)
let lent_twice distinct (f : func) add =
  let origin = lazy (origins f) and names = lazy (
    let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
    List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals;
    List.iter (fun (b : block) ->
      List.iter (fun (i : instr) -> Hashtbl.replace defs i.id i) b.instrs) f.blocks;
    (locals, defs)) in
  let array_type o = match o with
    | Const (_, t) -> is_place_array t
    | Value id -> match Hashtbl.find_opt (snd (Lazy.force names)) id with
        | Some { ty = Some t; _ } -> is_place_array t | _ -> false in
  let judge (i : instr) callee arguments pairs =
    let arguments = Array.of_list arguments in
    List.iter (fun (p, q) ->
      match Lazy.force origin arguments.(p), Lazy.force origin arguments.(q) with
      | Some a, Some b when may_share a b ->
          let locals, defs = Lazy.force names in
          let name = match arguments.(p) with
            | Value id -> (match Hashtbl.find_opt defs id with
                | Some { op = Load (place, _, _) | Borrow (_, _, place); _ } ->
                    Ir_places.place_text defs locals place
                | _ -> "a value")
            | Const _ -> "a value" in
          add Array_lent_twice ~certain:true ?moved_at:None i.loc name (i.loc, Printf.sprintf
            "parameters %d and %d of %s are given one array of places ('%s'), and \
             the callee %s an element of it with place_borrow: the other \
             parameter could fill the element meanwhile, and that value would be \
             lost (GitHub issue #2251)" (p + 1) (q + 1)
            (match callee with Some key -> "'" ^ source_name key ^ "'"
             | None -> "a function that is not known here") name
            (if callee = None then "may lend" else "lends"))
      | _ -> ()) pairs in
  List.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.op with
    | Call { callee = Direct key; arguments; _ } ->
        Option.iter (judge i (Some key) arguments) (Hashtbl.find_opt distinct key)
    | Call { callee = Indirect _ | Extern _; arguments = _ :: _ :: _ as arguments; _ } ->
        let all = List.mapi (fun n o -> (n, array_type o)) arguments in
        if List.exists snd all then
          judge i None arguments (List.concat_map (fun (p, a) ->
            List.filter_map (fun (q, b) ->
              if p < q && (a || b) then Some (p, q) else None) all) all)
    | _ -> ()) b.instrs) f.blocks

(* ---- The program -------------------------------------------------------- *)

(* Whether the block ends in a call of a declared stop of the kernel. *)
let is_stop p (b : block) = match List.rev b.instrs with
  | { op = Call { callee = Direct key | Extern key; _ }; _ } :: _ -> Hashtbl.mem p.stops key
  | _ -> false

let tables (program : Ir.program) =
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
  p

let findings (program : Ir.program) =
  let p = tables program in
  let distinct = distinct_parameters program in
  let found = Hashtbl.create 64 in
  List.iter (fun (f : func) -> if f.blocks <> [] && is_written f then begin
    let reporting = ref false in
    let report x = if !reporting then Hashtbl.replace found x () in
    let incoming, step, lose, owed, add, result_error = analyse p f ~report in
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
    unused incoming f add result_error;
    lent_twice distinct f add end) program.functions;
  List.sort compare (Hashtbl.fold (fun x () acc -> x :: acc) found [])

(* One error for each place that the compiler names, however many rows lead
   there. *)
let errors program =
  List.sort_uniq compare (List.map (fun x -> x.error) (findings program))

let write file program =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  Out_channel.with_open_bin file (fun out ->
    output_string out "form\tpaths\tat\tvalue\tmoved\tfunction\n";
    List.iter (fun x ->
      Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\n" (form_text x.form)
        (if x.certain then "all" else "some") (at x.loc) x.name
        (Option.fold ~none:"-" ~some:at x.moved_at) x.func) (findings program))
