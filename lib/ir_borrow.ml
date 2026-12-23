(* GitHub issue #2135, step 1: a list of what breaks the rules for borrows
   (docs/MEMORY_MODEL.md, B1 to B9 and E4), computed on the common IR for all
   paths. It reports and rejects nothing; docs/BORROW_LIST.md describes it.

   Each borrow an instruction makes is a loan of a place. A loan is live while
   something that was made from it can still be used. An access to a place
   conflicts with a live loan of an overlapping place that it does not go
   through. The state is flow sensitive, and liveness ends at the last use.

   A call is seen through a summary of its callee: which globals the callee
   reads and writes, itself or in what it calls, and which places its result
   refers to. *)

open Ir
module Ints = Set.Make (Int)
module Int_map = Map.Make (Int)

(* ---- Places ------------------------------------------------------------- *)

(* A number an index is compared by. *)
type symbol =
  | Number of int64
  | Binding of int    (* a local that is stored once *)
  | Part of int * string list   (* a field of a local that never changes *)
  | Argument of int   (* in a summary: the parameter at this position *)
  | Result of int     (* of that instruction *)
  | Any               (* equal to nothing, not even to itself *)

type step =
  | At_field of string
  | At_payload of string
  | At of symbol
  | Range of symbol * symbol
  | Deref of { slice : bool }   (* what a stored slice or pointer refers to *)
  | Inside of { pool : bool; key : symbol }
      (* The memory an authority gives. [key] is what selects the element. *)

type base =
  | Of_local of int
  | Of_param of int   (* what the caller's argument holds *)
  | Of_global of string
  | Of_result of int  (* memory that is not known *)

type place = {
  base : base;
  steps : step list;  (* outermost first *)
  exact : bool;       (* false: the place is some part of this *)
  under : under;
}

(* What a named place is reached with. *)
and under = Plainly | Guard_held | Token_held

type overlap = Disjoint | Overlaps | Unproven

(* The four forms of B5, and nothing cleverer. *)
let overlap a b =
  let leads_on = List.exists (function Deref _ | Inside _ -> true | _ -> false) in
  let rec go unsure a b = match a, b with
    (* A pointer or an authority is not the memory it leads to. *)
    | [], rest when leads_on rest -> Disjoint
    | rest, [] when leads_on rest -> Disjoint
    | [], _ | _, [] -> if unsure then Unproven else Overlaps
    | At_field f :: a, At_field g :: b
    | At_payload f :: a, At_payload g :: b -> if f = g then go unsure a b else Disjoint
    | At i :: a, At j :: b ->
        (match i, j with
         | Number i, Number j -> if i = j then go unsure a b else Disjoint
         | _ -> go (unsure || i = Any || i <> j) a b)
    | At (Number i) :: a, Range (Number lo, Number hi) :: b
    | Range (Number lo, Number hi) :: b, At (Number i) :: a ->
        if i < lo || i >= hi then Disjoint else go unsure a b
    | At _ :: a, Range _ :: b | Range _ :: a, At _ :: b -> go true a b
    | Range (lo, hi) :: a, Range (lo', hi') :: b ->
        let split = hi = lo' && hi <> Any || hi' = lo && lo <> Any in
        (match lo, hi, lo', hi' with
         | _ when split -> Disjoint
         | Number lo, Number hi, Number lo', Number hi' ->
             if hi <= lo' || hi' <= lo || lo = hi || lo' = hi' then Disjoint
             else
               (* A field of an overlay is somewhere in its range. *)
               let covers = (a = [] || lo >= lo' && hi <= hi')
                            && (b = [] || lo' >= lo && hi' <= hi) in
               let covers = covers || (a = [] && lo <= lo' && hi >= hi')
                            || (b = [] && lo' <= lo && hi' >= hi) in
               go (unsure || not covers && (a <> [] || b <> [])) a b
         | _ -> go (unsure || lo <> lo' || lo = Any || a <> [] || b <> []) a b)
    | Deref _ :: a, Deref _ :: b -> go unsure a b
    | Inside { key = Number i; _ } :: _, Inside { key = Number j; _ } :: _
      when i <> j && i >= 0L && j >= 0L -> Disjoint
    | Inside x :: a, Inside y :: b -> go (unsure || x.key = Any || x.key <> y.key) a b
    | _ -> Unproven in
  (* What a slice that was stored in a global refers to is not known (B7). *)
  let from_global p = match p.base with
    | Of_global _ -> List.mem (Deref { slice = true }) p.steps | _ -> false in
  if a.base <> b.base then
    (if from_global a || from_global b then Unproven else Disjoint)
  else match go false a.steps b.steps with
    | Overlaps when not (a.exact && b.exact) -> Unproven
    | found -> found

let map_symbols forget place =
  { place with steps = List.map (function
      | At s -> At (forget s) | Range (a, b) -> Range (forget a, forget b)
      | Inside x -> Inside { x with key = forget x.key }
      | (At_field _ | At_payload _ | Deref _) as step -> step) place.steps }

let max_steps = 12

let extend place step =
  let into_memory = match step with Deref _ | Inside _ -> true | _ -> false in
  if not place.exact && not into_memory then place
  else if List.length place.steps >= max_steps then { place with exact = false }
  else
    let rec split = function
      | [] -> ([], None) | [x] -> ([], Some x)
      | x :: rest -> let front, last = split rest in (x :: front, last) in
    match split place.steps, step with
    | (front, Some (Range (Number lo, _))), At (Number i) ->
        { place with steps = front @ [At (Number (Int64.add lo i))] }
    (* The index lies in the range: a known end is kept, and the index lost. *)
    | (_, Some (Range (Number 0L, Number _))), At _ -> { place with exact = false }
    | (front, Some (Range (Number 0L, _))), At i -> { place with steps = front @ [At i] }
    | (front, Some (Range (Number lo, _))), Range (Number a, Number b) ->
        { place with steps = front @ [Range (Number (Int64.add lo a), Number (Int64.add lo b))] }
    | (front, Some (Range (Number 0L, _))), (Range _ as r) -> { place with steps = front @ [r] }
    | (_, Some (Range _)), (At _ | Range _) -> { place with exact = false }
    | _ -> { place with steps = place.steps @ [step] }

(* ---- Loans -------------------------------------------------------------- *)

(* What a pointer, reference or slice refers to, and the loan it acts for. *)
type reference = { target : place; loan : int option }

module Refs = Set.Make (struct type t = reference let compare = compare end)

type loan = {
  id : int;                    (* the instruction that makes it *)
  exclusive : bool;
  mutable targets : Refs.t;    (* what is lent; the loans are its parents *)
  at : Ast.loc;
  range : bool;                (* a subslice *)
  authority : bool;            (* the result of a call that takes an authority *)
  others : int list;           (* loans of the authorities on its path *)
}

type access =
  | Read
  | Write
  | Share      (* a new shared borrow *)
  | Lend       (* a new exclusive borrow *)
  | Reserve    (* the same as an argument, before its call *)
  | Give       (* an authority or owner is moved away *)

let writes = function Write | Lend | Give -> true | Read | Share | Reserve -> false

type finding = {
  through : string;            (* what the places are reached with *)
  func : string;
  loc : Ast.loc;               (* the access *)
  made : Ast.loc;              (* the loan it conflicts with *)
  rule : string;
  form : string;
  certain : bool;
  access : access;
  against : bool;              (* the loan is exclusive *)
  text : string;
}

type summary = {
  touches : (place * bool) list;
      (* Globals, and what an authority in a parameter gives. True: written or
         lent. *)
  returns : place list option;        (* over globals and parameters; None: not known *)
}

type program = {
  functions : (string, func) Hashtbl.t;
  structs : (string, Ast.type_expr list) Hashtbl.t;
  variants : (string, string list * Ast.type_expr list) Hashtbl.t;
  holding : (Ast.type_expr, bool) Hashtbl.t;
  summaries : (string, summary) Hashtbl.t;
}

(* ---- Types -------------------------------------------------------------- *)

(* Whether a value of this type can hold a pointer, reference or slice. *)
let rec holds p t = match Hashtbl.find_opt p.holding t with
  | Some known -> known
  | None ->
      let named name = match Hashtbl.find_opt p.structs name with
        | Some fields -> List.exists (holds p) fields
        | None ->
            match Hashtbl.find_opt p.variants name with
            | Some (_, payloads) -> List.exists (holds p) payloads
            | None -> false in
      let known = match Ir_lower.shape t with
        | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
        | TypeArray (t, _) -> holds p t
        | TypeTuple ts -> List.exists (holds p) ts
        | TypeNamed name | TypeIndexed (name, _) -> named name
        | TypeVariant (name, _, args) | TypeGenericInst (name, args) ->
            named name || List.exists (holds p) args
        | _ -> false in
      Hashtbl.replace p.holding t known; known

let rec lends_writable p t = match Ir_lower.shape t with
  | TypeRefMut _ | TypeSlice (_, _, SliceWritable) -> true
  | TypeRef _ | TypeSlice _ -> false
  | TypeTuple ts -> List.exists (lends_writable p) ts
  | TypeNamed name | TypeIndexed (name, _) | TypeVariant (name, _, _) ->
      let parts = match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
        | Some fields, _ -> fields | None, Some (_, payloads) -> payloads | _ -> [] in
      List.exists (fun t -> holds p t && lends_writable p t) parts
  | _ -> false

let is_pointer t = match Ir_lower.shape t with
  | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
  | _ -> false

let is_raw t = match Ir_lower.shape t with
  | TypePtr _ | TypeAlignedPtr _ -> true | _ -> false

(* ---- One function ------------------------------------------------------- *)

type state = {
  contents : Refs.t Int_map.t;   (* what each local's value refers to *)
  reserved : Ints.t;             (* loans that wait for their Activate *)
}

(* References that were stored where this function cannot follow them. *)
let escaped = -1

let join a b = {
  contents = Int_map.union (fun _ x y -> Some (Refs.union x y)) a.contents b.contents;
  reserved = Ints.union a.reserved b.reserved }

let equal a b = Int_map.equal Refs.equal a.contents b.contents
                && Ints.equal a.reserved b.reserved

(* Variables of the liveness analysis. *)
let value_key id = 2 * id
let local_key id = 2 * id + 1

let analyse p (f : func) ~report =
  let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
  List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals;
  let stores = Hashtbl.create 16 in
  let several id = Hashtbl.replace stores id 2 in
  List.iter (fun b -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i;
    match i.op with
    | Store ({ root = Local id; path = []; _ }, _, _) ->
        Hashtbl.replace stores id
          (1 + Option.value (Hashtbl.find_opt stores id) ~default:0)
    | Store ({ root = Local id; _ }, _, _) | Exchange ({ root = Local id; _ }, _)
    | Borrow ((Exclusive | Raw), _, { root = Local id; _ }) -> several id
    | _ -> ()) b.instrs) f.blocks;
  let is_param id = match Hashtbl.find_opt locals id with
    | Some { kind = Param _; _ } -> true | _ -> false in
  (* A slot of a loop counter is stored in every turn. *)
  let stored_once id =
    let n = Option.value (Hashtbl.find_opt stores id) ~default:0 in
    if is_param id then n = 0 else n = 1 in
  let rec symbol depth = function
    | Const (Int n, _) -> Number n
    | Const _ -> Any
    | Value id ->
        let one_value = function
          | Some ({ ty = Some t; _ } : instr) ->
              (match Ir_lower.shape t with
               | TypeRefined (lo, hi, _, _) when Int64.succ (Int64.of_int lo) = Int64.of_int hi ->
                   Some (Int64.of_int lo)
               | _ -> None)
          | _ -> None in
        let def = Hashtbl.find_opt defs id in
        match def with
        | _ when one_value def <> None -> Number (Option.get (one_value def))
        | Some { op = Load ({ root = Local l; path = []; _ }, _, _); _ }
          when stored_once l -> Binding l
        | Some { op = Load ({ root = Local l; path = _ :: _ as path; _ }, _, _); _ }
          when stored_once l
            && List.for_all (function Field _ -> true | _ -> false) path ->
            Part (l, List.filter_map (function
              | Field { field; _ } -> Some field | _ -> None) path)
        | Some { op = Convert { operand; _ }; _ } when depth < 8 -> symbol (depth + 1) operand
        | _ -> Result id in
  let symbol = symbol 0 in
  let type_of = function
    | Const (_, t) -> t
    | Value id -> (match Hashtbl.find_opt defs id with
        | Some { ty = Some t; _ } -> t | _ -> TypeVoid) in
  let values : (int, Refs.t) Hashtbl.t = Hashtbl.create 64 in
  let loans : (int, loan) Hashtbl.t = Hashtbl.create 32 in
  let refs = function
    | Const _ -> Refs.empty
    | Value id -> Option.value (Hashtbl.find_opt values id) ~default:Refs.empty in

  (* The loans a loan was made from, itself included. *)
  let rec above seen id =
    if Ints.mem id seen then seen
    else match Hashtbl.find_opt loans id with
      | None -> seen
      | Some l ->
          let seen = Ints.add id seen in
          let seen = Refs.fold (fun r seen -> match r.loan with
            | Some parent -> above seen parent | None -> seen) l.targets seen in
          List.fold_left above seen l.others in
  let above_refs seen rs = Refs.fold (fun r seen -> match r.loan with
    | Some id -> above seen id | None -> seen) rs seen in

  (* The places [place] can be, each with the loan it is reached through, and
     the holders of the authorities on its path. *)
  let rec resolve (place : Ir.place) =
    let whole base = Refs.singleton
        { target = { base; steps = []; exact = true; under = Plainly }; loan = None } in
    let start = match place.root with
      | Local id -> whole (Of_local id)
      | Global name -> whole (Of_global name)
      | Pointee o ->
          let known = refs o in
          if not (Refs.is_empty known) then known
          else match o with
            | Value id -> whole (Of_result id)
            | Const _ -> Refs.empty in
    let each f rs = Refs.map (fun r -> { r with target = f r.target }) rs in
    List.fold_left (fun (rs, holders) step -> match step with
      | Field { field; _ } -> (each (fun t -> extend t (At_field field)) rs, holders)
      | Case { case; _ } -> (each (fun t -> extend t (At_payload case)) rs, holders)
      | Index { index; _ } -> (each (fun t -> extend t (At (symbol index))) rs, holders)
      | View_as (TypeSlice _) -> (rs, holders)
      | View_as ty ->
          let overlay t = match Ir_lower.shape ty with
            | TypeNamed _ ->
                (match Type_layout.sizeof_type Lexing.dummy_pos ty with
                 | n -> extend t (Range (Number 0L, Number (Int64.of_int n)))
                 | exception Types.TypeError _ -> { t with exact = false })
            | _ -> { t with exact = false } in
          (each overlay rs, holders)
      | Under authority ->
          let holder, under = match authority with
            | Guard { holder; _ } -> (holder, Guard_held)
            | Cpu { holder; _ } | Stopped { holder } | Slot_token { holder } ->
                (holder, Token_held) in
          let holder, more = resolve holder in
          (each (fun t -> { t with under }) rs, holder :: more @ holders))
      (start, []) place.path in

  (* What is loaded from these places, when that can hold a reference. *)
  let content state t places =
    let deref = Deref { slice = (match Ir_lower.shape t with
      | TypeSlice _ -> true | _ -> false) } in
    Refs.fold (fun r acc ->
      let stored = { r with target = extend r.target deref } in
      match r.target.base with
      | Of_local id ->
          (match Int_map.find_opt id state.contents with
           | Some rs when not (Refs.is_empty rs) -> Refs.union rs acc
           | _ when is_param id ->
               let target = extend { r.target with base = Of_param id } deref in
               Refs.add { r with target } acc
           | _ -> acc)
      | Of_param _ | Of_global _ | Of_result _ -> Refs.add stored acc)
      places Refs.empty in

  (* ---- Liveness ---- *)
  (* A borrow keeps its loan live whatever its type is: an owner or a view
     need not hold a pointer. *)
  let rec carries = function
    | Const _ -> false
    | Value id as o ->
        holds p (type_of o)
        || (match Hashtbl.find_opt defs id with
            | Some { op = Borrow _ | Subslice _ | Load (_, _, Reborrow _); _ } -> true
            | Some { op = Convert { operand; _ }; _ } -> carries operand
            | _ -> false) in
  let uses_of op =
    let of_operands os acc = List.fold_left (fun acc o -> match o with
      | Value id when carries o -> Ints.add (value_key id) acc
      | _ -> acc) acc os in
    let of_place acc (place : Ir.place) = match place.root with
      | Local id when holds p place.place_ty -> Ints.add (local_key id) acc
      | _ -> acc in
    let read = match op with Store _ -> [] | op -> op_places op in
    of_operands (op_operands op) (List.fold_left of_place Ints.empty read) in
  let kills op = match op with
    | Store ({ root = Local id; path = []; _ }, _, _) | Storage_live id | Storage_dead id ->
        Some (local_key id)
    | _ -> None in
  let before (i : instr) live =
    let live = Ints.remove (value_key i.id) live in
    let live = match kills i.op with Some k -> Ints.remove k live | None -> live in
    Ints.union (uses_of i.op) live in
  let live_in = Hashtbl.create 16 in
  let live_out (b : block) =
    List.fold_left (fun acc label ->
      Ints.union acc (Option.value (Hashtbl.find_opt live_in label) ~default:Ints.empty))
      (List.fold_left (fun acc o -> match o with
         | Value id when carries o -> Ints.add (value_key id) acc
         | _ -> acc) Ints.empty (term_operands b.term))
      (successors b.term) in
  let backward = List.rev f.blocks and changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun b ->
      let live = List.fold_left (fun live i -> before i live) (live_out b)
          (List.rev b.instrs) in
      let old = Option.value (Hashtbl.find_opt live_in b.label) ~default:Ints.empty in
      if not (Ints.equal live old) then begin
        Hashtbl.replace live_in b.label live; changed := true end) backward
  done;

  (* The loans that something live was made from. Whoever holds a pointer to a
     local can also use what the local refers to. *)
  let held state id =
    Option.value (Int_map.find_opt id state.contents) ~default:Refs.empty in
  let live_loans state live =
    let rec grow seen_locals rs found =
      let found = above_refs found rs in
      let next = Ints.fold (fun id acc ->
        Refs.fold (fun r acc -> match r.target.base with
          | Of_local x when not (Ints.mem x seen_locals) -> Ints.add x acc
          | _ -> acc) (Hashtbl.find loans id).targets acc) found Ints.empty in
      if Ints.is_empty next then found
      else grow (Ints.union next seen_locals)
          (Ints.fold (fun x acc -> Refs.union acc (held state x)) next Refs.empty) found in
    grow Ints.empty (Ints.fold (fun key acc -> Refs.union acc
      (if key land 1 = 0 then refs (Value (key / 2)) else held state (key / 2))) live
      (held state escaped)) Ints.empty in

  let touched = Hashtbl.create 16 in
  let reaches_in place =
    List.exists (function Inside _ -> true | _ -> false) place.steps in
  let position id =
    let rec go n = function
      | [] -> None
      | ({ kind = Param _; local_id; _ } : local) :: rest ->
          if local_id = id then Some n else go (n + 1) rest
      | _ :: rest -> go n rest in
    go 0 f.locals in
  (* A symbol names something of one function. Outside of it, only numbers and
     parameters that never change keep their meaning. *)
  let seen_outside = map_symbols (function
    | Number n -> Number n
    | Binding id ->
        (match position id with Some n -> Argument n | None -> Any)
    | Part _ | Argument _ | Result _ | Any -> Any) in
  let touch place written =
    let add place =
      let key = seen_outside place in
      let old = Option.value (Hashtbl.find_opt touched key) ~default:false in
      Hashtbl.replace touched key (old || written) in
    match place.base with
    | Of_global _ -> add place
    | Of_local id | Of_param id when reaches_in place ->
        Option.iter (fun n -> add { place with base = Of_param n }) (position id)
    | Of_local _ | Of_param _ | Of_result _ -> () in
  let returned = ref (Some []) and settled = ref false in

  (* ---- Reports ---- *)
  let place_text (t : place) =
    let sym = function
      | Number n -> Int64.to_string n
      | Binding id -> (Hashtbl.find locals id).name
      | Part (id, fields) -> String.concat "." ((Hashtbl.find locals id).name :: fields)
      | Argument _ | Result _ | Any -> "_" in
    let base = match t.base with
      | Of_local id | Of_param id ->
          (match Hashtbl.find_opt locals id with Some l -> l.name | None -> "?")
      | Of_global g -> "@" ^ g
      | Of_result _ -> "(unknown)" in
    List.fold_left (fun acc -> function
      | At_field f -> acc ^ "." ^ f
      | At_payload c -> acc ^ " as " ^ c
      | At s -> acc ^ "[" ^ sym s ^ "]"
      | Range (a, b) -> acc ^ "[" ^ sym a ^ "..<" ^ sym b ^ "]"
      | Deref _ -> "(*" ^ acc ^ ")"
      | Inside { key = Any | Number (-1L); _ } -> "inside(" ^ acc ^ ")"
      | Inside { key; _ } -> "inside(" ^ acc ^ ", " ^ sym key ^ ")") base t.steps
    ^ if t.exact then "" else "~" in

  let check ~by_callee ~(instr : instr) ~state ~live ~call access places =
    if report <> None && !settled then begin
      (* A write through what a shared borrow was made into (B8). *)
      if access = Write then Refs.iter (fun r ->
        match Option.bind r.loan (Hashtbl.find_opt loans) with
        | Some l when not (l.exclusive || l.authority || by_callee || reaches_in r.target) ->
            Option.iter (fun add -> add
              { through = "-"; func = f.key; loc = instr.loc; made = l.at; rule = "B8";
                form = "write through a shared borrow"; certain = true; access;
                against = false; text = place_text r.target }) report
        | _ -> ()) places;
      let live_set = live_loans state live in
      Refs.iter (fun r ->
        let through = match r.loan with
          | Some id -> above Ints.empty id | None -> Ints.empty in
        Ints.iter (fun id ->
          let l = Hashtbl.find loans id in
          let is_reserved = Ints.mem id state.reserved in
          let hostile = match access with
            | Read | Share -> l.exclusive && not is_reserved
            | Reserve -> l.exclusive
            | Write | Lend | Give -> true in
          if hostile && id <> instr.id && not (Ints.mem id through) then
            Refs.iter (fun lent ->
              match overlap r.target lent.target with
              | Disjoint -> ()
              | found ->
                  let derived = match r.loan with
                    | Some own -> Ints.mem own (above Ints.empty id) | None -> false in
                  let inside = reaches_in in
                  let of_pool (t : place) = List.exists (function
                    | Inside { pool; _ } -> pool | _ -> false) t.steps in
                  let either f = f r.target || f lent.target in
                  let holder = List.exists (fun (h : loan) -> List.mem id h.others)
                      (Ints.fold (fun x acc -> Hashtbl.find loans x :: acc) live_set []) in
                  let owner_of_view = Ints.exists (fun x ->
                    let v = Hashtbl.find loans x in
                    x <> id && v.authority && Ints.mem id (above Ints.empty x)) live_set in
                  let certain = found = Overlaps in
                  let in_call = not by_callee && call l in
                  let rule =
                    if either inside || either (fun t -> t.under = Guard_held)
                       || holder || owner_of_view || l.authority
                    then "B9"
                    else if r.target.base <> lent.target.base then "B7"
                    else if in_call then "B6"
                    else if is_reserved then "E4"
                    else if derived then "B4"
                    else if l.exclusive then "B1" else "B2" in
                  let ranged (t : place) = List.exists (function
                    | Range _ -> true | _ -> false) t.steps in
                  let form =
                    if by_callee then "callee uses the place"
                    else if holder || owner_of_view then "view plus owner"
                    else if in_call || is_reserved then "call conflict"
                    else if l.range && ranged r.target then "subslice overlap"
                    else if r.loan = None then "place used by name"
                    else "local reborrow" in
                  let through =
                    if either of_pool then "pool"
                    else if either (fun t -> t.under = Guard_held) then "guard"
                    else if either inside || l.authority then "authority"
                    else if either (fun t -> t.under = Token_held) then "token" else "-" in
                  Option.iter (fun add -> add
                    { through; func = f.key; loc = instr.loc; made = l.at; rule; form; certain;
                      access; against = l.exclusive;
                      text = place_text r.target ^ " / " ^ place_text lent.target }) report)
              l.targets) live_set) places
    end;
    Refs.iter (fun r -> touch r.target (writes access || access = Reserve)) places in

  (* An authority is given to a call while a writable view of what it gives is
     live. The signature does not say whether the callee uses that; [used] is
     what its summary says it does, and that is reported on its own. *)
  let check_owner ~(instr : instr) ~state ~live used owners =
    if report <> None && !settled then
      Ints.iter (fun id ->
        let l = Hashtbl.find loans id in
        if l.exclusive then Refs.iter (fun lent -> Refs.iter (fun owner ->
          let rec below a b = match a, b with
            | [], rest -> List.exists (function Inside _ -> true | _ -> false) rest
            | x :: a, y :: b -> x = y && below a b
            | _ :: _, [] -> false in
          let through = match owner.loan with
            | Some own -> above Ints.empty own | None -> Ints.empty in
          if owner.target.base = lent.target.base && not (Ints.mem id through)
             && below owner.target.steps lent.target.steps
             && not (Refs.exists (fun u -> overlap u.target lent.target <> Disjoint) used)
          then Option.iter (fun add -> add
            { through = if List.exists (function
                  | Inside { pool; _ } -> pool | _ -> false) lent.target.steps
                then "pool" else "authority";
              func = f.key; loc = instr.loc; made = l.at; rule = "B9";
              form = "view plus owner"; certain = false; access = Share; against = true;
              text = place_text owner.target ^ " / " ^ place_text lent.target }) report)
          owners) l.targets) (live_loans state live) in

  let make_loan ?(authority = false) (i : instr) ~exclusive ~range ~holders targets =
    (* The authority is lent for as long as what is reached with it. *)
    let others = List.mapi (fun n holder ->
      let id = -1000 * (i.id + 1) - n in
      Hashtbl.replace loans id { id; exclusive = false; targets = holder; at = i.loc;
                                 range = false; authority = false; others = [] };
      id) holders in
    (match Hashtbl.find_opt loans i.id with
     | Some l -> l.targets <- Refs.union l.targets targets
     | None ->
         Hashtbl.replace loans i.id
           { id = i.id; exclusive; targets; at = i.loc; range; authority; others });
    Refs.map (fun r -> { r with loan = Some i.id }) targets in

  let limit rs =
    if Refs.cardinal rs <= 8 then rs
    else Refs.map (fun r ->
      let rec front = function
        | [] -> [] | (At _ | Range _) :: _ -> [] | s :: rest -> s :: front rest in
      { r with target = { r.target with steps = front r.target.steps; exact = false } }) rs in

  let argument arguments n =
    match List.nth_opt arguments n with Some o -> refs o | None -> Refs.empty in
  (* The place of a summary, as the caller sees it. *)
  let from_caller arguments place =
    let place = map_symbols (function
      | Argument n ->
          (match List.nth_opt arguments n with Some o -> symbol o | None -> Any)
      | s -> s) place in
    match place.base with
    | Of_param n | Of_local n ->
        let rest = match place.steps with Deref _ :: rest -> rest | s -> s in
        Refs.map (fun r ->
          { r with target = List.fold_left extend
              { r.target with exact = r.target.exact && place.exact } rest })
          (argument arguments n)
    | Of_global _ -> Refs.singleton { target = place; loan = None }
    | Of_result _ -> Refs.empty in

  (* What the result of a call refers to. *)
  let call_result ?(pool = false) ?(selects = Any) (i : instr) key arguments
      (sources : Expr_types.sources) =
    match i.ty with
    | Some ty when holds p ty ->
        let arg = argument arguments in
        let authorities, data = match sources with
          | From { authorities; data } -> (authorities, data)
          | No_borrow -> ([], [])
          | Unknown -> ([], List.mapi (fun n _ -> n) arguments) in
        let known = match Option.bind key (Hashtbl.find_opt p.summaries) with
          | Some { returns = Some places; _ } ->
              (* A function with loan_transfer ties its result to another
                 parameter than its body does. The signature decides. *)
              let declared place = match place.base with
                | Of_param n -> List.mem n authorities || List.mem n data
                | _ -> true in
              Some (List.fold_left (fun acc place ->
                if declared place then Refs.union acc (from_caller arguments place) else acc)
                Refs.empty places)
          | _ -> None in
        let inside = List.fold_left (fun acc n ->
          Refs.union acc (Refs.map (fun r ->
            { r with target = extend r.target (Inside { pool; key = selects }) }) (arg n)))
          Refs.empty authorities in
        let reaches_in (r : reference) = reaches_in r.target in
        let targets = match known with
          | Some rs when not pool && Refs.exists reaches_in rs -> rs
          | Some rs when not pool && not (Refs.is_empty rs) -> Refs.union rs inside
          | _ ->
              List.fold_left (fun acc n -> Refs.union acc (Refs.map (fun r ->
                { r with target = { r.target with exact = false } }) (arg n))) inside data in
        if Refs.is_empty targets then (Refs.empty, false)
        else if is_raw ty then (targets, false)
        else (make_loan ~authority:(authorities <> []) i ~exclusive:(lends_writable p ty)
                ~range:false ~holders:[] targets, true)
    | _ -> (Refs.empty, false) in

  let step state live_after (next_call : int -> loan -> bool) (i : instr) =
    let live_now = Ints.union (uses_of i.op) live_after in
    let access ?(by_callee = false) ?(live = live_after) kind places =
      check ~by_callee ~instr:i ~state ~live ~call:(next_call i.id) kind places in
    let set rs = Hashtbl.replace values i.id
        (limit (Refs.union rs
           (Option.value (Hashtbl.find_opt values i.id) ~default:Refs.empty))) in
    let update id rs contents = Int_map.add id rs contents in
    let weak id rs state =
      if Refs.is_empty rs then state
      else { state with contents = Int_map.update id (fun old ->
        Some (limit (Refs.union rs (Option.value old ~default:Refs.empty)))) state.contents } in
    let use_holders holders = List.iter (access Read) holders in
    let store (place : Ir.place) places rs state = match place with
      | { root = Local id; path = []; _ } -> { state with contents = update id rs state.contents }
      | _ ->
          Refs.fold (fun r state -> match r.target.base with
            | Of_local id -> weak id rs state
            | Of_param _ | Of_global _ | Of_result _ -> weak escaped rs state) places state in
    let borrow kind phase holders places ~range = match (kind : borrow_kind) with
      | Raw -> access Read places; set places; state
      | Shared | Exclusive ->
          let exclusive = kind = Exclusive in
          let reserve = exclusive && phase = Reserved in
          access (if reserve then Reserve else if exclusive then Lend else Share) places;
          set (make_loan i ~exclusive ~range ~holders places);
          if reserve then { state with reserved = Ints.add i.id state.reserved }
          else state in
    let call ?pool ?selects key arguments sources =
      let rs, is_loan = call_result ?pool ?selects i key arguments sources in
      let lent = if is_loan then (Hashtbl.find loans i.id).targets else Refs.empty in
      (* What the callee only lends to its caller is checked as a borrow here. *)
      let is_lent place = Refs.exists (fun r -> r.target = place) lent in
      let summary = Option.bind key (Hashtbl.find_opt p.summaries) in
      let used = ref Refs.empty in
      if pool = None then Option.iter (fun { touches; _ } ->
        List.iter (fun (place, written) ->
          Refs.iter (fun r ->
            if not (is_lent r.target) then begin
              used := Refs.add r !used;
              access ~by_callee:true ~live:live_now (if written then Write else Read)
                (Refs.singleton r) end)
            (from_caller arguments place)) touches) summary;
      if pool = None && not is_loan then
        List.iteri (fun n _ -> check_owner ~instr:i ~state ~live:live_now !used
          (argument arguments n)) arguments;
      (* A borrow of what an authority gives is a new use of it (B9). *)
      if is_loan then begin
        let l = Hashtbl.find loans i.id in
        let fresh = Refs.filter (fun r ->
          (match r.target.base with Of_global _ -> r.loan = None | _ -> false)
          || reaches_in r.target) l.targets in
        access (if l.exclusive then Lend else Share) fresh
      end;
      set rs; state in
    match i.op with
    | Storage_live id | Storage_dead id ->
        { state with contents = Int_map.remove id state.contents }
    | Load (place, how, use) ->
        let places, holders = resolve place in
        use_holders holders;
        let holding = holds p place.place_ty in
        access (match how, use with
          | Atomic _, _ -> Read
          | _, Move -> Give
          | _ -> Read) places;
        if not holding then state
        else begin
          let rs = content state place.place_ty places in
          match use with
          | Copy | Move | Reborrow (Raw, _) -> set rs; state
          | Reborrow (kind, phase) ->
              let exclusive = kind = Exclusive in
              let reserve = exclusive && phase = Reserved in
              access (if reserve then Reserve else if exclusive then Lend else Share) rs;
              set (make_loan i ~exclusive ~range:false ~holders rs);
              if reserve then { state with reserved = Ints.add i.id state.reserved } else state
        end
    | Store (place, how, v) ->
        let places, holders = resolve place in
        use_holders holders;
        access (match how with Atomic _ -> Read | Plain | Volatile -> Write) places;
        store place places (refs v) state
    | Exchange (place, v) ->
        let places, holders = resolve place in
        use_holders holders; access Write places;
        set (content state place.place_ty places); store place places (refs v) state
    | Borrow (kind, phase, place) ->
        let places, holders = resolve place in
        use_holders holders;
        borrow kind phase holders places ~range:false
    | Subslice { kind; phase; base; lo; hi; _ } ->
        let places, holders = resolve base in
        use_holders holders;
        let places = Refs.map (fun r ->
          { r with target = extend r.target (Range (symbol lo, symbol hi)) }) places in
        borrow kind phase holders places ~range:true
    | Activate id ->
        let own = Refs.map (fun r -> { r with loan = Some id })
            (match Hashtbl.find_opt loans id with
             | Some l -> l.targets | None -> Refs.empty) in
        let state = { state with reserved = Ints.remove id state.reserved } in
        check ~by_callee:false ~instr:i ~state ~live:live_after
          ~call:(next_call i.id) Lend own;
        state
    | Convert { operand; _ } | Component (operand, _) -> set (refs operand); state
    | Binary { left; right; _ } when is_raw (type_of (Value i.id)) || i.ty <> None ->
        (* An address with something added is somewhere in the same place. *)
        let moved = Refs.map (fun r -> { r with target = { r.target with exact = false } })
            (Refs.union (refs left) (refs right)) in
        (match i.ty with
         | Some t when holds p t -> set moved
         | _ -> ()); state
    | Aggregate (_, os) | Mint (_, os) ->
        set (List.fold_left (fun acc o -> Refs.union acc (refs o)) Refs.empty os); state
    | Copy_range { target; source } -> access Read (refs source); access Write (refs target); state
    | Zero_range target -> access Write (refs target); state
    | Slice_equal (a, b) -> access Read (refs a); access Read (refs b); state
    | Atomic_op { address; _ } -> access Read (refs address); state
    | Discriminant place ->
        let places, holders = resolve place in
        use_holders holders; access Read places; state
    | Call { callee; arguments; sources } ->
        call
          (match callee with Direct key -> Some key | Extern _ | Indirect _ -> None)
          arguments sources
    | Pool { body; arguments; sources; spec } ->
        (* The same authority and key give the same element. *)
        let selects = match spec.action, arguments with
          | Element _, [_] -> Number (-1L)
          | Element _, _ :: rest -> symbol (List.nth rest (List.length rest - 1))
          | _ -> Any in
        call ~pool:true ~selects (Some body) arguments sources
    | Protocol { body; arguments; sources; _ } ->
        call (Some body) arguments sources
    | Dma (Cpu_slice { token; _ }) ->
        let rs = Refs.map (fun r -> { r with target = extend r.target
          (Inside { pool = false; key = Number (-1L) }) }) (refs token) in
        access Lend rs;
        set (make_loan ~authority:true i ~exclusive:true ~range:false ~holders:[] rs); state
    | Cpu_end id ->
        access Give (Refs.singleton { loan = None; target =
          { base = Of_local id; steps = []; exact = true; under = Plainly } }); state
    | _ -> state in

  (* ---- The walk ---- *)
  let blocks = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace blocks b.label b) f.blocks;
  let entry = (List.hd f.blocks).label in
  let incoming = Hashtbl.create 16 in
  Hashtbl.replace incoming entry { contents = Int_map.empty; reserved = Ints.empty };
  let no_call _ _ = false in
  let walk ~check_calls b =
    let count = List.length b.instrs in
    let after = Array.make (count + 1) Ints.empty in
    let instrs = Array.of_list b.instrs in
    after.(count) <- live_out b;
    for n = count - 1 downto 0 do after.(n) <- before instrs.(n) after.(n + 1) done;
    let state = ref (Hashtbl.find incoming b.label) in
    Array.iteri (fun n i ->
      (* Whether the conflict is between two arguments of one call: the loan is
         an argument of the call this instruction prepares, and ends there. *)
      let next_call = if not check_calls then no_call else fun id l ->
        let rec find m = if m >= count then false
          else match instrs.(m).op with
            | Call { arguments; _ } | Pool { arguments; _ } | Protocol { arguments; _ }
              when List.mem (Value l.id) arguments
                   || List.exists (fun o -> Refs.exists (fun r -> r.loan = Some l.id) (refs o))
                     arguments ->
                (match i.op with
                 | Activate own -> List.mem (Value own) arguments
                 | _ ->
                     List.mem (Value id) arguments
                     || List.exists (fun o -> Refs.exists (fun r -> r.loan = Some id) (refs o))
                       arguments
                     || m > n && not (Ints.mem l.id !state.reserved))
                && not (Ints.mem l.id (live_loans !state after.(m + 1)))
            | _ -> find (m + 1) in
        find n in
      state := step !state after.(n + 1) next_call i) instrs;
    !state in
  let pending = Queue.create () and visits = Hashtbl.create 16 in
  Queue.add entry pending;
  while not (Queue.is_empty pending) do
    let b = Hashtbl.find blocks (Queue.pop pending) in
    let state = walk ~check_calls:false b in
    List.iter (fun label ->
      let n = Option.value (Hashtbl.find_opt visits label) ~default:0 in
      let joined = match Hashtbl.find_opt incoming label with
        | None -> state | Some old -> join old state in
      let same = match Hashtbl.find_opt incoming label with
        | None -> false | Some old -> equal old joined in
      if not same && n < 60 then begin
        Hashtbl.replace visits label (n + 1);
        Hashtbl.replace incoming label joined;
        Queue.add label pending end) (successors b.term)
  done;
  settled := true;
  let finish () = List.iter (fun b ->
    if Hashtbl.mem incoming b.label then begin
      ignore (walk ~check_calls:true b);
      match b.term with
      | Return (Some o) when holds p (type_of o) ->
          let rs = refs o in
          if Refs.is_empty rs then returned := None
          else Refs.iter (fun r ->
            let add place = let place = seen_outside place in
              returned := Option.map (fun ps ->
              if List.mem place ps then ps else place :: ps) !returned in
            match r.target.base with
            | Of_global _ -> add r.target
            | Of_param id | Of_local id ->
                (match position id with
                 | Some n -> add { r.target with base = Of_param n }
                 | None -> returned := None)
            | Of_result _ -> returned := None) rs
      | _ -> ()
    end) f.blocks in
  finish ();
  let touches = Hashtbl.fold (fun place written acc -> (place, written) :: acc) touched [] in
  (* A callee's own callees count too. *)
  let inherited = List.concat_map (fun b -> List.concat_map (fun (i : instr) ->
    let key = match i.op with
      | Call { callee = Direct key; _ } | Pool { body = key; _ } | Protocol { body = key; _ } ->
          Some key
      | _ -> None in
    match Option.bind key (Hashtbl.find_opt p.summaries) with
    | Some s -> List.filter (fun ((place : place), _) -> match place.base with
        | Of_global _ -> true | _ -> false) s.touches
    | None -> []) b.instrs) f.blocks in
  let all = Hashtbl.create 16 in
  List.iter (fun (place, written) ->
    let old = Option.value (Hashtbl.find_opt all place) ~default:false in
    Hashtbl.replace all place (old || written)) (touches @ inherited);
  (* Many parts of one global are the whole of it. *)
  let per_global = Hashtbl.create 16 in
  Hashtbl.iter (fun place written ->
    let old = Option.value (Hashtbl.find_opt per_global place.base) ~default:[] in
    Hashtbl.replace per_global place.base ((place, written) :: old)) all;
  let touches = Hashtbl.fold (fun base parts acc ->
    if List.length parts <= 24 then parts @ acc
    else
      let part written = List.filter (fun (_, w) -> w = written) parts in
      List.filter_map (fun written -> if part written = [] then None else
        Some ({ base; steps = []; exact = false;
                under = (match part written with
                  | (first, _) :: rest
                    when List.for_all (fun ((x : place), _) -> x.under = first.under) rest ->
                      first.under
                  | _ -> Plainly) }, written))
        [false; true] @ acc) per_global [] in
  { touches; returns = !returned }

(* ---- The program -------------------------------------------------------- *)

let callees (f : func) = List.concat_map (fun b -> List.filter_map (fun (i : instr) ->
  match i.op with
  | Call { callee = Direct key; _ } | Pool { body = key; _ } | Protocol { body = key; _ } ->
      Some key
  | _ -> None) b.instrs) f.blocks

let findings (program : Ir.program) =
  let table n = Hashtbl.create n in
  let p = { functions = table 1024; structs = table 256; variants = table 64;
            holding = table 256; summaries = table 1024 } in
  List.iter (fun (f : func) -> Hashtbl.replace p.functions f.key f) program.functions;
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace p.structs name (List.map snd fields)
    | Variant { name; types; cases; _ } ->
        Hashtbl.replace p.variants name (types, List.filter_map snd cases)
    | Enum _ | View _ | Opaque _ -> ()) program.declarations;
  (* Callees first. The second round is for recursion. *)
  let seen = Hashtbl.create 1024 and order = ref [] in
  let rec visit key = match Hashtbl.find_opt p.functions key with
    | Some f when not (Hashtbl.mem seen key) ->
        Hashtbl.replace seen key (); List.iter visit (callees f); order := f :: !order
    | _ -> () in
  List.iter (fun (f : func) -> visit f.key) program.functions;
  let order = List.rev !order in
  let round report = List.iter (fun (f : func) ->
    if f.blocks <> [] then Hashtbl.replace p.summaries f.key (analyse p f ~report)) order in
  round None;
  let found = Hashtbl.create 256 in
  round (Some (fun x ->
    (* Two arguments of one call are one conflict, whichever is seen first. *)
    let first, second = if x.form = "call conflict"
      then (min x.loc x.made, max x.loc x.made) else (x.loc, x.made) in
    let key = (x.func, first, second, x.rule, x.form) in
    match Hashtbl.find_opt found key with
    | Some old when old.certain || not x.certain -> ()
    | _ -> Hashtbl.replace found key x));
  List.sort compare (Hashtbl.fold (fun _ x acc -> x :: acc) found [])

let access_text = function
  | Read -> "read" | Write -> "write" | Share -> "shared borrow"
  | Lend -> "exclusive borrow" | Reserve -> "exclusive argument" | Give -> "move"

let write file program =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  Out_channel.with_open_bin file (fun out ->
    output_string out
      "rule\tform\toverlap\tthrough\tat\taccess\tmade\tloan\tfunction\tplaces\n";
    List.iter (fun x ->
      Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" x.rule x.form
        (if x.certain then "certain" else "unproven") x.through (at x.loc) (access_text x.access)
        (at x.made) (if x.against then "exclusive" else "shared") x.func x.text)
      (findings program))
