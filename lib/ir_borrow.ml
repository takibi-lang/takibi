(* GitHub issue #2135, step 1: a list of what breaks the rules for borrows
   (docs/MEMORY_MODEL.md, B1 to B9, E4 and F5), computed on the common IR for all
   paths. docs/BORROW_LIST.md describes it and names the rows that refuse a
   program ([refused]).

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
  | Deref of { slice : bool; copies_slice : bool }
      (* What a stored slice or pointer refers to. [slice]: what was loaded is a
         slice. [copies_slice]: it is a value with a slice inside, which takes
         that slice along (B7). *)
  | Guarded of string
      (* On a guard: the field "S.f" of whichever S the guard protects. An
         access of a guarded field refers to its record and to this, so two
         records that may be one are not two places (GitHub issue #2135). *)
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

(* A parameter that holds an owner or witness, in a function that can end a
   guard it receives (GitHub issue #2596). Its tie is a loan of the guards, and
   what the parameter holds refers through that loan to no memory: an
   [Of_result] number that no instruction has. *)
let tie_base = -2_000_000_000
let param_tie local_id = tie_base - local_id
let no_memory base = match base with
  | Of_result n -> n <= tie_base
  | Of_local _ | Of_param _ | Of_global _ -> false

(* What a slice that was stored in a global refers to is not known (B7). *)
let from_global p = match p.base with
  | Of_global _ -> List.exists (function
      | Deref { slice; copies_slice } -> slice || copies_slice
      | At_field _ | At_payload _ | At _ | Range _ | Guarded _ | Inside _ -> false) p.steps
  | _ -> false

(* The four forms of B5, and nothing cleverer. *)
let overlap a b =
  let leads_on = List.exists (function
    | Deref _ | Inside _ | Guarded _ -> true | _ -> false) in
  let whole_a = not a.exact && a.steps = [] and whole_b = not b.exact && b.steps = [] in
  let rec go unsure a b = match a, b with
    (* A pointer or an authority is not the memory it leads to. A place that
       stands for all its parts can be that memory (#2297). *)
    | [], rest when leads_on rest -> if whole_a then Unproven else Disjoint
    | rest, [] when leads_on rest -> if whole_b then Unproven else Disjoint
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
         | _ when lo = lo' && hi = hi' && lo <> Any && hi <> Any -> go unsure a b
         | _ -> go (unsure || lo <> lo' || lo = Any || a <> [] || b <> []) a b)
    | Deref _ :: a, Deref _ :: b -> go unsure a b
    | Guarded f :: a, Guarded g :: b -> if f = g then go unsure a b else Disjoint
    (* It is compared with another access of a guarded field only. *)
    | Guarded _ :: _, _ | _, Guarded _ :: _ -> Disjoint
    | Inside { key = Number i; _ } :: _, Inside { key = Number j; _ } :: _
      when i <> j && i >= 0L && j >= 0L -> Disjoint
    | Inside x :: a, Inside y :: b -> go (unsure || x.key = Any || x.key <> y.key) a b
    | _ -> Unproven in
  (* A local's own storage: nothing stored in a global refers to it (F5). *)
  let own_local p = match p.base with
    | Of_local _ -> not (leads_on p.steps)
    | Of_result _ -> no_memory p.base
    | Of_param _ | Of_global _ -> false in
  if a.base <> b.base then
    (if from_global a && not (own_local b) || from_global b && not (own_local a)
     then Unproven else Disjoint)
  else match go false a.steps b.steps with
    | Overlaps when not (a.exact && b.exact) -> Unproven
    | found -> found

(* The same for two parts of one slice, as [routes] below finds them. *)
let apart v a b =
  let whole steps = { base = Of_local v; steps; exact = true; under = Plainly } in
  overlap (whole a) (whole b) = Disjoint

let map_symbols forget place =
  { place with steps = List.map (function
      | At s -> At (forget s) | Range (a, b) -> Range (forget a, forget b)
      | Inside x -> Inside { x with key = forget x.key }
      | (At_field _ | At_payload _ | Deref _ | Guarded _) as step -> step) place.steps }

let rec has_symbol test = function
  | [] -> false
  | At s :: rest -> test s || has_symbol test rest
  | Range (a, b) :: rest -> test a || test b || has_symbol test rest
  | Inside x :: rest -> test x.key || has_symbol test rest
  | (At_field _ | At_payload _ | Deref _ | Guarded _) :: rest -> has_symbol test rest

let is_argument = function Argument _ -> true | _ -> false
let of_function = function Number _ | Any -> false | _ -> true

let max_steps = 12

let extend place step =
  let into_memory = match step with
    | Deref _ | Inside _ | Guarded _ -> true | _ -> false in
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
  view : bool;
      (* A raw pointer that an authority gives, `*T @ owner`. It may alias
         anything, so it conflicts with no access, but the record has to stay
         for as long as it is used. *)
  raw : bool;                  (* made for a raw pointer, `&x as *T` (#2414) *)
  owners : Ast.type_expr list; (* the types of those authorities *)
  number : bool;
      (* An address that an authority gave, kept as a number. It conflicts with
         no access, but it may not be used after the authority. *)
  others : int list;           (* loans of the authorities on its path *)
  spelled : spelled option;    (* the place as a part of what it is made from *)
}

(* A part of what a value refers to: fields, indices and ranges only. When the
   value was just loaded from a local, that local is known too. Two parts of one
   local's slice are compared without knowing what the slice refers to. *)
and spelled = { holder : int option; part : step list }

type access =
  | Read
  | Write
  | Share      (* a new shared borrow *)
  | Lend       (* a new exclusive borrow *)
  | Reserve    (* the same as an argument, before its call *)
  | Give       (* an authority or owner is moved away *)
  | End        (* the lent place ends *)
  | Keep       (* the borrow is stored where it outlives the call *)
  | Return_it  (* the borrow is the result *)

let ends_record = "callee ends the record"
let changes_witness = "callee changes the witness"

let writes = function Write | Lend | Give | End -> true
                      | Read | Share | Reserve | Keep | Return_it -> false

(* What was made from an authority that ends, and where it is used after that. *)
type later = {
  fact : string option;
      (* The type of a witness that was made under a lent guard and does not say
         that it outlives it. *)
  parameter : bool;            (* [fact] came in as a parameter beside the guard *)
  derived : string;
  what : string;               (* slice, pointer, value *)
  owner : string;              (* or the kind of a witness *)
  ending : string;             (* what happens to it, or to its record *)
  used : Ast.loc;
}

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
  one_call : bool;             (* both are operands of one call *)
  ended : (string * string) option;
      (* The access and a reference or slice that is used again afterwards
         cannot both be right, or nothing shows that they are apart. Not for a
         loan of a raw pointer, nor when the access may go through the loan
         itself. The two places as the program spells them. *)
  moved : string;              (* the kind of the owner that is moved away *)
  later : later option;        (* for what ends an authority or its record *)
  text : string;
}

type summary = {
  touches : (place * bool) list;
      (* Globals, and what an authority in a parameter gives. True: written or
         lent. *)
  returns : place list option;        (* over globals and parameters; None: not known *)
  keeps : (int * int option) list;
      (* What this parameter refers to is stored behind that one; None: in a
         global, or where it is not known. *)
  ends : string list;
      (* The kinds of authority whose records it can end (record_mutates_KIND),
         itself or in what it calls. *)
}

type program = {
  functions : (string, func) Hashtbl.t;
  structs : (string, Ast.type_expr list) Hashtbl.t;
  variants : (string, string list * Ast.type_expr list) Hashtbl.t;
  holding : (Ast.type_expr, bool) Hashtbl.t;
  summaries : (string, summary) Hashtbl.t;
  externs : (string, Ast.type_expr option list) Hashtbl.t;
  kinds : string list;          (* every KIND of record_mutates_KIND *)
  pins : string list;           (* the types of the pins of the region pools *)
  guards : (string, unit) Hashtbl.t;      (* the types of the guards of locks *)
  facts : (Ast.type_expr, string option) Hashtbl.t;  (* [fact_in], remembered *)
  lends_guard : (Ast.type_expr, bool) Hashtbl.t;     (* [has_guard], the same *)
  changes : (string * (string, unit) Hashtbl.t Lazy.t) list;
      (* for a KIND of changes_witness_KIND, the functions that reach one *)
}

let ends_directly (f : func) = List.filter_map Effect_rules.record_mutation_annotation f.effects

(* ---- Types -------------------------------------------------------------- *)

(* These stand for memory they give no pointer to. *)
let io_spans = ["IoReadSpan"; "IoWriteSpan"]
let spans = "DmaDeviceSpan" :: io_spans

(* Whether a value of this type can hold a pointer, reference or slice. *)
let rec holds p t = match Hashtbl.find_opt p.holding t with
  | Some known -> known
  | None ->
      let named name = List.mem name spans || match Hashtbl.find_opt p.structs name with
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

let is_raw t = match Ir_lower.shape t with
  | TypePtr _ | TypeAlignedPtr _ -> true | _ -> false

(* The same without `linear opaque` pointers and the like: such a pointer is
   the authority itself, and storing it moves it. *)
let rec borrows p t =
  let parts = match Ir_lower.shape t with
    | TypeArray (t, _) -> Some [t]
    | TypeTuple ts -> Some ts
    | TypeNamed name | TypeIndexed (name, _) | TypeVariant (name, _, []) when not (List.mem name spans) ->
        (match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
         | Some fields, _ -> Some fields | None, Some (_, payloads) -> Some payloads | _ -> None)
    | _ -> None in
  holds p t && match parts with
    | Some parts -> List.exists (borrows p) parts
    | None -> not (is_raw t && Ir_lower.is_owning t)

let rec lends_writable p t = match Ir_lower.shape t with
  | TypeRefMut _ | TypeSlice (_, _, SliceWritable) -> true
  | TypeRef _ | TypeSlice _ -> false
  | TypeTuple ts -> List.exists (lends_writable p) ts
  | TypeVariant (_, _, args) when List.exists (lends_writable p) args -> true
  | TypeNamed name | TypeIndexed (name, _) | TypeVariant (name, _, _) ->
      let parts = match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
        | Some fields, _ -> fields | None, Some (_, payloads) -> payloads | _ -> [] in
      List.exists (fun t -> holds p t && lends_writable p t) parts
  | _ -> false

(* Whether a value of the type has a reference or a slice in it, not only raw
   pointers. *)
let rec has_reference p t = match Ir_lower.shape t with
  | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
  | TypeArray (t, _) -> has_reference p t
  | TypeTuple ts -> List.exists (has_reference p) ts
  | TypeVariant (_, _, args) when List.exists (has_reference p) args -> true
  | TypeNamed name | TypeIndexed (name, _) | TypeVariant (name, _, _) ->
      let parts = match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
        | Some fields, _ -> fields | None, Some (_, payloads) -> payloads | _ -> [] in
      List.exists (fun t -> holds p t && has_reference p t) parts
  | _ -> false

(* Whether a value of the type has a slice in it. A pointer's target is not part
   of the value. *)
let rec has_slice p t = match Ir_lower.shape t with
  | (TypeSlice _) [@catch_all "a slice of anything"] -> true
  | TypeArray (t, _) -> has_slice p t
  | TypeTuple ts -> List.exists (has_slice p) ts
  | TypeVariant (_, _, args)
    when List.exists (has_slice p) args -> true
  | (TypeNamed name | TypeIndexed (name, _) | TypeVariant (name, _, _)
    | TypeGenericInst (name, _)) [@catch_all "the parts are those of the declaration"] ->
      let parts = match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
        | Some fields, _ -> fields | None, Some (_, payloads) -> payloads | _ -> [] in
      List.exists (fun t -> holds p t && has_slice p t) parts
  | _ [@catch_all "no other type has a slice inside it"] -> false

(* Whether a value of the type can have a [kind] in it. *)
let contains p kind t =
  let rec visit seen t = match Ir_lower.shape t with
    | TypeArray (t, _) -> visit seen t
    | TypeTuple ts -> List.exists (visit seen) ts
    | TypeView (name, _) -> name = kind
    | TypeNamed name | TypeIndexed (name, _) -> name = kind || inside seen name
    | TypeVariant (name, _, args) | TypeGenericInst (name, args) ->
        inside seen name || List.exists (visit seen) args
    | _ -> false
  and inside seen name = not (List.mem name seen)
    && List.exists (visit (name :: seen))
         (match Hashtbl.find_opt p.structs name, Hashtbl.find_opt p.variants name with
          | Some fields, _ -> fields | None, Some (_, payloads) -> payloads
          | None, None -> []) in
  visit [] t

(* ---- What is known only under a guard ------------------------------------ *)

(* The types of the guards of locks: what a `lock_guard_*` function returns,
   what is declared with `guards(S.lock)`, and what some access of guarded
   storage is made with. An authority that a guarded_by names holds no lock. *)
let lock_guard_types (program : Ir.program) =
  let found = Hashtbl.create 32 in
  let add name = Hashtbl.replace found name () in
  Hashtbl.iter (fun name _ ->
    if not (Hashtbl.mem Expr_types.guard_holders name) then add name) Expr_types.lock_guards;
  Hashtbl.iter (fun name _ -> add name) Guarded_registry.clauses;
  let holder (place : Ir.place) = Option.iter add (match Ir_lower.shape place.place_ty with
    | TypeIndexed (name, _) | TypeNamed name | TypeView (name, _) -> Some name
    | _ [@catch_all "a guard has a type with a name"] -> None) in
  List.iter (fun (f : func) -> List.iter (fun b -> List.iter (fun (i : instr) ->
    List.iter (fun (place : Ir.place) -> List.iter (function
      | Under (Guard { holder = guard; lock = (Global_lock _ | Lock_place _) }) ->
          holder guard
      | Under (Guard { lock = Holder; _ } | Cpu _ | Stopped _ | Slot_token _)
      | Field _ | Index _ | Case _ | View_as _ -> ())
      place.path) (op_places i.op)) b.instrs) f.blocks) program.functions;
  found

let rec lent = function
  | Ast.TypeBorrow t | TypeBorrowMut t | TypeSink t | TypeRef t | TypeRefMut t -> lent t
  | t -> t

(* Whether a value of the type is the guard of a lock, or stores one, a case
   of a variant included. *)
let has_guard p t =
  let t = lent t in
  match Hashtbl.find_opt p.lends_guard t with
  | Some known -> known
  | None ->
      let rec visit seen t = match Ir_lower.shape t with
        | TypeView (name, _) -> Hashtbl.mem p.guards name
        | TypeNamed name | TypeIndexed (name, _) ->
            Hashtbl.mem p.guards name
            || not (List.mem name seen) && List.exists (visit (name :: seen))
                 (Option.value (Hashtbl.find_opt p.structs name) ~default:[])
        | TypeTuple ts -> List.exists (visit seen) ts
        | TypeVariant (name, _, args) | TypeGenericInst (name, args) ->
            not (List.mem name seen)
            && (match Hashtbl.find_opt p.variants name with
              | Some (types, payloads) when List.compare_lengths types args = 0 ->
                  List.exists (fun payload -> visit (name :: seen)
                    (Generic_variant.substitute (List.combine types args) payload)) payloads
              | Some (_, payloads) -> List.exists (visit (name :: seen)) payloads
              | None -> List.exists (visit (name :: seen)) args)
        | _ [@catch_all "a guard is lent as itself or in a struct, tuple or variant"] -> false in
      let known = visit [] t in
      Hashtbl.replace p.lends_guard t known; known

(* The owner or witness in a value of the type that says nothing about
   outliving a guard (GitHub issue #2140). A guard is none. *)
let fact_in p t = match Hashtbl.find_opt p.facts t with
  | Some known -> known
  | None ->
      let rec visit seen t = match Ir_lower.shape t with
        | TypeTuple ts -> List.find_map (visit seen) ts
        | TypeArray (t, _) -> visit seen t
        | TypeVariant (name, _, args) | TypeGenericInst (name, args) ->
            if List.mem name seen then None
            else
              let payloads = match Hashtbl.find_opt p.variants name with
                | Some (types, payloads) when List.compare_lengths types args = 0 ->
                    List.map (Generic_variant.substitute (List.combine types args)) payloads
                | Some (_, payloads) -> payloads
                | None -> args in
              List.find_map (visit (name :: seen)) payloads
        | TypePtr t | TypeAlignedPtr (_, t) as pointer ->
            (match Ir_lower.shape t with
             | TypeNamed name when Ir_lower.is_owning pointer
                 && not (Guarded_registry.outlives_guard name) -> Some name
             | _ [@catch_all "only a pointer to an opaque struct is an owner"] -> None)
        | TypeNamed name | TypeIndexed (name, _) | TypeView (name, _) as t ->
            if Hashtbl.mem p.guards name || Guarded_registry.outlives_guard name then None
            else if Ir_lower.is_owning t then Some name
            else if List.mem name seen then None
            else List.find_map (visit (name :: seen))
                (Option.value (Hashtbl.find_opt p.structs name) ~default:[])
        | _ [@catch_all "a scalar, a borrow or a slice owns nothing"] -> None in
      let known = if lent t == t then visit [] t else None in
      Hashtbl.replace p.facts t known; known

(* Whether a value of the type carries a guard beside an owner or a witness
   that says nothing about outliving one, in a tuple, a struct or a variant
   case (GitHub issue #2831). A guard is not looked into. *)
let guard_beside_fact p t =
  let rec visit seen t = match Ir_lower.shape t with
    | TypeTuple ts -> pair seen ts
    | TypeArray (t, _) -> visit seen t
    | TypeVariant (name, _, args) | TypeGenericInst (name, args) ->
        not (List.mem name seen) && not (Hashtbl.mem p.guards name)
        && let payloads = match Hashtbl.find_opt p.variants name with
             | Some (types, payloads) when List.compare_lengths types args = 0 ->
                 List.map (Generic_variant.substitute (List.combine types args)) payloads
             | Some (_, payloads) -> payloads
             | None -> args in
           List.exists (visit (name :: seen)) payloads
    | TypeNamed name | TypeIndexed (name, _) ->
        not (List.mem name seen) && not (Hashtbl.mem p.guards name)
        && (match Hashtbl.find_opt p.structs name with
            | Some fields -> pair (name :: seen) fields
            | None -> false)
    | _ [@catch_all "nothing else holds two values side by side"] -> false
  and pair seen ts =
    List.exists (has_guard p) ts
    && List.exists (fun t -> not (has_guard p t) && fact_in p t <> None) ts
    || List.exists (visit seen) ts in
  lent t == t && visit [] t

let untied_beside_guard = "a guard beside a value that cannot be tied to it"

let is_pointer t = match Ir_lower.shape t with
  | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeSlice _ -> true
  | _ -> false

(* ---- An authority outlives its guards ----------------------------------- *)

(* A guard is a linear value that a function's signature ties to an authority
   it borrows, `-> Guard[id] @ id`. It holds no pointer, so it is followed here
   by itself: the authority may not end while such a guard is still to be
   consumed. A span has the same tie to the storage it was made from.

   A value is known by the instruction that made it, a parameter by its
   position. [Storage] is a local's own memory. *)
type origin = Made of int | Given of int | Storage of int

module Origins = Set.Make (struct type t = origin let compare = compare end)

type held = {
  inside : Origins.t Int_map.t;  (* the values each local holds *)
  guards : Origins.t;            (* made on some path here and not consumed *)
}

let guard_name t = match Ir_lower.shape t with
  | Ast.TypeView (name, _) | TypeIndexed (name, _) -> Some name | _ -> None

(* The guard types: what some signature ties to an authority. *)
let guard_types (program : Ir.program) = List.filter_map (fun (f : func) ->
  match f.tied_to with
  | From { authorities = _ :: _; _ } when Type_inf.is_linear_type f.ret -> guard_name f.ret
  | _ -> None) program.functions

let outlived_guard = "guard outlives its authority"
let outlives_place = "outlives its place"
let transfers_other = "loan_transfer returns another place"

(* [ends] is told every instruction where an authority in a local ends
   without being consumed: its scope ends, or another value replaces it. *)
let follow_guards p (f : func) ~guard_types ~ends ~report =
  let locals = Hashtbl.create 16 and defs = Hashtbl.create 64 in
  List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals;
  List.iter (fun b -> List.iter (fun (i : instr) -> Hashtbl.replace defs i.id i) b.instrs)
    f.blocks;
  let params = List.filter (fun (l : local) -> match l.kind with
    | Param _ -> true | Binding | Slot -> false) f.locals in
  let values = Hashtbl.create 64 and ties = Hashtbl.create 8 in
  let settled = ref false in
  let changed = ref false in
  let merge table key found =
    let old = Option.value (Hashtbl.find_opt table key) ~default:Origins.empty in
    let all = Origins.union old found in
    if not (Origins.equal old all) then begin
      changed := true; Hashtbl.replace table key all end in
  let value = function
    | Const _ -> Origins.empty
    | Value id -> Option.value (Hashtbl.find_opt values id) ~default:Origins.empty in
  let tied o = Option.value (Hashtbl.find_opt ties o) ~default:Origins.empty in
  let inside state id =
    Option.value (Int_map.find_opt id state.inside) ~default:Origins.empty in
  (* The local an argument was borrowed or converted from. *)
  let rec root = function
    | Const _ -> None
    | Value id -> (match Hashtbl.find_opt defs id with
        | Some { op = Borrow (_, _, { root = Local l; _ })
                    | Subslice { base = { root = Local l; _ }; _ }
                    | Load ({ root = Local l; _ }, _, (Copy | Reborrow _)); _ } ->
            Hashtbl.find_opt locals l
        | Some { op = Convert { operand; _ }; _ } -> root operand
        | _ -> None) in
  let name = function
    | Given n -> (List.nth params n).name
    | Storage l -> (Hashtbl.find locals l).name
    | Made id ->
        let stored = List.find_map (fun b -> List.find_map (fun (i : instr) -> match i.op with
          | Store ({ root = Local l; path = []; _ }, _, Value v) when v = id ->
              Option.map (fun (l : local) -> l.name) (Hashtbl.find_opt locals l)
          | _ -> None) b.instrs) f.blocks in
        Option.value stored ~default:"(unnamed)" in
  let made = function
    | Made id -> (Hashtbl.find defs id).loc
    | Given n -> (List.nth params n).local_loc
    | Storage l -> (Hashtbl.find locals l).local_loc in
  let row ~loc ~form ~access text guard =
    if !settled then Option.iter (fun add -> add
      { through = "authority"; func = f.key; loc; made = made guard; rule = "B3"; form;
        certain = true; access; against = false; one_call = false; ended = None; moved = ""; later = None; text }) report in
  let end_of ~loc ending guards =
    Origins.iter (fun g ->
      match Origins.choose_opt (Origins.inter (tied g) ending) with
      | Some authority when not (Origins.mem g ending) ->
          row ~loc ~form:outlived_guard ~access:End
            (name authority ^ " / " ^ name g) g
      | _ -> ()) guards in
  (* A local's own authorities, not those a borrow gave it. *)
  let owns id = match Hashtbl.find_opt locals id with
    | Some { kind = Param (Borrowed | Borrowed_mut); _ } | None -> false
    | Some l -> Ir_lower.is_owning l.local_ty in
  let local_ends state ~loc ~at id ~storage =
    let ending = if owns id then inside state id else Origins.empty in
    if not (Origins.is_empty ending) && !settled then ends at;
    end_of ~loc (if storage then Origins.add (Storage id) ending else ending) state.guards in
  let put state id found = match Int_map.find_opt id state.inside with
    | Some old when Origins.equal old found -> state
    | _ -> { state with inside = Int_map.add id found state.inside } in
  let step (state, consumed) (i : instr) =
    let give found = if not (Origins.is_empty found) then merge values i.id found in
    let own () = Origins.singleton (Made i.id) in
    let made_by_call key arguments =
      give (own ());
      let tie authority = merge ties (Made i.id) authority in
      match i.ty, Option.bind key (Hashtbl.find_opt p.functions) with
      | Some ty, Some { tied_to = From { authorities; _ }; _ }
        when authorities <> [] && Type_inf.is_linear_type ty ->
          List.iter (fun n -> Option.iter (fun o ->
            match root o with
            | None -> tie (value o)
            | Some l ->
                tie (inside state l.local_id);
                (* An authority without a name ends with this statement. *)
                if l.kind = Slot && owns l.local_id then
                  row ~loc:i.loc ~form:outlived_guard ~access:End
                    ("(unnamed) / " ^ name (Made i.id)) (Made i.id))
            (List.nth_opt arguments n)) authorities;
          { state with guards = Origins.add (Made i.id) state.guards }
      | _ -> state in
    let next = match i.op with
      | Storage_live id -> put state id Origins.empty
      | Storage_dead id ->
          local_ends state ~loc:i.loc ~at:i.id id ~storage:true;
          { state with inside = Int_map.remove id state.inside }
      | Load ({ root = Local id; path; _ }, _, use) ->
          give (inside state id);
          if use = Move && path = [] then put state id Origins.empty else state
      | Store ({ root = Local id; path; _ }, _, v) ->
          if path = [] then local_ends state ~loc:i.loc ~at:i.id id ~storage:false;
          put state id (if path = [] then value v
                        else Origins.union (value v) (inside state id))
      | Exchange ({ root = Local id; _ }, v) ->
          give (inside state id); put state id (Origins.union (value v) (inside state id))
      (* What is stored elsewhere is not followed. *)
      | Store (_, _, v) | Exchange (_, v) ->
          { state with guards = Origins.diff state.guards (value v) }
      | Consume { authority; _ } ->
          let ending = value authority in
          (* The arguments of one call are consumed together. *)
          end_of ~loc:i.loc ending (Origins.union consumed state.guards);
          { state with guards = Origins.diff state.guards ending }
      | Cpu_end id -> local_ends state ~loc:i.loc ~at:i.id id ~storage:false;
          put state id Origins.empty
      | Convert { operand; _ } | Component (operand, _) -> give (value operand); state
      | Mint (_, os) | Aggregate (_, os) ->
          give (List.fold_left (fun all o -> Origins.union all (value o)) (own ()) os); state
      | Io_span (Io_read_span o | Io_write_span o) ->
          give (own ());
          let stored_here (l : local) = match Ir_lower.shape l.local_ty, l.kind with
            | (TypeArray _ | TypeNamed _), (Binding | Slot | Param (Owned | Sunk)) -> true
            | _ -> false in
          (match root o with
           | Some l when stored_here l ->
               merge ties (Made i.id) (Origins.singleton (Storage l.local_id))
           | _ -> ());
          { state with guards = Origins.add (Made i.id) state.guards }
      | Call { callee = Direct key; arguments; _ } | Pool { body = key; arguments; _ }
      | Protocol { body = key; arguments; _ } -> made_by_call (Some key) arguments
      | _ -> (if i.ty <> None then give (own ())); state in
    let consumed = match i.op with
      | Consume { authority; _ } ->
          Origins.union consumed (Origins.inter (value authority) state.guards)
      | _ -> Origins.empty in
    (next, consumed) in
  let start = List.mapi (fun n (l : local) -> (l.local_id, Origins.singleton (Given n))) params in
  let incoming = Hashtbl.create 16 in
  Hashtbl.replace incoming (List.hd f.blocks).label
    { inside = Int_map.of_seq (List.to_seq start); guards = Origins.empty };
  let walk b =
    let state = Hashtbl.find incoming b.label in
    let state, _ = List.fold_left step (state, Origins.empty) b.instrs in
    match b.term with
    | Return result when !settled ->
        let returned = match result with Some o -> value o | None -> Origins.empty in
        Int_map.iter (fun id _ ->
          local_ends state ~loc:b.term_loc ~at:(-1) id ~storage:true) state.inside;
        let named n = match f.tied_to with
          | From { authorities; _ } -> List.mem n authorities | _ -> false in
        let unnamed text = row ~loc:b.term_loc ~form:"signature does not name it"
            ~access:Return_it text in
        let is_guard = match guard_name f.ret with
          | Some name -> List.mem name guard_types && Type_inf.is_linear_type f.ret
          | None -> false in
        Origins.iter (fun g ->
          Origins.iter (function
            | Given n when not (named n) ->
                unnamed (name (Given n) ^ " / " ^ name g) g
            | _ -> ()) (tied g);
          (* Another function made this guard. Only its signature could tell
             the caller what it still depends on. *)
          match g with
          | Given n when is_guard && not (named n) && (match f.tied_to with
              | From { authorities = _ :: _; _ } -> false | _ -> true) -> unnamed (name g) g
          | _ -> ()) returned;
        state
    | _ -> state in
  let round () = List.iter (fun b ->
    if Hashtbl.mem incoming b.label then
      let out = walk b in
      List.iter (fun label -> match Hashtbl.find_opt incoming label with
        | None -> changed := true; Hashtbl.replace incoming label out
        | Some old ->
            let known = old == out
              || Origins.subset out.guards old.guards
                 && Int_map.for_all (fun id found -> match Int_map.find_opt id old.inside with
                      | Some all -> Origins.subset found all | None -> false) out.inside in
            if not known then begin
              changed := true;
              Hashtbl.replace incoming label {
                inside = Int_map.union (fun _ a b -> Some (Origins.union a b))
                    old.inside out.inside;
                guards = Origins.union old.guards out.guards } end)
        (successors b.term)) f.blocks in
  changed := true;
  while !changed do changed := false; round () done;
  settled := true;
  List.iter (fun b -> if Hashtbl.mem incoming b.label then ignore (walk b)) f.blocks

(* ---- One function ------------------------------------------------------- *)

type state = {
  contents : Refs.t Int_map.t;   (* what each local's value refers to *)
  reserved : Ints.t;             (* loans that wait for their Activate *)
  stale : Ints.t;
      (* Loans whose places are spelled with a local or value that has changed
         since, or that were made again while an older one is still used: the
         spelling names another place now. *)
}

(* References that were stored where this function cannot follow them. *)
let escaped = -1

let join a b = {
  contents = Int_map.union (fun _ x y -> Some (Refs.union x y)) a.contents b.contents;
  reserved = Ints.union a.reserved b.reserved;
  stale = Ints.union a.stale b.stale }

let equal a b = Int_map.equal Refs.equal a.contents b.contents
                && Ints.equal a.reserved b.reserved && Ints.equal a.stale b.stale

(* Variables of the liveness analysis. *)
let value_key id = 2 * id
let local_key id = 2 * id + 1

(* A place in a summary, and whether it is written. *)
let note_touch table place written =
  match Hashtbl.find table place with
  | old -> if written && not old then Hashtbl.replace table place true
  | exception Not_found -> Hashtbl.replace table place written

let analyse p (f : func) ~ended ~report =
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
  (* An authority as the caller names it: a lent one has its parameter's type. *)
  let rec authority_type o = match o with
    | Const _ -> type_of o
    | Value id -> (match Hashtbl.find_opt defs id with
        | Some { op = Borrow (_, _, place); _ } -> place.place_ty
        | Some { op = Convert { operand; _ }; _ } -> authority_type operand
        | _ -> type_of o) in
  (* The values and locals that can hold an address as a number. *)
  let numbers = Hashtbl.create 4 and number_locals = Hashtbl.create 4 in
  let is_number = function
    | Const _ -> false | Value id -> Hashtbl.mem numbers id in
  let to_number (i : instr) = match i.op, i.ty with
    | Convert { operand; _ }, Some t -> not (holds p t) && holds p (type_of operand)
    | _ -> false in
  (* A result that holds no pointer, but that the signature ties to an argument
     all the same: `-> CpuHere borrows(span -> span)`. It is followed as such a
     number is. A scalar read from it is a copy and free of the tie. *)
  let tied_result (i : instr) = match i.op, i.ty with
    | Call { callee = Direct key; arguments; _ }, Some t when not (holds p t) ->
        (match Option.map (fun (f : func) -> f.tied_to) (Hashtbl.find_opt p.functions key) with
         | Some (From { authorities = []; data }) ->
             List.filter_map (List.nth_opt arguments) data
         | _ -> [])
    (* A fact learned under a pool's guard ends with that guard (#2140). *)
    | Pool { spec = { while_locked = true; _ }; arguments = guard :: _; _ }, Some t
      when not (holds p t) -> [guard]
    | _ -> [] in
  (* The same for a witness or an owner that a function gives while it is lent
     a guard, unless its type says that it outlives the guard. *)
  let fact_of (i : instr) = match i.op, i.ty with
    | (Call _ | Protocol _), Some t -> fact_in p t
    | _ [@catch_all "only a function makes a witness"] -> None in
  let guards_lent (i : instr) =
    if fact_of i = None then []
    else match i.op with
      | Call { arguments; _ } | Protocol { arguments; _ } ->
          let rec is_lent = function
            | Const _ -> false
            | Value id -> match Hashtbl.find_opt defs id with
                | Some { op = Borrow ((Shared | Exclusive), _, place); _ } ->
                    has_guard p place.place_ty
                | Some { op = Load (_, _, (Copy | Reborrow _)); ty = Some t; _ } ->
                    lent t != t && has_guard p t
                | Some { op = Convert { operand; _ }; _ } -> is_lent operand
                | _ [@catch_all "an operand that is no borrow lends nothing"] -> false in
          List.filter is_lent arguments
      | _ [@catch_all "only a call is lent a guard"] -> [] in
  let spelled_tie = tied_result in
  let tied_result i = match guards_lent i with
    | [] -> tied_result i
    | guards -> guards @ List.filter (fun o -> not (List.mem o guards)) (tied_result i) in
  let tied = Hashtbl.create 4 and tied_locals = Hashtbl.create 4 in
  let tied_to = Hashtbl.create 4 in   (* the arguments that such a result is tied to *)
  (* The calls that pass on a tie of what they are given. *)
  let passed = Hashtbl.create 4 in
  (* The local that a borrow lends, when what is lent is tied. *)
  let lent_tie = function
    | Const _ -> None
    | Value v -> (match Hashtbl.find_opt defs v with
        | Some { op = Borrow ((Shared | Exclusive), _,
                              { root = Local id; path; place_ty }); _ }
          when Hashtbl.mem tied_locals id
            && (path = [] || Ir_lower.is_owning place_ty) -> Some id
        | _ [@catch_all "only a borrow of a local lends a tied local"] -> None) in
  (* The loans that stand for a witness made under a guard, and its type. *)
  let facts = Hashtbl.create 4 in
  (* Those of them that only the type of the witness ties. An owner that is moved
     out of the result is judged by its own type. *)
  let by_type = Hashtbl.create 4 in
  let sheds (i : instr) = Hashtbl.length by_type > 0 && match i.op, i.ty with
    | (Load _ | Component _), Some t ->
        Ir_lower.is_owning t && not (holds p t) && fact_in p t = None
    | _ [@catch_all "nothing else takes a part of a value"] -> false in
  let each_instr f' = List.iter (fun b -> List.iter f' b.instrs) f.blocks in
  each_instr (fun i ->
    if to_number i then Hashtbl.replace numbers i.id ()
    else match tied_result i with
      | [] -> ()
      | arguments -> Hashtbl.replace numbers i.id (); Hashtbl.replace tied i.id ();
          Hashtbl.replace tied_to i.id arguments;
          if guards_lent i <> [] then
            Option.iter (fun name ->
              Hashtbl.replace facts i.id name;
              if spelled_tie i = [] then Hashtbl.replace by_type i.id ()) (fact_of i));
  (* A function that can end a guard it receives may not use afterwards what
     holds an owner or witness among its other parameters: nothing says that it
     outlives the guard (GitHub issue #2596). A guard that is lent by a shared
     borrow or a reference cannot end here. *)
  let param_facts = Hashtbl.create 4 in
  let bare_type = function
    | Ast.TypeBorrow t | TypeBorrowMut t | TypeSink t -> t
    | t [@catch_all "no other mode wraps the type of a value parameter"] -> t in
  let parameters = List.filter (fun (l : local) -> match l.kind with
    | Param _ -> true | Binding | Slot -> false) f.locals in
  let ending_guards = List.filter (fun (l : local) ->
    let t = bare_type l.local_ty in
    l.kind <> Param Borrowed && lent t == t && has_guard p t) parameters in
  let ties = if ending_guards = [] then [] else
      List.filter_map (fun (l : local) ->
        if has_guard p l.local_ty then None else
          Option.map (fun name -> (l, name)) (fact_in p (bare_type l.local_ty)))
        parameters in
  List.iter (fun ((l : local), name) ->
    let id = param_tie l.local_id in
    Hashtbl.replace facts id name;
    Hashtbl.replace by_type id ();
    Hashtbl.replace param_facts id ();
    Hashtbl.replace number_locals l.local_id ();
    Hashtbl.replace tied_locals l.local_id ()) ties;
  (* A function can return a guard beside a witness, which then ends with it
     (GitHub issue #2831). The guard is no argument: it is a part of the result,
     so the tie is made when the caller has taken the two apart into locals, at
     the later of the two stores. What cannot be followed in this way is
     refused. A guard that the function is lent says nothing about the one it
     returns, as under nested locks, so such a witness has both ties. *)
  let beside = Hashtbl.create 4 in    (* the later store -> witness local, guard local, type *)
  let untied = Hashtbl.create 4 in    (* the calls that are refused, and the type *)
  let bundles = List.concat_map (fun b -> List.filter_map (fun (i : instr) ->
    match i.ty with
    | Some t when fact_of i <> None && guard_beside_fact p t ->
        Some (b, i, t)
    | _ -> None) b.instrs) f.blocks in
  if bundles <> [] then begin
    let users = Hashtbl.create 64 in
    List.iter (fun b ->
      List.iter (fun (i : instr) -> List.iter (function
        | Value v -> Hashtbl.add users v (Some (b.label, i))
        | Const _ -> ()) (op_operands i.op)) b.instrs;
      List.iter (function
        | Value v -> Hashtbl.add users v None
        | Const _ -> ()) (term_operands b.term)) f.blocks;
    let position = Hashtbl.create 64 in
    List.iter (fun b -> List.iteri (fun n (i : instr) ->
      Hashtbl.replace position i.id n) b.instrs) f.blocks;
    (* The local that a part of the result is stored in, and where. *)
    let home b (part : instr) = match Hashtbl.find_all users part.id with
      | [] -> `Unused
      | [Some (label, ({ op = Store ({ root = Local l; path = []; _ }, _, _); _ } as store))]
        when label = b.label -> `Home (l, store)
      | _ [@catch_all "any other use loses the part"] -> `Lost in
    List.iter (fun (b, (call : instr), t) ->
      let refuse name = Hashtbl.replace untied call.id name in
      let name = Option.value (fact_in p t) ~default:"value" in
      match Ir_lower.shape t with
      | TypeTuple ts when not (List.exists (guard_beside_fact p) ts) ->
          let guards = ref [] and facts_at = ref [] and lost = ref false in
          List.iter (function
            | Some (_, ({ op = Component (_, n); _ } as part)) ->
                let t = List.nth ts n in
                let guard = has_guard p t in
                let fact = if guard then None else fact_in p t in
                if guard || fact <> None then
                  (match home b part with
                   | `Home (l, store) ->
                       if guard then guards := (l, store) :: !guards
                       else facts_at := (l, store, Option.get fact) :: !facts_at
                   | `Unused -> if guard then lost := true
                   | `Lost -> lost := true)
            | _ [@catch_all "the result is used as a whole"] -> lost := true)
            (Hashtbl.find_all users call.id);
          if !lost || !facts_at <> [] && !guards = [] then refuse name
          else List.iter (fun (witness, store, fact) ->
            let at (i : instr) = Hashtbl.find position i.id in
            List.iter (fun (guard, guard_store) ->
              let later : instr =
                if at guard_store > at store then guard_store else store in
              Hashtbl.add beside later.id (witness, guard, fact)) !guards;
            Hashtbl.replace number_locals witness ();
            Hashtbl.replace tied_locals witness ()) !facts_at
      | _ [@catch_all "only a tuple is taken apart part by part"] -> refuse name)
      bundles
  end;
  let more = ref (Hashtbl.length numbers > 0 || Hashtbl.length number_locals > 0) in
  while !more do
    more := false;
    let add table id = if not (Hashtbl.mem table id) then begin
      Hashtbl.replace table id (); more := true end in
    each_instr (fun i -> match i.op with
      | Store ({ root = Local id; _ }, _, v) when is_number v ->
          add number_locals id;
          (match v with
           | Value v when Hashtbl.mem tied v -> add tied_locals id | _ -> ())
      | Load ({ root = Local id; path; _ }, _, _) when Hashtbl.mem number_locals id ->
          let whole = Hashtbl.mem tied_locals id in
          (* An owner in a part of a tied value is tied as the whole is. *)
          let all = path = [] || Option.fold ~none:false ~some:Ir_lower.is_owning i.ty in
          if all || not whole then add numbers i.id;
          if all && whole then add tied i.id
      (* A plain part of a tied value is a copy, as one that is loaded is. *)
      | Component (Value v, _) when Hashtbl.mem tied v ->
          if Option.fold ~none:false ~some:Ir_lower.is_owning i.ty then begin
            add numbers i.id; add tied i.id end
      (* A function that takes such a witness and gives one back gives it on. *)
      | Call { arguments; _ } | Protocol { arguments; _ }
        when not (Hashtbl.mem tied i.id) && fact_of i <> None ->
          (match List.filter (function
             | Value v as o -> Hashtbl.mem tied v || lent_tie o <> None
             | Const _ -> false) arguments with
           | [] -> ()
           | given ->
               add numbers i.id; add tied i.id;
               Hashtbl.replace passed i.id ();
               Hashtbl.replace tied_to i.id given;
               Option.iter (fun name -> Hashtbl.replace facts i.id name;
                 Hashtbl.replace by_type i.id ()) (fact_of i))
      | (Binary _ | Bitnot _ | Compute _ | Convert _ | Aggregate _ | Component _) as op
        when i.ty <> Some Ast.TypeBool && List.exists is_number (op_operands op) ->
          add numbers i.id
      | _ -> ())
  done;
  (* The local that a value was loaded from, for an instruction that takes a
     part of what the value refers to: only when nothing was stored in the local
     between the two, and nothing writes it through a pointer. *)
  let exposed = Hashtbl.create 4 and pointed = Hashtbl.create 4 in
  each_instr (fun i -> match i.op with
    | Borrow (kind, _, { root = Local v; _ }) ->
        Hashtbl.replace pointed v ();
        if kind <> Shared then Hashtbl.replace exposed v ()
    | _ [@catch_all "nothing else makes a pointer to a local"] -> ());
  let loaded_from = lazy (
    let table = Hashtbl.create 16 in
    List.iter (fun b -> ignore (List.fold_left (fun known (i : instr) ->
      let part_of (place : Ir.place) = match place.root with
        | Pointee (Value v) ->
            Option.iter (Hashtbl.replace table i.id) (List.assoc_opt v known)
        | Pointee (Const _) | Local _ | Global _ -> () in
      let without v = if List.exists (fun (_, x) -> x = v) known
        then List.filter (fun (_, x) -> x <> v) known else known in
      match i.op with
      | Load ({ root = Local v; path = []; place_ty; _ }, _, _)
        when is_pointer place_ty && not (Hashtbl.mem exposed v) -> (i.id, v) :: known
      | Borrow (_, _, place) | Load (place, _, _) | Store (({ root = Pointee _; _ } as place), _, _)
      | Subslice { base = place; _ } -> part_of place; known
      | Store ({ root = Local v; _ }, _, _) | Exchange ({ root = Local v; _ }, _)
      | Storage_live v | Storage_dead v -> without v
      | _ [@catch_all "no other instruction writes a local or takes a part"] -> known) [] b.instrs))
      f.blocks;
    table) in
  (* The blocks that a path leads back to. Only in these can a loan be made
     again while the one of an earlier turn is still used. *)
  let cyclic = lazy (
    let found = Hashtbl.create 4 in
    let next = Hashtbl.create 16 in
    List.iter (fun b -> Hashtbl.replace next b.label (successors b.term)) f.blocks;
    (* Tarjan's strongly connected components. *)
    let index = Hashtbl.create 16 and low = Hashtbl.create 16 and stack = ref [] in
    let rec visit label =
      let n = Hashtbl.length index in
      Hashtbl.replace index label n; Hashtbl.replace low label n;
      stack := label :: !stack;
      List.iter (fun after ->
        if after = label then Hashtbl.replace found label ();
        if not (Hashtbl.mem index after) then visit after;
        if List.mem after !stack then
          Hashtbl.replace low label (min (Hashtbl.find low label) (Hashtbl.find low after)))
        (Hashtbl.find next label);
      if Hashtbl.find low label = n then begin
        let rec take members = match !stack with
          | top :: rest -> stack := rest;
              if top = label then top :: members else take (top :: members)
          | [] -> members in
        match take [] with
        | [_] -> ()
        | members -> List.iter (fun label -> Hashtbl.replace found label ()) members
      end in
    visit (List.hd f.blocks).label;
    found) in
  let values : (int, Refs.t) Hashtbl.t = Hashtbl.create 64 in
  (* The loans whose place is spelled with this local or value. *)
  let mentions = Hashtbl.create 16 in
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

  (* Whether something that [id] was made from, or [id] itself, is stale. *)
  let is_stale state = function
    | Some id when not (Ints.is_empty state.stale) ->
        not (Ints.disjoint (above Ints.empty id) state.stale)
    | Some _ | None -> false in
  (* What a loan is a part of, from the nearest local outwards. A stale loan is
     no part of what the local refers to now. *)
  let rec routes ?(depth = 0) state id = match Hashtbl.find_opt loans id with
    | Some ({ spelled = Some { holder; part }; _ } as l)
      when depth < 8 && not (Ints.mem id state.stale) ->
        let outer = match Refs.choose_opt l.targets with
          | Some { loan = Some parent; _ }
            when parent <> id && Refs.for_all (fun r -> r.loan = Some parent) l.targets ->
              List.map (fun (v, steps) -> (v, steps @ part))
                (routes ~depth:(depth + 1) state parent)
          | Some _ | None -> [] in
        (match holder with Some v -> (v, part) :: outer | None -> outer)
    | Some _ | None -> [] in
  (* [overlap], with what [state] knows: [part] gives the place of [r] as a part
     of what its loan refers to. *)
  let compare_places state ?part (r : reference) (l : loan) (lent : reference) =
    let now loan target = if is_stale state loan
      then map_symbols (function Number n -> Number n | Binding _ | Part _ | Argument _ | Result _ | Any -> Any) target
      else target in
    match overlap (now r.loan r.target) (now (Some l.id) lent.target) with
    | Disjoint -> Disjoint
    | found ->
        let accessed = match Option.bind part (fun find -> find ()) with
          | None -> []
          | Some { holder; part } ->
              let outer = match r.loan with
                | Some id -> List.map (fun (v, steps) -> (v, steps @ part)) (routes state id)
                | None -> [] in
              (match holder with Some v -> (v, part) :: outer | None -> outer) in
        if accessed <> [] && (let kept = routes state l.id in
             List.exists (fun (v, a) ->
               List.exists (fun (v', b) -> v = v' && apart v a b) kept) accessed)
        then Disjoint else found in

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
    let follow (rs, holders, before) step = match step with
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
          let rs = each (fun t -> { t with under }) rs in
          (* What guarded_ref reaches is also "this field under this guard": a
             second reference to the record is no second place (#2135). A
             Place has its content moved by place_take and place_put. *)
          let guarded = match authority, before with
            | Guard _, Some (Field { owner; field })
              when not (Type_inf.is_stable_owner_field owner field) ->
                let part = Guarded (owner ^ "." ^ field) in
                Refs.map (fun h -> { h with target =
                  { (extend h.target part) with under } }) holder
            | _ [@catch_all "no field under a guard"] -> Refs.empty in
          (Refs.union rs guarded, holder :: more @ holders)
    in
    let rs, holders, _ = List.fold_left (fun (rs, holders, before) step ->
      let rs, holders = follow (rs, holders, before) step in
      (rs, holders, Some step)) (start, [], None) place.path in
    (rs, holders) in

  (* Of a number, only what the address may not outlive. *)
  let as_number rs = Refs.filter (fun r -> match r.loan with
    | Some id -> (Hashtbl.find loans id).number | None -> false) rs in

  (* What is loaded from these places, when that can hold a reference. What a
     pointer or slice in memory refers to is no part of what protects the
     memory, so it is not reached under the guard of the place. *)
  let content state t places =
    let slice = match Ir_lower.shape t with TypeSlice _ -> true | _ -> false in
    let deref = Deref { slice; copies_slice = not slice && has_slice p t } in
    Refs.fold (fun r acc ->
      let stored = { r with target = extend { r.target with under = Plainly } deref } in
      match r.target.base with
      | Of_local id ->
          let ties, rs = Refs.partition (fun r -> no_memory r.target.base)
              (Option.value (Int_map.find_opt id state.contents) ~default:Refs.empty) in
          let acc = Refs.union ties acc in
          if not (Refs.is_empty rs) then Refs.union rs acc
          else if is_param id then
            let target =
              extend { r.target with base = Of_param id; under = Plainly } deref in
            Refs.add { r with target } acc
          else acc
      | Of_param _ | Of_global _ | Of_result _ -> Refs.add stored acc)
      places Refs.empty in

  (* ---- Liveness ---- *)
  (* A borrow keeps its loan live whatever its type is: an owner or a view
     need not hold a pointer. *)
  let rec carries = function
    | Const _ -> false
    | Value id as o ->
        holds p (type_of o) || is_number o
        || (match Hashtbl.find_opt defs id with
            | Some { op = Borrow _ | Subslice _ | Load (_, _, Reborrow _); _ } -> true
            | Some { op = Convert { operand; _ }; _ } -> carries operand
            | _ -> false) in
  let uses_of op =
    let of_operands os acc = List.fold_left (fun acc o -> match o with
      | Value id when carries o -> Ints.add (value_key id) acc
      | _ -> acc) acc os in
    let of_place acc (place : Ir.place) = match place.root with
      | Local id when holds p place.place_ty || Hashtbl.mem number_locals id ->
          Ints.add (local_key id) acc
      | _ -> acc in
    let read = match op with
      | Store (({ root = Local id; path = _ :: _; _ } as place), _, _)
        when Hashtbl.mem tied_locals id -> [place]
      | Store _ -> []
      | op -> op_places op in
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
  let seen_outside place =
    if not (has_symbol of_function place.steps) then place
    else map_symbols (function
      | Number n -> Number n
      | Binding id ->
          (match position id with Some n -> Argument n | None -> Any)
      | Part _ | Argument _ | Result _ | Any -> Any) place in
  (* What a slice or pointer in the caller's argument refers to is not lent with
     the argument itself (#2296). *)
  let loaded_from_lent place =
    List.exists (function Deref _ -> true | _ -> false)
      (match place.steps with Deref _ :: rest -> rest | steps -> steps) in
  let under_guard_field place =
    List.exists (function Guarded _ -> true | _ -> false) place.steps in
  let touch place written = match place.base with
    | Of_global _ -> note_touch touched (seen_outside place) written
    | Of_local id | Of_param id
      when reaches_in place || loaded_from_lent place || under_guard_field place ->
        Option.iter (fun n ->
          note_touch touched (seen_outside { place with base = Of_param n }) written)
          (position id)
    | Of_local _ | Of_param _ | Of_result _ -> () in
  let returned = ref (Some []) and settled = ref false in
  (* Known when the fixed point is reached: most accesses are to places that
     no loan of the function can refer to, and need no look at what is live. *)
  let lent = lazy (
    let bases = Hashtbl.create 16 and anywhere = ref false in
    let writable_inside = Hashtbl.create 16 in
    Hashtbl.iter (fun _ l -> Refs.iter (fun r ->
      Hashtbl.replace bases r.target.base ();
      if l.exclusive && reaches_in r.target then
        Hashtbl.replace writable_inside r.target.base ();
      if from_global r.target then anywhere := true) l.targets) loans;
    (bases, writable_inside, !anywhere)) in
  let may_be_lent place =
    Hashtbl.length loans > 0
    && let bases, _, anywhere = Lazy.force lent in
       anywhere || Hashtbl.mem bases place.base || from_global place in
  (* Whether a writable view of what an authority in [place] gives exists. *)
  let may_have_view place =
    Hashtbl.length loans > 0
    && let _, writable_inside, _ = Lazy.force lent in
       Hashtbl.mem writable_inside place.base in
  let referred = lazy (
    let table = Hashtbl.create 16 in
    Hashtbl.iter (fun _ rs -> Refs.iter (fun r -> match r.target.base with
      | Of_local id -> Hashtbl.replace table id () | _ -> ()) rs) values;
    table) in
  let keeps = ref [] and ends = ref (ends_directly f) in
  (* An authority that was moved from one local to another is the same one. *)
  let moved_from = Hashtbl.create 16 in
  List.iter (fun b -> List.iter (fun (i : instr) -> match i.op with
    | Store ({ root = Local target; path = []; _ }, _, Value v) ->
        (match Hashtbl.find_opt defs v with
         | Some { op = Load ({ root = Local source; path = []; _ }, _, Move); _ } ->
             Hashtbl.add moved_from target source
         | _ -> ())
    | _ -> ()) b.instrs) f.blocks;
  let rec same_authority seen id =
    if List.mem id seen then seen
    else List.fold_left same_authority (id :: seen) (Hashtbl.find_all moved_from id) in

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
      | Guarded f -> "guarded(" ^ acc ^ ", " ^ f ^ ")"
      | Inside { key = Any | Number (-1L); _ } -> "inside(" ^ acc ^ ")"
      | Inside { key; _ } -> "inside(" ^ acc ^ ", " ^ sym key ^ ")") base t.steps
    ^ if t.exact then "" else "~" in

  (* The same for an error: without the signs of the list. *)
  let spelled (t : place) =
    (* A second local of one name has a number: `t%2`. *)
    let name id = match Hashtbl.find_opt locals id with
      | Some l -> List.hd (String.split_on_char '%' l.name) | None -> "_" in
    let sym = function
      | Number n -> Int64.to_string n
      | Binding id -> name id
      | Part (id, fields) -> String.concat "." (name id :: fields)
      | Argument _ | Result _ | Any -> "_" in
    List.fold_left (fun acc -> function
      | At_field f -> acc ^ "." ^ f
      | At s -> acc ^ "[" ^ sym s ^ "]"
      | Range (a, b) -> acc ^ "[" ^ sym a ^ "..<" ^ sym b ^ "]"
      | At_payload _ | Deref _ -> acc
      | Guarded f -> "guarded_ref(" ^ acc ^ ", " ^ f ^ ")"
      | Inside _ -> "(memory of " ^ acc ^ ")")
      (match t.base with
       | Of_local id | Of_param id -> name id
       | Of_global g -> g
       | Of_result _ -> "(memory of a pointer)") t.steps in

  (* ---- What is used after its authority ended ---- *)
  let place_of_instr = lazy (
    let table = Hashtbl.create 64 in
    List.iter (fun b ->
      let rec go = function
        | [] -> () | (i : instr) :: rest as here ->
            Hashtbl.replace table i.id (b, here); go rest in
      go b.instrs) f.blocks;
    table) in
  let block_of = lazy (
    let table = Hashtbl.create 16 in
    List.iter (fun b -> Hashtbl.replace table b.label b) f.blocks; table) in
  (* The next use of one of these variables, on some path that starts after
     [from], or at it. *)
  let next_use ~at_once (from : instr) keys =
    let rec scan keys = function
      | [] -> Either.Right keys
      | (i : instr) :: rest ->
          let used = Ints.inter (uses_of i.op) keys in
          if not (Ints.is_empty used) then Either.Left (i.loc, Ints.min_elt used)
          else scan (match kills i.op with Some k -> Ints.remove k keys | None -> keys) rest in
    let seen = Hashtbl.create 8 in
    let rec go = function
      | [] -> None
      | (_, _, keys) :: rest when Ints.is_empty keys -> go rest
      | (b, instrs, keys) :: rest ->
          match scan keys instrs with
          | Either.Left found -> Some found
          | Either.Right keys ->
              match List.find_map (function
                | Value id when Ints.mem (value_key id) keys -> Some (value_key id)
                | _ -> None) (term_operands b.term) with
              | Some key -> Some (b.term_loc, key)
              | None ->
                  let next = List.filter (fun label -> not (Hashtbl.mem seen label))
                      (List.sort_uniq compare (successors b.term)) in
                  List.iter (fun label -> Hashtbl.replace seen label ()) next;
                  go (rest @ List.map (fun label ->
                    let b = Hashtbl.find (Lazy.force block_of) label in (b, b.instrs, keys)) next) in
    let b, here = Hashtbl.find (Lazy.force place_of_instr) from.id in
    go [(b, (if at_once then here else List.tl here), keys)] in
  let plain_name name = List.hd (String.split_on_char '%' name) in
  let rec source_name = function
    | Const _ -> "<value>"
    | Value id -> (match Hashtbl.find_opt defs id with
        | Some { op = Load ({ root = Local l; _ }, _, _)
                    | Borrow (_, _, { root = Local l; _ })
                    | Subslice { base = { root = Local l; _ }; _ }; _ }
          when (Hashtbl.find locals l).kind <> Slot -> plain_name (Hashtbl.find locals l).name
        | Some { op = Load ({ root = Pointee o; _ }, _, _) | Borrow (_, _, { root = Pointee o; _ })
                    | Subslice { base = { root = Pointee o; _ }; _ }
                    | Convert { operand = o; _ }; _ } -> source_name o
        | Some { op = Call { callee = Direct key; _ } | Pool { body = key; _ }
                    | Protocol { body = key; _ }; _ } ->
            Printf.sprintf "result of '%s'" (Ir_ownership.source_name key)
        | _ -> "<value>") in
  (* What was made through the loan [id] and is live. *)
  let later_of ?(at_once = false) ~from ~state ~live id ~owner ~ending =
    let keys = Ints.filter (fun key ->
      Ints.mem id (live_loans state (Ints.singleton key))) live in
    let used, name, ty = match next_use ~at_once from keys with
      | None -> (from.loc, "<value>", Ast.TypeVoid)
      | Some (used, key) when key land 1 = 0 ->
          let v = Value (key / 2) in (used, source_name v, type_of v)
      | Some (used, key) ->
          let l = Hashtbl.find locals (key / 2) in (used, plain_name l.name, l.local_ty) in
    let what = match Ir_lower.shape ty with
      | TypeSlice _ -> "slice"
      | TypeNamed name | TypeIndexed (name, _) when List.mem name io_spans -> "guard"
      | _ when is_pointer ty -> "pointer" | _ -> "value" in
    { fact = Hashtbl.find_opt facts id; parameter = Hashtbl.mem param_facts id;
      derived = name; what; owner; ending; used } in

  (* The arguments of the call that takes a value. *)
  let taken_by = lazy (
    let calls = Hashtbl.create 16 in
    each_instr (fun i -> match i.op with
      | Call { arguments; _ } | Pool { arguments; _ } | Protocol { arguments; _ } ->
          List.iter (function
            | Value v -> Hashtbl.replace calls v arguments | Const _ -> ()) arguments
      | _ [@catch_all "no other instruction takes a guard and a witness"] -> ()); calls) in
  let given_with (instr : instr) (l : loan) =
    match Hashtbl.find_opt (Lazy.force taken_by) instr.id with
    | Some arguments ->
        List.exists (fun o -> Refs.exists (fun r -> r.loan = Some l.id) (refs o)) arguments
    | None -> false in

  let check ?part ~by_callee ~(instr : instr) ~state ~live ~call access places =
    if report <> None && !settled then begin
      (* A write through what a shared borrow was made into (B8). *)
      if access = Write then Refs.iter (fun r ->
        match Option.bind r.loan (Hashtbl.find_opt loans) with
        | Some l when not (l.exclusive || l.authority || by_callee || reaches_in r.target
                           || r.target.under = Guard_held) ->
            Option.iter (fun add -> add
              { through = "-"; func = f.key; loc = instr.loc; made = l.at; rule = "B8";
                form = "write through a shared borrow"; certain = true; access;
                against = false; one_call = false; ended = None; moved = ""; later = None; text = place_text r.target }) report
        | _ -> ()) places;
      if Refs.exists (fun r -> may_be_lent r.target) places then
      let live_set = live_loans state live in
      Refs.iter (fun r ->
        let through = match r.loan with
          | Some id -> above Ints.empty id | None -> Ints.empty in
        Ints.iter (fun id ->
          let l = Hashtbl.find loans id in
          let is_reserved = Ints.mem id state.reserved in
          let hostile = match access with
            (* A witness goes into a call with the guard that it was made under: the
               function that ends the hold takes what is owed before that. How it
               uses the two stays with the reviewer. *)
            | Give when Hashtbl.mem facts id && given_with instr l && call l -> false
            | Give when l.number -> true
            | _ when l.view -> false
            | Read | Share -> l.exclusive && not is_reserved
            | Reserve -> l.exclusive
            | Write | Lend | Give -> true
            | End | Keep | Return_it -> false in
          if hostile && not (Ints.mem id through)
             (* Its own loan is stale when the one of an earlier turn is in use. *)
             && (id <> instr.id || l.exclusive && Ints.mem id state.stale) then
            Refs.iter (fun lent ->
              match compare_places state ?part r l lent with
              | Disjoint -> ()
              (* A shared borrow of the struct says nothing about what a
                 guard protects in it (S2). *)
              | _ when r.target.under = Guard_held && not l.exclusive
                       && lent.target.under <> Guard_held -> ()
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
                  (* A variable that was given one of two borrows: this access
                     may go through [l] itself. *)
                  let by_itself = Refs.exists (fun r -> match r.loan with
                    | Some own -> Ints.mem id (above Ints.empty own) | None -> false) places in
                  let certain = found = Overlaps && not by_itself in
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
                    else if holder || owner_of_view || l.number then "view plus owner"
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
                      access; against = l.exclusive; one_call =
                        (* The operand may be a borrow of what [l] gives. *)
                        in_call || is_reserved || Ints.exists (fun x ->
                          Ints.mem id (above Ints.empty x)
                          && (Ints.mem x state.reserved
                              || not by_callee && call (Hashtbl.find loans x))) live_set;
                      ended = if not by_itself && access <> Give && not l.raw
                        then Some (spelled r.target, spelled lent.target) else None;
                      later = if access = Give
                        then Some (later_of ~from:instr ~state ~live id ~owner:(spelled lent.target)
                          ~ending:(Printf.sprintf "'%s' is consumed" (spelled lent.target)))
                        else None;
                      moved = (match instr.op with
                        | Load (place, _, Move) -> Ir_lower.kind_word place.place_ty
                        | _ -> "linear");
                      text = place_text r.target ^ " / " ^ place_text lent.target }) report)
              l.targets) live_set) places
    end;
    if !settled then
      Refs.iter (fun r -> touch r.target (writes access || access = Reserve)) places in

  (* An authority is given to a call while a writable view of what it gives is
     live. The signature does not say whether the callee uses that; [used] is
     what its summary says it does, and that is reported on its own. *)
  let check_owner ~(instr : instr) ~state ~live used owners =
    if report <> None && !settled && Refs.exists (fun r -> may_have_view r.target) owners then
      let used = used () in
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
              one_call = false; ended = None; moved = ""; later = None;
              text = place_text owner.target ^ " / " ^ place_text lent.target }) report)
          owners) l.targets) (live_loans state live) in

  (* ---- Borrows that outlive their place ---- *)
  let mode id = match Hashtbl.find_opt locals id with
    | Some { kind = Param mode; _ } -> Some mode | _ -> None in
  let lent_by_caller id = match mode id with
    | Some (Borrowed | Borrowed_mut) -> true | _ -> false in
  (* In the function's own storage, which ends when it returns. *)
  let own_storage (t : place) = match t.base with
    | Of_local id ->
        not (List.exists (function Deref _ | Inside _ -> true | _ -> false) t.steps)
        && not (lent_by_caller id && not (is_pointer (Hashtbl.find locals id).local_ty))
    | _ -> false in
  (* What a pointer in memory refers to has nothing to do with the place that
     holds the pointer. Only a slice in a place that the caller lends for the
     call may not be used for longer than that place. *)
  let loaded (t : place) =
    let steps = match t.base, t.steps with
      | (Of_param _ | Of_local _), Deref _ :: rest -> rest | _, steps -> steps in
    let lent = match t.base with
      | Of_param id | Of_local id -> lent_by_caller id | _ -> false in
    List.exists (function Deref { slice; _ } -> not (slice && lent) | _ -> false) steps in
  let from_authority (t : place) =
    let rec last_inside inside = function
      | [] -> inside
      | Inside _ :: rest -> last_inside true rest
      | Deref _ :: rest -> last_inside false rest
      | _ :: rest -> last_inside inside rest in
    last_inside (t.under <> Plainly) t.steps
    && (match t.base with Of_global _ -> t.under <> Plainly | _ -> true) in
  let of_param (t : place) = match t.base with
    | (Of_param id | Of_local id) when not (loaded t) && not (own_storage t) ->
        Option.map (fun n -> (id, n)) (position id)
    | _ -> None in
  let made_at (r : reference) (instr : Ast.loc) =
    match Option.bind r.loan (Hashtbl.find_opt loans), r.target.base with
    | Some l, _ -> l.at
    | None, (Of_param id | Of_local id) when is_param id -> (Hashtbl.find locals id).local_loc
    | None, _ -> instr in
  let through_of (t : place) =
    if List.exists (function Inside { pool; _ } -> pool | _ -> false) t.steps then "pool"
    else match t.under with
      | Guard_held -> "guard" | Token_held -> "token"
      | Plainly -> if reaches_in t then "authority" else "-" in
  let outlives ?later ~loc ~rule ~form ~certain access where (r : reference) =
    if !settled then Option.iter (fun add -> add
      { through = through_of r.target; func = f.key; loc; made = made_at r loc; rule; form;
        certain; access;
        against = (match Option.bind r.loan (Hashtbl.find_opt loans) with
          | Some l -> l.exclusive | None -> false);
        one_call = false; ended = None; moved = ""; later; text = where ^ place_text r.target }) report in
  (* These are stored at [target], or where nothing is known of it (None). *)
  let leaves ~loc ty target rs = if borrows p ty then
    let where = match target with Some t -> place_text t ^ " / " | None -> "" in
    let behind = match target with
      | Some ({ base = Of_param id | Of_local id; _ } : place) -> position id | _ -> None in
    let certain = Refs.cardinal rs = 1 in
    Refs.iter (fun r ->
      if own_storage r.target then
        outlives ~loc ~rule:"F5" ~form:outlives_place ~certain Keep where r
      else if from_authority r.target then
        outlives ~loc ~rule:"B3" ~form:outlives_place ~certain Keep where r
      else match of_param r.target with
        | Some (id, n) when Some n <> behind ->
            if lent_by_caller id then
              outlives ~loc ~rule:"B3" ~form:outlives_place ~certain Keep where r
            else if not (List.mem (n, behind) !keeps) then keeps := (n, behind) :: !keeps
        | _ -> ()) rs in
  let returns ~loc rs =
    (* The operation that a generated body belongs to says what it gives. *)
    if not (Ir_lower.is_generated (Ast.source_file_of_loc f.def_loc)) then
    let certain = Refs.cardinal rs = 1 in
    let unnamed = outlives ~loc ~rule:"B3" ~form:"signature does not name it" in
    Refs.iter (fun r ->
      if own_storage r.target then
        outlives ~loc ~rule:"F5" ~form:outlives_place ~certain Return_it "" r
      else match of_param r.target with
        | Some (id, n) ->
            let named = match f.tied_to with
              | From { authorities; data } -> List.mem n authorities || List.mem n data
                  (* A raw pointer has no loan the signature could name. *)
                  || authorities <> [] && is_raw (Hashtbl.find locals id).local_ty
              | No_borrow | Unknown -> not (lent_by_caller id || from_authority r.target) in
            if not (named || List.mem Effect_rules.loan_transfer_annotation f.effects) then
              unnamed ~certain Return_it "" r
        | None -> (match r.target.base with
            (* The authority is a local of this function and ends with it. *)
            | Of_local id when not (is_param id) && from_authority r.target
                && Ir_lower.is_owning (Hashtbl.find locals id).local_ty ->
                outlives ~loc ~rule:"B3" ~form:outlives_place ~certain Return_it "" r
            | _ -> ())) rs;
    (* The one function whose signature names another authority than its body
       uses has to use the first one. *)
    match f.tied_to with
    | From { authorities; _ } when List.mem Effect_rules.loan_transfer_annotation f.effects
        && not (Refs.exists (fun r -> match of_param r.target with
             | Some (_, n) -> from_authority r.target && not (List.mem n authorities)
             | None -> false) rs) ->
        Refs.iter (unnamed ~certain Return_it "") rs
    (* A plain global on one path is no loan of the source (#2245). *)
    | _ when List.mem Effect_rules.loan_transfer_annotation f.effects ->
        Refs.iter (fun r -> match r.target.base with
          | Of_global _ when not (from_authority r.target)
              && not (match r.loan with
                | Some id -> Ints.exists (fun id -> match Hashtbl.find_opt loans id with
                    | Some l -> l.authority | None -> false) (above Ints.empty id)
                | None -> false) ->
              outlives ~loc ~rule:"B3" ~form:transfers_other ~certain Return_it "" r
          | _ -> ()) rs
    | _ -> () in
  let whole_local id = { base = Of_local id; steps = []; exact = true; under = Plainly } in
  (* An authority in one of these places ends, and what it gave is still used. *)
  let check_end ~(instr : instr) ~state ~live places =
    if !settled && List.exists may_be_lent places then Ints.iter (fun id ->
      let l = Hashtbl.find loans id in
      Refs.iter (fun lent ->
        (* Also what an authority in one of its fields gives. *)
        let rec inside a b = match a, b with
          | [], Inside _ :: _ -> true
          | [], (At_field _ | At_payload _) :: rest -> inside [] rest
          | x :: a, y :: b -> x = y && inside a b
          | _ -> false in
        if List.exists (fun (o : place) -> o.base = lent.target.base
                                           && inside o.steps lent.target.steps) places
        then
          let later = match instr.op with
            (* The move of the authority has a row of its own. *)
            | Consume _ -> None
            | op ->
                let rec holder = function
                  | [] | Inside _ :: _ -> [] | s :: rest -> s :: holder rest in
                let owner = spelled { lent.target with steps = holder lent.target.steps } in
                Some (later_of ~from:instr ~state ~live id ~owner
                  ~ending:(match op with
                    | Store _ -> Printf.sprintf "'%s' gets another value" owner
                    | _ -> Printf.sprintf "the scope of '%s' ends" owner)) in
          outlives ?later ~loc:instr.loc ~rule:"B3" ~form:outlives_place ~certain:true End ""
            { target = lent.target; loan = Some id }) l.targets) (live_loans state live) in
  (* The scope of a local ends, and something that refers to it is still used. *)
  let check_storage ~(instr : instr) ~state ~live id =
    if !settled && Hashtbl.mem (Lazy.force referred) id then
      let live = Ints.remove (local_key id) live in
      (* [follow_guards] has the rule for spans. *)
      let is_span t = match Ir_lower.shape t with
        | TypeNamed name | TypeIndexed (name, _) -> List.mem name spans | _ -> false in
      let reached = Ints.fold (fun key acc ->
        let ty, found = if key land 1 = 0
          then (type_of (Value (key / 2)), refs (Value (key / 2)))
          else ((Hashtbl.find locals (key / 2)).local_ty, held state (key / 2)) in
        if is_span ty then acc else Refs.union acc found) live Refs.empty in
      Refs.iter (fun r -> if own_storage r.target && r.target.base = Of_local id then
        let owner = spelled { r.target with steps = [] } in
        let later = Option.map (fun loan -> later_of ~from:instr ~state ~live loan ~owner
          ~ending:(Printf.sprintf "the scope of '%s' ends" owner)) r.loan in
        outlives ?later ~loc:instr.loc ~rule:"F5" ~form:outlives_place ~certain:true End "" r)
        reached in
  (* What a call does to an authority of its caller that it is not given: it can
     end records of these kinds, or change what a witness says. Which records is
     known only when both authorities have a constant index. *)
  let authority_name (l : loan) =
    let rec holder = function
      | [] | Inside _ :: _ -> [] | s :: rest -> s :: holder rest in
    match Refs.choose_opt l.targets with
    | Some r -> spelled { r.target with steps = holder r.target.steps } | None -> "_" in
  let ended_by_call ~(instr : instr) ~state ~live callee what refers =
    if !settled then
      Ints.iter (fun id ->
        let l = Hashtbl.find loans id in
        if List.exists refers l.owners then
          let form, ending, owner = what (authority_name l) in
          let later = later_of ~at_once:true ~from:instr ~state ~live id ~owner
              ~ending:(Printf.sprintf ending (Ir_ownership.source_name callee)) in
          Refs.iter (fun lent -> outlives ~later ~loc:instr.loc ~rule:"B9" ~form
            ~certain:false End "" { lent with loan = Some id }) l.targets)
        (live_loans state live) in
  let check_records ~(instr : instr) ~state ~live callee kinds direct arguments =
    if kinds <> [] then begin
      List.iter (fun k -> if not (List.mem k !ends) then ends := k :: !ends) kinds;
      let index kind t = match Ir_lower.shape t with
        | TypeIndexed (name, ix) | TypeView (name, ix) when name = kind -> Some ix
        | _ -> None in
      let subject kind = if not direct then [] else
        Option.value ~default:[] (List.find_map (fun o -> index kind (authority_type o)) arguments) in
      let apart kind owner = match index kind owner with
        | Some ix -> (match subject kind, ix with
            | Ast.StaticInt a :: _, Ast.StaticInt b :: _ -> a <> b | _ -> false)
        (* A pin of a pool keeps its element until the pin itself ends. *)
        | None -> (match Ir_lower.shape owner with
            | TypeIndexed (name, _) -> List.mem name p.pins | _ -> false) in
      ended_by_call ~instr ~state ~live callee
        (fun owner -> (ends_record, "record mutation '%s'", owner))
        (fun owner -> List.exists (fun k -> not (apart k owner)) kinds);
      (* A pointer or slice the caller lent can be into such a record, and so
         can what was made from it. *)
      if !settled then
        List.iter (fun (lent : local) -> match lent.kind with
          | Param (Borrowed | Borrowed_mut)
            when is_raw lent.local_ty || (match Ir_lower.shape lent.local_ty with
              | TypeSlice _ -> true | _ -> false) ->
              let from_it r = r.target.base = Of_param lent.local_id in
              let keys = Ints.filter (fun key ->
                key = local_key lent.local_id
                || Refs.exists from_it (if key land 1 = 0 then refs (Value (key / 2))
                                        else held state (key / 2))) live in
              Option.iter (fun (used, key) ->
                let name = if key land 1 = 0 then source_name (Value (key / 2))
                  else plain_name (Hashtbl.find locals (key / 2)).name in
                let owner = plain_name lent.name in
                outlives ~loc:instr.loc ~rule:"B9" ~form:ends_record ~certain:false End ""
                  ~later:{ fact = None; parameter = false; derived = name;
                           what = "value"; owner; used;
                           ending = Printf.sprintf "record mutation '%s'"
                             (Ir_ownership.source_name callee) }
                  { loan = None; target = { base = Of_param lent.local_id; exact = true;
                    steps = [Deref { slice = not (is_raw lent.local_ty); copies_slice = false }];
                    under = Plainly } })
                (next_use ~at_once:true instr keys)
          | _ -> ()) f.locals
    end in
  let check_witnesses ~(instr : instr) ~state ~live callee =
    List.iter (fun (kind, targets) ->
      if !settled && Hashtbl.length loans > 0 && Hashtbl.mem (Lazy.force targets) callee then
        ended_by_call ~instr ~state ~live callee
          (fun _ -> (changes_witness, "witness change '%s'", kind))
          (contains p kind)) p.changes in

  (* An authority without a name ends with its statement, so what it gives may
     not be stored in a local and used later. *)
  let nameless_authority loc rs =
    Refs.iter (fun r -> match r.target.base with
      | Of_local id when from_authority r.target
          && (let l = Hashtbl.find locals id in
              l.kind = Slot && Ir_lower.is_owning l.local_ty) ->
          outlives ~loc ~rule:"B3" ~form:outlives_place ~certain:true End "" r
      | _ -> ()) rs in

  (* The types of the slot owners that select an element. *)
  let slot_owners place = List.concat_map (fun (place : Ir.place) ->
    List.filter_map (function
      | Under (Slot_token { holder }) -> Some holder.place_ty | _ -> None) place.path)
    (nested_places place) in

  let make_loan ?part ?(authority = false) ?(view = false) ?(raw = false) ?(owners = []) (i : instr) ~exclusive ~range ~holders targets =
    (* The authority is lent for as long as what is reached with it. *)
    let others = List.mapi (fun n holder ->
      let id = -1000 * (i.id + 1) - n in
      Hashtbl.replace loans id { id; exclusive = false; targets = holder; at = i.loc;
                                 range = false; authority = false; view = false;
                                 raw = false; owners = []; number = false; others = [];
                                 spelled = None };
      id) holders in
    (match Hashtbl.find_opt loans i.id with
     | Some l -> l.targets <- Refs.union l.targets targets
     | None ->
         Hashtbl.replace loans i.id
           { id = i.id; exclusive; targets; at = i.loc; range; authority; view; raw; owners;
             number = false; others; spelled = part });
    Refs.map (fun r -> { r with loan = Some i.id }) targets in

  (* An address that becomes a number may not be used after the authorities it
     came from. It lends nothing else. *)
  let number_from (i : instr) rs =
    let made = List.filter_map (fun id ->
      let l = Hashtbl.find loans id in
      if l.authority || l.others <> [] then Some l else None)
      (Ints.elements (above_refs Ints.empty rs)) in
    if made = [] then Refs.empty
    else begin
      let bare rs = Refs.map (fun r -> { r with loan = None }) rs in
      let given = List.fold_left (fun all (l : loan) -> Refs.union all (bare l.targets))
          Refs.empty made in
      let owners = List.fold_left (fun all (l : loan) ->
        let parents = List.filter_map (fun r -> r.loan) (Refs.elements l.targets) @ l.others in
        List.fold_left (fun all id ->
          Refs.union all (bare (Hashtbl.find loans id).targets)) all parents) Refs.empty made in
      let targets = Refs.union given owners in
      (match Hashtbl.find_opt loans i.id with
       | Some l -> l.targets <- Refs.union l.targets targets
       | None -> Hashtbl.replace loans i.id { id = i.id; exclusive = false; targets; at = i.loc;
           range = false; authority = true; view = true; raw = true; number = true; others = []; spelled = None;
           owners = List.concat_map (fun (l : loan) -> l.owners) made });
      Refs.map (fun r -> { target = { r.target with exact = false }; loan = Some i.id }) given
    end in

  (* The same for [tied_result]: what it was made from ends with the argument. *)
  let tied_from state (i : instr) arguments =
    let of_argument o = match lent_tie o with
      | Some id when Hashtbl.mem passed i.id -> as_number (held state id)
      | Some _ | None -> refs o in
    let rs = List.fold_left (fun all o -> Refs.union all (of_argument o))
        Refs.empty arguments in
    let given = Refs.map (fun r ->
      { target = extend r.target (Inside { pool = false; key = Any }); loan = None }) rs in
    let targets = Refs.union given (Refs.map (fun r -> { r with loan = None }) rs) in
    if Refs.is_empty rs then Refs.empty
    else begin
      (match Hashtbl.find_opt loans i.id with
       | Some l -> l.targets <- Refs.union l.targets targets
       | None -> Hashtbl.replace loans i.id { id = i.id; exclusive = false; targets; at = i.loc;
           range = false; authority = true; view = true; raw = true; number = true; others = []; spelled = None;
           (* The end of a record says nothing about a witness. *)
           owners = if Hashtbl.mem facts i.id then [] else List.map authority_type arguments });
      Refs.union (number_from i rs)
        (Refs.map (fun r -> { r with loan = Some i.id }) given)
    end in

  let limit rs =
    if Refs.cardinal rs <= 8 then rs
    else Refs.map (fun r ->
      let rec front = function
        | [] -> [] | (At _ | Range _) :: _ -> [] | s :: rest -> s :: front rest in
      { r with target = { r.target with steps = front r.target.steps; exact = false } }) rs in

  let argument arguments n =
    match List.nth_opt arguments n with Some o -> refs o | None -> Refs.empty in
  (* The place of a summary, as the caller sees it. *)
  let as_caller arguments place =
    if not (has_symbol is_argument place.steps) then place
    else map_symbols (function
      | Argument n ->
          (match List.nth_opt arguments n with Some o -> symbol o | None -> Any)
      | s -> s) place in
  let from_caller ?state arguments place =
    let place = as_caller arguments place in
    match place.base with
    | Of_param n | Of_local n ->
        (* A struct passed by value holds the pointers themselves: its references
           are what is behind the first [Deref], in one of its fields. *)
        let rec held = function
          | Deref _ :: rest -> Some rest | (At_field _ | At_payload _) :: rest -> held rest
          | _ -> None in
        let by_value = match List.nth_opt arguments n with
          | Some o -> (match Ir_lower.shape (type_of o) with
              | TypeNamed _ -> (match place.steps with Deref _ :: _ -> None | s -> held s)
              | _ -> None)
          | None -> None in
        let rest = match by_value, place.steps with
          | Some rest, _ | None, Deref _ :: rest -> rest | None, s -> s in
        let certain = by_value = None || Refs.cardinal (argument arguments n) = 1 in
        (* A pointer or slice that the caller stored in what it lends leads to
           what was stored. Which of several is not known (#2296). *)
        let follow rs step = match step with
          | Deref _ ->
              Refs.fold (fun r acc -> match r.target.base with
                | Of_local id when own_storage r.target ->
                    (match Option.map (Refs.filter (fun r -> not (no_memory r.target.base)))
                             (Option.bind state (fun s -> Int_map.find_opt id s.contents)) with
                     | Some stored when not (Refs.is_empty stored) ->
                         let one = Refs.cardinal stored = 1 in
                         Refs.union acc (Refs.map (fun s ->
                           { s with target = { s.target with exact =
                               s.target.exact && r.target.exact && one } }) stored)
                     | _ -> Refs.add { r with target = extend r.target step } acc)
                | _ -> Refs.add { r with target = extend r.target step } acc) rs Refs.empty
          | _ -> Refs.map (fun r -> { r with target = extend r.target step }) rs in
        List.fold_left follow
          (Refs.map (fun r -> { r with target =
             { r.target with exact = r.target.exact && place.exact && certain } }) (argument arguments n))
          rest
    | Of_global _ -> Refs.singleton { target = place; loan = None }
    | Of_result _ -> Refs.empty in

  (* What the result of a call refers to. *)
  let call_result ?state ?(pool = false) ?(selects = Any) (i : instr) key arguments
      (sources : Expr_types.sources) =
    match i.ty with
    | Some ty when holds p ty ->
        let arg n = Refs.filter (fun r -> not (no_memory r.target.base))
            (argument arguments n) in
        let authorities, data = match sources with
          | From { authorities; data } -> (authorities, data)
          | No_borrow -> ([], [])
          | Unknown -> ([], List.mapi (fun n _ -> n) arguments) in
        let known = match Option.bind key (Hashtbl.find_opt p.summaries) with
          | Some { returns = Some places; _ } ->
              (* A function with loan_transfer ties its result to another
                 parameter than its body does. The signature decides. *)
              let declared place = match place.base with
                (* What a guard lends lies in the struct of its lock, which
                   is another argument (#2509). *)
                | Of_param n -> List.mem n authorities || List.mem n data
                    || authorities <> [] && place.under = Guard_held
                | _ -> true in
              Some (List.fold_left (fun acc place ->
                if not (declared place) then acc
                else
                  let lent = from_caller ?state arguments place in
                  Refs.union acc (if place.under <> Guard_held then lent
                    else Refs.map (fun r ->
                      { r with target = { r.target with under = Guard_held } }) lent))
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
        else
          let owners = List.filter_map (fun n ->
              Option.map authority_type (List.nth_opt arguments n)) authorities in
          if is_raw ty then
            ((if authorities = [] then targets
              else make_loan ~authority:true ~view:true ~owners i ~exclusive:false ~range:false
                  ~holders:[] targets), false)
        else (make_loan ~authority:(authorities <> []) ~raw:(not (has_reference p ty)) ~owners i
                ~exclusive:(lends_writable p ty)
                ~range:false ~holders:[] targets, true)
    | _ -> (Refs.empty, false) in

  let claimed = Ir_raw.claimed f in

  (* What an instruction takes a part of, and which part. *)
  let part_of ?range (i : instr) (place : Ir.place) =
    let rec steps = function
      | [] -> Some (Option.to_list range)
      | Field { field; _ } :: rest -> add (At_field field) rest
      | Case { case; _ } :: rest -> add (At_payload case) rest
      | Index { index; _ } :: rest -> add (At (symbol index)) rest
      | (View_as _ | Under _) :: _ -> None
    and add step rest = Option.map (List.cons step) (steps rest) in
    match place.root with
    | Local _ | Global _ -> None
    | Pointee _ ->
        Option.map (fun part -> { holder = Hashtbl.find_opt (Lazy.force loaded_from) i.id; part })
          (steps place.path) in

  let mention (l : loan) key =
    match Hashtbl.find mentions key with
    | old -> if not (Ints.mem l.id old) then Hashtbl.replace mentions key (Ints.add l.id old)
    | exception Not_found -> Hashtbl.replace mentions key (Ints.singleton l.id) in
  let note_mentions ~in_loop (l : loan) =
    (match l.spelled with
     | Some { holder = Some v; _ } when not (stored_once v) || Lazy.force in_loop -> mention l (local_key v)
     | Some _ | None -> ());
    if Lazy.force in_loop then
      let mention = mention l in
      let symbol = function
        | Binding id | Part (id, _) -> mention (local_key id)
        | Result id -> mention (value_key id)
        | Number _ | Argument _ | Any -> () in
      let of_steps = List.iter (function
        | At s -> symbol s | Range (a, b) -> symbol a; symbol b
        | Inside { key; _ } -> symbol key
        | At_field _ | At_payload _ | Deref _ | Guarded _ -> ()) in
      Option.iter (fun { part; _ } -> of_steps part) l.spelled;
      Refs.iter (fun r ->
        Option.iter (fun parent -> mention (value_key parent)) r.loan;
        if l.spelled = None || r.loan = None then of_steps r.target.steps) l.targets in

  (* What changes when [i] runs. A loan is stale when the local or value that
     spells it gets a new one, or when the loan it was made from is made again.
     The loan that [i] makes is not, unless something live still holds the one of
     an earlier turn. *)
  let still_held state live_after (i : instr) =
    let has rs = Refs.exists (fun r -> r.loan = Some i.id) rs in
    Ints.exists (fun key -> key <> value_key i.id
      && has (if key land 1 = 0 then refs (Value (key / 2)) else held state (key / 2))) live_after
    || has (held state escaped)
    || Hashtbl.length pointed > 0
       && Int_map.exists (fun v rs -> Hashtbl.mem pointed v && has rs) state.contents in
  let refresh ~in_loop state live_after (i : instr) =
    if not (Hashtbl.mem loans i.id) then state
    else if Lazy.force in_loop && still_held state live_after i then
      { state with stale = Ints.add i.id state.stale }
    else if Ints.mem i.id state.stale
    then { state with stale = Ints.remove i.id state.stale }
    else state in
  (* The value or the local is new only when [i] has run. *)
  let outdated state (i : instr) =
    if Hashtbl.length mentions = 0 then state else
      let changed key state = match Hashtbl.find mentions key with
        | ids ->
            let ids = Ints.remove i.id ids in
            if Ints.subset ids state.stale then state
            else { state with stale = Ints.union ids state.stale }
        | exception Not_found -> state in
      let state = changed (value_key i.id) state in
      match i.op with
      | Store ({ root = Local id; path = []; _ }, _, _) | Exchange ({ root = Local id; path = []; _ }, _)
      | Storage_live id | Storage_dead id -> changed (local_key id) state
      | _ [@catch_all "nothing else gives a local another value"] -> state in

  let step ~in_loop state live_after (next_call : int -> loan -> bool) (i : instr) =
    let state = refresh ~in_loop state live_after i in
    let now = lazy (Ints.union (uses_of i.op) live_after) in
    let access ?part ?(by_callee = false) ?(live = live_after) kind places =
      check ?part ~by_callee ~instr:i ~state ~live ~call:(next_call i.id) kind places in
    let set rs =
      let rs = if not (sheds i) then rs
        else Refs.filter (fun r -> match r.loan with
          | Some id -> not (Hashtbl.mem by_type id) | None -> true) rs in
      Hashtbl.replace values i.id
        (limit (Refs.union rs
           (Option.value (Hashtbl.find_opt values i.id) ~default:Refs.empty))) in
    let update id rs contents = Int_map.add id rs contents in
    let weak id rs state =
      if Refs.is_empty rs then state
      else { state with contents = Int_map.update id (fun old ->
        Some (limit (Refs.union rs (Option.value old ~default:Refs.empty)))) state.contents } in
    let use_holders holders = if holders <> [] then List.iter (access Read) holders in
    let store (place : Ir.place) places rs state = match place with
      | { root = Local id; path = []; _ } -> { state with contents = update id rs state.contents }
      | _ ->
          let known = Refs.filter (fun r -> not (no_memory r.target.base)) places in
          Refs.fold (fun r state -> match r.target.base with
            | Of_local id when not (List.exists (function
                | Deref _ | Inside _ -> true | _ -> false) r.target.steps) -> weak id rs state
            | Of_local _ | Of_param _ | Of_global _ | Of_result _ ->
                leaves ~loc:i.loc place.place_ty (Some r.target) rs;
                (match r.target.base with
                 | Of_local id -> weak id rs state
                 (* What is stored here goes out of the function's sight. That
                    is no use of a parameter after a release. *)
                 | _ -> weak escaped (Refs.filter (fun r -> match r.loan with
                     | Some id -> id > tie_base | None -> true) rs) state))
            (if Refs.is_empty known then places else known) state in
    let raw_kind (place : Ir.place) places =
      let shared r = match r.loan with
        | Some id -> not (no_memory r.target.base)
                     && not (Hashtbl.find loans id).exclusive
        | None -> (match r.target with
            | { base = Of_param id; steps = Deref _ :: _; _ } ->
                (match Ir_lower.shape (Hashtbl.find locals id).local_ty with
                 | TypeRef _ | TypeSlice (_, _, SliceReadonly) -> true | _ -> false)
            | _ -> false) in
      match Ir_raw.lends ~fields:(Hashtbl.find_opt p.structs) ~type_of place with
      | Raw -> Raw
      | _ when Ints.mem i.id claimed -> Raw
      | Exclusive when Refs.exists shared places -> Shared
      | kind -> kind in
    let borrow ~part kind phase holders places place ~range =
      let raw = kind = Raw in
      let kind = if raw then raw_kind place places else kind in
      match (kind : borrow_kind) with
      | Raw -> access ~part Read places; set places; state
      | Shared | Exclusive ->
          let exclusive = kind = Exclusive in
          let reserve = exclusive && phase = Reserved in
          access ~part (if reserve then Reserve else if exclusive then Lend else Share) places;
          set (make_loan ?part:(part ()) i ~raw ~exclusive ~range ~holders ~owners:(slot_owners place) places);
          if reserve then { state with reserved = Ints.add i.id state.reserved }
          else state in
    let call ?pool ?selects key arguments sources =
      Option.iter (fun arguments -> set (tied_from state i arguments))
        (Hashtbl.find_opt tied_to i.id);
      let rs, is_loan = call_result ~state ?pool ?selects i key arguments sources in
      let lent = if is_loan then (Hashtbl.find loans i.id).targets else Refs.empty in
      (* What the callee only lends to its caller is checked as a borrow here. *)
      let is_lent place =
        not (Refs.is_empty lent) && Refs.exists (fun r -> r.target = place) lent in
      let summary = Option.bind key (Hashtbl.find_opt p.summaries) in
      let touches = match summary with
        | Some s when !settled && pool = None -> s.touches | _ -> [] in
      let used_by_callee written r = if not (is_lent r.target) then
        access ~by_callee:true ~live:(Lazy.force now) (if written then Write else Read)
          (Refs.singleton r) in
      List.iter (fun ((place : place), written) -> match place.base with
        | Of_global _ ->
            let target = as_caller arguments place in
            if may_be_lent target then used_by_callee written { target; loan = None }
            else if not (is_lent target) then touch target written
        | _ -> Refs.iter (used_by_callee written) (from_caller ~state arguments place)) touches;
      let used () = List.fold_left (fun all (place, _) ->
        Refs.union all (Refs.filter (fun r -> not (is_lent r.target))
          (from_caller ~state arguments place))) Refs.empty touches in
      if !settled && pool = None && not is_loan then
        List.iteri (fun n _ -> check_owner ~instr:i ~state ~live:(Lazy.force now) used
          (argument arguments n)) arguments;
      (* A borrow of what an authority gives is a new use of it (B9). *)
      if is_loan then begin
        let l = Hashtbl.find loans i.id in
        let fresh = Refs.filter (fun r ->
          (match r.target.base with Of_global _ -> r.loan = None | _ -> false)
          || r.target.under = Guard_held || reaches_in r.target) l.targets in
        access (if l.exclusive then Lend else Share) fresh
      end;
      set rs;
      (* What the callee stores. An extern keeps what it does not borrow. *)
      let kept = match summary, i.op with
        | Some { keeps; _ }, _ -> keeps
        | None, Call { callee = Extern name; _ } ->
            List.concat (List.mapi (fun n t -> match t with
              | Some (Ast.TypeRef _ | TypeRefMut _) -> [(n, None)] | _ -> [])
              (Option.value (Hashtbl.find_opt p.externs name) ~default:[]))
        | _ -> [] in
      List.fold_left (fun state (n, behind) ->
        let stored = argument arguments n in
        let ty = match List.nth_opt arguments n with Some o -> type_of o | None -> TypeVoid in
        match behind with
        | None -> leaves ~loc:i.loc ty None stored; state
        | Some m -> Refs.fold (fun r state ->
            if own_storage r.target then
              (match r.target.base with Of_local id -> weak id stored state | _ -> state)
            else (leaves ~loc:i.loc ty (Some r.target) stored; state))
            (argument arguments m) state) state kept in
    let calls () = match i.op with
      | Call { callee = Direct key; arguments; _ } | Pool { body = key; arguments; _ }
      | Protocol { body = key; arguments; _ } ->
          let direct = match Hashtbl.find_opt p.functions key with
            | Some callee -> ends_directly callee | None -> [] in
          let reached = match Hashtbl.find_opt p.summaries key with
            | Some s -> List.filter (fun k -> not (List.mem k direct)) s.ends | None -> [] in
          check_records ~instr:i ~state ~live:(Lazy.force now) key direct true arguments;
          check_records ~instr:i ~state ~live:(Lazy.force now) key reached false arguments;
          check_witnesses ~instr:i ~state ~live:(Lazy.force now) key
      | Call { callee = Extern key; _ } ->
          check_witnesses ~instr:i ~state ~live:(Lazy.force now) key
      | Call { callee = Indirect _; arguments; _ } ->
          check_records ~instr:i ~state ~live:(Lazy.force now) "<indirect call>" p.kinds false
            arguments
      | _ -> () in
    calls ();
    (match Hashtbl.find_opt untied i.id with
     | Some name when !settled ->
         Option.iter (fun add -> add
           { through = "-"; func = f.key; loc = i.loc; made = i.loc; rule = "F3";
             form = untied_beside_guard; certain = true; access = Keep; against = false;
             one_call = false; ended = None; moved = ""; later = None; text = name }) report
     | Some _ | None -> ());
    (* The scope of an authority ends, or another value takes its place. *)
    if List.mem i.id ended then (match i.op with
      | Storage_dead id | Cpu_end id | Store ({ root = Local id; _ }, _, _) ->
          check_end ~instr:i ~state ~live:live_after [whole_local id]
      | _ -> ());
    let span token =
      set (make_loan ~authority:true ~view:true ~owners:[authority_type token] i
        ~exclusive:false ~range:false ~holders:[]
        (Refs.map (fun r -> { r with target = extend r.target
          (Inside { pool = false; key = Any }) }) (refs token))); state in
    match i.op with
    | Storage_live id | Storage_dead id ->
        (match i.op with
         | Storage_dead _ -> check_storage ~instr:i ~state ~live:live_after id
         | _ -> ());
        { state with contents = Int_map.remove id state.contents }
    | Load (place, how, use) ->
        let places, holders = resolve place in
        use_holders holders;
        let holding = holds p place.place_ty in
        access ~part:(fun () -> part_of i place) (match how, use with
          | Atomic _, _ -> Read
          | _, Move -> Give
          | _ -> Read) places;
        if not holding then begin
          (match place.root with
           | Local id when Hashtbl.mem number_locals id && is_number (Value i.id) ->
               set (as_number (held state id))
           | _ -> ()); state end
        else begin
          let rs = content state place.place_ty places in
          match use with
          | Copy | Move | Reborrow (Raw, _) -> set rs; state
          | Reborrow (kind, phase) ->
              let exclusive = kind = Exclusive in
              let reserve = exclusive && phase = Reserved in
              let part = match place with
                | { root = Local v; path = []; place_ty; _ } when is_pointer place_ty ->
                    Some { holder = if Hashtbl.mem exposed v then None else Some v; part = [] }
                | _ [@catch_all "what a pointer in memory refers to is no part of the memory"] -> None in
              access ~part:(fun () -> part) (if reserve then Reserve else if exclusive then Lend else Share) rs;
              set (make_loan ?part i ~exclusive ~range:false ~holders rs);
              if reserve then { state with reserved = Ints.add i.id state.reserved } else state
        end
    | Store (place, how, v) ->
        let places, holders = resolve place in
        use_holders holders;
        access ~part:(fun () -> part_of i place)
          (match how with Atomic _ -> Read | Plain | Volatile -> Write) places;
        (match place with
         | { root = Local id; path = []; _ } when Ints.mem (local_key id) live_after ->
             nameless_authority i.loc (refs v)
         | _ -> ());
        let stored = if holds p place.place_ty then refs v else as_number (refs v) in
        store place places stored state
    | Exchange (place, v) ->
        let places, holders = resolve place in
        use_holders holders; access Write places;
        set (content state place.place_ty places); store place places (refs v) state
    | Borrow (kind, phase, place) ->
        let places, holders = resolve place in
        use_holders holders;
        borrow ~part:(fun () -> part_of i place) kind phase holders places place ~range:false
    | Subslice { kind; phase; base; lo; hi; _ } ->
        let places, holders = resolve base in
        use_holders holders;
        let range = Range (symbol lo, symbol hi) in
        let places = Refs.map (fun r -> { r with target = extend r.target range }) places in
        borrow ~part:(fun () -> part_of ~range i base) kind phase holders places base ~range:true
    | Activate id ->
        let own = Refs.map (fun r -> { r with loan = Some id })
            (match Hashtbl.find_opt loans id with
             | Some l -> l.targets | None -> Refs.empty) in
        let state = { state with reserved = Ints.remove id state.reserved } in
        check ~part:(fun () -> Some { holder = None; part = [] }) ~by_callee:false ~instr:i ~state ~live:live_after
          ~call:(next_call i.id) Lend own;
        state
    | Convert { operand; _ } when to_number i ->
        let rs = refs operand in
        set (Refs.union rs (number_from i rs)); state
    | Convert { operand; _ } | Component (operand, _) -> set (refs operand); state
    | (Binary _ | Bitnot _ | Compute _) as op
      when is_number (Value i.id) && not (Option.fold ~none:false ~some:(holds p) i.ty) ->
        set (List.fold_left (fun all o -> Refs.union all (as_number (refs o)))
          Refs.empty (op_operands op)); state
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
    | Protocol { operation = Span; arguments = token :: _; _ } -> span token
    | Protocol { body; arguments; sources; _ } ->
        call (Some body) arguments sources
    | Consume { authority; _ } ->
        let places = match authority with
          | Value v ->
              (match Hashtbl.find_opt defs v with
               | Some { op = Load ({ root = Local id; path = []; _ }, _, Move); _ } ->
                   List.map whole_local (same_authority [] id)
               | _ -> [])
              @ List.map (fun r -> r.target) (Refs.elements (refs authority))
          | Const _ -> [] in
        check_end ~instr:i ~state ~live:live_after places; state
    | Io_span (Io_read_span o | Io_write_span o) -> set (refs o); state
    | Dma (Device_span { token; _ } | Region_span { region = token; _ }) ->
        span token
    | Dma (Dma_begin _ | Dma_finish _) ->
        set (Refs.singleton { loan = None; target =
          { base = Of_result i.id; steps = []; exact = true; under = Plainly } }); state
    | Dma (Cpu_slice { token; _ }) ->
        let rs = Refs.map (fun r -> { r with target = extend r.target
          (Inside { pool = false; key = Number (-1L) }) }) (refs token) in
        access Lend rs;
        set (make_loan ~authority:true ~owners:[authority_type token] i ~exclusive:true
          ~range:false ~holders:[] rs); state
    | Cpu_end id ->
        access Give (Refs.singleton { loan = None; target =
          { base = Of_local id; steps = []; exact = true; under = Plainly } }); state
    | _ -> state in

  (* The tie of a witness to the guard that came beside it (#2831): a loan of
     the guard's local, held by the witness's local. *)
  let tie_beside state (i : instr) = match Hashtbl.find_all beside i.id with
    | [] -> state
    | ((_, _, name) :: _) as ties ->
        let bare = List.fold_left (fun all (_, guard, _) -> Refs.add
            { loan = None; target =
              { base = Of_local guard; steps = []; exact = true; under = Plainly } } all)
            Refs.empty ties in
        let given = Refs.map (fun r -> { r with target = extend r.target
            (Inside { pool = false; key = Any }) }) bare in
        if not (Hashtbl.mem loans i.id) then
          Hashtbl.replace loans i.id { id = i.id; exclusive = false;
            targets = Refs.union given bare; at = i.loc; range = false; authority = true;
            view = true; raw = true; number = true; others = []; spelled = None; owners = [] };
        Hashtbl.replace facts i.id name;
        Hashtbl.replace by_type i.id ();
        let held = Refs.map (fun r -> { r with loan = Some i.id }) given in
        List.fold_left (fun state (witness, _, _) ->
          { state with contents = Int_map.update witness (fun old ->
              Some (Refs.union held (Option.value old ~default:Refs.empty)))
              state.contents }) state ties in

  (* ---- The walk ---- *)
  let blocks = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace blocks b.label b) f.blocks;
  let entry = (List.hd f.blocks).label in
  let incoming = Hashtbl.create 16 in
  let at_entry = List.fold_left (fun contents ((l : local), _) ->
    let id = param_tie l.local_id in
    let targets = Refs.of_list (List.map (fun (g : local) ->
      { target = { base = Of_local g.local_id; steps = []; exact = true; under = Plainly };
        loan = None }) ending_guards) in
    Hashtbl.replace loans id { id; exclusive = false; targets; at = l.local_loc;
      range = false; authority = true; view = true; raw = true; number = true;
      others = []; spelled = None; owners = [] };
    Int_map.add l.local_id
      (Refs.singleton { loan = Some id; target =
         { base = Of_result id; steps = []; exact = true; under = Plainly } }) contents)
    Int_map.empty ties in
  Hashtbl.replace incoming entry
    { contents = at_entry; reserved = Ints.empty; stale = Ints.empty };
  let no_call _ _ = false in
  (* A block is walked in every round; what is live in it does not change. *)
  let prepared = Hashtbl.create 16 in
  let prepare b = match Hashtbl.find_opt prepared b.label with
    | Some known -> known
    | None ->
        let instrs = Array.of_list b.instrs in
        let count = Array.length instrs in
        let after = Array.make (count + 1) Ints.empty in
        after.(count) <- live_out b;
        for n = count - 1 downto 0 do after.(n) <- before instrs.(n) after.(n + 1) done;
        Hashtbl.replace prepared b.label (instrs, after); (instrs, after) in
  let walk ~check_calls b =
    let instrs, after = prepare b in
    let count = Array.length instrs in
    let in_loop = lazy (Hashtbl.mem (Lazy.force cyclic) b.label) in
    let state = ref (Hashtbl.find incoming b.label) in
    Array.iteri (fun n i ->
      (* Whether the conflict is between two arguments of one call: the loan is
         an argument of the call this instruction prepares, and ends there. *)
      let next_call = if not check_calls then no_call else fun id l ->
        (* The operand was there before this instruction. One that is read only
           after it is a later use, not an operand that waits for its call. *)
        let waits m = function
          | Const _ -> false
          | Value v ->
              let rec after k = k < m && (instrs.(k).id = v || after (k + 1)) in
              not (after (n + 1)) in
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
                     || m > n && not (Ints.mem l.id !state.reserved)
                        && List.exists (fun o -> waits m o
                             && (o = Value l.id
                                 || Refs.exists (fun r -> r.loan = Some l.id) (refs o)))
                          arguments)
                && not (Ints.mem l.id (live_loans !state after.(m + 1)))
            | _ -> find (m + 1) in
        find n in
      state := tie_beside (outdated (step ~in_loop !state after.(n + 1) next_call i) i) i;
      match Hashtbl.find loans i.id with
      | l -> note_mentions ~in_loop l | exception Not_found -> ()) instrs;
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
          let rs = Refs.filter (fun r -> not (no_memory r.target.base)) (refs o) in
          returns ~loc:b.term_loc rs;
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
  (* What a pool operation's body touches counts too. An index that is a
     parameter of the body names nothing here. *)
  List.iter (fun b -> List.iter (fun (i : instr) -> match i.op with
    | Pool { body; _ } ->
        Option.iter (fun s -> List.iter (fun ((place : place), written) ->
          match place.base with
          | Of_global _ -> note_touch touched (map_symbols (function
              | Number n -> Number n | _ -> Any) place) written
          | _ -> ()) s.touches) (Hashtbl.find_opt p.summaries body)
    | _ -> ()) b.instrs) f.blocks;
  (* Many parts of one global are the whole of it. *)
  let per_global = Hashtbl.create 16 in
  Hashtbl.iter (fun place written ->
    let old = Option.value (Hashtbl.find_opt per_global place.base) ~default:[] in
    Hashtbl.replace per_global place.base ((place, written) :: old)) touched;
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
  { touches; returns = !returned; keeps = !keeps; ends = !ends }

(* ---- The program -------------------------------------------------------- *)

let callees (f : func) = List.concat_map (fun b -> List.filter_map (fun (i : instr) ->
  match i.op with
  | Call { callee = Direct key; _ } | Pool { body = key; _ } | Protocol { body = key; _ } ->
      Some key
  | _ -> None) b.instrs) f.blocks

(* ---- Recursion ---------------------------------------------------------- *)

(* The functions of each cycle of the call graph, callees' cycles first
   (Tarjan). A function that is in no cycle is alone in its list. *)
let call_cycles p (program : Ir.program) =
  let number = Hashtbl.create 1024 and low = Hashtbl.create 1024
  and on_stack = Hashtbl.create 64 and stack = ref [] and next = ref 0
  and cycles = ref [] in
  let lower key n = Hashtbl.replace low key (min n (Hashtbl.find low key)) in
  let rec visit (f : func) =
    let n = !next in
    incr next;
    Hashtbl.replace number f.key n; Hashtbl.replace low f.key n;
    Hashtbl.replace on_stack f.key (); stack := f :: !stack;
    List.iter (fun key -> match Hashtbl.find_opt p.functions key with
      | None -> ()
      | Some g -> match Hashtbl.find_opt number key with
        | None -> visit g; lower f.key (Hashtbl.find low key)
        | Some m -> if Hashtbl.mem on_stack key then lower f.key m) (callees f);
    if Hashtbl.find low f.key = n then begin
      let rec pop cycle = match !stack with
        | [] -> cycle
        | g :: rest ->
            stack := rest; Hashtbl.remove on_stack g.key;
            if g.key = f.key then g :: cycle else pop (g :: cycle) in
      cycles := pop [] :: !cycles
    end in
  List.iter (fun (f : func) -> if not (Hashtbl.mem number f.key) then visit f)
    program.functions;
  List.rev !cycles

(* The rounds of a cycle after which what is new in a summary is coarsened. *)
let widen_after = 8

(* A place with no number or local in it. Only a parameter's position stays.
   The places of this shape are finitely many: the globals and parameters, the
   field and case names of the program, and at most [max_steps] steps. *)
let coarsen place =
  { (map_symbols (function Argument n -> Argument n | _ -> Any) place) with exact = false }

(* What a function of a cycle is known to do after one more look at it: what
   it was known to do and what this look found. The returned places are the
   exception before the widening, where unknown can become a list again. *)
let grow ~widen (old : summary) (now : summary) =
  let union coarse had found =
    let found = if not widen then found
      else List.map (fun x -> if List.mem x had then x else coarse x) found in
    List.sort_uniq compare (found @ had) in
  { touches = union (fun (place, written) -> (coarsen place, written)) old.touches now.touches;
    returns = (match old.returns, now.returns with
      | Some had, Some found -> Some (union coarsen had found)
      (* Unknown: the signature decides, and after the widening it stays so. *)
      | Some _, None -> None
      | None, found -> if widen then None else Option.map (List.sort_uniq compare) found);
    keeps = union Fun.id old.keeps now.keeps;
    ends = union Fun.id old.ends now.ends }

(* Without a value that owns something, no authority ends and no guard
   depends on one. *)
let may_hold_owner (f : func) =
  Ir_lower.is_owning f.ret
  || List.exists (fun (l : local) -> Ir_lower.is_owning l.local_ty) f.locals
  || List.exists (fun b -> List.exists (fun (i : instr) -> match i.op with
       | Io_span _ -> true
       | _ -> Option.fold ~none:false ~some:Ir_lower.is_owning i.ty) b.instrs) f.blocks

(* Whether something in [f] can depend on an authority: a guard, or a pointer
   that a call gives. *)
let may_follow p (f : func) = Type_inf.is_linear_type f.ret
  || List.exists (fun b -> List.exists (fun (i : instr) ->
  match i.op with
  | Io_span _ | Dma _ -> true
  | Call { callee = Direct key; _ } | Pool { body = key; _ } | Protocol { body = key; _ } ->
      (match i.ty, Hashtbl.find_opt p.functions key with
       | Some ty, Some { tied_to = From { authorities = _ :: _; _ }; _ } ->
           Type_inf.is_linear_type ty || holds p ty
       | Some ty, _ -> holds p ty
       | None, _ -> false)
  | Call _ -> Option.fold ~none:false ~some:(holds p) i.ty
  | _ -> false) b.instrs) f.blocks

(* The pins of the region pools, not a type of a program with such a name. *)
let pins (program : Ir.program) = List.sort_uniq compare (List.concat_map (fun (f : func) ->
  if Ast.source_file_of_loc f.def_loc <> Ast.builtin_region_file then []
  else List.filter_map (fun (l : local) -> match l.kind, Ir_lower.shape l.local_ty with
    | Param _, TypeIndexed (name, _) when String.starts_with ~prefix:"RegionPin__" name -> Some name
    | _ -> None) f.locals) program.functions)

(* What the rules know of the program before they see a body. *)
let program_of ~changes (program : Ir.program) =
  let table n = Hashtbl.create n in
  let p = { functions = table 1024; structs = table 256; variants = table 64;
            holding = table 256; summaries = table 1024; externs = table 64;
            kinds = List.sort_uniq compare (List.concat_map ends_directly program.functions);
            guards = lock_guard_types program; facts = table 64; lends_guard = table 64;
            changes; pins = pins program } in
  List.iter (function
    | External_function { name; params; _ } -> Hashtbl.replace p.externs name params
    | External_symbol _ -> ()) program.externals;
  List.iter (fun (f : func) -> Hashtbl.replace p.functions f.key f) program.functions;
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace p.structs name (List.map snd fields)
    | Variant { name; types; cases; _ } ->
        Hashtbl.replace p.variants name (types, List.filter_map snd cases)
    | Enum _ | View _ | Opaque _ -> ()) program.declarations;
  p

(* The row is about a field as its guard has it ([Guarded]), not about a place
   of one record. When both say the same conflict, the record is named. *)
let of_guard_field x = Text_search.contains x.text "guarded("

let findings ~changes (program : Ir.program) =
  let p = program_of ~changes program in
  let guard_types = guard_types program in
  let found = Hashtbl.create 256 in
  let better x old = x.certain && not old.certain
    || x.certain = old.certain && of_guard_field old && not (of_guard_field x) in
  let note x =
    (* Two arguments of one call are one conflict, whichever is seen first. *)
    let first, second = if x.form = "call conflict"
      then (min x.loc x.made, max x.loc x.made) else (x.loc, x.made) in
    let key = (x.func, first, second, x.rule, x.form) in
    match Hashtbl.find_opt found key with
    | Some old when not (better x old) -> ()
    | _ -> Hashtbl.replace found key x in
  let look (f : func) report =
    let ended = ref [] in
    if may_hold_owner f && may_follow p f then
      follow_guards p f ~guard_types ~ends:(fun at -> ended := at :: !ended) ~report;
    analyse p f ~ended:!ended ~report in
  let judge (f : func) =
    Hashtbl.replace p.summaries f.key (look f (Some note)) in
  (* A call is seen through its callee's summary, so callees come first. In a
     cycle no order does that. Its functions are looked at, without reporting,
     until no summary changes, and reported then.

     This ends. After [widen_after] rounds a summary only grows ([grow]), every
     place that is added has no number or local in it, and there are finitely
     many of those; the parameter pairs and record kinds are finitely many
     anyway. So only finitely many rounds can change anything. *)
  let settle cycle =
    let rec round n =
      let changed = List.fold_left (fun changed (f : func) ->
        let found = look f None in
        let old = Hashtbl.find_opt p.summaries f.key in
        let grown = grow ~widen:(n > widen_after)
            (Option.value old ~default:{ touches = []; keeps = []; ends = [];
                                         returns = Option.map (fun _ -> []) found.returns })
            found in
        Hashtbl.replace p.summaries f.key grown;
        changed || old <> Some grown) false cycle in
      if changed then round (n + 1) in
    round 1;
    List.iter (fun (f : func) -> ignore (look f (Some note))) cycle in
  List.iter (fun cycle ->
    match List.filter (fun (f : func) -> f.blocks <> []) cycle with
    | [] -> ()
    | [f] when not (List.mem f.key (callees f)) -> judge f
    | cycle -> settle cycle) (call_cycles p program);
  List.sort compare (Hashtbl.fold (fun _ x acc -> x :: acc) found [])

(* What refuses a program (docs/BORROW_LIST.md, "What is refused"); the other
   rows are listed until #2135 decides them. *)
let refused x =
  x.later <> None || x.access = Give && x.one_call || x.form = outlived_guard
  || x.form = untied_beside_guard
  || x.ended <> None || x.form = transfers_other
  (* The end of an authority is reported with the use after it, or by the move. *)
  || x.form = outlives_place && (x.access <> End || x.rule = "F5")

(* An owner, a record or a witness ended and what was made from it is used
   again: the error is at that use, or at the call that ends the record. *)
let later_error x (l : later) =
  let seen loc = Ir_lower.seen_from loc in
  if x.form = ends_record then
    (x.loc, Printf.sprintf
      "%s may invalidate live derived value '%s' from authority '%s': it is used \
       again at %s" l.ending l.derived l.owner (seen x.loc l.used))
  else if x.form = changes_witness then
    (x.loc, Printf.sprintf
      "%s cannot run while '%s' contains a live %s witness: it is used again at %s"
      l.ending l.derived l.owner (seen x.loc l.used))
  else
    (l.used, Printf.sprintf
      "%s '%s' is derived from %s'%s' and cannot be used after %s at %s%s" l.what l.derived
      (if x.access = Give then x.moved ^ " value " else "") l.owner l.ending
      (seen l.used x.loc) (match l.fact with
       | None -> ""
       | Some name when l.parameter -> Printf.sprintf
           ". It holds a '%s' that came in as a parameter beside the guard, and \
            nothing says that it outlives the guard: use it before the release. If \
            a value of the type '%s' stays good without the lock (an owner, a pin, a \
            count), its declaration says so with `outlives_guard`"
           name name
       | Some name -> Printf.sprintf
           ". It holds a '%s' of this hold of the lock, so what it says is known \
            only while the guard is held: make a new one after taking the lock again. If \
            a value of the type '%s' stays good without the lock (an owner, a pin, a \
            count), its declaration says so with `outlives_guard`"
           name name))

(* Two borrows that may be of one place (B5). *)
let undecided =
  ", and nothing shows that the two places are apart. Only these are apart: \
   different constant indices, different fields, constant ranges that do not \
   overlap, and the two sides of a split, `s[0..<k]` and `s[k..<n]`. Use the \
   first borrow for the last time before the second one is made, read what is \
   needed into a local by value, or make both from one split"

(* The two places of a conflict as the program spells them. *)
let error_text x =
  let first, second = match x.ended, Text_search.find_sub x.text 0 " / " with
    | Some places, _ -> places
    | None, -1 -> (x.text, x.text)
    | None, i -> (String.sub x.text 0 i,
                  String.sub x.text (i + 3) (String.length x.text - i - 3)) in
  let made = Ir_lower.seen_from x.loc x.made in
  let borrow = if x.against then "exclusive borrow" else "shared borrow" in
  if x.form = untied_beside_guard then Printf.sprintf
      "this result holds a '%s' beside a guard, and the function was lent no \
       guard, so the value cannot be tied to the guard here. Take them apart \
       into names, `let (guard, value) = ...`, from a tuple, or give the type \
       `outlives_guard` if it stays good without the lock" x.text
  else if x.form = outlived_guard then Printf.sprintf
      "cannot end authority '%s' while derived guard '%s' is live: the guard \
       was made from it at %s and has to be consumed first" first second made
  else if x.form = transfers_other then Printf.sprintf
      "loan_transfer must return a pointer derived only from its source authority, \
       and on some path this returns '%s'" first
  else if x.form = outlives_place then
    let place, lent = if x.access = Keep && first <> second then Some first, second
      else None, first in
    let what = if x.rule = "F5" then "the local" else "the authority or the call that lends" in
    Printf.sprintf "a borrow of '%s' made at %s %s: it would outlive %s '%s'" lent made
      (match x.access, place with
       | Return_it, _ -> "is returned here"
       | End, _ -> "is still used after this scope"
       | _, Some place -> Printf.sprintf "is stored in '%s' here" place
       | _, None -> "is stored here where nothing says for how long") what lent
  else if x.ended = None then Printf.sprintf
      "%s value '%s' was already consumed when the call that is lent it runs: \
       it is an operand at %s too" x.moved first made
  else if x.form = "call conflict" then Printf.sprintf
      "one call may not use a place in conflicting ways: '%s' is an operand, and \
       so is the %s of '%s' made at %s%s" first borrow second made
      (if x.certain then "" else undecided)
  else
    let use = match x.access with
      | _ when x.form = "callee uses the place" ->
          if writes x.access then "is written by this call" else "is read by this call"
      | Read -> "is read here" | Write -> "is written here"
      | Share -> "is borrowed here" | _ -> "is borrowed exclusively here" in
    Printf.sprintf
      "'%s' %s while the %s of '%s' made at %s is still in use%s" first use borrow second made
      (if of_guard_field x then
         ". Two references may be of one record, so what a guard protects in a \
          field is one place: use the first borrow for the last time before this"
       else if x.certain then ": a borrow lasts until its last use" else undecided)

(* One borrow that is used too late conflicts with every access before that
   use, and two operands of a call with each other. One of them is reported. *)
let errors ~changes program =
  let ends, others = List.partition (fun x -> refused x && x.later <> None && not x.one_call)
      (findings ~changes program) in
  let reported = Hashtbl.create 8 in
  let first key = not (Hashtbl.mem reported key) && (Hashtbl.replace reported key (); true) in
  let in_order = List.sort (fun a b ->
    compare (a.func, a.loc, of_guard_field a) (b.func, b.loc, of_guard_field b)) in
  let ended = List.filter_map (fun x ->
    if first (x.func, "", x.made.pos_cnum) then Option.map (later_error x) x.later
    else None) (in_order ends) in
  ended @ List.filter_map (fun x ->
    if not (refused x) then None
    else
      let text = error_text x in
      let line = (x.loc : Ast.loc).pos_lnum in
      if x.ended = None
         || if x.form = "call conflict" then first (x.func, text, line)
            else first (x.func, "", x.made.pos_cnum)
      then Some (x.loc, text) else None)
    (in_order others)

let access_text = function
  | Read -> "read" | Write -> "write" | Share -> "shared borrow"
  | Lend -> "exclusive borrow" | Reserve -> "exclusive argument" | Give -> "move"
  | End -> "end" | Keep -> "store" | Return_it -> "return"

let write ~changes file program =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  Out_channel.with_open_bin file (fun out ->
    output_string out
      "rule\tform\toverlap\tthrough\tat\taccess\tmade\tloan\tfunction\tplaces\tlater\n";
    List.iter (fun x ->
      Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" x.rule x.form
        (if x.certain then "certain" else "unproven") x.through (at x.loc) (access_text x.access)
        (at x.made) (if x.against then "exclusive" else "shared") x.func x.text
        (match x.later with
         | Some l -> Printf.sprintf "%s '%s' at %s, %s" l.what l.derived (at l.used) l.ending
         | None -> "-"))
      (findings ~changes program))
