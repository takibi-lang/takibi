(* Tracks compile-time integer constants declared with
   `const QUEUE_SIZE: usize = 16;`. Const declarations are restricted to
   primitive integer types. Used by the parser to resolve array sizes and
   refined bounds such as [T; QUEUE_SIZE] and {0..<QUEUE_SIZE as usize}.

   Constants must be declared before use: this table is populated
   incrementally as the parser consumes top-level items left to right, so a
   name is only resolvable if its `const` appeared earlier in the (possibly
   multi-file, concatenated) source. No forward references and no constant
   folding: only explicit `const` declarations with bare integer literal
   initializers are recorded. *)

let table : (string, int) Hashtbl.t = Hashtbl.create 8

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

let reset () =
  Hashtbl.reset table;
  Hashtbl.reset raw_table;
  negative_fold_sites := [];
  Hashtbl.reset wrapped_names;
  wrapped_literals := [];
  Option.iter (fun n ->
      Hashtbl.replace table "DMA_CACHE_LINE" n;
      Hashtbl.replace raw_table "DMA_CACHE_LINE" (Int64.of_int n))
    (Target_info.dma_cache_line ())

let is_builtin = Language_words.is_predeclared_name

let define name n = Hashtbl.replace table name n

let find name = Hashtbl.find_opt table name

(* Record [name] as a compile-time constant iff its initializer is a bare
   integer literal. Called only from the parser action for `const`. *)
let define_if_literal name (init_opt : Ast.expr option) =
  match init_opt with
  | Some { Ast.desc = Ast.IntLit n; _ } ->
      Hashtbl.replace raw_table name n;
      (* IntLit's Int64.t payload can hold a genuinely 64-bit value, but
         this table only ever backs small-number proof sites. A value too
         large to narrow safely (see Ast.int_of_intlit) is simply not
         recorded, exactly as if it were never a valid small constant. *)
      (match Ast.int_of_intlit n with
       | Some i -> define name i
       | None -> ())
  | _ -> ()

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

(* GitHub issue #952: folded_value computes on the checker's native ints,
   and an integer literal is a 64-bit pattern (0xFFFFFFFFFFFFFFFF folds as
   -1). That is the machine's value only when nothing wraps at the
   operation's width. folded_value_within lo hi accepts a fold only when
   every leaf and every intermediate result lies in [lo, hi), the values
   the expression's base holds: then native and machine arithmetic agree
   exactly (Div truncates toward zero on both). z3 found the difference:
   on u64, `0xFFFFFFFFFFFFFFFF / 64` folded to 0, and an index proved by it
   wrote 2^58 - 1 words past an array (scripts/buildcheck_range_obligations.py).

   GitHub issue #2395: the operators whose result depends on the base (`~`,
   and `>>` of a negative number) or that only make sense at one (`<<`, `|`)
   fold here and not in folded_value, which knows no base. lo < 0 says that
   the base is signed. *)
let folded_value_within lo hi (e : Ast.expr) =
  let inside = function
    | Some v when v >= lo && v < hi -> Some v
    | _ -> None in
  let rec go (e : Ast.expr) =
    match e.Ast.desc with
    | Ast.BinOp ((Ast.Add | Ast.Sub | Ast.Mul | Ast.Div) as op, a, b) ->
        (match go a, go b with
         | Some x, Some y ->
             inside (match op with
               | Ast.Add -> checked_add x y
               | Ast.Sub -> checked_sub x y
               | Ast.Mul -> checked_mul x y
               | _ -> checked_div x y)
         | _ -> None)
    | Ast.BinOp ((Ast.Mod | Ast.Band | Ast.Bor | Ast.Bxor | Ast.Shl | Ast.Shr)
                 as op, a, b) ->
        (match go a, go b with
         | Some x, Some y ->
             Option.bind (match op with
               (* The smallest value over -1 overflows the machine's division. *)
               | Ast.Mod -> if y = 0 || (y = -1 && x = lo) then None else Some (x mod y)
               | Ast.Band -> Some (x land y)
               | Ast.Bor -> Some (x lor y)
               | Ast.Bxor -> Some (x lxor y)
               (* An amount outside the width has its own error (#1927). *)
               | _ when y < 0 || y >= Sys.int_size - 1 -> None
               | Ast.Shl -> checked_mul x (1 lsl y)
               | _ -> Some (x asr y)) (fun v -> inside (Some v))
         | _ -> None)
    | Ast.Bnot a ->
        Option.bind (go a) (fun x ->
          if lo < 0 then inside (Some (lnot x))
          (* The base's largest value is hi - 1 only when hi is a power of
             two; for a 64-bit base hi is the limit of the native int. *)
          else if hi land (hi - 1) = 0 then inside (Some (hi - 1 - x))
          else None)
    | Ast.Call (("min" | "max") as name, [a; b]) ->
        (match go a, go b with
         | Some x, Some y -> Some (if name = "min" then min x y else max x y)
         | _ -> None)
    | _ -> inside (folded_value e) in
  go e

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
      folded_value_within 0 (max 128 (m + 1)) e
  | _ -> None

(* A global whose first value names something that is not one yet. Code
   generation refuses it, and so does the common IR, which is built first. *)
let not_constant name = Printf.sprintf
  "'%s' is not a compile-time constant (must reference an earlier \
   immutable global with a constant initializer)" name
