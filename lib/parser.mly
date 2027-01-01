%{
open Ast

(* Prefix runtime qualifiers consume [type_expr], so without this small
   normalization `*T @ place` would build `*(T @ place)`. Singleton values
   are forbidden behind pointers; the useful and documented interpretation
   is instead "the pointer T, indexed by place". Applying the same
   lift through [io] makes `*io T @ place` behave consistently, and
   (GitHub issue #347) through `&`/`&mut` makes `&mut T @ place` mean
   "the reference to T, indexed by place" -- the only reading that is
   meaningful, since an identity is a fact about a reference VALUE and
   `&mut T`'s pointee is not one. Without it a branded API had to be
   spelled with a raw pointer, undoing issue #314 at exactly the call
   sites it was written for. *)
let lift_singleton wrap = function
  | TypeSingleton (base, arg) -> TypeSingleton (wrap base, arg)
  | ty -> wrap ty

let comparison_operator = function
  | Lt -> Some "<" | Gt -> Some ">" | Le -> Some "<=" | Ge -> Some ">="
  | Eq -> Some "==" | Ne -> Some "!="
  | _ -> None

let bitwise_operator = function
  | Band -> Some "&" | Bor -> Some "|" | Bxor -> Some "^"
  | _ -> None

(* GitHub issue #398: comparisons bind tighter than bitwise | and ^, while
   Takibi deliberately makes bitwise & bind tighter than comparisons (unlike
   C; see SPEC.md). Either unparenthesized mixture is easy to misread.
   Parentheses are otherwise erased from the AST, so the grouping production
   marks its returned expression out-of-band and this constructor rejects only
   when the two operator classes are direct, unparenthesized neighbours. *)
let make_binop loc op left right =
  let direct_operator classify e =
    if Ast.is_parenthesized e then None else
    match e.desc with
    | BinOp (nested, _, _) -> classify nested
    | _ -> None
  in
  (match bitwise_operator op, comparison_operator op with
   | Some bitwise, _ ->
       let comparison = match direct_operator comparison_operator left with
         | Some op -> Some op
         | None -> direct_operator comparison_operator right
       in
       Option.iter (fun comparison ->
         Ast.record_precedence_error loc (Printf.sprintf
           "`%s` binds looser than `%s` here, so this parses with the `%s` comparison inside `%s`. Add parentheses to say which you meant."
           bitwise comparison comparison bitwise)
       ) comparison
   | _, Some comparison ->
       let bitwise = match direct_operator bitwise_operator left with
         | Some op -> Some op
         | None -> direct_operator bitwise_operator right
       in
       Option.iter (fun bitwise ->
         Ast.record_precedence_error loc (Printf.sprintf
           "`%s` binds tighter than `%s` here, so this parses with `%s` inside the `%s` comparison. Add parentheses to say which you meant."
           bitwise comparison bitwise comparison)
       ) bitwise
   | None, None -> ());
  { desc = BinOp (op, left, right); loc }

(* Narrow an INT token's Int64.t value to a native int for grammar positions
   that only ever need a small, realistic value (alignment, enum
   discriminants, array sizes) -- see Ast.int_of_intlit's comment for why a
   plain Int64.to_int would be unsound here (OCaml's int is one bit
   narrower than Int64.t on a 64-bit host). Unlike the small-number-scoped
   ANALYSIS code elsewhere (range propagation, narrowing) that silently
   falls back to a conservative "can't reason about this" behavior on
   overflow, each of these grammar positions has no such fallback -- the
   value is used directly as a hard requirement (LLVM's set_alignment, an
   enum's discriminant, an array's element count) -- so overflow here is a
   hard TypeError instead. *)
(* GitHub issue #672: `region(Node)` and `RegionSplit(Node)` name the
   compiler-generated instance of a built-in for one element type. The
   generated name is the built-in's name, two underscores, and the element
   type's name. *)
let mangle_builtin_instance pos name t =
  let elem = match t with
    | TypeNamed s -> s
    | TypeU8 -> "u8" | TypeU16 -> "u16" | TypeU32 -> "u32" | TypeU64 -> "u64"
    | TypeI8 -> "i8" | TypeI16 -> "i16" | TypeI32 -> "i32" | TypeI64 -> "i64"
    | TypeUsize -> "usize" | TypeIsize -> "isize"
    | _ -> raise (Types.TypeError (pos,
        "a built-in instance's element type must be a named type or an integer"))
  in
  name ^ "__" ^ elem

(* A program writes a region's position as one term, `b` or `b + k`; the
   built-in keeps its identity and its offset apart (#672): identities take
   no arithmetic, so two unrelated regions can never be made equal by
   solving for a "distance" between them. `b` becomes identity b and offset
   b__off; `b + k` becomes identity b and offset b__off + k. *)
let region_indices pos args =
  let split_base = function
    | StaticName b -> (b, StaticName (b ^ "__off"))
    | StaticAdd (StaticName b, e) -> (b, StaticAdd (StaticName (b ^ "__off"), e))
    | StaticSub (StaticName b, e) -> (b, StaticSub (StaticName (b ^ "__off"), e))
    | _ -> raise (Types.TypeError (pos,
        "a region's position starts with a name: `b`, `b + k` or `b - k`"))
  in
  match args with
  | [ base; count ] ->
      let (id, offset) = split_base base in
      [ StaticName id; offset; count ]
  | _ -> raise (Types.TypeError (pos,
      "a region takes two indices: its position and its count"))

let narrow_int64 pos what (n : Int64.t) : int =
  match Ast.int_of_intlit n with
  | Some i -> i
  | None ->
      raise (Types.TypeError (pos,
        Printf.sprintf "%s value %Ld is too large to represent" what n))

let power_of_two_alignment pos n =
  (* LLVM holds no larger one (GitHub issue #2461). *)
  if n > 0x4000_0000 then raise (Types.TypeError (pos, Printf.sprintf
    "align(%d): an alignment is at most 1073741824" n));
  if n > 0 && n land (n - 1) = 0 then n
  else raise (Types.TypeError (pos, Printf.sprintf
    "align(%d): an alignment must be a power of two (1, 2, 4, 8, ...)" n))

let refined_const_bound pos name : Exact_int.integer =
  match Const_env.find_exact name with
  | Some n -> Module_scope.note_const_ref name pos; n
  | None ->
      raise (Types.TypeError (pos,
        Printf.sprintf
          "refined type bound '%s' is not a known compile-time integer constant \
           (declare it earlier as `const %s: T = N;`)"
          name name))

(* A constant expression in a declaration: an exact value, or a symbolic one
   with an enclosing generic's parameter in it. It becomes a native int only
   at the end, where a value that does not fit is an error (#2439). *)
type size =
  | Number of int64  (* one INT token *)
  | Known of Exact_int.integer
  | Symbolic of Ast.array_size_expr

let native_value pos what (v : Exact_int.integer) : int =
  match Exact_int.to_int v with
  | Some i -> i
  | None -> raise (Types.TypeError (pos, Printf.sprintf
      "%s value %s is too large to represent" what (Exact_int.to_string v)))

let known = function
  | Number n -> Known (Exact_int.of_unsigned_int64 n)
  | size -> size

let native_size pos size = match known size with
  | Number _ -> assert false
  | Known { sign = Exact_int.Negative; _ } ->
      raise (Types.TypeError (pos, "an array size is below zero (GitHub issue #2439)"))
  | Known v -> Ast.ASLit (native_value pos "array size" v)
  | Symbolic s -> s

let exact_step pos what f a b =
  match f a b with
  | Some v -> v
  | None when b.Exact_int.sign = Exact_int.Zero ->
      raise (Types.TypeError (pos, what ^ " expression: division by zero"))
  | None ->
      raise (Types.TypeError (pos, Printf.sprintf
        "%s expression: a step leaves the 64-bit integers (GitHub issue #2439)"
        what))

let size_step pos f symbolic a b =
  match known a, known b with
  | Known x, Known y -> Known (exact_step pos "array size" f x y)
  | _ -> Symbolic (symbolic (native_size pos a) (native_size pos b))

(* GitHub issue #184: an arm body's LAST statement (for BOTH plain
   `match` and `let mut id: ty = match disc { arms };`) must be `Yield e`
   (this arm's value -- discarded for a plain match, captured for a
   let-match, see type_inf.ml/llvm_gen.ml's own Yield/LetMatch cases) or
   Return/Break/Continue (diverges) -- checked structurally rather than
   via full flow analysis, so a block that diverges only through a
   nested if/match's own tail is conservatively rejected, not silently
   accepted as unsound. Reuses `arm_body`'s own bare-tail-expr production
   (below) for the Yield case -- a bare `expr` with no trailing `;` is
   already how an arm produces a value, so this check only needs to
   confirm the LAST statement's shape, not desugar anything itself. *)
let arm_body_ok stmts =
  match List.rev stmts with
  | { Ast.desc = (Ast.Yield _ | Ast.Return _ | Ast.Break | Ast.Continue); _ } :: _ -> true
  | _ -> false

let validate_arm_bodies pos arms =
  List.iter (fun arm ->
    let stmts = match arm with
      | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
      | Ast.ArmByteSliceLit (_, b) -> b
    in
    if not (arm_body_ok stmts) then
      raise (Types.TypeError (pos,
        "this match arm must end in a value expression, or in \
         return/break/continue to diverge"))
  ) arms;
  arms

let let_else_arms pos variant case failures =
  let diverges arm =
    let body = match arm with
      | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
      | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) -> body
    in
    match List.rev body with
    | { Ast.desc = (Ast.Return _ | Ast.Break | Ast.Continue); _ } :: _ -> true
    | _ -> false
  in
  List.iter (fun arm ->
    if not (diverges arm) then
      raise (Types.TypeError (pos,
        "a let-else failure arm must end in return, break, or continue"))
  ) failures;
  let hidden = "$let_else_payload_" ^ string_of_int pos.Lexing.pos_cnum in
  let payload = { Ast.desc = Ast.Var hidden; loc = pos } in
  let yield = { Ast.desc = Ast.Yield payload; loc = pos } in
  Ast.ArmVariant (variant, case, Some (Ast.PayloadBind (hidden, false)),
                  [yield]) :: failures

(* Display name for an explicit {lo..<hi as base} base, error messages only. *)
let base_type_name = function
  | TypeI8 -> "i8" | TypeI16 -> "i16" | TypeI32 -> "i32" | TypeI64 -> "i64"
  | TypeU8 -> "u8" | TypeU16 -> "u16" | TypeU32 -> "u32" | TypeU64 -> "u64"
  | TypeU16Be -> "u16be" | TypeU32Be -> "u32be"
  | TypeIsize -> "isize" | TypeUsize -> "usize" | _ -> "?"

(* The (inclusive lo, exclusive-upper-bound-or-None) range an explicit
   {lo..<hi as base} bound must fit within, so a too-wide range doesn't
   silently truncate at codegen time the same way a bare {lo..<hi} bound
   used to before the i32-range check above was added -- same reasoning,
   generalized per base. i64/u64 (and usize, treated as the narrowest
   width it can have across supported targets -- Cortex-M's usize is
   32-bit -- so it's checked the same as u32, not left as wide as i64/u64
   themselves) have no upper limit checked here: their own representable
   range either already exceeds what narrow_int64 can hold (i64/u64) or
   isn't target-width-independent to state precisely (usize), and
   types.ml's own TRefinedInt subtyping rules for those bases likewise
   impose no hi restriction. *)
let base_bound_range = function
  | TypeI8    -> (-128L, Some 128L)
  | TypeI16   -> (-32768L, Some 32768L)
  | TypeI32   -> (-2147483648L, Some 2147483647L)
  | TypeI64   -> (Int64.min_int, None)
  | TypeU8    -> (0L, Some 256L)
  | TypeU16   -> (0L, Some 65536L)
  | TypeU16Be -> (0L, Some 65536L)
  | TypeU32   -> (0L, Some 4294967296L)
  | TypeU32Be -> (0L, Some 4294967296L)
  | TypeU64   -> (0L, None)
  | TypeIsize -> (-2147483648L, Some 2147483647L)
  | TypeUsize -> (0L, Some 4294967296L)
  | _ -> (Int64.min_int, None) (* unreachable: int_base_type_expr only ever produces the above *)

let check_refined_base_range pos lo hi base =
  let (blo, bhi_opt) = base_bound_range base in
  let out_of_range =
    lo < blo || (match bhi_opt with Some bhi -> hi > bhi | None -> false)
  in
  if out_of_range then
    raise (Types.TypeError (pos,
      Printf.sprintf
        "refined type bound {%Ld..<%Ld as %s} is out of range for %s"
        lo hi (base_type_name base) (base_type_name base)))

let check_const_type pos = function
  | TypeI8 | TypeI16 | TypeI32 | TypeI64
  | TypeU8 | TypeU16 | TypeU16Be | TypeU32 | TypeU32Be | TypeU64
  | TypeIsize | TypeUsize -> ()
  | _ ->
      raise (Types.TypeError (pos,
        "`const` declarations are restricted to primitive integer types; \
         use a global `let` for pointers, io registers, arrays, structs, \
         sizeof/offsetof-derived values, or other runtime constants"))

(* `struct packed be Name { field: u16; ... }` sugar (GitHub issue #186):
   every eligible multi-byte integer field is auto-promoted to its `*be`
   type, so a whole wire-format header can be declared endian-aware at
   once instead of writing `u16be`/`u32be` on each field by hand. Only
   plain u16/u32 (bare or refined-over-them) are promoted -- u8 and
   byte-array fields need no swap and are left exactly as written;
   anything else (nested structs, pointers, arrays of other element
   types, ...) is also left alone, matching how a hand-written `u16be`
   field would never appear there either. *)
let promote_be_field_type = function
  | TypeU16 -> TypeU16Be
  | TypeU32 -> TypeU32Be
  | TypeRefined (lo, hi, TypeU16, _) -> TypeRefined (lo, hi, TypeU16Be, None)
  | TypeRefined (lo, hi, TypeU32, _) -> TypeRefined (lo, hi, TypeU32Be, None)
  | ty -> ty
%}

%token <Int64.t> INT
%token <string> IDENT
%token <string> STRING
%token <string> BS_STRING
%token GUARDED_BY
%token OWNED_BY
%token BORROW_INIT BORROW_UNINIT
%token FN INLINE NOINLINE WHERE BORROWS REQUIRES ENSURES RETURN CONST LET MUT EXTERN SYMBOL STRUCT OPAQUE AFFINE LINEAR VIEW VARIANT MUST_USE EXISTS BORROW SINK PACKED BE PUBLISH NO_COPY DMA_FIXED PER_CPU CPU_AUTHORITY PREEMPT_OFF IO ENUM MATCH ALIGN MULTIPLE SIZEOF ALIGNOF CONTAINS_STABLE_OWNER OFFSETOF UNSAFE USE PRIVATE VECTOR_TABLE EXCEPTION_ENTRY EXCEPTION_RESTORE EMBED_FILE
%token TYPE GENERIC
%token DARROW COLONCOLON UNDERSCORE BANG
%token LBRACE RBRACE LPAREN RPAREN LBRACKET RBRACKET COMMA SEMI DOTDOTLT DOTDOT AT
%token ASSIGN DOT
%token IF ELSE WHILE FOR IN BREAK CONTINUE STATIC_ASSERT
%token EOF
%token HASH_LBRACKET HASH_BANG_LBRACKET
%token AMP TILDE

%token LT GT LE GE EQ NE
%token PLUS MINUS TIMES DIV PERCENT
%token OR PIPE HAT SHR SHL DAMP
%token AS
%token PLUS_EQ MINUS_EQ PIPE_EQ AMP_EQ HAT_EQ SHL_EQ SHR_EQ

(* Precedence: low -> high.  UNARY is a pseudo-token for %prec. *)
%right ASSIGN PLUS_EQ MINUS_EQ PIPE_EQ AMP_EQ HAT_EQ SHL_EQ SHR_EQ
                  (* GitHub issue #184: `=` and compound (`+=` etc.) as
                     exprs, LOWEST of all -- `a + b = c` still requires
                     explicit parens around the assignment, matching
                     every other language with this feature (right-
                     associative so `a = b = c` parses, though
                     type_inf.ml rejects it: Assign's own type is TVoid,
                     which never unifies as a valid RHS). The compound-op
                     tokens need a precedence declared here too (not just
                     `%prec ASSIGN` on their own production): without
                     one, Menhir has no basis to resolve shift/reduce
                     between e.g. `expr TIMES expr` and `expr SHR_EQ
                     expr` when SHR_EQ is the lookahead token, which
                     produced real conflicts (confirmed via
                     `dune build`) once compound-op became a genuine
                     infix `expr` operator instead of a token only ever
                     reachable from dedicated, unambiguous `stmt`
                     productions. *)
%left OR          (* || -- lowest precedence logical operator *)
%left DAMP        (* && -- higher than ||, lower than comparison operators *)
%left PIPE        (* bitwise OR: looser than comparison so (a==0)|(b==0) works *)
%left HAT         (* bitwise XOR: between | and comparison *)
%left LT GT LE GE EQ NE
%left AMP         (* bitwise AND -- also used as unary AddrOf prefix *)
%nonassoc AS      (* as cast: lower than arithmetic so a+b as T = (a+b) as T *)
%left PLUS MINUS
%left SHR SHL     (* shifts: tighter than +/-, looser than * / % *)
%left TIMES DIV PERCENT  (* multiplicative *)
%nonassoc UNARY   (* unary * (deref), & (addrof), unary - *)
%nonassoc BRACKET_ELSEWHERE
   (* GitHub issue #217 pseudo-token: LOWER than LBRACKET, tagged via
      %prec on the two OTHER grammar spots that also see IDENT/empty
      immediately followed by `[` -- `IDENT` completing a bare
      base_type_expr (vs. extending into `IDENT[args]`, a generic type
      instantiation) and `view_static_args`' empty alternative (vs.
      extending into `[args]`, explicit view arguments). Both want `[`
      to always extend THEM rather than let Index's own now-general
      `expr LBRACKET ...` rule claim it instead -- e.g. `x as T[N]` must
      stay "cast to generic type T[N]", never "(x as T)[N]" (index the
      cast result). Lower than LBRACKET makes shift (extend) win
      deterministically instead of menhy's undeclared-precedence default. *)
%left DOT LBRACKET
   (* highest: field access / indexing -- postfix, binds tighter than prefix
      ops. GitHub issue #217: LBRACKET joined DOT here once Index/SliceOf's
      base became a general expr (previously a bare IDENT could not be
      followed by a binary operator before `[`, so no conflict existed);
      without a declared precedence, `a + b[i]` and every other "binary op
      immediately followed by `[`" shape was an unresolved (if consistently
      shift-favoring) conflict against each `expr -> expr OP expr`
      reduction. Same tier as DOT, matching how postfix `.field` and `[i]`
      already compose with each other with no ordering surprise. *)
%nonassoc TYPE_BASE
%nonassoc AT

%token VOID_TYPE BOOL_TYPE
%token I8_TYPE I16_TYPE I32_TYPE I64_TYPE
%token U8_TYPE U16_TYPE U32_TYPE U64_TYPE ISIZE_TYPE USIZE_TYPE
%token U16BE_TYPE U32BE_TYPE SRCLOC_TYPE
%token TRUE FALSE
%token COLON ARROW

%start <Ast.toplevel list> program

%%

program:
  | file_expects items EOF { Expect_lint.finish_file $2; $2 }

(* GitHub issue #1669: `#![expect(lint, reason = "...")]` before the first
   item covers the whole file. *)
file_expects:
  | /* empty */ { () }
  | HASH_BANG_LBRACKET a = expect_body RBRACKET file_expects
    { Expect_lint.record_file a $startpos }

(* `expect(lint, reason = "text")`; the lint must be in Expect_lint's
   closed registry and the reason must not be blank. *)
expect_body:
  | kw = IDENT LPAREN lint = IDENT COMMA key = IDENT ASSIGN reason = STRING RPAREN
    { Expect_lint.attribute $symbolstartpos kw lint key reason }

items:
  | entry { $1 }
  | entry items { $1 @ $2 }

(* GitHub issue #1008 (D49/D52): a module declaration or root is recorded
   in Module_scope and produces no item. *)
(* GitHub issue #1638 (D65): `#[test_only]` before a function (Test_only);
   it stacks with #[expect(...)] in either order. *)
item_attr:
  | HASH_LBRACKET a = expect_body RBRACKET { `Expect a }
  | HASH_LBRACKET kw = IDENT RBRACKET
    { if kw <> "test_only" then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "unknown attribute '%s'; item attributes are test_only and expect(<lint>, reason = \"...\")" kw));
      `Test_only $symbolstartpos }

entry:
  | attrs = nonempty_list(item_attr) it = item
    { List.iter (function
       | `Expect a -> (match it with
         | Ast.FuncDef _ | Ast.LetDef _ -> Expect_lint.record a $startpos(it) $endpos(it)
         | _ -> raise (Types.TypeError ($startpos(it),
             "#[expect(...)] attaches to a statement, a function or a global `let`; use #![...] before the first item for a whole file")))
       | `Test_only at -> Test_only.record at it) attrs;
      (match it with Ast.UseDef _ -> () | _ -> Module_scope.note_item $startpos(it));
      Module_scope.attach_grant (match it with
        | Ast.FuncDef f -> Some (f.Ast.name, f.Ast.def_loc)
        | Ast.LetDef (n, _, _, _, _, _, loc) -> Some (n, loc)
        | _ -> None);
      [it] }
  | it = item
    { (match it with Ast.UseDef _ -> () | _ -> Module_scope.note_item $symbolstartpos);
      Module_scope.attach_grant (match it with
        | Ast.FuncDef f -> Some (f.Ast.name, f.Ast.def_loc)
        | Ast.LetDef (n, _, _, _, _, _, loc) | Ast.ConstDef (n, _, _, loc) -> Some (n, loc)
        | _ -> None);
      [it] }
  | fn_declaration
    { Module_scope.note_item $symbolstartpos; Interface_decl.record $1; [] }
  | kw = IDENT name = IDENT SEMI
    { if kw <> "module" then raise (Types.TypeError ($symbolstartpos, "Syntax error"));
      Module_scope.declare name $symbolstartpos; [] }
  | kw = IDENT name = IDENT LBRACE paths = separated_list(COMMA, STRING) RBRACE
    { if kw <> "module" then raise (Types.TypeError ($symbolstartpos, "Syntax error"));
      if paths = [] then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "module root '%s' lists no member files" name));
      Module_scope.define_root name paths $symbolstartpos; [] }

%inline mut_flag:
  | /* empty */ { false }
  | MUT         { true }

(* Next to `fn`, as in Rust, in a declaration and in a function type. *)
%inline unsafe_flag:
  | /* empty */ { false }
  | UNSAFE      { true }

%inline private_flag:
  | /* empty */ { false }
  | PRIVATE     { true }
  | PRIVATE LPAREN ms = separated_nonempty_list(COMMA, IDENT) RPAREN
    { Module_scope.set_pending_grant ms $startpos(ms); true }

item:
  | func_def { FuncDef $1 }
  | p = private_flag CONST name = IDENT COLON ty = type_expr ASSIGN n = const_size SEMI
    { let loc = $symbolstartpos in
      if p then Module_scope.note_private_const name loc;
      if Const_env.is_builtin name then
        raise (Types.TypeError (loc,
          Printf.sprintf
            "'%s' is a compiler-supplied target constant and cannot be redefined"
            name));
      check_const_type loc ty;
      (* Reuses array_size's own IDENT/+/-/*// grammar (GitHub issue #295
         follow-up) instead of only a bare INT: array_size's own IDENT case
         already resolves a previously-declared const by name via
         Const_env.find (the SAME ordering guarantee this const declaration
         itself relies on -- "no forward references", enforced by
         lib/use_resolver.ml's post-order file DFS), and eagerly collapses
         any +/-/*// of two already-resolved operands to a literal. A
         top-level const initializer is never inside a Generic_scope (that
         only exists while parsing a generic struct/function's own body),
         so array_size's ASParam arm -- returned only when a name is
         neither a known Const_env constant nor a Generic_scope value
         parameter -- can never be reached from here; array_size's IDENT
         case raises its own TypeError directly for an unknown name before
         ever returning ASParam in that case. This lets e.g.
         `const KERNEL_SOCKET_FD_MAX: usize = PROCESS_FD_MAX;` or
         `const SHARED_OBJECT_MAX_REFS: usize = PROCESS_CONTEXT_MAX *
         PROCESS_FD_MAX;` replace a manually-duplicated literal that can
         silently drift from what it was meant to equal -- exactly the
         KERNEL_SOCKET_FD_MAX vs PROCESS_FD_MAX drift issue #295's audit
         found. *)
      let literal = (match n with Number _ -> true | _ -> false) in
      let value = match known n with
        | Known v -> v
        (* Unreachable: a symbolic size mentions a parameter of an enclosing
           generic, and a top-level const has none. *)
        | Number _ | Symbolic _ ->
            raise (Types.TypeError (loc,
              Printf.sprintf
                "const '%s' initializer is not a fully resolved compile-time \
                 integer constant" name))
      in
      let word = match Const_env.define_const name ty ~literal value with
        | Ok word -> word
        | Error value -> raise (Types.TypeError (loc, Printf.sprintf
            "const '%s': the value %s does not fit %s (GitHub issue #2439)"
            name value (Types.to_string (Types.of_ast ty)))) in
      let e = { desc = IntLit word; loc } in
      Const_env.record_if_wrapped name $startpos(n) $endpos(n) e;
      ConstDef (name, ty, e, loc) }
  | private_flag CONST name = IDENT COLON type_expr ASSIGN const_size error
  | private_flag CONST name = IDENT COLON type_expr ASSIGN error
    (* GitHub issue #1645: name what a const initializer may be instead
       of a bare "Syntax error" (e.g. `const A: u32 = 1 << 6;`). *)
    { raise (Types.TypeError ($startpos(name),
        Printf.sprintf
          "const '%s' initializer must be a compile-time integer constant \
           expression: integer literals, earlier const names, sizeof(T), \
           and + - * / with parentheses; other operators (<< >> & | ^ ...) \
           are not accepted here -- write the folded literal, e.g. 64 for \
           1 << 6 (GitHub issue #1645)" name)) }
  | p = private_flag kw = IDENT LET MUT name = IDENT COLON ty = type_expr SEMI
    (* GitHub issue #203: `scratch let mut g: T;` -- per-call scratch
       storage, uninitialized at the entry of every function. *)
    (* GitHub issue #720: `region let mut g: [T; N];` -- a region backing
       global, reached only through its claim (Region_backing). *)
    { (match kw with
       | "scratch" -> Init_state.mark_scratch name
       | "region" -> Region_backing.mark name $startpos(name)
       | _ -> raise (Types.TypeError ($startpos(kw), Printf.sprintf
          "unexpected '%s' before 'let' (only 'scratch' or 'region' may qualify a global)" kw)));
      LetDef (name, Some ty, None, None, true, p, $symbolstartpos) }
  | p = private_flag kw = IDENT LET MUT name = IDENT COLON ty = type_expr
    OWNED_BY LPAREN token = IDENT DOT field = IDENT COMMA stride = owned_stride
    RPAREN SEMI
    { if kw <> "scratch" then
        raise (Types.TypeError ($startpos(kw), Printf.sprintf
          "unexpected '%s' before a slot-owned global (only 'scratch' may qualify it)" kw));
      Init_state.mark_scratch name;
      Owned_by_registry.note name token field stride $startpos(name);
      LetDef (name, Some ty, None, None, true, p, $symbolstartpos) }
  | p = private_flag kw = IDENT LET MUT name = IDENT COLON ty = type_expr
    ALIGN LPAREN a = alignment_value RPAREN SEMI
    { if kw <> "region" then
        raise (Types.TypeError ($startpos(kw), Printf.sprintf
          "unexpected '%s' before 'let' (only 'region' may qualify an aligned global)" kw));
      Region_backing.mark name $startpos(name);
      LetDef (name, Some ty, None, Some a, true, p, $symbolstartpos) }
  | p = private_flag LET m = mut_flag IDENT let_rhs SEMI
    { LetDef ($4, fst $5, snd $5, None, m, p, $symbolstartpos) }
  | p = private_flag LET m = mut_flag name = IDENT COLON ty = type_expr
    OWNED_BY LPAREN token = IDENT DOT field = IDENT COMMA stride = owned_stride
    RPAREN SEMI
    (* GitHub issue #1159: `let mut g: [E; N] owned_by(T.f, S);` -- a
       slot-indexed global, reached only as `g[t.f * S + k]` (Owned_by_registry). *)
    { if not m then
        raise (Types.TypeError ($startpos(name),
          "owned_by qualifies a `let mut` global only"));
      Owned_by_registry.note name token field stride $startpos(name);
      LetDef (name, Some ty, None, None, true, p, $symbolstartpos) }
  | p = private_flag LET m = mut_flag IDENT COLON type_expr ALIGN LPAREN alignment_value RPAREN SEMI
    { LetDef ($4, Some $6, None, Some $9, m, p, $symbolstartpos) }
  | p = private_flag LET m = mut_flag IDENT COLON type_expr ALIGN LPAREN alignment_value RPAREN ASSIGN expr SEMI
    { LetDef ($4, Some $6, Some $12, Some $9, m, p, $symbolstartpos) }
  | EXTERN FN IDENT LPAREN params RPAREN ret_type_opt effects_opt SEMI
    { ExternFuncDef ($3, $5, $7, $8, $symbolstartpos) }
  | kw = IDENT name = IDENT ps = loption(static_params) rw = IDENT
    region = IDENT LPAREN elem = type_expr RPAREN
    LBRACKET idx = separated_nonempty_list(COMMA, IDENT) RBRACKET
    dir = option(IDENT) LBRACE body = list(proto_item) RBRACE
    (* GitHub issue #720: `protocol Name[params] retains region(T)[b, n]
       { ... }`. No item begins with an identifier otherwise, so the
       contextual words need no lexer keyword; existing programs keep
       `protocol` and the body words as ordinary identifiers. *)
    { let loc = $symbolstartpos in
      let expect got want =
        if got <> want then
          raise (Types.TypeError (loc, Printf.sprintf
            "expected '%s' here, found '%s'" want got)) in
      expect kw "protocol"; expect rw "retains"; expect region "region";
      ProtocolDef { proto_name = name; proto_params = ps;
                    proto_region = (region, elem, idx);
                    proto_direction = dir;
                    proto_items = body; proto_loc = loc } }
  | EXTERN SYMBOL IDENT SEMI
    { ExternSymbolDef ($3, $symbolstartpos) }
  | VECTOR_TABLE LBRACE entries = vector_table_entries RBRACE
    { VectorTableDef (entries, $symbolstartpos) }
  | EXCEPTION_ENTRY name = IDENT LBRACE fields = exc_entry_fields RBRACE
    { ExceptionEntryDef (name, fields, $symbolstartpos) }
  | EXCEPTION_RESTORE name = IDENT LBRACE fields = exc_entry_fields RBRACE
    { ExceptionRestoreDef (name, fields, $symbolstartpos) }
  | IO STRUCT name = IDENT LBRACE fields = io_fields RBRACE
    (* GitHub issue #637 stage 3 step A: a register block. *)
    { match Io_struct_registry.layout fields with
      | Error msg -> raise (Types.TypeError ($symbolstartpos, msg))
      | Ok laid_out ->
          Type_layout.begin_struct name;
          Type_layout.finish_struct name laid_out false None;
          Io_struct_registry.mark name;
          StructDef (name, laid_out, false, None, [], $symbolstartpos) }
  | struct_intro LBRACE struct_fields RBRACE
    { let (name, is_packed, align_opt, is_be) = $1 in
      let fields = List.map (fun (fname, ty, _) ->
        (fname, if is_be then promote_be_field_type ty else ty)) $3 in
      let private_fields =
        List.filter_map (fun (fname, _, is_priv) ->
          if is_priv then Some fname else None) $3 in
      Type_layout.finish_struct name fields is_packed align_opt;
      Publish_registry.finish name fields;
      Dma_fixed_registry.finish name fields;
      Per_cpu_registry.finish name fields;
      Guarded_registry.finish ~at:$symbolstartpos ~hidden:private_fields
        name (List.map fst fields);
      Projected_lock_decl.finish name (function Projected_lock_decl.Word _ -> true | _ -> false);
      Io_struct_registry.finish_struct name fields private_fields;
      StructDef (name, fields, is_packed, align_opt, private_fields, $symbolstartpos) }
  | owned_struct_intro LBRACE struct_fields RBRACE owner_prefix_opt
    { let (name, kind, static_params, is_private) = $1 in
      let fields = List.map (fun (fname, ty, _) -> (fname, ty)) $3 in
      let private_fields =
        List.filter_map (fun (fname, _, is_priv) ->
          if is_priv then Some fname else None) $3 in
      Type_layout.finish_struct name fields false None;
      if Guarded_registry.take_pending () <> [] then
        raise (Types.TypeError ($symbolstartpos,
          "guarded_by is accepted on a Place field of a plain struct only"));
      Projected_lock_decl.finish name (function
        | Projected_lock_decl.Owner _ -> kind = KindLinear
        | _ -> false);
      Option.iter (Init_state.set_owner_prefix name) $5;
      OwnedStructDef
        (name, kind, static_params, fields, false, None, private_fields,
         is_private, $symbolstartpos) }
  | intro = generic_struct_intro LBRACE fields = struct_fields RBRACE
    (* GitHub issue #207: deliberately does NOT call
       Type_layout.begin_struct/finish_struct (unlike struct_intro's own
       production above) -- a field referencing a type parameter (an
       ordinary TypeNamed placeholder at this point) has no size until
       monomorphization substitutes a concrete type. *)
    { let (name, tps) = intro in
      let field_list = List.map (fun (fname, ty, _) -> (fname, ty)) fields in
      let private_fields =
        List.filter_map (fun (fname, _, is_priv) ->
          if is_priv then Some fname else None) fields in
      Guarded_registry.finish ~at:$symbolstartpos ~hidden:private_fields
        name (List.map fst field_list);
      GenericStructDef (name, tps, field_list, false, None, private_fields,
                         $symbolstartpos) }
  | p = private_flag k = owned_kind VIEW name = IDENT ps = view_static_params outlives = outlives_opt SEMI
    { Type_layout.register_view name;
      if outlives then Guarded_registry.mark_outlives name;
      ViewDef (name, k, ps, p, $symbolstartpos) }
  | p = private_flag OPAQUE STRUCT IDENT SEMI
    { OpaqueStructDef ($4, KindPlain, p, $symbolstartpos) }
  | p = private_flag AFFINE OPAQUE STRUCT IDENT outlives = outlives_opt SEMI
    { if outlives then Guarded_registry.mark_outlives $5;
      OpaqueStructDef ($5, KindAffine, p, $symbolstartpos) }
  | p = private_flag LINEAR OPAQUE STRUCT IDENT outlives = outlives_opt SEMI
    { if outlives then Guarded_registry.mark_outlives $5;
      OpaqueStructDef ($5, KindLinear, p, $symbolstartpos) }
  | ENUM IDENT COLON base_type_expr LBRACE enum_variants RBRACE
    { let (vs, ne, case_locs) = $6 in
      Type_layout.register_enum $2 $4;
      EnumDef ($2, Some $4, vs, ne, { enum_loc = $symbolstartpos; case_locs }) }
  | ENUM IDENT LBRACE enum_variants RBRACE
    { let (vs, ne, case_locs) = $4 in
      Type_layout.register_enum $2 TypeU32;
      EnumDef ($2, None, vs, ne, { enum_loc = $symbolstartpos; case_locs }) }
  (* GitHub issue #345: the optional `[p: sort, ...]` reuses
     view_static_params (the same "empty or a static_params list" rule
     `view` already has), so an indexed variant's payload can name a
     static parameter -- see Ast.VariantDef. *)
  | VARIANT name = IDENT ps = view_static_params LBRACE cases = variant_cases RBRACE
    { Type_layout.register_variant name cases;
      VariantDef (name, ps, cases, false, $symbolstartpos) }
  | MUST_USE VARIANT name = IDENT ps = view_static_params LBRACE cases = variant_cases RBRACE
    { Type_layout.register_variant name cases;
      VariantDef (name, ps, cases, true, $symbolstartpos) }
  (* GitHub issue #732: a variant with uniform type parameters. *)
  | GENERIC VARIANT name = IDENT LPAREN tps = generic_type_params RPAREN
    ps = view_static_params LBRACE cases = variant_cases RBRACE
    { GenericVariantDef (name, tps, ps, cases, false, $symbolstartpos) }
  | MUST_USE GENERIC VARIANT name = IDENT LPAREN tps = generic_type_params RPAREN
    ps = view_static_params LBRACE cases = variant_cases RBRACE
    { GenericVariantDef (name, tps, ps, cases, true, $symbolstartpos) }
  | USE STRING SEMI
    { UseDef ($2, $symbolstartpos) }

struct_intro:
  | STRUCT IDENT
    { Type_layout.begin_struct $2;
      Io_struct_registry.begin_plain $2;
      ($2, false, None, false) }
  (* GitHub issue #299: a fixed-layout record with one atomic commit
     publication field. Deliberately NOT combinable with `packed be` --
     a publication record is read by this machine's own debugger, not
     put on a wire, so there is no byte order to declare. Its layout is
     the ordinary one, which Type_layout already owns and already
     cross-checks against the code generator (issue #362). *)
  | STRUCT PUBLISH IDENT
    { Type_layout.begin_struct $3;
      Publish_registry.mark $3;
      ($3, false, None, false) }
  | STRUCT NO_COPY IDENT
    { Type_layout.begin_struct $3;
      No_copy_registry.mark $3;
      ($3, false, None, false) }
  | STRUCT PER_CPU IDENT
    { Type_layout.begin_struct $3;
      Per_cpu_registry.mark_store $3;
      ($3, false, None, false) }
  | STRUCT CPU_AUTHORITY IDENT
    { Type_layout.begin_struct $3;
      Per_cpu_registry.mark_authority $3;
      ($3, false, None, false) }
  | STRUCT DMA_FIXED IDENT
    { Type_layout.begin_struct $3;
      No_copy_registry.mark $3;
      Dma_fixed_registry.mark $3;
      ($3, false, None, false) }
  | STRUCT PUBLISH IDENT ALIGN LPAREN alignment_value RPAREN
    { Type_layout.begin_struct $3;
      Publish_registry.mark $3;
      ($3, false, Some $6, false) }
  | STRUCT PACKED IDENT
    { Type_layout.begin_struct $3;
      ($3, true, None, false) }
  | STRUCT PACKED BE IDENT
    { Type_layout.begin_struct $4;
      ($4, true, None, true) }
  | STRUCT IDENT ALIGN LPAREN alignment_value RPAREN
    { Type_layout.begin_struct $2;
      ($2, false, Some $5, false) }
  | STRUCT PACKED IDENT ALIGN LPAREN alignment_value RPAREN
    { Type_layout.begin_struct $3;
      ($3, true, Some $6, false) }
  | STRUCT PACKED BE IDENT ALIGN LPAREN alignment_value RPAREN
    { Type_layout.begin_struct $4;
      ($4, true, Some $7, true) }

owned_struct_intro:
  | p = private_flag k = owned_kind STRUCT name = IDENT ps = static_params
    clause = owned_clause
    { Type_layout.begin_struct name;
      (match clause with
       | Some `Outlives -> Guarded_registry.mark_outlives name
       | Some (`Guards lock) -> Guarded_registry.declare_guard name lock
       | None -> ());
      (name, k, ps, p) }
  (* GitHub issue #368: an ORDINARY struct carrying static parameters.
     `static_params` is a non-empty bracketed list, so `struct Foo` and
     `struct Foo[p: addr]` never collide.

     It routes through OwnedStructDef with KindPlain rather than
     StructDef because that constructor already carries a static_param
     list; StructDef does not, and adding one would touch every one of
     the eighty-odd sites that pattern-match it. The kind is what tells
     the checker this is an ordinary aggregate that happens to be
     indexed, not an affine/linear one -- see type_inf.ml's
     OwnedStructDef validation, which applies the owned-struct field
     restrictions only to the owned kinds.

     What this buys: a container can name the brand of the handles it
     stores. Before it, a node holding a pool handle had to quantify the
     pool identity existentially -- `exists p: addr.` -- which compiled
     but threw away exactly the cross-pool guarantee issue #345 added. *)
  | p = private_flag STRUCT name = IDENT ps = static_params
    { Type_layout.begin_struct name;
      (name, Ast.KindPlain, ps, p) }

(* What the type of an owner says about a lock. GitHub issue #2509: the lock
   that a guard of this type holds. GitHub issue #2140: that a value made
   under a guard is good after it. Both are words only here, as the words of
   `protocol` are, and a guard is not one that outlives itself. *)
owned_clause:
  | /* empty */ { None }
  | word = IDENT
    { if word <> "outlives_guard" then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "expected 'guards(Struct.lock)', 'outlives_guard' or '{' here, found '%s'" word));
      Some `Outlives }
  | word = IDENT LPAREN of_struct = IDENT DOT lock_field = IDENT RPAREN
    { let written = $symbolstartpos in
      if word <> "guards" then
        raise (Types.TypeError (written, Printf.sprintf
          "expected 'guards(Struct.lock)', 'outlives_guard' or '{' here, found '%s'" word));
      Some (`Guards { Guarded_registry.of_struct; lock_field; written }) }

outlives_opt:
  | /* empty */ { false }
  | word = IDENT
    { if word <> "outlives_guard" then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "expected 'outlives_guard' or ';' here, found '%s'" word));
      true }

generic_struct_intro:
  | GENERIC STRUCT name = IDENT LPAREN tps = generic_params RPAREN
    (* Registers this generic struct's own VALUE parameter names (e.g. `N`)
       so array_size's IDENT fallback can recognize them as symbolic --
       accumulates forever (Generic_scope.register, never un-registered),
       not scoped to just this struct's own field list, since a generic
       FUNCTION's parameter list may also need to spell a value parameter
       symbolically (e.g. `data_backing: [T; N..]`) with no per-function
       scope boundary the parser could reliably enter/exit around (a
       plain `fn` has no dedicated grammar marking it generic at parse
       time -- see lib/generic_scope.ml's own header comment). Const
       generics follow-up to GitHub issue #207; whole-program
       registration is the Freelist redesign's own further follow-up. *)
    { Generic_scope.register (List.filter_map (function
        | (n, GPValue _) -> Some n | (_, GPType) -> None) tps);
      (* ...and this struct's own TYPE parameter names, so array_size's
         `sizeof(...)` case can tell "defer, T has no layout yet" from a
         genuine unknown type. See lib/generic_scope.ml's type_table. *)
      Generic_scope.register_types (List.filter_map (function
        | (n, GPType) -> Some n | (_, GPValue _) -> None) tps);
      (name, tps) }

owned_kind:
  | AFFINE { KindAffine }
  | LINEAR { KindLinear }

(* GitHub issue #720: protocol body items. The leading word (state, init,
   property, transition, observe, model) is checked by Protocol_decl. *)
proto_item:
  | k = IDENT r = proto_ref attrs = list(IDENT) SEMI
    { let loc = $symbolstartpos in
      match k with
      | "state" -> PState (r, attrs, [])
      | "init" when attrs = [] && r.pr_args = [] -> PInit r
      | "property" when attrs = [] && r.pr_args = [] -> PProperty (r.pr_name, loc)
      | _ -> raise (Types.TypeError (loc, Printf.sprintf
               "unknown protocol item '%s %s'" k r.pr_name)) }
  | k = IDENT n = IDENT LPAREN i = proto_ref rest = list(preceded(COMMA, proto_operand))
    RPAREN mods = list(proto_mod) ARROW alts = separated_nonempty_list(PIPE, proto_alt) SEMI
    { let loc = $symbolstartpos in
      (* GitHub issue #1159: after the subject, at most one witness, then
         the action's value arguments `x: T`. *)
      let w, tl = match rest with
        | Either.Left r :: tl -> (Some r, tl)
        | tl -> (None, tl) in
      let vs = List.map (function
        | Either.Right v -> v
        | Either.Left (r : proto_ref) -> raise (Types.TypeError (r.pr_loc,
            Printf.sprintf "protocol action '%s' takes at most one witness, \
              before its value arguments; '%s' is out of place" n r.pr_name)))
        tl in
      match k with
      | "transition" ->
          let alts = List.map (fun (label, r, extra) ->
            if extra <> [] then
              raise (Types.TypeError (r.pr_loc, Printf.sprintf
                "transition result '%s' takes no modifier '%s'" r.pr_name
                (List.hd extra)));
            { pa_label = label; pa_state = r }) alts in
          PTransition (n, i, w, vs, alts, mods, loc)
      | "observe" ->
          if w <> None || mods <> [] then
            raise (Types.TypeError (loc, Printf.sprintf
              "observe '%s' takes exactly one subject state and no modifier" n));
          PObserve (n, i, vs, List.map (fun (label, r, extra) ->
            if label <> None then
              raise (Types.TypeError (r.pr_loc,
                "an observation outcome cannot be labelled"));
            (r, extra)) alts, loc)
      | _ -> raise (Types.TypeError (loc, Printf.sprintf
               "unknown protocol item '%s %s'" k n)) }
  | k = IDENT r = proto_ref attrs = list(IDENT)
    LBRACE fs = nonempty_list(proto_field) RBRACE
    { let loc = $symbolstartpos in
      if k <> "state" then
        raise (Types.TypeError (loc, Printf.sprintf
          "only a protocol state carries fields, not '%s %s'" k r.pr_name));
      PState (r, attrs, fs) }
  | k = IDENT n = IDENT v = INT SEMI
    { let loc = $symbolstartpos in
      if k <> "model" then
        raise (Types.TypeError (loc, Printf.sprintf
          "unknown protocol item '%s %s'" k n));
      PModel (n, narrow_int64 loc "protocol model bound" v, loc) }

(* GitHub issue #954: `requires` and `ensures` are keywords for function
   contracts; a protocol transition still takes `requires` as a modifier. *)
proto_mod:
  | m = IDENT { m }
  | REQUIRES { "requires" }
  | ENSURES { "ensures" }

(* GitHub issue #1395: one data field of a protocol state, with the value
   it takes whenever the state is entered from a state without it. *)
proto_field:
  | n = IDENT COLON t = type_expr ASSIGN v = INT SEMI { (n, t, v) }

(* GitHub issue #1159: an operand of a protocol action after its subject:
   a witness state reference, or a value argument `x: T`. *)
proto_operand:
  | r = proto_ref { Either.Left r }
  | n = IDENT COLON t = type_expr
    { Either.Right { pv_name = n; pv_type = t; pv_loc = $symbolstartpos } }

proto_ref:
  | n = IDENT args = loption(delimited(LBRACKET, separated_nonempty_list(COMMA, proto_arg), RBRACKET))
    { { pr_name = n; pr_args = args; pr_loc = $symbolstartpos } }

proto_arg:
  | n = IDENT { (n, false) }
  | f = IDENT n = IDENT
    { if f <> "fresh" then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "expected 'fresh' before '%s', found '%s'" n f));
      (n, true) }

proto_alt:
  | r = proto_ref extra = list(IDENT) { (None, r, extra) }
  | label = IDENT LPAREN r = proto_ref RPAREN { (Some label, r, []) }

static_params:
  | LBRACKET ps = separated_nonempty_list(COMMA, static_param) RBRACKET { ps }

(* GitHub issue #207 (const generics follow-up): a generic parameter is
   either kind `type` (T: type) or a plain integer VALUE parameter
   (N: usize), the latter monomorphized -- substituted + mangled per
   concrete value -- exactly like a type parameter is per concrete type. *)
generic_params:
  | ps = separated_nonempty_list(COMMA, generic_param) { ps }

generic_type_params:
  | ps = separated_nonempty_list(COMMA, generic_type_param) { ps }

generic_type_param:
  | name = IDENT COLON TYPE { name }

generic_param:
  | name = IDENT COLON TYPE { (name, GPType) }
  | name = IDENT COLON base = int_base_type_expr { (name, GPValue base) }

view_static_params:
  | /* empty */ { [] }
  | ps = static_params { ps }

static_param:
  | name = IDENT COLON sort = static_sort_expr { (name, sort) }

(* `name: type at OFFSET;` -- `at` is spelled as an identifier so that it
   stays usable as a name everywhere else. *)
io_fields:
  | /* empty */ { [] }
  | f = IDENT COLON t = type_expr at_word = IDENT off = INT SEMI rest = io_fields
    { if at_word <> "at" then
        raise (Types.TypeError ($symbolstartpos,
          "an io struct field is written `name: type at OFFSET;`"));
      (f, t, narrow_int64 $symbolstartpos "io struct field offset" off) :: rest }

(* A lock, or the types of the authorities that protect the field. *)
guard_clause:
  | lock = IDENT { Guarded_registry.Lock_name lock }
  | authorities = separated_nonempty_list(COMMA, guard_authority)
    { Guarded_registry.Authority_types authorities }

guard_authority:
  | kind = IDENT LBRACKET args = separated_nonempty_list(COMMA, IDENT) RBRACKET
    { { Guarded_registry.kind; args; named_at = $symbolstartpos } }

struct_fields:
  | /* empty */ { [] }
  | IDENT COLON type_expr SEMI struct_fields { ($1, $3, false) :: $5 }
  | PRIVATE IDENT COLON type_expr SEMI struct_fields { ($2, $4, true) :: $6 }
  | PRIVATE f = IDENT COLON t = type_expr GUARDED_BY LPAREN
    clause = guard_clause RPAREN SEMI rest = struct_fields
    { Guarded_registry.note f clause; (f, t, true) :: rest }
  | PRIVATE field = IDENT COLON ty = type_expr modifier = IDENT
    LPAREN free = INT COMMA held = INT RPAREN SEMI rest = struct_fields
    { let loc = $symbolstartpos in
      if modifier <> "lockword" then
        raise (Types.TypeError (loc, "expected lockword(free, held)"));
      Projected_lock_decl.note
        (Projected_lock_decl.Word {field; free; held = Projected_lock_decl.Held_literal held}) loc;
      (field, ty, true) :: rest }
  | PRIVATE field = IDENT COLON ty = type_expr modifier = IDENT
    LPAREN free = INT COMMA held = IDENT RPAREN SEMI rest = struct_fields
    { let loc = $symbolstartpos in
      if modifier <> "lockword" || held <> "owner" then
        raise (Types.TypeError (loc, "expected lockword(free, held) or lockword(free, owner)"));
      Projected_lock_decl.note
        (Projected_lock_decl.Word {field; free; held = Projected_lock_decl.Held_owner}) loc;
      (field, ty, true) :: rest }
  | PRIVATE field = IDENT COLON ty = type_expr modifier = IDENT
    LPAREN projector = IDENT COMMA lock = IDENT RPAREN SEMI rest = struct_fields
    { let loc = $symbolstartpos in
      if modifier <> "owns_lock" then
        raise (Types.TypeError (loc, "expected owns_lock(projector, lock)"));
      Projected_lock_decl.note (Projected_lock_decl.Owner {field; projector; lock}) loc;
      (field, ty, true) :: rest }

vector_table_entries:
  | /* empty */ { [] }
  | n = INT DARROW target = IDENT SEMI rest = vector_table_entries
    { (narrow_int64 $symbolstartpos "vector table slot" n, target) :: rest }

exc_entry_fields:
  | /* empty */ { [] }
  | key = IDENT COLON value = IDENT SEMI rest = exc_entry_fields
    { (key, value) :: rest }

enum_variants:
  | /* empty */                         { ([], false, []) }
  | UNDERSCORE SEMI enum_variants
    { let (vs, again, locs) = $3 in
      if again then raise (Types.TypeError ($symbolstartpos, "duplicate '_' in an enum"));
      (vs, true, locs) }
  | IDENT ASSIGN INT SEMI enum_variants
    { let (vs, ne, locs) = $5 in
      (($1, Some (Exact_int.of_unsigned_int64 $3)) :: vs, ne,
       $symbolstartpos :: locs) }
  | IDENT SEMI            enum_variants
    { let (vs, ne, locs) = $3 in (($1, None) :: vs, ne, $symbolstartpos :: locs) }

variant_cases:
  | /* empty */ { [] }
  | name = IDENT SEMI rest = variant_cases
    { (name, None) :: rest }
  | name = IDENT LPAREN payload = type_expr RPAREN SEMI rest = variant_cases
    { (name, Some payload) :: rest }

func_def:
  | p = private_flag u = unsafe_flag FN IDENT LPAREN params RPAREN ret_type_opt effects_opt w = where_opt bc = borrow_contract_opt cs = contracts_opt LBRACE body_stmts = stmts RBRACE
    {
      let effects = Projected_lock_decl.finish_function $symbolstartpos $9 in
      Init_state.set_contracts $symbolstartpos cs;
      Init_state.finish_func $symbolstartpos $6;
      Def_extent.record $symbolstartpos $endpos;
      Ast.{ name = $4; params = $6; ret_type = $8; effects;
            body = body_stmts; is_inline = false; is_noinline = false; is_private = p;
            is_unsafe = u;
            where_clauses = w; borrow_contract = bc; def_loc = $symbolstartpos }
    }
  | p = private_flag INLINE u = unsafe_flag FN IDENT LPAREN params RPAREN ret_type_opt effects_opt w = where_opt bc = borrow_contract_opt cs = contracts_opt LBRACE body_stmts = stmts RBRACE
    {
      let effects = Projected_lock_decl.finish_function $symbolstartpos $10 in
      Init_state.set_contracts $symbolstartpos cs;
      Init_state.finish_func $symbolstartpos $7;
      Def_extent.record $symbolstartpos $endpos;
      Ast.{ name = $5; params = $7; ret_type = $9; effects;
            body = body_stmts; is_inline = true; is_noinline = false; is_private = p;
            is_unsafe = u;
            where_clauses = w; borrow_contract = bc; def_loc = $symbolstartpos }
    }
  | p = private_flag NOINLINE u = unsafe_flag FN IDENT LPAREN params RPAREN ret_type_opt effects_opt w = where_opt bc = borrow_contract_opt cs = contracts_opt LBRACE body_stmts = stmts RBRACE
    {
      let effects = Projected_lock_decl.finish_function $symbolstartpos $10 in
      Init_state.set_contracts $symbolstartpos cs;
      Init_state.finish_func $symbolstartpos $7;
      Def_extent.record $symbolstartpos $endpos;
      Ast.{ name = $5; params = $7; ret_type = $9; effects;
            body = body_stmts; is_inline = false; is_noinline = true; is_private = p;
            is_unsafe = u;
            where_clauses = w; borrow_contract = bc; def_loc = $symbolstartpos }
    }

(* GitHub issue #2209: a function without a body states the interface that
   its implementations must state (Interface_decl). *)
fn_declaration:
  | u = unsafe_flag FN name = IDENT LPAREN ps = params RPAREN ret = ret_type_opt effs = effects_opt w = where_opt bc = borrow_contract_opt cs = contracts_opt SEMI
    {
      let effects = Projected_lock_decl.finish_function $symbolstartpos effs in
      Init_state.set_contracts $symbolstartpos cs;
      Init_state.finish_func $symbolstartpos ps;
      Ast.{ name; params = ps; ret_type = ret; effects;
            body = []; is_inline = false; is_noinline = false; is_private = false;
            is_unsafe = u;
            where_clauses = w; borrow_contract = bc; def_loc = $symbolstartpos }
    }

borrow_contract_opt:
  | /* empty */ { None }
  | BORROWS LPAREN inputs = separated_nonempty_list(COMMA, IDENT) outputs = borrow_outputs_opt RPAREN
    { Some Ast.{ borrow_inputs = inputs; borrow_outputs = outputs } }

borrow_outputs_opt:
  | /* empty */ { [] }
  | ARROW outputs = separated_nonempty_list(COMMA, IDENT) { outputs }

owner_prefix_opt:
  | /* empty */ { None }
  | REQUIRES pred = contract_pred
    { match pred with
      | Init_state.PInit { desc = SliceOf (
          { desc = Call (accessor, [{ desc = Var owner; _ }]); _ },
          { desc = IntLit 0L; _ }, { desc = Var extent; _ }); _ } ->
          Some Init_state.{ accessor; owner; extent; loc = $symbolstartpos }
      | _ ->
          raise (Types.TypeError ($symbolstartpos,
            "an owner prefix invariant must have the form requires init(accessor(owner)[0..<extent])")) }

(* GitHub issue #954: `requires` / `ensures` initialization contracts.
   Both are keywords: a contextual word would conflict with the arrowless
   return type `fn f() T`. *)
contracts_opt:
  | /* empty */ { [] }
  | c = contract_clause rest = contracts_opt { c :: rest }

contract_clause:
  | REQUIRES body = contract_body
    { Init_state.{ requires = true; body; cloc = $symbolstartpos } }
  | ENSURES body = contract_body
    { Init_state.{ requires = false; body; cloc = $symbolstartpos } }

contract_body:
  | p = contract_pred { Init_state.CPlain p }
  | p = contract_pred IF LPAREN c = expr RPAREN { Init_state.CIf (c, p) }
  | MATCH subject = IDENT LBRACE arms = separated_nonempty_list(COMMA, contract_arm) RBRACE
    { if subject <> "result" then
        raise (Types.TypeError ($symbolstartpos,
          "a contract match must be over 'result'"));
      Init_state.CMatch arms }

contract_pred:
  | TRUE { Init_state.PTrue }
  | word = IDENT LPAREN array = expr COMMA head = expr RPAREN
    { if word <> "init_links" then
        raise (Types.TypeError ($symbolstartpos,
          "two-argument initialization predicate must be init_links(array, head)"));
      Init_state.PLinked (array, head) }
  | word = IDENT LPAREN e = expr RPAREN
    { match word with
      | "init" -> Init_state.PInit e
      | "init_fields" -> Init_state.PFields e
      | _ -> raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "unknown contract predicate '%s' (expected init(...), init_fields(...) or true)" word)) }

contract_arm:
  | pat = contract_pattern DARROW p = contract_pred { (pat, p) }

contract_pattern:
  | UNDERSCORE { Init_state.{ case = None; bind = None } }
  | v = variant_ref COLONCOLON c = IDENT { ignore v; Init_state.{ case = Some c; bind = None } }
  | v = variant_ref COLONCOLON c = IDENT LPAREN b = IDENT RPAREN
    { ignore v; Init_state.{ case = Some c; bind = Some b } }
  | v = variant_ref COLONCOLON c = IDENT LPAREN UNDERSCORE RPAREN
    { ignore v; Init_state.{ case = Some c; bind = None } }

(* `where k < n, k <= m` before a function body (#672). *)
where_opt:
  | /* empty */ { [] }
  | WHERE cs = separated_nonempty_list(COMMA, where_constraint) { cs }

where_constraint:
  | a = index_static_arg LT b = index_static_arg { (a, WhereLt, b) }
  | a = index_static_arg LE b = index_static_arg { (a, WhereLe, b) }

param:
  | IDENT { ($1, None) }
  | IDENT COLON type_expr { ($1, Some $3) }

params:
  | /* empty */ { [] }
  | param rest_params { $1 :: $2 }

rest_params:
  | /* empty */ { [] }
  | COMMA param rest_params { $2 :: $3 }

ret_type_opt:
  | /* empty */          { None }
  | ARROW type_expr      { Some $2 }   (* fn foo() -> int  preferred form *)
  | base_type_expr       { Some $1 }   (* fn foo() int  backward-compatible; {lo..<hi} cannot be written without -> *)

effects_opt:
  | /* empty */ { None }
  | BANG LBRACE effects RBRACE { Some $3 }

effects:
  | separated_list(COMMA, effect_name) { $1 }

effect_name:
  | IDENT { $1 }
  | UNSAFE { "unsafe" }
  | verb = IDENT LPAREN parameter = IDENT RPAREN
    { if verb <> "acquires" && verb <> "releases" then
        raise (Types.TypeError ($symbolstartpos, "expected acquires or releases"));
      verb ^ "(" ^ parameter ^ ")" }

stmts:
  | /* empty */ { [] }
  | attr_stmt stmts { $1 :: $2 }

(* GitHub issue #1669: `#[expect(...)]` before a statement in any statement
   list (a block, a function body, a match arm) spans that statement. *)
attr_stmt:
  | stmt { $1 }
  | HASH_LBRACKET a = expect_body RBRACKET s = attr_stmt
    { Expect_lint.record a $startpos(s) $endpos(s); s }

stmt:
  | RETURN e = expr SEMI { { desc = Return (Some e); loc = $symbolstartpos } }
  | RETURN SEMI { { desc = Return None; loc = $symbolstartpos } }
  | e = expr SEMI
    (* GitHub issue #184: any expr, evaluated for effect and discarded --
       generalized from the pre-#184 call-only restriction now that
       assignment is itself an expr (`x = e;` is `Expr (Assign (Var x,
       e))`) and needs an ordinary statement form to appear in. Subsumes
       the old dedicated call-statement production entirely: `expr`
       already has its own Call alternative. *)
    { { desc = Expr e; loc = $symbolstartpos } }
  | LET id = IDENT rhs = let_rhs SEMI
    { { desc = Let (false, id, fst rhs, snd rhs, None); loc = $symbolstartpos } }
  | LET LPAREN id1 = IDENT COMMA id2 = IDENT ids = ident_rest RPAREN ASSIGN e = expr SEMI
    (* let (a, b, ...) = e; -- tuple destructuring, 2+ names
       (OWNERSHIP_KERNEL.md 5.9, GitHub issue #120), the ONLY tuple
       elimination. Same "mandatory second element" shape as above. *)
    { { desc = LetTuple (id1 :: id2 :: ids, e); loc = $symbolstartpos } }
  | LET MUT id = IDENT rhs = let_rhs SEMI
    { { desc = Let (true, id, fst rhs, snd rhs, None); loc = $symbolstartpos } }
  | LET MUT IDENT COLON type_expr ALIGN LPAREN alignment_value RPAREN SEMI
    (* `align(N)` on a local requires `mut`: an immutable local is an SSA
       value with no alloca/memory location for LLVM's set_alignment to
       apply to (unlike a global, which is always memory-backed regardless
       of mutability) -- see SPEC.md's "Local-variable alignment" note. *)
    { { desc = Let (true, $3, Some $5, None, Some $8);
        loc = $symbolstartpos } }
  | LET MUT IDENT COLON type_expr ALIGN LPAREN alignment_value RPAREN ASSIGN expr SEMI
    { { desc = Let (true, $3, Some $5, Some $11, Some $8);
        loc = $symbolstartpos } }
  | LET MUT id = IDENT COLON ty = type_expr ASSIGN MATCH disc = expr
    LBRACE arms = match_arms RBRACE SEMI
    (* let mut id: ty = match disc { arms }; -- GitHub issue #183
       follow-up, now using the shared `match_arms`/`arm_body` grammar
       (see arm_body's own comment): each arm ends in a bare tail `expr`
       (desugars to `Yield e`, this arm's value) or diverges. Unambiguous
       against the ordinary `LET MUT id COLON ty ASSIGN expr SEMI` path
       (let_rhs's own COLON-type_expr-ASSIGN-expr branch): MATCH is not a
       valid start-of-expr token, so one token of lookahead after ASSIGN
       is enough to pick this production instead. *)
    { { desc = LetMatch (true, id, Some ty, disc,
                          validate_arm_bodies $symbolstartpos arms);
        loc = $symbolstartpos } }
  | LET MUT id = IDENT ASSIGN MATCH disc = expr
    LBRACE arms = match_arms RBRACE SEMI
    (* let mut id = match disc { arms }; -- GitHub issue #207: the same
       production as just above, minus the annotation, unambiguous
       against the ordinary `LET MUT id ASSIGN expr SEMI` path
       (let_rhs's own bare-ASSIGN-expr branch) for the identical reason:
       MATCH is not in expr's FIRST set, so one token of lookahead after
       ASSIGN still picks this production. type_inf.ml infers id's type
       from what the arms `Yield`. *)
    { { desc = LetMatch (true, id, None, disc,
                          validate_arm_bodies $symbolstartpos arms);
        loc = $symbolstartpos } }
  | LET id = IDENT COLON ty = type_expr ASSIGN MATCH disc = expr
    LBRACE arms = match_arms RBRACE SEMI
    (* let id: ty = match disc { arms }; -- the non-mut spelling. `id`
       is still alloca-based internally (an arm's yielded value needs a
       memory location to be stored into no matter what), but
       type_inf.ml's LetMatch case downgrades it back to immutable in the
       tyenv that continues past this whole statement, once its own arms
       (which DO need it mutable) have been checked -- so a later
       `id = ...;` outside these arms is rejected exactly like assigning
       to any other non-mut `let` would be. *)
    { { desc = LetMatch (false, id, Some ty, disc,
                          validate_arm_bodies $symbolstartpos arms);
        loc = $symbolstartpos } }
  | LET id = IDENT ASSIGN MATCH disc = expr
    LBRACE arms = match_arms RBRACE SEMI
    (* let id = match disc { arms }; -- GitHub issue #207, the non-mut
       spelling of the annotation-omitted form just above. *)
    { { desc = LetMatch (false, id, None, disc,
                          validate_arm_bodies $symbolstartpos arms);
        loc = $symbolstartpos } }
  | LET variant = variant_ref COLONCOLON case = IDENT LPAREN id = IDENT RPAREN
    ASSIGN disc = expr ELSE LBRACE failures = match_arms RBRACE SEMI
    { { desc = LetMatch (false, id, None, disc,
          let_else_arms $symbolstartpos variant case failures);
        loc = $symbolstartpos } }
  | LET variant = variant_ref COLONCOLON case = IDENT ASSIGN disc = expr SEMI
    (* GitHub issue #131 slice 3: a pattern without `else` must be one the
       checker proves cannot fail. The only such form is a put into a place
       it knows is empty; anything else needs its `else`. *)
    { match variant, case, disc.desc with
      | "Place", "Empty", Call ("place_put", ([_; _; _; _] | [_; _; _])) ->
          Hashtbl.replace Generic_variant.proven_empty_puts disc.loc ();
          { desc = Expr disc; loc = $symbolstartpos }
      | _ ->
          raise (Types.TypeError ($symbolstartpos, Printf.sprintf
            "`let %s::%s = ...;` without else is only accepted as \
             `let Place::Empty = place_put(...);`; add `else { ... }` \
             with the other cases" variant case)) }
  | LET MUT variant = variant_ref COLONCOLON case = IDENT LPAREN id = IDENT RPAREN
    ASSIGN disc = expr ELSE LBRACE failures = match_arms RBRACE SEMI
    { { desc = LetMatch (true, id, None, disc,
          let_else_arms $symbolstartpos variant case failures);
        loc = $symbolstartpos } }
  | LBRACE first = attr_stmt rest = stmts RBRACE
    (* GitHub issue #184: requires at least one statement (unlike every
       other `{ stmts }` position in this grammar, which stays 0-or-more)
       specifically to break a genuine reduce/reduce ambiguity an EMPTY
       `{}` here would otherwise have against a bare empty struct literal
       `{}` used as a discarded expr-statement (both reduce on the same
       LBRACE-then-immediate-RBRACE token sequence, and this is the one
       stmt position where a nested Block-as-statement and the general
       `expr SEMI` stmt production -- which now includes struct literals
       -- are both reachable) -- confirmed via `dune build` reporting
       zero conflicts with this restriction in place. A deliberately
       empty scope block has no observable effect either way, so
       requiring at least one statement costs nothing in practice. *)
    { { desc = Block (first :: rest); loc = $symbolstartpos } }
  | UNSAFE LBRACE b = stmts RBRACE
    (* GitHub issue #315: unsafe { stmt* } -- block-granularity sibling of
       expr's own `UNSAFE LBRACE e = expr RBRACE` (see below in this same
       grammar). `stmts` is 0-or-more (unlike the plain Block production
       above), since the leading UNSAFE token already disambiguates this
       from a struct-literal-as-statement -- no reduce/reduce conflict to
       avoid here the way bare `{ }` has. *)
    { { desc = UnsafeBlock b; loc = $symbolstartpos } }
  | PREEMPT_OFF LPAREN id = IDENT RPAREN LBRACE b = stmts RBRACE
    (* GitHub issue #638: a preemption-disabled region. Sugar for a block
       whose first statement binds the CPU authority from the private mint
       `preempt_off_enter()`; the recorded call location is what lets the
       mint through its file's privacy, and what the checker uses to find
       the region (Per_cpu_registry). *)
    { let call_loc = $startpos($2) in
      Per_cpu_registry.mark_preempt_off_mint call_loc;
      let mint = { desc = Call (Per_cpu_registry.preempt_off_mint_name, []);
                   loc = call_loc } in
      (* Stage 2: the region ends with the private `preempt_off_exit()`,
         recorded at the closing brace; code generation repeats it before
         every early exit of the block. *)
      let exit_loc = $endpos in
      Per_cpu_registry.mark_preempt_off_exit exit_loc;
      let exit = { desc = Expr { desc = Call (Per_cpu_registry.preempt_off_exit_name, []);
                                 loc = exit_loc };
                   loc = exit_loc } in
      { desc = Block ({ desc = Let (true, id, None, Some mint, None);
                        loc = $startpos(id) } :: b @ [exit]);
        loc = $symbolstartpos } }
  | PREEMPT_OFF LPAREN id = IDENT RPAREN LBRACE b = stmts RBRACE
    ELSE LBRACE e = stmts RBRACE
    (* GitHub issue #638 stage 4 (maintainer, D2 (i)): the fallible region.
       `preempt_off (cpu) { b } else { e }` runs b as the region when this
       CPU can be named -- the private `preempt_off_available()`, recorded
       like the mint -- and e, with no authority, when it cannot, so a
       caller such as the IRQ mask keeps a fallback instead of stopping. *)
    { let call_loc = $startpos($2) in
      Per_cpu_registry.mark_preempt_off_mint call_loc;
      let mint = { desc = Call (Per_cpu_registry.preempt_off_mint_name, []);
                   loc = call_loc } in
      let exit_loc = $endpos(b) in
      Per_cpu_registry.mark_preempt_off_exit exit_loc;
      let exit = { desc = Expr { desc = Call (Per_cpu_registry.preempt_off_exit_name, []);
                                 loc = exit_loc };
                   loc = exit_loc } in
      let region = { desc = Block ({ desc = Let (true, id, None, Some mint, None);
                                     loc = $startpos(id) } :: b @ [exit]);
                     loc = $symbolstartpos } in
      let test_loc = $startpos($1) in
      Per_cpu_registry.mark_preempt_off_available test_loc;
      let test = { desc = Call (Per_cpu_registry.preempt_off_available_name, []);
                   loc = test_loc } in
      { desc = If (test, [region], e); loc = $symbolstartpos } }
  | IF LPAREN c = expr RPAREN LBRACE t = stmts RBRACE p = else_part
    { { desc = If(c, t, p); loc = $symbolstartpos } }
  | WHILE LPAREN c = expr RPAREN LBRACE b = stmts RBRACE
    { { desc = While(c, b); loc = $symbolstartpos } }
  | FOR id = IDENT IN lo = expr DOTDOTLT hi = expr LBRACE body = stmts RBRACE
    { { desc = For (id, None, lo, hi, body); loc = $symbolstartpos } }
  | FOR id = IDENT COLON ty = int_base_type_expr IN lo = expr DOTDOTLT hi = expr LBRACE body = stmts RBRACE
    (* Explicit base annotation on the loop counter (e.g. `for i: u8 in
       0..<4 { ... }`) -- restricted to int_base_type_expr (the same 9
       primitive integer types {lo..<hi as base} accepts), not the full
       type_expr grammar: a loop counter's type is always one of these by
       convention (see TRefinedInt's own comment in types.ml), and a
       pointer/array/struct annotation here would be nonsensical. *)
    { { desc = For (id, Some ty, lo, hi, body); loc = $symbolstartpos } }
  | FOR id = IDENT IN s = expr LBRACE body = stmts RBRACE
    (* for x in s { ... } -- element iteration over a slice (LBRACE after the
       expression disambiguates from the lo..<hi range form) *)
    { { desc = ForEach (id, s, body); loc = $symbolstartpos } }
  | BREAK SEMI    { { desc = Break;    loc = $symbolstartpos } }
  (* GitHub issue #344: static_assert(cond); / static_assert(cond, "why");
     -- a compile-time-only check with no runtime form. A statement rather
     than a top-level item so that it can name a generic function's own
     type parameter; see Ast.StaticAssert for the rest of the rationale. *)
  | STATIC_ASSERT LPAREN c = expr RPAREN SEMI
    { { desc = StaticAssert (c, None); loc = $symbolstartpos } }
  | STATIC_ASSERT LPAREN c = expr COMMA m = STRING RPAREN SEMI
    { { desc = StaticAssert (c, Some m); loc = $symbolstartpos } }
  | CONTINUE SEMI { { desc = Continue; loc = $symbolstartpos } }
  | MATCH expr LBRACE match_arms RBRACE
    { { desc = Match ($2, $4); loc = $symbolstartpos } }
  (* Plain `=` and compound (`+=` etc.) assignment (GitHub issue #184)
     are no longer dedicated `stmt` productions -- `x = e;` /
     `arr[i] = e;` / `*p = e;` / `*(expr) = e;` / `x.field = e;` /
     `arr[i].field = e;`, and their compound-op equivalents, are all now
     just `expr SEMI` (the general expr-statement production above).
     Compound assignment was FIRST tried as a separate, bare-IDENT-rooted
     `stmt` production (on the theory that its own distinct compound-op
     tokens would never overlap with `expr`'s start tokens) -- this
     reproduced the same class of conflict `expr SEMI`'s own
     introduction was meant to fix: `id.field` is a valid PREFIX of both
     `expr`'s own FieldGet chain (eventually forming a plain `expr SEMI`
     statement) and the dedicated compound-op production, so the two
     nonterminals still competed for the same tokens. Folding compound
     assignment into `expr` too (below) removes that overlap the same
     way plain assignment's own fold did, confirmed via `dune build`
     reporting zero conflicts with this design. *)

%inline compound_op:
  | PLUS_EQ  { Add }
  | MINUS_EQ { Sub }
  | PIPE_EQ  { Bor }
  | AMP_EQ   { Band }
  | HAT_EQ   { Bxor }
  | SHL_EQ   { Shl }
  | SHR_EQ   { Shr }

else_part:
  | ELSE LBRACE e = stmts RBRACE { e }
  | ELSE IF LPAREN c = expr RPAREN LBRACE t = stmts RBRACE p = else_part
    { [{ desc = If(c, t, p); loc = $symbolstartpos }] }
  | (* empty *) { [] }

match_arms:
  | /* empty */ { [] }
  | match_arm match_arms { $1 :: $2 }

match_arm:
  | v = variant_ref COLONCOLON c = IDENT DARROW LBRACE b = arm_body RBRACE
    { ArmVariant (v, c, None, b) }
  | v = variant_ref COLONCOLON c = IDENT LPAREN mutable_ = mut_flag binding = IDENT RPAREN DARROW LBRACE b = arm_body RBRACE
    { ArmVariant (v, c, Some (PayloadBind (binding, mutable_)), b) }
  | v = variant_ref COLONCOLON c = IDENT LPAREN UNDERSCORE RPAREN DARROW LBRACE b = arm_body RBRACE
    { ArmVariant (v, c, Some PayloadIgnore, b) }
  | UNDERSCORE DARROW LBRACE arm_body RBRACE
    { ArmWild $4 }
  | word = IDENT DARROW LBRACE body = arm_body RBRACE
    (* GitHub issue #608: `miss` is the no-variant arm of a checked
       integer-to-enum match. It is a contextual word, not a keyword, so
       no existing identifier named `miss` breaks. *)
    { if word <> "miss" then
        raise (Types.TypeError ($symbolstartpos, Printf.sprintf
          "unexpected match arm pattern '%s' (did you mean 'miss', the no-variant arm of `match n as Enum`?)"
          word));
      ArmMiss body }
  | ns = match_int_lits DARROW LBRACE body = arm_body RBRACE
    (* N => { ... }, or N1 | N2 | ... => { ... } -- one or more
       pipe-separated literal-integer patterns sharing one body (GitHub
       issue #156: OCaml-/Rust-style pattern alternation, so several
       syscall numbers etc. can share a handler without duplicating its
       body). This grammar position is a pattern, not `expr`, so `|`
       here never contends with `expr`'s own PIPE-as-bitwise-or rule
       below. *)
    { ArmIntLit (ns, body) }
  | bytes = BS_STRING DARROW LBRACE body = arm_body RBRACE
    { ArmByteSliceLit (bytes, body) }

match_int_lits:
  | n = match_int_lit { [n] }
  | n = match_int_lit PIPE rest = match_int_lits { n :: rest }

match_int_lit:
  | n = INT
    (* Exact: an arm names any value of a 64-bit base (GitHub issue #2529). *)
    { Exact_int.of_unsigned_int64 n }
  | MINUS n = INT
    (* -N -- a negative literal pattern (e.g. matching a -1 sentinel),
       mirroring the desugared-unary-minus treatment `-expr` gets in
       ordinary expression position, but resolved directly to a negative
       number here since a pattern is not a general expression. *)
    { Exact_int.(neg (of_unsigned_int64 n)) }

(* arm_body: a match/let-match arm's body -- ordinary statements
   (reusing `stmt`'s full grammar verbatim: every existing statement form
   works here exactly as it always has, INCLUDING the ones that build an
   `Assign` expr internally, e.g. `x.field = e;`) optionally capped by
   ONE trailing bare `expr` with NO trailing `;` -- the ML/Rust "a
   block's value is its last expression" convention (GitHub issue #184).
   The earlier, abandoned attempt at this exact shape hit real Menhir
   conflicts (struct-literal-vs-block, call-expr-vs-call-stmt, field-
   read-expr-vs-field-assign-stmt) because `stmt` and `expr` had disjoint,
   overlapping-prefix productions for those cases; folding assignment
   (and the old call-only statement form) into `expr` beforehand removes
   every one of those conflicts, confirmed by `dune build` reporting zero
   shift/reduce and zero reduce/reduce conflicts with this final design.
   The bare tail is wrapped as `Yield e`; validate_arm_bodies (above)
   confirms it (or a diverging Return/Break/Continue) is present. *)
arm_body:
  | /* empty */ { [] }
  | e = expr { [ { desc = Yield e; loc = $symbolstartpos } ] }
  | s = attr_stmt rest = arm_body { s :: rest }

expr:
  | e1 = expr ASSIGN e2 = expr %prec ASSIGN
    (* GitHub issue #184: assignment as a genuine expr, LHS unrestricted
       at the grammar level -- type_inf.ml's infer_expr dispatches on
       lhs.desc (Var/FieldGet/Index/Deref; anything else is a clear "not
       an assignable expression" TypeError), matching how Rust's own
       parser accepts a syntactically-any-expr LHS and rejects it
       semantically in a later pass. `expr`'s own existing FieldGet/
       Index/Deref productions already cover every LHS shape the 6 old
       dedicated `stmt`-only Assign/AssignIndex/AssignDeref(x2)/
       AssignField(x2) productions used to (`x`, `arr[i]`, `*p`,
       `*(expr)`, `x.field`, `arr[i].field`) -- this ONE production
       subsumes all of them, which is what removes the grammar-level
       ambiguity a match/let-match arm's tail-expr sugar (arm_body,
       below) used to hit: `expr` and `stmt` no longer have separate,
       overlapping-prefix productions competing for the same tokens. *)
    { { desc = Assign (e1, e2); loc = $symbolstartpos } }
  | e1 = expr op = compound_op e2 = expr %prec ASSIGN
    (* `x += e` sugar for `x = x + e` -- e1 is reused as BOTH the read
       (inside the synthesized BinOp) and the write target (via Assign's
       own LHS-shape dispatch), matching how the pre-#184 dedicated
       compound-op productions already reused the same idx/base
       sub-expression twice (once for the read, once for the store
       address) -- unchanged evaluation-order behavior, just reached via
       a single general production instead of 6 duplicated, LHS-shape-
       specific ones. *)
    { { desc = Assign (e1, { desc = BinOp (op, e1, e2); loc = $symbolstartpos });
        loc = $symbolstartpos } }
  | expr OR      expr  { { desc = BinOp (Or,   $1, $3); loc = $symbolstartpos } }
  | expr DAMP    expr  { { desc = BinOp (And,  $1, $3); loc = $symbolstartpos } }
  | expr PIPE    expr  { make_binop $symbolstartpos Bor  $1 $3 }
  | expr HAT     expr  { make_binop $symbolstartpos Bxor $1 $3 }
  | expr AMP     expr  { make_binop $symbolstartpos Band $1 $3 }
  | expr SHR     expr  { { desc = BinOp (Shr,  $1, $3); loc = $symbolstartpos } }
  | expr SHL     expr  { { desc = BinOp (Shl,  $1, $3); loc = $symbolstartpos } }
  | expr PLUS    expr  { { desc = BinOp (Add,  $1, $3); loc = $symbolstartpos } }
  | expr MINUS   expr  { { desc = BinOp (Sub,  $1, $3); loc = $symbolstartpos } }
  | expr TIMES   expr  { { desc = BinOp (Mul,  $1, $3); loc = $symbolstartpos } }
  | expr DIV     expr  { { desc = BinOp (Div,  $1, $3); loc = $symbolstartpos } }
  | expr PERCENT expr  { { desc = BinOp (Mod,  $1, $3); loc = $symbolstartpos } }
  | expr LT expr   { make_binop $symbolstartpos Lt $1 $3 }
  | expr GT expr   { make_binop $symbolstartpos Gt $1 $3 }
  | expr LE expr   { make_binop $symbolstartpos Le $1 $3 }
  | expr GE expr   { make_binop $symbolstartpos Ge $1 $3 }
  | expr EQ expr   { make_binop $symbolstartpos Eq $1 $3 }
  | expr NE expr   { make_binop $symbolstartpos Ne $1 $3 }
  | TIMES e = expr %prec UNARY { { desc = Deref e;    loc = $symbolstartpos } }
  | AMP e = expr %prec UNARY { { desc = AddrOf e; loc = $symbolstartpos } }
  | TILDE e = expr %prec UNARY { { desc = Bnot e; loc = $symbolstartpos } }
  | MINUS e = expr %prec UNARY
    { { desc = BinOp (Sub, { desc = IntLit 0L; loc = $symbolstartpos }, e);
        loc = $symbolstartpos } }
  | INT    { { desc = IntLit $1;       loc = $symbolstartpos } }
  | TRUE   { { desc = BoolLit true;   loc = $symbolstartpos } }
  | FALSE  { { desc = BoolLit false;  loc = $symbolstartpos } }
  | STRING { { desc = StringLit $1;   loc = $symbolstartpos } }
  | BS_STRING { { desc = ByteSliceLit $1; loc = $symbolstartpos } }
  | VIEW name = IDENT args = view_static_args
    { { desc = ViewLit (name, args); loc = $symbolstartpos } }
  | IDENT { { desc = Var $1; loc = $symbolstartpos } }
  | IDENT LPAREN args RPAREN { { desc = Call ($1, $3); loc = $symbolstartpos } }
  | IDENT COLONCOLON IDENT
    { { desc = EnumVariant ($1, $3); loc = $symbolstartpos } }
  | namespace = IDENT COLONCOLON name = IDENT LPAREN values = args RPAREN
    { if namespace = Language_words.builtin_namespace then begin
        if not (Language_words.is_compiler_builtin name) then
          raise (Types.TypeError ($symbolstartpos,
            Printf.sprintf "unknown compiler builtin '%s' in namespace '%s'"
              name namespace));
        Hashtbl.replace Ast.builtin_prefixed_calls $symbolstartpos ();
        { desc = Call (name, values); loc = $symbolstartpos }
      end else
        match values with
        | [payload] ->
            { desc = VariantCtor (namespace, name, payload); loc = $symbolstartpos }
        | _ ->
            raise (Types.TypeError ($symbolstartpos,
              Printf.sprintf
                "variant constructor '%s::%s' expects exactly one payload"
                namespace name)) }
  | SIZEOF LPAREN t = type_expr RPAREN
    { { desc = SizeOf t; loc = $symbolstartpos } }
  (* Expression position only, deliberately -- see SPEC.md. An array-size
     `alignof` would have to be answered by Type_layout at parse time,
     which is the one layout path nothing cross-checks against the real
     DataLayout, and alignment is exactly where those two currently
     disagree. *)
  | ALIGNOF LPAREN t = type_expr RPAREN
    { { desc = AlignOf t; loc = $symbolstartpos } }
  | CONTAINS_STABLE_OWNER LPAREN t = type_expr RPAREN
    { { desc = ContainsStableOwner t; loc = $symbolstartpos } }
  | OFFSETOF LPAREN t = type_expr COMMA field = IDENT RPAREN
    { { desc = OffsetOf (t, field); loc = $symbolstartpos } }
  | EMBED_FILE LPAREN path = STRING RPAREN
    { { desc = EmbedFile path; loc = $symbolstartpos } }
  | LPAREN e = expr RPAREN { Ast.mark_parenthesized e }
  | LPAREN e1 = expr COMMA e2 = expr es = rest_args RPAREN
    (* (e1, e2, ...) -- tuple literal, 2+ components (OWNERSHIP_KERNEL.md
       5.9, GitHub issue #120). Same "mandatory second element" shape as
       the tuple-type rule above, for the same reason (rest_args's own
       leading COMMA, reused as-is for elements after e2). Unambiguous
       with the grouping-parens rule just above: that one has no comma. *)
    { { desc = TupleLit (e1 :: e2 :: es); loc = $symbolstartpos } }
  | e = expr AS t = type_expr
    { (match e.desc with
       | BinOp (Sub, { desc = IntLit 0L; _ }, _) -> ()  (* unary minus *)
       | BinOp ((Add | Sub | Mul | Div | Mod | Shl | Shr), _, _)
         when not (Ast.is_parenthesized e) ->
           Hashtbl.replace Ast.unparenthesized_cast_operands e.loc ()
       | _ -> ());
      { desc = Cast (t, e); loc = $symbolstartpos } }
  | b = expr LBRACKET idx = expr RBRACKET
    (* base[i] -- preserved as Index node; codegen emits bounds check for
       [T;N] arrays. GitHub issue #217: base is any expr syntactically
       (so `s.field[i]` parses directly, matching `s.field` itself being
       an ordinary expr via the DOT rule below) -- type_inf.ml restricts
       which shapes are actually legal as an Index base. *)
    { { desc = Index (b, idx); loc = $symbolstartpos } }
  | b = expr LBRACKET lo = expr DOTDOTLT hi = expr RBRACKET
    (* base[lo..<hi] -- subslice (constant bounds, proven) or slice-from-pointer (unchecked) *)
    { { desc = SliceOf (b, lo, hi); loc = $symbolstartpos } }
  | UNSAFE LBRACE e = expr RBRACE
    (* unsafe { e } -- visibility marker permitting unchecked-assertion constructs in e *)
    { { desc = Unsafe e; loc = $symbolstartpos } }
  | e = expr DOT fname = IDENT
    (* e.field -- struct field read; works for both Struct and *Struct *)
    { { desc = FieldGet (e, fname); loc = $symbolstartpos } }
  | LBRACE fs = args RBRACE
    (* { e, e, ... } -- positional struct literal; requires a type annotation *)
    { { desc = StructLit fs; loc = $symbolstartpos } }

args:
  | /* empty */ { [] }
  | expr rest_args { $1 :: $2 }

rest_args:
  | /* empty */ { [] }
  | COMMA expr rest_args { $2 :: $3 }

ident_rest:
  | /* empty */ { [] }
  | COMMA id = IDENT ids = ident_rest { id :: ids }

owned_stride:
  | n = INT { { desc = IntLit n; loc = $startpos } }
  | c = IDENT { { desc = Var c; loc = $startpos } }

let_rhs:
  | /* empty */ { (None, None) }
  | COLON type_expr { (Some $2, None) }
  | COLON type_expr ASSIGN expr { (Some $2, Some $4) }
  | ASSIGN expr { (None, Some $2) }

(* base_type_expr: type expression that does not start with {. Used for the legacy ret_type_opt form (`fn f() int`).
   TypeRefined is excluded here because { would conflict with the function body's LBRACE. *)
base_type_expr:
  | VOID_TYPE { TypeVoid }
  | BOOL_TYPE { TypeBool }
  | I8_TYPE   { TypeI8  } | I16_TYPE { TypeI16 } | I32_TYPE { TypeI32 } | I64_TYPE { TypeI64 }
  | U8_TYPE   { TypeU8  } | U16_TYPE { TypeU16 } | U32_TYPE { TypeU32 } | U64_TYPE { TypeU64 }
  | U16BE_TYPE { TypeU16Be }
  | U32BE_TYPE { TypeU32Be }
  | SRCLOC_TYPE { TypeSrcLoc }
  | ISIZE_TYPE { TypeIsize }
  | USIZE_TYPE { TypeUsize }
  | TYPE       { TypeKind }
  | MULTIPLE LPAREN n = alignment_int RPAREN USIZE_TYPE
    { if n <= 0 || n land (n - 1) <> 0 then
        raise (Types.TypeError ($symbolstartpos,
          "multiple(N) requires a positive power-of-two divisor"));
      TypeMultiple (n, TypeUsize) }
    (* GitHub issue #207: the pseudo-type of a compile-time type value,
       e.g. `fn freelist_init(T: type, ...)`. No runtime representation. *)
  | IO         type_expr { lift_singleton (fun t -> TypeIo t) $2 }
  | TIMES      type_expr { lift_singleton (fun t -> TypePtr t) $2 }
  | TIMES ALIGN LPAREN n = alignment_value RPAREN t = type_expr
    { lift_singleton (fun t -> TypeAlignedPtr (n, t)) t }
  | LBRACKET t = type_expr SEMI n = array_size RBRACKET
    { match n with
      | Ast.ASLit k -> TypeArray (t, k)
      | sym -> TypeArraySym (t, sym) }
      (* sym is only reachable when the name is a registered generic
         struct value-parameter somewhere in the file (Generic_scope.mem);
         everywhere else array_size's IDENT case already rejects an
         unresolved name at parse time. *)
  | LBRACKET RBRACKET t = type_expr { TypeSlice (t, 0, Ast.SliceWritable) }
    (* []T -- slice with no compile-time minimum length *)
  | LBRACKET RBRACKET CONST t = type_expr { TypeSlice (t, 0, Ast.SliceReadonly) }
    (* []const T -- readonly slice (GitHub issue #724) *)
  | LBRACKET CONST t = type_expr SEMI n = array_size DOTDOT RBRACKET
    { match n with
      | Ast.ASLit k -> TypeSlice (t, k, Ast.SliceReadonly)
      | _ -> raise (Types.TypeError ($startpos,
          "a readonly slice minimum must be a literal")) }
  | LBRACKET t = type_expr SEMI n = array_size DOTDOT RBRACKET
    { match n with
      | Ast.ASLit k -> TypeSlice (t, k, Ast.SliceWritable)
      | sym -> TypeSliceSym (t, sym) }
      (* sym is only reachable when the name is a registered generic
         struct value-parameter somewhere in the file, mirroring
         TypeArraySym's own comment at the array production just above. *)
    (* [T; N..] -- slice whose runtime length is at least N *)
  | row_unsafe = unsafe_flag FN row_effects = effects_opt LPAREN ps = fn_type_params RPAREN ARROW ret = type_expr
    { TypeFn (ps, ret, { row_unsafe; row_effects }) }
  | row_unsafe = unsafe_flag FN row_effects = effects_opt LPAREN ps = fn_type_params RPAREN
    { TypeFn (ps, TypeVoid, { row_unsafe; row_effects }) }
  | LPAREN t1 = type_expr COMMA t2 = type_expr ts = fn_type_params_rest RPAREN
    (* (T1, T2, ...) -- tuple type, 2+ components (OWNERSHIP_KERNEL.md 5.9,
       GitHub issue #120). The mandatory t2 both enforces "at least 2
       components" at the grammar level and avoids double-consuming a
       comma against fn_type_params_rest's own leading COMMA (that rest
       nonterminal is "(COMMA type_expr)*", reused as-is for any further
       components after t2). Unambiguous with a plain parenthesized type
       (no such grouping form exists in base_type_expr today) since a
       COMMA is required. *)
    { TypeTuple (t1 :: t2 :: ts) }
  | name = IDENT LBRACKET args = separated_nonempty_list(COMMA, index_static_arg) RBRACKET
    { TypeIndexed (name, args) }
  | name = IDENT LPAREN ts = separated_nonempty_list(COMMA, generic_arg) RPAREN
    LBRACKET args = separated_nonempty_list(COMMA, index_static_arg) RBRACKET
    (* `region(Node)[b, n]`: a built-in instantiated for an element type and
       carrying static indices (#672). One type argument only. *)
    { match ts with
      | [ t ] ->
          let mangled = mangle_builtin_instance $symbolstartpos name t in
          if name = "region" || name = "places" || name = "slots" then
            TypeIndexed (mangled, region_indices $symbolstartpos args)
          else TypeIndexed (mangled, args)
      | _ -> raise (Types.TypeError ($symbolstartpos,
               "a built-in instance takes one type argument")) }
  | name = IDENT LPAREN args = separated_nonempty_list(COMMA, generic_arg) RPAREN
    %prec BRACKET_ELSEWHERE
    { match name, args with
      | ("RegionHandle" | "RegionPool" | "IoHandle" | "RegionTyped"
        | "RegionHeld"), [ t ] ->
          (* A built-in instance with no static indices (#672). *)
          TypeNamed (mangle_builtin_instance $symbolstartpos name t)
      | _ -> TypeGenericInst (name, args) }
    (* GitHub issue #207: Name(T1, T2, ...) -- a generic struct/variant
       instantiated with concrete type arguments, e.g. `Freelist(Page)`.
       Unambiguous against the bare `IDENT -> TypeNamed` rule below (one
       token of lookahead: LPAREN or not) and, deliberately, against the
       TypeIndexed bracket rule just above -- parens for type parameters
       (need monomorphization), brackets stay reserved for today's erased
       *value*-identity static arguments (checker-only, zero runtime
       cost). Keeping these two visually distinct was an explicit design
       goal, not an accident. *)
  | IDENT %prec BRACKET_ELSEWHERE { TypeNamed $1 }
  | n = INT { TypeIntLit (narrow_int64 $symbolstartpos "generic value argument" n) }
    (* Const generics follow-up to GitHub issue #207: a bare integer as a
       TypeGenericInst value argument, e.g. the `3` in `Freelist(usize,
       3)`. Legal syntactically anywhere a type_expr is (INT starts no
       other base_type_expr alternative, so no conflict), but semantically
       meaningful only as a generic value-argument -- Monomorphize.run
       rejects it anywhere else. *)

(* `Box(SECRET)` is replaced by its instance before the checker sees the name,
   so a name that can be a constant is noted here for the check of private
   constants (GitHub issue #2202). A type name is noted too, and matches none. *)
generic_arg:
  | t = type_expr
    { (match t with
       | TypeNamed n when Const_env.mem n
                          || not (Generic_scope.mem n || Generic_scope.mem_type n) ->
           Module_scope.note_const_ref n $symbolstartpos
       | _ -> ());
      t }

static_arg:
  (* GitHub issue #2519: the name of a constant means its value, as in an
     array size. The checker refuses the name of a constant declared later. *)
  | name = IDENT
    { match Const_env.find_exact name with
      | Some value when not (Generic_scope.mem name) ->
          Module_scope.note_const_ref name $symbolstartpos;
          (match Const_env.static_value name value with
           | Ok n -> StaticInt n
           | Error why -> raise (Types.TypeError ($symbolstartpos, why)))
      | Some _ | None -> StaticName name }
  | AMP name = IDENT { StaticGlobal (name, $symbolstartpos) }
  | n = INT { StaticInt (narrow_int64 $symbolstartpos "static integer" n) }
  | enum_name = IDENT COLONCOLON case_name = IDENT
    { StaticEnum (enum_name, case_name) }

(* Inside an index list a static argument may be a sum or difference of
   names and integers (`Region[b + n, l - n]`). Only there: after `@` a
   static argument stays a single atom, so `usize @ a + b` keeps parsing as
   it always has. *)
index_static_arg:
  | a = index_static_term { a }
  | a = index_static_arg PLUS b = index_static_term { StaticAdd (a, b) }
  | a = index_static_arg MINUS b = index_static_term { StaticSub (a, b) }

(* `*` binds tighter than `+` and `-`, as in an expression (GitHub issue
   #2308). *)
index_static_term:
  | a = static_arg { a }
  | a = index_static_term TIMES b = static_arg { StaticMul (a, b) }

(* A variant named in a match arm. `Name(T)` names the instantiation of a
   built-in variant for element type T, e.g. `RegionSplit(Node)` (#672);
   it is spelled as the mangled name the compiler generates. *)
variant_ref:
  | name = IDENT { name }
  | name = IDENT LPAREN t = type_expr RPAREN
    { mangle_builtin_instance $symbolstartpos name t }

view_static_args:
  | /* empty */ %prec BRACKET_ELSEWHERE { [] }
  | LBRACKET args = separated_nonempty_list(COMMA, index_static_arg) RBRACKET { args }

(* Array size: a compile-time integer constant expression -- a literal, the
   name of an earlier `const NAME: T = N;`, or +/-/*// arithmetic combining those (parentheses allowed for
   grouping), e.g. `[u8; QNUM * RX_BUF_SIZE]` or `[u8; ETH_RX_DESC_COUNT *
   ETH_DESC_SIZE]`. Evaluated directly during parsing into a plain int, the
   same as the single-literal/single-name forms already were -- this only
   widens what counts as a "compile-time integer constant expression" here
   from one token to a small formula, so an array size never has to be a
   hand-computed literal that can silently drift from the constants it was
   computed from (see CLAUDE.md's "Global Constant Folding" section for the
   same drift concern on the *value* side of a global let). No forward
   references: a referenced name must already be in Const_env's table (its
   `const` appeared earlier in the concatenated source). *)
(* Returns Ast.array_size_expr, not a plain int: inside a generic struct's
   own field list, a name may refer to one of ITS OWN not-yet-bound value
   parameters (Generic_scope), which cannot resolve to a literal until
   monomorphization. Every arithmetic action eagerly collapses to ASLit
   when both operands are already ASLit, so ordinary (non-generic) code's
   behavior is byte-for-byte identical to before this widening -- only
   building a symbolic ASAdd/ASSub/ASMul/ASDiv node when a Generic_scope
   name is actually involved. Const generics follow-up to GitHub issue
   #207. *)
array_size:
  | n = const_size { native_size $symbolstartpos n }

const_size:
  | n = INT   { Number n }
  | name = IDENT
    { match Const_env.find_exact name with
      | Some n -> Module_scope.note_const_ref name $symbolstartpos; Const_env.note_wrapped_name $symbolstartpos name; Known n
      | None ->
          if Generic_scope.mem name then Symbolic (Ast.ASParam name)
          else raise (Types.TypeError ($symbolstartpos,
            Printf.sprintf
              "array size '%s' is not a known compile-time integer constant \
               (declare it earlier as `const %s: T = N;`)"
              name name)) }
  | SIZEOF LPAREN t = type_expr RPAREN
    (* Eager whenever it can be: for a concrete type the layout is already
       known here, and folding to a number keeps every downstream pass
       seeing a plain integer, exactly as before. A type mentioning the
       enclosing generic's own type parameter has no layout until
       Monomorphize.run binds it, so that case -- and only that case --
       defers to a symbolic ASSizeof, the type-parameter counterpart of
       the ASParam the IDENT case above produces for value parameters. *)
    { if Generic_scope.mentions_type_param t then Symbolic (Ast.ASSizeof t)
      else Known (Exact_int.of_int (Type_layout.fold_parser_sizeof $symbolstartpos t)) }
  | LPAREN n = const_size RPAREN { n }
  | a = const_size PLUS  b = const_size
    { size_step $symbolstartpos Exact_int.add (fun a b -> Ast.ASAdd (a, b)) a b }
  | a = const_size MINUS b = const_size
    { let v = size_step $symbolstartpos Exact_int.sub (fun a b -> Ast.ASSub (a, b)) a b in
      (match v with
       | Known { sign = Exact_int.Negative; _ } -> Const_env.note_negative_fold $symbolstartpos
       | _ -> ());
      v }
  | a = const_size TIMES b = const_size
    { size_step $symbolstartpos Exact_int.mul (fun a b -> Ast.ASMul (a, b)) a b }
  | a = const_size DIV   b = const_size
    { size_step $symbolstartpos Exact_int.div (fun a b -> Ast.ASDiv (a, b)) a b }

(* GitHub issue #1581 follow-up: every align(N) (struct, variable and
   pointer forms share this rule) needs N a power of two, as SPEC.md says.
   multiple(N) reads the raw value and words its own error. *)
alignment_value:
  | n = alignment_int { power_of_two_alignment $symbolstartpos n }

alignment_int:
  | n = INT { narrow_int64 $symbolstartpos "alignment" n }
  | name = IDENT
    { match Const_env.find name with
      | Some n -> Module_scope.note_const_ref name $symbolstartpos; n
      | None ->
          raise (Types.TypeError ($symbolstartpos,
            Printf.sprintf
              "alignment '%s' is not a known compile-time integer constant"
              name)) }

(* type_expr: base_type_expr + TypeRefined. Used in unambiguous positions such as after : or -> *)
type_expr:
  | base_type_expr %prec TYPE_BASE { $1 }
  | t = base_type_expr AT n = static_arg { TypeSingleton (t, n) }
  | BORROW MUT t = type_expr { TypeBorrowMut t }
  | BORROW t = type_expr { TypeBorrow t }
  | BORROW_INIT t = type_expr { Init_state.mark (TypeBorrow t) Init_state.Init }
  | BORROW_UNINIT t = type_expr { Init_state.mark (TypeBorrow t) Init_state.Uninit }
  | SINK t = type_expr { TypeSink t }
  | AMP MUT t = type_expr { lift_singleton (fun t -> TypeRefMut t) t }
  | AMP t = type_expr { lift_singleton (fun t -> TypeRef t) t }
  | EXISTS name = IDENT COLON sort = static_sort_expr DOT body = type_expr
    { TypeExists (name, sort, body) }
  | LBRACE lo = refined_bound DOTDOTLT hi = refined_bound RBRACE
    { (* Reserved for future contextual base inference. Until the AST and
         signature inference can represent an unresolved refinement base,
         require the programmer to state it instead of retaining the old,
         implicit i32 default. Do not infer the smallest fitting type: that
         would make an innocent range edit silently change ABI width. *)
      raise (Types.TypeError ($symbolstartpos,
        Printf.sprintf
          "refined type {%d..<%d} requires an explicit base; write \
           {%d..<%d as i32} (or another integer base)"
          lo hi lo hi)) }
  | LBRACE lo = refined_bound DOTDOTLT hi_n = refined_bound_named AS base = int_base_type_expr RBRACE %prec TYPE_BASE
    { (* Explicit-base {lo..<hi as base} surface syntax: lets a programmer
         write a refined type whose LLVM representation genuinely is
         `base` (i8/i16/i32/i64/u8/u16/u32/u64/isize/usize), rather than only
         ever getting a non-i32 base indirectly through the compiler's
         own range-propagation machinery (Add/Sub/Mul/Band/Mod/min/max/
         narrowing -- see CLAUDE.md's "Refinement Numerical Type"
         section). Needed for a {lo..<hi}-typed FUNCTION PARAMETER: the
         same-base subslice rule requires an argument passed into it to
         unify EXACTLY (bounds and base) against the declared parameter
         type, so as long as {lo..<hi} could only ever spell base=i32,
         any local variable feeding such a parameter -- and everything
         entangled in that same-base proof alongside it -- was forced to
         stay i32 too, even when every one of those values was naturally
         narrower on the wire (see CLAUDE.md's protocol examples for the
         concrete case this unblocks). *)
      let (hi, hi_name) = hi_n in
      let lo64 = Int64.of_int lo and hi64 = Int64.of_int hi in
      check_refined_base_range $symbolstartpos lo64 hi64 base;
      TypeRefined (lo, hi, base, hi_name) }
  | LBRACE lo = refined_bound DOTDOTLT hi_n = refined_bound_named AS base = int_base_type_expr RBRACE
      AT n = static_arg
    { let (hi, hi_name) = hi_n in
      let lo64 = Int64.of_int lo and hi64 = Int64.of_int hi in
      check_refined_base_range $symbolstartpos lo64 hi64 base;
      TypeSingleton
        (TypeRefined (lo, hi, base, hi_name), n) }

(* GitHub issue #1682: an upper bound written as a bare constant name keeps
   that name in the AST (TypeRefined's fourth field), so a lint can ask
   whether a value is bounded by, say, KERNEL_MAX_CORES rather than by an
   integer that merely equals it today. Any other bound shape records None. *)
refined_bound_named:
  | name = IDENT
    { (native_value $symbolstartpos "refined type bound"
         (refined_const_bound $symbolstartpos name), Some name) }
  | v = bound_value_nonname
    { (native_value $symbolstartpos "refined type bound" v, None) }

refined_bound:
  | v = bound_value { native_value $symbolstartpos "refined type bound" v }

bound_value:
  | name = IDENT { refined_const_bound $symbolstartpos name }
  | v = bound_value_nonname { v }

bound_value_nonname:
  | n = INT { Exact_int.of_unsigned_int64 n }
  | SIZEOF LPAREN t = type_expr RPAREN
    { Exact_int.of_int (Type_layout.fold_parser_sizeof $symbolstartpos t) }
  | LPAREN v = bound_value RPAREN { v }
  | a = bound_value PLUS  b = bound_value
    { exact_step $symbolstartpos "refined type bound" Exact_int.add a b }
  | a = bound_value MINUS b = bound_value
    { exact_step $symbolstartpos "refined type bound" Exact_int.sub a b }
  | a = bound_value TIMES b = bound_value
    { exact_step $symbolstartpos "refined type bound" Exact_int.mul a b }
  | a = bound_value DIV   b = bound_value
    { exact_step $symbolstartpos "refined type bound" Exact_int.div a b }

(* Restricted to the primitive integer types {lo..<hi as base} is allowed
   to name -- matches the "by convention" restriction on TRefinedInt's own
   base documented in lib/types.ml (pointers/arrays/structs/etc. make no
   sense as a refined integer's representation). *)
int_base_type_expr:
  | I8_TYPE    { TypeI8 }
  | I16_TYPE   { TypeI16 }
  | I32_TYPE   { TypeI32 }
  | I64_TYPE   { TypeI64 }
  | U8_TYPE    { TypeU8 }
  | U16_TYPE   { TypeU16 }
  | U16BE_TYPE { TypeU16Be }
  | U32_TYPE   { TypeU32 }
  | U32BE_TYPE { TypeU32Be }
  | SRCLOC_TYPE { TypeSrcLoc }
  | U64_TYPE   { TypeU64 }
  | ISIZE_TYPE { TypeIsize }
  | USIZE_TYPE { TypeUsize }

(* Static indices are addresses, primitive integers, or values of a closed
   enum. `addr` and enum names both parse as IDENT; the checker distinguishes
   the builtin sort and verifies exhaustive enums without making parsing
   declaration-order-dependent. *)
static_sort_expr:
  | int_base_type_expr { $1 }
  | name = IDENT { TypeNamed name }

fn_type_params:
  | /* empty */                              { [] }
  | type_expr fn_type_params_rest            { $1 :: $2 }

fn_type_params_rest:
  | /* empty */                              { [] }
  | COMMA type_expr fn_type_params_rest      { $2 :: $3 }
