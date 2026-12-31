(* Hindley-Milner type representation with unification variables *)

type ty =
  | TBool
  | TI8  | TI16 | TI32 | TI64
  | TU8  | TU16 | TU32 | TU64
  | TU16Be  (* u16be: 16-bit value stored in big-endian (wire) byte order.
               Does not unify with TU16 -- GitHub issue #186, see Ast.TypeU16Be. *)
  | TSrcLoc (* SrcLoc, GitHub issue #1024; see Ast.TypeSrcLoc. *)
  | TU32Be  (* u32be: 32-bit big-endian; same rules as TU16Be, see Ast.TypeU32Be. *)
  | TIsize  (* pointer-sized signed integer *)
  | TUsize  (* pointer-sized unsigned integer; maps to i64 on 64-bit targets *)
  | TVoid
  | TFun of ty list * ty * Ast.fn_row * string option
    (* Parameters, result, checker-only call contract and optional
       concrete source key. The latter survives inferred aliases and static
       instantiation, but never appears in source types or generated code.
       An absent effect row is unknown; Some [] is an explicit empty one. *)
  | TVar of tv ref
  | TPtr of ty            (* *T    -- regular pointer, non-volatile *)
  | TIo  of ty            (* io T  -- volatile-qualified value type; *io T = TPtr(TIo T) *)
  | TArray of ty * int    (* array type: [T; N] *)
  | TStruct of string     (* named struct type *)
  | TView of string * static_term list
    (* Erased affine/linear permission value with checker-only indices. *)
  | TVariant of string * static_term list * ty list
    (* GitHub issue #732: the type arguments of a generic variant's
       instance, compared structurally; [] for every other variant. *)
    (* tagged runtime sum; kind is derived from payloads. The static
       argument list (GitHub issue #345) is erased, exactly like TView's
       and TIndexedStruct's -- it exists so a case payload can name the
       variant's own static parameter, and is unified positionally the
       same way those are. Empty for every variant that does not declare
       static parameters. *)
  | TExists of string * Ast.type_expr * static_term * ty
    (* Binder name, static sort, bound static term, payload schema. The
       binder is erased; a runtime owner retains its ordinary layout and an
       erased-view payload contributes no runtime field. *)
  | TIndexedStruct of string * static_term list
    (* First-class runtime struct carrying erased static indices. *)
  | TSingleton of ty * static_term
    (* Runtime value paired with an erased static name for that value. *)
  | TRefinedInt of int * int * ty
    (* {lo..<hi} -- refined int with known range; lo <= x < hi. Third field
       is the underlying primitive type this range is tied to (always one
       of TI8/TI16/TI32/TI64/TU8/TU16/TU32/TU64/TIsize/TUsize -- enforced by
       construction discipline, not the type system, same as this
       project's other "shape guaranteed by construction site, not by a
       dedicated variant" conventions, e.g. Const_env's bare-IntLit-only
       recording). Determines both the LLVM representation width (was
       unconditionally i32 before this field existed; see CLAUDE.md's
       "Refinement Numerical Type: Width/Signedness-Aware TRefinedInt"
       section) and signedness (is_unsigned reads it directly) for
       operations -- comparisons, shifts, extension direction -- performed
       on a refined value. Source annotations require the explicit
       `{lo..<hi as base}` syntax; bare `{lo..<hi}` is currently rejected.
       Range propagation preserves an already-typed operand's base (e.g.
       `u64_var & 0xff` produces a TU64-based {0..<256}), and a for-loop
       counter follows its bounds/annotation base. Array and slice indices
       therefore use TUsize-based refinements, while raw-pointer offsets use
       TIsize-based refinements. *)
  | TMultiple of int * ty
    (* Value divisibility refinement, currently only for usize. *)
  | TTuple of ty list     (* (T1, T2, ...) -- function-local product value
                             (OWNERSHIP_KERNEL.md 5.9, GitHub issue #120):
                             exists in returns/params/locals/literals only,
                             never in storage (fields/arrays/globals). Kind
                             = join of component kinds -- see type_inf. *)
  | TSlice of ty * int * Ast.slice_access
                          (* []T / [T; N..] -- fat pointer (ptr + usize len);
                             int = compile-time minimum length (0 = unknown) *)
  | TAlignedPtr of int * ty
    (* *align(N) T -- a pointer PROVABLY a multiple of N bytes (GitHub issue
       #102). The pointer analogue of TRefinedInt: N is a compile-time
       constant, never a unification variable (enforced by construction,
       same discipline as TRefinedInt's own lo/hi/base). Subtyping (see
       unify below) mirrors TRefinedInt's one-directional pattern exactly:
       *align(N) T flows freely into a plain *T (widening) or a
       *align(K) T where K divides N; a plain *T or an insufficiently
       aligned pointer flowing into a *align(N) T position is rejected. *)
  | TRef of ty            (* &T -- shared, non-arithmetic reference (GitHub
                              issue #314/#319). Structurally distinct from
                              TPtr, not a qualifier on it. Becoming a
                              plain TPtr needs a written cast in `unsafe`
                              (GitHub issue #2158), and so does the
                              reverse. *)
  | TRefMut of ty          (* &mut T -- exclusive reference: same as TRef,
                               plus field writes. Widens freely into TRef
                               (reborrow-as-shared) and into TPtr. *)

and tv =
  | Unbound of int  (* unresolved unification variable *)
  | Link    of ty   (* resolved: points to another type *)

and static_term =
  | SConst of int
  | SGlobal of string
    (* Nominal global storage identity, never instantiated as a parameter. *)
  | SEnum of string * string
    (* Nominal finite-enum state. The runtime discriminant is deliberately
       not used as its identity: A::Ready and B::Ready remain distinct even
       if both happen to lower to zero. *)
  | SParam of int * string
    (* Rigid while checking a universally quantified function body. *)
  | SVar of static_var ref
  | SAdd of static_term * static_term
  | SSub of static_term * static_term
  | SMul of static_term * static_term
    (* Polynomial arithmetic over integer statics (Ast.StaticAdd/Sub/Mul).
       Compared by polynomial normal form in unify_static, never
       structurally. *)

and static_var =
  | SUnbound of int
  | SLink of static_term

(* -- Unification variables ------------------------------------------------- *)

exception TypeError of Ast.loc * string

(* GitHub issue #327 Stage 1: raised by Type_inf.infer_program once, after
   Pass 3 (function-body inference) has attempted EVERY function rather
   than aborting at the first failure, so a single compilation can report
   every independently-broken function in one run instead of one per
   edit-rebuild cycle. Always non-empty; callers should treat it the same
   way they treat a single TypeError, just report every entry instead of
   one. *)
exception MultiTypeError of (Ast.loc * string) list

(* Run [f] for the construct at [loc]. A rule that knows no location raises at
   Lexing.dummy_pos; the innermost construct around it gives one, so the message
   names a line (GitHub issues #1873, #2461). *)
let at loc f =
  try f () with
  | TypeError (pos, message)
    when Ast.source_file_of_loc pos = "" && Ast.source_file_of_loc loc <> "" ->
      raise (TypeError (loc, message))

let next_id = ref 0
let next_static_id = ref 0

let fresh () =
  incr next_id;
  TVar (ref (Unbound !next_id))

let fresh_static () =
  incr next_static_id;
  SVar (ref (SUnbound !next_static_id))

let rigid_static name =
  incr next_static_id;
  SParam (!next_static_id, name)

(* GitHub issue #266: the OLD "__value%d" name is an internal counter with
   no source-level meaning -- static_to_string prints an SParam's own name
   verbatim, so a "static value mismatch" error naming one of these leaked
   the raw counter straight into user-facing output (e.g. "static value
   mismatch: __value136 vs desc"), found porting kernel/drivers/net/
   virtio_net.tkb: an intermediate `let idx: {0..<8 as usize} = reply.index;`
   binding loses reply.index's own `@ desc` tie, and the fresh identity
   minted for `idx` here is what a later mismatch actually names. This
   message is deliberately generic (not a proposal to redesign static-value
   unification, just its diagnostic text for this one failure mode) --
   fresh_named_rigid_static below gives the one call site that already
   knows a source name (an immutable Var whose own identity was never
   established) a much more specific version of it. *)
let fresh_rigid_static () =
  incr next_static_id;
  SParam (!next_static_id, "an anonymous compile-time value")

(* Same as fresh_rigid_static, but for the one call site that already has
   the source-level variable name in hand -- names the actual construct
   responsible instead of falling back to the fully generic message. *)
let fresh_named_rigid_static name =
  incr next_static_id;
  SParam (!next_static_id, Printf.sprintf
    "an anonymous compile-time value (from '%s' -- possibly an \
     intermediate `let` binding that lost its own static identity)" name)

type static_scope = (string, static_term) Hashtbl.t

let create_static_scope () : static_scope = Hashtbl.create 8
let bind_static (scope : static_scope) name term = Hashtbl.replace scope name term

let static_in_scope (scope : static_scope) name =
  match Hashtbl.find_opt scope name with
  | Some t -> t
  | None ->
      let t = rigid_static name in
      Hashtbl.add scope name t;
      t

let rec static_repr = function
  | SVar ({ contents = SLink t } as r) ->
      let t' = static_repr t in
      r := SLink t';
      t'
  | t -> t

(* GitHub issue #986 slice 2: where the static identity being decided was
   asked for, for its obligation's site line (Type_inf.unify_at sets it). *)
let static_obligation_loc = ref Lexing.dummy_pos

(* Concrete function values retain their source across aliases and static
   instantiation. Their inferred transitive effects are available only after
   inference; save each explicit destination for that final check. *)
let function_effect_obligations :
    (Lexing.position * string option * string list * string option * string list * bool) list ref = ref []

let rec static_to_string t =
  match static_repr t with
  | SConst n -> string_of_int n
  | SGlobal name -> "&" ^ name
  | SEnum (name, case) -> Printf.sprintf "%s::%s" name case
  | SParam (_, name) -> name
  | SVar { contents = SUnbound id } -> Printf.sprintf "__static%d" id
  | SVar { contents = SLink _ } -> assert false
  | SAdd (a, b) -> Printf.sprintf "%s + %s" (static_to_string a) (static_operand b)
  | SSub (a, b) -> Printf.sprintf "%s - %s" (static_to_string a) (static_operand b)
  | SMul (a, b) -> Printf.sprintf "%s * %s" (static_operand a) (static_operand b)

and static_operand t =
  match static_repr t with
  | SAdd _ | SSub _ | SMul _ -> "(" ^ static_to_string t ^ ")"
  | _ -> static_to_string t

(* For a refusal: a number that the program wrote as a constant also shows the
   constant's name (GitHub issue #2519). *)
let static_named t = match static_repr t with
  | SConst n -> Const_env.static_text n
  | (SGlobal _ | SEnum _ | SParam _ | SVar _ | SAdd _ | SSub _ | SMul _) as t ->
      static_to_string t

(* Follow Link chains, applying path compression *)
let rec repr = function
  | TVar ({ contents = Link t } as r) ->
      let t' = repr t in r := Link t'; t'
  | t -> t

(* GitHub issue #239 companion to of_ast_in_scope's Ast.type_expr-level
   check: guards the `ty`-level minting sites (array decay, address-of)
   where a *T is constructed directly from an already-resolved `ty`
   rather than from an Ast.type_expr annotation, so of_ast_in_scope's
   check alone would not see it. Same io-qualifier-stripping rule. *)
let rec is_ty_pointer_shaped t =
  match repr t with
  | TPtr _ | TAlignedPtr _ -> true
  | TIo t -> is_ty_pointer_shaped t
  | _ -> false

let rec to_string t =
  match repr t with
  | TBool -> "bool"
  | TI8   -> "i8"  | TI16 -> "i16" | TI32 -> "i32" | TI64 -> "i64"
  | TU8   -> "u8"  | TU16 -> "u16" | TU32 -> "u32" | TU64 -> "u64"
  | TU16Be -> "u16be"
  | TU32Be -> "u32be"
  | TSrcLoc -> "SrcLoc"
  | TIsize -> "isize"
  | TUsize -> "usize"
  | TVoid -> "void"
  | TPtr t -> Printf.sprintf "*%s" (to_string t)   (* *io T prints as "*io T" via TPtr(TIo T) *)
  | TIo  t -> Printf.sprintf "io %s" (to_string t)
  | TArray (t, n) -> Printf.sprintf "[%s; %d]" (to_string t) n
  | TSlice (t, 0, Ast.SliceWritable) -> Printf.sprintf "[]%s" (to_string t)
  | TSlice (t, n, Ast.SliceWritable) -> Printf.sprintf "[%s; %d..]" (to_string t) n
  | TSlice (t, 0, Ast.SliceReadonly) -> Printf.sprintf "[]const %s" (to_string t)
  | TSlice (t, n, Ast.SliceReadonly) ->
      Printf.sprintf "[const %s; %d..]" (to_string t) n
  | TAlignedPtr (n, t) -> Printf.sprintf "*align(%d) %s" n (to_string t)
  | TRef t -> Printf.sprintf "&%s" (to_string t)
  | TRefMut t -> Printf.sprintf "&mut %s" (to_string t)
  | TFun (ps, r, row, _) ->
      let suffix = match row.row_effects with
        | None -> ""
        | Some es -> Printf.sprintf " !{%s}" (String.concat ", " es)
      in
      Printf.sprintf "%s(%s) -> %s%s" (if row.row_unsafe then "unsafe fn" else "")
        (String.concat ", " (List.map to_string ps)) (to_string r) suffix
  | TStruct s -> s
  | TView (s, []) -> Printf.sprintf "view %s" s
  | TView (s, args) ->
      Printf.sprintf "view %s[%s]" s
        (String.concat ", " (List.map static_to_string args))
  | TVariant (s, args, targs) ->
      let targs_text = match targs with
        | [] -> ""
        | ts -> Printf.sprintf "(%s)" (String.concat ", " (List.map to_string ts)) in
      let args_text = match args with
        | [] -> ""
        | args -> Printf.sprintf "[%s]" (String.concat ", " (List.map static_to_string args)) in
      Printf.sprintf "variant %s%s%s" s targs_text args_text
  | TExists (name, sort, _, body) ->
      Printf.sprintf "exists %s: %s. %s" name
        (Ast.show_type_expr sort) (to_string body)
  | TIndexedStruct (s, args) ->
      Printf.sprintf "%s[%s]" s
        (String.concat ", " (List.map static_to_string args))
  | TSingleton (base, n) ->
      Printf.sprintf "%s @ %s" (to_string base) (static_to_string n)
  | TTuple ts ->
      Printf.sprintf "(%s)" (String.concat ", " (List.map to_string ts))
  | TRefinedInt (lo, hi, _) -> Printf.sprintf "{%d..<%d}" lo hi
  | TMultiple (n, base) ->
      Printf.sprintf "multiple(%d) %s" n (to_string base)
  | TVar { contents = Unbound id } -> Printf.sprintf "'t%d" id
  | TVar { contents = Link _ }     -> assert false

(* -- Unification ----------------------------------------------------------- *)

exception Unify_error of string

let rec occurs rv = function
  | TVar { contents = Link t } -> occurs rv t
  | TVar r                     -> r == rv
  | TFun (ps, r, _, _)            -> List.exists (occurs rv) ps || occurs rv r
  | TPtr   t                   -> occurs rv t
  | TIo    t                   -> occurs rv t
  | TArray (t, _)              -> occurs rv t
  | TSlice (t, _, _)           -> occurs rv t
  | TAlignedPtr (_, t)         -> occurs rv t
  | TRef t | TRefMut t         -> occurs rv t
  | TTuple ts                  -> List.exists (occurs rv) ts
  | TExists (_, _, _, t)       -> occurs rv t
  | TIndexedStruct _           -> false
  | TSingleton (t, _)          -> occurs rv t
  | TMultiple (_, t)           -> occurs rv t
  | TRefinedInt (_, _, t)      -> occurs rv t
  | TVariant (_, _, ts)        -> List.exists (occurs rv) ts
  | TBool | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64 | TU16Be | TU32Be
  | TIsize | TUsize | TVoid | TSrcLoc | TStruct _ | TView _ -> false

let rec function_effect_rows t =
  match repr t with
  | TFun (params, ret, row, origin) ->
      (row, origin)
      :: (List.concat_map function_effect_rows params
          @ function_effect_rows ret)
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) | TSingleton (t, _)
  | TRef t | TRefMut t -> function_effect_rows t
  | TTuple ts -> List.concat_map function_effect_rows ts
  | TExists (_, _, _, body) -> function_effect_rows body
  | _ -> []

let require_writable_pointer_effect_invariance t1 t2 =
  let rows1 = function_effect_rows t1 in
  let rows2 = function_effect_rows t2 in
  let fail () = raise (Unify_error
    "function-pointer effect contracts are invariant behind writable pointers") in
  if List.length rows1 <> List.length rows2 then fail ();
  List.iter2 (fun ((row1 : Ast.fn_row), origin1) ((row2 : Ast.fn_row), origin2) ->
    if row1.row_unsafe <> row2.row_unsafe then raise (Unify_error
      "`fn` and `unsafe fn` are different types behind a writable pointer");
    let row1 = row1.row_effects and row2 = row2.row_effects in
    match row1, row2 with
    | None, None -> ()
    | Some actual, Some expected ->
        if Option.is_some origin1 || Option.is_some origin2 then begin
          (* Equal declaration rows can hide unequal inferred actual rows.
             A writable alias must preserve both directions, not only the
             value-to-destination subtyping checked by ordinary unify. *)
          function_effect_obligations :=
            (!static_obligation_loc, origin1, actual, origin2, expected, true)
            :: (!static_obligation_loc, origin2, expected, origin1, actual, true)
            :: !function_effect_obligations
        end else if row1 <> row2 then fail ()
    | _ -> fail ()) rows1 rows2

(* Replace one static_term (a TExists binder, either a rigid SParam or an
   SVar) with another throughout a ty. Shared by unify's own TExists-vs-
   TExists alpha-equivalence check (aligning the two binders before
   comparing bodies) and by instantiate_exists_ty below (opening a sealed
   existential for packing -- see its own comment). *)
(* GitHub issue #1529: static arithmetic on the compiler's own integers. A
   result that does not fit is an error, never a wrapped number: 2^63 would
   read as 0 and prove an identity. min_int is refused too, because it has
   no negation. *)
let static_overflow what =
  raise (Unify_error (Printf.sprintf
    "static arithmetic is too large for the compiler: %s" what))

let static_sum a b =
  let c = a + b in
  if (a >= 0) = (b >= 0) && (c >= 0) <> (a >= 0) || c = min_int then
    static_overflow (Printf.sprintf "%d + %d" a b)
  else c

let static_product a b =
  if a = 0 || b = 0 then 0
  else
    let c = a * b in
    if a = min_int || b = min_int || c = min_int || c / b <> a then
      static_overflow (Printf.sprintf "%d * %d" a b)
    else c

let static_negate a =
  if a = min_int then static_overflow (Printf.sprintf "- %d" a) else - a

let rec subst_static_term old replacement term =
  match static_repr old, static_repr term with
  | SParam (old_id, _), SParam (id, _) when old_id = id -> replacement
  | SVar old_r, SVar r when old_r == r -> replacement
  | _, SAdd (a, b) ->
      SAdd (subst_static_term old replacement a,
            subst_static_term old replacement b)
  | _, SSub (a, b) ->
      SSub (subst_static_term old replacement a,
            subst_static_term old replacement b)
  | _, SMul (a, b) ->
      SMul (subst_static_term old replacement a,
            subst_static_term old replacement b)
  | _, term -> term
and subst_in_ty old replacement t =
  match repr t with
  | TFun (ps, r, effects, origin) ->
      TFun (List.map (subst_in_ty old replacement) ps,
            subst_in_ty old replacement r, effects, origin)
  | TPtr t -> TPtr (subst_in_ty old replacement t)
  | TIo t -> TIo (subst_in_ty old replacement t)
  | TArray (t, n) -> TArray (subst_in_ty old replacement t, n)
  | TRefinedInt (lo, hi, base) ->
      TRefinedInt (lo, hi, subst_in_ty old replacement base)
  | TTuple ts -> TTuple (List.map (subst_in_ty old replacement) ts)
  | TSlice (t, n, a) -> TSlice (subst_in_ty old replacement t, n, a)
  | TAlignedPtr (n, t) -> TAlignedPtr (n, subst_in_ty old replacement t)
  | TMultiple (n, t) -> TMultiple (n, subst_in_ty old replacement t)
  | TRef t -> TRef (subst_in_ty old replacement t)
  | TRefMut t -> TRefMut (subst_in_ty old replacement t)
  | TIndexedStruct (name, args) ->
      TIndexedStruct (name, List.map (subst_static_term old replacement) args)
  | TView (name, args) ->
      TView (name, List.map (subst_static_term old replacement) args)
  | TVariant (name, args, targs) ->
      TVariant (name, List.map (subst_static_term old replacement) args,
                List.map (subst_in_ty old replacement) targs)
  | TSingleton (base, n) ->
      TSingleton (subst_in_ty old replacement base,
                  subst_static_term old replacement n)
  | TExists (name, sort, binder, body) ->
      TExists (name, sort, binder, subst_in_ty old replacement body)
  | t -> t

(* `TExists`'s own binder is a SEALED name -- unifying a value directly
   against its body would compare that value's witness against this ONE
   specific rigid parameter and (correctly) always fail, since two
   different rigid witnesses can never unify. Both directions substitute
   a fresh replacement for the binder throughout the body first, but they
   need different KINDS of fresh term:
   - Introduction/pack (a value flowing INTO an existential-typed target,
     e.g. LetMatch's `x = payload;` (type_inf.ml's Assign case), or
     VariantCtor's own instantiate_exists over the AST form before a
     value even has a `ty`): a solvable SVar. The actual value's witness
     is discovered BY unifying against it -- this is what lets a caller
     write `x = p;` without ever having to spell out `page` explicitly.
   - Elimination/open (an existential-typed value flowing OUT to be used,
     e.g. passing a LetMatch-bound `exists page. PageOwner[page]` local
     as a plain `PageOwner[page]` argument): a rigid SParam, exactly like
     open_payload's match-arm payload binding already uses for the same
     reason -- the callee must never be able to discover, or accidentally
     get unified with, a concrete or otherwise-unrelated witness. *)
let instantiate_exists_ty ~witness t =
  match repr t with
  | TExists (_, _, binder, body) -> subst_in_ty binder witness body
  | t -> t

let pack_exists_ty t = instantiate_exists_ty ~witness:(fresh_static ()) t
let open_exists_ty t = instantiate_exists_ty ~witness:(rigid_static "_") t

let rec contains_multiple t =
  match repr t with
  | TMultiple _ -> true
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) | TRef t | TRefMut t | TSingleton (t, _)
  | TRefinedInt (_, _, t) -> contains_multiple t
  | TTuple ts -> List.exists contains_multiple ts
  | TFun (params, ret, _, _) ->
      List.exists contains_multiple params || contains_multiple ret
  | _ -> false

let shared_to_raw shared raw =
  Printf.sprintf
    "the shared reference %s does not become the raw pointer %s, which may be \
     written through; take `%s` where the storage is only read, or write \
     `unsafe { ... as %s }` to mark the step (GitHub issue #2158)"
    (to_string shared) (to_string raw) (to_string shared) (to_string raw)

let rec unify t1 t2 =
  (* Some callers try a shape and recover from Unify_error. Deferred effect
     obligations belong only to a successful attempt, including obligations
     added by writable-pointee checks before a later component fails. *)
  let saved = !function_effect_obligations in
  try unify_inner t1 t2
  with Unify_error _ as error ->
    function_effect_obligations := saved;
    raise error

and unify_inner t1 t2 =
  match repr t1, repr t2 with
  | TBool, TBool | TVoid, TVoid -> ()
  | TI8,  TI8  | TI16, TI16 | TI32, TI32 | TI64, TI64 -> ()
  | TU8,  TU8  | TU16, TU16 | TU32, TU32 | TU64, TU64 -> ()
  | TU16Be, TU16Be -> ()
  | TU32Be, TU32Be -> ()
  | TSrcLoc, TSrcLoc -> ()
  | TIsize, TIsize -> ()
  | TUsize, TUsize -> ()
  | TPtr t1, TPtr t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:true t1 t2
  | TIo  t1, TIo  t2 -> unify t1 t2
  | TArray (t1, n1), TArray (t2, n2) ->
      if n1 <> n2 then
        raise (Unify_error (Printf.sprintf "array size mismatch: %d vs %d" n1 n2));
      unify_stored ~writable:false t1 t2
  | TFun (ps1, r1, row1, origin1), TFun (ps2, r2, row2, origin2) ->
      (* As in Rust, a function that asks nothing may stand where a caller
         is ready to show something, and not the reverse. *)
      if row1.row_unsafe && not row2.row_unsafe then
        raise (Unify_error
          "an `unsafe fn` cannot be used as an ordinary function: a call \
           through the type `fn` would not have to show its condition. Pass a \
           function that shows it and calls this one in `unsafe`, or make the \
           destination an `unsafe fn(...)` (GitHub issue #2137)");
      if List.length ps1 <> List.length ps2 then
        raise (Unify_error "argument count mismatch");
      (* The caller passes what [t2] asks for, and [t1] receives it, so a
         parameter goes the other way than the function. No adapter is
         generated: arguments and result keep their width. *)
      List.iter2 (fun p1 p2 ->
        let p1 = match repr p1, repr p2 with
          | TSingleton _, (TSingleton _ | TVar _) -> p1
          | TSingleton (base, n), _ ->
              (* An open static is a name that only this parameter carries,
                 or #2236 refuses the function as a value. A settled one is
                 a demand on the argument. *)
              (match static_repr n with
               | SVar _ -> base
               | n -> raise (Unify_error (Printf.sprintf
                   "the function needs an argument with the identity '@ %s', \
                    and it would be called with any %s"
                   (static_to_string n) (to_string p2))))
          | _ -> p1 in
        unify_stored ~writable:false p2 p1) ps1 ps2;
      unify_stored ~writable:false r1 r2;
      (match row1.row_effects, row2.row_effects with
       | _, None -> ()
       | None, Some _ ->
           raise (Unify_error
             "function pointer has unknown effects; an explicit effect contract is required here")
       | Some actual, Some expected ->
           (* Inferred function-value rows are the actual row of their
              initial value, resolved after call-graph inference. They do
              not close that value to its possibly smaller declaration. *)
           if Option.is_some origin1 || Option.is_some origin2 then
             function_effect_obligations :=
               (!static_obligation_loc, origin1, actual, origin2, expected, false)
               :: !function_effect_obligations;
           (* GitHub issue #1350 (maintainer, option A): no_handler_lock is a
              subeffect of may_block here, where a function value meets an
              expected fn type, and nowhere else; each rule still checks
              each effect by itself. The reverse stays an error. *)
           let allowed eff = List.mem eff expected
             || (eff = "no_handler_lock" && List.mem "may_block" expected) in
           let unexpected = List.filter (fun eff -> not (allowed eff)) actual in
           if Option.is_none origin2 && unexpected <> [] then
             raise (Unify_error (Printf.sprintf
               "function pointer may have effect%s %s, which the destination contract does not allow"
               (if List.length unexpected = 1 then "" else "s")
               (String.concat ", " unexpected))))
  | TRefinedInt (lo1, hi1, base1), TRefinedInt (lo2, hi2, base2) ->
      (* A stronger proof is a subtype of a weaker one: [lo1, hi1) may
         flow to [lo2, hi2) exactly when it is contained by it. Requiring
         identical ranges made additional flow analysis paradoxically
         break valid callers (e.g. a condition proving {129..<513} could
         no longer satisfy a parameter asking only for {0..<513}). *)
      if lo1 < lo2 || hi1 > hi2 then
        raise (Unify_error (Printf.sprintf
          "refined int range mismatch: {%d..<%d} vs {%d..<%d}" lo1 hi1 lo2 hi2));
      unify base1 base2
  | TMultiple (actual, base1), TMultiple (required, base2) ->
      if actual mod required <> 0 then
        raise (Unify_error (Printf.sprintf
          "multiple(%d) does not prove multiple(%d)" actual required));
      unify base1 base2
  | TMultiple (_, base), TUsize -> unify base TUsize
  | TUsize, TMultiple (n, _) ->
      raise (Unify_error (Printf.sprintf
        "unproven usize is not a multiple of %d" n))
  | TVar _, TMultiple (n, _) ->
      raise (Unify_error (Printf.sprintf
        "unproven integer is not a multiple of %d" n))
  (* Slice subtyping mirrors TRefinedInt's: a slice whose proven minimum
     length is LARGER can be used where a smaller minimum is expected
     (actual guarantee is stronger). unify's call sites pass (actual,
     expected) -- Call args, Assign, Return all follow that order. The
     reverse direction is the anti-subtyping guard: an unproven/shorter
     slice cannot flow into a position demanding a longer minimum. *)
  | TSlice (e1, m1, a1), TSlice (e2, m2, a2) ->
      if m1 < m2 then
        raise (Unify_error (Printf.sprintf
          "cannot pass %s where %s is required; \
           narrow with if (s.len >= %d) { ... } or a constant subslice"
          (to_string (TSlice (e1, m1, a1))) (to_string (TSlice (e2, m2, a2))) m2));
      (* GitHub issue #724: a writable slice widens into a readonly one;
         readonly storage never becomes writable again. *)
      if a1 = Ast.SliceReadonly && a2 = Ast.SliceWritable then
        raise (Unify_error (Printf.sprintf
          "cannot pass readonly %s where writable %s is required; \
           declare the receiver '[]const ...' if it only reads"
          (to_string (TSlice (e1, m1, a1))) (to_string (TSlice (e2, m2, a2)))));
      unify_slice_elements a2 e1 e2
  (* GitHub issue #186: TU16Be is deliberately NOT one of the ordinary
     integer bases the generic range-fit rules just below apply to. Those
     rules are base-BLIND (they only check whether the numeric range fits,
     not which base produced it), so without these two arms placed first,
     a refined wire-endian value would silently widen into an ordinary
     integer type purely because its range happens to fit -- exactly the
     accidental-host-order-use this type exists to prevent. Must come
     before the generic rules so OCaml's first-match-wins order catches it. *)
  | TRefinedInt (lo, hi, TU16Be), TU16Be when lo >= 0 && hi <= 65536 -> ()
  | TRefinedInt (_, _, TU16Be), (TU8|TU16|TU32|TU64|TUsize|TI8|TI16|TI32|TI64|TIsize|TU32Be) ->
      raise (Unify_error
        "cannot use a wire-endian {..<.. as u16be} value as a plain integer \
         type; convert with `as u16` first")
  | TRefinedInt (lo, _, TU32Be), TU32Be when lo >= 0 -> ()
  | TRefinedInt (_, _, TU32Be), (TU8|TU16|TU32|TU64|TUsize|TI8|TI16|TI32|TI64|TIsize|TU16Be) ->
      raise (Unify_error
        "cannot use a wire-endian {..<.. as u32be} value as a plain integer \
         type; convert with `as u32` first")
  (* Subtyping: TRefinedInt(lo, hi, base) is a subtype of any integer type
     where the range fits, REGARDLESS of its own base -- this check is
     purely about whether the VALUE range fits the target's representable
     range; coerce (llvm_gen.ml) already handles any width/sign mismatch
     between base and the target via ordinary narrow/widen. One direction
     only: refined -> wider type is OK; unproven wider type -> refined is NG. *)
  | TRefinedInt _, TI32 -> ()                           (* i32: always fits (i32 range) *)
  | TRefinedInt _, TI64  -> ()                          (* i64: i32 range always fits *)
  | TRefinedInt _, TIsize -> ()                         (* surface ranges fit signed 32-bit *)
  | TRefinedInt (lo, hi, _), TU8  when lo >= 0 && hi <= 256     -> ()
  | TRefinedInt (lo, hi, _), TU16 when lo >= 0 && hi <= 65536   -> ()
  | TRefinedInt (lo, _, _),  TU32 when lo >= 0                  -> ()   (* practical: hi < 2^31 *)
  | TRefinedInt (lo, _, _),  TU64 when lo >= 0                  -> ()
  | TRefinedInt (lo, _, _),  TUsize when lo >= 0                -> ()
  | TRefinedInt (lo, hi, _), TI8  when lo >= -128  && hi <= 128 -> ()
  | TRefinedInt (lo, hi, _), TI16 when lo >= -32768 && hi <= 32768 -> ()
  | t1, TRefinedInt (lo, hi, base) when t1 = repr base ->
      (* Anti-subtyping guard, generalized from the old TI32-only case: an
         UNPROVEN value of exactly the refined type's own base cannot flow
         into a position demanding a proven range. A value of a genuinely
         DIFFERENT type falls through to the generic "cannot unify"
         mismatch below instead. `base` is a NESTED field inside the
         already-repr'd t2, so it is not itself guaranteed dereferenced --
         must repr it again before comparing (t1 is already repr'd, via
         the outer `match repr t1, repr t2 with`). *)
      raise (Unify_error (Printf.sprintf
        "cannot pass unproven %s where {%d..<%d} is required; \
         use if (v >= %d && v < %d) { ... } to narrow the range"
        (to_string t1) lo hi lo hi))
  (* Pointer alignment (GitHub issue #102): same one-directional subtyping
     shape as TRefinedInt just above. *align(N) T* proves the address is a
     multiple of N; a stricter proof (N a multiple of the required K) or a
     widening to a plain, unqualified *T* is always fine. An UNPROVEN plain
     pointer (or one proven to a non-multiple alignment) flowing into an
     *align(N) T* position is rejected with a hint toward this type's three
     proof sources (see infer_expr's Cast/AddrOf/BinOp handling in
     type_inf.ml) rather than the generic "cannot unify" fallback. *)
  | TAlignedPtr (n1, t1), TAlignedPtr (n2, t2) ->
      if n1 mod n2 <> 0 then
        raise (Unify_error (Printf.sprintf
          "cannot pass *align(%d) %s where *align(%d) %s is required \
           (%d is not a multiple of %d)"
          n1 (to_string t1) n2 (to_string t2) n1 n2));
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:true t1 t2
  | TAlignedPtr (_, t1), TPtr t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:true t1 t2
  | TPtr t1, TAlignedPtr (n, t2) when t1 = repr t2 ->
      raise (Unify_error (Printf.sprintf
        "cannot pass unproven %s where *align(%d) %s is required; use `&x` \
         on an align(%d) variable, a literal address, pointer arithmetic by \
         a multiple of %d, or `unsafe { ... as *align(%d) %s }` to mark it"
        (to_string (TPtr t1)) n (to_string t2) n n n (to_string t2)))
  (* GitHub issue #314/#319: &T/&mut T is a genuinely separate type from
     TPtr, not a qualifier on it -- see the `ty` constructor's own comment.
     Subtyping is one-directional, mirroring TAlignedPtr's shape: an
     exclusive reference widens into a plain pointer (an address that is
     real, non-forged, and never was arithmetic'd is trivially a valid
     plain pointer), and &mut T additionally reborrows as &T. A shared
     reference does not widen: *T has no read-only form, so the step would
     drop the promise that &T only reads (GitHub issue #2158). That step and
     the one from a raw pointer to a reference need an explicit `unsafe`
     cast (see type_inf.ml's Cast case), and a shared reference can never
     become exclusive. *)
  | TRef t1, TRef t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:false t1 t2
  | TRefMut t1, TRefMut t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:true t1 t2
  | TRefMut t1, TRef t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:false t1 t2
  | TRefMut t1, TPtr t2 ->
      require_writable_pointer_effect_invariance t1 t2;
      unify_stored ~writable:true t1 t2
  | TRef t1, TPtr t2 ->
      (* Another pointee is the plainer mistake, so it is named first. *)
      unify_stored ~writable:true t1 t2;
      raise (Unify_error (shared_to_raw (TRef t1) (TPtr t2)))
  | TTuple ts1, TTuple ts2 ->
      if List.length ts1 <> List.length ts2 then
        raise (Unify_error (Printf.sprintf
          "tuple arity mismatch: %s vs %s"
          (to_string (TTuple ts1)) (to_string (TTuple ts2))));
      List.iter2 unify ts1 ts2
  | TIndexedStruct (s1, args1), TIndexedStruct (s2, args2) ->
      if s1 <> s2 then
        raise (Unify_error (Printf.sprintf "struct type mismatch: %s vs %s" s1 s2));
      if List.length args1 <> List.length args2 then
        raise (Unify_error (Printf.sprintf
          "static argument count mismatch for %s: %d vs %d"
          s1 (List.length args1) (List.length args2)));
      List.iter2 unify_static args1 args2
  | TSingleton (base1, n1), TSingleton (base2, n2) ->
      unify base1 base2;
      unify_static n1 n2
  | (TSingleton _ as singleton), TVar rv ->
      (* Preserve a value's static identity when an inferred binding has
         not acquired a type yet.  Letting the widening rule below see the
         unresolved TVar would retain only the runtime base type, so
         `let y = x` could silently forget `x`'s singleton fact. *)
      (match !rv with
       | Link t -> unify singleton t
       | Unbound _ ->
           if occurs rv singleton then
             raise (Unify_error (Printf.sprintf
               "infinite type: %s occurs in %s"
               (to_string (TVar rv)) (to_string singleton)));
           rv := Link singleton)
  | TSingleton (base, _), expected ->
      (* Forgetting a singleton fact is a safe widening. The reverse
         direction is intentionally absent: an arbitrary runtime value
         does not prove a requested static identity. *)
      unify base expected
  | TStruct s1, TStruct s2 ->
      if s1 <> s2 then
        raise (Unify_error (Printf.sprintf "struct type mismatch: %s vs %s" s1 s2))
  | TView (s1, args1), TView (s2, args2) ->
      if s1 <> s2 then
        raise (Unify_error (Printf.sprintf "view type mismatch: %s vs %s" s1 s2));
      if List.length args1 <> List.length args2 then
        raise (Unify_error (Printf.sprintf
          "static argument count mismatch for view %s: %d vs %d"
          s1 (List.length args1) (List.length args2)));
      List.iter2 unify_static args1 args2
  | TVariant (s1, args1, targs1), TVariant (s2, args2, targs2) ->
      if s1 <> s2 then
        raise (Unify_error (Printf.sprintf "variant type mismatch: %s vs %s" s1 s2));
      if List.length args1 <> List.length args2 then
        raise (Unify_error (Printf.sprintf
          "static argument count mismatch for variant %s: %d vs %d"
          s1 (List.length args1) (List.length args2)));
      if List.length targs1 <> List.length targs2 then
        raise (Unify_error (Printf.sprintf
          "type argument count mismatch for variant %s: %d vs %d"
          s1 (List.length targs1) (List.length targs2)));
      List.iter2 unify_static args1 args2;
      (* GitHub issue #732: a generic variant is invariant in its type
         arguments -- no refinement or minimum-length widening through it. *)
      List.iter2 unify_invariant targs1 targs2
  | TExists (_, sort1, binder1, body1),
    TExists (_, sort2, binder2, body2) ->
      if sort1 <> sort2 then begin
        let sort_name = function
          | Ast.TypeNamed s -> s
          | Ast.TypeUsize -> "usize"
          | t -> Ast.show_type_expr t in
        raise (Unify_error (Printf.sprintf
          "existential static sort mismatch: %s vs %s"
          (sort_name sort1) (sort_name sort2)))
      end;
      unify body1 (subst_in_ty binder2 binder1 body2)
  (* `a + a` for a `let a = 3;` whose type is still open. *)
  | TVar a, TVar b when a == b -> ()
  (* `x = x & 1` before the width of x is known: a part of the values of x
     goes into x, whatever its type will be. *)
  | TRefinedInt (_, _, base), TVar rv
    when (match repr base with TVar b -> b == rv | _ -> false) -> ()
  | TVar rv, t | t, TVar rv ->
      (match !rv with
       | Link t' -> unify t' t
       | Unbound _ ->
           if occurs rv t then
             raise (Unify_error (Printf.sprintf
               "infinite type: %s occurs in %s"
               (to_string (TVar rv)) (to_string t)));
           rv := Link t)
  (* One side is an existential, the other a concrete/fresh-metavariable
     shape (not itself TExists, and not an unbound TVar -- that already
     matched above and must keep taking priority so plain type inference
     is unaffected). Structural contexts can nest an already-existential
     value inside another expected existential shape without ever
     reading it back out again -- e.g. VariantCtor packing a tuple of
     LetMatch-bound existential locals into a variant case whose payload
     schema existentially quantifies each tuple slot itself.
     The two sides differ. t2 is what is expected: any witness will do, so
     its binder becomes a fresh unknown that the value solves. t1 is what
     the value is: its witness is fixed but hidden, so it is opened as a
     name equal to nothing else. As an unknown it took whatever identity
     was asked for, and Maybe(exists l. G[l]) passed as Maybe(G[m])
     (GitHub issue #2304). *)
  | TExists _, t2 -> unify (open_exists_ty t1) t2
  | t1, TExists _ -> unify t1 (pack_exists_ty t2)
  | t1, t2 ->
      raise (Unify_error (Printf.sprintf "cannot unify %s with %s"
        (to_string t1) (to_string t2)))

(* GitHub issues #1718, #2039, #2294, #2295, #2307: [unify] says when a value
   may be passed, and the value is converted then. What is reached through an
   address, or through a function value, is not converted. So the integers in
   it must have one width, and what the other side may write must have the
   same type in both directions: a store through the wider type would break
   the narrower one. *)
and unify_stored ~writable actual expected =
  unify actual expected;
  same_representation actual expected;
  if writable then unify expected actual

(* GitHub issue #2304: an existential argument hides an identity. Where the
   other side names one, the hidden one is opened as an unknown: a solvable
   witness would take whatever identity is asked for. The other direction
   only forgets an identity. *)
and unify_invariant actual expected =
  match repr actual, repr expected with
  | TExists _, (TExists _ | TVar _) | TVar _, TExists _ ->
      unify actual expected; unify expected actual
  | TExists _, _ -> unify_invariant (open_exists_ty actual) expected
  | _, TExists _ -> unify_invariant actual (pack_exists_ty expected)
  | _ -> unify actual expected; unify expected actual

and unify_slice_elements access actual expected =
  let writable = access = Ast.SliceWritable in
  if writable then require_writable_pointer_effect_invariance actual expected;
  unify_stored ~writable actual expected

(* The integer base under every range is the same. Called after [unify], so
   only ranges, singletons and multiples can hide a different one. A base
   that is still open is settled here, not left to a later use. Pointers,
   slices and functions inside check their own contents. *)
and same_representation actual expected =
  let rec base t = match repr t with
    | TRefinedInt (_, _, b) | TMultiple (_, b) | TSingleton (b, _) -> base b
    | t -> t in
  match repr actual, repr expected with
  | TIo a, TIo b -> same_representation a b
  | TTuple xs, TTuple ys -> List.iter2 same_representation xs ys
  | a, b ->
      let base_a = base a and base_b = base b in
      if (base_a != a || base_b != b) && base_a <> base_b then
        (match base_a, base_b with
         | TVar _, _ | _, TVar _ -> unify base_a base_b
         | _ -> raise (Unify_error (Printf.sprintf
             "%s and %s have different widths or signs; values behind a \
              pointer, a slice or a function type are not converted"
             (to_string a) (to_string b))))

and unify_static s1 s2 =
  match static_repr s1, static_repr s2 with
  | (SAdd _ | SSub _ | SMul _), _ | _, (SAdd _ | SSub _ | SMul _) ->
      (try unify_static_poly s1 s2
       with Unify_error _ as poly_error ->
         (* The normal form cannot solve a product of two unknowns, as in
            `n * 16` against a callee's `n' * S` before S is known. Two
            terms of the same shape are then matched factor by factor. *)
         match static_repr s1, static_repr s2 with
         | SMul (a1, b1), SMul (a2, b2)
         | SAdd (a1, b1), SAdd (a2, b2)
         | SSub (a1, b1), SSub (a2, b2) ->
             unify_static a1 a2; unify_static b1 b2
         | _ -> raise poly_error)
  | SConst a, SConst b when a = b -> ()
  | SGlobal a, SGlobal b when a = b -> ()
  | SEnum (enum1, case1), SEnum (enum2, case2)
      when enum1 = enum2 && case1 = case2 -> ()
  | SParam (a, _), SParam (b, _) when a = b -> ()
  | SVar r1, SVar r2 when r1 == r2 -> ()
  | SVar r, t | t, SVar r ->
      (match !r with
       | SLink t' -> unify_static t' t
       | SUnbound _ -> r := SLink t)
  | a, b ->
      raise (Unify_error (Printf.sprintf "static value mismatch: %s vs %s"
        (static_named a) (static_named b)))

(* Polynomial normal form: a sum of monomials with integer coefficients,
   each monomial a sorted product of rigid parameters and unbound variables.
   Two arithmetic statics are equal when their difference normalizes to
   zero. When the difference has exactly one monomial that is a single
   unbound variable with coefficient 1 or -1, and that variable appears in no
   other monomial, it is solved for. Nothing else is attempted: no division,
   no solver call. A product of two statics stays an opaque monomial until
   one of them becomes a constant, which is what lets a generic `i * S`
   match a concrete `i * 16`. *)
and static_atom_key t =
  match static_repr t with
  | SParam (id, _) -> Some (0, id)
  | SVar { contents = SUnbound id } -> Some (1, id)
  | _ -> None

and static_poly t : ((int * int) list * int) list * (int * int, static_term) Hashtbl.t =
  let atoms = Hashtbl.create 8 in
  let norm p =
    let tbl = Hashtbl.create 8 in
    List.iter (fun (m, c) ->
      let cur = try Hashtbl.find tbl m with Not_found -> 0 in
      Hashtbl.replace tbl m (static_sum cur c)) p;
    Hashtbl.fold (fun m c acc -> if c = 0 then acc else (m, c) :: acc) tbl []
    |> List.sort compare in
  let mul p q =
    norm (List.concat_map (fun (m1, c1) ->
      List.map (fun (m2, c2) -> (List.sort compare (m1 @ m2), static_product c1 c2)) q) p) in
  let rec go t =
    match static_repr t with
    | SConst n -> norm [([], static_negate (static_negate n))]
    | SGlobal name -> raise (Unify_error (Printf.sprintf
        "global address &%s cannot take part in static arithmetic" name))
    | (SParam _ | SVar { contents = SUnbound _ }) as a ->
        (match static_atom_key a with
         | Some k -> Hashtbl.replace atoms k a; [([k], 1)]
         | None -> assert false)
    | SAdd (a, b) -> norm (go a @ go b)
    | SSub (a, b) -> norm (go a @ List.map (fun (m, c) -> (m, static_negate c)) (go b))
    | SMul (a, b) -> mul (go a) (go b)
    | SEnum (name, case) ->
        raise (Unify_error (Printf.sprintf
          "static enum case %s::%s cannot take part in arithmetic" name case))
    | SVar { contents = SLink _ } -> assert false in
  let p = go t in
  (p, atoms)

and static_of_poly (p, atoms) =
  let monomial m =
    match m with
    | [] -> SConst 1
    | k :: rest ->
        List.fold_left (fun acc k -> SMul (acc, Hashtbl.find atoms k))
          (Hashtbl.find atoms k) rest in
  let term m c = if m = [] then SConst (abs c)
                 else if abs c = 1 then monomial m
                 else SMul (SConst (abs c), monomial m) in
  (* Print the positive monomials first, so a result reads `b + k - n`
     rather than `0 - n + b + k`. *)
  let positive, negative = List.partition (fun (_, c) -> c > 0) p in
  match positive @ negative with
  | [] -> SConst 0
  | (m, c) :: rest ->
      let first = if c > 0 then term m c else SSub (SConst 0, term m c) in
      List.fold_left (fun acc (m, c) ->
        if c > 0 then SAdd (acc, term m c) else SSub (acc, term m c))
        first rest

(* GitHub issue #986 slice 2: the static arithmetic on region offsets and
   counts is a memory-safety decision -- it is what makes a wrong-order
   region_merge or a count mismatch a type error -- so when the normal form
   says two different static terms are equal, that conclusion is written as
   an obligation for z3, over the terms as written (not the normal form):
   some integer values of their parameters make them differ. `unsat` proves
   the identity. Integer, not machine, arithmetic: the statics are counts
   and offsets, and an identity of integers holds at any width. *)
and static_smt t =
  match static_repr t with
  | SConst n -> if n < 0 then Printf.sprintf "(- %d)" (-n) else string_of_int n
  | SParam (id, _) -> Smt_name.to_string (Smt_name.param id)
  | SVar { contents = SUnbound id } -> Smt_name.to_string (Smt_name.var id)
  | SAdd (a, b) -> Printf.sprintf "(+ %s %s)" (static_smt a) (static_smt b)
  | SSub (a, b) -> Printf.sprintf "(- %s %s)" (static_smt a) (static_smt b)
  | SMul (a, b) -> Printf.sprintf "(* %s %s)" (static_smt a) (static_smt b)
  (* GitHub issue #1232: a global address or an enum case is an
     uninterpreted integer constant, so an identity z3 proves holds for every
     value it could stand for. Spelling them all "0" would let z3 prove
     `&a = &b`. static_repr never returns a link. *)
  | SGlobal _ | SEnum _ -> static_opaque_atom t
  | SVar { contents = SLink _ } -> assert false

and static_opaque_atom t =
  match static_repr t with
  (* GitHub issues #1372 and #1394: Smt_name's encoding, so enum "A_" case
     "B" and enum "A" case "_B" are not one constant, nor a global and an
     init atom of the same spelling. *)
  | SGlobal name -> Smt_name.to_string (Smt_name.global name)
  | SEnum (name, case) -> Smt_name.to_string (Smt_name.enum name case)
  | _ -> assert false

and static_atoms t acc =
  match static_repr t with
  | SParam (id, _) -> Smt_name.to_string (Smt_name.param id) :: acc
  | SVar { contents = SUnbound id } -> Smt_name.to_string (Smt_name.var id) :: acc
  | (SGlobal _ | SEnum _) as a -> static_opaque_atom a :: acc
  | SAdd (a, b) | SSub (a, b) | SMul (a, b) -> static_atoms a (static_atoms b acc)
  | _ -> acc

(* Classify the operands as serialized, before their difference can
   cancel nonlinear terms. Only numeral times atom is needed here. *)
and static_smt_linear t =
  match static_repr t with
  | SAdd (a, b) | SSub (a, b) ->
      static_smt_linear a && static_smt_linear b
  | SMul (a, b) ->
      (match static_repr a, static_repr b with
       | SConst n, (SConst _ | SParam _ | SVar _ | SGlobal _ | SEnum _)
       | (SParam _ | SVar _ | SGlobal _ | SEnum _), SConst n -> n >= 0
       | _ -> false)
  | SConst _ | SParam _ | SVar _ | SGlobal _ | SEnum _ -> true

and record_static_identity s1 s2 =
  if !Range_obligation.enabled && static_smt s1 <> static_smt s2 then begin
    let atoms = List.sort_uniq compare (static_atoms s1 (static_atoms s2 [])) in
    let b = Buffer.create 256 in
    let line l = Buffer.add_string b l; Buffer.add_char b '\n' in
    line "; takibi-init-obligation v1";
    line "; rule: region";
    line (Printf.sprintf "; claim: %s = %s" (static_to_string s1) (static_to_string s2));
    line (if static_smt_linear s1 && static_smt_linear s2
          then "(set-logic QF_LIA)" else "(set-logic QF_NIA)");
    List.iter (fun a -> line (Printf.sprintf "(declare-const %s Int)" a)) atoms;
    line (Printf.sprintf "(assert (not (= %s %s)))" (static_smt s1) (static_smt s2));
    line "(check-sat)";
    Range_obligation.record_text !static_obligation_loc (Buffer.contents b)
  end

and unify_static_poly s1 s2 =
  let (p, atoms) = static_poly (SSub (s1, s2)) in
  (* Fault control only: an off-by-one identity (the terms differ by a
     constant 1 alone) is taken as equal. *)
  let p = match p with
    | [ ([], (1 | -1)) ] when !Range_obligation.fault_static_constants -> []
    | _ -> p in
  if p = [] then record_static_identity s1 s2
  else
    let solvable = List.filter (fun (m, c) ->
      match m with
      | [ (1, _) as k ] ->
          (c = 1 || c = -1)
          && List.for_all (fun (m', _) -> m' = m || not (List.mem k m')) p
      | _ -> false) p in
    match solvable with
    | ([ k ], coef) :: _ ->
        (* coef * k + rest = 0, so k = -rest / coef with coef = +-1. *)
        let rest = List.filter (fun (m, _) -> m <> [ k ]) p in
        let rest = if coef = 1 then List.map (fun (m, c) -> (m, static_negate c)) rest
                   else rest in
        let solution = static_of_poly (rest, atoms) in
        (match static_repr (Hashtbl.find atoms k) with
         | SVar r -> r := SLink solution
         | _ -> assert false)
    | _ ->
        raise (Unify_error (Printf.sprintf "static value mismatch: %s vs %s"
          (static_named s1) (static_named s2)))

(* -- Conversion to/from Ast types ----------------------------------------- *)

let rec static_of_ast scope = function
  | Ast.StaticName name -> static_in_scope scope name
  | Ast.StaticGlobal (name, _) -> SGlobal name
  | Ast.StaticInt n -> SConst n
  | Ast.StaticEnum (name, case) -> SEnum (name, case)
  | Ast.StaticAdd (a, b) -> SAdd (static_of_ast scope a, static_of_ast scope b)
  | Ast.StaticSub (a, b) -> SSub (static_of_ast scope a, static_of_ast scope b)
  | Ast.StaticMul (a, b) -> SMul (static_of_ast scope a, static_of_ast scope b)

(* GitHub issue #239: reject *T where T is itself pointer-shaped, i.e. two
   levels of raw pointer indirection (written * *T, *align(N) *T, *io *T,
   and so on). Nested indirection introduces ownership/lifetime/provenance
   questions the language does not otherwise need to solve, and no kernel
   code needs it (a repo-wide survey found zero genuine uses). `io` is a
   qualifier, not a pointer layer, so it is stripped before checking --
   `*io T` stays legal as long as T itself is not pointer-shaped. *)
let rec is_pointer_shaped = function
  | Ast.TypePtr _ | Ast.TypeAlignedPtr _ -> true
  | Ast.TypeIo t -> is_pointer_shaped t
  | _ -> false

let reject_nested_pointer t =
  if is_pointer_shaped t then
    raise (TypeError (Lexing.dummy_pos,
      "nested pointer indirection (e.g. **T) is not allowed; \
       Takibi has no ownership/lifetime model for multi-level pointers \
       (GitHub issue #239)"))

(* GitHub issue #732: the type parameters of the generic variant whose
   payload schema is being instantiated, bound to that instance's type
   arguments. Empty outside such an instantiation. *)
let type_param_bindings : (string * ty) list ref = ref []

(* Every generic variant instance a written type names, as converted;
   Type_inf turns them into codegen definitions after checking. *)
let generic_variant_instances_seen : (string * ty list) list ref = ref []

let rec of_ast_in_scope scope = function
  | Ast.TypeBool     -> TBool
  | Ast.TypeI8       -> TI8  | Ast.TypeI16 -> TI16 | Ast.TypeI32 -> TI32 | Ast.TypeI64 -> TI64
  | Ast.TypeU8       -> TU8  | Ast.TypeU16 -> TU16 | Ast.TypeU32 -> TU32 | Ast.TypeU64 -> TU64
  | Ast.TypeU16Be    -> TU16Be
  | Ast.TypeU32Be    -> TU32Be
  | Ast.TypeSrcLoc   -> TSrcLoc
  | Ast.TypeIsize    -> TIsize
  | Ast.TypeUsize    -> TUsize
  | Ast.TypeVoid     -> TVoid
  | Ast.TypePtr   t      -> reject_nested_pointer t; TPtr   (of_ast_in_scope scope t)
  | Ast.TypeIo    t      -> TIo (of_ast_in_scope scope t)
  | Ast.TypeArray (t, n) -> TArray (of_ast_in_scope scope t, n)
  | Ast.TypeFn (ps, r, row) ->
      TFun (List.map (of_ast_in_scope scope) ps,
            of_ast_in_scope scope r, row, None)
  | Ast.TypeNamed s      ->
      (match List.assoc_opt s !type_param_bindings with
       | Some t -> t
       | None -> TStruct s)
  | Ast.TypeView (s, args) ->
      TView (s, List.map (static_of_ast scope) args)
  | Ast.TypeVariant (s, args, targs) ->
      let converted = List.map (of_ast_in_scope scope) targs in
      if converted <> [] then
        generic_variant_instances_seen :=
          (s, converted) :: !generic_variant_instances_seen;
      TVariant (s, List.map (static_of_ast scope) args, converted)
  | Ast.TypeExists (name, sort, body) ->
      let binder = rigid_static name in
      (* Only the binder is local. Another static that the body is the first
         to name belongs to the whole signature: with a copy of the scope a
         later parameter with that name got an identity of its own (#2305). *)
      let outer = Hashtbl.find_opt scope name in
      bind_static scope name binder;
      let body = Fun.protect (fun () -> of_ast_in_scope scope body)
        ~finally:(fun () -> match outer with
          | Some term -> bind_static scope name term
          | None -> Hashtbl.remove scope name) in
      TExists (name, sort, binder, body)
  | Ast.TypeIndexed (s, args) ->
      TIndexedStruct (s, List.map (static_of_ast scope) args)
  | Ast.TypeSingleton (base, n) ->
      TSingleton (of_ast_in_scope scope base, static_of_ast scope n)
  | Ast.TypeRefined (lo, hi, base, _) ->
      TRefinedInt (lo, hi, of_ast_in_scope scope base)
  | Ast.TypeMultiple (n, base) ->
      TMultiple (n, of_ast_in_scope scope base)
  | Ast.TypeSlice (t, n, a) -> TSlice (of_ast_in_scope scope t, n, a)
  | Ast.TypeTuple ts -> TTuple (List.map (of_ast_in_scope scope) ts)
  | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t ->
      of_ast_in_scope scope t
  | Ast.TypeAlignedPtr (n, t) -> reject_nested_pointer t; TAlignedPtr (n, of_ast_in_scope scope t)
  | Ast.TypeRef t -> TRef (of_ast_in_scope scope t)
  | Ast.TypeRefMut t -> TRefMut (of_ast_in_scope scope t)
  | Ast.TypeKind ->
      raise (TypeError (Lexing.dummy_pos,
        "'type' is only valid as a generic parameter's declared type; \
         generics are not implemented yet (GitHub issue #207)"))
  | Ast.TypeGenericInst (name, _) ->
      raise (TypeError (Lexing.dummy_pos, Printf.sprintf
        "'%s(...)' is a generic instantiation, which is not implemented \
         yet (GitHub issue #207)" name))
  | Ast.TypeIntLit _ ->
      raise (TypeError (Lexing.dummy_pos,
        "a number stands where a type is needed; a value parameter of a \
         generic is a number (GitHub issue #2461)"))
  | Ast.TypeArraySym _ ->
      raise (TypeError (Lexing.dummy_pos,
        "BUG: a symbolic generic array size reached type inference \
         unresolved -- Monomorphize.run should have substituted it"))
  | Ast.TypeSliceSym _ ->
      raise (TypeError (Lexing.dummy_pos,
        "BUG: a symbolic generic slice minimum reached type inference \
         unresolved -- Monomorphize.run should have substituted it"))

let of_ast t = of_ast_in_scope (create_static_scope ()) t

(* None -> fresh unification variable *)
let of_ast_opt = function
  | Some t -> of_ast t
  | None   -> fresh ()

(* Return type: None means void; annotation required for non-void returns *)
let ret_of_ast_opt = function
  | Some t -> of_ast t
  | None   -> TVoid

let of_ast_opt_in_scope scope = function
  | Some t -> of_ast_in_scope scope t
  | None -> fresh ()

let ret_of_ast_opt_in_scope scope = function
  | Some t -> of_ast_in_scope scope t
  | None -> TVoid

(* The identities a type names, without the ones its own `exists` hides. *)
let free_static_params ty =
  let rec statics hidden acc t = match static_repr t with
    | SParam (id, name) -> if List.mem id hidden then acc else (id, name) :: acc
    | SAdd (a, b) | SSub (a, b) | SMul (a, b) ->
        statics hidden (statics hidden acc a) b
    | SVar _ | SConst _ | SEnum _ | SGlobal _ -> acc in
  (* Asked for every binding in scope at every loop: no closure per list. *)
  let rec all_statics hidden acc = function
    | [] -> acc | t :: rest -> all_statics hidden (statics hidden acc t) rest in
  let rec go hidden acc t = match repr t with
    | TFun (ps, r, _, _) -> go hidden (go_all hidden acc ps) r
    | TPtr t | TIo t | TArray (t, _) | TRefinedInt (_, _, t) | TMultiple (_, t)
    | TSlice (t, _, _) | TAlignedPtr (_, t) | TRef t | TRefMut t ->
        go hidden acc t
    | TTuple ts -> go_all hidden acc ts
    | TIndexedStruct (_, args) | TView (_, args) -> all_statics hidden acc args
    | TVariant (_, args, targs) -> go_all hidden (all_statics hidden acc args) targs
    | TSingleton (base, n) -> statics hidden (go hidden acc base) n
    | TExists (_, _, binder, body) ->
        let hidden = match static_repr binder with
          | SParam (id, _) -> id :: hidden | _ -> hidden in
        go hidden acc body
    | _ -> acc
  and go_all hidden acc = function
    | [] -> acc | t :: rest -> go_all hidden (go hidden acc t) rest in
  go [] [] ty

let instantiate_static_params ty =
  (* A list: most signatures have no static parameter, the others a few. *)
  let subst : (int * static_term) list ref = ref [] in
  let rec inst_static t =
    match static_repr t with
    | (SConst _ | SEnum _ | SGlobal _) as t -> t
    | SVar _ as t -> t
    | SAdd (a, b) -> SAdd (inst_static a, inst_static b)
    | SSub (a, b) -> SSub (inst_static a, inst_static b)
    | SMul (a, b) -> SMul (inst_static a, inst_static b)
    | SParam (id, _) ->
        (match List.assoc_opt id !subst with
         | Some t -> t
         | None ->
             let t = fresh_static () in
             subst := (id, t) :: !subst;
             t)
  and inst t =
    match repr t with
    | TFun (ps, r, effects, origin) -> TFun (List.map inst ps, inst r, effects, origin)
    | TPtr t -> TPtr (inst t)
    | TIo t -> TIo (inst t)
    | TArray (t, n) -> TArray (inst t, n)
    | TRefinedInt (lo, hi, base) -> TRefinedInt (lo, hi, inst base)
    | TMultiple (n, base) -> TMultiple (n, inst base)
    | TTuple ts -> TTuple (List.map inst ts)
    | TSlice (t, n, a) -> TSlice (inst t, n, a)
    | TAlignedPtr (n, t) -> TAlignedPtr (n, inst t)
    | TRef t -> TRef (inst t)
    | TRefMut t -> TRefMut (inst t)
    | TIndexedStruct (name, args) ->
        TIndexedStruct (name, List.map inst_static args)
    | TView (name, args) -> TView (name, List.map inst_static args)
    | TVariant (name, args, targs) ->
        TVariant (name, List.map inst_static args, List.map inst targs)
    | TSingleton (base, n) -> TSingleton (inst base, inst_static n)
    | TExists (name, sort, binder, body) ->
        (* GitHub issue #2305: only the binder is hidden. The other statics
           of the body are the signature's own, fresh at each call. *)
        (match static_repr binder with
         | SParam (id, _) as own -> subst := (id, own) :: !subst
         | _ -> ());
        TExists (name, sort, binder, inst body)
    | t -> t
  in
  inst ty

(* After unification, collapse to a concrete Ast type.
   Unbound variables default to int (unconstrained integer) *)
let rec to_ast t =
  match repr t with
  | TBool -> Ast.TypeBool
  | TI8   -> Ast.TypeI8  | TI16 -> Ast.TypeI16 | TI32 -> Ast.TypeI32 | TI64 -> Ast.TypeI64
  | TU8   -> Ast.TypeU8  | TU16 -> Ast.TypeU16 | TU32 -> Ast.TypeU32 | TU64 -> Ast.TypeU64
  | TU16Be -> Ast.TypeU16Be
  | TU32Be -> Ast.TypeU32Be
  | TSrcLoc -> Ast.TypeSrcLoc
  | TIsize -> Ast.TypeIsize
  | TUsize -> Ast.TypeUsize
  | TVoid -> Ast.TypeVoid
  | TPtr   t      -> Ast.TypePtr  (to_ast t)
  | TIo    t      -> Ast.TypeIo   (to_ast t)
  | TArray (t, n) -> Ast.TypeArray (to_ast t, n)
  | TFun (ps, r, effects, _) -> Ast.TypeFn (List.map to_ast ps, to_ast r, effects)
  | TStruct s     -> Ast.TypeNamed s
  | TView (s, args) -> Ast.TypeView (s, List.map static_to_ast args)
  | TVariant (s, args, targs) ->
      Ast.TypeVariant (s, List.map static_to_ast args, List.map to_ast targs)
  | TExists (name, sort, _, body) ->
      Ast.TypeExists (name, sort, to_ast body)
  | TIndexedStruct (s, args) ->
      Ast.TypeIndexed (s, List.map static_to_ast args)
  | TSingleton (base, n) -> Ast.TypeSingleton (to_ast base, static_to_ast n)
  | TRefinedInt (lo, hi, base) -> Ast.TypeRefined (lo, hi, to_ast base, None)
  | TMultiple (n, base) -> Ast.TypeMultiple (n, to_ast base)
  | TSlice (t, n, a) -> Ast.TypeSlice (to_ast t, n, a)
  | TAlignedPtr (n, t) -> Ast.TypeAlignedPtr (n, to_ast t)
  | TRef t -> Ast.TypeRef (to_ast t)
  | TRefMut t -> Ast.TypeRefMut (to_ast t)
  | TTuple ts -> Ast.TypeTuple (List.map to_ast ts)
  | TVar { contents = Unbound _ } -> Ast.TypeI32
  | TVar { contents = Link _ }    -> assert false

and static_to_ast t =
  match static_repr t with
  | SConst n -> Ast.StaticInt n
  | SGlobal name -> Ast.StaticGlobal (name, Lexing.dummy_pos)
  | SEnum (name, case) -> Ast.StaticEnum (name, case)
  | SParam (_, name) -> Ast.StaticName name
  | SVar { contents = SUnbound id } -> Ast.StaticName (Printf.sprintf "__static%d" id)
  | SVar { contents = SLink _ } -> assert false
  | SAdd (a, b) -> Ast.StaticAdd (static_to_ast a, static_to_ast b)
  | SSub (a, b) -> Ast.StaticSub (static_to_ast a, static_to_ast b)
  | SMul (a, b) -> Ast.StaticMul (static_to_ast a, static_to_ast b)

(* -- Output structs passed to codegen ------------------------------------- *)

module StringMap = Map.Make(String)
module IntMap = Map.Make(Int)

type func_info = {
  ret_type    : Ast.type_expr;
  param_types : (string * Ast.type_expr) list;
  local_types : Ast.type_expr StringMap.t;
  bindings    : Local_bindings.resolution;
  binding_types : Ast.type_expr IntMap.t;
  effects     : string list;
  (* Inferred checker effects. These have no runtime representation. *)
}

type enum_info = {
  underlying : Ast.type_expr;         (* u8 / u16 / u32 / u64 *)
  variants   : (string * Exact_int.integer) list;   (* [(variant_name, discriminant_value); ...] *)
}

(* Issue #1249: every sizeof folded into a type position (an array length
   or refinement bound) records the measured type and the number it
   substituted, newest first, so code generation can compare it with the
   LLVM layout. Parser folds carry their source position; a generic fold
   made by monomorphization carries Lexing.dummy_pos. Type_layout.reset
   clears it per compilation. *)
let parser_sizeof_folds : (Lexing.position * Ast.type_expr * int) list ref = ref []

type program_types = {
  globals   : Ast.type_expr StringMap.t;
  functions : func_info StringMap.t;
  structs   : ((string * Ast.type_expr) list * bool * int option) StringMap.t;
    (* fields, is_packed, align_bytes -- see lib/type_inf.ml's senv, which
       this is a direct passthrough of. *)
  enums     : enum_info StringMap.t;
  call_targets : string StringMap.t;
  function_values : string StringMap.t;
  function_def_keys : string StringMap.t;
  separation_conditions : Init_separation_domain.Conditions.t StringMap.t;
  projected_init_requirements : unit StringMap.t;
  (* Ordinary SizeOf nodes map to the frontend's chosen size, or to
     None when layout is deferred. No entry is a separate state. *)
  sizeof_decisions : int option Local_bindings.Expr_table.t;
  (* Same shape for OffsetOf nodes: the frontend offset, or None when
     the layout is deferred to codegen (issue #1545). *)
  offsetof_decisions : int option Local_bindings.Expr_table.t;
  (* The type that an operator except `&&` and `||`, min or max computes at
     (GitHub issues #2350, #1175). A variable in it is settled when
     inference is done, so it is read after that. *)
  operand_bases : ty Local_bindings.Expr_table.t;
  (* The operands of an operator over numbers without a type of their own.
     They take the base type of the result, but not its range
     (GitHub issue #2314). *)
  open_operands : unit Local_bindings.Expr_table.t;
  (* struct name -> ordered field list [(field_name, field_type)] *)
  (* enum name  -> underlying type + variant list                 *)
}

let loc_key (loc : Ast.loc) =
  (* Called for every expression by several walks: concatenation allocates a
     fraction of what [Printf] does (#923). *)
  String.concat ":" [loc.Lexing.pos_fname; string_of_int loc.pos_lnum;
    string_of_int (loc.pos_cnum - loc.pos_bol)]
