(* Tracks compile-time integer constants declared with
   `const QUEUE_SIZE: usize = 16;`. Const declarations are restricted to
   primitive integer types. Used by the parser to resolve array sizes and
   refined bounds such as [T; QUEUE_SIZE] and {0..<QUEUE_SIZE as usize}.

   Constants must be declared before use: this table is populated
   incrementally as the parser consumes top-level items left to right, so a
   name is only resolvable if its `const` appeared earlier in the (possibly
   multi-file, concatenated) source. No forward references. The value is the
   exact one that the constant has at its declared type (GitHub issue #2439):
   0xFFFFFFFFFFFFFFFF as u64 is 2^64 - 1, and `0 - 4` as usize is
   2^64 - 4 on a 64-bit target. *)

let table : (string, Exact_int.integer) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #960: each recorded constant's declared literal as its
   64-bit pattern, NOT the native reading [table] holds. A range
   obligation spells a const reference with this, so z3 reads the literal
   at the operand's width independently of the checker. *)
let raw_table : (string, Int64.t) Hashtbl.t = Hashtbl.create 8

let raw_literal name = Hashtbl.find_opt raw_table name

(* GitHub issue #1558 x #1567: a const initializer the parser folds by
   subtraction (`const NEG4: usize = 0 - 4;`) becomes a negative literal,
   whose 64-bit pattern the over-wide literal rule would read as written.
   It was not written: it wraps at the target width, as #1567 lowers it.
   The parser notes where a fold went negative (or named such a const);
   a const whose initializer spans such a note is recorded by its
   literal's location and value, and only those literals are exempt. *)
let negative_fold_sites : Lexing.position list ref = ref []
let wrapped_names : (string, unit) Hashtbl.t = Hashtbl.create 8
let wrapped_literals : (Lexing.position * Int64.t) list ref = ref []

let note_negative_fold pos = negative_fold_sites := pos :: !negative_fold_sites

let note_wrapped_name pos name =
  if Hashtbl.mem wrapped_names name then note_negative_fold pos

let record_if_wrapped name (lo : Lexing.position) (hi : Lexing.position)
    (e : Ast.expr) =
  match e.desc with
  | Ast.IntLit k when Int64.compare k 0L < 0
                      && List.exists (fun (p : Lexing.position) ->
                             p.pos_fname = lo.pos_fname
                             && p.pos_cnum >= lo.pos_cnum
                             && p.pos_cnum <= hi.pos_cnum)
                           !negative_fold_sites ->
      Hashtbl.replace wrapped_names name ();
      wrapped_literals := (e.loc, k) :: !wrapped_literals
  | _ -> ()

let is_wrapped_literal (e : Ast.expr) k = List.mem (e.loc, k) !wrapped_literals

(* The constants that static arguments read, by value: a refused index names
   the constant beside the number. *)
let static_reads : (int, string) Hashtbl.t = Hashtbl.create 8

let reset () =
  Hashtbl.reset static_reads;
  Hashtbl.reset table;
  Hashtbl.reset raw_table;
  negative_fold_sites := [];
  Hashtbl.reset wrapped_names;
  wrapped_literals := [];
  Option.iter (fun n ->
      Hashtbl.replace table "DMA_CACHE_LINE" (Exact_int.of_int n);
      Hashtbl.replace raw_table "DMA_CACHE_LINE" (Int64.of_int n))
    (Target_info.dma_cache_line ())

let is_builtin = Language_words.is_predeclared_name

let find_exact name = Hashtbl.find_opt table name

(* Whether the name is a constant. A constant whose value is too large for a
   native int is one too, so [find name <> None] does not answer this. *)
let mem name = Hashtbl.mem table name

(* GitHub issue #2519: a constant's name where a declaration binds a static
   name, or where the program reads the constant before its `const`. The
   parser replaces every other one by its value (static_value). *)
let not_a_static_name name = Printf.sprintf
  "'%s' is a constant, so it cannot name a static parameter; a static \
   argument reads its value only after its `const` declaration: declare the \
   constant earlier, or use another name (GitHub issue #2519)" name

let static_value name value =
  match Exact_int.to_int value with
  | Some n ->
      if not (List.mem name (Hashtbl.find_all static_reads n)) then
        Hashtbl.add static_reads n name;
      Ok n
  | None -> Error (Printf.sprintf
      "the constant '%s' is %s, which is too large for a static argument"
      name (Exact_int.to_string value))

let static_text n =
  match List.sort compare (Hashtbl.find_all static_reads n) with
  | [] -> string_of_int n
  | names -> Printf.sprintf "%d (the value of %s)" n (String.concat ", " names)

(* The value when a native int holds it. None sends every caller to its
   conservative case. *)
let find name = Option.bind (find_exact name) Exact_int.to_int

(* The integer types: signedness and width. isize and usize have the width of
   the configured target, and 64 bits for a caller that configured none. *)
let integer_type : Ast.type_expr -> (bool * int) option = function
  | TypeI8 -> Some (true, 8) | TypeI16 -> Some (true, 16)
  | TypeI32 -> Some (true, 32) | TypeI64 -> Some (true, 64)
  | TypeU8 -> Some (false, 8) | TypeU16 | TypeU16Be -> Some (false, 16)
  | TypeU32 | TypeU32Be -> Some (false, 32) | TypeU64 -> Some (false, 64)
  | (TypeUsize | TypeIsize) as t ->
      Some (t = TypeIsize, match Target_info.configured_triple () with
        | None -> 64
        | Some _ -> Target_info.pointer_bit_width ())
  | _ -> None

(* The value that a literal written alone stands for at type [ty]: at a signed
   type of 64 bits a number above its range is a bit pattern (SPEC.md,
   "Literals"), so 0xFFFFFFFFFFFFFFFF is -1 there. *)
let literal_value ty (written : Exact_int.integer) =
  match integer_type ty with
  | Some (true, 64) when written.sign = Exact_int.Positive ->
      Exact_int.of_signed_int64 (Exact_int.pattern written)
  | _ -> written

(* Whether a value written as [written] is one of a scalar type: every constant
   of a declaration asks this (Declaration_rules, "Fits"). *)
let holds ty (written : Exact_int.integer) =
  match integer_type ty with
  | Some (signed, bits) ->
      Exact_int.(within (limits ~signed bits) (literal_value ty written))
  | None -> ty = Ast.TypeBool && Exact_int.(within (zero, of_int 1) written)

(* The value of each case of an enum over [base]: the written one, or one more
   than the case before. None: past 2^64 - 1. The checker refuses every value
   that does not fit [base], and a value that two cases share. *)
let enum_case_values base cases =
  let _, values = List.fold_left (fun (next, values) (name, written) ->
    let value = match written with
      | Some v -> Some (literal_value base v)
      | None -> next in
    let next = Option.bind value (Exact_int.add (Exact_int.of_int 1)) in
    (next, (name, value) :: values)) (Some Exact_int.zero, []) cases in
  List.rev values

(* The same once the checker has accepted the declaration. *)
let enum_values base cases =
  List.filter_map (fun (name, value) -> Option.map (fun v -> (name, v)) value)
    (enum_case_values base cases)

(* Record `const name: ty = value;` and return the literal that stands for
   it, or the reason why the type cannot hold the value. [literal]: the
   initializer is one number, which at i64 and isize is a bit pattern
   (SPEC.md, "Literals"). A type of less than 64 bits is judged with every
   other literal (GitHub issue #1565). *)
let define_const name ty ~literal (value : Exact_int.integer) =
  let word = Exact_int.pattern value in
  let record v = Hashtbl.replace raw_table name word; Hashtbl.replace table name v; Ok word in
  match integer_type ty with
  | Some (signed, bits) ->
      let limits = Exact_int.limits ~signed bits in
      if Exact_int.within limits value || bits < 64 then
        record (if signed then value else Exact_int.wrap_negative bits value)
      else if signed && literal then record (Exact_int.of_signed_int64 word)
      else if not signed && value.sign = Negative then
        record (Exact_int.wrap_negative bits value)
      else Error (Exact_int.to_string value)
  | None -> record value

(* Resolve a for-loop bound to a compile-time integer when possible: a bare
   literal, or the name of a recorded constant. Shared by type_inf.ml (For's
   TRefinedInt decision) and llvm_gen.ml (For's TypeRefined decision) so the
   two sides can never drift apart -- same sync concern as the Mod range
   rule's lo >= 0 guard documented in CLAUDE.md.
   Soundness precondition: a `Var` here must actually denote the global
   constant, not a local shadowing it. That is guaranteed by
   Type_inf.check_const_shadowing, which rejects any local let / parameter /
   for-counter reusing a recorded constant name (this table is name-only,
   with no scope information, so shadowing would silently refine against the
   global's value while the loop runs to the local's -- an unsound
   bounds-check elision). *)
let bound_value (e : Ast.expr) =
  match e.Ast.desc with
  | Ast.IntLit n -> Ast.int_of_intlit n
  | Ast.Var name -> find name
  | _ -> None

(* Fold the small compile-time integer expressions accepted as comparison
   operands by flow-sensitive narrowing. Keep this separate from
   [bound_value]: for-loop counter inference deliberately distinguishes a
   bare literal/const bound from a compound expression, while a comparison
   such as `offset < IMAGE_LEN - BLOCK_SIZE + 1` only needs the expression's
   value at the point the condition is checked.

   Addition/subtraction are the concrete operations needed by bounds written
   in their natural algebraic form. Refuse host-int overflow rather than
   allowing an OCaml wrap to become an unsound range proof. *)
let checked_add a b =
  if (b > 0 && a > max_int - b) || (b < 0 && a < min_int - b)
  then None else Some (a + b)

let checked_sub a b =
  if (b > 0 && a < min_int + b) || (b < 0 && a > max_int + b)
  then None else Some (a - b)

let checked_mul a b =
  if a = 0 || b = 0 then Some 0
  else if (a = min_int && b = -1) || (b = min_int && a = -1) then None
  else
    let product = a * b in
    if product / b = a then Some product else None

let checked_div a b =
  if b = 0 || (a = min_int && b = -1) then None else Some (a / b)

let rec folded_value (e : Ast.expr) =
  match e.Ast.desc with
  | Ast.Call ("i32_min", []) -> Some (-2147483648)
  | Ast.IntLit n -> Ast.int_of_intlit n
  | Ast.Var name -> find name
  | Ast.BinOp (Ast.Add, a, b) ->
      (match folded_value a, folded_value b with
       | Some x, Some y -> checked_add x y
       | _ -> None)
  | Ast.BinOp (Ast.Sub, a, b) ->
      (match folded_value a, folded_value b with
       | Some x, Some y -> checked_sub x y
       | _ -> None)
  | Ast.BinOp (Ast.Mul, a, b) ->
      (match folded_value a, folded_value b with
       | Some x, Some y -> checked_mul x y
       | _ -> None)
  | Ast.BinOp (Ast.Div, a, b) ->
      (match folded_value a, folded_value b with
       | Some x, Some y -> checked_div x y
       | _ -> None)
  | _ -> None

(* Whether [e] is made of numbers and constants only, whatever its value. *)
let rec is_constant (e : Ast.expr) =
  match e.Ast.desc with
  | Ast.IntLit _ | Ast.Call ("i32_min", []) -> true
  | Ast.Var name -> mem name
  | Ast.BinOp ((Ast.Add | Ast.Sub | Ast.Mul | Ast.Div), a, b) ->
      is_constant a && is_constant b
  | _ -> false

(* GitHub issue #952: folded_value reads a literal's 64-bit pattern as a
   signed number (0xFFFFFFFFFFFFFFFF folds as -1), and it knows no type. That
   is the machine's value only when nothing wraps at the operation's width.
   fold_exact ~signed (lo, hi) reads each leaf at the type and accepts a fold
   only when every leaf and every intermediate result lies in lo..hi, the
   values the type holds: then exact and machine arithmetic agree (Div
   truncates toward zero on both). z3 found the difference: on u64,
   `0xFFFFFFFFFFFFFFFF / 64` folded to 0, and an index proved by it wrote
   2^58 - 1 words past an array (scripts/buildcheck_range_obligations.py).

   GitHub issue #2395: the operators whose result depends on the base (`~`,
   and `>>` of a negative number) or that only make sense at one (`<<`, `|`)
   fold here and not in folded_value, which knows no base. *)
let fold_exact ~signed ((least, hi) as span) (e : Ast.expr) =
  let open Exact_int in
  let inside v = Option.bind v (fun v -> if within span v then Some v else None) in
  let read word = if signed then of_signed_int64 word else of_unsigned_int64 word in
  let both f a b = match a, b with Some x, Some y -> f x y | _ -> None in
  let rec go (e : Ast.expr) =
    match e.Ast.desc with
    | Ast.IntLit n -> inside (Some (read n))
    | Ast.Var name -> inside (find_exact name)
    | Ast.Call ("i32_min", []) -> inside (Some (of_int (-2147483648)))
    | Ast.BinOp (op, a, b) ->
        let a = go a and b = go b in
        let words f = both (fun x y -> inside (Some (read (f (pattern x) (pattern y))))) a b in
        let amount y = match to_int y with
          | Some y when y >= 0 && y < 64 -> Some y
          | _ -> None in
        (match op with
         | Ast.Add -> inside (both add a b)
         | Ast.Sub -> inside (both sub a b)
         | Ast.Mul -> inside (both mul a b)
         | Ast.Div -> inside (both div a b)
         (* The smallest value over -1 overflows the machine's division. *)
         | Ast.Mod -> both (fun x y ->
             if equal_integer y (of_int (-1)) && equal_integer x least
             then None else rem x y) a b
         | Ast.Band -> words Int64.logand
         | Ast.Bor -> words Int64.logor
         | Ast.Bxor -> words Int64.logxor
         (* An amount outside the width has its own error (#1927), and a
            shift that discards bits is no multiplication. *)
         | Ast.Shl -> inside (both (fun x y ->
             Option.bind (amount y) (fun y -> mul x (positive (Int64.shift_left 1L y)))) a b)
         | Ast.Shr -> both (fun x y ->
             Option.map (fun y ->
               read ((if signed then Int64.shift_right else Int64.shift_right_logical)
                       (pattern x) y)) (amount y)) a b
         | _ -> None)
    | Ast.Bnot a ->
        Option.bind (go a) (fun x ->
          if signed then inside (Some (read (Int64.lognot (pattern x))))
          (* [hi] is all ones, except in folded_value_unresolved. *)
          else if Int64.logand hi.magnitude (Int64.succ hi.magnitude) = 0L then sub hi x
          else None)
    | Ast.Call (("min" | "max") as name, [a; b]) ->
        both (fun x y -> Some (
          if (compare_integer x y <= 0) = (name = "min") then x else y)) (go a) (go b)
    | _ -> None in
  go e

(* A fold for a range, whose bounds are native ints: the next value has to be
   one, too. *)
let native value =
  Option.bind (Option.bind value Exact_int.to_int) (fun v ->
    if v < max_int then Some v else None)

(* GitHub issue #956: a fold whose base is not resolved yet (a literal-only
   operand in #791's refined-argument context) cannot be checked at the
   base's width. Accept it only where every width agrees: every leaf and
   every intermediate result lies in [0, max(127, largest leaf)]. Values in
   [0, 127] fit every integer base, the largest leaf fits whatever base the
   literal resolves to, so every value between them does too -- no step
   wraps and signed and unsigned operations agree. A negative leaf (a
   64-bit pattern such as 0xFFFFFFFFFFFFFFFF folds as -1) refuses. *)
let folded_value_unresolved (e : Ast.expr) =
  let rec leaf_max (e : Ast.expr) =
    match e.Ast.desc with
    | Ast.BinOp ((Ast.Add | Ast.Sub | Ast.Mul | Ast.Div), a, b) ->
        (match leaf_max a, leaf_max b with
         | Some x, Some y -> Some (max x y)
         | _ -> None)
    | _ -> folded_value e in
  match leaf_max e with
  | Some m when m >= 0 && m < 0x8000_0000 ->
      native (fold_exact ~signed:false
                (Exact_int.zero, Exact_int.of_int (max 127 m)) e)
  | _ -> None

(* A global whose first value names something that is not one yet. Code
   generation refuses it, and so does the common IR, which is built first. *)
let not_constant name = Printf.sprintf
  "'%s' is not a compile-time constant (must reference an earlier \
   immutable global with a constant initializer)" name
