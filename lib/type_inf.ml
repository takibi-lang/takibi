open Types

module StringSet = Set.Make (String)
module IntSet = Set.Make (Int)
module IntMap = Map.Make (Int)

(* GitHub issue #310: used to scope guard_narrow_hints' own append to
   error messages that actually name the "unproven" failure shape,
   without needing a structured exception variant just for that check. *)
let contains_substring = Text_search.contains

let is_compiler_builtin = Language_words.is_compiler_builtin

(* GitHub issue #722: codegen lowers a struct literal only where it
   initializes storage -- a `let mut` or global initializer, and the fields
   and elements nested inside one (llvm_gen's init_memory). check_expr is
   reached from many other destinations (assignments, returns, call
   arguments), and a literal accepted there type-checked and then stopped
   codegen with "BUG: StructLit must be handled in gen_stmt". The
   initializer callers set this; every other position is refused here. *)
let owner_prefix_local_initializer = ref None

let with_owner_prefix_local_initializer loc f =
  let saved = !owner_prefix_local_initializer in
  owner_prefix_local_initializer := Some loc;
  Fun.protect ~finally:(fun () -> owner_prefix_local_initializer := saved) f

let is_owner_prefix_field name field =
  match Init_state.owner_prefix name with
  | Some prefix -> field = prefix.owner || field = prefix.extent
  | None -> false

let struct_literal_initializer = ref false

let with_struct_literal_initializer allowed f =
  let saved = !struct_literal_initializer in
  struct_literal_initializer := allowed;
  Fun.protect ~finally:(fun () -> struct_literal_initializer := saved) f

(* A field or element of a literal being initialized: a nested literal is
   still an initializer, anything else is an ordinary expression. *)
let struct_literal_element_allowed (e : Ast.expr) =
  match e.desc with Ast.StructLit _ -> true | _ -> false

let rec count_var_occurrences name (e : Ast.expr) =
  let count_all xs = List.fold_left (fun n x ->
    n + count_var_occurrences name x) 0 xs in
  match e.desc with
  | Ast.Var other -> if other = name then 1 else 0
  | Ast.Call (callee, args) ->
      (if callee = name then 1 else 0) + count_all args
  | Ast.VariantCtor (_, _, payload) -> count_var_occurrences name payload
  | Ast.BinOp (_, left, right) ->
      count_var_occurrences name left + count_var_occurrences name right
  | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x | Ast.Cast (_, x)
  | Ast.FieldGet (x, _) | Ast.Unsafe x -> count_var_occurrences name x
  | Ast.StructLit xs | Ast.TupleLit xs -> count_all xs
  | Ast.Index (base, index) ->
      count_var_occurrences name base + count_var_occurrences name index
  | Ast.SliceOf (base, lo, hi) ->
      count_var_occurrences name base
      + count_var_occurrences name lo + count_var_occurrences name hi
  | Ast.Assign (lhs, rhs) ->
      count_var_occurrences name lhs + count_var_occurrences name rhs
  | Ast.IntLit _ | Ast.BoolLit _ | Ast.StringLit _ | Ast.ByteSliceLit _
  | Ast.ViewLit _
  | Ast.EnumVariant _ | Ast.SizeOf _ | Ast.AlignOf _ | Ast.ContainsStableOwner _
  | Ast.OffsetOf _
  | Ast.EmbedFile _ -> 0

(* Type environment: immutable map from variable name to (type, is_mutable) *)
type tyenv = (ty * bool) StringMap.t

let active_local_bindings : Local_bindings.resolution option ref = ref None
let active_binding_types : (Local_bindings.id, ty) Hashtbl.t = Hashtbl.create 32
let sizeof_decisions : int option Local_bindings.Expr_table.t ref =
  ref (Local_bindings.Expr_table.create 16)
let offsetof_decisions : int option Local_bindings.Expr_table.t ref =
  ref (Local_bindings.Expr_table.create 16)

(* Diagnostic-only inventory for the overflow survey.  The source-position
   key deduplicates an expression if generic expansion or inference visits it
   more than once; ValueFacts.join retains only exclusions common to every
   visit.  Keeping [ty] values here is intentional: inference may
   link a type variable after the expression was first visited, and the report
   should print that final resolved type. *)
type overflow_audit_site = {
  overflow_loc : Lexing.position;
  overflow_op : Ast.binop;
  overflow_lhs : Ast.expr;
  overflow_lhs_ty : ty;
  overflow_rhs : Ast.expr;
  overflow_rhs_ty : ty;
  mutable overflow_lhs_facts : Value_facts.t option;
  mutable overflow_rhs_facts : Value_facts.t option;
}

let overflow_audit_table :
    ((string * int * int * Ast.binop), overflow_audit_site) Hashtbl.t =
  Hashtbl.create 128

let overflow_audit_sites () =
  Hashtbl.to_seq_values overflow_audit_table |> List.of_seq

let active_overflow_audit_sites : overflow_audit_site list ref = ref []

(* GitHub issue #639 (#637 stage 0): every place a raw pointer is
   dereferenced. `unsafe` gates only the moment a pointer is minted, so once
   a `*T` exists `p.field`, `*p` and `p[i]` compile anywhere and nothing
   counted them. This table is what `--facts rawderef.tsv` writes and
   scripts/buildcheck_raw_deref_ratchet.py reads. A text scan cannot tell a
   raw pointer from a slice, an array or a `&T` reference, and the type
   checker can, which is why the record is made here.

   A site is a dereference of a plain `*T`, an `*io T` (listed as "io") or an
   `*align(N) T` (listed as "aligned"), in one of six forms: a read (`deref`
   `*p`, `field` `p.f`, `index` `p[i]`) or a store through the pointer
   (`store-deref`, `store-field`, `store-index`). References (`&T`, `&mut
   T`), slices, arrays and indexed owners are not raw pointers and are not
   recorded. Keyed by position and form, so a generic function checked more
   than once counts once. *)
type raw_deref_site = {
  raw_file : string;
  raw_loc : Lexing.position;
  raw_function : string;
  raw_form : string;
  raw_pointer : string;
}

let raw_deref_table :
    ((string * int * int * string), raw_deref_site) Hashtbl.t =
  Hashtbl.create 1024

let raw_deref_sites () =
  Hashtbl.to_seq_values raw_deref_table |> List.of_seq

let active_audit_function : string ref = ref "<global>"

module UnsafeSites = Map.Make (struct
  type t = string * int * int
  let compare = compare
end)

(* Explicit assertion sites are separate from propagated unsafe effects. *)
let unsafe_site_table : (Lexing.position * string) UnsafeSites.t ref =
  ref UnsafeSites.empty

let unsafe_authority_sites () = UnsafeSites.bindings !unsafe_site_table |> List.map snd

let record_unsafe_authority loc =
  let key = (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum - loc.pos_bol) in
  unsafe_site_table := UnsafeSites.add key (loc, !active_audit_function) !unsafe_site_table

(* Taking a reference to a raw pointer's field asserts storage validity even
   when no value is loaded. Keep it separate from dereference counts and from
   explicit unsafe syntax so confinement cannot miss this implicit mint. *)
let raw_reference_mint_table : (Lexing.position * string) UnsafeSites.t ref =
  ref UnsafeSites.empty

let raw_reference_mint_sites () =
  UnsafeSites.bindings !raw_reference_mint_table |> List.map snd

(* Optional source report from the ownership flow used by lock-order checking.
   Include shadowed owners through declared paths, not only visible names.
   Keep empty sites too: absence of a row must not mean "no guard held".
   Revisited sites join conservatively, as loop/branch analysis may visit one
   source call with more than one incoming ownership state. *)
type held_guard = {
  held_binding : string;
  held_binding_id : int;
  held_type : string;
  held_rank : int;
  held_lock : string;
  held_definite : bool;
}

type held_guard_site = {
  held_loc : Lexing.position;
  held_caller : string;
  held_callee : string;
  held_guards : held_guard list;
}

module HeldGuardSites = Map.Make (struct
  type t = string * int * int * string * string
  let compare = Stdlib.compare
end)

let held_guard_audit_enabled = ref false
let set_held_guard_audit_enabled enabled = held_guard_audit_enabled := enabled
let held_guard_table = ref HeldGuardSites.empty
let held_guard_sites () = List.map snd (HeldGuardSites.bindings !held_guard_table)

let record_held_guard_site site =
  let loc = site.held_loc in
  let key = (Ast.source_file_of_loc loc, loc.pos_lnum, loc.pos_cnum,
             site.held_caller, site.held_callee) in
  let guard_key g = (g.held_binding_id, g.held_binding, g.held_type,
                     g.held_rank, g.held_lock) in
  let guards = match HeldGuardSites.find_opt key !held_guard_table with
    | None -> site.held_guards
    | Some previous ->
        let all = List.sort_uniq (fun a b -> compare (guard_key a) (guard_key b))
          (previous.held_guards @ site.held_guards) in
        List.map (fun g ->
          let definite in_guards = List.exists (fun other ->
            guard_key other = guard_key g && other.held_definite) in_guards in
          { g with held_definite = definite previous.held_guards
                                   && definite site.held_guards }) all
  in
  held_guard_table := HeldGuardSites.add key
    { site with held_guards = guards } !held_guard_table

(* GitHub issue #1350 slice 3: a call made while a PreemptOff token (or a
   value carrying one) is live in the caller and not handed to that call,
   whose callee may block. Rejected at the end of infer_program. *)

(* GitHub issue #1387: the call's source name rides along, so the check
   rebuilds the call and asks summarize_effect_body what it contributes. *)
let span_call_table : (Ast.loc * string * int * string * string * string * bool * string) list ref = ref []

(* GitHub issue #1008 s2: a public CpuHere mint in the authority file,
   raised after the bodies so a more specific refusal (an authority escaping
   its preempt_off block) is reported first. *)
let public_mint_rejections : (Ast.loc * string) list ref = ref []

let merge_overflow_audit_facts left right =
  match left, right with
  | Some a, Some b
    when Value_facts.same_base a.Value_facts.base b.Value_facts.base ->
      Some (Value_facts.join a b)
  | _ -> None

(* First Value_facts consumer: type checking records a positive nonzero
   proof for each divisor expression it can settle.  Code generation reads
   this decision before its legacy fallback, allowing migration one proof
   source at a time without changing permissive or trap-rejecting behavior. *)
let divisor_proven_nonzero_at : (Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 64
let signed_division_overflow_proven_safe_at :
    (Lexing.position, unit) Hashtbl.t = Hashtbl.create 32
let array_index_proven_in_bounds_at : (Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 64
let runtime_slice_index_proven_at : (string * Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 64
let arithmetic_array_index_proven_at : (string * Lexing.position, unit) Hashtbl.t = Hashtbl.create 16
let active_runtime_bounds_key = ref ""
let pending_refined_field_stores : (int * int) Local_bindings.Expr_table.t StringMap.t ref =
  ref StringMap.empty

(* The later path check models stable usize locals and their pure arithmetic.
   Keep other expressions, including casts and field loads, on the ordinary
   type-checking path. *)
let rec affine_store_rhs (e : Ast.expr) = match e.desc with
  | Ast.Var _ | Ast.IntLit _ -> true
  | Ast.BinOp ((Ast.Add | Ast.Sub | Ast.Mul), lhs, rhs) ->
      affine_store_rhs lhs && affine_store_rhs rhs
  | _ -> false

(* GitHub issue #797: why an index's range fact was not available, keyed
   like the proof tables (bounds key, index location). llvm_gen.ml appends
   it to the trap-site report; it is part of that error, not
   a separate diagnostic. while_fact_drops lists, innermost-first, the
   names whose enclosing while-condition fact was dropped and the location
   of the top-level body statement that dropped it. *)
let range_fact_unavailable_at : (string * Lexing.position, string) Hashtbl.t =
  Hashtbl.create 16
let while_fact_drops : (string * Lexing.position) list ref = ref []
let refined_cast_proven_in_bounds_at : (Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 64
let active_binding_exclusions : Value_facts.integer list IntMap.t ref =
  ref IntMap.empty
let active_parameter_bindings = ref IntSet.empty
let binding_fact_sources : (Local_bindings.id, Ast.expr * ty) Hashtbl.t =
  Hashtbl.create 64
let intrinsic_nonzero_at : (Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 32

let record_stmt_binding_type (stmt : Ast.stmt) slot ty =
  match !active_local_bindings with
  | None -> ()
  | Some resolution ->
      (match List.nth_opt (Local_bindings.ids_for_stmt resolution stmt) slot with
       | Some id -> Hashtbl.replace active_binding_types id ty
       | None -> ())

(* Struct environment: maps struct name to (ordered field list, is_packed,
   align_bytes) -- is_packed/align_bytes are needed by const_type_size/
   const_field_offset below (see their comment for why). *)
type senv = ((string * Ast.type_expr) list * bool * int option) StringMap.t

(* Static names written in one function share a rigid scope while its body
   is checked. Function signatures stored in fenv use a separate rigid
   scope and are instantiated freshly at each call site. *)
let active_static_scope : static_scope option ref = ref None

(* GitHub issue #672: a function's `where` constraints, by overload key. The
   template is the function's own type with one more parameter, a TView
   named "__where" whose static arguments are each clause's two sides,
   built in the SAME static scope as the parameters. Instantiating the
   template and unifying its parameters with the call's instantiated ones
   is what ties the clause's names to the call's statics. *)
let function_where : (string, Ast.where_cmp list * ty) Hashtbl.t =
  Hashtbl.create 16

(* GitHub issue #131 slice 3: for a function returning `-> &mut T @ n`,
   its parameter types with one more component, a TView whose one static
   is n, built in the parameters' static scope. Instantiating it and
   unifying the parameters with a call's arguments names the holder a
   guarded_by place's `self` refers to. *)
let function_holder : (string, ty) Hashtbl.t = Hashtbl.create 16

let where_cmp_text = function Ast.WhereLt -> "<" | Ast.WhereLe -> "<="

let runtime_bounds_regions = ref StringSet.empty
let is_bounds_region name = StringSet.mem name !runtime_bounds_regions
let runtime_bounds = ref Runtime_bounds.empty
let runtime_bounds_address_taken = ref []

(* Normalized static expressions are opaque graph nodes: normalization
   identifies the existing Region tail count n-k, but the graph neither
   evaluates runtime arithmetic nor infers an inequality from it. *)
let bounds_static_node term =
  try
    let poly, _ = static_poly term in
    Some (Runtime_bounds.Static poly)
  with Unify_error _ -> None

(* GitHub issue #807: overflow-checked arithmetic on the checker's own
   native ints, so a product of two large bounds cannot wrap inside the
   compiler and fabricate a small (false) bound. None means "too large to
   reason about here"; every caller then drops the proof. *)
let checked_mul a b =
  if a = 0 || b = 0 then Some 0
  else if (a = -1 && b = min_int) || (b = -1 && a = min_int) then None
  else
    let p = a * b in
    if p / b = a then Some p else None

let checked_add a b =
  let s = a + b in
  if (a >= 0) = (b >= 0) && (s >= 0) <> (a >= 0) then None else Some s

(* Exclusive upper limit of the values a base type represents, for the
   range base check and the product rule below. usize/isize follow the configured pointer width
   (32 bits in inference-only unit tests, the conservative choice).
   Bases with no ordinary arithmetic (wire-endian) give None. *)
let product_limit_of_base_bits ~signed bits =
  if bits >= 63 then max_int
  else if signed then 1 lsl (bits - 1)
  else 1 lsl bits

let product_limit_of_ty = function
  | TU8 -> Some 256 | TU16 -> Some 65536
  | TU32 -> Some (product_limit_of_base_bits ~signed:false 32)
  | TU64 -> Some max_int
  | TI8 -> Some 128 | TI16 -> Some 32768
  | TI32 -> Some (product_limit_of_base_bits ~signed:true 32)
  | TI64 -> Some max_int
  | TUsize ->
      Some (product_limit_of_base_bits ~signed:false (Target_info.pointer_bit_width ()))
  | TIsize ->
      Some (product_limit_of_base_bits ~signed:true (Target_info.pointer_bit_width ()))
  | _ -> None

let checked_sub a b =
  if b = min_int then None else checked_add a (- b)

(* GitHub issue #807 follow-up and #935: a propagated range [lo, hi) is
   kept only when the checker computed it without overflow (lo/hi are
   Some) and it lies inside the base's representable values, so the
   machine operation at the base width cannot have wrapped. For an
   unsigned base that means lo >= 0: an unsigned Sub whose interval can go
   below zero wraps to a huge value, and keeping {lo..<hi} with lo < 0
   would let max(a - b, 0) -- an unsigned compare that returns the wrapped
   value -- prove an index (#935). A negative lo is kept only on a base
   known to be signed. Every arithmetic rule builds its result range
   through refined_or_base (scripts/check_refined_range_constructor.py).
   Sync rule: lib/llvm_gen.ml's Add/Sub/Mul ranges use this same
   function. *)
let range_within_base base lo hi =
  match lo, hi with
  | Some lo, Some hi when lo < hi ->
      let signed = (match base with
        | TI8 | TI16 | TI32 | TI64 | TIsize -> true | _ -> false) in
      if lo < 0 && not signed && not !Range_obligation.fault_unsigned_negative_lo then None
      else
        (match product_limit_of_ty base with
         | None -> Some (lo, hi)
         | Some limit ->
             if hi <= limit && lo >= - limit then Some (lo, hi) else None)
  | _ -> None

(* GitHub issue #952: the width and signedness the machine operation on a
   base runs at, for the range obligation each derived range emits. *)
let obligation_width base = match repr base with
  | TU8 -> Some (8, false) | TU16 -> Some (16, false)
  | TU32 -> Some (32, false) | TU64 -> Some (64, false)
  | TI8 -> Some (8, true) | TI16 -> Some (16, true)
  | TI32 -> Some (32, true) | TI64 -> Some (64, true)
  | TUsize -> Some (Target_info.pointer_bit_width (), false)
  | TIsize -> Some (Target_info.pointer_bit_width (), true)
  | _ -> None

let obligation_operand t = match repr t with
  | TRefinedInt (lo, hi, _) -> Range_obligation.Range (lo, hi)
  | _ -> Range_obligation.Any

(* ~ob names the source site, the rule, and the operands the range was
   derived from; every call in the refined-range rules passes it
   (scripts/check_refined_range_constructor.py), so each derived range is
   re-checked by z3 under --facts rangeobl (#952). *)
(* GitHub issue #952: Const_env folds on the checker's native ints; a fold
   is the machine's value only when nothing wraps at the base's width
   (Const_env.folded_value_within). None for a base without one. *)
let fold_limits_of_bits ~signed bits =
  let limit = product_limit_of_base_bits ~signed bits in
  if signed then (- limit, limit) else (0, limit)

(* ?bound: [e] is an exclusive upper bound (a for-loop's hi), which may be
   one past the base's largest value. *)
let fold_at_base ?(bound = false) base e =
  (* fold-not-proof: fault control only (#960), plants #956's native fold
     so the range obligation control shows z3 refutes it. *)
  if !Range_obligation.fault_native_fold then Const_env.folded_value e else
  match repr base with
  | TI8 | TI16 | TI32 | TI64 | TIsize | TU8 | TU16 | TU32 | TU64 | TUsize ->
      (match product_limit_of_ty (repr base) with
       | Some limit ->
           let signed = (match repr base with
             | TI8 | TI16 | TI32 | TI64 | TIsize -> true | _ -> false) in
           Const_env.folded_value_within (if signed then - limit else 0)
             (if bound && limit < max_int then limit + 1 else limit) e
       | None -> None)
  | TVar _ ->
      (* A literal-only operand whose type is not resolved yet (#791's
         refined-argument context): accept only a fold every base agrees
         on (Const_env.folded_value_unresolved, #956). *)
      Const_env.folded_value_unresolved e
  | _ -> None

(* GitHub issue #961: the compile-time value of a bare literal or const
   leaf (Const_env.bound_value's shapes) at [base]'s width. bound_value
   reads a literal's 64-bit pattern as a native int, so
   0xFFFFFFFFFFFFFFFF reads as -1: that is the machine's value at i64 and
   not at u64. Every proof path reads a leaf through here,
   never through a raw Const_env.bound_value
   (scripts/check_proof_fold_width.py). *)
let bound_at_base ?bound base (e : Ast.expr) =
  (* fold-not-proof: fault control only (#960), plants #961's native leaf
     reading so the range obligation control shows z3 refutes it. *)
  if !Range_obligation.fault_native_leaf then Const_env.bound_value e else
  match e.Ast.desc with
  | Ast.IntLit _ | Ast.Var _ -> fold_at_base ?bound base e
  | _ -> None

let refined_or_base ?ob base lo hi =
  match range_within_base (repr base) lo hi with
  | Some (lo, hi) ->
      (match ob, obligation_width base with
       | Some (loc, rule, a, b), Some (bits, signed)
         when !Range_obligation.enabled ->
           Range_obligation.record loc
             { Range_obligation.rule; a; b; bits; signed;
               type_name = Types.to_string (repr base); lo; hi }
       | _ -> ());
      TRefinedInt (lo, hi, base)
  | None -> base

(* GitHub issue #807: {a..<b} * {c..<d} for two refined factors. Sound
   only when both factors are non-negative (a >= 0, c >= 0): then the
   product is monotone in each factor, its minimum is a*c and its maximum
   (b-1)*(d-1). The products use checked_mul, so the checker's own
   arithmetic cannot wrap, and the caller builds the range through
   refined_or_base, which drops it unless the maximum fits the base -- so
   the machine multiplication cannot wrap either. A factor with a negative
   bound gives (None, None): no range (no use yet; the four-corner rule
   would also have to reason about the sign of the machine product). Sync
   rule: lib/llvm_gen.ml's Mul range uses this same function. *)
let refined_product_range a b c d =
  if a < 0 || c < 0 || b <= a || d <= c then (None, None)
  else
    (checked_mul a c,
     Option.bind (checked_mul (b - 1) (d - 1)) (fun t -> checked_add t 1))

(* GitHub issue #807: the least value of c * x1 * ... * xn over the atoms'
   inclusive intervals, for a where-clause monomial of any degree. Only
   when every atom is non-negative (then the product is monotone, and its
   extremes are the products of the lower and of the upper bounds); None
   on a missing or negative interval or on checker overflow. *)
let monomial_lower_bound bounds c atoms =
  let rec fold lo hi = function
    | [] -> Some (lo, hi)
    | k :: rest ->
        (match Hashtbl.find_opt bounds k with
         | Some (klo, khi) when klo >= 0 && khi >= klo ->
             (match checked_mul lo klo, checked_mul hi khi with
              | Some lo, Some hi -> fold lo hi rest
              | _ -> None)
         | _ -> None) in
  match fold 1 1 atoms with
  | Some (plo, phi) -> checked_mul c (if c > 0 then plo else phi)
  | None -> None

(* Constant/interval fast paths complement the order graph. The existing
   normalized difference must have a non-negative lower bound, or a stable
   relational path must discharge the obligation. No runtime fallback. *)
let check_where_clause ~defer loc fname bounds names relations cmp a b =
  let relational = match bounds_static_node a, bounds_static_node b with
    | Some a, Some b -> Runtime_bounds.proves relations a cmp b
    | _ -> false in
  let describe s = match static_atom_key s with
    | Some k -> (match Hashtbl.find_opt names k with Some n -> n | None -> static_to_string s)
    | None -> static_to_string s in
  let diff = SSub (b, a) in
  let diff = match cmp with Ast.WhereLt -> SSub (diff, SConst 1) | Ast.WhereLe -> diff in
  let (poly, _) = static_poly diff in
  let lower = List.fold_left (fun acc (m, c) ->
    match acc, m with
    | None, _ -> None
    | Some s, [] -> checked_add s c
    | Some s, [ k ] ->
        (match Hashtbl.find_opt bounds k with
         | Some (lo, hi) ->
             (match checked_mul c (if c > 0 then lo else hi) with
              | Some t -> checked_add s t
              | None -> None)
         | None -> None)
    | Some s, atoms ->
        (* GitHub issue #807: degree >= 2, non-negative atoms only. *)
        (match monomial_lower_bound bounds c atoms with
         | Some t -> checked_add s t
         | None -> None)) (Some 0) poly in
  match lower with
  | _ when relational -> ()
  | Some l when l >= 0 -> ()
  | Some _ when List.for_all (fun (m, _) -> m = []) poly ->
      raise (TypeError (loc, Printf.sprintf
        "%s requires %s %s %s, which is false here"
        fname (describe a) (where_cmp_text cmp) (describe b)))
  | _ ->
      let diagnostic = Printf.sprintf
        "%s requires %s %s %s, which cannot be shown here; pass a constant, \
         a value whose refinement proves it, or use the run-time checked form"
        fname (describe a) (where_cmp_text cmp) (describe b) in
      if not (defer diagnostic) then raise (TypeError (loc, diagnostic))

let value_static_identities : static_term StringMap.t ref = ref StringMap.empty
(* GitHub issue #755: the current function's parameters that its body never
   writes (Ast.written_names: no assignment, no `&`, no rebinding). *)
let unwritten_params : StringSet.t ref = ref StringSet.empty
let rec is_integer_ty t =
  match repr t with
  | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64 | TIsize | TUsize -> true
  | TRefinedInt (_, _, b) | TMultiple (_, b) | TSingleton (b, _) -> is_integer_ty b
  | _ -> false
(* Per-function identities for the stable syntactic places supported by the
   first addr slice: &name and &name.field chains. *)
let place_static_identities : static_term StringMap.t ref = ref StringMap.empty
let global_address_names : StringSet.t ref = ref StringSet.empty
let locally_bound_names : StringSet.t ref = ref StringSet.empty
(* Immutable array storage is identified by its actual environment binding,
   not just its name: a local shadow must not hide the root after its scope.
   Keep unresolved globals too: embed_file and array copies learn their array
   type during global initialization, before a later initializer uses them. *)
let immutable_global_array_bindings : (ty * bool) StringMap.t ref = ref StringMap.empty

let immutable_global_array tyenv (e : Ast.expr) = match e.desc with
  | Ast.Var name ->
      (match StringMap.find_opt name tyenv,
             StringMap.find_opt name !immutable_global_array_bindings with
       | Some ((ty, _) as entry), Some global when entry == global ->
           (match repr ty with TArray _ -> Some name | _ -> None)
       | _ -> None)
  | _ -> None

let reject_immutable_array_decay tyenv (e : Ast.expr) =
  match immutable_global_array tyenv e with
  | Some name -> raise (TypeError (e.loc, Printf.sprintf
      "immutable global array '%s' cannot decay to a writable pointer; \
       read an element or use a readonly slice" name))
  | None -> ()
(* The immutable binders a `LetMatch` (let-match, let-else) made in the current
   function, as their tyenv entries. Such a binder is immutable afterwards but
   codegen stores it in a stack slot, so unlike another immutable binding it has
   an address (#1279). The entry, compared physically, rather than the name: a
   later or an enclosing immutable `let` of that name has its own entry, and
   tyenv's scoping decides which of them a use means (#1281). *)
let let_match_binder_entries : (string * (ty * bool)) list ref = ref []
let active_readonly_borrows : StringSet.t ref = ref StringSet.empty
(* GitHub issue #1159 rule 1: the current function's parameters of type
   `borrow MachineStopped[...]`, the authorities stopped_read accepts. *)
let active_stop_borrows : StringSet.t ref = ref StringSet.empty
(* The new store additionally checks actual global binding identity. *)
let active_stopped_globals : (ty * bool) StringMap.t ref = ref StringMap.empty
let stop_authority_name = "MachineStopped"
(* The root `g[i]` of each stopped_read place, keyed by the index's loc: the
   one per_cpu index the CpuHere rule lets through. *)
let stopped_read_indices : (string * int, unit) Hashtbl.t = Hashtbl.create 8
let function_param_modes : Ast.type_expr option list StringMap.t ref =
  ref StringMap.empty

(* GitHub issue #296: names any statement in the CURRENT (innermost)
   enclosing statement list writes to (Ast.written_names -- already used
   by if-condition narrowing's own then-branch kill logic, and already
   correctly covers nested Assigns, &mut aliasing, and same-name `let`
   re-declarations, not just a bare top-level `name = e;`). Set by each
   statement-list fold site (Block, function body, If's then/else,
   While/For/ForEach's body, Match/LetMatch arms) to written_names of
   the list about to be folded, save/restore around that fold exactly
   like active_static_scope above -- so by the time a NESTED If's own
   continuation-narrowing logic reads this ref, it reflects the
   INNERMOST enclosing list, correctly modeling lexical nesting.
   Consulted ONLY by the If case below, to decide whether a MUTABLE
   binding's early-return-guard narrowing can survive into the
   fallthrough continuation without risking a later sibling assignment
   invalidating it -- see that case's own comment for why the mut-only
   restriction this ref replaces was needed in the first place, and why
   this is sound (deliberately over-approximate: it uses "written
   ANYWHERE in the enclosing list", not the precise suffix after this
   exact If, which only ever makes narrowing MORE conservative, never
   less). *)
let enclosing_future_writes : StringSet.t ref = ref StringSet.empty

(* GitHub issue #328: mirrors lib/llvm_gen.ml's own unsafe_use_marker/
   unsafe_lint_active mechanism (that file's own "unnecessary unsafe" lint,
   GitHub issue #315), but for the PURE type-checker-level unsafe gates
   (check_kinded_ptr_cast_needs_unsafe, check_aligned_ptr_cast_needs_unsafe,
   check_io_ptr_cast_needs_unsafe, check_io_ptr_literal_needs_unsafe) that
   llvm_gen.ml's own codegen-side marker cannot see on its own -- those are
   pure type-checker rejections with no codegen footprint to hook a
   note_unsafe_use() call into. This was a real, repeated bug source (see
   issue #328's own history: the *io category needed a codegen-side
   note_unsafe_use() call independently rediscovered and placed at the
   right spot TWICE, in two different code shapes, for the SAME
   type-checker-level requirement -- and the affine/linear-opaque-cast
   category had NO coverage at all, a gap SPEC.md explicitly documented).
   Every check_*_needs_unsafe function now records into
   type_checker_unsafe_use_marker (via note_type_checker_unsafe_use) at
   the exact point it decides unsafe_depth > 0 satisfies its requirement --
   no codegen-side involvement needed, so any FUTURE check_*_needs_unsafe
   gate gets correct lint coverage automatically, by construction.

   type_checker_consumed_unsafe_at then records, per statement/expression
   location, whether anything AT OR UNDER that location consumed one of
   these type-checker-only justifications -- populated below by
   fold_stmts_with_future_writes (per statement, mirroring llvm_gen.ml's
   own run_stmts_with_future_writes) and by infer_expr's Unsafe case (as a
   single unit, mirroring llvm_gen.ml's own Unsafe-expr codegen case).
   lib/llvm_gen.ml's existing "unnecessary unsafe" report sites consult
   this table as an ADDITIONAL OR'd-in signal (see its own comment at
   record_unnecessary_unsafe's call sites), so a statement/expression whose
   ONLY justification is one of these type-checker-only categories is not
   wrongly flagged "unnecessary" by llvm_gen.ml's own, codegen-blind
   marker -- the false positive this issue's own history describes. This
   file never reads type_checker_consumed_unsafe_at itself. *)
let type_checker_unsafe_use_marker = ref 0
let note_type_checker_unsafe_use () = incr type_checker_unsafe_use_marker
let type_checker_lint_active = ref false
let type_checker_consumed_unsafe_at : (Lexing.position, unit) Hashtbl.t =
  Hashtbl.create 16

(* Drop-in replacement for `List.fold_left f init stmts` that keeps
   enclosing_future_writes correct at every step. Sets it to
   written_names of the SUFFIX strictly after the statement about to be
   processed (never the statement itself or anything before it) --
   critical, since Ast.written_names' own Let case adds the declared
   name to its result (by design, for narrow_from_cond's kill-set use;
   see its own comment), so using it over the WHOLE list (this file's
   first attempt) flagged a variable as "future-written" by its OWN
   declaring `let`, permanently defeating narrowing for every local.
   Re-set fresh before EVERY element rather than saved/restored around
   the whole fold: a nested statement's own recursive use of this same
   function (its own If/Block/etc. case processing a nested body) freely
   overwrites the ref for its own duration and this function's next step
   simply overwrites it again with the CORRECT value for this list's own
   next position -- no stack or restore needed, since every genuine use
   site (the If case below) captures the ref's value into a local BEFORE
   recursing into its own then/else bodies, rather than re-reading the
   ref afterward once nested processing may have left it in an unrelated
   state. *)
let fold_stmts_with_future_writes
    (f : 'a -> Ast.stmt -> 'a) (init : 'a) (stmts : Ast.stmt list) : 'a =
  let saved_exclusions = !active_binding_exclusions in
  let saved_bounds = !runtime_bounds in
  let rec go acc = function
    | [] -> acc
    | s :: rest ->
        enclosing_future_writes := StringSet.of_list (Ast.written_names rest);
        runtime_bounds := Runtime_bounds.without
          (Runtime_bounds.rebind_names [s]) !runtime_bounds;
        (* GitHub issue #328: this is the single choke point every
           statement list in this file passes through (Block, UnsafeBlock,
           If's branches, While, For, ...), mirroring exactly why
           llvm_gen.ml hooks its own per-statement "unnecessary unsafe"
           check into its analogous run_stmts_with_future_writes rather
           than at each individual statement-list call site. Only active
           inside an UnsafeBlock (type_checker_lint_active, set there) --
           a statement outside any unsafe scope can never be "unnecessarily
           unsafe", so checking it would be meaningless overhead. *)
        let acc' =
          if !type_checker_lint_active then begin
            let before = !type_checker_unsafe_use_marker in
            let acc' = f acc s in
            if !type_checker_unsafe_use_marker <> before then
              Hashtbl.replace type_checker_consumed_unsafe_at s.loc ();
            acc'
          end else f acc s
        in
        go acc' rest
  in
  Fun.protect
    ~finally:(fun () ->
      active_binding_exclusions := saved_exclusions;
      runtime_bounds := saved_bounds)
    (fun () -> go init stmts)

let view_kinds : (string, Ast.opaque_kind) Hashtbl.t = Hashtbl.create 8
let view_params : (string, Ast.static_param list) Hashtbl.t = Hashtbl.create 8
let variant_defs : (string, (string * Ast.type_expr option) list) Hashtbl.t =
  Hashtbl.create 8
let variant_kinds : (string, Ast.opaque_kind) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #345: variant name -> its declared static parameters,
   the exact counterpart of view_params above. Empty for every variant
   that does not declare any, which is all of them outside issue #344's
   pool. *)
let variant_params : (string, Ast.static_param list) Hashtbl.t = Hashtbl.create 8
let must_use_variants : (string, unit) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #732: generic variant name -> its type parameter names. *)
let generic_variant_params : (string, string list) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #732: the instance each constructor, case name or match
   of a generic variant used, keyed by the node's location, resolved to
   AST types once checking ends (Generic_variant names the layout). *)
let generic_variant_sites : (string, string * ty list) Hashtbl.t = Hashtbl.create 8

let record_generic_variant_site loc vtype targs =
  if targs <> [] then
    Hashtbl.replace generic_variant_sites (loc_key loc) (vtype, targs)

(* GitHub issue #1651 (D67): `match *p` with `p: borrow &V`, keyed by the
   subject expression's location. Its struct payloads bind as `&Payload`
   into the variant's storage; nothing is copied. *)
let match_through_reference : (string, unit) Hashtbl.t = Hashtbl.create 8

let is_match_through_reference (e : Ast.expr) =
  Hashtbl.mem match_through_reference (loc_key e.loc)

let generic_variant_site_instance (loc : Ast.loc)
    : (string * Ast.type_expr list) option =
  Option.map (fun (vtype, targs) ->
    (vtype, List.map (fun t -> Types.to_ast (repr t)) targs))
    (Hashtbl.find_opt generic_variant_sites (loc_key loc))

let generic_variant_site_instances () : (string * Ast.type_expr list) list =
  let resolve (vtype, targs) =
    (vtype, List.map (fun t -> Types.to_ast (repr t)) targs) in
  Hashtbl.fold (fun _ site acc -> resolve site :: acc) generic_variant_sites []
  @ List.map resolve !Types.generic_variant_instances_seen

(* Fresh type arguments for a generic variant's instance, [] otherwise. *)
let fresh_variant_type_args vtype =
  match Hashtbl.find_opt generic_variant_params vtype with
  | None -> []
  | Some params -> List.map (fun _ -> fresh ()) params

(* Resolve a payload schema with the variant's type parameters bound to
   [targs]. *)
let with_variant_type_args vtype targs f =
  match Hashtbl.find_opt generic_variant_params vtype with
  | None -> f ()
  | Some params ->
      if List.length params <> List.length targs then
        raise (TypeError (Lexing.dummy_pos, Printf.sprintf
          "variant '%s' expects %d type argument(s), got %d"
          vtype (List.length params) (List.length targs)));
      let saved = !Types.type_param_bindings in
      Types.type_param_bindings := List.combine params targs @ saved;
      Fun.protect ~finally:(fun () -> Types.type_param_bindings := saved) f

(* GitHub issue #345: bind an indexed variant's own declared static
   parameters to fresh metavariables in `scope`, and return them in
   declaration order so the caller can use them as the resulting
   TVariant's static arguments. Fresh rather than rigid because a
   constructor never names them: `TakeResult::Got(o)` determines `pool`
   only by unifying the case's payload schema against `o`'s own type, and
   a case with no payload (`TakeResult::Empty`) determines it later, when
   the whole variant value meets its declared destination type. Returns
   [] for every variant that declares no static parameters. *)
let bind_variant_static_params scope vtype =
  match Hashtbl.find_opt variant_params vtype with
  | None | Some [] -> []
  | Some params ->
      List.map (fun (name, _sort) ->
        let term = fresh_static () in
        bind_static scope name term;
        term) params

let of_ast_in_decl_scope scope t =
  of_ast_in_scope scope t

let of_ast t = match !active_static_scope with
  | Some scope -> of_ast_in_decl_scope scope t
  | None -> Types.of_ast t

let of_ast_opt = function Some t -> of_ast t | None -> fresh ()

(* Scoped callback contracts are source-level parameter contracts. They
   currently borrow indexed runtime owners; erased-view function pointers
   and retaining callback values keep their existing rejection. *)
let scoped_callback_signature = function
  | Ast.TypeFn (args, ret, effects)
    when List.exists (function Ast.TypeBorrow (Ast.TypeIndexed _) -> true | _ -> false) args ->
      Some (args, ret, effects)
  | _ -> None

type region_return_kind = RegionSlice | RegionPointer | RegionGuard

let region_return_annotation = function
  | Ast.TypeSingleton (((Ast.TypeSlice _) as base), arg) ->
      Some (base, arg, RegionSlice)
  | Ast.TypeSingleton
      (((Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _) as base), arg) ->
      Some (base, arg, RegionPointer)
  | Ast.TypeSingleton (((Ast.TypeIndexed _ | Ast.TypeView _) as base), arg) ->
      Some (base, arg, RegionGuard)
  | _ -> None

let region_kind_word = function
  | RegionSlice -> "slice"
  | RegionPointer -> "pointer"
  | RegionGuard -> "guard"

(* An authority-derived annotation on a slice, pointer or linear guard return
   (`-> [u8; 1514..] @ desc` / `-> *Shared @ lock` / `-> Guard[l] @ phase`)
   is checker-only: it feeds the region_return side table consumed by
   check_affine_func's taint tracking, and must stay invisible to HM
   unification, call_returns, the singleton machinery, and codegen. Strip
   it here -- these two ret_of_ast_opt* helpers are the ONLY places a
   FuncDef's raw ret_type enters HM typing, so any future new consumer of
   the raw AST return type must strip too. *)
let strip_region_return = function
  | Some t ->
      (match region_return_annotation t with
       | Some (base, _, _) -> Some base
       | None -> Some t)
  | None -> None

let ret_of_ast_opt t =
  match strip_region_return t with Some t -> of_ast t | None -> TVoid

let of_ast_opt_in_decl_scope scope = function
  | Some t -> of_ast_in_decl_scope scope t
  | None -> fresh ()

let ret_of_ast_opt_in_decl_scope scope t =
  match strip_region_return t with
  | Some t -> of_ast_in_decl_scope scope t
  | None -> TVoid

let indexed_struct_params : (string, Ast.static_param list) Hashtbl.t =
  Hashtbl.create 8

(* GitHub issue #131: (struct, field) pairs that store a linear indexed
   owner under a linear struct. *)
let stored_owner_fields : (string * string, unit) Hashtbl.t = Hashtbl.create 8

(* A struct type that holds a stored owner field: dropping it would drop
   the owner, so even a `sink` of it must move the field out. *)
let holds_stored_owner ty =
  match ty with
  | Ast.TypeIndexed (sname, _) ->
      Hashtbl.fold (fun (s, _) () acc -> acc || s = sname) stored_owner_fields false
  | _ -> false

let indexed_struct_kinds : (string, Ast.opaque_kind) Hashtbl.t =
  Hashtbl.create 8

(* Concrete return ties use the same declaration identity as ordinary
   static addr arguments. Their source locations are for diagnostics. *)
let region_return_authority_indices arg params =
  let matches = match arg with
    | Ast.StaticName name -> fun _ args -> List.mem (Ast.StaticName name) args
    | Ast.StaticGlobal _ ->
        let scope = create_static_scope () in
        let target = Types.static_of_ast scope arg in
        fun kind args ->
          kind = Some Ast.KindLinear && List.exists (function
            | Ast.StaticGlobal _ as identity ->
                Types.static_of_ast scope identity = target
            | _ -> false) args
    | _ -> fun _ _ -> false
  in
  List.filter_map Fun.id (List.mapi (fun index (_, ty) -> match ty with
    | Some (Ast.TypeBorrow (Ast.TypeIndexed (name, args)))
    | Some (Ast.TypeBorrowMut (Ast.TypeIndexed (name, args)))
      when matches (Hashtbl.find_opt indexed_struct_kinds name) args -> Some index
    | Some (Ast.TypeBorrow (Ast.TypeView (name, args)))
    | Some (Ast.TypeBorrowMut (Ast.TypeView (name, args)))
      when matches (Hashtbl.find_opt view_kinds name) args -> Some index
    | _ -> None) params)

let field_type_for_instance sname args field_ast =
  match Hashtbl.find_opt indexed_struct_params sname with
  | None -> Types.of_ast field_ast
  | Some formals ->
      if List.length formals <> List.length args then
        raise (Unify_error (Printf.sprintf
          "static argument count mismatch for %s: expected %d, got %d"
          sname (List.length formals) (List.length args)));
      let scope = create_static_scope () in
      List.iter2 (fun (name, _) value -> bind_static scope name value)
        formals args;
      of_ast_in_decl_scope scope field_ast

let rec strip_singleton t = match repr t with
  | TSingleton (base, _) -> strip_singleton base
  | t -> t

let struct_instance ty = match strip_singleton ty with
  | TStruct s -> Some (s, [])
  | TIndexedStruct (s, args) -> Some (s, args)
  | TPtr (TStruct s) | TPtr (TIo (TStruct s))
  | TAlignedPtr (_, TStruct s)
  | TRef (TStruct s) | TRefMut (TStruct s) -> Some (s, [])
  | TPtr (TIndexedStruct (s, args)) | TPtr (TIo (TIndexedStruct (s, args)))
  | TAlignedPtr (_, TIndexedStruct (s, args))
  | TRef (TIndexedStruct (s, args)) | TRefMut (TIndexedStruct (s, args))
    when Hashtbl.find_opt indexed_struct_kinds s = Some Ast.KindPlain ->
      Some (s, args)
  | _ -> None

(* sizeof(T)/offsetof(T, field) are only ever a genuine OCaml-computable
   compile-time constant here when the layout cannot depend on
   target-specific DataLayout: fixed-width primitive integers/bool, fixed
   -size arrays of such, and PACKED structs (with no align(N) -- tail
   padding is a deliberately deferred extension, not a hard limit; see
   the GitHub issue #77 fix this was added for) composed entirely of such
   fields, recursively. Every other type (pointers, usize/isize, enums,
   non-packed structs, aligned structs) keeps sizeof/offsetof's existing
   plain TUsize type, unrefined -- exactly the pre-existing behavior,
   deferring the actual value to codegen's DataLayout lookup as before.
   This computation is later re-verified against the real DataLayout in
   lib/llvm_gen.ml (sync rule, like every other type_inf/llvm_gen pair in
   this project) rather than trusted silently. *)
(* GitHub issue #637 (network slice): a byte slice may be viewed as a
   packed wire header through a reference (`frame as &mut TcpHdr`) only when
   every byte pattern is a valid value of the header: a `packed` struct with
   no declared alignment whose fields are integers (host or wire order),
   arrays of them, or such headers in turn. Returns the reason it is not. *)
(* GitHub issue #986 slice 2: the header overlay's length decision is a
   memory-safety decision -- a slice shorter than the header lets a field
   read or write past it -- so each accepted overlay writes an obligation:
   the header's size, summed by z3 from the field types as written (an
   independent recount, not const_type_size), exceeds the slice's proven
   minimum length. `unsat` proves the slice covers the header. *)
(* GitHub issue #1564: z3's layout recount from a declaration as written,
   per target, for the size-value and offset-value obligations of layouts
   the frontend defers to the target: (size term, alignment). Primitive
   sizes and ABI alignments are the declaration rules (usize, isize and raw
   pointers at the configured data layout's pointer width: 8 on aarch64, 4
   on riscv32; 64-bit integers 8-aligned, which i386 does not follow, so it
   is not claimed there). An unpacked struct places each field at the next
   multiple of its alignment and rounds its size up to the largest one; z3
   does the rounding. It reads neither const_type_size, type_layout nor the
   lowered LLVM type, so an error common to those is still refuted.
   GitHub issue #1574 extends it to the remaining declared shapes: an enum
   takes its declared underlying type (u32 when none is written), a
   function pointer the pointer width, and a struct's
   align(N) raises its alignment to max(N, natural) -- packed: N -- with
   the size rounded to it, the layout #362 gave code generation. A
   reference cannot be a struct field or a sizeof operand (#314/#319), so
   it needs no recount. Other
   types have no recount (None: an omission row). *)
let layout_enum_underlying : (string, Ast.type_expr) Hashtbl.t = Hashtbl.create 8

let layout_round (term : string) (align : int) =
  if align <= 1 then term
  else Printf.sprintf "(* %d (div (+ %s %d) %d))" align term (align - 1) align

let rec layout_smt (senv : senv) (ty : Ast.type_expr) : (string * int) option =
  match ty with
  | Ast.TypeI8 | Ast.TypeU8 | Ast.TypeBool -> Some ("1", 1)
  | Ast.TypeI16 | Ast.TypeU16 | Ast.TypeU16Be -> Some ("2", 2)
  | Ast.TypeI32 | Ast.TypeU32 | Ast.TypeU32Be | Ast.TypeSrcLoc -> Some ("4", 4)
  | Ast.TypeI64 | Ast.TypeU64 ->
      (match Target_info.configured_triple () with
       | Some t when List.exists (fun p -> String.length t >= 4 && String.sub t 0 4 = p)
                       ["i386"; "i486"; "i586"; "i686"] -> None
       | _ -> Some ("8", 8))
  | Ast.TypeUsize | Ast.TypeIsize | Ast.TypePtr _ | Ast.TypeAlignedPtr _
  | Ast.TypeFn _ ->
      (* GitHub issue #1552: the data layout's width, not the checker's: the
         claims recounted here are the emitted object's layout, and
         --internal-check-pointer-bits 32 on aarch64 still emits a 64-bit
         layout (recounting at 32 refuted every such offsetof). Equal to
         pointer_bit_width without that override. *)
      let bytes = Target_info.layout_pointer_bit_width () / 8 in
      Some (string_of_int bytes, bytes)
  (* GitHub issue #1580: a slice is the fat value {pointer, usize}, laid
     out as an unpacked struct of the two. *)
  | Ast.TypeSlice _ ->
      Option.map (fun (_, size, align) -> (size, align))
        (struct_layout_smt senv
           [("ptr", Ast.TypePtr Ast.TypeU8); ("len", Ast.TypeUsize)] false None)
  | Ast.TypeVariant (name, _, targs) | Ast.TypeGenericInst (name, targs) ->
      variant_layout_smt senv name targs
  | Ast.TypeSingleton (base, _) -> layout_smt senv base
  | Ast.TypeArray (elem, n) ->
      Option.map (fun (e, a) -> (Printf.sprintf "(* %d %s)" n e, a))
        (layout_smt senv elem)
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      (match StringMap.find_opt name senv with
       | Some (fields, packed, align_opt) ->
           Option.map (fun (_, size, align) -> (size, align))
             (struct_layout_smt senv fields packed align_opt)
       | None ->
           (match Hashtbl.find_opt layout_enum_underlying name with
            | Some underlying -> layout_smt senv underlying
            | None -> variant_layout_smt senv name []))
  | _ -> None

(* GitHub issue #1580: a non-generic variant's in-memory layout as SPEC.md
   ("Runtime representation") states it: an i32 tag, then one field per
   runtime-bearing case in declaration order (payload-less cases and
   erased-view payloads add none; an exists binder is erased to its body),
   with unpacked alignment and padding. A generic instance, the built-in
   Place(T) included, is that layout with its type arguments substituted
   (SPEC.md: "each instance becomes one ordinary variant ... laid out by its
   arguments' runtime representation"). *)
and variant_layout_smt (senv : senv) (name : string)
    (targs : Ast.type_expr list) : (string * int) option =
  let params = Option.value (Hashtbl.find_opt generic_variant_params name)
      ~default:[] in
  match Hashtbl.find_opt variant_defs name with
  | None -> None
  | Some _ when List.length params <> List.length targs -> None
  | Some cases ->
      let bindings = List.combine params targs in
      let cases = List.map (fun (c, p) ->
        (c, Option.map (Generic_variant.substitute bindings) p)) cases in
      let rec body = function Ast.TypeExists (_, _, b) -> body b | b -> b in
      let erased = function
        | Ast.TypeView _ -> true
        | Ast.TypeNamed v | Ast.TypeIndexed (v, _) -> Hashtbl.mem view_kinds v
        | _ -> false in
      let payloads = List.filter_map (fun (cname, payload) ->
        match payload with
        | None -> None
        | Some p -> let p = body p in
            if erased p then None else Some (cname, p)) cases in
      Option.map (fun (_, size, align) -> (size, align))
        (struct_layout_smt senv (("tag", Ast.TypeI32) :: payloads) false None)

(* Each field's offset term, the struct's size term and its alignment. A
   packed struct sums the field sizes ("(+ 0 s0 .. s(k-1))", the form #1546
   wrote); an unpacked one rounds each running offset to the field's
   alignment. *)
and struct_layout_smt (senv : senv) (fields : (string * Ast.type_expr) list)
    (packed : bool) (align_opt : int option)
    : ((string * string) list * string * int) option =
  let parts = List.map (fun (f, fty) -> (f, layout_smt senv fty)) fields in
  if List.exists (fun (_, p) -> p = None) parts then None
  else
    let parts = List.map (fun (f, p) -> (f, Option.get p)) parts in
    let declared = Option.value align_opt ~default:1 in
    if packed then
      let sum sizes = "(+ 0 " ^ String.concat " " sizes ^ ")" in
      let rec go before = function
        | [] -> []
        | (f, (sz, _)) :: rest -> (f, sum (List.rev before)) :: go (sz :: before) rest
      in
      let size = sum (List.map (fun (_, (sz, _)) -> sz) parts) in
      Some (go [] parts, layout_round size declared, declared)
    else
      let rec go end_term max_align acc = function
        | [] -> (List.rev acc, layout_round end_term max_align, max_align)
        | (f, (sz, a)) :: rest ->
            let off = layout_round end_term a in
            go (Printf.sprintf "(+ %s %s)" off sz) (max max_align a)
              ((f, off) :: acc) rest
      in
      Some (go "0" declared [] parts)

let rec overlay_size_smt (senv : senv) (ty : Ast.type_expr) : string option =
  match ty with
  | Ast.TypeI8 | Ast.TypeU8 -> Some "1"
  | Ast.TypeI16 | Ast.TypeU16 | Ast.TypeU16Be -> Some "2"
  | Ast.TypeI32 | Ast.TypeU32 | Ast.TypeU32Be -> Some "4"
  | Ast.TypeI64 | Ast.TypeU64 -> Some "8"
  | Ast.TypeBool -> Some "1"
  | Ast.TypeSingleton (base, _) -> overlay_size_smt senv base
  | Ast.TypeArray (elem, n) ->
      Option.map (fun e -> Printf.sprintf "(* %d %s)" n e) (overlay_size_smt senv elem)
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      (match StringMap.find_opt name senv with
       | Some (fields, true, None) ->
           let parts = List.map (fun (_, fty) -> overlay_size_smt senv fty) fields in
           if List.mem None parts then None
           else Some ("(+ 0 " ^ String.concat " " (List.map Option.get parts) ^ ")")
       | _ -> None)
  | _ -> None

and record_overlay_obligation (senv : senv) loc (ty : Ast.type_expr) (n : int) =
  if !Range_obligation.enabled then
    let claim = Printf.sprintf "sizeof(%s) <= %d"
        (match ty with Ast.TypeNamed name -> name | _ -> Ast.show_type_expr ty) n in
    match overlay_size_smt senv ty with
    | None -> Range_obligation.record_size_omission loc ~rule:"overlay" ~claim
    | Some size ->
        let text = String.concat "\n" [
          "; takibi-init-obligation v1";
          "; rule: overlay";
          "; claim: " ^ claim;
          "(set-logic QF_LIA)";
          Printf.sprintf "(assert (not (<= %s %d)))" size n;
          "(check-sat)"; "" ] in
        Range_obligation.record_text loc text

(* GitHub issue #1233: the other decisions that read const_type_size's
   figure for memory safety -- a byte cast's minimum length, a pointer's
   byte view, a fixed DMA span or cache range, the cache-line multiple of a
   fixed DMA allocation, and sizeof(T)'s own value -- each write the same
   kind of obligation: z3 recounts the size from the field types as written
   (overlay_size_smt) and the decision's conclusion over that recount is
   asserted false. `assertion` gets the recount's SMT term. *)
and record_size_obligation (senv : senv) loc ~rule ~claim (ty : Ast.type_expr)
    (assertion : string -> string) =
  if !Range_obligation.enabled then
    (* size-value claims sizeof itself, so it takes the per-target layout
       recount (issue #1564): a type-position fold of a pointer-width or
       unpacked layout is claimed too. The other rules keep the packed
       overlay recount their decisions are limited to. *)
    let recount =
      if rule = "size-value" then Option.map fst (layout_smt senv ty)
      else overlay_size_smt senv ty in
    match recount with
    | None -> Range_obligation.record_size_omission loc ~rule ~claim
    | Some size ->
        Range_obligation.record_text loc (String.concat "\n" [
          "; takibi-init-obligation v1";
          "; rule: " ^ rule;
          "; claim: " ^ claim;
          "(set-logic QF_LIA)";
          Printf.sprintf "(assert (not %s))" (assertion size);
          "(check-sat)"; "" ])

and size_claim_name (ty : Ast.type_expr) =
  match ty with
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _)
  | Ast.TypeVariant (name, _, []) -> name
  | Ast.TypeVariant (name, _, targs) | Ast.TypeGenericInst (name, targs) ->
      Generic_variant.instance_name name targs
  | Ast.TypeArray (Ast.TypeNamed name, n) -> Printf.sprintf "[%s; %d]" name n
  | _ -> Ast.show_type_expr ty

and overlay_invalid_reason (senv : senv) (ty : Ast.type_expr) : string option =
  match ty with
  | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
  | Ast.TypeU16Be | Ast.TypeU32Be -> None
  | Ast.TypeArray (elem, _) -> overlay_invalid_reason senv elem
  | Ast.TypeNamed name ->
      (match StringMap.find_opt name senv with
       | None -> Some (Printf.sprintf "'%s' is not a struct (an enum or other \
                                       named type has invalid bit patterns)" name)
       | Some (_, false, _) -> Some (Printf.sprintf "'%s' is not packed" name)
       | Some (_, true, Some _) ->
           Some (Printf.sprintf "'%s' declares an alignment" name)
       | Some (fields, true, None) ->
           List.find_map (fun (fname, fty) ->
             Option.map (fun why -> Printf.sprintf "field '%s.%s': %s" name fname why)
               (overlay_invalid_reason senv fty)) fields)
  | _ -> Some (Printf.sprintf "%s has invalid bit patterns or is not \
                               plain bytes" (Ast.show_type_expr ty))

(* GitHub issue #772: the narrower question for a raw reinterpreting
   pointer cast (`*u8 as *T`, `addr as *T`, `slice as *T`): does T hold a
   value whose type claims more than its bytes do -- a refined or singleton
   integer, a bool, an enum or variant, or a reference? Raw pointers,
   integers of any width, padding and fn pointers stay raw-world data. *)
let rec raw_claim_reason (senv : senv) eenv (seen : string list) (ty : Ast.type_expr)
    : string option =
  match ty with
  | Ast.TypeRefined _ -> Some "a refined integer field"
  | Ast.TypeSingleton _ -> Some "a singleton integer field"
  | Ast.TypeBool -> Some "a bool field"
  | Ast.TypeRef _ | Ast.TypeRefMut _ -> Some "a reference field"
  | Ast.TypeVariant _ -> Some "a variant field"
  | Ast.TypeArray (elem, _) | Ast.TypeIo elem -> raw_claim_reason senv eenv seen elem
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      if StringMap.mem name eenv then
        (* A non-exhaustive enum names every value of its underlying type. *)
        (match StringMap.find name eenv with
         | (_, _, true) -> None
         | _ -> Some (Printf.sprintf "exhaustive enum '%s'" name))
      else if Hashtbl.mem variant_defs name then
        Some (Printf.sprintf "variant '%s'" name)
      else if List.mem name seen then None
      else
        (match StringMap.find_opt name senv with
         | Some (fields, _, _) ->
             List.find_map (fun (fname, fty) ->
               Option.map (fun why -> Printf.sprintf "field '%s.%s': %s" name fname why)
                 (raw_claim_reason senv eenv (name :: seen) fty)) fields
         | None -> None)
  | _ -> None

(* GitHub issue #794: does an all-zero byte pattern make a false claim in T?
   `zero_fill` stores exactly that pattern, so it is refused (no `unsafe`
   escape) when the answer is yes: a refined range or singleton without 0,
   an exhaustive enum without a 0 case, a variant, or a reference. *)
let rec zero_invalid_reason (senv : senv) eenv (seen : string list) (ty : Ast.type_expr)
    : string option =
  match ty with
  | Ast.TypeRefined (lo, hi, _, _) ->
      if lo <= 0 && 0 < hi then None
      else Some (Printf.sprintf "a refined integer {%d..<%d} excludes 0" lo hi)
  | Ast.TypeSingleton (base, Ast.StaticInt 0) -> zero_invalid_reason senv eenv seen base
  | Ast.TypeSingleton _ -> Some "a singleton integer other than 0"
  | Ast.TypeRef _ | Ast.TypeRefMut _ -> Some "a reference (zero is null)"
  | Ast.TypeVariant _ -> Some "a variant"
  | Ast.TypeArray (elem, _) | Ast.TypeIo elem -> zero_invalid_reason senv eenv seen elem
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      if StringMap.mem name eenv then
        (match StringMap.find name eenv with
         | (_, _, true) -> None
         | (_, cases, _) when List.exists (fun (_, v) -> v = 0) cases -> None
         | _ -> Some (Printf.sprintf "exhaustive enum '%s' has no 0 case" name))
      else if Hashtbl.mem variant_defs name then
        Some (Printf.sprintf "variant '%s'" name)
      else if List.mem name seen then None
      else
        (match StringMap.find_opt name senv with
         | Some (fields, _, _) ->
             List.find_map (fun (fname, fty) ->
               Option.map (fun why -> Printf.sprintf "field '%s.%s': %s" name fname why)
                 (zero_invalid_reason senv eenv (name :: seen) fty)) fields
         | None -> None)
  | _ -> None

let rec const_type_size (senv : senv) (ty : Ast.type_expr) : int option =
  match ty with
  | Ast.TypeBool | Ast.TypeU8 | Ast.TypeI8 -> Some 1
  | Ast.TypeU16 | Ast.TypeI16 | Ast.TypeU16Be -> Some 2
  | Ast.TypeU32 | Ast.TypeI32 | Ast.TypeU32Be | Ast.TypeSrcLoc -> Some 4
  | Ast.TypeU64 | Ast.TypeI64 -> Some 8
  | Ast.TypeArray (elem, n) ->
      (match const_type_size senv elem with
       | Some sz -> Some (sz * n)
       | None -> None)
  | Ast.TypeSingleton (base, _) -> const_type_size senv base
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      (match StringMap.find_opt name senv with
       | Some (fields, true, None) ->
           let size = List.fold_left (fun acc (_, fty) ->
             match acc, const_type_size senv fty with
             | Some a, Some b -> Some (a + b)
             | _ -> None
           ) (Some 0) fields in
           (* Fault control only (GitHub issue #1233): two named structs get
              a size one off, under and over, so every decision that reads
              it is planted unsound in both directions. *)
           if !Range_obligation.fault_type_size then
             (match name, size with
              | "Skew1233Under", Some n -> Some (n - 1)
              | "Skew1233Over", Some n -> Some (n + 1)
              | _ -> size)
           else size
       | _ -> None)
  | _ -> None

let rec type_size_proven_nonzero senv eenv ty =
  match ty with
  | Ast.TypeBool
  | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
  | Ast.TypeU16Be | Ast.TypeU32Be | Ast.TypeSrcLoc | Ast.TypeIsize | Ast.TypeUsize
  | Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _
  | Ast.TypeFn _ | Ast.TypeSlice _ -> true
  | Ast.TypeArray (elem, count) ->
      count > 0 && type_size_proven_nonzero senv eenv elem
  | Ast.TypeIo inner | Ast.TypeSingleton (inner, _)
  | Ast.TypeRefined (_, _, inner, _) | Ast.TypeMultiple (_, inner) | Ast.TypeBorrow inner
  | Ast.TypeBorrowMut inner | Ast.TypeSink inner ->
      type_size_proven_nonzero senv eenv inner
  | Ast.TypeTuple items ->
      List.exists (type_size_proven_nonzero senv eenv) items
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      if StringMap.mem name eenv || Hashtbl.mem variant_defs name then true
      else
        (match StringMap.find_opt name senv with
         | Some (fields, _, _) ->
             List.exists (fun (_, field_ty) ->
               type_size_proven_nonzero senv eenv field_ty) fields
         | None -> false)
  | Ast.TypeVariant _ -> true
  | Ast.TypeVoid | Ast.TypeView _ | Ast.TypeExists _ | Ast.TypeKind
  | Ast.TypeGenericInst _ | Ast.TypeIntLit _ | Ast.TypeArraySym _
  | Ast.TypeSliceSym _ -> false

(* Cumulative byte offset of `field` within packed struct `sname`, i.e.
   const_type_size of every field strictly before it. Tail padding from
   align(N) is irrelevant here even in principle (it is only ever
   appended AFTER the last real field -- see lib/llvm_gen.ml's Pass 0
   comment), but this still requires align_opt = None, matching
   const_type_size's scope exactly so the two never disagree about which
   structs are "safe". *)
let const_field_offset (senv : senv) (sname : string) (field : string) : int option =
  match StringMap.find_opt sname senv with
  | Some (fields, true, None) ->
      let rec go = function
        | [] -> None
        | (fname, _) :: _ when fname = field -> Some 0
        | (_, fty) :: rest ->
            (match const_type_size senv fty, go rest with
             | Some a, Some b -> Some (a + b)
             | _ -> None)
      in
      let offset = go fields in
      (* Fault control only (GitHub issue #1546): one named struct's field
         offsets are planted one byte long, so the offset-value obligation
         must refute the decision. *)
      if !Range_obligation.fault_type_size
         && (sname = "Skew1546"
             || (sname = "Skew1546Both"
                 && (match fields with (f, _) :: _ -> f <> field | [] -> false))) then
        Option.map (fun n -> n + 1) offset
      else offset
  | _ -> None

(* GitHub issue #1546: z3 recounts offsetof(T, f) from the declaration as
   written -- for a packed struct the sum of the field sizes strictly
   before f -- never from const_type_size or the lowered LLVM struct type, so a
   common-mode layout error in both the frontend figure and the lowered
   type is still refuted. None when a preceding field has no recount. *)
(* GitHub issue #1564: the recount is struct_layout_smt's offset term for
   [field], for packed and unpacked structs alike; #1574 adds align(N). *)
let offset_recount_smt (senv : senv) (sname : string) (field : string)
    : string option =
  match StringMap.find_opt sname senv with
  | Some (fields, packed, align_opt) ->
      Option.bind (struct_layout_smt senv fields packed align_opt)
        (fun (offsets, _, _) -> List.assoc_opt field offsets)
  | _ -> None

let record_offset_obligation (senv : senv) loc (sname : string) (field : string)
    (v : int) =
  Range_obligation.record_offset_value loc ~sname ~field
    ~recount:(offset_recount_smt senv sname field) v

(* Values admissible as static slice-length bounds. Const_env handles the
   ordinary literal/const arithmetic; sizeof/offsetof need the struct layout
   environment above. Keep this deliberately restricted to the same
   target-independent layouts for which SizeOf/OffsetOf infer refined
   singleton types. llvm_gen.ml mirrors this resolver and rechecks those
   layouts against LLVM's actual DataLayout. *)
let static_slice_bound (senv : senv) (e : Ast.expr) : int option =
  match fold_at_base TUsize e with
  | Some _ as value -> value
  | None ->
      (match e.desc with
       | Ast.SizeOf ty -> const_type_size senv ty
       | Ast.OffsetOf (Ast.TypeNamed name, field) ->
           const_field_offset senv name field
       | _ -> None)

(* Enum environment: maps enum name to (underlying_ast_type, [(variant_name, value)]) *)
type eenv = (Ast.type_expr * (string * int) list) StringMap.t

let lookup_binding loc name env =
  match StringMap.find_opt name env with
  | Some b -> b
  | None   -> raise (TypeError (loc, Printf.sprintf "Unbound variable: %s" name))

let lookup loc name env = fst (lookup_binding loc name env)

(* io T is a storage qualifier; strip it to get the value type for expression checks *)
let strip_io t = match repr t with TIo inner -> inner | _ -> t

let unify_at loc t1 t2 =
  static_obligation_loc := loc;
  try unify t1 t2
  with Unify_error msg -> raise (TypeError (loc, msg))

(* Record a dereference of [t] at [loc] if [t] is a raw pointer type; any
   other type is not one and is ignored. See raw_deref_site. *)
let record_raw_deref (loc : Lexing.position) form t =
  let pointer_kind = match repr t with
    | TPtr inner ->
        (match repr inner with TIo _ -> Some "io" | _ -> Some "plain")
    | TAlignedPtr _ -> Some "aligned"
    | _ -> None
  in
  match pointer_kind with
  | None -> ()
  | Some raw_pointer ->
      (* A generic function's instance is checked under the name
         "file#function$Type"; the source file is what a site belongs to. *)
      let raw_file = match String.index_opt loc.pos_fname '#' with
        | Some i -> String.sub loc.pos_fname 0 i
        | None -> loc.pos_fname
      in
      let col = loc.pos_cnum - loc.pos_bol + 1 in
      let key = (raw_file, loc.pos_lnum, col, form) in
      if not (Hashtbl.mem raw_deref_table key) then
        Hashtbl.add raw_deref_table key
          { raw_file; raw_loc = loc; raw_function = !active_audit_function;
            raw_form = form; raw_pointer }

let record_raw_reference_mint loc ty =
  match strip_singleton ty with
  | TPtr _ | TAlignedPtr _ ->
      let key = (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum - loc.pos_bol) in
      raw_reference_mint_table := UnsafeSites.add key
        (loc, !active_audit_function) !raw_reference_mint_table
  | _ -> ()

(* An integer literal starts as a polymorphic unbound type variable, so the
   ordinary unifier needs a separate value check when an expression flows
   into an already-known target. The Value_facts-based implementation lives
   below value_facts_of_expr; keeping the non-refinement checks here avoids a
   forward dependency while preserving their existing diagnostics.

   The TBool branch was added while fixing check_cond's instance of the same
   root cause (`while (1)` silently "type-checking" then crashing at
   codegen, see check_cond's comment): the exact same unbound-type-variable
   hole means `let x: bool = 1;`, `return 1;` from a `-> bool` function,
   `f(1)` for a `bool` parameter, a `bool`-typed struct field initialized
   with `1`, etc. ALL silently accept an integer literal today, for the
   identical reason -- confirmed by hand (`let x: bool = 1;` compiles with
   no error, pre-existing and independent of check_cond). Every one of
   those flows into an already-known target type through one of this
   function's own existing call sites, so adding one match arm here closes
   all of them at once rather than needing a separate fix at each site.
   Unlike the TRefinedInt case, there is no "value fits the range" check to
   make -- ANY integer literal is invalid for a bool target, so this
   rejects unconditionally once Const_env.bound_value confirms `e` really
   is a compile-time integer (not, say, an already-bool-typed expression
   that happens to reach this function with a TBool target, which
   Const_env.bound_value correctly returns None for). *)
let check_integer_literal_target_shape loc (e : Ast.expr) (target : ty) =
  match strip_singleton target with
  | TBool ->
      (* fold-not-proof: a rejection; the value only names the literal. *)
      (match Const_env.bound_value e with
       | Some k ->
           raise (TypeError (loc, Printf.sprintf
             "cannot use integer literal %d where bool is expected; use true/false"
             k))
       | None -> ())
  (* GitHub issues #460/#487: an integer literal where an AGGREGATE is
     expected. `infer_expr`'s `IntLit _ -> fresh ()` makes a literal's type
     a bare type variable so context can pick the integer width, and a bare
     variable unifies with anything -- including `[usize; 4]` and a struct.
     A non-literal of the wrong type is caught ("cannot unify usize with
     [usize; 4]"); only the literal slips past, and codegen then emits a
     store at the LITERAL's width. Measured on x86-64: `arr = 0` on a
     32-byte array emits `movl $0x0, (%rax)`. Four bytes.

     What that costs is not a wrong value, it is a type change that fails
     to produce its errors. #487 found two sites saying
     `kernel_crash_trace_next = 0` that kept compiling after that counter
     became an array, and stayed silently wrong because clearing the low
     half of element zero happened to be enough for one core. #460 is the
     same shape one field over: `entry.mutex = 0` after `mutex` became a
     `Mutex`, writing four bytes of an eight-byte lock word.

     Rejecting the aggregates by name rather than accepting the integers by
     name, deliberately: pointers really do take literals here (a `0` for a
     null MMIO base, an `io` pointer via the coercion at
     `adapt_actual_to_expected`), and an accept-list would have to keep up
     with every such case or start breaking them. *)
  | TArray _ | TStruct _ | TIndexedStruct _ | TTuple _ | TSlice _ ->
      (* fold-not-proof: a rejection; the value only names the literal. *)
      (match Const_env.bound_value e with
       | Some k ->
           raise (TypeError (loc, Printf.sprintf
             "cannot use integer literal %d where %s is expected: it would \
              store the literal's own width, not the target's"
             k (to_string target)))
       | None -> ())
  (* GitHub issue #1024: SrcLoc is opaque; only src_loc() makes one. *)
  | TSrcLoc ->
      (* fold-not-proof: a rejection; the value only names the literal. *)
      (match Const_env.bound_value e with
       | Some k ->
           raise (TypeError (loc, Printf.sprintf
             "cannot use integer literal %d where SrcLoc is expected; only \
              src_loc() makes one" k))
       | None -> ())
  (* GitHub issue #1419: every constructor is named, so a new type has to
     decide here whether an integer literal may inhabit it (lib/AGENTS.md).
     Naming them found literals accepted where none belongs: a variant and
     a function pointer reached codegen as an internal "abi slot" BUG, and
     an erased view compiled. *)
  | TVariant _ | TView _ | TExists _ | TFun _ | TRef _ | TRefMut _ | TVoid ->
      (* fold-not-proof: a rejection; the value only names the literal. *)
      (match Const_env.bound_value e with
       | Some k ->
           raise (TypeError (loc, Printf.sprintf
             "cannot use integer literal %d where %s is expected" k
             (to_string target)))
       | None -> ())
  (* Integers and their refinements take a literal; a pointer takes one (a
     null or MMIO base, see above); a type variable is still open. *)
  | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64
  | TU16Be | TU32Be | TIsize | TUsize
  | TRefinedInt _ | TMultiple _ | TSingleton _
  | TPtr _ | TAlignedPtr _ | TIo _ | TVar _ -> ()

let rec static_place_key (e : Ast.expr) =
  match e.desc with
  | Ast.Var name -> Some name
  | Ast.FieldGet (base, field) ->
      Option.map (fun key -> key ^ "." ^ field) (static_place_key base)
  (* GitHub issue #158: `arr[idx]` is a valid place container base
     when `idx` is itself a valid place (a bare variable, or a field/index
     chain rooted in one) -- e.g. `fat_fd_table[slot].lock` and
     `fat_fd_table[slot].state` are "the same syntactic container" exactly
     when both occurrences spell the same `slot`, proven here by string
     equality of the combined key, the same structural-identity argument
     the existing Var/FieldGet cases already rest on (not by resolving
     `idx`'s actual runtime value, which this function never attempts).
     An `idx` that is NOT itself a place (e.g. a computed expression like
     `i + 1`) returns None here, same as any other unsupported place
     shape -- the place operation's own caller must bind it to a variable
     first, matching how every other place in this function already
     requires a syntactically simple base. *)
  | Ast.Index (base, idx) ->
      (match static_place_key base, static_place_key idx with
       | Some base_key, Some idx_key -> Some (base_key ^ "[" ^ idx_key ^ "]")
       | _ -> None)
  | _ -> None

let static_identity_for_place place =
  match place.Ast.desc with
  | Ast.Var name when StringSet.mem name !global_address_names
                      && not (StringSet.mem name !locally_bound_names) ->
      SGlobal name
  | _ -> match static_place_key place with
  | None -> fresh_rigid_static ()
  | Some key ->
      (match StringMap.find_opt key !place_static_identities with
       | Some identity -> identity
       | None ->
           let identity = rigid_static ("&" ^ key) in
           place_static_identities :=
             StringMap.add key identity !place_static_identities;
           identity)

let key_has_prefix prefix key =
  String.length key > String.length prefix
  && String.sub key 0 (String.length prefix) = prefix

let key_has_substring needle key =
  needle <> "" && Text_search.contains key needle

(* GitHub issue #158: an Index place key embeds its index sub-key inside
   brackets (static_place_key's own `id ^ "[" ^ idx_key ^ "]"`), e.g.
   "fat_fd_table[slot]" or "fat_fd_table[slot].sub". Reassigning `slot`
   must invalidate every cached identity keyed on ANY array indexed by
   it, not just a key literally equal to or prefixed by "slot" -- the
   existing prefix-only check would miss "fat_fd_table[slot]" entirely
   (it neither equals "slot" nor starts with "slot."), which would let a
   stale rigid identity survive a reassignment between a guard's
   construction and its use. Two markers cover both "slot is the whole
   index" and "slot is the base of a longer index projection". *)
let key_has_index_ref name key =
  key_has_substring ("[" ^ name ^ "]") key
  || key_has_substring ("[" ^ name ^ ".") key

let invalidate_place_binding name =
  let prefix = name ^ "." in
  place_static_identities := StringMap.filter (fun key _ ->
    key <> name && not (key_has_prefix prefix key)
    && not (key_has_index_ref name key)
  ) !place_static_identities

let invalidate_place_projections name =
  let prefix = name ^ "." in
  place_static_identities := StringMap.filter (fun key _ ->
    not (key_has_prefix prefix key)
    && not (key_has_index_ref name key)
  ) !place_static_identities

(* A singleton parameter introduces a static name for the runtime argument.
   Literals carry their exact static integer; an already-singleton value
   preserves its identity; every other expression receives a fresh hidden
   identity. That hidden term can escape in an indexed return type. *)
let adapt_actual_to_expected (tyenv : tyenv) (e : Ast.expr)
    (actual : ty) (expected : ty) : ty =
  match repr expected, repr actual with
  | TSingleton _, TSingleton _ -> actual
  | TSingleton (expected_base, _), _ ->
      let is_address = match strip_singleton expected_base with
        (* GitHub issue #347: a reference is an address value too, and its
           identity comes from the same `&name` place a pointer's does. *)
        | TPtr _ | TAlignedPtr _ | TRef _ | TRefMut _ -> true
        | _ -> false
      in
      let rec identity_for_immutable_name ~is_address name =
        match StringMap.find_opt name tyenv with
        | Some (_, false) -> immutable_identity ~is_address name
        (* GitHub issue #755: a parameter the body never assigns, rebinds or
           takes the address of is as immutable as a `let` without `mut`,
           so an integer one keeps one static for the whole body too. *)
        | Some (t, true) when not is_address
                              && StringSet.mem name !unwritten_params
                              && is_integer_ty (strip_singleton t) ->
            immutable_identity ~is_address name
        | _ -> fresh_rigid_static ()
      and immutable_identity ~is_address name =
            (match StringMap.find_opt name !value_static_identities with
             | Some identity -> identity
             | None ->
                 let identity =
                   if is_address then rigid_static name
                   else fresh_named_rigid_static name
                 in
                 value_static_identities :=
                   StringMap.add name identity !value_static_identities;
                 identity)
      in
      let n =
        if is_address then
          match e.desc with
          | AddrOf place -> static_identity_for_place place
          (* GitHub issue #779: a global array decayed to its first
             element's address -- the witness a region claim passes
             (Monomorphize.region_claim_lowering) -- is that global's
             identity, so the region's identity names its backing global. *)
          | Cast (TypePtr _, ({ desc = Var name; _ } as place))
            when StringSet.mem name !global_address_names
                 && not (StringSet.mem name !locally_bound_names)
                 && (match StringMap.find_opt name tyenv with
                     | Some (t, _) -> (match repr t with TArray _ -> true | _ -> false)
                     | None -> false) ->
              static_identity_for_place place
          | Var name -> identity_for_immutable_name ~is_address:true name
          | _ -> fresh_rigid_static ()
        else
          (* #961: a literal's static value at the parameter's base; a
             64-bit pattern the base cannot hold gets a hidden identity,
             not the native reading (0xFFFFFFFFFFFFFFFF as -1 discharged
             `where k < n` for a u64 index). *)
          let base = match strip_singleton expected_base with
            | TRefinedInt (_, _, b) | TMultiple (_, b) -> b
            | t -> t in
          match bound_at_base base e with
          | Some k -> SConst k
          | None ->
              (match e.desc with
               | Var name -> identity_for_immutable_name ~is_address:false name
               | _ -> fresh_rigid_static ())
      in
      TSingleton (actual, n)
  | _ -> actual

(* -- Expression inference -------------------------------------------------- *)

let bounds_expr_node tyenv (e : Ast.expr) =
  match !active_local_bindings with
  | None -> None
  | Some bindings ->
      let is_region (base : Ast.expr) = match base.desc with
        | Var name ->
            (match StringMap.find_opt name tyenv with
             | Some (ty, _) ->
                 (match strip_singleton ty with
                  | TIndexedStruct (name, [_; _; _]) ->
                      is_bounds_region name
                  | _ -> false)
             | None -> false)
        | _ -> false in
      let node = match e.Ast.desc with
        | FieldGet ({ desc = Var name; _ }, "len") ->
            (match StringMap.find_opt name tyenv with
             | Some (ty, _) when (match strip_singleton ty with TSlice _ -> true | _ -> false) ->
                 Runtime_bounds.expr ~is_region bindings e
             | _ -> None)
        | FieldGet _ -> None
        | _ -> Runtime_bounds.expr ~is_region bindings e in
      match node with
      | Some (Runtime_bounds.Local (_, name, _))
        when List.mem name !runtime_bounds_address_taken -> None
      | _ -> node

let bounds_link graph static node = match bounds_static_node static, node with
  | Some static, Some node -> Runtime_bounds.equate static node graph
  | _ -> graph

let var_name (e : Ast.expr) = match e.desc with Ast.Var n -> Some n | _ -> None

(* The while-condition drop that explains a missing fact on idx or base,
   as report text. *)
let while_drop_reason names =
  List.find_map (fun (name, (loc : Lexing.position)) ->
    if List.mem (Some name) names then Some (Printf.sprintf
      "the enclosing while condition's fact on `%s` was dropped at the \
       body statement on line %d, which writes, rebinds or takes the \
       address of `%s`" name loc.pos_lnum name)
    else None) !while_fact_drops

let note_range_fact_unavailable (idx : Ast.expr) reason =
  let key = (!active_runtime_bounds_key, idx.loc) in
  match reason with
  | Some r -> Hashtbl.replace range_fact_unavailable_at key r
  | None -> Hashtbl.remove range_fact_unavailable_at key

let record_runtime_slice_index tyenv base idx =
  let proven = match bounds_expr_node tyenv idx, !active_local_bindings with
    | Some index, Some bindings ->
        (match Runtime_bounds.local bindings base Runtime_bounds.Length with
         | Some length -> Runtime_bounds.proves !runtime_bounds index Ast.WhereLt length
         | None -> false)
    | _ -> false in
  if proven then begin
    Hashtbl.replace runtime_slice_index_proven_at (!active_runtime_bounds_key, idx.Ast.loc) ();
    note_range_fact_unavailable idx None
  end else
    note_range_fact_unavailable idx (Some (
      match while_drop_reason [var_name idx; var_name base] with
      | Some r -> r
      | None ->
          match var_name idx, var_name base with
          | Some i, Some b -> Printf.sprintf
              "no runtime fact `%s < %s.len` reaches this index; the \
               runtime_bounds family is carried only from an if or while \
               condition joined by && (or the fallthrough of an early-return \
               guard), not from a || condition or past a write, and the \
               linear path facts do not entail it either (#798)" i b
          | _ -> "the runtime_bounds family covers only a plain local index \
               into a plain local slice"))

let with_runtime_bounds_branch tyenv cond body f =
  let saved = !runtime_bounds in
  let killed = !runtime_bounds_address_taken @ Runtime_bounds.rebind_names body in
  runtime_bounds := Runtime_bounds.condition ~node:(bounds_expr_node tyenv)
    saved cond |> Runtime_bounds.without killed;
  Fun.protect ~finally:(fun () -> runtime_bounds := saved) f

(* True for all unsigned integer types (including usize) *)
let is_unsigned_ty = function
  | TU8 | TU16 | TU32 | TU64 | TUsize | TMultiple (_, TUsize) -> true
  | _ -> false

(* min/max's result range. A bound an operand does not give comes from the
   base's own range, the value every operand of the base can take. GitHub
   issue #961 (found in its audit): the placeholder used to be
   {0..<1_000_000_000} for every wider base, so max(x & 3, y) on u64 claimed
   y < 10^9 for any y and passed a refined parameter. Now a base whose
   range is exact here (8, 16 and 32 bits; a 64-bit unsigned lower bound)
   gives that range, and a bound past a native int (64 bits) leaves the
   result unrefined. Sync rule: lib/llvm_gen.ml's min/max codegen calls
   this same function on the canonical base. *)
let min_max_range fname base ra rb =
  let (sentinel_lo, sentinel_hi) = match obligation_width base with
    | Some (bits, signed) when bits < 63 ->
        if signed then (Some (- (1 lsl (bits - 1))), Some (1 lsl (bits - 1)))
        else (Some 0, Some (1 lsl bits))
    | Some (_, false) ->
        (Some 0, if !Range_obligation.fault_min_max_placeholder
                 then Some 1_000_000_000 else None)
    | _ -> (None, None) in
  let lo = match ra, rb with
    | Some (la, _), Some (lb, _) -> Some (if fname = "min" then min la lb else max la lb)
    | Some (la, _), None | None, Some (la, _) when fname = "max" -> Some la
    | _ -> sentinel_lo in
  let hi = match ra, rb with
    | Some (_, ha), Some (_, hb) -> Some (if fname = "min" then min ha hb else max ha hb)
    | Some (_, ha), None | None, Some (_, ha) when fname = "min" -> Some ha
    | _ -> sentinel_hi in
  match lo, hi with
  | Some lo, Some hi -> Some (lo, hi)
  | _ -> None

(* if/while/&&/|| conditions must be bool, matching Rust/Zig -- no C-style
   implicit int-truthy coercion. Previously fell back to `unify_at loc ct
   TI32` for anything non-bool (originally just to let `while (1)` work as
   an infinite-loop idiom), but that fallback only ever unified against
   TI32 specifically -- u8/u32/u64/usize conditions were ALREADY rejected
   ("cannot unify u32 with i32"), so it was never truly a general
   C-style-truthy rule, just an inconsistent i32-only special case with no
   real hardware-interfacing benefit (MMIO/register checks in this
   codebase already always write an explicit bit-mask/comparison, e.g.
   `if ((ocr & 0x80000000) != 0)` in sdmmc.tkb, never relied on this
   fallback). Removing it closes off the classic C `if (x = 5)`
   assignment-vs-comparison-typo class of bug at compile time, matching
   this project's "detect errors at compile time" design principle.
   `while (1)`-style infinite loops now write `while (true)` instead (see
   CLAUDE.md's decision log).

   A bare (or bare-arithmetic, e.g. `1 + 1`) integer LITERAL needs its own
   explicit branch, not just `unify_at ct TBool`: per IntLit's own case
   above (`fresh ()`, "polymorphic: unifies with any integer type via
   context"), a literal's inferred type is a genuinely UNCONSTRAINED type
   variable, which happily unifies STRUCTURALLY with TBool even though a
   literal is never actually a legitimate bool value -- the same class of
   soundness gap check_expected_type_value exists to close for refined
   targets (see that function's own comment), just for a boolean target
   instead of a numeric range. Left unchecked, `while (1)` would silently
   "type-check" (the unresolved TVar binds to TBool) and then crash at
   codegen instead (`as_cond` receiving an i32 constant where an i1 was
   promised) -- found by testing this exact case by hand after this
   change, not by an existing test. A CONCRETE non-bool type (a real
   variable/expression whose type was pinned by something else, e.g. `x:
   i32`) is not affected -- unify_at already rejects those correctly
   ("cannot unify i32 with bool"), so only the genuinely-unresolved case
   needs its own branch here. *)
let check_cond loc ct =
  match strip_singleton ct with
  | TVar { contents = Unbound _ } ->
      raise (TypeError (loc,
        "condition must be bool -- a bare integer literal has no boolean \
         value; use `true`/`false` or an explicit comparison"))
  | _ -> unify_at loc ct TBool

(* Widen TRefinedInt to its OWN base type; leave explicit-width types
   unchanged. Used by arithmetic ops that do not propagate range
   information (Mul, Div, shifts, bitwise). Without this, `i: {0..<8}` in
   `i * 4` would produce TRefinedInt(0,8,base) and later cause
   `base >> TRefinedInt` to fail the unification anti-subtyping guard.
   Widening to the refined value's OWN base (not unconditionally TI32) is
   what makes this correct now that a refined range can be tied to any
   primitive type: `u64_i: {0..<8}:u64` in `u64_i * 4` must widen to TU64,
   not TI32 -- widening to the wrong (narrower or differently-signed) type
   would either lose information or produce a bogus unify error against
   the other, genuinely-u64-typed operand. *)
let canon_ty t =
  match strip_singleton t with
  | TRefinedInt (_, _, base) | TMultiple (_, base) -> base
  | t -> t

(* Require an integer type, WITHOUT defaulting a genuinely-unconstrained
   type variable -- only reject it if it's already resolved to something
   CONCRETE and non-integer (e.g. `buf[some_bool_var]`); an unresolved
   TVar is left alone, deferring to whatever resolves it later (more body
   usage, e.g. a for-loop counter passed to a function elsewhere in the
   loop) or, failing that, to Types.to_ast's `TVar (Unbound _) ->
   TypeI32` end-of-pipeline default. Used everywhere an index/loop-bound
   -shaped value is required (Index, AssignIndex, SliceOf, For): unlike
   TRefinedInt (which enjoys unconditional leniency into TI32 via its own
   subtyping rule), a BARE concrete type like TU8/TUsize/TI64 has no such
   rule, so a plain `unify_at loc t TI32` alone wrongly rejects, e.g., a
   for-loop counter over `s.len` (TUsize, not wrapped in TRefinedInt when
   the length isn't a compile-time constant) used as an array index -- a
   real gap found while generalizing For's loop-counter base (see
   CLAUDE.md's "Refinement Numerical Type" section).

   Originally this ALSO defaulted an unresolved TVar to i32 immediately,
   right here -- but that defeated deferred, usage-driven inference for a
   for-loop counter the MOMENT the body indexed anything with it
   (`buf[i]`), since Index calls this same function: the counter's shared
   type variable would get defaulted right there, before any LATER
   body statement (e.g. `foo(i)` with a concrete-typed parameter) ever
   got a chance to pin it. Removing the eager default here is safe for
   Index/AssignIndex/SliceOf too: none of their own downstream logic
   actually depends on an index's type being concrete (Index/AssignIndex
   only care about the CONTAINER's type; SliceOf's bound_range already
   has a graceful "unknown range" fallback for exactly this case) -- see
   CLAUDE.md's "For-Loop Counters..." follow-up section for the full
   story and its one honest limitation. *)
let require_integer loc t =
  let base = canon_ty t in
  match repr base with
  | TVar { contents = Unbound _ } -> ()
  | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64 | TIsize | TUsize -> ()
  | _ -> raise (TypeError (loc,
      Printf.sprintf "expected an integer type, got '%s'" (to_string t)))

(* Require an [T; N]/slice INDEX be usize specifically -- narrower than
   require_integer.
   Mirrors Rust/Zig, where array/slice Index is only ever implemented for
   usize: a value proven safe in some OTHER base (u8, i32, ...) must be
   re-typed or explicitly cast, even though the compiler can see it fits.

   Deliberately NOT implemented as a plain `unify_at loc t TUsize`: a bare
   `unify_at` would go through TRefinedInt's existing subtyping-into-TUsize
   leniency (types.ml's `TRefinedInt (lo, _), TUsize when lo >= 0 -> ()`),
   which ignores the refined value's own base entirely -- exactly the
   escape hatch that makes this check TOOTHLESS for the common case, since
   nearly every for-loop counter is Const_env-const-bounded (wrapped in
   TRefinedInt) and would sail through unchanged regardless of its base.
   This function checks the base directly instead.

   Unlike require_integer, this ACTIVELY resolves (not just tolerates) an
   unresolved TVar: both a bare literal index and a for-loop counter's
   still-open base get pinned to TUsize immediately. This is safe (unlike
   require_integer's old eager-i32-default mistake, see its own comment)
   because pinning to usize is exactly the type indexing already demands
   -- there is no "wait for a later, more informative use" concern the way
   there was for a bare loop counter with no fixed role yet. *)
let require_usize_index loc t =
  let reject () =
    raise (TypeError (loc, Printf.sprintf
      "array/slice index must be usize, got '%s' -- prefer declaring the \
       value as usize directly (e.g. `for i: usize in ...`), which keeps \
       any proven range; a plain `as usize` cast also works but discards \
       the proven range (reopening a runtime bounds check) -- use an \
       explicit `as {lo..<hi as usize}` cast instead to carry a proven \
       range across the base change"
      (to_string t)))
  in
  match strip_singleton t with
  | TUsize -> ()
  | TMultiple (_, TUsize) -> ()
  | TVar { contents = Unbound _ } -> unify_at loc t TUsize
  | TRefinedInt (_, _, base) ->
      (match repr base with
       | TUsize -> ()
       | TVar { contents = Unbound _ } -> unify_at loc base TUsize
       | _ -> reject ())
  | _ -> reject ()

(* Raw-pointer indexing is signed pointer displacement, matching ptr +/-
   offset and Rust's offset(isize): negative indices are meaningful and the
   operand must have the target's pointer width. Bare literals are pinned to
   isize; values in another integer base require an explicit cast. *)
let require_isize_offset loc t =
  let reject () =
    raise (TypeError (loc, Printf.sprintf
      "raw-pointer index/offset must be isize, got '%s' -- declare the value \
       as isize or cast it explicitly with `as isize`"
      (to_string t)))
  in
  match strip_singleton t with
  | TIsize -> ()
  | TVar { contents = Unbound _ } -> unify_at loc t TIsize
  | TRefinedInt (_, _, base) ->
      (match repr base with
       | TIsize -> ()
       | TVar { contents = Unbound _ } -> unify_at loc base TIsize
       | _ -> reject ())
  | _ -> reject ()

(* True if a type is not yet fully determined: a bare unresolved
   unification variable, or a TRefinedInt whose own base still is (e.g.
   `let x = min(5, 10);` with no annotation -- min/max's Call case can
   itself leave the base an open TVar when NEITHER argument pins one).
   Nested TVars are otherwise unreachable in this language: no written
   type-expression position ever embeds an inference placeholder, so a
   compound type (TArray/TPtr/TSlice/TStruct) can only ever have a
   concrete element/pointee/field type once its OWN top-level shape is
   concrete. Used by Let/LetDef to require an explicit annotation instead
   of silently deferring to Types.to_ast's i32 default -- see the Let
   case's own comment for why. *)
let rec is_undetermined t =
  match repr t with
  | TVar { contents = Unbound _ } -> true
  | TSingleton (base, _) -> is_undetermined base
  | TRefinedInt (_, _, base) -> is_undetermined base
  | _ -> false

(* Mirrors lib/parser.mly's base_bound_range/check_refined_base_range
   (sync rule, same reasoning, different representation): that check
   validates an Int64.t bound against an Ast.type_expr base at PARSE time
   for the literal `{lo..<hi as base}` surface syntax; this validates a
   plain OCaml int bound (already narrowed via Const_env.bound_value)
   against a Types.ty base at TYPE-CHECK time for `for i: base in
   lo..<hi`'s explicit annotation. Needed for the same reason: a bare
   -literal for-loop bound has no inherent width of its own, so the
   annotation is the ONLY source of width information, and a too-wide
   bound (e.g. `for i: u8 in 0..<300`) would otherwise silently wrap at
   codegen time via `const_int i8_type 300`. *)
let for_annotation_bound_range = function
  | TI8    -> (-128, Some 128)
  | TI16   -> (-32768, Some 32768)
  | TI32   -> (-2147483648, Some 2147483648)
  | TI64   -> (min_int, None)
  | TU8    -> (0, Some 256)
  | TU16   -> (0, Some 65536)
  | TU32   -> (0, Some 4294967296)
  | TU64   -> (0, None)
  | TIsize -> (-2147483648, Some 2147483648)
  | TUsize -> (0, Some 4294967296)
  | _ -> (min_int, None) (* unreachable: only reached via int_base_type_expr's 10 bases *)

let check_for_annotation_range loc lo hi base =
  let (blo, bhi_opt) = for_annotation_bound_range base in
  let out_of_range = lo < blo || (match bhi_opt with Some bhi -> hi > bhi | None -> false) in
  if out_of_range then
    raise (TypeError (loc, Printf.sprintf
      "for-loop bound {%d..<%d} does not fit the annotated type '%s'"
      lo hi (to_string base)))

(* Same bound table as check_for_annotation_range, for a match arm's
   literal-integer pattern (GitHub issue #151) against its discriminant's
   base type instead of a for-loop's declared bound. A negative literal
   against an unsigned base is rejected here (out of range) rather than
   given wraparound-bit-pattern meaning; that is a deliberate v1
   restriction, not an oversight -- see the issue for the open question. *)
(* GitHub issue #1782: the values a base holds, both ends inclusive. A
   for-loop's table above gives an exclusive hi and is not this: its i32
   and isize rows stop at 2147483647, so `lit >= bhi` refused the largest
   i32. isize and usize take their narrowest supported width, as above. *)
let int_base_value_range = function
  | TI8    -> (-128, Some 127)
  | TI16   -> (-32768, Some 32767)
  | TI32 | TIsize -> (-2147483648, Some 2147483647)
  | TU8    -> (0, Some 255)
  | TU16   -> (0, Some 65535)
  | TU32 | TUsize -> (0, Some 4294967295)
  | TU64   -> (0, None)
  | _      -> (min_int, None)

let int_value_fits_base v base =
  let (lo, hi_opt) = int_base_value_range base in
  v >= lo && (match hi_opt with Some hi -> v <= hi | None -> true)

let check_match_int_literal_range loc lit base =
  let out_of_range = not (int_value_fits_base lit base) in
  if out_of_range then
    raise (TypeError (loc, Printf.sprintf
      "match arm literal %d does not fit type '%s'" lit (to_string base)))

(* The compile-time value of [e] as an operand of type [t]: literals,
   consts and checked arithmetic over them, folded at t's base width
   (fold_at_base). None for a runtime value, an overflow, a division by
   zero, or a step the machine would wrap. GitHub issue #956: every proof
   path folds through here or fold_at_base, never through a raw
   Const_env.folded_value (scripts/check_proof_fold_width.py); a raw fold
   read 0xFFFFFFFFFFFFFFFF / 64 as 0 in `x & (0xFFFFFFFFFFFFFFFF / 64)` and
   proved an index the mask leaves at 2^58 - 1. Sync rule: llvm_gen.ml's
   fold_at_ty mirrors this, change together. *)
let fold_at_ty t (e : Ast.expr) : int option =
  fold_at_base (canon_ty t) e
let value_facts_base_of_ty t =
  let open Value_facts in
  match repr (canon_ty t) with
  | TI8 -> Some { signedness = Signed; bits = 8 }
  | TI16 -> Some { signedness = Signed; bits = 16 }
  | TI32 -> Some { signedness = Signed; bits = 32 }
  | TI64 -> Some { signedness = Signed; bits = 64 }
  | TIsize -> Some { signedness = Signed; bits = Target_info.pointer_bit_width () }
  | TU8 -> Some { signedness = Unsigned; bits = 8 }
  | TU16 | TU16Be -> Some { signedness = Unsigned; bits = 16 }
  | TU32 | TU32Be -> Some { signedness = Unsigned; bits = 32 }
  | TU64 -> Some { signedness = Unsigned; bits = 64 }
  | TUsize -> Some { signedness = Unsigned; bits = Target_info.pointer_bit_width () }
  | _ -> None

(* GitHub issue #952: a folded constant is exact only when no step wraps
   at the base's width. *)
let fold_within_facts_base (base : Value_facts.base) expr =
  let (lo, hi) = fold_limits_of_bits
      ~signed:(base.Value_facts.signedness = Value_facts.Signed)
      base.Value_facts.bits in
  Const_env.folded_value_within lo hi expr

let rec value_facts_of_expr ty (expr : Ast.expr) =
  let open Value_facts in
  (* A singleton carries a static equality witness but preserves all runtime
     integer facts from its base, including an explicit refined interval. *)
  let represented_ty = repr (strip_singleton ty) in
  let base_ty = match represented_ty with
    | TRefinedInt (_, _, base) -> base
    | base -> base
  in
  match value_facts_base_of_ty base_ty with
  | None -> None
  | Some base ->
      (match represented_ty with
       | TRefinedInt (lo, hi, _) ->
           let lo = of_signed_int64 (Int64.of_int lo) in
           let hi = of_signed_int64 (Int64.of_int (hi - 1)) in
           (try Some (interval base lo hi)
            with Invalid_argument _ -> Some (unknown base))
       | _ when Hashtbl.mem intrinsic_nonzero_at expr.loc ->
           Some (prove_nonzero (unknown base))
       | _ -> match expr.desc with
       | IntLit value ->
           let mathematical = match base.signedness with
             | Signed -> of_signed_int64 value
             | Unsigned -> of_unsigned_int64 value
           in
           (try Some (exact base mathematical)
            with Invalid_argument _ -> Some (unknown base))
       | BinOp (Mul, left, right) ->
           (match value_facts_of_expr ty left, value_facts_of_expr ty right with
            | Some lhs, Some rhs ->
                (match multiply_exact lhs rhs with
                 | Some facts -> Some facts
                 | None -> Some (unknown base))
            | _ -> Some (unknown base))
       | Cast (_, inner) ->
           let inner_facts = match inner.desc with
             | IntLit value ->
                 let mathematical = match base.signedness with
                   | Signed -> of_signed_int64 value
                   | Unsigned -> of_unsigned_int64 value
                 in
                 Some (exact base (cast_integer base mathematical))
             | _ -> value_facts_of_expr ty inner
           in
           (match inner_facts with
            | Some facts ->
                (match cast_exact base facts with
                 | Some casted -> Some casted
                 | None -> Some (unknown base))
            | None -> Some (unknown base))
       | Var _ ->
           (match !active_local_bindings with
            | Some bindings ->
                (match Local_bindings.id_for_expr bindings expr with
                 | Some id ->
                     (match Hashtbl.find_opt binding_fact_sources id with
                      | Some (source, source_ty) ->
                          Option.map (fun facts ->
                            match IntMap.find_opt id !active_binding_exclusions with
                            | Some excluded ->
                                List.fold_left add_exclusion facts excluded
                            | None -> facts)
                            (value_facts_of_expr source_ty source)
                      | None ->
                          let facts = unknown base in
                          (match IntMap.find_opt id !active_binding_exclusions with
                           | Some excluded ->
                               Some (List.fold_left add_exclusion facts excluded)
                           | None -> Some facts))
                 | None ->
                     (match fold_within_facts_base base expr with
                      | Some value ->
                          let mathematical = match base.signedness with
                            | Signed -> of_signed_int64 (Int64.of_int value)
                            | Unsigned -> of_unsigned_int64 (Int64.of_int value)
                          in
                          (try Some (exact base mathematical)
                           with Invalid_argument _ -> Some (unknown base))
                      | None -> Some (unknown base)))
            | None -> Some (unknown base))
       | _ ->
           match fold_within_facts_base base expr with
           | Some value ->
               let value = Int64.of_int value in
               let mathematical = match base.signedness with
                 | Signed -> of_signed_int64 value
                 | Unsigned -> of_unsigned_int64 value
               in
               (try Some (exact base mathematical)
                with Invalid_argument _ -> Some (unknown base))
           | None -> Some (unknown base))

(* GitHub issue #103: validate refined destinations through the same
   mathematical Value_facts domain used by the compiler's proof consumers.
   In particular, do not use Const_env's host-int-sized folded value here:
   direct i64/u64 literals must be checked without narrowing to OCaml int.

   Pass the refined type's BASE to value_facts_of_expr. Passing the refined
   wrapper itself would describe the destination interval rather than the
   source expression and would therefore assume the fact being checked.
   Exact literals, folded constants, and immutable initializer facts all use
   this path; an unknown expression remains the unifier's responsibility and
   cannot gain a proof here. *)
let check_expected_type_value loc (e : Ast.expr) (target : ty) =
  check_integer_literal_target_shape loc e target;
  match strip_singleton target with
  | TRefinedInt (lo, hi, base_ty) ->
      (match value_facts_of_expr base_ty e with
       | Some { Value_facts.exact = Some exact; _ } ->
           let lower = Value_facts.of_signed_int64 (Int64.of_int lo) in
           let upper = Value_facts.of_signed_int64 (Int64.of_int hi) in
           if Value_facts.compare_integer exact lower < 0
              || Value_facts.compare_integer exact upper >= 0 then
             raise (TypeError (loc, Printf.sprintf
               "constant value %s does not fit the refined type {%d..<%d}"
               (Value_facts.to_string exact) lo hi))
       | Some _ | None ->
           (* GitHub issue #956: a constant expression with no exact value
              at the base's width (a step wraps, or a leaf is a 64-bit
              pattern the checker reads as negative) gives the unifier
              nothing to prove its range with; refuse it rather than let a
              type variable take the refined type unproven, as
              `g(0 - 2 + 5)` did for `g(i: {0..<3 as u32})`.
              fold-not-proof: the raw fold only detects a constant. *)
           if Const_env.folded_value e <> None then
             raise (TypeError (loc, Printf.sprintf
               "constant expression has no exact value at type '%s' (a step \
                leaves the type's range), so it cannot be proved to fit the \
                refined type {%d..<%d}; write the value directly"
               (to_string base_ty) lo hi)))
  | _ -> ()

(* GitHub issue #791: a divisor whose type is still an unresolved variable
   when its division is inferred (a literal inside an argument that is later
   unified with a refined parameter) has no Value_facts base yet.  Such
   divisors are retried once at the end of the enclosing function, after
   unification has resolved the type, like the overflow audit sites.
   GitHub issue #793: array-index and refined-cast proofs depend on the
   type in the same way (a `let k = 3` whose type only a later use fixes), so
   every unproven site of the three kinds is retried.  A retry runs under
   the flow facts its site saw -- the binding exclusions and the
   runtime-bounds key captured when it was recorded -- never the facts in
   force at the end of the function, which an early return later in the
   body may have extended; only the type resolution is new. *)
type pending_value_proof = {
  pending_exclusions : Value_facts.integer list IntMap.t;
  pending_bounds_key : string;
  pending_attempt : unit -> bool;
}

let pending_value_proofs : pending_value_proof list ref = ref []

let defer_value_proof attempt =
  pending_value_proofs := {
    pending_exclusions = !active_binding_exclusions;
    pending_bounds_key = !active_runtime_bounds_key;
    pending_attempt = attempt;
  } :: !pending_value_proofs

(* Returns the number of sites the retry proved. *)
let retry_pending_value_proofs () =
  let pending = List.rev !pending_value_proofs in
  pending_value_proofs := [];
  let saved_exclusions = !active_binding_exclusions in
  let saved_key = !active_runtime_bounds_key in
  Fun.protect ~finally:(fun () ->
    active_binding_exclusions := saved_exclusions;
    active_runtime_bounds_key := saved_key)
    (fun () ->
      List.fold_left (fun proved site ->
        active_binding_exclusions := site.pending_exclusions;
        active_runtime_bounds_key := site.pending_bounds_key;
        if site.pending_attempt () then proved + 1 else proved) 0 pending)

let try_divisor_nonzero_proof ty (expr : Ast.expr) =
  match value_facts_of_expr ty expr with
  | Some facts when Value_facts.excludes facts Value_facts.zero ->
      Hashtbl.replace divisor_proven_nonzero_at expr.loc (); true
  | _ -> false

let record_divisor_nonzero_proof ty (expr : Ast.expr) =
  if not (try_divisor_nonzero_proof ty expr) then
    defer_value_proof (fun () -> try_divisor_nonzero_proof ty expr)

let record_signed_division_overflow_proof loc lhs_facts rhs_facts =
  match lhs_facts with
  | Some lhs when lhs.Value_facts.base.signedness = Value_facts.Signed ->
      let signed_min = (Value_facts.full_interval lhs.base).lo in
      let minus_one = Value_facts.negative 1L in
      if Value_facts.excludes lhs signed_min
         || (match rhs_facts with
             | Some rhs -> Value_facts.excludes rhs minus_one
             | None -> false) then
        Hashtbl.replace signed_division_overflow_proven_safe_at loc ()
  | _ -> ()

let try_array_index_proof size ty (expr : Ast.expr) =
  match value_facts_of_expr ty expr with
  | Some facts ->
      let open Value_facts in
      let lower_ok = compare_integer facts.interval.lo zero >= 0 in
      let upper = of_signed_int64 (Int64.of_int size) in
      let upper_ok = compare_integer facts.interval.hi upper < 0 in
      if lower_ok && upper_ok then begin
        Hashtbl.replace array_index_proven_in_bounds_at expr.loc ();
        note_range_fact_unavailable expr None;
        true
      end else false
  | None -> false

let record_array_index_proof size ty (expr : Ast.expr) =
  if not (try_array_index_proof size ty expr) then begin
    (match value_facts_of_expr ty expr with
     | Some _ ->
         note_range_fact_unavailable expr (while_drop_reason [var_name expr])
     | None -> ());
    defer_value_proof (fun () -> try_array_index_proof size ty expr)
  end

(* GitHub issue #1159: an accepted index of an owned_by(T.f, S) global,
   recorded by validate_owned_by (syntax) and checked by infer_expr when it
   reaches that very index expression (types): the selector variable is a
   T, and k is proven below S. *)
type owned_site = {
  owned_global : string;
  owned_decl : Owned_by_registry.decl;
  owned_stride : int;
  owned_index : Ast.expr;        (* the whole index; matched physically *)
  owned_selector : string;       (* t in t.f *)
  owned_offset : Ast.expr option;  (* k *)
  owned_function : string;
  mutable owned_checked : bool;
}

let owned_sites : (string * int, owned_site list) Hashtbl.t = Hashtbl.create 32

let owned_function_key (fdef : Ast.func) =
  fdef.name ^ "@" ^ Ast.source_file_of_loc fdef.def_loc

(* The k obligations of the function being checked whose facts arrive only
   after the body (a loop variable's range); retried after the body, and
   each must hold. *)
let owned_pending : (Ast.loc * owned_site * (unit -> bool)) list ref = ref []

let owned_offset_below stride ty (k : Ast.expr) =
  match value_facts_of_expr ty k with
  | Some facts ->
      let open Value_facts in
      compare_integer facts.interval.lo zero >= 0
      && compare_integer facts.interval.hi
           (of_signed_int64 (Int64.of_int stride)) < 0
  | None -> false

let owned_site_error (site : owned_site) loc what =
  raise (TypeError (loc, Printf.sprintf
    "'%s' is owned_by(%s.%s, %d): %s"
    site.owned_global site.owned_decl.token site.owned_decl.field
    site.owned_stride what))

let check_owned_site tyenv (site : owned_site) =
  site.owned_checked <- true;
  let idx = site.owned_index in
  let token = site.owned_decl.Owned_by_registry.token in
  (match StringMap.find_opt site.owned_selector tyenv with
   | Some (t, _) ->
       (match repr t with
        | TStruct n | TIndexedStruct (n, _) when n = token -> ()
        | t -> owned_site_error site idx.loc (Printf.sprintf
            "the index selects with '%s', which is %s, not a %s"
            site.owned_selector (to_string t) token))
   | None -> owned_site_error site idx.loc (Printf.sprintf
       "'%s' is not a variable in scope" site.owned_selector));
  match site.owned_offset with
  | None -> ()
  | Some k ->
      let fail () = owned_site_error site k.loc (Printf.sprintf
        "the offset k in %s.%s * %d + k is not proven below %d, so it could \
         reach another holder's elements"
        site.owned_selector site.owned_decl.field site.owned_stride
        site.owned_stride) in
      (match k.desc with
       | IntLit n ->
           if Int64.compare n 0L < 0
              || Int64.compare n (Int64.of_int site.owned_stride) >= 0
           then fail ()
       | Var c when Const_env.find c <> None
                    && not (StringMap.mem c tyenv) ->
           let n = Option.get (Const_env.find c) in
           if n < 0 || n >= site.owned_stride then fail ()
       | Var v ->
           let ty = match StringMap.find_opt v tyenv with
             | Some (t, _) -> t
             | None -> fail () in
           if not (owned_offset_below site.owned_stride ty k) then
             owned_pending := (k.loc, site,
               fun () -> owned_offset_below site.owned_stride ty k)
               :: !owned_pending
       | _ -> fail ())

let check_owned_index_at tyenv (e : Ast.expr) =
  if Hashtbl.length owned_sites > 0 then
    match Hashtbl.find_opt owned_sites
            (Owned_by_registry.loc_key e.loc) with
    | Some sites ->
        List.iter (fun site ->
          if site.owned_index == e then check_owned_site tyenv site) sites
    | None -> ()

let try_refined_cast_proof lo hi source_ty target_base
    (expr : Ast.expr) cast_loc =
  let facts = match value_facts_of_expr source_ty expr with
    | Some facts -> Some facts
    (* Bare literals are initially polymorphic, so use the explicit cast
       target's representation to interpret their mathematical value. *)
    | None -> value_facts_of_expr target_base expr
  in
  match facts with
  | Some facts ->
      let open Value_facts in
      let lower = of_signed_int64 (Int64.of_int lo) in
      let upper = of_signed_int64 (Int64.of_int hi) in
      if compare_integer facts.interval.lo lower >= 0
         && compare_integer facts.interval.hi upper < 0 then begin
        Hashtbl.replace refined_cast_proven_in_bounds_at cast_loc ();
        true
      end else false
  | None -> false

let record_refined_cast_proof lo hi source_ty target_base
    (expr : Ast.expr) cast_loc =
  if not (try_refined_cast_proof lo hi source_ty target_base expr cast_loc)
  then defer_value_proof (fun () ->
    try_refined_cast_proof lo hi source_ty target_base expr cast_loc)

let collect_excluded_cond tyenv (cond : Ast.expr) =
  (* #956: the constant folds at the compared variable's base. *)
  let constant name expr =
    let folded = match StringMap.find_opt name tyenv with
      | Some (t, _) -> fold_at_ty t expr
      | None -> None in
    Option.map (fun value ->
      Value_facts.of_signed_int64 (Int64.of_int value)) folded
  in
  let binding_id expr = match !active_local_bindings with
    | Some bindings -> Local_bindings.id_for_expr bindings expr
    | None -> None
  in
  let singleton var name value = match binding_id var with
    | Some id -> IntMap.singleton id (name, [value])
    | None -> IntMap.empty
  in
  let distinguished = [Value_facts.zero; Value_facts.negative 1L] in
  let ordered_exclusions ~variable_on_left op bound =
    List.filter (fun candidate ->
      let comparison = Value_facts.compare_integer candidate bound in
      match variable_on_left, op with
      | true, Ast.Gt | false, Ast.Lt -> comparison <= 0
      | true, Ast.Lt | false, Ast.Gt -> comparison >= 0
      | _ -> false) distinguished
  in
  let facts_for var name ~variable_on_left op constant_expr =
    match constant name constant_expr with
    | Some value when op = Ast.Ne -> singleton var name value
    | Some value when op = Ast.Gt || op = Ast.Lt ->
        (match binding_id var with
         | Some id ->
             let excluded = ordered_exclusions ~variable_on_left op value in
             if excluded = [] then IntMap.empty
             else IntMap.singleton id (name, excluded)
         | None -> IntMap.empty)
    | _ -> IntMap.empty
  in
  let direct op (left : Ast.expr) (right : Ast.expr) =
    match left.desc, right.desc with
    | Ast.Var name, _ -> facts_for left name ~variable_on_left:true op right
    | _, Ast.Var name -> facts_for right name ~variable_on_left:false op left
    | _ -> IntMap.empty
  in
  let union_values left right =
    List.fold_left (fun values value ->
      if List.exists (Value_facts.equal_integer value) values
      then values else value :: values) left right
  in
  let union_maps left right = IntMap.union (fun _ (name, a) (_, b) ->
    Some (name, union_values a b)) left right
  in
  let intersect_maps left right = IntMap.merge (fun _ a b ->
    match a, b with
    | Some (name, xs), Some (_, ys) ->
        let shared = List.filter (fun x ->
          List.exists (Value_facts.equal_integer x) ys) xs in
        if shared = [] then None else Some (name, shared)
    | _ -> None) left right
  in
  let rec go (expr : Ast.expr) = match expr.desc with
    | Ast.BinOp (Ast.And, a, b) ->
        union_maps (go a) (go b)
    | Ast.BinOp (Ast.Or, a, b) ->
        intersect_maps (go a) (go b)
    | Ast.BinOp ((Ast.Ne | Ast.Gt | Ast.Lt) as op, a, b) -> direct op a b
    | _ -> IntMap.empty
  in
  go cond

let exclusion_additions tyenv cond killed =
  collect_excluded_cond tyenv cond |> IntMap.filter (fun id (name, _) ->
    not (List.mem name killed)
    && (match StringMap.find_opt name tyenv with
        | Some (_, false) -> true
        | Some (_, true) -> IntSet.mem id !active_parameter_bindings
        | None -> false))

let merge_exclusions old added =
  List.fold_left (fun values value ->
    if List.exists (Value_facts.equal_integer value) values
       || List.length values >= Value_facts.max_excluded_values
    then values else value :: values) old added

let with_exclusion_narrowing tyenv cond killed f =
  let additions = exclusion_additions tyenv cond killed |> IntMap.map snd in
  let saved = !active_binding_exclusions in
  active_binding_exclusions := IntMap.union (fun _ old added ->
    Some (merge_exclusions old added)) saved additions;
  Fun.protect ~finally:(fun () -> active_binding_exclusions := saved) f

(* Is this expression built up entirely from compile-time integer
   LITERALS or a real object's address (`IntLit`, `&x`, casts of a
   literal/address-derived value, +/-/* combining two such values)? Used
   to decide whether a cast to an AFFINE OPAQUE pointer type needs
   `unsafe` -- see infer_expr's Cast case, which deliberately checks this
   ONLY for that narrow target (not pointers in general -- see that
   comment for why). Recognizes `0 as usize as *Token`-style null/
   singleton-token sentinels and `&fat_file_token_storage as *FatFile`
   -style singleton addresses -- but deliberately NOT a `let`-bound
   variable, a function's return value, or any other runtime-computed
   quantity. *)
let rec is_literal_derived (e : Ast.expr) : bool =
  match e.desc with
  | IntLit _ -> true
  | AddrOf _ -> true
  | StringLit _ | ByteSliceLit _ -> true
      (* GitHub issue #318: a string literal's address is compiler-known,
         immutable, and unforgeable -- same reasoning already used for
         IntLit above. Currently unreachable from this function's own
         callers (StringLit infers straight to TPtr TU8 and never reaches
         the integer-source-only Cast branch that calls
         is_literal_derived), but this is the single source of truth a
         future general raw-pointer unsafe mandate (issue #325) should
         consult so string literals aren't swept in with calculated
         pointers. *)
  | Cast (_, inner) -> is_literal_derived inner
  | BinOp ((Add | Sub | Mul), a, b) -> is_literal_derived a && is_literal_derived b
  | _ -> false

(* Nesting depth of `unsafe { ... }` expressions around the expression
   currently being inferred. Compilation is single-threaded, so a module
   -level counter is safe (same pattern as llvm_gen's narrowing_ctx).
   Reset at the start of infer_program: a TypeError raised inside an
   unsafe block aborts that compilation with the counter left non-zero,
   and unit tests run many compilations in one process. *)
let unsafe_depth = ref 0

(* Names of every `affine opaque struct`, set once near the start of
   infer_program (before Pass 3 runs) and read from deep inside infer_expr's
   Cast case -- same "module-level ref set once per compilation" pattern as
   unsafe_depth/resolved_call_targets, needed because infer_expr is a
   separate top-level function with no closure access to infer_program's
   own locals. Integer-to-handle construction and resource-flow checks use
   this set (GitHub issue #15 follow-up). *)
let affine_opaque_names = ref StringSet.empty

(* Names of every `linear opaque struct` (OWNERSHIP_KERNEL.md Stage 1,
   GitHub issue #117): exactly-once-on-every-path obligations. Kept as a
   separate set from affine because linear adds all-path discharge,
   no-overwrite, and early-exit obligations. Both kinds reject contraction
   and cast-away; affine alone permits weakening. *)
let linear_opaque_names = ref StringSet.empty

(* The ownership kind of a resolved type, once the program's declarations
   are registered. The flow checks and the common IR (lib/ir_lower.ml) ask
   the same functions. *)
let rec strip_borrow ty = match Ast.strip_singleton ty with
  | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t -> strip_borrow t
  | t -> t

let rec is_affine_type ty = match strip_borrow ty with
  | Ast.TypePtr (Ast.TypeNamed name) -> StringSet.mem name !affine_opaque_names
  | Ast.TypeIndexed (name, _) | Ast.TypeNamed name ->
      StringSet.mem name !affine_opaque_names
  | Ast.TypeView (name, _) ->
      Hashtbl.find_opt view_kinds name = Some Ast.KindAffine
  | Ast.TypeVariant (name, _, targs) ->
      Hashtbl.find_opt variant_kinds name = Some Ast.KindAffine
      || List.exists is_affine_type targs
  | Ast.TypeTuple ts -> List.exists is_affine_type ts
  (* An existential (GitHub issue #183's follow-up) hides its index, not
     its ownership kind: `exists page. PageOwner[page]` still owns the
     SAME single-use resource `PageOwner[N]` would for a known N, so it
     must stay just as tracked -- otherwise a LetMatch-bound existential
     local would silently escape all affine/linear/must-use obligation
     checking the moment its type stopped being written out concretely. *)
  | Ast.TypeExists (_, _, body) -> is_affine_type body
  | _ -> false

let rec is_linear_type ty = match strip_borrow ty with
  | Ast.TypePtr (Ast.TypeNamed name) | Ast.TypeRefMut (Ast.TypeNamed name) ->
      StringSet.mem name !linear_opaque_names
  | Ast.TypeIndexed (name, _) | Ast.TypeNamed name ->
      StringSet.mem name !linear_opaque_names
  | Ast.TypeView (name, _) ->
      Hashtbl.find_opt view_kinds name = Some Ast.KindLinear
  | Ast.TypeVariant (name, _, targs) ->
      Hashtbl.find_opt variant_kinds name = Some Ast.KindLinear
      || List.exists is_linear_type targs
  | Ast.TypeTuple ts -> List.exists is_linear_type ts
  | Ast.TypeExists (_, _, body) -> is_linear_type body
  | _ -> false

(* A trackable place (OWNERSHIP_KERNEL.md Stage 3a, GitHub issue #89
   Hurdle 3): either a bare local/parameter, or ONE level of field
   projection through a bare local/parameter (`h.t`, base must itself be
   a plain identifier -- `f().t`, `arr[i].t` have no stable syntactic
   identity to key tracking on, so they are deliberately NOT paths and
   fall back to the pre-Stage-3 untracked behavior). Array/slice elements
   are also deliberately excluded: a runtime index has no proof of
   distinctness from another index without relational reasoning (the same
   identity between arbitrary runtime indices) -- that is later place/
   proposition work, not this increment. *)
type path =
  | PVar of Local_bindings.id * string
  | PField of Local_bindings.id * string * string

let path_to_string = function
  | PVar (_, n) -> n
  | PField (_, b, ("%provenance_loan" | "%checked_storage" | "%legacy_address")) -> b
  | PField (_, b, "%argument_storage") -> "local storage of " ^ b
  | PField (_, b, f) -> b ^ "." ^ f

(* Taint-only origin tags distinguish checked data loans from legacy region
   contracts. Resource consumption remains keyed by the real authority. *)
let loan_origin = function
  | PVar (id, name) | PField (id, name, _) ->
      PField (id, name, "%provenance_loan")

let loan_authority = function
  | PField (id, name, ("%provenance_loan" | "%checked_storage" | "%legacy_address")) -> PVar (id, name)
  | path -> path

module ResourceFlow = Takibi_core.Delta.Legacy_flow(struct
  type t = path
  let compare = compare
end)

module PathSet = ResourceFlow.Places

(* The current dual consumption lattice now lives behind Takibi Core's
   explicitly transitional Delta.Legacy_flow boundary. Stage 3a widened its
   key from a bare variable name to `path` (above). *)
type consume_sets = ResourceFlow.t

(* Authority-derived region taint (issues #106/#128): local slice/pointer
   name -> the owner or guard paths it was derived from. Checked lazily
   against maybe_consumed at each use, so it shares Legacy_flow's
   union-at-join conservatism with no extra merge logic of its own. *)
module TaintEnv = struct
  include Takibi_core.Delta.Region_taint (PathSet)
  let dependents authority taints =
    List.sort_uniq String.compare
      (dependents authority taints @ dependents (loan_origin authority) taints)
end

(* GitHub issue #299: a publish write token is a linear opaque handle
   with no fields of its own, standing in for the record it was minted
   from. Every field lookup routes through here so that one substitution
   serves both the read and the write path. *)
let publish_record_behind sname =
  match Publish_registry.record_of_token sname with
  | Some record -> record
  | None -> sname

(* GitHub issue #534: which field accesses name a publish record's field,
   keyed by the FieldGet's own location, and whether they went through a
   write token. Filled by infer_field_access, which every field read and
   every Index/SliceOf base passes through, so the checks on the forms
   built from a field -- an element store, a slice, an address -- read the
   answer instead of inferring the base a second time.

   Those forms are the other ways to spell a store. `w.f = v` was the only
   one while every payload field was a scalar, except for `&r.f`, which
   compiled with no `unsafe` and stored with no token. An array field adds
   an element store, a range slice, and the decay to `*elem`. Each is
   refused below except the element store through a live token, which is
   `w.f = v` for one element. *)
let publish_field_at : (Ast.loc, string * string * bool) Hashtbl.t =
  Hashtbl.create 16

let publish_place_of (base : Ast.expr) =
  match base.desc with
  | Ast.FieldGet _ -> Hashtbl.find_opt publish_field_at base.loc
  | _ -> None

let reject_publish_place loc (base : Ast.expr) what =
  match publish_place_of base with
  | Some (record, field, _) ->
      raise (TypeError (loc, Printf.sprintf
        "%s of publish record field '%s.%s' is refused: it would be a place \
         to store through outside publish_begin/publish_commit, where no \
         write token orders the store. Read the field element by element, \
         and write it through the token as `w.%s[i] = v`"
        what record field field))
  | None -> ()

(* GitHub issue #476: which record each `publish_begin` call began, keyed by
   the call's own location. Filled where inference resolves the argument's
   type; read by check_publish_definite_assignment, which walks the AST
   after inference and has no types of its own. *)
let publish_begin_record : (Ast.loc, string) Hashtbl.t = Hashtbl.create 16

(* The payload fields a commit requires. An array field is not among them:
   it is written element by element, usually in a loop that may run no
   times, so "assigned on every path" would never hold of it. Its unwritten
   elements read as publish_begin's scrub leaves them, and a record that
   carries one says how much of it is meaningful in a scalar field of its
   own -- which IS required. *)
let publish_required_fields record =
  let rec is_array = function
    | Ast.TypeArray _ -> true
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) -> is_array t
    | _ -> false
  in
  List.filter_map (fun (fname, fty) ->
    if is_array fty then None else Some fname)
    (Publish_registry.payload_fields record)

(* GitHub issue #476: definite assignment for a publish record's payload.
   The token proved every payload store happens between the clear and the
   commit; it did not prove the writer wrote them all, and a forgotten
   field was published as the scrub's zero, indistinguishable from a zero
   the writer meant.

   A token cannot leave the function that began it -- its type name is not
   one a parameter can spell -- so one walk per function body sees
   everything that happens to it. State per live token: the fields assigned
   on every path so far. An `if` or `match` merges its arms by
   intersection; an arm that returns reaches nothing after it and is left
   out. A loop body may run no times, so what it assigns does not survive
   it, though a commit inside it is checked against what the body did.
   publish_abandon has no requirement: abandoning says the record is not
   being published. *)
let check_publish_definite_assignment (body : Ast.stmt list) =
  let arm_body = function
    | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
    | Ast.ArmByteSliceLit (_, b) -> b
  in
  let merge results =
    match List.filter (fun (_, dead) -> not dead) results with
    | [] -> (StringMap.empty, true)
    | (first, _) :: rest ->
        (List.fold_left (fun acc (m, _) ->
           StringMap.merge (fun _ a b -> match a, b with
             | Some (r, s1), Some (_, s2) -> Some (r, StringSet.inter s1 s2)
             | Some x, None | None, Some x -> Some x
             | None, None -> None) acc m) first rest, false)
  in
  let rec walk env stmts =
    List.fold_left (fun (env, dead) s ->
      if dead then (env, dead) else walk_stmt env s) (env, false) stmts
  and walk_stmt env (s : Ast.stmt) = match s.desc with
    | Ast.Let (_, name, _, init, _) ->
        let env = StringMap.remove name env in
        (match init with
         | Some ({ desc = Ast.Call ("publish_begin", _); _ } as call) ->
             (match Hashtbl.find_opt publish_begin_record call.loc with
              | Some record ->
                  (StringMap.add name (record, StringSet.empty) env, false)
              | None -> (env, false))
         | _ -> (env, false))
    | Ast.LetTuple (names, _) ->
        (List.fold_left (fun env n -> StringMap.remove n env) env names, false)
    | Ast.LetMatch (_, name, _, _, arms) ->
        let (env, dead) = merge (List.map (fun a -> walk env (arm_body a)) arms) in
        (StringMap.remove name env, dead)
    | Ast.Expr e -> (walk_expr env e, false)
    | Ast.Return _ -> (env, true)
    | Ast.Block b | Ast.UnsafeBlock b -> walk env b
    | Ast.If (_, yes, no) -> merge [walk env yes; walk env no]
    | Ast.Match (_, arms) -> merge (List.map (fun a -> walk env (arm_body a)) arms)
    | Ast.While (_, loop) | Ast.For (_, _, _, _, loop)
    | Ast.ForEach (_, _, loop) ->
        ignore (walk env loop);
        (env, false)
    | _ -> (env, false)
  and walk_expr env (e : Ast.expr) = match e.desc with
    | Ast.Assign ({ desc = Ast.FieldGet ({ desc = Ast.Var w; _ }, f); _ }, _) ->
        (match StringMap.find_opt w env with
         | Some (record, set) -> StringMap.add w (record, StringSet.add f set) env
         | None -> env)
    | Ast.Call ("publish_commit", { desc = Ast.Var w; _ } :: _) ->
        (match StringMap.find_opt w env with
         | Some (record, set) ->
             let missing = List.filter (fun f -> not (StringSet.mem f set))
                 (publish_required_fields record) in
             if missing <> [] then
               raise (TypeError (e.loc, Printf.sprintf
                 "publish_commit publishes '%s' with payload field%s %s not \
                  assigned on every path to it: a forgotten field would be \
                  published as publish_begin's zero, which no reader can tell \
                  from a zero that was meant. Assign %s through the token on \
                  every path, or publish_abandon the record"
                 record (if List.length missing = 1 then "" else "s")
                 (String.concat ", " (List.map (fun f -> "'" ^ f ^ "'") missing))
                 (if List.length missing = 1 then "it" else "them")));
             StringMap.remove w env
         | None -> env)
    | Ast.Call ("publish_abandon", { desc = Ast.Var w; _ } :: _) ->
        StringMap.remove w env
    | _ -> env
  in
  ignore (walk StringMap.empty body)

let is_linear_ptr_ty t = match repr t with
  | TPtr (TStruct n) | TRefMut (TStruct n) -> StringSet.mem n !linear_opaque_names
  | TIndexedStruct (n, _) ->
      Hashtbl.find_opt indexed_struct_kinds n = Some Ast.KindLinear
  | _ -> false

let rec is_linear_payload_ty t = match repr t with
  | TPtr (TStruct n) | TRefMut (TStruct n) -> StringSet.mem n !linear_opaque_names
  | TView (n, _) -> Hashtbl.find_opt view_kinds n = Some Ast.KindLinear
  | TVariant (n, _, targs) ->
      (* GitHub issue #732 (Austral's rule): an instance is linear if any
         type argument is. *)
      Hashtbl.find_opt variant_kinds n = Some Ast.KindLinear
      || List.exists is_linear_payload_ty targs
  | TIndexedStruct (n, _) ->
      Hashtbl.find_opt indexed_struct_kinds n = Some Ast.KindLinear
  | TExists (_, _, _, body) | TSingleton (body, _) ->
      is_linear_payload_ty body
  | TTuple ts -> List.exists is_linear_payload_ty ts
  | _ -> false

let rec is_indexed_owner_ty t = match repr t with
  | TIndexedStruct (name, _) ->
      (match Hashtbl.find_opt indexed_struct_kinds name with
       | Some (Ast.KindAffine | Ast.KindLinear) -> true
       | _ -> false)
  | TSingleton (base, _) -> is_indexed_owner_ty base
  | TTuple ts -> List.exists is_indexed_owner_ty ts
  | _ -> false

let rec contains_singleton_ty t = match repr t with
  | TSingleton _ -> true
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) -> contains_singleton_ty t
  | TTuple ts -> List.exists contains_singleton_ty ts
  | TFun (args, ret, _, _) ->
      List.exists contains_singleton_ty args || contains_singleton_ty ret
  | _ -> false

let rec contains_view_ty t = match repr t with
  | TView _ -> true
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) | TSingleton (t, _) -> contains_view_ty t
  | TTuple ts -> List.exists contains_view_ty ts
  | TFun (args, ret, _, _) ->
      List.exists contains_view_ty args || contains_view_ty ret
  | TExists (_, _, _, body) -> contains_view_ty body
  | _ -> false

let rec contains_variant_ty t = match repr t with
  | TVariant _ -> true
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) | TSingleton (t, _) -> contains_variant_ty t
  | TTuple ts -> List.exists contains_variant_ty ts
  | TFun (args, ret, _, _) ->
      List.exists contains_variant_ty args || contains_variant_ty ret
  | TExists (_, _, _, body) -> contains_variant_ty body
  | _ -> false

let rec contains_kinded_variant_ty t = match repr t with
  | TVariant (name, _, targs) ->
      Hashtbl.mem variant_kinds name
      || List.exists (fun t -> contains_kinded_variant_ty t || is_linear_payload_ty t) targs
  | TPtr t | TIo t | TArray (t, _) | TSlice (t, _, _)
  | TAlignedPtr (_, t) | TSingleton (t, _) -> contains_kinded_variant_ty t
  | TTuple ts -> List.exists contains_kinded_variant_ty ts
  | TFun (args, ret, _, _) ->
      List.exists contains_kinded_variant_ty args
      || contains_kinded_variant_ty ret
  | TExists (_, _, _, body) -> contains_kinded_variant_ty body
  | _ -> false

let type_has_explicit_function_effect senv ty =
  let rec visit seen = function
    | Ast.TypeFn (args, ret, effects) ->
        Option.is_some effects
        || List.exists (visit seen) args || visit seen ret
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> visit seen t
    | Ast.TypeTuple ts -> List.exists (visit seen) ts
    | Ast.TypeExists (_, sort, body) -> visit seen sort || visit seen body
    | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
        if StringSet.mem name seen then false
        else
          (match StringMap.find_opt name senv with
           | Some (fields, _, _) ->
               let seen = StringSet.add name seen in
               List.exists (fun (_, field_ty) -> visit seen field_ty) fields
           | None -> false)
    | _ -> false
  in
  visit StringSet.empty ty

let is_tuple_ty t = match repr t with
  | TTuple _ -> true
  | _ -> false

let is_variant_ty t = match repr t with
  | TVariant _ -> true
  | _ -> false

(* Direct calls are resolved during inference.  Codegen must consume this
   exact decision rather than attempting a second overload resolution. *)
let resolved_call_targets = ref StringMap.empty
let pending_call_where :
    Init_flow.call_where_goal list Local_bindings.Expr_table.t StringMap.t ref =
  ref StringMap.empty

let defer_affine_call_where call params args cmp a b diagnostic =
  let arg_for key =
    List.find_map (fun (param, (arg : Ast.expr)) ->
      match repr param, arg.desc with
      | TSingleton (TUsize, value), (Ast.Var _ | Ast.IntLit _)
        when static_atom_key value = Some key -> Some arg
      | _ -> None) (List.combine params args) in
  let rec translate sign (constant, operands) term =
    match static_repr term with
    | SConst n when n >= -Init_pred.limit && n <= Init_pred.limit ->
        Option.map (fun constant -> constant, operands) (checked_add constant (sign * n))
    | SAdd (left, right) | SSub (left, right) as term ->
        Option.bind (translate sign (constant, operands) left) (fun partial ->
          translate (match term with SSub _ -> -sign | _ -> sign) partial right)
    | (SParam _ | SVar _) as term ->
        Option.bind (static_atom_key term) (fun key ->
          Option.map (fun arg -> constant, (sign, arg) :: operands) (arg_for key))
    | _ -> None in
  let constant = if cmp = Ast.WhereLt then -1 else 0 in
  match translate 1 (constant, []) (SSub (b, a)) with
  | Some (constant, (_ :: _ as operands))
    when constant >= -Init_pred.limit && constant <= Init_pred.limit ->
      let key = !active_runtime_bounds_key in
      let table = match StringMap.find_opt key !pending_call_where with
        | Some table -> table
        | None ->
            let table = Local_bindings.Expr_table.create 4 in
            pending_call_where := StringMap.add key table !pending_call_where;
            table in
      let old = Option.value ~default:[] (Local_bindings.Expr_table.find_opt table call) in
      Local_bindings.Expr_table.replace table call (Init_flow.{constant; operands; diagnostic} :: old);
      true
  | _ -> false
let resolved_function_values = ref StringMap.empty
let resolved_indirect_call_effects : string list option StringMap.t ref =
  ref StringMap.empty

(* An inferred alias of a named function still calls that concrete body.
   Keep this separate from codegen's direct-call decisions. Unknown rows
   remain unknown even when their original named value is visible. *)
let resolved_indirect_effect_targets = ref StringMap.empty

let inferred_effect_locs : Lexing.position StringMap.t ref = ref StringMap.empty

let inferred_effect_location key = StringMap.find_opt key !inferred_effect_locs

(* GitHub issue #102: per-variable align(N) info, consulted by AddrOf/Var
   (array decay) in infer_expr to prove *align(N) T for `&x` / an aligned
   array's own name. Two-tier, mirroring how tyenv itself already models
   local-shadows-global: `global_align_bytes_baseline` is populated once,
   early in infer_program (globals are visible everywhere, and their
   names are already guaranteed unique by the toplevel-name-collision
   pass), and `var_align_bytes` is RESEEDED from that baseline at the
   start of every infer_func call, then updated incrementally as that
   function's own `let ... align(N)` locals are processed by infer_stmt's
   Let case -- so a local shadowing an aligned global's name (by
   overwriting the same key) is handled correctly, and no function's
   local aligned variables leak into the NEXT function's inference (the
   reseed discards them). infer_func calls are sequential and never
   nested (Pass 3's own fold), which is what makes this reset discipline
   sound. A function PARAMETER cannot itself be declared align(N) (no
   such syntax exists) so nothing further is needed for parameters. *)
let global_align_bytes_baseline : int StringMap.t ref = ref StringMap.empty
let var_align_bytes : int StringMap.t ref = ref StringMap.empty

(* GitHub issue #108: `private let` global name -> the source file (loc.pos_fname)
   it was declared in. Populated once, early in infer_program (globals are visible
   everywhere and already uniqueness-checked by claim_toplevel_name), then consulted
   by every ident-based reference site below (Var, Assign, Index, AssignIndex,
   SliceOf -- every AST construct that can name a global directly) to reject a
   reference whose OWN loc.pos_fname differs from the declaring file. This is a
   whole-program table rather than a closure-local one for the same reason
   affine_opaque_names/global_align_bytes_baseline above are: infer_expr/infer_stmt
   are top-level functions with no access to infer_program's own locals. *)
let private_globals : (string, string) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #214: names bound by a LOCAL declaration (function
   parameter, let/let mut, tuple destructuring, for-loop counter, foreach
   element, or let-match) within the function currently being type-checked.
   A local binding always shadows a private global of the same name from a
   different file -- e.g. a `backing` parameter must not be misidentified
   as a reference to an unrelated file's `private let backing`. This
   language has no nested function definitions, so "current function" is
   unambiguous; reset once per infer_func call (see there) and once more
   before Pass 3 starts so global-initializer expressions (checked before
   any infer_func call) never see a stale set from a previous compilation
   unit test. Consulted, never itself driving type inference, by
   check_private_global_access below. *)

(* Known limitation: this checks by NAME only, not by resolved binding, so a
   local variable/parameter in a different file that happens to share a
   private global's exact name would previously have been misidentified as
   a violation -- fixed by consulting locally_bound_names above (GitHub
   issue #214; originally noted as a known gap in issue #108). *)
let check_private_global_access (use_loc : Ast.loc) (name : string) : unit =
  if StringSet.mem name !locally_bound_names then ()
  else
    match Hashtbl.find_opt private_globals name with
    | Some decl_file when not (Module_scope.visible ~name ~decl_file use_loc) ->
        raise (TypeError (use_loc, Printf.sprintf
          "'%s' is a private global declared in %s; it may only be referenced \
           from that same file or module" name (Module_scope.scope_text decl_file)))
    | _ ->
        match Hashtbl.find_opt Module_scope.private_consts name with
        | Some decl_file when not (Module_scope.visible ~name ~decl_file use_loc) ->
            raise (TypeError (use_loc, Printf.sprintf
              "'%s' is a private constant of %s; it may not be named here"
              name (Module_scope.scope_text decl_file)))
        | _ -> ()

(* GitHub issue #269: `private fn` name -> the source file it was declared
   in, same discipline as private_globals above. Populated once in
   infer_program, consulted by check_private_function_access at every
   direct-call site (Call's own fname) and function-pointer reference (a
   bare function name used as a value, Var's fenv fallback). *)
let private_functions : (string, string) Hashtbl.t = Hashtbl.create 8

let check_private_function_access (use_loc : Ast.loc) (name : string) : unit =
  if StringSet.mem name !locally_bound_names then ()
  else if Per_cpu_registry.is_preempt_off_call name use_loc then ()
  else
    match Hashtbl.find_opt private_functions name with
    | Some decl_file when not (Module_scope.visible ~name ~decl_file use_loc) ->
        raise (TypeError (use_loc, Printf.sprintf
          "'%s' is a private function declared in %s; it may only be \
           referenced from that same file or module" name
           (Module_scope.scope_text decl_file)))
    | _ -> ()

(* OWNERSHIP_KERNEL.md Stage 2 (GitHub issue #108) tables, populated once
   per infer_program run, same discipline as private_globals above. *)

(* `private ... opaque struct` name -> declaring file. Construction (any
   cast whose TARGET type mentions the name) is declaring-file-only;
   naming the type in annotations stays legal everywhere, so values can
   still be held and passed around outside -- they just cannot be
   conjured there. *)
let private_opaque_types : (string, string) Hashtbl.t = Hashtbl.create 8

(* (struct name, private field name) -> declaring file. *)
let private_struct_fields : (string * string, string) Hashtbl.t = Hashtbl.create 8

(* A private Place(T) field holding linear state is a stable owner slot.
   It is never read, written, or addressed directly; place_take and
   place_put are the only operations that exchange its invariant-owned
   value. *)
let stable_owner_fields : (string * string, unit) Hashtbl.t = Hashtbl.create 8
let stable_owner_structs : (string, unit) Hashtbl.t = Hashtbl.create 8

let is_stable_owner_field sname fname =
  Hashtbl.mem stable_owner_fields (sname, fname)

let rec contains_fixed_dma_record_ty t = match repr t with
  | TStruct name -> Dma_fixed_registry.is_fixed name
  | TPtr t | TAlignedPtr (_, t) | TArray (t, _) | TSlice (t, _, _)
  | TIo t | TRef t | TRefMut t | TSingleton (t, _)
  | TExists (_, _, _, t) -> contains_fixed_dma_record_ty t
  | _ -> false

(* GitHub issue #369: is this type, or anything reachable inside it,
   stable owner storage?

   The predicate already existed as a local inside the validation pass
   (ast_contains_stable_owner_value), used to REJECT such a type in
   positions that cannot hold it. This is the same question asked from
   outside, so that a compile-time assertion can act on it -- the
   difference between "a caller must remember which allocation entry
   point to use" and the compiler saying so.

   Answers against the registry directly rather than through the
   validation pass's declared-type resolution: by the time this is asked,
   monomorphization has substituted every type parameter, so what arrives
   is a concrete name. *)
let rec type_contains_stable_owner (ty : Ast.type_expr) : bool =
  match ty with
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      Hashtbl.mem stable_owner_structs name
  | Ast.TypeIo t | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _)
  | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
  | Ast.TypeSingleton (t, _) | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
  | Ast.TypeExists (_, _, t) | Ast.TypeArraySym (t, _)
  | Ast.TypeSliceSym (t, _) -> type_contains_stable_owner t
  | Ast.TypeTuple ts -> List.exists type_contains_stable_owner ts
  | Ast.TypeFn (args, ret, _) ->
      List.exists type_contains_stable_owner args
      || type_contains_stable_owner ret
  | _ -> false

(* Stable owner containers are locations, not ordinary values. A pointer to
   one is the intended API surface, but wrapping the value in another runtime
   aggregate must not turn whole-container copies back on. *)
let rec contains_stable_owner_value_ty t = match repr t with
  | TStruct name | TIndexedStruct (name, _) -> Hashtbl.mem stable_owner_structs name
  | TIo t | TArray (t, _) | TSlice (t, _, _) | TSingleton (t, _)
  | TExists (_, _, _, t) -> contains_stable_owner_value_ty t
  | TTuple ts -> List.exists contains_stable_owner_value_ty ts
  | TFun (args, ret, _, _) ->
      List.exists contains_stable_owner_value_ty args
      || contains_stable_owner_value_ty ret
  | TPtr _ | TAlignedPtr _ -> false
  | _ -> false

(* GitHub issue #554: a publish record stored as a whole value. `slot =
   other`, `ring[i] = r`, `*p = r` and `h.ev = r` each write the
   publication field with an ordinary store, and no write token orders it
   against the payload. #299's rule gates every store to one FIELD through
   the token; these store the record itself. A record embedded by value in
   an ordinary struct is stored by assigning that struct, so fields are
   followed. Pointers are not -- storing a pointer writes no record. *)
let rec type_contains_publish (senv : senv) (t : Ast.type_expr) = match t with
  | Ast.TypeNamed name ->
      Publish_registry.is_publish name
      || (match StringMap.find_opt name senv with
          | Some (fields, _, _) ->
              List.exists (fun (_, ft) -> type_contains_publish senv ft) fields
          | None -> false)
  | Ast.TypeArray (t, _) | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeIo t
  | Ast.TypeSingleton (t, _) -> type_contains_publish senv t
  | _ -> false

let rec contains_publish_value_ty (senv : senv) t = match repr t with
  | TStruct name -> type_contains_publish senv (Ast.TypeNamed name)
  | TIo t | TArray (t, _) | TSingleton (t, _) | TExists (_, _, _, t) ->
      contains_publish_value_ty senv t
  | TTuple ts -> List.exists (contains_publish_value_ty senv) ts
  | _ -> false

let publish_whole_store_message =
  "a publish record cannot be assigned as a whole: the store would write its \
   publication field with no write token to order it after the payload. \
   Write the payload through publish_begin's token, and copy a record out \
   with publish_copy"

(* A `struct no_copy` owns its storage location. Check the entire value type
   so a containing struct or array cannot overwrite or copy it indirectly.
   A pointer to it is only an address and does not copy the value. *)
let rec no_copy_in_ast_type (senv : senv) (t : Ast.type_expr) = match t with
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      if No_copy_registry.is_no_copy name then Some name
      else (match StringMap.find_opt name senv with
        | Some (fields, _, _) ->
            List.find_map (fun (_, field_ty) -> no_copy_in_ast_type senv field_ty)
                fields
        | None -> (match Hashtbl.find_opt variant_defs name with
            | Some cases -> List.find_map (fun (_, payload) ->
                Option.bind payload (no_copy_in_ast_type senv)) cases
            | None -> None))
  | Ast.TypeVariant (name, _, _) -> no_copy_in_ast_type senv (Ast.TypeNamed name)
  | Ast.TypeArray (t, _) | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeIo t
  | Ast.TypeSingleton (t, _) | Ast.TypeExists (_, _, t) ->
      no_copy_in_ast_type senv t
  | Ast.TypeTuple ts -> List.find_map (no_copy_in_ast_type senv) ts
  | _ -> None

let rec no_copy_in_value_ty (senv : senv) t = match repr t with
  | TStruct name -> no_copy_in_ast_type senv (Ast.TypeNamed name)
  | TIndexedStruct (name, _) -> no_copy_in_ast_type senv (Ast.TypeNamed name)
  | TVariant (name, _, _) -> no_copy_in_ast_type senv (Ast.TypeNamed name)
  | TIo t | TArray (t, _) | TSingleton (t, _) | TExists (_, _, _, t) ->
      no_copy_in_value_ty senv t
  | TTuple ts -> List.find_map (no_copy_in_value_ty senv) ts
  | _ -> None

(* Guarded storage is accessed through its field API, never transferred as
   an aggregate. Follow inline storage only: addresses do not copy pointees.
   This also covers protected fields inside arrays, tuples and variants. *)
let rec guarded_storage_in_ast senv seen = function
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _)
  | Ast.TypeVariant (name, _, _) ->
      if List.mem name seen then None else
      let seen = name :: seen in
      (match StringMap.find_opt name senv with
       | Some (fields, _, _) -> List.find_map (fun (field, ty) ->
           match Guarded_registry.lock_of name field with
           | Some lock -> Some (name ^ "." ^ field, lock)
           | None -> guarded_storage_in_ast senv seen ty) fields
       | None -> Option.bind (Hashtbl.find_opt variant_defs name) (fun cases ->
           List.find_map (fun (_, payload) ->
             Option.bind payload (guarded_storage_in_ast senv seen)) cases))
  | Ast.TypeArray (t, _) | Ast.TypeIo t | Ast.TypeSingleton (t, _)
  | Ast.TypeExists (_, _, t) | Ast.TypeRefined (_, _, t, _)
  | Ast.TypeMultiple (_, t) -> guarded_storage_in_ast senv seen t
  | Ast.TypeTuple ts -> List.find_map (guarded_storage_in_ast senv seen) ts
  | _ -> None

let reject_guarded_aggregate senv loc ty =
  match guarded_storage_in_ast senv [] (to_ast ty) with
  | None -> ()
  | Some (field, lock) -> raise (TypeError (loc, Printf.sprintf
      "aggregate access contains guarded_by storage '%s' (lock %s); use the guarded field API, not a whole-value or bulk access"
      field lock))

(* Bulk reads can race too. A guard permits its payload API, not byte access
   to an enclosing lock's own representation. Fresh raw initialization stays
   an explicit trusted boundary, rather than an exemption for every &mut. *)
let reject_bulk_access senv loc ty =
  reject_guarded_aggregate senv loc ty;
  match no_copy_in_value_ty senv ty with
  | None -> ()
  | Some name -> raise (TypeError (loc, Printf.sprintf
      "bulk access contains no_copy storage '%s'; use its field API or explicit trusted initialization"
      name))

let reject_no_copy_whole_store senv loc ty =
  reject_guarded_aggregate senv loc ty;
  match no_copy_in_value_ty senv ty with
  | None -> ()
  | Some name -> raise (TypeError (loc, Printf.sprintf
      "struct no_copy '%s' cannot be assigned as a whole; use its field API"
      name))

let reject_no_copy_value senv loc ty =
  reject_guarded_aggregate senv loc ty;
  match no_copy_in_value_ty senv ty with
  | None -> ()
  | Some name -> raise (TypeError (loc, Printf.sprintf
      "struct no_copy '%s' cannot be copied by value; use its address or create fresh storage"
      name))

(* struct name -> declaring file, present iff the struct has at least one
   private field: constructing such a struct via a struct literal writes
   every field, private ones included, so the literal itself is
   declaring-file-only (this is what makes smart constructors real). *)
let private_struct_lit : (string, string) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #1693, maintainer D70 (b): type name -> declaring file, for
   every struct, owned struct, opaque handle, view and variant, so a `sink`
   that would end a linear value can ask where its type lives. *)
let type_decl_files : (string, string) Hashtbl.t = Hashtbl.create 64

(* private erased view name -> declaring file. Naming remains public; only
   the explicit `view Name` mint expression is restricted. *)
let private_views : (string, string) Hashtbl.t = Hashtbl.create 8

let check_private_view_construction (loc : Ast.loc) name =
  match Hashtbl.find_opt private_views name with
  | Some file when not (Module_scope.visible ~decl_file:file loc) ->
      raise (TypeError (loc, Printf.sprintf
        "cannot mint private view '%s' outside its declaring file '%s'"
        name file))
  | _ -> ()

(* Every opaque struct name of any kind, for the pointer-arithmetic
   completeness check (Stage 2 Part C): arithmetic on a pointer needs the
   pointee's size, which an opaque (incomplete) type does not have. Found
   via a user-review probe: `t + 1` on an affine handle passed BOTH type
   inference and kind checking (BinOp operands are non-consuming, so the
   result was a second tracked value conjured without consuming the
   first) and died only as an invalid-LLVM-IR internal error. *)
let opaque_struct_names_all = ref StringSet.empty

(* By-value construction of CPU authority includes arrays and tuples,
   but not indirection or a function's result type. *)
let contains_cpu_authority_value_ty (senv : senv) ty =
  let rec contains seen ty = match repr ty with
    | TStruct name | TIndexedStruct (name, _) ->
        Some name = Per_cpu_registry.authority_name ()
        || (not (StringSet.mem name seen)
            && match StringMap.find_opt name senv with
               | Some (fields, _, _) ->
                   let seen = StringSet.add name seen in
                   List.exists (fun (_, ty) -> contains seen (of_ast ty)) fields
               | None -> false)
    | TArray (ty, _) | TIo ty | TSingleton (ty, _) | TExists (_, _, _, ty) ->
        contains seen ty
    | TTuple ts -> List.exists (contains seen) ts
    | _ -> false
  in
  contains StringSet.empty ty

(* Default construction observes the existing private ownership boundary.
   Locals have undefined bytes; zeroed globals select variant case zero.
   Ordinary indirection constructs no pointee, but an opaque owning handle
   is itself a permission value. No initialization/liveness claim is made. *)
let check_private_default_construction ~zeroed (senv : senv) loc ty =
  let check table name = match Hashtbl.find_opt table name with
    | Some file when not (Module_scope.visible ~decl_file:file loc) ->
        raise (TypeError (loc, Printf.sprintf
          "cannot default-construct private ownership-bearing type '%s' \
           outside its declaring file '%s'; use that file's constructor" name file))
    | _ -> () in
  let owned_opaque name = StringSet.mem name !affine_opaque_names
                         || StringSet.mem name !linear_opaque_names in
  let rec walk seen ty =
    let ty = repr ty in
    if not (List.mem ty seen) then begin
      let seen = ty :: seen in
      match ty with
      | TIndexedStruct (name, _) | TStruct name ->
          (match Hashtbl.find_opt indexed_struct_kinds name with
           | Some (Ast.KindAffine | Ast.KindLinear) -> check private_struct_lit name
           | _ -> ());
          (match StringMap.find_opt name senv with
           | Some (fields, _, _) -> List.iter (fun (_, ty) -> walk seen (of_ast ty)) fields
           | None -> ())
      | TPtr inner | TAlignedPtr (_, inner) | TRefMut inner ->
          (match strip_singleton inner with
           | TStruct name when owned_opaque name -> check private_opaque_types name
           | _ -> ())
      | TView (name, _) ->
          (match Hashtbl.find_opt view_kinds name with
           | Some (Ast.KindAffine | Ast.KindLinear) -> check private_views name
           | _ -> ())
      | TVariant (name, _, targs) ->
          (match Hashtbl.find_opt variant_defs name with
           | Some cases ->
               let cases = if zeroed then List.filteri (fun i _ -> i = 0) cases else cases in
               with_variant_type_args name targs (fun () ->
                 List.iter (fun (_, payload) -> Option.iter
                   (fun ty -> walk seen (of_ast ty)) payload) cases)
           | None -> ())
      | TArray (ty, _) | TIo ty | TSingleton (ty, _) | TExists (_, _, _, ty) -> walk seen ty
      | TTuple ts -> List.iter (walk seen) ts
      | _ -> ()
    end
  in
  walk [] ty

(* GitHub issue #906: a global without an initializer is zero-filled, so
   its type must admit the all-zero bit pattern. Walks struct fields,
   array elements and variant case zero's payload; a refined integer
   whose range excludes zero has no zeroed value. *)
let check_zero_admissible (senv : senv) loc name ty =
  let reject what =
    raise (TypeError (loc, Printf.sprintf
      "global '%s' has no initializer, so it starts zeroed, but %s does not \
       admit zero; give it an initializer" name what)) in
  let rec walk seen ty =
    let ty = repr ty in
    if not (List.mem ty seen) then begin
      let seen = ty :: seen in
      match ty with
      | TRefinedInt (lo, hi, _) ->
          if not (lo <= 0 && 0 < hi) then
            reject (Printf.sprintf "its refined range {%d..<%d}" lo hi)
      | TRef _ | TRefMut _ -> reject "a reference type"
      | TIndexedStruct (sname, _) | TStruct sname ->
          (match StringMap.find_opt sname senv with
           | Some (fields, _, _) ->
               List.iter (fun (_, fty) -> walk seen (of_ast fty)) fields
           | None -> ())
      | TVariant (vname, _, targs) ->
          (match Hashtbl.find_opt variant_defs vname with
           | Some ((_, payload) :: _) ->
               with_variant_type_args vname targs (fun () ->
                 Option.iter (fun pty -> walk seen (of_ast pty)) payload)
           | _ -> ())
      | TArray (ety, n) -> if n > 0 then walk seen ety
      | TIo ety | TSingleton (ety, _) | TExists (_, _, _, ety) -> walk seen ety
      | _ -> ()
    end
  in
  walk [] ty

let dma_prefix_constructors : (string, Ast.loc) Hashtbl.t = Hashtbl.create 4
let dma_prefix_owner_candidates = ref StringSet.empty
let certified_dma_rx_mints = ref StringSet.empty

let readonly_dma_owner name = StringSet.mem name !dma_prefix_owner_candidates

let check_private_type_construction (loc : Ast.loc) (target : Ast.type_expr) =
  let rec walk = function
    | Ast.TypeNamed n ->
        (match Dma_fixed_registry.record_of_token n with
         | Some record ->
             raise (TypeError (loc, Printf.sprintf
               "fixed DMA authority '%s' for '%s' cannot be constructed by a cast"
               n record))
         | None -> ());
        (match Hashtbl.find_opt private_opaque_types n with
         | Some file when not (Module_scope.visible ~decl_file:file loc) ->
             raise (TypeError (loc, Printf.sprintf
               "cannot construct a value of private type '%s' outside its \
                declaring file '%s' (that file's functions are the only \
                legal source)" n file))
         | _ -> ())
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeSingleton (t, _)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> walk t
    | Ast.TypeIndexed (n, _) when
        Hashtbl.find_opt indexed_struct_kinds n <> Some Ast.KindPlain ->
        if readonly_dma_owner n then
          raise (TypeError (loc, "a cast cannot construct a sealed DMA receive owner"));
        (match Hashtbl.find_opt private_struct_lit n with
         | Some file when not (Module_scope.visible ~decl_file:file loc) ->
             raise (TypeError (loc, Printf.sprintf
               "cannot construct a value of private type '%s' outside its declaring file '%s'"
               n file))
         | _ -> ())
    | Ast.TypeTuple ts -> List.iter walk ts
    | _ -> ()
  in
  walk target

let projected_lock_constructors : (Ast.loc, string) Hashtbl.t = Hashtbl.create 4
let projected_lock_addresses : (Ast.loc, string * string) Hashtbl.t = Hashtbl.create 8

let check_private_field_access (loc : Ast.loc) (sname : string) (fname : string) =
  match Hashtbl.find_opt private_struct_fields (sname, fname) with
  | Some _ when Per_cpu_registry.rewritten_global loc <> None
                && Per_cpu_registry.authority_name () = Some sname -> ()
  | Some _ when Owned_by_registry.is_select loc
                && Hashtbl.fold (fun _ (d : Owned_by_registry.decl) acc ->
                     acc || (d.token = sname && d.field = fname))
                     Owned_by_registry.decls false -> ()
  | Some file when not (Module_scope.visible ~decl_file:file loc) ->
      raise (TypeError (loc, Printf.sprintf
        "field '%s.%s' is private to '%s'; go through that file's accessor \
         functions" sname fname file))
  | _ -> ()

let check_private_struct_literal (loc : Ast.loc) (sname : string) =
  match Hashtbl.find_opt private_struct_lit sname with
  | Some file when not (Module_scope.visible ~decl_file:file loc) ->
      raise (TypeError (loc, Printf.sprintf
        "cannot construct struct '%s' with a literal outside '%s': it has \
         private fields (use that file's constructor functions)" sname file))
  | _ -> ()

let check_ptr_arith_complete (loc : Ast.loc) (t : ty) =
  match repr t with
  | TPtr (TStruct n) | TAlignedPtr (_, TStruct n)
    when StringSet.mem n !opaque_struct_names_all ->
      raise (TypeError (loc, Printf.sprintf
        "pointer arithmetic/indexing on '*%s' is not allowed: '%s' is an \
         opaque (incomplete) type with no size" n n))
  | _ -> ()

(* Same "opaque struct has no known layout" reasoning as
   check_ptr_arith_complete, applied to Deref instead of arithmetic/
   indexing: `*p` for p: *OpaqueStruct has no size/fields to load, so it
   must be rejected here too rather than reaching llvm_gen.ml and
   producing an internal-compiler-error LLVM `load` of an opaque type. An
   affine/linear opaque handle's whole point is that its pointee never
   really exists (see is_literal_derived's callers -- these values are
   typically minted from a bare integer/address, e.g. `0 as usize as
   *Lease`), so this closes the same hole arithmetic/indexing already
   had, for the one remaining pointer operation that could still reach
   the missing-size problem. *)
let check_deref_complete (loc : Ast.loc) (t : ty) =
  match repr t with
  | TPtr (TStruct n) | TAlignedPtr (_, TStruct n)
    when StringSet.mem n !opaque_struct_names_all ->
      raise (TypeError (loc, Printf.sprintf
        "cannot dereference '*%s': '%s' is an opaque (incomplete) type \
         with no size" n n))
  | _ -> ()

let rec gcd a b = if b = 0 then abs a else gcd b (a mod b)

(* Is this integer expression PROVABLY a multiple of some compile-time-
   known k > 0 (and if so, the largest such k this simple analysis finds)?
   Used by infer_expr's pointer-arithmetic case to decide whether
   `aligned_ptr + offset` stays *align(N) T (offset must be provably a
   multiple of N -- see that case's own comment). Deliberately NOT a
   general symbolic/congruence solver: a literal OR a named compile-time
   constant (Const_env.bound_value, the same resolver the Mul range-
   propagation case above already uses for e.g. `idx * RX_BUF_SIZE`) is a
   multiple of itself; `_ * K` or `K * _` is a multiple of that K
   regardless of the other (unknown) operand's value -- the concrete case
   this exists for, `eth_rx_bufs + eth_rx_cur * ETH_BUF_SIZE`; and a sum/
   difference of two independently-provable multiples is a multiple of
   their gcd. Any other shape (a bare non-constant variable, a function
   call, multiplying two non-constant operands, ...) yields None -- the
   caller then requires `unsafe`, same as everywhere else this scoped-not
   -general style of proof falls short in this codebase. *)
(* #961: only divisibility by the alignment, a power of two N <= 2^w, is
   concluded from the reads below; the native reading differs from the
   machine value by a multiple of 2^64, so N divides one iff it divides the
   other. *)
let rec provable_multiple_of (e : Ast.expr) : int option =
  (* fold-not-proof: divisibility only, see above. *)
  match Const_env.bound_value e with
  | Some n when n <> 0 -> Some (abs n)
  | _ ->
  match e.desc with
  | Cast (_, inner) -> provable_multiple_of inner
  | BinOp (Mul, a, b) ->
      (* fold-not-proof: divisibility only, see provable_multiple_of. *)
      (match Const_env.bound_value a, Const_env.bound_value b with
       | Some n, _ when n <> 0 -> Some (abs n)
       | _, Some n when n <> 0 -> Some (abs n)
       | _ -> None)
  | BinOp ((Add | Sub), a, b) ->
      (match provable_multiple_of a, provable_multiple_of b with
       | Some ka, Some kb -> Some (gcd ka kb)
       | _ -> None)
  | _ -> None

(* GitHub issue #102 Stage 2: is EVERY element of this pointee type
   itself guaranteed to start N bytes apart? If the pointee is a struct
   declared with its OWN `align(M)` where M is a multiple of N, GEP's
   element-wise stride (sizeof(struct), itself a multiple of M because
   struct `align(M)` tail-pads to it -- see Type_layout) means ANY
   integer element offset preserves *align(N) T, not just an offset
   PROVABLY a multiple of N in bytes (provable_multiple_of, above) --
   distinct proof source, needed for `eth_rx_descs + i` (examples/
   common_stm32/eth.tkb's `rx_desc_ptr`/`tx_desc_ptr`: EthDmaDesc is
   `align(32)`, so stepping by whole elements, for ANY `i`, never
   crosses into the middle of a cache line). *)
let elem_stride_aligned (senv : senv) (n : int) (elem : ty) : bool =
  match elem with
  | TStruct sname ->
      (match StringMap.find_opt sname senv with
       | Some (_, _, Some m) -> m mod n = 0
       | _ -> false)
  | _ -> false

(* GitHub issue #325: is this expression a real object's address (`&x`),
   possibly wrapped in casts? Unlike is_literal_derived (used by #218's
   general calculated-pointer-cast gate), check_kinded_ptr_cast_needs_
   unsafe below deliberately does NOT exempt bare integer literals -- only
   `&x`. Measured 2026-08-17: every literal-derived affine/linear
   opaque-pointer cast in kernel/, examples/, and linux_user/ is a
   `0 as usize as *Token`-style test/sentinel construction (17 sites, all
   in examples/linux_user/ ownership-checker fixtures -- kernel/ declares
   no affine/linear opaque structs at all), confirming this function's own
   original comment ("nothing legitimate ever needs to fabricate one from
   an arbitrary computed integer -- every real handle in this codebase
   already comes from that type's own constructor"): a literal sentinel is
   exactly as unprovable to the compiler as a runtime-discovered one, so it
   now gets the same no-literal-exemption treatment #316 already gave
   `*io`. *)
let rec is_addr_derived (e : Ast.expr) : bool =
  match e.desc with
  | AddrOf _ -> true
  | Cast (_, inner) -> is_addr_derived inner
  | _ -> false

(* GitHub issue #15 follow-up (narrowed by #325): require `unsafe` for a
   cast that builds an AFFINE/LINEAR OPAQUE pointer from anything other
   than a real object's address (`&x`) -- see is_addr_derived's comment
   just above for why literals lost their exemption here, and
   is_literal_derived's comment for why this is scoped to affine/linear
   targets only, not pointer casts in general. Called from infer_expr's
   Cast case for BOTH ways a source integer can reach that point (a plain
   unrefined base, or a TRefinedInt -- e.g. a refined `{0..<4 as usize}`
   loop-proven index), since those are two separate match arms there and
   neither should skip this check. *)
let check_kinded_ptr_cast_needs_unsafe loc (src_expr : Ast.expr) (tgt : ty) =
  match tgt with
  (* GitHub issue #1420: an aligned handle pointer is the same handle; it
     used to skip this check, so `64 as *align(8) L` minted one. *)
  | TPtr (TStruct sname) | TAlignedPtr (_, TStruct sname)
    when StringSet.mem sname !affine_opaque_names
         || StringSet.mem sname !linear_opaque_names ->
      if not (is_addr_derived src_expr) then begin
        if !unsafe_depth = 0 then
          raise (TypeError (loc,
            "casting a non-address value to an affine/linear handle asserts \
             it is valid with no evidence; write `unsafe { ... as "
            ^ to_string tgt ^ " }` to mark it"))
        else
          (* GitHub issue #328: this is the "consumed" branch --
             unsafe_depth > 0 is the only reason this cast is allowed.
             See type_checker_consumed_unsafe_at's own comment. *)
          note_type_checker_unsafe_use ()
      end
  | _ -> ()

let is_io_pointer_ty = function
  | TPtr (TIo _) | TAlignedPtr (_, TIo _) -> true
  | _ -> false

(* GitHub issue #316's decision: unlike check_kinded_ptr_cast_needs_unsafe's
   affine/linear case just above, `*io T` construction gets NO literal
   exemption. A hardcoded MMIO address (`0x107FFF9000 as *io u32`) is just
   as unprovable to the compiler as a runtime-discovered one (a PCI BAR
   scan today, a future dtb/ACPI table walk) -- the only difference is
   human reviewability, and that is exactly what marking the site with
   `unsafe` is for, not a reason to skip marking it. Deliberately applies
   to EVERY cast producing a *io-shaped target, regardless of the source
   expression's own shape (integer, *T, or another *io U being
   reinterpreted): the claim being asserted ("this really is a valid,
   correctly-sized hardware register region") is the same unprovable
   claim either way. Does NOT apply to ordinary pointer arithmetic on an
   ALREADY *io-typed value (`io_ptr + 4`) -- that is stepping an
   already-audited pointer, not minting a new one, matching this
   language's general "unsafe is not extended to plain pointer
   arithmetic" stance (see "unsafe { ... }" in SPEC.md). *)
let check_io_ptr_cast_needs_unsafe loc (tgt : ty) =
  if is_io_pointer_ty tgt then begin
    if !unsafe_depth = 0 then
      raise (TypeError (loc, Printf.sprintf
        "casting to '%s' asserts it denotes a real, correctly-sized hardware \
         register with no evidence (GitHub issue #316); write `unsafe { ... \
         as %s }` to mark it"
        (to_string tgt) (to_string tgt)))
    else
      (* GitHub issue #328: see type_checker_consumed_unsafe_at's comment. *)
      note_type_checker_unsafe_use ()
  end

(* Companion to check_io_ptr_cast_needs_unsafe for the IMPLICIT coercion
   path SPEC.md's "MMIO / Volatile" section documents ("An integer literal
   can be assigned directly to an MMIO pointer type"): `let dr: *io u8 =
   0x09000000;` never goes through an `as` Cast AST node at all, because
   IntLit's inferred type (infer_expr's `IntLit _ -> fresh ()` case) is a
   fully unconstrained metavariable that unifies with *io T directly at
   whichever Let/Assign/Return/Call-arg/struct-or-array-literal-field site
   the annotation lives -- the exact same site list check_literal_fits_
   refined already covers, called alongside it everywhere that function is
   called. Deliberately keyed on the raw AST shape (`e.desc = IntLit`) --
   any other expression shape reaching a *io-typed target without a Cast
   node would already have failed ordinary unification (TUsize does not
   unify with TPtr(TIo _)), so IntLit is the only implicit-coercion shape
   that can reach here at all. *)
let check_io_ptr_literal_needs_unsafe loc (e : Ast.expr) (target : ty) =
  match e.desc with
  | Ast.IntLit _ when is_io_pointer_ty target ->
      if !unsafe_depth = 0 then
        raise (TypeError (loc, Printf.sprintf
          "assigning an integer literal directly to '%s' asserts it denotes \
           a real, correctly-sized hardware register with no evidence \
           (GitHub issue #316); write `unsafe { ... }` around it"
          (to_string target)))
      else
        (* GitHub issue #328: see type_checker_consumed_unsafe_at's comment. *)
        note_type_checker_unsafe_use ()
  | _ -> ()

(* GitHub issue #218: reject casting a non-literal integer to an ORDINARY
   (non-affine/linear) pointer unless the boundary is explicitly unsafe.
   `*io T` is exempted here because its dedicated hard error above already
   handles it, and affine/linear opaque targets are likewise already gated. *)
(* Every recoverable TypeError, in encounter order: outer statements record
   directly during infer_func, while an error outside that recovery boundary
   is caught around infer_func in Pass 3. Reset at the start of every
   infer_program call. Empty on a clean compilation; Pass 3 raises the final
   single TypeError/MultiTypeError before later passes run, so nothing outside
   this file needs to read it. *)
let collected_type_errors : (Ast.loc * string) list ref = ref []

(* GitHub issue #1558: a usize/isize literal, folded constant, or constant
   shift count that does not fit the configured pointer width used to be
   accepted and silently truncated (riscv32 dropped 0xFFFF000000000000),
   and the shift check ran only in riscv32 codegen, so the ptr32 type-check
   mode (--internal-check-pointer-bits 32) never saw `a << 40`. A literal's
   type is a metavariable until its context resolves it, so each candidate
   is recorded here and judged after every body is inferred
   (check_pointer_width_constants). Every rule is vacuous at 64 bits (an
   Int64 literal pattern always fits; usize shifts >= 64 stay codegen's
   #234 error), so 64-bit targets accept and reject exactly as before. *)
type pointer_width_check =
  | Width_literal of Ast.expr * Int64.t * ty
  | Width_folded of Ast.expr * ty
  | Width_shift of Ast.loc * ty * Ast.expr
  (* GitHub issue #1927: every shift amount, constant or not, must be
     proved below the operand's bit width at the configured target. *)
  | Shift_amount of Ast.loc * ty * ty * Ast.expr
  (* GitHub issue #1653 (maintainer decision D48): `a op b as T` parses as
     `(a op b) as T`; recorded when the operand is an unparenthesized
     arithmetic BinOp, judged once literal types have resolved. *)
  | Cast_operand of Ast.loc * Ast.binop * ty * ty

let pending_pointer_width_checks : pointer_width_check list ref = ref []

(* Literals written as `-N` / `0 - N`: an isize may hold one more there
   (0 - 2147483648 is the 32-bit minimum). Compared physically. *)
let negated_width_literals : Ast.expr list ref = ref []

(* GitHub issue #1565: a `for` loop's exclusive `..<` end may be one past
   its fixed-width counter's largest value (`for i in 0..<256` over a u8).
   Compared physically. *)
let exclusive_end_literals : Ast.expr list ref = ref []

let pointer_sized_base t =
  match repr t with
  | TSingleton _ | TRefinedInt _ | TMultiple _ ->
      (match repr (canon_ty (repr t)) with
       | TUsize -> Some false | TIsize -> Some true | _ -> None)
  | TUsize -> Some false
  | TIsize -> Some true
  | _ -> None

(* GitHub issue #1565: the fixed-width integer types narrower than 64 bits.
   A literal resolved to one of them that does not fit used to be accepted
   and silently truncated on every target (`let b: u32 = 0x100000000`). *)
let fixed_width_base t =
  let of_base = function
    | TU8 -> Some (false, 8) | TU16 | TU16Be -> Some (false, 16)
    | TU32 | TU32Be -> Some (false, 32)
    | TI8 -> Some (true, 8) | TI16 -> Some (true, 16) | TI32 -> Some (true, 32)
    | _ -> None in
  match repr t with
  | TSingleton _ | TRefinedInt _ | TMultiple _ -> of_base (repr (canon_ty (repr t)))
  | t -> of_base t

(* Whether a literal leaf of [e] alone already does not fit; a folded
   expression containing one is reported at the leaf only. *)
let width_literal_fits ~signed bits (k : Int64.t) =
  let hi = if signed then Int64.(sub (shift_left 1L (bits - 1)) 1L)
    else if bits >= 64 then Int64.max_int
    else Int64.(sub (shift_left 1L bits) 1L) in
  bits >= 64 || (Int64.compare k 0L >= 0 && Int64.compare k hi <= 0)

let rec has_unfit_literal_leaf ~signed bits (e : Ast.expr) =
  match e.desc with
  | Ast.IntLit k -> not (width_literal_fits ~signed bits k)
  | Ast.BinOp (_, a, b) ->
      has_unfit_literal_leaf ~signed bits a || has_unfit_literal_leaf ~signed bits b
  | _ -> false

(* GitHub issue #1927: a shift whose amount is not below the operand's
   bit width is LLVM poison, and riscv32's hardware takes the amount modulo
   32 (a usize printed by shifting 60 printed every word twice). The amount
   is proved in range only by its type: a compile-time constant in
   0..<width, or a refined integer whose range lies inside 0..<width
   (a loop counter, a `& 63` mask, a branch-narrowed value). Anything else is
   a compile error on every target; the width is the operand's nominal one,
   with usize/isize at the configured pointer width. *)
let shift_operand_bits ~bits t =
  let base = match repr t with
    | TSingleton _ | TRefinedInt _ | TMultiple _ -> repr (canon_ty (repr t))
    | t -> t in
  match base with
  | TU8 | TI8 -> Some 8
  | TU16 | TI16 | TU16Be -> Some 16
  | TU32 | TI32 | TU32Be -> Some 32
  | TU64 | TI64 -> Some 64
  | TUsize | TIsize -> Some bits
  | _ -> None

let shift_amount_check ~bits err loc t1 t2 (amount : Ast.expr) =
  match shift_operand_bits ~bits t1 with
  | None -> ()
  | Some w ->
      let const = fold_at_ty t2 amount in
      (match const with
       | Some _ when bits < 64 && pointer_sized_base t1 <> None ->
           (* Width_shift already reports a pointer-sized constant count at
              32 bits, with the message the ptr32 inventories record. *)
           ()
       | Some n ->
           (* fold-not-proof: a rejection; an in-range constant needs no
              further proof, and z3 is not asked about a literal. *)
           if n < 0 || n >= w then
             err loc (Printf.sprintf
               "shift count %d is out of range for the %d-bit operand of \
                this shift (GitHub issue #1927)" n w)
       | None ->
           (match repr t2 with
            | TRefinedInt (lo, hi, _) when lo >= 0 && hi <= w -> ()
            | TRefinedInt (lo, hi, _) ->
                err loc (Printf.sprintf
                  "shift amount has range {%d..<%d}, which is not inside \
                   0..<%d for the %d-bit operand of this shift; narrow it \
                   (a refined type, a branch, or `& %d`) (GitHub issue #1927)"
                  lo hi w w (w - 1))
            | t ->
                err loc (Printf.sprintf
                  "shift amount of type '%s' is not proved below %d, the bit \
                   width of this shift's operand; give it a refined range \
                   inside 0..<%d (a refined type, a branch, or `& %d`) \
                   (GitHub issue #1927)"
                  (to_string t) w w (w - 1))))

let check_pointer_width_constants () =
  (* Inference-only callers configure no target and keep the historical
     width-agnostic acceptance, like #1548's instruction rows. *)
  let bits = match Target_info.configured_triple () with
    | None -> 64
    | Some _ -> Target_info.pointer_bit_width () in
  let name signed = if signed then "isize" else "usize" in
  List.iter (fun check ->
    let err loc msg =
      (* A cast literal can be recorded twice (#1558's Cast case). *)
      if not (List.mem (loc, msg) !collected_type_errors) then
        collected_type_errors := (loc, msg) :: !collected_type_errors in
    match check with
    | Width_literal (lit, k, t) ->
        let negated_min = Int64.shift_left 1L (bits - 1) in
        (match pointer_sized_base t with
         | Some true when bits < 64 && Int64.equal k negated_min
                          && List.memq lit !negated_width_literals -> ()
         (* #1567: a const the parser folded below zero wraps at the
            target width; it is not a written over-wide literal. *)
         | Some _ when bits < 64 && Const_env.is_wrapped_literal lit k
                       && Int64.compare k
                            (Int64.neg (Int64.shift_left 1L bits)) >= 0 -> ()
         | Some signed when not (width_literal_fits ~signed bits k) ->
             err lit.loc (Printf.sprintf
               "integer literal 0x%Lx does not fit the %d-bit %s of this \
                target (GitHub issue #1558)" k bits (name signed))
         | Some _ -> ()
         | None ->
             (match fixed_width_base t with
              | Some (true, w) when Int64.equal k (Int64.shift_left 1L (w - 1))
                                    && (List.memq lit !negated_width_literals
                                        || List.memq lit !exclusive_end_literals) -> ()
              | Some (false, w) when Int64.equal k (Int64.shift_left 1L w)
                                     && List.memq lit !exclusive_end_literals -> ()
              | Some (signed, w) when not (width_literal_fits ~signed w k) ->
                  err lit.loc (Printf.sprintf
                    "integer literal 0x%Lx does not fit %s (GitHub issue #1565)"
                    k (Types.to_string (repr (canon_ty (repr t)))))
              | _ -> ()))
    | Width_folded (e, t) ->
        (match pointer_sized_base t with
         | Some signed when bits < 64 && not (has_unfit_literal_leaf ~signed bits e) ->
             (* fold-not-proof: a rejection; a fold outside the width is refused. *)
             (match Const_env.folded_value e with
              | Some v ->
                  let lo = - (1 lsl (bits - 1)) in
                  let hi = if signed then 1 lsl (bits - 1) else 1 lsl bits in
                  if v < lo || v >= hi then
                    err e.loc (Printf.sprintf
                      "constant expression folds to %d, which does not fit \
                       the %d-bit %s of this target (GitHub issue #1558)"
                      v bits (name signed))
              | None -> ())
         | Some _ -> ()
         | None ->
             (* GitHub issue #1652 (D47): the #1565 literal rule's
                counterpart for a folded constant expression, e.g.
                `200 + 100` typed u8, which used to wrap silently. *)
             (match fixed_width_base t with
              | Some (signed, w) when not (has_unfit_literal_leaf ~signed w e) ->
                  (* fold-not-proof: a rejection; a fold outside the width is refused. *)
                  (match Const_env.folded_value e with
                   | Some v ->
                       let lo = if signed then - (1 lsl (w - 1)) else 0 in
                       let hi = if signed then 1 lsl (w - 1) else 1 lsl w in
                       if v < lo || v >= hi then
                         err e.loc (Printf.sprintf
                           "constant expression folds to %d, which does not \
                            fit %s (GitHub issue #1652)"
                           v (Types.to_string (repr (canon_ty (repr t)))))
                   | None -> ())
              | _ -> ()))
    | Width_shift (loc, t, amount) ->
        (* At 64 bits codegen's #234 check already rejects the same counts
           with its own message; this rule closes the ptr32 gap only. *)
        (match pointer_sized_base t with
         | Some signed when bits < 64 ->
             (* fold-not-proof: a rejection; an out-of-range count is refused. *)
             (match Const_env.folded_value amount with
              | Some n when n < 0 || n >= bits ->
                  err loc (Printf.sprintf
                    "shift count %d is out of range for the %d-bit %s of this \
                     target (GitHub issue #1558)" n bits (name signed))
              | _ -> ())
         | _ -> ())
    | Shift_amount (loc, t1, t2, amount) ->
        shift_amount_check ~bits err loc t1 t2 amount
    | Cast_operand (loc, op, src, target) ->
        let base t = match repr t with
          | TSingleton _ | TRefinedInt _ | TMultiple _ -> repr (canon_ty (repr t))
          | t -> t in
        (match base src, base target with
         | TVar _, _ | _, TVar _ -> ()
         | s, t when Types.to_string s = Types.to_string t -> ()
         | s, t ->
             let opname = match op with
               | Ast.Add -> "+" | Ast.Sub -> "-" | Ast.Mul -> "*" | Ast.Div -> "/"
               | Ast.Mod -> "%" | Ast.Shl -> "<<" | Ast.Shr -> ">>" | _ -> "?" in
             err loc (Printf.sprintf
               "`a %s b as %s` parses as `(a %s b) as %s`, so `%s` is computed \
                in %s before the cast. Write `(a %s b) as %s` or cast the \
                operands, e.g. `(a as %s) %s (b as %s)` (GitHub issue #1653)"
               opname (Types.to_string t) opname (Types.to_string t) opname
               (Types.to_string s) opname (Types.to_string t)
               (Types.to_string t) opname (Types.to_string t))))
    (List.rev !pending_pointer_width_checks);
  pending_pointer_width_checks := [];
  negated_width_literals := [];
  exclusive_end_literals := []

let is_io_pointee = function
  | TIo _ -> true
  | _ -> false

(* GitHub issue #659: a null raw pointer cannot be written or tested in safe
   code. Absence is a closed variant whose case carries `&T`, or a sentinel
   object returned by reference -- the maintained kernel already spells it
   the second way. A literal zero is never a legitimate address constructor:
   the literal-address exemption above exists for MMIO base addresses, and
   none of them is zero. A null that arrives from a RUNTIME integer cast is a
   mint-site obligation (it needs `unsafe` above), not a typing question.

   `literal_zero_through_casts` looks through casts, because `0 as usize as
   *T` is the same null spelled with an intermediate integer. Const_env
   supplies the value of a `const` and of literal arithmetic. *)
let rec literal_zero_through_casts (e : Ast.expr) : bool =
  match e.desc with
  | Cast (_, inner) -> literal_zero_through_casts inner
  | _ ->
      (* fold-not-proof: rejects a null; any fold that reads 0 is refused. *)
      (match Const_env.folded_value e with Some 0 -> true | _ -> false)

let is_raw_pointer_ty t =
  match repr t with
  | TPtr _ | TAlignedPtr _ -> true
  | _ -> false

(* GitHub issues #884, #942: the comparison, arithmetic and bitwise
   operators are defined only on scalar values (integers, bool, enums,
   pointers and references; each operator's own rule narrows further).
   Code generation lowers each of them to one LLVM instruction, so an
   aggregate operand used to reach LLVM verification as an internal error.
   The match lists every constructor without a wildcard, so a new type
   constructor must decide here whether it is scalar. Returns the name of
   the kind that is not, or None. An enum is a TStruct by name but lowers to
   its underlying integer, so [is_enum] keeps it comparable. *)
let rec non_scalar_kind ~is_enum t =
  match repr t with
  | TBool | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64
  | TU16Be | TU32Be | TIsize | TUsize
  | TPtr _ | TAlignedPtr _ | TRef _ | TRefMut _ | TFun _ | TVar _ -> None
  | TRefinedInt (_, _, t) | TMultiple (_, t) | TSingleton (t, _) | TIo t ->
      non_scalar_kind ~is_enum t
  | TStruct name when is_enum name -> None
  | TStruct _ | TIndexedStruct _ -> Some "struct"
  | TVariant _ -> Some "variant"
  | TArray _ -> Some "array"
  | TSlice _ -> Some "slice"
  | TTuple _ -> Some "tuple"
  | TExists _ -> Some "existential package"
  | TView _ -> Some "view"
  | TVoid -> Some "void"
  | TSrcLoc -> Some "SrcLoc"

let binop_symbol : Ast.binop -> string = function
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%"
  | Lt -> "<" | Gt -> ">" | Le -> "<=" | Ge -> ">=" | Eq -> "==" | Ne -> "!="
  | Or -> "||" | And -> "&&" | Bor -> "|" | Bxor -> "^" | Band -> "&"
  | Shr -> ">>" | Shl -> "<<"

let null_pointer_advice =
  "use a closed variant whose case carries &T, or return a sentinel object \
   by reference (GitHub issue #659)"

let check_null_pointer_literal loc (src_expr : Ast.expr) (tgt : ty) =
  if is_raw_pointer_ty tgt && literal_zero_through_casts src_expr then
    raise (TypeError (loc, Printf.sprintf
      "a literal zero cast to %s writes a null raw pointer: %s"
      (to_string tgt) null_pointer_advice))

(* GitHub issue #772: a raw cast that reinterprets memory as a different
   pointee (`*u8 as *T`, `slice as *T`, a literal address `as *T`) lets
   arbitrary bytes stand for T. When T holds a value whose type claims more
   than its bytes (raw_claim_reason), reading it could yield a false claim
   -- a refined field out of range, a bool that is neither -- so the cast
   needs `unsafe`. Casting to the source's own pointee makes no new claim. *)
let check_raw_claim_needs_unsafe senv eenv loc (src_ty : ty) (tgt : ty) =
  let tgt_pointee = match tgt with
    | TPtr p | TAlignedPtr (_, p) -> Some p | _ -> None in
  (* `io` only changes how the bytes are accessed, not what they claim. *)
  let rec strip_io t = match repr t with TIo t' -> strip_io t' | t' -> t' in
  let same_pointee p = match repr src_ty with
    | TPtr i | TAlignedPtr (_, i) | TRef i | TRefMut i -> strip_io i = strip_io p
    | TSlice (el, _, _) -> strip_io el = strip_io p
    | _ -> false in
  match tgt_pointee with
  | Some p when not (same_pointee p) ->
      (match raw_claim_reason senv eenv [] (to_ast p) with
       | None -> ()
       | Some why ->
           if !unsafe_depth > 0 then note_type_checker_unsafe_use ()
           else
             raise (TypeError (loc, Printf.sprintf
               "casting %s to %s lets arbitrary bytes stand for a value \
                whose type claims more than its bytes (%s); write \
                `unsafe { ... as %s }` to mark it (GitHub issue #772)"
               (to_string src_ty) (to_string tgt) why (to_string tgt))));
      (* GitHub issue #794: the reverse direction. A writable pointer of a
         different pointee over a claim-carrying source lets raw byte writes
         break the source's claim; `as []const u8` is the safe read-only
         byte view. *)
      let src_pointee = match repr src_ty with
        | TPtr i | TAlignedPtr (_, i) | TRef i | TRefMut i -> Some i
        | TSlice (el, _, _) -> Some el
        | _ -> None in
      (match src_pointee with
       | None -> ()
       | Some sp ->
           (* A reinterpretation must not silently erase the protection that
              the bulk-access gate reads from the pointee's type. *)
           if no_copy_in_value_ty senv sp <> None
              || guarded_storage_in_ast senv [] (to_ast sp) <> None then
             if !unsafe_depth > 0 then note_type_checker_unsafe_use ()
             else raise (TypeError (loc,
               "erasing protected storage through a raw-pointer cast requires unsafe; its no_copy or guarded_by boundary would be lost"));
           (match raw_claim_reason senv eenv [] (to_ast sp) with
            | None -> ()
            | Some why ->
                if !unsafe_depth > 0 then note_type_checker_unsafe_use ()
                else
                  raise (TypeError (loc, Printf.sprintf
                    "casting %s to %s gives a writable view whose raw byte \
                     writes can break the source's claim (%s); read the \
                     bytes through `as []const u8`, or write `unsafe { ... \
                     as %s }` to mark it (GitHub issue #794)"
                    (to_string src_ty) (to_string tgt) why (to_string tgt)))))
  | _ -> ()

let check_nonliteral_ptr_cast_needs_unsafe loc (src_expr : Ast.expr) (tgt : ty) =
  if not (is_literal_derived src_expr) then
    match tgt with
    | TPtr (TStruct sname) | TAlignedPtr (_, TStruct sname)
      when StringSet.mem sname !affine_opaque_names
        || StringSet.mem sname !linear_opaque_names -> ()
    | TPtr elem | TAlignedPtr (_, elem) when not (is_io_pointee elem) ->
        if !unsafe_depth > 0 then
          (* An explicit unsafe block records this calculated-address mint
             as an audited boundary and tells the unnecessary-unsafe lint
             that the block has a real purpose. *)
          note_type_checker_unsafe_use ()
        else
          raise (TypeError (loc, Printf.sprintf
            "casting a non-literal integer to %s asserts it is a valid \
             pointer with no evidence (GitHub issue #218); migrate this \
             boundary to a checked slice or wrap it in unsafe"
            (to_string tgt)))
    | _ -> ()

(* Slice 3: ownership-bearing values cannot be cast away. The temporary
   affine-to-usize exception existed only for null-sentinel acquisition;
   kind-carrying variants replace that encoding. `unsafe` does not duplicate
   or forget Delta permissions. *)
let check_resource_cast_away loc (src_ty : ty) =
  match repr src_ty with
  | TView (name, _) ->
      raise (TypeError (loc, Printf.sprintf
        "cannot cast erased view '%s': views have no runtime representation"
        name))
  | TIndexedStruct (sname, _) ->
      raise (TypeError (loc, Printf.sprintf
        "cannot cast indexed owner '%s': use its declaring module's constructor/accessor functions"
        sname))
  | TVariant (name, _, _) ->
      raise (TypeError (loc, Printf.sprintf
        "cannot cast variant '%s': inspect it with match" name))
  (* GitHub issue #1420: the aligned spelling of the handle, too. *)
  | TPtr (TStruct sname) | TAlignedPtr (_, TStruct sname)
    when StringSet.mem sname !linear_opaque_names
         || StringSet.mem sname !affine_opaque_names ->
      raise (TypeError (loc, Printf.sprintf
        "cannot cast an affine/linear value (*%s) to anything: use a variant for fallible ownership"
        sname))
  | _ -> ()

(* GitHub issue #102: casting an INTEGER expression to *align(N) T requires
   either `unsafe` or a compile-time proof the value is actually a multiple
   of N (provable_multiple_of, above) -- same "unchecked assertion must be
   visibly marked" reasoning as check_kinded_ptr_cast_needs_unsafe just
   above, applied to alignment instead of affine-handle identity. Called
   from infer_expr's Cast case for integer sources (both the plain and
   TRefinedInt match arms); a POINTER source casting to *align(N) T is a
   separate case, handled inline via `unify` where TPtr src is matched,
   since that is a widening/narrowing check between two pointer types, not
   an "is this integer's value provably X" question. *)
let check_aligned_ptr_cast_needs_unsafe loc (src_expr : Ast.expr) (tgt : ty) =
  match tgt with
  | TAlignedPtr (n, _) ->
      (match provable_multiple_of src_expr with
       | Some k when k mod n = 0 -> ()
       | _ ->
           if !unsafe_depth = 0 then
             raise (TypeError (loc, Printf.sprintf
               "casting a non-literal integer to %s asserts alignment with \
                no evidence; write `unsafe { ... as %s }` to mark it"
               (to_string tgt) (to_string tgt)))
           else
             (* GitHub issue #328: proof failed, so unsafe_depth > 0 is the
                only reason this cast is allowed -- see
                type_checker_consumed_unsafe_at's own comment. Unlike the
                `Some k when k mod n = 0` case above, this genuinely
                consumed the justification (previously, this whole branch
                wasn't even evaluated when already inside unsafe, so
                whether the proof would have succeeded or failed was never
                distinguished -- now it always is, so a cast that HAPPENS
                to sit inside unsafe but was always provably aligned
                anyway does not get wrongly credited as "needing" it). *)
             note_type_checker_unsafe_use ())
  | _ -> ()

(* GitHub issue #239: companion to types.ml's of_ast_in_scope check, for the
   handful of sites that mint a *T directly from an already-resolved `ty`
   (array-to-pointer decay, address-of) rather than from an Ast.type_expr
   annotation -- an of_ast_in_scope-only check would miss e.g. `let mut p:
   *u8 = ...; let pp = &p;` (pp's `**u8` is never written down, so no
   TypePtr AST node exists to reject; it is inferred straight from p's own
   already-resolved ty). Every other TPtr/TAlignedPtr construction in this
   file reconstructs an element type taken from an ALREADY pointer-typed
   value (pointer arithmetic, deref widening), so it can only repeat a
   nesting level that would already have been rejected when that pointer
   was first minted; only true minting sites need this call. *)
let check_no_nested_ptr_mint loc (inner : ty) =
  if is_ty_pointer_shaped inner then
    raise (TypeError (loc,
      "nested pointer indirection (e.g. **T) is not allowed; \
       Takibi has no ownership/lifetime model for multi-level pointers \
       (GitHub issue #239)"))

(* GitHub issue #310: per-variable "why didn't the early-return guard
   above narrow this" hint, name -> explanation text. Declared here
   (ahead of check_expr, its sole reader) so the reader has no forward
   reference to record_guard_narrow_hints (its writer, defined later
   near negate_cond -- see that function's own comment for the full
   design). Reset per function (see infer_func), matching
   locally_bound_names' own per-function-scoping precedent. *)
let guard_narrow_hints : (string, string) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #311: this file's own resolved type for an Index/
   AssignIndex node's index expression, keyed by that expression's own
   location -- consulted by llvm_gen.ml as the primary source for its
   own bounds-check-elision decision, instead of independently
   re-deriving narrowing via its own separate narrowing_ctx (the
   duplication this issue is about). Scoped narrowly to Index/
   AssignIndex's own index sub-expression specifically (not a general
   "annotate every use site" mechanism) per this issue's own
   investigation comment: it is the one consumer of narrowing_ctx that
   matters for trap-site soundness reporting, and the two files'
   independent re-derivation of narrowing has already caused two real,
   found gaps (issue #296, #311's own history).

   Sound to trust as the PRIMARY source, not just a supplementary check:
   `it` is exactly the proof type-checking itself used to accept the
   program (the same `infer_expr ... idx` call whose result later flows
   into unify_at/refinement checks elsewhere) -- codegen eliding a check
   based on it can only UNDER-prove relative to what a hand-rolled
   codegen-side re-derivation might have found (a missed optimization,
   never a soundness bug), since it never claims more than type-checking
   itself already established.

   Deliberately NOT a full replacement for llvm_gen.ml's own idx_ty
   computation: llvm_gen.ml's Const_env.bound_value fast path stays
   FIRST and unconditional, since `it` does not capture a compile-time
   constant's exact value the way Const_env.bound_value does (a `const`
   reference's own registered tyenv entry is its DECLARED type, e.g.
   plain usize, not a refined singleton reflecting the literal) --
   replacing that fast path with this table would regress existing
   trap-free constant-indexed accesses (e.g. `tcp[TCP_FLAGS]`)
   into needing a runtime check. The separate #213 slice_index_ctx
   mechanism (llvm_gen.ml-only, no type_inf.ml counterpart) is also left
   completely untouched -- it answers a different question ("is this
   exactly the same already-checked base/index pair") this table cannot
   express. Reset once per compilation (not per-function): the location
   key is unique across the whole program, and Index/AssignIndex nodes
   in different functions never collide. *)
let index_resolved_ty : (Lexing.position, Ast.type_expr) Hashtbl.t = Hashtbl.create 64

(* GitHub issue #372: the static length a slice-creation cast proved for its
   source place, keyed by that source expression's location. llvm_gen.ml's
   own Cast case already holds the elem-0 pointer it needs (gen_expr decays
   an array-typed place to exactly that) but not the length, and the place's
   declared type is no longer visible there -- a struct field's un-decayed
   [T; N] would have to be walked a second time to recover it. Recorded here
   instead, on the same reasoning (and with the same loc-keyed shape) as
   index_resolved_ty above: two independent derivations of one static fact
   is what issues #296/#311 found real gaps in. Reset with it below. *)
let slice_cast_len : (Lexing.position, int) Hashtbl.t = Hashtbl.create 64
(* GitHub issue #794: source location -> byte length of a pointer's byte view. *)
let byte_view_len : (Lexing.position, int) Hashtbl.t = Hashtbl.create 16

(* Collect per-variable bounds from a condition: v >= lo / v < hi / && chains.
   Returns name -> (lo_opt, hi_opt). Commutative forms (lo < v) are also handled. *)
(* Collect per-variable bounds from an if condition. A comparison
   constrains `Var n` whenever the OTHER operand's static value range is
   known: an integer literal k is {k..<k+1}, a Const_env constant likewise;
   addition/subtraction of those constants is folded before narrowing;
   and a variable whose binding is refined contributes its own range
   (`total_len <= ip_len_in_frame` narrows total_len's upper bound to
   ip_len_in_frame's static maximum -- the fact collapses to a CONSTANT at
   collection time, so this is still interval reasoning, not a relational
   domain, and no new kill obligations arise: the constant was true when
   the condition executed and n's own kill is governed by written_names as
   before). Equality (`ihl == 20`) narrows to the operand's exact range.
   Sync rule: llvm_gen.ml's collect_bounds_cond is the same algorithm over
   its own binding tables; change the two together. *)
let collect_bounds tyenv (cond : Ast.expr) : (int option * int option) StringMap.t =
  let take_lo a b = match a, b with
    | Some x, Some y -> Some (max x y)
    | Some _, None -> a | None, _ -> b in
  let take_hi a b = match a, b with
    | Some x, Some y -> Some (min x y)
    | Some _, None -> a | None, _ -> b in
  let update name lo_opt hi_opt acc =
    let (pl, ph) = match StringMap.find_opt name acc with
      | Some p -> p | None -> (None, None) in
    StringMap.add name (take_lo lo_opt pl, take_hi hi_opt ph) acc
  in
  (* Static value range of a comparison operand, when known. *)
  (* #956: a constant folds at the base of the variable it is compared
     with, the width the comparison runs at. *)
  let range_of ~against (e : Ast.expr) =
    let folded = match StringMap.find_opt against tyenv with
      | Some (t, _) -> fold_at_ty t e
      | None -> None in
    match folded with
    | Some k -> Some (k, k + 1)
    | None ->
        (match e.desc with
         | Var m ->
             (match StringMap.find_opt m tyenv with
              | Some (t, _) ->
                  (match repr t with
                   | TRefinedInt (a, b, _) -> Some (a, b)
                   | _ -> None)
              | None -> None)
         | _ -> None)
  in
  (* n <op> rhs where rhs's range is {c..<d} (so c <= rhs <= d-1). *)
  let constrain_left op n (c, d) acc =
    match op with
    | Ast.Ge -> update n (Some c)       None           acc
    | Ast.Gt -> update n (Some (c + 1)) None           acc
    | Ast.Le -> update n None           (Some d)       acc
    | Ast.Lt -> update n None           (Some (d - 1)) acc
    | Ast.Eq -> update n (Some c)       (Some d)       acc
    | _ -> acc
  in
  (* lhs <op> n where lhs's range is {c..<d} -- the mirrored constraints. *)
  let constrain_right op n (c, d) acc =
    match op with
    | Ast.Ge -> update n None           (Some d)       acc  (* n <= lhs *)
    | Ast.Gt -> update n None           (Some (d - 1)) acc  (* n <  lhs *)
    | Ast.Le -> update n (Some c)       None           acc  (* n >= lhs *)
    | Ast.Lt -> update n (Some (c + 1)) None           acc  (* n >  lhs *)
    | Ast.Eq -> update n (Some c)       (Some d)       acc
    | _ -> acc
  in
  (* GitHub issue #1936: `n != k` excludes one value, which narrows only
     when k is an end of n's range as the binding holds it (an unsigned
     base's floor is 0): `v != 0` makes an unsigned v {1..}, and so does
     the fallthrough of `if (v == 0 || ...) { return; }`. *)
  let binding_range n = match StringMap.find_opt n tyenv with
    | Some (t, _) ->
        (match repr t with
         | TRefinedInt (a, b, _) -> Some (Some a, Some b)
         | t when is_unsigned_ty t -> Some (Some 0, None)
         | _ -> None)
    | None -> None in
  let constrain_ne n (c, d) acc =
    if d <> c + 1 then acc
    else match binding_range n with
      | Some (Some lo, _) when lo = c -> update n (Some (c + 1)) None acc
      | Some (_, Some hi) when hi = d -> update n None (Some c) acc
      | _ -> acc
  in
  let rec go (e : Ast.expr) acc = match e.desc with
    | BinOp (And, e1, e2) -> go e2 (go e1 acc)
    | BinOp (Ne, l, r) ->
        let acc = match l.desc with
          | Var n ->
              (match range_of ~against:n r with
               | Some rng -> constrain_ne n rng acc
               | None -> acc)
          | _ -> acc
        in
        (match r.desc with
         | Var n ->
             (match range_of ~against:n l with
              | Some rng -> constrain_ne n rng acc
              | None -> acc)
         | _ -> acc)
    | BinOp ((Ge | Gt | Le | Lt | Eq) as op, l, r) ->
        let acc = match l.desc with
          | Var n ->
              (match range_of ~against:n r with
               | Some rng -> constrain_left op n rng acc
               | None -> acc)
          | _ -> acc
        in
        (match r.desc with
         | Var n ->
             (match range_of ~against:n l with
              | Some rng -> constrain_right op n rng acc
              | None -> acc)
         | _ -> acc)
    | _ -> acc
  in
  go cond StringMap.empty

(* Narrow the type environment for the then-branch of an if statement.
   Narrows int bindings (both mutable and immutable) when both lo and hi bounds are proven
   by the condition. Mutability is preserved so that assignment inside the branch still works.
   Codegen-side narrowing for bounds-check elision goes through the same kill rule.

   Invalidation (kill) rule: a variable the branch body may write to, alias
   (&x), or rebind is NOT narrowed at all -- the condition only proves the
   range at the moment it was evaluated, and any later write invalidates
   that proof (`if (v >= 0 && v < 8) { v = 100; use(v); }`). The kill set
   comes from Ast.written_names; llvm_gen.ml's apply_narrowing/_mut use the
   same function on the same body (sync rule -- see written_names' comment). *)
let narrow_from_cond senv tyenv (cond : Ast.expr) (then_body : Ast.stmt list) =
  let killed = Ast.written_names then_body in
  let bounds = collect_bounds tyenv cond in
  let env =
    StringMap.fold (fun name (lo_opt, hi_opt) env ->
      if List.mem name killed then env
      else match StringMap.find_opt name env with
      (* Already refined (e.g. an immutable let whose initializer was
         itself refined, kept via the "proofs survive weaker
         annotations" rule -- see check_bound_shadowing/B-plan) --
         INTERSECT rather than no-op. Without this, a variable that
         arrives at the if already-refined (very common once P4a's
         interval propagation is in play) would silently keep its
         WIDER pre-existing range instead of the tighter one the
         condition just proved, e.g. `icmp_len: {0..<1481}` at entry
         plus `if (icmp_len >= 8 && icmp_len <= 1480)` must become
         {8..<1481}, not stay {0..<1481}.
         GitHub issue #99: a single-sided `hi`-only condition (lo_opt =
         None) still narrows here, falling back to the variable's OWN
         already-proven `elo` as the effective lower bound -- sound
         unconditionally, since `elo` was already established as a valid
         lower bound before this condition was even reached. *)
      | Some (TRefinedInt (elo, ehi, base), is_mut) ->
          (match lo_opt, hi_opt with
           | Some lo, Some hi -> StringMap.add name (TRefinedInt (max lo elo, min hi ehi, base), is_mut) env
           | None, Some hi    -> StringMap.add name (TRefinedInt (elo, min hi ehi, base), is_mut) env
           | Some lo, None    -> StringMap.add name (TRefinedInt (max lo elo, ehi, base), is_mut) env
           | None, None       -> env)
      (* Any plain primitive integer type can be narrowed, not just
         TI32 -- a u8/u16/u32/u64/usize/i8/i16/i64-typed variable
         narrowed by an if-condition keeps ITS OWN type as the
         refined range's base (see types.ml's TRefinedInt comment).
         GitHub issue #99: for an UNSIGNED base with no lo_opt from the
         condition (e.g. `if (off < 511)`, not `if (off >= 0 && off <
         511)`), 0 is already a sound lower bound regardless of the
         condition -- every unsigned value is trivially >= 0 -- so the
         redundant explicit `>= 0` check is no longer required to trigger
         narrowing. Signed bases still require an explicit lo (no implicit
         floor exists for them). *)
      | Some ((TI8|TI16|TI32|TI64|TU8|TU16|TU32|TU64|TIsize|TUsize) as base, is_mut) ->
          let lo_opt = match lo_opt with
            | Some _ -> lo_opt
            | None -> if is_unsigned_ty base then Some 0 else None
          in
          (match lo_opt, hi_opt with
           | Some lo, Some hi -> StringMap.add name (TRefinedInt (lo, hi, base), is_mut) env
           | _ -> env)
      | _ -> env
    ) bounds tyenv
  in
  (* Slice minimum-length narrowing: `if (s.len >= K)` upgrades s's proven
     minimum for the branch. Same kill rule; llvm_gen's apply_narrowing/_mut
     consume the same Ast.slice_len_mins (sync rule). *)
  List.fold_left (fun env (name, k) ->
    if List.mem name killed then env
    else match StringMap.find_opt name env with
      | Some (t, is_mut) ->
          (match repr t with
           | TSlice (el, m, access) when k > m ->
               StringMap.add name (TSlice (el, k, access), is_mut) env
           | _ -> env)
      | None -> env
  ) env (Ast.slice_len_mins ~resolve_const:Const_env.find
           ~resolve_bound:(static_slice_bound senv) cond)

(* Logical negation of a condition expression, for narrowing the
   fallthrough path after an early-return guard (`if (cond) { return
   ...; }` with no else -- see stmt_list_always_returns/narrow_from_cond
   below). De Morgan's laws for And/Or, flipped relational operators for
   comparisons. Deliberately conservative: any condition shape not
   listed (function calls, field/index access used as a bool, anything
   this file's own `collect_bounds` would not have understood on the
   POSITIVE side either) returns None rather than guessing, matching
   collect_bounds' own "only known shapes contribute a bound" philosophy
   just above. Only ever applied to a condition already accepted by
   check_cond as boolean, so no further validation is needed here. *)
let rec negate_cond (e : Ast.expr) : Ast.expr option =
  match e.desc with
  | BinOp (And, a, b) ->
      (match negate_cond a, negate_cond b with
       | Some na, Some nb -> Some { e with desc = BinOp (Or, na, nb) }
       | _ -> None)
  | BinOp (Or, a, b) ->
      (match negate_cond a, negate_cond b with
       | Some na, Some nb -> Some { e with desc = BinOp (And, na, nb) }
       | _ -> None)
  | BinOp (Lt, a, b) -> Some { e with desc = BinOp (Ge, a, b) }
  | BinOp (Ge, a, b) -> Some { e with desc = BinOp (Lt, a, b) }
  | BinOp (Le, a, b) -> Some { e with desc = BinOp (Gt, a, b) }
  | BinOp (Gt, a, b) -> Some { e with desc = BinOp (Le, a, b) }
  | BinOp (Eq, a, b) -> Some { e with desc = BinOp (Ne, a, b) }
  | BinOp (Ne, a, b) -> Some { e with desc = BinOp (Eq, a, b) }
  | _ -> None

(* The single `addr` index a place operation's guard carries: the lock
   it holds. Shared by the same-container form and the guarded_by form. *)
let place_guard_lock op (guard : Ast.expr) gt =
  (* Whichever shape the guard is. GitHub issue #451: a guard was an erased
     `linear view` until a real lock needed one to carry the interrupt mask
     it must restore, which a view cannot do -- it has no runtime payload.
     So a linear STRUCT with the same static parameters is equally a guard
     here, and the check is the same question asked of
     `indexed_struct_params` instead of `view_params`. What a place
     operation needs from a guard is its identity, and that is erased in
     both. *)
  let single_addr_arg formals args =
    let addr_args = List.fold_left2 (fun found (_, sort) arg ->
      match sort with
      | Ast.TypeNamed "addr" -> arg :: found
      | _ -> found) [] formals args in
    match addr_args with
    | [lock] -> lock
    | _ -> raise (TypeError (guard.loc,
        (op ^ " guard must carry exactly one addr index")))
  in
  match repr gt with
  | TView (name, args)
    when Hashtbl.find_opt view_kinds name = Some Ast.KindLinear ->
      single_addr_arg
        (Option.value (Hashtbl.find_opt view_params name) ~default:[]) args
  | TIndexedStruct (name, args)
    when Hashtbl.find_opt indexed_struct_kinds name = Some Ast.KindLinear ->
      single_addr_arg
        (Option.value (Hashtbl.find_opt indexed_struct_params name) ~default:[])
        args
  (* Phrased to keep the older half of the sentence intact:
     examples/stable_owner_without_guard_wrong pins this diagnostic as a
     substring, and AGENTS.md is explicit that a compiler change does not
     license editing examples/. The message has to grow rather than be
     rewritten. *)
  | _ -> raise (TypeError (guard.loc,
      (op ^ " requires a linear erased-view guard or an \
       indexed linear struct guard carrying one addr")))

(* GitHub issue #637 step A: an IoHandle__T's fields other than its private
   address are T's registers. *)
let io_handle_prefix = "IoHandle__"
let io_block_behind sname fname =
  let lp = String.length io_handle_prefix in
  if fname <> "address" && String.length sname > lp
     && String.sub sname 0 lp = io_handle_prefix then
    let block = String.sub sname lp (String.length sname - lp) in
    if Io_struct_registry.is_io block then Some block else None
  else None

(* Where a register is reached through a handle: requires_devices. *)
let io_handle_accesses : (string, unit) Hashtbl.t = Hashtbl.create 16


(* Calls are resolved by source position (Types.loc_key). Two different
   calls at one key would silently share a resolution -- the shape a
   compiler-inserted call reusing its source's position produced (#749).
   A key that already names another function for another surface name is
   a compiler bug, reported where it happens. *)
let record_call_target loc fname target =
  let key = loc_key loc in
  (match StringMap.find_opt key !resolved_call_targets with
   | Some previous when previous <> target
                        && not (String.equal (Generic_variant.surface_name fname)
                                  (Generic_variant.surface_name previous))
                        && not (String.starts_with ~prefix:(fname ^ "$") previous)
                        && not (String.starts_with ~prefix:(fname ^ "$") target) ->
       raise (TypeError (loc, Printf.sprintf
         "BUG: two calls share the position key %s ('%s' and '%s'); a \
          compiler-inserted call needs a position of its own" key previous target))
   | _ -> ());
  resolved_call_targets := StringMap.add key target !resolved_call_targets

(* GitHub issue #1159 (2026-11-08 guarded_ref decision): a private plain
   (non-Place) field declared `guarded_by(L)` is reached only as
   `guarded_ref(g, r.f)`, with g a guard whose addr index is &L. The result
   is a place for one expression: the base of an index or a field, a scalar
   read, or an assignment target. It is never addressed, so no reference to
   the field outlives the statement that holds the guard.

   guarded_ref_permit is the field name the current guarded_ref has opened:
   the one field check that consumes it is that call's own `r.f`. Any other
   access of a guarded plain field finds no permit and is refused.
   guarded_ref_bases holds, physically, the nodes of a guarded_ref chain
   that are the base of a larger place; guarded_ref_values the outermost
   nodes already checked to be read as a scalar. *)
let guarded_ref_permit : string option ref = ref None
let guarded_ref_bases : Ast.expr list ref = ref []
let guarded_ref_values : Ast.expr list ref = ref []

let is_guarded_plain_field sname fname =
  Guarded_registry.lock_of sname fname <> None
  && not (is_stable_owner_field sname fname)

let check_guarded_plain_access (loc : Ast.loc) sname fname =
  if is_guarded_plain_field sname fname then
    match !guarded_ref_permit with
    | Some f when f = fname -> guarded_ref_permit := None
    | _ ->
        let lock = Option.get (Guarded_registry.lock_of sname fname) in
        raise (TypeError (loc, Printf.sprintf
          "field '%s.%s' is guarded_by(%s): reach it only as \
           guarded_ref(guard, r.%s), with a guard whose index is &%s"
          sname fname lock fname lock))

(* The root of a place chain is a guarded_ref call. *)
let rec guarded_ref_rooted (e : Ast.expr) = match e.desc with
  | Ast.Call ("guarded_ref", _) -> true
  | Ast.Index (b, _) | Ast.FieldGet (b, _) -> guarded_ref_rooted b
  | _ -> false

(* Every proper sub-place of [e] down to its guarded_ref root is a base. *)
let rec mark_guarded_ref_bases (e : Ast.expr) = match e.desc with
  | Ast.Index (b, _) | Ast.FieldGet (b, _) ->
      if not (List.memq b !guarded_ref_bases) then
        guarded_ref_bases := b :: !guarded_ref_bases;
      mark_guarded_ref_bases b
  | _ -> ()

(* 2026-11-08 #1159 (2): a guarded_ref place of array type may decay to a
   slice, or be sub-sliced, as one call argument whose parameter is
   `borrow`/`borrow mut` or an operand of slice_copy/slice_eq: the callee
   cannot keep a borrow, so the slice ends with the call, inside the
   caller's guard. Marking the place a base exempts it from the scalar
   read rule; anywhere else the same place is still refused. *)
let mark_guarded_slice_arg (a : Ast.expr) =
  let a = match a.desc with Ast.Cast (Ast.TypeSlice _, inner) -> inner | _ -> a in
  let place = match a.desc with Ast.SliceOf (b, _, _) -> b | _ -> a in
  if guarded_ref_rooted place then begin
    if not (List.memq place !guarded_ref_bases) then
      guarded_ref_bases := place :: !guarded_ref_bases;
    mark_guarded_ref_bases place
  end

(* Two guarded slice arguments of one call over the same guarded field,
   one of them writable, would alias (#1159 (2)). *)
let rec guarded_field_of (e : Ast.expr) = match e.desc with
  | Ast.Call ("guarded_ref", [ _; { desc = Ast.FieldGet (r, f); _ } ]) ->
      (* A record that is not a bare global is compared by field name
         alone, the conservative side. *)
      Some ((match r.desc with Ast.Var n -> n | _ -> "_") ^ "." ^ f)
  | Ast.Index (b, _) | Ast.FieldGet (b, _) | Ast.SliceOf (b, _, _)
  | Ast.Cast (_, b) -> guarded_field_of b
  | _ -> None

let check_guarded_slice_alias loc (args : (Ast.expr * bool) list) =
  let fields = List.filter_map (fun (a, writable) ->
    Option.map (fun f -> (f, writable)) (guarded_field_of a)) args in
  List.iter (fun (f, w) ->
    if w && List.length (List.filter (fun (g, _) -> g = f) fields) > 1 then
      raise (TypeError (loc, Printf.sprintf
        "guarded field '%s' is passed twice to one call, once writable: \
         the two slices would alias" f))) fields

(* GitHub issue #613: the compiler-declared, unindexed result of a
   compare-and-swap (Cas_result). *)
let cas_result_ty () = TVariant (Atomic_spec.cas_result_type, [], [])

let is_compare_swap name =
  let intrinsic = match Atomic_spec.cell_intrinsic name with
    | Some i -> i | None -> name in
  match Atomic_spec.find intrinsic with
  | Some { Atomic_spec.operation = Atomic_spec.Compare_swap; _ } -> true
  | _ -> false

let erased_view_layout_error = "an erased view has no runtime size or layout"

let rec infer_expr senv eenv tyenv fenv (e : Ast.expr) : ty =
  let ty = infer_expr_unrecorded senv eenv tyenv fenv e in
  Expr_types.record Expr_types.actual e ty;
  ty

and infer_expr_unrecorded senv eenv tyenv fenv (e : Ast.expr) : ty =
  check_owned_index_at tyenv e;
  match e.desc with
  | (Index (b, _) | FieldGet (b, _))
    when guarded_ref_rooted b
         && not (List.memq e !guarded_ref_bases)
         && not (List.memq e !guarded_ref_values) ->
      (* GitHub issue #1159: the outermost place of a guarded_ref chain,
         read as a value. Its sub-places are bases; it copies a scalar. *)
      guarded_ref_values := e :: !guarded_ref_values;
      mark_guarded_ref_bases e;
      let t = infer_expr senv eenv tyenv fenv e in
      require_guarded_ref_scalar eenv e t;
      t
  | IntLit k ->
      (* polymorphic: unifies with any integer type via context *)
      let t = fresh () in
      pending_pointer_width_checks :=
        Width_literal (e, k, t) :: !pending_pointer_width_checks;
      t
  | BoolLit _   -> TBool
  | StringLit _ -> TPtr TU8
  (* Literal storage is shared read-only data, never a writable buffer. *)
  | ByteSliceLit bytes -> TSlice (TU8, String.length bytes, Ast.SliceReadonly)
  | ViewLit (name, args) ->
      if not (Hashtbl.mem view_kinds name) then
        raise (TypeError (e.loc, Printf.sprintf "unknown erased view '%s'" name));
      check_private_view_construction e.loc name;
      let scope = match !active_static_scope with
        | Some scope -> scope
        | None -> create_static_scope ()
      in
      TView (name, List.map (Types.static_of_ast scope) args)
  | Var name ->
      check_private_global_access e.loc name;
      check_private_function_access e.loc name;
      (* Check local/global variables first *)
      (match StringMap.find_opt name tyenv with
       | Some (t, _) ->
           (match repr t with
            | TStruct record when Dma_fixed_registry.is_fixed record ->
                raise (TypeError (e.loc, Printf.sprintf
                  "fixed DMA allocation '%s' cannot be accessed directly; use a CPU authority operation"
                  name))
            | _ -> ());
           (* Array types decay to pointer. io T is a value type: return T (volatile handled in codegen) *)
           (match repr t with
            | TArray (inner, _) ->
                reject_immutable_array_decay tyenv e;
                (* GitHub issue #102: an array declared `align(N)` decays to
                   a PROVEN *align(N) T, not a plain *T -- this is the
                   actual motivating shape (examples/common_stm32/eth.tkb's
                   `eth_rx_bufs`, a DMA buffer array used bare as its own
                   base address). *)
                check_no_nested_ptr_mint e.loc inner;
                (match StringMap.find_opt name !var_align_bytes with
                 | Some n -> TAlignedPtr (n, inner)
                 | None -> TPtr inner)
            | TIo    inner      -> inner
            | _                 -> t)
       | None ->
           (* Function name used as a value (function pointer) *)
           match StringMap.find_opt name fenv with
           | Some [(target, ft)] ->
               resolved_function_values :=
                 StringMap.add (loc_key e.loc) target !resolved_function_values;
               Line_owner.record_value target e.loc;
               let ft = instantiate_static_params ft in
               if contains_view_ty ft then
                 raise (TypeError (e.loc, Printf.sprintf
                   "function '%s' has erased view parameters/results and cannot be used as a runtime function pointer in Slice 2"
                   name));
               ft
           | Some _ ->
               raise (TypeError (e.loc, Printf.sprintf
                 "overloaded function '%s' needs an expected function type; use an explicit wrapper" name))
           | None when Language_words.is_predeclared_name name ->
               (match Const_env.find name with
                | Some _ -> TUsize
                | None -> raise (TypeError (e.loc, Printf.sprintf
                    "target constant '%s' is unavailable on this target" name)))
           | None ->
               raise (TypeError (e.loc,
                 Printf.sprintf "Unbound variable: %s" name)))
  | BinOp (op, e1, e2) ->
      let t1 = infer_expr senv eenv tyenv fenv e1 in
      (match op with
       | Shl | Shr ->
           pending_pointer_width_checks :=
             Width_shift (e.loc, t1, e2) :: !pending_pointer_width_checks
       | Add | Sub | Mul ->
           (match op, e1.desc, e2.desc with
            | Sub, IntLit 0L, IntLit _ ->
                negated_width_literals := e2 :: !negated_width_literals
            | _ -> ());
           pending_pointer_width_checks :=
             Width_folded (e, t1) :: !pending_pointer_width_checks
       | _ -> ());
      let t2 = match op with
        | And | Or ->
            let rhs_guard = if op = And then Some e1 else negate_cond e1 in
            (match rhs_guard with
             | None -> infer_expr senv eenv tyenv fenv e2
             | Some guard ->
                 let rhs_stmt = { Ast.desc = Ast.Expr e2; loc = e2.loc } in
                 let rhs_env = narrow_from_cond senv tyenv guard [rhs_stmt] in
                 with_exclusion_narrowing rhs_env guard
                   (Ast.written_names [rhs_stmt])
                   (fun () -> infer_expr senv eenv rhs_env fenv e2))
        | _ -> infer_expr senv eenv tyenv fenv e2 in
      (match op with
       | Shl | Shr ->
           pending_pointer_width_checks :=
             Shift_amount (e.loc, t1, t2, e2) :: !pending_pointer_width_checks
       | _ -> ());
      if contains_view_ty t1 || contains_view_ty t2 then
        raise (TypeError (e.loc,
          "erased views cannot be operands of runtime operators"));
      (* GitHub issue #314/#319: &T/&mut T is bit-opaque -- no arithmetic,
         no bitwise ops, no comparison, with no `unsafe` escape (forgery
         -proofness is the entire point of this type). Checked here, before
         any operator-specific case below, so a same-shaped pair (which
         would otherwise unify fine, since TRef/TRefMut DO unify with
         themselves for ordinary argument-passing purposes) can never
         silently fall through the generic "unify and go" catchall that
         closes most of the cases below. Use the referent's OWN fields/
         values, or widen to *T first, for anything this rejects. *)
      (match repr t1, repr t2 with
       | (TRef _ | TRefMut _), _ | _, (TRef _ | TRefMut _) ->
           raise (TypeError (e.loc,
             "&/&mut does not support operators (arithmetic, bitwise, or \
              comparison); use its fields, or widen it to *T first"))
       | _ -> ());
      (match op, repr t1, repr t2 with
       | (Add | Sub | Mul | Div | Mod | Shl),
         (TPtr _ | TAlignedPtr _), _
       | (Add | Sub | Mul | Div | Mod | Shl), _,
         (TPtr _ | TAlignedPtr _) -> ()
       | (Add | Sub | Mul | Div | Mod | Shl), _, _ ->
           let loc = e.loc in
           let site =
             { overflow_loc = loc; overflow_op = op;
               overflow_lhs = e1; overflow_lhs_ty = t1;
               overflow_rhs = e2; overflow_rhs_ty = t2;
               overflow_lhs_facts = value_facts_of_expr t1 e1;
               overflow_rhs_facts = value_facts_of_expr t2 e2 }
           in
           (match op with
            | Div ->
                (match fold_at_ty t1 e with
                 | Some _ ->
                     Hashtbl.replace signed_division_overflow_proven_safe_at
                       e2.loc ()
                 | None ->
                     record_signed_division_overflow_proof e2.loc
                       site.overflow_lhs_facts site.overflow_rhs_facts)
            | _ -> ());
           active_overflow_audit_sites := site :: !active_overflow_audit_sites
       | _ -> ());
      (* GitHub issue #186: u16be (bare or refined-over-it) deliberately does
         not participate in ordinary arithmetic, shifts, or ORDERING
         comparisons -- comparing two byte-swapped bit patterns numerically
         does not preserve the logical ordering on this little-endian
         target. == and != and the bitwise ops are safe and useful directly
         on wire-order bytes without a conversion (a conventionally-written
         big-endian hex literal already matches its own wire storage order,
         and bitwise masking is order-independent as long as the mask is
         written the same way) -- real network code keeps values in wire
         order from receive through transmit, so this is deliberately not
         "reject everything". Anything else must `as u16` first. *)
      (* GitHub issues #884, #941, #942: every operator except && and ||
         needs scalar operands. An array operand has already decayed to
         its element pointer in t1/t2, so for a comparison its place type
         is looked up before decay: `a == b` on two arrays compared two
         addresses. *)
      (match op with
       | And | Or -> ()
       | _ ->
           List.iter (fun (operand, t) ->
             let kind = match non_scalar_kind
                                ~is_enum:(fun n -> StringMap.mem n eenv) t with
               | Some _ as k -> k
               | None ->
                   (* Arithmetic on a decayed array is pointer arithmetic
                      and stays; only a comparison compares contents in
                      the reader's eyes but addresses in the code. *)
                   (match op with
                    | Lt | Gt | Le | Ge | Eq | Ne ->
                        undecayed_array_kind senv eenv tyenv fenv operand
                    | _ -> None) in
             match kind with
             | Some kind ->
                 raise (TypeError (e.loc, Printf.sprintf
                   "operator %s is not defined on %s values; operate on a \
                    field or element, or call a function (GitHub issues \
                    #884, #941, #942)" (binop_symbol op) kind))
             | None -> ()) [ (e1, t1); (e2, t2) ]);
      (let is_wire_be_ty t = match repr t with
         | TU16Be | TU32Be -> true
         | TRefinedInt (_, _, (TU16Be | TU32Be)) -> true
         | _ -> false
       in
       match op with
       | Eq | Ne | Band | Bor | Bxor -> ()
       | _ ->
           if is_wire_be_ty t1 || is_wire_be_ty t2 then
             raise (TypeError (e.loc,
               "cannot use a wire-endian (u16be/u32be) value with this \
                operator; convert with `as u16`/`as u32` first (==, !=, &, \
                |, ^ are allowed directly)")));
      (match op with
       (* refined-range rules begin (#935): a result range here is built only
          through refined_or_base; scripts/check_refined_range_constructor.py *)
       | Add ->
           (* Pointer arithmetic: ptr + isize -> returns the same pointer type. TIo is a value type, excluded.
              Range propagation (interval arithmetic; sync rule: llvm_gen's
              BinOp typing mirrors every case below, change together):
                {a..<b} + {c..<d} -> {a+c..<b+d-1}
                {a..<b} + k       -> {a+k..<b+k}   (and symmetric) *)
           (match repr t1, repr t2 with
            | TPtr _, TPtr _
            | TAlignedPtr _, TPtr _
            | TPtr _, TAlignedPtr _
            | TAlignedPtr _, TAlignedPtr _ ->
                raise (TypeError (e.loc, "cannot add two pointers"))
            | TAlignedPtr (n, elem), _ ->
                (* GitHub issue #102: aligned_ptr + offset stays *align(N) T
                   when EITHER the pointee's own element stride is itself a
                   multiple of N (elem_stride_aligned -- any offset works,
                   `eth_rx_descs + i`'s shape) OR offset is PROVABLY a
                   multiple of N in bytes (provable_multiple_of -- the
                   eth_rx_bufs + eth_rx_cur * ETH_BUF_SIZE shape); silently
                   decays to plain *T otherwise -- same "lose the proof,
                   don't error" style TRefinedInt's own arithmetic below
                   already uses when it can't keep a tighter range. *)
                unify_at e2.loc t2 TIsize;
                if elem_stride_aligned senv n elem then TAlignedPtr (n, elem)
                else (match provable_multiple_of e2 with
                      | Some k when k mod n = 0 -> TAlignedPtr (n, elem)
                      | _ -> TPtr elem)
            | _, TAlignedPtr (n, elem) ->
                unify_at e1.loc t1 TIsize;
                if elem_stride_aligned senv n elem then TAlignedPtr (n, elem)
                else (match provable_multiple_of e1 with
                      | Some k when k mod n = 0 -> TAlignedPtr (n, elem)
                      | _ -> TPtr elem)
            | TPtr _, _ ->
                check_ptr_arith_complete e.loc t1;
                unify_at e2.loc t2 TIsize;
                t1
            | _, TPtr _ ->
                check_ptr_arith_complete e.loc t2;
                unify_at e1.loc t1 TIsize;
                t2
            | TRefinedInt (a, b, base1), TRefinedInt (c, d, base2) ->
                unify_at e.loc base1 base2;
                refined_or_base base1 (checked_add a c)
                  ~ob:(e.loc, Range_obligation.Add, Range_obligation.Range (a, b),
                       Some (Range_obligation.Range (c, d)))
                  (Option.bind (checked_add b d) (fun s -> checked_add s (-1)))
            | TRefinedInt (a, b, base), _ ->
                (match fold_at_base base e2 with
                 | Some k ->
                     unify_at e2.loc t2 base;
                     refined_or_base base (checked_add a k) (checked_add b k)
                       ~ob:(e.loc, Range_obligation.Add, Range_obligation.Range (a, b),
                            Some (Range_obligation.Const e2))
                 | None ->
                     unify_at e2.loc (canon_ty t2) base;
                     base)
            | _, TRefinedInt (c, d, base) ->
                (match fold_at_base base e1 with
                 | Some k ->
                     unify_at e1.loc t1 base;
                     refined_or_base base (checked_add c k) (checked_add d k)
                       ~ob:(e.loc, Range_obligation.Add, Range_obligation.Const e1,
                            Some (Range_obligation.Range (c, d)))
                 | None ->
                     unify_at e1.loc (canon_ty t1) base;
                     base)
            | _ ->
                let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
                unify_at e.loc ct1 ct2;
                ct1)
       | Sub ->
           (* Pointer arithmetic: ptr - isize -> returns the same pointer type; ptr - ptr -> isize.
              Range propagation (sync rule with llvm_gen, as for Add):
                {a..<b} - {c..<d} -> {a-d+1..<b-c}
                {a..<b} - k       -> {a-k..<b-k}
                k - {c..<d}       -> {k-d+1..<k-c+1}  (k a literal; symmetric
                                      with Add's both-directions handling --
                                      what makes `40 - ihl` carry ihl's
                                      Band/min-derived range through to
                                      "remaining room" for a chained clamp,
                                      see CLAUDE.md's P4c section) *)
           (match repr t1, repr t2 with
            | TPtr inner1, TPtr inner2
            | TAlignedPtr (_, inner1), TPtr inner2
            | TPtr inner1, TAlignedPtr (_, inner2)
            | TAlignedPtr (_, inner1), TAlignedPtr (_, inner2) ->
                (* GitHub issue #102: pointer difference (result TIsize) is
                   unaffected by alignment on either side -- checked BEFORE
                   the "aligned_ptr - offset" case below, since that case's
                   own pattern (TAlignedPtr, _) would otherwise also match
                   a pointer second operand. *)
                check_ptr_arith_complete e.loc t1;
                check_ptr_arith_complete e.loc t2;
                unify_at e.loc inner1 inner2;
                TIsize
            | TAlignedPtr (n, elem), _ ->
                (* aligned_ptr - offset stays *align(N) T when either the
                   element stride or the offset itself proves it -- same
                   reasoning as Add's own TAlignedPtr case above (kept
                   together, sync rule with llvm_gen.ml). *)
                unify_at e2.loc t2 TIsize;
                if elem_stride_aligned senv n elem then TAlignedPtr (n, elem)
                else (match provable_multiple_of e2 with
                      | Some k when k mod n = 0 -> TAlignedPtr (n, elem)
                      | _ -> TPtr elem)
            | TPtr _, _ ->
                check_ptr_arith_complete e.loc t1;
                unify_at e2.loc t2 TIsize;
                t1
            | TRefinedInt (a, b, base), _ ->
                (match repr t2 with
                 | TRefinedInt (c, d, base2) ->
                     unify_at e.loc base base2;
                     refined_or_base base (checked_sub a (d - 1)) (checked_sub b c)
                       ~ob:(e.loc, Range_obligation.Sub, Range_obligation.Range (a, b),
                            Some (Range_obligation.Range (c, d)))
                 | _ ->
                     (match fold_at_base base e2 with
                      | Some k ->
                          unify_at e2.loc t2 base;
                          refined_or_base base (checked_sub a k) (checked_sub b k)
                            ~ob:(e.loc, Range_obligation.Sub, Range_obligation.Range (a, b),
                                 Some (Range_obligation.Const e2))
                      | None ->
                          unify_at e2.loc (canon_ty t2) base;
                          base))
            | _, _ ->
                let k1 = match repr t2 with
                  | TRefinedInt (_, _, base) -> fold_at_base base e1
                  | _ -> None in
                (match k1, repr t2 with
                 | Some k, TRefinedInt (c, d, base) ->
                     unify_at e1.loc t1 base;
                     refined_or_base base (checked_sub k (d - 1))
                       ~ob:(e.loc, Range_obligation.Sub, Range_obligation.Const e1,
                            Some (Range_obligation.Range (c, d)))
                       (Option.bind (checked_sub k c) (fun t -> checked_add t 1))
                 | _ ->
                     let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
                     unify_at e.loc ct1 ct2;
                     ct1))
       | Mul ->
           (* Range propagation: {a..<b} * k (k a positive compile-time
              constant expression, e.g. `idx * (CTX_BYTES / 4)`)
              -> {a*k..<(b-1)*k+1} -- what
              makes `tcp_hdr_len = doff * 4` carry doff's narrowed {5..<16}
              into {20..<61}. Sync rule with llvm_gen as for Add/Sub.
              Runtime or non-positive multipliers fall back to i32. *)
           let k2 = fold_at_ty t1 e2 and k1 = fold_at_ty t2 e1 in
           (match repr t1, k2, repr t2, k1 with
            | TRefinedInt (a, b, base), Some k, _, _ when k > 0 ->
                unify_at e2.loc t2 base;
                refined_or_base base (checked_mul a k)
                  ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Range (a, b),
                       Some (Range_obligation.Const e2))
                  (Option.bind (checked_mul (b - 1) k) (fun t -> checked_add t 1))
            | _, _, TRefinedInt (a, b, base), Some k when k > 0 ->
                unify_at e1.loc t1 base;
                refined_or_base base (checked_mul a k)
                  ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Const e1,
                       Some (Range_obligation.Range (a, b)))
                  (Option.bind (checked_mul (b - 1) k) (fun t -> checked_add t 1))
            | TRefinedInt (a, b, base1), _, TRefinedInt (c, d, base2), _ ->
                (* GitHub issue #807: two refined factors; see
                   refined_product_range for the soundness conditions. *)
                unify_at e.loc base1 base2;
                let (lo, hi) = refined_product_range a b c d in
                refined_or_base base1 lo hi
                  ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Range (a, b),
                       Some (Range_obligation.Range (c, d)))
            | _ ->
                let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
                unify_at e.loc ct1 ct2;
                ct1)
       | Div ->
           let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
           unify_at e.loc ct1 ct2;
           (* fold-not-proof: a rejection, not a proof; the machine divisor
              stays checked unless record_divisor_nonzero_proof proves it. *)
           (match Const_env.folded_value e2 with
            | Some 0 ->
                raise (TypeError (e2.loc, "division by zero"))
            | _ -> ());
           record_divisor_nonzero_proof t2 e2;
           (match fold_at_base ct1 e with
            | Some k ->
                let ob = match fold_at_ty ct1 e1, fold_at_ty ct1 e2 with
                  | Some _, Some _ ->
                      Some (e.loc, Range_obligation.Div, Range_obligation.Const e1,
                            Some (Range_obligation.Const e2))
                  | _ -> None in
                refined_or_base ?ob ct1 (Some k) (checked_add k 1)
            | None -> ct1)
       | Lt | Gt | Le | Ge | Eq | Ne ->
           (* GitHub issue #659: with a null pointer unwritable there is no
              null to test for, and `p == 0` used to reach code generation
              and fail there. *)
           (match op with
            | Eq | Ne ->
                if (is_raw_pointer_ty t1 && literal_zero_through_casts e2)
                   || (is_raw_pointer_ty t2 && literal_zero_through_casts e1)
                then
                  raise (TypeError (e.loc, Printf.sprintf
                    "comparing a raw pointer with zero tests for a null \
                     that safe code cannot write: %s" null_pointer_advice))
            | _ -> ());
           unify_at e.loc (canon_ty t1) (canon_ty t2);
           TBool
       (* Range propagation: n % m where m is a positive constant -> {0..<m}.
          Soundness condition: propagate only when n is guaranteed non-negative.
          TRefinedInt with lo>=0 or unsigned types ({lo..<_}, lo>=0) satisfy this.
          When n is int (can be negative), srem returns a negative remainder, so return same type.
          Example: (-5) % 8 = -5 (not 3) -- returning {0..<m} without non-negativity is unsound. *)
       | Mod ->
           let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
           unify_at e.loc ct1 ct2;
           (* fold-not-proof: a rejection, as for Div above. *)
           (match Const_env.folded_value e2 with
            | Some 0 ->
                raise (TypeError (e2.loc, "remainder by zero"))
            | _ -> ());
           record_divisor_nonzero_proof t2 e2;
           (match fold_at_ty ct1 e2 with
            | Some m when m > 0 ->
                (match repr t1 with
                 | TRefinedInt (lo, _, _) when lo >= 0 ->
                     refined_or_base ct1 (Some 0) (Some m)
                       ~ob:(e.loc, Range_obligation.Mod, obligation_operand t1,
                            Some (Range_obligation.Const e2))
                 | t when is_unsigned_ty t ->
                     refined_or_base ct1 (Some 0) (Some m)
                       ~ob:(e.loc, Range_obligation.Mod, obligation_operand t1,
                            Some (Range_obligation.Const e2))
                 | _ -> ct1)
            | _ -> ct1)
       | Or | And ->
           check_cond e1.loc t1;
           check_cond e2.loc t2;
           TBool
       (* Range propagation: x & k -> {0..<k+1} when k is a non-negative
          literal mask. Sound regardless of x's own sign or range: bitwise
          AND with a non-negative value can only clear bits, so the result
          is always in [0, k] in two's complement, for ANY x (a negative x
          like -1 = all-ones still yields x & k <= k). Symmetric (k may be
          either operand). Sync rule: llvm_gen.ml's BinOp Band case must
          compute the same thing -- change together. *)
       | Band ->
           let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
           unify_at e.loc ct1 ct2;
           (* GitHub issue #186: the [0, k+1) range-proving optimization just
              below is UNSOUND for u16be. It proves a bound on the RAW
              bit-pattern AND result; TRefinedInt's own meaning for a u16be
              base (see the Cast case's range-preservation) is the LOGICAL
              (post-swap) value's range, and byte-swapping a raw value
              bounded by k does not bound the logical value by k (swapping
              is not monotonic) -- so skip proving anything and keep the
              plain wire-order type instead of manufacturing a false proof
              that trap-rejecting code could then trust to elide a real
              check. *)
           if ct1 = TU16Be || ct1 = TU32Be then ct1 else
           (match fold_at_ty ct1 e2 with
            | Some k when k >= 0 ->
                refined_or_base ct1 (Some 0) (checked_add k 1)
                  ~ob:(e.loc, Range_obligation.Band, obligation_operand t1,
                       Some (Range_obligation.Const e2))
            | _ -> (match fold_at_ty ct1 e1 with
                    | Some k when k >= 0 ->
                        refined_or_base ct1 (Some 0) (checked_add k 1)
                          ~ob:(e.loc, Range_obligation.Band, Range_obligation.Const e1,
                               Some (obligation_operand t2))
                    | _ -> ct1))
       | Bor | Bxor | Shr | Shl ->
           let ct1 = canon_ty t1 and ct2 = canon_ty t2 in
           unify_at e.loc ct1 ct2;
           ct1)
       (* refined-range rules end *)
  | Bnot e1 ->
      let t1 = infer_expr senv eenv tyenv fenv e1 in
      if contains_view_ty t1 then
        raise (TypeError (e.loc,
          "erased views cannot be operands of runtime operators"));
      (match non_scalar_kind ~is_enum:(fun n -> StringMap.mem n eenv) t1 with
       | Some kind ->
           raise (TypeError (e.loc, Printf.sprintf
             "operator ~ is not defined on %s values (GitHub issue #942)" kind))
       | None -> ());
      canon_ty t1
  | Deref e1 ->
      let t1 = infer_expr senv eenv tyenv fenv e1 in
      check_deref_complete e1.loc t1;
      record_raw_deref e.loc "deref" t1;
      let inner = match repr t1 with
        | TPtr inner ->
            (* *io T deref returns T (io is a storage qualifier; volatile handled in codegen) *)
            strip_io inner
        | _ ->
            let inner = fresh () in
            unify_at e1.loc t1 (TPtr inner);
            inner
      in
      if contains_stable_owner_value_ty inner then
        raise (TypeError (e.loc,
          "stable owner container storage cannot be dereferenced or copied as a whole; access its ordinary fields through the pointer"));
      inner
  | AddrOf inner -> infer_addrof_wrapped senv eenv tyenv fenv e inner `Ptr
  (* refined-range rules begin (#935): a result range here is built only
     through refined_or_base; scripts/check_refined_range_constructor.py *)
  | Cast (target_ty, e) ->
      (* GitHub issue #1558: `4294967296 as usize` is a usize literal too;
         the literal's own metavariable may stay unresolved behind a cast. *)
      (match target_ty, e.desc with
       | (Ast.TypeUsize | Ast.TypeIsize), IntLit k ->
           pending_pointer_width_checks :=
             Width_literal (e, k, if target_ty = Ast.TypeUsize then TUsize else TIsize)
             :: !pending_pointer_width_checks
       | _ -> ());
      let src_ty = match target_ty, e.desc with
        | Ast.TypeSlice _, Var name when immutable_global_array tyenv e <> None ->
            (* A checked slice source is not writable pointer decay. *)
            check_private_global_access e.loc name;
            (match repr (place_undecayed_type senv eenv tyenv fenv e) with
             | TArray (element, _) ->
                 check_no_nested_ptr_mint e.loc element;
                 TPtr element
             | _ -> assert false)
        | Ast.TypeSlice _, FieldGet (base_expr, fname) ->
            infer_field_access ~slice_source:true ~decay:true
              senv eenv tyenv fenv e.loc base_expr fname
        | _ -> infer_expr senv eenv tyenv fenv e in
      (* The first two sources do not pass through infer_expr. *)
      Expr_types.record Expr_types.actual e src_ty;
      (match e.desc with
       | BinOp (op, _, _)
         when Hashtbl.mem Ast.unparenthesized_cast_operands e.loc ->
           pending_pointer_width_checks :=
             Cast_operand (e.loc, op, src_ty, of_ast target_ty)
             :: !pending_pointer_width_checks
       | _ -> ());
      if contains_fixed_dma_record_ty src_ty
         || contains_fixed_dma_record_ty (of_ast target_ty) then
        raise (TypeError (e.loc,
          "fixed DMA record values and pointers cannot be cast; use an authority operation"));
      check_resource_cast_away e.loc src_ty;
      check_private_type_construction e.loc target_ty;
      if contains_cpu_authority_value_ty senv (of_ast target_ty) then
        raise (TypeError (e.loc,
          "a cast cannot construct CPU authority; use an initialized constructor"));
      if contains_stable_owner_value_ty src_ty
         || contains_stable_owner_value_ty (of_ast target_ty) then
        raise (TypeError (e.loc,
          "cannot cast a stable owner container value; only pointers to its private global storage may be cast"));
      (match target_ty with
       | Ast.TypeView (name, _) ->
           raise (TypeError (e.loc, Printf.sprintf
             "cannot construct erased view '%s' with a cast; use `view %s`"
             name name))
       | Ast.TypeIndexed (name, _) ->
           raise (TypeError (e.loc, Printf.sprintf
             "cannot construct indexed owner '%s' with a cast; use its constructor"
             name))
       | Ast.TypeTuple _ ->
           raise (TypeError (e.loc, "cannot cast to a tuple type"))
       | _ -> ());
      (match repr src_ty with
       | TTuple _ ->
           raise (TypeError (e.loc, "cannot cast a tuple to anything"))
       | _ -> ());
      (* GitHub issue #1024: SrcLoc is opaque. Only src_loc() makes one,
         and `as u32` is the one way to read its bits. *)
      (match repr (strip_singleton src_ty), target_ty with
       | TSrcLoc, Ast.TypeU32 -> ()
       | TSrcLoc, _ ->
           raise (TypeError (e.loc,
             "a SrcLoc casts only to u32 (`loc as u32`)"))
       | _, Ast.TypeSrcLoc ->
           raise (TypeError (e.loc,
             "cannot cast to SrcLoc; only src_loc() makes one"))
       | _ -> ());
      let tgt_ty = of_ast target_ty in
      (* A struct value is neither its address nor an integer stored in it.
         Reject before pointer lowering, including inside unsafe. Enums have
         their own underlying-type conversions below. *)
      (match strip_singleton src_ty, repr tgt_ty with
       | (TStruct name | TIndexedStruct (name, _)), (TPtr _ | TAlignedPtr _)
         when StringMap.mem name senv && not (StringMap.mem name eenv) ->
           raise (TypeError (e.loc, Printf.sprintf
             "cannot cast struct value '%s' to raw pointer '%s'; take its \
              address or explicitly load an integer value first"
             (to_string src_ty) (to_string tgt_ty)))
       | _ -> ());
      (* Reinterpreting a branded container pointer is a raw mint boundary,
         rather than evidence that two erased pool identities are equal. *)
      let rec indexed_inner t = match strip_singleton t with
        | TIo inner -> indexed_inner inner
        | TIndexedStruct (n, args) -> Some (n, args)
        | _ -> None in
      let indexed_pointee t = match strip_singleton t with
        | TPtr inner | TAlignedPtr (_, inner) -> indexed_inner inner
        | _ -> None in
      (match indexed_pointee tgt_ty with
       | None -> ()
       | Some (n, args) ->
           let same = match indexed_pointee src_ty with
             | Some (m, actual) when n = m ->
                 List.map static_repr actual = List.map static_repr args
             | _ -> false in
           if not same then
             if !unsafe_depth > 0 then note_type_checker_unsafe_use ()
             else raise (TypeError (e.loc,
               "casting to a branded container pointer requires unsafe; a cast cannot prove its pool identity")));
      (match target_ty with
       | Ast.TypeRefined (lo, hi, base, _) ->
           record_refined_cast_proof lo hi src_ty (of_ast base) e e.loc
       | Ast.TypeMultiple (_, _) ->
           ignore (check_expr senv eenv tyenv fenv e tgt_ty)
       (* A bare integer cast has no checked range obligation. Codegen may
          preserve a proven source interval in its result type, but that is
          still the same unchecked base conversion rather than an explicit
          refined cast. *)
       | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
       | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
       | Ast.TypeIsize | Ast.TypeUsize ->
           Hashtbl.replace refined_cast_proven_in_bounds_at e.loc ()
       | _ -> ());
      if type_has_explicit_function_effect senv (to_ast src_ty)
         || type_has_explicit_function_effect senv target_ty
      then
        (try unify src_ty tgt_ty
         with Unify_error reason ->
           raise (TypeError (e.loc, Printf.sprintf
             "cannot cast through an explicit function-pointer effect contract: %s"
             reason)));
      let src_enum = match repr src_ty with
        | TStruct sn when StringMap.mem sn eenv -> Some sn
        | _ -> None
      in
      let tgt_enum = match target_ty with
        | Ast.TypeNamed tn when StringMap.mem tn eenv -> Some tn
        | _ -> None
      in
      (match src_enum, tgt_enum with
       | Some ename, _ ->
           (* Enum -> T: T must be exactly the underlying type.
              Use (et as underlying) as T for any other conversion. *)
           let (underlying, _, is_ne) = StringMap.find ename eenv in
           let expected = of_ast underlying in
           let got      = of_ast target_ty in
           (* GitHub issue #608: an exhaustive enum with an unsigned
              underlying type also widens directly to usize. A
              non-exhaustive enum (including an empty nominal domain)
              still crosses its two explicit boundaries. *)
           let widens_to_usize =
             (not is_ne) && repr got = TUsize
             && (match repr expected with
                 | TU8 | TU16 | TU32 | TU64 -> true | _ -> false)
           in
           if repr got <> repr expected && not widens_to_usize then
             raise (TypeError (e.loc,
               Printf.sprintf
                 "cannot cast enum '%s' (underlying %s) to '%s': cast to '%s' first"
                 ename (to_string expected) (to_string got) (to_string expected)));
           of_ast target_ty
       | None, Some ename ->
           (* T -> Enum: T must be assignable to the underlying type.
              TRefinedInt subtyping is allowed (e.g. {0..<3} as Color where Color: u8). *)
           let (underlying, _, _) = StringMap.find ename eenv in
           let expected = of_ast underlying in
           (try unify src_ty expected
            with Unify_error _ ->
              raise (TypeError (e.loc,
                Printf.sprintf
                  "cannot cast '%s' to enum '%s' (underlying %s): cast to '%s' first"
                  (to_string src_ty) ename (to_string expected) (to_string expected))));
           of_ast target_ty
       | None, None ->
           let tgt = tgt_ty in
           (match tgt with
            | TRef _ | TRefMut _ ->
                (* GitHub issue #314/#319: the only legal casts INTO &T/
                   &mut T are (a) from an already-&/&mut-typed source of
                   the exact same referent (an explicit reborrow -- delegated
                   to `unify`'s own TRef/TRefMut subtyping rules, so a shared
                   -to-mut cast is rejected the same way an implicit one
                   would be) or (b) from a raw pointer to the EXACT SAME
                   pointee type, which always needs `unsafe` (this is the
                   one place a raw *T can be asserted to be a live,
                   correctly-typed, non-aliased value -- the ordinary,
                   unsafe-free way to get a reference is `&x`/`&mut x` on a
                   real value, see infer_addrof_wrapped). No other source is
                   legal, not even under `unsafe`: fabricating a reference
                   from an arbitrary integer or an unrelated pointer type
                   would defeat the entire "no forgery" point of this type. *)
                (match repr src_ty with
                 | TRef _ | TRefMut _ ->
                     (try unify src_ty tgt; tgt
                      with Unify_error reason ->
                        raise (TypeError (e.loc, Printf.sprintf
                          "cannot cast %s to %s: %s"
                          (to_string src_ty) (to_string tgt) reason)))
                 | TPtr inner | TAlignedPtr (_, inner) ->
                     let want_inner = match tgt with
                       | TRef t | TRefMut t -> t | _ -> assert false in
                     if repr inner <> repr want_inner then
                       raise (TypeError (e.loc, Printf.sprintf
                         "cannot cast %s to %s: &/&mut can only be cast from \
                          a raw pointer to the exact same pointee type"
                         (to_string src_ty) (to_string tgt)));
                     if !unsafe_depth = 0 then
                       raise (TypeError (e.loc, Printf.sprintf
                         "casting %s to %s asserts it is a live, correctly \
                          -typed, non-aliased value with no evidence; write \
                          `unsafe { ... as %s }` to mark it, or use \
                          `&x`/`&mut x` on the real value instead"
                         (to_string src_ty) (to_string tgt) (to_string tgt)));
                     note_type_checker_unsafe_use ();
                     tgt
                 | TSlice (_, n, access) ->
                     let pointee = match tgt with
                       | TRef t | TRefMut t -> t | _ -> assert false in
                     (* GitHub issue #637: a checked header overlay. The
                        reference is derived from the slice, so the region
                        taint (ast_region_kind treats &T as a pointer) ties
                        it to the slice's borrow; it is not a raw pointer,
                        so field access through it is not raw access. *)
                     let mutable_ref = (match tgt with TRefMut _ -> true | _ -> false) in
                     if mutable_ref && access = Ast.SliceReadonly then
                       raise (TypeError (e.loc, Printf.sprintf
                         "cannot view readonly %s as %s: use `as &T`"
                         (to_string src_ty) (to_string tgt)));
                     let ast_pointee = to_ast pointee in
                     (match overlay_invalid_reason senv ast_pointee with
                      | Some why ->
                          raise (TypeError (e.loc, Printf.sprintf
                            "cannot view %s as %s: a header overlay needs a \
                             packed struct whose every byte pattern is valid; %s"
                            (to_string src_ty) (to_string tgt) why))
                      | None -> ());
                     (match const_type_size senv ast_pointee with
                      | Some sz when n > 0 &&
                                     (n >= sz || (!Range_obligation.fault_overlay_short
                                                  && n = sz - 1)) ->
                          record_overlay_obligation senv e.loc ast_pointee n
                      | Some sz ->
                          raise (TypeError (e.loc, Printf.sprintf
                            "cannot view %s as %s: proven minimum length %d \
                             is smaller than sizeof(%s) = %d bytes"
                            (to_string src_ty) (to_string tgt) n
                            (to_string pointee) sz))
                      | None ->
                          raise (TypeError (e.loc, Printf.sprintf
                            "cannot view %s as %s: sizeof is not provable here"
                            (to_string src_ty) (to_string tgt))));
                     tgt
                 | _ ->
                     raise (TypeError (e.loc, Printf.sprintf
                       "cannot cast %s to %s: &/&mut can only be minted with \
                        `&x`/`&mut x` on a real value, or (under `unsafe`) \
                        cast from a raw pointer to the exact same type"
                       (to_string src_ty) (to_string tgt))))
            | _ ->
           (match target_ty with
            | Ast.TypeSlice (el_ast, want_min, want_access) ->
                (* Slice creation cast. Sources:
                   - an array-typed NO_COPY: a variable, or (issue #372) a
                     struct field, through a pointer or a value struct. Its
                     declared [T; N] carries the static length; note both
                     infer_expr's Var case and its FieldGet case decay arrays
                     to *T, so the length must be recovered from the place,
                     not from src_ty -- llvm_gen's Cast case needs the same
                     length and reads slice_cast_len rather than walking to
                     it a second time
                   - another slice (min-length may only be relaxed) *)
                let el_want = of_ast el_ast in
                (match repr src_ty with
                 | TSlice (el_s, m, src_access) ->
                     unify_at e.loc el_s el_want;
                     if m < want_min then
                       raise (TypeError (e.loc, Printf.sprintf
                         "cannot cast %s to %s: minimum length %d is not proven"
                         (to_string src_ty) (to_string tgt) want_min));
                     if src_access = Ast.SliceReadonly
                        && want_access = Ast.SliceWritable then
                       raise (TypeError (e.loc, Printf.sprintf
                         "cannot cast readonly %s to writable %s"
                         (to_string src_ty) (to_string tgt)));
                     TSlice (el_want, m, want_access)
                 | (TRef _ | TRefMut _ | TPtr _ | TAlignedPtr _)
                   when byte_view_source senv eenv tyenv fenv e src_ty ->
                     byte_view_cast senv eenv e src_ty tgt el_want want_min
                       want_access
                 | _ ->
                     (match e.desc with
                      | Ast.Call ("guarded_ref", [ _; ({ desc = Ast.FieldGet (_, f); _ } as place) ]) ->
                          (* #1159 (2): a guarded array field as a slice,
                             only where mark_guarded_slice_arg allowed it
                             (a borrowed call argument). Its length is the
                             field's declared one. *)
                          if not (List.memq e !guarded_ref_bases) then
                            raise (TypeError (e.loc,
                              "a guarded_ref array becomes a slice only as a \
                               borrow argument of a call or an operand of \
                               slice_copy/slice_eq"));
                          guarded_ref_permit := Some f;
                          let place_ty = Fun.protect
                              ~finally:(fun () -> guarded_ref_permit := None)
                              (fun () -> place_undecayed_type senv eenv tyenv fenv place) in
                          (match repr place_ty with
                           | TArray (el_a, n) when n >= want_min ->
                               unify_at e.loc el_a el_want;
                               Hashtbl.replace slice_cast_len e.loc n;
                               TSlice (el_want, n, want_access)
                           | t' -> raise (TypeError (e.loc, Printf.sprintf
                               "cannot cast guarded field of type '%s' to %s"
                               (to_string t') (to_string tgt))))
                      | Ast.Var _ | Ast.FieldGet _ ->
                          (* GitHub issue #372: the length evidence is the
                             SOURCE NO_COPY's un-decayed declared type, which a
                             struct field of array type carries exactly as a
                             variable binding does -- `p.bytes as []u8` for a
                             pooled payload has as much static length as
                             `buffer as []u8` for a global, and is what a
                             pool of buffers (issue #257's NetFrame) needs to
                             be usable at all. Recovered through the same
                             place_undecayed_type walk indexing already uses
                             (issue #217) rather than a second dispatch of
                             this case's own, so the two can never disagree
                             about what counts as a place. *)
                          let place_ty =
                            place_undecayed_type senv eenv tyenv fenv e in
                          (match repr place_ty with
                           | TArray (el_a, n) ->
                               unify_at e.loc el_a el_want;
                               if n < want_min then
                                 raise (TypeError (e.loc, Printf.sprintf
                                   "cannot cast [_; %d] to %s: array is shorter \
                                    than the required minimum %d" n (to_string tgt) want_min));
                               Hashtbl.replace slice_cast_len e.loc n;
                               let access =
                                 if place_reads_through_shared_ref
                                      senv eenv tyenv fenv e
                                 then Ast.SliceReadonly
                                 else want_access in
                               TSlice (el_want, n, access)
                           | t' -> raise (TypeError (e.loc, Printf.sprintf
                               "cannot cast '%s' to a slice: it carries no length \
                                evidence -- only an array variable, an array-typed \
                                struct field, a string literal, or an existing \
                                slice can become a slice; if a raw pointer's length \
                                is known another way, use `unsafe { p[lo..<hi] }`"
                               (to_string t'))))
                      | Ast.StringLit str ->
                          (* String literal as a slice: the compile-time
                             byte length (NUL excluded) becomes the minimum,
                             so `slice_copy(dst, "..." as []u8)` copies the
                             literal and returns its length -- no NUL scan,
                             no unbounded write. Its storage stays readonly
                             even when the cast spells a writable slice. *)
                          unify_at e.loc TU8 el_want;
                          let n = String.length str in
                          if n < want_min then
                            raise (TypeError (e.loc, Printf.sprintf
                              "cannot cast a %d-byte string literal to %s"
                              n (to_string tgt)));
                          TSlice (el_want, n, Ast.SliceReadonly)
                      | _ -> raise (TypeError (e.loc,
                          "slice cast requires an array variable, an \
                           array-typed struct field, a string literal, or a \
                           slice source -- a raw pointer alone carries no \
                           length evidence; use `unsafe { p[lo..<hi] }` if \
                           the length is known another way"))))
            | _ ->
           (* GitHub issue #186: u16be/u32be cast ONLY to/from their own
              plain or refined host type (u16be<->u16, u32be<->u32) --
              never to/from any other integer type (including each other),
              which would let one silently reinterpret through a back door
              and defeat the entire point of a distinct wire-order type.
              Checked here, before the general numeric-cast dispatch below,
              since that dispatch's own final catch-all otherwise treats
              any bare integer source/target pair as an ordinary, unchecked
              truncating/widening reinterpret. *)
           let is_wire_be_flavored t = match t with
             | TU16Be | TU32Be -> true
             | TRefinedInt (_, _, (TU16Be | TU32Be)) -> true
             | _ -> false
           in
           let base_of t = match t with TRefinedInt (_, _, b) -> b | b -> b in
           let same_wire_family a b = match a, b with
             | TU16Be, TU16 | TU16, TU16Be | TU16Be, TU16Be -> true
             | TU32Be, TU32 | TU32, TU32Be | TU32Be, TU32Be -> true
             | _ -> false
           in
           if is_wire_be_flavored (repr src_ty) || is_wire_be_flavored tgt then begin
             if not (same_wire_family (base_of (repr src_ty)) (base_of tgt)) then
               raise (TypeError (e.loc, Printf.sprintf
                 "cannot cast %s to %s; only u16be <-> u16 or u32be <-> u32 \
                  is a legal conversion"
                 (to_string src_ty) (to_string tgt)));
             match repr src_ty with
             (* no-range-obligation: a wire-endian cast keeps the logical
                value's range (#186); the byte swap is not an arithmetic
                operation on it, so there is nothing for z3 to check. *)
             | TRefinedInt (lo, hi, _) -> refined_or_base tgt (Some lo) (Some hi)
             | _ -> tgt
           end else
           (match repr src_ty with
            | TRef inner | TRefMut inner ->
                (match tgt with
                 | TUsize -> tgt
                 | TPtr pointee when repr pointee = repr inner -> tgt
                 | _ -> raise (TypeError (e.loc, Printf.sprintf
                     "cannot cast reference %s to %s: widen to the same raw pointee type or usize"
                     (to_string src_ty) (to_string tgt))))
            | TPtr _ | TAlignedPtr _ ->
                (* TAlignedPtr src (GitHub issue #102) shares TPtr's cast
                   rules exactly: `as usize` or `as *T` always widens/
                   drops the proof (an explicit cast to a WEAKER pointer
                   type is always allowed, same as passing an aligned
                   pointer where a plain one is expected elsewhere); `as
                   *align(N) T` is the one case needing its own check,
                   just below. *)
                (match tgt with
                 | TUsize -> tgt
                 | TPtr _ ->
                     check_raw_claim_needs_unsafe senv eenv e.loc src_ty tgt;
                     (* This gate checks representation and storage protection.
                        General raw-pointer arithmetic/dereference has a
                        separate trusted boundary (SPEC.md, Unsafe Operations).
                        A string's byte pointee makes no new value claim. *)
                     tgt
                 | TAlignedPtr (n_dst, _) ->
                     (* GitHub issue #102: an explicit cast asserting
                        alignment on an already-pointer source -- allowed
                        unconditionally inside `unsafe`, otherwise only
                        checks the ALIGNMENT NUMBER (src's own N must be a
                        multiple of n_dst), deliberately NOT full `unify`
                        against tgt: unlike an implicit assignment/call
                        argument (which must keep the exact same pointee
                        type), an explicit cast is exactly where a
                        REINTERPRET across pointee types is meant to stay
                        legal (e.g. `root_dir_buf as *align(32) u8`,
                        examples/common/fat12.tkb's own DirEntry-array ->
                        byte-pointer bridge, same as any other `*T as *U`
                        cast) -- only whether the alignment PROOF survives
                        is in question here, not the pointee type. *)
                     let src_n = match repr src_ty with
                       | TAlignedPtr (n, _) -> Some n
                       | _ -> None
                     in
                     check_raw_claim_needs_unsafe senv eenv e.loc src_ty tgt;
                     (match src_n with
                      | Some n when n mod n_dst = 0 -> tgt
                      | _ when !unsafe_depth > 0 -> tgt
                      | _ -> raise (TypeError (e.loc, Printf.sprintf
                          "cannot cast unproven %s to %s; use `&x` on an \
                           align(%d) variable, a literal address, pointer \
                           arithmetic by a multiple of %d, or \
                           `unsafe { ... as %s }` to mark it"
                          (to_string src_ty) (to_string tgt) n_dst n_dst
                          (to_string tgt))))
                 | _ ->
                     raise (TypeError (e.loc,
                       Printf.sprintf
                         "cannot cast pointer to %s; \
                          use `(ptr as usize) as %s` to make the truncation explicit"
                         (to_string tgt) (to_string tgt))))
            | TSlice (elem, n, access) ->
                if access = Ast.SliceReadonly then begin
                  if !unsafe_depth = 0 then
                    raise (TypeError (e.loc, Printf.sprintf
                      "cannot cast readonly %s to a raw pointer: the pointer \
                       would be a writable alias (GitHub issue #724)"
                      (to_string src_ty)));
                  note_type_checker_unsafe_use ()
                end;
                (match tgt with
                 | TPtr TU8 ->
                     (* Explicit bridge from the slice world back into the
                        BYTE-pointer world (`frame as *u8`) -- used where an
                        API still takes pointer+length (checksums,
                        net_transmit, response building). The size bridge
                        needs no new length proof, but it must not erase a
                        protected or claim-carrying element type silently. *)
                     check_raw_claim_needs_unsafe senv eenv e.loc src_ty tgt;
                     tgt
                 | TPtr pointee when repr pointee = repr elem ->
                     (* GitHub issue #218 follow-up regression (found via
                        kernel/lib/freelist.tkb#freelist_ref -- `[usize;
                        3..] as *usize`): when the cast target is the
                        SAME type as the slice's own element type, this
                        is not a reinterpretation asserting some OTHER
                        byte layout fits -- it is exactly the pointer-
                        extraction half of an ordinary array-to-pointer
                        decay (`arr as *T` on a `[T; N]`), always free
                        regardless of N. Checking sizeof at all here
                        would be both wrong in principle (no new claim
                        is being made) and impossible in practice for a
                        target-dependent element type like `usize` --
                        exactly what tripped this over, since
                        const_type_size cannot compute sizeof(usize)
                        and previously forced `unsafe` on a cast that
                        was never actually asserting anything. *)
                     tgt
                 | TPtr pointee ->
                     (* GitHub issue #218 follow-up (slice/struct-overlay
                        variant): a slice already carries a length -- unlike
                        the plain-integer #218 population, this cast can
                        actually be PROVEN safe when that length and the
                        target's size are both compile-time-known, instead
                        of only ever being warned about. Reuses
                        const_type_size (already built for sizeof(T)'s own
                        refined-literal fast path) so this can never
                        disagree with sizeof's own notion of "provable
                        here" -- both read the exact same struct/array
                        shape rules. n=0 means a dynamic-length slice (no
                        minimum length was ever proven, e.g. a runtime
                        `as []T` reinterpret); n>0 is a real lower bound
                        (a `[T; N..]` parameter, or a literal-bounds
                        subslice like `frame[14..<34]`). *)
                     if !unsafe_depth = 0 then
                       (match const_type_size senv (to_ast pointee), n > 0 with
                        | Some sz, true when n >= sz ->
                             record_size_obligation senv e.loc ~rule:"size-cast"
                               ~claim:(Printf.sprintf "sizeof(%s) <= %d"
                                         (size_claim_name (to_ast pointee)) n)
                               (to_ast pointee)
                               (fun size -> Printf.sprintf "(<= %s %d)" size n)
                        | Some sz, true ->
                            raise (TypeError (e.loc, Printf.sprintf
                              "cannot cast %s to %s: proven minimum length %d \
                               is smaller than sizeof(%s) = %d bytes; write \
                               `unsafe { ... as %s }` to mark it"
                              (to_string src_ty) (to_string tgt) n
                              (to_string pointee) sz (to_string tgt)))
                        | Some sz, false ->
                            raise (TypeError (e.loc, Printf.sprintf
                              "casting %s to %s asserts it is at least \
                               sizeof(%s) = %d bytes with no evidence: this \
                               slice's length is not compile-time-provable; \
                               write `unsafe { ... as %s }` to mark it"
                              (to_string src_ty) (to_string tgt)
                              (to_string pointee) sz (to_string tgt)))
                        | None, _ ->
                            raise (TypeError (e.loc, Printf.sprintf
                              "casting %s to %s asserts it is a valid \
                               pointer with no evidence: sizeof(%s) is not \
                               provable at compile time here (its layout \
                               depends on target-specific data); write \
                               `unsafe { ... as %s }` to mark it"
                              (to_string src_ty) (to_string tgt)
                              (to_string pointee) (to_string tgt))));
                     check_raw_claim_needs_unsafe senv eenv e.loc src_ty tgt;
                     tgt
                 | _ ->
                     raise (TypeError (e.loc,
                       Printf.sprintf
                         "cannot cast a slice to %s (only `as *T`, or `as &T` / \
                          `as &mut T` for a packed header, is allowed)"
                         (to_string tgt))))
            | TRefinedInt (lo, hi, src_base) ->
                (* GitHub issue #72: a BARE cast target (`x as usize`, not the
                   explicit `x as {lo..<hi as usize}` form) still infers the
                   tightest possible refined type when x's own range is
                   already known and fits the target base -- e.g. `ihl as
                   usize` when ihl: {20..<21 as u16} now behaves exactly like
                   the old `ihl as {20..<21 as usize}` did, with no explicit
                   range restated by hand. This only ever WIDENS what the
                   cast proves (never narrows/weakens): `tgt` is one of the
                   plain integer base variants here (an explicit TypeRefined
                   target_ty already produced a TRefinedInt tgt above, so it
                   never reaches this arm), and unify's existing TRefinedInt
                   subtyping rule is reused as the single source of truth
                   for "does this range fit the target base", so this can
                   never drift from the manual-annotation path's own rules.
                   A range that does NOT fit (a genuine narrowing/truncating
                   cast, e.g. a {0..<1481}-typed value cast to u8) falls
                   through unchanged to today's behavior: a plain unrefined
                   `tgt`, silently truncating, exactly as before this
                   feature existed. *)
                (match tgt with
                 | TI8 | TI16 | TI32 | TI64
                 | TU8 | TU16 | TU32 | TU64
                 | TIsize | TUsize ->
                     (* GitHub issue #935: the same base check as the
                        arithmetic rules, so a range the target cannot
                        represent does not survive a truncating cast. *)
                     (try unify src_ty tgt;
                        let ob = match obligation_width src_base with
                          | Some (w, s) ->
                              Some (e.loc, Range_obligation.Cast (w, s),
                                    Range_obligation.Range (lo, hi), None)
                          | None -> None in
                        refined_or_base ?ob tgt (Some lo) (Some hi)
                      with Unify_error _ -> tgt)
                 | _ ->
                     (* A refined integer (e.g. a for-loop-proven
                        `{0..<4 as usize}` index) cast straight to a
                        pointer -- same GitHub issue #15/#102 checks as the
                        catch-all case below, needed here too since this
                        is a SEPARATE match arm reached whenever the
                        source already carries a refined range. *)
                     check_kinded_ptr_cast_needs_unsafe e.loc e tgt;
                     check_aligned_ptr_cast_needs_unsafe e.loc e tgt;
                     check_io_ptr_cast_needs_unsafe e.loc tgt;
                     check_null_pointer_literal e.loc e tgt;
                     check_nonliteral_ptr_cast_needs_unsafe e.loc e tgt;
                     tgt)
  (* refined-range rules end *)
            | _ ->
                (* A calculated integer has no compiler evidence that it
                   denotes valid storage. Issue #218 therefore requires an
                   explicit unsafe boundary for every non-io raw-pointer
                   target, including ordinary struct-overlay pointers and
                   affine/linear handles. `*io T` construction follows the
                   separate, stricter issue #316 rule below: it is unsafe
                   even for a literal address. Literal-derived non-io
                   addresses and real-object addresses (`&x`) remain legal
                   without unsafe, subject to the aligned-pointer proof. *)
                check_kinded_ptr_cast_needs_unsafe e.loc e tgt;
                check_aligned_ptr_cast_needs_unsafe e.loc e tgt;
                check_io_ptr_cast_needs_unsafe e.loc tgt;
                check_null_pointer_literal e.loc e tgt;
                check_nonliteral_ptr_cast_needs_unsafe e.loc e tgt;
                check_raw_claim_needs_unsafe senv eenv e.loc src_ty tgt;
                (* GitHub issue #100 follow-up: an EXPLICIT `x as {lo..<hi
                   as base}` cast target reaches here for any source that
                   isn't itself a pointer/slice/already-refined value (in
                   particular, a bare integer literal) -- same gap as
                   Let/Assign/etc: `tgt` was already computed from the
                   written syntax with no check against a literal source's
                   actual value. *)
                check_expected_type_value e.loc e tgt;
                tgt))))

  | FieldGet (base_expr, fname) ->
      (match Per_cpu_registry.rewritten_global e.loc,
             Per_cpu_registry.authority_name () with
       | Some global, Some authority ->
           (* GitHub issue #704: the index of `global[a]`. *)
           (match repr (infer_expr senv eenv tyenv fenv base_expr) with
            | TStruct name when name = authority -> ()
            | t -> raise (TypeError (e.loc, Printf.sprintf
                "per-CPU store '%s' is indexed only by a %s value, the \
                 current CPU's authority; this index is %s"
                global authority (Types.to_string t))))
       | _ -> ());
      infer_field_access ~decay:true senv eenv tyenv fenv e.loc base_expr fname

  | Index ({ desc = Var global; _ }, idx)
    when Hashtbl.mem Per_cpu_registry.globals global
         && Per_cpu_registry.rewritten_global idx.loc = None
         && not (Hashtbl.mem stopped_read_indices
                   (Per_cpu_registry.loc_key idx.loc))
         && (match StringMap.find_opt global tyenv with
             | Some (t, _) ->
                 (match repr t with
                  | TArray (elem, _) ->
                      (match repr elem with
                       | TStruct name -> Per_cpu_registry.is_store name
                       | _ -> false)
                  | _ -> false)
             | None -> true) ->
      raise (TypeError (idx.loc, Printf.sprintf
        "per-CPU store '%s' is indexed only by a %s value, the current \
         CPU's authority, written as a bare variable: `%s[cpu]`"
        global
        (Option.value (Per_cpu_registry.authority_name ()) ~default:"cpu_authority")
        global))
  | Index (base, idx) ->
      (* GitHub issue #217: base's un-decayed declared type, recovered by
         direct lookup/struct-field-table walk (place_undecayed_type)
         rather than general infer_expr -- an array-typed struct field
         must NOT decay to a bare element pointer here the way an
         ordinary (non-indexing) field read decays it, or bounds-check
         codegen loses the array length entirely. *)
      let vt = place_undecayed_type senv eenv tyenv fenv base in
      record_raw_deref e.loc "index" vt;
      let it = infer_expr senv eenv tyenv fenv idx in
      (* GitHub issue #311; #991: recorded after the index rules below,
         which resolve a bare literal's type variable to usize -- recorded
         before, to_ast read the unresolved literal as i32. *)
      let record_index_ty () =
        Hashtbl.replace index_resolved_ty idx.loc (to_ast it) in
      let result = (match repr vt with
       | TArray (elem, n) ->
           require_usize_index idx.loc it;
           record_array_index_proof n it idx;
           (* Constant index: check bounds at compile time. A literal too
              large to narrow natively (see Ast.int_of_intlit) is certainly
              out of bounds for any real array, so it is reported the same
              way rather than silently passing through unchecked. *)
           (match idx.desc with
            | IntLit k64 ->
                (* fold-not-proof: a rejection; a negative native reading is
                   a usize literal past 2^63 (#983), out of bounds too. *)
                (match Ast.int_of_intlit k64 with                 | Some k when k >= 0 && k < n -> ()                 | _ ->                     raise (TypeError (idx.loc,                       Printf.sprintf "index %Lu is out of bounds for array of size %d" k64 n)))
            | _ -> ());
           elem
       | TSlice (elem, _, _) ->
           require_usize_index idx.loc it;
           record_runtime_slice_index tyenv base idx;
           elem  (* runtime length; codegen elides the check
                    only when idx's range fits the MINIMUM *)
       | TPtr   elem      ->
           check_ptr_arith_complete e.loc (repr vt);
           require_isize_offset idx.loc it;
           strip_io elem     (* *T or *io T -> returns T (bounds unknown) *)
       | TAlignedPtr (_, elem) ->
           (* GitHub issue #102: indexing an aligned pointer is exactly as
              (un)checked as indexing a plain one -- alignment says nothing
              about how many elements are actually there, so this does not
              itself prove anything about the index. *)
           check_ptr_arith_complete e.loc (repr vt);
           require_isize_offset idx.loc it;
           strip_io elem
       | _ -> raise (TypeError (e.loc,
           Printf.sprintf "index operator on non-array/pointer type '%s'" (to_string vt)))) in
      record_index_ty ();
      result

  | SliceOf (base, lo_e, hi_e) ->
      Expr_types.forget_proven_subslice e;
      let vt = place_undecayed_type senv eenv tyenv fenv base in
      reject_publish_place e.loc base "A slice";
      let lo_t = infer_expr senv eenv tyenv fenv lo_e in
      let hi_t = infer_expr senv eenv tyenv fenv hi_e in
      (* A subslice range is indexing too: array/slice bounds use usize,
         matching single-element Index/AssignIndex and the runtime length's
         own type. Raw-pointer slice construction uses signed pointer-sized
         displacements, matching pointer arithmetic and pointer indexing. *)
      (match repr vt with
       | TArray _ | TSlice _ ->
           require_usize_index lo_e.loc lo_t;
           require_usize_index hi_e.loc hi_t
       | TPtr _ ->
           require_isize_offset lo_e.loc lo_t;
           require_isize_offset hi_e.loc hi_t
       | _ -> ());
      let const_bounds = (fold_at_ty lo_t lo_e, fold_at_ty hi_t hi_e) in
      (* Static value range of a bound: a compile-time constant k is {k..<k+1};
         a refined-typed expression contributes its own range. Sync rule:
         llvm_gen.ml's SliceOf makes the same proven/checked decision through
         the same formula (see its bound_range helper) -- change together. *)
      let bound_range be bt =
        match fold_at_ty bt be with
        | Some k -> Some (k, k + 1)
        | None -> (match repr bt with TRefinedInt (a, b, _) -> Some (a, b) | _ -> None)
      in
      (* Same-base rule: s[v ..< v + w] (same variable v as the lo bound,
         reused inside the hi bound) has lo <= hi and a guaranteed length
         >= lower(w) -- for ANY w with a known non-negative lower bound,
         not just a compile-time constant. This discharges the
         correlated-bounds pattern plain interval reasoning cannot (which
         treats the two occurrences of v as independent, so v's own
         WORST-CASE upper bound looks like it could exceed v+w's
         BEST-CASE lower bound, even though they can't actually both
         happen at once since it's the same v): both
         `frame[data_off ..< data_off + 3]` (w = a literal, wlo = 3
         exactly) and `ip[ihl ..< ihl + tcp_len]` (w = another refined
         variable, e.g. the result of a min()-clamp -- see CLAUDE.md's
         P4c section) are this same shape; only the SOURCE of w's lower
         bound differs. io-qualified v is excluded: its two loads are
         volatile and could disagree. Sync rule: llvm_gen's SliceOf must
         decompose hi_e identically. *)
      (* w is restricted to a bare literal or a bare variable (not an
         arbitrary expression): llvm_gen's mirror of this check must look
         up w's range WITHOUT re-running codegen on it a second time (w
         has already been evaluated once as part of hi_e itself), so it
         can only use a direct table lookup, not a general re-inference --
         keeping both sides to the same restriction is the sync rule. *)
      let same_base_len =
        match lo_e.desc with
        | Var v1 ->
            let w_opt = match hi_e.desc with
              | BinOp (Add, { desc = Var v2; _ }, w) when v2 = v1 -> Some w
              | BinOp (Add, w, { desc = Var v2; _ }) when v2 = v1 -> Some w
              | _ -> None
            in
            (match w_opt with
             | None -> None
             | Some w ->
                 let is_io = match StringMap.find_opt v1 tyenv with
                   | Some (t, _) -> (match repr t with TIo _ -> true | _ -> false)
                   | None -> false
                 in
                 if is_io then None
                 else
                   (* A const reference (GitHub issue #185) has as exact a
                      known value as a literal -- Const_env.bound_value
                      already covers both IntLit and a Var naming a
                      registered const, and Const_env's own shadowing
                      precondition (see its bound_value comment) means a
                      Var here can only ever denote the global constant,
                      never a same-named local. Only fall through to the
                      refined-variable check for a genuine non-const
                      variable. *)
                   match bound_at_base TUsize w with
                   | Some k when k >= 0 -> Some k
                   | Some _ -> None
                   | None ->
                       match w.desc with
                       | Var w_name ->
                           (match StringMap.find_opt w_name tyenv with
                            | Some (t, _) ->
                                (match repr t with
                                 | TRefinedInt (wlo, _, _) when wlo >= 0 -> Some wlo
                                 | _ -> None)
                            | None -> None)
                       | _ -> None)
        | _ -> None
      in
      (match repr vt with
       | TSlice (elem, m, access) ->
           (* Proven subslice: 0 <= lo, lo <= hi, hi <= m must all follow
              from the bounds' STATIC ranges (m is a lower bound of the
              runtime length, so hi <= m implies hi <= len), except that
              lo <= hi may also come from the same-base rule. The result's
              minimum is the guaranteed length: exact k - j for same-base,
              min(hi) - max(lo) otherwise. This is how `frame[0..<len]`
              after `if (len >= 54 && len <= 1514)` narrowing yields
              [u8; 54..] with no runtime check at all. *)
           (match bound_range lo_e lo_t, bound_range hi_e hi_t with
            | Some (la, lb), Some (ha, hb)
              when la >= 0 && (lb - 1 <= ha || same_base_len <> None)
                   && hb - 1 <= m ->
                Expr_types.record_proven_subslice e;
                (match same_base_len with
                 | Some l -> TSlice (elem, l, access)
                 | None   -> TSlice (elem, ha - (lb - 1), access))
            | lo_r, hi_r ->
                (match const_bounds with
                 | Some a, Some b when a < 0 || a > b ->
                     (* Definitely-malformed constants: reject rather than
                        emit a check that always traps. (b > m is NOT
                        definitely wrong for a slice -- the runtime length
                        may exceed the minimum -- so that becomes a check.) *)
                     raise (TypeError (e.loc,
                       Printf.sprintf
                         "subslice [%d..<%d] is malformed (lo must satisfy \
                          0 <= lo <= hi)" a b))
                 | _ ->
                     (* Runtime-checked subslice (gradual form): codegen
                        emits 0 <= lo && lo <= hi && hi <= s.len -> trap,
                        recorded as a trap site. The result minimum
                        keeps whatever the static ranges still guarantee
                        once the check has passed: len = hi - lo >=
                        min(hi) - max(lo). *)
                     let min_after = match same_base_len with
                       | Some l -> l  (* exact once the check has passed *)
                       | None ->
                           (match lo_r, hi_r with
                            | Some (_, lb), Some (ha, _) when ha - (lb - 1) > 0 ->
                                ha - (lb - 1)
                            | _ -> 0)
                     in
                     TSlice (elem, min_after, access)))
       | TArray (elem, n) ->
           let array_access =
             if place_reads_through_shared_ref senv eenv tyenv fenv base
             then Ast.SliceReadonly else Ast.SliceWritable in
           (* Arrays have an EXACT static length, so bounds must be provable
              outright; out-of-range constants are definite errors, and
              runtime bounds have no checked form here (cast to a slice
              first if a runtime-checked subslice is really wanted). *)
           (match bound_range lo_e lo_t, bound_range hi_e hi_t with
            | Some (la, lb), Some (ha, hb)
              when la >= 0 && (lb - 1 <= ha || same_base_len <> None)
                   && hb - 1 <= n ->
                Expr_types.record_proven_subslice e;
                (match same_base_len with
                 | Some l -> TSlice (elem, l, array_access)
                 | None   -> TSlice (elem, ha - (lb - 1), array_access))
            | _ ->
                (match const_bounds with
                 | Some a, Some b ->
                     raise (TypeError (e.loc,
                       Printf.sprintf
                         "subslice [%d..<%d] is outside the proven range of \
                          '%s' (minimum length %d)" a b (to_string vt) n))
                 | _ ->
                     raise (TypeError (e.loc,
                       "subslice bounds on an array must be provable at \
                        compile time; cast to a slice first (`arr as []T`) \
                        for a runtime-checked subslice"))))
       | TPtr elem ->
           (* Slice construction from a raw pointer: an unchecked length
              ASSERTION with no evidence, so it must be visibly marked --
              only allowed inside unsafe { ... }. A false assertion here
              poisons every downstream "proof", which is categorically
              worse than a local pointer bug; the unsafe keyword is what
              makes that visible when writing and when reading. *)
           (match repr elem with
            | TIo _ ->
                raise (TypeError (e.loc,
                  "cannot make a slice from a volatile (*io) pointer: slice \
                   accesses are non-volatile and would silently drop io"))
            | _ ->
                if !unsafe_depth = 0 then
                  raise (TypeError (e.loc,
                    Printf.sprintf
                      "slice construction from a raw pointer asserts a length \
                       without evidence; write `unsafe { %s[..] }` to mark it"
                      (Option.value (static_place_key base) ~default:"expr")));
                (* Claimed minimum from the bounds' static ranges (sync
                   rule: same formula as llvm_gen's sub_of_ptr). *)
                (match bound_range lo_e lo_t, bound_range hi_e hi_t with
                 | Some (la, lb), Some (ha, _) when la >= 0 && lb - 1 <= ha ->
                     TSlice (elem, ha - (lb - 1), Ast.SliceWritable)
                 | _ -> TSlice (elem, 0, Ast.SliceWritable)))
       | t -> raise (TypeError (e.loc,
           Printf.sprintf "subslice on non-slice/array/pointer type '%s'" (to_string t))))

  | Unsafe e1 ->
      if not (Init_state.assume_init_only_expr e1) then
        record_unsafe_authority e.loc;
      (* Transparent to typing except for permitting unchecked-assertion
         constructs inside. Restore unsafe_depth at this scope boundary even
         when checking e1 raises: infer_program deliberately continues with
         later functions after a TypeError, so leaking this grant would make
         unrelated unsafe-gated operations type-check.
         GitHub issue #328: whole-expression granularity, mirroring
         llvm_gen.ml's own Unsafe-expr codegen case (unconditional, not
         gated by type_checker_lint_active -- that flag only matters for
         UnsafeBlock's per-STATEMENT checking below). *)
      incr unsafe_depth;
      let before = !type_checker_unsafe_use_marker in
      let t = Fun.protect ~finally:(fun () -> decr unsafe_depth) (fun () ->
        infer_expr senv eenv tyenv fenv e1)
      in
      if !type_checker_unsafe_use_marker <> before then
        Hashtbl.replace type_checker_consumed_unsafe_at e.loc ();
      t

  | EnumVariant (ename, vname) ->
      (match StringMap.find_opt ename eenv with
       | Some (_, variants, _) ->
           if not (List.mem_assoc vname variants) then
             raise (TypeError (e.loc,
               Printf.sprintf "Unknown variant '%s' of enum '%s'" vname ename));
           TStruct ename
       | None ->
           (match Hashtbl.find_opt variant_defs ename with
            | None ->
                raise (TypeError (e.loc,
                  Printf.sprintf "unknown enum or variant '%s'" ename))
            | Some cases ->
                (match List.assoc_opt vname cases with
                 | None -> raise (TypeError (e.loc, Printf.sprintf
                     "unknown case '%s::%s'" ename vname))
                 | Some (Some _) -> raise (TypeError (e.loc, Printf.sprintf
                     "variant case '%s::%s' requires a payload" ename vname))
                 | Some None ->
                     (* No payload, so nothing here determines this
                        variant's own static arguments (issue #345);
                        fresh metavariables let the destination type
                        settle them. *)
                     let scope = create_static_scope () in
                     let targs = fresh_variant_type_args ename in
                     record_generic_variant_site e.loc ename targs;
                     TVariant (ename, bind_variant_static_params scope ename,
                               targs))))

  | VariantCtor (vtype, vname, payload) ->
      let schema = match Hashtbl.find_opt variant_defs vtype with
        | None -> raise (TypeError (e.loc,
            Printf.sprintf "unknown variant '%s'" vtype))
        | Some cases ->
            (match List.assoc_opt vname cases with
             | None -> raise (TypeError (e.loc,
                 Printf.sprintf "unknown case '%s::%s'" vtype vname))
             | Some None -> raise (TypeError (e.loc, Printf.sprintf
                 "variant case '%s::%s' has no payload" vtype vname))
             | Some (Some ty) -> ty)
      in
      let scope = create_static_scope () in
      let variant_args = bind_variant_static_params scope vtype in
      let variant_targs = fresh_variant_type_args vtype in
      record_generic_variant_site e.loc vtype variant_targs;
      let rec instantiate_exists = function
        | Ast.TypeExists (name, _, body) ->
            bind_static scope name (fresh_static ());
            instantiate_exists body
        | ty -> of_ast_in_decl_scope scope ty
      in
      let expected = with_variant_type_args vtype variant_targs
          (fun () -> instantiate_exists schema) in
      let _actual = check_expr senv eenv tyenv fenv payload expected in
      (* variant_args were bound into `scope` BEFORE the payload schema
         was resolved through it, so unifying the payload above has
         already resolved them to whatever the argument's own type
         carries -- e.g. `Got(o)` where `o: Owner[p, a]` makes this
         `TakeResult[p]`. *)
      TVariant (vtype, variant_args, variant_targs)

  | SizeOf ty ->
      (* sizeof(T) is a compile-time constant of type usize. Validate named
         struct/enum types exist so unknown names are caught here rather than
         surfacing as an internal error during codegen. *)
      (match ty with
       | Ast.TypeNamed name when not (StringMap.mem name senv)
                                  && not (StringMap.mem name eenv)
                                  && not (Hashtbl.mem variant_defs name) ->
           raise (TypeError (e.loc, Printf.sprintf "unknown type '%s' in sizeof" name))
       | _ -> ());
      (* GitHub issue #77: when the size is genuinely target-independent
         (see const_type_size's comment), carry the actual value as a
         refined singleton range instead of a bare TUsize -- this is what
         lets it survive being threaded through a `let`/global and still
         be usable to prove a subslice bound, exactly like any other
         refined constant already does. Falls back to the original plain
         TUsize (unrefined, value deferred to codegen) whenever the value
         isn't computable here, e.g. non-packed or align(N) structs,
         pointers, usize/isize fields -- no behavior change for those. *)
      let size = const_type_size senv ty in
      Local_bindings.Expr_table.replace !sizeof_decisions e size;
      (match size with
       | Some v ->
           record_size_obligation senv e.loc ~rule:"size-value"
             ~claim:(Printf.sprintf "sizeof(%s) = %d" (size_claim_name ty) v) ty
             (fun size -> Printf.sprintf "(= %s %d)" size v);
           if v > 0 then Hashtbl.replace intrinsic_nonzero_at e.loc ();
           TRefinedInt (v, v + 1, TUsize)
       | None ->
           (* Deferred to the target layout: code generation checks the
              DataLayout size it emits against the declaration recount
              (issue #1564); no recount is an omission row there. *)
           if !Range_obligation.enabled then
             Hashtbl.replace Range_obligation.deferred_sizes e.loc
               (size_claim_name ty, Option.map fst (layout_smt senv ty));
           if type_size_proven_nonzero senv eenv ty then
             Hashtbl.replace intrinsic_nonzero_at e.loc ();
           TUsize)

  | ContainsStableOwner ty ->
      (* GitHub issue #369: 1 if T is (or reaches) stable owner storage,
         0 otherwise. A plain usize rather than a bool so it composes with
         static_assert's integer comparisons the way sizeof and alignof
         already do. Never refined: the answer depends on which structs
         have been registered, which is a whole-program fact rather than a
         target-independent formula. *)
      (match ty with
       | Ast.TypeNamed name when not (StringMap.mem name senv)
                                  && not (StringMap.mem name eenv)
                                  && not (Hashtbl.mem variant_defs name) ->
           raise (TypeError (e.loc,
             Printf.sprintf "unknown type '%s' in contains_stable_owner" name))
       | _ -> ());
      TUsize

  | AlignOf ty ->
      (* Same existence check as SizeOf, so an unknown name is a source
         error rather than an internal codegen one. *)
      (match ty with
       | Ast.TypeNamed name when not (StringMap.mem name senv)
                                  && not (StringMap.mem name eenv)
                                  && not (Hashtbl.mem variant_defs name) ->
           raise (TypeError (e.loc, Printf.sprintf "unknown type '%s' in alignof" name))
       | _ -> ());
      Hashtbl.replace intrinsic_nonzero_at e.loc ();
      (* Deliberately NOT refined to a singleton range, unlike SizeOf.
         Refining means committing to a value here, in OCaml, and this
         value has no target-independent formula worth committing to:
         alignment is whatever the DataLayout says, and llvm_gen is the
         only place that knows it. A plain TUsize defers to codegen and
         keeps a second, independently-computed alignment from existing
         at all -- which is the whole point, since a duplicated layout
         formula disagreeing with the emitted one is exactly the bug
         `align(N)` structs already exhibit for sizeof in an array-size
         position. *)
      (* GitHub issue #1580: no frontend figure, but code generation checks
         the alignment it emits against the declaration recount. *)
      if !Range_obligation.enabled then
        Hashtbl.replace Range_obligation.deferred_aligns e.loc
          (size_claim_name ty, Option.map snd (layout_smt senv ty));
      TUsize

  | OffsetOf (ty, field) ->
      (* offsetof is meaningful only for a named struct. Validate both the
         type and field here so source errors do not become codegen errors. *)
      let sname = (match ty with
       | Ast.TypeNamed name ->
           (match StringMap.find_opt name senv with
            | None ->
                raise (TypeError (e.loc,
                  Printf.sprintf "unknown struct '%s' in offsetof" name))
            | Some (fields, _, _) when not (List.mem_assoc field fields) ->
                raise (TypeError (e.loc,
                  Printf.sprintf "unknown field '%s' in struct '%s'" field name))
            | Some _ -> name)
       | _ ->
           raise (TypeError (e.loc, "offsetof requires a named struct type")))
      in
      check_private_field_access e.loc sname field;
      (* Same GitHub issue #77 fix as SizeOf above -- see const_field_offset's
         comment for the exact scope (packed, no align(N)). *)
      let offset = const_field_offset senv sname field in
      Local_bindings.Expr_table.replace !offsetof_decisions e offset;
      (match offset with
       | Some v ->
           record_offset_obligation senv e.loc sname field v;
           TRefinedInt (v, v + 1, TUsize)
       | None ->
           (* A struct layout deferred to the target: code generation
              checks its DataLayout offset against this recount (issues
              #1546, #1564; align(N) since #1574). *)
           (match StringMap.find_opt sname senv with
            | Some _ when !Range_obligation.enabled ->
                Hashtbl.replace Range_obligation.deferred_offsets e.loc
                  (sname, field, offset_recount_smt senv sname field)
            | _ -> ());
           TUsize)

  | StructLit _ ->
      raise (TypeError (e.loc,
        "struct literal requires a type annotation: `let mut x: Name = {...}`"))

  | EmbedFile _ ->
      (* GitHub issue #230: embed_file(...) is meaningful only as the
         direct initializer of a top-level `let`/`let mut` -- handled
         entirely by the global-initializer pass (Pass 2, below), which
         never reaches infer_expr for it (matching how a bare `Var` global
         initializer is also special-cased before falling through to this
         general dispatch). Reaching this case at all means embed_file was
         used somewhere else -- a local `let`, a function argument, nested
         inside another expression -- which is rejected outright, the same
         way StructLit just above requires its own special position. (An
         explicit array-size annotation on the global itself, e.g. `let x:
         [u8; 100] = embed_file(...)`, is fine -- Pass 2 unifies it against
         the real file size like any other typed initializer; this
         rejection is about POSITION, not annotation presence.) *)
      raise (TypeError (e.loc,
        "embed_file(...) may only be used as a top-level 'let'/'let mut' \
         initializer, e.g. 'let x = embed_file(\"path\");'"))

  | TupleLit exprs ->
      (* OWNERSHIP_KERNEL.md 5.9 (GitHub issue #120): a function-local
         product value. Kind handling lives in check_affine_func (a
         tracked component is consumed exactly when the literal itself
         flows into a consuming position). *)
      if List.length exprs < 2 then
        raise (TypeError (e.loc, "a tuple literal needs at least 2 components"));
      let ts = List.map (fun x -> infer_expr senv eenv tyenv fenv x) exprs in
      List.iter2 (fun (x : Ast.expr) t -> reject_no_copy_value senv x.loc t) exprs ts;
      if List.exists contains_view_ty ts then
        raise (TypeError (e.loc,
          "an erased view cannot be stored in a runtime tuple in Slice 2"));
      if List.exists (fun t ->
           contains_variant_ty t
           && match repr t with TVariant _ -> false | _ -> true) ts then
        raise (TypeError (e.loc,
          "a variant cannot be nested below a direct runtime tuple component in Slice 3"));
      if List.exists contains_stable_owner_value_ty ts then
        raise (TypeError (e.loc,
          "a stable owner container cannot be nested in a runtime tuple"));
      TTuple ts

  | Call (("place_take" | "place_put") as fname, _) ->
      (* GitHub issue #131: a place's two operations, both the locked
         exchange that answers the place's previous content. *)
      (match Generic_variant.place_exchange e with
       | Some exchange -> infer_expr senv eenv tyenv fenv exchange
       | None -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects %s" fname
           (if fname = "place_take"
            then "3 arguments: place_take(guard, &container.mutex, container.slot)"
            else "4 arguments: place_put(guard, &container.mutex, container.slot, value)"))))
  | Call ("stable_replace", _) ->
      raise (TypeError (e.loc,
        "stable_replace was removed: a stored linear value lives in a \
         Place(T) field; use place_take(guard, &c.mutex, c.slot) or \
         place_put(guard, &c.mutex, c.slot, value) (GitHub issue #131)"))
  | Call ("place_is_full", args) ->
      (* GitHub issue #686: whether a guarded_by place holds its token,
         read under the guard of its lock. The content is not touched, so
         the field may be reached through any reference to its holder, with
         no `self` to bind. *)
      (match args with
       | [guard; ({ desc = FieldGet (base_expr, fname); _ } as field_expr)] ->
           (match guard.desc with
            | Var _ -> ()
            | _ -> raise (TypeError (guard.loc,
                "place_is_full guard must be a bare linear guard binding")));
           let guard_lock = place_guard_lock "place_is_full" guard
             (infer_expr senv eenv tyenv fenv guard) in
           let bt = infer_expr senv eenv tyenv fenv base_expr in
           let sname = match struct_instance (repr bt) with
             | Some (s, _) -> s
             | None -> raise (TypeError (base_expr.loc,
                 "place_is_full target must be a struct field"))
           in
           let lock = match Guarded_registry.lock_of sname fname with
             | Some lock -> lock
             | None -> raise (TypeError (field_expr.loc, Printf.sprintf
                 "place_is_full needs a guarded_by place; '%s.%s' declares no lock"
                 sname fname))
           in
           (try unify_static guard_lock
                  (static_identity_for_place { field_expr with desc = Var lock })
            with Unify_error _ ->
              raise (TypeError (guard.loc, Printf.sprintf
                "place_is_full guard does not hold '%s', the lock that guards '%s.%s'"
                lock sname fname)));
           check_private_field_access field_expr.loc sname fname;
           TBool
       | _ -> raise (TypeError (e.loc,
           "place_is_full expects 2 arguments: place_is_full(guard, r.field)")))
  | Call (("%gplace_take" | "%gplace_put") as exchange, args) ->
      (* GitHub issue #131 slice 3 / #686: a place whose field declares the
         global lock that serializes it (guarded_by). The guard must hold
         that lock, and `self` in the field's type is the static of the
         reference the field is reached through. *)
      let op = String.sub exchange 2 (String.length exchange - 2) in
      let op = "place_" ^ String.sub op 6 (String.length op - 6) in
      (match args with
       | [guard; ({ desc = FieldGet (base_expr, fname); _ } as field_expr);
          replacement] ->
           (match guard.desc with
            | Var _ -> ()
            | _ -> raise (TypeError (guard.loc,
                (op ^ " guard must be a bare linear guard binding"))));
           let guard_lock =
             place_guard_lock op guard (infer_expr senv eenv tyenv fenv guard) in
           let bt = infer_expr senv eenv tyenv fenv base_expr in
           let (sname, static_args) = match struct_instance (repr bt) with
             | Some x -> x
             | None -> raise (TypeError (base_expr.loc,
                 (op ^ " target must be a struct field")))
           in
           let lock = match Guarded_registry.lock_of sname fname with
             | Some lock -> lock
             | None -> raise (TypeError (field_expr.loc, Printf.sprintf
                 "field '%s.%s' declares no guarded_by lock; name its mutex: \
                  %s(guard, &c.mutex, c.%s%s)" sname fname op fname
                 (if op = "place_put" then ", value" else "")))
           in
           (try unify_static guard_lock
                  (static_identity_for_place { field_expr with desc = Var lock })
            with Unify_error _ ->
              raise (TypeError (guard.loc, Printf.sprintf
                "%s guard does not hold '%s', the lock that guards '%s.%s'"
                op lock sname fname)));
           check_private_field_access field_expr.loc sname fname;
           if not (is_stable_owner_field sname fname) then
             raise (TypeError (field_expr.loc, Printf.sprintf
               "field '%s.%s' is not a place; %s requires a private Place field"
               sname fname op));
           let field_ast = match StringMap.find_opt sname senv with
             | Some (fs, _, _) ->
                 (match List.assoc_opt fname fs with
                  | Some ft -> ft
                  | None -> raise (TypeError (field_expr.loc,
                      Printf.sprintf "no field '%s' in struct '%s'" fname sname)))
             | None -> raise (TypeError (base_expr.loc,
                 Printf.sprintf "unknown struct type '%s'" sname))
           in
           let field_ty =
             if not (Ast.type_mentions_static "self" field_ast) then
               field_type_for_instance sname static_args field_ast
             else
               let template = match base_expr.desc with
                 | Call (_, _) ->
                     Option.bind
                       (StringMap.find_opt (loc_key base_expr.loc) !resolved_call_targets)
                       (Hashtbl.find_opt function_holder)
                 | _ -> None
               in
               let holder = match base_expr.desc, template with
                 | Call (_, call_args), Some template ->
                     (match instantiate_static_params template with
                      | TFun (params, TView (_, [ holder ]), _, _)
                        when List.length params = List.length call_args ->
                          List.iter2 (fun param (arg : Ast.expr) ->
                            unify_at arg.loc
                              (infer_expr senv eenv tyenv fenv arg) param)
                            params call_args;
                          holder
                      | _ -> raise (TypeError (base_expr.loc,
                          "BUG: malformed holder template")))
                 | _ -> raise (TypeError (base_expr.loc, Printf.sprintf
                     "'%s.%s' holds a value indexed by its holder (self): \
                      reach it through a reference that names the holder, \
                      such as `-> &mut %s @ p`" sname fname sname))
               in
               let scope = create_static_scope () in
               bind_static scope "self" holder;
               of_ast_in_decl_scope scope field_ast
           in
           let rt = infer_expr senv eenv tyenv fenv replacement in
           let rt = adapt_actual_to_expected tyenv replacement rt field_ty in
           unify_at replacement.loc rt field_ty;
           (match repr field_ty with
            | TVariant _ when is_linear_payload_ty field_ty -> field_ty
            | _ -> raise (TypeError (field_expr.loc,
                (op ^ " target must hold a linear variant"))))
       | [_; field; _] ->
           raise (TypeError (field.loc,
             (op ^ " second argument must be a guarded_by place field")))
       | _ -> raise (TypeError (e.loc,
           ("BUG: " ^ op ^ " reached the checker without its replacement"))))
  | Call (("%place_take" | "%place_put") as exchange, args) ->
      let op = Generic_variant.surface_name exchange in
      (match args with
       | [guard;
          ({ desc = AddrOf
               ({ desc = FieldGet (lock_base, lock_fname); _ } as lock_place); _ }
            as lock_addr);
          ({ desc = FieldGet (base_expr, fname); _ } as field_expr);
          replacement] ->
           (match guard.desc with
            | Var _ -> ()
            | _ -> raise (TypeError (guard.loc,
                (op ^ " guard must be a bare linear guard binding"))));
           let guard_lock =
             place_guard_lock op guard (infer_expr senv eenv tyenv fenv guard) in
           let lock_ty = infer_expr senv eenv tyenv fenv lock_addr in
           (match repr lock_ty with
            | TPtr _ | TAlignedPtr _ -> ()
            | _ -> raise (TypeError (lock_addr.loc,
                (op ^ " mutex argument must be a field address"))));
           (try unify_static guard_lock (static_identity_for_place lock_place)
            with Unify_error msg ->
              raise (TypeError (lock_addr.loc,
                (op ^ " mutex does not match guard identity: ") ^ msg)));
           (match static_place_key lock_base, static_place_key base_expr with
            | Some lock_key, Some owner_key when lock_key = owner_key -> ()
            | _ -> raise (TypeError (field_expr.loc,
                (op ^ " mutex and owner field must belong to the same \
                 syntactic container"))));
           let bt = infer_expr senv eenv tyenv fenv base_expr in
           let (sname, static_args) = match struct_instance (repr bt) with
             | Some x -> x
             | None -> raise (TypeError (base_expr.loc,
                 (op ^ " target must be a struct field")))
           in
           (match Dma_fixed_registry.record_of_slot_type sname with
            | Some record ->
                let expected = Dma_fixed_registry.slot_global record in
                (match lock_base.desc, base_expr.desc with
                 | Ast.Var lock_name, Ast.Var owner_name
                   when lock_name = expected && owner_name = expected
                        && lock_fname = "mutex" && fname = "value" -> ()
                 | _ -> raise (TypeError (field_expr.loc, Printf.sprintf
                     "fixed DMA authority slot '%s' must be exchanged at its compiler-created global place"
                     expected)))
            | None -> ());
           check_private_field_access field_expr.loc sname fname;
           if not (is_stable_owner_field sname fname) then
             raise (TypeError (field_expr.loc, Printf.sprintf
               "field '%s.%s' is not a place; %s requires a private Place field"
               sname fname op));
           (match Guarded_registry.lock_of sname fname with
            | Some lock -> raise (TypeError (lock_addr.loc, Printf.sprintf
                "'%s.%s' is guarded_by(%s); name no mutex: %s(guard, c.%s%s)"
                sname fname lock op fname
                (if op = "place_put" then ", value" else "")))
            | None -> ());
           let fields = match StringMap.find_opt sname senv with
             | Some (fs, _, _) -> fs
             | None -> raise (TypeError (base_expr.loc,
                 Printf.sprintf "unknown struct type '%s'" sname))
           in
           let field_ty = match List.assoc_opt fname fields with
             | Some ft -> field_type_for_instance sname static_args ft
             | None -> raise (TypeError (field_expr.loc,
                 Printf.sprintf "no field '%s' in struct '%s'" fname sname))
           in
           let rt = infer_expr senv eenv tyenv fenv replacement in
           let rt = adapt_actual_to_expected tyenv replacement rt field_ty in
           unify_at replacement.loc rt field_ty;
           (match repr field_ty with
            | TVariant _ when is_linear_payload_ty field_ty ->
                field_ty
            | _ -> raise (TypeError (field_expr.loc,
                (op ^ " target must hold a linear variant"))))
       | [_; lock; { desc = FieldGet _; _ }; _] ->
           raise (TypeError (lock.loc,
             (op ^ " second argument must be the address of a mutex field")))
       | [_; _; field; _] ->
           raise (TypeError (field.loc,
             (op ^ " third argument must be a stable struct field")))
       | _ -> raise (TypeError (e.loc,
           ("BUG: " ^ op ^ " reached the checker without its replacement"))))

  | Call (("dma_publish" | "dma_consume" | "signal_fence"
          | "interrupt_wait" | "interrupt_notify") as fname, args) ->
      (* Target-independent DMA/device ordering builtins. Their hardware
         lowering is selected in llvm_gen.ml; keeping them zero-argument
         makes the synchronization boundary explicit and prevents a runtime
         value from accidentally selecting barrier semantics. *)
      (* GitHub issue #1557: the #1548 target gate for the retained-event
         pair, from the same decision codegen uses. *)
      (match fname, Target_info.configured_triple () with
       | ("dma_publish" | "dma_consume"), Some triple ->
           (* GitHub issue #1578: the barrier pair's target gate. *)
           (match Target_info.device_barrier_lowering ~what:fname triple with
            | Ok () -> ()
            | Error message -> raise (TypeError (e.loc, message)))
       | ("interrupt_wait" | "interrupt_notify"), Some triple ->
           (match Target_info.interrupt_event_asm
                    ~notify:(fname = "interrupt_notify") triple with
            | Ok _ -> ()
            | Error message -> raise (TypeError (e.loc, message)))
       | _ -> ());
      (match args with
       | [] -> TVoid
       | _ -> raise (TypeError (e.loc,
           Printf.sprintf "%s expects no arguments: %s()" fname fname)))

  | Call (fname, args) when Instr_spec.is_instruction fname ->
      (* GitHub issue #1005: every instruction builtin, from its row. Each
         operand is one usize and the count is fixed by the row's shape:
         a runtime value must not be able to select which register or
         instruction gets used (#226). *)
      let spec = Option.get (Instr_spec.find fname) in
      if List.length args <> Instr_spec.arity spec.shape then
        raise (TypeError (e.loc, Instr_spec.arity_message spec));
      (* GitHub issue #1548: a row with no lowering for the configured
         target is rejected here, with the row's own text, rather than at
         codegen or in the assembler. *)
      (match Target_info.configured_triple () with
       | Some triple ->
           (match Instr_spec.asm_for_triple spec triple with
            | Ok _ -> ()
            | Error message -> raise (TypeError (e.loc, message)))
       | None -> ());
      List.iter (fun arg ->
        let t = infer_expr senv eenv tyenv fenv arg in
        unify_at arg.loc t TUsize) args;
      if Instr_spec.returns_value spec.shape then TUsize else TVoid

  | Call (fname, cell :: rest) when Atomic_spec.is_cell_op fname ->
      let ct = infer_expr senv eenv tyenv fenv cell in
      (match struct_instance (repr ct) with
       | Some (s, _) when s = Atomic_spec.cell_type -> ()
       | _ -> raise (TypeError (cell.loc, Printf.sprintf
           "%s takes a pointer to an %s cell" fname Atomic_spec.cell_type)));
      let spec = Option.get
        (Atomic_spec.find (Option.get (Atomic_spec.cell_intrinsic fname))) in
      let usize_args n =
        if List.length rest <> n then
          raise (TypeError (e.loc, Printf.sprintf
            "%s expects %d argument(s) after the cell" fname n));
        List.iter (fun (v : Ast.expr) ->
          unify_at v.loc (infer_expr senv eenv tyenv fenv v) TUsize) rest
      in
      (match spec.operation with
       | Atomic_spec.Load -> usize_args 0; TUsize
       | Atomic_spec.Store -> usize_args 1; TVoid
       | Atomic_spec.Exchange | Atomic_spec.Fetch_add -> usize_args 1; TUsize
       | Atomic_spec.Compare_exchange -> usize_args 2; TBool
       | Atomic_spec.Compare_swap -> usize_args 2; cas_result_ty ())
  | Call (fname, args) when Atomic_spec.is_intrinsic fname ->
      (* GitHub issue #17: the closed atomic set. Same "closed set of
         instructions" shape as the mrs/msr/tlbi intrinsics above, with the
         MEMORY ORDERING baked into the name rather than passed as an
         argument -- for the reason those intrinsics do not take a register
         selector. An ordering chosen by a runtime value cannot be read off
         the call site, and the whole value of naming it is that a reviewer
         and the emitted instruction agree.

         The address is a plain `usize` rather than a typed pointer because
         these are the raw instructions, not the safe surface. What a caller
         is supposed to use is `kernel/lib/`'s spinlock, or a fixed-layout
         record with atomic commit publication (GitHub issue #299); this
         intrinsic is the thing those two are built out of, which is why it
         is gated below.

         Compare-and-swap goes through the project-local LLVM C-API bridge;
         LLVM 19's OCaml package omits that one binding even though Core.h
         and the linked LLVM library provide it. *)
      let check_addr addr =
        let at = infer_expr senv eenv tyenv fenv addr in
        unify_at addr.loc at TUsize
      in
      let check_value v =
        let vt = infer_expr senv eenv tyenv fenv v in
        unify_at v.loc vt TUsize
      in
      (* The gate. Raw atomics are reachable only from inside `unsafe { }`:
         an atomic's correctness lives entirely in an ordering argument the
         compiler cannot see, which is exactly what `unsafe` is for. *)
      if !unsafe_depth = 0 then
        raise (TypeError (e.loc, Printf.sprintf
          ("'%s' is a raw atomic operation whose correctness rests on a "
           ^^ "memory-ordering argument the compiler cannot check (GitHub "
           ^^ "issue #17); write `unsafe { ... }` around it, or use the "
           ^^ "lock or the publication record built on top of it")
          fname))
      else
        note_type_checker_unsafe_use ();
      (* GitHub issue #1548: the same target gate as the instruction rows. *)
      (match Target_info.configured_triple () with
       | Some triple when not (Atomic_spec.target_supported triple) ->
           raise (TypeError (e.loc,
             Atomic_spec.unsupported_message fname triple))
       | _ -> ());
      let spec = Option.get (Atomic_spec.find fname) in
      (match spec.operation, args with
       | Atomic_spec.Load, [addr] -> check_addr addr; TUsize
       | Atomic_spec.Load, _ ->
           raise (TypeError (e.loc, Printf.sprintf
             "%s expects one argument: %s(addr)" fname fname))
       | Atomic_spec.Store, [addr; v] ->
           check_addr addr; check_value v; TVoid
       | Atomic_spec.Store, _ ->
           raise (TypeError (e.loc, Printf.sprintf
             "%s expects two arguments: %s(addr, value)" fname fname))
       | (Atomic_spec.Exchange | Atomic_spec.Fetch_add), [addr; v] ->
           check_addr addr; check_value v; TUsize
       | Atomic_spec.Compare_exchange, [addr; expected; desired] ->
           check_addr addr; check_value expected; check_value desired; TBool
       | Atomic_spec.Compare_swap, [addr; expected; desired] ->
           check_addr addr; check_value expected; check_value desired;
           cas_result_ty ()
       | (Atomic_spec.Compare_exchange | Atomic_spec.Compare_swap), _ ->
           raise (TypeError (e.loc, Printf.sprintf
             "%s expects three arguments: %s(addr, expected, desired)"
             fname fname))
       | _, _ ->
           raise (TypeError (e.loc, Printf.sprintf
             "%s expects two arguments: %s(addr, value)" fname fname)))

  | Call (("field_take" | "field_put") as fname, args) ->
      (* GitHub issue #131, place rule first slice: a stored linear field
         of a linear struct is a place. field_take moves its content out
         and leaves the place empty; field_put refills an empty place.
         Which places are empty is the obligation pass's business; here
         only the shapes and types are checked. *)
      let place, value = match fname, args with
        | "field_take", [place] -> place, None
        | "field_put", [place; value] -> place, Some value
        | _ -> raise (TypeError (e.loc, Printf.sprintf
            "%s expects %s" fname
            (if fname = "field_take" then "one argument: field_take(holder.field)"
             else "two arguments: field_put(holder.field, value)")))
      in
      let field_ty = match place.Ast.desc with
        | FieldGet (({ desc = Var _; _ } as base), fld) ->
            let base_ty = infer_expr senv eenv tyenv fenv base in
            (match struct_instance (repr base_ty) with
             | Some (sname, _) when Hashtbl.mem stored_owner_fields (sname, fld) ->
                 if readonly_dma_owner sname then
                   raise (TypeError (place.Ast.loc,
                     "cannot take or refill a field of a sealed DMA receive owner"));
                 if is_owner_prefix_field sname fld then
                   raise (TypeError (place.loc,
                     "cannot change the stored owner of a prefix invariant; consume the whole packet"));
                 infer_field_access ~decay:false senv eenv tyenv fenv
                   place.Ast.loc base fld
             | _ -> raise (TypeError (place.Ast.loc, Printf.sprintf
                 "%s names a stored linear field of a linear struct held in a \
                  local; '%s' is not one" fname fld)))
        | _ -> raise (TypeError (place.Ast.loc, Printf.sprintf
            "%s takes a field of a local holder: %s(holder.field%s)" fname fname
            (if fname = "field_put" then ", value" else "")))
      in
      (match value with
       | None -> field_ty
       | Some v ->
           let vt = infer_expr senv eenv tyenv fenv v in
           unify_at v.Ast.loc vt field_ty;
           TVoid)

  | Call (("publish_begin" | "publish_commit" | "publish_abandon"
          | "publish_copy") as fname, args) ->
      (* GitHub issue #1578: refuse at type check the target codegen
         cannot lower, from the same decision codegen uses. *)
      (match Target_info.check_configured
               (Target_info.publication_lowering ~what:fname) with
       | Ok () -> ()
       | Error message -> raise (TypeError (e.loc, message)));
      (* GitHub issue #299: the safe surface over #17's atomics that is not
         a lock. A record is published by writing its payload and then
         writing one designated field LAST, and read by loading that field,
         copying, and loading it again.

         The whole protocol is an ORDER, and an order is what a hand-
         written version loses first -- swapping two adjacent stores
         compiles, passes every single-threaded test, and publishes records
         that were never finished. So the order is not a convention here:
         the payload is unreachable except through a token that only
         publish_begin produces and only publish_commit/publish_abandon
         consume, which means a payload store can only be written between
         the two.

         These do NOT require `unsafe`, unlike the atomics they are made
         of. That is the point of having them: the ordering argument is
         made once, here, instead of at every call site. *)
      (* GitHub issue #731: a record named by `&place` is taken as a
         reference, not a raw pointer, so the token made from it and the
         stores through that token are not raw access. A raw `*T` argument
         keeps its raw meaning. *)
      let infer_record_arg arg wrap =
        match arg.Ast.desc with
        | Ast.AddrOf inner -> infer_addrof_wrapped senv eenv tyenv fenv arg inner wrap
        | _ -> infer_expr senv eenv tyenv fenv arg
      in
      let record_of_ty t (arg : Ast.expr) what =
        match strip_singleton (repr t) with
        | TPtr inner | TRef inner | TRefMut inner ->
            (match strip_singleton (repr inner) with
             | TStruct name when Publish_registry.is_publish name -> name
             | _ ->
                 raise (TypeError (arg.loc, Printf.sprintf
                   "%s expects %s, a pointer to a `struct publish` record; \
                    '%s' is not one" fname what (to_string t))))
        | _ ->
            raise (TypeError (arg.loc, Printf.sprintf
              "%s expects %s, a pointer to a `struct publish` record; '%s' \
               is not a pointer" fname what (to_string t)))
      in
      let record_of_ptr ?(wrap = `RefMut) arg what =
        record_of_ty (infer_record_arg arg wrap) arg what
      in
      let check_copy_records src dst =
        let src_name = record_of_ptr ~wrap:`Ref src "a source" in
        let dst_name = record_of_ptr dst "a destination" in
        if src_name <> dst_name then
          raise (TypeError (e.loc, Printf.sprintf
            "publish_copy copies '%s' into '%s': the operands must have the same record type" src_name dst_name));
        src_name
      in
      (* Deliberately require separate by-value storage roots. Following a
         pointer, a slice, or a returned place could hide overlap and would
         require a different alias proof. *)
      let rec copy_storage_root (place : Ast.expr) =
        let not_owned () =
          raise (TypeError (place.loc,
            "staged publish_copy requires direct addresses with separate storage roots"))
        in
        match place.desc with
        | Var name ->
            (match repr (lookup place.loc name tyenv) with
             | TStruct _ | TArray _ -> name
             | _ -> not_owned ())
        | FieldGet (base, _) ->
            (match repr (infer_expr senv eenv tyenv fenv base) with
             | TStruct _ -> copy_storage_root base
             | _ -> not_owned ())
        | Index (base, _) ->
            (match repr (place_undecayed_type senv eenv tyenv fenv base) with
             | TArray _ -> copy_storage_root base
             | _ -> not_owned ())
        | _ -> not_owned ()
      in
      let copy_root (arg : Ast.expr) =
        match arg.desc with
        | AddrOf place -> copy_storage_root place
        | _ -> raise (TypeError (arg.loc,
            "staged publish_copy requires direct addresses with separate storage roots"))
      in
      let token_record arg =
        let t = infer_expr senv eenv tyenv fenv arg in
        match strip_singleton (repr t) with
        | TPtr inner | TRefMut inner ->
            (match strip_singleton (repr inner) with
             | TStruct name ->
                 (match Publish_registry.record_of_token name with
                  | Some record -> record
                  | None ->
                      raise (TypeError (arg.loc, Printf.sprintf
                        "%s expects the write token publish_begin returned; \
                         '%s' is not one" fname (to_string t))))
             | _ ->
                 raise (TypeError (arg.loc, Printf.sprintf
                   "%s expects the write token publish_begin returned; '%s' \
                    is not one" fname (to_string t))))
        | _ ->
            raise (TypeError (arg.loc, Printf.sprintf
              "%s expects the write token publish_begin returned; '%s' is \
               not one" fname (to_string t)))
      in
      (match fname, args with
       | "publish_begin", [record] ->
           let record_ty = infer_record_arg record `RefMut in
           let name = record_of_ty record_ty record "one argument" in
           Hashtbl.replace publish_begin_record e.loc name;
           let token = TStruct (Publish_registry.token_name name) in
           (match strip_singleton (repr record_ty) with
            | TRef _ | TRefMut _ -> TRefMut token
            | _ -> TPtr token)
       | "publish_begin", _ ->
           raise (TypeError (e.loc,
             "publish_begin expects one argument: publish_begin(&record)"))
       | "publish_commit", [token; seq] ->
           let _ = token_record token in
           let st = infer_expr senv eenv tyenv fenv seq in
           unify_at seq.loc st TUsize;
           TVoid
       | "publish_commit", _ ->
           raise (TypeError (e.loc,
             "publish_commit expects two arguments: \
              publish_commit(token, sequence)"))
       | "publish_abandon", [token] ->
           let _ = token_record token in TVoid
       | "publish_abandon", _ ->
           raise (TypeError (e.loc,
             "publish_abandon expects one argument: publish_abandon(token)"))
       (* The reader. Returns the sequence the copy is consistent at, or 0
          for "nothing valid here" -- which is already this protocol's
          unpublished value, since publish_begin writes it and a committed
          sequence is never 0. `out` is left untouched unless the answer is
          nonzero, so ignoring the result reads whatever `out` already held
          rather than half a record. *)
       | "publish_copy", [src; dst] ->
           ignore (check_copy_records src dst);
           TUsize
       | "publish_copy", [src; dst; scratch] ->
           let src_name = check_copy_records src dst in
           let scratch_name = record_of_ptr scratch "scratch storage" in
           if src_name <> scratch_name then
             raise (TypeError (scratch.loc,
               "publish_copy scratch must have the source publication record type"));
           let roots = List.map copy_root [src; dst; scratch] in
           if List.length (List.sort_uniq String.compare roots) <> 3 then
             raise (TypeError (e.loc,
               "staged publish_copy requires direct addresses with separate storage roots"));
           TUsize
       | "publish_copy", _ ->
           raise (TypeError (e.loc,
             "publish_copy expects a source and destination, with optional scratch storage"))
       | _, _ -> assert false)

  | Call ("dma_cpu_slice" as operation,
          [({ desc = (Ast.Var _ | Ast.FieldGet ({ desc = Ast.Var _; _ }, _)); _ } as owner);
           { desc = Ast.Var record; _ }]) ->
      (match Dma_fixed_registry.fields_of record,
             Dma_fixed_registry.allocation_of record with
       | Some [(_, Ast.TypeArray (elem, count))], Some _ ->
           let owner_ty = infer_expr senv eenv tyenv fenv owner in
           (match repr owner_ty with
            | TPtr (TStruct token)
              when token = Dma_fixed_registry.cpu_token record ->
                TSlice (of_ast elem, count, Ast.SliceWritable)
            | _ -> raise (TypeError (owner.loc, Printf.sprintf
                "%s for '%s' requires its CPU authority token"
                operation record)))
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s requires a registered fixed DMA record type, got '%s'"
           operation record)))
  | Call ("dma_cpu_slice" as operation, _) ->
      raise (TypeError (e.loc, Printf.sprintf
        "%s expects a CPU token and a fixed DMA record type" operation))

  (* GitHub issue #720 option a: the builtins a device protocol's generated
     wrappers call -- the cache work on publishing and finishing edges, the
     device span, and the line-ownership check in P_init. Only the
     generated file of a registered device protocol may call them, so the
     placement of the cache work is the generator's, never a driver's. The
     span's bounds are the generated signature's `where` clause. Sync rule:
     llvm_gen.ml computes the byte extent from the protocol's element type
     and fixed count (it has the target layout this pass lacks for an
     unpacked struct), checks the line ownership, and the address. *)
  | Call (name, (r :: rest)) when List.mem name Device_protocol_registry.builtins ->
      (* GitHub issue #1004: generator-private, so from user source the
         name does not exist. *)
      (match Device_protocol_registry.of_loc e.loc with
        | Some _ -> ()
        | None -> raise (TypeError (e.loc, Printf.sprintf
            "Undefined function: %s" name)));
      (* GitHub issue #1557: the generated cache steps need the target's
         DMA cache contract, like dma_prepare_*; refuse them here rather
         than in codegen. The span carries no cache work. *)
      if name <> Device_protocol_registry.span
         && Target_info.dma_cache_contract () = Target_info.Unsupported then
        raise (TypeError (e.loc, Printf.sprintf
          "device protocol '%s' needs DMA cache maintenance, and the \
           selected target has no DMA cache-maintenance contract"
          (Option.value ~default:"?"
             (Device_protocol_registry.name_of_loc e.loc))));
      let rt = infer_expr senv eenv tyenv fenv r in
      (* GitHub issue #779: P_init's own_lines call seeds the line-ownership
         requirement on P_init's region identity and offset. *)
      (match repr rt, Device_protocol_registry.name_of_loc e.loc with
       | TIndexedStruct (_, [ b; o; _ ]), Some proto
         when name = Device_protocol_registry.own_lines ->
           Line_owner.record_seed !active_runtime_bounds_key b o proto e.loc
       | _ -> ());
      (match repr rt with
       | TIndexedStruct (n, _) | TStruct n
         when String.length n > 8 && String.sub n 0 8 = "region__" -> ()
       | _ -> raise (TypeError (r.loc, Printf.sprintf
           "%s expects the protocol's region" name)));
      (match rest with
       | [] when name <> Device_protocol_registry.span
                 && name <> Device_protocol_registry.refresh_at -> TVoid
       | [ index ] when name = Device_protocol_registry.refresh_at ->
           require_usize_index index.loc (infer_expr senv eenv tyenv fenv index);
           TVoid
       | [ first; count ] when name = Device_protocol_registry.span ->
           List.iter (fun (a : Ast.expr) ->
             require_usize_index a.loc (infer_expr senv eenv tyenv fenv a))
             [ first; count ];
           TStruct Dma_fixed_registry.span_type
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s has the wrong number of arguments" name)))
  | Call (name, []) when List.mem name Device_protocol_registry.builtins ->
      (match Device_protocol_registry.of_loc e.loc with
       | Some _ -> raise (TypeError (e.loc, Printf.sprintf "%s expects a region" name))
       | None -> raise (TypeError (e.loc, Printf.sprintf "Undefined function: %s" name)))

  (* GitHub issue #623: a device span binds one submitted range to one
     allocation. Both ends must have a static bound -- a constant k is
     [k, k+1), a refined value its own range -- and the largest offset plus
     the largest length must fit the allocation's byte extent. Sync rule:
     llvm_gen.ml's dma_device_span computes the same address. *)
  | Call (name, [source]) when Io_span.constructor name <> None ->
      let source_ty = infer_expr senv eenv tyenv fenv source in
      (match repr source_ty with
       | TSlice (elem, _, access) when repr elem = TU8 ->
           if name = "io_read_span" && access <> Ast.SliceWritable then
             raise (TypeError (source.loc, "io_read_span needs writable byte storage"))
       | _ -> raise (TypeError (source.loc, name ^ " expects a byte slice")));
      TIndexedStruct (Option.get (Io_span.constructor name), [SConst 0])
  | Call (("io_span_length" | "io_span_end") as name, [span]) ->
      (match repr (infer_expr senv eenv tyenv fenv span) with
       | TIndexedStruct (n, [_]) when Io_span.is_type n -> ()
       | _ -> raise (TypeError (span.loc, name ^ " expects an I/O span")));
      if name = "io_span_end" then TVoid else TUsize
  | Call (("io_readv" | "io_writev") as name, fd :: spans) when spans <> [] ->
      (* GitHub issue #1578: refuse at type check the target codegen
         cannot lower, from the same decision codegen uses. *)
      (match Target_info.check_configured
               (Target_info.io_vector_lowering ~what:name) with
       | Ok () -> ()
       | Error message -> raise (TypeError (e.loc, message)));
      unify_at fd.loc TUsize (infer_expr senv eenv tyenv fenv fd);
      let required = if name = "io_readv" then Io_span.read_type else Io_span.write_type in
      List.iter (fun span ->
        match repr (infer_expr senv eenv tyenv fenv span) with
        | TIndexedStruct (n, [_]) when n = required -> ()
        | _ -> raise (TypeError (span.loc, name ^ " expects " ^ required ^ " arguments"))) spans;
      if !unsafe_depth = 0 then
        raise (TypeError (e.loc, name ^ " crosses the synchronous syscall ABI; use unsafe"));
      note_type_checker_unsafe_use ();
      TUsize
  | Call (name, _) when List.mem name Io_span.names ->
      raise (TypeError (e.loc, "invalid arguments to " ^ name))

  | Call ("dma_device_span", [({ desc = Ast.Var _; _ } as owner);
                               { desc = Ast.Var record; _ };
                               offset_e; length_e]) ->
      (match Dma_fixed_registry.fields_of record,
             Dma_fixed_registry.allocation_of record with
       | Some [(_, (Ast.TypeArray (_, _) as array_ty))], Some _ ->
           let owner_ty = infer_expr senv eenv tyenv fenv owner in
           (match repr owner_ty with
            | TPtr (TStruct token)
              when token = Dma_fixed_registry.device_token record -> ()
            | _ -> raise (TypeError (owner.loc, Printf.sprintf
                "dma_device_span for '%s' requires its device authority token"
                record)));
           let extent = match const_type_size senv array_ty with
             | Some n -> n
             | None -> raise (TypeError (e.loc,
                 "fixed DMA allocation has no known byte extent")) in
           let static_range what (be : Ast.expr) =
             let bt = infer_expr senv eenv tyenv fenv be in
             require_usize_index be.loc bt;
             match fold_at_base TUsize be with
             | Some k -> (k, k + 1)
             | None ->
                 (match repr bt with
                  | TRefinedInt (lo, hi, _) -> (lo, hi)
                  | _ -> raise (TypeError (be.loc, Printf.sprintf
                      "dma_device_span %s needs a static bound: a constant \
                       or a refined {lo..<hi as usize}" what))) in
           let (offset_lo, offset_hi) = static_range "offset" offset_e in
           let (length_lo, length_hi) = static_range "length" length_e in
           if offset_lo < 0 || length_lo < 0 then
             raise (TypeError (e.loc,
               "dma_device_span offset and length must be nonnegative"));
            let largest_end = (offset_hi - 1) + (length_hi - 1) in
            if largest_end <= extent then
              record_size_obligation senv e.loc ~rule:"size-dma-span"
                ~claim:(Printf.sprintf "dma span end %d <= sizeof(%s)"
                          largest_end (size_claim_name array_ty)) array_ty
                (fun size -> Printf.sprintf "(<= %d %s)" largest_end size);
            if largest_end > extent then
             raise (TypeError (e.loc, Printf.sprintf
               "dma_device_span may reach byte %d (offset up to %d, length \
                up to %d) but '%s' is %d bytes"
               largest_end (offset_hi - 1) (length_hi - 1) record extent));
           TStruct Dma_fixed_registry.span_type
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "dma_device_span requires a registered fixed DMA record type, got '%s'"
           record)))
  | Call ("dma_device_span", _) ->
      raise (TypeError (e.loc,
        "dma_device_span expects a device token, a fixed DMA record type, \
         an offset and a length"))
  | Call (("dma_span_address" | "dma_span_length") as operation, [span]) ->
      let span_ty = infer_expr senv eenv tyenv fenv span in
      (match repr span_ty with
       | TStruct name when name = Dma_fixed_registry.span_type || Io_span.is_type name -> ()
       | _ -> raise (TypeError (span.loc, Printf.sprintf
           "%s expects a %s" operation Dma_fixed_registry.span_type)));
      if operation = "dma_span_address" then begin
        if !unsafe_depth = 0 then
          raise (TypeError (e.loc,
            "dma_span_address exports a raw bus address; use unsafe at the device descriptor boundary"));
        note_type_checker_unsafe_use ()
      end;
      TUsize
  | Call (("dma_span_address" | "dma_span_length") as operation, _) ->
      raise (TypeError (e.loc, Printf.sprintf
        "%s expects one %s" operation Dma_fixed_registry.span_type))

  | Call (("dma_begin_rx" | "dma_finish_owned_rx"
          | "dma_begin_tx" | "dma_finish_owned_tx") as operation,
          [({ desc = Ast.Var _; _ } as owner); { desc = Ast.Var record; _ }]) ->
      let begins = operation = "dma_begin_rx" || operation = "dma_begin_tx" in
      let finishes = not begins in
      let direction =
        if operation = "dma_begin_rx" || operation = "dma_finish_owned_rx"
        then Dma_fixed_registry.Receive else Dma_fixed_registry.Transmit in
      let source_token, destination_token =
        if begins then
          (Dma_fixed_registry.cpu_token record,
           Dma_fixed_registry.device_token record)
        else
          (Dma_fixed_registry.device_token record,
           Dma_fixed_registry.cpu_token record) in
      (match Dma_fixed_registry.fields_of record,
             Dma_fixed_registry.allocation_of record with
       | Some [(_, (Ast.TypeArray (_, _) as array_ty))], Some global ->
           let owner_ty = infer_expr senv eenv tyenv fenv owner in
           (match repr owner_ty with
            | TPtr (TStruct token) when token = source_token -> ()
            | _ -> raise (TypeError (owner.loc, Printf.sprintf
                "%s for '%s' requires its %s authority token"
                operation record
                (if begins then "CPU" else "device"))));
           let size = match const_type_size senv array_ty with
             | Some n -> n
             | None -> raise (TypeError (e.loc,
                 "fixed DMA allocation has no known byte extent")) in
           (match Target_info.dma_cache_contract () with
            | Target_info.Cache_line line ->
                let alignment = Option.value
                  (StringMap.find_opt global !global_align_bytes_baseline)
                  ~default:1 in
                if alignment mod line <> 0 || size mod line <> 0 then
                  raise (TypeError (e.loc, Printf.sprintf
                    "fixed DMA allocation '%s' must have cache-line-aligned storage and extent"
                    global))
            | Target_info.Coherent -> ()
            | Target_info.Unsupported -> raise (TypeError (e.loc,
                "fixed DMA ownership operations are unavailable on this target")));
           (* GitHub issue #716: returning device ownership asserts an
              observed completion or a confirmed reset. Only the record's
              declaring file -- its mint file -- may make that assertion,
              so the trusted code is the file, not each call site. *)
           (match Hashtbl.find_opt Dma_fixed_registry.directions record with
            | None -> Hashtbl.replace Dma_fixed_registry.directions record
                        (direction, e.loc)
            | Some (seen, _) when seen = direction -> ()
            | Some (_, first) ->
                let name = function
                  | Dma_fixed_registry.Receive -> "receive"
                  | Dma_fixed_registry.Transmit -> "transmit" in
                raise (TypeError (e.loc, Printf.sprintf
                  "fixed DMA record '%s' is used for %s here but for %s at \
                   %s:%d; a record has one direction, because only a \
                   receive finish invalidates the CPU's cached lines"
                  record (name direction)
                  (name (if direction = Dma_fixed_registry.Receive
                         then Dma_fixed_registry.Transmit
                         else Dma_fixed_registry.Receive))
                  (Ast.source_file_of_loc first) first.Lexing.pos_lnum)));
           if finishes then begin
             match Dma_fixed_registry.decl_file_of record with
             | Some file when file = Ast.source_file_of_loc e.loc -> ()
             | Some file -> raise (TypeError (e.loc, Printf.sprintf
                 "%s for '%s' may only be called in its \
                  declaring file '%s', which observes completion or \
                  confirms reset; call that file's settle function"
                 operation record file))
             | None -> raise (TypeError (e.loc, Printf.sprintf
                 "fixed DMA record '%s' has no declaring file" record))
           end;
           TPtr (TStruct destination_token)
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s requires a registered fixed DMA record type, got '%s'"
           operation record)))
  | Call (("dma_begin_rx" | "dma_finish_owned_rx"
          | "dma_begin_tx" | "dma_finish_owned_tx") as operation, _) ->
      raise (TypeError (e.loc, Printf.sprintf
        "%s expects an authority token and a fixed DMA record type"
        operation))

  | Call (("dma_prepare_tx" | "dma_prepare_rx" | "dma_finish_rx") as fname, args) ->
      let required_alignment =
        match Target_info.dma_cache_contract () with
        | Target_info.Cache_line n -> Some n
        | Target_info.Coherent -> None
        | Target_info.Unsupported ->
            raise (TypeError (e.loc,
              Printf.sprintf
                "%s is unavailable because the selected target has no DMA cache-maintenance contract"
                fname))
      in
      (match args with
       | [ptr; len] ->
           let pt = infer_expr senv eenv tyenv fenv ptr in
           (match fname, repr pt with
            (* GitHub issue #102 Stage 2 and #171 Stage 1:
               dma_prepare_rx/dma_finish_rx are
               cache-line INVALIDATE operations -- an unaligned range can
               silently discard live neighboring data (the real HardFault
               examples/common_stm32/sdmmc.tkb's own comment documents),
               so require a pointer proven aligned to the selected target's
               DMA cache line, closing
               the gap that file's disk_read_bounce bounce buffer used to
               work around. dma_prepare_tx is a CLEAN (writeback), which
               cannot lose data even when its rounding spills into an
               unrelated live cache line (same file's comment) -- stays
               accepting any raw pointer, unaffected. *)
            | ("dma_prepare_rx" | "dma_finish_rx"),
              (TPtr elem | TAlignedPtr (_, elem)) ->
                Option.iter (fun n ->
                  unify_at ptr.loc pt (TAlignedPtr (n, elem)))
                  required_alignment
            | ("dma_prepare_rx" | "dma_finish_rx"), _ ->
                raise (TypeError (ptr.loc, Printf.sprintf
                  "%s expects a raw pointer as its first argument" fname))
            | _, (TPtr _ | TAlignedPtr _) -> ()
            | _, _ -> raise (TypeError (ptr.loc, Printf.sprintf
                "%s expects a raw pointer as its first argument" fname)));
           let length_contract = match fname, required_alignment with
             | ("dma_prepare_rx" | "dma_finish_rx"), Some n ->
                 TMultiple (n, TUsize)
             | _ -> TUsize in
           ignore (check_expr senv eenv tyenv fenv len length_contract);
           (* A bare fixed array still has an allocation extent before it
              decays to a pointer. Check a statically known RX maintenance
              length against that extent; the pointer/length contract alone
              proves alignment and divisibility, not containment. Aliases
              need separate provenance tracking and remain outside this
              direct-place check. *)
           (match fname, ptr.desc with
            | ("dma_prepare_rx" | "dma_finish_rx"), Ast.Var name ->
                (match repr (lookup ptr.loc name tyenv),
                       static_slice_bound senv len with
                 | TArray (elem, count), Some bytes ->
                      (match const_type_size senv (to_ast elem) with
                       | Some elem_bytes when bytes <= count * elem_bytes ->
                           let array_ty = Ast.TypeArray (to_ast elem, count) in
                           record_size_obligation senv len.loc ~rule:"size-dma-range"
                             ~claim:(Printf.sprintf "%s range %d <= sizeof(%s)"
                                       fname bytes (size_claim_name array_ty)) array_ty
                             (fun size -> Printf.sprintf "(<= %d %s)" bytes size)
                       | Some elem_bytes when bytes > count * elem_bytes ->
                          raise (TypeError (len.loc, Printf.sprintf
                            "%s range of %d bytes exceeds fixed allocation '%s' (%d bytes)"
                            fname bytes name (count * elem_bytes)))
                      | _ -> ())
                 | _ -> ())
            | _ -> ());
           TVoid
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects two arguments: %s(ptr, len)" fname fname)))

  | Call ("guarded_ref", args) ->
      let fe = open_guarded_ref senv eenv tyenv fenv e args in
      let t = Fun.protect ~finally:(fun () -> guarded_ref_permit := None)
          (fun () -> infer_expr senv eenv tyenv fenv fe) in
      if not (List.memq e !guarded_ref_bases) then
        require_guarded_ref_scalar eenv e t;
      t
  | Call ("stopped_read" as fname, args) ->
      (* GitHub issue #1159 rule 1: a stopped-world read of any CPU's
         per_cpu element. The authority is a `borrow MachineStopped`
         parameter, which the body cannot consume, so the world stays
         stopped for the read; the result is a copy of a scalar, so the
         read cannot be written through. *)
      (match args with
       | [ { desc = Var authority; loc = aloc }; place ] ->
           if not (StringSet.mem authority !active_stop_borrows) then
             raise (TypeError (aloc, Printf.sprintf
               "%s: '%s' is not a parameter of type `borrow %s[...]`; only a \
                borrowed stop authority keeps every other CPU stopped for \
                the whole read" fname authority stop_authority_name));
           (match repr (infer_expr senv eenv tyenv fenv
                          (List.hd args)) with
            | TStruct n | TIndexedStruct (n, _) when n = stop_authority_name -> ()
            | t -> raise (TypeError (aloc, Printf.sprintf
                "%s: '%s' here is %s, not the borrowed %s parameter"
                fname authority (Types.to_string t) stop_authority_name)));
           let rec root (p : Ast.expr) = match p.desc with
             | FieldGet (b, _) -> root b
             | Index ({ desc = Var g; _ }, idx)
               when Hashtbl.mem Per_cpu_registry.globals g -> Some idx
             | Index (b, _) -> root b
             | _ -> None in
           (match root place with
            | Some idx ->
                Hashtbl.replace stopped_read_indices
                  (Per_cpu_registry.loc_key idx.loc) ()
            | None ->
                raise (TypeError (place.loc, Printf.sprintf
                  "%s reads `store[i]` or a field path below it, with store \
                   a per_cpu global" fname)));
           let t = infer_expr senv eenv tyenv fenv place in
           let is_enum n = StringMap.mem n eenv in
           (match repr t, non_scalar_kind ~is_enum t with
            | (TRef _ | TRefMut _), _ | _, Some _ ->
                raise (TypeError (place.loc, Printf.sprintf
                  "%s copies a scalar or enum out of the element; this \
                   place is %s, read a scalar field below it"
                  fname (Types.to_string t)))
            | _ -> ());
           t
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects a bare stop authority and a place: \
            %s(stopped, store[i].field)" fname fname)))

  | Call ("stopped_store" as fname, args) ->
      (match args with
       | [ ({ desc = Var authority; loc = aloc } as auth); place; value ] ->
           let parameter = match !active_local_bindings with
             | Some bindings ->
                 (match Local_bindings.id_for_expr bindings auth with
                  | Some id -> IntSet.mem id !active_parameter_bindings
                  | None -> false)
             | None -> false in
           if not parameter || not (StringSet.mem authority !active_stop_borrows) then
             raise (TypeError (aloc,
               "stopped_store requires the bare borrowed MachineStopped parameter, not a local, alias or other authority"));
           (match repr (infer_expr senv eenv tyenv fenv auth) with
            | TStruct n | TIndexedStruct (n, _) when n = stop_authority_name -> ()
            | _ -> raise (TypeError (aloc,
                "stopped_store requires the borrowed complete MachineStopped authority")));
           let rec root (p : Ast.expr) = match p.desc with
             | FieldGet (b, _) -> root b
             | Index (({ desc = Var g; _ } as global), idx)
               when Hashtbl.mem Per_cpu_registry.globals g -> Some (global, g, idx)
             | Index (b, _) -> root b
             | _ -> None in
           let global, g, idx = match root place with
             | Some r -> r
             | None -> raise (TypeError (place.loc,
                 "stopped_store destination must be an inline scalar field of a real per_cpu global")) in
           (match StringMap.find_opt g tyenv,
                  StringMap.find_opt g !active_stopped_globals with
            | Some entry, Some original when entry == original ->
                (match entry with
                 | t, true ->
                     (match repr t with
                      | TArray (element, _) ->
                          (match repr element with
                           | TStruct n when Per_cpu_registry.is_store n
                               && Hashtbl.find Per_cpu_registry.globals g = n -> ()
                           | _ -> raise (TypeError (global.loc,
                               "stopped_store requires real per_cpu global storage")))
                      | _ -> raise (TypeError (global.loc,
                          "stopped_store requires real per_cpu global storage")))
                 | _, false -> raise (TypeError (global.loc,
                     "stopped_store requires a mutable global binding")))
            | _ -> raise (TypeError (global.loc,
                "stopped_store requires the actual per_cpu global, not a local shadow or alias")));
           let key = Per_cpu_registry.loc_key idx.loc in
           let previous = Hashtbl.mem stopped_read_indices key in
           Hashtbl.replace stopped_read_indices key ();
           Fun.protect ~finally:(fun () ->
             if not previous then Hashtbl.remove stopped_read_indices key)
             (fun () ->
               (* Only by-value struct/array subplaces: never follow a pointer,
                  reference or slice stored inside a per-CPU record. *)
               let rec inline (p : Ast.expr) = match p.desc with
                 | FieldGet (b, _) ->
                     inline b;
                     (match repr (infer_expr senv eenv tyenv fenv b) with
                      | TStruct _ | TIndexedStruct _ -> ()
                      | _ -> raise (TypeError (b.loc,
                          "stopped_store follows inline struct/array fields only")))
                 | Index ({ desc = Var name; _ }, _) when name = g -> ()
                 | Index (b, _) ->
                     inline b;
                     (match repr (place_undecayed_type senv eenv tyenv fenv b) with
                      | TArray _ -> ()
                      | _ -> raise (TypeError (b.loc,
                          "stopped_store follows inline struct/array fields only")))
                 | _ -> raise (TypeError (p.loc,
                     "stopped_store destination must be an inline scalar field")) in
               inline place;
               let leaf = infer_expr senv eenv tyenv fenv place in
               let rec scalar t = match repr t with
                 | TBool | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64
                 | TU16Be | TU32Be | TIsize | TUsize -> true
                 | TRefinedInt (_, _, t) | TMultiple (_, t) | TSingleton (t, _)
                 | TIo t -> scalar t
                 | TStruct n -> StringMap.mem n eenv
                 | _ -> false in
               if not (scalar leaf) then raise (TypeError (place.loc,
                 "stopped_store writes a scalar or enum leaf only; no aggregate, pointer, reference or authority"));
               infer_expr senv eenv tyenv fenv { e with desc = Assign (place, value) })
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects a bare borrowed stop, an inline place, and a value" fname)))

  | Call ("src_loc" as fname, args) ->
      (* GitHub issue #1024: the call site's own location, explicit at the
         call site; no hidden argument reaches a callee. *)
      if args <> [] then
        raise (TypeError (e.loc, Printf.sprintf
          "%s expects no arguments: %s()" fname fname));
      if Src_loc.pack e.loc = None then
        raise (TypeError (e.loc, Printf.sprintf
          "src_loc(): line %d or file index %d does not fit a SrcLoc \
           (at most %d lines, %d files)"
          e.loc.pos_lnum (Src_loc.index_of e.loc.pos_fname)
          Src_loc.max_line (Src_loc.max_file + 1)));
      TSrcLoc

  | Call ("i32_min" as fname, args) ->
      if args <> [] then
        raise (TypeError (e.loc, Printf.sprintf
          "%s expects no arguments: builtin::%s()" fname fname));
      let value = -2147483648 in
      TRefinedInt (value, value + 1, TI32)

  | Call ("wrapping_mul_u32" as fname, args) ->
      (match args with
       | [left; right] ->
           let lt = infer_expr senv eenv tyenv fenv left in
           let rt = infer_expr senv eenv tyenv fenv right in
           unify_at left.loc lt TU32;
           unify_at right.loc rt TU32;
           TU32
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects two arguments: builtin::%s(left, right)" fname fname)))

  | Call (("checked_add_usize" | "checked_mul_usize") as fname, args) ->
      (match Hashtbl.find_opt variant_defs "CheckedUsize" with
       | Some cases ->
           let value_ok = match List.assoc_opt "Value" cases with
             | Some (Some Ast.TypeUsize) -> true
             | _ -> false
           in
           let overflow_ok = match List.assoc_opt "Overflow" cases with
             | Some None -> true
             | _ -> false
           in
           if List.length cases <> 2 || not value_ok || not overflow_ok then
             raise (TypeError (e.loc,
               "checked usize builtins require `variant CheckedUsize { Value(usize); Overflow; }`"))
       | None ->
           raise (TypeError (e.loc,
             "checked usize builtins require `variant CheckedUsize { Value(usize); Overflow; }`")));
      (match args with
       | [left; right] ->
           let lt = infer_expr senv eenv tyenv fenv left in
           let rt = infer_expr senv eenv tyenv fenv right in
           unify_at left.loc lt TUsize;
           unify_at right.loc rt TUsize;
           TVariant ("CheckedUsize", [], [])
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects two usize arguments: %s(left, right)" fname fname)))

  | Call ("slice_copy", args) ->
      (* Builtin (reserved name, see check_reserved_fn): copies
         min(dst.len, src.len) elements FORWARD from src to dst and returns
         the count as usize. Total function -- no trap, no check; a length
         mismatch shows up in the return value, never as a runtime error.
         The forward loop makes overlapping ranges safe when dst does not
         lead src (same guarantee bytes_copy's callers already rely on,
         e.g. the payload shift in tcp_echo -- see CLAUDE.md). The compiler
         emits the loop itself, so no takibi-level index proof is needed:
         this is how variable-length buffer code stays inside the
         non-relational interval world. *)
      (match args with
       | [d; s] ->
           mark_guarded_slice_arg d; mark_guarded_slice_arg s;
           check_guarded_slice_alias e.loc [ (d, true); (s, false) ];
           let dt = infer_expr senv eenv tyenv fenv d in
           let st = infer_expr senv eenv tyenv fenv s in
           let ev = fresh () in
           unify_at d.loc dt (TSlice (ev, 0, Ast.SliceWritable));
           unify_at s.loc st (TSlice (ev, 0, Ast.SliceReadonly));
           reject_bulk_access senv e.loc ev;
           TUsize
       | _ -> raise (TypeError (e.loc,
           "slice_copy expects 2 arguments: slice_copy(dst, src)")))

  | Call (("zero_fill" | "assume_init") as fname, args) ->
      (* GitHub issue #203: `zero_fill(dst)` stores zero over every byte of
         a writable slice or of a pointer's pointee, padding included;
         `assume_init(dst)` emits nothing and only asserts, inside unsafe,
         that the bytes were written by means the checker cannot see. Both
         make the place initialized for check_init_flow. *)
      (match args with
       | [d] ->
           if fname = "assume_init" && !unsafe_depth = 0 then
             raise (TypeError (e.loc,
               "assume_init asserts that bytes are initialized with no \
                evidence the checker can see; write it inside `unsafe { ... }`"));
           let dt = infer_expr senv eenv tyenv fenv d in
           (match fname, repr dt with
            | "zero_fill", (TSlice (p, _, _) | TPtr p | TAlignedPtr (_, p) | TRefMut p) ->
                reject_bulk_access senv d.loc p
            | _ -> ());
           (* GitHub issue #794: zeroes must be a valid pattern of the
              target; there is no `unsafe` escape -- initialize by type. *)
           (match fname, repr dt with
            | "zero_fill", (TSlice (p, _, _) | TPtr p | TRefMut p)
              when (match repr p with TVar _ -> false | _ -> true) ->
                (match zero_invalid_reason senv eenv [] (to_ast p) with
                 | Some why ->
                     raise (TypeError (d.loc, Printf.sprintf
                       "zero_fill would store all-zero bytes into %s, whose \
                        type makes a claim zero breaks (%s); initialize it \
                        with a value of its type instead (GitHub issue #794)"
                       (to_string dt) why))
                 | None -> ())
            | _ -> ());
           (match repr dt with
            | TSlice (_, _, Ast.SliceWritable) | TPtr _ | TRefMut _ -> ()
            | TSlice _ -> raise (TypeError (d.loc, Printf.sprintf
                "%s needs a writable slice, not a read-only one" fname))
            | TVar _ ->
                unify_at d.loc dt (TSlice (fresh (), 0, Ast.SliceWritable))
            | _ -> raise (TypeError (d.loc, Printf.sprintf
                "%s expects a writable slice or a pointer (e.g. `%s(&v)` or \
                 `%s(buf as []u8)`)" fname fname fname)));
           TVoid
       | _ -> raise (TypeError (e.loc, Printf.sprintf
           "%s expects 1 argument" fname)))

  | Call ("slice_eq", args) ->
      (* Builtin: true iff the lengths are equal AND all elements match.
         Total function -- length mismatch is false, not an error. *)
      (match args with
       | [a; b] ->
           mark_guarded_slice_arg a; mark_guarded_slice_arg b;
           let at = infer_expr senv eenv tyenv fenv a in
           let bt = infer_expr senv eenv tyenv fenv b in
           let ev = fresh () in
           unify_at a.loc at (TSlice (ev, 0, Ast.SliceReadonly));
           unify_at b.loc bt (TSlice (ev, 0, Ast.SliceReadonly));
           reject_bulk_access senv e.loc ev;
           TBool
       | _ -> raise (TypeError (e.loc,
           "slice_eq expects 2 arguments: slice_eq(a, b)")))

  | Call (("min" | "max") as fname, args) ->
      (* Builtins (P4c-2): min(a,b)/max(a,b) on i32. Purely interval-domain
         range propagation -- no relational reasoning. This is the tool for
         clamping a wire-derived value against a compile-time buffer
         capacity: `min(ihl, 20)` is provably <= 20 no matter what ihl
         turns out to be at runtime, closing a gap a plain runtime bounds
         check used to be the only answer for (see CLAUDE.md's P4c
         section). Sync rule: llvm_gen.ml's Call case must compute the
         identical range.

         Each bound is derived independently, and each needs a DIFFERENT
         amount of information -- this asymmetry is the actual content of
         the rule, not a simplification:
           min(a,b) <= a and <= b ALWAYS (definition of min), so if EITHER
             operand's upper bound is known, that alone bounds the
             result's upper side -- the OTHER operand may be totally
             unconstrained. But min(a,b) could equal WHICHEVER operand is
             smaller, so a LOWER bound requires BOTH operands' lower
             bounds to be known (an unconstrained operand could always be
             the one that's smaller, dragging the result down with it).
           max is the mirror image: a lower bound needs only one operand
             known (`max(tcp_len, 0)` proves >= 0 even though tcp_len
             itself is a bare, unconstrained i32 parameter); an upper
             bound needs both.
         "Unknown" is represented with a wide sentinel range rather than
         a genuine option type, so the result is always a plain
         TRefinedInt: a subslice/index proof against any REAL buffer
         capacity will correctly fail to close against a sentinel bound
         (never falsely succeed), so this is a representational
         convenience, not a soundness-relevant choice. *)
      (match args with
       | [a; b] ->
           let at = infer_expr senv eenv tyenv fenv a in
           let bt = infer_expr senv eenv tyenv fenv b in
           if contains_view_ty at || contains_view_ty bt then
             raise (TypeError (e.loc,
               "erased views cannot be operands of runtime min/max"));
           (* Both arguments must agree on a base type, same as any other
              binary numeric operation (Add/Sub/etc.) -- previously
              hardcoded TI32 for both, independently, which meant
              min/max simply could not be used on u32/u64/usize-typed
              values at all. Unifying them against EACH OTHER instead
              (and tagging the result TRefinedInt with that base) is what
              lets `min(some_u64_val, 20)` type-check and stay refined. *)
           let base_raw = canon_ty at in
           unify_at e.loc base_raw (canon_ty bt);
           (* repr again AFTER unify_at: unify_at may have just resolved
              base_raw in place (e.g. a or b was a fresh, not-yet-bound
              IntLit type variable) -- base must be the FULLY resolved
              type before is_unsigned_ty inspects its concrete shape below,
              or an unresolved TVar would silently (and wrongly) read as
              "not unsigned" regardless of what it actually resolves to
              (found via a real regression: min/max on two u64 arguments
              raised a spurious "cannot unify" error because the sentinel
              range's negative lower bound doesn't fit an unsigned
              destination -- see sentinel_lo below). *)
           let base = repr base_raw in
           let range_of (ae : Ast.expr) (aty : ty) =
             (* #961: at the result's base, so max(x, 0xFFFFFFFFFFFFFFFF)
                on u64 is not {..} below x's range. *)
             match bound_at_base base ae with
             | Some k -> Some (k, k + 1)
             | None -> (match repr aty with TRefinedInt (x, y, _) -> Some (x, y) | _ -> None)
           in
           let ra = range_of a at and rb = range_of b bt in
           (* refined-range rules begin (#935): a result range here is built
              only through refined_or_base; scripts/check_refined_range_constructor.py *)
           (* GitHub issue #984: the range is a derived range like any
              arithmetic rule's, so z3 re-checks it at the machine width
              (#952): a literal operand is its value at the base, a refined
              one its range, anything else any value of the base. *)
           (match min_max_range fname base ra rb with
            | Some (lo, hi) ->
                let operand (ae : Ast.expr) r = match bound_at_base base ae, r with
                  | Some _, _ -> Range_obligation.Const ae
                  | None, Some (x, y) -> Range_obligation.Range (x, y)
                  | None, None -> Range_obligation.Any in
                let rule = if fname = "min" then Range_obligation.Min
                  else Range_obligation.Max in
                refined_or_base ~ob:(e.loc, rule, operand a ra, Some (operand b rb))
                  base (Some lo) (Some hi)
            | None -> base)
           (* refined-range rules end *)
       | _ -> raise (TypeError (e.loc,
           Printf.sprintf "%s expects 2 arguments: %s(a, b)" fname fname)))

  | Call (fname, args) ->
      check_private_function_access e.loc fname;
      let direct = StringMap.find_opt fname fenv in
      let ft_opt = match direct with
        | Some [(target, ft)] ->
            record_call_target e.loc fname target;
            Some (instantiate_static_params ft)
        | Some candidates ->
            let candidates = List.map (fun (target, ft) ->
              (target, instantiate_static_params ft)) candidates in
            let arg_tys = List.map (infer_expr senv eenv tyenv fenv) args in
            (* GitHub issue #672: an indexed type is chosen by its name; its
               static indices are fresh per candidate and are settled by the
               unification that follows, not compared here. *)
            let rec same_shape actual expected =
              match strip_singleton actual, strip_singleton expected with
              | TIndexedStruct (a, _), TIndexedStruct (b, _) -> a = b
              | TView (a, _), TView (b, _) -> a = b
              | TVariant (a, _, _), TVariant (b, _, _) -> a = b
              | TPtr a, TPtr b -> same_shape a b
              | TFun _, TFun _ -> to_ast actual = to_ast expected
              | a, b -> a = b
            in
            let matches ~loose (_, ft) = match repr ft with
              | TFun (ps, _, _, _) when List.length ps = List.length arg_tys ->
                  List.for_all2 (fun at pt ->
                    match repr at with
                    | TVar { contents = Unbound _ } -> loose
                    | TRefinedInt (_, _, base) -> repr base = repr pt
                    | actual -> same_shape actual (repr pt)
                  ) arg_tys ps
              | _ -> false
            in
            (* An argument whose type is not yet determined (an integer
               literal) does not decide the overload; when the others decide
               it alone, that candidate is taken (#672: region_split(r, 3)). *)
            let chosen = match List.filter (matches ~loose:false) candidates with
              | [] when List.exists (fun t -> match repr t with
                    | TVar { contents = Unbound _ } -> true | _ -> false) arg_tys
                    && List.exists (fun t -> match repr t with
                    | TVar { contents = Unbound _ } -> false | _ -> true) arg_tys ->
                  (match List.filter (matches ~loose:true) candidates with
                   | [ one ] -> [ one ]
                   | _ -> [])
              | found -> found in
            (match chosen with
             | [(target, ft)] ->
                 record_call_target e.loc fname target;
                 Some ft
             | [] ->
                 let unresolved = List.exists (fun t -> match repr t with
                   | TVar { contents = Unbound _ } -> true | _ -> false) arg_tys in
                 let why = if unresolved then
                   "argument type is not determined; add an explicit type annotation or 'as' cast"
                 else "no overload has exactly matching parameter types" in
                 raise (TypeError (e.loc, Printf.sprintf "cannot resolve overload '%s': %s" fname why))
             | _ -> raise (TypeError (e.loc, Printf.sprintf "ambiguous overload call '%s'" fname)))
        | None ->
            match StringMap.find_opt fname tyenv with
            | Some (t, _) -> Some t
            | None -> None
      in
      (match ft_opt with
       | None ->
           raise (TypeError (e.loc,
             Printf.sprintf "Undefined function: %s" fname))
       | Some ft ->
           let (param_tys, ret_ty, call_effects, effect_origin) = match repr ft with
             | TFun (ps, r, effects, origin) -> (ps, r, effects, origin)
             | _ ->
                 raise (TypeError (e.loc,
                   Printf.sprintf "'%s' is not a function or function pointer" fname))
           in
           if not (StringMap.mem (loc_key e.loc) !resolved_call_targets) then begin
             resolved_indirect_call_effects := StringMap.add
               (loc_key e.loc) call_effects !resolved_indirect_call_effects;
             match call_effects, effect_origin with
             | Some _, Some target ->
                 resolved_indirect_effect_targets := StringMap.add
                   (loc_key e.loc) target !resolved_indirect_effect_targets
             | _ -> ()
           end;
           if List.length args <> List.length param_tys then
             raise (TypeError (e.loc,
               Printf.sprintf "%s expects %d argument(s), got %d"
                 fname (List.length param_tys) (List.length args)));
           let target = Option.value
             (StringMap.find_opt (loc_key e.loc) !resolved_call_targets)
             ~default:fname in
           (* GitHub issue #779: a call that can carry a region on to a
              device protocol's P_init (Line_owner.solve). *)
           (match direct with
            | Some candidates ->
                (match List.assoc_opt target candidates with
                 | Some formal ->
                     Line_owner.record_call ~caller:!active_runtime_bounds_key
                       ~callee:target e.loc ~formal ~actual:ft
                 | None -> ())
            | None -> ());
           let modes = Option.value
             (StringMap.find_opt target !function_param_modes)
             ~default:(List.map (fun _ -> None) param_tys) in
           (* #1159 (2): guarded slices only into borrowed parameters. *)
           let borrowed = List.filter_map (fun ((arg : Ast.expr), mode) ->
             match mode with
             | Some (Ast.TypeBorrow t) ->
                 (match arg.desc with
                  | Ast.FieldGet (base, field) when Init_state.has_owner_prefixes () ->
                      let container = infer_expr senv eenv tyenv fenv base in
                      (match struct_instance (repr container) with
                       | Some (name, _) when is_owner_prefix_field name field ->
                           raise (TypeError (arg.loc,
                             "consume the owner prefix packet before borrowing its stored owner"))
                       | _ -> ())
                  | _ -> ());
                 mark_guarded_slice_arg arg;
                 Some (arg, (match t with
                   | Ast.TypeSlice (_, _, Ast.SliceReadonly) -> false
                   | _ -> true))
             | Some (Ast.TypeBorrowMut _) -> mark_guarded_slice_arg arg; Some (arg, true)
             | _ -> None) (List.combine args modes) in
           check_guarded_slice_alias e.loc borrowed;
           let mutable_places = List.filter_map (fun ((arg : Ast.expr), mode) ->
             match mode, arg.desc with
             | Some (Ast.TypeBorrowMut _), Ast.Var name -> Some (name, arg.loc)
             | Some (Ast.TypeBorrowMut _), _ ->
                 raise (TypeError (arg.loc,
                   "borrow mut requires a bare mutable local or parameter; temporaries and projections have no scoped owner place"))
             | _ -> None
           ) (List.combine args modes) in
           List.iter (fun (name, loc) ->
             let (_, is_mutable) = lookup_binding loc name tyenv in
             if not is_mutable then
               raise (TypeError (loc, Printf.sprintf
                 "cannot mutably borrow immutable value '%s'; bind it with `let mut` or `Case(mut %s)`"
                 name name));
             if StringSet.mem name !active_readonly_borrows then
               raise (TypeError (loc, Printf.sprintf
                 "cannot mutably borrow shared-borrow parameter '%s'; declare the parameter `borrow mut` to forward mutable access"
                 name));
             let uses = List.fold_left (fun count arg ->
               count + count_var_occurrences name arg) 0 args in
             if uses > 1 then
               raise (TypeError (loc, Printf.sprintf
                 "mutable borrow of '%s' overlaps another argument in the same call"
                 name))
           ) mutable_places;
           (* GitHub issue #323: routed through check_expr, which now
              covers everything this hand-written loop used to do itself
              (the AddrOf-vs-TRef/TRefMut dispatch, existential-argument
              opening, adapt_actual_to_expected, unify_at,
              check_expected_type_value, check_io_ptr_literal_needs_unsafe
              -- see check_expr's own cases and its header comment).

              One case is deliberately bypassed: a bare `{ ... }`
              struct-literal argument. check_expr's own StructLit cases
              would make this type-check where it previously always raised
              "struct literal requires a type annotation" (call arguments
              never routed through check_expr's StructLit handling before,
              unlike Let initializers and nested struct-literal fields,
              which already allowed it) -- but llvm_gen.ml's codegen has no
              support for a StructLit as a general call-argument
              expression (its own gen_expr raises "BUG: StructLit must be
              handled in gen_stmt / gen_global, not gen_expr" for it,
              caught by this issue's own new regression test). Accepting
              it here would trade a clean, expected TypeError for an
              internal-error codegen crash, so this keeps the exact
              pre-#323 rejection for this one shape instead. *)
           let arg_tys = List.map2 (fun (arg : Ast.expr) pt ->
             match arg.desc with
             | StructLit _ -> infer_expr senv eenv tyenv fenv arg
             | _ -> check_expr senv eenv tyenv fenv arg pt
           ) args param_tys in
           (match Hashtbl.find_opt function_where target with
            | None -> ()
            | Some (cmps, template) ->
                (match repr (instantiate_static_params template) with
                 | TFun (wps, wrt, _, _) ->
                     let rec split = function
                       | [ last ] -> ([], last)
                       | p :: rest -> let (ps, l) = split rest in (p :: ps, l)
                       | [] -> assert false in
                     let (wps, phantom) = split wps in
                     List.iter2 (fun a b -> unify_at e.loc a b) wps param_tys;
                     unify_at e.loc wrt ret_ty;
                     let bounds = Hashtbl.create 4 in
                     let names = Hashtbl.create 4 in
                     List.iter2 (fun pt (arg : Ast.expr) ->
                       match repr pt, arg.desc with
                       | TSingleton (_, s), Var n ->
                           (match static_atom_key s with
                            | Some k -> Hashtbl.replace names k ("'" ^ n ^ "'")
                            | None -> ())
                       | _ -> ()) param_tys args;
                     List.iter2 (fun pt at ->
                       match repr pt, strip_singleton at with
                       | TSingleton (_, s), TRefinedInt (lo, hi, _) ->
                           (match static_atom_key s with
                            | Some k -> Hashtbl.replace bounds k (lo, hi - 1)
                            | None -> ())
                       | TSingleton (_, s), _ ->
                           (match static_repr s with
                            | SConst n ->
                                (match static_atom_key s with
                                 | Some k -> Hashtbl.replace bounds k (n, n)
                                 | None -> ())
                            | _ -> ())
                       | _ -> ()) param_tys arg_tys;
                     let relations = List.fold_left2 (fun graph pt arg ->
                       match repr pt with
                       | TSingleton (_, term) ->
                           bounds_link graph term (bounds_expr_node tyenv arg)
                       | TIndexedStruct (name, [_; _; count])
                         when is_bounds_region name ->
                           let count_node = match !active_local_bindings with
                             | Some bindings -> Runtime_bounds.local bindings arg Runtime_bounds.Count
                             | None -> None in
                           bounds_link graph count count_node
                       | _ -> graph) !runtime_bounds param_tys args in
                     (match repr phantom with
                      | TView (_, terms) ->
                          let rec pairs cs ts = match cs, ts with
                            | c :: cs, a :: b :: ts ->
                                let defer diagnostic =
                                  !active_runtime_bounds_key <> "" &&
                                  StringMap.find_opt (loc_key e.loc) !resolved_call_targets = Some target &&
                                  defer_affine_call_where e param_tys args c a b diagnostic in
                                check_where_clause ~defer e.loc fname bounds names relations c a b;
                                pairs cs ts
                            | _ -> () in
                          pairs cmps terms
                      | _ -> ())
                 | _ -> ()));
           ret_ty)
  | Assign (lhs, rhs) ->
      (* GitHub issue #184: relocated verbatim from the 4 old dedicated
         `infer_stmt` cases (Assign/AssignDeref/AssignIndex/AssignField),
         dispatched on the unified expr's LHS shape instead of 4 separate
         AST constructors -- same logic, same error messages, just now
         reached from infer_expr instead of infer_stmt (using the whole
         Assign expr's own `e.loc` wherever the old code used the
         enclosing statement's `s.loc`). Always returns TVoid: assignment
         is not itself a readable value in this language (see Ast.Assign's
         own comment for why). *)
      if guarded_ref_rooted lhs then mark_guarded_ref_bases lhs;
      (match lhs.desc with
       | Call ("guarded_ref", args) ->
           (* GitHub issue #1159: `guarded_ref(g, r.f) = v` stores to r.f
              with the permit open for that one field check. *)
           let fe = open_guarded_ref senv eenv tyenv fenv lhs args in
           Fun.protect ~finally:(fun () -> guarded_ref_permit := None)
             (fun () -> infer_expr senv eenv tyenv fenv
                 { e with desc = Assign (fe, rhs) })
       | Var name ->
           check_private_global_access lhs.loc name;
           invalidate_place_projections name;
           if StringSet.mem name !active_readonly_borrows then
             raise (TypeError (e.loc, Printf.sprintf
               "cannot assign to borrowed value '%s'; use `borrow mut` for scoped mutation"
               name));
           let (vty, is_mut) = lookup_binding e.loc name tyenv in
           reject_no_copy_whole_store senv e.loc vty;
           if contains_stable_owner_value_ty vty then
             raise (TypeError (e.loc,
               "stable owner container storage cannot be assigned or copied as a whole"));
           if contains_publish_value_ty senv vty then
             raise (TypeError (e.loc, publish_whole_store_message));
           if not is_mut then
             raise (TypeError (e.loc,
               Printf.sprintf "cannot assign to immutable variable '%s'; use 'let mut'" name));
           let target_ty = strip_io vty in
           let unify_target = match repr target_ty with
             | TExists _ -> pack_exists_ty target_ty
             | _ -> target_ty
           in
           let _ety = check_expr senv eenv tyenv fenv rhs unify_target in
           TVoid
       | Deref ptr_expr ->
           let pt = infer_expr senv eenv tyenv fenv ptr_expr in
           check_deref_complete ptr_expr.loc pt;
           record_raw_deref e.loc "store-deref" pt;
           (match repr pt with
            | TRef _ ->
                (* GitHub issue #314/#319: same "&T is read-only, &mut T
                   isn't" gate as the FieldGet case above, but for `*r = v`
                   -- Deref's own widen-to-TPtr fallback below would
                   otherwise let a shared reference through by accident,
                   since TRef -> TPtr widening is unconditional. *)
                raise (TypeError (ptr_expr.loc, Printf.sprintf
                  "cannot write through a shared reference '%s'; declare it \
                   '&mut ...' instead"
                  (to_string pt)))
            | _ -> ());
           let inner = match repr pt with
             | TPtr i -> strip_io i
             | _ ->
                 let inner = fresh () in
                 unify_at ptr_expr.loc pt (TPtr inner);
                 inner
           in
           reject_no_copy_whole_store senv e.loc inner;
           if contains_stable_owner_value_ty inner then
             raise (TypeError (e.loc,
               "stable owner container storage cannot be overwritten or copied through a pointer"));
           if contains_publish_value_ty senv inner then
             raise (TypeError (e.loc, publish_whole_store_message));
           let vt = check_expr senv eenv tyenv fenv rhs inner in
           if contains_view_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store an erased view through a pointer"));
           if contains_variant_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store a variant through a pointer in Slice 3"));
           if is_tuple_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store a tuple through a pointer: tuples are values, not storage (OWNERSHIP_KERNEL.md 5.9)"));
           if is_linear_ptr_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store a linear value through a pointer: it would escape \
                obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will lift this)"));
           if is_indexed_owner_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store an indexed owner through a pointer: it would escape obligation tracking"));
           TVoid
       | Index (base, idx) ->
           check_no_write_through_shared_ref senv eenv tyenv fenv lhs;
           let vt = place_undecayed_type senv eenv tyenv fenv base in
           record_raw_deref e.loc "store-index" vt;
           (* GitHub issue #534: `w.f[i] = v` is `w.f = v` for one element,
              so a live token is what permits it, as it permits the other. *)
           (match publish_place_of base with
            | Some (record, field, false) ->
                raise (TypeError (e.loc, Printf.sprintf
                  "an element of field '%s.%s' cannot be assigned directly: \
                   a publish record's payload is written through the linear \
                   token publish_begin returns, so that every store to it \
                   happens between the clear and the commit"
                  record field))
            | _ -> ());
           let it = infer_expr senv eenv tyenv fenv idx in
           let elem_ty = match repr vt with
             | TArray (elem, n) ->
                 require_usize_index idx.loc it;
                 record_array_index_proof n it idx;
                 (match idx.desc with
                  | IntLit k64 ->
                      (* fold-not-proof: a rejection, as above (#983). *)
                      (match Ast.int_of_intlit k64 with                       | Some k when k >= 0 && k < n -> ()                       | _ ->                           raise (TypeError (idx.loc,                             Printf.sprintf "index %Lu is out of bounds for array of size %d" k64 n)))
                  | _ -> ());
                 elem
             | TSlice (elem, _, _) ->
                 require_usize_index idx.loc it;
                 record_runtime_slice_index tyenv base idx; elem
             | TPtr   elem      ->
                 check_ptr_arith_complete e.loc (repr vt);
                 require_isize_offset idx.loc it; strip_io elem
             | TAlignedPtr (_, elem) ->
                 check_ptr_arith_complete e.loc (repr vt);
                 require_isize_offset idx.loc it; strip_io elem
             | _ -> raise (TypeError (e.loc,
                 Printf.sprintf "index operator on non-array/pointer type '%s'" (to_string vt)))
           in
           (* GitHub issue #311; #991: after the index rules resolve a bare
              literal's type variable, as in infer_expr's Index. *)
           Hashtbl.replace index_resolved_ty idx.loc (to_ast it);
           reject_no_copy_whole_store senv e.loc elem_ty;
           if contains_stable_owner_value_ty elem_ty then
             raise (TypeError (e.loc,
               "stable owner container storage cannot be overwritten or copied through an index"));
           if contains_publish_value_ty senv elem_ty then
             raise (TypeError (e.loc, publish_whole_store_message));
           let rt = check_expr senv eenv tyenv fenv rhs elem_ty in
           if contains_view_ty rt then
             raise (TypeError (rhs.loc,
               "cannot store an erased view into an array/slice element"));
           if contains_variant_ty rt then
             raise (TypeError (rhs.loc,
               "cannot store a variant into an array/slice element in Slice 3"));
           if is_tuple_ty rt then
             raise (TypeError (rhs.loc,
               "cannot store a tuple into an array/slice element: tuples are values, not storage (OWNERSHIP_KERNEL.md 5.9)"));
           if is_linear_ptr_ty rt then
             raise (TypeError (rhs.loc,
               "cannot store a linear value into an array/slice element: it would \
                escape obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will lift this)"));
           if is_indexed_owner_ty rt then
             raise (TypeError (rhs.loc,
               "cannot store an indexed owner into an array/slice element: it would escape obligation tracking"));
           TVoid
       | FieldGet (base_expr, fname) ->
           check_no_write_through_shared_ref senv eenv tyenv fenv base_expr;
           let bt = infer_expr senv eenv tyenv fenv base_expr in
           check_no_temporary_field_place ~operation:"assign to"
             senv eenv tyenv fenv base_expr bt;
           record_raw_deref e.loc "store-field" bt;
           (match repr bt with
            | TIndexedStruct _ ->
                (match base_expr.desc with
                 | Var name ->
                     if StringSet.mem name !active_readonly_borrows then
                       raise (TypeError (base_expr.loc, Printf.sprintf
                         "cannot mutate shared-borrow parameter '%s'; use `borrow mut` for scoped mutation"
                         name));
                     let (_, is_mut) = lookup_binding base_expr.loc name tyenv in
                     if not is_mut then
                       raise (TypeError (base_expr.loc, Printf.sprintf
                         "cannot assign a field of immutable indexed owner '%s'; use 'let mut'"
                         name))
                 | _ ->
                     raise (TypeError (base_expr.loc,
                       "field assignment on an indexed owner requires a mutable local or parameter")))
            | TRef _ ->
                (* GitHub issue #314/#319: shared &T grants read-only field
                   access; only &mut T may write. Unlike TPtr (which has
                   never distinguished this), &T is meant to make "this
                   parameter cannot mutate" a real, checked guarantee. *)
                raise (TypeError (base_expr.loc, Printf.sprintf
                  "cannot write field '.%s' through a shared reference '%s'; \
                   declare it '&mut ...' instead"
                  fname (to_string bt)))
            | _ -> ());
           let (sname, static_args) = match struct_instance (repr bt) with
             | Some x -> x
             | _ ->
                 raise (TypeError (base_expr.loc,
                   Printf.sprintf "field assignment '.%s' on non-struct type '%s'"
                     fname (to_string bt)))
           in
           if readonly_dma_owner sname then
             raise (TypeError (e.loc, "cannot assign a field of a sealed DMA receive owner"));
           if is_owner_prefix_field sname fname then
             raise (TypeError (lhs.loc, "cannot assign a field of an owner prefix invariant"));
           (* GitHub issue #299: the two halves of the publication rule,
              in the one place a struct field is stored to.

              Through a live write token, `w.f = v` is an ordinary store
              into the record -- except to the publication field, which
              belongs to publish_begin and publish_commit and to nothing
              else. That field is the ordering: it is written zero first
              and the sequence last, and a third writer anywhere in
              between is what makes a torn record look published.

              Without a token there is no store at all. This is the rule
              that makes the write ORDER checkable: a payload store can
              only happen between a begin and a commit, because outside
              that interval there is no value in scope to spell it
              through. *)
           let sname =
             match Publish_registry.record_of_token sname with
             | Some record ->
                 (match Publish_registry.publication_field record with
                  | Some seq when seq = fname ->
                      raise (TypeError (e.loc, Printf.sprintf
                        "publication field '%s.%s' cannot be assigned: it is cleared by \
                         publish_begin and written by publish_commit, and \
                         those two stores ARE the commit protocol. A third \
                         store to it publishes a record that was never \
                         finished"
                        record fname))
                  | _ -> ());
                 record
             | None ->
                 if Publish_registry.is_publish sname then
                   raise (TypeError (e.loc, Printf.sprintf
                     "field '%s.%s' cannot be assigned directly: a publish record's \
                      payload is written through the linear token \
                      publish_begin returns, so that every store to it \
                      happens between the clear and the commit"
                     sname fname));
                 sname
           in
           if Dma_fixed_registry.is_fixed sname then
             raise (TypeError (e.loc, Printf.sprintf
               "fixed DMA record '%s' cannot be assigned through a field without CPU authority"
               sname));
           let (sname, static_args) = match io_block_behind sname fname with
             | Some block ->
                 Hashtbl.replace io_handle_accesses (loc_key e.loc) ();
                 (block, [])
             | None -> (sname, static_args)
           in
           let fields = match StringMap.find_opt sname senv with
             | Some (fs, _, _) -> fs
             | None ->
                 raise (TypeError (e.loc,
                   Printf.sprintf "unknown struct type '%s'" sname))
           in
           if Projected_lock_decl.owner_field sname = Some fname then
             raise (TypeError (e.loc, "projected lock: cannot replace an owner's protected pin"));
           check_private_field_access e.loc sname fname;
           check_guarded_plain_access e.loc sname fname;
           if is_stable_owner_field sname fname then
             raise (TypeError (e.loc, Printf.sprintf
               "stable owner field '%s.%s' cannot be assigned directly; use place_take or place_put while holding its guard"
               sname fname));
           let field_ty = match List.assoc_opt fname fields with
             | Some ft -> field_type_for_instance sname static_args ft
             | None ->
                 raise (TypeError (e.loc,
                   Printf.sprintf "no field '%s' in struct '%s'" fname sname))
           in
           Expr_types.record_field base_expr sname field_ty;
           reject_no_copy_whole_store senv e.loc field_ty;
           if contains_publish_value_ty senv field_ty then
             raise (TypeError (e.loc, publish_whole_store_message));
           let expected = strip_io field_ty in
           let vt = match repr expected with
             | TRefinedInt (lo, hi, TUsize) when lo >= 0 && hi <= Init_pred.limit &&
                 affine_store_rhs rhs &&
                 (* GitHub issue #1552: a bare literal is decided here, so
                    it keeps the precise "does not fit" diagnostic. *)
                 (match rhs.desc with Ast.IntLit _ -> false | _ -> true) &&
                 !active_runtime_bounds_key <> "" ->
                 (try check_expr senv eenv tyenv fenv rhs expected with
                  (* GitHub issue #1582: a constant has no path to prove;
                     its own error (#100's "does not fit") stands. The
                     constant is read at usize, the store's base. *)
                  | TypeError _ when fold_at_ty TUsize rhs = None ->
                      let vt = check_expr senv eenv tyenv fenv rhs TUsize in
                      let key = !active_runtime_bounds_key in
                      let stores = match StringMap.find_opt key !pending_refined_field_stores with
                        | Some stores -> stores
                        | None ->
                            let stores = Local_bindings.Expr_table.create 4 in
                            pending_refined_field_stores :=
                              StringMap.add key stores !pending_refined_field_stores;
                            stores in
                      Local_bindings.Expr_table.replace stores e (lo, hi);
                      vt)
             | _ -> check_expr senv eenv tyenv fenv rhs expected in
           if contains_view_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store an erased view into a struct field"));
           if contains_kinded_variant_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store an affine/linear variant into a struct field"));
           if is_tuple_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store a tuple into a struct field: tuples are values, not storage (OWNERSHIP_KERNEL.md 5.9)"));
           if is_linear_ptr_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store a linear value into a struct field: it would escape \
                obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will lift this)"));
           if is_indexed_owner_ty vt then
             raise (TypeError (rhs.loc,
               "cannot store an indexed owner into a struct field: it would escape obligation tracking"));
           TVoid
       | _ ->
           raise (TypeError (lhs.loc, "not an assignable expression")))

(* A by-value call produces an SSA aggregate, not writable storage.
   Follow embedded struct fields back to that root, but stop at pointers:
   a pointer-valued accessor denotes storage even when reached from a value. *)
and check_no_temporary_field_place ~operation senv eenv tyenv fenv
    (base : Ast.expr) base_ty : unit =
  match strip_singleton base_ty with
  | TStruct _ | TIndexedStruct _ ->
      (match base.desc with
       | Ast.Call ("guarded_ref", _) -> ()
       | Ast.Call _ ->
           raise (TypeError (base.loc, Printf.sprintf
             "cannot %s a field of a call's result: it is a temporary" operation))
       | Ast.FieldGet (parent, _) ->
           let parent_ty = infer_expr senv eenv tyenv fenv parent in
           check_no_temporary_field_place ~operation
             senv eenv tyenv fenv parent parent_ty
       | Ast.Cast (_, inner) ->
           let inner_ty = infer_expr senv eenv tyenv fenv inner in
           check_no_temporary_field_place ~operation
             senv eenv tyenv fenv inner inner_ty
       | _ -> ())
  | _ -> ()

(* GitHub issue #314/#319 follow-up: index-assignment through an array
   FIELD reached via a shared &T was not gated the way a direct
   `.field = v` write or a `*r = v` write already are -- struct_instance/
   place_undecayed_type resolve the field name identically for &T and
   &mut T, so `r.some_array_field[i] = v;` silently succeeded through a
   shared reference. Walks the FieldGet chain rooted at an Index/AssignIndex
   base (the same "any depth" chain place_undecayed_type itself supports)
   checking each level's own immediate base type; a plain struct-valued
   intermediate field (not itself &-typed) never matches TRef, so this
   never rejects legitimate code, only the previously-unchecked shared
   -reference-write case. *)
(* GitHub issue #724: true when the place [e] is reached through a shared
   &T, at any FieldGet/Index/Deref depth. A slice made from such a place is
   readonly; the same chain check_no_write_through_shared_ref walks. *)
and place_reads_through_shared_ref senv eenv tyenv fenv (e : Ast.expr) : bool =
  match e.desc with
  | Var _ -> immutable_global_array tyenv e <> None
  | FieldGet (inner_expr, _) ->
      (match repr (infer_expr senv eenv tyenv fenv inner_expr) with
       | TRef _ -> true
       | _ -> place_reads_through_shared_ref senv eenv tyenv fenv inner_expr)
  | Deref pointer ->
      (match strip_singleton (infer_expr senv eenv tyenv fenv pointer) with
       | TRef _ -> true
       | _ -> false)
  | Index (base, _) ->
      (match repr (place_undecayed_type senv eenv tyenv fenv base) with
       | TSlice (_, _, Ast.SliceReadonly) -> true
       | _ -> place_reads_through_shared_ref senv eenv tyenv fenv base)
  | _ -> false

and check_no_write_through_shared_ref senv eenv tyenv fenv (e : Ast.expr) : unit =
  match e.desc with
  | Var _ ->
      (match immutable_global_array tyenv e with
       | Some name -> raise (TypeError (e.loc, Printf.sprintf
           "cannot write through immutable global array '%s'; use mutable storage" name))
       | None -> ())
  | FieldGet (inner_expr, _) ->
      let inner_ty = infer_expr senv eenv tyenv fenv inner_expr in
      (match repr inner_ty with
       | TRef _ ->
           raise (TypeError (inner_expr.loc, Printf.sprintf
             "cannot write through a shared reference '%s'; declare it \
              '&mut ...' instead"
             (to_string inner_ty)))
       | _ -> check_no_write_through_shared_ref senv eenv tyenv fenv inner_expr)
  | Deref pointer ->
      let pointer_ty = infer_expr senv eenv tyenv fenv pointer in
      (match strip_singleton pointer_ty with
       | TRef _ ->
           raise (TypeError (pointer.loc, Printf.sprintf
             "cannot write through a shared reference '%s'; declare it '&mut ...' instead"
             (to_string pointer_ty)))
       | _ -> ())
  | Index (base, _) ->
      (match repr (place_undecayed_type senv eenv tyenv fenv base) with
       | TSlice (_, _, Ast.SliceReadonly) as slice_ty ->
           raise (TypeError (base.loc, Printf.sprintf
             "cannot write through readonly slice '%s'; use writable storage"
             (to_string slice_ty)))
       | _ -> check_no_write_through_shared_ref senv eenv tyenv fenv base)
  | _ -> ()

(* GitHub issue #314/#319: shared &expr (AddrOf) validation/typing, shared
   between infer_expr's own default (unconstrained) case and check_expr's
   expected-type-directed cases. `wrap` selects what the proven address is
   wrapped in: `Ptr (today's unconstrained default -- TAlignedPtr when an
   align(N) proof is available, else plain TPtr, byte-for-byte the same as
   before this type existed), `Ref (shared &T), or `RefMut (exclusive
   &mut T). The addressable-place and non-aliasable-storage checks are shared.
   A shared place cannot produce a writable alias, and a reference derived
   from a raw field is separately recorded as a trusted mint for confinement. *)
and infer_addrof_wrapped senv eenv tyenv fenv (e : Ast.expr) (inner : Ast.expr)
    (wrap : [`Ptr | `Ref | `RefMut]) : ty =
  if guarded_ref_rooted inner then
    raise (TypeError (e.loc,
      "guarded_ref is a place for this expression only: its address would \
       outlive the guard; read or assign it in place"));
  (* A raw field address exports a writable alias too. Shared storage must
     stay read-only even when the expected result is a raw pointer. *)
  (match wrap with
   | `Ref -> ()
   | `Ptr | `RefMut -> check_no_write_through_shared_ref senv eenv tyenv fenv inner);
  (match inner.desc with
   | Var name ->
       check_private_global_access e.loc name;
       let (t, is_mut) = lookup_binding e.loc name tyenv in
       if contains_fixed_dma_record_ty t then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of fixed DMA allocation '%s'; use an authority operation"
           name));
       (match repr t with
        | TPtr _ | TAlignedPtr _ -> invalidate_place_projections name
        | _ -> ());
       if is_linear_ptr_ty t then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of linear value '%s': an alias would \
            escape obligation tracking" name));
       if is_indexed_owner_ty t then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of indexed owner '%s': an alias would \
            escape obligation tracking" name));
       if contains_view_ty t then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of erased view '%s': views have no runtime storage"
           name));
       (* GitHub issue #1651 (D67): `&v` as a shared reference is checked
          again by the provenance pass, which accepts it only as a direct
          argument to a `borrow &V` parameter. *)
       if is_variant_ty t && wrap <> `Ref then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of variant '%s': an alias would escape payload ownership tracking"
           name));
       if contains_singleton_ty t then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of singleton value '%s': mutation \
            through a widened pointer would invalidate its static identity"
           name));
       if not is_mut then
         raise (TypeError (e.loc,
           Printf.sprintf "cannot take address of immutable variable '%s'" name));
       (match wrap with
        | `Ref -> TRef t
        | `RefMut -> TRefMut t
        | `Ptr ->
            (* GitHub issue #102: &x on an align(N)-declared variable proves
               *align(N) T, same source as the array-decay case above. *)
            check_no_nested_ptr_mint e.loc t;
            (match StringMap.find_opt name !var_align_bytes with
             | Some n -> TAlignedPtr (n, t)
             | None -> TPtr t))
   | FieldGet (base_expr, fname) ->
       let bt = infer_expr senv eenv tyenv fenv base_expr in
       (match wrap with
        | `Ptr -> ()
        | `Ref | `RefMut -> record_raw_reference_mint e.loc bt);
       check_no_temporary_field_place ~operation:"take the address of"
         senv eenv tyenv fenv base_expr bt;
       let (sname, static_args) = match struct_instance bt with
         | Some instance -> instance
         | None -> raise (TypeError (base_expr.loc,
             Printf.sprintf "field address '.%s' on non-struct type '%s'"
               fname (to_string bt)))
       in
       if wrap <> `Ref && readonly_dma_owner sname then
         raise (TypeError (e.loc, "cannot take a writable address of a sealed DMA receive owner field"));
       if wrap <> `Ref && is_owner_prefix_field sname fname then
         raise (TypeError (e.loc, "cannot take a writable address of an owner prefix invariant field"));
       (* GitHub issue #534: a pointer to a payload field is a store with
          no token, and it compiled with no `unsafe` before this -- through
          a token as well as without one, since the pointer outlives the
          commit either way. *)
       if Publish_registry.is_publish (publish_record_behind sname) then
         raise (TypeError (e.loc, Printf.sprintf
           "cannot take the address of publish record field '%s.%s': a \
            pointer to it is a place to store through outside \
            publish_begin/publish_commit, where no write token orders the \
            store"
           (publish_record_behind sname) fname));
       let fields = match StringMap.find_opt sname senv with
         | Some (fs, _, _) -> fs
         | None -> raise (TypeError (e.loc,
             Printf.sprintf "unknown struct type '%s'" sname))
       in
       if Projected_lock_decl.owner_field sname = Some fname then
         raise (TypeError (e.loc, "projected lock: cannot address an owner's protected pin"));
       if Projected_lock_decl.projects_member fname then
         Hashtbl.replace projected_lock_addresses e.loc (sname, fname);
       check_private_field_access e.loc sname fname;
       check_guarded_plain_access e.loc sname fname;
       if is_stable_owner_field sname fname then
         raise (TypeError (e.loc, Printf.sprintf
           "stable owner field '%s.%s' cannot be addressed; use place_take or place_put while holding its guard"
           sname fname));
       (match List.assoc_opt fname fields with
        | Some ft ->
            let ft_ty = field_type_for_instance sname static_args ft in
            Expr_types.record_field base_expr sname ft_ty;
            (match wrap with
             | `Ptr -> check_no_nested_ptr_mint e.loc ft_ty; TPtr ft_ty
             | `Ref -> TRef ft_ty
             | `RefMut -> TRefMut ft_ty)
        | None -> raise (TypeError (e.loc,
            Printf.sprintf "no field '%s' in struct '%s'" fname sname)))
   | Deref pointer ->
       let pointer_ty = repr (infer_expr senv eenv tyenv fenv pointer) in
       let referent = match pointer_ty with
         | TPtr t | TAlignedPtr (_, t) | TRef t | TRefMut t -> t
         | _ -> raise (TypeError (e.loc, "reborrow requires a pointer or reference")) in
       (match wrap, pointer_ty with
        | `Ptr, _ -> check_no_nested_ptr_mint e.loc referent; TPtr referent
        | `Ref, (TRef _ | TRefMut _) -> TRef referent
        | `RefMut, TRefMut _ -> TRefMut referent
        | _ -> raise (TypeError (e.loc,
            "reborrow cannot mint a safe reference from a raw pointer or make a shared reference mutable")))
   | Index (base, _) ->
       (* GitHub issue #385: an array/slice element is an addressable place,
          not the loaded value returned by Index codegen. Type inference can
          reuse Index's ordinary checking (including the exact same bounds
          proof) after first ruling out raw-pointer indexing: a raw address
          cannot mint a safe reference merely by being indexed. *)
       let storage_ty = place_undecayed_type senv eenv tyenv fenv base in
       reject_publish_place e.loc base "The address of an element";
       (match repr storage_ty with
        | TArray _ | TSlice _ -> ()
        | _ -> raise (TypeError (e.loc,
            "cannot take the address of an indexed raw pointer; use the raw pointer directly")));
       let elem_ty = infer_expr senv eenv tyenv fenv inner in
       (match wrap with
        | `Ptr -> check_no_nested_ptr_mint e.loc elem_ty; TPtr elem_ty
        | `Ref -> TRef elem_ty
        | `RefMut -> TRefMut elem_ty)
   | _ ->
       raise (TypeError (e.loc,
         "& requires a variable, struct field, or array/slice element")))

(* GitHub issue #217: shared struct-field-access logic for both an ordinary
   field READ (FieldGet -- decays an array-typed field to a bare element
   pointer, `decay:true`) and an Index/SliceOf base's UN-DECAYED type
   recovery (`decay:false`, called from place_undecayed_type below). Single-
   sourced rather than duplicated so privacy/stable-owner checks and error
   messages can never drift between the two call sites -- the only actual
   difference between them is the one `match ... with TArray -> TPtr ...`
   step at the very end. *)
(* An array field is used through the address of the record holding it; a
   record that is only an SSA value has none, and codegen could not lower the
   use. That is a call's result and an immutable local binding by value, at
   any depth of by-value fields. A let-match binder has a stack slot. A parameter holding an array is its caller's
   copy and has an address; so does an immutable global. Scalar fields of such
   a value are extracted, so only array fields are refused (the same reason
   an immutable `let` of an unindexed struct is refused at the binding). *)
and check_array_field_base_has_address ~fname senv eenv tyenv fenv
    (base : Ast.expr) base_ty : unit =
  match strip_singleton base_ty with
  | TStruct _ | TIndexedStruct _ ->
      (match base.desc with
       (* #1159: guarded_ref is the guarded field itself, a place with an
          address, not a call's temporary. *)
       | Ast.Call ("guarded_ref", _) -> ()
       | Ast.Call _ ->
           raise (TypeError (base.loc, Printf.sprintf
             "cannot use array field '.%s' of a call's result: it is a \
              temporary with no address; bind it with `let mut` first" fname))
       | Ast.Var name
         when StringSet.mem name !locally_bound_names
              && (match StringMap.find_opt name tyenv with
                  | Some ((_, false) as entry) ->
                      not (List.exists (fun (n, e) -> n = name && e == entry)
                             !let_match_binder_entries)
                  | _ -> false) ->
           raise (TypeError (base.loc, Printf.sprintf
             "cannot use array field '.%s' of immutable binding '%s': it has \
              no address; use `let mut %s`" fname name name))
       | Ast.FieldGet (parent, _) | Ast.Cast (_, parent) ->
           check_array_field_base_has_address ~fname senv eenv tyenv fenv
             parent (infer_expr senv eenv tyenv fenv parent)
       | _ -> ())
  | _ -> ()

and infer_field_access ?(slice_source = false) ~decay senv eenv tyenv fenv
    (loc : Ast.loc)
    (base_expr : Ast.expr) (fname : string) : ty =
  let bt = infer_expr senv eenv tyenv fenv base_expr in
  record_raw_deref loc "field" bt;
  match repr bt, fname with
  | TSlice _, "len" -> TUsize  (* s.len -- the slice's runtime length *)
  | bt_repr, _ ->
      let (sname, static_args) = match struct_instance bt_repr with
        | Some x -> x
        | _ ->
            raise (TypeError (base_expr.loc,
              Printf.sprintf "field access '.%s' on non-struct type '%s'"
                fname (to_string bt)))
      in
      (* GitHub issue #299: a write token is an opaque handle with no
         fields of its own; `w.cpu` means the field of the RECORD it was
         minted from. Reads through it are ordinary -- what the token
         gates is stores, which is what the protocol is about. *)
      let via_token = Publish_registry.is_token sname in
      let sname = publish_record_behind sname in
      (* GitHub issue #637 step A: `h.reg` through an IoHandle is the
         register of the block behind it, a volatile device access. *)
      let sname = match io_block_behind sname fname with
        | Some block -> Hashtbl.replace io_handle_accesses (loc_key loc) (); block
        | None -> sname
      in
      if Dma_fixed_registry.is_fixed sname then
        raise (TypeError (loc, Printf.sprintf
          "fixed DMA record '%s' cannot be read through a field without CPU authority"
          sname));
      if Publish_registry.is_publish sname then
        Hashtbl.replace publish_field_at loc (sname, fname, via_token);
      let fields = match StringMap.find_opt sname senv with
        | Some (fs, _, _) -> fs
        | None ->
            raise (TypeError (loc,
              Printf.sprintf "unknown struct type '%s'" sname))
      in
      check_private_field_access loc sname fname;
      check_guarded_plain_access loc sname fname;
      if is_stable_owner_field sname fname then
        raise (TypeError (loc, Printf.sprintf
          "stable owner field '%s.%s' cannot be read directly; use place_take or place_put while holding its guard"
          sname fname));
      (match List.assoc_opt fname fields with
       | Some ft ->
           let raw = field_type_for_instance sname static_args ft in
           (* GitHub issue #746: a stored owner closed by `exists` opens to
              fresh identities at each access; two accesses are never known
              to name the same identity. *)
           let rec open_field t = match repr t with
             | TExists (name, _, binder, body) ->
                 open_field (Types.subst_in_ty binder (rigid_static name) body)
             | t -> t in
           let raw = if Hashtbl.mem stored_owner_fields (sname, fname)
             then open_field raw else raw in
           Expr_types.record_field base_expr sname raw;
           (match raw with
            | TArray _ ->
                check_array_field_base_has_address ~fname
                  senv eenv tyenv fenv base_expr bt
            | _ -> ());
           if not decay then raw
           else (match raw with
             | TArray (inner, _) ->
                 (* GitHub issue #534: the decay is the widest of the
                    forms publish_field_at describes -- a cast, a call
                    argument and an annotated `let` all reach it -- so it
                    is refused here, at the one place it happens. *)
                 if Publish_registry.is_publish sname then
                   raise (TypeError (loc, Printf.sprintf
                     "array payload field '%s.%s' is read element by element \
                      (`r.%s[i]`): as a pointer or a slice it would be a \
                      place to store through outside \
                      publish_begin/publish_commit, where no write token \
                      orders the store"
                     sname fname fname));
                 check_no_nested_ptr_mint loc inner;
                 (* GitHub issue #724: a bare *elem is a writable alias, so
                    shared storage decays only as a slice cast's source,
                    which then makes the slice readonly. *)
                 let through_shared = match repr bt with
                   | TRef _ -> true
                   | _ -> place_reads_through_shared_ref
                            senv eenv tyenv fenv base_expr in
                 if not slice_source && through_shared then
                   raise (TypeError (loc, Printf.sprintf
                     "array field '%s.%s' is reached through a shared \
                      reference; read it element by element or as \
                      `... as []const T`, not as a writable pointer"
                     sname fname));
                 TPtr inner  (* array field decays to *elem *)
             | TIo    inner      -> inner        (* io field returns value type T (volatile handled in codegen) *)
             | t                 -> t)
       | None ->
           raise (TypeError (loc,
             Printf.sprintf "no field '%s' in struct '%s'" fname sname)))

(* GitHub issue #217: recover the UN-DECAYED declared type of a restricted
   Index/SliceOf base path -- a bare variable, or a chain of struct field
   accesses (through a pointer or value struct) rooted in one -- mirroring
   static_place_key's own restricted-shape recognition just above. Any
   other expr shape is rejected here: allowing indexing's base to be
   syntactically any expr (see the parser's own comment on Index/SliceOf)
   does not mean any expr is a semantically legal one, and only this
   restricted set keeps a direct, non-inferring lookup of the base's
   un-decayed type tractable, the same reasoning that motivated keeping
   Index's base an `ident` in the first place before this fix. A FieldGet
   chain of any depth (`a.b.c[i]`) works through ordinary recursion here
   (only the OUTERMOST field needs the un-decayed treatment -- ordinary
   infer_expr already threads intermediate struct-typed field addresses
   through correctly) and its matching codegen (llvm_gen.ml's
   gen_field_access ~decay:false) shares that same property. Deliberately
   NOT extended to another Index as a base (`a[i].field`, `a[i][j]`):
   doing so would need an address-preserving variant of Index's own
   codegen (today's Index always LOADS the final element value, discarding
   its address) that does not exist yet -- left for a follow-up rather
   than accepted here and left to crash the compiler at codegen. *)
(* GitHub issue #794: is `e as []T` a byte view of a pointer's pointee
   (`h as []const u8` for `h: &Hdr`)? Not when `e` names an array place:
   that one decays to an element pointer and keeps the #372 array path. *)
and byte_view_source senv eenv tyenv fenv (e : Ast.expr) (src_ty : ty) : bool =
  let pointee_known = match repr src_ty with
    | TRef p | TRefMut p | TPtr p | TAlignedPtr (_, p) ->
        (* Only an aggregate: `*u8 as []u8` must keep saying that a raw
           pointer carries no length, rather than become a 1-byte view. *)
        (match repr p with
         | TStruct _ | TIndexedStruct _ | TArray _ -> true
         | _ -> false)
    | _ -> false in
  pointee_known
  && (match e.desc with
      | Ast.StringLit _ -> false
      (* #1159 (2): a guarded array field is an array place, not a byte
         view of a pointer; the slice cast's own guarded_ref case types it. *)
      | Ast.Call ("guarded_ref", _) -> false
      | Ast.Var _ | Ast.FieldGet _ ->
          (match repr (place_undecayed_type senv eenv tyenv fenv e) with
           | TArray _ -> false
           | _ -> true)
      | _ -> true)

(* GitHub issue #794: the byte view itself. The length is sizeof(pointee).
   Readonly bytes do not invalidate value claims, but either access mode
   must respect the independent no_copy/guarded_by storage boundary.
   Writable bytes need a mutable source and unsafe for value claims. *)
and byte_view_cast senv eenv (e : Ast.expr) src_ty tgt el_want want_min want_access : ty =
  let pointee, shared = match repr src_ty with
    | TRef p -> p, true
    | TRefMut p | TPtr p | TAlignedPtr (_, p) -> p, false
    | _ -> assert false in
  reject_bulk_access senv e.loc pointee;
  (try unify el_want TU8 with _ -> ());
  if repr el_want <> TU8 then
    raise (TypeError (e.loc, Printf.sprintf
      "cannot cast %s to %s: a pointer's pointee can be viewed only as bytes \
       (`[]const u8`) (GitHub issue #794)" (to_string src_ty) (to_string tgt)));
  (* The view's runtime length is the real sizeof(pointee), which codegen
     reads from the target layout; the static minimum is what
     const_type_size can prove here (0 when the layout is target-specific). *)
  let n = match const_type_size senv (to_ast pointee) with
    | Some n -> n
    | None when want_min = 0 -> 0
    | None -> raise (TypeError (e.loc, Printf.sprintf
        "cannot cast %s to %s: sizeof(%s) is not provable at compile time \
         here" (to_string src_ty) (to_string tgt) (to_string pointee))) in
  if n < want_min then
    raise (TypeError (e.loc, Printf.sprintf
      "cannot cast %s to %s: sizeof(%s) = %d is shorter than the required \
       minimum %d" (to_string src_ty) (to_string tgt) (to_string pointee) n want_min));
  if want_min > 0 then
    record_size_obligation senv e.loc ~rule:"size-byte-view"
      ~claim:(Printf.sprintf "sizeof(%s) >= %d" (size_claim_name (to_ast pointee)) want_min)
      (to_ast pointee) (fun size -> Printf.sprintf "(>= %s %d)" size want_min);
  if want_access = Ast.SliceWritable then begin
    if shared then
      raise (TypeError (e.loc, Printf.sprintf
        "cannot cast shared %s to writable %s; use `[]const u8`"
        (to_string src_ty) (to_string tgt)));
    match raw_claim_reason senv eenv [] (to_ast pointee) with
    | None -> ()
    | Some why ->
        if !unsafe_depth > 0 then note_type_checker_unsafe_use ()
        else
          raise (TypeError (e.loc, Printf.sprintf
            "casting %s to %s gives a writable view whose raw byte writes can \
             break the source's claim (%s); read the bytes through \
             `as []const u8`, or write `unsafe { ... as %s }` to mark it \
             (GitHub issue #794)"
            (to_string src_ty) (to_string tgt) why (to_string tgt)))
  end;
  Hashtbl.replace byte_view_len e.loc n;
  TSlice (TU8, n, want_access)

(* GitHub issue #941: an operand that names an array place (a variable or
   a field chain) reaches an operator as its decayed element pointer; this
   recovers "array" from the place's declared type. Array parameters are
   pointers in the environment already and stay pointers. *)
and undecayed_array_kind senv eenv tyenv fenv (e : Ast.expr) : string option =
  match e.desc with
  | Ast.Var _ | Ast.FieldGet _ ->
      (match repr (place_undecayed_type senv eenv tyenv fenv e) with
       | TArray _ -> Some "array"
       | _ -> None
       | exception TypeError _ -> None)
  | _ -> None

and place_undecayed_type senv eenv tyenv fenv (e : Ast.expr) : ty =
  let ty = place_undecayed_type_unrecorded senv eenv tyenv fenv e in
  Expr_types.record Expr_types.place e ty;
  ty

and place_undecayed_type_unrecorded senv eenv tyenv fenv (e : Ast.expr) : ty =
  match e.desc with
  | Ast.Var name ->
      check_private_global_access e.loc name;
      lookup e.loc name tyenv
  | Ast.FieldGet (base_expr, fname) ->
      infer_field_access ~decay:false senv eenv tyenv fenv e.loc base_expr fname
  | Ast.Call ("guarded_ref", args) ->
      let fe = open_guarded_ref senv eenv tyenv fenv e args in
      Fun.protect ~finally:(fun () -> guarded_ref_permit := None)
        (fun () -> place_undecayed_type senv eenv tyenv fenv fe)
  | Ast.Index _ ->
      raise (TypeError (e.loc,
        "indexing another index expression's result directly (`a[i][j]` or \
         `a[i].field[j]`) is not yet supported; bind the intermediate \
         result to a variable first"))
  | _ ->
      raise (TypeError (e.loc,
        "an index/slice base must be a variable or a chain of struct field \
         accesses, not an arbitrary expression"))

(* GitHub issue #1159: check guarded_ref(g, r.f)'s guard against f's
   guarded_by lock and open the permit for f. Returns `r.f`. *)
and open_guarded_ref senv eenv tyenv fenv (e : Ast.expr) args : Ast.expr =
  match args with
  | [ ({ desc = Var _; _ } as guard);
      ({ desc = FieldGet (base_expr, fname); _ } as field_expr) ] ->
      let guard_lock =
        place_guard_lock "guarded_ref" guard
          (infer_expr senv eenv tyenv fenv guard) in
      let bt = infer_expr senv eenv tyenv fenv base_expr in
      let sname = match struct_instance (repr (strip_singleton bt)) with
        | Some (sname, _) -> sname
        | None -> raise (TypeError (base_expr.loc,
            "guarded_ref's second argument must be a field of a struct"))
      in
      let lock = match Guarded_registry.lock_of sname fname with
        | Some lock when not (is_stable_owner_field sname fname) -> lock
        | Some _ -> raise (TypeError (field_expr.loc, Printf.sprintf
            "'%s.%s' is a guarded_by place; use place_take or place_put"
            sname fname))
        | None -> raise (TypeError (field_expr.loc, Printf.sprintf
            "guarded_ref: field '%s.%s' declares no guarded_by lock"
            sname fname))
      in
      (try unify_static guard_lock
             (static_identity_for_place { field_expr with desc = Var lock })
       with Unify_error _ ->
         raise (TypeError (guard.loc, Printf.sprintf
           "guarded_ref guard does not hold '%s', the lock that guards '%s.%s'"
           lock sname fname)));
      guarded_ref_permit := Some fname;
      field_expr
  | _ -> raise (TypeError (e.loc,
      "guarded_ref expects a bare guard binding and a field: \
       guarded_ref(guard, r.field)"))

and require_guarded_ref_scalar eenv (e : Ast.expr) t =
  let is_enum n = StringMap.mem n eenv in
  match repr t, non_scalar_kind ~is_enum t with
  | (TRef _ | TRefMut _ | TPtr _ | TAlignedPtr _), _ | _, Some _ ->
      raise (TypeError (e.loc, Printf.sprintf
        "a guarded_ref place is read as a scalar or enum only (this one is \
         %s): index it or select a field below it, inside the guard"
        (Types.to_string t)))
  | _ -> ()

(* -- Checking mode --------------------------------------------------------- *)
(* check_expr pushes the expected type inward (bidirectional checking).
   Handles nested StructLit for both struct and array fields.
   Falls back to infer_expr + unify for all other expressions. *)

(* The structural expected-type boundary. Every expression flowing into a
   declared destination -- parameters, locals, returns, assignments,
   aggregate fields, variant payloads, and globals -- enters here. This is
   what prevents a new destination form from having to remember a separate
   literal/refinement check (GitHub issue #103). An explicit `as T` cast is
   the sole exception because its written target is part of infer_expr itself;
   that branch calls check_expected_type_value directly.

   GitHub issue #323: returns the actual/resolved type (mirroring
   infer_expr's own return), not just unit -- needed so callers that
   route through this function (Let's initializer handling, in
   particular) can still see the resolved type for their own follow-up
   checks (e.g. the struct-by-value alloca check just below this
   function's own call sites) the same way they could when they called
   infer_expr/unify_at directly instead of through here. *)
and check_expr senv eenv tyenv fenv (e : Ast.expr) (expected : ty) : ty =
  Expr_types.record Expr_types.expected e expected;
  let ty = check_expr_unrecorded senv eenv tyenv fenv e expected in
  (match e.desc with
   (* These do not pass through infer_expr. *)
   | AddrOf _ | StructLit _ -> Expr_types.record Expr_types.actual e ty
   | _ -> ());
  ty

and check_expr_unrecorded senv eenv tyenv fenv (e : Ast.expr) (expected : ty) : ty =
  match e.desc, repr expected with
  | Ast.IntLit _, (TPtr (TStruct token) | TAlignedPtr (_, TStruct token))
    when Option.is_some (Dma_fixed_registry.record_of_token token) ->
      raise (TypeError (e.loc, Printf.sprintf
        "fixed DMA authority '%s' cannot be constructed from an integer literal"
        token))
  | _, TMultiple (n, TUsize) ->
      let actual = infer_expr senv eenv tyenv fenv e in
      unify_at e.loc actual TUsize;
      let rec factor expr =
        match fold_at_base TUsize expr with
        | Some value -> Some value
        | None ->
        match expr.Ast.desc with
        | Ast.Var name ->
            (match StringMap.find_opt name tyenv with
             | Some (t, _) ->
                 (match repr t with
                  | TMultiple (k, TUsize) -> Some k
                  | _ -> None)
             | None -> None)
        | Ast.BinOp ((Ast.Add | Ast.Sub), a, b) ->
            (match factor a, factor b with
             | Some ka, Some kb -> Some (gcd ka kb)
             | _ -> None)
        | Ast.BinOp (Ast.Mul, a, b) ->
            (match factor a, factor b with
             | Some 0, _ | _, Some 0 -> Some 0
             | Some ka, Some kb ->
                 Some (if abs ka >= abs kb then ka else kb)
             | Some ka, _ -> Some ka
             | _, Some kb -> Some kb
             | _ -> None)
        | Ast.Cast (Ast.TypeUsize, inner) -> factor inner
        | Ast.SizeOf ty ->
            (match ty with
             | Ast.TypeNamed name ->
                 (match StringMap.find_opt name senv with
                  | Some (_, _, Some alignment) -> Some alignment
                  | _ -> const_type_size senv ty)
             | _ -> const_type_size senv ty)
        | _ ->
            provable_multiple_of expr
      in
      let proven = n = 1 || match repr actual with
        | TMultiple (factor, _) -> factor mod n = 0
        | _ -> (match factor e with
                | Some k -> k mod n = 0
                | None -> false)
      in
      if not proven then
        raise (TypeError (e.loc, Printf.sprintf
          "cannot prove this usize value is a multiple of %d" n));
      expected
  | StructLit _, _ when not !struct_literal_initializer ->
      raise (TypeError (e.loc,
        "a struct literal is accepted only as a `let mut` or global \
         initializer (or a field of one); bind it first, `let mut tmp: Name \
         = {...};`, and use tmp here"))
  | StructLit exprs, TArray (elem_ty, n) ->
      if List.length exprs <> n then
        raise (TypeError (e.loc, Printf.sprintf
          "array [_; %d] expects %d elements but literal has %d"
          n n (List.length exprs)));
      List.iter (fun ei ->
        with_struct_literal_initializer (struct_literal_element_allowed ei)
          (fun () -> ignore (check_expr senv eenv tyenv fenv ei elem_ty))) exprs;
      expected
  | StructLit exprs, TStruct sname ->
      let fields = match StringMap.find_opt sname senv with
        | Some (fs, _, _) -> fs
        | None -> raise (TypeError (e.loc,
            Printf.sprintf "unknown struct type '%s'" sname))
      in
      check_private_struct_literal e.loc sname;
      if List.length fields <> List.length exprs then
        raise (TypeError (e.loc, Printf.sprintf
          "struct '%s' has %d fields but literal has %d values"
          sname (List.length fields) (List.length exprs)));
      List.iter2 (fun (_, ft) ei ->
        with_struct_literal_initializer (struct_literal_element_allowed ei)
          (fun () -> ignore (check_expr senv eenv tyenv fenv ei (of_ast ft)))
      ) fields exprs;
      expected
  | StructLit exprs, TIndexedStruct (sname, static_args) ->
      if Init_state.owner_prefix sname <> None && !owner_prefix_local_initializer <> Some e.loc then
        raise (TypeError (e.loc, "construct an owner prefix invariant in a checked local initializer"));
      if Projected_lock_decl.owner_field sname <> None then
        Hashtbl.replace projected_lock_constructors e.loc sname;
      if readonly_dma_owner sname then Hashtbl.add dma_prefix_constructors sname e.loc;
      let fields = match StringMap.find_opt sname senv with
        | Some (fs, _, _) -> fs
        | None -> raise (TypeError (e.loc,
            Printf.sprintf "unknown struct type '%s'" sname))
      in
      check_private_struct_literal e.loc sname;
      if List.length fields <> List.length exprs then
        raise (TypeError (e.loc, Printf.sprintf
          "struct '%s' has %d fields but literal has %d values"
          sname (List.length fields) (List.length exprs)));
      List.iter2 (fun (_, ft) ei ->
        with_struct_literal_initializer (struct_literal_element_allowed ei)
          (fun () -> ignore (check_expr senv eenv tyenv fenv ei
            (field_type_for_instance sname static_args ft)))
      ) fields exprs;
      expected
  | AddrOf inner, TRef _ ->
      (* GitHub issue #314/#319: &expr's own grammar/minting rules never
         change (see infer_addrof_wrapped); only which type a successful
         mint produces depends on context, exactly like a call argument's
         declared parameter type already directs struct-literal checking
         above. A not-yet-migrated *T-typed context skips this case
         entirely (falls to the generic branch below, unchanged from
         before this type existed) -- so every existing `&x` call site
         keeps compiling with zero changes.
         These specialized reference arms still converge on the same
         expected-type unification; integer-value validation is irrelevant
         because AddrOf cannot produce an integer literal. *)
      let actual = infer_addrof_wrapped senv eenv tyenv fenv e inner `Ref in
      unify_at e.loc actual expected;
      actual
  | AddrOf inner, TRefMut _ ->
      let actual = infer_addrof_wrapped senv eenv tyenv fenv e inner `RefMut in
      unify_at e.loc actual expected;
      actual
  (* GitHub issue #347: `&mut T @ place` -- the same mint as the two cases
     above (which type of reference to produce still comes from the
     expected type), plus the address identity, which
     adapt_actual_to_expected derives from the `&name` place exactly as it
     already does for `*T @ place`. Without this case the singleton
     wrapper hid the TRef/TRefMut from the dispatch, and `&x` fell to the
     generic branch below and produced a raw pointer. *)
  | AddrOf inner, TSingleton (ref_base, _)
    when (match strip_singleton ref_base with
          | TRef _ | TRefMut _ -> true | _ -> false) ->
      let mode = match strip_singleton ref_base with
        | TRefMut _ -> `RefMut | _ -> `Ref in
      let actual = infer_addrof_wrapped senv eenv tyenv fenv e inner mode in
      let actual = adapt_actual_to_expected tyenv e actual expected in
      unify_at e.loc actual expected;
      actual
  | _ ->
      let te = infer_expr senv eenv tyenv fenv e in
      (* GitHub issue #323: existential elimination, moved here from the
         Call-argument loop's own copy (see its own comment, now removed)
         -- an existentially-typed argument/initializer (e.g. a LetMatch-
         bound local passed to a parameter/annotation expecting the
         concrete shape underneath) must be opened before unify_at, or it
         always fails against `expected`'s own sealed binder. Previously
         only Call's own path did this; StructLit-field and Let-initializer
         callers of this function did not, though neither is currently
         known to be reachable with an existentially-typed field/init
         value in the existing test suite or kernel/ tree. *)
      let te = match repr te with
        | TExists _ -> open_exists_ty te
        | _ -> te
      in
      let te = adapt_actual_to_expected tyenv e te (strip_io expected) in
      (* GitHub issue #1935: a compile-time constant (a `const` name, or
         checked arithmetic over consts and literals) proves its own range,
         as a literal does: folded exactly at its own type's width, its
         value inside the refined target's range satisfies it. A fold that
         wraps, overflows or names a runtime value is None and falls to the
         ordinary "unproven" rejection. Const names cannot be shadowed by a
         local (check_const_shadowing), so the fold reads the const. *)
      let te = match repr (strip_io expected), repr te with
        | TRefinedInt (lo, hi, _),
          ((TI8|TI16|TI32|TI64|TIsize|TU8|TU16|TU32|TU64|TUsize) as base) ->
            (match e.desc with
             | IntLit _ -> te
             | _ ->
                 (match fold_at_ty base e with
                  | Some k when k >= lo && k < hi -> TRefinedInt (k, k + 1, base)
                  | _ -> te))
        | _ -> te
      in
      (* If expected type is io T: check compatibility with T (strip the storage qualifier) *)
      (* GitHub issue #310: append a guard-narrowing hint when THIS exact
         failure shape (an "unproven" value flowing into a refined/proven
         target) names a variable an earlier early-return guard couldn't
         narrow -- see guard_narrow_hints' own comment. Purely additive to
         an error that was already going to fire (same loc, longer text),
         so this cannot change which programs are accepted; scoped to
         messages containing "unproven" so an unrelated unify failure for
         the same variable (a genuine type mismatch, not a missing proof)
         is not given a non-sequitur hint. *)
      (try unify_at e.loc te (strip_io expected)
       with TypeError (eloc, msg) ->
         let hint = match e.desc with
           | Var name when contains_substring msg "unproven" ->
               Hashtbl.find_opt guard_narrow_hints name
           | _ -> None
         in
         (match hint with
          | Some h -> raise (TypeError (eloc, msg ^ " (" ^ h ^ ")"))
          | None -> raise (TypeError (eloc, msg))));
      reject_no_copy_value senv e.loc (strip_io expected);
      check_expected_type_value e.loc e (strip_io expected);
      check_io_ptr_literal_needs_unsafe e.loc e (strip_io expected);
      te

(* -- Flow-sensitive type narrowing ----------------------------------------- *)

(* GitHub issue #310: populates guard_narrow_hints (declared near the top
   of this file, before check_expr, so check_expr's fallback -- defined
   later than negate_cond in this file's dependency order -- can
   read it without a forward reference). When an early-return guard's
   negation can't narrow the fallthrough -- negate_cond returns None (an
   unrecognized shape), or returns Some but the negated shape is an Or at
   the top (from negating an And-guard; collect_bounds' own `go` has no
   Or case, see its comment), or a comparison inside the guard uses `==`
   (whose negation `!=` collect_bounds also has no case for) -- records
   WHY per mentioned variable, reusing negate_cond/collect_bounds' own
   existing shape recognition rather than inventing a second
   classification (this issue's own scope). Consulted by check_expr's
   fallback (the single choke point issue #323 already routes both
   call-argument and let-initializer checking through) when a "cannot
   pass unproven" error names one of these variables, so the message
   explains the actual reason instead of leaving it to be re-derived from
   source. Diagnostics-only: never consulted by narrow_from_cond or any
   other narrowing-DECISION site, so it cannot change which programs are
   accepted -- only appended to an error that was already going to fire. *)
let record_guard_narrow_hints (cond : Ast.expr) =
  let var_of (e : Ast.expr) = match e.desc with Var n -> Some n | _ -> None in
  let rec comparison_vars (e : Ast.expr) acc = match e.desc with
    | BinOp ((And | Or), a, b) -> comparison_vars b (comparison_vars a acc)
    | BinOp ((Ge | Gt | Le | Lt | Eq | Ne), l, r) ->
        List.filter_map var_of [l; r] @ acc
    | _ -> acc
  in
  let rec eq_vars (e : Ast.expr) acc = match e.desc with
    | BinOp (And, a, b) -> eq_vars b (eq_vars a acc)
    | BinOp (Eq, l, r) -> List.filter_map var_of [l; r] @ acc
    | _ -> acc
  in
  let generic_hint n = Printf.sprintf
    "'%s' was the subject of an early-return guard above whose negation \
     is not a condition shape this compiler's narrowing recognizes (e.g. \
     an Or, or an unrecognized comparison) -- wrap this use in an \
     explicit `if (...) { ...; use %s ...; }` instead of relying on the \
     guard's own fallthrough narrowing" n n
  in
  let eq_hint n = Printf.sprintf
    "'%s' was the subject of an early-return guard above using '==', \
     whose negation ('!=') narrows the fallthrough only when the value \
     is an end of the range '%s' already has (GitHub issue #1936: 0 for \
     an unsigned value) -- rewrite the guard using < or >= instead (e.g. \
     `if (%s < N) { return; }`), or wrap this use in an explicit \
     `if (%s ...) { ... }`" n n n n
  in
  (match negate_cond cond with
   | None ->
       List.iter (fun n -> Hashtbl.replace guard_narrow_hints n (generic_hint n))
         (comparison_vars cond [])
   | Some neg ->
       (match neg.desc with
        | BinOp (Or, _, _) ->
            List.iter (fun n -> Hashtbl.replace guard_narrow_hints n (generic_hint n))
              (comparison_vars cond [])
        | _ -> ()));
  List.iter (fun n -> Hashtbl.replace guard_narrow_hints n (eq_hint n))
    (eq_vars cond [])

(* Purely syntactic "does this statement list always return" check, local
   to the range-narrowing pass (kept separate from the resource-flow
   checker's own always_terminates further down in this file -- same
   name, independently scoped, deliberately not shared: this one only
   needs to answer "is the fallthrough path after this branch dead",
   not the resource-flow checker's fuller noreturn-function/Match
   handling, and duplicating a five-line conservative check is lower
   risk than threading a shared helper across two otherwise-unrelated
   passes). Conservative in the safe direction, same as its namesake:
   a loop is never treated as a terminator, and any statement shape not
   explicitly listed returns false. *)
let rec stmt_always_returns (s : Ast.stmt) : bool = match s.desc with
  | Ast.Return _ -> true
  | Ast.If (_, yes, no) ->
      no <> [] && stmt_list_always_returns yes && stmt_list_always_returns no
  | Ast.Block body | Ast.UnsafeBlock body -> stmt_list_always_returns body
  | _ -> false
and stmt_list_always_returns stmts = List.exists stmt_always_returns stmts

(* GitHub issue #184: LetMatch's arms end in `Yield e` (this arm's value)
   or a diverging statement -- but LetMatch's own infer_stmt/check_stmt
   cases reuse `Match`'s ~300-line exhaustiveness/linear-payload engine
   as a black box, by recursing on a synthesized `Match (disc, arms)`
   node (see those cases' own comments). That shared Match engine has no
   notion of "capture this arm's value into a name" -- a bare `Yield e`
   walked through it just evaluates `e` and discards it (correct for an
   ORDINARY `match` statement, where the value genuinely has nowhere to
   go). So LetMatch's own case rewrites each arm's terminal `Yield e`
   into `Expr (Assign (Var name, e))` -- literally reconstructing the
   exact `name = e;` shape the pre-#184 sentinel-rewrite parser hack used
   to produce -- immediately before constructing the synthesized `Match`
   node, so the shared engine sees an ordinary, already-well-understood
   Assign-statement arm and needs no LetMatch-specific awareness at all.
   Purely an internal AST transform: the SOURCE syntax stays the clean
   `Allocated(p) => p;` tail; only the desugared tree handed to Match's
   engine differs. A diverging arm (Return/Break/Continue) has nothing to
   capture and passes through unchanged. Sync rule: llvm_gen.ml's own
   LetMatch codegen case needs the identical rewrite -- see its own copy
   of this function. *)
let rewrite_letmatch_arm_bodies (name : string) (arms : Ast.match_arm list)
    : Ast.match_arm list =
  let rewrite_body stmts =
    match List.rev stmts with
    | { Ast.desc = Ast.Yield e; loc } :: rest ->
        let assign = { Ast.desc = Ast.Assign (
          { Ast.desc = Ast.Var name; loc }, e); loc } in
        List.rev ({ Ast.desc = Ast.Expr assign; loc } :: rest)
    | _ -> stmts (* diverges; nothing to capture *)
  in
  List.map (function
    | Ast.ArmVariant (v, c, b, stmts) -> Ast.ArmVariant (v, c, b, rewrite_body stmts)
    | Ast.ArmWild stmts -> Ast.ArmWild (rewrite_body stmts)
    | Ast.ArmMiss stmts -> Ast.ArmMiss (rewrite_body stmts)
    | Ast.ArmIntLit (ns, stmts) -> Ast.ArmIntLit (ns, rewrite_body stmts)
    | Ast.ArmByteSliceLit (bytes, stmts) ->
        Ast.ArmByteSliceLit (bytes, rewrite_body stmts)
  ) arms

(* -- Statement inference --------------------------------------------------- *)
(* Returns (updated_tyenv, updated_raw_locals).
   tyenv grows with each Let in the current scope.
   raw_locals accumulates every Let type seen (including inside blocks/if/while)
   so that codegen can pre-allocate mutable locals at function entry. *)

let rec infer_stmt senv eenv tyenv fenv ret_ty raw_locals in_loop (s : Ast.stmt)
    : tyenv * ty StringMap.t =
  match s.desc with
  | Break | Continue ->
      if not in_loop then
        raise (TypeError (s.loc, "break/continue outside of a loop"));
      (tyenv, raw_locals)
  | StaticAssert (cond, _) ->
      (* GitHub issue #344: type-check the condition here so a malformed
         one is reported as an ordinary type error at its own source
         location. Whether it is a compile-time CONSTANT, and whether it
         holds, are settled later, in llvm_gen.ml -- only after
         monomorphization has substituted a generic function's type
         parameters, which is the whole reason this is a statement. *)
      let ct = infer_expr senv eenv tyenv fenv cond in
      check_cond cond.loc ct;
      (tyenv, raw_locals)
  | Return None ->
      (match ret_ty with
       | TVoid -> ()
       | _ -> raise (TypeError (s.loc,
           "bare `return;` requires a void return type; this function returns a value -- use `return e;`")));
      (tyenv, raw_locals)
  | Return (Some e) ->
      let _t = check_expr senv eenv tyenv fenv e ret_ty in
      (tyenv, raw_locals)
  | Expr e ->
      reject_guarded_aggregate senv e.loc (infer_expr senv eenv tyenv fenv e);
      (tyenv, raw_locals)
  | Yield e ->
      (* GitHub issue #184: reached when infer_arm_body (the Match case
         below) walks a plain `match` STATEMENT's arm bodies via ordinary
         infer_stmt -- a `Yield e` arm here just means "this arm's value,
         if this were a value-producing context, would be `e`"; a plain
         `match` discards it, so this behaves exactly like `Expr e`.
         LetMatch's own case (below) does NOT reach here for a `Yield`
         arm -- it special-cases the arm bodies itself to CAPTURE the
         yielded value instead of discarding it (see its own comment). *)
      reject_guarded_aggregate senv e.loc (infer_expr senv eenv tyenv fenv e);
      (tyenv, raw_locals)
  | Let (is_mut, name, ty_opt, expr_opt, align_opt) ->
      value_static_identities := StringMap.remove name !value_static_identities;
      invalidate_place_binding name;
      let ty = of_ast_opt ty_opt in
      let init_ty_opt =
        match expr_opt with
        | None ->
            (match repr ty with
             | TIndexedStruct (name, _) when Init_state.owner_prefix name <> None ->
                 raise (TypeError (s.loc, "an owner prefix invariant needs a checked initializer"))
             | _ -> ());
            if not is_mut then
              raise (TypeError (s.loc,
                Printf.sprintf "immutable variable '%s' must have an initializer" name));
            if Types.contains_multiple ty then
              raise (TypeError (s.loc,
                "a multiple(N) value needs an initializer to establish its proof"));
            None
        | Some { desc = StructLit exprs; loc } ->
            (* Struct literal: look up struct name from the type annotation and check each field *)
            if not is_mut then
              raise (TypeError (loc,
                Printf.sprintf "struct literal requires `let mut %s: Name = {...}`" name));
            (match repr ty with
             | (TStruct _ | TIndexedStruct _ | TArray _) as expected ->
                 with_owner_prefix_local_initializer loc (fun () ->
                   with_struct_literal_initializer true (fun () ->
                     ignore (check_expr senv eenv tyenv fenv { desc = StructLit exprs; loc } expected)))
             | _ -> raise (TypeError (loc,
                 "literal { ... } requires a struct or array type annotation")));
            None
        | Some e ->
            (* GitHub issue #323: routed through check_expr, which now
               covers the AddrOf-vs-TRef/TRefMut dispatch this `let` case
               used to duplicate as its own separate match arm (see
               #314/#319's own history: `let core: &FreelistCore(N) =
               &pool.core;`, kernel/lib/growable_pool.tkb) -- check_expr's
               own AddrOf/TRef and AddrOf/TRefMut cases only fire when
               `ty`'s repr actually is TRef/TRefMut, so a `let` annotation
               of any other type (including *T, "not yet migrated" to
               &T/&mut T) still falls through to check_expr's fallback,
               which calls infer_expr's own AddrOf case exactly as this
               file's previous "Some e -> infer_expr ..." general branch
               did for every non-TRef/TRefMut annotation. An existentially-
               typed initializer is also opened before unification the same
               way an existentially-typed call argument was (see
               check_expr's own fallback comment) -- previously unique to
               Call, now shared, though no existing test or kernel/ site
               is known to exercise a Let initializer that would have hit
               either gap. *)
            let et = check_expr senv eenv tyenv fenv e (strip_io ty) in
            (* Same restriction as the struct-literal case just above, but
               for any OTHER struct-typed initializer (a function call
               returning a struct by value, a field/array read, etc.): an
               immutable `let` has no alloca (see llvm_gen.ml's Let(false,
               ...) case), so it has no memory location to hand `.field`
               access a pointer into -- codegen would otherwise emit a
               `getelementptr` directly on the raw aggregate SSA value,
               which is not a pointer and produces invalid LLVM IR. Found
               via linux_user/affine_escape_via_index/affine_escape_via_index.tkb's
               `let proc: Process = open_two();` during GitHub issue #89's
               escape-idiom work; see HISTORY.md. *)
            (match repr et with
             (* `Types.ty` represents both real structs AND enums as
                `TStruct sname` (see Types.of_ast's `TypeNamed s -> TStruct
                s`) -- only names registered in `senv` (populated from
                `StructDef`, not `EnumDef`) are actual structs needing an
                address for field access; an enum value is fine immutable
                (it's just an integer at the LLVM level, see llvm_gen.ml's
                enum_underlying handling). *)
             | TStruct sname when (not is_mut) && StringMap.mem sname senv ->
                 raise (TypeError (e.loc, Printf.sprintf
                   "struct-typed value requires `let mut %s: Name = ...` \
                    (an immutable let has no address for later field access)" name))
             | _ -> ());
            Some et
      in
      (* Proofs are only lost at mutation points, never at annotation
         (gradual-trap-elimination invariant): for an IMMUTABLE binding, a
         weaker annotation must not discard what the initializer proved --
         the value can never change, so keeping the stronger type is sound,
         and no runtime check (trap site) is manufactured out of
         already-proven code. Applies to the two proof-carrying types:
         slice minimum lengths, and refined int ranges -- the latter only
         when the annotation's own type MATCHES the refined value's base
         (generalized from the old i32-only check: a refined int's base
         now determines its storage representation, so an annotation
         naming a DIFFERENT primitive type would change that
         representation, and there the declared type must win, same
         reasoning as before just no longer hardcoded to i32). `let mut`
         keeps the declared type: reassignment can genuinely bring weaker
         values, so the weak type is honest. *)
      let bind_ty =
        if is_mut then ty
        else match init_ty_opt with
          | None -> ty
          | Some et ->
              (match repr ty, repr et with
               | TSlice (el, m1, a), TSlice (_, m2, _) when m2 > m1 -> TSlice (el, m2, a)
               (* `base` is a NESTED field inside the already-repr'd `et`,
                  so it is not itself guaranteed dereferenced (repr only
                  resolves the top-level TVar chain, not fields nested
                  inside a matched constructor) -- must repr it again
                  before comparing, or a base that's still a live
                  TVar(ref(Link TI32)) would structurally disagree with
                  the plain TI32 annotation despite meaning the same type
                  after resolution. Found via a real test regression
                  (Mul/Band chain producing a refined result whose base
                  came from a freshly-unified IntLit type variable). *)
               | t_ann, (TRefinedInt (_, _, base) as r) when t_ann = repr base -> r
               | _ -> ty)
      in
      if contains_stable_owner_value_ty bind_ty then
        raise (TypeError (s.loc,
          "stable owner container storage must be a private mutable global, not a local value"));
      (* Deliberately NOT checked here for is_undetermined: `let x = 1;
         return x;` is entirely ordinary, and the function's OWN return
         type (processed by a LATER statement) is what determines x's
         type -- checking immediately at this Let would reject it as a
         false positive, since later statements haven't run yet. The
         check instead runs once, in infer_func, after the WHOLE body has
         been processed and every constraint has had a chance to fire --
         see check_undetermined_lets. *)
      (match align_opt with
       | Some n -> var_align_bytes := StringMap.add name n !var_align_bytes
       | None -> ());
      locally_bound_names := StringSet.add name !locally_bound_names;  (* issue #214 *)
      record_stmt_binding_type s 0 bind_ty;
      (match is_mut, expr_opt, !active_local_bindings with
       | false, Some init, Some bindings ->
           (match Local_bindings.ids_for_stmt bindings s with
            | id :: _ ->
                let node = Runtime_bounds.Local (id, name, Runtime_bounds.Value) in
                (match bounds_expr_node tyenv init with
                 | Some source -> runtime_bounds := Runtime_bounds.equate node source !runtime_bounds
                 | None -> ());
                (match repr bind_ty with
                 | TSingleton (_, term) ->
                     runtime_bounds := bounds_link !runtime_bounds term (Some node)
                 | _ -> ())
            | [] -> ())
       | _ -> ());
      (match is_mut, expr_opt, !active_local_bindings with
       | false, Some init, Some bindings ->
           (match Local_bindings.ids_for_stmt bindings s with
            | id :: _ -> Hashtbl.replace binding_fact_sources id (init, bind_ty)
            | [] -> ())
       | _ -> ());
      ( StringMap.add name (bind_ty, is_mut) tyenv,
        StringMap.add name bind_ty raw_locals )
  | LetTuple (names, rhs) ->
      (* OWNERSHIP_KERNEL.md 5.9 (GitHub issue #120): destructuring is the
         ONLY tuple elimination. Bindings are immutable; component types
         come from the RHS and are recorded in raw_locals, so kind
         tracking sees unannotated destructured obligations. *)
      let seen = Hashtbl.create 4 in
      List.iter (fun n ->
        if Hashtbl.mem seen n then
          raise (TypeError (s.loc, Printf.sprintf
            "duplicate name '%s' in tuple pattern" n));
        Hashtbl.add seen n ()) names;
      let rt = infer_expr senv eenv tyenv fenv rhs in
      reject_no_copy_value senv rhs.loc rt;
      let comp_tys = match repr rt with
        | TTuple ts -> ts
        | other -> raise (TypeError (rhs.loc, Printf.sprintf
            "destructuring `let (...) = ...` needs a tuple right-hand side, \
             got '%s'" (to_string other)))
      in
      if List.length names <> List.length comp_tys then
        raise (TypeError (s.loc, Printf.sprintf
          "tuple has %d components but the pattern binds %d names"
          (List.length comp_tys) (List.length names)));
      (* Same restriction as Let's immutable-struct rule above: an
         immutable binding has no alloca, so a by-value struct component
         would have no address for later field access. *)
      List.iter (fun t ->
        match repr t with
        | TStruct sname when StringMap.mem sname senv ->
            raise (TypeError (rhs.loc, Printf.sprintf
              "tuple component of struct type '%s' cannot be destructured \
               into an immutable binding (no address for later field \
               access)" sname))
        | _ -> ()) comp_tys;
      List.iter (fun n ->
        locally_bound_names := StringSet.add n !locally_bound_names  (* issue #214 *)
      ) names;
      List.iteri (fun slot ty -> record_stmt_binding_type s slot ty) comp_tys;
      ( List.fold_left2 (fun env n t -> StringMap.add n (t, false) env)
          tyenv names comp_tys,
        List.fold_left2 (fun m n t -> StringMap.add n t m)
          raw_locals names comp_tys )
  | Block stmts ->
      (* Let bindings extend the inner env but do not escape the block *)
      let (_, raw_locals') = fold_stmts_with_future_writes
        (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs in_loop s)
        (tyenv, raw_locals) stmts
      in
      (tyenv, raw_locals')
  | UnsafeBlock stmts ->
      if not (Init_state.assume_init_only_stmts stmts) then
        record_unsafe_authority s.loc;
      (* GitHub issue #315: same as Block, except every statement inside
         is checked with unsafe_depth raised -- the block-granularity
         grant. Both module-scoped grants are restored at this scope
         boundary even when checking a nested statement raises.
         GitHub issue #328: type_checker_lint_active turns on per-statement
         "unnecessary unsafe" tracking (via fold_stmts_with_future_writes,
         above) for every statement inside this scope, including ones
         nested arbitrarily deep in If/While/For/match bodies -- mirrors
         llvm_gen.ml's own UnsafeBlock codegen case exactly, including the
         save/restore (not unconditional on/off): a nested `unsafe { }`
         inside this one must not turn tracking OFF when IT exits. *)
      let was_lint_active = !type_checker_lint_active in
      type_checker_lint_active := true;
      incr unsafe_depth;
      let (_, raw_locals') = Fun.protect ~finally:(fun () ->
        decr unsafe_depth;
        type_checker_lint_active := was_lint_active) (fun () ->
        fold_stmts_with_future_writes
          (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs in_loop s)
          (tyenv, raw_locals) stmts)
      in
      (tyenv, raw_locals')
  | If (cond, then_s, else_s) ->
      let ct = infer_expr senv eenv tyenv fenv cond in
      check_cond cond.loc ct;
      (* Captured NOW, before then_s/else_s's own nested folds below
         (each a fold_stmts_with_future_writes call in its own right)
         overwrite enclosing_future_writes for their own duration -- see
         that function's own comment for why re-reading the ref after
         nested processing would see the wrong (inner) scope's value
         instead of this If's own position in ITS enclosing list. *)
      let future_writes_here = !enclosing_future_writes in
      let then_tyenv = narrow_from_cond senv tyenv cond then_s in
      let (_, rl1) = with_runtime_bounds_branch tyenv cond then_s (fun () ->
        with_exclusion_narrowing tyenv cond
        (Ast.written_names then_s) (fun () ->
          fold_stmts_with_future_writes
            (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs in_loop s)
            (then_tyenv, raw_locals) then_s))
      in
      let (_, rl2) = match negate_cond cond with
        | Some neg -> with_runtime_bounds_branch tyenv neg else_s (fun () ->
            fold_stmts_with_future_writes
              (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs in_loop s)
              (tyenv, rl1) else_s)
        | None -> fold_stmts_with_future_writes
            (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs in_loop s)
            (tyenv, rl1) else_s
      in
      if stmt_list_always_returns then_s then
        (match negate_cond cond with
         | Some neg -> runtime_bounds := Runtime_bounds.condition
             ~node:(bounds_expr_node tyenv) !runtime_bounds neg
             |> Runtime_bounds.without (!runtime_bounds_address_taken @ Runtime_bounds.rebind_names else_s)
         | None -> ());
      (* Early-return-guard narrowing: when the then-branch always
         returns, the code after this WHOLE if/else is reached only on
         the path where `cond` was false -- i.e. exactly the else
         branch's own path, whether else_s is empty (including an
         explicit but empty `else {}`, indistinguishable from "no else"
         both at the AST level and semantically), non-empty, or absent
         entirely (else_s = [] either way). narrow_from_cond's kill
         source is else_s itself, not then_s and not [] unconditionally
         -- exactly mirroring then_tyenv's own kill discipline just
         above, so a write inside a real else branch still correctly
         invalidates the proof for whatever follows, the same way a
         write inside `then_s` already invalidates then_tyenv's proof
         for code inside the then-branch. negate_cond returning None
         (an unrecognized condition shape, or one whose negation lands
         on an Or -- see collect_bounds' own header -- this refinement
         system has no single-interval representation for a disjoint
         union of ranges, so an And-shaped guard's negated Or cannot
         narrow anything) falls back to today's exact behavior.

         GitHub issue #296: this continuation environment survives into
         arbitrarily many SIBLING statements after this whole if, unlike
         then_tyenv's own narrowing above (used only for checking
         statements INSIDE then_s itself, in the same List.fold_left
         that re-threads the environment after each statement, so a
         write anywhere inside then_s is checked against then_s's own
         kill set first). Originally restricted to IMMUTABLE bindings
         only, found the hard way against real kernel code
         (kernel/drivers/net/virtio_net.tkb's `if (initialized != 0) {
         return Failed; } initialized = 1;` init-guard idiom broke on
         the first whole-kernel build after this feature was first
         added): a later plain assignment to a narrowed MUTABLE variable
         was checked against the stale narrowed type instead of its
         declared type, rejecting the plainly-valid assignment. Now uses
         enclosing_future_writes (set by this If's own enclosing
         statement-list fold, see that ref's own comment) instead of a
         blanket mutability filter: a mutable binding keeps its
         narrowing into the continuation exactly when no statement
         anywhere in the SAME enclosing list writes to it, which covers
         virtio_net.tkb's shape (the write is caught, narrowing is
         correctly dropped for `initialized`) while still letting a
         mutable variable that is never reassigned after the guard (the
         actual common case, and the whole point of this feature) keep
         its narrowing. Applied to ALL bindings, not just mutable ones,
         since it strictly subsumes the old immutable case (an
         immutable name can never appear in written_names from an
         ordinary reassignment, only from a same-name shadowing `let`
         re-declaration -- which SHOULD also invalidate the old
         narrowing, a latent gap the old mutability-only filter never
         covered either). *)
      let filter_by_future_writes env =
        StringMap.mapi (fun name entry ->
          if StringSet.mem name future_writes_here then
            match StringMap.find_opt name tyenv with
            | Some original when entry <> original -> original
            | _ -> entry
          else entry
        ) env
      in
      let continuation_tyenv =
        if stmt_list_always_returns then_s then begin
          record_guard_narrow_hints cond;  (* GitHub issue #310 *)
          match negate_cond cond with
          | Some neg ->
              filter_by_future_writes (narrow_from_cond senv tyenv neg else_s)
          | None -> tyenv
        end else tyenv
      in
      (if stmt_list_always_returns then_s then
        match negate_cond cond with
        | Some neg ->
            let killed = Ast.written_names else_s
              @ StringSet.elements future_writes_here in
            let additions = exclusion_additions tyenv neg killed |> IntMap.map snd in
            active_binding_exclusions := IntMap.union (fun _ old added ->
              Some (merge_exclusions old added))
              !active_binding_exclusions additions
        | None -> ());
      (continuation_tyenv, rl2)
  | While (cond, body) ->
      let ct = infer_expr senv eenv tyenv fenv cond in
      check_cond cond.loc ct;
      (* GitHub issue #313: narrow_from_cond already computes exactly the
         soundness condition a `while` needs and no more -- its own kill
         set (Ast.written_names body) excludes any name written ANYWHERE
         in the body, not just before the narrowed use, which is
         precisely "the loop body provably never reassigns it at all"
         (the narrower first version this issue's own text calls out,
         avoiding the harder "not reassigned between the narrowed use and
         the next condition re-check" analysis a per-iteration narrowing
         would need). No new soundness analysis needed: `if`'s own use of
         this same function already established it's sound for exactly
         this kill rule, and a `while` condition holding for the ENTIRE
         body on every iteration is the same "cond implies these bounds
         for every statement that follows, up to the next write" fact
         `if`'s then-branch already relies on -- only reachable body
         statements differ (loop body vs. then-branch), not the
         underlying reasoning. Only applies to the BODY; the tyenv
         returned after the loop for the fallthrough stays unnarrowed
         (the condition is false there, a different, unrelated fact).
         Sync rule: llvm_gen.ml's own While codegen case now applies the
         same apply_narrowing/apply_narrowing_mut calls narrow_from_cond
         itself wraps, for the same reason #311/#312 needed the matching
         update -- without it this would be a real trap-site
         regression risk (proving more here without codegen eliding the
         matching check). *)
      (* GitHub issue #770: the condition is assumed for the body up to
         the first statement that may write, alias or rebind a narrowed
         name, not only when the body never writes it at all. Narrow
         with an empty kill set, then, before each top-level body
         statement, put back the unnarrowed entry of every still-narrowed
         name that statement writes (Ast.written_names [s]). The fact is
         dropped for the WHOLE writing statement, including uses inside
         it that precede the write, so it is conservative; a write after
         the last use is harmless because the back edge re-tests the
         condition. A name restored once stays restored (a same-name
         `let` shadow is itself a write, so its fresh binding is never
         touched). Sync rule: llvm_gen.ml's While case restores the same
         names before the same statements. *)
      (* GitHub issue #797: the runtime_bounds family (`i < s.len` for a
         runtime-length slice) follows the same rule. The condition's
         facts enter with only the address-taken kill set, and
         fold_stmts_with_future_writes already drops, before each
         statement, every fact on a name that statement rebinds
         (Runtime_bounds.rebind_names [s], which includes the slice
         binding itself). Codegen consumes the per-location proof, so
         llvm_gen.ml needs no matching change for this family. *)
      let narrowed_tyenv = narrow_from_cond senv tyenv cond [] in
      let still_narrowed = ref (StringMap.fold (fun name entry acc ->
          match StringMap.find_opt name tyenv with
          | Some original when original <> entry -> StringSet.add name acc
          | _ -> acc) narrowed_tyenv StringSet.empty) in
      let runtime_live = ref (List.fold_left (fun acc (a, _, b) ->
          List.fold_left (fun acc -> function
            | Runtime_bounds.Local (_, n, _) -> StringSet.add n acc
            | Runtime_bounds.Static _ -> acc) acc [a; b])
        StringSet.empty
        (Runtime_bounds.condition ~node:(bounds_expr_node tyenv)
           Runtime_bounds.empty cond)) in
      let invalidate_before env (s : Ast.stmt) =
        let written = Ast.written_names [s] in
        List.iter (fun name ->
          if StringSet.mem name !runtime_live || StringSet.mem name !still_narrowed
          then begin
            runtime_live := StringSet.remove name !runtime_live;
            while_fact_drops := (name, s.loc) :: !while_fact_drops
          end) (List.sort_uniq compare (written @ Runtime_bounds.rebind_names [s]));
        List.fold_left (fun env name ->
          if StringSet.mem name !still_narrowed then begin
            still_narrowed := StringSet.remove name !still_narrowed;
            match StringMap.find_opt name tyenv with
            | Some original -> StringMap.add name original env
            | None -> env
          end else env) env written
      in
      let saved_drops = !while_fact_drops in
      let (_, raw_locals') =
        Fun.protect ~finally:(fun () -> while_fact_drops := saved_drops)
          (fun () ->
            with_runtime_bounds_branch tyenv cond [] (fun () ->
              with_exclusion_narrowing tyenv cond
                (Ast.written_names body) (fun () ->
                  fold_stmts_with_future_writes
                    (fun (env, locs) s ->
                      infer_stmt senv eenv (invalidate_before env s) fenv ret_ty locs true s)
                    (narrowed_tyenv, raw_locals) body)))
      in
      (tyenv, raw_locals')
  | For (name, ty_opt, lo_expr, hi_expr, body) ->
      (match hi_expr.desc with
       | IntLit _ -> exclusive_end_literals := hi_expr :: !exclusive_end_literals
       | _ -> ());
      let lo_ty = infer_expr senv eenv tyenv fenv lo_expr in
      let hi_ty = infer_expr senv eenv tyenv fenv hi_expr in
      (* The loop counter's base follows the BOUNDS' own type, instead of
         hardcoding TI32 (the same generalization already applied to
         min/max/Band/Mod/narrowing) -- unify lo/hi against EACH OTHER via
         canon_ty, mirroring min/max's Call case exactly. This was a real,
         found gap, not just a style choice: `for i in 0..<s.len` (s.len:
         TUsize) previously failed outright with "cannot unify usize with
         i32", because the OLD unconditional `unify_at ... TI32` forced
         both bounds to already be i32-compatible before any of
         TRefinedInt's leniency into TI32 could apply -- a bare (non
         -refined) TUsize has no such leniency rule. Fixed by unifying the
         bounds against each other instead, exactly like every other
         refinement-producing site in this file. *)
      let base_raw = canon_ty lo_ty in
      unify_at hi_expr.loc base_raw (canon_ty hi_ty);
      (* Explicit annotation (`for i: u8 in ...`): pins base_raw
         IMMEDIATELY, same as any other concrete-type unification --
         after this, base_raw is no longer a candidate for the deferred
         "still unresolved" path below at all. A conflicting bound (e.g.
         `for i: u8 in 0..<n` where n: u16) surfaces as an ordinary
         "cannot unify" error here, same as anywhere else a concrete type
         mismatch is caught. *)
      (match ty_opt with
       | Some ann_ty -> unify_at lo_expr.loc base_raw (of_ast ann_ty)
       | None -> ());
      (* Deliberately NOT validated/defaulted yet when there's no
         annotation: base_raw may still be resolved by how `name` is used
         INSIDE the body below (e.g. passed to a function with a
         concrete-typed parameter), exactly like ordinary HM inference
         lets a shared unification variable be pinned by any later
         constraint. Deferred to the check after the body, mirroring
         check_undetermined_lets's identical "let later constraints run
         first" reasoning. NOTE (see CLAUDE.md): for the single most
         common shape, `for i in 0..<4` with both bounds bare literals,
         this deferral has NO effect in practice, because such bounds get
         wrapped in TRefinedInt below, whose subtyping into a concrete
         type ignores the base field entirely -- the annotation syntax
         (`ty_opt`) is precisely the fix for that residual gap. *)
      (* Refine to TRefinedInt when both bounds are compile-time integers:
         a literal, or the name of a Const_env global constant (sound because
         check_const_shadowing rejects any local reusing a constant name).
         An explicitly typed counter may additionally use folded addition,
         subtraction, and multiplication over those constants: its base is already intentional,
         so this gains proof precision without changing the deferred type
         inference behavior of an unannotated compound-bound loop.
         For runtime variables, conservatively use the bounds' own base.
         Sync rule: llvm_gen.ml's For case makes the same decision through
         the same resolver choice; keep them identical. *)
      let const_bounds = match ty_opt with
        | Some _ ->
            (fold_at_base base_raw lo_expr,
             fold_at_base ~bound:true base_raw hi_expr)
        | None ->
            (* #961: the counter's base is not resolved yet; the native
               reading is re-checked at the resolved base after the body
               (check_for_bound_at_base below). *)
            (* fold-not-proof: validated at the base after the body. *)
            (Const_env.bound_value lo_expr, Const_env.bound_value hi_expr)
      in
      (* fold-not-proof: the annotation check below rejects a bound that
         does not fit, read as written (#956 keeps the proof above at the
         base's width). *)
      let written_bounds = match ty_opt with
        | Some _ -> (Const_env.folded_value lo_expr, Const_env.folded_value hi_expr)
        | None -> const_bounds
      in
      (* If both bounds are compile-time constants AND an explicit
         annotation was given, validate the bounds actually fit the
         annotated base -- a bare-literal bound has no inherent width of
         its own, so without this check `for i: u8 in 0..<300` would
         silently construct TRefinedInt(0, 300, TU8), wrapping around at
         codegen time exactly like the {lo..<hi as base} surface syntax's
         own bound check exists to prevent (see check_refined_base_range
         in parser.mly, sync rule -- same reasoning, different
         representation and call site). *)
      (match ty_opt, written_bounds with
       | Some _, (Some lo_v, Some hi_v) ->
           check_for_annotation_range lo_expr.loc lo_v hi_v (repr base_raw)
       | _ -> ());
      let idx_ty = match const_bounds with
        | Some lo_v, Some hi_v -> TRefinedInt (lo_v, hi_v, base_raw)
        | (lo_c, _) ->
            (* GitHub issue #312: hi_expr may not resolve via Const_env
               (a syntactic constant) yet already carry a proven
               TRefinedInt of its own (e.g. a runtime parameter `limit:
               {0..<N as usize}`) -- reuse that proof for the counter's
               own upper bound instead of falling back to the unrefined
               base. The lower bound comes from const_bounds' own lo_c
               when lo_expr IS a constant (the common `0..<limit` shape);
               when lo_expr is ALSO non-constant, its own inferred type
               is checked the same way. No useful lower bound at all
               (neither side provable) keeps today's unrefined behavior,
               matching this issue's own scoping note that a
               contributes-nothing bound stays as before.
               Sync rule: llvm_gen.ml's For case makes the same decision
               independently (via gen_expr's own returned type for
               hi_expr, mirroring the Const_env.bound_value sync just
               above); keep them identical. *)
            (match repr hi_ty with
             | TRefinedInt (_, hi_hi, hi_base) when repr hi_base = repr base_raw ->
                 let lo = match lo_c with
                   | Some lo_v -> Some lo_v
                   | None ->
                       (match repr lo_ty with
                        | TRefinedInt (lo_lo, _, lo_base) when repr lo_base = repr base_raw ->
                            Some lo_lo
                        | _ -> None)
                 in
                 (match lo with
                  | Some lo_v -> TRefinedInt (lo_v, hi_hi, base_raw)
                  | None -> base_raw)
             | _ -> base_raw)
      in
      (* Loop variable is immutable (Imm binding, no reassignment). Does not escape the loop.
         Also register under the mangled "__for_<name>" key: llvm_gen.ml's
         collect_lets pre-allocates the counter's own storage under that
         name, and resolve_local_ast looks types up by exactly this key --
         without this second binding, the counter's alloca would silently
         fall back to i32 regardless of what idx_ty says here. *)
      locally_bound_names := StringSet.add name !locally_bound_names;  (* issue #214 *)
      let body_env = StringMap.add name (idx_ty, false) tyenv in
      let raw_locals = StringMap.add ("__for_" ^ name) idx_ty raw_locals in
      (* The generated loop comparison proves counter < its captured upper
         value. Use the same graph and binding IDs as branch contracts;
         immutable counters can still be shadowed by another declaration. *)
      let saved_bounds = !runtime_bounds in
      (match !active_local_bindings, bounds_expr_node tyenv hi_expr with
       | Some bindings, Some upper ->
           (match List.nth_opt (Local_bindings.ids_for_stmt bindings s) 1 with
            | Some id ->
                let counter = Runtime_bounds.Local (id, name, Runtime_bounds.Value) in
                runtime_bounds := Runtime_bounds.add counter Ast.WhereLt upper !runtime_bounds
            | None -> ())
       | _ -> ());
      runtime_bounds := Runtime_bounds.without
        (!runtime_bounds_address_taken @ Runtime_bounds.rebind_names body) !runtime_bounds;
      let (_, raw_locals') = Fun.protect
        ~finally:(fun () -> runtime_bounds := saved_bounds) (fun () ->
          fold_stmts_with_future_writes
            (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs true s)
            (body_env, raw_locals) body)
      in
      (* NOW validate base_raw: the body has had its full chance to pin it
         (via a shared TVar reference nested inside idx_ty/raw_locals' --
         mutating the ref cell in place propagates to the already-stored
         value, same reasoning as check_undetermined_lets). If STILL
         unresolved, this is a HARD ERROR, not a silent i32 default: now
         that `for i: T in ...` exists as an explicit escape hatch, there
         is no reason left to guess -- exactly the same reasoning as
         let/let mut's own "Undetermined ... Types Are a Compile Error"
         rule, applied here now that the annotation syntax closes the gap
         that rule used to leave open for loop counters specifically. If
         resolved to something CONCRETE but non-integer (e.g. `for i in
         0..<true`), raise a different, more specific error instead. *)
      (match repr base_raw with
       | TVar { contents = Unbound _ } ->
           raise (TypeError (lo_expr.loc, Printf.sprintf
             "cannot determine a concrete type for for-loop counter '%s': \
              add an explicit type annotation (e.g. `for %s: i32 in ...`) \
              -- this language does not default an undetermined integer type"
             name name))
       | _ -> ());
      (match repr base_raw with
       | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64 | TIsize | TUsize -> ()
       | _ -> raise (TypeError (lo_expr.loc,
           Printf.sprintf "for-loop bounds must be an integer type, got '%s'"
             (to_string base_raw))));
      (* GitHub issue #961: an unannotated counter's constant bounds were
         read natively before its base was known; the counter's range is
         sound only if each one is the machine value at that base.
         `for i in 0..<0xFFFFFFFFFFFFFFFF` on u64 read the bound as -1,
         an empty range that passed every refined argument while the
         machine loop ran 2^64 - 1 times. llvm_gen.ml's For reads the
         bounds at the resolved base (Type_inf.bound_at_base), which
         agrees with the native reading exactly when this check passes. *)
      (if ty_opt = None then
         let check_bound ~bound e v =
           match v with
           | Some k when bound_at_base ~bound base_raw e <> Some k ->
               raise (TypeError (e.Ast.loc, Printf.sprintf
                 "for-loop bound has no exact value at the counter's type \
                  '%s' (it reads as %d); write a bound the type holds"
                 (to_string (repr base_raw)) k))
           | _ -> () in
         check_bound ~bound:false lo_expr (fst const_bounds);
         check_bound ~bound:true hi_expr (snd const_bounds));
      record_stmt_binding_type s 0 idx_ty;
      record_stmt_binding_type s 1 idx_ty;
      (tyenv, raw_locals')

  | ForEach (name, se, body) ->
      let st = infer_expr senv eenv tyenv fenv se in
      (match repr st with
       | TSlice (el, _, _) ->
           (* Element is an immutable per-iteration value of the element type. *)
           locally_bound_names := StringSet.add name !locally_bound_names;  (* issue #214 *)
           record_stmt_binding_type s 0 TUsize;
           record_stmt_binding_type s 1 el;
           let body_env = StringMap.add name (el, false) tyenv in
           let (_, raw_locals') = fold_stmts_with_future_writes
             (fun (env, locs) s -> infer_stmt senv eenv env fenv ret_ty locs true s)
             (body_env, raw_locals) body
           in
           (tyenv, raw_locals')
       | t ->
           raise (TypeError (se.loc,
             Printf.sprintf
               "for-in iterates over a slice, got '%s' (write `arr as []T` \
                to iterate an array)" (to_string t))))

  | Match (disc, arms)
    when List.exists (function Ast.ArmMiss _ -> true | _ -> false) arms ->
      (* GitHub issue #608: checked integer-to-enum match,
         `match n as E { E::V => {...} ... miss => {...} }`. The cast in
         the discriminant is not evaluated as a cast (no trap): the
         integer is switched on directly and a value naming no variant
         takes the `miss` arm. Every variant needs its own arm so that a
         new variant forces a new decode; `_` would hide that, so it is
         rejected here. *)
      let (inner, ename) = match disc.desc with
        | Cast (Ast.TypeNamed en, inner) when StringMap.mem en eenv -> (inner, en)
        | _ -> raise (TypeError (disc.loc,
            "a 'miss' arm needs a checked integer-to-enum discriminant \
             `match n as Enum { ... }`"))
      in
      let (_, enum_variants, is_ne) = StringMap.find ename eenv in
      if is_ne then
        raise (TypeError (disc.loc, Printf.sprintf
          "'miss' needs an exhaustive enum; non-exhaustive enum '%s' accepts \
           every integer, so match on `n as %s` with a '_' arm instead"
          ename ename));
      let it = infer_expr senv eenv tyenv fenv inner in
      let base = match repr it with
        | (TI8|TI16|TI32|TI64|TU8|TU16|TU32|TU64|TIsize|TUsize) as b -> b
        | TRefinedInt (_, _, b) -> b
        | t -> raise (TypeError (inner.loc, Printf.sprintf
            "`match n as %s` needs a primitive integer n, got '%s'"
            ename (to_string t)))
      in
      List.iter (fun (vname, value) ->
        if not (int_value_fits_base value base) then
          raise (TypeError (inner.loc, Printf.sprintf
            "'%s::%s' = %d does not fit '%s'; narrow or widen n first"
            ename vname value (to_string base)))
      ) enum_variants;
      let covered = Hashtbl.create 4 in
      let misses = ref 0 in
      let raw_locals' = List.fold_left (fun rl arm ->
        let body = match arm with
          | Ast.ArmVariant (aname, vname, binding, body) ->
              if aname <> ename then
                raise (TypeError (s.loc, Printf.sprintf
                  "arm type '%s' does not match discriminant '%s'" aname ename));
              if binding <> None then
                raise (TypeError (s.loc, Printf.sprintf
                  "numeric enum case '%s::%s' has no payload" ename vname));
              if not (List.mem_assoc vname enum_variants) then
                raise (TypeError (s.loc, Printf.sprintf
                  "unknown variant '%s::%s'" ename vname));
              if Hashtbl.mem covered vname then
                raise (TypeError (s.loc, Printf.sprintf
                  "duplicate match arm '%s::%s'" ename vname));
              Hashtbl.replace covered vname ();
              body
          | Ast.ArmMiss body ->
              incr misses;
              if !misses > 1 then
                raise (TypeError (s.loc, "duplicate 'miss' match arm"));
              body
          | Ast.ArmWild _ ->
              raise (TypeError (s.loc, Printf.sprintf
                "`match n as %s` cannot use '_': name every variant and \
                 put the no-variant case in 'miss'" ename))
          | Ast.ArmIntLit _ | Ast.ArmByteSliceLit _ ->
              raise (TypeError (s.loc, Printf.sprintf
                "`match n as %s` arms must name variants of '%s' or 'miss'"
                ename ename))
        in
        let (_, rl') = fold_stmts_with_future_writes
          (fun (env, locs) stmt ->
            infer_stmt senv eenv env fenv ret_ty locs in_loop stmt)
          (tyenv, rl) body
        in
        rl'
      ) raw_locals arms in
      List.iter (fun (vname, _) ->
        if not (Hashtbl.mem covered vname) then
          raise (TypeError (s.loc, Printf.sprintf
            "non-exhaustive match: '%s::%s' not covered" ename vname))
      ) enum_variants;
      (tyenv, raw_locals')
  | Match (disc, arms) ->
      (* GitHub issue #1651 (D67): `match *p` through a `&V` reference. *)
      let through_reference = match disc.desc with
        | Deref ({ desc = Var _; _ } as pointer) ->
            (match repr (infer_expr senv eenv tyenv fenv pointer) with
             | TRef v -> (match repr v with TVariant _ -> Some v | _ -> None)
             | _ -> None)
        | _ -> None in
      let dt = match through_reference with
        | Some v ->
            Hashtbl.replace match_through_reference (loc_key disc.loc) ();
            v
        | None -> infer_expr senv eenv tyenv fenv disc in
      let infer_arm_body env rl body =
        let (_, rl') = fold_stmts_with_future_writes
          (fun (env, locs) stmt ->
            infer_stmt senv eenv env fenv ret_ty locs in_loop stmt)
          (env, rl) body
        in
        rl'
      in
      (match repr dt with
       | TStruct ename when StringMap.mem ename eenv ->
           let (_, enum_variants, is_ne) = StringMap.find ename eenv in
           let has_wild = ref false in
           let covered = Hashtbl.create 4 in
           let raw_locals' = List.fold_left (fun rl arm ->
             match arm with
             | Ast.ArmVariant (aname, vname, binding, body) ->
                 if aname <> ename then
                   raise (TypeError (s.loc, Printf.sprintf
                     "arm type '%s' does not match discriminant '%s'"
                     aname ename));
                 if binding <> None then
                   raise (TypeError (s.loc, Printf.sprintf
                     "numeric enum case '%s::%s' has no payload" ename vname));
                 (match List.assoc_opt vname enum_variants with
                  | None -> raise (TypeError (s.loc, Printf.sprintf
                      "unknown variant '%s::%s'" ename vname))
                  | Some _ -> ());
                 Hashtbl.replace covered vname ();
                 infer_arm_body tyenv rl body
             | Ast.ArmMiss _ ->
                 raise (TypeError (s.loc,
                   "a 'miss' arm is only legal in `match n as Enum`"))
             | Ast.ArmWild body ->
                 has_wild := true;
                 infer_arm_body tyenv rl body
             | Ast.ArmIntLit (lits, _) ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "match arm literal '%s' cannot be used against enum discriminant '%s'"
                   (String.concat " | " (List.map string_of_int lits)) ename))
             | Ast.ArmByteSliceLit _ ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "byte-slice literal match arm cannot be used against enum discriminant '%s'"
                   ename))
           ) raw_locals arms in
           if is_ne then begin
             if not !has_wild then
               raise (TypeError (s.loc, Printf.sprintf
                 "non-exhaustive enum '%s' requires a '_' wildcard arm" ename))
           end else if not !has_wild then
             List.iter (fun (vname, _) ->
               if not (Hashtbl.mem covered vname) then
                 raise (TypeError (s.loc, Printf.sprintf
                   "non-exhaustive match: '%s::%s' not covered" ename vname))
             ) enum_variants;
           (tyenv, raw_locals')
       | TVariant (vtype, variant_args, variant_targs) ->
           record_generic_variant_site s.loc vtype variant_targs;
           let cases = match Hashtbl.find_opt variant_defs vtype with
             | Some cases -> cases
             | None -> raise (TypeError (disc.loc, Printf.sprintf
                 "unknown variant type '%s'" vtype))
           in
           let has_wild = ref false in
           let covered = Hashtbl.create 4 in
           let open_payload schema =
             let scope = create_static_scope () in
             (* GitHub issue #345: bind this variant's own declared static
                parameters to the SCRUTINEE's actual static arguments
                before resolving the payload schema through `scope`. That
                is what carries the brand out of the match: opening
                `TakeResult[&pool_a]` yields `Owner[&pool_a, _]`, so
                handing it to a function expecting `Owner[&pool_b, _]` is
                the ordinary static-value mismatch. Substitution, not
                fresh binding -- unlike the constructor side, where
                nothing names them yet. *)
             (match Hashtbl.find_opt variant_params vtype with
              | None -> ()
              | Some params ->
                  if List.length params <> List.length variant_args then
                    raise (TypeError (disc.loc, Printf.sprintf
                      "variant '%s' expects %d static argument(s), got %d"
                      vtype (List.length params) (List.length variant_args)));
                  List.iter2 (fun (name, _sort) arg -> bind_static scope name arg)
                    params variant_args);
             (* A type argument standing for the payload carries its
                existentials as resolved types, not schema syntax; they
                open the same way, so `Place(exists p. ...)`'s Full(x)
                binds x as an ordinary variant's payload would. *)
             let rec open_resolved t =
               match repr t with
               | TExists (name, _, binder, body) ->
                   open_resolved
                     (Types.subst_in_ty binder (rigid_static name) body)
               | t -> t
             in
             let rec open_exists = function
               | Ast.TypeExists (name, _, body) ->
                   bind_static scope name (rigid_static name);
                   open_exists body
               | ty -> open_resolved (of_ast_in_decl_scope scope ty)
             in
             with_variant_type_args vtype variant_targs
               (fun () -> open_exists schema)
           in
           let raw_locals' = List.fold_left (fun rl (arm_index, arm) ->
             match arm with
             | Ast.ArmVariant (aname, cname, binding, body) ->
                 if aname <> vtype then
                   raise (TypeError (s.loc, Printf.sprintf
                     "arm type '%s' does not match discriminant '%s'"
                     aname vtype));
                 if Hashtbl.mem covered cname then
                   raise (TypeError (s.loc, Printf.sprintf
                     "duplicate match arm '%s::%s'" vtype cname));
                 Hashtbl.add covered cname ();
                 let payload = match List.assoc_opt cname cases with
                   | None -> raise (TypeError (s.loc, Printf.sprintf
                       "unknown case '%s::%s'" vtype cname))
                   | Some payload -> payload
                 in
                 (match payload, binding with
                  | None, None -> infer_arm_body tyenv rl body
                  | None, Some _ -> raise (TypeError (s.loc, Printf.sprintf
                      "variant case '%s::%s' has no payload" vtype cname))
                  | Some _, None -> raise (TypeError (s.loc, Printf.sprintf
                      "variant case '%s::%s' must bind its payload" vtype cname))
                  | Some schema, Some Ast.PayloadIgnore ->
                      let payload_ty = open_payload schema in
                      if is_linear_payload_ty payload_ty then
                        raise (TypeError (s.loc, Printf.sprintf
                          "linear variant payload '%s::%s(_)' cannot be ignored"
                          vtype cname));
                      infer_arm_body tyenv rl body
                  | Some schema, Some (Ast.PayloadBind (name, is_mutable)) ->
                      if Const_env.find name <> None then
                        raise (TypeError (s.loc, Printf.sprintf
                          "'%s' shadows a global constant of the same name" name));
                      if StringMap.mem name tyenv then
                        raise (TypeError (s.loc, Printf.sprintf
                          "variant payload binding '%s' shadows an existing value; choose a fresh arm-local name"
                          name));
                      let payload_ty = open_payload schema in
                      let payload_ty = match through_reference with
                        | None -> payload_ty
                        | Some _ ->
                            if is_mutable then
                              raise (TypeError (s.loc, Printf.sprintf
                                "a payload matched through a reference is borrowed; \
                                 '%s' cannot be a `mut` binding" name));
                            (match struct_instance (repr payload_ty) with
                             | Some _ -> TRef payload_ty
                             | None -> payload_ty) in
                      (match struct_instance (repr payload_ty) with
                       | Some (packet, _) when Init_state.owner_prefix packet <> None ->
                           let id = Option.bind !active_local_bindings (fun bindings ->
                             Local_bindings.id_for_arm bindings s.loc arm_index) in
                           Option.iter (fun id -> Hashtbl.replace active_binding_types id payload_ty) id
                       | _ -> ());
                      locally_bound_names := StringSet.add name !locally_bound_names;
                      Expr_types.record_arm s.loc arm_index payload_ty;
                      let env = StringMap.add name (payload_ty, is_mutable) tyenv in
                      (* The binder is arm-local, unlike ordinary `let`
                         entries accumulated in the function-wide raw-local
                         map. Resource checking reopens the case schema for
                         this arm instead of flattening disjoint binders by
                         name. *)
                      infer_arm_body env rl body)
             | Ast.ArmMiss _ ->
                 raise (TypeError (s.loc,
                   "a 'miss' arm is only legal in `match n as Enum`"))
             | Ast.ArmWild body ->
                 if !has_wild then
                   raise (TypeError (s.loc,
                     "duplicate '_' wildcard match arm"));
                 has_wild := true;
                 if Hashtbl.find_opt variant_kinds vtype = Some Ast.KindLinear then
                   raise (TypeError (s.loc, Printf.sprintf
                     "linear variant '%s' cannot use a wildcard arm because it could hide an unconsumed payload"
                     vtype));
                 infer_arm_body tyenv rl body
             | Ast.ArmIntLit (lits, _) ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "match arm literal '%s' cannot be used against variant discriminant '%s'"
                   (String.concat " | " (List.map string_of_int lits)) vtype))
             | Ast.ArmByteSliceLit _ ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "byte-slice literal match arm cannot be used against variant discriminant '%s'"
                   vtype))
           ) raw_locals (List.mapi (fun i arm -> i, arm) arms) in
           if not !has_wild then
             List.iter (fun (cname, _) ->
               if not (Hashtbl.mem covered cname) then
                 raise (TypeError (s.loc, Printf.sprintf
                   "non-exhaustive match: '%s::%s' not covered" vtype cname))
             ) cases;
           (tyenv, raw_locals')
       | (TI8|TI16|TI32|TI64|TU8|TU16|TU32|TU64|TIsize|TUsize
          | TRefinedInt (_, _, _)) as int_ty ->
           (* Literal-integer match (GitHub issue #151). A `_` wildcard is
              always mandatory here, unlike enum/variant above: an
              integer's value space is never exhaustively listable, so
              there is no "every case covered, no wildcard needed" path
              analogous to a closed variant/exhaustive enum. *)
           let base_ty = match int_ty with
             | TRefinedInt (_, _, b) -> b
             | b -> b
           in
           let has_wild = ref false in
           let seen = Hashtbl.create 4 in
           let raw_locals' = List.fold_left (fun rl arm ->
             match arm with
             | Ast.ArmIntLit (lits, body) ->
                 List.iter (fun lit ->
                   if Hashtbl.mem seen lit then
                     raise (TypeError (s.loc, Printf.sprintf
                       "duplicate match arm literal '%d'" lit));
                   Hashtbl.replace seen lit ();
                   check_match_int_literal_range s.loc lit base_ty
                 ) lits;
                 infer_arm_body tyenv rl body
             | Ast.ArmMiss _ ->
                 raise (TypeError (s.loc,
                   "a 'miss' arm is only legal in `match n as Enum`"))
             | Ast.ArmWild body ->
                 if !has_wild then
                   raise (TypeError (s.loc,
                     "duplicate '_' wildcard match arm"));
                 has_wild := true;
                 infer_arm_body tyenv rl body
             | Ast.ArmVariant (aname, _, _, _) ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "match arm '%s::...' cannot be used against a primitive integer discriminant"
                   aname))
             | Ast.ArmByteSliceLit _ ->
                 raise (TypeError (s.loc,
                   "byte-slice literal match arm cannot be used against a primitive integer discriminant"))
           ) raw_locals arms in
           if not !has_wild then
             raise (TypeError (s.loc,
               "match on a primitive integer type requires a '_' wildcard arm \
                (an integer's value space cannot be exhaustively listed)"));
           (tyenv, raw_locals')
       | TSlice (TU8, minimum, _) ->
           let has_wild = ref false in
           let seen = Hashtbl.create 4 in
           let raw_locals' = List.fold_left (fun rl arm ->
             match arm with
             | Ast.ArmByteSliceLit (bytes, body) ->
                 if String.length bytes < minimum then
                   raise (TypeError (s.loc, Printf.sprintf
                     "byte-slice pattern bs%S has length %d but the discriminant has proven minimum length %d"
                     bytes (String.length bytes) minimum));
                 if Hashtbl.mem seen bytes then
                   raise (TypeError (s.loc, Printf.sprintf
                     "duplicate byte-slice match arm bs%S" bytes));
                 Hashtbl.add seen bytes ();
                 infer_arm_body tyenv rl body
             | Ast.ArmMiss _ ->
                 raise (TypeError (s.loc,
                   "a 'miss' arm is only legal in `match n as Enum`"))
             | Ast.ArmWild body ->
                 if !has_wild then
                   raise (TypeError (s.loc,
                     "duplicate '_' wildcard match arm"));
                 has_wild := true;
                 infer_arm_body tyenv rl body
             | Ast.ArmVariant (aname, _, _, _) ->
                 raise (TypeError (s.loc, Printf.sprintf
                   "match arm '%s::...' cannot be used against a byte-slice discriminant"
                   aname))
             | Ast.ArmIntLit _ ->
                 raise (TypeError (s.loc,
                   "integer literal match arm cannot be used against a byte-slice discriminant"))
           ) raw_locals arms in
           if not !has_wild then
             raise (TypeError (s.loc,
               "match on a byte-slice type requires a '_' wildcard arm"));
           (tyenv, raw_locals')
       | t -> raise (TypeError (disc.loc, Printf.sprintf
           "match requires an enum, variant, primitive integer, or []u8 type, got '%s'" (to_string t))))
  | LetMatch (is_mut, name, ty_opt, disc, arms) ->
      (* GitHub issue #183 follow-up ("Layer 1", plus a later non-mut
         extension and #184's `Yield`-tail sugar): `let [mut] name [: ty] =
         match disc { arms };`. The parser has already verified each
         arm's body ends in `Yield e` (this arm's value) or
         Return/Break/Continue (diverges). rewrite_letmatch_arm_bodies
         (above) turns each `Yield e` into an ordinary `name = e;`
         statement first, so exhaustiveness, linear-payload handling, and
         every other Match rule above apply completely unchanged by
         recursing on a synthesized `Match` node -- Assign's own existing
         rule checks the rewritten `e` against name's now-known type,
         nothing new needed there. `name` itself is declared exactly like
         an ordinary `let mut name: ty;` (see the Let case above, which
         this mirrors minus the initializer-unification logic that
         doesn't apply here: there is no single initializer expression to
         unify a declared type against) -- ALWAYS mutable while checking
         the arms, regardless of the surface `mut`, since the rewritten
         `name = e;` needs that. A non-mut surface binding downgrades
         `name` back to immutable in the tyenv returned here, which is
         what continues past this whole statement -- a later
         `name = ...;` outside these arms then hits Assign's own existing
         "cannot assign to immutable variable" check, same as for any
         other non-mut `let`.

         GitHub issue #207: `ty_opt = None` seeds `ty` with a fresh
         unification variable via of_ast_opt (same as an ordinary untyped
         `let`, see the Let case above) instead of a concrete type. `ty`
         is a mutable TVar ref cell threaded into tyenv'/raw_locals'
         BEFORE the arms are checked below, so Assign's own `unify_at`
         call (reached through the same Yield -> `name = e;` rewrite)
         resolves/links it in place as each arm is checked -- no new
         unification logic needed. The let-else form also reaches this case
         through parser-built arms; ordinary Match checking retains its
         linear wildcard restriction. *)
      value_static_identities := StringMap.remove name !value_static_identities;
      invalidate_place_binding name;
      locally_bound_names := StringSet.add name !locally_bound_names;  (* issue #214 *)
      let ty = of_ast_opt ty_opt in
      let tyenv' = StringMap.add name (ty, true) tyenv in
      let raw_locals' = StringMap.add name ty raw_locals in
      let arms = rewrite_letmatch_arm_bodies name arms in
      let (tyenv'', raw_locals'') = infer_stmt senv eenv tyenv' fenv ret_ty
        raw_locals' in_loop { desc = Match (disc, arms); loc = s.loc } in
      (* Checked after the arms (rather than immediately, as the mandatory-
         annotation form used to) so a freshly-seeded, still-unresolved
         TVar has had a chance to resolve first -- a no-op change for the
         mandatory case (already concrete going in), strictly more correct
         for the inferred case. *)
      if contains_stable_owner_value_ty ty then
        raise (TypeError (s.loc,
          "stable owner container storage must be a private mutable global, not a local value"));
      record_stmt_binding_type s 0 ty;
      let tyenv''' =
        if is_mut then tyenv''
        else begin
          let entry = (ty, false) in
          let_match_binder_entries := (name, entry) :: !let_match_binder_entries;
          StringMap.add name entry tyenv''
        end
      in
      (tyenv''', raw_locals'')

(* -- Function inference ---------------------------------------------------- *)

(* Reject a local let / parameter / for-counter that reuses the name of a
   global compile-time constant (Const_env). Array sizes and for-loop bounds
   resolve such names through Const_env by name alone, with no scope
   information, so a shadowing local would silently make a refinement be
   computed from the global's value while the runtime value is the local's
   -- an unsound bounds-check elision. Checked after parsing (the Const_env
   table is complete by then), so declaration order cannot smuggle a shadow
   in: a function defined before the constant is checked all the same. *)
let check_const_shadowing (fdef : Ast.func) =
  let reject loc name =
    raise (TypeError (loc, Printf.sprintf
      "'%s' shadows a global constant of the same name (constant names are \
       resolved at compile time in array sizes and for-loop bounds); rename \
       the local" name))
  in
  List.iter (fun (pname, _) ->
    if Const_env.find pname <> None then reject fdef.def_loc pname
  ) fdef.params;
  let rec go_stmt (s : Ast.stmt) = match s.desc with
    | Ast.Let (_, name, _, _, _) ->
        if Const_env.find name <> None then reject s.loc name
    | Ast.Block ss | Ast.UnsafeBlock ss | Ast.While (_, ss) -> List.iter go_stmt ss
    | Ast.If (_, t, e) -> List.iter go_stmt t; List.iter go_stmt e
    | Ast.For (name, _, _, _, body) ->
        if Const_env.find name <> None then reject s.loc name;
        List.iter go_stmt body
    | Ast.ForEach (name, _, body) ->
        if Const_env.find name <> None then reject s.loc name;
        List.iter go_stmt body
    | Ast.Match (_, arms) -> go_arms s.loc arms
    (* GitHub issue #1930 (#1713): tuple and let-match binders are locals
       too; the walk names every statement form, so a new binder form is a
       compile error here rather than a silent `_` pass. *)
    | Ast.LetTuple (names, _) ->
        List.iter (fun name ->
          if Const_env.find name <> None then reject s.loc name) names
    | Ast.LetMatch (_, name, _, _, arms) ->
        if Const_env.find name <> None then reject s.loc name;
        go_arms s.loc arms
    | Ast.Return _ | Ast.Expr _ | Ast.Yield _ | Ast.Break | Ast.Continue
    | Ast.StaticAssert _ -> ()
  and go_arms loc arms =
    List.iter (function
      | Ast.ArmVariant (_, _, binding, b) ->
          Option.iter (function Ast.PayloadBind (name, _) ->
              if Const_env.find name <> None then reject loc name
            | Ast.PayloadIgnore -> ()) binding;
          List.iter go_stmt b
      | Ast.ArmWild b | Ast.ArmMiss b            -> List.iter go_stmt b
      | Ast.ArmIntLit (_, b) | Ast.ArmByteSliceLit (_, b) -> List.iter go_stmt b
    ) arms
  in
  List.iter go_stmt fdef.body

(* Require an explicit type annotation on any `let`/`let mut` whose type is
   STILL undetermined after the whole function body has been processed
   (raw_locals reflects every constraint the ENTIRE function ever placed
   on it, not just what was known at the Let statement's own textual
   position -- see the Let case's own comment for why checking eagerly,
   right there, produces a false positive on the entirely ordinary
   `let x = 1; return x;` pattern). This is a plain syntactic re-walk
   (mirroring check_const_shadowing's go_stmt exactly) rather than
   threading a location map through infer_stmt's signature everywhere:
   raw_locals only holds name -> ty, with no location, so the AST is
   walked a second time purely to recover a `Let`'s source position for
   the error message. *)
let check_undetermined_lets (fdef : Ast.func) (raw_locals : ty StringMap.t) =
  let check loc name =
    match StringMap.find_opt name raw_locals with
    | Some ty when is_undetermined ty ->
        raise (TypeError (loc, Printf.sprintf
          "cannot determine a concrete type for '%s': add an explicit \
           type annotation (e.g. `: i32`) -- this language does not \
           default an undetermined integer type" name))
    | _ -> ()
  in
  let rec go_arms arms = List.iter (function
    | Ast.ArmVariant (_, _, _, b) -> List.iter go_stmt b
    | Ast.ArmWild b | Ast.ArmMiss b            -> List.iter go_stmt b
    | Ast.ArmIntLit (_, b) | Ast.ArmByteSliceLit (_, b) -> List.iter go_stmt b
  ) arms
  and go_stmt (s : Ast.stmt) = match s.desc with
    | Ast.Let (_, name, None, _, _) -> check s.loc name
    | Ast.Let (_, _, Some _, _, _) -> ()
    | Ast.Block ss | Ast.UnsafeBlock ss | Ast.While (_, ss) -> List.iter go_stmt ss
    | Ast.If (_, t, e) -> List.iter go_stmt t; List.iter go_stmt e
    | Ast.For (_, _, _, _, body) | Ast.ForEach (_, _, body) -> List.iter go_stmt body
    | Ast.Match (_, arms) -> go_arms arms
    (* GitHub issue #207: an omitted-annotation LetMatch whose arms never
       pin down a concrete type (e.g. every arm diverges except one whose
       own Yield type is itself ambiguous) must be caught here too, or it
       would silently default to i32 via Types.to_ast instead of raising
       this "cannot determine a concrete type" error -- confirmed this is
       NOT already covered before adding these two cases. *)
    | Ast.LetMatch (_, name, None, _, arms) -> check s.loc name; go_arms arms
    | Ast.LetMatch (_, _, Some _, _, arms) -> go_arms arms
    | _ -> ()
  in
  List.iter go_stmt fdef.body

(* An initializer-free local allocates bytes; it cannot establish a CPU
   authority's mint contract or bypass private ownership construction.
   Inspect final binding types so later inference, generic substitution and
   shadowing cannot hide it. Ordinary pointers/slices/functions construct no
   pointees/results; an opaque owning handle itself carries authority. *)
let check_default_initialization (senv : senv) (fdef : Ast.func) =
  let rec arms xs = List.iter (function
    | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
    | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) ->
        List.iter stmt body) xs
  and stmt (s : Ast.stmt) = match s.desc with
    | Ast.Let (_, _, _, None, _) ->
        (match !active_local_bindings with
         | Some bindings ->
             (match Local_bindings.ids_for_stmt bindings s with
              | id :: _ ->
                  (match Hashtbl.find_opt active_binding_types id with
                   | Some ty ->
                       if contains_cpu_authority_value_ty senv ty then
                         raise (TypeError (s.loc,
                           "a local containing CPU authority requires an initializer; \
                            uninitialized storage cannot mint CPU authority"));
                       check_private_default_construction ~zeroed:false senv s.loc ty
                   | None -> ())
              | [] -> ())
         | None -> ())
    | Ast.Block body | Ast.UnsafeBlock body | Ast.While (_, body)
    | Ast.For (_, _, _, _, body) | Ast.ForEach (_, _, body) -> List.iter stmt body
    | Ast.If (_, yes, no) -> List.iter stmt yes; List.iter stmt no
    | Ast.Match (_, xs) | Ast.LetMatch (_, _, _, _, xs) -> arms xs
    | _ -> ()
  in
  List.iter stmt fdef.body

(* Recover only at the function body's outer statement boundary. A failed
   statement keeps the environment produced by every preceding successful
   statement. A failed let additionally installs a best-effort binding so a
   later use of that name does not become a second, purely cascading
   "unknown variable" error: an explicit annotation is authoritative, while
   an unannotated let gets a fresh inference variable that later constraints
   may still determine. The unannotated placeholder is deliberately omitted
   from raw_locals so check_undetermined_lets does not diagnose the recovery
   artifact itself. Nested blocks remain one statement for now; recovering
   within them needs branch/loop environment joins rather than this linear
   rule. *)
(* GitHub issue #1868: set when a type error abandons a top-level statement
   of the function being checked. The rest of that statement is never
   inferred, so an owned_by index inside it is expectedly unreached; the
   reported error already fails the compilation. *)
let statement_abandoned = ref false

let infer_top_level_stmt_resilient senv eenv fenv ret_ty
    ((tyenv, raw_locals) as state) (s : Ast.stmt) =
  try infer_stmt senv eenv tyenv fenv ret_ty raw_locals false s
  with Types.TypeError (loc, msg) ->
    collected_type_errors := (loc, msg) :: !collected_type_errors;
    statement_abandoned := true;
    match s.desc with
    | Ast.Let (is_mut, name, ty_opt, _, _) ->
        let placeholder = match ty_opt with
          | Some ast_ty -> (try of_ast ast_ty with Types.TypeError _ -> fresh ())
          | None -> fresh ()
        in
        locally_bound_names := StringSet.add name !locally_bound_names;
        record_stmt_binding_type s 0 placeholder;
        let tyenv = StringMap.add name (placeholder, is_mut) tyenv in
        let raw_locals = match ty_opt with
          | Some _ -> StringMap.add name placeholder raw_locals
          | None -> raw_locals
        in
        (tyenv, raw_locals)
    | _ -> state

let infer_func ~key senv eenv fenv genv (fdef : Ast.func) : func_info =
  (* An unsafe grant is lexical and must never cross a function boundary.
     The scope-local Fun.protect calls enforce this; these assertions make
     any future unprotected grant fail closed at the boundary. *)
  assert (!unsafe_depth = 0);
  assert (not !type_checker_lint_active);
  let previous_bounds_key = !active_runtime_bounds_key in
  let previous_bounds = !runtime_bounds in
  let previous_bounds_address_taken = !runtime_bounds_address_taken in
  let previous_scope = !active_static_scope in
  let previous_readonly = !active_readonly_borrows in
  let scope = create_static_scope () in
  active_static_scope := Some scope;
  active_readonly_borrows := List.fold_left (fun names (name, ty) ->
    match ty with
    | Some (Ast.TypeBorrow _) -> StringSet.add name names
    | _ -> names) StringSet.empty fdef.params;
  let previous_globals = !active_stopped_globals in
  active_stopped_globals := genv;
  let previous_stop = !active_stop_borrows in
  active_stop_borrows := List.fold_left (fun names (name, ty) ->
    match ty with
    | Some (Ast.TypeBorrow (Ast.TypeNamed n | Ast.TypeIndexed (n, _)))
      when n = stop_authority_name -> StringSet.add name names
    | _ -> names) StringSet.empty fdef.params;
  Fun.protect ~finally:(fun () ->
    active_audit_function := "<global>";
    active_runtime_bounds_key := previous_bounds_key;
    runtime_bounds := previous_bounds;
    runtime_bounds_address_taken := previous_bounds_address_taken;
    active_static_scope := previous_scope;
    active_readonly_borrows := previous_readonly;
    active_stop_borrows := previous_stop;
    active_stopped_globals := previous_globals) (fun () ->
    check_const_shadowing fdef;
    active_runtime_bounds_key := key;
    runtime_bounds := Runtime_bounds.empty;
    runtime_bounds_address_taken := Runtime_bounds.address_taken_names fdef.body;
    List.iter (fun (a, cmp, b) ->
      match bounds_static_node (static_of_ast scope a),
            bounds_static_node (static_of_ast scope b) with
      | Some a, Some b -> runtime_bounds := Runtime_bounds.add a cmp b !runtime_bounds
      | _ -> ()) fdef.where_clauses;
    value_static_identities := StringMap.empty;
    unwritten_params := (let written = Ast.written_names fdef.body in
      List.fold_left (fun set (name, _) ->
        if List.mem name written then set else StringSet.add name set)
        StringSet.empty fdef.params);
    place_static_identities := StringMap.empty;
    Hashtbl.reset guard_narrow_hints;  (* GitHub issue #310, fresh per function *)
    var_align_bytes := !global_align_bytes_baseline;  (* see its own comment *)
    (* GitHub issue #214: reset per function, then seed with this
       function's own parameter names -- see locally_bound_names' own
       comment. *)
    let_match_binder_entries := [];
    locally_bound_names := StringSet.empty;
    active_binding_exclusions := IntMap.empty;
    List.iter (fun (name, _) ->
      locally_bound_names := StringSet.add name !locally_bound_names
    ) fdef.params;
    let param_tys = List.map (fun (_, ty_opt) -> of_ast_opt ty_opt) fdef.params in
    let ret_ty    = ret_of_ast_opt fdef.ret_type in
    Line_owner.record_signature key scope;
    List.iter (reject_no_copy_value senv fdef.def_loc) param_tys;
    reject_no_copy_value senv fdef.def_loc ret_ty;
    let bindings = Local_bindings.resolve_func fdef in
    active_local_bindings := Some bindings;
    active_parameter_bindings := IntSet.of_list bindings.param_ids;
    List.iter2 (fun ((name, _), ty) id ->
      let node facet = Some (Runtime_bounds.Local (id, name, facet)) in
      runtime_bounds := (match repr ty with
        | TSingleton (_, term) -> bounds_link !runtime_bounds term (node Runtime_bounds.Value)
        | TIndexedStruct (name, [_; _; count])
          when is_bounds_region name ->
            bounds_link !runtime_bounds count (node Runtime_bounds.Count)
        | _ -> !runtime_bounds)
    ) (List.combine fdef.params param_tys) bindings.param_ids;
    runtime_bounds := Runtime_bounds.without !runtime_bounds_address_taken !runtime_bounds;
    Hashtbl.reset active_binding_types;
    Hashtbl.reset binding_fact_sources;
    Hashtbl.reset intrinsic_nonzero_at;
    active_overflow_audit_sites := [];
    pending_value_proofs := [];
    owned_pending := [];
    statement_abandoned := false;
    active_audit_function := fdef.name;
    List.iter2 (fun id ty -> Hashtbl.replace active_binding_types id ty)
      bindings.param_ids param_tys;
    (* Start with globals visible, then shadow them with params (params are mutable) *)
    let init_env  = List.fold_left2
      (fun m (name, _) ty -> StringMap.add name (ty, true) m)
      genv fdef.params param_tys
    in
    let (_, raw_locals) = fold_stmts_with_future_writes
      (infer_top_level_stmt_resilient senv eenv fenv ret_ty)
      (init_env, StringMap.empty) fdef.body
    in
    check_default_initialization senv fdef;
    check_undetermined_lets fdef raw_locals;
    ignore (retry_pending_value_proofs ());
    (* GitHub issue #1159: each owned_by offset holds by the end of the
       body, and every owned_by index of this function was checked (fail
       closed if an inference path skipped one). *)
    List.iter (fun (loc, site, attempt) ->
      if not (attempt ()) then
        owned_site_error site loc (Printf.sprintf
          "the offset k in %s.%s * %d + k is not proven below %d, so it \
           could reach another holder's elements"
          site.owned_selector site.owned_decl.field site.owned_stride
          site.owned_stride)) (List.rev !owned_pending);
    owned_pending := [];
    Hashtbl.iter (fun _ sites -> List.iter (fun site ->
      if site.owned_function = owned_function_key fdef && not site.owned_checked
         && not !statement_abandoned then
        owned_site_error site site.owned_index.loc
          "internal: this index was not reached by the checker") sites)
      owned_sites;
    List.iter (fun site ->
      if site.overflow_lhs_facts = None then
        site.overflow_lhs_facts <-
          value_facts_of_expr site.overflow_lhs_ty site.overflow_lhs;
      if site.overflow_rhs_facts = None then
        site.overflow_rhs_facts <-
          value_facts_of_expr site.overflow_rhs_ty site.overflow_rhs;
      let loc = site.overflow_loc in
      let col = loc.pos_cnum - loc.pos_bol + 1 in
      let key = (loc.pos_fname, loc.pos_lnum, col, site.overflow_op) in
      (match Hashtbl.find_opt overflow_audit_table key with
       | None -> Hashtbl.add overflow_audit_table key site
       | Some previous ->
           previous.overflow_lhs_facts <- merge_overflow_audit_facts
             previous.overflow_lhs_facts site.overflow_lhs_facts;
           previous.overflow_rhs_facts <- merge_overflow_audit_facts
             previous.overflow_rhs_facts site.overflow_rhs_facts);
      (match site.overflow_op with
       | Div ->
           record_signed_division_overflow_proof site.overflow_rhs.loc
             site.overflow_lhs_facts site.overflow_rhs_facts
       | _ -> ())
    ) !active_overflow_audit_sites;
    List.iter2 (fun (name, _) ty ->
      if contains_stable_owner_value_ty ty then
        raise (TypeError (fdef.def_loc, Printf.sprintf
          "stable owner container parameter '%s' cannot be passed by value; pass a pointer to its private global storage"
          name))
    ) fdef.params param_tys;
    {
      ret_type    = to_ast ret_ty;
      param_types = List.map2 (fun (name, _) ty -> (name, to_ast ty))
                      fdef.params param_tys;
      local_types = StringMap.map to_ast raw_locals;
      bindings;
      binding_types = Hashtbl.fold (fun id ty types ->
          Types.IntMap.add id (to_ast ty) types)
        active_binding_types Types.IntMap.empty;
      effects     = Option.value fdef.effects ~default:[];
    })

(* -- Whole-program inference ----------------------------------------------- *)

(* GitHub issue #704: the declarations of per-CPU storage. See
   Per_cpu_registry. The authority is `struct cpu_authority A { private f:
   {0..<N as usize}; }`; a per-CPU store type S appears only as `private let
   mut g: [S; N];` with that N, so no singleton or wider store can stand in
   for it and no pointer or parameter can carry an element elsewhere; the
   authority is never stored, so it cannot outlive the action that minted
   it on its CPU. *)
(* GitHub issue #1159: the declarations and every use of owned_by globals
   (Owned_by_registry). A declaration names a linear struct T with a
   private field f (so only T's file mints a T, and the slot pool there is
   the one place that keeps two live T apart) and a stride S >= 1. A use is
   only an element access whose index has the shape `t.f * S + k` (or
   `t.f * S`, or `t.f` when S is 1); its types are checked when infer_expr
   reaches it (check_owned_site). Any other mention of the global -- bare,
   sliced, passed, its address -- is refused here. *)
let validate_owned_by (prog : Ast.toplevel list) =
  Hashtbl.reset owned_sites;
  if Hashtbl.length Owned_by_registry.decls > 0 then begin
    let fail loc msg = raise (TypeError (loc, msg)) in
    let strides = Hashtbl.create 8 in
    Hashtbl.iter (fun name (d : Owned_by_registry.decl) ->
      let token_ok = List.exists (function
        | Ast.OwnedStructDef (n, Ast.KindLinear, _, fields, _, _, privs, _, _)
          when n = d.token ->
            List.mem_assoc d.field fields && List.mem d.field privs
        | _ -> false) prog in
      if not token_ok then
        fail d.decl_loc (Printf.sprintf
          "owned_by(%s.%s, ..) on '%s' needs '%s' to be a linear struct with \
           a private field '%s', so only its declaring file mints one"
          d.token d.field name d.token d.field);
      (match Owned_by_registry.stride d with
       | Some n when Init_state.is_scratch name && n <> 1 ->
           fail d.decl_loc (Printf.sprintf
             "owned_by on scratch '%s': the stride must be 1" name)
       | Some n when n >= 1 -> Hashtbl.replace strides name n
       | _ -> fail d.decl_loc (Printf.sprintf
           "owned_by on '%s': the stride must be an integer literal or a \
            const name, at least 1" name));
      let is_array = List.exists (function
        | Ast.LetDef (n, Some (Ast.TypeArray _ | Ast.TypeArraySym _), _, _,
                      true, _, _) -> n = name
        | _ -> false) prog in
      if not is_array then
        fail d.decl_loc (Printf.sprintf
          "owned_by on '%s': only a `let mut` array global can be owned by \
           slot" name)) Owned_by_registry.decls;
    let allowed : Ast.expr list ref = ref [] in
    let bad (g : string) loc =
      let d = Option.get (Owned_by_registry.find g) in
      let s = Hashtbl.find strides g in
      fail loc (Printf.sprintf
        "'%s' is owned_by(%s.%s, %d): reach it only as an element `%s[%s]` \
         with t a %s and k proven below %d"
        g d.token d.field s g
        (if s = 1 then "t." ^ d.field
         else Printf.sprintf "t.%s * %d + k" d.field s)
        d.token s) in
    let visit fkey (e : Ast.expr) =
      match e.desc with
      | Index (({ desc = Var g; _ } as base), idx)
        when Owned_by_registry.mem g ->
          let d = Option.get (Owned_by_registry.find g) in
          let stride = Hashtbl.find strides g in
          let select (x : Ast.expr) = match x.desc with
            | FieldGet ({ desc = Var t; _ }, f) when f = d.field ->
                Owned_by_registry.mark_select x.loc; Some t
            | _ -> None in
          let is_stride (x : Ast.expr) = match x.desc with
            | IntLit n -> Int64.to_int n = stride
            | Var c -> Const_env.find c = Some stride
            | _ -> false in
          let shape = match idx.desc with
            | _ when stride = 1 ->
                Option.map (fun t -> (t, None)) (select idx)
            | BinOp (Add, { desc = BinOp (Mul, sel, sx); _ }, k)
              when is_stride sx ->
                Option.map (fun t -> (t, Some k)) (select sel)
            | BinOp (Mul, sel, sx) when is_stride sx ->
                Option.map (fun t -> (t, None)) (select sel)
            | _ -> None in
          (match shape with
           | None -> bad g idx.loc
           | Some (t, k) ->
               allowed := base :: !allowed;
               let site = {
                 owned_global = g; owned_decl = d; owned_stride = stride;
                 owned_index = idx; owned_selector = t; owned_offset = k;
                 owned_function = fkey; owned_checked = false } in
               let key = Owned_by_registry.loc_key idx.loc in
               Hashtbl.replace owned_sites key
                 (site :: Option.value (Hashtbl.find_opt owned_sites key)
                            ~default:[]))
      | Var g when Owned_by_registry.mem g
                   && not (List.memq e !allowed) -> bad g e.loc
      | SliceOf ({ desc = Var g; loc }, _, _) when Owned_by_registry.mem g ->
          bad g loc
      | _ -> ()
    in
    List.iter (function
      | Ast.FuncDef fdef ->
          List.iter (Cas_load_rule.iter_stmt (visit (owned_function_key fdef)))
            fdef.body
      | Ast.LetDef (_, _, Some init, _, _, _, _) ->
          Cas_load_rule.iter_expr (visit "-") init
      | _ -> ()) prog
  end

(* GitHub issue #1159 rule 1: stopped_read trusts MachineStopped by name, so
   the type must be one no other file can make: linear, every field private. *)
let validate_stop_authority (prog : Ast.toplevel list) =
  List.iter (function
    | Ast.OwnedStructDef (name, kind, _, fields, _, _, privates, _, loc)
      when name = stop_authority_name ->
        if kind <> Ast.KindLinear || fields = []
           || List.exists (fun (f, _) -> not (List.mem f privates)) fields then
          raise (TypeError (loc, Printf.sprintf
            "%s is the stop authority stopped_read accepts: it must be a \
             linear struct with at least one field, every field private"
            name))
    | Ast.StructDef (name, _, _, _, _, loc) when name = stop_authority_name ->
        raise (TypeError (loc, Printf.sprintf
          "%s is the stop authority stopped_read accepts: it must be a \
           linear struct with every field private" name))
    | _ -> ()) prog

let validate_per_cpu (prog : Ast.toplevel list) =
  let stores = Hashtbl.fold (fun name () acc -> name :: acc)
      Per_cpu_registry.stores [] in
  let fail loc msg = raise (TypeError (loc, msg)) in
  let rec mentions names (t : Ast.type_expr) =
    match t with
    | Ast.TypeNamed s | Ast.TypeIndexed (s, _) | Ast.TypeView (s, _) ->
        List.mem s names
    | Ast.TypePtr t | Ast.TypeAlignedPtr (_, t) | Ast.TypeIo t | Ast.TypeRef t
    | Ast.TypeRefMut t | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) | Ast.TypeExists (_, _, t)
    | Ast.TypeSingleton (t, _) | Ast.TypeRefined (_, _, t, _)
    | Ast.TypeMultiple (_, t) | Ast.TypeArraySym (t, _)
    | Ast.TypeSliceSym (t, _) -> mentions names t
    | Ast.TypeTuple ts | Ast.TypeGenericInst (_, ts) | Ast.TypeVariant (_, _, ts) ->
        List.exists (mentions names) ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists (mentions names) args || mentions names ret
    | _ -> false
  in
  let authority = Per_cpu_registry.authority_name () in
  let bound = match !Per_cpu_registry.authority with
    | None -> None
    | Some (name, fields) ->
        let private_fields = List.fold_left (fun acc -> function
          | Ast.StructDef (n, _, _, _, private_fields, _) when n = name ->
              private_fields
          | _ -> acc) [] prog in
        (match fields with
         | [(field, Ast.TypeRefined (0, n, Ast.TypeUsize, _))]
           when List.mem field private_fields -> Some n
         | _ -> fail Lexing.dummy_pos (Printf.sprintf
             "cpu_authority struct '%s' must have exactly one private field \
              of type {0..<N as usize}, N the number of CPUs" name))
  in
  if stores <> [] && bound = None then
    fail Lexing.dummy_pos (Printf.sprintf
      "per_cpu struct '%s' needs a cpu_authority struct to index it"
      (List.hd stores));
  let authority_names = Option.to_list authority in
  let authority_file = List.fold_left (fun acc -> function
    | Ast.StructDef (n, _, _, _, _, loc) when Some n = authority ->
        Some (Ast.source_file_of_loc loc)
    | _ -> acc) None prog in
  let n = Option.value bound ~default:0 in
  List.iter (function
    | Ast.LetDef (name, Some ty, init, _, is_mutable, is_private, loc) ->
        if mentions authority_names ty then
          fail loc (Printf.sprintf
            "global '%s' cannot hold the CPU authority: it is valid only in \
             the action that minted it on its CPU" name);
        if mentions stores ty then
          (match ty with
           | Ast.TypeArray (Ast.TypeNamed _, len)
             when len = n && is_mutable && is_private && init = None -> ()
           | _ -> fail loc (Printf.sprintf
               "per-CPU store global '%s' must be declared `private let mut \
                %s: [Store; %d];`, one element per CPU" name name n))
    | Ast.StructDef (sname, fields, _, _, _, loc) ->
        List.iter (fun (fname, ty) ->
          if mentions authority_names ty then
            fail loc (Printf.sprintf
              "struct field '%s.%s' cannot hold the CPU authority" sname fname);
          if mentions stores ty then
            fail loc (Printf.sprintf
              "struct field '%s.%s' cannot hold per-CPU storage" sname fname))
          (if Some sname = authority then [] else fields)
    | Ast.OwnedStructDef (sname, _, _, fields, _, _, _, _, loc) ->
        List.iter (fun (fname, ty) ->
          if mentions (authority_names @ stores) ty then
            fail loc (Printf.sprintf
              "struct field '%s.%s' cannot hold the CPU authority or per-CPU storage"
              sname fname)) fields
    | Ast.VariantDef (vname, _, cases, _, loc)
    | Ast.GenericVariantDef (vname, _, _, cases, _, loc) ->
        List.iter (fun (_, payload) -> match payload with
          | Some ty when mentions (authority_names @ stores) ty ->
              fail loc (Printf.sprintf
                "variant '%s' cannot carry the CPU authority or per-CPU storage"
                vname)
          | _ -> ()) cases
    | Ast.FuncDef f ->
        (* GitHub issue #638: a CpuHere is minted only at the start of a
           `preempt_off` block and lives in locals and parameters inside it.
           Returning one would carry it past the block's end, so only the
           mint file, which is trusted, returns one. *)
        (match f.ret_type with
         | Some ty when mentions authority_names ty
                        && Some (Ast.source_file_of_loc f.def_loc)
                           <> authority_file ->
             fail f.def_loc (Printf.sprintf
               "function '%s' cannot return the CPU authority: it is valid \
                only inside the preempt_off block that minted it" f.name)
         (* GitHub issue #1008 s2: inside the mint file every mint is
            `private` or `private(M)`, so a new public mint is refused
            (this replaced scripts/buildcheck_cpu_authority_mints.py). A
            result borrowed from a parameter (`borrows(span -> span)`, as
            preempt_span_start_cpu) derives the authority from a scoped
            value the caller already holds; it mints nothing. *)
         | Some ty when mentions authority_names ty && not f.is_private
                        && (match f.borrow_contract with
                            | Some { borrow_inputs = _ :: _; _ } -> false
                            | _ -> true) ->
             public_mint_rejections := (f.def_loc, Printf.sprintf
               "function '%s' returns the CPU authority and must be \
                `private` or `private(M)`: a public mint bypasses the \
                reviewed callers" f.name) :: !public_mint_rejections
         | _ -> ());
        let types = List.filter_map snd f.params @ Option.to_list f.ret_type in
        List.iter (fun ty ->
          if mentions stores ty then
            fail f.def_loc (Printf.sprintf
              "function '%s' cannot take or return per-CPU storage; reach an \
               element as `store[cpu]` with the CPU authority" f.name);
          (match ty with
           | Ast.TypeGenericInst (_, args) | Ast.TypeVariant (_, _, args)
             when List.exists (mentions authority_names) args ->
               fail f.def_loc (Printf.sprintf
                 "function '%s' cannot pass the CPU authority inside a variant"
                 f.name)
           | _ -> ())) types
    | _ -> ()) prog

(* GitHub issue #996: every per-compilation table of this module, cleared
   in one place. infer_program calls it first; so does
   Compilation_state.reset, which the driver and the test parse helpers
   call before parsing, so a policy pass that reads these site tables
   without type-checking first never sees an earlier compilation's. *)
let reset_compilation_state () =
  sizeof_decisions := Local_bindings.Expr_table.create 16;
  offsetof_decisions := Local_bindings.Expr_table.create 16;
  Hashtbl.clear projected_lock_constructors;
  Hashtbl.clear dma_prefix_constructors;
  dma_prefix_owner_candidates := StringSet.empty;
  certified_dma_rx_mints := StringSet.empty;
  Hashtbl.clear projected_lock_addresses;
  Line_owner.reset ();
  Hashtbl.reset stopped_read_indices;
  guarded_ref_permit := None;
  guarded_ref_bases := [];
  guarded_ref_values := [];
  runtime_bounds_regions := StringSet.empty;
  active_runtime_bounds_key := "";
  pending_refined_field_stores := StringMap.empty;
  pending_call_where := StringMap.empty;
  runtime_bounds := Runtime_bounds.empty;
  runtime_bounds_address_taken := [];
  unsafe_depth := 0;  (* see its comment: fresh per compilation / per unit test *)
  collected_type_errors := [];  (* fresh per compilation / per unit test *)
  pending_pointer_width_checks := [];  (* GitHub issue #1558, same lifetime *)
  negated_width_literals := [];
  exclusive_end_literals := [];
  type_checker_unsafe_use_marker := 0;  (* GitHub issue #328, fresh per compilation / per unit test *)
  type_checker_lint_active := false;
  Hashtbl.reset type_checker_consumed_unsafe_at;
  Hashtbl.reset index_resolved_ty;  (* GitHub issue #311, fresh per compilation / per unit test *)
  Hashtbl.reset publish_field_at;   (* GitHub issue #534, same lifetime *)
  Hashtbl.reset publish_begin_record;  (* GitHub issue #476, same lifetime *)
  Hashtbl.reset slice_cast_len;
  Hashtbl.reset byte_view_len;     (* GitHub issue #372, same lifetime *)
  Hashtbl.reset overflow_audit_table;
  Hashtbl.reset raw_deref_table;
  unsafe_site_table := UnsafeSites.empty;
  raw_reference_mint_table := UnsafeSites.empty;
  held_guard_table := HeldGuardSites.empty;
  span_call_table := [];
  public_mint_rejections := [];
  active_audit_function := "<global>";
  Expr_types.reset ();
  Hashtbl.reset divisor_proven_nonzero_at;
  pending_value_proofs := [];
  Hashtbl.reset signed_division_overflow_proven_safe_at;
  Hashtbl.reset array_index_proven_in_bounds_at;
  Hashtbl.reset owned_sites;
  owned_pending := [];
  Hashtbl.reset runtime_slice_index_proven_at;
  Hashtbl.reset arithmetic_array_index_proven_at;
  Hashtbl.reset range_fact_unavailable_at;
  while_fact_drops := [];
  Hashtbl.reset refined_cast_proven_in_bounds_at;
  Hashtbl.reset binding_fact_sources;
  Hashtbl.reset intrinsic_nonzero_at;
  active_binding_exclusions := IntMap.empty;
  active_parameter_bindings := IntSet.empty;
  enclosing_future_writes := StringSet.empty;  (* fresh per compilation / per unit test *)
  resolved_call_targets := StringMap.empty;
  resolved_function_values := StringMap.empty;
  function_effect_obligations := [];
  resolved_indirect_call_effects := StringMap.empty;
  resolved_indirect_effect_targets := StringMap.empty;
  global_address_names := StringSet.empty;
  active_stopped_globals := StringMap.empty;
  immutable_global_array_bindings := StringMap.empty;
  (* Reset every module-scoped per-program table up front. Some are reset
     again immediately before their population below; this single preamble
     plus the assertions makes omission visible instead of allowing a table
     to grow silently across test compilations. *)
  let reset_table table = Hashtbl.reset table in
  reset_table view_kinds;
  reset_table view_params;
  reset_table variant_defs;
  reset_table generic_variant_sites;
  reset_table match_through_reference;
  Types.generic_variant_instances_seen := [];
  reset_table variant_kinds;
  reset_table variant_params;
  reset_table must_use_variants;
  reset_table indexed_struct_params;
  reset_table indexed_struct_kinds;
  reset_table stored_owner_fields;
  reset_table private_globals;
  reset_table private_functions;
  reset_table private_opaque_types;
  reset_table private_struct_fields;
  reset_table private_struct_lit;
  reset_table private_views;
  reset_table stable_owner_fields;
  reset_table stable_owner_structs;
  reset_table guard_narrow_hints;
  List.iter (fun (name, size) ->
    if size <> 0 then
      raise (TypeError (Lexing.dummy_pos, Printf.sprintf
        "BUG: per-program Type_inf.%s retained %d entries after reset" name size))
  ) [
    "type_checker_consumed_unsafe_at", Hashtbl.length type_checker_consumed_unsafe_at;
    "index_resolved_ty", Hashtbl.length index_resolved_ty;
    "slice_cast_len", Hashtbl.length slice_cast_len;
    "view_kinds", Hashtbl.length view_kinds;
    "view_params", Hashtbl.length view_params;
    "variant_defs", Hashtbl.length variant_defs;
    "variant_kinds", Hashtbl.length variant_kinds;
    "variant_params", Hashtbl.length variant_params;
    "must_use_variants", Hashtbl.length must_use_variants;
    "indexed_struct_params", Hashtbl.length indexed_struct_params;
    "indexed_struct_kinds", Hashtbl.length indexed_struct_kinds;
    "private_globals", Hashtbl.length private_globals;
    "private_functions", Hashtbl.length private_functions;
    "private_opaque_types", Hashtbl.length private_opaque_types;
    "private_struct_fields", Hashtbl.length private_struct_fields;
    "private_struct_lit", Hashtbl.length private_struct_lit;
    "private_views", Hashtbl.length private_views;
    "stable_owner_fields", Hashtbl.length stable_owner_fields;
    "stable_owner_structs", Hashtbl.length stable_owner_structs;
    "guard_narrow_hints", Hashtbl.length guard_narrow_hints;
  ]

let infer_program (prog : Ast.toplevel list) : program_types =
  Cas_load_rule.check prog;
  reset_compilation_state ();
  (* GitHub issue #1574: enums' declared underlying types, for the layout
     recount (layout_smt), read from the declarations as written. *)
  Hashtbl.reset layout_enum_underlying;
  List.iter (function
    | Ast.EnumDef (name, ty_opt, _, _) ->
        Hashtbl.replace layout_enum_underlying name
          (Option.value ty_opt ~default:Ast.TypeU32)
    | _ -> ()) prog;
  runtime_bounds_regions := List.fold_left (fun names -> function
    | Ast.OwnedStructDef (name, _, _, _, _, _, _, _, loc)
      when Ast.source_file_of_loc loc = Ast.builtin_region_file
           && (String.starts_with ~prefix:"region__" name
               || String.starts_with ~prefix:"places__" name
               || String.starts_with ~prefix:"slots__" name) -> StringSet.add name names
    | _ -> names) StringSet.empty prog;
  (* The declared-type phase is a required boundary: silently repairing an
     unresolved AST here would hide a caller that bypassed it. *)
  Declared_type_resolver.validate prog;
  validate_per_cpu prog;
  validate_owned_by prog;
  validate_stop_authority prog;
  (* GitHub issue #79 follow-up: ONE flat namespace for every top-level
     name, not just functions and globals (the two kinds fixed earlier in
     this same follow-up) -- struct, opaque struct, and enum names now
     collide the same way. A single self-contained pass over the whole
     program, run before senv/eenv/fenv/genv exist, rather than one
     more scattered ad-hoc Hashtbl bolted onto each of those folds
     individually: the earlier two fixes each needed their own separate
     check (a same-file-only guard for functions, a StringMap.mem check
     against fenv for globals), and finding the struct/enum gap
     immediately after landing those two was the concrete signal that
     one shared, exhaustive mechanism is less error-prone than adding a
     fourth and fifth one-off check the same way. Functions are the one
     special case: two functions sharing a name is fine on ITS OWN (a
     valid overload, or a genuine duplicate signature -- both already
     handled by register_definition/fenv's own signature-aware logic
     further down); this registry only rejects a function name colliding
     with a NON-function kind, or two non-function kinds (struct, enum,
     global) colliding with each other or themselves. `Lexing.dummy_pos`
     for the same reason noted on the two earlier checks: `Ast.toplevel`
     carries no location except via `FuncDef`'s own `func.def_loc`. *)
  let toplevel_names : (string, string) Hashtbl.t = Hashtbl.create 32 in
  let article_for kind = if kind = "enum" then "an" else "a" in
  (* GitHub issue #227 item 1 (prototype slice): the closed set of field
     names/types an `exception_entry`'s `frame` struct must have exactly --
     AArch64's own GPRs (x0..x30), the three EL0/EL1 exception-return
     registers, the EL0 thread pointer, all 32 SIMD/FP registers (as
     [u8;16] -- this language has no 128-bit primitive type, and none is
     needed just to store bytes), and FPSR/FPCR. Order-independent: codegen
     computes each register's offset from whatever order the struct itself
     declares (packed, sequential), not from this list's order. *)
  let aarch64_exception_frame_register_set =
    (List.init 31 (fun i -> (Printf.sprintf "x%d" i, Ast.TypeUsize)))
    @ ["sp_el0", Ast.TypeUsize; "elr_el1", Ast.TypeUsize;
       "spsr_el1", Ast.TypeUsize; "tpidr_el0", Ast.TypeUsize]
    @ (List.init 32 (fun i -> (Printf.sprintf "q%d" i, Ast.TypeArray (Ast.TypeU8, 16))))
    @ ["fpsr", Ast.TypeUsize; "fpcr", Ast.TypeUsize]
  in
  (* GitHub issue #1671: the riscv32 set. x0 is hardwired zero and has no
     field; sepc/sstatus/scause/stval are the S-mode trap CSRs. No FP
     registers: the RV32IMA targets have none. kernel_tp (#1675) is the
     hart's kernel tp, kept in the frame at the top of its kernel stack while
     the hart runs in U and reloaded by a trap from U. *)
  let riscv32_exception_frame_register_set =
    (List.init 31 (fun i -> (Printf.sprintf "x%d" (i + 1), Ast.TypeUsize)))
    @ ["sepc", Ast.TypeUsize; "sstatus", Ast.TypeUsize;
       "scause", Ast.TypeUsize; "stval", Ast.TypeUsize;
       "kernel_tp", Ast.TypeUsize]
  in
  (* Shared by ExceptionEntryDef and ExceptionRestoreDef: `frame` must name a
     `struct packed` whose fields are EXACTLY
     aarch64_exception_frame_register_set, one of each. Looked up directly
     in `prog` (see the call sites' own comment on why, not
     Type_layout.structs -- a module dependency cycle). `decl_kind` is
     "exception_entry"/"exception_restore", only used to word error
     messages the same way each declaration kind's other errors are
     worded. *)
  let validate_exception_frame decl_kind decl_name loc frame =
    let struct_def = List.find_map (function
      | Ast.StructDef (n, fields, is_packed, _, _, _) when n = frame ->
          Some (fields, is_packed)
      | Ast.OwnedStructDef (n, _, _, fields, is_packed, _, _, _, _) when n = frame ->
          Some (fields, is_packed)
      | _ -> None) prog
    in
    match struct_def with
    | None -> raise (TypeError (loc, Printf.sprintf
        "%s '%s' frame '%s' is not a known struct" decl_kind decl_name frame))
    | Some (fields, is_packed) ->
        if not is_packed then
          raise (TypeError (loc, Printf.sprintf
            "%s '%s' frame '%s' must be a packed struct" decl_kind decl_name frame));
        let (register_set, arch_name) =
          match Target_info.configured_exception_frame_kind () with
          | Target_info.Aarch64_frame -> (aarch64_exception_frame_register_set, "AArch64")
          | Target_info.Riscv32_frame -> (riscv32_exception_frame_register_set, "riscv32")
        in
        let seen = Hashtbl.create 70 in
        List.iter (fun (fname, fty) ->
          match List.assoc_opt fname register_set with
          | None -> raise (TypeError (loc, Printf.sprintf
              "%s '%s' frame '%s' has field '%s', which is not %s %s exception-frame register name"
              decl_kind decl_name frame fname
              (if arch_name = "AArch64" then "an" else "a") arch_name))
          | Some expected_ty ->
              if fty <> expected_ty then
                raise (TypeError (loc, Printf.sprintf
                  "%s '%s' frame '%s' field '%s' has the wrong type"
                  decl_kind decl_name frame fname));
              if Hashtbl.mem seen fname then
                raise (TypeError (loc, Printf.sprintf
                  "%s '%s' frame '%s' has field '%s' more than once"
                  decl_kind decl_name frame fname));
              Hashtbl.add seen fname ()
        ) fields;
        List.iter (fun (rname, _) ->
          if not (Hashtbl.mem seen rname) then
            raise (TypeError (loc, Printf.sprintf
              "%s '%s' frame '%s' is missing register field '%s'"
              decl_kind decl_name frame rname))
        ) register_set
  in
  (* GitHub issue #1423: the second definition's own position. EnumDef,
     ExceptionEntry/RestoreDef and the generic struct carry none usable here
     (EnumDef has no loc), so those keep dummy_pos. *)
  let claim_toplevel_name ?(loc = Lexing.dummy_pos) name kind =
    if name = "addr" then
      raise (TypeError (loc,
        "'addr' is reserved for the checker-only static address sort"));
    match Hashtbl.find_opt toplevel_names name with
    | Some "function" when kind = "function" -> ()
    | Some existing ->
        raise (TypeError (loc,
          Printf.sprintf "'%s' is already defined as %s %s"
            name (article_for existing) existing))
    | None -> Hashtbl.add toplevel_names name kind
  in
  List.iter (function
    | Ast.FuncDef fdef          -> claim_toplevel_name ~loc:fdef.def_loc fdef.name "function"
    | Ast.ExternFuncDef (n, _, _, _, loc) -> claim_toplevel_name ~loc n "function"
    | Ast.ExternSymbolDef (n, loc) -> claim_toplevel_name ~loc n "symbol"
    | Ast.ConstDef (n, _, _, loc) -> claim_toplevel_name ~loc n "constant"
    | Ast.LetDef (n, _, _, _, _, _, loc)  -> claim_toplevel_name ~loc n "global"
    | Ast.StructDef (n, _, _, _, _, loc)  -> claim_toplevel_name ~loc n "struct"
    | Ast.OwnedStructDef (n, _, _, _, _, _, _, _, _) ->
        claim_toplevel_name n "struct"
    | Ast.OpaqueStructDef (n, _, _, loc)  -> claim_toplevel_name ~loc n "struct"
    | Ast.ViewDef (n, _, _, _, loc)       -> claim_toplevel_name ~loc n "view"
    | Ast.EnumDef (n, _, _, _)    -> claim_toplevel_name n "enum"
    | Ast.VariantDef (n, _, _, _, loc)  -> claim_toplevel_name ~loc n "variant"
    | Ast.GenericVariantDef (n, _, _, _, _, loc) -> claim_toplevel_name ~loc n "generic variant"
    | Ast.GenericStructDef (n, _, _, _, _, _, _) ->
        claim_toplevel_name n "generic struct"
    | Ast.UseDef _ | Ast.ProtocolDef _ -> ()
    | Ast.VectorTableDef _      -> ()
    | Ast.ExceptionEntryDef (n, _, _) -> claim_toplevel_name n "function"
    | Ast.ExceptionRestoreDef (n, _, _) -> claim_toplevel_name n "function"
  ) prog;
  global_address_names := List.fold_left (fun names -> function
    | Ast.LetDef (name, _, _, _, _, _, _) -> StringSet.add name names
    | _ -> names) StringSet.empty prog;
  (* GitHub issue #227 item 2: at most one `vector_table` declaration per
     program. Unlike every other toplevel item, `vector_table` claims no
     name in toplevel_names above (it is anonymous -- nothing else could
     ever reference it by name), so a second declaration would otherwise
     go undetected here and only surface as a confusing duplicate-symbol
     error from the linker once codegen emits `el1_vectors` twice. *)
  (match List.filter (function Ast.VectorTableDef _ -> true | _ -> false) prog with
   | _ :: (Ast.VectorTableDef (_, loc)) :: _ ->
       raise (TypeError (loc, "a program may declare at most one vector_table"))
   | _ -> ());
  (* Closed enums are finite static sorts. Keep their nominal case names,
     rather than their machine discriminants, so equal integer encodings in
     unrelated enums cannot satisfy one another's state contracts. *)
  let static_enum_defs : (string, string list * bool) Hashtbl.t =
    Hashtbl.create 8 in
  List.iter (function
    | Ast.EnumDef (name, _, cases, is_nonexhaustive) ->
        Hashtbl.replace static_enum_defs name
          (List.map fst cases, is_nonexhaustive)
    | _ -> ()) prog;
  Hashtbl.reset view_kinds;
  Hashtbl.reset view_params;
  List.iter (function
    | Ast.ViewDef (name, kind, params, _, _) ->
        Hashtbl.replace view_kinds name kind;
        Hashtbl.replace view_params name params
    | _ -> ()) prog;
  Hashtbl.reset variant_defs;
  Hashtbl.reset variant_params;
  Hashtbl.reset generic_variant_params;
  List.iter (function
    | Ast.VariantDef (name, params, cases, _, _) ->
        Hashtbl.replace variant_defs name cases;
        Hashtbl.replace variant_params name params
    | Ast.GenericVariantDef (name, tparams, params, cases, _, loc) ->
        if params <> [] then
          raise (TypeError (loc, Printf.sprintf
            "generic variant '%s' cannot also declare static parameters yet"
            name));
        Hashtbl.replace variant_defs name cases;
        Hashtbl.replace variant_params name params;
        Hashtbl.replace generic_variant_params name tparams
    | _ -> ()) prog;
  Hashtbl.reset must_use_variants;
  List.iter (function
    | Ast.VariantDef (name, _, _, true, _)
    | Ast.GenericVariantDef (name, _, _, _, true, _) ->
        Hashtbl.replace must_use_variants name ()
    | _ -> ()) prog;
  Hashtbl.reset indexed_struct_params;
  Hashtbl.reset indexed_struct_kinds;
  Hashtbl.reset function_where;
  Hashtbl.reset io_handle_accesses;
  Hashtbl.reset function_holder;
  List.iter (function
    | Ast.OwnedStructDef (name, kind, params, _, _, _, _, _, _) ->
        Hashtbl.replace indexed_struct_params name params;
        Hashtbl.replace indexed_struct_kinds name kind
    | _ -> ()) prog;
  let opaque_names = List.fold_left (fun names -> function
    | Ast.OpaqueStructDef (name, _, _, _) -> StringSet.add name names
    | _ -> names
  ) StringSet.empty prog in
  let concrete_struct_names = List.fold_left (fun names -> function
    | Ast.StructDef (name, _, _, _, _, _)
    | Ast.OwnedStructDef (name, _, _, _, _, _, _, _, _) ->
        StringSet.add name names
    | _ -> names
  ) StringSet.empty prog in
  let ordinary_struct_fields = List.fold_left (fun defs -> function
    | Ast.StructDef (name, fields, _, _, _, _) ->
        StringMap.add name fields defs
    | _ -> defs
  ) StringMap.empty prog in
  let rec type_contains_authority ~fields_by_name ~matches seen ty =
    let nested name =
      if StringSet.mem name seen then false
      else
        let seen = StringSet.add name seen in
        (match StringMap.find_opt name fields_by_name with
         | Some fields -> List.exists (fun (_, field_ty) ->
             type_contains_authority ~fields_by_name ~matches seen field_ty) fields
         | None ->
             (match Hashtbl.find_opt variant_defs name with
              | Some cases -> List.exists (fun (_, payload) ->
                  Option.fold ~none:false
                    ~some:(type_contains_authority ~fields_by_name ~matches seen) payload) cases
              | None -> false)) in
    match ty with
    | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
        matches name ty || nested name
    | Ast.TypeVariant (name, _, arguments) ->
        matches name ty || nested name ||
        List.exists (type_contains_authority ~fields_by_name ~matches seen) arguments
    | Ast.TypePtr t | Ast.TypeAlignedPtr (_, t) | Ast.TypeIo t
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _)
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeSingleton (t, _) | Ast.TypeRefined (_, _, t, _)
    | Ast.TypeMultiple (_, t) | Ast.TypeExists (_, _, t)
    | Ast.TypeArraySym (t, _) | Ast.TypeSliceSym (t, _) ->
        type_contains_authority ~fields_by_name ~matches seen t
    | Ast.TypeTuple ts ->
        List.exists (type_contains_authority ~fields_by_name ~matches seen) ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists (type_contains_authority ~fields_by_name ~matches seen) args
        || type_contains_authority ~fields_by_name ~matches seen ret
    | _ -> false
  in
  let type_contains_fixed_dma_authority ty =
    type_contains_authority ~fields_by_name:ordinary_struct_fields
      ~matches:(fun _ -> Dma_fixed_registry.type_mentions_token)
      StringSet.empty ty in
  dma_prefix_owner_candidates := List.fold_left (fun names -> function
    | Ast.FuncDef f when List.exists Init_state.readonly_result_prefix
        (Init_state.contracts_of f.def_loc) ->
        (match f.params with
         | [_, Some (Ast.TypeBorrow (Ast.TypeIndexed (name, _)))] ->
             StringSet.add name names
         | _ -> names)
    | _ -> names) StringSet.empty prog;
  let has_prefix_owners = Init_state.has_owner_prefixes () ||
    not (StringSet.is_empty !dma_prefix_owner_candidates) in
  let prefix_fields_by_name =
    if not has_prefix_owners then StringMap.empty else
    List.fold_left (fun fields -> function
      | Ast.OwnedStructDef (name, _, _, declared, _, _, _, _, _) ->
          StringMap.add name declared fields
      | _ -> fields) ordinary_struct_fields prog in
  let type_contains_owner_prefix ty =
    has_prefix_owners &&
    type_contains_authority ~fields_by_name:prefix_fields_by_name
      ~matches:(fun name _ -> Init_state.owner_prefix name <> None || readonly_dma_owner name)
      StringSet.empty ty in
  let affine_names = List.fold_left (fun names -> function
    | Ast.OpaqueStructDef (name, Ast.KindAffine, _, _) -> StringSet.add name names
    | Ast.OwnedStructDef (name, Ast.KindAffine, _, _, _, _, _, _, _) ->
        StringSet.add name names
    | Ast.ViewDef (name, Ast.KindAffine, _, _, _) -> StringSet.add name names
    | _ -> names
  ) StringSet.empty prog in
  affine_opaque_names := affine_names;
  let linear_names = List.fold_left (fun names -> function
    | Ast.OpaqueStructDef (name, Ast.KindLinear, _, _) -> StringSet.add name names
    | Ast.OwnedStructDef (name, Ast.KindLinear, _, _, _, _, _, _, _) ->
        StringSet.add name names
    | Ast.ViewDef (name, Ast.KindLinear, _, _, _) -> StringSet.add name names
    | _ -> names
  ) StringSet.empty prog in
  linear_opaque_names := linear_names;
  Hashtbl.reset variant_kinds;
  let join_kind a b = match a, b with
    | Ast.KindLinear, _ | _, Ast.KindLinear -> Ast.KindLinear
    | Ast.KindAffine, _ | _, Ast.KindAffine -> Ast.KindAffine
    | _ -> Ast.KindPlain
  in
  let rec payload_kind = function
    | Ast.TypeExists (_, _, body) -> payload_kind body
    | Ast.TypeNamed name ->
        if StringSet.mem name linear_names then Ast.KindLinear
        else if StringSet.mem name affine_names then Ast.KindAffine
        else
          (match StringMap.find_opt name ordinary_struct_fields with
           | Some fields ->
               List.fold_left (fun kind (_, ty) ->
                 join_kind kind (payload_kind ty)
               ) Ast.KindPlain fields
           | None -> Ast.KindPlain)
    | Ast.TypeView (name, _) ->
        Option.value (Hashtbl.find_opt view_kinds name)
          ~default:Ast.KindPlain
    | Ast.TypeVariant (name, _, _) ->
        Option.value (Hashtbl.find_opt variant_kinds name)
          ~default:Ast.KindPlain
    | Ast.TypeIndexed (name, _) ->
        Option.value (Hashtbl.find_opt indexed_struct_kinds name)
          ~default:Ast.KindPlain
    | Ast.TypePtr (Ast.TypeNamed name) ->
        if StringSet.mem name linear_names then Ast.KindLinear
        else if StringSet.mem name affine_names then Ast.KindAffine
        else Ast.KindPlain
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t | Ast.TypeIo t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypePtr t
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> payload_kind t
    | Ast.TypeTuple ts ->
        List.fold_left (fun kind t -> join_kind kind (payload_kind t))
          Ast.KindPlain ts
    | Ast.TypeFn (args, ret, _) ->
        List.fold_left (fun kind t -> join_kind kind (payload_kind t))
          (payload_kind ret) args
    | _ -> Ast.KindPlain
  in
  List.iter (function
    | Ast.VariantDef (name, _, cases, _, _) ->
        let kind = List.fold_left (fun kind (_, payload) ->
          match payload with
          | None -> kind
          | Some ty -> join_kind kind (payload_kind ty)
        ) Ast.KindPlain cases in
        if kind <> Ast.KindPlain then Hashtbl.replace variant_kinds name kind
    | _ -> ()) prog;
  global_align_bytes_baseline := List.fold_left (fun m -> function
    | Ast.LetDef (name, _, _, Some n, _, _, _) -> StringMap.add name n m
    | _ -> m
  ) StringMap.empty prog;
  (* GitHub issue #1008 (D52): module membership, grants and the parser's
     constant references, before any privacy table is read. *)
  (let decl_file = Hashtbl.create 64 in
   let files = Hashtbl.create 64 in
   List.iter (fun item ->
     let note name loc =
       let f = Ast.source_file_of_loc loc in
       Hashtbl.replace files f ();
       Option.iter (fun n -> Hashtbl.replace decl_file n f) name in
     match item with
     | Ast.FuncDef f -> note (Some f.name) f.def_loc
     | Ast.LetDef (n, _, _, _, _, _, loc) | Ast.ConstDef (n, _, _, loc) -> note (Some n) loc
     | _ -> ()) prog;
   Module_scope.check
     ~files:(Hashtbl.fold (fun f () acc -> f :: acc) files [])
     ~decl_file_of:(Hashtbl.find_opt decl_file));
  Hashtbl.reset private_globals;
  List.iter (function
    | Ast.LetDef (name, _, _, _, _, true, loc) ->
        Hashtbl.replace private_globals name (Ast.source_file_of_loc loc)
    | _ -> ()
  ) prog;
  Hashtbl.iter (fun record fields ->
    (* GitHub issue #1423: the record's declaration names each refusal. *)
    let record_loc = List.fold_left (fun found -> function
      | Ast.StructDef (name, _, _, _, _, loc) when name = record -> loc
      | _ -> found) Lexing.dummy_pos prog in
    (match fields with
     | [(_, Ast.TypeArray (_, count))] when count > 0 -> ()
     | _ -> raise (TypeError (record_loc,
         Printf.sprintf "struct dma_fixed '%s' requires one nonempty fixed array field"
           record)));
    (match List.find_opt (function
       | Ast.StructDef (name, _, _, _, _, _) -> name = record
       | _ -> false) prog with
     | Some (Ast.StructDef (_, [(field, _)], _, _, private_fields, _))
       when List.mem field private_fields -> ()
     | Some (Ast.StructDef (_, _, _, _, _, loc)) ->
         raise (TypeError (loc, Printf.sprintf
           "struct dma_fixed '%s' requires a private array field" record))
     | _ -> raise (TypeError (Lexing.dummy_pos,
         "internal error: fixed DMA registry has no struct declaration")));
    let globals = List.filter_map (function
      | Ast.LetDef (name, Some (Ast.TypeNamed sname), init, align,
                    is_mutable, is_private, loc) when sname = record ->
          Some (name, init, align, is_mutable, is_private, loc)
      | _ -> None) prog in
    (match globals with
     | [(name, None, Some _, true, true, _)] ->
         Dma_fixed_registry.register_allocation record name
     | [(_, _, _, _, _, loc)] ->
         raise (TypeError (loc, Printf.sprintf
           "struct dma_fixed '%s' requires one private mutable aligned global without an initializer"
           record))
     | _ -> raise (TypeError (record_loc, Printf.sprintf
         "struct dma_fixed '%s' requires exactly one fixed global allocation"
         record)));
    let slots = List.filter_map (function
      | Ast.LetDef (name, Some ty, init, _, is_mutable, is_private, loc)
        when Dma_fixed_registry.type_contains_slot record ty ->
          Some (name, ty, init, is_mutable, is_private, loc)
      | _ -> None) prog in
    (match slots with
     | [(name, Ast.TypeNamed ty, None, true, true, _)]
       when name = Dma_fixed_registry.slot_global record
            && ty = Dma_fixed_registry.slot_type record -> ()
     | _ -> raise (TypeError (record_loc, Printf.sprintf
         "fixed DMA record '%s' must have only its compiler-created owner slot"
         record))))
    Dma_fixed_registry.records;
  List.iter (function
    | Ast.LetDef (name, Some ty, _, _, _, _, loc)
      when type_contains_fixed_dma_authority ty
           && not (Hashtbl.fold (fun record _ allowed ->
             allowed || name = Dma_fixed_registry.slot_global record
               && ty = Ast.TypeNamed (Dma_fixed_registry.slot_type record))
             Dma_fixed_registry.records false) ->
        raise (TypeError (loc, Printf.sprintf
          "global '%s' cannot carry fixed DMA authority" name))
    | _ -> ()) prog;
  Hashtbl.reset private_functions;
  List.iter (function
    | Ast.FuncDef { name; is_private = true; def_loc; _ } ->
        let file = match Device_protocol_registry.private_file_of_setter name with
          | Some declaring -> declaring
          | None -> Ast.source_file_of_loc def_loc in
        Hashtbl.replace private_functions name file
    | _ -> ()
  ) prog;
  let_match_binder_entries := [];
  locally_bound_names := StringSet.empty;
  opaque_struct_names_all := opaque_names;
  Hashtbl.reset private_opaque_types;
  Hashtbl.reset private_struct_fields;
  Hashtbl.reset private_struct_lit;
  Hashtbl.reset private_views;
  Hashtbl.reset type_decl_files;
  List.iter (fun item ->
    let note name loc = Hashtbl.replace type_decl_files name (Ast.source_file_of_loc loc) in
    match item with
    | Ast.StructDef (name, _, _, _, _, loc)
    | Ast.OwnedStructDef (name, _, _, _, _, _, _, _, loc)
    | Ast.OpaqueStructDef (name, _, _, loc)
    | Ast.ViewDef (name, _, _, _, loc)
    | Ast.VariantDef (name, _, _, _, loc)
    | Ast.GenericVariantDef (name, _, _, _, _, loc) -> note name loc
    | _ -> ()) prog;
  List.iter (function
    | Ast.OpaqueStructDef (name, _, true, loc) ->
        Hashtbl.replace private_opaque_types name (Ast.source_file_of_loc loc)
    | Ast.StructDef (sname, _, _, _, privs, loc) when privs <> [] ->
        Hashtbl.replace private_struct_lit sname (Ast.source_file_of_loc loc);
        List.iter (fun f ->
          Hashtbl.replace private_struct_fields (sname, f) (Ast.source_file_of_loc loc)
        ) privs
    | Ast.OwnedStructDef (sname, _, _, _, _, _, privs, is_private, loc) ->
        if is_private || privs <> [] then
          Hashtbl.replace private_struct_lit sname (Ast.source_file_of_loc loc);
        List.iter (fun f ->
          Hashtbl.replace private_struct_fields (sname, f) (Ast.source_file_of_loc loc)
        ) privs
    | Ast.ViewDef (name, _, _, true, loc) ->
        Hashtbl.replace private_views name (Ast.source_file_of_loc loc)
    | _ -> ()
  ) prog;
  Hashtbl.reset stable_owner_fields;
  Hashtbl.reset stable_owner_structs;
  (* GitHub issue #368: an indexed ordinary struct is an OwnedStructDef
     carrying KindPlain (see parser.mly), so stable owner registration has
     to see both spellings or an indexed container silently stops being
     stable owner storage. *)
  let register_stable_owner sname fields private_fields =
        List.iter (fun (fname, ty) ->
          let variant_linear = match ty with
            | Ast.TypeVariant (name, _, targs) ->
                Hashtbl.find_opt variant_kinds name = Some Ast.KindLinear
                || List.exists (fun t -> is_linear_payload_ty (Types.of_ast t)) targs
            | _ -> false
          in
          match ty with
          | Ast.TypeVariant _ when variant_linear && List.mem fname private_fields ->
              Hashtbl.replace stable_owner_fields (sname, fname) ();
              Hashtbl.replace stable_owner_structs sname ()
          | _ -> ()
        ) fields
  in
  List.iter (function
    | Ast.StructDef (sname, fields, _, _, private_fields, _) ->
        register_stable_owner sname fields private_fields
    | Ast.OwnedStructDef (sname, Ast.KindPlain, _, fields, _, _, private_fields, _, _) ->
        register_stable_owner sname fields private_fields
    | _ -> ()
  ) prog;
  let ast_is_stable_owner_struct = function
    | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
        Hashtbl.mem stable_owner_structs name
    | _ -> false
  in
  (* GitHub issue #158 (OWNERSHIP_KERNEL.md #131/#132, "indexed owners
     stored in arbitrary fields, arrays, globals, or other stable
     places"): a FIXED-SIZE ARRAY of a stable owner struct, as a
     top-level global, is the one array shape allowed to "contain"
     stable owner storage -- every array ELEMENT is its own independent
     stable location (its own lock + its own linear slot), addressed by
     a runtime index exactly the way the place operations' own "same
     syntactic container" check (static_place_key's new Index case
     below) already requires: `&arr[i].lock` and `arr[i].state` must be
     the SAME `i`, proven by structural identity within one call, not
     by resolving `i`'s actual runtime value. This is narrower than
     "arbitrary stable places" in general -- still only a private
     mutable global with no initializer, still no nesting inside a
     struct field/tuple/function signature (ast_contains_stable_owner_value
     below keeps rejecting those, unchanged) -- but it is the concrete
     minimal case a real per-page copy-on-write table (up to
     MAX_PROCESS_PAGES entries) actually needs, and the one this feature
     was implemented against. *)
  let ast_is_stable_owner_array = function
    | Ast.TypeArray ((Ast.TypeNamed name | Ast.TypeIndexed (name, _)), _) ->
        Hashtbl.mem stable_owner_structs name
    | _ -> false
  in
  let rec ast_contains_stable_owner_value ty =
    match ty with
    | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
        Hashtbl.mem stable_owner_structs name
    | Ast.TypeIo t | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _)
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeSingleton (t, _) | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
    | Ast.TypeExists (_, _, t) -> ast_contains_stable_owner_value t
    | Ast.TypeTuple ts -> List.exists ast_contains_stable_owner_value ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists ast_contains_stable_owner_value args
        || ast_contains_stable_owner_value ret
    | Ast.TypePtr _ | Ast.TypeAlignedPtr _ -> false
    | _ -> false
  in
  let validation_static_scope : (string, Ast.type_expr) Hashtbl.t option ref =
    ref None in
  let allow_implicit_static = ref false in
  let is_integer_static_sort = function
    | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
    | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
    | Ast.TypeIsize | Ast.TypeUsize -> true
    | _ -> false
  in
  let validate_static_sort loc = function
    | sort when is_integer_static_sort sort -> ()
    | Ast.TypeNamed "addr" -> ()
    | Ast.TypeNamed name ->
        (match Hashtbl.find_opt static_enum_defs name with
         | Some (_, false) -> ()
         | Some (_, true) -> raise (TypeError (loc, Printf.sprintf
             "non-exhaustive enum '%s' cannot be used as a finite static sort"
             name))
         | None -> raise (TypeError (loc, Printf.sprintf
             "static sort '%s' is not addr, a primitive integer, or an exhaustive enum"
             name)))
    | sort -> raise (TypeError (loc, Printf.sprintf
        "static sort must be addr, a primitive integer, or an exhaustive enum, got %s"
        (Types.to_string (Types.of_ast sort))))
  in
  let static_sort_of_value loc = function
    | Ast.TypeRefined (_, _, base, _) | Ast.TypeMultiple (_, base) -> base
    | (Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
      | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
      | Ast.TypeIsize | Ast.TypeUsize) as t -> t
    (* GitHub issue #347: `&T`/`&mut T` are reference VALUES with the same
       representation as a pointer, so an address identity on one means
       exactly what it means on `*T` -- see SPEC.md's "Indexed Runtime
       Owners" on pointer singletons. Without this, a branded API had to
       take a raw pointer, undoing issue #314 at its own call sites. *)
    | Ast.TypePtr _ | Ast.TypeAlignedPtr _
    | Ast.TypeRef _ | Ast.TypeRefMut _ -> Ast.TypeNamed "addr"
    | t -> raise (TypeError (loc, Printf.sprintf
        "singleton '@' requires an integer or pointer runtime type, got %s"
        (Types.to_string (Types.of_ast t))))
  in
  let check_static_const loc sort n =
    if not (is_integer_static_sort sort) then
      raise (TypeError (loc, Printf.sprintf
        "static integer %d cannot be used where addr or enum sort %s is required"
        n (Types.to_string (Types.of_ast sort))));
    let fits = match sort with
      | Ast.TypeU8 -> n >= 0 && n < 256
      | Ast.TypeU16 -> n >= 0 && n < 65536
      | Ast.TypeU32 | Ast.TypeU64 | Ast.TypeUsize -> n >= 0
      | Ast.TypeI8 -> n >= -128 && n < 128
      | Ast.TypeI16 -> n >= -32768 && n < 32768
      | Ast.TypeI32 | Ast.TypeI64 | Ast.TypeIsize -> true
      | _ -> false
    in
    if not fits then raise (TypeError (loc, Printf.sprintf
      "static integer %d does not fit its declared sort" n))
  in
  let rec check_static_arg loc sort = function
    | Ast.StaticGlobal (name, use_loc) ->
        if sort <> Ast.TypeNamed "addr" then
          raise (TypeError (loc,
            "a global address static argument requires sort addr"));
        if not (StringSet.mem name !global_address_names) then
          raise (TypeError (loc, Printf.sprintf
            "global address '&%s' must name a global let declaration" name));
        (match Hashtbl.find_opt private_globals name with
         | Some file when not (Module_scope.visible ~name ~decl_file:file use_loc) ->
             raise (TypeError (use_loc, Printf.sprintf
               "'%s' is a private global declared in '%s'; it may only be referenced from that same file"
               name file))
         | _ -> ())
    | Ast.StaticInt n -> check_static_const loc sort n
    | Ast.StaticAdd (a, b) | Ast.StaticSub (a, b) | Ast.StaticMul (a, b) ->
        (match sort with
         | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
         | Ast.TypeUsize | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32
         | Ast.TypeI64 | Ast.TypeIsize -> ()
         | _ -> raise (TypeError (loc,
             "static arithmetic needs an integer sort")));
        check_static_arg loc sort a;
        check_static_arg loc sort b
    | Ast.StaticEnum (enum_name, case_name) ->
        validate_static_sort loc sort;
        (match sort with
         | Ast.TypeNamed expected when expected <> enum_name ->
             raise (TypeError (loc, Printf.sprintf
               "static enum case '%s::%s' has sort %s, but %s is required"
               enum_name case_name enum_name expected))
         | Ast.TypeNamed expected ->
             if expected = "addr" then
               raise (TypeError (loc, Printf.sprintf
                 "static enum case '%s::%s' cannot be used where addr is required"
                 enum_name case_name))
             else
               let cases, _ = Hashtbl.find static_enum_defs expected in
               if not (List.mem case_name cases) then
                 raise (TypeError (loc, Printf.sprintf
                   "unknown static enum case '%s::%s'" expected case_name))
         | _ -> raise (TypeError (loc, Printf.sprintf
             "static enum case '%s::%s' cannot be used where an integer sort is required"
             enum_name case_name)))
    | Ast.StaticName name ->
        (match !validation_static_scope with
         | None -> raise (TypeError (loc, Printf.sprintf
             "static name '%s' is not in scope" name))
         | Some scope ->
             (match Hashtbl.find_opt scope name with
              | Some old when old <> sort ->
                  raise (TypeError (loc, Printf.sprintf
                    "static name '%s' is used with inconsistent static sorts" name))
              | Some _ -> ()
              | None when !allow_implicit_static
                          && sort = Ast.TypeNamed "addr"
                          && StringSet.mem name !global_address_names ->
                  (* GitHub issue #1207: a bare name in an addr slot binds a
                     new static parameter, which only looks like the global
                     of that name; guarded_by and every `&name` mean the
                     global itself, so the two spellings disagreed. *)
                  raise (TypeError (loc, Printf.sprintf
                    "static name '%s' would bind a new addr parameter that shadows the global '%s'; write '&%s' for the global, or rename the parameter"
                    name name name))
              | None when !allow_implicit_static -> Hashtbl.add scope name sort
              | None -> raise (TypeError (loc, Printf.sprintf
                  "static name '%s' is not bound by this function signature or struct"
                  name))))
  in
  let validate_effects ~allow_declaration_only ~allow_noreturn loc kind name effects =
    let seen = ref StringSet.empty in
    List.iter (fun eff ->
      let rule = match Effect_rules.find eff with
        | Some rule -> rule
        | None ->
        raise (TypeError (loc, Printf.sprintf
          "unknown effect '%s' on %s '%s'; supported effects are %s"
          eff kind name (String.concat ", " Effect_rules.names))) in
      if rule.declaration = Effect_rules.Checked_noreturn && not allow_noreturn then
        raise (TypeError (loc,
          "'noreturn' requires a concrete function declaration"));
      if not rule.function_pointer && not allow_declaration_only then
        raise (TypeError (loc,
          Printf.sprintf "'%s' is a function declaration role, not a function-pointer call effect" eff));
      if StringSet.mem eff !seen then
        raise (TypeError (loc, Printf.sprintf
          "duplicate effect '%s' on %s '%s'" eff kind name));
      seen := StringSet.add eff !seen
    ) effects;
    List.iter (fun effect_name ->
      if StringSet.mem effect_name !seen then begin
        let rule = Option.get (Effect_rules.find effect_name) in
        List.iter (fun forbidden ->
          if StringSet.mem forbidden !seen then begin
            let message = match effect_name, forbidden with
              | "interrupt", "exception" -> Printf.sprintf
                  "%s '%s' cannot be both interrupt and exception" kind name
              | "interrupt", "mmu_off" | "exception", "mmu_off" -> Printf.sprintf
                  "%s '%s' cannot combine mmu_off with interrupt or exception" kind name
              | "interrupt", other | "exception", other -> Printf.sprintf
                  "%s '%s' cannot be both %s and %s" kind name effect_name other
              | "mmu_off", "requires_mmu" -> Printf.sprintf
                  "%s '%s' cannot be both mmu_off and requires_mmu" kind name
              | "mmu_off", ("interrupt" | "exception") -> Printf.sprintf
                  "%s '%s' cannot combine mmu_off with interrupt or exception" kind name
              | left, right -> Printf.sprintf
                  "%s '%s' cannot combine %s with %s" kind name left right in
            raise (TypeError (loc, message))
          end
        ) rule.excludes_declared
      end
    ) Effect_rules.names
  in
  let validate_static_application loc kind name formals args =
    if List.length args <> List.length formals then
      raise (TypeError (loc, Printf.sprintf
        "%s '%s' expects %d static argument(s), got %d"
        kind name (List.length formals) (List.length args)));
    List.iter (fun (_, sort) -> validate_static_sort loc sort) formals;
    List.iter2 (fun arg (_, sort) -> check_static_arg loc sort arg)
      args formals
  in
  let rec validate_static_type loc ty =
    match ty with
    | Ast.TypeExists _ ->
        raise (TypeError (loc,
          "exists is only valid as the outermost payload type of a variant case in Slice 3"))
    | Ast.TypeNamed name when Hashtbl.mem indexed_struct_params name ->
        let arity = List.length (Hashtbl.find indexed_struct_params name) in
        raise (TypeError (loc, Printf.sprintf
          "indexed struct '%s' requires %d static argument(s); write %s[...]"
          name arity name))
    | Ast.TypeView (name, args) ->
        (match Hashtbl.find_opt view_params name with
         | None -> raise (TypeError (loc, Printf.sprintf
             "unknown erased view '%s'" name))
         | Some formals when args = [] && formals <> [] ->
             raise (TypeError (loc, Printf.sprintf
               "indexed view '%s' requires %d static argument(s); write %s[...]"
               name (List.length formals) name))
         | Some formals ->
             validate_static_application loc "view" name formals args)
    | Ast.TypeVariant (name, args, _) ->
        (match Hashtbl.find_opt variant_params name with
         | None -> raise (TypeError (loc, Printf.sprintf
             "unknown variant '%s'" name))
         | Some formals ->
             validate_static_application loc "variant" name formals args)
    | Ast.TypeIndexed (name, args) ->
        (match Hashtbl.find_opt indexed_struct_params name with
         | None -> raise (TypeError (loc, Printf.sprintf
             "'%s' is not an indexed runtime struct" name))
         | Some formals ->
             if List.length args <> List.length formals then
               raise (TypeError (loc, Printf.sprintf
                 "indexed struct '%s' expects %d static argument(s), got %d"
                 name (List.length formals) (List.length args)));
             List.iter2 (fun arg (_, sort) -> check_static_arg loc sort arg)
               args formals)
    | Ast.TypeSingleton (base, arg) ->
        validate_static_type loc base;
        check_static_arg loc (static_sort_of_value loc base) arg
    (* GitHub issue #1421: an opaque struct has no layout, so an alignment
       claims nothing about it; and the ownership rules key on *H, so an
       aligned affine/linear handle escaped them (dropped, or used twice). *)
    | Ast.TypeAlignedPtr (_, Ast.TypeNamed name)
      when StringSet.mem name !opaque_struct_names_all ->
        raise (TypeError (loc, Printf.sprintf
          "*align(N) %s: '%s' is an opaque struct, which has no layout to \
           align; write *%s" name name name))
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> validate_static_type loc t
    | Ast.TypeFn (args, ret, effects) ->
        Option.iter
          (validate_effects ~allow_declaration_only:false ~allow_noreturn:false loc "function pointer type" "fn")
          effects;
        List.iter (validate_static_type loc) args;
        validate_static_type loc ret
    | Ast.TypeTuple ts -> List.iter (validate_static_type loc) ts
    | _ -> ()
  in
  let rec validate_complete_type loc behind_ptr = function
    | Ast.TypeNamed "addr" ->
        raise (TypeError (loc,
          "addr is a checker-only static sort and cannot be used as a runtime type"))
    | Ast.TypeNamed name when StringSet.mem name opaque_names && not behind_ptr ->
        raise (TypeError (loc, Printf.sprintf
          "opaque struct '%s' is incomplete and may only be used behind a pointer" name))
    | Ast.TypePtr inner -> validate_complete_type loc true inner
    | Ast.TypeIo inner -> validate_complete_type loc behind_ptr inner
    | Ast.TypeArray (inner, _) | Ast.TypeSlice (inner, _, _) ->
        validate_complete_type loc false inner
    | Ast.TypeFn (args, ret, _) ->
        List.iter (validate_complete_type loc false) args;
        validate_complete_type loc false ret
    | Ast.TypeRefined (_, _, base, _) | Ast.TypeMultiple (_, base) -> validate_complete_type loc false base
    | Ast.TypeBorrow inner | Ast.TypeBorrowMut inner | Ast.TypeSink inner
    | Ast.TypeSingleton (inner, _) -> validate_complete_type loc behind_ptr inner
    | Ast.TypeRef inner | Ast.TypeRefMut inner -> validate_complete_type loc true inner
    | Ast.TypeExists (_, _, inner) -> validate_complete_type loc behind_ptr inner
    | Ast.TypeIndexed _ -> ()
    | _ -> ()
  in
  let rec contains_borrow = function
    | Ast.TypeBorrow _ | Ast.TypeBorrowMut _ | Ast.TypeSink _ -> true
    | Ast.TypePtr t | Ast.TypeIo t -> contains_borrow t
    | Ast.TypeTuple ts -> List.exists contains_borrow ts
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> contains_borrow t
    | Ast.TypeFn (args, ret, _) ->
        List.exists contains_borrow args || contains_borrow ret
    | Ast.TypeRefined (_, _, base, _) | Ast.TypeMultiple (_, base) | Ast.TypeSingleton (base, _) -> contains_borrow base
    | Ast.TypeExists (_, _, body) -> contains_borrow body
    | _ -> false
  in
  (* GitHub issue #314/#319: &T/&mut T is, in v1, legal only as a function
     parameter type or a local `let` binding type -- not a struct field,
     global, return type, or array/slice element (no escape/lifetime
     analysis is implemented for it yet; see #314's #132 discussion for
     why that is deliberate, not deferred-and-forgotten). Mirrors
     contains_borrow's own shape/call sites exactly. *)
  let rec contains_ref = function
    | Ast.TypeRef _ | Ast.TypeRefMut _ -> true
    | Ast.TypePtr t | Ast.TypeIo t -> contains_ref t
    | Ast.TypeTuple ts -> List.exists contains_ref ts
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> contains_ref t
    | Ast.TypeFn (args, ret, _) ->
        List.exists contains_ref args || contains_ref ret
    | Ast.TypeRefined (_, _, base, _) | Ast.TypeMultiple (_, base) | Ast.TypeSingleton (base, _) -> contains_ref base
    | Ast.TypeExists (_, _, body) -> contains_ref body
    | _ -> false
  in
  (* &T/&mut T may only wrap a plain named struct -- the whole point is a
     struct borrow, not a general-purpose pointer alternative. Rejects
     nonsensical/underspecified shapes like &usize, &*T, or &&T up front. *)
  let validate_ref_referent loc = function
    | Ast.TypeNamed _ -> ()
    | inner -> raise (TypeError (loc, Printf.sprintf
        "&/&mut may only wrap a plain struct type, not '%s'"
        (Ast.show_type_expr inner))) in
  let is_kinded name =
    StringSet.mem name affine_names || StringSet.mem name linear_names in
  (* OWNERSHIP_KERNEL.md Stage 1 storage bans, declaration side: a linear
     pointer may not appear in any type that IS storage (struct fields,
     globals) or that nests it inside a container (arrays, slices --
     anywhere, including locals). Bare `*L` locals/params are the only
     legal homes until Stage 3's place tracking. The store-side runtime
     checks (AssignField/AssignIndex/AssignDeref) in infer_stmt are the
     load-bearing enforcement; these declaration bans reject the storage
     shapes up front so the error points at the declaration. *)
  let rec type_mentions_linear = function
    | Ast.TypeNamed n | Ast.TypeView (n, _) -> StringSet.mem n linear_names
    | Ast.TypeIndexed (n, _) -> StringSet.mem n linear_names
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> type_mentions_linear t
    | Ast.TypeTuple ts -> List.exists type_mentions_linear ts
    (* Variants have their own storage rules through
       type_mentions_variant/type_mentions_kinded_variant below. Do not
       fold them into this raw linear-storage predicate as well. *)
    | Ast.TypeVariant _ -> false
    | Ast.TypeExists (_, _, body) -> type_mentions_linear body
    | _ -> false
  in
  let rec type_mentions_view = function
    | Ast.TypeView _ -> true
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> type_mentions_view t
    | Ast.TypeTuple ts -> List.exists type_mentions_view ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_view args || type_mentions_view ret
    | Ast.TypeExists (_, _, body) -> type_mentions_view body
    | _ -> false
  in
  let is_direct_view_type ty = match ty with
    | Ast.TypeView _ -> true
    | _ -> false
  in
  let rec type_mentions_variant ty = match Ast.strip_singleton ty with
    | Ast.TypeVariant _ -> true
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> type_mentions_variant t
    | Ast.TypeTuple ts -> List.exists type_mentions_variant ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_variant args || type_mentions_variant ret
    | Ast.TypeExists (_, _, body) -> type_mentions_variant body
    | _ -> false
  in
  let rec type_mentions_kinded_variant ty = match Ast.strip_singleton ty with
    | Ast.TypeVariant (name, _, targs) ->
        Hashtbl.mem variant_kinds name
        || List.exists type_mentions_kinded_variant targs
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> type_mentions_kinded_variant t
    | Ast.TypeTuple ts -> List.exists type_mentions_kinded_variant ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_kinded_variant args
        || type_mentions_kinded_variant ret
    | Ast.TypeExists (_, _, body) -> type_mentions_kinded_variant body
    | _ -> false
  in
  let is_direct_variant_type ty = match ty with
    | Ast.TypeVariant _ -> true
    | _ -> false
  in
  let is_direct_variant_tuple = function
    | Ast.TypeTuple elements ->
        List.exists is_direct_variant_type elements
        && List.for_all (fun element ->
             not (type_mentions_variant element)
             || is_direct_variant_type element) elements
    | _ -> false
  in
  let rec type_mentions_exists = function
    | Ast.TypeExists _ -> true
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> type_mentions_exists t
    | Ast.TypeTuple ts -> List.exists type_mentions_exists ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_exists args || type_mentions_exists ret
    | _ -> false
  in
  let rec type_mentions_indexed_owner = function
    | Ast.TypeIndexed (name, _) ->
        (match Hashtbl.find_opt indexed_struct_kinds name with
         | Some (Ast.KindAffine | Ast.KindLinear) -> true
         | _ -> false)
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
    | Ast.TypeAlignedPtr (_, t) | Ast.TypeArray (t, _)
    | Ast.TypeSlice (t, _, _) -> type_mentions_indexed_owner t
    | Ast.TypeTuple ts -> List.exists type_mentions_indexed_owner ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_indexed_owner args || type_mentions_indexed_owner ret
    | Ast.TypeExists (_, _, body) -> type_mentions_indexed_owner body
    | _ -> false
  in
  let rec type_mentions_singleton = function
    | Ast.TypeSingleton _ -> true
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> type_mentions_singleton t
    | Ast.TypeTuple ts -> List.exists type_mentions_singleton ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists type_mentions_singleton args || type_mentions_singleton ret
    | Ast.TypeExists (_, _, body) -> type_mentions_singleton body
    | _ -> false
  in
  (* GitHub issue #896: a plain variant is a value like an integer or a
     plain struct. It may sit in an owned struct field, in another
     variant's payload, or in a global. Plain means: a declared
     (non-generic) variant with no static parameters, not must_use (storing
     the value would drop the obligation), no affine/linear kind, and every
     payload recursively free of erased views, indexed owners,
     existentials, borrows, stable owner storage, singletons and linear
     values; a nested variant payload must itself be plain. *)
  let plain_variant_defs = Hashtbl.create 16 in
  List.iter (function
    | Ast.VariantDef (name, params, cases, must_use, _) ->
        Hashtbl.replace plain_variant_defs name (params, cases, must_use)
    | _ -> ()) prog;
  let rec is_plain_variant_type_in seen ty = match ty with
    | Ast.TypeVariant (name, [], []) when not (List.mem name seen) ->
        not (Hashtbl.mem variant_kinds name)
        && (match Hashtbl.find_opt plain_variant_defs name with
            | Some ([], cases, false) ->
                List.for_all (fun (_, payload) -> match payload with
                  | None -> true
                  | Some schema -> plain_variant_payload (name :: seen) schema)
                  cases
            | _ -> false)
    | _ -> false
  and plain_variant_payload seen schema = match schema with
    | Ast.TypeVariant _ -> is_plain_variant_type_in seen schema
    | _ ->
        not (type_mentions_variant schema)
        && not (type_mentions_view schema)
        && not (type_mentions_indexed_owner schema)
        && not (type_mentions_exists schema)
        && not (contains_borrow schema)
        && not (ast_contains_stable_owner_value schema)
        && not (type_mentions_singleton schema)
        && not (type_mentions_linear schema)
        && payload_kind schema = Ast.KindPlain
  in
  let is_plain_variant_type ty = is_plain_variant_type_in [] ty in
  let rec singleton_under_storage inside = function
    | Ast.TypeSingleton _ -> inside
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) ->
        singleton_under_storage true t
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) ->
        singleton_under_storage inside t
    | Ast.TypeTuple ts -> List.exists (singleton_under_storage inside) ts
    | Ast.TypeFn (args, ret, _) ->
        List.exists (singleton_under_storage false) args
        || singleton_under_storage false ret
    | _ -> false
  in
  let rec indexed_owner_under_indirection inside = function
    | Ast.TypeIndexed (name, _) -> inside &&
        (match Hashtbl.find_opt indexed_struct_kinds name with
         | Some (Ast.KindAffine | Ast.KindLinear) -> true
         | _ -> false)
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) ->
        indexed_owner_under_indirection true t
    | Ast.TypeFn (args, ret, _) ->
        List.exists (indexed_owner_under_indirection true) args
        || indexed_owner_under_indirection true ret
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
    | Ast.TypeSingleton (t, _) -> indexed_owner_under_indirection inside t
    | Ast.TypeTuple ts -> List.exists (indexed_owner_under_indirection inside) ts
    | _ -> false
  in
  (* OWNERSHIP_KERNEL.md 5.9: tuples are values, not storage. A tuple type
     may appear only at the top level of a return type, parameter type, or
     local let annotation -- never under a pointer/array/slice/io (and, via
     the LetDef/StructDef checks below, never as a global or field). *)
  let rec tuple_under_indirection inside = function
    | Ast.TypeTuple ts ->
        inside || List.exists (tuple_under_indirection inside) ts
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) ->
        tuple_under_indirection true t
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) ->
        tuple_under_indirection inside t
    | Ast.TypeSingleton (t, _) -> tuple_under_indirection inside t
    | _ -> false
  in
  let rec type_mentions_tuple = function
    | Ast.TypeTuple _ -> true
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeAlignedPtr (_, t)
    | Ast.TypeSingleton (t, _)
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> type_mentions_tuple t
    | Ast.TypeExists (_, _, body) -> type_mentions_tuple body
    | _ -> false
  in
  (* GitHub issue #240 (capability-based reformulation, see that issue's
     comment thread): a struct field's pointer type is rejected unless it
     is already structurally incapable of pointer forgery -- today that
     means only a pointer to an affine/linear opaque struct, which
     already rejects arithmetic, indexing, dereference, and cast-away
     unconditionally (check_ptr_arith_complete, check_deref_complete,
     check_resource_cast_away), regardless of where the pointer value
     lives. An ordinary `*T`/`*align(N) T` field can still do all of
     those, so it can hide exactly the ownership/lifetime relationship
     this issue's Motivation describes. `*io T` used to be exempt here,
     deferred pending issue #316's MMIO scoping decision -- #316 resolved
     by requiring `unsafe` for `*io` construction uniformly, with the same
     capability-based reasoning this rule already uses (`*io T` supports
     the identical arithmetic/indexing/dereference as ordinary `*T`, so a
     `*io T` field can hide the same ownership/lifetime relationship via a
     paired, unenforced length field, e.g. `chan_regs: *io ChanRegs;
     chan_count: usize;` walked as `chan_regs + i`) -- extended here for
     consistency rather than left as a standing exemption. The repo-wide
     survey this decision was based on found exactly one real occurrence
     (examples/common_qemu/gic_regs.tkb's `GicRegs`, seven UNRELATED
     scattered-address registers with no paired length field at all, not
     an MMIO block hazard in practice), migrated to individual
     module-level `*io` globals -- the same pattern every other MMIO
     driver in this codebase already uses, and the one this rule's own
     error message below points to. A single large, OFFSET-CONSISTENT
     register block (the shape a future PCI-config/ACPI/dtb-discovered
     device would actually want) was never blocked by this rule in the
     first place: that is a `*io Struct` POINTER VARIABLE (`let regs: *io
     BigRegBlock = ...;`), not a struct FIELD, and `p.field` on it is
     already a volatile field load with compiler-checked offsets (see
     "MMIO / Volatile" in SPEC.md) -- entirely unaffected by this rule,
     which only governs pointer types stored INSIDE another struct's own
     fields. *)
  let struct_field_ptr_pointee_is_inert = function
    | Ast.TypeNamed sname ->
        StringSet.mem sname !affine_opaque_names
        || StringSet.mem sname !linear_opaque_names
    | _ -> false
  in
  let check_struct_field_pointer sname fname sloc ty =
    match ty with
    | Ast.TypePtr pointee | Ast.TypeAlignedPtr (_, pointee) ->
        if not (struct_field_ptr_pointee_is_inert pointee) then
          raise (TypeError (sloc, Printf.sprintf
            "struct field '%s.%s' cannot hold pointer type '%s': it still \
             supports arithmetic, indexing, and dereference, which can \
             hide an ownership/lifetime relationship (GitHub issue #240); \
             use a slice, an affine/linear opaque handle, or (for \
             individually named hardware registers) separate module-level \
             `*io`-qualified globals instead"
            sname fname (Ast.show_type_expr ty)))
    | _ -> ()
  in
  let rec linear_inside_container = function
    | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _) -> type_mentions_linear t
    | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t
    | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeAlignedPtr (_, t) ->
        linear_inside_container t
    | Ast.TypeSingleton (t, _) -> linear_inside_container t
    | Ast.TypeTuple ts -> List.exists linear_inside_container ts
    | _ -> false
  in
  (* GitHub issue #637 step A: a register block is reached through a
     handle, a reference or a pointer, never held or passed as a value. *)
  let rec reject_io_value loc (ty : Ast.type_expr) =
    match ty with
    | Ast.TypeNamed s when Io_struct_registry.is_io s ->
        raise (TypeError (loc, Printf.sprintf
          "io struct '%s' is a register block: reach it through an \
           IoHandle(%s), a reference or a pointer, not as a value" s s))
    | Ast.TypeArray (t, _) | Ast.TypeBorrow t | Ast.TypeBorrowMut t
    | Ast.TypeSink t -> reject_io_value loc t
    | Ast.TypeTuple ts -> List.iter (reject_io_value loc) ts
    | _ -> ()
  in
  let rec validate_param_type loc ty =
    reject_io_value loc ty;
    validate_static_type loc ty;
    match ty with
    | Ast.TypeFn (args, ret, effects) when scoped_callback_signature ty <> None ->
        if effects = None then raise (TypeError (loc,
          "scoped borrowed callbacks require an explicit effect contract"));
        List.iter (function
          | Ast.TypeBorrow (Ast.TypeIndexed _ as owner) as param ->
              validate_param_type loc param;
              validate_complete_type loc false owner
          | param when contains_borrow param || type_mentions_indexed_owner param
                       || type_mentions_view param || type_mentions_linear param
                       || (match param with Ast.TypeFn _ -> true | _ -> false) ->
              raise (TypeError (loc,
                "scoped callbacks permit borrowed indexed owners and ordinary value arguments only"))
          | param -> validate_param_type loc param) args;
        if type_mentions_indexed_owner ret || type_mentions_view ret
           || type_mentions_linear ret then raise (TypeError (loc,
          "scoped callbacks cannot return ownership or authority"));
        validate_nonparam_type loc ret
    (* GitHub issue #1651 (D67): a shared borrow of a closed variant, read
       only by `match *p` (match through a reference). *)
    | Ast.TypeBorrow (Ast.TypeRef (Ast.TypeVariant (name, [], []) as inner))
      when Hashtbl.mem variant_defs name ->
        validate_complete_type loc true inner
    | Ast.TypeBorrow (Ast.TypeSingleton ((Ast.TypeRef inner | Ast.TypeRefMut inner), _))
    | Ast.TypeBorrow (Ast.TypeRef inner | Ast.TypeRefMut inner) ->
        validate_ref_referent loc inner;
        validate_complete_type loc true inner
    | Ast.TypeBorrow ((Ast.TypePtr _ | Ast.TypeAlignedPtr _
                      | Ast.TypeSlice _) as inner) ->
        validate_complete_type loc false inner
    | Ast.TypeBorrow (Ast.TypeView (name, _) as inner)
      when Hashtbl.mem view_kinds name -> validate_complete_type loc false inner
    | Ast.TypeBorrow (Ast.TypeIndexed (name, _) as inner)
      when is_kinded name -> validate_complete_type loc false inner
    | Ast.TypeBorrow (Ast.TypeVariant (name, _, _) as inner)
      when Hashtbl.mem variant_kinds name -> validate_complete_type loc false inner
    (* GitHub issue #623: a device span is tied to its device token, so a
       descriptor writer receives it as a nonretaining parameter. *)
    | Ast.TypeBorrow (Ast.TypeNamed name as inner)
      when name = Dma_fixed_registry.span_type || Io_span.is_type name ->
        validate_complete_type loc false inner
    | Ast.TypeBorrow _ ->
        raise (TypeError (loc,
          "borrow is only valid on a reference, raw/aligned pointer, slice, affine/linear opaque pointer, indexed owner, erased view, kinded variant, or device span parameter"))
    | Ast.TypeBorrowMut (Ast.TypeIndexed (name, _))
      when Init_state.owner_prefix name <> None ->
        raise (TypeError (loc, "an owner prefix invariant cannot be mutably borrowed"))
    | Ast.TypeBorrowMut (Ast.TypeIndexed (name, _) as inner)
      when is_kinded name -> validate_complete_type loc false inner
    | Ast.TypeBorrowMut _ ->
        raise (TypeError (loc,
          "borrow mut is only valid on an affine/linear indexed runtime owner parameter"))
    | Ast.TypeSink (Ast.TypeView (name, _) as inner)
      when Hashtbl.mem view_kinds name -> validate_complete_type loc false inner
    | Ast.TypeSink (Ast.TypePtr (Ast.TypeNamed name) as inner)
      when is_kinded name -> validate_complete_type loc false inner
    | Ast.TypeSink (Ast.TypeIndexed (name, _) as inner)
      when is_kinded name -> validate_complete_type loc false inner
    | Ast.TypeSink (Ast.TypeVariant (name, _, _) as inner)
      when Hashtbl.mem variant_kinds name -> validate_complete_type loc false inner
    | Ast.TypeSink _ ->
        raise (TypeError (loc,
          "sink is only valid on an affine/linear opaque pointer, indexed owner, erased view, or kinded variant parameter"))
    | Ast.TypeRef inner ->
        validate_ref_referent loc inner;
        validate_complete_type loc true inner
    | Ast.TypeRefMut inner ->
        validate_ref_referent loc inner;
        validate_complete_type loc true inner
    (* GitHub issue #347: `&mut T @ place` parses (via parser.mly's
       lift_singleton) as the REFERENCE indexed by place, exactly as
       `*T @ place` does for a pointer -- so it still wraps the entire
       parameter type, and the referent is validated the same way. *)
    | Ast.TypeSingleton ((Ast.TypeRef inner | Ast.TypeRefMut inner), _) ->
        validate_ref_referent loc inner;
        validate_complete_type loc true inner
    | ty ->
        if ast_contains_stable_owner_value ty then
          raise (TypeError (loc,
            "stable owner containers cannot be passed by value; pass a pointer to their private global storage"));
        if contains_borrow ty then
          raise (TypeError (loc,
            "borrow/sink must wrap the entire function parameter type"));
        if contains_ref ty then
          raise (TypeError (loc,
            "&/&mut must wrap the entire function parameter type"));
        if type_mentions_view ty && not (is_direct_view_type ty) then
          raise (TypeError (loc,
            "an erased view must be the entire function parameter type; it cannot live inside a runtime container or function pointer"));
        if type_mentions_variant ty && not (is_direct_variant_type ty)
           && not (is_direct_variant_tuple ty) then
          raise (TypeError (loc,
            "a variant must be the entire function parameter type in Slice 3"));
        if type_mentions_exists ty then
          raise (TypeError (loc,
            "exists is opened by matching a variant payload; it is not a direct parameter type in Slice 3"));
        if tuple_under_indirection false ty then
          raise (TypeError (loc,
            "a tuple cannot live behind a pointer or inside an array/slice: \
             tuples are values, not storage (OWNERSHIP_KERNEL.md 5.9)"));
        if indexed_owner_under_indirection false ty then
          raise (TypeError (loc,
            "an indexed owner cannot live behind a pointer or inside storage"));
        if singleton_under_storage false ty then
          raise (TypeError (loc,
            "a singleton value cannot live behind a pointer or inside array/slice storage"));
        validate_complete_type loc false ty
  and validate_nonparam_type ?(allow_ref=false) ?(names_only=false) loc ty =
    if not names_only then reject_io_value loc ty;
    validate_static_type loc ty;
    if contains_borrow ty then
      raise (TypeError (loc, "borrow/sink is only valid in function parameter types"));
    (match ty with
     | (Ast.TypeRef inner | Ast.TypeRefMut inner) when allow_ref ->
         validate_ref_referent loc inner
     | _ ->
         if contains_ref ty then
           raise (TypeError (loc,
             "&/&mut is only valid in a function parameter type or a local \
              let binding type (GitHub issue #314/#319): not a struct \
              field, global, return type, or array/slice element")));
    if type_mentions_view ty && not (is_direct_view_type ty) then
      raise (TypeError (loc,
        "an erased view cannot live inside a runtime container or function pointer"));
    if type_mentions_variant ty && not (is_direct_variant_type ty)
       && not (is_direct_variant_tuple ty) then
      raise (TypeError (loc,
        "a variant cannot live inside another runtime container in Slice 3"));
    if type_mentions_exists ty then
      raise (TypeError (loc,
        "exists is only valid as a variant payload type in Slice 3"));
    if tuple_under_indirection false ty then
      raise (TypeError (loc,
        "a tuple cannot live behind a pointer or inside an array/slice: \
         tuples are values, not storage (OWNERSHIP_KERNEL.md 5.9)"));
    if linear_inside_container ty then
      raise (TypeError (loc,
        "a linear value cannot live inside an array/slice: it would escape \
         obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will lift this)"));
    if indexed_owner_under_indirection false ty then
      raise (TypeError (loc,
        "an indexed owner cannot live behind a pointer, function pointer, array, or slice"));
    if singleton_under_storage false ty then
      raise (TypeError (loc,
        "a singleton value cannot live behind a pointer or inside array/slice storage"));
    validate_complete_type loc false ty
  in
  (* A `let`/LetMatch annotation may ALSO be a bare existential, packaging an
     indexed owner/view/tuple exactly like a variant payload does (same
     restriction, same reason: an existential's whole point is hiding the
     concrete index, and only these three shapes have a runtime
     representation that does not otherwise depend on it). Reuses the
     variant-payload validator's own "bind_all, then validate the stripped
     body under a scope that knows the bound names" pattern; the temporary
     scope is swapped back out afterward since a local `let`'s existential
     names are meant to be fresh to that one declaration, not to leak into
     the rest of the enclosing function the way a function's own static
     parameters do. *)
  let validate_let_type loc ty =
    match ty with
    | Ast.TypeExists _ ->
        let saved_scope = !validation_static_scope in
        let saved_implicit = !allow_implicit_static in
        let scope = Hashtbl.create 8 in
        let rec bind_all = function
          | Ast.TypeExists (name, sort, body) ->
              validate_static_sort loc sort;
              if Hashtbl.mem scope name then
                raise (TypeError (loc, Printf.sprintf
                  "duplicate existential '%s' in let binding" name));
              Hashtbl.add scope name sort;
              bind_all body
          | body -> body
        in
        let body = bind_all ty in
        (match body with
         | Ast.TypeIndexed _ | Ast.TypeView _ | Ast.TypeTuple _ -> ()
         | _ -> raise (TypeError (loc,
             "an existential let binding must package an indexed runtime \
              owner, erased view, or tuple containing owners")));
        validation_static_scope := Some scope;
        allow_implicit_static := false;
        validate_nonparam_type loc body;
        validation_static_scope := saved_scope;
        allow_implicit_static := saved_implicit
    | _ -> validate_nonparam_type ~allow_ref:true loc ty
  in
  let rec validate_expr_types (e : Ast.expr) =
    (match e.desc with
     | Ast.Cast (ty, x) ->
         (* GitHub issue #314/#319: `x as &T`/`x as &mut T` is a legal cast
            target (see infer_expr's Cast case for the actual semantics --
            only a same-referent raw pointer, gated by `unsafe`, or another
            &/&mut of the same referent, may cast INTO &T/&mut T); allow it
            here too, same as validate_let_type already does for a `let`
            annotation. *)
         validate_nonparam_type ~allow_ref:true e.loc ty; validate_expr_types x
     | Ast.SizeOf ty | Ast.AlignOf ty
     | Ast.OffsetOf (ty, _) ->
         if type_mentions_view ty then
           raise (TypeError (e.loc, erased_view_layout_error));
         (* Naming a register block's size or layout makes no value. *)
         validate_nonparam_type ~names_only:true e.loc ty
     | Ast.ContainsStableOwner ty ->
         (* This structural predicate does not ask for runtime layout. *)
         validate_nonparam_type ~names_only:true e.loc ty
     | Ast.BinOp (_, a, b) -> validate_expr_types a; validate_expr_types b
     | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x | Ast.FieldGet (x, _)
     | Ast.Unsafe x -> validate_expr_types x
     | Ast.Call (_, xs) | Ast.StructLit xs | Ast.TupleLit xs -> List.iter validate_expr_types xs
     | Ast.VariantCtor (_, _, payload) -> validate_expr_types payload
     | Ast.Index (base, i) -> validate_expr_types base; validate_expr_types i
     | Ast.SliceOf (base, lo, hi) ->
         validate_expr_types base; validate_expr_types lo; validate_expr_types hi
     | Ast.ViewLit (name, args) ->
         (match Hashtbl.find_opt view_params name with
          | None -> raise (TypeError (e.loc, Printf.sprintf
              "unknown erased view '%s'" name))
          | Some formals ->
              validate_static_application e.loc "view" name formals args)
     | Ast.Assign (lhs, rhs) -> validate_expr_types lhs; validate_expr_types rhs
     | Ast.IntLit _ | Ast.BoolLit _ | Ast.StringLit _ | Ast.ByteSliceLit _ | Ast.Var _
     | Ast.EnumVariant _ | Ast.EmbedFile _ -> ())
  and validate_stmt_types (s : Ast.stmt) =
    (match s.desc with
     | Ast.Let (_, _, ty, init, _) ->
         Option.iter (fun t ->
           if ast_contains_stable_owner_value t then
             raise (TypeError (s.loc,
               "stable owner container storage must be a private mutable global, not a local value"))
         ) ty;
         Option.iter (validate_let_type s.loc) ty;
         Option.iter validate_expr_types init
     | Ast.For (_, ty, lo, hi, body) ->
         Option.iter (validate_nonparam_type s.loc) ty;
         validate_expr_types lo; validate_expr_types hi;
         List.iter validate_stmt_types body
     | Ast.Return (Some e) | Ast.Expr e | Ast.Yield e -> validate_expr_types e
     | Ast.Return None -> ()
     | Ast.LetTuple (_, e) -> validate_expr_types e
     | Ast.Block body | Ast.UnsafeBlock body -> List.iter validate_stmt_types body
     | Ast.While (c, body) ->
         validate_expr_types c; List.iter validate_stmt_types body
     | Ast.If (c, yes, no) ->
         validate_expr_types c; List.iter validate_stmt_types yes;
         List.iter validate_stmt_types no
     | Ast.ForEach (_, e, body) ->
         validate_expr_types e; List.iter validate_stmt_types body
     | Ast.Match (e, arms) ->
         validate_expr_types e;
         List.iter (function
           | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
           | Ast.ArmByteSliceLit (_, b) ->
               List.iter validate_stmt_types b) arms
     | Ast.LetMatch (_, _, ty, disc, arms) ->
         Option.iter (fun t ->
           if ast_contains_stable_owner_value t then
             raise (TypeError (s.loc,
               "stable owner container storage must be a private mutable global, not a local value"))
         ) ty;
         Option.iter (validate_let_type s.loc) ty;
         validate_expr_types disc;
         List.iter (function
           | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
           | Ast.ArmByteSliceLit (_, b) ->
               List.iter validate_stmt_types b) arms
     | Ast.StaticAssert _
     | Ast.Break | Ast.Continue -> ())
  in
  let rec validate_toplevel_def = function
    | Ast.FuncDef f ->
        Option.iter
          (validate_effects ~allow_declaration_only:true ~allow_noreturn:true f.def_loc "function" f.name)
          f.effects;
        let scope = Hashtbl.create 8 in
        validation_static_scope := Some scope;
        allow_implicit_static := true;
        List.iter (fun (_, ty) -> Option.iter (validate_param_type f.def_loc) ty) f.params;
        (* Authority-derived region annotation on a slice or pointer return
           type (`-> [T; N..] @ name` / `-> *T @ name`, issues #106/#128):
           accepted ONLY here, as the whole return type of a function
           definition. The identity must occur in a borrowed indexed owner
           or view. Concrete pointer identities require one matching linear
           authority. The callee body has no new obligation; this is a
           reviewed API contract restricting the CALLER's use of the result.
           Pointer singleton parameters retain their ordinary addr-identity
           meaning because this branch is return-position-only. *)
        (match Option.bind f.ret_type region_return_annotation with
         | Some (base, arg, kind) ->
             let value_kind = region_kind_word kind in
             (match kind, base with
              | RegionGuard, Ast.TypeIndexed (name, _)
                when Hashtbl.find_opt indexed_struct_kinds name = Some Ast.KindLinear -> ()
              | RegionGuard, Ast.TypeView (name, _)
                when Hashtbl.find_opt view_kinds name = Some Ast.KindLinear -> ()
              | RegionGuard, _ -> raise (TypeError (f.def_loc,
                  "authority-derived guard returns require a linear indexed owner or view"))
              | _ -> ());
             (match arg with
              | Ast.StaticGlobal (name, _) when kind = RegionPointer ->
                  check_static_arg f.def_loc (Ast.TypeNamed "addr") arg;
                  (match region_return_authority_indices arg f.params with
                   | [_] -> ()
                   | [] -> raise (TypeError (f.def_loc, Printf.sprintf
                       "pointer return annotation '@ &%s' requires a matching borrowed linear indexed authority"
                       name))
                   | _ -> raise (TypeError (f.def_loc, Printf.sprintf
                       "pointer return annotation '@ &%s' is ambiguous between borrowed linear indexed authorities"
                       name)));
                  validate_nonparam_type ~allow_ref:true f.def_loc base
              | Ast.StaticGlobal _ ->
                  raise (TypeError (f.def_loc,
                    "a region return annotation must name a borrowed authority's static parameter, not a global address"))
              | Ast.StaticInt n ->
                  raise (TypeError (f.def_loc, Printf.sprintf
                    "%s return annotation '@ %d': a region annotation \
                     must name a static parameter, not an integer"
                    value_kind n))
              | Ast.StaticEnum (enum_name, case_name) ->
                  raise (TypeError (f.def_loc, Printf.sprintf
                    "%s return annotation '@ %s::%s': a region annotation \
                     must name a static parameter, not an enum case"
                    value_kind enum_name case_name))
              | Ast.StaticAdd _ | Ast.StaticSub _ | Ast.StaticMul _ ->
                  raise (TypeError (f.def_loc, Printf.sprintf
                    "%s return annotation: a region annotation must name a \
                     static parameter, not an arithmetic term" value_kind))
              | Ast.StaticName n ->
                  if region_return_authority_indices arg f.params = [] then begin
                    let authority_desc = match kind with
                      | RegionSlice -> "indexed-owner parameter"
                      | RegionPointer | RegionGuard -> "indexed-owner or indexed-view parameter"
                    in
                    raise (TypeError (f.def_loc, Printf.sprintf
                      "%s return annotation '@ %s': '%s' does not name a \
                       static index of any borrow or borrow mut %s of this \
                       function"
                      value_kind n n authority_desc))
                  end;
                  validate_nonparam_type ~allow_ref:true f.def_loc base)
         | None when (match f.ret_type with
             | Some ret -> ast_contains_stable_owner_value ret
             | None -> false) ->
             raise (TypeError (f.def_loc,
               "stable owner containers cannot be returned by value"))
         | None -> Option.iter (validate_nonparam_type f.def_loc) f.ret_type);
        allow_implicit_static := false;
        List.iter validate_stmt_types f.body
    | Ast.ExternFuncDef (name, params, ret, effects, eloc) ->
        if List.exists (fun (_, ty) -> Option.fold ~none:false ~some:type_contains_owner_prefix ty) params
           || Option.fold ~none:false ~some:type_contains_owner_prefix ret then
          raise (TypeError (eloc, "an extern function cannot carry an owner prefix invariant"));
        if (match Option.bind ret region_return_annotation with
            | Some (_, Ast.StaticGlobal _, RegionPointer) ->
                raise (TypeError (eloc,
                  "concrete-global pointer return annotations require a Takibi function body"))
            | Some (_, _, RegionGuard) -> true | _ -> false)
           || List.exists (fun (_, ty) -> Option.bind ty scoped_callback_signature <> None) params then
          raise (TypeError (eloc,
            "authority-derived guards and scoped callback entrances require a Takibi function body"));
        if List.exists (fun (_, ty) ->
             Option.fold ~none:false
               ~some:type_contains_fixed_dma_authority ty) params
           || Option.fold ~none:false
                ~some:type_contains_fixed_dma_authority ret then
          raise (TypeError (eloc, Printf.sprintf
            "extern function '%s' cannot carry fixed DMA authority"
            name));
        Option.iter (fun effects ->
          validate_effects ~allow_declaration_only:true ~allow_noreturn:true eloc
            "extern function" name effects;
          if List.exists (fun effect_name -> match Effect_rules.find effect_name with
            | Some rule -> rule.declaration_role | None -> false) effects then
            raise (TypeError (eloc, Printf.sprintf
              "extern function '%s' cannot be an interrupt or exception root, or an mmu_off root, because it has no body to check"
              name))
        ) effects;
        validation_static_scope := Some (Hashtbl.create 8);
        allow_implicit_static := true;
        List.iter (fun (pname, ty) -> match ty with
          | Some t -> validate_param_type eloc t
          | None -> raise (TypeError (eloc, Printf.sprintf
              "extern fn '%s' parameter '%s' has no type annotation; extern fn \
               parameters must be explicitly typed (there is no function body \
               to infer them from)" name pname))
        ) params;
        Option.iter (fun t ->
          if ast_contains_stable_owner_value t then
            raise (TypeError (eloc,
              "stable owner containers cannot be returned by value"));
          validate_nonparam_type eloc t
        ) ret
    | Ast.ConstDef (_gname, ty, init, gloc) ->
        validation_static_scope := None;
        allow_implicit_static := false;
        (match ty with
         | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
         | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU16Be
         | Ast.TypeU32 | Ast.TypeU32Be | Ast.TypeU64
         | Ast.TypeIsize | Ast.TypeUsize -> ()
         | _ ->
             raise (TypeError (gloc,
               "`const` declarations are restricted to primitive integer types; \
                use a global `let` for pointers, io registers, arrays, structs, \
                sizeof/offsetof-derived values, or other runtime constants")));
        validate_nonparam_type gloc ty;
        validate_expr_types init
    | Ast.LetDef (gname, ty, init, _, is_mutable, is_private, gloc) ->
        validation_static_scope := None;
        allow_implicit_static := false;
        (match ty with
         | Some t when ast_is_stable_owner_struct t || ast_is_stable_owner_array t ->
             if not is_private then
               raise (TypeError (gloc, Printf.sprintf
                 "stable owner container global '%s' must be private" gname));
             if not is_mutable then
               raise (TypeError (gloc, Printf.sprintf
                 "stable owner container global '%s' must be mutable" gname));
             if Option.is_some init then
               raise (TypeError (gloc, Printf.sprintf
                 "stable owner container global '%s' must use zero-initialized storage without an initializer"
                 gname))
         | Some t when ast_contains_stable_owner_value t ->
             raise (TypeError (gloc, Printf.sprintf
               "global '%s' cannot contain stable owner storage inside another value"
               gname))
         | _ -> ());
        Option.iter (fun t ->
          if type_mentions_view t then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' cannot hold an erased view" gname));
          if type_mentions_variant t && not (is_plain_variant_type t) then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' can hold only a plain variant (no must_use, \
               static parameters, generic arguments, affine/linear kind, \
               erased view, indexed owner, existential, borrow, singleton \
               or stable owner storage in any payload), and only as its \
               whole type" gname));
          if type_mentions_indexed_owner t then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' cannot hold an indexed owner" gname));
          if type_mentions_singleton t then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' cannot hold a singleton value in Slice 1" gname));
          if type_mentions_linear t then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' cannot hold a linear value: it would escape \
               obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will lift this)"
              gname));
          if type_mentions_tuple t then
            raise (TypeError (gloc, Printf.sprintf
              "global '%s' cannot hold a tuple: tuples are values, not \
               storage (OWNERSHIP_KERNEL.md 5.9)" gname));
          validate_nonparam_type gloc t) ty;
        Option.iter validate_expr_types init
    | Ast.StructDef (sname, fields, _, _, _, sloc) ->
        validation_static_scope := None;
        allow_implicit_static := false;
        List.iter (fun (fname, ty) ->
          (* GitHub issue #131 slice 3: guarded_by and `self`. *)
          (match Guarded_registry.lock_of sname fname with
           | Some lock ->
               (* GitHub issue #1159: a private plain field may be
                  guarded_by too; it is then reached only through
                  guarded_ref. A Place without linear content may not. *)
               (match ty with
                | Ast.TypeGenericInst ("Place", _)
                  when not (is_stable_owner_field sname fname) ->
                    raise (TypeError (sloc, Printf.sprintf
                      "guarded_by on '%s.%s': a Place field guarded by a lock \
                       holds linear content" sname fname))
                | _ -> ());
               if not (StringSet.mem lock !global_address_names) then
                 raise (TypeError (sloc, Printf.sprintf
                   "guarded_by on '%s.%s' names '%s', which is not a global"
                   sname fname lock))
           | None ->
               if Ast.type_mentions_static "self" ty then
                 raise (TypeError (sloc, Printf.sprintf
                   "'self' in '%s.%s' names the holder of a guarded_by place; \
                    declare the field guarded_by(lock)" sname fname)));
          if type_mentions_view ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold an erased view" sname fname));
          if type_mentions_kinded_variant ty then begin
            if not (is_stable_owner_field sname fname) then
              raise (TypeError (sloc, Printf.sprintf
                "struct field '%s.%s' cannot hold an affine/linear variant; stored linear state lives in a private Place(T) field"
                sname fname));
            (* GitHub issue #131: a place is the one stored linear slot.
               Its first case is the payload-free Empty, so a zeroed field
               starts empty. *)
            (match ty with
             | Ast.TypeVariant (name, _, [_]) when name = Generic_variant.place_name -> ()
             | _ -> raise (TypeError (sloc, Printf.sprintf
                 "struct field '%s.%s' holds linear state directly; declare it as a Place of that type"
                 sname fname)))
          end;
          (* GitHub issue #907: an unkinded variant in an ordinary field
             answers the same question as an owned field, a payload or a
             global (#896), so it uses the same predicate. Before #907 any
             unkinded variant passed here, including must_use, generic,
             static-parameter variants and variants nested in arrays or
             pointers; no program used those shapes. A Place field is
             stable owner storage with its own rules (#131). *)
          let is_place = match ty with
            | Ast.TypeVariant (name, _, [_]) -> name = Generic_variant.place_name
            | _ -> false
          in
          if not is_place && type_mentions_variant ty
             && not (type_mentions_kinded_variant ty)
             && not (is_plain_variant_type ty) then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' can hold only a plain variant (no \
               must_use, static parameters, generic arguments, affine/linear \
               kind, erased view, indexed owner, existential, borrow, \
               singleton or stable owner storage in any payload), and only \
               as the field's whole type"
              sname fname));
          if ast_contains_stable_owner_value ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot contain stable owner storage '%s'"
              sname fname (Ast.show_type_expr ty)));
          if type_mentions_indexed_owner ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold an indexed owner" sname fname));
          if type_mentions_singleton ty then
            raise (TypeError (sloc, Printf.sprintf
              "ordinary struct field '%s.%s' cannot hold a singleton value in Slice 1"
              sname fname));
          if type_mentions_linear ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a linear value: it would \
               escape obligation tracking (OWNERSHIP_KERNEL.md Stage 3 will \
               lift this)" sname fname));
          if type_mentions_tuple ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a tuple: tuples are values, \
               not storage (OWNERSHIP_KERNEL.md 5.9)" sname fname));
          check_struct_field_pointer sname fname sloc ty;
          validate_nonparam_type sloc ty) fields
    | Ast.OwnedStructDef (sname, okind, params, fields, _, _, private_fields, _, sloc) ->
        Option.iter (fun (prefix : Init_state.owner_prefix) ->
          if okind <> Ast.KindLinear || not (List.mem prefix.owner private_fields)
              || not (List.mem prefix.extent private_fields) || prefix.owner = prefix.extent then
            raise (TypeError (prefix.loc,
              "an owner prefix invariant requires distinct private owner and extent fields of a linear struct"));
          (match List.assoc_opt prefix.owner fields with
           | Some (Ast.TypeIndexed (owner, _))
               when Hashtbl.find_opt indexed_struct_kinds owner = Some Ast.KindLinear -> ()
           | _ -> raise (TypeError (prefix.loc,
               "an owner prefix field must hold an indexed linear owner")));
          (match List.assoc_opt prefix.extent fields with
           | Some Ast.TypeUsize | Some (Ast.TypeRefined (_, _, Ast.TypeUsize, _)) -> ()
           | _ -> raise (TypeError (prefix.loc,
               "an owner prefix extent field must have type usize"))))
          (Init_state.owner_prefix sname);
        let owned = okind <> Ast.KindPlain in
        let scope = Hashtbl.create 8 in
        List.iter (fun (name, sort) ->
          validate_static_sort sloc sort;
          if Hashtbl.mem scope name then
            raise (TypeError (sloc, Printf.sprintf
              "duplicate static parameter '%s' on struct '%s'" name sname));
          Hashtbl.add scope name sort
        ) params;
        validation_static_scope := Some scope;
        allow_implicit_static := false;
        (* GitHub issue #131, first slice: a linear struct may hold one
           linear indexed owner whose indices are all the struct's own, so
           the field's identity is exactly the struct's. It is borrowed
           while the struct lives and moved out only by consuming the
           whole struct (stored_owner_field_* below). *)
        (* #131 place rule, first slice (2026-10-09): the content may also
           be a linear token (a pointer to a linear opaque struct, such as a
           fixed-DMA CPU token), and a struct may hold several. Each field
           is a place: field_take empties it, field_put refills it. *)
        let stored_owner_field ty =
          okind = Ast.KindLinear &&
          (match ty with
           | Ast.TypeIndexed (name, args) ->
               Hashtbl.find_opt indexed_struct_kinds name = Some Ast.KindLinear
               && args <> []
               && List.for_all (function
                    | Ast.StaticName n -> List.mem_assoc n params
                    (* An integer index is fixed, so it names nothing the
                       struct must carry (a device protocol owner's
                       literal count, GitHub issue #740), as in the
                       `exists` form below. *)
                    | Ast.StaticInt _ -> true
                    | _ -> false) args
           | Ast.TypePtr (Ast.TypeNamed name) ->
               StringSet.mem name !linear_opaque_names
           (* GitHub issue #746: an owner whose identities are its own,
              closed by `exists` (a page's region inside PageOwner). Each
              index is a binder, a struct parameter, or an integer. *)
           | Ast.TypeExists _ ->
               let rec peel bound = function
                 | Ast.TypeExists (n, _, t) -> peel (n :: bound) t
                 | t -> (bound, t) in
               (match peel [] ty with
                | bound, Ast.TypeIndexed (name, args) ->
                    Hashtbl.find_opt indexed_struct_kinds name = Some Ast.KindLinear
                    && args <> []
                    && List.for_all (function
                         | Ast.StaticName n -> List.mem n bound || List.mem_assoc n params
                         | Ast.StaticInt _ -> true
                         | _ -> false) args
                | _ -> false)
           | _ -> false) in
        List.iter (fun (fname, ty) ->
          if stored_owner_field ty then begin
            Hashtbl.replace stored_owner_fields (sname, fname) ();
            match ty with
            | Ast.TypeExists _ ->
                (* The binders are the field's own: validate the body in a
                   copy of the struct's scope that also knows them. *)
                let saved = !validation_static_scope in
                let inner = Hashtbl.copy scope in
                let rec bind = function
                  | Ast.TypeExists (n, sort, body) ->
                      validate_static_sort sloc sort;
                      Hashtbl.replace inner n sort; bind body
                  | body -> body in
                let body = bind ty in
                validation_static_scope := Some inner;
                validate_nonparam_type sloc body;
                validation_static_scope := saved
            | _ -> validate_nonparam_type sloc ty
          end else begin
          if owned && ast_contains_stable_owner_value ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot contain stable owner storage '%s'"
              sname fname (Ast.show_type_expr ty)));
          if owned && type_mentions_view ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a nested erased view"
              sname fname));
          (* GitHub issue #907: an ordinary indexed struct answers the same
             question, so the rule no longer depends on [owned]: a free
             struct cannot hold a variant that carries linear state or
             static parameters (maintainer decision; hold it in an owned
             struct). A Place field keeps its own rules (#131). *)
          if (owned || not (match ty with
                | Ast.TypeVariant (name, _, [_]) -> name = Generic_variant.place_name
                | _ -> false))
             && type_mentions_variant ty
             && not (is_plain_variant_type ty) then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' can hold only a plain variant (no \
               must_use, static parameters, generic arguments, affine/linear \
               kind, erased view, indexed owner, existential, borrow, \
               singleton or stable owner storage in any payload), and only \
               as the field's whole type"
              sname fname));
          if owned && type_mentions_indexed_owner ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a nested indexed owner"
              sname fname));
          if type_mentions_linear ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a nested linear value"
              sname fname));
          if type_mentions_tuple ty then
            raise (TypeError (sloc, Printf.sprintf
              "struct field '%s.%s' cannot hold a tuple" sname fname));
          if singleton_under_storage false ty then
            raise (TypeError (sloc, Printf.sprintf
              "indexed owner field '%s.%s' cannot nest a singleton inside storage"
              sname fname));
          check_struct_field_pointer sname fname sloc ty;
          validate_nonparam_type sloc ty end) fields
    | Ast.VariantDef (vname, params, cases, _, vloc) ->
        if cases = [] then
          raise (TypeError (vloc, Printf.sprintf
            "variant '%s' must declare at least one case" vname));
        (* GitHub issue #345: the variant's own static parameters, checked
           the same way ViewDef's are below (valid sorts, no duplicates)
           and then made visible to every case payload's own static-name
           validation -- which is the entire point of declaring them. *)
        let param_seen = Hashtbl.create 8 in
        List.iter (fun (name, sort) ->
          validate_static_sort vloc sort;
          if Hashtbl.mem param_seen name then
            raise (TypeError (vloc, Printf.sprintf
              "duplicate static parameter '%s' on variant '%s'" name vname));
          Hashtbl.add param_seen name sort
        ) params;
        let seed_params scope =
          List.iter (fun (name, sort) -> Hashtbl.replace scope name sort) params
        in
        let seen = Hashtbl.create 8 in
        List.iter (fun (cname, payload) ->
          if Hashtbl.mem seen cname then
            raise (TypeError (vloc, Printf.sprintf
              "duplicate case '%s::%s'" vname cname));
          Hashtbl.add seen cname ();
          Option.iter (fun schema ->
            if ast_contains_stable_owner_value schema then
              raise (TypeError (vloc, Printf.sprintf
                "variant payload '%s::%s' cannot contain stable owner storage"
                vname cname));
            if contains_borrow schema then
              raise (TypeError (vloc, Printf.sprintf
                "variant payload '%s::%s' cannot contain borrow/sink"
                vname cname));
            if type_mentions_variant schema
               && not (is_plain_variant_type schema) then
              raise (TypeError (vloc, Printf.sprintf
                "variant payload '%s::%s' can nest only a plain variant (no \
                 must_use, static parameters, generic arguments, \
                 affine/linear kind, erased view, indexed owner, \
                 existential, borrow, singleton or stable owner storage in \
                 any payload), and only as the whole payload"
                vname cname));
            let rec strip_exists = function
              | Ast.TypeExists (_, _, body) -> strip_exists body
              | body -> body
            in
            let runtime_schema = strip_exists schema
            in
            (match runtime_schema with
             | Ast.TypeNamed name
               when StringSet.mem name concrete_struct_names
                    && Hashtbl.mem indexed_struct_kinds name ->
                 raise (TypeError (vloc, Printf.sprintf
                   "variant payload '%s::%s' cannot be an indexed owner struct; aggregate owner transfer is not implemented"
                   vname cname))
             | Ast.TypeNamed name
               when StringMap.mem name ordinary_struct_fields
                    && payload_kind runtime_schema <> Ast.KindPlain ->
                 raise (TypeError (vloc, Printf.sprintf
                   "variant payload '%s::%s' concrete struct must be unrestricted; nested affine/linear ownership is not implemented"
                   vname cname))
             | Ast.TypeArray _ ->
                 raise (TypeError (vloc, Printf.sprintf
                   "variant payload '%s::%s' cannot be an array in Slice 3; pass a slice or pointer instead"
                   vname cname))
             | _ -> ());
            (match schema with
             | Ast.TypeExists _ ->
                 let scope = Hashtbl.create 8 in
                 seed_params scope;
                 let rec bind_all = function
                   | Ast.TypeExists (name, sort, body) ->
                       validate_static_sort vloc sort;
                       if Hashtbl.mem scope name then
                         raise (TypeError (vloc, Printf.sprintf
                           "duplicate existential '%s' in payload '%s::%s'"
                           name vname cname));
                       Hashtbl.add scope name sort;
                       bind_all body
                   | body -> body
                 in
                 let body = bind_all schema in
                 (match body with
                  | Ast.TypeIndexed _ | Ast.TypeView _ | Ast.TypeTuple _ -> ()
                  | _ -> raise (TypeError (vloc, Printf.sprintf
                      "existential payload '%s::%s' must package an indexed runtime owner, erased view, or tuple containing owners"
                      vname cname)));
                 validation_static_scope := Some scope;
                 allow_implicit_static := false;
                 validate_static_type vloc body;
                 validate_complete_type vloc false body
             | body ->
                 let scope = Hashtbl.create 8 in
                 seed_params scope;
                 validation_static_scope := Some scope;
                 allow_implicit_static := false;
                 validate_static_type vloc body;
                 validate_complete_type vloc false body)
          ) payload
        ) cases;
        validation_static_scope := None
    | Ast.ViewDef (vname, _, params, _, vloc) ->
        let seen = Hashtbl.create 8 in
        List.iter (fun (name, sort) ->
          validate_static_sort vloc sort;
          if Hashtbl.mem seen name then
            raise (TypeError (vloc, Printf.sprintf
              "duplicate static parameter '%s' on view '%s'" name vname));
          Hashtbl.add seen name ()
        ) params;
        validation_static_scope := None
    | Ast.VectorTableDef (entries, loc) ->
        (* GitHub issue #227 item 2: slot range/uniqueness/exhaustiveness are
           all checked here, against toplevel_names (built above, still in
           scope) for target existence and Target_info for how many slots
           this architecture actually defines -- an architecture fact, not
           a language one (see Target_info.vector_table_contract's own
           comment). Codegen (lib/llvm_gen.ml) trusts this pass completely:
           it never re-checks range/uniqueness/exhaustiveness itself. *)
        let slot_count = match Target_info.vector_table_contract () with
          | Target_info.Fixed_slots n -> n
          | Target_info.Unsupported ->
              raise (TypeError (loc,
                "vector_table is unavailable because the selected target has no exception vector table contract"))
        in
        let seen = Hashtbl.create slot_count in
        List.iter (fun (slot, target) ->
          if slot < 0 || slot >= slot_count then
            raise (TypeError (loc, Printf.sprintf
              "vector_table slot %d is out of range for this target (must be 0..<%d)"
              slot slot_count));
          if Hashtbl.mem seen slot then
            raise (TypeError (loc, Printf.sprintf
              "vector_table slot %d is listed more than once" slot));
          Hashtbl.add seen slot ();
          (match Hashtbl.find_opt toplevel_names target with
           | Some ("function" | "symbol") -> ()
           | Some other -> raise (TypeError (loc, Printf.sprintf
               "vector_table target '%s' is %s %s, not a function or extern symbol"
               target (article_for other) other))
           | None -> raise (TypeError (loc, Printf.sprintf
               "vector_table target '%s' is not defined" target)))
        ) entries;
        for slot = 0 to slot_count - 1 do
          if not (Hashtbl.mem seen slot) then
            raise (TypeError (loc, Printf.sprintf
              "vector_table is missing slot %d (every slot 0..<%d must be listed exactly once)"
              slot slot_count))
        done
    | Ast.ExceptionEntryDef (name, fields, loc) ->
        (* GitHub issue #1578: the target gate, from the decision codegen
           uses, so a non-AArch64 target gets a type error, not a codegen BUG. *)
        (match Target_info.check_configured
                 (Target_info.exception_frame_lowering ~what:"exception_entry") with
         | Ok () -> ()
         | Error message -> raise (TypeError (loc, message)));
        (* The declaration owns one generated entry symbol. A dispatch form
           saves and resumes; a tail form checks the stack and branches to
           a terminal assembly body, which saves its already-allocated
           frame. Function signatures are checked in the later fenv pass. *)
        let frame_name = ref None and dispatch_name = ref None
        and before_name = ref None and guard_shift = ref None
        and guard_stack = ref None and guard_handler = ref None
        and dispatch_stack = ref None and after_switch = ref None
        and tail = ref None in
        List.iter (fun (key, value) -> match key with
          | "frame" -> frame_name := Some value
          | "dispatch" -> dispatch_name := Some value
          | "before" -> before_name := Some value
          | "stack_guard_shift" -> guard_shift := Some value
          | "stack_guard_stack" -> guard_stack := Some value
          | "stack_guard_handler" -> guard_handler := Some value
          | "dispatch_stack" -> dispatch_stack := Some value
          | "after_switch" -> after_switch := Some value
          | "tail" -> tail := Some value
          | other -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' has unknown key '%s' (expected frame, dispatch, tail, before, after_switch, dispatch_stack, stack_guard_shift, stack_guard_stack, or stack_guard_handler)"
              name other))
        ) fields;
        (* GitHub issue #1671: the riscv32 lowering is frame + dispatch
           only; the other keys describe AArch64 mechanisms (TPIDR_EL1
           per-core stacks, DAIF ordering) that have no riscv32 form yet. *)
        (let kind = Target_info.configured_exception_frame_kind () in
           List.iter (fun (key, _) ->
             if not (Target_info.exception_frame_key_lowered kind key) then
               raise (TypeError (loc, Printf.sprintf
                 "exception_entry '%s' key '%s' has no riscv32 lowering (riscv32 takes only frame and dispatch)"
                 name key))) fields);
        (match (!dispatch_name, !tail) with
         | (Some _, None) | (None, Some _) -> ()
         | _ -> raise (TypeError (loc, Printf.sprintf
             "exception_entry '%s' requires exactly one of dispatch or tail"
             name)));
        (match !tail with
         | None -> ()
         | Some _ ->
             if !before_name <> None || !after_switch <> None ||
                !dispatch_stack <> None then
               raise (TypeError (loc, Printf.sprintf
                   "exception_entry '%s' tail cannot use before, after_switch, or dispatch_stack"
                   name)));
        (* GitHub issue #377: the three stack_guard keys describe ONE
           mechanism -- test a bit of SP, and if it is wrong, land on a
           stack that is not the one being reported. Two of the three
           would generate a check with nowhere to go, so they are
           all-or-nothing rather than independently optional. *)
        (match (!guard_shift, !guard_stack, !guard_handler) with
         | (None, None, None) | (Some _, Some _, Some _) -> ()
         | _ -> raise (TypeError (loc, Printf.sprintf
             "exception_entry '%s' must give all three of stack_guard_shift, stack_guard_stack and stack_guard_handler, or none of them"
             name)));
        (* GitHub issue #920: the generated entry decides from the stack
           guard's discipline whether it is already on its dispatch stack
           (a nested exception), so the two come together. *)
        if !dispatch_stack <> None && !guard_shift = None then
          raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' dispatch_stack requires a stack guard" name));
        if !tail <> None && !guard_shift = None then
          raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' tail requires a stack guard" name));
        let frame = match !frame_name with
          | Some f -> f
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' is missing required key 'frame'" name))
        in
        let check_fn_target key target = match Hashtbl.find_opt toplevel_names target with
          | Some "function" -> ()
          | Some other -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' %s target '%s' is %s %s, not a function"
              name key target (article_for other) other))
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' %s target '%s' is not defined" name key target))
        in
        Option.iter (check_fn_target "dispatch") !dispatch_name;
        Option.iter (check_fn_target "before") !before_name;
        Option.iter (check_fn_target "after_switch") !after_switch;
        Option.iter (check_fn_target "stack_guard_handler") !guard_handler;
        (* The shift is the log of a kernel stack's size, so it has to be a
           number the generated `tbz` can carry -- a recorded `const` with
           a bare integer literal initializer, not a `let` and not an
           expression. Naming a constant rather than writing the number
           here keeps the fact in the kernel that owns the stack size. *)
        Option.iter (fun c ->
          match Const_env.find c with
          | Some v when v >= 0 && v < 64 -> ()
          | Some v -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' stack_guard_shift '%s' is %d, which is not a bit position in a 64-bit address"
              name c v))
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' stack_guard_shift '%s' is not a compile-time integer constant"
              name c))) !guard_shift;
        let check_symbol_target key sym =
          match Hashtbl.find_opt toplevel_names sym with
          | Some "symbol" -> ()
          | Some other -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' %s '%s' is %s %s, not an extern symbol"
              name key sym (article_for other) other))
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_entry '%s' %s '%s' is not defined" name key sym))
        in
        Option.iter (check_symbol_target "stack_guard_stack") !guard_stack;
        Option.iter (check_symbol_target "tail") !tail;
        (* GitHub issue #378: the stack `dispatch` runs on. The FRAME stays
           where it was saved -- it is the interrupted context, and a
           preempted process's context cannot live on a stack the next
           interrupt reuses -- so this moves the handler, not the frame. *)
        Option.iter (check_symbol_target "dispatch_stack") !dispatch_stack;
        validate_exception_frame "exception_entry" name loc frame
    | Ast.ExceptionRestoreDef (name, fields, loc) ->
        (* GitHub issue #1578: the target gate, from the decision codegen
           uses, so a non-AArch64 target gets a type error, not a codegen BUG. *)
        (match Target_info.check_configured
                 (Target_info.exception_frame_lowering ~what:"exception_restore") with
         | Ok () -> ()
         | Error message -> raise (TypeError (loc, message)));
        let frame_name = ref None and after_switch = ref None in
        List.iter (fun (key, value) -> match key with
          | "frame" -> frame_name := Some value
          | "after_switch" when not (Target_info.exception_frame_key_lowered
                                       (Target_info.configured_exception_frame_kind ()) "after_switch") ->
              raise (TypeError (loc, Printf.sprintf
                "exception_restore '%s' key 'after_switch' has no riscv32 lowering (riscv32 takes only frame)"
                name))
          | "after_switch" -> after_switch := Some value
          | other -> raise (TypeError (loc, Printf.sprintf
              "exception_restore '%s' has unknown key '%s' (expected frame or after_switch)"
              name other))
        ) fields;
        let frame = match !frame_name with
          | Some f -> f
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_restore '%s' is missing required key 'frame'" name))
        in
        Option.iter (fun target ->
          match Hashtbl.find_opt toplevel_names target with
          | Some "function" -> ()
          | Some other -> raise (TypeError (loc, Printf.sprintf
              "exception_restore '%s' after_switch target '%s' is %s %s, not a function"
              name target (article_for other) other))
          | None -> raise (TypeError (loc, Printf.sprintf
              "exception_restore '%s' after_switch target '%s' is not defined"
              name target))) !after_switch;
        validate_exception_frame "exception_restore" name loc frame
    | Ast.OpaqueStructDef _ | Ast.EnumDef _ | Ast.UseDef _
    | Ast.GenericStructDef _ | Ast.ExternSymbolDef _ | Ast.ProtocolDef _ -> ()
    (* GitHub issue #732: a generic variant is checked as the variant it
       would be with every type parameter replaced by a plain stand-in;
       what a type argument may be is checked at each instance. *)
    | Ast.GenericVariantDef (vname, tparams, params, cases, must_use, vloc) ->
        let seen = Hashtbl.create 4 in
        List.iter (fun name ->
          if Hashtbl.mem seen name then
            raise (TypeError (vloc, Printf.sprintf
              "duplicate type parameter '%s' on variant '%s'" name vname));
          Hashtbl.add seen name ()) tparams;
        let rec stand_in = function
          | Ast.TypeNamed name when Hashtbl.mem seen name -> Ast.TypeUsize
          | Ast.TypePtr t -> Ast.TypePtr (stand_in t)
          | Ast.TypeExists (n, sort, body) -> Ast.TypeExists (n, sort, stand_in body)
          | t -> t in
        validate_toplevel_def (Ast.VariantDef (vname, params,
          List.map (fun (c, payload) -> (c, Option.map stand_in payload)) cases,
          must_use, vloc))
  in
  List.iter validate_toplevel_def prog;
    (* GenericStructDef (GitHub issue #207): nothing to validate here yet
       -- its fields reference an unresolved type parameter, not a real
       type. Monomorphize.run (once it exists) is the only pass that ever
       elaborates one, producing an ordinary StructDef per concrete
       instantiation that this same validation then runs on normally. *)
  (* Pass 0: collect struct and enum definitions *)
  let senv = List.fold_left (fun m -> function
    | Ast.StructDef (name, fields, is_packed, align_opt, _, _) ->
        StringMap.add name (fields, is_packed, align_opt) m
    | Ast.OwnedStructDef (name, _, _, fields, is_packed, align_opt, _, _, _) ->
        StringMap.add name (fields, is_packed, align_opt) m
    | _ -> m
  ) StringMap.empty prog in
  (* The allocation's own declaration, so a layout diagnostic points at the
     line that would need a different alignment or extent. *)
  let global_decl_loc name = Option.value ~default:Lexing.dummy_pos
    (List.find_map (function
       | Ast.LetDef (n, _, _, _, _, _, loc) when n = name -> Some loc
       | _ -> None) prog) in
  Hashtbl.iter (fun record fields ->
    match fields, Dma_fixed_registry.allocation_of record with
    | [(_, (Ast.TypeArray (_, _) as array_ty))], Some global ->
        let decl_loc = global_decl_loc global in
        let size = match const_type_size senv array_ty with
          | Some bytes -> bytes
          | None -> raise (TypeError (decl_loc, Printf.sprintf
              "fixed DMA allocation '%s' has no known byte extent" global)) in
        (match Target_info.dma_cache_contract () with
         | Target_info.Cache_line line ->
             let alignment = Option.value
               (StringMap.find_opt global !global_align_bytes_baseline)
               ~default:1 in
             if alignment mod line <> 0 || size mod line <> 0 then
               raise (TypeError (decl_loc, Printf.sprintf
                 "fixed DMA allocation '%s' must have cache-line-aligned storage and extent"
                 global));
             (* GitHub issue #1233: the extent half, recounted by z3. *)
             record_size_obligation senv decl_loc ~rule:"size-dma-lines"
               ~claim:(Printf.sprintf "sizeof(%s) is a multiple of %d"
                         (size_claim_name array_ty) line) array_ty
               (fun size -> Printf.sprintf "(= (mod %s %d) 0)" size line)
         | Target_info.Coherent -> ()
         | Target_info.Unsupported ->
             raise (TypeError (decl_loc, Printf.sprintf
               "fixed DMA allocation '%s' has no cache-maintenance contract on this target"
               global)))
    | _ -> assert false) Dma_fixed_registry.records;
  let eenv = List.fold_left (fun m -> function
    | Ast.EnumDef (name, ty_opt, variants, is_ne) ->
        let underlying = match ty_opt with Some t -> t | None -> Ast.TypeU32 in
        let (_, resolved) = List.fold_left (fun (next, acc) (vname, vopt) ->
          let v = match vopt with Some v -> v | None -> next in
          (v + 1, acc @ [(vname, v)])
        ) (0, []) variants in
        StringMap.add name (underlying, resolved, is_ne) m
    | _ -> m
  ) StringMap.empty prog in
  (* Pass 1: collect function signatures *)
  (* Builtin names are reserved: infer_expr's Call case dispatches on them
     BEFORE consulting fenv, so a same-named user/extern function would be
     silently unreachable -- reject the definition instead. *)
  let check_reserved_fn loc name =
    if Language_words.is_reserved_function_name name then
      raise (TypeError (loc,
        Printf.sprintf "'%s' is a compiler builtin and cannot be redefined" name))
  in
  let rec erase_static_for_abi = function
    | Ast.TypeSingleton (t, _) -> erase_static_for_abi t
    | Ast.TypeIndexed (name, _) -> Ast.TypeNamed name
    | Ast.TypePtr t -> Ast.TypePtr (erase_static_for_abi t)
    | Ast.TypeIo t -> Ast.TypeIo (erase_static_for_abi t)
    | Ast.TypeArray (t, n) -> Ast.TypeArray (erase_static_for_abi t, n)
    | Ast.TypeSlice (t, n, a) -> Ast.TypeSlice (erase_static_for_abi t, n, a)
    | Ast.TypeBorrow t -> Ast.TypeBorrow (erase_static_for_abi t)
    | Ast.TypeBorrowMut t -> Ast.TypeBorrowMut (erase_static_for_abi t)
    | Ast.TypeSink t -> Ast.TypeSink (erase_static_for_abi t)
    | Ast.TypeAlignedPtr (n, t) -> Ast.TypeAlignedPtr (n, erase_static_for_abi t)
    | Ast.TypeFn (args, ret, effects) ->
        Ast.TypeFn
          (List.map erase_static_for_abi args, erase_static_for_abi ret, effects)
    | Ast.TypeTuple ts -> Ast.TypeTuple (List.map erase_static_for_abi ts)
    | Ast.TypeRefined (lo, hi, base, bn) ->
        Ast.TypeRefined (lo, hi, erase_static_for_abi base, bn)
    | Ast.TypeExists (_, _, body) -> erase_static_for_abi body
    | t -> t
  in
  let type_code t =
    let t = erase_static_for_abi t in
    match t with
    | Ast.TypeBool -> "bool"
    | Ast.TypeI8 -> "i8" | Ast.TypeI16 -> "i16" | Ast.TypeI32 -> "i32" | Ast.TypeI64 -> "i64"
    | Ast.TypeU8 -> "u8" | Ast.TypeU16 -> "u16" | Ast.TypeU32 -> "u32" | Ast.TypeU64 -> "u64"
    | Ast.TypeIsize -> "isize" | Ast.TypeUsize -> "usize" | Ast.TypeVoid -> "void"
    | _ ->
        let source = Types.to_string (Types.of_ast t) in
        let b = Buffer.create (1 + String.length source * 2) in
        Buffer.add_char b 'x';
        (* Lower-case hex by hand: overload keys are built for every overloaded
           call and definition, and a Printf per character was 11% of the QEMU
           compile's allocation (#1283). *)
        String.iter (fun c ->
          let code = Char.code c in
          Buffer.add_char b "0123456789abcdef".[code lsr 4];
          Buffer.add_char b "0123456789abcdef".[code land 15]) source;
        Buffer.contents b
  in
  let add_signature m name params =
        let signature = String.concat "_" (List.map (fun (_, t) ->
          match t with Some t -> type_code t | None -> "?") params) in
        let old = Option.value (StringMap.find_opt name m) ~default:StringSet.empty in
        StringMap.add name (StringSet.add signature old) m
  in
  let signatures = List.fold_left (fun m -> function
    | Ast.FuncDef f -> add_signature m f.name f.params
    | Ast.ExternFuncDef (name, params, _, _, _) -> add_signature m name params
    | _ -> m
  ) StringMap.empty prog in
  let fn_counts = StringMap.map StringSet.cardinal signatures in
  let fn_occurrences = List.fold_left (fun m -> function
    | Ast.FuncDef f ->
        StringMap.add f.name (1 + Option.value (StringMap.find_opt f.name m) ~default:0) m
    | Ast.ExternFuncDef (name, _, _, _, _) ->
        StringMap.add name (1 + Option.value (StringMap.find_opt name m) ~default:0) m
    | _ -> m
  ) StringMap.empty prog in
  let overload_key ?(loc = Lexing.dummy_pos) name params =
    if Option.value (StringMap.find_opt name fn_counts) ~default:0 <= 1 then name
    else begin
      if List.exists (fun (_, t) -> t = None) params then
        raise (TypeError (loc, Printf.sprintf
          "overloaded function '%s' requires explicit parameter types" name));
      "_TK_" ^ name ^ "__" ^ String.concat "_" (List.map (fun (_, t) ->
        type_code (Option.get t)) params)
    end
  in
  let definition_files : (string, string) Hashtbl.t = Hashtbl.create 32 in
  let register_definition loc key name =
    let file = Ast.source_file_of_loc loc in
    match Hashtbl.find_opt definition_files key with
    | Some previous ->
        (* Cross-file duplicates are rejected too, not just same-file ones
           (GitHub issue #79 follow-up): two `.tkb` files defining the exact
           same signature under the same overload key used to compile
           silently, with llvm_gen.ml's declare_func/gen_func pair (Pass 1
           registers only the FIRST FuncDef's llvalue per key; Pass 2 then
           calls gen_func on EVERY FuncDef with that key, appending a second,
           unreachable "entry" block onto the SAME llvalue) making whichever
           definition happened to come first in file-concatenation order the
           one that silently wins, with the other's body silently dead-coded
           -- no verifier error, no warning, correct only by accident of
           `use`/Makefile ordering. Found via examples/irq/irq.tkb's shared
           dispatch pattern: examples/common_qemu/gic.tkb and
           examples/common_stm32/nvic.tkb both had to be present in the same
           STM32 build (the former only for a dead-on-STM32 type reference,
           see gic.tkb's own header comment) and both defined
           irq_uart_rx_setup/irq_uart_rx_unmask with the identical
           signature -- previously silent, now a compile error pointing at
           both locations. *)
        if previous = file then
          raise (TypeError (loc, Printf.sprintf "duplicate overload '%s'" name))
        else
          raise (TypeError (loc, Printf.sprintf
            "duplicate definition of '%s': already defined in %s" name previous))
    | None -> Hashtbl.replace definition_files key file
  in
  let fenv = List.fold_left (fun m -> function
    | Ast.FuncDef fdef ->
        check_reserved_fn fdef.def_loc fdef.name;
        let scope = create_static_scope () in
        if List.exists (function
             | (_, Some t) -> Ast.type_mentions_static "self" t
             | (_, None) -> false) fdef.params
           || Option.fold ~none:false ~some:(Ast.type_mentions_static "self")
                fdef.ret_type then
          raise (TypeError (fdef.def_loc, Printf.sprintf
            "'self' in the signature of '%s': it names only the holder of a \
             guarded_by place, inside that field's type" fdef.name));
        let pts = List.map (fun (_, t) -> of_ast_opt_in_decl_scope scope t) fdef.params in
        let rt  = ret_of_ast_opt_in_decl_scope scope fdef.ret_type in
        let key = overload_key ~loc:fdef.def_loc fdef.name fdef.params in
        register_definition fdef.def_loc key fdef.name;
        (match Option.bind fdef.ret_type region_return_annotation with
         | Some (_, holder, _) ->
             Hashtbl.replace function_holder key
               (TFun (pts, TView ("__holder", [ static_of_ast scope holder ]), None, None))
         | None -> ());
        if fdef.where_clauses <> [] then begin
          let terms = List.concat_map (fun (a, _, b) ->
            [ static_of_ast scope a; static_of_ast scope b ])
            fdef.where_clauses in
          Hashtbl.replace function_where key
            (List.map (fun (_, c, _) -> c) fdef.where_clauses,
             TFun (pts @ [ TView ("__where", terms) ], rt, None, None))
        end;
        let old = Option.value (StringMap.find_opt fdef.name m) ~default:[] in
        let old = List.filter (fun (k, _) -> k <> key) old in
        let call_effects = Option.map (fun effects ->
          List.filter (fun eff -> match Effect_rules.find eff with
            | Some rule -> rule.function_pointer | None -> false) effects)
          fdef.effects in
        StringMap.add fdef.name ((key, TFun (pts, rt, call_effects, Some key)) :: old) m
    | Ast.ExternFuncDef (name, params, ret_ty, effects_for_extern, eloc) ->
        check_reserved_fn eloc name;
        if Option.value (StringMap.find_opt name fn_occurrences) ~default:0 > 1 then
          raise (TypeError (eloc, Printf.sprintf
            "extern function '%s' cannot be overloaded" name));
        let scope = create_static_scope () in
        let pts = List.map (fun (_, t) -> of_ast_opt_in_decl_scope scope t) params in
        let rt  = ret_of_ast_opt_in_decl_scope scope ret_ty in
        let key = overload_key ~loc:eloc name params in
        register_definition Lexing.dummy_pos key name;
        let old = Option.value (StringMap.find_opt name m) ~default:[] in
        let old = List.filter (fun (k, _) -> k <> key) old in
        let call_effects = match effects_for_extern with
          | None -> Some []
          | Some effects ->
              Some (List.filter (fun eff -> match Effect_rules.find eff with
                | Some rule -> rule.function_pointer | None -> false) effects)
        in
        StringMap.add name ((key, TFun (pts, rt, call_effects, Some key)) :: old) m
    | Ast.ConstDef _ -> m
    | Ast.LetDef _    -> m
    | Ast.ExternSymbolDef _ -> m
    | Ast.StructDef _ -> m
    | Ast.OwnedStructDef _ -> m
    | Ast.OpaqueStructDef _ -> m
    | Ast.ViewDef _ -> m
    | Ast.EnumDef _   -> m
    | Ast.VariantDef _ | Ast.GenericVariantDef _ -> m
    | Ast.UseDef _ | Ast.ProtocolDef _ -> m
    | Ast.VectorTableDef _ -> m
    | Ast.ExceptionEntryDef _ -> m
    | Ast.ExceptionRestoreDef _ -> m
    | Ast.GenericStructDef _ -> m
    (* GenericStructDef (GitHub issue #207): contributes no function
       signature until an instantiation exists as an ordinary FuncDef,
       produced by Monomorphize.run. *)
  ) StringMap.empty prog in
  (* GitHub issue #227 item 1 follow-up: exception_entry's dispatch/before
     targets are checked for EXISTENCE in the earlier pass (before fenv
     exists yet), but not for having the right signature -- that earlier
     pass runs before fenv is built, and fenv cannot easily move earlier
     since function signatures can themselves reference struct/enum names
     that senv/eenv (built between the two passes) resolve. A second,
     narrow pass here, now that fenv exists, closes that gap: dispatch
     must be exactly `fn(usize) -> usize` (the frame's own address in,
     the frame address to resume from out -- unchanged from the
     hand-written convention this replaces), before must be exactly
     `fn()`/`fn() -> void`. An overloaded name is rejected outright: which
     overload a raw `bl` reaches is not overload resolution, it is
     whatever the linker finds, so a name with more than one signature is
     inherently ambiguous here regardless of which one might happen to
     match. *)
  let check_exception_target_signature construct loc entry_name key target
      ~want_params ~want_ret =
    match StringMap.find_opt target fenv with
    | None -> raise (TypeError (loc, Printf.sprintf
        "%s '%s' %s target '%s' is not defined"
        construct entry_name key target))
    | Some [(_, TFun (pts, rt, _, _))] ->
        if pts <> want_params || rt <> want_ret then
          raise (TypeError (loc, Printf.sprintf
            "%s '%s' %s target '%s' has the wrong signature (expected %s)"
            construct entry_name key target
            (match key with
             | "dispatch" -> "fn(usize) -> usize"
             | "stack_guard_handler" | "after_switch" -> "fn(usize)"
             | _ -> "fn()")))
    | Some _ -> raise (TypeError (loc, Printf.sprintf
        "%s '%s' %s target '%s' is overloaded, which a raw branch cannot resolve"
        construct entry_name key target))
  in
  List.iter (function
    | Ast.ExceptionEntryDef (entry_name, fields, loc) ->
        List.iter (fun (key, target) -> match key with
          | "dispatch" ->
              check_exception_target_signature "exception_entry" loc entry_name "dispatch" target
                ~want_params:[TUsize] ~want_ret:TUsize
          | "before" ->
              check_exception_target_signature "exception_entry" loc entry_name "before" target
                ~want_params:[] ~want_ret:TVoid
          | "after_switch" ->
              check_exception_target_signature "exception_entry" loc entry_name
                "after_switch" target ~want_params:[TUsize] ~want_ret:TVoid
          | "stack_guard_handler" ->
              (* Takes the offending SP and never comes back: the stack it
                 would return onto is the one that just overflowed. *)
              check_exception_target_signature "exception_entry" loc entry_name
                "stack_guard_handler" target ~want_params:[TUsize] ~want_ret:TVoid
          | _ -> ()
        ) fields
    | Ast.ExceptionRestoreDef (entry_name, fields, loc) ->
        List.iter (fun (key, target) -> match key with
          | "after_switch" ->
              check_exception_target_signature "exception_restore" loc entry_name
                "after_switch" target ~want_params:[TUsize] ~want_ret:TVoid
          | _ -> ()
        ) fields
    | _ -> ()
  ) prog;
  (* Global mutability: plain `let` = immutable compile-time constant, `let mut` = variable.
     Reuses the same tyenv-based mutability check as local variables (Assign/AddrOf).
     GitHub issue #79 follow-up: duplicate/cross-kind global names are
     already rejected by claim_toplevel_name above (a single pass over
     the whole program, run before this fold), so this fold itself no
     longer needs its own duplicate guard -- by the time it runs, every
     name reaching here is already known unique across the whole
     program. *)
  let genv = List.fold_left (fun m -> function
    | Ast.ConstDef (name, ty, _, _) ->
        StringMap.add name (of_ast ty, false) m
    | Ast.LetDef (name, ty_opt, _, _, is_mutable, _, _) ->
        StringMap.add name (of_ast_opt ty_opt, is_mutable) m
    | Ast.ExternSymbolDef (name, _) ->
        (* Address-only: the bare name resolves to its own address, always
           usize, never load-through. Not writable. *)
        StringMap.add name (of_ast Ast.TypeUsize, false) m
    | Ast.FuncDef _                -> m
    | Ast.ExternFuncDef _          -> m
    | Ast.StructDef _              -> m
    | Ast.OwnedStructDef _         -> m
    | Ast.OpaqueStructDef _        -> m
    | Ast.ViewDef _                -> m
    | Ast.EnumDef _                -> m
    | Ast.VariantDef _ | Ast.GenericVariantDef _ -> m
    | Ast.UseDef _ | Ast.ProtocolDef _ -> m
    | Ast.VectorTableDef _         -> m
    | Ast.ExceptionEntryDef _      -> m
    | Ast.ExceptionRestoreDef _     -> m
    | Ast.GenericStructDef _       -> m
  ) StringMap.empty prog in
  immutable_global_array_bindings := StringMap.filter (fun name (_, is_mut) ->
    StringSet.mem name !global_address_names && not is_mut) genv;
  (* Pass 2: check global initializers.
     GitHub issue #77: a plain List.iter used to be enough here, since no
     global initializer had ever needed to change genv's own STORED type
     for that global -- but sizeof/offsetof's new refined-singleton types
     (see the SizeOf/OffsetOf cases above) mean an immutable global's
     initializer can now be genuinely MORE REFINED than its own bare
     annotation (e.g. `let ETH_DST: usize = offsetof(EthHdr, dst);`).
     Mirroring local lets' `bind_ty` ("proofs are only lost at mutation
     points, never at annotation" -- see that comment), this global's
     entry in genv is upgraded to the refined type when the annotation's
     type exactly matches the refined value's own base, so every LATER
     consumer of genv sees it -- Pass 3 function bodies referencing this
     global by name (this is what actually lets e.g. arp_reply.tkb's
     `ip[IP_SRC..<IP_DST]` prove statically), and program_types.globals
     below. Now a List.fold_left threading an updated genv forward
     (instead of a plain List.iter) for exactly this reason. *)
  let genv = List.fold_left (fun genv item -> match item with
    | Ast.ConstDef (name, _, expr, _) ->
        let (ty, _) = StringMap.find name genv in
        let _et = check_expr senv eenv genv fenv expr (strip_io ty) in
        genv
    | Ast.LetDef (name, _, expr_opt, _, is_mutable, _, loc) ->
        let (ty, _) = StringMap.find name genv in
        (match expr_opt with
         | None ->
             if not is_mutable then
               raise (TypeError (loc,
                 Printf.sprintf "immutable global '%s' must have an initializer; use 'let mut' for uninitialized globals" name));
             check_private_default_construction ~zeroed:true senv loc ty;
             check_zero_admissible senv loc name ty;
             genv
         | Some { desc = Ast.StructLit exprs; loc } ->
             (match repr ty with
              | (TStruct _ | TArray _) as expected ->
                  with_struct_literal_initializer true (fun () ->
                    ignore (check_expr senv eenv genv fenv { desc = Ast.StructLit exprs; loc } expected))
              | _ -> raise (TypeError (loc,
                  "literal { ... } requires a struct or array type annotation")));
             genv
         | Some { desc = Ast.EmbedFile path; loc } ->
             (* GitHub issue #230: bypass infer_expr entirely (its own
                EmbedFile case unconditionally rejects it -- see that
                case's own comment) since this is the one position it is
                actually valid in. Reads the file here only to determine
                its byte length; llvm_gen.ml's gen_global re-reads it for
                the actual bytes (this module has no LLVM dependency to
                build a constant with, and does not need one just to learn
                a length). unify (not a forced check) means an explicit
                annotation is still allowed and gets verified naturally --
                `let x: [u8; 100] = embed_file(...)` where the real file
                is a different size is a normal unify TypeError, not a
                special case -- while the common unannotated `let x =
                embed_file(...)` binds the fresh type variable Pass 0
                gave `x` in genv to the real size, exactly like ConstDef's
                own unify call just above does for its own initializer. *)
             let n =
               try
                 let ic = open_in_bin path in
                 let len = in_channel_length ic in
                 close_in ic;
                 len
               with Sys_error msg -> raise (TypeError (loc, Printf.sprintf
                 "embed_file(\"%s\"): %s" path msg))
             in
             (try unify (TArray (TU8, n)) (strip_io ty)
              with Unify_error m -> raise (TypeError (loc, m)));
             genv
         | Some { desc = Ast.Var vname; loc } ->
             (* Bypass infer_expr's ordinary Var case here: it decays array
                types to a pointer (the right behavior for array VALUES used
                as ordinary expressions, e.g. passed to a function), but a
                global referencing another global by name means "copy that
                global's value" -- unifying against the decayed pointer type
                would reject `let B: [u8;4] = A;` even though it is exactly
                what array-typed global aliasing should allow. Looking the
                name up in genv directly (raw, undecayed type) and unifying
                against that instead fixes arrays/structs while leaving
                scalar references (which never decayed anyway) unaffected. *)
             (match StringMap.find_opt vname genv with
              | Some (vty, _) ->
                  reject_no_copy_value senv loc vty;
                  (* GitHub issue #77: actual (referenced global's own
                     type) first, declared annotation second -- see the
                     comment on the plain-expression case just below for
                     why argument order matters here, not just style. *)
                  (try unify (strip_io vty) (strip_io ty)
                   with Unify_error m -> raise (TypeError (loc, m)));
                  (* Same bind_ty upgrade as the plain-expression case:
                     `let B: usize = A;` where A is itself refined should
                     let B inherit that range too. *)
                  let bind_ty =
                    if is_mutable then ty
                    else match repr ty, repr (strip_io vty) with
                      | t_ann, (TRefinedInt (_, _, base) as r) when t_ann = repr base -> r
                      | _ -> ty
                  in
                  if bind_ty == ty then genv
                  else StringMap.add name (bind_ty, is_mutable) genv
              | None ->
                  raise (TypeError (loc, Printf.sprintf "Unbound variable: %s" vname)))
         | Some e ->
             let et = check_expr senv eenv genv fenv e (strip_io ty) in
             if contains_view_ty et then
               raise (TypeError (e.loc, Printf.sprintf
                 "global '%s' cannot hold an erased view" name));
             (* GitHub issue #896: a plain variant global is zeroed
                storage (case zero) assigned at run time; there is no
                constant evaluator for a variant initializer. *)
             if contains_variant_ty et then
               raise (TypeError (e.loc, Printf.sprintf
                 "global '%s' cannot be initialized with a variant; declare \
                  it `let mut` without an initializer (zeroed storage selects \
                  case zero) and assign it" name));
             (* GitHub issue #77: `unify et (strip_io ty)` -- actual
                (initializer) type first, declared annotation second --
                matching the "actual, expected" convention every other
                unify/unify_at call site in this file already uses (e.g.
                unify_at e2.loc t2 TIsize). This file's global-initializer
                check previously called `unify (strip_io ty) et` (backwards:
                declared FIRST), which was never noticed because no global
                initializer had ever produced a genuinely MORE REFINED type
                than its own bare annotation before now: `unify TUsize
                (TRefinedInt (v, v+1, TUsize))` hits unify's anti-subtyping
                guard (`t1, TRefinedInt (lo, hi, base) when t1 = repr
                base`), which exists to reject an UNPROVEN base-typed value
                flowing into a position that demands the refined type --
                backwards from what is actually happening here (a PROVEN
                refined value flowing into a weaker plain-type annotation,
                which every TRefinedInt-into-base-type subtyping rule
                already allows once the arguments are the right way
                round). *)
             (* Mirrors local lets' bind_ty exactly (see that comment) --
                this is the piece that actually matters for issue #77: not
                just "does this type-check" but "does the global keep the
                proof for later use". *)
             let bind_ty =
               if is_mutable then ty
               else match repr ty, repr et with
                 | t_ann, (TRefinedInt (_, _, base) as r) when t_ann = repr base -> r
                 | _ -> ty
             in
             if bind_ty == ty then genv
             else StringMap.add name (bind_ty, is_mutable) genv)
    | _ -> genv
  ) genv prog in
  immutable_global_array_bindings := StringMap.filter (fun name (_, is_mut) ->
    StringSet.mem name !global_address_names && not is_mut) genv;
  (* Preserve source-level parameter modes for call-site checks. Ordinary
     HM types intentionally erase borrow/sink wrappers, but `borrow mut`
     still needs the caller's place mutability and exclusivity checked. *)
  function_param_modes := List.fold_left (fun modes -> function
    | Ast.FuncDef f ->
        StringMap.add (overload_key f.name f.params) (List.map snd f.params) modes
    | Ast.ExternFuncDef (name, params, _, _, _) ->
        StringMap.add (overload_key name params) (List.map snd params) modes
    | _ -> modes
  ) StringMap.empty prog;
  (* Pass 3: infer function bodies.
     GitHub issue #327 Stage 1: each FuncDef's own infer_func call is fully
     self-contained here -- senv/eenv/fenv/genv are all closed-over/fixed
     for the whole fold, and no function's success or failure changes what
     any OTHER function in this same fold sees. That makes this the safe
     place to stop letting one broken function abort every function after
     it: a TypeError from one FuncDef is recorded and the fold moves on to
     the next one, so a single `main.exe` invocation can surface every
     independently-broken function in one pass (this is the concrete
     scenario the issue was filed over: dozens of *io cast sites across a
     40-file migration, each needing its own rebuild to discover under the
     old raise-on-first-error behavior). A function whose body fails to
     type-check gets no entry in `functions` at all; a call site elsewhere
     that depends on it will surface its own (possibly-cascading, expected
     per the issue's own Stage 2 scoping) error rather than silently using
     a placeholder. If anything was recorded, MultiTypeError is raised here
     -- before Pass 4's affine/linear checking, which assumes every
     function in `functions` type-checked cleanly -- reporting every
     collected error together instead of just the first. *)
  let functions = List.fold_left (fun m -> function
    | Ast.FuncDef fdef ->
        let key = overload_key fdef.name fdef.params in
        (try StringMap.add key (infer_func ~key senv eenv fenv genv fdef) m
         with Types.TypeError (loc, msg) ->
           collected_type_errors := (loc, msg) :: !collected_type_errors;
           m)
    | _ -> m
  ) StringMap.empty prog in
  check_pointer_width_constants ();
  (* Exactly one error behaves exactly as before (a plain TypeError, not
     wrapped) -- every existing caller/test that pattern-matches on
     Types.TypeError specifically (the overwhelmingly common case: one
     broken function) keeps working unchanged. MultiTypeError is only used
     when there is genuinely more than one to report, which is the only
     case where anything needs to change. *)
  (match List.rev !collected_type_errors with
   | [] -> ()
   | [(loc, msg)] -> raise (Types.TypeError (loc, msg))
   | errors -> raise (Types.MultiTypeError errors));
  (* GitHub issue #779: every region identity and offset reaching a device
     protocol's P_init, now that the bodies' statics are solved. *)
  Line_owner.solve ();
  let checked_noreturn_targets = List.fold_left (fun names -> function
    | Ast.FuncDef f when Option.fold ~none:false ~some:(List.mem "noreturn") f.effects ->
        StringSet.add (overload_key f.name f.params) names
    | Ast.ExternFuncDef (name, params, _, Some effects, _) when List.mem "noreturn" effects ->
        StringSet.add (overload_key name params) names
    | _ -> names) StringSet.empty prog in
  let checked_noreturn_call (e : Ast.expr) = match e.desc with
    | Ast.Call _ -> (match StringMap.find_opt (loc_key e.loc) !resolved_call_targets with
        | Some target -> StringSet.mem target checked_noreturn_targets
        | None -> false)
    | _ -> false in
  List.iter (function
    | Ast.FuncDef f when Option.fold ~none:false ~some:(List.mem "noreturn") f.effects ->
        if not (Control_flow.never_returns ~noreturn:checked_noreturn_call f.body) then
          raise (TypeError (f.def_loc,
            "noreturn function has a reachable return or fallthrough path"))
    | _ -> ()) prog;
  (* GitHub issue #203: definite initialization of field paths and of
     scratch globals (see Init_flow). Every independent error of every
     function is reported (#763). *)
  let init_callees = Hashtbl.create 64 in
  List.iter (function
    | Ast.FuncDef f ->
        Hashtbl.replace init_callees f.name ((f.params, f.def_loc), f)
    | _ -> ()) prog;
  let init_signature name =
    try Some (fst (Hashtbl.find init_callees name)) with Not_found -> None in
  let init_write_definitions = lazy (List.fold_left (fun map -> function
    | Ast.FuncDef f -> StringMap.add (overload_key f.name f.params) f map
    | _ -> map) StringMap.empty prog) in
  let init_struct_fields n = Option.map (fun (fields, _, _) -> fields)
    (StringMap.find_opt n senv) in
  let init_global_type =
    let globals = List.fold_left (fun map -> function
      | Ast.LetDef (name, Some ty, _, _, _, _, _) -> StringMap.add name ty map
      | _ -> map) StringMap.empty prog in
    fun name -> StringMap.find_opt name globals in
  let init_definition key = match StringMap.find_opt key functions with
    | None -> None
    | Some info ->
        let definition = match Hashtbl.find_opt init_callees key with
          | Some (_, f) -> Some f
          | None -> StringMap.find_opt key (Lazy.force init_write_definitions) in
        Option.map (fun f -> (f, info)) definition in
  let init_call_target e = StringMap.find_opt (loc_key e.Ast.loc) !resolved_call_targets in
  if Projected_lock_decl.enabled () then
    Projected_lock.check ~program:prog ~functions ~definition:init_definition ~target:init_call_target
      ~function_values:!resolved_function_values ~fields:init_struct_fields
      ~variants:(Hashtbl.find_opt variant_defs) ~constructors:projected_lock_constructors ~addresses:projected_lock_addresses;
  let owner_summaries = ref StringMap.empty in
  let owner_scope = ref None in
  let discovering_owner_facts = ref false in
  let owner_returns = ref [] in
  let pointer_store_origins = Local_bindings.Expr_table.create 16 in
  let init_origin = ref (fun _ _ _ -> None) in
  (* The maintained AArch64 link verifies both entire symbol bodies. No
     regular language build or user-declared external gets this frame. *)
  let checked_pan_externs =
    if not !Target_info.checked_kernel_pan_frame then StringSet.empty else
    let declaration = "kernel/arch/arm64/kernel/user_access_extern.tkb" in
    List.fold_left (fun result -> function
      | Ast.ExternFuncDef (("user_access_open" | "user_access_close") as name,
                           [], None, None, loc)
        when let source = Ast.source_file_of_loc loc in
             source = declaration || String.ends_with ~suffix:("/" ^ declaration) source ->
          StringSet.add (overload_key ~loc name []) result
      | _ -> result) StringSet.empty prog in
  let init_write_footprint = Init_writes.infer
    ~checked_extern:(fun key -> StringSet.mem key checked_pan_externs)
    ~global_view_origin:(fun info f e -> !init_origin info f e)
    ~global_type:init_global_type ~struct_fields:init_struct_fields
    ~definition:init_definition ~target:init_call_target () in
  init_origin := Init_origin.infer ~definition:init_definition ~target:init_call_target
    ~global_type:init_global_type ~no_writes:(fun e -> match init_write_footprint e with
      | Init_writes.Writes paths -> Init_writes.Paths.is_empty paths
      | Init_writes.Unknown -> false);
  (* GitHub issue #954: variant cases for `ensures match result`, and the
     linear owners that make a held slot capability. *)
  let init_variants = Hashtbl.create 32 in
  let init_linear = Hashtbl.create 16 in
  (* GitHub issue #975: payload types, so a binder can carry path facts. *)
  let init_payloads = Hashtbl.create 32 in
  List.iter (function
    | Ast.VariantDef (n, _, cases, _, _) | Ast.GenericVariantDef (n, _, _, cases, _, _) ->
        Hashtbl.replace init_variants n
          (List.map (fun (c, payload) -> (c, payload <> None)) cases);
        List.iter (fun (c, payload) -> match payload with
          | Some t -> Hashtbl.replace init_payloads (n, c) t
          | None -> ()) cases
    | Ast.OwnedStructDef (n, Ast.KindLinear, _, _, _, _, _, _, _) ->
        Hashtbl.replace init_linear n ()
    | _ -> ()) prog;
  let init_scratch = List.filter_map (function
    | Ast.LetDef (name, Some ty, _, _, _, _, _) when Init_state.is_scratch name ->
        Some (name, ty)
    | _ -> None) prog in
  let init_global_singleton name = match StringMap.find_opt name genv with
    | Some (ty, false) -> (match repr ty with
        | TRefinedInt (lo, hi, base) when repr base = TUsize
            && lo >= 0 && lo < max_int && hi = lo + 1 -> Some lo
        | _ -> None)
    | _ -> None in
  let init_variant_cases = Hashtbl.find_opt init_variants in
  let init_global_byte_array_length name = match StringMap.find_opt name genv with
    | Some (ty, _) -> (match repr ty with
        | TArray (element, count) when repr element = TU8 -> Some count
        | _ -> None)
    | None -> None in
  let init_linear_owner = Hashtbl.mem init_linear in
  let init_variant_payload v c = Hashtbl.find_opt init_payloads (v, c) in
  (* A projected contract names a prefix of the byte view returned by one
     body-checked accessor. The expression denotes storage, and is not
     evaluated by a caller. *)
  let projection_expr (e : Ast.expr) =
    match e.desc with
    | Ast.SliceOf
        ({desc = Ast.Call (name, [{desc = Ast.Var owner; _}]); _},
         {desc = Ast.IntLit 0L; _}, high) -> Some (name, owner, high)
    | _ -> None in
  let requested_accessors = List.fold_left (fun names -> function
    | Ast.FuncDef f ->
        List.fold_left (fun names (clause : Init_state.clause) ->
          match clause.body with
          | Init_state.CPlain (Init_state.PInit e) ->
              (match projection_expr e with
               | Some (name, _, _) -> StringSet.add name names
               | None -> names)
          | _ -> names) names (Init_state.contracts_of f.def_loc)
    | Ast.OwnedStructDef (name, _, _, _, _, _, _, _, _) ->
        (match Init_state.owner_prefix name with
         | Some prefix -> StringSet.add prefix.accessor names
         | None -> names)
    | _ -> names) StringSet.empty prog in
  let find_projection name =
    let named = StringMap.fold (fun key _ named ->
      match init_definition key with
      | Some (f, info) when f.Ast.name = name -> (key, f, info) :: named
      | _ -> named) functions [] in
    match named with
    | [key, f, info] when not f.Ast.is_private ->
        (match f.params with
         | [_, Some (Ast.TypeBorrow ty)] ->
             (match Init_writes.strip ty with
              | Ast.TypeIndexed (owner_type, _) when init_linear_owner owner_type ->
                  let checked_storage primitive call field endpoint =
                    match Option.bind (init_call_target call) init_definition with
                    | Some (region, info) when region.Ast.name = primitive &&
                        region.def_loc.pos_fname = Ast.builtin_region_file ->
                        (match Init_writes.strip info.ret_type with
                         | Ast.TypeRefMut (Ast.TypeNamed element | Ast.TypeIndexed (element, _)) ->
                             (match Option.bind (init_struct_fields element) (List.assoc_opt field) with
                              | Some (Ast.TypeArray (Ast.TypeU8, count)) ->
                                  endpoint <= Int64.of_int count
                              | _ -> false)
                         | _ -> false)
                    | _ -> false in
                  (match Init_origin.owner_projection ~checked_storage info f with
                   | Some {parameter = 0; lo = 0L; hi; _}
                     when hi > 0L && hi <= Int64.of_int max_int ->
                       Some (name, key, owner_type, Int64.to_int hi)
                   | _ -> None)
              | _ -> None)
         | _ -> None)
    | _ -> None in
  (* Distinct owners may each have a byte projection. Two accessors for
     one owner could reach disjoint fields, so do not merge their facts. *)
  let projections =
    let candidates = List.filter_map find_projection (StringSet.elements requested_accessors) in
    List.filter (fun (_, _, owner, _) ->
      List.length (List.filter (fun (_, _, other, _) -> owner = other) candidates) = 1)
      candidates in
  let rec owner_prefix_fields ty =
    match Init_writes.strip ty with
    | Ast.TypeExists (_, _, body) -> owner_prefix_fields body
    | Ast.TypeIndexed (name, _) ->
        Option.bind (Init_state.owner_prefix name) (fun prefix ->
          Option.map (fun fields -> prefix, fields) (init_struct_fields name))
    | _ -> None in
  List.iter (function
    | Ast.OwnedStructDef (name, _, _, fields, _, _, _, _, _) ->
        Option.iter (fun (prefix : Init_state.owner_prefix) ->
          let matches = match List.assoc_opt prefix.owner fields with
            | Some (Ast.TypeIndexed (owner, _)) ->
                List.exists (fun (accessor, _, kind, _) ->
                  accessor = prefix.accessor && kind = owner) projections
            | _ -> false in
          if not matches then
            collected_type_errors := (prefix.loc,
              "owner prefix invariant needs a body-checked byte accessor for its owner field")
              :: !collected_type_errors) (Init_state.owner_prefix name)
    | _ -> ()) prog;
  let dma_candidates = if StringSet.is_empty !dma_prefix_owner_candidates then [] else
    StringMap.fold (fun key _ found ->
      match init_definition key with
      | Some (f, info) when List.exists Init_state.readonly_result_prefix
          (Init_state.contracts_of f.def_loc) -> (key, f, info) :: found
      | _ -> found) functions [] in
  let dma_owner (f : Ast.func) (info : Types.func_info) =
    match f.params, Init_writes.strip info.ret_type with
    | [_, Some (Ast.TypeBorrow (Ast.TypeIndexed (owner, _)))],
      Ast.TypeSlice (Ast.TypeU8, 0, Ast.SliceReadonly)
      when init_linear_owner owner -> Some owner
    | _ -> None in
  let generated_dma table call =
    match Option.bind (init_call_target call) init_definition with
    | Some (f, _) ->
        (match Device_protocol_registry.name_of_loc f.def_loc,
                Hashtbl.find_opt table f.name with
         | Some protocol, Some registered when protocol = registered ->
             Some protocol
         | _ -> None)
    | None -> None in
  let sealed_dma_owner protocol owner buffer extent origin =
    match init_struct_fields owner, Hashtbl.find_opt private_struct_lit owner,
          List.sort_uniq compare (Hashtbl.find_all dma_prefix_constructors owner),
          Hashtbl.find_opt Device_protocol_registry.table protocol with
    | Some fields, Some owner_file, [constructor], Some declaration
      when owner_file = Ast.source_file_of_loc declaration.loc &&
           Hashtbl.mem private_struct_fields (owner, buffer) &&
           Hashtbl.mem private_struct_fields (owner, extent) ->
        StringMap.exists (fun key _ ->
          match init_definition key with
          | Some (f, info)
            when Ast.source_file_of_loc f.def_loc = owner_file &&
              (match Init_writes.strip info.ret_type with
               | Ast.TypeIndexed (returned, _) -> returned = owner | _ -> false) ->
              (match Init_origin.readonly_dma_mint info f ~fields ~buffer ~extent with
               | Some (site, transition, sealed_origin)
                 when site = constructor && origin = sealed_origin ->
                   if generated_dma Device_protocol_registry.rx_completions transition = Some protocol then begin
                     certified_dma_rx_mints := StringSet.add f.name !certified_dma_rx_mints;
                     true
                   end else false
               | _ -> false)
          | _ -> false) functions
    | _ -> false in
  let dma_projections = List.filter_map (fun (key, f, info) ->
    match dma_owner f info, Init_origin.readonly_dma_clip info f with
    | Some owner, Some clip ->
        (match generated_dma Device_protocol_registry.byte_accessors clip.access with
         | Some protocol when sealed_dma_owner protocol owner clip.buffer clip.extent clip.origin ->
             Some (f.Ast.name, key, owner)
         | _ -> None)
    | _ -> None) dma_candidates in
  let dma_projections = List.fold_left (fun selections (key, f, info) ->
    match dma_owner f info, Init_origin.readonly_dma_forward info f with
    | Some owner, Some call ->
        (match init_call_target call with
         | Some callee when List.exists (fun (_, certified, _) -> callee = certified)
             dma_projections -> (f.Ast.name, key, owner) :: selections
         | _ -> selections)
    | _ -> selections) dma_projections dma_candidates in
  let dma_projections = List.filter (fun (_, _, owner) ->
    List.length (List.filter (fun (_, _, other) -> owner = other) dma_projections) = 1)
    dma_projections in
  List.iter (fun (key, (f : Ast.func), _) ->
    if not (List.exists (fun (_, checked, _) -> checked = key) dma_projections) then
      collected_type_errors := (f.def_loc,
        "initialized readonly result needs a clipped projection of the exact sealed DMA RX owner")
        :: !collected_type_errors) dma_candidates;
  let slot_expr (e : Ast.expr) = match e.desc with
    | Ast.Call ("region_slot_record", [{desc = Ast.Var owner; _}]) -> Some owner
    | _ -> None in
  let rec owner_name ty =
    match Init_writes.strip ty with
    | Ast.TypeExists (_, _, ty) | Ast.TypeSink ty -> owner_name ty
    | Ast.TypeIndexed (name, _) -> Some name
    | _ -> None in
  let named_slot params name =
    Option.bind (List.assoc_opt name params) (fun ty -> Option.bind ty owner_name) in
  let generated_region name (f : Ast.func) =
    f.Ast.name = name && f.def_loc.pos_fname = Ast.builtin_region_file in
  let slot_record_keys = StringMap.filter_map (fun key _ ->
    match init_definition key with
    | Some (f, _) when generated_region "region_slot_record" f ->
        (match f.params with
         | [_, Some (Ast.TypeBorrow ty)] -> owner_name ty
         | _ -> None)
    | _ -> None) functions in
  let requested_slots = List.fold_left (fun names -> function
    | Ast.FuncDef f ->
        List.fold_left (fun names (clause : Init_state.clause) ->
          match clause.requires, clause.body with
          | true, Init_state.CPlain (Init_state.PFields e) ->
              (match Option.bind (slot_expr e) (named_slot f.params) with
               | Some name -> StringSet.add name names
               | None -> names)
          | _ -> names) names (Init_state.contracts_of f.def_loc)
    | _ -> names) StringSet.empty prog in
  let slot_type =
    if StringSet.cardinal requested_slots <> 1 then None
    else
      let name = StringSet.choose requested_slots in
      if StringMap.exists (fun _ owner -> owner = name) slot_record_keys then Some name
      else None in
  let slot_contract_owner e =
    match slot_type with Some _ -> slot_expr e | None -> None in
  let track_projected_owners = projections <> [] || dma_projections <> [] || Option.is_some slot_type in
  let has_projected_ensures (f : Ast.func) =
    List.exists (fun (clause : Init_state.clause) ->
      match clause.requires, clause.body with
      | false, Init_state.CPlain (Init_state.PInit e) -> Option.is_some (projection_expr e)
      | _ -> false) (Init_state.contracts_of f.def_loc) in
  let slot_builtin_parameter name (f : Ast.func) =
    if not (generated_region name f) || slot_type = None then None
    else
      List.find_map (fun (i, (_, ty)) ->
        if Option.bind ty owner_name = slot_type then Some i else None)
        (List.mapi (fun i param -> i, param) f.params) in
  let projected_contract_owner e =
    match projection_expr e with
    | Some (name, owner, high)
        when List.exists (fun (accessor, _, _, _) -> name = accessor) projections ||
             List.exists (fun (accessor, _, _) -> name = accessor) dma_projections ->
        Some (owner, high)
    | _ -> None in
  let owner_view_call (info : Types.func_info) call =
    match init_call_target call, call.Ast.desc with
    | Some resolved, Ast.Call (_, [owner])
        when List.exists (fun (_, accessor, _, _) -> accessor = resolved) projections ||
             List.exists (fun (_, accessor, _) -> accessor = resolved) dma_projections ->
        Local_bindings.id_for_expr info.bindings owner
    | _ -> None in
  let explicit_publication (f : Ast.func) =
    List.find_map (fun (clause : Init_state.clause) ->
      let owner = match clause.requires, clause.body with
        | true, Init_state.CPlain (Init_state.PInit e) -> Option.map fst (projected_contract_owner e)
        | true, Init_state.CPlain (Init_state.PFields e) -> slot_contract_owner e
        | _ -> None in
      Option.bind owner (fun owner ->
        List.find_map (fun (i, (name, _)) -> if name = owner then Some i else None)
          (List.mapi (fun i parameter -> i, parameter) f.params)))
      (Init_state.contracts_of f.def_loc) in
  (* A wrapper that immediately forwards a parameter to a checked entry
     has the same requirement on that parameter. Stop at recursive calls. *)
  let rec projected_requirement seen key =
    if StringSet.mem key seen then None else
    Option.bind (init_definition key) (fun (f, info) ->
      match explicit_publication f with
      | Some i -> Some i
      | None when Option.is_some (slot_builtin_parameter "region_give" f) ->
          slot_builtin_parameter "region_give" f
      | None ->
          let call = match f.body with
            | [{desc = Ast.Match (({desc = Ast.Call _; _} as call), _); _}]
            | [{desc = Ast.Return (Some ({desc = Ast.Call _; _} as call)); _}] -> Some call
            | _ -> None in
          Option.bind call (fun call ->
            let forwarded = Option.bind (init_call_target call)
                (projected_requirement (StringSet.add key seen)) in
            match forwarded, call.desc with
            | Some i, Ast.Call (_, args) ->
                let bound = Option.bind (List.nth_opt args i) (Local_bindings.id_for_expr info.bindings) in
                List.find_map (fun (i, id) ->
                  if bound = Some id then Some i else None)
                  (List.mapi (fun i id -> i, id) info.bindings.param_ids)
            | _ -> None)) in
  let projected_owner_type ty =
    match owner_name ty with
    | Some name when slot_type = Some name -> Some Init_flow.SlotFields
    | Some name when List.exists (fun (_, _, owner) -> name = owner) dma_projections ->
        Some Init_flow.ReadonlyDmaPrefix
    | Some name ->
        List.find_map (fun (_, _, owner_type, size) ->
          if name = owner_type then Some (Init_flow.OwnerBytes size) else None)
          projections
    | _ -> None in
  let owner_params (f : Ast.func) =
    List.filter_map (fun (name, ty) ->
      match Option.bind ty projected_owner_type, ty with
      | Some Init_flow.ReadonlyDmaPrefix, Some (Ast.TypeBorrow _) ->
          Some (name, Init_flow.ReadonlyDmaPrefix)
      | Some Init_flow.ReadonlyDmaPrefix, _ -> None
      | Some storage, _ -> Some (name, storage)
      | None, _ -> None) f.params in
  let projected_init_requirements =
    if not track_projected_owners then StringMap.empty else
    StringMap.filter_map (fun key _ ->
      Option.map (fun _ -> ()) (projected_requirement StringSet.empty key)) functions in
  StringMap.iter (fun _ key ->
    if StringMap.mem key projected_init_requirements then
      Option.iter (fun (f, _) ->
        collected_type_errors := (f.Ast.def_loc, Printf.sprintf
          "function value for '%s' would erase projected initialization requirements" f.Ast.name)
          :: !collected_type_errors) (init_definition key)) !resolved_function_values;
  StringMap.iter (fun key () ->
    Option.iter (fun (f, _) ->
      let entry = f.Ast.name = "main" || Option.fold ~none:false
        ~some:(List.exists (fun role -> List.mem role ["interrupt"; "exception"; "nmi"]))
        f.effects in
      if entry then collected_type_errors := (f.def_loc, Printf.sprintf
        "entry '%s' would erase projected initialization requirements" f.name)
        :: !collected_type_errors) (init_definition key)) projected_init_requirements;
  let run_init separated (fdef : Ast.func) (finfo : Types.func_info) =
    let stores = Option.map (fun stores -> stores, Local_bindings.Expr_table.create 4)
      (StringMap.find_opt (overload_key fdef.name fdef.params)
        !pending_refined_field_stores) in
    let calls = Option.map (fun goals -> goals, Local_bindings.Expr_table.create 4)
      (StringMap.find_opt (overload_key fdef.name fdef.params) !pending_call_where) in
    Init_flow.check
    ?affine_call_where:(Option.map (fun (calls, seen) call ->
      match Local_bindings.Expr_table.find_opt calls call with
      | Some goals -> Local_bindings.Expr_table.replace seen call (); goals
      | None -> []) calls)
    ?refined_field_store:(Option.map (fun (stores, seen) expr ->
      Option.map (fun bounds ->
        Local_bindings.Expr_table.replace seen expr ();
        bounds) (Local_bindings.Expr_table.find_opt stores expr)) stores)
    ~separated
    ~owner_parameters:(if not track_projected_owners then [] else
      let key = overload_key fdef.name fdef.params in
      let track = match !owner_scope with
        | None -> true
        | Some scope -> StringSet.mem key scope in
      let params = owner_params fdef in
      let constructs_prefix = Types.IntMap.exists (fun _ ty -> owner_prefix_fields ty <> None)
          finfo.Types.binding_types in
      if track || constructs_prefix || has_projected_ensures fdef
          || StringMap.mem key projected_init_requirements then params
      else List.filter (fun (_, storage) ->
        storage = Init_flow.SlotFields || storage = Init_flow.ReadonlyDmaPrefix) params)
    ~initialized_owner_parameters:(if not track_projected_owners || explicit_publication fdef <> None then [] else
      match Option.bind (projected_requirement StringSet.empty (overload_key fdef.name fdef.params))
          (List.nth_opt fdef.params) with
      | Some (parameter, _) -> [parameter]
      | None -> [])
    ~note_owner_return:(fun parameter tag _ ready ->
      if !discovering_owner_facts then owner_returns := (parameter, tag, ready) :: !owner_returns)
    ~projected_contract_owner
    ~owner_prefix_fields
    ~slot_contract_owner
    ~slot_record_call:(fun call ->
      match slot_type, init_call_target call, call.Ast.desc with
      | Some name, Some key, Ast.Call (_, [owner])
        when StringMap.find_opt key slot_record_keys = Some name ->
          Local_bindings.id_for_expr finfo.bindings owner
      | _ -> None)
    ~owner_call_facts:(fun call ->
      match init_call_target call, call.Ast.desc with
      | Some key, Ast.Call (_, args) ->
          let summaries = match Option.bind (init_definition key)
              (fun (f, _) -> slot_builtin_parameter "region_slot_zero" f) with
            | Some i -> [i, "always"]
            | None -> Option.value ~default:[] (StringMap.find_opt key !owner_summaries) in
          List.filter_map (fun (i, outcome) ->
            Option.bind (List.nth_opt args i) (fun owner ->
              Option.map (fun id -> id, outcome) (Local_bindings.id_for_expr finfo.bindings owner)))
            summaries
      | _ -> [])
    ~owner_view_call:(owner_view_call finfo)
    ~checked_readonly_result:
      (List.exists (fun (_, key, _) -> key = overload_key fdef.name fdef.params) dma_projections)
    ~owner_type:projected_owner_type
    ~inferred_owner_requirement:(fun call ->
      match init_call_target call, call.Ast.desc with
      | Some key, Ast.Call (_, args) ->
          (match init_definition key with
           | Some (f, _) when explicit_publication f = None ->
               Option.map (fun i ->
                 Option.bind (List.nth_opt args i) (Local_bindings.id_for_expr finfo.bindings))
                 (projected_requirement StringSet.empty key)
           | _ -> None)
      | _ -> None)
    ~write_footprint:init_write_footprint
    ~pointer_store_origin:(fun e -> Local_bindings.Expr_table.find_opt pointer_store_origins e)
    ~global_view_origin:(fun e -> !init_origin finfo fdef e)
    ~noreturn:checked_noreturn_call
    ~note_unsafe:(fun loc -> if not !discovering_owner_facts then Hashtbl.replace type_checker_consumed_unsafe_at loc ())
    ~struct_fields:init_struct_fields
    ~callee:(fun name call ->
      (* #1787: use the overload the type checker resolved, as the write
         footprints do; the bare-name table holds only the last overload. *)
      match init_call_target call with
        | Some key -> Option.map (fun (f, _) -> f.Ast.params, f.def_loc) (init_definition key)
        | None -> init_signature name)
    ~global_singleton:init_global_singleton
    ~global_byte_array_length:init_global_byte_array_length
    ~scratch:init_scratch
    ~variant_cases:init_variant_cases
    ~variant_payload:init_variant_payload
    ~linear_owner:init_linear_owner
    ~decide_array_index:(fun loc reason ->
      if not !discovering_owner_facts then
      let key = (overload_key fdef.name fdef.params, loc) in
      match reason with
      | None -> Hashtbl.replace arithmetic_array_index_proven_at key ();
          Hashtbl.remove range_fact_unavailable_at key
      | Some r -> Hashtbl.remove arithmetic_array_index_proven_at key;
          Hashtbl.replace range_fact_unavailable_at key r)
    ~decide_index:(fun loc reason ->
      if not !discovering_owner_facts then
      let key = (overload_key fdef.name fdef.params, loc) in
      match reason with
      | None ->
          Hashtbl.replace runtime_slice_index_proven_at key ();
          Hashtbl.remove range_fact_unavailable_at key
      | Some r ->
          (* GitHub issue #1011: Init_flow alone decides this
             shape (#1007), so its reason replaces any the
             runtime order graph recorded. *)
          Hashtbl.remove runtime_slice_index_proven_at key;
          Hashtbl.replace range_fact_unavailable_at key
            (r ^ " (#1007: an index into an immutable slice \
                  binding is decided by the init-flow checker \
                  alone)"))
    finfo fdef;
    Option.iter (fun (stores, seen) ->
      Local_bindings.Expr_table.iter (fun store _ ->
        if not (Local_bindings.Expr_table.mem seen store) then
          raise (TypeError (store.Ast.loc,
            "no affine path proof reaches this refined field store"))) stores) stores;
    Option.iter (fun (calls, seen) ->
      Local_bindings.Expr_table.iter (fun call goals ->
        match goals with
        | goal :: _ when not (Local_bindings.Expr_table.mem seen call) ->
            raise (TypeError (call.Ast.loc, goal.Init_flow.diagnostic))
        | _ -> ()) calls) calls in
  if List.exists (function Ast.FuncDef f -> Growth_body.is_candidate f | _ -> false) prog then begin
  let address_extents = Address_extent.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~struct_fields:init_struct_fields ~global_type:init_global_type prog in
  let growth_transfers = Growth_transfer.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~target:init_call_target ~write_footprint:init_write_footprint ~address_extents prog in
  let growth_bodies = Growth_body.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~write_footprint:init_write_footprint ~view_origin:!init_origin ~growth_transfers prog in
  let protected_globals = StringMap.fold (fun _ (_,globals) all -> Growth_body.S.union globals all) growth_bodies Growth_body.S.empty in
  let constructors = Prefix_constructor.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~growth_transfers prog in
  let record_transfers = Record_transfer.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~struct_fields:init_struct_fields prog in
  let finish_summaries = Finish_range.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~struct_fields:init_struct_fields ~record_transfers prog in
  let pop_summaries = Pop_range.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~write_footprint:init_write_footprint ~struct_fields:init_struct_fields ~record_transfers prog in
  let pop_finish_calls = Pop_finish.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~pop_summaries ~finish_summaries prog in
  let record_initializers = Record_init.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~struct_fields:init_struct_fields prog in
  let activation_summaries = Activation_range.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) prog in
  let activation_calls = Activation_call.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~target:init_call_target ~growth_bodies ~activation_summaries prog in
  let insert_summaries = Insert_body.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~struct_fields:init_struct_fields ~growth_bodies ~pop_summaries ~pop_finish_calls ~activation_calls prog in
  let owner_constructors = Owner_constructor.run ~functions ~record_initializers ~insert_summaries in
  let owner_accessors = Owner_accessor.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~insert_summaries ~record_transfers prog in
  let owner_stores = Owner_flow.run ~protected_globals ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params) ~target:init_call_target ~write_footprint:init_write_footprint ~owner_constructors ~insert_summaries ~owner_accessors prog in
  Local_bindings.Expr_table.iter (fun e name -> Local_bindings.Expr_table.replace pointer_store_origins e name) owner_stores;
  let loop_summaries = Loop_transfer.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~target:init_call_target ~growth_transfers:(StringMap.map fst growth_bodies)
    ~struct_fields:init_struct_fields prog in
  let accessors = Accessor_prefix.run ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~target:init_call_target ~loop_summaries prog in
  let derived_stores = Read_prefix.run ~protected_globals ~functions ~key_of:(fun f -> overload_key f.Ast.name f.params)
    ~target:init_call_target ~write_footprint:init_write_footprint ~constructors ~loop_summaries ~accessors prog in
  Local_bindings.Expr_table.iter (fun e name -> Local_bindings.Expr_table.replace pointer_store_origins e name) derived_stores;
  end;
  if track_projected_owners then begin
    let candidates = List.filter_map (function
      | Ast.FuncDef f when owner_params f <> [] ->
          let key = overload_key f.name f.params in
          Option.map (fun info -> (key, f, info)) (StringMap.find_opt key functions)
      | _ -> None) prog in
    let checked_summary f info =
      owner_returns := [];
      try
        run_init (fun _ _ -> false) f info;
        let checks = Hashtbl.create 8 in
        List.iter (fun (param, tag, covered) ->
          let recorded = Hashtbl.find_opt checks (param, tag) in
          Hashtbl.replace checks (param, tag) (covered && recorded <> Some false))
          !owner_returns;
        let at_boundary = List.mapi (fun i p -> i, p) f.Ast.params in
        Some (List.sort compare (Hashtbl.fold (fun (param, tag) covered facts ->
          if not covered then facts else
          match List.find_opt (fun (_, (name, ty)) ->
            name = param && (match ty with Some (Ast.TypeBorrow _ | Ast.TypeBorrowMut _) -> true | _ -> false))
            at_boundary with
          | Some (i, _) -> (i, tag) :: facts
          | None -> facts) checks []))
      with Types.TypeError _ | Types.MultiTypeError _ -> None in
    let saved_obligations = !Range_obligation.enabled in
    discovering_owner_facts := true;
    Range_obligation.enabled := false;
    Fun.protect ~finally:(fun () ->
      discovering_owner_facts := false;
      Range_obligation.enabled := saved_obligations) (fun () ->
      let rec converge fuel =
        if fuel = 0 then (owner_summaries := StringMap.empty; owner_scope := Some StringSet.empty)
        else begin
          let summaries, scope = List.fold_left (fun (summaries, scope) (key, f, info) ->
            match checked_summary f info with
            | None -> (summaries, scope)
            | Some facts ->
                let summaries = if facts = [] then summaries else StringMap.add key facts summaries in
                (summaries, StringSet.add key scope))
            (StringMap.empty, StringSet.empty) candidates in
          if StringMap.equal (=) summaries !owner_summaries then owner_scope := Some scope
          else (owner_summaries := summaries; converge (fuel - 1))
        end in
      converge (List.length candidates + 1))
  end;
  let init_separation_requirements = ref StringMap.empty in
  List.iter (function
    | Ast.FuncDef fdef ->
        (match StringMap.find_opt (overload_key fdef.name fdef.params) functions with
         | Some finfo ->
             (try
                (try run_init (fun _ _ -> false) fdef finfo with
                 | (Types.TypeError _ | Types.MultiTypeError _) as original ->
                     let open Init_separation_domain in
                     let candidate = ref Conditions.empty in
                     let root key =
                       if String.starts_with ~prefix:"G" key then
                         let name = String.sub key 1 (String.length key - 1) in
                         (* Selected scratch elements also start with G, but
                            rows[i] and rows[j] are not distinct declarations.
                            Only an actual named global has an intrinsic root. *)
                         Option.map (fun _ -> (Global name, [])) (init_global_type name)
                       else
                         let rec find i = function
                           | [] -> None
                           | id :: ids -> if key = "L" ^ string_of_int id then
                               Some (Parameter i, []) else find (i + 1) ids in
                         find 0 finfo.bindings.param_ids in
                     let discover a b = match root a, root b with
                       | Some a, Some b -> (match classify a b with
                           | Proven -> true
                           | Required pair -> candidate := Conditions.add pair !candidate; true
                           | Overlap -> false)
                       | _ -> false in
                     (try
                        run_init discover fdef finfo;
                        (* Validate under a frozen set, not an oracle that can
                           invent another requirement during re-execution. *)
                        run_init (fun a b -> match root a, root b with
                          | Some a, Some b -> (match classify a b with
                              | Proven -> true
                              | Required pair -> Conditions.mem pair !candidate
                              | Overlap -> false)
                          | _ -> false) fdef finfo;
                        if not (Conditions.is_empty !candidate) then
                          init_separation_requirements := StringMap.add
                            (overload_key fdef.name fdef.params) !candidate !init_separation_requirements
                      with Types.TypeError _ | Types.MultiTypeError _ -> raise original))
              with
              | Types.TypeError (loc, msg) ->
                  collected_type_errors := (loc, msg) :: !collected_type_errors
              | Types.MultiTypeError errs ->
                  collected_type_errors :=
                    List.rev_append errs !collected_type_errors)
         | None -> ())
    | _ -> ()) prog;
  let separation_conditions, separation_errors =
    if StringMap.is_empty !init_separation_requirements then StringMap.empty, []
    else Init_separation.check ~functions
      ~key_of:(fun f -> overload_key f.Ast.name f.params)
      ~target:(fun e -> StringMap.find_opt (loc_key e.Ast.loc) !resolved_call_targets)
      ~function_values:!resolved_function_values ~global_type:init_global_type
      ~struct_fields:init_struct_fields
      ~initial:!init_separation_requirements prog in
  collected_type_errors := List.rev_append separation_errors !collected_type_errors;
  (match List.rev !collected_type_errors with
   | [] -> ()
   | [(loc, msg)] -> raise (Types.TypeError (loc, msg))
   | errors -> raise (Types.MultiTypeError errors));
  (* Function-local affine/linear checking for kinded values.
     struct` / `linear opaque struct`. This deliberately stops short of a
     general ownership system: values are tracked per named local within a
     single function. `borrow T` is parameter-only and makes calls through
     that parameter non-consuming. `sink T` is also parameter-only and DOES
     consume at the call site (like a plain owning parameter), but marks
     the callee as this value's designated terminal consumer -- see
     check_affine_func's parameter-consumption check below for why plain
     owning parameters need this counterpart (GitHub issue #89: a purely
     syntactic "was this parameter forwarded" check cannot tell a genuine
     release function apart from an accidental no-op that silently drops
     the handle -- `sink` makes that distinction an explicit declaration).

     AFFINE: use at most once and may be dropped (standard weakening).
     LINEAR (OWNERSHIP_KERNEL.md Stage 1, GitHub issue #117): use exactly
     once on EVERY path (intersection semantics). Additional linear-only
     rules enforced here: reassignment over a live obligation is rejected;
     a pending obligation at return/break/continue is rejected (affine's
     union check silently accepts leak-on-early-exit; linear cannot);
     uninitialized `let` of a linear local is rejected. The cast-away ban
     and the storage bans (fields/slots/globals) live in infer_expr/
     infer_stmt where full types are available, not in this walk.

     MUST_USE VARIANT (GitHub issue #150): the same exactly-once, all-path
     flow obligation applies to handling or transferring the result, but it
     is a checker policy rather than a claim that the value owns a linear
     runtime resource. Its payload-derived kind and ABI remain unchanged.

     All tracked policies share one walk carrying a `consume_sets` value. Its
     maybe-consumed component is unioned at merges (governing double-use
     for both kinds), while its must-be-consumed component is intersected
     (governing linear discharge on every path). *)
  (* GitHub issue #1693, maintainer D70 (a) then (b): `sink` exempts a
     callee from forwarding a linear value, which ends it. A linear value
     may be ended only in its type's declaring file, the file that owns
     its protocol; elsewhere a `sink` parameter of it keeps the all-path
     obligation and must pass it on. (a) covered only types with private
     fields; (b) is every linear type. Some (type, file) when `ty` is a
     linear type declared in a file other than `loc`'s. *)
  let rec linear_elsewhere (loc : Ast.loc) ty =
    match strip_borrow ty with
    | Ast.TypeExists (_, _, body) -> linear_elsewhere loc body
    | Ast.TypeTuple ts -> List.find_map (linear_elsewhere loc) ts
    | Ast.TypeIndexed (name, _) | Ast.TypeNamed name | Ast.TypeView (name, _)
    | Ast.TypeVariant (name, _, _)
      when is_linear_type ty ->
        (match Hashtbl.find_opt type_decl_files name with
         | Some file when not (Module_scope.visible ~decl_file:file loc) ->
             Some (name, file)
         | _ -> None)
    | _ -> None
  in
  let rec is_must_use_type ty = match strip_borrow ty with
    | Ast.TypeVariant (name, _, _) ->
        Hashtbl.mem must_use_variants name
    | Ast.TypeTuple ts -> List.exists is_must_use_type ts
    | Ast.TypeExists (_, _, body) -> is_must_use_type body
    | _ -> false
  in
  let is_tracked_type ty =
    is_affine_type ty || is_linear_type ty || is_must_use_type ty in
  (* A guard constructor declares a non-retaining guard family. Borrowed
     and terminal consumers of that family verify the same local loan rules;
     a sink is permission to release, not to launder the returned lifetime. *)
  let scoped_guard_names = List.fold_left (fun names -> function
    | Ast.FuncDef f ->
        (match Option.bind f.ret_type region_return_annotation with
         | Some ((Ast.TypeIndexed (name, _) | Ast.TypeView (name, _)), _, RegionGuard) ->
             StringSet.add name names
         | _ -> names)
    | _ -> names) (StringSet.of_list [Io_span.read_type; Io_span.write_type]) prog in
  let rec is_scoped_guard_type = function
    | Ast.TypeNamed n when Io_span.is_type n -> true
    | Ast.TypeIndexed (name, _) | Ast.TypeView (name, _) ->
        StringSet.mem name scoped_guard_names
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
    | Ast.TypeSingleton (t, _) -> is_scoped_guard_type t
    | _ -> false in
  let call_params = List.fold_left (fun m -> function
    | Ast.FuncDef f ->
        StringMap.add (overload_key f.name f.params) (List.map snd f.params) m
    | Ast.ExternFuncDef (name, params, _, _, _) -> StringMap.add name (List.map snd params) m
    | _ -> m
  ) StringMap.empty prog in
  let call_returns = List.fold_left (fun m -> function
    | Ast.FuncDef f ->
        let key = overload_key f.name f.params in
        let ret = (StringMap.find key functions).ret_type in
        StringMap.add key ret m
    | Ast.ExternFuncDef (name, _, ret, _, _) ->
        StringMap.add name (Option.value ret ~default:Ast.TypeVoid) m
    | _ -> m
  ) StringMap.empty prog in
  (* A transfer asserts that the destination also protects the source's
     allocation/domain. The assertion is private and trusted; its signature,
     source provenance, and resulting caller lifetime are checked. Both
     borrowed proofs remain live throughout the transfer body. *)
  let loan_transfers = List.fold_left (fun map item ->
    let annotated words = List.mem Effect_rules.loan_transfer_annotation
      (Option.value words ~default:[]) in
    match item with
    | Ast.FuncDef f when annotated f.effects ->
        if not f.is_private then
          raise (TypeError (f.def_loc, "loan_transfer requires a private function"));
        if StringMap.exists (fun _ target ->
            target = overload_key f.name f.params) !resolved_function_values then
          raise (TypeError (f.def_loc,
            "loan_transfer functions cannot be used as runtime function pointers"));
        let authority = function
          | Some (Ast.TypeBorrow ((Ast.TypeIndexed (_, indices)
                                  | Ast.TypeView (_, indices)) as ty))
            when is_tracked_type ty -> Some indices
          | _ -> None in
        (match f.params, Option.bind f.ret_type region_return_annotation with
         | [(source, source_ty); (destination, destination_ty)],
           Some (_, (Ast.StaticName _ as identity), RegionPointer) ->
             (match authority source_ty, authority destination_ty with
              | Some source_indices, Some destination_indices
                when List.mem identity source_indices
                     && List.mem identity destination_indices ->
                  StringMap.add (overload_key f.name f.params)
                    (source, destination) map
              | _ -> raise (TypeError (f.def_loc,
                  "loan_transfer requires two borrowed indexed authorities sharing the return lifetime index")))
         | _ -> raise (TypeError (f.def_loc,
             "loan_transfer requires exactly two borrowed authorities and an indexed pointer return")))
    | Ast.ExternFuncDef (_, _, _, words, eloc) when annotated words ->
        raise (TypeError (eloc,
          "loan_transfer requires a private Takibi function body"))
    | _ -> map) StringMap.empty prog in
  (* Authority-derived region returns (issues #106/#128): function key ->
     matching parameter indices plus returned value kind. Same overload_key
     keying as call_params, resolved per call site through
     resolved_call_targets, so overloads cannot mismatch. Declaration
     validation already guaranteed that the identity belongs to a borrowed
     indexed owner/view. *)
  let region_return_info = List.fold_left (fun m -> function
    | Ast.FuncDef f ->
        (match f.ret_type with
         | Some ret ->
             (match region_return_annotation ret with
              | Some (_, ((Ast.StaticName _ | Ast.StaticGlobal _) as arg), kind) ->
                  let indices = match StringMap.find_opt
                      (overload_key f.name f.params) loan_transfers with
                    | Some _ -> [1]
                    | None -> region_return_authority_indices arg f.params in
                  (match indices with
                   | _ :: _ as indices ->
                       StringMap.add (overload_key f.name f.params)
                         (indices, kind) m
                   | [] -> m)
              | _ -> m)
         | _ -> m)
    | _ -> m
  ) StringMap.empty prog in
  (* Runtime function types do not carry a region-return relation. Do not
     allow a pointer accessor or wrapper to erase it through a callback. *)
  List.iter (function
    | Ast.FuncDef f ->
        let key = overload_key f.name f.params in
        if StringMap.mem key region_return_info
           && StringMap.exists (fun _ target -> target = key)
                !resolved_function_values then
          raise (TypeError (f.def_loc,
            "authority-derived return functions cannot be used as runtime function pointers"))
    | _ -> ()) prog;
  (* Type shape is independent of function-local provenance. *)
  let type_contains_region_alias ty =
    let rec visit seen = function
      | Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _
      | Ast.TypeRefMut _ | Ast.TypeSlice _ -> true
      | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
      | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t) | Ast.TypeSingleton (t, _)
      | Ast.TypeIo t | Ast.TypeArray (t, _) -> visit seen t
      | Ast.TypeTuple ts -> List.exists (visit seen) ts
      | Ast.TypeExists (_, sort, body) -> visit seen sort || visit seen body
      | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
          if StringSet.mem name seen then false
          else
            let seen = StringSet.add name seen in
            (match StringMap.find_opt name senv with
             | Some (fields, _, _) ->
                 List.exists (fun (_, field_ty) -> visit seen field_ty) fields
             | None ->
                 (match Hashtbl.find_opt variant_defs name with
                  | Some cases ->
                      List.exists (fun (_, payload) ->
                        Option.fold ~none:false ~some:(visit seen) payload)
                        cases
                  | None -> false))
      | Ast.TypeVariant (name, _, _) ->
          if StringSet.mem name seen then false
          else
            let seen = StringSet.add name seen in
            (match Hashtbl.find_opt variant_defs name with
             | Some cases ->
                 List.exists (fun (_, payload) ->
                   Option.fold ~none:false ~some:(visit seen) payload)
                   cases
             | None -> false)
      | _ -> false
    in
    visit StringSet.empty (strip_borrow ty)
  in
  (* GitHub issue #1651 (D64 stage 1): a record that may be lent by a
     call-scoped shared borrow while it carries a borrowed slice or pointer.
     Plain data, slices and non-resource pointers only: no affine, linear,
     must-use, indexed-owner or view component, so duplicating a shared view
     of it duplicates no obligation. *)
  let shared_borrow_plain_data ?(top_must_use = false) ty =
    let rec visit seen ty =
      if is_tracked_type ty then false
      else match ty with
        | Ast.TypeIndexed _ | Ast.TypeView _ | Ast.TypeExists _
        | Ast.TypeSink _ | Ast.TypeBorrow _ | Ast.TypeBorrowMut _ -> false
        | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
        | Ast.TypeSingleton (t, _) | Ast.TypeArray (t, _) | Ast.TypeIo t
        | Ast.TypePtr t | Ast.TypeAlignedPtr (_, t) | Ast.TypeRef t
        | Ast.TypeRefMut t | Ast.TypeSlice (t, _, _) -> visit seen t
        | Ast.TypeTuple ts -> List.for_all (visit seen) ts
        | Ast.TypeNamed name | Ast.TypeVariant (name, _, []) ->
            if StringSet.mem name seen then true
            else
              let seen = StringSet.add name seen in
              (match StringMap.find_opt name senv with
               | Some (fields, _, _) ->
                   List.for_all (fun (_, field_ty) -> visit seen field_ty) fields
               | None ->
                   (match Hashtbl.find_opt variant_defs name with
                    | Some cases ->
                        List.for_all (fun (_, payload) ->
                          Option.fold ~none:true ~some:(visit seen) payload)
                          cases
                    | None -> true))
        | Ast.TypeVariant _ -> false
        | _ -> true
    in
    (* A must_use variant itself may be lent (#1651, D67): its handling
       obligation stays with the owner. Its payloads are still checked. *)
    if top_must_use && is_must_use_type ty
       && not (is_affine_type ty || is_linear_type ty) then
      match ty with
      | Ast.TypeNamed name | Ast.TypeVariant (name, [], []) ->
          (match Hashtbl.find_opt variant_defs name with
           | Some cases ->
               List.for_all (fun (_, payload) ->
                 Option.fold ~none:true ~some:(visit (StringSet.singleton name))
                   payload) cases
           | None -> false)
      | _ -> false
    else visit StringSet.empty ty
  in
  (* A provenance summary is checked against its Takibi body. Runtime
     function values cannot erase the summary because TFun has no such row. *)
  let checked_loans = List.fold_left (fun rows -> function
    | Ast.FuncDef f ->
        (match f.borrow_contract with
         | None -> rows
         | Some contract ->
             let inputs = contract.borrow_inputs in
             let outputs = contract.borrow_outputs in
             let names = List.map fst f.params in
             let key = overload_key f.name f.params in
             let distinct xs = List.length xs = StringSet.cardinal
                 (StringSet.of_list xs) in
             if inputs = [] || not (distinct inputs && distinct outputs)
                || not (List.for_all (fun name -> List.mem name names) inputs)
                || not (List.for_all (fun name -> List.mem name inputs) outputs)
                || StringMap.mem key region_return_info
             then raise (TypeError (f.def_loc,
               "invalid borrows contract: distinct parameter inputs and result sources drawn from those inputs are required"));
             if StringMap.exists (fun _ target -> target = key)
                  !resolved_function_values then
               raise (TypeError (f.def_loc,
                 "borrows functions cannot be used as runtime function pointers"));
             let indices selected = List.filter_map (fun (i, name) ->
               if List.mem name selected then Some i else None)
               (List.mapi (fun i name -> i, name) names) in
             StringMap.add key (indices inputs, indices outputs) rows)
    | _ -> rows) StringMap.empty prog in
  let ordinary_loan_parameter = function
    | Some (Ast.TypeRef _ | Ast.TypeRefMut _ | Ast.TypeSlice _) -> true
    | _ -> false in
  let inferred_loan_parameter = function
    | Some (Ast.TypeRef _ | Ast.TypeRefMut _ | Ast.TypeSlice _
           | Ast.TypePtr _ | Ast.TypeAlignedPtr _)
    | Some (Ast.TypeSingleton ((Ast.TypePtr _ | Ast.TypeAlignedPtr _
            | Ast.TypeRef _ | Ast.TypeRefMut _ | Ast.TypeSlice _), _)) -> true
    | _ -> false in
  let inferred_loans, _inference_visits = Loan_inference.infer
    ~key:(fun f -> overload_key f.Ast.name f.params)
    ~target:(fun e name -> Option.value
      (StringMap.find_opt (loc_key e.Ast.loc) !resolved_call_targets) ~default:name)
    ~info:(fun key -> StringMap.find key functions)
    ~field_type:(fun ty field -> match ty with
      | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
          Option.bind (StringMap.find_opt name senv)
            (fun (fields, _, _) -> List.assoc_opt field fields)
      | _ -> None)
    ~call_type:(fun key -> Option.map (fun fi -> fi.ret_type)
      (StringMap.find_opt key functions))
    ~alias_type:type_contains_region_alias
    ~explicit:(fun key -> StringMap.find_opt key checked_loans)
    ~legacy_return:(fun key -> StringMap.mem key region_return_info) prog in
  let checked_loans = List.fold_left (fun rows -> function
    | Ast.FuncDef f when f.borrow_contract = None ->
        let key = overload_key f.name f.params in
        let proposal = Loan_inference.Names.find key inferred_loans in
        let inputs = List.filter_map (fun (i, (_, ty)) ->
          let separately_owned_result = Option.fold ~none:false ~some:is_tracked_type f.ret_type in
          let legacy_result = StringMap.mem key region_return_info in
          let scalar_result = not (type_contains_region_alias
              (StringMap.find key functions).ret_type) in
          if inferred_loan_parameter ty
             && not (Option.fold ~none:false ~some:is_tracked_type ty)
             && not (Loan_inference.Bits.mem i proposal.retained)
             && not ((legacy_result || separately_owned_result || scalar_result)
                     && Loan_inference.Bits.mem i proposal.returned)
          then Some i else None) (List.mapi (fun i p -> i, p) f.params) in
        if inputs = [] then rows else begin
          let outputs = List.filter (fun i -> Loan_inference.Bits.mem i proposal.returned) inputs in
          if outputs <> [] && StringMap.exists (fun _ target -> target = key)
              !resolved_function_values then
            raise (TypeError (f.def_loc,
              "inferred borrows result functions cannot be used as runtime function pointers"));
          StringMap.add key (inputs, outputs) rows
        end
    | _ -> rows) checked_loans prog in
  let checked_loan_bodies = List.fold_left (fun keys -> function
    | Ast.FuncDef f -> StringSet.add (overload_key f.name f.params) keys
    | _ -> keys) StringSet.empty prog in
  (* Lock-order contracts (GitHub issue #466).  Acquisition annotations are
     transitive summaries: a caller acquires the lowest-ranked lock reachable
     from its body.  Guard annotations associate a returned linear type with
     the lock that remains held.  Keeping the held set in the existing affine
     flow means consuming a guard also removes its lock-order obligation. *)
  let lock_annotation effects parse =
    Option.bind effects (fun effects -> List.find_map parse effects) in
  let add_lock_guard_types loc ret annotation guards =
    let rec visit seen guards ty = match strip_borrow ty with
      | Ast.TypeIndexed (name, _) | Ast.TypeView (name, _)
      | Ast.TypeNamed name ->
          if StringSet.mem name seen then guards else
          let seen = StringSet.add name seen in
          let guards =
            if not (is_linear_type ty) then guards else
            match StringMap.find_opt name guards with
            | Some previous when previous <> annotation ->
                raise (TypeError (loc, Printf.sprintf
                  "lock guard type '%s' has conflicting lock annotations" name))
            | _ -> StringMap.add name annotation guards in
          (match Hashtbl.find_opt variant_defs name with
           | Some cases -> List.fold_left (fun acc (_, payload) ->
               Option.fold ~none:acc ~some:(visit seen acc) payload) guards cases
           | None -> guards)
      | Ast.TypeVariant (name, _, _) -> visit seen guards (Ast.TypeNamed name)
      | Ast.TypeTuple parts -> List.fold_left (visit seen) guards parts
      | Ast.TypeExists (_, _, body) -> visit seen guards body
      | _ -> guards
    in
    visit StringSet.empty guards ret
  in
  let declared_lock_acquires, lock_guard_types =
    List.fold_left (fun (acquires, guards) item -> match item with
      | Ast.FuncDef f ->
          let key = overload_key f.name f.params in
          let acquire = lock_annotation f.effects
            Effect_rules.lock_acquire_annotation in
          let guard = lock_annotation f.effects Effect_rules.lock_guard_annotation in
          let acquires = match acquire with
            | Some annotation -> StringMap.add key annotation acquires
            | None -> acquires in
          let guards = match guard, f.ret_type with
            | Some annotation, Some ret ->
                if not (is_linear_type ret) then
                  raise (TypeError (f.def_loc,
                    "lock_guard annotation requires a linear returned guard type"));
                add_lock_guard_types f.def_loc ret annotation guards
            | Some _, None -> raise (TypeError (f.def_loc,
                "lock_guard annotation requires a returned guard type"))
            | None, _ -> guards
          in
          (acquires, guards)
      | Ast.ExternFuncDef (name, params, ret, effects, eloc) ->
          let key = overload_key name params in
          let acquires = match lock_annotation effects
              Effect_rules.lock_acquire_annotation with
            | Some annotation -> StringMap.add key annotation acquires
            | None -> acquires in
          let guards = match lock_annotation effects
              Effect_rules.lock_guard_annotation, ret with
            | Some annotation, Some guard_type ->
                if not (is_linear_type guard_type) then
                  raise (TypeError (eloc,
                    "lock_guard annotation requires a linear returned guard type"));
                add_lock_guard_types eloc guard_type annotation guards
            | Some _, _ -> raise (TypeError (eloc,
                "lock_guard annotation requires a named returned guard type"))
            | None, _ -> guards in
          (acquires, guards)
      | _ -> (acquires, guards))
      (StringMap.empty, StringMap.empty) prog
  in
  (* Named synchronous callbacks have closed target sets. Union all callers,
     rather than specializing by context. Unknown/unused entrances retain the
     opaque-call edge. Entrances cannot themselves escape as function values. *)
  let callback_slots = List.fold_left (fun slots -> function
    | Ast.FuncDef f ->
        let key = overload_key f.name f.params in
        let params = List.mapi (fun i (name, ty) ->
          match Option.bind ty scoped_callback_signature with
          | Some _ -> Some (i, name, key ^ "#scoped:" ^ name)
          | None -> None) f.params |> List.filter_map Fun.id in
        if params = [] then slots else StringMap.add key params slots
    | _ -> slots) StringMap.empty prog in
  StringMap.iter (fun key _ ->
    if StringMap.exists (fun _ target -> target = key) !resolved_function_values then
      raise (TypeError (Lexing.dummy_pos,
        "scoped-callback entrances cannot be used as runtime function pointers"))) callback_slots;
  let call_sites = ref [] in
  let rec visit_expr caller (e : Ast.expr) =
    let sub = visit_expr caller in
    match e.desc with
    | Ast.Call (_, args) -> call_sites := (caller, e) :: !call_sites; List.iter sub args
    | Ast.VariantCtor (_, _, e) | Ast.Bnot e | Ast.Deref e | Ast.AddrOf e
    | Ast.Cast (_, e) | Ast.FieldGet (e, _) | Ast.Unsafe e -> sub e
    | Ast.BinOp (_, a, b) | Ast.Assign (a, b) | Ast.Index (a, b) -> sub a; sub b
    | Ast.StructLit xs | Ast.TupleLit xs -> List.iter sub xs
    | Ast.SliceOf (a, b, c) -> sub a; sub b; sub c
    | _ -> ()
  and visit_stmt caller (s : Ast.stmt) =
    let expr = visit_expr caller and body = List.iter (visit_stmt caller) in
    match s.desc with
    | Ast.Return (Some e) | Ast.Expr e | Ast.LetTuple (_, e) | Ast.Yield e -> expr e
    | Ast.Block xs | Ast.UnsafeBlock xs -> body xs
    | Ast.Let (_, _, _, e, _) -> Option.iter expr e
    | Ast.If (e, a, b) -> expr e; body a; body b
    | Ast.While (e, xs) | Ast.ForEach (_, e, xs) -> expr e; body xs
    | Ast.For (_, _, a, b, xs) -> expr a; expr b; body xs
    | Ast.Match (e, arms) | Ast.LetMatch (_, _, _, e, arms) ->
        expr e; List.iter (function
          | Ast.ArmVariant (_, _, _, xs) | Ast.ArmWild xs | Ast.ArmMiss xs
          | Ast.ArmIntLit (_, xs) | Ast.ArmByteSliceLit (_, xs) -> body xs) arms
    | _ -> () in
  if not (StringMap.is_empty callback_slots) then
    List.iter (function Ast.FuncDef f ->
      List.iter (visit_stmt (overload_key f.name f.params)) f.body | _ -> ()) prog;
  let callback_targets = List.fold_left (fun targets (_, (e : Ast.expr)) ->
    match e.desc with
    | Ast.Call (name, args) ->
        let target = Option.value (StringMap.find_opt (loc_key e.loc) !resolved_call_targets) ~default:name in
        List.fold_left (fun targets (index, _, node) ->
          let actual = Option.bind (List.nth_opt args index) (fun (arg : Ast.expr) ->
            match arg.desc with Ast.Var _ -> StringMap.find_opt (loc_key arg.loc) !resolved_function_values | _ -> None) in
          let actual = Option.value actual ~default:"<indirect call>" in
          let old = Option.value (StringMap.find_opt node targets) ~default:StringSet.empty in
          StringMap.add node (StringSet.add actual old) targets)
          targets (Option.value (StringMap.find_opt target callback_slots) ~default:[])
    | _ -> targets) StringMap.empty !call_sites in
  let scoped_call_sites = List.fold_left (fun sites (caller, (e : Ast.expr)) ->
    match e.desc with
    | Ast.Call (name, _) when StringMap.mem (loc_key e.loc) !resolved_indirect_call_effects ->
        (match List.find_opt (fun (_, param, _) -> param = name)
            (Option.value (StringMap.find_opt caller callback_slots) ~default:[]) with
         | Some (_, _, node) -> StringMap.add (loc_key e.loc) node sites
         | None -> sites)
    | _ -> sites) StringMap.empty !call_sites in
  let opaque_indirect_call e = StringMap.mem (loc_key e.Ast.loc) !resolved_indirect_call_effects
    && not (StringMap.mem (loc_key e.Ast.loc) scoped_call_sites) in
  let checked_call_target e name =
    match StringMap.find_opt (loc_key e.Ast.loc) scoped_call_sites with
    | Some node -> node
    | None -> Option.value (StringMap.find_opt (loc_key e.Ast.loc) !resolved_call_targets) ~default:name in
  let lock_callees =
    let rec expr callees (e : Ast.expr) =
      let sub = expr callees in
      match e.desc with
      | Ast.Call (name, args) ->
          let callees = List.fold_left expr callees args in
          let target = if opaque_indirect_call e then "<indirect call>"
            else checked_call_target e name in
          StringSet.add target callees
      | Ast.VariantCtor (_, _, x) | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x
      | Ast.Cast (_, x) | Ast.FieldGet (x, _) | Ast.Unsafe x -> sub x
      | Ast.BinOp (_, a, b) | Ast.Assign (a, b) ->
          expr (expr callees a) b
      | Ast.StructLit xs | Ast.TupleLit xs -> List.fold_left expr callees xs
      | Ast.Index (a, b) -> expr (expr callees a) b
      | Ast.SliceOf (a, b, c) -> expr (expr (expr callees a) b) c
      | _ -> callees
    in
    let rec stmt callees (s : Ast.stmt) = match s.desc with
      | Ast.Return (Some e) | Ast.Expr e | Ast.LetTuple (_, e) | Ast.Yield e ->
          expr callees e
      | Ast.Block xs | Ast.UnsafeBlock xs -> List.fold_left stmt callees xs
      | Ast.Let (_, _, _, init, _) -> Option.fold ~none:callees ~some:(expr callees) init
      | Ast.If (c, yes, no) ->
          List.fold_left stmt (List.fold_left stmt (expr callees c) yes) no
      | Ast.While (c, xs) -> List.fold_left stmt (expr callees c) xs
      | Ast.For (_, _, lo, hi, xs) ->
          List.fold_left stmt (expr (expr callees lo) hi) xs
      | Ast.ForEach (_, collection, xs) ->
          List.fold_left stmt (expr callees collection) xs
      | Ast.Match (subject, arms) | Ast.LetMatch (_, _, _, subject, arms) ->
          List.fold_left (fun acc arm -> match arm with
            | Ast.ArmVariant (_, _, _, xs) | Ast.ArmWild xs | Ast.ArmMiss xs
            | Ast.ArmIntLit (_, xs) | Ast.ArmByteSliceLit (_, xs) ->
                List.fold_left stmt acc xs) (expr callees subject) arms
      | _ -> callees
    in
    let functions = List.fold_left (fun result -> function
      | Ast.FuncDef f -> StringMap.add (overload_key f.name f.params)
          (List.fold_left stmt StringSet.empty f.body) result
      | _ -> result) StringMap.empty prog in
    StringMap.fold (fun _ slots graph -> List.fold_left (fun graph (_, _, node) ->
      StringMap.add node (Option.value (StringMap.find_opt node callback_targets)
        ~default:(StringSet.singleton "<indirect call>")) graph) graph slots)
      callback_slots functions
  in
  let may_call_indirect =
    let reach = ref StringSet.empty in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !reach)
           && (StringSet.mem "<indirect call>" callees
               || not (StringSet.is_empty (StringSet.inter callees !reach)))
        then begin
          reach := StringSet.add caller !reach;
          changed := true
        end) lock_callees
    done;
    !reach
  in
  (* On equal ranks retain the caller's own annotation.  It names the API
     class (for example pool) more precisely than its raw Mutex callee. *)
  let lower_lock a b = if a.Effect_rules.rank < b.Effect_rules.rank then a else b in
  let lock_acquire_summaries = ref declared_lock_acquires in
  let changed = ref true in
  while !changed do
    changed := false;
    StringMap.iter (fun caller callees ->
      let summary = StringSet.fold (fun callee current ->
        match StringMap.find_opt callee !lock_acquire_summaries, current with
        | None, _ -> current
        | Some found, None -> Some found
        | Some found, Some old -> Some (lower_lock found old))
        callees (StringMap.find_opt caller declared_lock_acquires) in
      match summary, StringMap.find_opt caller !lock_acquire_summaries with
      | Some found, Some old when found = old -> ()
      | Some found, _ ->
          lock_acquire_summaries := StringMap.add caller found !lock_acquire_summaries;
          changed := true
      | None, _ -> ()) lock_callees
  done;
  (* GitHub issue #694: single-instance lock classes reachable from each
     function. A class is single-instance when an acquisition function
     declares `single_instance_lock` beside its `acquires_lock_<rank>_<name>`;
     the claim is trusted at that one function. The set is a transitive
     summary over resolved direct calls, like the minimum rank above. *)
  let single_instance_reach =
    let seeds = List.fold_left (fun acc item -> match item with
      | Ast.FuncDef f ->
          let words = Option.value f.effects ~default:[] in
          if not (List.mem Effect_rules.single_instance_lock_annotation words)
          then acc
          else (match lock_annotation f.effects
                        Effect_rules.lock_acquire_annotation with
            | Some annotation ->
                StringMap.add (overload_key f.name f.params)
                  (StringSet.singleton annotation.Effect_rules.label) acc
            | None -> raise (TypeError (f.def_loc,
                "single_instance_lock annotation requires an acquires_lock annotation")))
      | _ -> acc) StringMap.empty prog in
    let reach = ref seeds in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        let own = Option.value (StringMap.find_opt caller !reach)
          ~default:StringSet.empty in
        let found = StringSet.fold (fun callee acc ->
          match StringMap.find_opt callee !reach with
          | Some labels -> StringSet.union labels acc
          | None -> acc) callees own in
        if not (StringSet.equal found own) then begin
          reach := StringMap.add caller found !reach;
          changed := true
        end) lock_callees
    done;
    !reach
  in
  (* GitHub issue #528: IRQ delivery must not be restored while a live guard
     whose acquire masked IRQs still owns the prior interrupt state.

     Three facts, mirroring the lock-order machinery above:
     - irq_guard_types: the linear types returned by an `irq_masking_guard`
       function;
     - irq_restore_discharged: functions marked `restores_saved_irq`, which
       restore exactly a state their caller saved. That claim is trusted, and
       it is what lets a nested lock's release pass while an outer guard is
       held;
     - irq_restorers: every function from which `msr_daifclr_irq` is
       reachable through resolved direct calls without crossing a discharged
       function. An indirect call is conservatively treated as a possible
       restorer, including through its direct callers.

     The check itself is in check_affine_func, beside the lock-order one: a
     call to a restorer while a marked guard is live and not being handed to
     that very call. With nothing marked, nothing is checked. *)
  let has_annotation effects word = match effects with
    | Some effects -> List.mem word effects
    | None -> false in
  let irq_restore_discharged, irq_guard_types =
    List.fold_left (fun (discharged, guards) item -> match item with
      | Ast.FuncDef f ->
          let key = overload_key f.name f.params in
          (* GitHub issue #920: a `masks_irq` primitive never restores,
             even when its body clears DAIF.I to hand the mask to PMR. *)
          let discharged =
            if has_annotation f.effects Effect_rules.restores_saved_irq_annotation
               || has_annotation f.effects Effect_rules.masks_irq_annotation
            then StringSet.add key discharged else discharged in
          let guards =
            if not (has_annotation f.effects
                      Effect_rules.irq_masking_guard_annotation) then guards
            else match f.ret_type with
              | Some ret when is_linear_type ret ->
                  add_lock_guard_types f.def_loc ret
                    { Effect_rules.rank = 0; label = "irq" } guards
              | Some _ -> raise (TypeError (f.def_loc,
                  "irq_masking_guard annotation requires a linear returned guard type"))
              | None -> raise (TypeError (f.def_loc,
                  "irq_masking_guard annotation requires a returned guard type"))
          in
          (discharged, guards)
      | _ -> (discharged, guards))
      (StringSet.empty, StringMap.empty) prog
  in
  (* A supported linear holder carries its single stored owner's guard
     contract. Moving the original owner into the holder must not hide a
     live lock or IRQ mask from the call checks or held-guard report. *)
  let inherit_stored_guard_types guards =
    List.fold_left (fun guards -> function
      | Ast.OwnedStructDef (name, Ast.KindLinear, _, fields, _, _, _, _, loc) ->
          List.fold_left (fun guards (field, ty) ->
            if not (Hashtbl.mem stored_owner_fields (name, field)) then guards
            else match ty with
              | Ast.TypeIndexed (owner, _) ->
                  (match StringMap.find_opt owner guards with
                   | Some annotation ->
                       add_lock_guard_types loc (Ast.TypeIndexed (name, []))
                         annotation guards
                   | None -> guards)
              | _ -> guards) guards fields
      | _ -> guards) guards prog
  in
  let lock_guard_types = inherit_stored_guard_types lock_guard_types in
  let irq_guard_types = inherit_stored_guard_types irq_guard_types in
  (* GitHub issue #638 stage 4 (maintainer, D1 (a)): an `interrupt`
     function runs with ordinary IRQs masked, so it cannot be preempted --
     which holds only if every call to it is made masked. check_affine_func
     accepts a call to one from a function that declares `interrupt` or
     `exception` (both run masked), or while an `irq_masking_guard` guard
     is live in the caller (a borrowed one included); any other call is a
     type error. *)
  let interrupt_fns = List.fold_left (fun acc -> function
    | Ast.FuncDef f when has_annotation f.effects "interrupt" ->
        StringSet.add (overload_key f.name f.params) acc
    | _ -> acc) StringSet.empty prog in
  let irq_restorers =
    let restores = ref (StringMap.fold (fun caller callees acc ->
        if StringSet.mem Instr_spec.irq_unmask callees
           && not (StringSet.mem caller irq_restore_discharged)
        then StringSet.add caller acc else acc) lock_callees StringSet.empty) in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !restores)
           && not (StringSet.mem caller irq_restore_discharged)
           && not (StringSet.is_empty (StringSet.inter callees !restores))
        then begin
          restores := StringSet.add caller !restores;
          changed := true
        end) lock_callees
    done;
    !restores
  in
  (* GitHub issue #809: every function from which a `requires_irq_unmasked`
     declaration is reachable through resolved direct calls. Calling one
     while an IRQ-masking guard is live is rejected in check_affine_func; an
     indirect call under such a guard is already rejected as a possible
     restorer above, so it needs no case here. *)
  let irq_unmasked_seeds =
    let word = "requires_irq_unmasked" in
    List.fold_left (fun acc -> function
      | Ast.FuncDef f when has_annotation f.effects word ->
          StringSet.add (overload_key f.name f.params) acc
      | Ast.ExternFuncDef (name, params, _, effects, _)
        when has_annotation effects word ->
          StringSet.add (overload_key name params) acc
      | _ -> acc) StringSet.empty prog
  in
  let irq_unmasked_requirers =
    let reach = ref irq_unmasked_seeds in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !reach)
           && not (StringSet.is_empty (StringSet.inter callees !reach))
        then begin
          reach := StringSet.add caller !reach;
          changed := true
        end) lock_callees
    done;
    !reach
  in
  (* GitHub issue #493: effect-indexed invalidation.

     A plain handle -- a copyable struct naming a pooled object by slot and
     generation -- can outlive its object, and a call several layers down
     that destroys the object leaves the caller's copy looking valid.
     Nothing local connects the two, so the rule is kind-wide: after a call
     from which an `invalidates_<Type>` function is reachable, every local
     binding of struct type <Type> is dead, and reading it is a compile
     error naming the call.

     What survives is what a linear witness proves alive. A function marked
     `handle_of_witness` takes exactly one borrowed linear (or affine)
     argument and returns the handle of the object that argument is about;
     that claim is trusted, as `restores_saved_irq` is for #528. A binding
     initialized from such a call, and never reassigned, survives any
     invalidating call during which its witness stays live. The witness is
     linear, so whatever destroys the object has to consume it first, and
     then the handle dies with it.

     Three facts, computed once:
     - invalidation_seeds: <Type> -> the functions that declare
       `invalidates_<Type>`;
     - witness_accessors: accessor -> (<Type>, index of the witness
       parameter);
     - invalidators: <Type> -> every function from which a seed is reachable
       through resolved direct calls. An indirect call may invalidate every
       marked kind, including through its direct callers.

     The check is in check_affine_func. With nothing marked, nothing is
     checked. *)
  let invalidation_seeds, witness_accessors =
    List.fold_left (fun (seeds, accessors) item -> match item with
      | Ast.FuncDef f ->
          let key = overload_key f.name f.params in
          let words = Option.value f.effects ~default:[] in
          let seeds = List.fold_left (fun seeds word ->
            match Effect_rules.invalidation_annotation word with
            | None -> seeds
            | Some kind ->
                if not (StringMap.mem kind senv) then
                  raise (TypeError (f.def_loc, Printf.sprintf
                    "%s names no struct type '%s'" word kind));
                let existing = Option.value (StringMap.find_opt kind seeds)
                  ~default:StringSet.empty in
                StringMap.add kind (StringSet.add key existing) seeds)
            seeds words in
          let accessors =
            if not (List.mem Effect_rules.handle_of_witness_annotation words)
            then accessors
            else
              let kind = match f.ret_type with
                | Some (Ast.TypeNamed kind) -> kind
                | _ -> raise (TypeError (f.def_loc,
                    "handle_of_witness annotation requires a named struct return type")) in
              let witnesses = List.filter_map (fun (index, (_, ty)) ->
                match ty with
                | Some (Ast.TypeBorrow inner) when is_tracked_type inner -> Some index
                | _ -> None) (List.mapi (fun index p -> (index, p)) f.params) in
              match witnesses with
              | [index] -> StringMap.add key (kind, index) accessors
              | _ -> raise (TypeError (f.def_loc,
                  "handle_of_witness annotation requires exactly one borrowed linear or affine witness parameter"))
          in
          (seeds, accessors)
      | _ -> (seeds, accessors))
      (StringMap.empty, StringMap.empty) prog
  in
  (* Destructive record calls cannot overlap local authority-derived loans.
     The annotation identifies one indexed affine/linear authority parameter.
     Its first index describes the affected record/domain; the mint and
     destructive implementation remain trusted. *)
  let independently_pinned_records = List.fold_left (fun pins -> function
    | Ast.OwnedStructDef (name, Ast.KindLinear, _, _, _, _, _, _, loc)
      when Ast.source_file_of_loc loc = Ast.builtin_region_file
           && String.starts_with ~prefix:"RegionPin__" name ->
        StringSet.add name pins
    | _ -> pins) StringSet.empty prog in
  let record_mutators = List.fold_left (fun map item -> match item with
    | Ast.FuncDef f ->
        let kinds = List.filter_map Effect_rules.record_mutation_annotation
          (Option.value f.effects ~default:[]) in
        (match kinds with
         | [] -> map
         | [kind] ->
             let authorities = List.filter_map (fun (_, ty) ->
               match Option.map strip_borrow ty with
               | Some (Ast.TypeIndexed (name, (_ :: _ as indices)))
               | Some (Ast.TypeView (name, (_ :: _ as indices)))
                 when name = kind && Option.fold ~none:false
                   ~some:is_tracked_type ty -> Some indices
               | _ -> None) f.params in
             if List.length authorities <> 1 then
               raise (TypeError (f.def_loc,
                 "record mutation annotation requires exactly one indexed affine or linear authority parameter"));
             StringMap.add (overload_key f.name f.params) kind map
         | _ -> raise (TypeError (f.def_loc,
             "a function may declare only one record mutation authority")))
    | Ast.ExternFuncDef (_, _, _, Some words, eloc)
      when List.exists (fun word ->
        Effect_rules.record_mutation_annotation word <> None) words ->
        raise (TypeError (eloc,
          "record mutation annotations require a Takibi function body"))
    | _ -> map) StringMap.empty prog in
  (* A kind's transitive footprint starts from all its declarations, so
     compute it once per kind. Keep the declaration map for direct authority. *)
  let record_mutation_seeds = StringMap.fold (fun key kind by_kind ->
    let seeds = Option.value (StringMap.find_opt kind by_kind)
      ~default:StringSet.empty in
    StringMap.add kind (StringSet.add key seeds) by_kind
  ) record_mutators StringMap.empty in
  let record_mutation_reach = StringMap.map (fun seeds ->
    let reach = ref seeds in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !reach)
           && not (StringSet.is_empty (StringSet.inter callees !reach)) then
          (reach := StringSet.add caller !reach; changed := true)) lock_callees
    done;
    !reach) record_mutation_seeds in
  let invalidators = StringMap.map (fun seeds ->
    let reach = ref seeds in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !reach)
           && not (StringSet.is_empty (StringSet.inter callees !reach))
        then begin
          reach := StringSet.add caller !reach;
          changed := true
        end) lock_callees
    done;
    !reach) invalidation_seeds
  in
  (* Logical-context witnesses are valid only until a marked replacement.
     Summaries are inferred through resolved calls; runtime function types do
     not carry this relation, so changing functions cannot escape as values.
     Physical context writes and the completeness of the annotations remain
     trusted. The checker enforces every local ownership boundary. *)
  let witness_change_seeds = List.fold_left (fun seeds item ->
    let add key loc words = List.fold_left (fun seeds word ->
      match Effect_rules.witness_change_annotation word with
      | None -> seeds
      | Some kind ->
          let indexed_linear_view =
            Hashtbl.find_opt view_kinds kind = Some Ast.KindLinear
            && Option.value (Hashtbl.find_opt view_params kind) ~default:[] <> [] in
          let indexed_linear_struct = List.exists (function
            | Ast.OwnedStructDef (name, Ast.KindLinear, indices, _, _, _, _, _, _)
              when name = kind && indices <> [] -> true
            | _ -> false) prog in
          if not (indexed_linear_view || indexed_linear_struct)
          then raise (TypeError (loc,
            "witness change annotation requires an indexed linear view or struct"));
          let existing = Option.value (StringMap.find_opt kind seeds)
            ~default:StringSet.empty in
          StringMap.add kind (StringSet.add key existing) seeds)
      seeds words in
    match item with
    | Ast.FuncDef f -> add (overload_key f.name f.params) f.def_loc
        (Option.value f.effects ~default:[])
    | Ast.ExternFuncDef (name, _, _, words, _) -> add name Lexing.dummy_pos
        (Option.value words ~default:[])
    | _ -> seeds) StringMap.empty prog in
  (* #1586: a preserving function stops the summary at itself. *)
  let witness_preserves = List.fold_left (fun acc item ->
    let add key loc words = List.fold_left (fun acc word ->
      match Effect_rules.witness_preserve_annotation word with
      | None -> acc
      | Some kind ->
          let seeded = match StringMap.find_opt kind witness_change_seeds with
            | Some s -> StringSet.mem key s | None -> false in
          if seeded then raise (TypeError (loc,
            "a function cannot both change and preserve a witness kind"));
          if not (StringMap.mem kind witness_change_seeds) then
            raise (TypeError (loc,
              "witness preserve annotation names a kind no function changes"));
          (* One trusted "returns as the same context" statement per kind:
             a second preserving function is a second unreviewed claim. *)
          if List.mem_assoc kind acc then raise (TypeError (loc,
            Printf.sprintf "only one function may preserve witness kind %s" kind));
          (kind, key) :: acc) acc words in
    match item with
    | Ast.FuncDef f -> add (overload_key f.name f.params) f.def_loc
        (Option.value f.effects ~default:[])
    | _ -> acc) [] prog in
  let witness_changes = StringMap.mapi (fun kind seeds ->
    let preserved key = List.mem (kind, key) witness_preserves in
    let reach = ref seeds in
    let changed = ref true in
    while !changed do
      changed := false;
      StringMap.iter (fun caller callees ->
        if not (StringSet.mem caller !reach)
           && not (preserved caller)
           && not (StringSet.is_empty (StringSet.inter callees !reach)) then
          (reach := StringSet.add caller !reach; changed := true)) lock_callees
    done;
    !reach) witness_change_seeds in
  StringMap.iter (fun _ targets ->
    StringMap.iter (fun _ target ->
      if StringSet.mem target targets then
        let loc = Option.value (List.find_map (function
          | Ast.FuncDef f when overload_key f.name f.params = target -> Some f.def_loc
          | _ -> None) prog) ~default:Lexing.dummy_pos in
        raise (TypeError (loc,
          "witness-changing functions cannot be used as runtime function pointers")))
      !resolved_function_values) witness_changes;
  let witness_container_fields = List.fold_left (fun fields -> function
    | Ast.StructDef (name, members, _, _, _, _)
    | Ast.OwnedStructDef (name, _, _, members, _, _, _, _, _) ->
        StringMap.add name members fields
    | _ -> fields) StringMap.empty prog in
  let rec contains_witness kind seen ty =
    let nested name =
      if StringSet.mem name seen then false else
      let seen = StringSet.add name seen in
      match StringMap.find_opt name witness_container_fields with
      | Some fields -> List.exists (fun (_, ty) -> contains_witness kind seen ty) fields
      | None -> Option.fold ~none:false ~some:(List.exists (fun (_, payload) ->
          Option.fold ~none:false ~some:(contains_witness kind seen) payload))
          (Hashtbl.find_opt variant_defs name) in
    match ty with
    | Ast.TypeView (name, _) -> name = kind
    | Ast.TypeNamed name | Ast.TypeIndexed (name, _)
    | Ast.TypeVariant (name, _, _) -> name = kind || nested name
    | Ast.TypeBorrow ty | Ast.TypeBorrowMut ty | Ast.TypeSink ty
    | Ast.TypeExists (_, _, ty) | Ast.TypeArray (ty, _)
    | Ast.TypeArraySym (ty, _) -> contains_witness kind seen ty
    | Ast.TypeTuple types -> List.exists (contains_witness kind seen) types
    | _ -> false in
  let contains_witness kind = contains_witness kind StringSet.empty in
  (* The shortest chain of resolved direct calls from [start] to a function
     [is_goal] accepts, never entering one [blocked] rejects. An error uses it
     to say how a call reaches the thing that makes it dangerous, which is
     otherwise a manual walk through the call graph. *)
  let call_chain start is_goal blocked =
    let rec bfs frontier seen = match frontier with
      | [] -> None
      | (node, path) :: rest ->
          if is_goal node then Some (List.rev (node :: path))
          else
            let callees = Option.value (StringMap.find_opt node lock_callees)
              ~default:StringSet.empty in
            let next, seen = StringSet.fold (fun callee (next, seen) ->
              if StringSet.mem callee seen || blocked callee then (next, seen)
              else ((callee, node :: path) :: next, StringSet.add callee seen))
              callees ([], seen) in
            bfs (rest @ List.rev next) seen
    in
    bfs [(start, [])] (StringSet.singleton start)
  in
  let chain_text = function
    | Some chain when List.length chain > 1 ->
        " (" ^ String.concat " -> " chain ^ ")"
    | _ -> ""
  in
  (* GitHub issue #1350: the types that carry a PreemptOff token: the token
     itself and every struct or variant with a field or payload that does. *)
  let rec type_mentions_any names (t : Ast.type_expr) =
    let again = type_mentions_any names in
    match t with
    | Ast.TypeNamed n | Ast.TypeIndexed (n, _) | Ast.TypeView (n, _) ->
        StringSet.mem n names
    | Ast.TypeVariant (n, _, args) | Ast.TypeGenericInst (n, args) ->
        StringSet.mem n names || List.exists again args
    | Ast.TypeTuple ts -> List.exists again ts
    | Ast.TypeSingleton (t, _) | Ast.TypeRefined (_, _, t, _)
    | Ast.TypeExists (_, _, t) | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _)
    | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t | Ast.TypeRef t
    | Ast.TypeRefMut t | Ast.TypePtr t | Ast.TypeAlignedPtr (_, t) -> again t
    | _ -> false
  in
  let span_token_carriers =
    let fields_of = List.filter_map (function
      | Ast.StructDef (n, fields, _, _, _, _)
      | Ast.OwnedStructDef (n, _, _, fields, _, _, _, _, _) ->
          Some (n, List.map snd fields)
      | Ast.VariantDef (n, _, cases, _, _)
      | Ast.GenericVariantDef (n, _, _, cases, _, _) ->
          Some (n, List.filter_map snd cases)
      | _ -> None) prog in
    let rec grow carriers =
      let next = List.fold_left (fun acc (n, types) ->
        if List.exists (type_mentions_any carriers) types then
          StringSet.add n acc
        else acc) carriers fields_of in
      if StringSet.equal next carriers then carriers else grow next
    in
    grow (StringSet.singleton Per_cpu_registry.preempt_token_name)
  in
  let carries_span_token t = type_mentions_any span_token_carriers t in
  let check_affine_func fdef =
    let finfo = StringMap.find (overload_key fdef.Ast.name fdef.params) functions in
    let binding_resolution = finfo.bindings in
    let visible_bindings = Hashtbl.create 16 in
    let active_declared = ref PathSet.empty in
    let nonlocal_bindings = Hashtbl.create 16 in
    let next_nonlocal_binding = ref (-1) in
    List.iter2 (fun (name, _) id -> Hashtbl.replace visible_bindings name id)
      fdef.params binding_resolution.param_ids;
    let pvar name = match Hashtbl.find_opt visible_bindings name with
      | Some id -> PVar (id, name)
      | None ->
          let id = match Hashtbl.find_opt nonlocal_bindings name with
            | Some id -> id
            | None ->
                let id = !next_nonlocal_binding in
                decr next_nonlocal_binding;
                Hashtbl.add nonlocal_bindings name id;
                id
          in
          PVar (id, name)
    in
    let pvar_expr (e : Ast.expr) name =
      match Local_bindings.id_for_expr binding_resolution e with
      | Some id -> PVar (id, name)
      | None -> pvar name
    in
    let pfield name field = match pvar name with
      | PVar (id, _) -> PField (id, name, field)
      | PField _ -> assert false
    in
    let loan_transfer_source = Option.map (fun (source, _) -> pvar source)
      (StringMap.find_opt (overload_key fdef.name fdef.params) loan_transfers) in
    let borrowed_region_return_authorities =
      match StringMap.find_opt (overload_key fdef.name fdef.params)
          region_return_info with
      | Some (indices, _) ->
          List.fold_left (fun paths index ->
            let name, _ = List.nth fdef.params index in
            PathSet.add (pvar name) paths) PathSet.empty indices
      | _ -> PathSet.empty in
    let returns_indexed_reference = match Option.bind fdef.ret_type region_return_annotation with
      | Some ((Ast.TypeRef _ | Ast.TypeRefMut _), _, _) -> true
      | _ -> false in
    let scoped_callbacks = List.fold_left (fun map (name, ty) ->
      match Option.bind ty scoped_callback_signature with
      | Some (params, _, _) -> StringMap.add name (List.map Option.some params) map
      | None -> map) StringMap.empty fdef.params in
    let var_types = ref finfo.local_types in
    List.iter2 (fun (name, _) (_, ty) ->
      var_types := StringMap.add name ty !var_types
    ) fdef.params finfo.param_types;
    let param_names = List.fold_left (fun names (name, _) ->
      StringSet.add name names) StringSet.empty fdef.params in
    let is_stack_local name =
      StringMap.mem name !var_types && not (StringSet.mem name param_names)
    in
    (* OWNERSHIP_KERNEL.md Stage 3a (GitHub issue #89 Hurdle 3): a field
       access `h.t` through a bare local/parameter `h` is trackable the
       SAME way `h` itself is, when `h`'s own type is a struct (not
       itself an affine/linear handle -- a handle's own pointee has no
       fields reachable from takibi source, `opaque` forbids that) and
       field `t` has an AFFINE pointer type. LINEAR fields stay banned at
       the declaration level (validate_nonparam_type's linear_inside_container/
       type_mentions_linear checks, unchanged) -- extending linear's
       stronger all-paths guarantee through fields needs a form of
       definite-assignment analysis for partially-consumed structs, a
       materially bigger step reserved for a future increment once a
       concrete need for it shows up (the same "prove it with a real
       driver first" discipline every other stage here has followed).
       This function is intentionally the ONLY place struct field types
       get read for kind purposes -- no interprocedural reasoning, no
       aliasing between two different local variables of the same struct
       type (each `path` is keyed by the resolved LOCAL BINDING, not a
       runtime address, so `h1.t` and `h2.t` are always distinct paths even if
       they happened to alias at runtime through pointers -- a real but
       narrow gap, honestly the same shape as Stage 1's affine
       restriction to named locals, not solved here). *)
    let binding_type id name =
      Option.value (Types.IntMap.find_opt id finfo.binding_types)
        ~default:(Option.value (StringMap.find_opt name !var_types)
          ~default:Ast.TypeVoid)
    in
    (* GitHub issue #131: the stored owner field of the struct a binding
       holds, if `fname` is one. *)
    let stored_owner_field_of base_id base_name fname =
      match strip_borrow (binding_type base_id base_name) with
      | Ast.TypeIndexed (sname, _) | Ast.TypeSink (Ast.TypeIndexed (sname, _)) ->
          Hashtbl.mem stored_owner_fields (sname, fname)
      | _ -> false
    in
    (* #131 place rule: the stored fields of a holder binding, each its own
       place (PField) whose emptiness the flow tracks. *)
    let stored_fields_of base_id base_name =
      match strip_borrow (binding_type base_id base_name) with
      | Ast.TypeIndexed (sname, _) | Ast.TypeSink (Ast.TypeIndexed (sname, _)) ->
          Hashtbl.fold (fun (s, f) () acc -> if s = sname then f :: acc else acc)
            stored_owner_fields []
      | _ -> []
    in
    let field_affine_type base_id base_name fname =
      match Some (binding_type base_id base_name) with
      | None -> None
      | Some base_ty ->
          let sname = match strip_borrow base_ty with
            | Ast.TypeNamed s -> Some s
            | Ast.TypePtr (Ast.TypeNamed s) -> Some s
            | Ast.TypeIo (Ast.TypeNamed s) -> Some s
            | Ast.TypePtr (Ast.TypeIo (Ast.TypeNamed s)) -> Some s
            | _ -> None
          in
          (match sname with
           | None -> None
           | Some sname ->
               (match StringMap.find_opt sname senv with
                | None -> None
                | Some (fields, _, _) ->
                    (match List.assoc_opt fname fields with
                     | Some fty when is_affine_type fty -> Some fty
                     | _ -> None)))
    in
    let path_kind path = match loan_authority path with
      | PVar (id, name) ->
          let ty = binding_type id name in
          if is_linear_type ty || is_must_use_type ty then Some Ast.KindLinear
          else if is_affine_type ty then Some Ast.KindAffine else None
      | PField (id, base, fname) ->
          if stored_owner_field_of id base fname then Some Ast.KindLinear
          else
          (match field_affine_type id base fname with
           | Some _ -> Some Ast.KindAffine
           | None -> None)
    in
    let is_tracked_path p = path_kind p <> None in
    let is_stack_origin path = match path with
      | PField (_, _, "%checked_storage") -> true
      | _ -> match loan_authority path with
      | (PVar (_, name) as path) -> is_stack_local name && not (is_tracked_path path)
      | PField (_, _, "%argument_storage") -> true
      | PField (id, name, _) ->
          is_stack_local name && not (is_tracked_path (PVar (id, name)))
    in
    let loan_inputs, loan_outputs =
      Option.value ~default:([], []) (StringMap.find_opt
        (overload_key fdef.name fdef.params) checked_loans) in
    let loan_paths indices = List.fold_left (fun paths i ->
      let path = pvar (fst (List.nth fdef.params i)) in
      PathSet.add (loan_origin path) (PathSet.add path paths))
      PathSet.empty indices in
    let loan_input_paths = loan_paths loan_inputs in
    let loan_output_paths = loan_paths loan_outputs in
    let is_loan_origin path =
      PathSet.mem path loan_input_paths || match path with
      | PField (_, _, "%provenance_loan") -> true
      | _ -> false in
    let has_loan_origin paths = PathSet.exists (fun path ->
      is_loan_origin path || match path with
      | PField (_, _, "%checked_storage") -> true
      | _ -> false) paths in
    let is_legacy_address = function
      | PField (_, _, "%legacy_address") -> true | _ -> false in
    let activate_address_origin = function
      | PField (id, name, "%legacy_address") ->
          let authority = PVar (id, name) in
          if is_tracked_path authority then loan_origin authority
          else PField (id, name, "%checked_storage")
      | path -> path in
    let checked_result_origins paths = PathSet.map (fun source ->
      let source = activate_address_origin source in
      match source with
      | PVar (id, name) when is_stack_origin source ->
          PField (id, name, "%checked_storage")
      | PVar _ when is_tracked_path source -> loan_origin source
      | _ -> source) paths in
    let local_slice_origins paths = PathSet.map (function
      | PField (id, name, "%legacy_address") as path ->
          if is_tracked_path (PVar (id, name)) then path
          else PField (id, name, "%checked_storage")
      | path -> path) paths in
    (* Preserve dormant fresh-address origins through local aliases without
       strengthening legacy APIs. A checked boundary activates them. Mixed
       new/legacy address dependencies must all survive a join or aggregate. *)
    let active_origins paths =
      if has_loan_origin paths then PathSet.map activate_address_origin paths
      else PathSet.filter (fun path -> not (is_legacy_address path)) paths in
    let loan_only paths = PathSet.for_all (fun path ->
      is_loan_origin path || match path with
      | PField (_, _, "%checked_storage") -> true | _ -> false)
      (active_origins paths) in
    let owned_index_origin index =
        let sites = Option.value ~default:[]
          (Hashtbl.find_opt owned_sites (Owned_by_registry.loc_key index.Ast.loc)) in
        List.fold_left (fun paths site ->
          if site.owned_index == index && site.owned_checked
          then PathSet.add (loan_origin (pvar site.owned_selector)) paths
          else paths) PathSet.empty sites in
    let is_linear_path p = path_kind p = Some Ast.KindLinear in
    let is_must_use_path path = match loan_authority path with
      | PVar (id, name) ->
          let ty = binding_type id name in
          is_must_use_type ty && not (is_linear_type ty)
      | PField _ -> false
    in
    let requires_all_paths p = is_linear_path p in
    let kind_word p =
      if is_must_use_path p then "must-use"
      else if is_linear_path p then "linear"
      else "affine"
    in
    (* `sink`/`borrow` parameters carry no callee-side obligation: sink is
       the terminal consumer (nothing further to forward), borrow never
       owns. Everything else linear-typed in scope must be discharged on
       every path, which the early-exit checks below enforce. *)
    let exempt_params = List.fold_left (fun s (name, ty_opt) ->
      match ty_opt with
      | Some (Ast.TypeSink ty) when holds_stored_owner ty -> s
      | Some (Ast.TypeBorrow _) | Some (Ast.TypeBorrowMut _)
      | Some (Ast.TypeSink _) -> PathSet.add (pvar name) s
      | _ -> s
    ) PathSet.empty fdef.params in
    let borrowed_params = List.fold_left (fun s (name, ty_opt) ->
      match ty_opt with
      | Some (Ast.TypeBorrow _) | Some (Ast.TypeBorrowMut _) ->
          PathSet.add (pvar name) s
      | _ -> s
    ) PathSet.empty fdef.params in
    let sink_params = List.fold_left (fun s (name, ty_opt) ->
      match ty_opt with
      | Some (Ast.TypeSink _) -> PathSet.add (pvar name) s
      | _ -> s
    ) PathSet.empty fdef.params in
    (* A sink-indexed owner -> linear indexed owner transition carrying the
       same static arguments is the narrow region-handoff shape used by the
       network TX drivers. Within that function, durable storage derived from
       the sink authority is covered by the returned linear owner. This is a
       reviewed signature contract, not general heap inference. *)
    let handoff_authorities =
      match strip_borrow finfo.ret_type with
      | Ast.TypeIndexed (_, ret_args) when is_linear_type finfo.ret_type ->
          List.fold_left (fun paths (name, ty_opt) ->
            match ty_opt with
            | Some (Ast.TypeSink (Ast.TypeIndexed (_, in_args)))
              when in_args = ret_args -> PathSet.add (pvar name) paths
            | _ -> paths)
            PathSet.empty fdef.params
      | _ -> PathSet.empty
    in
    let mv_empty = ResourceFlow.empty in
    let mv_consume = ResourceFlow.consume in
    let mv_clear = ResourceFlow.produce in
    let mv_merge = ResourceFlow.join_branches in
    (* GitHub issue #131 slice 3: which places are known empty under which
       guard. A place_take under guard g makes the place empty; a put fills
       it. The fact is a pseudo path keyed by the guard's binding, so it
       ends when the guard is rebound, and is dropped when the guard is
       handed to any other call (which could put, or release the lock) and
       around loops (whose body is walked once). Only places of a global
       container are tracked: their identity is the name, with no index to
       be reassigned between the take and the put. *)
    let place_fact_label = "%place" in
    (* A guarded_by place is reached through an accessor call whose
       `@ p` names its holder; with bare-variable arguments the same call
       names the same record, and a rebound argument is a new binding id,
       so the key changes with it. *)
    let accessor_key (base : Ast.expr) =
      match base.desc with
      | Ast.Call (fname, args) ->
          let ids = List.map (fun (a : Ast.expr) -> match a.desc with
            | Ast.Var n ->
                (match pvar_expr a n with
                 | PVar (id, _) -> Some (Printf.sprintf "%s#%d" n id)
                 | PField _ -> None)
            | _ -> None) args in
          if List.for_all Option.is_some ids then
            Some (fname ^ "(" ^ String.concat "," (List.filter_map Fun.id ids) ^ ")")
          else None
      | _ -> None
    in
    let place_fact (guard : Ast.expr) (field : Ast.expr) =
      let guard_id = match guard.desc with
        | Ast.Var g -> (match pvar_expr guard g with
            | PVar (id, _) -> Some id | PField _ -> None)
        | _ -> None
      in
      match guard_id, field.desc with
      | Some id, Ast.FieldGet (({ desc = Ast.Var c; _ } as container), f)
        when Local_bindings.id_for_expr binding_resolution container = None
             && not (Hashtbl.mem visible_bindings c) ->
          Some (PField (id, place_fact_label, c ^ "." ^ f))
      | Some id, Ast.FieldGet (base, f) ->
          Option.map (fun key -> PField (id, place_fact_label, key ^ "." ^ f))
            (accessor_key base)
      | _ -> None
    in
    let is_place_fact = function
      | PField (_, label, _) -> label = place_fact_label
      | PVar _ -> false
    in
    let forget_place_facts ?(only = fun _ -> true) moved =
      PathSet.fold (fun p acc ->
          if is_place_fact p && only p then mv_clear p acc else acc)
        (ResourceFlow.maybe_consumed moved) moved
    in
    let forget_guard_facts args moved =
      List.fold_left (fun moved (arg : Ast.expr) ->
          let rec named (a : Ast.expr) = match a.desc with
            | Ast.Var n -> Some (a, n)
            | Ast.AddrOf inner -> named inner
            | _ -> None
          in
          match named arg with
          | Some (a, n) ->
              (match pvar_expr a n with
               | PVar (id, _) ->
                   forget_place_facts
                     ~only:(function PField (i, _, _) -> i = id | PVar _ -> false)
                     moved
               | PField _ -> moved)
          | None -> moved) moved args
    in
    let require_available loc moved p =
      if is_tracked_path p && ResourceFlow.may_be_consumed p moved then
        raise (TypeError (loc, Printf.sprintf
          "%s value '%s' was already consumed" (kind_word p) (path_to_string p)))
    in
    (* GitHub issue #493; see invalidators. An invalidated handle is marked
       consumed in `moved`: branch joins then treat "invalidated on some
       path" as dead, and an assignment or a fresh `let` revives it, both
       for free. Handles are untracked, so no other rule sees the mark. *)
    let handle_kind ty = match strip_borrow ty with
      | Ast.TypeNamed kind when StringMap.mem kind invalidators -> Some kind
      | _ -> None in
    let path_handle_kind = function
      | PVar (id, name) -> handle_kind (binding_type id name)
      | PField _ -> None in
    let handle_witness : (path, path) Hashtbl.t = Hashtbl.create 8 in
    let handle_killer : (path, string * string * Ast.loc) Hashtbl.t =
      Hashtbl.create 8 in
    (* Only a binding that is never reassigned can keep a witness: the
       table is not flow-sensitive, so this is what keeps it sound. *)
    let reassigned_names =
      let names = ref StringSet.empty in
      let rec expr (e : Ast.expr) = match e.desc with
        | Ast.Assign ({ desc = Ast.Var n; _ }, rhs) ->
            names := StringSet.add n !names; expr rhs
        | Ast.Assign (a, b) | Ast.BinOp (_, a, b) | Ast.Index (a, b) ->
            expr a; expr b
        | Ast.SliceOf (a, b, c) -> expr a; expr b; expr c
        | Ast.Call (_, xs) | Ast.StructLit xs | Ast.TupleLit xs ->
            List.iter expr xs
        | Ast.VariantCtor (_, _, x) | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x
        | Ast.Cast (_, x) | Ast.FieldGet (x, _) | Ast.Unsafe x -> expr x
        | _ -> ()
      and stmts body = List.iter stmt body
      and stmt (s : Ast.stmt) = match s.desc with
        | Ast.Return (Some e) | Ast.Expr e | Ast.Yield e -> expr e
        | Ast.Let (_, _, _, Some e, _) | Ast.LetTuple (_, e) -> expr e
        | Ast.Block b | Ast.UnsafeBlock b -> stmts b
        | Ast.If (c, y, n) -> expr c; stmts y; stmts n
        | Ast.While (c, b) -> expr c; stmts b
        | Ast.For (_, _, lo, hi, b) -> expr lo; expr hi; stmts b
        | Ast.ForEach (_, c, b) -> expr c; stmts b
        | Ast.Match (e, arms) | Ast.LetMatch (_, _, _, e, arms) ->
            expr e;
            List.iter (function
              | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b
              | Ast.ArmIntLit (_, b) | Ast.ArmByteSliceLit (_, b) -> stmts b)
              arms
        | _ -> ()
      in
      stmts fdef.Ast.body;
      !names
    in
    let require_handle_live loc moved p =
      match path_handle_kind p with
      | Some kind when ResourceFlow.may_be_consumed p moved ->
          let (killer, target, at) =
            Option.value (Hashtbl.find_opt handle_killer p)
              ~default:("an earlier call", "", loc) in
          let via = match StringMap.find_opt kind invalidation_seeds with
            | Some seeds when target <> "" ->
                chain_text (call_chain target
                  (fun callee -> StringSet.mem callee seeds) (fun _ -> false))
            | _ -> "" in
          let cause = if target = "<indirect call>"
              || StringSet.mem target may_call_indirect
            then "may reach an unknown indirect call"
            else "reaches a function marked invalidates_" ^ kind in
          raise (TypeError (loc, Printf.sprintf
            "'%s' (%s) may name a destroyed object: '%s' at line %d%s \
             %s, and no live witness vouches for this handle. Re-derive it \
             after that call, or take it from a handle_of_witness accessor \
             and keep the witness live across the call"
            (path_to_string p) kind killer at.Lexing.pos_lnum via cause))
      | _ -> ()
    in
    let invalidate_handles loc name target moved =
      let kinds = StringMap.fold (fun kind reach acc ->
        if StringSet.mem target reach
           || StringSet.mem target may_call_indirect
           || target = "<indirect call>"
        then kind :: acc else acc)
        invalidators [] in
      if kinds = [] then moved
      else PathSet.fold (fun path moved -> match path with
        | PField _ -> moved
        | PVar (id, visible_name) ->
        match handle_kind (binding_type id visible_name) with
        | Some kind when List.mem kind kinds
                         && not (ResourceFlow.may_be_consumed path moved) ->
            let witnessed = match Hashtbl.find_opt handle_witness path with
              | Some w -> not (ResourceFlow.may_be_consumed w moved)
              | None -> false in
            if witnessed then moved
            else begin
              Hashtbl.replace handle_killer path (name, target, loc);
              mv_consume path moved
            end
        | _ -> moved) !active_declared moved
    in
    (* A handle a loop body invalidates is still invalidated when the next
       iteration starts and after the loop. The body is walked once more
       from that state, so a use at its top is seen. With no handle
       invalidated this costs nothing. *)
    let carry_handles moved body_moved recheck =
      let carried = PathSet.filter (fun p -> path_handle_kind p <> None)
        (PathSet.diff (ResourceFlow.maybe_consumed body_moved)
           (ResourceFlow.maybe_consumed moved)) in
      if PathSet.is_empty carried then moved
      else begin
        let moved = PathSet.fold mv_consume carried moved in
        recheck moved;
        moved
      end
    in
    let outer_consumed declared moved body_moved =
      PathSet.filter (fun p -> path_handle_kind p = None)
        (PathSet.inter declared
           (PathSet.diff (ResourceFlow.maybe_consumed body_moved)
              (ResourceFlow.maybe_consumed moved)))
    in
    (* Linear early-exit rule (OWNERSHIP_KERNEL.md 4.2): wherever control
       leaves the region that owes the obligations (return, break,
       continue), every linear PATH in scope must already be definitely
       consumed. A returned linear value is consumed by the return
       expression's own walk before this runs, so no exemption is needed.
       Deliberately conservative for break/continue: an obligation
       declared OUTSIDE the loop that would have been consumed after it is
       also rejected -- v1 does not track loop boundaries (restructure:
       consume before the loop, or avoid break). In Stage 3a this only
       ever fires for PVar paths (linear fields stay banned), but is kept
       path-generic rather than re-special-cased, so a future lift of that
       ban needs no change here. *)
    let require_no_pending_linear loc what moved declared =
      PathSet.iter (fun p ->
        if requires_all_paths p && not (PathSet.mem p exempt_params)
           && not (ResourceFlow.is_consumed_on_all_paths p moved) then
          let msg =
            if is_must_use_path p then Printf.sprintf
              "must-use value '%s' is still pending at this %s (it must be \
               handled on every path)" (path_to_string p) what
            else Printf.sprintf
              "linear value '%s' is still pending at this %s (it must be \
               consumed on every path)" (path_to_string p) what
          in
          raise (TypeError (loc, msg))
      ) declared
    in
    (* Authority-derived region values (issues #106/#128). expr_taint
       computes which owner/guard paths a slice, pointer, or address-derived
       scalar expression depends on. Casts never discard a lifetime tie:
       changing representation (including pointer -> integer) is not
       permission to outlive the authority. Arithmetic/bitwise transforms
       propagate the tie as well, which covers pointer arithmetic and an
       integer address before a later cast back. Comparisons and scalar loads
       check the source while it is live and produce ordinary copied data.
       A dereference, index, or field read whose result is itself a pointer or
       slice does propagate, because that result is another address alias. *)
    let rec ast_region_kind = function
      | ty when is_scoped_guard_type ty -> Some RegionGuard
      | Ast.TypeSlice _ -> Some RegionSlice
      | Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _ ->
          Some RegionPointer
      | Ast.TypeSingleton (t, _) | Ast.TypeBorrow t | Ast.TypeBorrowMut t
      | Ast.TypeSink t -> ast_region_kind t
      | _ -> None
    in
    let nonretaining_data_params = PathSet.filter (function
      | PVar (id, name) ->
          (match ast_region_kind (binding_type id name) with
           | Some RegionPointer | Some RegionSlice -> true | _ -> false)
      | PField _ -> false) borrowed_params in
    let rec expr_ast_type (e : Ast.expr) = match e.desc with
      | Ast.Var n ->
          let local = match pvar_expr e n with
            | PVar (id, _) -> Types.IntMap.find_opt id finfo.binding_types
            | PField _ -> None in
          (match local with
           | Some _ as ty -> ty
           | None ->
               (match StringMap.find_opt n !var_types with
                | Some _ as ty -> ty
                | None -> List.find_map (function
                    | Ast.LetDef (name, ty, _, _, _, _, _) when name = n -> ty
                    | _ -> None) prog))
      | Ast.Cast (target, _) -> Some target
      | Ast.Call (name, _) ->
          StringMap.find_opt (checked_call_target e name) call_returns
      | Ast.Unsafe x -> expr_ast_type x
      | Ast.Deref x ->
          (match Option.bind (expr_ast_type x) (fun ty -> Some (strip_borrow ty)) with
           | Some (Ast.TypePtr inner) | Some (Ast.TypeAlignedPtr (_, inner))
           | Some (Ast.TypeRef inner) | Some (Ast.TypeRefMut inner) ->
               Some inner
           | _ -> None)
      | Ast.Index (base, _) ->
          (match Option.map strip_borrow (expr_ast_type base) with
           | Some (Ast.TypePtr inner) | Some (Ast.TypeAlignedPtr (_, inner))
           | Some (Ast.TypeRef inner) | Some (Ast.TypeRefMut inner)
           | Some (Ast.TypeArray (inner, _)) | Some (Ast.TypeSlice (inner, _, _)) ->
               Some inner
           | _ -> None)
      | Ast.FieldGet (base, field) ->
          let named = Option.bind (expr_ast_type base) (fun ty ->
            match strip_borrow ty with
            | Ast.TypeNamed name -> Some name
            | Ast.TypePtr (Ast.TypeNamed name)
            | Ast.TypeRef (Ast.TypeNamed name)
            | Ast.TypeRefMut (Ast.TypeNamed name)
            | Ast.TypeAlignedPtr (_, Ast.TypeNamed name) -> Some name
            | _ -> None)
          in
          Option.bind named (fun name ->
            Option.bind (StringMap.find_opt name senv) (fun (fields, _, _) ->
              List.assoc_opt field fields))
      | _ -> None
    in
    let expr_has_region_result e =
      Option.bind (expr_ast_type e) ast_region_kind <> None
    in
    let expr_copies_region_aggregate e =
      match expr_ast_type e with
      | Some ty -> ast_region_kind ty = None && type_contains_region_alias ty
      | None -> false
    in
    let authority_argument_path (arg : Ast.expr) = match arg.desc with
      | Ast.Var name -> Some (pvar_expr arg name)
      | Ast.FieldGet (({ Ast.desc = Ast.Var base; _ } as base_expr), field) ->
          (match pvar_expr base_expr base with
           | PVar (id, _) as path when stored_owner_field_of id base field ->
               (* Moving the stored linear field consumes the whole holder. *)
               Some path
           | _ -> None)
      | _ -> None in
    let rec expr_taint taints (e : Ast.expr) = match e.desc with
      | Ast.Call (name, [source]) when Io_span.constructor name <> None ->
          base_taint taints source
      | Ast.AddrOf place ->
          let rec address_origin place = match place.Ast.desc with
            | Ast.Var name when returns_indexed_reference
                                  && StringMap.mem name !var_types ->
                PathSet.singleton (pvar_expr place name)
            | Ast.Var name ->
                let path = pvar_expr place name in
                if PathSet.mem path loan_input_paths then base_taint taints place
                else
                  let sources = TaintEnv.get name taints in
                  if StringMap.mem name !var_types then PathSet.add path sources
                  else sources
            | Ast.FieldGet (base, _) ->
                (match Option.map strip_borrow (expr_ast_type base) with
                 | Some (Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _) ->
                     expr_taint taints base
                 | _ -> address_origin base)
            | Ast.Index _ -> base_taint taints place
            | Ast.Deref pointer -> expr_taint taints pointer
            | Ast.Unsafe inner -> address_origin inner
            | _ -> PathSet.empty in
          let origins = address_origin place in
          if returns_indexed_reference then local_slice_origins origins
          else if has_loan_origin origins
             || PathSet.exists (fun origin ->
                  PathSet.mem (loan_authority origin) nonretaining_data_params) origins
          then origins
          else PathSet.map (function
            | PVar (id, name) | PField (id, name, _) ->
                PField (id, name, "%legacy_address")) origins
      | Ast.Var n ->
          (match expr_ast_type e with
           | Some (Ast.TypeArray _) -> PathSet.empty
           | _ -> TaintEnv.get n taints)
      | Ast.SliceOf (base, _, _) ->
          (* A subslice needs the SAME `Cast(TypeSlice, Var n)` treatment
             below when base is a bare Var (a subslice IS a slice view of
             the array), NOT the ordinary Var case above -- that case's
             TypeArray exclusion exists for plain array reads elsewhere
             and would wrongly hide a stack-array's own taint here
             (GitHub issue #217; confirmed by test: "region slice: a
             stack-array subslice cannot be returned" regressed without
             this special case). base_taint captures exactly this. *)
          local_slice_origins (base_taint taints base)
      | Ast.Cast (Ast.TypeSlice _, base) ->
          local_slice_origins (base_taint taints base)
      | Ast.Cast (_, x) | Ast.Bnot x | Ast.Unsafe x -> expr_taint taints x
      | Ast.StructLit values ->
          let paths = List.fold_left (fun paths value ->
            PathSet.union paths (expr_taint taints value)) PathSet.empty values in
          paths
      | Ast.VariantCtor (_, _, payload) -> expr_taint taints payload
      | Ast.FieldGet (base, _) when expr_copies_region_aggregate e ->
          (* Copy aliases from the value, not the storage of its wrapper.
             Keep every dependency, including callee-local array storage. *)
          expr_taint taints base
      | Ast.FieldGet (base, _) when
          (match expr_ast_type e with Some (Ast.TypeArray _) -> true | _ -> false) ->
          base_taint taints base
      | Ast.Deref x | Ast.FieldGet (x, _) when expr_has_region_result e ->
          expr_taint taints x
      | Ast.Index (base, _) when expr_has_region_result e ->
          base_taint taints base  (* issue #217: same reasoning as SliceOf's case above *)
      | Ast.BinOp ((Ast.Add | Ast.Sub | Ast.Mul | Ast.Div | Ast.Mod
                   | Ast.Bor | Ast.Bxor | Ast.Band | Ast.Shr | Ast.Shl),
                   left, right) ->
          PathSet.union (expr_taint taints left) (expr_taint taints right)
      | Ast.Call ("dma_cpu_slice",
                  [{ Ast.desc = Ast.Var owner; _ }; _]) ->
          PathSet.singleton (pvar owner)
      (* #131 place rule: a token borrowed in place lives in its holder's
         field, so the derived memory dies with the holder or with a take
         of that field. *)
      | Ast.Call ("dma_cpu_slice",
                  [{ Ast.desc = Ast.FieldGet (({ Ast.desc = Ast.Var holder; _ } as base), fld); _ }; _]) ->
          (match pvar_expr base holder with
           | PVar (id, _) as hp -> PathSet.of_list [hp; PField (id, holder, fld)]
           | hp -> PathSet.singleton hp)
      (* GitHub issue #623: a span is usable only while its device token
         is live, so it carries that token's taint. *)
      | Ast.Call ("dma_device_span",
                  ({ Ast.desc = Ast.Var owner; _ } :: _)) ->
          PathSet.singleton (pvar owner)
      (* GitHub issue #720 option a: a device protocol's span is tied to
         the borrowed device-state owner it came from. *)
      | Ast.Call (name, (owner :: _))
        when Device_protocol_registry.is_span_function name ->
          (match authority_argument_path owner with
           | Some path -> PathSet.singleton path
           | None -> raise (TypeError (owner.loc, Printf.sprintf
               "%s needs its device-state owner as a tracked binding" name)))
      | Ast.Call (name, args) ->
          let target = Option.value
            (StringMap.find_opt (loc_key e.loc) !resolved_call_targets)
            ~default:name in
          (match StringMap.find_opt target checked_loans with
           | Some (_, indices) when not (StringMap.mem target region_return_info) ->
               List.fold_left (fun paths i ->
                 let arg = List.nth args i in
                 let sources = match authority_argument_path arg with
                   | Some path when is_tracked_path path ->
                       PathSet.singleton (loan_origin path)
                   | _ -> checked_result_origins (expr_taint taints arg) in
                 PathSet.union paths sources) PathSet.empty indices
           | Some _ | None ->
          match StringMap.find_opt target region_return_info with
           | Some (indices, kind) ->
               List.fold_left (fun paths i ->
                 match List.nth_opt args i with
                 | Some arg ->
                     (match authority_argument_path arg with
                      | Some (PVar _ as path) -> PathSet.add path paths
                      | _ when kind = RegionGuard ->
                          raise (TypeError (arg.loc,
                            "authority-derived guard returns require a directly tracked authority binding"))
                      | Some path -> PathSet.add path paths
                      | None -> paths)
                 | None -> paths)
                 PathSet.empty indices
           | None when target = "min" || target = "max" ->
               List.fold_left (fun paths arg ->
                 PathSet.union paths (expr_taint taints arg))
                 PathSet.empty args
           | None -> PathSet.empty)
      | _ -> PathSet.empty
    (* Array-to-slice conversion and slicing borrow a place, rather than
       copying its value. Walk field/index/dereference places back to their
       authority; ordinary scalar or whole-array reads keep value semantics. *)
    and base_taint taints (base : Ast.expr) =
      match base.desc with
      | Ast.Var n ->
          let inherited = TaintEnv.get n taints in
          (* A by-value record, including a parameter, is callee-owned
             storage. Borrowing an inline array field must retain that
             place even though reading the record by value is a copy. *)
          let ty = match pvar_expr base n with
            | PVar (id, _) -> Types.IntMap.find_opt id finfo.binding_types
            | PField _ -> None in
          let ty = match ty with Some _ -> ty | None -> StringMap.find_opt n !var_types in
          let place = pvar_expr base n in
          let own_storage = match place with
            | PVar (id, name) when PathSet.mem place loan_input_paths ->
                PField (id, name, "%argument_storage")
            | _ -> place in
          (match ty with
           | Some (Ast.TypeArray _) when PathSet.mem place loan_input_paths ->
               PathSet.add own_storage inherited
           | Some (Ast.TypeNamed name) when StringMap.mem name senv ->
               PathSet.add own_storage inherited
           | Some (Ast.TypeIndexed (name, _))
             when PathSet.mem place loan_input_paths && StringMap.mem name senv ->
               PathSet.add own_storage inherited
           | Some ty ->
               (match strip_borrow ty with
                | Ast.TypeNamed name when StringMap.mem name senv ->
                    PathSet.add place inherited
                | _ -> inherited)
           | None -> inherited)
      | Ast.Index (parent, index) ->
          PathSet.union (owned_index_origin index) (base_taint taints parent)
      | Ast.FieldGet (parent, _) | Ast.Deref parent ->
          if expr_has_region_result base then
            let paths = expr_taint taints base in
            if not (PathSet.is_empty paths) then paths else base_taint taints parent
          else base_taint taints parent
      | Ast.Unsafe inner -> base_taint taints inner
      | _ -> expr_taint taints base
    in
    let accepts_region_borrow = function
      | Some (Ast.TypeBorrow (Ast.TypeNamed name))
        when name = Dma_fixed_registry.span_type || Io_span.is_type name -> true
      | Some (Ast.TypeBorrow inner) -> ast_region_kind inner <> None
      | Some (Ast.TypeBorrowMut inner) | Some (Ast.TypeSink inner) ->
          is_scoped_guard_type inner
      | _ -> false
    in
    let rec expr_region_kind (e : Ast.expr) = match e.desc with
      | Ast.Call (name, [_]) when Io_span.constructor name <> None -> Some RegionGuard
      | Ast.Var n -> Option.bind (StringMap.find_opt n !var_types) ast_region_kind
      | Ast.SliceOf _ -> Some RegionSlice
      | Ast.Unsafe x -> expr_region_kind x
      | Ast.Cast (target, _) -> ast_region_kind target
      | Ast.Deref _ | Ast.Index _ | Ast.FieldGet _ ->
          Option.bind (expr_ast_type e) ast_region_kind
      | Ast.Call ("dma_cpu_slice", _) -> Some RegionSlice
      | Ast.Call (name, _) ->
          let target = Option.value
            (StringMap.find_opt (loc_key e.loc) !resolved_call_targets)
            ~default:name in
          Option.map snd (StringMap.find_opt target region_return_info)
      | _ -> None
    in
    (* The name a taint diagnostic should blame for an escaping expression. *)
    let rec taint_source_name (e : Ast.expr) = match e.desc with
      | Ast.Var n -> n
      | Ast.SliceOf (base, _, _) -> taint_source_name base
      | Ast.Cast (_, x) | Ast.Bnot x | Ast.Unsafe x -> taint_source_name x
      | Ast.Call (name, _) -> Printf.sprintf "result of '%s'" name
      | _ -> "<value>"
    in
    let require_no_region_aggregate_load ?(projection = false) loc e taint =
      let taint = active_origins taint in
      if expr_copies_region_aggregate e && not (PathSet.is_empty taint)
         && not (projection && loan_only taint) then
        raise (TypeError (loc,
          "an aggregate containing a pointer or slice cannot be copied from \
           authority-derived storage; aggregate region tracking is not \
           implemented, so project a scalar or direct pointer/slice value"))
    in
    (* Region taint is deliberately keyed by directly tracked local names;
       it has no component/case shape for runtime aggregates. Silently
       accepting a tied slice/pointer inside a tuple, variant payload, or
       struct literal would therefore lose the tie on extraction. Until a
       real API requires aggregate region polymorphism, reject that storage
       rather than pretending the lifetime survived. Search nested aggregate
       literals too so wrapping a tuple in a struct (or vice versa) cannot
       bypass the boundary. *)
    let rec first_tainted_aggregate_value taints (e : Ast.expr) =
      if not (PathSet.is_empty (active_origins (expr_taint taints e))) then Some e
      else match e.desc with
        | Ast.TupleLit xs | Ast.StructLit xs ->
            List.find_map (first_tainted_aggregate_value taints) xs
        | Ast.VariantCtor (_, _, payload) ->
            first_tainted_aggregate_value taints payload
        | Ast.Unsafe x -> first_tainted_aggregate_value taints x
        | _ -> None
    in
    let rec supported_aggregate_source taints (e : Ast.expr) =
      if not (has_loan_origin (expr_taint taints e)) then true
      else match e.desc with
        | Ast.StructLit values ->
            List.for_all (supported_aggregate_source taints) values
        | Ast.VariantCtor (_, _, payload) | Ast.Unsafe payload ->
            supported_aggregate_source taints payload
        | Ast.SliceOf _ -> true
        | _ ->
            Option.fold ~none:false ~some:(fun ty ->
              type_contains_region_alias ty || ast_region_kind ty <> None)
              (expr_ast_type e) in
    let require_no_taint_aggregate loc taints aggregate values =
      let forbidden value =
        match first_tainted_aggregate_value taints value with
        | Some e when aggregate <> "tuple" &&
            loan_only (expr_taint taints e)
            && supported_aggregate_source taints e -> None
        | other -> other in
      match List.find_map forbidden values with
      | None -> ()
      | Some source ->
          let source_taint = expr_taint taints source in
          let stack_derived = PathSet.exists is_stack_origin source_taint in
          let value_kind = Option.value
            (Option.map region_kind_word (expr_region_kind source))
            ~default:"value" in
          let derived_kind =
            if stack_derived && value_kind = "slice" then "stack-derived slice"
            else if stack_derived && value_kind = "pointer" then "stack-derived pointer"
            else if stack_derived then "stack-derived value"
            else if value_kind = "slice" then "owner-derived slice"
            else if value_kind = "pointer" then "authority-derived pointer"
            else "authority-derived value"
          in
          raise (TypeError (loc, Printf.sprintf
            "%s '%s' cannot be stored in a %s; aggregate region tracking \
             is not implemented, so keep the derived value in a directly \
             tracked local binding"
            derived_kind (taint_source_name source) aggregate))
    in
    (* Lazy kill: a tainted name is rejected at USE time once any of its
       owner paths may have been consumed. Checking against maybe_consumed
       (union at branch joins) gives the same conservative "possibly
       consumed" treatment affine double-use already has. *)
    let transferable_contract_wrapper path =
      PathSet.mem path loan_input_paths && match path with
      | PVar (id, name) ->
          (match strip_borrow (binding_type id name) with
           | Ast.TypeVariant _ -> true
           | Ast.TypeNamed variant | Ast.TypeIndexed (variant, _) ->
               Hashtbl.mem variant_defs variant
           | _ -> false)
      | PField _ -> false in
    let require_origins_live loc moved name origins =
      PathSet.iter (fun origin ->
        let p = loan_authority origin in
        (* A contract input names the caller's referent lifetime, not the
           callee's by-value wrapper. Matching that wrapper transfers its
           payload without ending the abstract input lifetime. *)
        if ResourceFlow.may_be_consumed p moved
           && not (transferable_contract_wrapper p) then
          let value_kind = Option.value
            (Option.map region_kind_word
               (Option.bind (StringMap.find_opt name !var_types) ast_region_kind))
            ~default:"value" in
          raise (TypeError (loc, Printf.sprintf
            "%s '%s' is derived from %s value '%s' and cannot be used \
             after '%s' is consumed"
            value_kind name (kind_word p) (path_to_string p)
            (path_to_string p))))
        origins
    in
    let require_region_live loc taints moved name =
      require_origins_live loc moved name
        (active_origins (TaintEnv.get name taints))
    in
    (* A taint names its authority by the current surface place key. Reusing
       that key for a new owner/guard would otherwise make an old derived
       value appear authorized by the new value and revive it after the old
       authority was consumed. Reject that key reuse while a dependent
       binding is still in scope. Reassigning the dependent to an unrelated
       value clears its taint, and leaving its scope removes it from
       [declared], so both intentional lifetime endings remain available. *)
    let require_no_live_guard_loans loc declared taints moved authority =
      List.iter (fun dependent ->
        let loan = pvar dependent in
        let id = match loan with PVar (id, _) | PField (id, _, _) -> id in
        if loan <> authority && PathSet.mem loan declared
           && is_scoped_guard_type (binding_type id dependent)
           && not (ResourceFlow.is_consumed_on_all_paths loan moved) then
          raise (TypeError (loc, Printf.sprintf
            "cannot end authority '%s' while derived guard '%s' is live"
            (path_to_string authority) dependent)))
        (TaintEnv.dependents authority taints)
    in
    let inferred_referent path =
      fdef.borrow_contract = None && PathSet.mem path loan_input_paths
      && not (is_tracked_path (loan_authority path)) in
    let require_no_loan_shadow loc taints name =
      if Hashtbl.mem visible_bindings name
         && has_loan_origin (TaintEnv.get name taints)
         && not (inferred_referent (pvar name)) then
        raise (TypeError (loc, "provenance loan cannot be shadowed")) in
    let require_no_authority_rebind loc declared taints name =
      if StringMap.mem name scoped_callbacks then
        raise (TypeError (loc, "cannot rebind a scoped callback parameter"));
      let current = pvar name in
      (match current with
       | PVar (id, _) when PathSet.mem current declared
           && is_scoped_guard_type (binding_type id name)
           && not (PathSet.is_empty (TaintEnv.get name taints)) ->
           raise (TypeError (loc, Printf.sprintf
             "cannot rebind derived guard '%s' while its lifetime loan remains in scope" name))
       | _ -> ());
      let live_dependent =
        List.find_opt (fun dependent ->
          PathSet.mem (pvar dependent) declared)
          (if inferred_referent (pvar name) then []
           else TaintEnv.dependents (pvar name) taints)
      in
      match live_dependent with
      | Some dependent ->
          raise (TypeError (loc, Printf.sprintf
            "cannot rebind authority '%s' while derived value '%s' still \
             depends on its current lifetime"
            name dependent))
      | None -> ()
    in
    (* Region-bound values cannot escape unless the current signature performs
       the narrow indexed-owner handoff described above. *)
    let require_no_taint_escape loc taints escape (e : Ast.expr) =
      let origins = expr_taint taints e in
      let result_type = (StringMap.find (overload_key fdef.name fdef.params) functions).ret_type in
      let data_result = match strip_borrow result_type with
        | Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _
        | Ast.TypeSingleton ((Ast.TypePtr _ | Ast.TypeAlignedPtr _
                            | Ast.TypeRef _ | Ast.TypeRefMut _), _) -> false
        | ty -> type_contains_region_alias ty in
      let origins = if escape = `Return && (loan_inputs <> [] || data_result)
        then checked_result_origins origins else origins in
      let t = active_origins origins in
      let transferred = match escape, loan_transfer_source with
        | `Return, Some source ->
            if not (PathSet.equal t (PathSet.singleton source)) then
              raise (TypeError (loc,
                "loan_transfer must return a pointer derived only from its source authority"));
            true
        | _ -> false in
      (* #131 place rule: a field of a borrowed authority holder is that
         holder's authority -- a borrow cannot take the field out. *)
      let t_holders = PathSet.map (function
        | PField (id, holder, _)
          when PathSet.mem (PVar (id, holder)) borrowed_region_return_authorities ->
            PVar (id, holder)
        | p -> p) t in
      let borrowed_return = escape = `Return
        && not (PathSet.is_empty t_holders)
        && PathSet.subset t_holders
             (PathSet.union loan_output_paths borrowed_region_return_authorities)
        && (not (has_loan_origin t)
            || Option.fold ~none:false ~some:(fun ty ->
                 type_contains_region_alias ty
                 || ast_region_kind ty <> None) fdef.ret_type) in
      if not transferred && not borrowed_return && not (PathSet.is_empty t)
         && not (PathSet.subset t handoff_authorities) then
        let owner = path_to_string (PathSet.choose t) in
        let stack_derived = PathSet.exists is_stack_origin t in
        let value_kind = Option.value
          (Option.map region_kind_word (expr_region_kind e)) ~default:"value" in
        let derived_kind =
          if stack_derived && value_kind = "slice" then "stack-derived slice"
          else if stack_derived && value_kind = "pointer" then "stack-derived pointer"
          else if stack_derived then "stack-derived value"
          else if value_kind = "slice" then "owner-derived slice"
          else if value_kind = "pointer" then "authority-derived pointer"
          else "authority-derived value"
        in
        let authority_kind =
          if stack_derived then "stack local"
          else if value_kind = "slice" then "owner" else "authority"
        in
        let msg = match escape with
          | `Return -> Printf.sprintf
              "%s '%s' cannot be returned from this \
               function (it is tied to %s '%s')"
              derived_kind (taint_source_name e) authority_kind owner
          | `Store -> Printf.sprintf
              "%s '%s' cannot be stored into a global, \
               struct field, array element, or through a pointer (it is \
               tied to %s '%s')"
              derived_kind (taint_source_name e) authority_kind owner
        in
        raise (TypeError (loc, msg))
    in
    (* Taking the address of a tainted local would move the lifetime-bearing
       value behind an untracked pointer-to-slot. Reject that laundering path
       rather than tainting every dereference result: reading through a tied
       pointer may legitimately produce ordinary copied scalar data. *)
    let require_no_taint_address loc taints (e : Ast.expr) =
      if not (PathSet.is_empty (active_origins (expr_taint taints e))) then
        let value_kind = Option.value
          (Option.map region_kind_word (expr_region_kind e)) ~default:"value" in
        let derived_kind =
          if value_kind = "slice" then "owner-derived slice"
          else if value_kind = "pointer" then "authority-derived pointer"
          else "authority-derived value"
        in
        raise (TypeError (loc, Printf.sprintf
          "cannot take the address of %s '%s'; indirect local region tracking \
           is not implemented, so keep the derived value in a directly \
           tracked local binding"
          derived_kind (taint_source_name e)))
    in
    (* Earlier call arguments remain live temporaries while later arguments
       execute. Keep their authority paths across recursive argument checking;
       a nested destructive call must not overlook these unnamed loans. *)
    let pending_guard_arguments = ref [] in
    let pending_region_arguments = ref [] in
    let pending_witness_arguments = ref [] in
    let rec alias_free_slice (e : Ast.expr) =
      match e.desc with
      | Ast.SliceOf (base, _, _) -> alias_free_slice base
      | Ast.Unsafe inner -> alias_free_slice inner
      | _ ->
          (match Option.map strip_borrow (expr_ast_type e) with
           | Some (Ast.TypeSlice (inner, _, _) | Ast.TypeArray (inner, _)) ->
               not (type_contains_region_alias inner)
           | _ -> false) in
    let loan_builtin taints name args =
      match name, args with
      | "slice_copy", [_; source] -> alias_free_slice source
      | _ when Atomic_spec.is_cell_op name ->
          List.for_all (fun (index, arg) -> index = 0 ||
            PathSet.is_empty (active_origins (expr_taint taints arg)))
            (List.mapi (fun index arg -> index, arg) args)
      | _ -> List.mem name ["slice_eq"; "zero_fill"; "min"; "max"] in
    let loan_borrow = function
      | Some (Ast.TypeBorrow (Ast.TypeSlice (inner, _, _)
                | Ast.TypePtr inner | Ast.TypeAlignedPtr (_, inner)
                | Ast.TypeRef inner | Ast.TypeRefMut inner)) ->
          not (type_contains_region_alias inner)
      | _ -> false in
    let rec check_expr ?(as_place = false) ?(call_borrow = false)
        taints moved consume (e : Ast.expr) =
      (match e.desc with
       | Ast.Call (name, args) ->
           let target = checked_call_target e name in
           if (Atomic_spec.is_cell_op target || Atomic_spec.is_intrinsic target)
              && List.exists (fun (index, arg) -> index > 0 &&
                   not (PathSet.is_empty (active_origins (expr_taint taints arg))))
                   (List.mapi (fun index arg -> index, arg) args) then
             raise (TypeError (e.loc,
               "atomic scalar operands cannot retain borrowed address provenance"));
           if List.exists (fun arg -> has_loan_origin (expr_taint taints arg)) args
              && (opaque_indirect_call e ||
                  (not (StringSet.mem target checked_loan_bodies)
                   && not (loan_builtin taints target args))) then
             raise (TypeError (e.loc,
               "provenance loan cannot be passed to an opaque or indirect call"))
       | _ -> ());
      match e.desc with
      | Ast.ViewLit (name, _) ->
          if Hashtbl.find_opt view_kinds name = Some Ast.KindLinear
             && not consume then
            raise (TypeError (e.loc, Printf.sprintf
              "linear erased view '%s' must be moved into an owning binding or consumer"
              name));
          moved
      | Ast.Var name ->
          if StringMap.mem name scoped_callbacks then
            raise (TypeError (e.loc,
              "a scoped callback may only be invoked directly; it cannot be aliased, returned, stored or captured"));
          let p = pvar_expr e name in
          (* #131 place rule: a holder with an empty place cannot be used
             whole (passed, returned, borrowed) until it is refilled. *)
          (match p with
           | PVar (id, _) ->
               List.iter (fun f ->
                 if ResourceFlow.may_be_consumed (PField (id, name, f)) moved
                    && not (ResourceFlow.is_consumed_on_all_paths p moved) then
                   raise (TypeError (e.loc, Printf.sprintf
                     "'%s.%s' was taken out with field_take; put it back with \
                      field_put before using '%s' whole" name f name)))
                 (stored_fields_of id name)
           | PField _ -> ());
          require_available e.loc moved p;
          require_handle_live e.loc moved p;
          require_region_live e.loc taints moved name;
          if consume && is_tracked_path p then
            require_no_live_guard_loans e.loc !active_declared taints moved p;
          if consume && PathSet.mem p borrowed_params then
            raise (TypeError (e.loc, Printf.sprintf
              "cannot move borrowed value '%s'; borrow permits non-consuming access only"
              name));
          if consume && is_tracked_path p then begin
            if List.exists (fun sources ->
                 PathSet.exists (fun origin -> loan_authority origin = p) sources)
                 !pending_guard_arguments then
              raise (TypeError (e.loc,
                "cannot consume an authority while its derived guard is another argument of the same call"));
            if List.exists (fun (_, paths) ->
                 has_loan_origin paths &&
                 PathSet.exists (fun origin -> loan_authority origin = p) paths)
                 !pending_region_arguments then
              raise (TypeError (e.loc,
                "cannot consume a provenance loan owner during argument evaluation"));
            mv_consume p moved
          end else moved
      | Ast.FieldGet (base_expr, fname) ->
          if not as_place then
            require_no_region_aggregate_load ~projection:true e.loc e
              (expr_taint taints base_expr);
          (match base_expr.desc with
           | Ast.Var base_name when
               (match pvar_expr base_expr base_name with
                | PVar (id, _) -> stored_owner_field_of id base_name fname
                | PField _ -> false) ->
               (* GitHub issue #131: a stored owner field. Moving it out
                  consumes the whole struct, so it moves once and the
                  struct is not used after; through a borrow it is only
                  borrowed. *)
               let p = pvar_expr base_expr base_name in
               require_available e.loc moved p;
               (match p with
                | PVar (id, _) ->
                    if ResourceFlow.may_be_consumed (PField (id, base_name, fname)) moved then
                      raise (TypeError (e.loc, Printf.sprintf
                        "'%s.%s' was taken out with field_take and is empty"
                        base_name fname))
                | PField _ -> ());
               if consume then begin
                 if PathSet.mem p borrowed_params then
                   raise (TypeError (e.loc, Printf.sprintf
                     "cannot move '%s.%s' out of a borrowed '%s'; it can only \
                      be borrowed" base_name fname base_name));
                 (match p with
                  | PVar (id, _) when List.length (stored_fields_of id base_name) > 1 ->
                      raise (TypeError (e.loc, Printf.sprintf
                        "'%s' holds several stored fields; moving '%s.%s' out \
                         would drop the others: use field_take for each"
                        base_name base_name fname))
                  | _ -> ());
                 mv_consume p moved
               end else moved
           | (Ast.Var base_name as base_desc) when is_tracked_path (pfield base_name fname) ->
               let _ = base_desc in
               let p = pfield base_name fname in
               require_available e.loc moved p;
               if consume then mv_consume p moved else moved
           (* #1651: in `p.a.b` the inner `p.a` is a place on the way to
              the projected field, not a copy; the outer read is checked
              above for what it actually copies. *)
           | Ast.FieldGet _ -> check_expr ~as_place:true taints moved false base_expr
           | _ -> check_expr ~as_place taints moved false base_expr)
      | Ast.Call (("dma_begin_rx" | "dma_finish_owned_rx"
                  | "dma_begin_tx" | "dma_finish_owned_tx") as operation,
                  [owner; _]) ->
          if not consume then
            raise (TypeError (e.loc, Printf.sprintf
              "linear result of '%s' must be moved into an owning binding, returned, or matched"
              operation));
          check_expr taints moved true owner
      (* GitHub issue #299: the write token's obligation, in the pass that
         tracks obligations. publish_begin mints a linear value and the two
         terminators consume it, but neither is a declared function, so the
         call_params/call_returns tables below know nothing about them --
         the same reason the place exchange is special-cased right here.

         What this buys is the half of the protocol a type alone cannot
         state: a record whose payload has been written but whose commit
         has not is a live obligation, so every path out of the function
         has to either publish it or abandon it. Forgetting is a compile
         error rather than a slot that reads as torn forever. *)
      | Ast.Call (("publish_commit" | "publish_abandon"), (token :: rest)) ->
          let moved = check_expr taints moved true token in
          List.fold_left (fun m a -> check_expr taints m false a) moved rest
      | Ast.Call ("field_take",
                  [{ desc = Ast.FieldGet (({ desc = Ast.Var holder; _ } as base), fld); _ }]) ->
          let hp = pvar_expr base holder in
          if not consume then
            raise (TypeError (e.loc,
              "the value field_take moves out must be moved into a binding, \
               returned, or passed on"));
          require_available e.loc moved hp;
          if PathSet.mem hp borrowed_params then
            raise (TypeError (e.loc, Printf.sprintf
              "cannot take '%s.%s' out of a borrowed '%s'; it can only be borrowed"
              holder fld holder));
          (match hp with
           | PVar (id, _) ->
               let fp = PField (id, holder, fld) in
               if ResourceFlow.may_be_consumed fp moved then
                 raise (TypeError (e.loc, Printf.sprintf
                   "'%s.%s' was already taken out" holder fld));
               let moved = mv_consume fp moved in
               (* Every place empty: the holder has nothing left to keep,
                  and is discharged. field_put revives it. *)
               if List.for_all (fun f ->
                    ResourceFlow.is_consumed_on_all_paths (PField (id, holder, f)) moved)
                    (stored_fields_of id holder)
               then mv_consume hp moved else moved
           | PField _ -> moved)
      | Ast.Call ("field_put",
                  [{ desc = Ast.FieldGet (({ desc = Ast.Var holder; _ } as base), fld); _ };
                   value]) ->
          let hp = pvar_expr base holder in
          (match hp with
           | PVar (id, _) ->
               let fp = PField (id, holder, fld) in
               if not (ResourceFlow.is_consumed_on_all_paths fp moved) then
                 raise (TypeError (e.loc, Printf.sprintf
                   "field_put into '%s.%s', which may still hold its value: \
                    take it out first" holder fld));
               let moved = check_expr taints moved true value in
               mv_clear hp (mv_clear fp moved)
           | PField _ -> check_expr taints moved true value)
      | Ast.Call (name, [source]) when Io_span.constructor name <> None ->
          if not consume then raise (TypeError (e.loc,
            "an I/O span must be bound and ended, not discarded"));
          check_expr taints moved false source
      | Ast.Call ("io_span_end", [span]) -> check_expr taints moved true span
      | Ast.Call (("io_readv" | "io_writev" | "io_span_length"), args) ->
          if List.exists (fun (arg : Ast.expr) -> match arg.desc with Ast.Var _ | Ast.IntLit _ -> false | _ -> true) args then
            raise (TypeError (e.loc, "I/O submission and span access require named arguments"));
          List.fold_left (fun state arg -> check_expr taints state false arg) moved args
      | Ast.Call ("publish_begin", args) ->
          if not consume then
            raise (TypeError (e.loc,
              "linear result of 'publish_begin' must be moved into a \
               binding: it is the record's half-written state, and \
               dropping it leaves a record that is never published and \
               never abandoned"));
          List.fold_left (fun m a -> check_expr taints m false a) moved args
      | Ast.Call (name, args)
        when not consume && is_compare_swap name ->
          (* GitHub issue #613: builtins have no call_returns entry, so the
             compiler-declared must_use CasResult is enforced here. *)
          ignore args;
          raise (TypeError (e.loc, Printf.sprintf
            "must-use result of '%s' must be handled, returned, or moved into a binding"
            name))
      | Ast.Call (("place_take" | "place_put"), _)
        when Generic_variant.place_exchange e <> None ->
          check_expr taints moved consume
            (Option.get (Generic_variant.place_exchange e))
      | Ast.Call ("place_is_full", [guard; field]) ->
          let moved = check_expr taints moved false guard in
          (match field.desc with
           | Ast.FieldGet (base, _) -> check_expr taints moved false base
           | _ -> moved)
      | Ast.Call (("%gplace_take" | "%gplace_put") as exchange,
                  [guard; field; replacement]) ->
          if not consume then
            raise (TypeError (e.loc,
              (Printf.sprintf "linear result of '%s' must be moved into an owning binding, returned, or matched"
                (if exchange = "%gplace_take" then "place_take" else "place_put"))));
          let moved = check_expr taints moved false guard in
          let moved = match field.desc with
            | Ast.FieldGet (base, _) -> check_expr taints moved false base
            | _ -> moved
          in
          let moved = check_expr taints moved true replacement in
          (match place_fact guard field with
           | Some fact when exchange = "%gplace_take" -> mv_consume fact moved
           | Some fact -> mv_clear fact moved
           | None -> moved)
      | Ast.Call (("%place_take" | "%place_put") as exchange,
                  [guard; lock; field; replacement]) ->
          if not consume then
            raise (TypeError (e.loc,
              (Printf.sprintf "linear result of '%s' must be moved into an owning binding, returned, or matched"
                (Generic_variant.surface_name exchange))));
          let moved = check_expr taints moved false guard in
          let moved = check_expr taints moved false lock in
          let moved = match field.desc with
            | Ast.FieldGet (base, _) -> check_expr taints moved false base
            | _ -> moved
          in
          let moved = check_expr taints moved true replacement in
          (match place_fact guard field with
           | Some fact when exchange = "%place_take" -> mv_consume fact moved
           | Some fact -> mv_clear fact moved
           | None -> moved)
      | Ast.Call (name, args) ->
          let moved = forget_guard_facts args moved in
          let target = checked_call_target e name in
          let return_authority_indices =
            if StringMap.mem target loan_transfers then [0; 1]
            else match StringMap.find_opt target region_return_info with
              | Some (indices, _) -> indices | None -> [] in
          List.iter (fun index -> match List.nth_opt args index with
            | Some arg ->
                let path =
                  if StringMap.mem target loan_transfers then
                    match arg.desc with
                    | Ast.Var name -> Some (pvar_expr arg name) | _ -> None
                  else authority_argument_path arg in
                if not (Option.fold ~none:false ~some:is_tracked_path path) then
                  raise (TypeError (arg.loc,
                    "authority-derived returns require directly tracked authority bindings"))
            | None -> ()) return_authority_indices;
          let rec guard_annotation ty = match strip_borrow ty with
            | Ast.TypeIndexed (guard_name, _) | Ast.TypeView (guard_name, _)
            | Ast.TypeNamed guard_name ->
                Option.map (fun annotation -> guard_name, annotation)
                  (StringMap.find_opt guard_name lock_guard_types)
            | Ast.TypeExists (_, _, body) -> guard_annotation body
            | _ -> None
          in
          (* Source-name visibility is not ownership: a shadowed outer
             guard stays live until its exact binding is consumed. *)
          let guard_bindings = List.filter_map (function
            | PVar (id, name) -> Some (name, id)
            | PField _ -> None) (PathSet.elements !active_declared) in
          let live_guards bindings = List.filter_map (fun (visible_name, id) ->
            let path = PVar (id, visible_name) in
            match guard_annotation (binding_type id visible_name) with
            | Some (guard_name, held)
              when not (ResourceFlow.is_consumed_on_all_paths path moved) ->
                Some (visible_name, id, guard_name, held,
                      not (ResourceFlow.may_be_consumed path moved))
            | _ -> None) bindings in
          if !held_guard_audit_enabled then
            record_held_guard_site {
              held_loc = e.loc; held_caller = fdef.name; held_callee = target;
              held_guards = List.map (fun (binding, id, guard_name, held, definite) ->
                { held_binding = binding; held_binding_id = id; held_type = guard_name;
                  held_rank = held.Effect_rules.rank; held_lock = held.label;
                  held_definite = definite })
                (live_guards guard_bindings) };
          (* #1350: always recorded, since the span rule rejects. *)
          begin
            let handed = List.filter_map (fun (arg : Ast.expr) ->
              match arg.desc with Ast.Var n -> Some n | _ -> None) args in
            List.iter (fun (visible_name, id) ->
              let path = PVar (id, visible_name) in
              if carries_span_token (binding_type id visible_name)
                 && not (List.mem visible_name handed)
                 && not (ResourceFlow.is_consumed_on_all_paths path moved) then
                span_call_table := (e.loc, Ast.source_file_of_loc e.loc, e.loc.Lexing.pos_lnum,
                                    fdef.name, target, visible_name,
                                    not (ResourceFlow.may_be_consumed path moved), name)
                                   :: !span_call_table) guard_bindings
          end;
          (match StringMap.find_opt target !lock_acquire_summaries with
           | None -> ()
           | Some acquired ->
               List.iter (fun (_, _, _, held, _) ->
                 if acquired.Effect_rules.rank < held.Effect_rules.rank then
                     raise (TypeError (e.loc, Printf.sprintf
                       "lock order violation: cannot acquire '%s' (rank %d) while holding '%s' (rank %d)"
                       acquired.label acquired.rank held.label held.rank)))
                 (live_guards guard_bindings));
          (match StringMap.find_opt target single_instance_reach with
           | None -> ()
           | Some labels ->
               List.iter (fun (visible_name, _, _, held, _) ->
                 if StringSet.mem held.Effect_rules.label labels then
                   raise (TypeError (e.loc, Printf.sprintf
                     "lock order violation: '%s' re-acquires single-instance lock '%s' while '%s' holds it"
                     target held.label visible_name)))
                 (live_guards guard_bindings));
          (* GitHub issue #714: both rules above summarise what a callee
             acquires through resolved direct calls, so a call through a
             function pointer -- here, or anywhere the callee can reach --
             is invisible to them. Treat it conservatively, as the
             IRQ-restore rule does: no such call while a guard is live. *)
          (if opaque_indirect_call e
              || StringSet.mem target may_call_indirect then
             match live_guards guard_bindings with
             | (visible_name, _, _, held, _) :: _ ->
                 let what =
                   if opaque_indirect_call e
                   then "a call through a function pointer"
                   else Printf.sprintf "'%s', which may reach a call through a \
                                        function pointer%s" target
                       (chain_text (call_chain target
                          (fun callee -> callee = "<indirect call>")
                          (fun _ -> false))) in
                 raise (TypeError (e.loc, Printf.sprintf
                   "lock order violation: %s while '%s' holds lock '%s'; \
                    the lock-order and single-instance checks cannot see \
                    what it acquires. Release the guard first, or call the \
                    target directly"
                   what visible_name held.Effect_rules.label))
             | [] -> ());
          (* GitHub issue #638 stage 4; see interrupt_fns. *)
          if StringSet.mem target interrupt_fns
             && not (has_annotation fdef.Ast.effects "interrupt"
                     || has_annotation fdef.Ast.effects "exception"
                     || has_annotation fdef.Ast.effects "nmi") then begin
            let masked_by = List.find_opt (fun (visible_name, id) ->
              let rec irq_guard ty = match strip_borrow ty with
                | Ast.TypeIndexed (guard_name, _) | Ast.TypeView (guard_name, _)
                | Ast.TypeNamed guard_name -> StringMap.mem guard_name irq_guard_types
                | Ast.TypeExists (_, _, body) -> irq_guard body
                | _ -> false in
              irq_guard (binding_type id visible_name)
              && not (ResourceFlow.is_consumed_on_all_paths
                        (PVar (id, visible_name)) moved)) guard_bindings in
            if masked_by = None then
              raise (TypeError (e.loc, Printf.sprintf
                "'%s' is an interrupt function, which runs with IRQs masked, \
                 but function '%s' declares neither interrupt nor exception \
                 and holds no irq_masking_guard guard here; call it only \
                 from a masked context (#638)"
                name fdef.Ast.name))
          end;
          (* GitHub issue #528; see irq_restorers. A guard passed to this
             call is being handed over -- released, usually -- rather than
             held across it. *)
          if target = Instr_spec.irq_unmask || StringSet.mem target irq_restorers
             || (StringSet.mem target may_call_indirect
                 && not (StringSet.mem target irq_restore_discharged))
             || opaque_indirect_call e
          then begin
            let passed = List.fold_left (fun paths (a : Ast.expr) -> match a.desc with
              | Ast.Var v -> PathSet.add (pvar_expr a v) paths
              | _ -> paths) PathSet.empty args in
            List.iter (fun (visible_name, id) ->
              let rec irq_guard ty = match strip_borrow ty with
                | Ast.TypeIndexed (guard_name, _) | Ast.TypeView (guard_name, _)
                | Ast.TypeNamed guard_name ->
                    if StringMap.mem guard_name irq_guard_types
                    then Some guard_name else None
                | Ast.TypeExists (_, _, body) -> irq_guard body
                | _ -> None
              in
              let path = PVar (id, visible_name) in
              match irq_guard (binding_type id visible_name) with
              | Some guard_name
                when not (PathSet.mem path passed)
                     && not (ResourceFlow.is_consumed_on_all_paths path moved) ->
                  let cause = if StringSet.mem target may_call_indirect
                      || opaque_indirect_call e
                    then " may reach an unknown indirect call"
                    else " reaches msr_daifclr_irq" ^
                      chain_text (call_chain target
                        (fun callee -> callee = Instr_spec.irq_unmask)
                        (fun callee ->
                           StringSet.mem callee irq_restore_discharged)) in
                  raise (TypeError (e.loc, Printf.sprintf
                    "cannot restore IRQs while '%s' (%s) is live: its acquire \
                     masked IRQs and it still owns the interrupt state it \
                     saved, and '%s'%s. Release the guard first, or restore \
                     through a function marked restores_saved_irq"
                    visible_name guard_name name cause))
              | _ -> ()) guard_bindings
          end;
          (* GitHub issue #809; see irq_unmasked_requirers. A lock guard
             counts as well as an IRQ-masking one: every kernel lock masks
             IRQs on acquire, and a core spinning on a lock this back-off
             holds cannot take the stop either. A guard passed
             to the call is skipped, as above: the callee holds it as a
             parameter, and its own body is checked the same way. *)
          if StringSet.mem target irq_unmasked_requirers then begin
            let passed =List.fold_left (fun paths (a : Ast.expr) -> match a.desc with
              | Ast.Var v -> PathSet.add (pvar_expr a v) paths
              | _ -> paths) PathSet.empty args in
            List.iter (fun (visible_name, id) ->
              let rec irq_guard ty = match strip_borrow ty with
                | Ast.TypeIndexed (guard_name, _) | Ast.TypeView (guard_name, _)
                | Ast.TypeNamed guard_name ->
                    if StringMap.mem guard_name irq_guard_types
                       || StringMap.mem guard_name lock_guard_types
                    then Some guard_name else None
                | Ast.TypeExists (_, _, body) -> irq_guard body
                | _ -> None
              in
              let path = PVar (id, visible_name) in
              match irq_guard (binding_type id visible_name) with
              | Some guard_name
                when not (PathSet.mem path passed)
                     && not (ResourceFlow.is_consumed_on_all_paths path moved) ->
                  raise (TypeError (e.loc, Printf.sprintf
                    "'%s' requires IRQs unmasked: it reaches a world-stop \
                     back-off%s, and '%s' (%s) is live, so IRQs are masked \
                     or a lock is held here, and two cores retrying this way \
                     time each other out forever (#809). Release the guard \
                     first"
                    name
                    (chain_text (call_chain target
                       (fun callee -> StringSet.mem callee irq_unmasked_seeds)
                       (fun _ -> false)))
                    visible_name guard_name))
              | _ -> ()) guard_bindings
          end;
          let loan_parameters =
            if opaque_indirect_call e then []
            else Option.value ~default:([], [])
              (StringMap.find_opt target checked_loans) |> fst in
          let params = match StringMap.find_opt name scoped_callbacks with
            | Some params -> params
            | None -> Option.value (StringMap.find_opt target call_params) ~default:[] in
          let rec check_args index moved args params = match args with
            | [] -> moved
            | arg :: rest ->
            let param = match params with p :: _ -> p | [] -> None in
            (match Option.bind param scoped_callback_signature with
             | None -> ()
             | Some (expected, _, _) ->
                 let callback = match (arg : Ast.expr).desc with
                   | Ast.Var _ -> StringMap.find_opt (loc_key arg.loc) !resolved_function_values
                   | _ -> None in
                 let definition = Option.bind callback (fun key -> List.find_map (function
                   | Ast.FuncDef f when overload_key f.name f.params = key -> Some f
                   | _ -> None) prog) in
                 (match definition with
                  | Some f when not (List.exists (fun word ->
                      Option.fold ~none:false ~some:(fun rule -> rule.Effect_rules.declaration_role)
                        (Effect_rules.find word)) (Option.value f.effects ~default:[])) -> ()
                  | _ -> raise (TypeError (arg.loc,
                      "scoped callbacks require an ordinary named Takibi function body")));
                 let actual = Option.bind callback (fun key -> StringMap.find_opt key call_params) in
                 let compatible expected actual = match expected, actual with
                   | Ast.TypeBorrow (Ast.TypeIndexed _), Some (Ast.TypeBorrow (Ast.TypeIndexed _)) -> true
                   | (Ast.TypeBorrow _ | Ast.TypeBorrowMut _ | Ast.TypeSink _), _ -> false
                   | _, Some (Ast.TypeBorrow _ | Ast.TypeBorrowMut _ | Ast.TypeSink _) -> false
                   | _, _ -> true in
                 (match actual with
                  | Some actual when List.length actual = List.length expected
                    && List.for_all2 compatible expected actual -> ()
                  | _ -> raise (TypeError (arg.loc,
                      "scoped callbacks require a named function with matching borrowed-owner parameters"))));
            (* GitHub issue #1651 (D64 stage 1): `&x` or `&x.f` of a local
               record that carries a borrowed slice or pointer may be lent
               to a `borrow &T` parameter of a checked Takibi body for the
               call only. The pointer cannot outlive the call (the callee's
               borrow is body-verified non-retaining), a shared `&T` admits
               no write that could replace the tied field behind the taint
               domain, and the argument keeps taint(x) plus x's storage
               among the pending region arguments, so no sibling argument
               can end those authorities while the callee runs. *)
            let shared_record_borrow =
              let rec local_place (place : Ast.expr) = match place.desc with
                | Ast.Var name -> StringMap.mem name !var_types
                | Ast.FieldGet (base, _) ->
                    (match Option.map strip_borrow (expr_ast_type base) with
                     | Some (Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _
                             | Ast.TypeRefMut _ | Ast.TypeSlice _) -> false
                     | _ -> local_place base)
                | _ -> false in
              (* D67: a variant, must_use included, is lent the same way; the
                 lend does not discharge the owner's must_use obligation. *)
              let variant_type = function
                | Ast.TypeVariant (name, [], []) | Ast.TypeNamed name ->
                    Hashtbl.mem variant_defs name
                | _ -> false in
              let lendable ty =
                if variant_type ty then
                  shared_borrow_plain_data ~top_must_use:true ty
                else shared_borrow_plain_data ty in
              match arg.desc, param with
              | Ast.AddrOf place,
                Some (Ast.TypeBorrow (Ast.TypeRef inner)) ->
                  local_place place
                  && not (opaque_indirect_call e)
                  && StringSet.mem target checked_loan_bodies
                  && (type_contains_region_alias inner || variant_type inner)
                  && lendable inner
                  && (match expr_ast_type place with
                      | Some ty -> lendable ty
                      | None -> false)
              | _ -> false in
            let arg_taint =
              let origins = expr_taint taints arg in
              if List.mem index loan_parameters
                 || ordinary_loan_parameter param
                 || (accepts_region_borrow param && loan_borrow param)
              then checked_result_origins origins
              else active_origins origins in
            require_origins_live arg.loc moved (taint_source_name arg) arg_taint;
            if not (PathSet.is_empty arg_taint)
               && not (Language_words.is_reserved_function_name target)
               && not (accepts_region_borrow param
                       && (not (has_loan_origin arg_taint)
                           || loan_borrow param))
               && not shared_record_borrow
               && not (List.mem index loan_parameters)
               && not (PathSet.subset arg_taint handoff_authorities) then begin
              let value_kind = Option.value
                (Option.map region_kind_word (expr_region_kind arg))
                ~default:"value" in
              let origin =
                if PathSet.exists is_stack_origin arg_taint
                then "stack-derived"
                else "authority-derived" in
              raise (TypeError (arg.loc, Printf.sprintf
                "%s '%s' is %s and cannot be passed to \
                 retaining parameter of '%s'; declare that pointer or slice \
                 parameter as `borrow`, or perform the retention inside an \
                 indexed-owner handoff"
                value_kind (taint_source_name arg) origin name))
            end;
            let consume_arg = match params with
              | Some ty :: _ when is_tracked_type ty ->
                  (match ty with
                   | Ast.TypeBorrow _ | Ast.TypeBorrowMut _ -> false
                   | _ -> true)
              | _ -> false
            in
            let moved = check_expr ~call_borrow:shared_record_borrow
                taints moved consume_arg arg in
            let saved_arguments = !pending_region_arguments in
            let saved_guards = !pending_guard_arguments in
            let saved_witnesses = !pending_witness_arguments in
            let argument_type = match arg.desc with
              | Ast.Var binding -> (match pvar_expr arg binding with
                  | PVar (id, _) -> Some (binding_type id binding)
                  | _ -> expr_ast_type arg)
              | Ast.Call (callee, _) ->
                  let callee = Option.value (StringMap.find_opt (loc_key arg.loc)
                    !resolved_call_targets) ~default:callee in
                  StringMap.find_opt callee call_returns
              | Ast.ViewLit (kind, indices) -> Some (Ast.TypeView (kind, indices))
              | Ast.VariantCtor (kind, _, _) -> Some (Ast.TypeVariant (kind, [], []))
              | _ -> expr_ast_type arg in
            Option.iter (fun ty ->
              pending_witness_arguments :=
                (taint_source_name arg, ty) :: saved_witnesses)
              (match argument_type with Some _ -> argument_type | None -> param);
            if not (PathSet.is_empty arg_taint) then
              pending_region_arguments :=
                (taint_source_name arg, arg_taint) :: saved_arguments;
            if expr_region_kind arg = Some RegionGuard
               && not (PathSet.is_empty arg_taint) then
              pending_guard_arguments := arg_taint :: saved_guards;
            Fun.protect
              ~finally:(fun () ->
                pending_guard_arguments := saved_guards;
                pending_region_arguments := saved_arguments;
                pending_witness_arguments := saved_witnesses)
              (fun () -> check_args (index + 1) moved rest
                (match params with _ :: ps -> ps | [] -> []))
          in
          (* A destructive call cannot overlap a lexical or argument-temporary
             loan of a possibly identical authority. Other authority kinds may
             alias even when accessors use different pointee types or casts.
             Only same-kind literal first indices establish separation. *)
          let record_kinds = StringMap.fold (fun kind reach kinds ->
            if StringSet.mem target reach || StringSet.mem target may_call_indirect
               || opaque_indirect_call e
            then StringSet.add kind kinds else kinds)
            record_mutation_reach StringSet.empty in
          StringSet.iter (fun kind ->
              let rec indexed = function
                | Ast.TypeBorrow t | Ast.TypeBorrowMut t -> indexed t
                | Ast.TypeIndexed (k, indices) when k = kind -> Some indices
                | Ast.TypeView (k, indices) when k = kind -> Some indices
                | _ -> None in
              let direct = StringMap.find_opt target record_mutators = Some kind in
              let subjects = List.filter_map (fun arg ->
                Option.bind (expr_ast_type arg) indexed) args in
              if direct && List.length subjects <> 1 then
                raise (TypeError (e.loc,
                  "record mutation requires one indexed authority argument"));
              (* A wrapper/indirect call has unknown footprint in this slice.
                 Do not infer its mutated identity from its parameter names. *)
              let subject = if direct then List.hd subjects else [] in
              let disjoint left right = match left, right with
                | Ast.StaticInt a :: _, Ast.StaticInt b :: _ -> a <> b
                | _ -> false in
              let check_loan dependent sources =
                let sources = PathSet.map loan_authority sources in
                PathSet.iter (fun source ->
                  if not (ResourceFlow.may_be_consumed source moved) then
                  let conflict = match source with
                    | PField _ -> true
                    | PVar (id, authority) ->
                        match indexed (binding_type id authority) with
                        | Some identity -> not (disjoint subject identity)
                        | None ->
                            (match strip_borrow (binding_type id authority) with
                             (* A built-in pool pin keeps its payload allocated
                                until this very authority is consumed. Other
                                record destructors cannot end that lifetime.
                                A user type with this spelling is not a pin. *)
                             | Ast.TypeIndexed (other, _)
                               when StringSet.mem other independently_pinned_records -> false
                             | Ast.TypeIndexed _ | Ast.TypeView _
                             | Ast.TypePtr _ | Ast.TypeAlignedPtr _
                             | Ast.TypeSlice _ | Ast.TypeSliceSym _ -> true
                             | _ -> false) in
                  if conflict then
                    raise (TypeError (e.loc, Printf.sprintf
                      "record mutation '%s' may invalidate live derived value '%s' from authority '%s'"
                      name dependent (path_to_string source)))) sources in
              PathSet.iter (function
                | PField _ -> ()
                | PVar (_, dependent) as path ->
                    if not (ResourceFlow.may_be_consumed path moved) then
                      check_loan dependent (TaintEnv.get dependent taints))
                !active_declared;
              List.iter (fun (dependent, sources) -> check_loan dependent sources)
                !pending_region_arguments;
              List.iter (fun arg ->
                check_loan (taint_source_name arg) (expr_taint taints arg)) args)
            record_kinds;
          let invalidation_target =
            if opaque_indirect_call e
            then "<indirect call>" else target in
          let moved = invalidate_handles e.loc name invalidation_target
            (check_args 0 moved args params) in
          StringMap.iter (fun kind targets ->
            if StringSet.mem target targets then begin
              let reject binding ty = if contains_witness kind ty then
                raise (TypeError (e.loc, Printf.sprintf
                  "witness change '%s' cannot run while '%s' contains a live %s witness"
                  name binding kind)) in
              PathSet.iter (function
                | PVar (id, binding) as path
                  when not (ResourceFlow.is_consumed_on_all_paths path moved) ->
                    reject binding (binding_type id binding)
                | _ -> ()) !active_declared;
              List.iter (fun (binding, ty) -> reject binding ty)
                !pending_witness_arguments;
              List.iter (fun (binding, sources) -> PathSet.iter (function
                | PVar (id, source) -> reject binding (binding_type id source)
                | _ -> ()) (PathSet.map loan_authority sources)) !pending_region_arguments;
              (* Consuming a witness at this call does not end a lexical
                 loan's scope. Check its original authority even when the
                 argument move has consumed that authority. Unrelated owners
                 remain valid: changing a stop context is not reclamation. *)
              let reject_loan binding sources = PathSet.iter (function
                | PVar (id, source) -> reject binding (binding_type id source)
                | PField _ -> ()) (PathSet.map loan_authority sources) in
              PathSet.iter (function
                | PVar (_, binding) as path
                  when not (ResourceFlow.may_be_consumed path moved) ->
                    reject_loan binding (TaintEnv.get binding taints)
                | _ -> ()) !active_declared;
              List.iter (fun arg ->
                reject_loan (taint_source_name arg) (expr_taint taints arg)) args
            end) witness_changes;
          let returns_obligation = match StringMap.find_opt target call_returns with
            | Some ty -> is_linear_type ty || is_must_use_type ty
            | None -> false
          in
          if returns_obligation && not consume then begin
            let msg = match StringMap.find_opt target call_returns with
              | Some ty when is_must_use_type ty && not (is_linear_type ty) ->
                  Printf.sprintf
                  "must-use result of '%s' must be handled, returned, or moved into a binding"
                  name
              | _ -> Printf.sprintf
                  "linear result of '%s' must be moved into an owning binding or consumer"
                  name
            in
            raise (TypeError (e.loc, msg))
          end;
          moved
      | Ast.VariantCtor (vtype, _, payload) ->
          require_no_taint_aggregate e.loc taints "variant payload" [payload];
          if (Hashtbl.find_opt variant_kinds vtype = Some Ast.KindLinear
              || Hashtbl.mem must_use_variants vtype)
             && not consume then begin
            let msg = if Hashtbl.mem must_use_variants vtype
                         && Hashtbl.find_opt variant_kinds vtype
                            <> Some Ast.KindLinear then
              Printf.sprintf
                "must-use variant '%s' must be handled, returned, or moved into a binding"
                vtype
            else Printf.sprintf
              "linear variant '%s' must be moved into an owning binding or matched"
              vtype in
            raise (TypeError (e.loc, msg))
          end;
          check_expr taints moved consume payload
      | Ast.BinOp ((Ast.And | Ast.Or), a, b) ->
          let after_left = check_expr taints moved false a in
          let after_right = check_expr taints after_left false b in
          mv_merge after_left after_right
      | Ast.BinOp (_, a, b) ->
          check_expr taints (check_expr taints moved false a) false b
      | Ast.AddrOf a ->
          (* Reborrow the referent, never the local slot holding a loan.
             Pointer-to-slot aliases would let a write bypass local taints. *)
          let rec check_slot (place : Ast.expr) = match place.desc with
            | Ast.Deref _ -> ()
            | Ast.FieldGet (base, _) | Ast.Index (base, _) ->
                (match Option.map strip_borrow (expr_ast_type base) with
                 | Some (Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _
                         | Ast.TypeRefMut _ | Ast.TypeSlice _) -> ()
                 | _ -> check_slot base)
            | Ast.Unsafe inner -> check_slot inner
            | _ -> require_no_taint_address e.loc taints place in
          (* #1651: a call-scoped shared borrow accepted by check_args. *)
          if not call_borrow then begin
            check_slot a;
            (match Option.map strip_borrow (expr_ast_type a) with
             | Some (Ast.TypeVariant (name, _, _) | Ast.TypeNamed name)
               when Hashtbl.mem variant_defs name ->
                 raise (TypeError (e.loc, Printf.sprintf
                   "cannot take the address of variant '%s' here: a variant \
                    is lent only as a direct argument to a `borrow &%s` \
                    parameter" (taint_source_name a) name))
             | _ -> ())
          end;
          check_expr ~as_place:true taints moved false a
      | Ast.Deref a ->
          if not as_place then
            require_no_region_aggregate_load e.loc e (expr_taint taints a);
          check_expr taints moved false a
      | Ast.Unsafe a ->
          check_expr ~as_place taints moved consume a
      | Ast.Bnot a | Ast.Cast (_, a) ->
          check_expr taints moved false a
      | Ast.StructLit xs ->
          require_no_taint_aggregate e.loc taints "struct value" xs;
          (* Construction transfers a stored owner just as a consumed
             tuple transfers its components; it never creates a second
             obligation while leaving the original binding available. *)
          List.fold_left (fun m x -> check_expr taints m consume x) moved xs
      | Ast.TupleLit xs ->
          require_no_taint_aggregate e.loc taints "tuple" xs;
          (* A tracked component moves into the tuple exactly when the
             tuple itself is being consumed (bound/passed/returned); a
             discarded literal consumes nothing, so obligations never
             vanish into a dropped temporary (OWNERSHIP_KERNEL.md 5.9). *)
          List.fold_left (fun m x -> check_expr taints m consume x) moved xs
      | Ast.Index (base, i) ->
          if not as_place then
            require_no_region_aggregate_load e.loc e (base_taint taints base);
          let moved = check_expr taints moved false i in
          check_expr ~as_place:true taints moved false base
      | Ast.SliceOf (base, lo, hi) ->
          let moved = check_expr ~as_place:true taints moved false base in
          let moved = check_expr taints moved false lo in
          check_expr taints moved false hi
      | Ast.SizeOf _ | Ast.AlignOf _ | Ast.ContainsStableOwner _ | Ast.OffsetOf _ | Ast.IntLit _
      | Ast.BoolLit _ | Ast.StringLit _ | Ast.ByteSliceLit _ | Ast.EmbedFile _ -> moved
      | Ast.EnumVariant (vtype, _) ->
          if (Hashtbl.find_opt variant_kinds vtype = Some Ast.KindLinear
              || Hashtbl.mem must_use_variants vtype)
             && not consume then begin
            let msg = if Hashtbl.mem must_use_variants vtype
                         && Hashtbl.find_opt variant_kinds vtype
                            <> Some Ast.KindLinear then
              Printf.sprintf
                "must-use variant '%s' must be handled, returned, or moved into a binding"
                vtype
            else Printf.sprintf
              "linear variant '%s' must be moved into an owning binding or matched"
              vtype in
            raise (TypeError (e.loc, msg))
          end;
          moved
      | Ast.Assign (lhs, rhs) ->
          (* GitHub issue #184: a GENUINELY NESTED assignment (not the
             ordinary `x = e;` top-level-statement shape, which
             check_stmt's own dedicated Ast.Expr(Assign(...)) case above
             handles instead, with full declared/taints threading this
             function's signature cannot provide). A target that would
             need declared/taints updated -- a bare Var, or a tracked
             (indexed-owner) field -- is rejected outright here rather
             than silently skipping that update (which the old dedicated
             stmt cases always performed for exactly these two shapes):
             those two ARE reachable in check_stmt's own dedicated case,
             so this restriction only bites when someone genuinely nests
             a tracked-target assignment inside a larger expression (e.g.
             `if (x = alloc()) {...}`), which was never expressible before
             this feature existed anyway. Deref/Index/an ordinary
             (non-tracked) FieldGet target never touched declared/taints
             in the old code either -- those are handled fully here,
             identically to check_stmt's own case. *)
          if not (PathSet.is_empty (active_origins (expr_taint taints rhs))) then
            raise (TypeError (e.loc, "provenance loan requires a standalone assignment"));
          (match lhs.desc with
           | Ast.Var name when is_tracked_path (pvar_expr e name) ->
               raise (TypeError (e.loc, Printf.sprintf
                 "assignment to linear/affine/must-use value '%s' is only \
                  supported as a standalone statement, not nested inside \
                  a larger expression" name))
           | Ast.FieldGet (Ast.{ desc = Var base_name; _ }, fname)
             when is_tracked_path (pfield base_name fname) ->
               raise (TypeError (e.loc,
                 "assignment to a linear/affine indexed-owner field is \
                  only supported as a standalone statement, not nested \
                  inside a larger expression"))
           | Ast.Var _ ->
               (* An untracked (plain scalar/etc.) bare-name target: the
                  old dedicated Assign case's declared/taints update is a
                  no-op-equivalent for tracking purposes here (nothing
                  safety-relevant depends on it for a value that was never
                  tracked to begin with), so evaluating the RHS for
                  move-safety is sufficient. *)
               check_expr taints moved false rhs
           | Ast.Deref a ->
               check_expr taints (check_expr taints moved false a) false rhs
           | Ast.FieldGet (base_expr, _) ->
               check_expr taints (check_expr taints moved false base_expr) false rhs
           | Ast.Index (base, i) ->
               check_index_store taints moved base i rhs
           | Ast.Call ("guarded_ref", _) ->
               (* GitHub issue #1777, as check_stmt's guarded store. *)
               require_no_taint_escape e.loc taints `Store rhs;
               guarded_store_check taints moved lhs rhs
           | _ ->
               raise (TypeError (e.loc,
                 "internal error: the ownership pass has no rule for this assignment target")))
    and guarded_store_check taints moved place rhs =
      let moved = check_expr taints moved false rhs in
      check_expr ~as_place:true taints moved false place
    and check_index_store taints moved base index rhs =
      (* Match LLVM evaluation order: index, RHS, then the destination
         storage. Finding a place evaluates its selectors without moving
         the base or copying intermediate aggregates. *)
      let moved = check_expr taints moved false index in
      let moved = check_expr taints moved false rhs in
      check_expr ~as_place:true taints moved false base
    in
    (* Scope-end checks apply to LINEAR and MUST_USE obligations. Affine
       permits weakening by definition; maybe-consumed still rejects double
       use. *)
    let decl_locs : (path, Ast.loc) Hashtbl.t = Hashtbl.create 16 in
    let set_decl_loc p l = Hashtbl.replace decl_locs p l in
    (* Purely syntactic "does this statement list always return" check
       (GitHub issue #89 comment thread's "return-terminated branch" gap):
       a branch that unconditionally returns never reaches the code after
       its enclosing `if`/`match`, so what it consumed must not be merged
       into what continues past that `if`/`match` (in EITHER set: not
       unioned into maybe-consumed, not intersected into must-be-consumed).
       Deliberately
       conservative in the safe direction: loops are never treated as
       terminators here. Branch merging also excludes break/continue,
       which leave the branch but do not return from the function. *)
    let rec stmt_always_terminates ~loop_exit (s : Ast.stmt) = match s.desc with
      | Ast.Return _ -> true
      | Ast.Break | Ast.Continue -> loop_exit
      | Ast.Expr ({ desc = Ast.Call _; _ } as e)
        when checked_noreturn_call e -> true
      | Ast.If (_, yes, no) ->
          always_terminates ~loop_exit yes && always_terminates ~loop_exit no
      | Ast.Match (_, arms) -> List.for_all (fun arm ->
          let body = match arm with
            | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
            | Ast.ArmByteSliceLit (_, b) -> b in
          always_terminates ~loop_exit body) arms
      | Ast.Block body | Ast.UnsafeBlock body -> always_terminates ~loop_exit body
      | _ -> false
    and always_terminates ?(loop_exit = false) stmts =
      List.exists (stmt_always_terminates ~loop_exit) stmts in
    (* A branch exit is absent from statement fallthrough, but break and
       continue still contribute ownership/authority state at their loop's
       boundary. Stack the collectors so an inner exit belongs to its own
       loop; returns do not contribute to a loop that they never rejoin. *)
    let loop_exits = ref [] in
    let record_loop_exit moved taints =
      match !loop_exits with
      | exits :: _ -> exits := (moved, taints) :: !exits
      | [] -> ()
    in
    (* GitHub issue #1889: a taint created late in a loop body reaches the
       loop head on the next iteration. Walk the body from the join of the
       entry taints and every previous iteration's exit taints until that
       head state is stable; taints only grow, over finitely many names and
       places, so this terminates. Each walk raises its own diagnostics. *)
    let loop_taint_fixpoint entry walk =
      let rec go head =
        let ((_, _, body_taints) as result) = walk head in
        let next = TaintEnv.join_branches entry body_taints in
        let next = TaintEnv.join_branches head next in
        if TaintEnv.equal next head then (head, result) else go next in
      go entry in
    let rec check_stmts moved declared taints stmts =
      let initial_active_declared = !active_declared in
      active_declared := declared;
      let initial_declared = declared in
      let initial_var_types = !var_types in
      let initial_taints = taints in
      let initial_visible_bindings = Hashtbl.copy visible_bindings in
      let (moved, declared, taints) =
        List.fold_left (fun (moved, declared, taints) s ->
            check_stmt moved declared taints s)
          (moved, declared, taints) stmts
      in
      let newly_declared = PathSet.diff declared initial_declared in
      PathSet.iter (fun p ->
        let loc () = Option.value (Hashtbl.find_opt decl_locs p) ~default:fdef.def_loc in
        require_no_live_guard_loans (loc ()) declared taints moved p;
        match path_kind p with
        | Some Ast.KindLinear when
            not (ResourceFlow.is_consumed_on_all_paths p moved) ->
            if ResourceFlow.may_be_consumed p moved then
              let msg = if is_must_use_path p then Printf.sprintf
                "must-use value '%s' is handled on some paths but not on every path"
                (path_to_string p)
              else Printf.sprintf
                "linear value '%s' is consumed on some paths but not on every path"
                (path_to_string p) in
              raise (TypeError (loc (), msg))
            else
              let msg = if is_must_use_path p then Printf.sprintf
                "must-use value '%s' is never handled" (path_to_string p)
              else Printf.sprintf
                "linear value '%s' is never consumed" (path_to_string p) in
              raise (TypeError (loc (), msg))
        | _ -> ()
      ) newly_declared;
      (* var_types remains a source-name view for diagnostics and field-type
         lookup. Resource paths use binding IDs; restore both views at the
         lexical scope boundary. *)
      (* A shadow is a distinct binding. Restore its outer value's full
         dependencies, while assignments to the same binding still escape. *)
      let taints = Hashtbl.fold (fun name old_id restored ->
        match Hashtbl.find_opt visible_bindings name with
        | Some new_id when new_id <> old_id ->
            TaintEnv.set name (TaintEnv.get name initial_taints) restored
        | _ -> restored) initial_visible_bindings taints in
      var_types := initial_var_types;
      Hashtbl.reset visible_bindings;
      Hashtbl.iter (Hashtbl.add visible_bindings) initial_visible_bindings;
      active_declared := initial_active_declared;
      (moved, declared, taints)
    and check_loop_stmts moved declared taints body =
      let exits = ref [] in
      let previous = !loop_exits in
      loop_exits := exits :: previous;
      Fun.protect ~finally:(fun () -> loop_exits := previous) (fun () ->
        let (out, declared, out_taints) = check_stmts moved declared taints body in
        let (out, out_taints) = List.fold_left
          (fun (acc, acc_taints) (exit, exit_taints) ->
            (mv_merge acc exit, TaintEnv.join_branches acc_taints exit_taints))
          (out, out_taints) !exits in
        (out, declared, out_taints))
    and check_stmt moved declared taints (s : Ast.stmt) =
      active_declared := declared;
      let moved = match s.desc with
        | Ast.While _ | Ast.For _ | Ast.ForEach _ -> forget_place_facts moved
        | _ -> moved
      in
      match s.desc with
      | Ast.StaticAssert _ ->
          (* Compile-time only: names nothing at runtime, so it can move,
             borrow and taint nothing. *)
          (moved, declared, taints)
      | Ast.Return None ->
          require_no_pending_linear s.loc "return" moved declared;
          (moved, declared, taints)
      | Ast.Return (Some e) ->
          require_no_taint_escape s.loc taints `Return e;
          let consumes = match fdef.ret_type with
            | Some ty -> is_tracked_type ty
            | None -> false
          in
          let moved = check_expr taints moved consumes e in
          require_no_pending_linear s.loc "return" moved declared;
          (moved, declared, taints)
      | Ast.Expr { desc = Ast.Assign (lhs, rhs); loc } ->
          (* GitHub issue #184: relocated verbatim from the 4 old dedicated
             stmt cases (Assign/AssignDeref/AssignField/AssignIndex),
             dispatched on the unified expr's LHS shape. Handled as its
             own Ast.Expr sub-case (matched BEFORE the generic `Ast.Expr e`
             case below) rather than folded into the shared check_expr:
             only THIS statement position can thread updated `declared`/
             `taints` back out (check_expr's own signature only threads
             `moved`) -- see check_expr's own new Assign case for how a
             genuinely NESTED assignment (not the top-level-statement
             shape every real use of this feature actually needs) is
             handled instead. *)
          (match lhs.desc with
           | Ast.Var name ->
               let p = pvar name in
               require_no_authority_rebind loc declared taints name;
               if PathSet.mem p borrowed_params then
                 raise (TypeError (loc, Printf.sprintf
                   "cannot assign to borrowed value '%s'; borrow permits non-consuming access only"
                   name));
               if PathSet.mem p sink_params then
                 raise (TypeError (loc, Printf.sprintf
                   "cannot assign to sink value '%s'; sink designates this parameter's terminal consumption"
                   name));
               (* Region taint: a GLOBAL target is durable storage the
                  function-local tracking cannot follow -- reject a tainted
                  RHS. A local target instead REPLACES its taint with the
                  RHS's (creation from a region call, alias/subslice
                  propagation, or clearing on any other RHS), mirroring how
                  reassignment clears consumed status. *)
               let is_local_target = StringMap.mem name !var_types in
               if !loop_exits <> [] && has_loan_origin (expr_taint taints rhs) then
                 raise (TypeError (loc, "provenance loan assignment across loop iterations is unsupported"));
               if not is_local_target then
                 require_no_taint_escape loc taints `Store rhs;
               let moved = check_expr taints moved (is_tracked_path p) rhs in
               (* Assignment is not a use of the old value: a binding whose
                  value was already moved may be reinitialized. The RHS walk
                  still rejects trying to read that moved value. A live
                  affine value may be weakened by overwrite; a live linear
                  obligation may not. The RHS runs first, so
                  `p = transform(p);` discharges the old linear value before
                  this check and remains legal. *)
               if requires_all_paths p
                  && PathSet.mem p declared
                  && not (ResourceFlow.is_consumed_on_all_paths p moved) then
                 raise (TypeError (loc, Printf.sprintf
                   "assigning over %s value '%s' would discard its \
                    obligation (consume it first)" (kind_word p) name));
               let taints =
                 if is_local_target then TaintEnv.set name (expr_taint taints rhs) taints
                 else taints
               in
               (mv_clear p moved, PathSet.add p declared, taints)
           | Ast.Deref a ->
               require_no_taint_escape loc taints `Store rhs;
               (check_expr taints (check_expr taints moved false a) false rhs,
                declared, taints)
           | Ast.FieldGet (base_expr, fname) ->
               require_no_taint_escape loc taints `Store rhs;
               (match base_expr.desc with
                | Ast.Var base_name when is_tracked_path (pfield base_name fname) ->
                    (* Stage 3a: this field is the producing site for a
                       fresh obligation, the field-path equivalent of a
                       `let`. The RHS is consumed if it is itself a tracked
                       expression (e.g. `h.t = some_other_handle;`), same
                       as a plain Assign's RHS. Linear fields cannot reach
                       this branch (banned at declaration), so no
                       overwrite-ban check is needed here yet -- kept
                       path-generic in is_tracked_path/is_linear_path above
                       so lifting that ban later is a small diff, not a
                       redesign. *)
                    let p = pfield base_name fname in
                    set_decl_loc p loc;
                    let moved = check_expr taints moved true rhs in
                    (mv_clear p moved, PathSet.add p declared, taints)
                | _ ->
                    (check_expr taints (check_expr taints moved false base_expr)
                       false rhs,
                     declared, taints))
           | Ast.Index (base, i) ->
               require_no_taint_escape loc taints `Store rhs;
               (check_index_store taints moved base i rhs, declared, taints)
           | Ast.Call ("guarded_ref", _) ->
               (* GitHub issue #1777: the bare guarded store. The stored
                  value is walked under the store rule, then the place,
                  in the order the store runs: the guard must still be live
                  when the field is written, so a value that releases it
                  (`guarded_ref(g, r.f) = give(g);`) is rejected. *)
               require_no_taint_escape loc taints `Store rhs;
               (guarded_store_check taints moved lhs rhs, declared, taints)
           | _ ->
               (* Type inference accepts no other assignment target; a new
                  one must be walked here rather than pass unchecked. *)
               raise (TypeError (loc,
                 "internal error: the ownership pass has no rule for this assignment target")))
      | Ast.Expr ({ desc = Ast.Call ("place_put",
                     ([guard; _; field; _] | [guard; field; _])); _ } as e)
        when Generic_variant.is_proven_empty_put e ->
          (match place_fact guard field with
           | Some fact when ResourceFlow.is_consumed_on_all_paths fact moved ->
               (check_expr taints moved true e, declared, taints)
           | _ when Generic_variant.is_place_borrow_put e ->
               raise (TypeError (Generic_variant.place_borrow_source_loc e.loc,
                 "place_borrow lends the content for its Full arm only: \
                  inside the arm the guard cannot be given to another call \
                  or a loop, and the place must be a global named directly \
                  or a guarded_by field reached through the same accessor \
                  call"))
           | _ ->
               raise (TypeError (e.loc,
                 "`let Place::Empty = place_put(...)` needs the place known \
                  empty: taken under this same guard on every path since, \
                  with no other call given the guard and no loop between. \
                  Otherwise bind the result and match Place::Full")))
      | Ast.Expr e -> (check_expr taints moved false e, declared, taints)
      | Ast.Let (_, name, ty_opt, init, _) ->
          require_no_loan_shadow s.loc taints name;
          Option.iter (fun ty ->
            var_types := StringMap.add name ty !var_types)
            ty_opt;
          require_no_authority_rebind s.loc declared taints name;
          Hashtbl.replace visible_bindings name
            (List.hd (Local_bindings.ids_for_stmt binding_resolution s));
          let p = pvar name in
          set_decl_loc p s.loc;
          (match init with
           | None when requires_all_paths p ->
               raise (TypeError (s.loc, Printf.sprintf
                 "%s value '%s' must be initialized at its declaration"
                 (kind_word p) name))
           | _ -> ());
          let moved = match init with
            | Some e ->
                (* The new binding is visible to expression resolution, but
                   its value does not exist until the initializer returns.
                   Mark a tracked destination unavailable during that walk
                   so lock-order checking cannot mistake the guard being
                   produced for a lock already held by the caller. *)
                let before_init =
                  if is_tracked_path p then mv_consume p moved else moved in
                check_expr taints before_init (is_tracked_path p) e
            | None -> moved
          in
          (* GitHub issue #493: a handle taken from a witness accessor, or
             copied from one that was, keeps that witness. *)
          (match init with
           | Some init_e when path_handle_kind p <> None
                              && not (StringSet.mem name reassigned_names) ->
               (match init_e.desc with
                | Ast.Call (callee, args) ->
                    let target = Option.value
                      (StringMap.find_opt (loc_key init_e.loc) !resolved_call_targets)
                      ~default:callee in
                    (match StringMap.find_opt target witness_accessors with
                     | Some (_, index) ->
                         (match List.nth_opt args index with
                          | Some ({ desc = Ast.Var w; _ } as witness_e) ->
                              Hashtbl.replace handle_witness p
                                (pvar_expr witness_e w)
                          | _ -> ())
                     | None -> ())
                | Ast.Var source ->
                    (match Hashtbl.find_opt handle_witness
                             (pvar_expr init_e source) with
                     | Some w -> Hashtbl.replace handle_witness p w
                     | None -> ())
                | _ -> ())
           | _ -> ());
          let taints = TaintEnv.set name
            (match (match p with
               | PVar (id, _) -> Some (binding_type id name)
               | PField _ -> StringMap.find_opt name !var_types), init with
             (* A local array is stack storage. Its value expression decays
                to a pointer, and SliceOf builds a fat pointer into the same
                storage, so seed the backing array itself as a region origin.
                Globals deliberately never pass through this Let branch. *)
             | Some (Ast.TypeArray _), _ ->
                 if Option.fold ~none:false ~some:(fun e ->
                      not (PathSet.is_empty (active_origins (expr_taint taints e)))) init then
                   raise (TypeError (s.loc, "array storage of provenance loans is unsupported"));
                 PathSet.singleton (pvar name)
             | _, Some e -> expr_taint taints e
             | _, None -> PathSet.empty)
            taints
          in
          (mv_clear p moved, PathSet.add p declared, taints)
      | Ast.LetTuple (names, rhs) ->
          if not (PathSet.is_empty (active_origins (expr_taint taints rhs))) then
            raise (TypeError (s.loc, "tuple destructuring of provenance loans is unsupported"));
          List.iter (require_no_loan_shadow s.loc taints) names;
          List.iter
            (require_no_authority_rebind s.loc declared taints) names;
          List.iter2 (fun n id -> Hashtbl.replace visible_bindings n id)
            names (Local_bindings.ids_for_stmt binding_resolution s);
          List.iter (fun n -> set_decl_loc (pvar n) s.loc) names;
          (* Destructuring consumes the tuple (consume=true moves an RHS
             variable, or propagates into a direct TupleLit's tracked
             components); each bound name starts as a fresh obligation/
             handle of its component type. *)
          let before_rhs = List.fold_left (fun m n ->
            let p = pvar n in
            if is_tracked_path p then mv_consume p m else m) moved names in
          let moved = check_expr taints before_rhs true rhs in
          let moved = List.fold_left (fun m n -> mv_clear (pvar n) m) moved names in
          let taints = List.fold_left
            (fun t n -> TaintEnv.set n PathSet.empty t) taints names in
          (moved,
           List.fold_left (fun d n -> PathSet.add (pvar n) d) declared names,
           taints)
      | Ast.Block body | Ast.UnsafeBlock body ->
          let (out, _, taints_out) = check_stmts moved declared taints body in
          (out, declared, taints_out)
      | Ast.If (cond, yes, no) ->
          let moved = check_expr taints moved false cond in
          let (ym, _, yt) = check_stmts moved declared taints yes in
          let (nm, _, nt) = check_stmts moved declared taints no in
          let (combined, combined_taints) =
            match always_terminates ~loop_exit:true yes,
                  always_terminates ~loop_exit:true no with
            | true, false -> (nm, nt)  (* Only "no" continues past this `if`. *)
            | false, true -> (ym, yt)  (* symmetric case *)
            | _, _ -> (mv_merge ym nm, TaintEnv.join_branches yt nt)
              (* neither terminates, or BOTH do (nothing continues past
                 this `if` at all, so which set we report is moot) *)
          in
          (combined, declared, combined_taints)
      | Ast.While (cond, body) ->
          let moved = check_expr taints moved false cond in
          let (head_taints, (body_moved, _, body_taints)) =
            loop_taint_fixpoint taints (fun head ->
              let moved = check_expr head moved false cond in
              check_loop_stmts moved declared head body) in
          let newly_moved_outer = outer_consumed declared moved body_moved in
          if not (PathSet.is_empty newly_moved_outer) then
            raise (TypeError (s.loc,
              "cannot consume an affine/linear value declared outside a loop inside that loop"));
          let moved = carry_handles moved body_moved (fun carried ->
            let carried = check_expr head_taints carried false cond in
            ignore (check_loop_stmts carried declared head_taints body)) in
          (moved, declared, TaintEnv.join_branches taints
             (TaintEnv.join_branches head_taints body_taints))
      | Ast.For (name, _, lo, hi, body) ->
          require_no_loan_shadow s.loc taints name;
          require_no_authority_rebind s.loc declared taints name;
          let moved = check_expr taints (check_expr taints moved false lo) false hi in
          let old_binding = Hashtbl.find_opt visible_bindings name in
          Hashtbl.replace visible_bindings name
            (List.nth (Local_bindings.ids_for_stmt binding_resolution s) 1);
          let declared_body = PathSet.add (pvar name) declared in
          (* The counter rebinds `name` for the body, so any outer taint on
             that name must not leak into it (same rebinding treatment
             written_names gives narrowing kills). *)
          let body_taints_in = TaintEnv.set name PathSet.empty taints in
          let (head_taints, (body_moved, _, body_taints)) =
            loop_taint_fixpoint body_taints_in (fun head ->
              check_loop_stmts moved declared_body
                (TaintEnv.set name PathSet.empty head) body) in
          let head_taints = TaintEnv.set name PathSet.empty head_taints in
          let newly_moved_outer = outer_consumed declared moved body_moved in
          if not (PathSet.is_empty newly_moved_outer) then
            raise (TypeError (s.loc,
              "cannot consume an affine/linear value declared outside a loop inside that loop"));
          let moved = carry_handles moved body_moved (fun carried ->
            ignore (check_loop_stmts carried declared_body head_taints body)) in
          (match old_binding with
           | Some id -> Hashtbl.replace visible_bindings name id
           | None -> Hashtbl.remove visible_bindings name);
          (moved, declared, TaintEnv.join_branches taints
             (TaintEnv.join_branches head_taints body_taints))
      | Ast.ForEach (name, collection, body) ->
          require_no_loan_shadow s.loc taints name;
          let sources = active_origins (expr_taint taints collection) in
          if (has_loan_origin sources
              && not (PathSet.for_all (fun source -> inferred_referent source || is_stack_origin source) sources
                      && alias_free_slice collection)) ||
             (not (PathSet.is_empty sources) && not (alias_free_slice collection)) then
            raise (TypeError (s.loc, "foreach over provenance loans is unsupported"));
          require_no_authority_rebind s.loc declared taints name;
          let moved = check_expr taints moved false collection in
          let old_binding = Hashtbl.find_opt visible_bindings name in
          Hashtbl.replace visible_bindings name
            (List.nth (Local_bindings.ids_for_stmt binding_resolution s) 1);
          let body_taints_in = TaintEnv.set name PathSet.empty taints in
          let (head_taints, (body_moved, _, body_taints)) =
            loop_taint_fixpoint body_taints_in (fun head ->
              check_loop_stmts moved (PathSet.add (pvar name) declared)
                (TaintEnv.set name PathSet.empty head) body) in
          let head_taints = TaintEnv.set name PathSet.empty head_taints in
          let newly_moved_outer = outer_consumed declared moved body_moved in
          if not (PathSet.is_empty newly_moved_outer) then
            raise (TypeError (s.loc,
              "cannot consume an affine/linear value declared outside a loop inside that loop"));
          let moved = carry_handles moved body_moved (fun carried ->
            ignore (check_loop_stmts carried (PathSet.add (pvar name) declared)
                      head_taints body)) in
          (match old_binding with
           | Some id -> Hashtbl.replace visible_bindings name id
           | None -> Hashtbl.remove visible_bindings name);
          (moved, declared, TaintEnv.join_branches taints
             (TaintEnv.join_branches head_taints body_taints))
      | Ast.Match (e, arms) ->
          (* GitHub issue #1651 (D67): `match *p` reads through the
             reference; nothing is copied, so it is a place, not a load. *)
          let through_reference = match e.desc with
            | Ast.Deref pointer when is_match_through_reference e -> Some pointer
            | _ -> None in
          let moved = match through_reference with
            | Some _ -> check_expr ~as_place:true taints moved false e
            | None -> check_expr taints moved true e in
          let results = List.mapi (fun arm_index arm ->
            let (binding, binding_ty, body) = match arm with
              | Ast.ArmVariant (vtype, cname, binding, b) ->
                  let payload_ty = match binding with
                    | None -> None
                    | Some _ ->
                        let schema = match Hashtbl.find_opt variant_defs vtype with
                          | Some cases -> Option.join (List.assoc_opt cname cases)
                          | None -> None
                        in
                        (* GitHub issue #732: a generic variant's payload is
                           the instance this match opened, so its kind is
                           the type argument's. *)
                        let schema = match
                            Hashtbl.find_opt generic_variant_params vtype,
                            generic_variant_site_instance s.loc with
                          | Some params, Some (generic, targs)
                            when generic = vtype
                                 && List.length params = List.length targs ->
                              Option.map (Generic_variant.substitute
                                (List.combine params targs)) schema
                          | _ -> schema
                        in
                        let rec strip_exists = function
                          | Ast.TypeExists (_, _, inner) -> strip_exists inner
                          | ty -> ty
                        in
                        Option.map strip_exists schema
                  in
                  let payload_ty = match through_reference, payload_ty with
                    | Some _, Some ty ->
                        if not (shared_borrow_plain_data ty) then
                          raise (TypeError (s.loc, Printf.sprintf
                            "payload '%s::%s' has an affine, linear, must-use, \
                             indexed-owner or view part and cannot be matched \
                             through a reference" vtype cname));
                        (match ty with
                         | Ast.TypeNamed name when StringMap.mem name senv ->
                             Some (Ast.TypeRef ty)
                         | _ -> Some ty)
                    | _ -> payload_ty in
                  (binding, payload_ty, b)
              | Ast.ArmWild b | Ast.ArmMiss b -> (None, None, b)
              | Ast.ArmIntLit (_, b) | Ast.ArmByteSliceLit (_, b) -> (None, None, b)
            in
            let previous_binding_ty = match binding with
              | Some (Ast.PayloadBind (name, _)) ->
                  StringMap.find_opt name !var_types
              | None | Some Ast.PayloadIgnore -> None
            in
            let previous_binding_id = match binding with
              | Some (Ast.PayloadBind (name, _)) ->
                  Hashtbl.find_opt visible_bindings name
              | None | Some Ast.PayloadIgnore -> None
            in
            Option.iter (function Ast.PayloadBind (name, _) ->
                require_no_loan_shadow s.loc taints name;
                require_no_authority_rebind s.loc declared taints name
              | Ast.PayloadIgnore -> ())
              binding;
            (match binding with
             | Some (Ast.PayloadBind (name, _)) ->
                 (match Local_bindings.id_for_arm binding_resolution s.loc arm_index with
                  | Some id -> Hashtbl.replace visible_bindings name id
                  | None -> ())
             | None | Some Ast.PayloadIgnore -> ());
            (match binding, binding_ty with
             | Some (Ast.PayloadBind (name, _)), Some ty ->
                 var_types := StringMap.add name ty !var_types
             | _ -> ());
            let (arm_moved, arm_declared, binding_path) = match binding with
              | None | Some Ast.PayloadIgnore -> (moved, declared, None)
              | Some (Ast.PayloadBind (name, _)) ->
                  let p = pvar name in
                  set_decl_loc p s.loc;
                  (mv_clear p moved, PathSet.add p declared, Some p)
            in
            (* Each alias-bearing payload conservatively inherits its
               checked argument/owner provenance union. *)
            let arm_taints = match binding with
              | Some (Ast.PayloadBind (name, _)) ->
                  let paths = match binding_ty, through_reference with
                    | Some ty, Some pointer when type_contains_region_alias ty ->
                        expr_taint taints pointer
                    | Some ty, None when type_contains_region_alias ty ->
                        expr_taint taints e
                    | _ -> PathSet.empty in
                  TaintEnv.set name paths taints
              | None | Some Ast.PayloadIgnore -> taints
            in
            let (out, _, out_taints) =
              check_stmts arm_moved arm_declared arm_taints body in
            Option.iter (fun p ->
              if requires_all_paths p
                 && not (ResourceFlow.is_consumed_on_all_paths p out) then
                if ResourceFlow.may_be_consumed p out then
                  raise (TypeError (s.loc, Printf.sprintf
                    "linear variant payload '%s' is consumed on some paths but not on every path"
                    (path_to_string p)))
                else
                  raise (TypeError (s.loc, Printf.sprintf
                    "linear variant payload '%s' is never consumed"
                    (path_to_string p)))
            ) binding_path;
            let out = match binding_path with
              | Some p -> mv_clear p out
              | None -> out
            in
            (match binding with
             | Some (Ast.PayloadBind (name, _)) ->
                 var_types := (match previous_binding_ty with
                   | Some ty -> StringMap.add name ty !var_types
                   | None -> StringMap.remove name !var_types)
             | None | Some Ast.PayloadIgnore -> ());
            (match binding, previous_binding_id with
             | Some (Ast.PayloadBind (name, _)), Some id ->
                 Hashtbl.replace visible_bindings name id
             | Some (Ast.PayloadBind (name, _)), None ->
                 Hashtbl.remove visible_bindings name
             | (None | Some Ast.PayloadIgnore), _ -> ());
            let out_taints = match binding with
              | Some (Ast.PayloadBind (name, _)) ->
                  TaintEnv.set name (TaintEnv.get name taints) out_taints
              | _ -> out_taints in
            (always_terminates ~loop_exit:true body, out, out_taints)
          ) arms in
          (* Same reasoning as `If` above: a terminating arm never reaches
             code after the `match`, so its consumption must not be merged
             into what continues -- unless EVERY arm terminates, in which
             case nothing continues anyway and the merge is moot. *)
          let non_terminating = List.filter (fun (terminates, _, _) -> not terminates) results in
          let contributing = if non_terminating = [] then results else non_terminating in
          let (arm_moved, arm_taints) = match contributing with
            | [] -> (moved, taints)
            | (_, first, first_taints) :: rest ->
                List.fold_left (fun (acc, acc_t) (_, am, at) ->
                    (mv_merge acc am, TaintEnv.join_branches acc_t at))
                  (first, first_taints) rest
          in
          (arm_moved, declared, arm_taints)
      | Ast.Break ->
          require_no_pending_linear s.loc "break" moved declared;
          record_loop_exit moved taints;
          (moved, declared, taints)
      | Ast.Continue ->
          require_no_pending_linear s.loc "continue" moved declared;
          record_loop_exit moved taints;
          (moved, declared, taints)
      | Ast.Yield e ->
          (* GitHub issue #184: reached when a plain `match` STATEMENT's
             arm bodies are walked here (LetMatch's own case below
             rewrites `Yield` away via rewrite_letmatch_arm_bodies before
             ever recursing into check_stmt, so it never sees a bare
             `Yield` itself) -- a plain match discards the arm's value,
             so this is identical to `Ast.Expr e`. *)
          (check_expr taints moved false e, declared, taints)
      | Ast.LetMatch (_, name, ty_expr, disc, arms) ->
          (* GitHub issue #183 follow-up, extended by #184's `Yield`-tail
             sugar: rewrite_letmatch_arm_bodies (module-level, shared with
             infer_stmt's own LetMatch case) turns each arm's terminal
             `Yield e` into an ordinary `name = e;` statement first, so
             everything below -- including this function's OWN new
             `Ast.Expr (Ast.Assign (...))` case above -- applies exactly
             as it did before #184, with no LetMatch-specific handling
             needed in the shared Match-recursion machinery itself.
             `name` IS pre-registered into `declared` before recursing
             (needed so a continuing arm's rewritten `name = ...;` is not
             mistaken by check_stmts's end-of-block sweep for a fresh,
             arm-scoped declaration that must be consumed before THAT
             arm's own block ends -- it is meant to escape to the
             enclosing scope instead, like any other already-declared
             Assign target).
             Unlike Ast.Let's initialized case, though, `name` is
             pre-registered as already CONSUMED, not merely produced:
             the two kinds of arm need different starting obligations and
             `declared` alone cannot distinguish them, so the obligation
             itself carries the distinction. A diverging arm (early
             return/break/continue) never touches `name` at all -- seen
             as "already consumed", it raises nothing, matching the fact
             that nothing was ever produced on that path. A continuing
             arm's rewritten `name = ...;` re-produces it fresh; Assign's
             own "discard an outstanding obligation" guard only fires
             when the existing obligation is NOT already fully consumed,
             so this re-production is accepted cleanly. Ast.Match's
             arm-merge logic (just above) already excludes terminating
             arms from the merge, so the diverging arm's vacuous
             "consumed" state cannot leak into what continues past the
             whole statement. *)
          Option.iter (fun ty ->
            var_types := StringMap.add name ty !var_types)
            ty_expr;
          require_no_loan_shadow s.loc taints name;
          require_no_authority_rebind s.loc declared taints name;
          Hashtbl.replace visible_bindings name
            (List.hd (Local_bindings.ids_for_stmt binding_resolution s));
          let p = pvar name in
          set_decl_loc p s.loc;
          let moved = mv_consume p moved in
          let declared = PathSet.add p declared in
          let taints = TaintEnv.set name PathSet.empty taints in
          let arms = rewrite_letmatch_arm_bodies name arms in
          check_stmt moved declared taints
            { desc = Ast.Match (disc, arms); loc = s.loc }
    in
    if not (always_terminates fdef.body) then begin
      if is_direct_variant_type finfo.ret_type then
        raise (TypeError (fdef.def_loc, Printf.sprintf
          "function '%s' returns a variant and must return explicitly on every path"
          fdef.name));
      if is_tracked_type finfo.ret_type then
        raise (TypeError (fdef.def_loc, Printf.sprintf
          "function '%s' returns an affine/linear value and must return explicitly on every path"
          fdef.name))
    end;
    let initial_region_taints = List.fold_left (fun taints (name, ty_opt) ->
      let reference_parameter = returns_indexed_reference &&
        (match Option.map strip_borrow ty_opt with
         | Some (Ast.TypeRef _ | Ast.TypeRefMut _) -> true
         | _ -> false) in
      if accepts_region_borrow ty_opt || reference_parameter
         || PathSet.mem (pvar name) loan_input_paths then
        TaintEnv.set name (PathSet.singleton (pvar name)) taints
      else taints)
      TaintEnv.empty fdef.params
    in
    let (final_moved, _, _) = check_stmts mv_empty
      (List.fold_left (fun d (name, _) -> PathSet.add (pvar name) d)
         PathSet.empty fdef.params) initial_region_taints fdef.body
    in
    (* A plain LINEAR or MUST_USE parameter is an accepted all-path
       obligation. Affine parameters may be dropped; borrow never owns and
       sink is terminal. *)
    List.iter (fun (name, ty_opt) ->
      (* The built-in's own forget for an array of places' restore, whose
         displaced value cannot exist (the borrowed arm could not reach the
         array). Only the compiler's region file can name it (#749). *)
      let builtin_forget =
        Ast.source_file_of_loc fdef.def_loc = Ast.builtin_region_file
        && String.starts_with ~prefix:"__slots_forget__" fdef.name in
      let owned_kind = match ty_opt with
        | Some (Ast.TypeSink _) when builtin_forget -> None
        | Some (Ast.TypeSink ty) when holds_stored_owner ty -> Some Ast.KindLinear
        | Some (Ast.TypeSink ty) when linear_elsewhere fdef.def_loc ty <> None ->
            Some Ast.KindLinear
        | Some (Ast.TypeBorrow _) | Some (Ast.TypeBorrowMut _)
        | Some (Ast.TypeSink _) -> None
        | Some ty when is_linear_type ty || is_must_use_type ty ->
            Some Ast.KindLinear
        | _ -> None
      in
      match owned_kind with
      | Some Ast.KindLinear when
          not (ResourceFlow.is_consumed_on_all_paths (pvar name) final_moved) ->
          let msg = if is_must_use_path (pvar name) then Printf.sprintf
            "must-use parameter '%s' is not handled on every path of this function"
            name
          else if (match ty_opt with
                   | Some (Ast.TypeSink ty) -> holds_stored_owner ty
                   | _ -> false) then Printf.sprintf
            "parameter '%s' holds a stored owner: move its owner field out \
             on every path, even as `sink`" name
          else if (match ty_opt with
                   | Some (Ast.TypeSink ty) ->
                       linear_elsewhere fdef.def_loc ty <> None
                   | _ -> false) then
            let (tname, file) = match ty_opt with
              | Some (Ast.TypeSink ty) ->
                  Option.get (linear_elsewhere fdef.def_loc ty)
              | _ -> assert false in
            Printf.sprintf
              "`sink` parameter '%s' would end a linear '%s' outside '%s': \
               only the file declaring a linear type may end \
               one; pass it on to a function of that file on every path \
               (GitHub issue #1693)" name tname file
          else Printf.sprintf
            "linear parameter '%s' is not consumed on every path of this \
             function (forward it on every path, or take it as `sink` if \
             this function is meant to be its terminal consumer)" name in
          raise (TypeError (fdef.def_loc, msg))
      | _ -> ()
    ) fdef.params
  in
  (* GitHub issue #327, for this pass too: one broken function no longer
     hides the next. Each function's first affine/linear error is recorded
     and the pass moves on, so a kernel-wide annotation shows every site in
     one build. Exactly one error is still a plain TypeError. Nothing below
     runs on a program that failed here. *)
  let affine_errors = ref [] in
  List.iter (function
    | Ast.FuncDef f ->
        (try check_affine_func f with Types.TypeError (loc, msg) ->
           affine_errors := (loc, msg) :: !affine_errors)
    | _ -> ()) prog;
  (match List.rev !affine_errors with
   | [] -> ()
   | [(loc, msg)] -> raise (Types.TypeError (loc, msg))
   | errors -> raise (Types.MultiTypeError errors));
  (* Keep the fixed extent of an immutable local pointer alias until it is
     passed to an RX cache builtin. This is deliberately a narrow place
     proof: a cast preserves the address, but pointer arithmetic, mutable
     aliases, returned pointers, and calls have no known allocation root.
     Binding IDs keep a shadowing local distinct from the global or earlier
     local with the same spelling. Ownership transitions are checked by a
     separate rule; an extent proof does not grant CPU access. *)
  let check_dma_alias_extents (fdef : Ast.func) =
    let bindings =
      (StringMap.find (overload_key fdef.name fdef.params) functions).bindings in
    let global_extent name =
      match StringMap.find_opt name genv with
      | Some (ty, _) ->
          (match repr ty with
           | TArray (elem, count) ->
               Option.map (fun elem_bytes -> (name, count * elem_bytes))
                 (const_type_size senv (to_ast elem))
           | _ -> None)
      | None -> None
    in
    let rec origin aliases (e : Ast.expr) = match e.desc with
      | Ast.Var name ->
          (match Local_bindings.id_for_expr bindings e with
           | Some id -> Types.IntMap.find_opt id aliases
           | None -> global_extent name)
      | Ast.Cast ((Ast.TypePtr _ | Ast.TypeAlignedPtr _), inner)
      | Ast.Unsafe inner -> origin aliases inner
      | _ -> None
    in
    let rec expr aliases (e : Ast.expr) =
      (match e.desc with
       | Ast.Call (("dma_prepare_rx" | "dma_finish_rx") as fname,
                   [ptr; len]) ->
           (match origin aliases ptr, static_slice_bound senv len with
            | Some (root, extent), Some bytes when bytes > extent ->
                raise (TypeError (len.loc, Printf.sprintf
                  "%s range of %d bytes exceeds fixed allocation '%s' (%d bytes)"
                  fname bytes root extent))
            | _ -> ())
       | _ -> ());
      match e.desc with
      | Ast.Call (_, args) | Ast.StructLit args | Ast.TupleLit args ->
          List.iter (expr aliases) args
      | Ast.VariantCtor (_, _, payload) | Ast.Bnot payload
      | Ast.Deref payload | Ast.AddrOf payload | Ast.Cast (_, payload)
      | Ast.FieldGet (payload, _) | Ast.Unsafe payload -> expr aliases payload
      | Ast.BinOp (_, left, right) | Ast.Index (left, right)
      | Ast.Assign (left, right) -> expr aliases left; expr aliases right
      | Ast.SliceOf (base, lo, hi) ->
          expr aliases base; expr aliases lo; expr aliases hi
      | Ast.IntLit _ | Ast.BoolLit _ | Ast.StringLit _ | Ast.ByteSliceLit _
      | Ast.Var _ | Ast.ViewLit _ | Ast.EnumVariant _ | Ast.SizeOf _
      | Ast.AlignOf _ | Ast.ContainsStableOwner _ | Ast.OffsetOf _
      | Ast.EmbedFile _ -> ()
    and stmts aliases body = List.fold_left stmt aliases body
    and stmt aliases (s : Ast.stmt) = match s.desc with
      | Ast.Let (is_mutable, _, _, init, _) ->
          Option.iter (expr aliases) init;
          (match is_mutable, init, Local_bindings.ids_for_stmt bindings s with
           | false, Some value, [id] ->
               (match origin aliases value with
                | Some root -> Types.IntMap.add id root aliases
                | None -> aliases)
           | _ -> aliases)
      | Ast.Return value -> Option.iter (expr aliases) value; aliases
      | Ast.Expr value | Ast.Yield value | Ast.LetTuple (_, value) ->
          expr aliases value; aliases
      | Ast.Block body | Ast.UnsafeBlock body ->
          ignore (stmts aliases body); aliases
      | Ast.If (condition, yes, no) ->
          expr aliases condition;
          ignore (stmts aliases yes); ignore (stmts aliases no); aliases
      | Ast.While (condition, body) ->
          expr aliases condition; ignore (stmts aliases body); aliases
      | Ast.For (_, _, lo, hi, body) ->
          expr aliases lo; expr aliases hi; ignore (stmts aliases body); aliases
      | Ast.ForEach (_, sequence, body) ->
          expr aliases sequence; ignore (stmts aliases body); aliases
      | Ast.Match (subject, arms) | Ast.LetMatch (_, _, _, subject, arms) ->
          expr aliases subject;
          List.iter (function
            | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
            | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) ->
                ignore (stmts aliases body)) arms;
          aliases
      | Ast.StaticAssert (condition, _) -> expr aliases condition; aliases
      | Ast.Break | Ast.Continue -> aliases
    in
    ignore (stmts Types.IntMap.empty fdef.body)
  in
  List.iter (function
    | Ast.FuncDef f -> check_dma_alias_extents f
    | _ -> ()) prog;
  (* GitHub issue #476: after the linear pass has proved every token is
     consumed on every path, prove each commit saw every field written. *)
  List.iter (function
    | Ast.FuncDef f -> check_publish_definite_assignment f.Ast.body
    | _ -> ()) prog;
  (* Effects are checker-only facts. Operational call effects are transitive properties of
     direct calls and effect-contracted indirect calls; `interrupt` and
     `exception` are declaration roots. Their root contracts are checked
     separately. An unannotated
     function-pointer type remains unknown and is rejected below a checked
     non-blocking root rather than guessed safe. *)
  let (declared_effects, effect_names, effect_locs) =
    List.fold_left (fun (effects, names, locs) -> function
      | Ast.FuncDef f ->
          let key = overload_key f.name f.params in
          (StringMap.add key f.effects effects,
           StringMap.add key f.name names,
           StringMap.add key f.def_loc locs)
      | Ast.ExternFuncDef (name, params, _, effects_for_extern, _) ->
          let key = overload_key name params in
          (StringMap.add key effects_for_extern effects,
           StringMap.add key name names,
           StringMap.add key Lexing.dummy_pos locs)
      | _ -> (effects, names, locs)
    ) (StringMap.empty, StringMap.empty, StringMap.empty) prog
  in
  let callable_keys = StringMap.fold (fun key _ keys ->
    StringSet.add key keys) declared_effects StringSet.empty in
  inferred_effect_locs := effect_locs;
  let summarize_effect_body body =
    let callees = ref StringSet.empty in
    let direct_effects = ref StringSet.empty in
    let direct_effect_origins = ref StringMap.empty in
    let indirect_effects = ref StringSet.empty in
    let contains_unsafe = ref false in
    let has_unknown_indirect_call = ref false in
    let rec visit_expr (e : Ast.expr) =
      if Hashtbl.mem io_handle_accesses (loc_key e.loc) then begin
        direct_effects := StringSet.add "requires_devices" !direct_effects;
        direct_effect_origins :=
          StringMap.add "requires_devices" "an IoHandle register" !direct_effect_origins
      end;
      match e.desc with
      | Ast.Call (name, args) ->
          List.iter visit_expr args;
          if name = "interrupt_wait" then begin
            direct_effects := StringSet.add "may_block" !direct_effects;
            direct_effect_origins :=
              StringMap.add "may_block" name !direct_effect_origins
          end else if Atomic_spec.is_intrinsic name
                      || Atomic_spec.is_cell_op name then begin
            (* Raw atomics cannot execute while the AArch64 MMU is off:
               before the page tables establish Normal memory, the target
               address is Device-typed and exclusives fault. Intrinsics have
               no declaration in [declared_effects], so contribute the same
               compositional fact directly from the checked AST. *)
            direct_effects :=
              StringSet.add "requires_mmu" !direct_effects;
            direct_effect_origins :=
              StringMap.add "requires_mmu" name !direct_effect_origins
          end
          else
            let target = Option.value
              (StringMap.find_opt (loc_key e.loc) !resolved_call_targets)
              ~default:name in
            if StringSet.mem target callable_keys then
              callees := StringSet.add target !callees
            else if not (Language_words.is_reserved_function_name name) then
              (match StringMap.find_opt (loc_key e.loc)
                       !resolved_indirect_effect_targets with
               | Some target -> callees := StringSet.add target !callees
               | None ->
                   match StringMap.find_opt (loc_key e.loc)
                     !resolved_indirect_call_effects with
                   | Some (Some effects) ->
                       List.iter (fun eff ->
                         indirect_effects := StringSet.add eff !indirect_effects
                       ) effects
                   | Some None | None -> has_unknown_indirect_call := true)
      | Ast.VariantCtor (_, _, payload) -> visit_expr payload
      | Ast.BinOp (_, left, right) -> visit_expr left; visit_expr right
      | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x | Ast.Cast (_, x)
      | Ast.FieldGet (x, _) -> visit_expr x
      | Ast.Unsafe x -> contains_unsafe := true; visit_expr x
      | Ast.StructLit xs | Ast.TupleLit xs -> List.iter visit_expr xs
      | Ast.Index (base, index) -> visit_expr base; visit_expr index
      | Ast.SliceOf (base, lo, hi) -> visit_expr base; visit_expr lo; visit_expr hi
      | Ast.Assign (lhs, rhs) -> visit_expr lhs; visit_expr rhs
      | Ast.IntLit _ | Ast.BoolLit _ | Ast.StringLit _ | Ast.ByteSliceLit _ | Ast.Var _
      | Ast.ViewLit _ | Ast.EnumVariant _ | Ast.SizeOf _ | Ast.AlignOf _
      | Ast.ContainsStableOwner _
      | Ast.OffsetOf _ | Ast.EmbedFile _ -> ()
    and visit_stmt (s : Ast.stmt) =
      match s.desc with
      | Ast.Return (Some e) | Ast.Expr e | Ast.LetTuple (_, e) | Ast.Yield e ->
          visit_expr e
      | Ast.Return None -> ()
      | Ast.Block stmts -> List.iter visit_stmt stmts
      | Ast.UnsafeBlock stmts ->
          contains_unsafe := true; List.iter visit_stmt stmts
      | Ast.Let (_, _, _, init, _) -> Option.iter visit_expr init
      | Ast.If (condition, yes, no) ->
          visit_expr condition; List.iter visit_stmt yes; List.iter visit_stmt no
      | Ast.While (condition, stmts) ->
          visit_expr condition; List.iter visit_stmt stmts
      | Ast.For (_, _, lo, hi, stmts) ->
          visit_expr lo; visit_expr hi; List.iter visit_stmt stmts
      | Ast.ForEach (_, collection, stmts) ->
          visit_expr collection; List.iter visit_stmt stmts
      | Ast.Match (subject, arms) ->
          visit_expr subject;
          List.iter (function
            | Ast.ArmVariant (_, _, _, stmts) | Ast.ArmWild stmts | Ast.ArmMiss stmts
            | Ast.ArmIntLit (_, stmts) | Ast.ArmByteSliceLit (_, stmts) ->
                List.iter visit_stmt stmts) arms
      | Ast.LetMatch (_, _, _, subject, arms) ->
          visit_expr subject;
          List.iter (function
            | Ast.ArmVariant (_, _, _, stmts) | Ast.ArmWild stmts | Ast.ArmMiss stmts
            | Ast.ArmIntLit (_, stmts) | Ast.ArmByteSliceLit (_, stmts) ->
                List.iter visit_stmt stmts) arms
      | Ast.StaticAssert _
      | Ast.Break | Ast.Continue -> ()
    in
    List.iter visit_stmt body;
    (!callees, !direct_effects, !direct_effect_origins, !indirect_effects,
     !contains_unsafe, !has_unknown_indirect_call)
  in
  let effect_summaries = List.fold_left (fun summaries -> function
    | Ast.FuncDef f ->
        StringMap.add (overload_key f.name f.params)
          (summarize_effect_body f.body) summaries
    | _ -> summaries
  ) StringMap.empty prog in
  let explicit_effect eff = StringMap.fold (fun key effects found ->
    match effects with
    | Some effects when List.mem eff effects -> StringSet.add key found
    | _ -> found
  ) declared_effects StringSet.empty in
  let explicit_unsafe = StringMap.fold (fun key effects unsafe ->
    match effects with
    | Some effects when List.mem "unsafe" effects -> StringSet.add key unsafe
    | _ -> unsafe
  ) declared_effects StringSet.empty in
  let close_property seed direct_property =
    let rec loop current =
      let next = StringMap.fold
        (fun caller (callees, direct_effects, _, indirect_effects,
                     direct_unsafe, unknown_indirect) acc ->
        if direct_property direct_effects indirect_effects direct_unsafe
             unknown_indirect
           || StringSet.exists (fun callee -> StringSet.mem callee acc) callees
        then StringSet.add caller acc
        else acc
      ) effect_summaries current in
      if StringSet.equal current next then current else loop next
    in
    loop seed
  in
  let operational_effects = Effect_rules.effect_free_forbidden in
  let compositional_effects = List.filter (fun name -> name <> "unsafe")
      Effect_rules.propagating in
  let closed_effects = List.map (fun eff ->
    (eff, close_property (explicit_effect eff)
      (fun direct indirect _ _ ->
        StringSet.mem eff direct || StringSet.mem eff indirect))
  ) compositional_effects in
  let closed_effect eff = List.assoc eff closed_effects in
  let may_unsafe = close_property explicit_unsafe
    (fun _ indirect direct_unsafe _ ->
      direct_unsafe || StringSet.mem "unsafe" indirect) in
  let may_reach_unknown = close_property StringSet.empty
    (fun _ _ _ unknown_indirect -> unknown_indirect) in
  let exception_roots = StringMap.fold (fun key effects roots ->
    match effects with
    | Some effects when List.mem "exception" effects -> StringSet.add key roots
    | _ -> roots
  ) declared_effects StringSet.empty in
  let display_effect_key key = Option.value
    (StringMap.find_opt key effect_names) ~default:key in
  let rec find_effect_path eff visited key =
    if StringSet.mem key visited then None
    else if StringSet.mem key (explicit_effect eff) then
      Some [display_effect_key key]
    else
      let visited = StringSet.add key visited in
      match StringMap.find_opt key effect_summaries with
      | Some (_, direct, origins, _, _, _) when StringSet.mem eff direct ->
          Some [display_effect_key key;
            Option.value (StringMap.find_opt eff origins)
              ~default:("<intrinsic !{" ^ eff ^ "}>")]
      | Some (_, _, _, indirect, _, _) when StringSet.mem eff indirect ->
          Some [display_effect_key key;
            Printf.sprintf "<indirect call !{%s}>" eff]
      | Some (callees, _, _, _, _, _) ->
          let rec search = function
            | [] -> None
            | callee :: rest ->
                if StringSet.mem callee
                     (if eff = "unsafe" then may_unsafe else closed_effect eff) then
                  (match find_effect_path eff visited callee with
                   | Some path -> Some (display_effect_key key :: path)
                   | None -> search rest)
                else search rest
          in
          search (StringSet.elements callees)
      | None -> None
  in
  let rec find_unknown_path visited key =
    if StringSet.mem key visited then None
    else
      let visited = StringSet.add key visited in
      match StringMap.find_opt key effect_summaries with
      | Some (_, _, _, _, _, true) ->
          Some [display_effect_key key; "<indirect call>"]
      | Some (callees, _, _, _, _, false) ->
          let rec search = function
            | [] -> None
            | callee :: rest ->
                if StringSet.mem callee may_reach_unknown then
                  (match find_unknown_path visited callee with
                   | Some path -> Some (display_effect_key key :: path)
                   | None -> search rest)
                else search rest
          in
          search (StringSet.elements callees)
      | None -> None
  in
  (* Check concrete values at explicit contracts and at the actual initial
     row of inferred destinations. Nonempty declarations are not closed
     upper bounds on ordinary direct calls: the
     existing call-graph closure, including unknown indirect calls, decides
     whether each saved flow was sound. Checking after inference also covers
     forward definitions, recursive helpers and global initializers. *)
  let check_function_value_effects (loc, source, source_row, destination, destination_row, writable) =
    let reaches key eff = StringSet.mem key
      (if eff = "unsafe" then may_unsafe else closed_effect eff) in
    let unknown = function
      | Some key -> StringSet.mem key may_reach_unknown
      | None -> false in
    let expected_unknown = unknown destination in
    let actual eff = match source with
      | Some key -> reaches key eff
      | None -> List.mem eff source_row in
    let allowed eff = expected_unknown || match destination with
      | Some key -> reaches key eff
          || (eff = "no_handler_lock" && reaches key "may_block")
      | None -> List.mem eff destination_row
          || (eff = "no_handler_lock" && List.mem "may_block" destination_row) in
    let unexpected = List.filter (fun eff -> actual eff && not (allowed eff))
      Effect_rules.propagating in
    let source_name = Option.fold ~none:"<contracted value>"
      ~some:display_effect_key source in
    let invariant = if writable then
      "function-pointer effect contracts are invariant behind writable pointers: "
      else "" in
    if unexpected <> [] then begin
      let eff = List.hd unexpected in
      let path = Option.bind source (find_effect_path eff StringSet.empty)
        |> Option.value ~default:[source_name] in
      raise (TypeError (loc, Printf.sprintf
        "%sfunction pointer '%s' may have effect%s %s, which the destination contract does not allow (via %s)"
        invariant source_name (if List.length unexpected = 1 then "" else "s")
        (String.concat ", " unexpected) (String.concat " -> " path)))
    end;
    if unknown source && not expected_unknown then begin
      let path = Option.bind source (find_unknown_path StringSet.empty)
        |> Option.value ~default:[source_name; "<indirect call>"] in
      raise (TypeError (loc, Printf.sprintf
        "%sfunction pointer '%s' has unknown effects via %s; cannot verify the explicit destination contract"
        invariant source_name (String.concat " -> " path)))
    end
  in
  let effect_contract_errors = List.filter_map (fun obligation ->
    try check_function_value_effects obligation; None
    with TypeError (loc, message) -> Some (loc, message))
    (List.sort_uniq compare (List.rev !function_effect_obligations)) in
  (match effect_contract_errors with
   | [] -> ()
   | [(loc, message)] -> raise (TypeError (loc, message))
   | errors -> raise (MultiTypeError errors));
  let find_exception_reentry_path root =
    let rec search visited key =
      if StringSet.mem key visited then None
      else
        let visited = StringSet.add key visited in
        match StringMap.find_opt key effect_summaries with
        | None -> None
        | Some (callees, _, _, _, _, _) ->
            let rec search_callees = function
              | [] -> None
              | callee :: rest ->
                  if StringSet.mem callee exception_roots then
                    Some [display_effect_key key; display_effect_key callee]
                  else
                    (match search visited callee with
                     | Some path -> Some (display_effect_key key :: path)
                     | None -> search_callees rest)
            in
            search_callees (StringSet.elements callees)
    in
    search StringSet.empty root
  in
  (* GitHub issue #638: a `preempt_off` block is a region in which the
     kernel must not be switched away from its CPU, so nothing reached from
     it may block. The block is checked like an `interrupt` root: its own
     calls are summarized as a body, may_block must not be reachable from
     them, and a call with unknown effects is rejected rather than guessed
     safe. Callers of a function that takes the CpuHere are themselves
     inside a block, so the function's callees are covered through it. *)
  let check_preempt_off_block owner (loc : Ast.loc) body =
    let (callees, direct, _, indirect, _, unknown) =
      summarize_effect_body body in
    let fail detail = raise (TypeError (loc, Printf.sprintf
      "preempt_off block in function '%s' %s; preemption stays disabled \
       for the whole block, so nothing in it may block" owner detail)) in
    (* #1350: no_handler_lock split off may_block; the block still refuses
       both, so the split accepts no new program. *)
    let barred = ["may_block"; "no_handler_lock"] in
    if List.exists (fun e -> StringSet.mem e direct) barred then
      fail "may block directly"
    else if List.exists (fun e -> StringSet.mem e indirect) barred then
      fail "may block through an indirect call with !{may_block}"
    else begin
      List.iter (fun eff ->
        StringSet.iter (fun callee ->
          if StringSet.mem callee (closed_effect eff) then
            let path = Option.value
              (find_effect_path eff StringSet.empty callee)
              ~default:[display_effect_key callee] in
            fail ("may block via " ^ String.concat " -> " path)) callees) barred;
      if unknown then fail "reaches a call with unknown effects"
      else
        StringSet.iter (fun callee ->
          if StringSet.mem callee may_reach_unknown then
            let path = Option.value (find_unknown_path StringSet.empty callee)
              ~default:[display_effect_key callee; "<indirect call>"] in
            fail ("reaches a call with unknown effects via "
                  ^ String.concat " -> " path)) callees
    end
  in
  let authority_returners = match Per_cpu_registry.authority_name () with
    | None -> StringSet.empty
    | Some authority ->
        let rec mentions (t : Ast.type_expr) = match t with
          | Ast.TypeNamed n -> n = authority
          | Ast.TypeArray (t, _) | Ast.TypeSingleton (t, _)
          | Ast.TypeRefined (_, _, t, _) | Ast.TypeExists (_, _, t) -> mentions t
          | Ast.TypeTuple ts -> List.exists mentions ts
          | _ -> false
        in
        List.fold_left (fun acc -> function
          | Ast.FuncDef { name; ret_type = Some ty; _ } when mentions ty ->
              StringSet.add name acc
          | _ -> acc) StringSet.empty prog
  in
  let returns_authority owner = StringSet.mem owner authority_returners in
  let rec preempt_off_stmts owner stmts = List.iter (preempt_off_stmt owner) stmts
  and preempt_off_stmt owner (st : Ast.stmt) =
    match st.desc with
    | Ast.Block ({ desc = Ast.Let (_, _, _, Some { desc = Ast.Call (name, []);
                                                   loc = call_loc }, _); _ }
                 :: _ as body)
      when name = Per_cpu_registry.preempt_off_mint_name
           && Per_cpu_registry.is_preempt_off_mint call_loc ->
        check_preempt_off_block owner st.loc body;
        if returns_authority owner then
          raise (TypeError (st.loc, Printf.sprintf
            "function '%s' cannot return the CPU authority: it is valid \
             only inside the preempt_off block that minted it" owner));
        preempt_off_stmts owner body
    | Ast.Block b | Ast.UnsafeBlock b | Ast.While (_, b)
    | Ast.For (_, _, _, _, b) | Ast.ForEach (_, _, b) -> preempt_off_stmts owner b
    | Ast.If (_, yes, no) -> preempt_off_stmts owner yes; preempt_off_stmts owner no
    | Ast.Match (_, arms) | Ast.LetMatch (_, _, _, _, arms) ->
        List.iter (function
          | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b
          | Ast.ArmIntLit (_, b) | Ast.ArmByteSliceLit (_, b) ->
              preempt_off_stmts owner b) arms
    | _ -> ()
  in
  List.iter (function
    | Ast.FuncDef f -> preempt_off_stmts f.name f.body
    | _ -> ()) prog;
  (* GitHub issue #1350 slice 3: the recorded span calls whose callee may
     block, or reaches an unknown indirect call, are rejected, as the
     preempt_off block rejects them: a span keeps this task on its CPU, and a
     wait there can be for a holder preempted on the same core. A binding
     consumed on only some paths ("maybe-held") is rejected too. *)
  (* GitHub issue #1383: every rejected site is collected, and the error
     names the first at its own location and lists the rest by file and
     line, so a span is fixed in one pass rather than one call per build. *)
  let span_rejections = ref [] in
  List.iter (fun (call_loc, file, line, caller, callee, binding, definite, name) ->
    let path =
      (* GitHub issue #1387: the call's effects come from
         summarize_effect_body, the summary the preempt_off block and the
         effect closure read, not from a classifier of the span's own. The
         call is rebuilt without its arguments (each argument's own calls
         are recorded at their own sites) at its own location, so its
         resolved target and indirect-call row are the ones the summary
         keys by. An indirect call in the span holder decides by its own
         row (maintainer, 2026-11-06, #1350 (a)+(d)); interrupt_wait, which
         the old classifier did not see, now counts as a direct wait. *)
      let call = { Ast.desc = Ast.Call (name, []); loc = call_loc } in
      let (callees, direct, _, indirect, _, unknown) =
        summarize_effect_body [{ Ast.desc = Ast.Expr call; loc = call_loc }] in
      if StringSet.mem "may_block" direct then
        Some ("<" ^ name ^ " !{may_block}>")
      else if StringSet.mem "may_block" indirect then
        Some "<indirect call !{may_block}>"
      else if unknown then Some "unknown effects: <indirect call>"
      else
        let blocking = closed_effect "may_block" in
        match StringSet.min_elt_opt (StringSet.inter blocking callees),
              StringSet.min_elt_opt (StringSet.inter may_reach_unknown callees) with
        | Some c, _ ->
            Some (String.concat " -> " (Option.value
              (find_effect_path "may_block" StringSet.empty c)
              ~default:[display_effect_key c]))
        | None, Some c ->
            Some ("unknown effects: " ^ String.concat " -> " (Option.value
              (find_unknown_path StringSet.empty c)
              ~default:[display_effect_key c; "<indirect call>"]))
        | None, None -> None in
    match path with
    | Some path ->
        span_rejections := (call_loc, file, line, Printf.sprintf
          "function '%s' calls '%s' while PreemptOff '%s' is %s; a \
           PreemptOff span keeps the task on its CPU, so nothing called in \
           it may block (%s)" caller (display_effect_key callee) binding
          (if definite then "held" else "possibly held") path)
          :: !span_rejections
    | _ -> ()) (List.rev !span_call_table);
  (match List.rev !public_mint_rejections with
   | (loc, message) :: _ -> raise (TypeError (loc, message))
   | [] -> ());
  (match List.rev !span_rejections with
   | [] -> ()
   | (first_loc, _, _, first) :: rest ->
       let others = List.map (fun (_, file, line, text) ->
         Printf.sprintf "\n  also %s:%d: %s" file line text) rest in
       let summary = if rest = [] then "" else
         Printf.sprintf "\n  (%d rejected span calls in all)" (List.length rest + 1) in
       raise (TypeError (first_loc, first ^ String.concat "" others ^ summary)));
  (* GitHub issue #809: a bare mask. `msr_daifset_irq` reached with no
     IRQ-masking guard live (a plain disable_irq, or a mutex_irq_save whose
     flags are not yet restored) leaves IRQs masked for the rest of the
     flow, and a call reaching `requires_irq_unmasked` there is rejected.

     The state is (current, depth, saved). current is 0 where the point is
     not reached (after a `noreturn` call or a `while (true)` with no
     break), 1 unmasked, 2 possibly masked. A save -- mrs_daif, the read
     every save/restore pair in the kernel starts with -- opens a nesting
     level and, at the outermost one, records current in saved. A restore
     -- a function marked `restores_saved_irq`, which is the claim that
     marker already makes -- closes one: an inner restore leaves IRQs
     masked, since the outer save masked them, and the outermost puts back
     saved. Depth is capped at 3; deeper saves are judged masked until they
     unwind, an over-approximation, never a miss. msr_daifset_irq masks;
     msr_daifclr_irq unmasks. A function returning an `irq_masking_guard`
     or `lock_guard_<rank>_<name>` guard leaves the state alone, and so does
     a restore with no visible save, which pairs with such a guard: the
     guard rule in check_affine_func covers the span the guard is live,
     including a path where the acquire failed and returned no guard, which
     a flow summary could not tell apart. Branches join by maximum, and a
     loop body runs until stable.
     Every other function is summarized from its body for each entry state.
     An indirect call or a callee with no body leaves the state alone: this
     rule follows only the masks it can see. *)
  let requires_unmasked = closed_effect "requires_irq_unmasked" in
  let mask_guards, mask_restorers, mask_noreturn, mask_primitives =
    List.fold_left (fun (guards, restorers, noreturn, primitives) -> function
      | Ast.FuncDef f ->
          let key = overload_key f.name f.params in
          ((if has_annotation f.effects Effect_rules.irq_masking_guard_annotation
               || lock_annotation f.effects Effect_rules.lock_guard_annotation <> None
            then StringSet.add key guards else guards),
           (if has_annotation f.effects Effect_rules.restores_saved_irq_annotation
            then StringSet.add key restorers else restorers),
           (if has_annotation f.effects "noreturn"
            then StringSet.add key noreturn else noreturn),
           (* GitHub issue #920: a `masks_irq` function masks, whatever its
              body does to DAIF; it is read as msr_daifset_irq is. *)
           (if has_annotation f.effects Effect_rules.masks_irq_annotation
            then StringSet.add key primitives else primitives))
      | Ast.ExternFuncDef (name, params, _, effects, _)
        when has_annotation effects "noreturn" ->
          (guards, restorers, StringSet.add (overload_key name params) noreturn,
           primitives)
      | _ -> (guards, restorers, noreturn, primitives))
      (StringSet.empty, StringSet.empty, StringSet.empty, StringSet.empty) prog in
  let mask_bodies = List.fold_left (fun acc -> function
    | Ast.FuncDef f ->
        let key = overload_key f.name f.params in
        if StringSet.mem key mask_guards || StringSet.mem key mask_restorers
           || StringSet.mem key mask_primitives
        then acc else StringMap.add key f.body acc
    | _ -> acc) StringMap.empty prog in
  let mask_entries = List.concat_map (fun current ->
      List.concat_map (fun depth ->
        List.map (fun saved -> (current, depth, saved)) [1; 2]) [0; 1; 2; 3])
      [1; 2] in
  let mask_summaries = ref StringMap.empty in
  let mask_dead = (0, 0, 1) in
  let mask_join ((c1, d1, s1) as a) ((c2, d2, s2) as b) =
    if c1 = 0 then b else if c2 = 0 then a
    else (max c1 c2, max d1 d2, max s1 s2) in
  let mask_save (current, depth, saved) =
    if depth = 0 then (current, 1, current)
    else (current, min 3 (depth + 1), saved) in
  let mask_restore ((_, depth, saved) as state) =
    if depth = 0 then state
    else if depth = 1 then (saved, 0, saved) else (2, depth - 1, saved) in
  let mask_transfer target ((current, depth, saved) as state) =
    if current = 0 then state
    else if StringSet.mem target mask_noreturn then mask_dead
    else if target = Instr_spec.irq_save then mask_save state
    else if target = Instr_spec.irq_mask
            || StringSet.mem target mask_primitives then (2, depth, saved)
    else if target = Instr_spec.irq_unmask then (1, depth, saved)
    else if StringSet.mem target mask_restorers then mask_restore state
    else if StringSet.mem target mask_guards then state
    else match StringMap.find_opt target !mask_summaries with
      | Some outs -> List.assoc state outs
      | None -> if StringMap.mem target mask_bodies then mask_dead else state
  in
  let current_of (current, _, _) = current in
  let rec has_break stmts = List.exists (fun (s : Ast.stmt) -> match s.desc with
    | Ast.Break -> true
    | Ast.Block xs | Ast.UnsafeBlock xs -> has_break xs
    | Ast.If (_, yes, no) -> has_break yes || has_break no
    | Ast.Match (_, arms) | Ast.LetMatch (_, _, _, _, arms) ->
        List.exists (function
          | Ast.ArmVariant (_, _, _, xs) | Ast.ArmWild xs | Ast.ArmMiss xs
          | Ast.ArmIntLit (_, xs) | Ast.ArmByteSliceLit (_, xs) -> has_break xs) arms
    | _ -> false) stmts in
  (* on_masked_call receives the call and the callee whose transfer last
     raised the state to "possibly masked", for the diagnostic. *)
  let mask_deps = ref StringSet.empty in
  (* A call's resolved target and whether an indirect callee requires IRQs
     unmasked, read once per call site: the walks repeat for every entry
     state and round, and printing the location key dominated them (#917). *)
  let mask_call_cache = Hashtbl.create 1024 in
  let mask_call_info (e : Ast.expr) name =
    match Hashtbl.find_opt mask_call_cache (e.loc, name) with
    | Some info -> info
    | None ->
        let key = loc_key e.loc in
        let target = Option.value
          (StringMap.find_opt key !resolved_call_targets) ~default:name in
        let indirect_requires = match StringMap.find_opt key
            !resolved_indirect_call_effects with
          | Some (Some effects) -> List.mem "requires_irq_unmasked" effects
          | _ -> false in
        Hashtbl.add mask_call_cache (e.loc, name) (target, indirect_requires);
        (target, indirect_requires) in
  let mask_walk body entry on_masked_call =
    let returned = ref mask_dead in
    let jumps = ref (mask_dead, mask_dead) in
    let masker = ref Instr_spec.irq_mask in
    let rec expr state (e : Ast.expr) = match e.desc with
      | Ast.Call (name, args) ->
          let state = List.fold_left expr state args in
          let target, indirect_requires = mask_call_info e name in
          mask_deps := StringSet.add target !mask_deps;
          if current_of state = 2
             && (StringSet.mem target requires_unmasked || indirect_requires) then
            on_masked_call e name target !masker;
          let after = mask_transfer target state in
          if current_of after = 2 && current_of state <> 2 then masker := name;
          after
      | Ast.VariantCtor (_, _, x) | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x
      | Ast.Cast (_, x) | Ast.FieldGet (x, _) | Ast.Unsafe x -> expr state x
      | Ast.BinOp (_, a, b) | Ast.Assign (a, b) | Ast.Index (a, b) ->
          expr (expr state a) b
      | Ast.StructLit xs | Ast.TupleLit xs -> List.fold_left expr state xs
      | Ast.SliceOf (a, b, c) -> expr (expr (expr state a) b) c
      | _ -> state
    and stmts state xs = List.fold_left stmt state xs
    and arms state xs = List.fold_left (fun acc arm -> match arm with
      | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
      | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) ->
          mask_join acc (stmts state body)) mask_dead xs
    (* GitHub issue #1780: a loop's head joins the entry, the end of the
       body and every `continue`; the condition (if any) is walked again at
       each head; the exit joins the head after the condition and every
       `break`. Each loop keeps its own break/continue joins. *)
    and loop ?cond state body =
      let saved = !jumps in
      let rec go head =
        let head_c = match cond with Some c -> expr head c | None -> head in
        jumps := (mask_dead, mask_dead);
        let at_end = stmts head_c body in
        let (brk, cont) = !jumps in
        let next = mask_join head (mask_join at_end cont) in
        if next <> head then go next else mask_join head_c brk
      in
      let out = go state in
      jumps := saved; out
    and stmt state (s : Ast.stmt) = match s.desc with
      | Ast.Return (Some e) ->
          returned := mask_join !returned (expr state e); mask_dead
      | Ast.Return None -> returned := mask_join !returned state; mask_dead
      | Ast.Break ->
          let (b, c) = !jumps in jumps := (mask_join b state, c); mask_dead
      | Ast.Continue ->
          let (b, c) = !jumps in jumps := (b, mask_join c state); mask_dead
      | Ast.Expr e | Ast.LetTuple (_, e) | Ast.Yield e -> expr state e
      | Ast.Block xs | Ast.UnsafeBlock xs -> stmts state xs
      | Ast.Let (_, _, _, init, _) -> Option.fold ~none:state ~some:(expr state) init
      | Ast.If (c, yes, no) ->
          let state = expr state c in
          mask_join (stmts state yes) (stmts state no)
      | Ast.While ({ desc = Ast.BoolLit true; _ }, body) when not (has_break body) ->
          ignore (loop state body); mask_dead
      | Ast.While (c, body) -> loop ~cond:c state body
      | Ast.For (_, _, lo, hi, body) -> loop (expr (expr state lo) hi) body
      | Ast.ForEach (_, collection, body) -> loop (expr state collection) body
      | Ast.Match (subject, xs) | Ast.LetMatch (_, _, _, subject, xs) ->
          arms (expr state subject) xs
      | _ -> state
    in
    let at_end = stmts entry body in
    mask_join at_end !returned
  in
  let ignore_call _ _ _ _ = () in
  (* A walk reads other summaries only at its body's call targets (which
     mask_walk records in mask_deps), so a
     body none of whose targets changed since its last walk would give the
     same summary again and is skipped. The rounds, their order and the
     result are those of walking every body every round (#917: that was
     a tenth of a kernel compile). *)
  let clock = ref 0 in
  let changed_at = Hashtbl.create 256 in
  let walked_at = Hashtbl.create 256 in
  let walk_deps = Hashtbl.create 256 in
  let rec settle round =
    let changed = ref false in
    StringMap.iter (fun key body ->
      let stale = match Hashtbl.find_opt walked_at key with
        | None -> true
        | Some at -> StringSet.exists (fun target ->
            match Hashtbl.find_opt changed_at target with
            | Some c -> c > at | None -> false) (Hashtbl.find walk_deps key) in
      if stale then begin
      incr clock;
      Hashtbl.replace walked_at key !clock;
      mask_deps := StringSet.empty;
      let next = List.map (fun entry ->
        (entry, mask_walk body entry ignore_call)) mask_entries in
      Hashtbl.replace walk_deps key !mask_deps;
      if StringMap.find_opt key !mask_summaries <> Some next then begin
        mask_summaries := StringMap.add key next !mask_summaries;
        incr clock;
        Hashtbl.replace changed_at key !clock;
        changed := true
      end
      end) mask_bodies;
    if !changed then begin
      if round >= 1000 then
        raise (TypeError (Lexing.dummy_pos,
          "internal: the IRQ-mask summaries of #809 did not settle"));
      settle (round + 1)
    end
  in
  settle 0;
  if not (StringSet.is_empty requires_unmasked) then
    List.iter (function
      | Ast.FuncDef f ->
          ignore (mask_walk f.body (1, 0, 1) (fun (e : Ast.expr) name target masker ->
            let path = Option.value
              (find_effect_path "requires_irq_unmasked" StringSet.empty target)
              ~default:[display_effect_key target] in
            raise (TypeError (e.loc, Printf.sprintf
              "'%s' requires IRQs unmasked (via %s), but function '%s' may \
               have masked them with no guard earlier on this path (at the \
               call to '%s'); two cores retrying a world stop with IRQs \
               masked time each other out forever (#809). Unmask first, or \
               mask through an irq_masking_guard and release it before the \
               call"
              name (String.concat " -> " path) f.name masker))))
      | _ -> ()) prog;
  StringMap.iter (fun key effects_opt ->
    let effects = Option.value effects_opt ~default:[] in
    (match StringMap.find_opt key effect_summaries with
     | Some (_, _, _, _, true, _)
       when (Option.get (Effect_rules.find "unsafe")).declaration =
            Effect_rules.Local_required && not (List.mem "unsafe" effects) ->
         raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
           "function '%s' contains an unsafe expression but does not declare !{unsafe}"
           (display_effect_key key)))
     | _ -> ());
    let check_forbidden role =
      let rule = Option.get (Effect_rules.find role) in
      List.iter (fun eff ->
      if StringSet.mem key (closed_effect eff) then begin
        let path = Option.value (find_effect_path eff StringSet.empty key)
          ~default:[display_effect_key key] in
        let description = match eff with
          | "may_block" -> "may block"
          | "no_handler_lock" -> "takes a lock no handler may reach"
          | "allocates" -> "may allocate"
          | "locks" -> "may acquire a lock"
          | "logs" -> "may log"
          | "requires_irq_unmasked" ->
              "reaches a back-off that needs IRQs unmasked (#809), but \
               this root runs with IRQs masked,"
          | other -> "has effect " ^ other
        in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "%s function '%s' %s via %s" role
          (display_effect_key key) description (String.concat " -> " path)))
      end
    ) rule.excludes_reachable in
    if List.mem "nmi" effects then begin
      (* GitHub issue #920: the pseudo-NMI handler interrupts any section
         its own core masked, so a lock it took could be held below it. *)
      check_forbidden "nmi";
      if (Option.get (Effect_rules.find "nmi")).rejects_unknown_indirect
         && StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "nmi function '%s' reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end else if List.mem "interrupt" effects then begin
      check_forbidden "interrupt";
      if (Option.get (Effect_rules.find "interrupt")).rejects_unknown_indirect
         && StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "interrupt function '%s' reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end else if List.mem "exception" effects then begin
      check_forbidden "exception";
      if (Option.get (Effect_rules.find "exception")).rejects_unknown_indirect
         && StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "exception function '%s' reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end;
      if (Option.get (Effect_rules.find "exception")).forbids_reentry then
        (match find_exception_reentry_path key with
         | Some path ->
             raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
               "exception function '%s' may re-enter an exception root via %s"
               (display_effect_key key) (String.concat " -> " path)))
         | None -> ())
    end else if List.mem "devices_unmapped" effects then begin
      let rule = Option.get (Effect_rules.find "devices_unmapped") in
      List.iter (fun eff -> if StringSet.mem key (closed_effect eff) then begin
        let path = Option.value
          (find_effect_path eff StringSet.empty key)
          ~default:[display_effect_key key] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "function '%s' runs before the device map is built but reaches an IoHandle register via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end) rule.excludes_reachable;
      if rule.rejects_unknown_indirect && StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "function '%s' runs before the device map is built but reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end else if List.mem "mmu_off" effects then begin
      let mmu_off_rule = Option.get (Effect_rules.find "mmu_off") in
      List.iter (fun eff -> if StringSet.mem key (closed_effect eff) then begin
        let path = Option.value
          (find_effect_path eff StringSet.empty key)
          ~default:[display_effect_key key] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "MMU-off function '%s' requires the MMU via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end) mmu_off_rule.excludes_reachable;
      if mmu_off_rule.rejects_unknown_indirect && StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "MMU-off function '%s' reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end else if effects_opt = Some [] then begin
      List.iter (fun eff ->
        if StringSet.mem key (closed_effect eff) then begin
          let path = Option.value (find_effect_path eff StringSet.empty key)
            ~default:[display_effect_key key] in
          raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
            "function '%s' violates its explicit !{} effect-free contract: %s via %s"
            (display_effect_key key) eff (String.concat " -> " path)))
        end
      ) operational_effects;
      if StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "function '%s' cannot verify its explicit !{} effect-free contract: unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end
    (* GitHub issue #179 originally made an explicit effect contract
       (may_block/interrupt/exception/bare !{}) reject transitively
       reaching unsafe unless the contract also listed "unsafe" --
       REMOVED (see HISTORY.md's entry reversing this): unlike
       may_block/interrupt/exception, which are real control-flow/
       concurrency hazards a CALLER's own reasoning needs to compose
       with, unsafe here just means "one bounded, local proof was done
       by hand instead of by the type system." Mandating that it
       propagate through every explicitly-effect-declared caller in a
       real kernel (MMIO/syscalls/interrupts touch the outside world
       constantly) turned a single accepted-risk line into a forced
       rewrite of every explicit-contract function transitively above
       it -- confirmed concretely: marking kernel/lib/freelist.tkb's
       freelist_core_remove !{unsafe} required touching 9 files across
       process/page/address-space/tcp/fd_table before this reversal.
       --forbid-unsafe (bin/main.ml, unchanged) remains the opt-in,
       whole-program "prove zero unsafe anywhere" mode for a subtree
       that wants it; kernel/ does not enable it. The self-declaration
       requirement above (a function whose OWN body contains unsafe{}
       must say !{unsafe}) is unchanged -- that part is a local,
       zero-propagation, grep-visible marker at the definition site,
       not a composing effect. *)
  ) declared_effects;
  (* GitHub issue #920: the debug/crash stop. A `debug_stopped` root reaches
     no lock (excludes_reachable); every direct caller of a
     `starts_debug_stop` function is such a root; and such a root returns no
     linear value or variant, so the stop token it holds is spent inside. *)
  StringMap.iter (fun key effects_opt ->
    let effects = Option.value effects_opt ~default:[] in
    if List.mem "debug_stopped" effects then begin
      let rule = Option.get (Effect_rules.find "debug_stopped") in
      List.iter (fun eff ->
        if StringSet.mem key (closed_effect eff) then begin
          let path = Option.value (find_effect_path eff StringSet.empty key)
            ~default:[display_effect_key key] in
          raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
            "debug_stopped function '%s' has effect %s via %s; a core held \
             by the debug stop may own any lock (#920)"
            (display_effect_key key) eff (String.concat " -> " path)))
        end) rule.excludes_reachable;
      if StringSet.mem key may_reach_unknown then begin
        let path = Option.value (find_unknown_path StringSet.empty key)
          ~default:[display_effect_key key; "<indirect call>"] in
        raise (TypeError (StringMap.find key effect_locs, Printf.sprintf
          "debug_stopped function '%s' reaches a call with unknown effects via %s"
          (display_effect_key key) (String.concat " -> " path)))
      end
    end) declared_effects;
  let debug_starters = List.fold_left (fun acc -> function
    | Ast.FuncDef f when (match f.effects with
        | Some es -> List.mem Effect_rules.starts_debug_stop_annotation es
        | None -> false) -> StringSet.add (overload_key f.name f.params) acc
    | _ -> acc) StringSet.empty prog in
  List.iter (function
    | Ast.FuncDef f ->
        let key = overload_key f.name f.params in
        let declared = match f.effects with Some es -> es | None -> [] in
        let is_root = List.mem "debug_stopped" declared in
        let callees = Option.value (StringMap.find_opt key lock_callees)
          ~default:StringSet.empty in
        (match StringSet.choose_opt (StringSet.inter callees debug_starters) with
         | Some starter when not is_root ->
             raise (TypeError (f.def_loc, Printf.sprintf
               "function '%s' begins the debug stop through '%s' but does not \
                declare debug_stopped; once a held core may own any lock, the \
                stopping side must be checked to take none (#920)"
               f.name starter))
         | _ -> ());
        if is_root then begin
          let escapes = match f.ret_type with
            | Some (Ast.TypeNamed n | Ast.TypeIndexed (n, _))
              when Hashtbl.mem variant_kinds n -> true
            | Some ty -> is_linear_type ty
            | None -> false in
          if escapes then
            raise (TypeError (f.def_loc, Printf.sprintf
              "debug_stopped function '%s' may not return a linear value or a \
               variant carrying one: the debug stop token must be spent inside it (#920)"
              f.name))
        end
    | _ -> ()) prog;
  let functions = StringMap.mapi (fun key info ->
    let declared = match StringMap.find_opt key declared_effects with
      | Some (Some effects) -> effects
      | Some None | None -> []
    in
    let declared_roles = List.filter_map (fun rule ->
      if rule.Effect_rules.declaration_role && List.mem rule.name declared
      then Some rule.name else None) Effect_rules.rules in
    let effects =
      declared_roles
      @ List.filter (fun eff -> StringSet.mem key (closed_effect eff))
          compositional_effects
      @ (if StringSet.mem key may_unsafe then ["unsafe"] else [])
    in
    { info with effects }
  ) functions in
  (* Deferred until AFTER Pass 3, same reasoning as check_undetermined_lets
     for locals: a global's type can be pinned not only by another global
     (the `Var vname` cross-reference case above) but also by a FUNCTION
     BODY'S usage (`let g = 1; fn f() i32 { return g; }` -- g's type is
     only ever determined by f's own return-type unification, which Pass
     3 performs). Checking right after Pass 2 (as first attempted)
     rejected that as a false positive; checking here, after everything
     that could ever constrain a global has run, does not. LetDef now
     carries its own declaration loc (issue #108's private-global
     enforcement needed it), so this reports the real position instead of
     the Lexing.dummy_pos placeholder other whole-program global checks
     still use. *)
  List.iter (function
    | Ast.LetDef (name, None, _, _, _, _, loc) ->
        (match StringMap.find_opt name genv with
         | Some (ty, _) when is_undetermined ty ->
             raise (TypeError (loc, Printf.sprintf
               "cannot determine a concrete type for global '%s': add an \
                explicit type annotation (e.g. `: i32`) -- this language \
                does not default an undetermined integer type" name))
         | _ -> ())
    | _ -> ()
  ) prog;
  (* Issue #1249: a sizeof folded into a type position (by the parser, or
     by monomorphization for a generic `sizeof(T)`) never reaches the
     SizeOf case above, so give each fold the same `size-value` obligation
     here, or an omission row when z3 cannot recount its type. *)
  List.iter (fun (pos, ty, v) ->
    record_size_obligation senv pos ~rule:"size-value"
      ~claim:(Printf.sprintf "sizeof(%s) = %d" (size_claim_name ty) v) ty
      (fun size -> Printf.sprintf "(= %s %d)" size v))
    (List.rev !Types.parser_sizeof_folds);
  let enums = StringMap.map (fun (underlying, variants, _) ->
    { underlying; variants }
  ) eenv in
  let function_def_keys = List.fold_left (fun keys -> function
    | Ast.FuncDef f ->
        StringMap.add (loc_key f.def_loc) (overload_key f.name f.params) keys
    | _ -> keys
  ) StringMap.empty prog in
  {
    globals   = StringMap.map (fun (ty, _) -> to_ast ty) genv;
    functions;
    structs   = senv;
    enums;
    call_targets = !resolved_call_targets;
    function_values = !resolved_function_values;
    function_def_keys;
    separation_conditions;
    projected_init_requirements;
    sizeof_decisions = !sizeof_decisions;
    offsetof_decisions = !offsetof_decisions;
  }
