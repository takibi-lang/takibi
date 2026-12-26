(* GitHub issue #2136: which places are known to be empty, computed on the
   common IR. `let Place::Empty = place_put(...)` claims that the put displaces
   nothing (the instruction [Expect_case]); lib/ir_ownership.ml asks here
   whether every path proves it.

   The proof is a fact about a guard and a place: an exchange under the guard
   left the place empty, and nothing has ended that since. So a place needs a
   name that means the same place at the take and at the put. A name is built
   from the values that select the place, and it ends when a local that it
   reads is written: whenever a name is known, it is what those locals say
   now. All of it holds only if it holds on every path, so a loop needs no
   rule of its own. *)

open Ir

type value =
  | Constant of const
  | Loaded of name                  (* the content of a local or an immutable global *)
  | Address of name
  | Called of string * value list   (* the accessor of a record, see [accessor] *)
and name = { base : base; steps : step list }   (* the innermost step first *)
and base = In_local of int | In_global of string | Behind of value
and step =
  | At_field of string * string
  | At_index of value
  | At_case of string * string
  | Seen_as of Ast.type_expr

let rec value_reads id = function
  | Constant _ -> false
  | Loaded n | Address n -> name_reads id n
  | Called (_, vs) -> List.exists (value_reads id) vs
and name_reads id n =
  (match n.base with
   | In_local l -> l = id | In_global _ -> false | Behind v -> value_reads id v)
  || List.exists (function
       | At_index v -> value_reads id v
       | At_field _ | At_case _ | Seen_as _ -> false) n.steps

(* Two names of one place, or of one that may be the same. Only different
   globals, different fields and different constant indices into one array
   exclude it: an accessor may return any record, two parameters may name one
   owner, and with p = &a[1] the element p[0] is a[1]. *)
let may_be_same a b =
  let same_base = a.base = b.base in
  let rec steps a b = match a, b with
    | At_field (s, f) :: a, At_field (t, g) :: b -> s = t && f = g && steps a b
    | At_index (Constant i) :: a, At_index (Constant j) :: b
      when i <> j && a = b && same_base -> false
    | At_index _ :: a, At_index _ :: b -> steps a b
    | _ -> true in
  steps a.steps b.steps
  && (match a.base, b.base with In_global a, In_global b -> a = b | _ -> true)

module Facts = Map.Make (struct
  type t = int * name    (* the local that holds the guard, and the place *)
  let compare = compare
end)
module Ints = Map.Make (Int)

type proof =
  | Empty                       (* on every path to here *)
  | Unknown of Ast.loc option   (* and the first place found that ended it *)

type state = {
  places : proof Facts.t;       (* none: never taken on some path *)
  values : value Ints.t;
  displaced : proof Ints.t;     (* what an exchange gave back *)
}

let start = { places = Facts.empty; values = Ints.empty; displaced = Ints.empty }

let join a b =
  let same _ x y = match x, y with
    | Some x, Some y when x = y -> Some x | _ -> None in
  let places = Facts.merge (fun _ x y -> match x, y with
    | Some Empty, Some Empty -> Some Empty
    | (Some Empty | None), (Some Empty | None) -> None
    | Some (Unknown a), Some (Unknown b) -> Some (Unknown (match a, b with
        | Some a, Some b -> Some (min a b) | None, l | l, None -> l))
    | Some (Unknown _ as u), _ | _, Some (Unknown _ as u) -> Some u) a.places b.places in
  { places; values = Ints.merge same a.values b.values;
    displaced = Ints.merge same a.displaced b.displaced }

let equal a b = Facts.equal (=) a.places b.places
  && Ints.equal (=) a.values b.values && Ints.equal (=) a.displaced b.displaced

(* What the analysis has to know of the program. *)
type program = {
  writable : (string, unit) Hashtbl.t;    (* the mutable globals *)
  accessors : (string, unit) Hashtbl.t;
      (* The functions whose signature says which record they return: `-> &mut
         Rec @ p` with a parameter that names p. That the same p gives the
         same record is trusted, as for `guarded_by`. *)
}

let program_of (p : Ir.program) =
  let writable = Hashtbl.create 64 and accessors = Hashtbl.create 64 in
  List.iter (fun (g : global) -> if g.writable then Hashtbl.replace writable g.global_name ()) p.globals;
  List.iter (fun (f : func) -> match f.tied_to with
    | From { authorities = _ :: _; _ } -> Hashtbl.replace accessors f.key ()
    | From _ | No_borrow | Unknown -> ()) p.functions;
  { writable; accessors }

type context = {
  program : program;
  defs : (int, instr) Hashtbl.t;
  exposed : (int, unit) Hashtbl.t;
      (* locals that can be written through a pointer *)
}

(* Only a function with a claim needs any of this. *)
let context program (f : func) =
  let defs = Hashtbl.create 64 and exposed = Hashtbl.create 8 and claims = ref false in
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i;
    match i.op with
    | Expect_case _ -> claims := true
    | Borrow ((Exclusive | Raw), _, { root = Local id; _ })
    | Subslice { kind = Exclusive | Raw; base = { root = Local id; _ }; _ } ->
        Hashtbl.replace exposed id ()
    | _ -> ()) b.instrs) f.blocks;
  if !claims then Some { program; defs; exposed } else None

let value state = function
  | Const (c, _) -> Some (Constant c)
  | Value id -> Ints.find_opt id state.values

let rec all f = function
  | [] -> Some []
  | x :: rest ->
      match f x, all f rest with
      | Some y, Some ys -> Some (y :: ys) | _ -> None

let name_of ctx state (place : place) =
  let base = match place.root with
    | Local id when Hashtbl.mem ctx.exposed id -> None
    | Local id -> Some { base = In_local id; steps = [] }
    | Global g -> Some { base = In_global g; steps = [] }
    | Pointee o -> Option.map (function
        | Address n -> n | v -> { base = Behind v; steps = [] }) (value state o) in
  List.fold_left (fun name step -> Option.bind name (fun n ->
    let at s = Some { n with steps = s :: n.steps } in
    match step with
    | Field { owner; field } -> at (At_field (owner, field))
    | Index { index; _ } -> Option.bind (value state index) (fun v -> at (At_index v))
    | Case { variant; case } -> at (At_case (variant, case))
    | View_as t -> at (Seen_as t)
    | Under _ -> name)) base place.path

(* The local that holds the guard of a place operation. *)
let guard_of (place : place) = List.find_map (function
  | Under (Guard { holder = { root = Local id; path = []; _ }; _ }) -> Some id
  | _ -> None) (List.rev place.path)

let end_places only loc state =
  { state with places = Facts.mapi (fun key proof -> match proof with
      | Empty when only key -> Unknown (Some loc)
      | p -> p) state.places }

(* A local was written or moved out of. *)
let touch id loc state =
  let state = end_places (fun (guard, n) -> guard = id || name_reads id n) loc state in
  { state with values = Ints.filter (fun _ v -> not (value_reads id v)) state.values }

(* Whether an argument lends the guard, also inside of another value. *)
let rec lends ctx guard = function
  | Const _ -> false
  | Value id ->
      match Hashtbl.find_opt ctx.defs id with
      | Some { op = Borrow (_, _, { root = Local l; _ })
                  | Load ({ root = Local l; path = []; _ }, _, _); _ } -> l = guard
      | Some { op = Aggregate (_, os) | Mint (_, os); _ } -> List.exists (lends ctx guard) os
      | Some { op = Convert { operand; _ } | Component (operand, _); _ } ->
          lends ctx guard operand
      | _ -> false

(* The value that an instruction gives, if the program can say it again. *)
let named ctx state (i : instr) = match i.op with
  | Load (place, Plain, (Copy | Reborrow _)) ->
      (match place.root with
       | Local _ -> Option.map (fun n -> Loaded n) (name_of ctx state place)
       | Global g when not (Hashtbl.mem ctx.program.writable g) ->
           Option.map (fun n -> Loaded n) (name_of ctx state place)
       (* A callee, or another CPU, can write the rest. *)
       | Global _ | Pointee _ -> None)
  | Borrow (_, _, place) -> Option.map (fun n -> Address n) (name_of ctx state place)
  | Convert { operand; from; _ }
    when Option.fold ~none:false ~some:(fun t ->
           Ir_lower.integer_base t = Ir_lower.integer_base from) i.ty ->
      value state operand
  | Call { callee = Direct key; arguments; _ } | Pool { body = key; arguments; _ }
    when Hashtbl.mem ctx.program.accessors key ->
      (* The content behind an address can change, unless it is a local's:
         a write to that ends the name. *)
      let argument o = match value state o with
        | Some (Address { base = In_global _ | Behind _; _ }) -> None
        | v -> v in
      Option.map (fun vs -> Called (key, vs)) (all argument arguments)
  | _ -> None

let stores_empty ctx = function
  | Value id -> (match Hashtbl.find_opt ctx.defs id with
      | Some { op = Aggregate (Variant_value (_, "Empty"), _); _ } -> true
      | _ -> false)
  | Const _ -> false

let step ctx state (i : instr) =
  let state = List.fold_left (fun state -> function
    | Ir_events.Writes { root = Local id; _ } | Moves_out { root = Local id; _ }
    | Starts id | Stops id -> touch id i.loc state
    | _ -> state) state (Ir_events.of_op i.op) in
  let state = match i.op with
    | Exchange (place, content) ->
        let name = name_of ctx state place and guard = guard_of place in
        let key = match guard, name with
          | Some g, Some n -> Some (g, n) | _ -> None in
        let before = match Option.bind key (fun k -> Facts.find_opt k state.places) with
          | Some p -> p | None -> Unknown None in
        let state = { state with displaced = Ints.add i.id before state.displaced } in
        if stores_empty ctx content then match key with
          | Some k -> { state with places = Facts.add k Empty state.places }
          | None -> state
        else
          (* It fills every place that this name may mean, under any guard. *)
          let filled = match name with
            | Some n -> n
            | None ->
                { base = Behind (Constant Unit); steps =
                    (match List.rev (List.filter (function Under _ -> false | _ -> true)
                        place.path) with
                     | Field { owner; field } :: _ -> [At_field (owner, field)]
                     | _ -> []) } in
          end_places (fun (_, n) -> may_be_same filled n) i.loc state
    | Call _ | Pool _ | Protocol _ ->
        let args = op_operands i.op in
        end_places (fun (guard, _) -> List.exists (lends ctx guard) args) i.loc state
    | _ -> state in
  match named ctx state i with
  | Some v -> { state with values = Ints.add i.id v state.values }
  | None -> { state with values = Ints.remove i.id state.values }

(* Whether what an exchange gave back is empty. *)
let displaced state = function
  | Value id -> Option.value (Ints.find_opt id state.displaced) ~default:(Unknown None)
  | Const _ -> Unknown None

(* The place as the source names it, for a message. *)
let place_text defs (locals : (int, local) Hashtbl.t) place =
  let rec place_text (p : place) =
    let root = match p.root with
      | Local id -> (Hashtbl.find locals id).name
      | Global g -> g
      | Pointee o -> value_text o in
    List.fold_left (fun s -> function
      | Field { field; _ } -> s ^ "." ^ field
      | Index { index; _ } -> s ^ "[" ^ value_text index ^ "]"
      | Case _ | View_as _ | Under _ -> s) root p.path
  and value_text = function
    | Const (Int n, _) -> Int64.to_string n
    | Const _ -> "..."
    | Value id ->
        match Hashtbl.find_opt defs id with
        | Some { op = Load (p, _, _) | Borrow (_, _, p); _ } -> place_text p
        | Some { op = Convert { operand; _ }; _ } -> value_text operand
        | Some { op = Call { callee = Direct key | Extern key; arguments; _ }
                    | Pool { body = key; arguments; _ }; _ } ->
            let name = List.hd (String.split_on_char '$' key) in
            let name = List.hd (String.split_on_char '(' name) in
            name ^ "(" ^ String.concat ", " (List.map value_text arguments) ^ ")"
        | _ -> "..." in
  place_text place
