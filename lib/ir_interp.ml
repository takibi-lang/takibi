(* GitHub issue #2134: the reference interpreter. It runs the common IR
   (lib/ir.ml) one instruction at a time in a memory that knows which storage
   is live, how large it is and which bytes were written, and stops at the
   first instruction that violates docs/MEMORY_MODEL.md. docs/IR_INTERPRETER.md
   says what it checks and what it cannot run.

   What it cannot run stops it too ([Refused]). It never skips an instruction,
   except those listed in [no_effect], which change nothing it models. *)

open Ast

type kind =
  | Violation   (* the memory model, or a fact of the checker, does not hold *)
  | Trap        (* a run-time check of the program failed: defined behaviour *)
  | Refused     (* outside what this interpreter can run *)

type report = {
  kind : kind;
  reason : string;
  at : Ast.loc;
  func : string;
  instruction : string;     (* its text, or the terminator *)
  callers : (string * Ast.loc) list;  (* innermost first *)
}

type outcome = Finished of int | Stopped of report

exception Stop of kind * string
exception Exit_program of int

let violation fmt = Printf.ksprintf (fun s -> raise (Stop (Violation, s))) fmt
let trap fmt = Printf.ksprintf (fun s -> raise (Stop (Trap, s))) fmt
let refuse fmt = Printf.ksprintf (fun s -> raise (Stop (Refused, s))) fmt

(* ---- Memory ------------------------------------------------------------- *)

(* Bytes, which of them are initialized, and where a stored pointer came
   from, by the offset of its first byte. *)
type bytes_ = {
  data : Bytes.t;
  init : Bytes.t;   (* '\001': initialized; '\002': moved out; '\003': a stale handle *)
  origins : (int, origin) Hashtbl.t;
  mutable vouched : loan option;        (* the witness of a handle *)
}

and allocation = {
  name : string;
  base : int;                           (* never reused *)
  size : int;
  content : bytes_;
  writable : bool;
  mutable ended : string option;        (* why it is no longer live *)
  code : string option;                 (* a function's address *)
  mutable loans : loan list;            (* those that have not ended *)
  mutable view : int64 option list option;
      (* This is the storage of a view. A view has no bytes; it gets one here,
         to be moved out of and borrowed. The list is its known indices. *)
}

(* A pointer acts for one borrow, or for the owner of the object. *)
and origin = {
  home : allocation;
  via : loan option;
  number : bool;                        (* it was kept as a number *)
}

(* A borrow that the program made. It ends at the first access to its bytes
   that does not go through it, which is legal as long as nothing uses it
   later: that is B3 seen from the end. *)
and loan = {
  parent : loan option;
  needs : loan list;                    (* the authorities it was reached with (B9) *)
  exclusive : bool;
  first : int;                          (* the bytes it lends, as addresses *)
  last : int;                           (* one more than the last *)
  of_ : string;                         (* the object *)
  made : string;
  cast : bool;                          (* a raw pointer made from a place *)
  guarded : bool;                       (* of a place reached with a guard *)
  mutable reserved : bool;              (* until its Activate (E4) *)
  mutable held : int;                   (* the running calls it was lent to *)
  mutable over : string option;         (* what ended it *)
}

(* A scalar is kept as its type prints it: sign- or zero-extended. A number
   keeps the origin of the pointer it was made from. *)
type value =
  | Word of int64 * origin option
  | Fat of int64 * origin option * int   (* a slice *)
  | View of int64 option list            (* and its indices, where known *)
  | Whole of bytes_                          (* a struct, array, tuple, variant *)
  | Nothing                                  (* void, or an erased view *)

let fresh_bytes size initialized = {
  data = Bytes.make size '\000';
  init = Bytes.make size (if initialized then '\001' else '\000');
  origins = Hashtbl.create 1; vouched = None }

(* The offsets in [from, from + len) that hold a pointer's origin. *)
let origins_in b from len =
  let count = Hashtbl.length b.origins in
  if count = 0 then []
  else if count < len then
    Hashtbl.fold (fun off a acc ->
      if off >= from && off < from + len then (off, a) :: acc else acc) b.origins []
  else List.filter_map (fun i ->
    Option.map (fun a -> (from + i, a)) (Hashtbl.find_opt b.origins (from + i)))
    (List.init len Fun.id)

let blit source from target at len ~pointer_size =
  let moved = origins_in source from len in
  Bytes.blit source.data from target.data at len;
  Bytes.blit source.init from target.init at len;
  if Hashtbl.length target.origins > 0 then
    for off = at - pointer_size + 1 to at + len - 1 do
      Hashtbl.remove target.origins off
    done;
  List.iter (fun (off, a) ->
    if off + pointer_size <= from + len then
      Hashtbl.replace target.origins (at + off - from) a) moved

(* ---- The machine -------------------------------------------------------- *)

module Addresses = Map.Make (Int)

type code = {
  func : Ir.func;
  blocks : (int, Ir.block) Hashtbl.t;
  locals : (int, Ir.local) Hashtbl.t;
  values : int;                         (* one more than the largest id *)
  types : (int, type_expr) Hashtbl.t;   (* of the results *)
  claimed : Ir_raw.Ints.t;
}

type frame = {
  code : code;
  results : value option array;
  storage : (int, allocation) Hashtbl.t;     (* the live locals *)
  lent : (int, value) Hashtbl.t;             (* a borrowed parameter: the
                                                caller's place *)
  indices : (string, int64) Hashtbl.t;       (* the `n` of its parameter types *)
}

type machine = {
  program : Ir.program;
  functions : (string, Ir.func) Hashtbl.t;
  compiled : (string, code) Hashtbl.t;
  structs : (string, (string * type_expr) list * bool * int option) Hashtbl.t;
  enums : (string, type_expr * (string * Exact_int.integer) list * bool) Hashtbl.t;
  variants : (string, string list * (string * type_expr option) list) Hashtbl.t;
  views : (string, unit) Hashtbl.t;
  layouts : (type_expr, int * int) Hashtbl.t;
  padded : (type_expr, bool) Hashtbl.t; (* some byte may be no part of a value *)
  globals : (string, (type_expr * (allocation, string) result)) Hashtbl.t;
  strings : (string, allocation) Hashtbl.t;
  code_addresses : (string, allocation) Hashtbl.t;
  output : int -> string -> unit;
  mutable live : allocation Addresses.t;
  mutable next_address : int;
  mutable steps : int;                  (* instructions left to run *)
  mutable stack : (string * Ast.loc) list;
  mutable current : (string * Ast.loc * string Lazy.t);
  mutable frames : frame list;          (* the running calls *)
  linear : (string, unit) Hashtbl.t;    (* structs and views *)
  statics : (string, string list) Hashtbl.t;
}

let pointer_size () = Target_info.layout_pointer_bit_width () / 8

let align_up n a = if a <= 1 then n else (n + a - 1) / a * a

let allocate m ?(writable = true) ?code ~initialized name size align =
  let align = max align 16 in
  (* The gap keeps one object's end from being another's start. *)
  let base = align_up (m.next_address + 16) align in
  m.next_address <- base + size;
  let a = { name; base; size; content = fresh_bytes size initialized; writable;
            ended = None; code; loans = []; view = None } in
  m.live <- Addresses.add base a m.live;
  a

let end_storage m a why =
  a.ended <- Some why;
  m.live <- Addresses.remove a.base m.live

(* ---- Types and layout --------------------------------------------------- *)

let shape = Ir_lower.shape
let text = Ir.type_text

(* Without a range or another fact. *)
let rec plain_type t = match shape t with
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> plain_type base
  | t -> t

type form =
  | Scalar of { size : int; signed : bool; wire : bool }
                                  (* [wire]: most significant byte first *)
  | Pointer                       (* a pointer, a reference or a function *)
  | Slice
  | Struct_form of (string * type_expr) list * bool * int option
  | Variant_form of (string * type_expr option) list
  | Array_form of type_expr * int
  | Tuple_form of type_expr list
  | Erased

let rec form m t =
  let scalar ?(wire = false) size signed = Scalar { size; signed; wire } in
  match plain_type t with
  | TypeBool | TypeU8 -> scalar 1 false
  | TypeI8 -> scalar 1 true
  | TypeI16 -> scalar 2 true
  | TypeU16 -> scalar 2 false
  | TypeU16Be -> scalar 2 false ~wire:true
  | TypeU32Be -> scalar 4 false ~wire:true
  | TypeI32 -> scalar 4 true
  | TypeU32 | TypeSrcLoc -> scalar 4 false
  | TypeI64 -> scalar 8 true
  | TypeU64 -> scalar 8 false
  | TypeIsize -> scalar (pointer_size ()) true
  | TypeUsize -> scalar (pointer_size ()) false
  | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ | TypeFn _ -> Pointer
  | TypeSlice _ -> Slice
  | TypeArray (t, n) -> Array_form (t, n)
  | TypeTuple ts -> Tuple_form ts
  | TypeVoid | TypeView _ -> Erased
  | TypeVariant (name, _, targs) -> variant m name targs
  | TypeNamed name | TypeIndexed (name, _) ->
      (match Hashtbl.find_opt m.structs name, Hashtbl.find_opt m.enums name with
       | Some (fields, packed, align), _ -> Struct_form (fields, packed, align)
       | None, Some (underlying, _, _) -> form m underlying
       | None, None ->
           if Hashtbl.mem m.views name then Erased
           else if Hashtbl.mem m.variants name then variant m name []
           else refuse "a value of type '%s', which has no declaration here" name)
  | t -> refuse "a value of type '%s'" (text t)

and variant m name targs =
  match Hashtbl.find_opt m.variants name with
  | None -> refuse "a value of variant '%s', which has no declaration here" name
  | Some (params, cases) ->
      if List.compare_lengths params targs <> 0 then
        refuse "variant '%s' with %d type arguments" name (List.length targs);
      let bindings = List.combine params targs in
      Variant_form (List.map (fun (case, payload) ->
        (case, Option.map (Generic_variant.substitute bindings) payload)) cases)

let rec layout m t =
  match Hashtbl.find_opt m.layouts t with
  | Some l -> l
  | None ->
      let l = match form m t with
        | Scalar { size; _ } -> (size, size)
        | Pointer -> (pointer_size (), pointer_size ())
        | Slice -> (2 * pointer_size (), pointer_size ())
        | Erased -> (0, 1)
        | Array_form (t, n) -> let size, align = layout m t in (size * n, align)
        | Struct_form (fields, packed, align) ->
            snd (walk m ~packed ?align (List.map snd fields))
        | Tuple_form ts -> snd (walk m ts)
        | Variant_form cases -> snd (walk m (TypeU32 :: List.filter_map snd cases)) in
      Hashtbl.replace m.layouts t l; l

(* The offset of each part, and the size and alignment of the whole. *)
and walk m ?(packed = false) ?align parts =
  let offsets, size, natural = List.fold_left (fun (offsets, at, most) t ->
    let size, align = layout m t in
    let align = if packed then 1 else align in
    let at = align_up at align in
    (at :: offsets, at + size, max most align)) ([], 0, 1) parts in
  let align = Option.value align ~default:natural in
  (List.rev offsets, (align_up size align, align))

let size_of m t = fst (layout m t)

(* The number of [case], and where its payload is. *)
let find_case cases name case =
  let rec go n = function
    | (c, _) :: _ when c = case -> n
    | _ :: rest -> go (n + 1) rest
    | [] -> refuse "internal: variant '%s' has no case '%s'" name case in
  go 0 cases

let payload_offset m cases index =
  let offsets, _ = walk m (TypeU32 :: List.filter_map snd cases) in
  let before = List.filteri (fun i _ -> i < index) cases in
  List.nth offsets (1 + List.length (List.filter_map snd before))

(* ---- Scalars ------------------------------------------------------------ *)

let normalize ~size ~signed n =
  let unused = 64 - 8 * size in
  if unused = 0 then n
  else if signed then Int64.shift_right (Int64.shift_left n unused) unused
  else Int64.shift_right_logical (Int64.shift_left n unused) unused

let fit m t n = match form m t with
  | Scalar { size; signed; _ } -> normalize ~size ~signed n
  | Pointer -> normalize ~size:(pointer_size ()) ~signed:false n
  | _ -> n

let is_signed m t = match form m t with Scalar { signed; _ } -> signed | _ -> false

let compare_as signed a b =
  if signed then Int64.compare a b else Int64.unsigned_compare a b

(* What the type says about its values. The checker's narrowed types are
   among them, so a wrong fact is found at the first value that breaks it. *)
let rec type_problem m t n = match shape t with
  | TypeRefined (lo, hi, base, _) ->
      let signed = is_signed m base in
      let at_least = if signed then Int64.compare n (Int64.of_int lo) >= 0
        else lo <= 0 || Int64.unsigned_compare n (Int64.of_int lo) >= 0 in
      let below = if signed then Int64.compare n (Int64.of_int hi) < 0
        else hi > 0 && Int64.unsigned_compare n (Int64.of_int hi) < 0 in
      if at_least && below then type_problem m base n else Some (text t)
  | TypeMultiple (k, _) | TypeAlignedPtr (k, _) ->
      if k <= 1 || Int64.unsigned_rem n (Int64.of_int k) = 0L then None
      else Some (text t)
  | TypeBool -> if n = 0L || n = 1L then None else Some "bool"
  | TypeNamed name | TypeIndexed (name, _) ->
      (match Hashtbl.find_opt m.enums name with
       | Some (_, cases, false)
         when not (List.exists (fun (_, v) -> fit m t (Exact_int.pattern v) = n) cases) ->
           Some name
       | _ -> None)
  | _ -> None

let check_type m t = function
  | Word (n, _) ->
      Option.iter (fun name ->
        violation "%Ld is not a value of type '%s'" n name) (type_problem m t n)
  | _ -> ()

let swap_bytes size n =
  let r = ref 0L in
  for i = 0 to size - 1 do
    r := Int64.logor (Int64.shift_left !r 8)
        (Int64.logand (Int64.shift_right_logical n (8 * i)) 255L)
  done; !r

(* ---- Values in memory --------------------------------------------------- *)

let initialized b off len =
  let rec go i = i >= off + len || (Bytes.get b.init i = '\001' && go (i + 1)) in
  go off

let get_word b off size ~signed =
  let n = ref 0L in
  for i = size - 1 downto 0 do
    n := Int64.logor (Int64.shift_left !n 8)
        (Int64.of_int (Char.code (Bytes.get b.data (off + i))))
  done;
  normalize ~size ~signed !n

let put_word b off size n origin =
  for i = 0 to size - 1 do
    Bytes.set b.data (off + i)
      (Char.chr (Int64.to_int (Int64.shift_right_logical n (8 * i)) land 255));
    Bytes.set b.init (off + i) '\001'
  done;
  if Hashtbl.length b.origins > 0 then
    for i = off - pointer_size () + 1 to off + size - 1 do
      Hashtbl.remove b.origins i
    done;
  if size = pointer_size () then
    Option.iter (Hashtbl.replace b.origins off) origin

(* The first part of a value of type [t] that was not written: padding and
   the payloads of other cases do not count. *)
let rec unwritten m t b off path =
  let parts names types offsets =
    List.fold_left2 (fun acc (name, t) at -> match acc with
      | Some _ -> acc
      | None -> unwritten m t b (off + at) (path ^ name))
      None (List.combine names types) offsets in
  match form m t with
  | Erased -> None
  | Scalar _ | Pointer | Slice ->
      if initialized b off (size_of m t) then None else Some path
  | Array_form (t, n) ->
      let size = size_of m t in
      (match form m t with
       | Scalar _ | Pointer when initialized b off (size * n) -> None
       | _ ->
           let rec go i = if i = n then None
             else match unwritten m t b (off + i * size)
                          (Printf.sprintf "%s[%d]" path i) with
               | None -> go (i + 1) | found -> found in
           go 0)
  | Struct_form (fields, packed, align) ->
      let types = List.map snd fields in
      parts (List.map (fun (f, _) -> "." ^ f) fields) types
        (fst (walk m ~packed ?align types))
  | Tuple_form ts ->
      parts (List.mapi (fun i _ -> Printf.sprintf ".%d" i) ts) ts (fst (walk m ts))
  | Variant_form cases ->
      if not (initialized b off 4) then Some (path ^ "'s case")
      else
        let tag = Int64.to_int (get_word b off 4 ~signed:false) in
        (match List.nth_opt cases tag with
         | None -> violation "%d is not a case of variant '%s'" tag (text t)
         | Some (case, Some payload) ->
             unwritten m payload b (off + payload_offset m cases tag)
               (path ^ " as " ^ case)
         | Some (_, None) -> None)

let decode m t b off =
  match form m t with
  | Erased -> Nothing
  | Scalar { size; signed; wire } ->
      let n = get_word b off size ~signed in
      Word ((if wire then swap_bytes size n else n), Hashtbl.find_opt b.origins off)
  | Pointer -> Word (get_word b off (pointer_size ()) ~signed:false,
                     Hashtbl.find_opt b.origins off)
  | Slice ->
      let p = pointer_size () in
      Fat (get_word b off p ~signed:false, Hashtbl.find_opt b.origins off,
           Int64.to_int (get_word b (off + p) p ~signed:false))
  | Struct_form _ | Variant_form _ | Array_form _ | Tuple_form _ ->
      let size = size_of m t in
      let part = fresh_bytes size false in
      blit b off part 0 size ~pointer_size:(pointer_size ());
      Whole part

(* Whether a value of the type may leave bytes of its storage alone. *)
let rec has_padding m t = match Hashtbl.find_opt m.padded t with
  | Some known -> known
  | None ->
      let gaps ts = List.exists (has_padding m) ts
        || List.fold_left (fun n t -> n + size_of m t) 0 ts < size_of m t in
      let found = match form m t with
        | Erased | Scalar _ | Pointer | Slice -> false
        | Array_form (t, _) -> has_padding m t
        | Struct_form (fields, _, _) -> gaps (List.map snd fields)
        | Tuple_form ts -> gaps ts
        | Variant_form cases -> List.exists (fun (_, payload) ->
            gaps (TypeU32 :: Option.to_list payload)) cases in
      Hashtbl.replace m.padded t found; found

(* GitHub issue #2468: a value of a struct, variant or tuple brings no
   padding, as in the compiled program, where it is loaded and stored part by
   part. So a store leaves the padding of its target unwritten, whatever the
   target or the source held there. The bytes between the parts, and those of
   other cases of a variant, are padding. *)
let rec forget_padding m t b off = if has_padding m t then
  let parts found =
    let last = List.fold_left (fun at (t, from) ->
      Bytes.fill b.init (off + at) (from - at) '\000';
      forget_padding m t b (off + from);
      from + size_of m t) 0 found in
    Bytes.fill b.init (off + last) (size_of m t - last) '\000' in
  match form m t with
  | Erased | Scalar _ | Pointer | Slice -> ()
  | Array_form (t, n) ->
      for i = 0 to n - 1 do forget_padding m t b (off + i * size_of m t) done
  | Struct_form (fields, packed, align) ->
      let types = List.map snd fields in
      parts (List.combine types (fst (walk m ~packed ?align types)))
  | Tuple_form ts -> parts (List.combine ts (fst (walk m ts)))
  | Variant_form cases ->
      (* Without a case it holds no value, and a read of it is reported. *)
      if initialized b off 4 then
        let tag = Int64.to_int (get_word b off 4 ~signed:false) in
        match List.nth_opt cases tag with
        | Some (_, Some payload) ->
            parts [(TypeU32, 0); (payload, payload_offset m cases tag)]
        | Some (_, None) | None -> parts [(TypeU32, 0)]

let encode m t v b off = match form m t, v with
  | Erased, _ -> ()
  | Scalar { size; wire; _ }, Word (n, origin) ->
      put_word b off size (if wire then swap_bytes size n else n) origin
  | Pointer, Word (n, origin) -> put_word b off (pointer_size ()) n origin
  | Slice, Fat (n, origin, len) ->
      let p = pointer_size () in
      put_word b off p n origin;
      put_word b (off + p) p (Int64.of_int len) None
  | (Struct_form _ | Variant_form _ | Array_form _ | Tuple_form _), Whole part ->
      let size = size_of m t in
      if Bytes.length part.data <> size then
        refuse "internal: %d bytes stored as '%s'" (Bytes.length part.data) (text t);
      blit part 0 b off size ~pointer_size:(pointer_size ());
      forget_padding m t b off
  | _ -> refuse "internal: a value of another form stored as '%s'" (text t)

(* ---- Accesses ----------------------------------------------------------- *)

let describe a = Printf.sprintf "'%s' (%d bytes)" a.name a.size

type purpose =
  | Reading
  | Writing
  | On_a_cell   (* an atomic operation: legal through a shared borrow (B2) *)
  | Under_guard (* a write that a guard allows (S2): a shared borrow of the struct
                   around the place says nothing about it *)

let here m =
  let func, (at : Ast.loc), _ = m.current in
  Printf.sprintf "%s:%d:%d in %s" (Ast.source_file_of_loc at) at.pos_lnum
    (at.pos_cnum - at.pos_bol + 1) func

let rec comes_from loan other = other == loan
  || match other.parent with Some p -> comes_from loan p | None -> false

let rec ended loan = match loan.over with
  | Some why -> Some (loan, why)
  | None ->
      match Option.bind loan.parent ended with
      | Some _ as found -> found
      | None -> List.find_map ended loan.needs

(* The borrow that an access to [first, last) through this pointer acts for. An
   address that was kept as a number does not hold on to the borrow of a cast:
   when that has ended or is too narrow, it acts for what the cast was made
   from. Making a pointer of a computed number is what needs `unsafe`. *)
let acts_for origin first last =
  let rec from = function
    | Some { cast = true; over; first = a; last = b; parent; _ }
      when over <> None || first < a || last > b -> from parent
    | via -> via in
  if origin.number then from origin.via else origin.via

let kind_of loan = if loan.exclusive then "an exclusive" else "a shared"

(* An access to [first, last) through [via] ends every borrow it conflicts
   with (B1, B2, B5). It may not end one that a running call was given (B3), or
   write below one that is reserved (E4). *)
let touch m what purpose a via first last =
  let asked = purpose in
  let purpose = match purpose, via with
    | Writing, Some { guarded = true; _ } -> Under_guard
    | _ -> purpose in
  Option.iter (fun loan ->
    (match ended loan with
     | Some (l, why) ->
         violation "%s through %s borrow of '%s' made at %s, which had ended: %s"
           what (kind_of l) l.of_ l.made why
     | None -> ());
    if asked = Writing && not loan.exclusive then
      violation "%s through a shared borrow of '%s' made at %s" what a.name loan.made;
    if first < loan.first || last > loan.last then
      violation "%s of '%s' outside what was borrowed at %s" what a.name loan.made) via;
  if a.loans <> [] then begin
    let conflicts l =
      l.first < last && first < l.last
      && (purpose = Writing || l.exclusive && not l.reserved
          || purpose = Under_guard && (l.exclusive || l.guarded))
      && not (match via with Some v -> comes_from l v | None -> false) in
    List.iter (fun l -> if conflicts l && ended l = None then begin
      if l.held > 0 then
        violation "%s of '%s' while %s borrow of it made at %s is lent to a running call"
          what a.name (kind_of l) l.made;
      if l.reserved then
        violation "%s of '%s' while the borrow made at %s waits for its call"
          what a.name l.made;
      l.over <- Some (Printf.sprintf "%s at %s" what (here m)) end) a.loans;
    a.loans <- List.filter (fun l -> ended l = None) a.loans
  end

(* The storage that [size] bytes at an address are in. An address made from
   a pointer may only reach that pointer's object. One without an origin (a
   literal, or a number read back byte by byte) may reach any live object. *)
let resolve m what (address, origin) size =
  let at = Int64.to_int address in
  match origin with
  | Some { home = a; _ } ->
      (match a.ended with
       | Some why -> violation "%s of %d bytes in '%s', which is no longer live: %s"
                       what size a.name why
       | None -> ());
      let off = at - a.base in
      if off < 0 || off + size > a.size then
        violation "%s of %d bytes at offset %d of %s: out of bounds"
          what size off (describe a);
      (a, off)
  | None ->
      match Addresses.find_last_opt (fun base -> base <= at) m.live with
      | Some (base, a) when at - base + size <= a.size -> (a, at - base)
      | _ when address = 0L -> violation "%s of %d bytes at address 0" what size
      | _ -> violation "%s of %d bytes at 0x%Lx, which is in no live storage"
               what size address

(* The same for an access. One through a number without an origin says
   nothing about borrows. *)
let reach m what purpose (address, origin) size =
  let a, off = resolve m what (address, origin) size in
  Option.iter (fun o ->
    let first = a.base + off in
    touch m what purpose a (acts_for o first (first + size)) first (first + size)) origin;
  (a, off)

(* A new borrow of [size] bytes. *)
let lend m ?(needs = []) ?(cast = false) ?(guarded = false) ~exclusive ~reserved (address, origin) size =
  match origin with
  | Some ({ home = a; _ } as o) when size > 0 ->
      let first = Int64.to_int address in
      let last = first + size in
      let via = acts_for o first last in
      let guarded = guarded || match via with Some l -> l.guarded | None -> false in
      if exclusive then
        List.iter (fun l ->
          if l.reserved && l.first < last && first < l.last
             && not (match via with Some v -> comes_from l v | None -> false)
             && ended l = None then
            violation "a second exclusive borrow of '%s' while the one made at %s \
                       waits for its call" a.name l.made) a.loans;
      touch m "a borrow" (if exclusive && not reserved
         then (if guarded then Under_guard else Writing) else Reading)
        a via first last;
      let same l = not l.exclusive && l.parent == via && l.needs = [] && needs = [] && l.cast = cast
                   && l.guarded = guarded && l.first = first
                   && l.last = last in
      let loan = match if exclusive then None else List.find_opt same a.loans with
        | Some l -> l
        | None ->
            let l = { parent = via; needs; of_ = a.name; exclusive; first; last; made = here m; cast; guarded; reserved;
                      held = 0; over = None } in
            a.loans <- l :: a.loans; l in
      Some { home = a; via = Some loan; number = false }
  | _ -> origin

(* The storage of a value of type [t] that is initialized. *)
let readable_at m ?(purpose = Reading) t where =
  let size = size_of m t in
  let a, off = reach m "a read" purpose where size in
  Option.iter (fun part ->
    violation "a read of '%s%s' %s" a.name part
      (if Bytes.contains (Bytes.sub a.content.init off size) '\002'
       then "after it was moved out"
       else if Bytes.contains (Bytes.sub a.content.init off size) '\003'
       then "after a call that may have destroyed what it names"
       else "before it was written"))
    (unwritten m t a.content off (if off = 0 then "" else Printf.sprintf "+%d" off));
  (a, off)

let read m ?purpose t where =
  if form m t = Erased then Nothing
  else let a, off = readable_at m ?purpose t where in decode m t a.content off

let write m ?(purpose = Writing) t (address, origin) v =
  if form m t <> Erased then begin
    let a, off = reach m "a write" purpose (address, origin) (size_of m t) in
    if not a.writable then violation "a write to read-only '%s'" a.name;
    encode m t v a.content off
  end

(* ---- Constants ---------------------------------------------------------- *)

let constant_bytes m s =
  match Hashtbl.find_opt m.strings s with
  | Some a -> a
  | None ->
      let n = String.length s in
      let a = allocate m ~writable:false ~initialized:true
          (Printf.sprintf "%S" s) (n + 1) 1 in
      Bytes.blit_string s 0 a.content.data 0 n;
      Hashtbl.replace m.strings s a; a

let owned a = Some { home = a; via = None; number = false }

let address_of a = Word (Int64.of_int a.base, owned a)

let function_address m name =
  match Hashtbl.find_opt m.code_addresses name with
  | Some a -> address_of a
  | None ->
      let a = allocate m ~writable:false ~code:name ~initialized:false
          ("fn " ^ name) 1 16 in
      Hashtbl.replace m.code_addresses name a; address_of a

let field_offset m owner field =
  match Hashtbl.find_opt m.structs owner with
  | None -> refuse "internal: a field of '%s', which is not a struct" owner
  | Some (fields, packed, align) ->
      let offsets, _ = walk m ~packed ?align (List.map snd fields) in
      let rec go fields offsets = match fields, offsets with
        | (f, t) :: _, off :: _ when f = field -> (off, t)
        | _ :: fields, _ :: offsets -> go fields offsets
        | _ -> refuse "internal: '%s' has no field '%s'" owner field in
      go fields offsets

let constant m c t = match (c : Ir.const) with
  | Int n -> Word (fit m t n, None)
  | Bool b -> Word ((if b then 1L else 0L), None)
  | Enum (name, case) ->
      (match Hashtbl.find_opt m.enums name with
       | Some (_, cases, _) -> Word (fit m t (Exact_int.pattern (List.assoc case cases)), None)
       | None -> refuse "internal: enum '%s' has no declaration" name)
  | Str s -> address_of (constant_bytes m s)
  | Bytes s ->
      let a = constant_bytes m s in
      Fat (Int64.of_int a.base, owned a, String.length s)
  | Function name -> function_address m name
  | Size_of t -> Word (Int64.of_int (size_of m t), None)
  | Align_of t -> Word (Int64.of_int (snd (layout m t)), None)
  | Offset_of (t, field) ->
      (match Ir_lower.struct_name t with
       | Some owner -> Word (Int64.of_int (fst (field_offset m owner field)), None)
       | None -> refuse "offsetof in '%s'" (text t))
  | Contains_stable_owner t ->
      Word ((if Type_inf.type_contains_stable_owner t then 1L else 0L), None)
  | Src_loc at ->
      (match Src_loc.pack at with
       | Some n -> Word (n, None)
       | None -> refuse "a src_loc() that cannot be packed")
  | Unit -> Nothing

(* ---- Building values ---------------------------------------------------- *)

let build m t fill =
  let b = fresh_bytes (size_of m t) false in
  fill b; Whole b

let build_parts m t ?(packed = false) ?align types values =
  if List.compare_lengths types values <> 0 then
    refuse "internal: %d parts for '%s'" (List.length values) (text t);
  build m t (fun b ->
    let offsets, _ = walk m ~packed ?align types in
    List.iter2 (fun (t, v) off -> encode m t v b off)
      (List.combine types values) offsets)

let build_case m t case payload =
  match form m t with
  | Variant_form cases ->
      let index = find_case cases (text t) case in
      build m t (fun b ->
        put_word b 0 4 (Int64.of_int index) None;
        match List.nth cases index, payload with
        | (_, Some pt), Some v -> encode m pt v b (payload_offset m cases index)
        | (_, None), None -> ()
        | _ -> refuse "internal: the payload of '%s' in '%s'" case (text t))
  | _ -> refuse "internal: '%s' is not a variant" (text t)

let aggregate m t (kind : Ir.aggregate) values = match kind with
  | Struct_value name ->
      (match Hashtbl.find_opt m.structs name with
       | Some (fields, packed, align) ->
           build_parts m t ~packed ?align (List.map snd fields) values
       | None -> refuse "internal: struct '%s' has no declaration" name)
  | Array_value ->
      (match form m t with
       | Array_form (elem, _) -> build_parts m t (List.map (fun _ -> elem) values) values
       | _ -> refuse "internal: an array value of type '%s'" (text t))
  | Tuple_value ->
      (match form m t with
       | Tuple_form ts -> build_parts m t ts values
       | _ -> refuse "internal: a tuple value of type '%s'" (text t))
  | Variant_value (_, case) -> build_case m t case (List.nth_opt values 0)

(* ---- Arithmetic --------------------------------------------------------- *)

let element_size m t = match Ir_lower.pointee t with
  | Some t -> Int64.of_int (size_of m t)
  | None -> refuse "internal: '%s' is not a pointer" (text t)

let is_pointer t = match shape t with
  | TypePtr _ | TypeAlignedPtr _ -> true | _ -> false

let word what = function
  | Word (n, origin) -> (n, origin)
  | Nothing | View _ -> (0L, None)
  | Fat _ | Whole _ -> refuse "internal: %s is not a number" what

let truth b = Word ((if b then 1L else 0L), None)

(* A number made from one pointer and plain numbers keeps its origin. *)
let one_origin a b = match a, b with
  | Some a, None | None, Some a -> Some a
  | _ -> None

let failed (evidence : Ir.evidence) fmt = Printf.ksprintf (fun s ->
  match evidence with
  | Checked -> raise (Stop (Trap, s))
  | Trusted -> raise (Stop (Violation, s ^ ", in unsafe code that promises it cannot"))
  | Proved -> raise (Stop (Violation, s ^ ", although the checker proved it cannot"))) fmt

let binary m operator (left, lt) (right, rt) operand_ty nonzero result_ty =
  let a, oa = word "an operand" left and b, ob = word "an operand" right in
  let number n origin = Word (fit m result_ty n, origin) in
  match (operator : binop) with
  | Add when is_pointer lt ->
      number (Int64.add a (Int64.mul b (element_size m lt))) oa
  | Add when is_pointer rt ->
      number (Int64.add b (Int64.mul a (element_size m rt))) ob
  | Sub when is_pointer lt && is_pointer rt ->
      number (Int64.div (Int64.sub a b) (max 1L (element_size m lt))) None
  | Sub when is_pointer lt ->
      number (Int64.sub a (Int64.mul b (element_size m lt))) oa
  | Shl | Shr ->
      (* The amount has a type of its own. *)
      let size = size_of m operand_ty in
      if Int64.unsigned_compare b (Int64.of_int (8 * size)) >= 0 then
        violation "a shift of a %d-bit value by %Ld" (8 * size) b;
      let a = fit m operand_ty a and by = Int64.to_int b in
      number (if operator = Shl then Int64.shift_left a by
              else if is_signed m operand_ty then Int64.shift_right a by
              else Int64.shift_right_logical a by) None
  | _ ->
      let a = fit m operand_ty a and b = fit m operand_ty b in
      let signed = is_signed m operand_ty in
      let order test = truth (test (compare_as signed a b)) in
      let result n origin = number (fit m operand_ty n) origin in
      let divide () =
        let evidence = Option.value nonzero ~default:Ir.Checked in
        if b = 0L then failed evidence "a division by zero" in
      match operator with
      | Add -> result (Int64.add a b) (one_origin oa ob)
      | Sub -> result (Int64.sub a b) (if ob = None then oa else None)
      | Mul -> result (Int64.mul a b) None
      | Div ->
          divide ();
          if signed then begin
            let least = fit m operand_ty
                (Int64.shift_left 1L (8 * size_of m operand_ty - 1)) in
            if a = least && b = -1L then trap "a signed division that overflows";
            result (Int64.div a b) None
          end else result (Int64.unsigned_div a b) None
      | Mod ->
          divide ();
          result (if not signed then Int64.unsigned_rem a b
                  else if b = -1L then 0L else Int64.rem a b) None
      | Band -> result (Int64.logand a b) (one_origin oa ob)
      | Bor -> result (Int64.logor a b) (one_origin oa ob)
      | Bxor -> result (Int64.logxor a b) (one_origin oa ob)
      | Lt -> order (fun c -> c < 0) | Le -> order (fun c -> c <= 0)
      | Gt -> order (fun c -> c > 0) | Ge -> order (fun c -> c >= 0)
      | Eq -> truth (a = b) | Ne -> truth (a <> b)
      | And | Or | Shl | Shr -> refuse "internal: this operator is not lowered"

let convert m v ~target ~(range : Ir.evidence option) =
  match v with
  | Nothing | View _ | Whole _ -> v
  | Fat (n, origin, len) ->
      (match form m target with
       | Slice ->
           (* The minimum length is part of the type. *)
           (match shape target with
            | TypeSlice (_, least, _) when len < least ->
                violation "a slice of %d elements as '%s'" len (text target)
            | _ -> v)
       | Pointer -> Word (n, origin)
       | _ -> refuse "a slice converted to '%s'" (text target))
  | Word (n, origin) ->
      let kept = fit m target n in
      (* The range is one of the number, before it loses bits. *)
      (match range, type_problem m target n with
       | Some evidence, Some name ->
           failed evidence "a cast of %Ld to '%s' fails" n name
       | _ -> ());
      (match shape target, type_problem m target kept with
       | (TypeNamed name | TypeIndexed (name, _)), Some _ ->
           trap "%Ld is no case of enum '%s'" kept name
       | _ -> ());
      let whole = match form m target with
        | Pointer -> true | Scalar { size; _ } -> size >= pointer_size () | _ -> false in
      Word (kept, if whole then origin else None)

(* ---- Places ------------------------------------------------------------- *)

(* Where a place is. [length]: it is all that a slice refers to. [step]: it
   is what a raw pointer refers to, so an index counts whole targets. *)
type spot = {
  address : int64;
  origin : origin option;
  spot_ty : type_expr;
  length : int option;
  step : bool;
  under : loan list;   (* of the authorities on its path *)
}

let operand m frame = function
  | Ir.Const (c, t) -> constant m c t
  | Ir.Value id ->
      match frame.results.(id) with
      | Some v -> v
      | None -> refuse "internal: %%%d has no value yet" id

let operand_type frame = function
  | Ir.Const (_, t) -> t
  | Ir.Value id -> Hashtbl.find frame.code.types id

let moved spot by spot_ty =
  { spot with address = Int64.add spot.address (Int64.of_int by); spot_ty;
              length = None; step = false }

let index_value m frame o =
  let n, _ = word "an index" (operand m frame o) in
  (n, is_signed m (operand_type frame o))

(* Whether [n] is in 0..<limit; a negative or huge number is not. *)
let within (n, _) limit = Int64.compare n 0L >= 0 && Int64.compare n (Int64.of_int limit) < 0

let show (n, signed) = if signed then Int64.to_string n else Printf.sprintf "%Lu" n

let rec spot_of m frame (place : Ir.place) =
  let start = match place.root with
    | Local id ->
        let l = Hashtbl.find frame.code.locals id in
        let address, origin = match Hashtbl.find_opt frame.lent id with
          | Some v -> word "a borrowed parameter" v
          | None ->
              match Hashtbl.find_opt frame.storage id with
              | Some a -> (Int64.of_int a.base, owned a)
              | None -> violation "'%s' is used outside its scope" l.name in
        { address; origin; spot_ty = l.local_ty; length = None; step = false; under = [] }
    | Global name ->
        (match Hashtbl.find_opt m.globals name with
         | Some (spot_ty, Ok a) ->
             { address = Int64.of_int a.base; origin = owned a; spot_ty;
               length = None; step = false; under = [] }
         | Some (_, Error why) -> refuse "global '%s': %s" name why
         | None -> refuse "the external symbol '%s'" name)
    | Pointee o ->
        let t = operand_type frame o in
        match operand m frame o, Ir_lower.pointee t with
        | Fat (address, origin, len), Some elem ->
            { address; origin; spot_ty = elem; length = Some len; step = false; under = [] }
        | Word (address, origin), Some target ->
            { address; origin; spot_ty = target; length = None; step = is_pointer t; under = [] }
        | _ -> refuse "internal: a dereference of '%s'" (text t) in
  List.fold_left (fun spot (step : Ir.projection) -> match step with
    | Under (Guard { holder; _ } | Cpu { holder; _ } | Stopped { holder }
             | Slot_token { holder }) ->
        { spot with under = authority m frame holder @ spot.under }
    | Field { owner; field } ->
        let off, t = field_offset m owner field in
        moved spot off t
    | View_as (TypeSlice (elem, _, _)) ->
        let count = size_of m spot.spot_ty / size_of m elem in
        { (moved spot 0 elem) with length = Some count }
    | View_as t ->
        (match spot.length with
         | Some len when len * size_of m spot.spot_ty < size_of m t ->
             violation "%d bytes seen as '%s', which has %d"
               (len * size_of m spot.spot_ty) (text t) (size_of m t)
         | _ -> ());
        moved spot 0 t
    | Case { variant; case } ->
        (match form m spot.spot_ty with
         | Variant_form cases ->
             let index = find_case cases variant case in
             let tag = read m TypeU32 (spot.address, spot.origin) in
             if fst (word "a case" tag) <> Int64.of_int index then
               violation "the payload of '%s::%s' while the value holds another case"
                 variant case;
             (match List.nth cases index with
              | _, Some payload -> moved spot (payload_offset m cases index) payload
              | _, None -> refuse "internal: '%s' has no payload" case)
         | _ -> refuse "internal: a case of '%s'" (text spot.spot_ty))
    | Index { index; bounds } ->
        let i = index_value m frame index in
        let elem, limit = match spot.length, spot.step, shape spot.spot_ty with
          | Some len, _, _ -> (spot.spot_ty, Some len)
          | None, true, _ -> (spot.spot_ty, None)
          | None, false, TypeArray (elem, n) -> (elem, Some n)
          | None, false, t -> refuse "internal: an index into '%s'" (text t) in
        (match limit with
         | Some n when not (within i n) ->
             failed bounds "index %s is out of the bounds of %d elements" (show i) n
         | _ -> ());
        let by = Int64.mul (fst i) (Int64.of_int (size_of m elem)) in
        { spot with address = Int64.add spot.address by; spot_ty = elem;
                    length = None; step = false }) start place.path

(* Reaching a place with an authority borrows the authority: when it is given
   up, what was reached ends with it. *)
and authority m frame holder =
  let spot = spot_of m frame holder in
  let size = match spot.origin with
    | Some { home = { view = Some _; _ }; _ } -> 1
    | _ -> size_of m spot.spot_ty in
  match spot.origin with
  | Some { home; _ } when size > 0 ->
      let _, off = reach m "a use of the authority" Reading (spot.address, spot.origin) size in
      if Bytes.contains (Bytes.sub home.content.init off size) '\002' then
        violation "a use of the authority '%s' after it was given up" home.name;
      (match lend m ~exclusive:false ~reserved:false (spot.address, spot.origin) size with
       | Some { via = Some loan; _ } -> loan :: spot.under
       | _ -> spot.under)
  | _ -> spot.under

(* The spot of a place that is read, written or borrowed. The type the
   lowering gave the place must be the one its path leads to. *)
let target_of m frame (place : Ir.place) =
  let spot = spot_of m frame place in
  let whole = spot.length <> None
              || place.path = [] && match place.root with Pointee _ -> true | _ -> false in
  if not whole
     && Ir_lower.bare_pointee spot.spot_ty <> Ir_lower.bare_pointee place.place_ty then
    refuse "internal: a place of type '%s' that the lowering calls '%s'"
      (text spot.spot_ty) (text place.place_ty);
  spot

let where spot = (spot.address, spot.origin)

(* A number at a fixed address is a device's register, not memory. *)
let check_device m (access : Ir.access) spot =
  if access = Volatile && spot.origin = None
     && (match Addresses.find_last_opt (fun b -> b <= Int64.to_int spot.address) m.live with
         | Some (base, a) -> Int64.to_int spot.address >= base + a.size
         | None -> true) then
    refuse "a device register at 0x%Lx" spot.address

(* ---- Instructions ------------------------------------------------------- *)

(* The elements a slice, reference or pointer operand refers to. *)
let extent m frame o =
  let t = operand_type frame o in
  let elem = match Ir_lower.pointee t with
    | Some t -> t | None -> refuse "internal: '%s' as a range" (text t) in
  match operand m frame o with
  | Fat (n, origin, len) -> ((n, origin), elem, len)
  | Word (n, origin) -> ((n, origin), elem, 1)
  | _ -> refuse "internal: '%s' as a range" (text t)

let readable m (where, elem, count) =
  let size = size_of m elem in
  if size * count = 0 then None
  else Some (readable_at m (TypeArray (elem, count)) where)

let writable m (where, elem, count) =
  let size = size_of m elem in
  if size * count = 0 then None
  else begin
    let a, off = reach m "a write" Writing where (size * count) in
    if not a.writable then violation "a write to read-only '%s'" a.name;
    Some (a, off)
  end

let atomic m frame (spec : Atomic_spec.t) address operands ty =
  let where = word "an address" (operand m frame address) in
  let p = pointer_size () in
  if Int64.unsigned_rem (fst where) (Int64.of_int p) <> 0L then
    violation "an atomic access at 0x%Lx, which is not aligned" (fst where);
  let old () = read m ~purpose:On_a_cell TypeUsize where in
  let store v = write m ~purpose:On_a_cell TypeUsize where v in
  let result () = match ty with
    | Some t -> t | None -> refuse "internal: '%s' without a result" spec.name in
  let same a b = fst (word "a word" a) = fst (word "a word" b) in
  match spec.operation, operands with
  | Load, [] -> old ()
  | Store, [v] -> store v; Nothing
  | Exchange, [v] -> let before = old () in store v; before
  | Fetch_add, [v] ->
      let before = old () in
      let a, origin = word "a word" before and b, _ = word "a word" v in
      store (Word (fit m TypeUsize (Int64.add a b), origin)); before
  | Compare_exchange, [expected; desired] ->
      let hit = same (old ()) expected in
      if hit then store desired;
      truth hit
  | Compare_swap, [expected; desired] ->
      let before = old () in
      if same before expected then begin
        store desired; build_case m (result ()) Atomic_spec.cas_swapped None
      end else build_case m (result ()) Atomic_spec.cas_observed (Some before)
  | _ -> refuse "internal: the operands of '%s'" spec.name

let compute m (f : Ir.compute) values ty =
  let numbers = List.map (fun v -> fst (word "an operand" v)) values in
  let t = match ty with Some t -> t | None -> refuse "internal: no result type" in
  match f, numbers with
  | (Min | Max), [a; b] ->
      let smaller = compare_as (is_signed m t) a b <= 0 in
      Word ((if smaller = (f = Min) then a else b), None)
  | Wrapping_mul, [a; b] -> Word (fit m t (Int64.mul a b), None)
  | (Checked_add | Checked_mul), [a; b] ->
      let r = fit m TypeUsize (if f = Checked_add then Int64.add a b else Int64.mul a b) in
      let overflows = if f = Checked_add then Int64.unsigned_compare r a < 0
        else a <> 0L && Int64.unsigned_div (fit m TypeUsize (-1L)) a
                        |> fun most -> Int64.unsigned_compare b most > 0 in
      if overflows then build_case m t "Overflow" None
      else build_case m t "Value" (Some (Word (r, None)))
  | _ -> refuse "internal: the operands of a built-in"

let compile m key =
  match Hashtbl.find_opt m.compiled key with
  | Some code -> code
  | None ->
      let func = match Hashtbl.find_opt m.functions key with
        | Some f -> f
        | None -> refuse "function '%s', which has no common IR" key in
      let blocks = Hashtbl.create 16 and locals = Hashtbl.create 16 in
      let types = Hashtbl.create 64 and top = ref 0 in
      List.iter (fun (b : Ir.block) ->
        Hashtbl.replace blocks b.label b;
        List.iter (fun (i : Ir.instr) ->
          top := max !top (i.id + 1);
          Option.iter (Hashtbl.replace types i.id) i.ty) b.instrs) func.blocks;
      List.iter (fun (l : Ir.local) -> Hashtbl.replace locals l.local_id l) func.locals;
      let code = { func; blocks; locals; types; values = !top; claimed = Ir_raw.claimed func } in
      Hashtbl.replace m.compiled key code; code

let start_local m frame (l : Ir.local) =
  Option.iter (fun a -> end_storage m a "its scope began again")
    (Hashtbl.find_opt frame.storage l.local_id);
  let size, align = layout m l.local_ty in
  let align = max align (Option.value l.align ~default:1) in
  let view = form m l.local_ty = Erased in
  let a = allocate m ~initialized:false l.name (if view then 1 else size) align in
  if view then a.view <- Some [];
  Hashtbl.replace frame.storage l.local_id a;
  a

let extern m name arguments = match name, arguments with
  | "linux_write", [fd; buffer; length] ->
      let fd = Int64.to_int (fst (word "a descriptor" fd)) in
      if fd <> 1 && fd <> 2 then refuse "linux_write to descriptor %d" fd;
      let n = Int64.to_int (fst (word "a length" length)) in
      (match readable m (word "a buffer" buffer, TypeU8, n) with
       | Some (a, off) -> m.output fd (Bytes.sub_string a.content.data off n)
       | None -> ());
      Word (Int64.of_int n, None)
  | "linux_exit_asm", [code] ->
      raise (Exit_program (Int64.to_int (fst (word "a status" code)) land 255))
  | _ -> refuse "a call of the external function '%s'" name

(* These change nothing that is modelled: there is one context, no device and
   no authority yet. *)
let no_effect : Ir.op -> bool = function
  | Consume _ | Cpu_begin _
  | Fence (Signal_fence | Dma_publish | Dma_consume) -> true
  | _ -> false

(* Terminators count too: an empty loop has no instruction. *)
let count m =
  m.steps <- m.steps - 1;
  if m.steps < 0 then refuse "a program this long: the limit of instructions is reached"

let borrowed m ?needs ?cast ?guarded (kind : Ir.borrow_kind) phase where size = match kind with
  | Raw -> snd where
  | Shared -> lend m ?needs ?cast ?guarded ~exclusive:false ~reserved:false where size
  | Exclusive -> lend m ?needs ?cast ?guarded ~exclusive:true ~reserved:(phase = Ir.Reserved) where size

(* ---- Owners and views --------------------------------------------------- *)

(* The storage of a whole view, if this is one. *)
let view_at spot = match spot.origin with
  | Some { home = { view = Some indices; _ } as a; _ }
    when spot.address = Int64.of_int a.base -> Some (a, indices)
  | _ -> None

let load_view m spot use = match view_at spot with
  | None -> View []
  | Some (a, indices) ->
      ignore (reach m "a read" Reading (where spot) 1);
      if Bytes.get a.content.init 0 = '\002' then
        violation "a read of '%s' after it was moved out" a.name;
      if use = Ir.Move then begin
        ignore (reach m "a move" Writing (where spot) 1);
        Bytes.set a.content.init 0 '\002'
      end;
      View indices

let store_view m spot v = match view_at spot with
  | None -> ()
  | Some (a, _) ->
      ignore (reach m "a write" Writing (where spot) 1);
      a.view <- Some (match v with View indices -> indices | _ -> []);
      Bytes.set a.content.init 0 '\001'

(* A linear value in these bytes that nobody consumed. *)
let rec unconsumed m t b off =
  let any types offsets = List.find_map (fun x -> x)
      (List.map2 (fun t at -> unconsumed m t b (off + at)) types offsets) in
  match form m t with
  | Scalar _ | Pointer | Slice | Erased -> None
  | Array_form (elem, n) ->
      (match form m elem with
       | Scalar _ | Pointer | Slice | Erased -> None
       | _ ->
           let size = size_of m elem in
           let rec go i = if i = n then None else
             match unconsumed m elem b (off + i * size) with
             | None -> go (i + 1) | found -> found in
           go 0)
  | Struct_form (fields, packed, align) ->
      let size = size_of m t in
      let types = List.map snd fields in
      (match shape t with
       | TypeNamed name | TypeIndexed (name, _) when Hashtbl.mem m.linear name ->
           let state = Bytes.sub b.init off size in
           if Bytes.contains state '\001' && not (Bytes.contains state '\002')
           then Some (text t) else None
       | _ -> any types (fst (walk m ~packed ?align types)))
  | Tuple_form ts -> any ts (fst (walk m ts))
  | Variant_form cases ->
      if not (initialized b off 4) then None
      else
        let tag = Int64.to_int (get_word b off 4 ~signed:false) in
        match List.nth_opt cases tag with
        | Some (_, Some payload) ->
            unconsumed m payload b (off + payload_offset m cases tag)
        | _ -> None

(* A local that is overwritten or ends must not hold one. *)
let check_consumed m (l : Ir.local) a what =
  let found = match a.view, shape l.local_ty with
    | Some _, (TypeView (name, _) | TypeNamed name | TypeIndexed (name, _)) ->
        if Hashtbl.mem m.linear name && Bytes.get a.content.init 0 = '\001'
        then Some (text l.local_ty) else None
    | _ -> unconsumed m l.local_ty a.content 0 in
  Option.iter (fun t ->
    violation "%s '%s' while it holds a '%s' that nothing consumed" what l.name t) found

(* ---- Indices ------------------------------------------------------------ *)

let rec static m indices : static_arg -> int64 option = function
  | StaticName n -> Hashtbl.find_opt indices n
  | StaticInt n -> Some (Int64.of_int n)
  | StaticGlobal (name, _) ->
      (match Hashtbl.find_opt m.globals name with
       | Some (_, Ok a) -> Some (Int64.of_int a.base) | _ -> None)
  | StaticAdd (a, b) -> both m indices Int64.add a b
  | StaticSub (a, b) -> both m indices Int64.sub a b
  | StaticMul (a, b) -> both m indices Int64.mul a b
  | _ -> None
and both m indices f a b = match static m indices a, static m indices b with
  | Some a, Some b -> Some (f a b) | _ -> None

(* The parameter types of a call name the same index more than once to say
   that two arguments belong together. The checker compares the names it gave
   the indices; here their values are compared. *)
let agree m indices (l : Ir.local) index n =
  match static m indices index, index with
  | Some known, _ when known <> n ->
      violation "'%s' is of index %Ld where the call has %Ld" l.name n known
  | None, StaticName name -> Hashtbl.replace indices name n
  | _ -> ()

let bind_indices m indices (l : Ir.local) v =
  let args = List.iter2 (fun index n -> Option.iter (agree m indices l index) n) in
  let rec go t v = match t, v with
    | (TypeBorrow t | TypeBorrowMut t | TypeSink t), v -> go t v
    | TypeSingleton (_, index), Word (n, _) -> agree m indices l index n
    | (TypeView (_, a) | TypeIndexed (_, a)), View known
      when List.compare_lengths a known = 0 -> args a known
    | (TypeView (_, a) | TypeIndexed (_, a)), Word (_, Some { home = { view = Some known; _ }; _ })
      when List.compare_lengths a known = 0 -> args a known
    | TypeIndexed (name, a), (Whole _ | Word _) ->
        (match Hashtbl.find_opt m.structs name, Hashtbl.find_opt m.statics name, v with
         | Some (fields, packed, align), Some names, (Whole _ | Word (_, Some _)) ->
             let bytes, start = match v with
               | Whole b -> (b, 0)
               | Word (at, Some { home; _ }) -> (home.content, Int64.to_int at - home.base)
               | _ -> assert false in
             let offsets = fst (walk m ~packed ?align (List.map snd fields)) in
             List.iter2 (fun (_, t) at -> match t with
               | TypeSingleton (base, StaticName n)
                 when initialized bytes (start + at) (size_of m base) ->
                   (match decode m base bytes (start + at),
                          List.find_opt (fun (name, _) -> name = n)
                            (if List.compare_lengths names a = 0 then List.combine names a else []) with
                    | Word (n, _), Some (_, index) -> agree m indices l index n
                    | _ -> ())
               | _ -> ()) fields offsets
         | _ -> ())
    | _ -> () in
  go l.local_ty v

(* ---- Handles ------------------------------------------------------------ *)

(* After a function that declares `invalidates_T` a value of type T is dead,
   unless the witness it came from is still held. It may be in a local, or
   loaded and waiting for its operation: `read(h, reap())`. *)
let invalidate m effects =
  let kinds = List.filter_map (fun e ->
    if String.starts_with ~prefix:"invalidates_" e then
      Some (String.sub e 12 (String.length e - 12)) else None) effects in
  let kill t content = match shape t with
    | TypeNamed name | TypeIndexed (name, _) when List.mem name kinds ->
        let vouched = match content.vouched with
          | Some loan -> ended loan = None | None -> false in
        if not vouched then
          Bytes.iteri (fun i c ->
            if c = '\001' then Bytes.set content.init i '\003') content.init
    | _ -> () in
  if kinds <> [] then List.iter (fun frame ->
    Hashtbl.iter (fun id a ->
      kill (Hashtbl.find frame.code.locals id).local_ty a.content) frame.storage;
    Array.iteri (fun id v -> match v, Hashtbl.find_opt frame.code.types id with
      | Some (Whole b), Some t -> kill t b
      | _ -> ()) frame.results) m.frames

let effects m key = match Hashtbl.find_opt m.functions key with
  | Some f -> f.effects | None -> []

(* Whether a type is a borrow, if it is exclusive, and of what. *)
let lends t = match shape t with
  | TypeRef t | TypeSlice (t, _, SliceReadonly) -> Some (false, t)
  | TypeRefMut t | TypeSlice (t, _, _) -> Some (true, t)
  | _ -> None

let via_of = function
  | Word (_, Some { via; _ }) | Fat (_, Some { via; _ }, _) -> via
  | _ -> None

(* What the signature says about the result: whose authority it is reached
   with, and that it is a handle an argument vouches for. *)
let result_of m effects (sources : Expr_types.sources) arguments t v =
  let needs = match sources with
    | From { authorities; _ } ->
        List.filter_map (fun i -> Option.bind (List.nth_opt arguments i) via_of) authorities
    | No_borrow | Unknown -> [] in
  let lent exclusive origin address size =
    (* `loan_transfer`: the result leaves the authority the body reached it
       with, and depends only on those the signature names. *)
    let origin = if List.mem "loan_transfer" effects then
        Option.map (fun o -> { o with via = None }) origin else origin in
    if needs = [] then origin
    else lend m ~needs ~exclusive ~reserved:false (address, origin) size in
  match t, v with
  | _, Whole b when List.mem "handle_of_witness" effects ->
      b.vouched <- List.find_map via_of arguments; v
  | Some t, Word (n, origin) ->
      (match lends t with
       | Some (exclusive, elem) -> Word (n, lent exclusive origin n (size_of m elem))
       | None -> v)
  | Some t, Fat (n, origin, len) ->
      (match lends t with
       | Some (exclusive, elem) -> Fat (n, lent exclusive origin n (len * size_of m elem), len)
       | None -> v)
  | _ -> v

(* What a raw pointer made from a place borrows. *)
let raw_kind m frame (i : Ir.instr) place spot : Ir.borrow_kind =
  let fields name = Option.map (fun (fields, _, _) -> List.map snd fields)
      (Hashtbl.find_opt m.structs name) in
  match Ir_raw.lends ~fields ~type_of:(operand_type frame) place with
  | Raw -> Raw
  | _ when Ir_raw.Ints.mem i.id frame.code.claimed -> Raw
  | Exclusive -> (match spot.origin with
      | Some { via = Some { exclusive = false; _ }; _ } -> Shared
      | _ -> Exclusive)
  | kind -> kind

(* B4: a loaded reference or slice is lent on. *)
let reborrow m kind phase v t =
  let size = match Ir_lower.pointee t with
    | Some t -> size_of m t | None -> refuse "internal: a reborrow of '%s'" (text t) in
  match v with
  | Word (n, origin) -> Word (n, borrowed m kind phase (n, origin) size)
  | Fat (n, origin, len) ->
      Fat (n, borrowed m kind phase (n, origin) (size * len), len)
  | v -> v

let rec instruction m frame (i : Ir.instr) : value =
  let value = operand m frame and type_ = operand_type frame in
  let result () = match i.ty with
    | Some t -> t | None -> refuse "internal: no result type" in
  match i.op with
  | op when no_effect op -> Nothing
  | Storage_live id ->
      ignore (start_local m frame (Hashtbl.find frame.code.locals id)); Nothing
  | Storage_dead id ->
      (match Hashtbl.find_opt frame.storage id with
       | Some a ->
           check_consumed m (Hashtbl.find frame.code.locals id) a "the scope ends of";
           end_storage m a "its scope has ended";
           Hashtbl.remove frame.storage id
       | None -> refuse "internal: the end of a local that is not live");
      Nothing
  | Load (place, access, use) ->
      let spot = target_of m frame place in
      check_device m access spot;
      let t = place.place_ty in
      if form m t = Erased then load_view m spot use else
      let v = read m t (where spot) in
      (match v, spot.origin with
       | Whole b, Some { home; _ } when place.path = [] -> b.vouched <- home.content.vouched
       | _ -> ());
      (* A moved value is gone from where it was. *)
      (if use = Move && size_of m t > 0 then
         let a, off = reach m "a move" Writing (where spot) (size_of m t) in
         Bytes.fill a.content.init off (size_of m t) '\002');
      (match use with
       | Reborrow (kind, phase) -> reborrow m kind phase v t
       | Copy | Move -> v)
  | Store (place, access, o) ->
      let v = value o in
      let spot = target_of m frame place in
      check_device m access spot;
      check_type m place.place_ty v;
      (match place, spot.origin with
       | { root = Local id; path = []; _ }, Some { home; _ } when Hashtbl.mem frame.storage id ->
           check_consumed m (Hashtbl.find frame.code.locals id) home "a write to";
           home.content.vouched <- (match v with Whole b -> b.vouched | _ -> None)
       | _ -> ());
      if form m place.place_ty = Erased then store_view m spot v
      else write m ~purpose:(if Ir.under_guard place then Under_guard else Writing)
          place.place_ty (where spot) v;
      Nothing
  | Borrow (kind, phase, place) ->
      let spot = target_of m frame place in
      let count, elem = match spot.length, shape spot.spot_ty with
        | Some len, _ -> (len, spot.spot_ty)
        | None, TypeArray (elem, n) -> (n, elem)
        | None, _ -> (1, spot.spot_ty) in
      (* A reference is to live storage; a raw pointer need not be. *)
      let size = if view_at spot <> None then 1 else count * size_of m elem in
      if kind <> Raw && size > 0 then ignore (resolve m "a borrow" (where spot) size);
      let lent = if kind = Raw then raw_kind m frame i place spot else kind in
      let origin = borrowed m ~needs:spot.under ~cast:(kind = Raw)
          ~guarded:(Ir.under_guard place) lent phase (where spot) size in
      (match form m (result ()) with
       | Slice -> Fat (spot.address, origin, count)
       | Pointer | Scalar _ | Struct_form _ | Variant_form _ | Array_form _
       | Tuple_form _ | Erased ->
           (* An owner lent to a `borrow` parameter has the owner's type. *)
           Word (spot.address, origin))
  | Subslice { kind; phase; base; lo; hi; bounds } ->
      let spot = spot_of m frame base in
      let elem, limit = match spot.length, spot.step, shape spot.spot_ty with
        | Some len, _, _ -> (spot.spot_ty, Some len)
        | None, true, _ when base.path = [] -> (spot.spot_ty, None)
        | None, _, TypeArray (elem, n) -> (elem, Some n)
        | None, _, t -> refuse "internal: a range of '%s'" (text t) in
      let lo = index_value m frame lo and hi = index_value m frame hi in
      let ordered = Int64.compare (fst lo) 0L >= 0
                    && Int64.compare (fst lo) (fst hi) <= 0 in
      let fits = match limit with
        | Some n -> Int64.compare (fst hi) (Int64.of_int n) <= 0 | None -> true in
      if not (ordered && fits) then
        failed bounds "the range %s..<%s of %s elements" (show lo) (show hi)
          (match limit with Some n -> string_of_int n | None -> "unknown many");
      let by = Int64.mul (fst lo) (Int64.of_int (size_of m elem)) in
      let address = Int64.add spot.address by in
      let count = Int64.to_int (Int64.sub (fst hi) (fst lo)) in
      Fat (address, borrowed m ~needs:spot.under ~guarded:(Ir.under_guard base) kind phase
             (address, spot.origin)
             (count * size_of m elem), count)
  | Binary { operator; left; right; operand_ty; nonzero } ->
      binary m operator (value left, type_ left) (value right, type_ right)
        operand_ty nonzero (result ())
  | Bitnot o ->
      Word (fit m (result ()) (Int64.lognot (fst (word "an operand" (value o)))), None)
  | Convert { operand = o; range; from = _; explicit = _ } ->
      (match convert m (value o) ~target:(result ()) ~range with
       | Word (n, Some origin) when Ir_lower.pointee (result ()) = None ->
           Word (n, Some { origin with number = true })
       | v -> v)
  | Aggregate (kind, os) -> aggregate m (result ()) kind (List.map value os)
  | Mint ((Struct_mint s | Cpu_mint s), os) ->
      aggregate m (result ()) (Struct_value s) (List.map value os)
  | Mint (View_mint _, _) ->
      View (match result () with
        | TypeView (_, a) | TypeIndexed (_, a) -> List.map (static m frame.indices) a
        | _ -> [])
  | Component (o, n) ->
      (match value o, form m (type_ o) with
       | Whole b, Tuple_form ts ->
           decode m (List.nth ts n) b (List.nth (fst (walk m ts)) n)
       | _ -> refuse "internal: a part of '%s'" (text (type_ o)))
  | Length o ->
      (match value o with
       | Fat (_, _, len) -> Word (Int64.of_int len, None)
       | _ -> refuse "internal: the length of '%s'" (text (type_ o)))
  | Discriminant place ->
      let spot = target_of m frame place in
      let tag = read m TypeU32 (where spot) in
      (match form m spot.spot_ty with
       | Variant_form cases
         when Int64.to_int (fst (word "a case" tag)) < List.length cases -> tag
       | Variant_form _ -> violation "a variant that holds no case"
       | _ -> refuse "internal: the case of '%s'" (text spot.spot_ty))
  | Slice_equal (a, b) ->
      let (_, ea, na) as left = extent m frame a and (_, _, nb) as right = extent m frame b in
      truth (na = nb && match readable m left, readable m right with
        | Some (a, i), Some (b, j) ->
            let n = na * size_of m ea in
            Bytes.sub a.content.data i n = Bytes.sub b.content.data j n
        | _ -> true)
  | Compute (f, os) -> compute m f (List.map value os) i.ty
  | Copy_range { target; source } ->
      let (tw, elem, nt) = extent m frame target and (sw, _, ns) = extent m frame source in
      let count = min nt ns in
      (match readable m (sw, elem, count), writable m (tw, elem, count) with
       | Some (a, i), Some (b, j) ->
           let n = count * size_of m elem in
           if a == b && i < j + n && j < i + n then
             violation "slice_copy between ranges of '%s' that overlap" a.name;
           blit a.content i b.content j n ~pointer_size:(pointer_size ());
           if has_padding m elem then
             for k = 0 to count - 1 do
               forget_padding m elem b.content (j + k * size_of m elem)
             done
       | _ -> ());
      Word (Int64.of_int count, None)
  | Zero_range o ->
      let (_, elem, count) as range = extent m frame o in
      Option.iter (fun (a, off) ->
        let n = count * size_of m elem in
        blit (fresh_bytes n true) 0 a.content off n ~pointer_size:(pointer_size ()))
        (writable m range);
      Nothing
  | Assume_init o -> ignore (readable m (extent m frame o)); Nothing
  | Expect_case { value = o; case; _ } ->
      (match value o, form m (type_ o) with
       | Whole b, Variant_form cases ->
           let tag = Int64.to_int (get_word b 0 4 ~signed:false) in
           if tag <> find_case cases (text (type_ o)) case then
             violation "a value that is claimed to be '%s' holds '%s'" case
               (Option.fold ~none:"no case" ~some:fst (List.nth_opt cases tag));
           Nothing
       | _ -> refuse "internal: the case of '%s'" (text (type_ o)))
  | Exchange (place, o) ->
      let content = value o in
      let spot = target_of m frame place in
      if Ir_lower.bare (result ()) <> Ir_lower.bare place.place_ty then
        refuse "internal: an exchange that gives '%s'" (text (result ()));
      let old = read m place.place_ty (where spot) in
      write m place.place_ty (where spot) content; old
  | Atomic_op { spec; address; operands } ->
      atomic m frame spec address (List.map value operands) i.ty
  | Call { callee; arguments; sources } ->
      let arguments = List.map value arguments in
      (match callee with
       | Direct key ->
           result_of m (effects m key) sources arguments i.ty (call m key i.loc arguments)
       | Extern name -> extern m name arguments
       | Indirect f ->
           match word "a function" (value f) with
           | address, Some { home = { code = Some name; base; _ }; _ }
             when address = Int64.of_int base ->
               if Hashtbl.mem m.functions name then call m name i.loc arguments
               else extern m name arguments
           | address, _ -> violation "a call of 0x%Lx, which is not a function" address)
  | Pool { body; arguments; sources; _ } | Protocol { body; arguments; sources; _ } ->
      let arguments = List.map value arguments in
      result_of m (effects m body) sources arguments i.ty (call m body i.loc arguments)
  | Cpu_end id ->
      (* What was reached with the CPU's authority ends with the block. *)
      Option.iter (fun a -> if a.size > 0 then
          ignore (reach m "the end of the CPU's block" Writing
                    (Int64.of_int a.base, owned a) a.size))
        (Hashtbl.find_opt frame.storage id);
      Nothing
  | Machine { spec; _ } -> refuse "the machine instruction '%s'" spec.name
  | Cpu_event _ -> refuse "waiting for, or notifying, another core"
  | Publish _ -> refuse "a published record"
  | Dma _ -> refuse "device memory"
  | Io_span _ -> refuse "a buffer lent to a system call"
  | Activate id ->
      (match operand m frame (Ir.Value id) with
       | Word (_, Some { home; via = Some loan; _ }) | Fat (_, Some { home; via = Some loan; _ }, _)
         when loan.reserved ->
           loan.reserved <- false;
           touch m "a borrow" Writing home (Some loan) loan.first loan.last
       | _ -> ());
      Nothing
  | Consume _ | Cpu_begin _ | Fence _ -> refuse "internal: not reached"

and call m key loc arguments =
  let code = compile m key in
  let caller = m.current and stack = m.stack in
  m.stack <- (key, loc) :: stack;
  let frame = { code; results = Array.make code.values None;
                storage = Hashtbl.create 8; lent = Hashtbl.create 1;
                indices = Hashtbl.create 4 } in
  let parameters = List.filter_map (fun (l : Ir.local) -> match l.kind with
    | Param mode -> Some (l, mode) | Binding | Slot -> None) code.func.locals in
  if List.compare_lengths parameters arguments <> 0 then
    refuse "internal: %d arguments for '%s'" (List.length arguments) key;
  List.iter2 (fun ((l : Ir.local), (mode : Ir.param_mode)) v ->
    let aggregate = match form m l.local_ty with
      | Struct_form _ | Variant_form _ | Array_form _ | Tuple_form _ -> true
      | Erased -> true
      | Scalar _ | Pointer | Slice -> false in
    bind_indices m frame.indices l v;
    match mode, v with
    | Borrowed_mut, _ -> Hashtbl.replace frame.lent l.local_id v
    | Borrowed, Word _ when aggregate -> Hashtbl.replace frame.lent l.local_id v
    | (Borrowed | Owned | Sunk), _ ->
        let a = start_local m frame l in
        check_type m l.local_ty v;
        if a.view <> None then begin
          a.view <- Some (match v with View known -> known | _ -> []);
          Bytes.set a.content.init 0 '\001'
        end else write m l.local_ty (Int64.of_int a.base, owned a) v;
        a.content.vouched <- (match v with Whole b -> b.vouched | _ -> None))
    parameters arguments;
  let lent = List.filter_map (fun ((l : Ir.local), v) -> match l.kind, v with
    | Param (Borrowed | Borrowed_mut), (Word (_, Some { via; _ }) | Fat (_, Some { via; _ }, _)) -> via
    | _ -> None) (List.combine (List.map fst parameters) arguments) in
  List.iter (fun l -> l.held <- l.held + 1) lent;
  let outer = m.frames in
  m.frames <- frame :: outer;
  let result = run_block m frame (List.hd code.func.blocks) in
  m.frames <- outer;
  invalidate m code.func.effects;
  List.iter (fun l -> l.held <- l.held - 1) lent;
  Hashtbl.iter (fun id a ->
    let l = Hashtbl.find code.locals id in
    (match l.kind with
     | Binding | Slot -> check_consumed m l a "the function returns from"
     | Param _ -> ());
    end_storage m a (Printf.sprintf "'%s' has returned" key)) frame.storage;
  m.stack <- stack;
  m.current <- caller;
  result

and run_block m frame (b : Ir.block) =
  List.iter (fun (i : Ir.instr) ->
    count m;
    m.current <- (frame.code.func.key, i.loc, lazy (Ir.instr_text frame.code.func i));
    let v = instruction m frame i in
    match i.ty with
    | None -> ()
    | Some t -> check_type m t v; frame.results.(i.id) <- Some v) b.instrs;
  let func = frame.code.func in
  m.current <- (func.key, b.term_loc, lazy (Ir.term_text b.term));
  count m;
  let goto label = run_block m frame (Hashtbl.find frame.code.blocks label) in
  match b.term with
  | Goto label -> goto label
  | Branch (o, yes, no) ->
      goto (if fst (word "a condition" (operand m frame o)) <> 0L then yes else no)
  | Switch { on; cases; default } ->
      let t = operand_type frame on in
      let n = fst (word "a switch" (operand m frame on)) in
      let is = function
        | Ir.Case_int k -> fit m t k = n
        | Case_name (name, case) ->
            match Hashtbl.find_opt m.enums name, Hashtbl.find_opt m.variants name with
            | Some (_, cases, _), _ -> fit m t (Exact_int.pattern (List.assoc case cases)) = n
            | None, Some (_, cases) -> Int64.of_int (find_case cases name case) = n
            | None, None -> refuse "internal: '%s' has no declaration" name in
      (match List.find_opt (fun (labels, _) -> List.exists is labels) cases, default with
       | Some (_, label), _ | None, Some label -> goto label
       | None, None -> violation "a match on %Ld, which no arm takes" n)
  | Return None -> Nothing
  | Return (Some o) -> operand m frame o
  | Unreachable -> violation "the end of code that must not be reached"

(* ---- Programs ----------------------------------------------------------- *)

let rec initial m t : Ir.initial -> value = function
  | Zero -> decode m t (fresh_bytes (size_of m t) true) 0
  | Constant (c, ct) -> constant m c ct
  | Converted { value; ty } ->
      let from = match value with
        | Constant (_, t) | Converted { ty = t; _ } | Negated { ty = t; _ } -> t
        | Zero | Composed _ | File_bytes _ | Dma_owner _ -> ty in
      (match initial m from value, form m ty with
       | Word (n, (Some { home = a; _ } as o)), Slice -> Fat (n, o, max 0 (a.size - 1))
       | v, _ -> convert m v ~target:ty ~range:None)
  | Negated { value; ty } ->
      Word (fit m ty (Int64.neg (fst (word "a number" (initial m ty value)))), None)
  | Composed (kind, parts) ->
      let types = match kind, form m t with
        | _, Struct_form (fields, _, _) -> List.map snd fields
        | _, Array_form (elem, _) -> List.map (fun _ -> elem) parts
        | _ -> refuse "internal: the first value of '%s'" (text t) in
      aggregate m t kind (List.map2 (initial m) types parts)
  | File_bytes path ->
      let bytes = In_channel.with_open_bin path In_channel.input_all in
      (match form m t with
       | Array_form (TypeU8, n) when n = String.length bytes ->
           build m t (fun b ->
             Bytes.blit_string bytes 0 b.data 0 n;
             Bytes.fill b.init 0 n '\001')
       | Slice ->
           let a = constant_bytes m bytes in
           Fat (Int64.of_int a.base, owned a, String.length bytes)
       | _ -> refuse "a file as '%s'" (text t))
  | Dma_owner _ -> refuse "device memory"

let create ?(output = fun _ _ -> ()) ?(limit = max_int) (program : Ir.program) =
  let table () = Hashtbl.create 64 in
  let m = { program; functions = table (); compiled = table (); structs = table ();
            enums = table (); variants = table (); views = table (); layouts = table ();
            padded = table ();
            globals = table (); strings = table (); code_addresses = table (); output;
            live = Addresses.empty; next_address = 0x100000; steps = limit; stack = [];
            current = ("", Lexing.dummy_pos, lazy ""); frames = [];
            linear = table (); statics = table () } in
  List.iter (fun (f : Ir.func) -> Hashtbl.replace m.functions f.key f) program.functions;
  List.iter (function
    | Ir.Struct { name; fields; packed; align; kind; statics; _ } ->
        if kind = Some KindLinear then Hashtbl.replace m.linear name ();
        Hashtbl.replace m.statics name (List.map fst statics);
        Hashtbl.replace m.structs name (fields, packed, align)
    | Enum { name; underlying; cases; open_ } ->
        Hashtbl.replace m.enums name (underlying, cases, open_)
    | Variant { name; types; cases; _ } -> Hashtbl.replace m.variants name (types, cases)
    | View { name; kind; _ } ->
        if kind = KindLinear then Hashtbl.replace m.linear name ();
        Hashtbl.replace m.views name ()
    | Opaque _ -> ()) program.declarations;
  List.iter (fun (g : Ir.global) ->
    let content = try
      let size, align = layout m g.global_ty in
      let align = max align (Option.value g.global_align ~default:1) in
      let a = allocate m ~writable:g.writable ~initialized:true g.global_name size align in
      if g.initial <> Zero then
        encode m g.global_ty (initial m g.global_ty g.initial) a.content 0;
      Ok a
    with Stop (_, why) -> Error why in
    Hashtbl.replace m.globals g.global_name (g.global_ty, content)) program.globals;
  m

(* Runs [entry], a definition key, without arguments. *)
let run ?output ?limit program ~entry =
  let m = create ?output ?limit program in
  try
    let result = call m entry Lexing.dummy_pos [] in
    (* A process keeps the low 8 bits of what `main` returns. *)
    let status = match (Hashtbl.find m.functions entry).ret, result with
      | (TypeVoid | TypeTuple []), _ -> 0
      | (TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8 | TypeU16 | TypeU32 | TypeU64
        | TypeIsize | TypeUsize | TypeRefined _), Word (n, _) -> Int64.to_int n land 0xff
      | ty, _ -> refuse "'%s' returns '%s', which gives no exit status" entry (text ty) in
    Finished status
  with
  | Exit_program status -> Finished status
  | Stop (kind, reason) ->
      let func, at, instruction = m.current in
      Stopped { kind; reason; at; func; instruction = Lazy.force instruction;
                callers = m.stack }
  | Stack_overflow ->
      let func, at, _ = m.current in
      Stopped { kind = Refused; reason = "calls nested too deeply"; at; func;
                instruction = ""; callers = [] }

let kind_text = function
  | Violation -> "violation" | Trap -> "trap" | Refused -> "refused"

let report_text r =
  let at (loc : Ast.loc) = Printf.sprintf "%s:%d:%d" (Ast.source_file_of_loc loc)
      loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  let rec calls = function
    | (func, loc) :: ((caller, _) :: _ as rest) ->
        Printf.sprintf "  %s called at %s in %s\n" func (at loc) caller ^ calls rest
    | _ -> "" in
  Printf.sprintf "ir-run: %s: %s\n  at %s in %s\n  %s\n%s" (kind_text r.kind) r.reason
    (at r.at) r.func r.instruction (calls r.callers)
