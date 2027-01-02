open Llvm
(* GitHub issue #1887: heap-safe replacements for upstream array bindings. *)
open Llvm_ext.Safe
open Ast

exception Error of string

(* Where the construct stands whose code generation raised [Error]: the
   innermost statement or declaration. None: the message says it itself, or
   nothing does (GitHub issue #2461). *)
let error_loc : Lexing.position option ref = ref None

let within loc f =
  try f () with
  | Error _ as failure ->
      if !error_loc = None && Ast.source_file_of_loc loc <> "" then error_loc := Some loc;
      raise failure

let context = global_context ()
(* GitHub issue #326: a ref, not a plain value, so gen_program can dispose
   and recreate it at the start of every compilation. bin/main.exe only ever
   calls gen_program once per process, so this was invisible there, but
   test/test_takibi.ml calls Llvm_gen.gen_program hundreds of times in one
   process -- without recreation, every codegen test accumulated into (and
   could observe or collide with) every earlier test's declarations. See
   the reset preamble in gen_program for the full set of module-scoped
   state (functions/global_vars/extern_symbols, target triple/datalayout,
   debug info) that must be recreated or reapplied in lockstep. *)
let the_module = ref (create_module context "takibi_module")
let builder = builder context

(* Counter for unique string literal global names *)
let str_counter = ref 0

(* Global tables -- populated during gen_program *)
(* Stores (ast_type, llvalue) for global variables *)
let global_vars : (string, Ast.type_expr * llvalue) Hashtbl.t = Hashtbl.create 16
(* Stores (function_lltype, llvalue) for declared functions *)
let functions   : (string, lltype * llvalue) Hashtbl.t = Hashtbl.create 16
(* Stores the return AST type for each function (needed when typing Call results) *)
let func_ret_ast_types : (string, Ast.type_expr) Hashtbl.t = Hashtbl.create 16
(* Stores the parameter AST types for each function (needed for function-as-value) *)
let func_param_ast_types : (string, Ast.type_expr list) Hashtbl.t = Hashtbl.create 16
let noreturn_functions : (string, unit) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #225: `extern symbol name;` declarations. Stores the opaque
   external llvalue for each; referencing the bare name in gen_expr always
   yields its address (ptrtoint), never a load -- there is no Takibi type
   for the pointee, only the symbol itself. *)
let extern_symbols : (string, llvalue) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #227 items 1/2: accumulates every raw, standalone
   assembly blob this compiler generates (the vector table, exception
   entry save/dispatch/restore sequences) into one buffer, flushed via a
   single `set_module_inline_asm` call at the end of gen_program --
   `set_module_inline_asm` REPLACES the module's inline asm rather than
   appending, and this OCaml LLVM binding has no append variant, so every
   producer of this kind of raw asm must share this one buffer rather than
   calling `set_module_inline_asm` itself. Reset at the start of each
   gen_program run, same as trap_sites -- this buffer is process-global but
   Llvm_gen.!the_module itself is now recreated per gen_program run too (see
   issue #326), so both need their own fresh start each time. *)
let raw_asm_buf = Buffer.create 512
let current_program_types : Types.program_types option ref = ref None

(* Compare the frontend's per-occurrence layout decision for a sizeof or
   offsetof node with the value codegen emits for that same node (issues
   #1249, #1545). No table entry is a separate refusal. *)
let check_layout_decision ~query decisions (e : Ast.expr) ~actual ~describe ~reject =
  Option.iter (fun types ->
    match Local_bindings.Expr_table.find_opt (decisions types) e with
    | Some (Some expected) when actual <> Some (Int64.of_int expected) ->
        reject (Printf.sprintf
          "%s frontend/backend disagreement at %s: inferred %d, %s"
          query (Types.loc_key e.loc) expected (describe ()))
    | Some _ -> ()
    | None ->
        reject (Printf.sprintf "missing frontend %s decision at %s"
          query (Types.loc_key e.loc))) !current_program_types

(* The integer type that inference settled for the operands of [e]
   (Types.operand_bases); None for another type, or for a caller without
   inferred types. *)
let operand_base (e : Ast.expr) =
  Option.bind !current_program_types (fun types ->
    match Local_bindings.Expr_table.find_opt types.Types.operand_bases e with
    | None -> None
    | Some ty ->
        match Type_inf.canon_ty ty with
        | TI8 | TI16 | TI32 | TI64 | TU8 | TU16 | TU32 | TU64
        | TIsize | TUsize as t -> Some (Types.to_ast t)
        | _ -> None)

(* The same for operands that hold their bytes in wire order. *)
let wire_operand_base (e : Ast.expr) =
  Option.bind !current_program_types (fun types ->
    match Local_bindings.Expr_table.find_opt types.Types.operand_bases e with
    | None -> None
    | Some ty ->
        match Type_inf.canon_ty ty with
        | TU16Be -> Some Ast.TypeU16Be
        | TU32Be -> Some Ast.TypeU32Be
        | _ -> None)

(* The base as a hint for literals; a narrow operand is computed at i32. *)
let wide_operand_base e = match operand_base e with
  | Some (TypeI32 | TypeI64 | TypeU32 | TypeU64 | TypeIsize | TypeUsize) as t -> t
  | _ -> None

let check_sizeof_decision e =  check_layout_decision ~query:"sizeof" (fun types -> types.Types.sizeof_decisions) e

let check_offsetof_decision e =
  check_layout_decision ~query:"offsetof" (fun types -> types.Types.offsetof_decisions) e

(* GitHub issue #1546: a deferred packed offsetof has no frontend figure,
   so the emitted DataLayout offset itself is the decision z3 recounts
   from the declaration (Type_inf stored the recount at its position). *)
let check_deferred_offset (e : Ast.expr) (offset : int64) =
  match Hashtbl.find_opt Range_obligation.deferred_offsets e.loc with
  | Some (sname, field, recount) ->
      Range_obligation.record_offset_value e.loc ~sname ~field ~recount
        (Int64.to_int offset)
  | None -> ()

(* GitHub issue #1564: the same for a sizeof deferred to the target layout
   (pointer-width fields, unpacked structs): the emitted DataLayout size is
   the decision z3 recounts from the declaration. *)
let check_deferred_size (e : Ast.expr) (size : int64) =
  match Hashtbl.find_opt Range_obligation.deferred_sizes e.loc with
  | Some (name, recount) ->
      Range_obligation.record_size_value e.loc ~name ~recount (Int64.to_int size)
  | None -> ()

(* GitHub issue #1580: the alignment code generation emits for alignof. *)
let check_deferred_align (e : Ast.expr) (align : int) =
  match Hashtbl.find_opt Range_obligation.deferred_aligns e.loc with
  | Some (name, recount) ->
      Range_obligation.record_align_value e.loc ~name ~recount align
  | None -> ()
(* Struct type registry: name -> LLVM struct lltype *)
let struct_lltypes : (string, lltype) Hashtbl.t = Hashtbl.create 8
(* Struct field registry: name -> ordered [(field_name, field_ast_type)] *)
let struct_fields  : (string, (string * Ast.type_expr) list) Hashtbl.t = Hashtbl.create 8
(* Struct type-level alignment registry: name -> N (set when struct has align(N)) *)
let struct_alignments : (string, int) Hashtbl.t = Hashtbl.create 4
(* GitHub issue #2075: every tuple type that was lowered, so that
   Type_layout.check_against_codegen can compare its layout. *)
let lowered_tuples : (Ast.type_expr list, unit) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #362: AST field position -> LLVM member position. They
   differ whenever inter-field alignment padding was emitted, so every
   GEP has to go through this rather than counting declared fields. *)
let struct_llvm_field_index : (string, int array) Hashtbl.t = Hashtbl.create 8
(* Struct packed-ness registry: name -> is_packed. Used only by
   const_type_size/const_field_offset below (GitHub issue #77) -- every
   other codegen use of "is this struct packed" already goes through
   struct_lltypes (packed_struct_type vs. struct_type), so this table
   exists solely to let those two OCaml-arithmetic helpers answer the
   question without touching LLVM at all, mirroring type_inf.ml's senv. *)
let struct_is_packed : (string, bool) Hashtbl.t = Hashtbl.create 8

(* Erased views are checked as affine/linear resources by type_inf.ml but
   have no LLVM storage or ABI component. *)
let erased_view_names : (string, unit) Hashtbl.t = Hashtbl.create 8

(* Closed runtime variants are nominal at the source level.  The source
   declaration table is populated before any function signature is lowered;
   the LLVM layout and per-case table are populated after structs/enums. *)
let variant_defs :
    (string, (string * Ast.type_expr option) list) Hashtbl.t =
  Hashtbl.create 8

type variant_case_layout = {
  variant_tag : int;
  variant_payload : Ast.type_expr option;
  variant_payload_field : int option;
}

let variant_lltypes : (string, lltype) Hashtbl.t = Hashtbl.create 8
let variant_cases_tbl :
    (string, (string * variant_case_layout) list) Hashtbl.t =
  Hashtbl.create 8

(* GitHub issue #732: the instance a generic variant's constructor or
   case name was checked at, or the name itself for an ordinary variant. *)
let generic_variant_instance_at loc name =
  match Type_inf.generic_variant_site_instance loc with
  | Some (generic, targs) when generic = name ->
      Generic_variant.instance_name generic targs
  | _ -> name

let assert_codegen_table_empty name table =
  let size = Hashtbl.length table in
  if size <> 0 then
    raise (Error (Printf.sprintf
      "BUG: per-program Llvm_gen.%s retained %d entries after reset" name size))

let rec resolve_special_type = function
  | TypePtr t -> TypePtr (resolve_special_type t)
  | TypeIo t -> TypeIo (resolve_special_type t)
  | TypeArray (t, n) -> TypeArray (resolve_special_type t, n)
  | TypeFn (args, ret, effects) ->
      TypeFn (List.map resolve_special_type args,
              resolve_special_type ret, effects)
  | TypeRefined (lo, hi, base, bn) ->
      TypeRefined (lo, hi, resolve_special_type base, bn)
  | TypeMultiple (n, base) ->
      TypeMultiple (n, resolve_special_type base)
  | TypeSlice (t, n, a) -> TypeSlice (resolve_special_type t, n, a)
  | TypeBorrow t -> TypeBorrow (resolve_special_type t)
  | TypeBorrowMut t -> TypeBorrowMut (resolve_special_type t)
  | TypeSink t -> TypeSink (resolve_special_type t)
  | TypeAlignedPtr (n, t) -> TypeAlignedPtr (n, resolve_special_type t)
  | TypeTuple ts -> TypeTuple (List.map resolve_special_type ts)
  | TypeSingleton (t, n) -> TypeSingleton (resolve_special_type t, n)
  | TypeExists (name, sort, body) ->
      TypeExists (name, resolve_special_type sort, resolve_special_type body)
  | t -> t

let rec is_erased_view_type = function
  | TypeView _ -> true
  | TypeExists (_, _, body) -> is_erased_view_type body
  | TypeBorrow t | TypeBorrowMut t | TypeSink t -> is_erased_view_type t
  | _ -> false

let rec runtime_payload_type = function
  | TypeExists (_, _, body) -> runtime_payload_type body
  | ty -> resolve_special_type ty

(* The declared cases of each generic variant, for the type of a match
   binder. *)
let generic_variant_cases :
    (string, string list * (string * Ast.type_expr option) list) Hashtbl.t =
  Hashtbl.create 8

(* GitHub issue #2299: a binder has the payload type of the instance that the
   checker matched here. The shared layout definition knows no range. *)
let match_payload_type match_loc cname schema =
  match Type_inf.generic_variant_site_instance match_loc with
  | None -> runtime_payload_type schema
  | Some (generic, targs) ->
      match Hashtbl.find_opt generic_variant_cases generic with
      | Some (params, cases) when List.length params = List.length targs ->
          (match List.assoc_opt cname cases with
           | Some (Some payload) -> runtime_payload_type
               (Generic_variant.substitute (List.combine params targs) payload)
           | _ -> runtime_payload_type schema)
      | _ -> runtime_payload_type schema

let variant_case vtype cname =
  match Hashtbl.find_opt variant_cases_tbl vtype with
  | None -> raise (Error (Printf.sprintf "Unknown variant: %s" vtype))
  | Some cases ->
      (match List.assoc_opt cname cases with
       | Some layout -> layout
       | None -> raise (Error (Printf.sprintf
           "Unknown variant case %s::%s" vtype cname)))

(* This value never enters an alloca, call operand, return instruction, or
   global. It only satisfies gen_expr's internal `(type, llvalue)` shape while
   the type checker carries the real permission in Delta. *)
let erased_view_value () = undef (i1_type context)

(* Mirrors lib/type_inf.ml's const_type_size/const_field_offset exactly
   (GitHub issue #77 -- sync rule, change together). Operates purely on
   Ast.type_expr + struct_fields/struct_is_packed/struct_alignments,
   never on Llvm_target.DataLayout, so its answer for "is this value
   target-independent" matches type_inf.ml's decision by construction --
   codegen must never claim a wider class of sizeof/offsetof expressions
   provable than type inference already did (see SizeOf/OffsetOf's
   gen_expr case below, which cross-checks this against the real
   DataLayout-computed value and raises a BUG error on any disagreement,
   the same "codegen re-verifies rather than trusts" discipline this
   file already uses for SliceOf). *)
let rec const_type_size (ty : Ast.type_expr) : int option =
  match ty with
  | Ast.TypeBool | Ast.TypeU8 | Ast.TypeI8 -> Some 1
  | Ast.TypeU16 | Ast.TypeI16 | Ast.TypeU16Be -> Some 2
  | Ast.TypeU32 | Ast.TypeI32 | Ast.TypeU32Be | Ast.TypeSrcLoc -> Some 4
  | Ast.TypeU64 | Ast.TypeI64 -> Some 8
  | Ast.TypeArray (elem, n) ->
      (match const_type_size elem with
       | Some sz -> Some (sz * n)
       | None -> None)
  | Ast.TypeNamed name ->
      (match Hashtbl.find_opt struct_is_packed name, Hashtbl.find_opt struct_fields name with
       | Some true, Some fields when not (Hashtbl.mem struct_alignments name) ->
           List.fold_left (fun acc (_, fty) ->
             match acc, const_type_size fty with
             | Some a, Some b -> Some (a + b)
             | _ -> None
           ) (Some 0) fields
       | _ -> None)
  | _ -> None

let const_field_offset (sname : string) (field : string) : int option =
  match Hashtbl.find_opt struct_is_packed sname, Hashtbl.find_opt struct_fields sname with
  | Some true, Some fields when not (Hashtbl.mem struct_alignments sname) ->
      let rec go = function
        | [] -> None
        | (fname, _) :: _ when fname = field -> Some 0
        | (_, fty) :: rest ->
            (match const_type_size fty, go rest with
             | Some a, Some b -> Some (a + b)
             | _ -> None)
      in
      let offset = go fields in
      (* Fault control only (GitHub issue #1546): agrees with the widened
         lowering of Skew1546Both's first field, so this mirror check and
         the per-occurrence comparison both pass the common-mode error. *)
      if !Range_obligation.fault_lowered_offset && sname = "Skew1546Both" then
        (match fields with
         | (first, _) :: _ when first <> field -> Option.map succ offset
         | _ -> offset)
      else offset
  | _ -> None

(* The compile-time value of [e] as an operand of type [ty], folded at its
   base's width. Mirror of type_inf.ml's fold_at_ty (sync rule, #956): the
   range-propagation rules below and type inference fold through the same
   Type_inf.fold_at_ty, so they cannot disagree, and neither reads a raw
   Const_env.folded_value on a proof path (scripts/check_proof_fold_width.py). *)
let fold_at_ty ty (e : Ast.expr) : int option =
  Type_inf.fold_at_ty (Types.of_ast ty) e

(* Codegen mirror of type_inf.ml's static_slice_bound. Only layouts for
   which both phases can compute a target-independent value participate;
   SizeOf codegen separately cross-checks that value against DataLayout. *)
let static_slice_bound (e : Ast.expr) : int option =
  match fold_at_ty TypeUsize e with
  | Some _ as value -> value
  | None ->
      (match e.desc with
       | Ast.SizeOf ty -> const_type_size ty
       | Ast.OffsetOf (Ast.TypeNamed name, field) ->
           const_field_offset name field
       | _ -> None)

(* Target data layout -- set by setup_target; used for struct tail-padding computation *)
let target_data : Llvm_target.DataLayout.t option ref = ref None
(* GitHub issue #326: the raw triple/datalayout strings setup_target last
   applied, remembered so gen_program can reapply them to a freshly
   recreated Llvm_gen.the_module. Deliberately as sticky as target_data
   itself (see test/test_takibi.ml's "one-way-switch" comment) -- once a
   target is configured, every later gen_program call keeps using it. *)
let configured_target_triple = ref ""
let configured_datalayout_str = ref ""
let frame_pointers_enabled = ref false
let function_sections_enabled = ref false

(* Test processes compile many independent programs. Return the target-facing
   global state to the same unconfigured defaults a fresh compiler process has;
   the next gen_program recreates its module and therefore also drops the old
   module's triple and data layout. *)
let configured_cpu = ref ""

let reset_target () =
  target_data := None;
  configured_cpu := "";
  configured_target_triple := "";
  configured_datalayout_str := "";
  frame_pointers_enabled := false;
  function_sections_enabled := false;
  Target_info.reset ()
(* Enum underlying type registry: enum name -> underlying Ast type (u8/u16/u32/u64) *)
let enum_underlying  : (string, Ast.type_expr) Hashtbl.t = Hashtbl.create 8
(* Enum variant registry: enum name -> [(variant_name, discriminant_value)] *)
(* The constant of [value] at an integer type that holds it. *)
let const_exact ty value = const_of_int64 ty (Exact_int.pattern value) true

let enum_variants_tbl: (string, (string * Exact_int.integer) list) Hashtbl.t = Hashtbl.create 8
(* Non-exhaustive flag: enum name -> bool (true = has _ marker, int->enum cast skips trap) *)
let enum_nonexhaustive: (string, bool) Hashtbl.t = Hashtbl.create 8
(* Immutable global constant registry: name -> (declared_type, initializer_expr).
   Populated by gen_global as each global is processed, in source order, and
   consulted by eval_const's Cast/Var cases below so a later global's
   initializer can fold a reference to an earlier one (`let B: T = A;`) or a
   cast built on one (`let B: T = A as T;`). Only immutable globals with an
   initializer are recorded -- a `let mut` global's value can change at
   runtime, so it is never a compile-time constant, and looking it up here
   simply won't be found (giving a clear "not a compile-time constant" error
   rather than silently reading a stale value). Recording happens in source
   order with no forward-reference support, mirroring Const_env's existing
   array-size-constant mechanism. *)
let global_const_defs : (string, Ast.type_expr * Ast.expr) Hashtbl.t = Hashtbl.create 16
(* Immutable literal-list array initializers are separately retained for
   static_assert.  Only a direct StructLit whose elements are integer literals
   is recorded, so this does not grow into general global evaluation. *)
let global_literal_array_initializers : (string, Ast.expr list) Hashtbl.t =
  Hashtbl.create 16

(* -- Trap-site accounting (rejected by default) --------------------------------- *)
(* Every runtime trap check emitted by codegen (array/slice bounds, checked
   refined cast, exhaustive-enum cast, subslice, division/remainder) is
   recorded here with its source
   location. bin/main.ml reads this after gen_program: under the trap-site rejection a
   non-empty list is a compile error listing every unproven site.
   Recording happens at IR-generation time, i.e. it reflects exactly what the
   type system could not prove. This is deliberately independent of whether
   LLVM's optimizer would later fold a particular check away (see
   run_optimizations' correlated-propagation note): the trap-site rejection
   guarantee must stay deterministic across LLVM versions and pass behavior,
   so "the optimizer happened to remove it" never counts as proof. *)
let trap_sites : (Lexing.position * string) list ref = ref []
let record_trap loc what = trap_sites := (loc, what) :: !trap_sites

(* -- Stable frame chains (the default) ---------------------------- *)
(* This is an object-level code-generation contract, not a source-language
   property. The maintained kernel enables it so its debugger can consume
   AArch64's canonical [previous x29, saved x30] records without decoding
   LLVM prologues. Other targets keep LLVM's normal frame-pointer policy. *)
let set_frame_pointers enabled = frame_pointers_enabled := enabled

(* -- One section per object (the default) ------------------------ *)
(* GitHub issue #786: every defined function and global gets a section of its
   own, the -ffunction-sections / -fdata-sections equivalent, so the linker's
   --gc-sections removes whatever nothing reaches. Removing dead code is the
   linker's job; the compiler's whole-program analysis is for correctness
   checks. A function goes to .text.takibi.<name> with frame pointers kept (the
   kernel's generated-text range) and to .text.<name> otherwise; a global goes
   to .rodata./.bss./.data.<name> by its kind. An object that already names a
   section keeps it. Data objects use the same naming LLVM uses, so the name
   prefix gives the right section kind. *)
let set_function_sections enabled = function_sections_enabled := enabled

(* Mirrors type_inf.ml's unsafe_depth (sync rule): nesting depth of
   `unsafe { ... }` around the expression currently being generated.
   Consulted by the SliceOf codegen case (P4c-1) to decide whether an
   unprovable slice/array-base subslice's runtime check should be emitted
   (default, unchanged behavior) or skipped (inside unsafe -- an explicit
   unchecked assertion, same semantics as the pointer-base case). Reset
   per compilation for the same reason type_inf's counter is. *)
let unsafe_depth = ref 0

(* GitHub issue #315 follow-up: "unnecessary unsafe" detection. Every site
   below that already consults `unsafe_depth` to decide whether to elide a
   runtime check (or, for a raw-pointer subslice, to construct one at all)
   also calls `note_unsafe_use` exactly when that elision genuinely
   happened -- i.e. when the operation would NOT have been legal/checked
   without `unsafe`. `unsafe { ... }`/`unsafe { stmt* }` then compares
   `unsafe_use_marker` before and after generating each covered statement
   (or, for the expr form, the wrapped expr): no change means that
   statement never actually needed to be inside the unsafe scope. Mirrors
   `trap_sites`' own "accumulate a list, let bin/main.ml report it"
   pattern. bin/main.ml rejects compilation when this list is non-empty:
   an unsafe scope is an explicit trust boundary, so keeping a redundant one
   is not merely a style warning.

   Scoped to the categories llvm_gen.ml itself decides (single-element
   index elision, subslice-with-unprovable-bounds elision, raw-pointer
   slice construction) -- NOT the pure type-checker-level gates
   (`check_kinded_ptr_cast_needs_unsafe`/`check_aligned_ptr_cast_needs_unsafe`/
   `check_io_ptr_cast_needs_unsafe`/`check_io_ptr_literal_needs_unsafe` in
   type_inf.ml), which have no llvm_gen.ml codegen footprint to hook a
   note_unsafe_use() call into. GitHub issue #328 (2026-08-16): those now
   record their OWN "genuinely consumed unsafe" determination directly in
   type_inf.ml (Type_inf.type_checker_consumed_unsafe_at, populated by
   type_inf.ml's own before/after marker around every Unsafe/UnsafeBlock
   node -- see that ref's own comment for the full design). Both of this
   file's own report sites below (the Unsafe-expr case and the
   per-statement check just below it) OR that table's determination in
   alongside this file's own marker, so a site whose ONLY justification is
   one of those type-checker-only categories is not wrongly flagged
   unnecessary here. *)
let unsafe_use_marker = ref 0
let note_unsafe_use () = incr unsafe_use_marker
let unsafe_lint_active = ref false
let unnecessary_unsafe_sites : (Lexing.position * string) list ref = ref []
let record_unnecessary_unsafe loc what =
  unnecessary_unsafe_sites := (loc, what) :: !unnecessary_unsafe_sites

(* What stands in the expression form `unsafe { }`. *)
let in_unsafe_expr (e : Ast.expr) generate =
  incr unsafe_depth;
  let before_use = !unsafe_use_marker in
  let r = generate () in
  (* GitHub issue #328: OR in type_inf.ml's own determination for the
     type-checker-only categories (affine/linear/aligned/*io pointer
     casts) it can see but this codegen-side marker cannot -- without
     this, a site whose ONLY justification is one of those categories
     would be wrongly flagged unnecessary here, the exact bug class
     that motivated #328 (see its own history). *)
  if !unsafe_use_marker = before_use
     && not (Hashtbl.mem Type_inf.type_checker_consumed_unsafe_at e.loc) then
    record_unnecessary_unsafe e.loc
      "unsafe { } did not need to be here: nothing inside it actually \
       elided a check or asserted an otherwise-illegal construct";
  decr unsafe_depth;
  r

(* Human-readable type names for trap-site messages (Ast.show_type_expr's
   raw constructor dump is too noisy for a user-facing compile error). *)
let rec static_arg_str = function
  | StaticName n -> n
  | StaticGlobal (n, _) -> "&" ^ n
  | StaticInt n -> string_of_int n
  | StaticEnum (name, case) -> name ^ "::" ^ case
  | StaticAdd (a, b) -> static_arg_str a ^ " + " ^ static_arg_str b
  | StaticSub (a, b) -> static_arg_str a ^ " - " ^ static_arg_str b
  | StaticMul (a, b) -> "(" ^ static_arg_str a ^ ") * (" ^ static_arg_str b ^ ")"

let rec ty_str = function
  | TypeBool -> "bool"
  | TypeI8 -> "i8" | TypeI16 -> "i16" | TypeI32 -> "i32" | TypeI64 -> "i64"
  | TypeU8 -> "u8" | TypeU16 -> "u16" | TypeU32 -> "u32" | TypeU64 -> "u64"
  | TypeU16Be -> "u16be"
  | TypeU32Be -> "u32be"
  | TypeSrcLoc -> "SrcLoc"
  | TypeIsize -> "isize"
  | TypeUsize -> "usize"
  | TypeVoid  -> "void"
  | TypePtr t -> "*" ^ ty_str t
  | TypeIo  t -> "io " ^ ty_str t
  | TypeArray (t, n) -> Printf.sprintf "[%s; %d]" (ty_str t) n
  | TypeFn _  -> "fn(...)"
  | TypeNamed s -> s
  | TypeView (s, []) -> "view " ^ s
  | TypeView (s, args) ->
      let arg = static_arg_str in
      Printf.sprintf "view %s[%s]" s
        (String.concat ", " (List.map arg args))
  | TypeVariant (s, _, targs) -> Generic_variant.instance_name s targs
  | TypeExists (name, sort, body) ->
      Printf.sprintf "exists %s: %s. %s" name (ty_str sort) (ty_str body)
  | TypeIndexed (s, args) ->
      let arg = static_arg_str in
      Printf.sprintf "%s[%s]" s (String.concat ", " (List.map arg args))
  | TypeSingleton (t, arg) ->
      let n = static_arg_str arg in
      Printf.sprintf "%s @ %s" (ty_str t) n
  | TypeRefined (lo, hi, _, _) -> Printf.sprintf "{%d..<%d}" lo hi
  | TypeMultiple (n, base) ->
      Printf.sprintf "multiple(%d) %s" n (ty_str base)
  | TypeSlice (t, 0, _) -> Printf.sprintf "[]%s" (ty_str t)
  | TypeSlice (t, n, _) -> Printf.sprintf "[%s; %d..]" (ty_str t) n
  | TypeBorrow t -> "borrow " ^ ty_str t
  | TypeBorrowMut t -> "borrow mut " ^ ty_str t
  | TypeSink t -> "sink " ^ ty_str t
  | TypeRef t -> "&" ^ ty_str t
  | TypeRefMut t -> "&mut " ^ ty_str t
  | TypeAlignedPtr (n, t) -> Printf.sprintf "*align(%d) %s" n (ty_str t)
  | TypeTuple ts ->
      Printf.sprintf "(%s)" (String.concat ", " (List.map ty_str ts))
  | TypeKind -> "type"
  | TypeGenericInst (name, args) ->
      Printf.sprintf "%s(%s)" name (String.concat ", " (List.map ty_str args))
  | TypeIntLit n -> string_of_int n
  | TypeArraySym (t, _) -> Printf.sprintf "[%s; <sym>]" (ty_str t)
  | TypeSliceSym (t, _) -> Printf.sprintf "[%s; <sym>..]" (ty_str t)

(* ---- DWARF debug info (opt-in via -g; see enable_debug_info) ----
   Everything DI-related elsewhere in this file (gen_func / gen_stmt / gen_program)
   checks !debug_info_enabled first and is a no-op when -g was not passed. *)
let debug_info_enabled = ref false

(* The program's extern functions. An `inline` wrapper of one extern call is
   inlined in -g builds too: the assembly behind it may read its return
   address or its caller's frame, and must see the same caller in both
   builds (GitHub issue #2137). *)
let extern_names = ref Extern_call.Names.empty
let dibuilder_opt : Llvm_debuginfo.lldibuilder option ref = ref None
let di_compile_unit : Llvm.llmetadata option ref = ref None
(* GitHub issue #326: the primary_file enable_debug_info was first called
   with, remembered so gen_program can rebuild the DIBuilder/DICompileUnit
   against a freshly recreated Llvm_gen.the_module. debug_info_enabled is a
   one-way switch (see test/test_takibi.ml's DWARF test comment) -- once
   set, every later gen_program call must redo this setup, not just the
   first. *)
let debug_primary_file : string option ref = ref None
(* One DIFile per source filename: `takibi a.tkb b.tkb -o out.o` concatenates ASTs
   from different files, so each function's DISubprogram needs the DIFile that
   actually matches where it was written, not just the first input file.
   Keyed off the DIBuilder that created each entry, so it must be reset
   whenever setup_debug_info_for_module rebuilds the DIBuilder (issue #326) --
   a stale entry would hand a new DIBuilder metadata created by a now-gone
   one. *)
let di_files : (string, Llvm.llmetadata) Hashtbl.t = Hashtbl.create 8

(* One DIType cache per named aggregate/enum. Structs also keep a permanent
   forward declaration so self-referential pointer fields can terminate
   without requiring LLVM's temporary-node RAUW API, which the OCaml binding
   does not expose.

   Declared here rather than next to their only users, a thousand lines
   down, because setup_debug_info_for_module below has to CLEAR them: every
   value in them was minted by a DIBuilder, and that DIBuilder does not
   survive the module being recreated. A cache that does survive it hands
   the next module metadata belonging to the previous one's
   DICompileUnit, which LLVM's verifier rejects -- as invalid IR for some
   unrelated function, with nothing in the message pointing at debug info
   or at the program that ran before. *)
let di_struct_placeholders : (string, Llvm.llmetadata) Hashtbl.t =
  Hashtbl.create 8
let di_struct_types : (string, Llvm.llmetadata) Hashtbl.t = Hashtbl.create 8
let di_struct_in_progress : (string, unit) Hashtbl.t = Hashtbl.create 8
let di_enum_types : (string, Llvm.llmetadata) Hashtbl.t = Hashtbl.create 8
let di_slice_types : (string, Llvm.llmetadata) Hashtbl.t = Hashtbl.create 8

let di_file_for (dib : Llvm_debuginfo.lldibuilder) (filename : string) : Llvm.llmetadata =
  match Hashtbl.find_opt di_files filename with
  | Some f -> f
  | None ->
      (* Every DIFile's directory must be absolute. DWARF resolves a *relative*
         directory by joining it onto the DICompileUnit's own (single) comp_dir,
         so two files in different relative directories -- e.g. examples/common_qemu/uart.tkb
         and linux_user/fizzbuzz/fizzbuzz.tkb -- would otherwise get concatenated into
         one bogus path (observed: "examples/common/examples/fizzbuzz/fizzbuzz.tkb")
         by addr2line/llvm-dwarfdump. Making every directory absolute sidesteps
         comp_dir entirely. *)
      let abs_filename =
        if Filename.is_relative filename
        then Filename.concat (Sys.getcwd ()) filename
        else filename
      in
      let f = Llvm_debuginfo.dibuild_create_file dib
          ~filename:(Filename.basename abs_filename)
          ~directory:(Filename.dirname abs_filename) in
      Hashtbl.add di_files filename f;
      f

(* GitHub issue #326: builds (or rebuilds) the DIBuilder/DICompileUnit/module
   flags against the CURRENT Llvm_gen.the_module. Split out of
   enable_debug_info so gen_program can re-run exactly this setup every time
   it recreates the module, not just on debug_info_enabled's first flip.
   Requires debug_primary_file to already be set. *)
let setup_debug_info_for_module () =
  let primary_file = match !debug_primary_file with
    | Some f -> f
    | None -> raise (Error "BUG: setup_debug_info_for_module called before enable_debug_info")
  in
  (* Every cached llmetadata below belongs to the DIBuilder about to be
     replaced. Reset all of them, not just di_files. *)
  Hashtbl.reset di_files;
  Hashtbl.reset di_struct_placeholders;
  Hashtbl.reset di_struct_types;
  Hashtbl.reset di_struct_in_progress;
  Hashtbl.reset di_enum_types;
  Hashtbl.reset di_slice_types;
  let dib = Llvm_debuginfo.dibuilder !the_module in
  dibuilder_opt := Some dib;
  let file = di_file_for dib primary_file in
  let cu = Llvm_debuginfo.dibuild_create_compile_unit dib
      Llvm_debuginfo.DWARFSourceLanguageKind.C
      ~file_ref:file
      ~producer:"takibi"
      ~is_optimized:true
      ~flags:""
      ~runtime_ver:0
      ~split_name:""
      Llvm_debuginfo.DWARFEmissionKind.Full
      ~dwoid:0
      ~di_inlining:false
      ~di_profiling:false
      ~sys_root:""
      ~sdk:""
  in
  di_compile_unit := Some cu;
  (* Without these module flags LLVM silently strips all debug metadata again
     (a missing/mismatched "Debug Info Version" is treated as "no debug info"). *)
  add_module_flag !the_module ModuleFlagBehavior.Warning "Debug Info Version"
    (value_as_metadata (const_int (i32_type context) (Llvm_debuginfo.debug_metadata_version ())));
  add_module_flag !the_module ModuleFlagBehavior.Warning "Dwarf Version"
    (value_as_metadata (const_int (i32_type context) 4))

(* Enable DWARF line-table emission for the rest of this compilation.
   Called once from bin/main.ml when -g is passed, before gen_program runs.
   [primary_file] anchors the DICompileUnit; each function's own DISubprogram
   still points at its true source file via di_file_for. *)
let enable_debug_info (primary_file : string) =
  debug_info_enabled := true;
  debug_primary_file := Some primary_file;
  setup_debug_info_for_module ()

(* The way back off, which enable_debug_info used to not have.

   A compiler process passed -g once and never needs to un-pass it, so a
   one-way switch was true to how the CLI uses this. The test process is
   not a compiler process: it compiles a thousand independent programs, and
   with SHUFFLE_TESTS it compiles them in a different order every run. The
   -g test could once be "kept last" by registration order, but shuffling
   is exactly the thing that ignores registration order, so every codegen
   test after it in some shuffle inherited debug info it never asked for --
   and then LLVM's verifier rejected an unrelated function, naming a
   DILocalVariable belonging to a program that had finished running. That
   failure is reproducible only by seed, points at the wrong test, and says
   nothing about -g.

   So the switch goes both ways now, and `reset_target`'s neighbours in the
   test harness call this for the same reason they call that. *)
let disable_debug_info () =
  debug_info_enabled := false;
  debug_primary_file := None;
  dibuilder_opt := None;
  di_compile_unit := None;
  Hashtbl.reset di_files;
  Hashtbl.reset di_struct_placeholders;
  Hashtbl.reset di_struct_types;
  Hashtbl.reset di_struct_in_progress;
  Hashtbl.reset di_enum_types;
  Hashtbl.reset di_slice_types

(* Locals are either immutable SSA values or mutable alloca pointers *)
type local_binding =
  | Imm of Ast.type_expr * llvalue  (* direct SSA value -- no alloca *)
  | Mut of Ast.type_expr * llvalue  (* alloca pointer -- load/store *)

type local_env = {
  resolution : Local_bindings.resolution;
  visible : (string, Local_bindings.id) Hashtbl.t;
  values : (Local_bindings.id, local_binding) Hashtbl.t;
}

let local_find_opt locals name =
  match Hashtbl.find_opt locals.visible name with
  | Some id -> Hashtbl.find_opt locals.values id
  | None -> None

let local_find_expr_opt locals expr =
  match Local_bindings.id_for_expr locals.resolution expr with
  | Some id ->
      (match Hashtbl.find_opt locals.values id with
       | Some binding -> Some binding
       | None -> raise (Error
           "BUG: resolved local reference has no codegen storage"))
  | None -> None

let local_bind locals name id value =
  Hashtbl.replace locals.visible name id;
  Hashtbl.replace locals.values id value

let local_replace locals name value =
  match Hashtbl.find_opt locals.visible name with
  | Some id -> Hashtbl.replace locals.values id value
  | None -> raise (Error (Printf.sprintf
      "BUG: cannot replace unresolved local binding '%s'" name))

let local_remove locals name = Hashtbl.remove locals.visible name
let local_mem locals name = Hashtbl.mem locals.visible name

(* Module-level table for Mut binding narrowing from if-conditions.
   Compilation is single-threaded, so a module-level Hashtbl is safe.
   gen_expr cannot access locals directly, so type overrides are passed through here.
   GitHub issue #311: Index/AssignIndex's own idx_ty computation no longer
   treats this table as its primary source -- it now checks
   Type_inf.index_resolved_ty first (type-checking's own resolved proof for
   that exact index expression, keyed by location), falling back to this
   table only as a defensive net. Every OTHER consumer of this table
   (BinOp comparisons, Assign, Call arguments, Return, ...) is unaffected
   and still relies on it as before -- #311's own fix was deliberately
   scoped to Index/AssignIndex specifically (the one consumer that matters
   for trap-site soundness reporting), not a full replacement of this
   mechanism. *)
let narrowing_ctx : (string, Ast.type_expr) Hashtbl.t = Hashtbl.create 4

(* GitHub issue #296 codegen sync: type_inf.ml's own enclosing_future_writes
   (see that ref's comment) has an exact mirror here, discovered missing
   only after this issue had already shipped -- type_inf.ml's tyenv proved
   an early-return-guarded variable narrowed into the fallthrough (so a
   function CALL requiring that refined type compiled fine), but codegen's
   OWN, separate re-derivation of narrowing (narrowing_ctx/locals, since
   gen_expr has no access to type_inf's resolved tyenv) never got the same
   extension -- so an Index/AssignIndex consuming that same variable right
   after the guard still emitted (and, under the trap-site rejection, still reported)
   an unnecessary residual bounds check. Not a soundness bug (the emitted
   check simply never fires, since the value really is in range) but a
   real trap-site-visible regression from what the type system already
   proves. Same "written_names of the statements strictly after the one
   about to be processed" definition as type_inf.ml's ref; kept as a
   SEPARATE ref (not literally shared) because these are two independent
   passes over the same AST (type-checking fully completes before codegen
   starts), so type_inf.ml's own ref is stale/meaningless by the time
   codegen runs. *)
let enclosing_future_writes : string list ref = ref []
(* Endpoint facts need the narrower future kill set: writing `s[i]` does
   not change s's pointer or length. Populated alongside the broad set by
   run_stmts_with_future_writes after slice_rebind_names is available. *)
let enclosing_future_slice_rebinds : string list ref = ref []

(* Accumulates early-return-guard fallthrough narrowing (narrowing_ctx
   entries, and Imm `locals` entries) applied by an `If` statement anywhere
   in the CURRENT statement list, so that list's own enclosing scope (see
   run_stmts_with_future_writes, defined per-gen_func call alongside
   gen_stmt itself since both close over that call's own `locals` table)
   can restore them once its own iteration completes -- exactly the scope
   boundary type_inf.ml's tyenv threading provides for free by
   construction, that this file's shared-mutable-state model has to
   reconstruct explicitly. The `If` case is the only thing that ever
   pushes onto these; every other statement kind leaves both alone. *)
let pending_fallthrough_narrowing_ctx : (string * Ast.type_expr option) list ref = ref []
let pending_fallthrough_locals : (string * local_binding) list ref = ref []
let pending_fallthrough_slice_endpoints : (string * string option) list ref = ref []

(* Collect per-variable bounds from an if-condition for codegen narrowing.
   A comparison constrains `Var n` whenever the OTHER operand's static
   value range is known: an integer literal / Const_env constant (including
   addition/subtraction of those constants) is {k..<k+1}, and a variable
   whose binding (or active narrowing) is
   refined contributes its own range. The fact collapses to a CONSTANT at
   collection time -- still interval reasoning, no relational domain, and
   no new kill obligations (the constant was true when the condition
   executed; n's own kill is governed by written_names as before).
   Equality (`ihl == 20`) narrows to the operand's exact range.
   Sync rule: mirrors type_inf.ml's collect_bounds -- change together.
   Known conservative gap vs type_inf: refined GLOBALS and Mut-narrowed
   variables reached through arithmetic are not consulted here, so codegen
   may keep a check type_inf considered proven -- safe direction, shows up
   as a trap site; bind the value to an immutable local to fix. *)
(* GitHub issue #296 codegen sync: mirrors type_inf.ml's negate_cond
   exactly (same AST-level transform, no type-checking-specific state
   involved, so the logic is identical, not just similarly-shaped) --
   logical negation of a condition expression, for narrowing the
   fallthrough path after an early-return guard. De Morgan for And/Or,
   flipped comparisons for relational operators; any other shape returns
   None rather than guessing. Change together with type_inf.ml's copy. *)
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

(* GitHub issue #296 codegen sync: mirrors type_inf.ml's
   stmt_always_returns/stmt_list_always_returns exactly -- purely
   syntactic "does this statement list always return" check, conservative
   in the safe direction (a loop is never a terminator; any unlisted
   statement shape returns false). Change together with type_inf.ml's copy. *)
let rec stmt_always_returns (s : Ast.stmt) : bool = match s.desc with
  | Ast.Return _ -> true
  | Ast.If (_, yes, no) ->
      no <> [] && stmt_list_always_returns yes && stmt_list_always_returns no
  | Ast.Block body | Ast.UnsafeBlock body -> stmt_list_always_returns body
  | _ -> false
and stmt_list_always_returns stmts = List.exists stmt_always_returns stmts

(* True for unsigned primitive integer AST types -- an unsigned value is
   trivially >= 0, so a hi-only if-condition can still narrow it (GitHub
   issue #99) without an explicit, redundant `>= 0` conjunct. Sync rule:
   mirrors type_inf.ml's is_unsigned_ty (same primitive set, Ast.type_expr
   form instead of Types.ty). *)
let is_unsigned_ast_ty = function
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64 | Ast.TypeUsize
  | Ast.TypeMultiple (_, Ast.TypeUsize) -> true
  | _ -> false

let collect_bounds_cond (locals : local_env)
    (cond : Ast.expr) =
  let take_lo a b = match a, b with
    | Some x, Some y -> Some (max x y)
    | Some _, None -> a | None, _ -> b in
  let take_hi a b = match a, b with
    | Some x, Some y -> Some (min x y)
    | Some _, None -> a | None, _ -> b in
  let update name lo_opt hi_opt acc =
    let (pl, ph) = match Types.StringMap.find_opt name acc with
      | Some p -> p | None -> (None, None) in
    Types.StringMap.add name (take_lo lo_opt pl, take_hi hi_opt ph) acc
  in
  (* #956: a constant folds at the base of the variable it is compared
     with (sync rule with type_inf.ml's collect_bounds). *)
  let var_ty m = match Hashtbl.find_opt narrowing_ctx m with
    | Some t -> Some t
    | None ->
        (match local_find_opt locals m with
         | Some (Imm (t, _)) | Some (Mut (t, _)) -> Some t
         | None -> None) in
  let range_of ~against (e : Ast.expr) =
    match Option.bind (var_ty against) (fun t -> fold_at_ty t e) with
    | Some k -> Some (k, k + 1)
    | None ->
        (match e.desc with
         | Var m ->
             let refined = function
               | TypeRefined (a, b, _, _) -> Some (a, b)
               | _ -> None
             in
             (match Hashtbl.find_opt narrowing_ctx m with
              | Some t -> refined t
              | None ->
                  (match local_find_opt locals m with
                   | Some (Imm (t, _)) | Some (Mut (t, _)) -> refined t
                   | None -> None))
         | _ -> None)
  in
  (* n <op> rhs where rhs's range is {c..<d} (so c <= rhs <= d-1). *)
  let constrain_left op n (c, d) acc =
    match op with
    | Ge -> update n (Some c)       None           acc
    | Gt -> update n (Some (c + 1)) None           acc
    | Le -> update n None           (Some d)       acc
    | Lt -> update n None           (Some (d - 1)) acc
    | Eq -> update n (Some c)       (Some d)       acc
    | _ -> acc
  in
  (* lhs <op> n where lhs's range is {c..<d} -- mirrored constraints. *)
  let constrain_right op n (c, d) acc =
    match op with
    | Ge -> update n None           (Some d)       acc  (* n <= lhs *)
    | Gt -> update n None           (Some (d - 1)) acc  (* n <  lhs *)
    | Le -> update n (Some c)       None           acc  (* n >= lhs *)
    | Lt -> update n (Some (c + 1)) None           acc  (* n >  lhs *)
    | Eq -> update n (Some c)       (Some d)       acc
    | _ -> acc
  in
  (* GitHub issue #1936 (sync rule with type_inf.ml's collect_bounds):
     `n != k` narrows only when k is an end of n's range as held. *)
  let binding_range n = match var_ty n with
    | Some (TypeRefined (a, b, _, _)) -> Some (Some a, Some b)
    | Some t when is_unsigned_ast_ty t -> Some (Some 0, None)
    | _ -> None in
  let constrain_ne n (c, d) acc =
    if d <> c + 1 then acc
    else match binding_range n with
      | Some (Some lo, _) when lo = c -> update n (Some (c + 1)) None acc
      | Some (_, Some hi) when hi = d -> update n None (Some c) acc
      | _ -> acc
  in
  let rec go e acc = match e.desc with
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
  go cond Types.StringMap.empty

(* GitHub issue #1714: the names whose address the current function takes
   anywhere. The three apply_*narrowing functions below never narrow one: a
   write through a pointer made before the condition does not name the
   variable. Set by gen_func; type_inf.ml's address_taken_names is the same
   list for the same reason (sync rule). *)
let address_taken_names : string list ref = ref []

(* Temporarily narrow Imm locals based on condition bounds.
   Only Imm (immutable) bindings are narrowed; Mut bindings are skipped.
   Returns saved bindings for restoration after the then-branch.
   [killed] is the branch body's Ast.written_names: an Imm binding cannot
   be assigned or aliased, but the body can REBIND the name (let / for
   counter), and the narrowed entry must not leak into that fresh binding's
   uses -- so killed names are skipped here too. *)
let apply_narrowing (locals : local_env)
    (cond : Ast.expr) (killed : string list) =
  let killed = !address_taken_names @ killed in
  let bounds = collect_bounds_cond locals cond in
  let saved =
    Types.StringMap.fold (fun name (lo_opt, hi_opt) saved ->
      if List.mem name killed then saved
      else match local_find_opt locals name with
      | Some (Imm (TypeSlice _, _)) -> saved  (* handled below *)
      | Some (Imm (TypeRefined (elo, ehi, base, _), v) as old) ->
          (* Already refined (sync rule with type_inf.ml's
             narrow_from_cond): INTERSECT, don't just overwrite --
             needed so an if-condition that's true but WIDER than an
             already-proven fact (e.g. a redundant re-check) can never
             discard precision codegen would otherwise disagree with
             type_inf about. GitHub issue #99: a hi-only condition
             (lo_opt = None) still narrows, falling back to the
             already-proven `elo`. *)
          (match lo_opt, hi_opt with
           | Some lo, Some hi -> local_replace locals name (Imm (TypeRefined (max lo elo, min hi ehi, base, None), v)); (name, old) :: saved
           | None, Some hi    -> local_replace locals name (Imm (TypeRefined (elo, min hi ehi, base, None), v)); (name, old) :: saved
           | Some lo, None    -> local_replace locals name (Imm (TypeRefined (max lo elo, ehi, base, None), v)); (name, old) :: saved
           | None, None       -> saved)
      | Some (Imm (((TypeI8|TypeI16|TypeI32|TypeI64|TypeIsize
                    |TypeU8|TypeU16|TypeU32|TypeU64|TypeUsize) as base), v) as old) ->
          (* Any plain primitive integer type can be narrowed, not
             just TypeI32 (sync rule with type_inf.ml's
             narrow_from_cond) -- the variable's OWN type becomes the
             refined range's base. GitHub issue #99: an unsigned base
             with no lo_opt defaults to 0. *)
          let lo_opt = match lo_opt with
            | Some _ -> lo_opt
            | None -> if is_unsigned_ast_ty base then Some 0 else None
          in
          (match lo_opt, hi_opt with
           | Some lo, Some hi ->
               local_replace locals name (Imm (TypeRefined (lo, hi, base, None), v));
               (name, old) :: saved
           | _ -> saved)
      | _ -> saved
    ) bounds []
  in
  (* Slice minimum-length narrowing (`if (s.len >= K)`) for Imm slice
     bindings. type_inf.ml's narrow_from_cond consumes the same
     Ast.slice_len_mins (sync rule). *)
  List.fold_left (fun saved (name, k) ->
    if List.mem name killed then saved
    else match local_find_opt locals name with
      | Some (Imm (TypeSlice (el, m, acc), v) as old) when k > m ->
          local_replace locals name (Imm (TypeSlice (el, k, acc), v));
          (name, old) :: saved
      | _ -> saved
  ) saved (Ast.slice_len_mins ~resolve_const:Const_env.find
             ~resolve_bound:static_slice_bound cond)

let restore_narrowing (locals : local_env) saved =
  List.iter (fun (name, old) -> local_replace locals name old) saved

(* Record narrowed types for Mut bindings into narrowing_ctx.
   Returns [(name, old_opt)] -- pass to restore_narrowing_mut after the then-branch.
   Invalidation (kill) rule: a variable the branch body may write to, alias
   (&x), or rebind is NOT narrowed at all -- the condition only proves the
   range at the moment it was evaluated, and any later write invalidates
   that proof (`if (v >= 0 && v < 8) { v = 100; buf[v] = ...; }` must keep
   its bounds check). [killed] comes from Ast.written_names on the branch
   body; type_inf.ml's narrow_from_cond applies the same rule through the
   same function (sync rule -- see written_names' comment). *)
let apply_narrowing_mut (locals : local_env)
    (cond : Ast.expr) (killed : string list) =
  let killed = !address_taken_names @ killed in
  let bounds = collect_bounds_cond locals cond in
  let saved =
    Types.StringMap.fold (fun name (lo_opt, hi_opt) saved ->
      if List.mem name killed then saved
      else match local_find_opt locals name with
      | Some (Mut (((TypeI8|TypeI16|TypeI32|TypeI64|TypeIsize
                    |TypeU8|TypeU16|TypeU32|TypeU64|TypeUsize) as base), _))
      | Some (Mut (TypeRefined (_, _, base, _), _)) ->
          let old = Hashtbl.find_opt narrowing_ctx name in
          (* The range so far: an outer condition's, else the declared one
             (GitHub issue #2125). *)
          let current = match old, local_find_opt locals name with
            | None, Some (Mut (TypeRefined _ as declared, _)) -> Some declared
            | _ -> old in
          (* An outer if may have already narrowed this Mut variable
             (nested ifs): INTERSECT with any existing narrowing_ctx
             entry rather than overwriting it, mirroring type_inf.ml's
             tyenv-threading (an inner narrow_from_cond naturally sees
             the outer narrowing already applied) -- sync rule. Any
             plain primitive integer type can be narrowed, not just
             TypeI32 -- the variable's OWN type becomes the refined
             range's base. GitHub issue #99: an unsigned base with no
             lo_opt from the condition defaults to 0 (trivially sound);
             a signed base with no lo_opt falls back to any existing
             narrowing_ctx lower bound instead, same as the hi-only case. *)
          let lo_opt = match lo_opt with
            | Some _ -> lo_opt
            | None -> if is_unsigned_ast_ty base then Some 0 else None
          in
          (match lo_opt, hi_opt with
           | Some lo, Some hi ->
               let (nlo, nhi) = match current with
                 | Some (TypeRefined (elo, ehi, _, _)) -> (max lo elo, min hi ehi)
                 | _ -> (lo, hi)
               in
               Hashtbl.replace narrowing_ctx name (TypeRefined (nlo, nhi, base, None));
               (name, old) :: saved
           | None, Some hi ->
               (match current with
                | Some (TypeRefined (elo, ehi, _, _)) ->
                    Hashtbl.replace narrowing_ctx name (TypeRefined (elo, min hi ehi, base, None));
                    (name, old) :: saved
                | _ -> saved)
           | Some lo, None ->
               (match current with
                | Some (TypeRefined (elo, ehi, _, _)) ->
                    Hashtbl.replace narrowing_ctx name (TypeRefined (max lo elo, ehi, base, None));
                    (name, old) :: saved
                | _ -> saved)
           | None, None -> saved)
      | _ -> saved
    ) bounds []
  in
  (* Slice minimum-length narrowing for Mut slice bindings, via
     narrowing_ctx (consulted by effective_slice_min at Index/AssignIndex
     sites). Same kill rule and same Ast.slice_len_mins as the Imm side
     and type_inf.ml (sync rule). *)
  List.fold_left (fun saved (name, k) ->
    if List.mem name killed then saved
    else match local_find_opt locals name with
      | Some (Mut (TypeSlice (el, m, acc), _)) when k > m ->
          let old = Hashtbl.find_opt narrowing_ctx name in
          Hashtbl.replace narrowing_ctx name (TypeSlice (el, max m k, acc));
          (name, old) :: saved
      | _ -> saved
  ) saved (Ast.slice_len_mins ~resolve_const:Const_env.find
             ~resolve_bound:static_slice_bound cond)

let restore_narrowing_mut saved =
  List.iter (fun (name, old_opt) ->
    match old_opt with
    | None     -> Hashtbl.remove narrowing_ctx name
    | Some old -> Hashtbl.replace narrowing_ctx name old
  ) saved

(* Source proofs are keyed by the instantiated/overloaded function as well
   as location, so a proof from one generic instance cannot justify another. *)
let current_runtime_bounds_key = ref ""
let runtime_index_proven loc =
  Hashtbl.mem Type_inf.runtime_slice_index_proven_at (!current_runtime_bounds_key, loc)

(* Descriptor/scalar rebinding and address escapes use the same scanner as
   the source contract checker. Element writes leave the descriptor intact. *)
let slice_rebind_names = Runtime_bounds.rebind_names

(* condition -> [(endpoint_var, slice_var)] for an endpoint already checked
   against a slice's runtime length. Unlike element-index evidence, <= is valid:
   an endpoint may equal len even though a single-element index may not. *)
let slice_endpoint_facts (cond : Ast.expr) : (string * string) list =
  let acc = Hashtbl.create 4 in
  let add v s = Hashtbl.replace acc v s in
  let rec go (e : Ast.expr) = match e.desc with
    | BinOp (And, a, b) -> go a; go b
    | BinOp ((Le | Lt), { desc = Var v; _ },
             { desc = FieldGet ({ desc = Var s; _ }, "len"); _ })
    | BinOp ((Ge | Gt), { desc = FieldGet ({ desc = Var s; _ }, "len"); _ },
             { desc = Var v; _ }) -> add v s
    | BinOp (Eq, { desc = Var v; _ },
             { desc = FieldGet ({ desc = Var s; _ }, "len"); _ })
    | BinOp (Eq, { desc = FieldGet ({ desc = Var s; _ }, "len"); _ },
             { desc = Var v; _ }) -> add v s
    | _ -> ()
  in
  go cond;
  Hashtbl.fold (fun v s facts -> (v, s) :: facts) acc []

let slice_endpoint_ctx : (string, string) Hashtbl.t = Hashtbl.create 4

let apply_slice_endpoint_narrowing locals (cond : Ast.expr) (killed : string list) =
  let killed = !address_taken_names @ killed in
  List.fold_left (fun saved (v, s) ->
    if List.mem v killed || List.mem s killed
       || local_find_opt locals v = None || local_find_opt locals s = None then saved
    else
      let old = Hashtbl.find_opt slice_endpoint_ctx v in
      Hashtbl.replace slice_endpoint_ctx v s;
      (v, old) :: saved
  ) [] (slice_endpoint_facts cond)

let restore_slice_endpoint_narrowing saved =
  List.iter (fun (v, old_opt) ->
    match old_opt with
    | None -> Hashtbl.remove slice_endpoint_ctx v
    | Some old -> Hashtbl.replace slice_endpoint_ctx v old
  ) saved

type device_barrier_kind = DmaPublish | DmaConsume

let starts_with s prefix =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

let get_or_declare_intrinsic name fty =
  match lookup_function name !the_module with
  | Some fn -> fn
  | None -> declare_function name fty !the_module

(* Emit a target-specific hardware barrier which is also opaque to LLVM's
   memory optimizer. ARM/AArch64 and x86 have target intrinsics; LLVM 19/22
   expose no RISC-V fence intrinsic carrying the I/O predecessor/successor
   bits, so RISC-V uses compiler-internal side-effecting inline asm with a
   memory clobber. This is an implementation detail, not source-level asm.

   ARM currently uses the conservative DSB SY for all three operations --
   exactly the instruction validated by the STM32 Ethernet bring-up. x86
   likewise starts conservatively with MFENCE. These can be weakened later
   per platform without changing Takibi source semantics. *)
let emit_device_barrier kind =
  let triple = target_triple !the_module in
  let void_fn = function_type (void_type context) [||] in
  if starts_with triple "aarch64" then begin
    let fty = function_type (void_type context) [| i32_type context |] in
    let fn = get_or_declare_intrinsic "llvm.aarch64.dsb" fty in
    ignore (build_call fty fn [| const_int (i32_type context) 15 |] "" builder)
  end else if starts_with triple "arm" || starts_with triple "thumb" then begin
    let fty = function_type (void_type context) [| i32_type context |] in
    let fn = get_or_declare_intrinsic "llvm.arm.dsb" fty in
    ignore (build_call fty fn [| const_int (i32_type context) 15 |] "" builder)
  end else if Target_info.amd64_kernel_codegen triple then begin
    (* GitHub issue #2669: the intrinsic needs the sse2 feature, which a
       kernel target turns off; the instruction uses no vector register. *)
    let inline = const_inline_asm void_fn "mfence" "~{memory}" true false in
    ignore (build_call void_fn inline [||] "" builder)
  end else if starts_with triple "x86_64" || starts_with triple "i386"
       || starts_with triple "i486" || starts_with triple "i586"
       || starts_with triple "i686" then begin
    let fn = get_or_declare_intrinsic "llvm.x86.sse2.mfence" void_fn in
    ignore (build_call void_fn fn [||] "" builder)
  end else if starts_with triple "riscv32" || starts_with triple "riscv64" then begin
    (* GitHub issue #2179: an index or a completion word may be in main
       memory as well as in a device register, so memory accesses are in both
       sets. The publish fence has device output in both sets too (#2485): a
       store to a device register before it is ordered like one to memory.
       The consume fence also stands before the cbo.inval of
       dma_finish_rx, which only a FENCE orders after the completion read. *)
    let asm = match kind with
      | DmaPublish -> "fence ow, ow"
      | DmaConsume -> "fence ir, iorw"
    in
    let inline = const_inline_asm void_fn asm "~{memory}" true false in
    ignore (build_call void_fn inline [||] "" builder)
  end else
    raise (Error (match Target_info.device_barrier_lowering
                          ~what:"DMA/device barrier" triple with
      | Error message -> message
      | Ok () -> "BUG: device barrier lowering table disagrees with codegen"))

(* A retained event avoids the check-then-sleep lost-wakeup race: ARM SEV
   sets the event register even if the matching WFE has not executed yet.
   WFE may also return spuriously, so source code must always re-check its
   flag in a loop.  Do not silently substitute WFI on targets without an
   equivalent retained notification -- that would reintroduce the race. *)
let emit_interrupt_event notify =
  let triple = target_triple !the_module in
  let fty = function_type (void_type context) [||] in
  let asm = match Target_info.interrupt_event_asm ~notify triple with
    | Ok asm -> asm
    | Error message -> raise (Error message)
  in
  let inline = const_inline_asm fty asm "~{memory}" true false in
  ignore (build_call fty inline [||] "" builder)

(* GitHub issue #762: the target's own feature string, so a per-function
   "target-features" attribute adds to it rather than replacing it. *)
let configured_features = ref ""

(* GitHub issue #762: with the MMU off every access is Device memory, where
   an unaligned access faults; LLVM merged two 8-byte zero stores into a
   128-bit `str q0` at an address 8 mod 16 (#746). Every function an
   `!{mmu_off}` root reaches -- the roots and every function they call,
   followed through the emitted calls -- gets +strict-align, so LLVM forms
   no unaligned access there. Aligned accesses, which Device memory
   permits, are unaffected. A helper also called with the MMU on is strict
   everywhere. *)
let mmu_off_roots : string list ref = ref []

let mmu_off_reachable () =
  let seen = Hashtbl.create 64 in
  let rec visit fn =
    let name = value_name fn in
    if not (Hashtbl.mem seen name) && not (is_declaration fn) then begin
      Hashtbl.replace seen name fn;
      iter_blocks (fun block ->
        iter_instrs (fun instr ->
          if instr_opcode instr = Opcode.Call then begin
            let callee = operand instr (num_operands instr - 1) in
            match classify_value callee with
            | ValueKind.Function -> visit callee
            | _ -> ()
          end) block) fn
    end
  in
  List.iter (fun name ->
    match lookup_function name !the_module with
    | Some fn -> visit fn
    | None -> ()) !mmu_off_roots;
  Hashtbl.fold (fun name _ acc -> name :: acc) seen []
  |> List.sort compare

let apply_mmu_off_strict_align () =
  let features =
    if !configured_features = "" then "+strict-align"
    else !configured_features ^ ",+strict-align" in
  List.iter (fun name ->
    match lookup_function name !the_module with
    | Some fn ->
        add_function_attr fn
          (create_string_attr context "target-features" features)
          AttrIndex.Function
    | None -> ()) (mmu_off_reachable ())

(* GitHub issue #2669, the parts of kernel code generation that are not in
   the target machine. LLVM takes the red zone per function. It reaches a
   symbol through the GOT unless the symbol is marked as part of this link,
   which all of a static kernel is. *)
let apply_amd64_kernel_codegen () =
  let noredzone = create_enum_attr context "noredzone" 0L in
  iter_functions (fun fn ->
    if not (is_declaration fn) then
      add_function_attr fn noredzone AttrIndex.Function;
    Llvm_ext.set_dso_local fn) !the_module;
  iter_globals Llvm_ext.set_dso_local !the_module

let setup_target ?(triple = "") ?(cpu = "") ?(features = "") () =
  let _ = Llvm_all_backends.initialize () in
  configured_cpu := cpu;
  let triple = if triple = "" then Llvm_target.Target.default_triple () else triple in
  set_target_triple triple !the_module;
  let target  = Llvm_target.Target.by_triple triple in
  (* GitHub issue #2669. LLVM's relocation model for a freestanding ELF is
     static already. *)
  let kernel = Target_info.amd64_kernel_codegen triple in
  let features =
    if not kernel then features
    else match Target_info.amd64_kernel_refused_features features with
      | [] when features = "" -> Target_info.amd64_kernel_disabled_features
      | [] -> features ^ "," ^ Target_info.amd64_kernel_disabled_features
      | refused ->
          raise (Error (Printf.sprintf
            "--features %s: '%s' is an AMD64 kernel target, which generates \
             no MMX, SSE, AVX or x87 code"
            (String.concat "," refused) triple))
  in
  configured_features := features;
  let machine = Llvm_target.TargetMachine.create ~triple ~cpu ~features target in
  if kernel then Llvm_ext.set_kernel_code_model machine;
  (* The AArch64 and AMD64 kernel builds check the final static frame sizes
     and the deepest call path (GitHub issues #1081, #1571, #2786). *)
  if triple = "aarch64-none-elf" || kernel then
    Llvm_ext.enable_stack_size_section machine;
  (* #2155: LLVM 20's RISC-V back end turns a 32-bit multiplication by
     2^32 - 2^k into a shift by 32 when ConstantHoisting has hidden the
     constant from the folds that run first; a u64 one contains such parts.
     That pass is the only source of hidden constants. Repaired in LLVM by
     d361f7b3f594 (2026-11-21), which 20.1.2 lacks. *)
  Llvm_ext.set_constant_hoisting
    (not (String.starts_with ~prefix:"riscv32" triple));
  let layout  = Llvm_target.TargetMachine.data_layout machine in
  (* GitHub issue #1547: the checker's usize width is the data layout's. *)
  Target_info.configure
    ~pointer_bits:(8 * Llvm_target.DataLayout.pointer_size layout) triple;
  let layout_str = Llvm_target.DataLayout.as_string layout in
  set_data_layout layout_str !the_module;
  target_data := Some layout;
  configured_target_triple := triple;
  configured_datalayout_str := layout_str;
  machine

(* GitHub issue #893: a variant merged from two control-flow paths.
   simplifycfg merges a function's returns into one aggregate
   `select c, {0, undef}, {1, payload}` or `phi [{0, undef}, a],
   [{1, payload}, b]`. The backend splits it per field but keeps the
   undefined field as an operand: a csel whose two operands are one
   register, and, once the function is inlined into a match, a switch on a
   selected tag instead of a branch on `c`. This pipeline has no
   instcombine, which is what splits such aggregates in a default pipeline.

   This rewrites each select or phi of a struct into one select or phi per
   scalar field, reassembled with insertvalue, which is an identity. A
   select field whose other side is undef or poison takes the defined side
   (any value refines those). A field is read through the insertvalue
   chain that built it. early-cse then folds a phi field that is one
   value or undef, folds readers' extractvalue through the insertvalue
   chain, and simplifycfg turns a switch on `select c, 0, 1` into a branch
   on `c`. It runs once, after the last simplifycfg that can make such a
   merge, and is followed by early-cse and simplifycfg. *)
let split_aggregate_merges () =
  let undefined v = is_undef v || is_poison v in
  let is_struct ty = classify_type ty = TypeKind.Struct in
  (* An array field of a merged phi would become a phi of an array, which
     the backend copies element by element when two or more paths bring a
     defined array (+796 B in virtio_net_used). A phi qualifies when every
     array field is provably undefined on all paths but one -- a variant's
     inactive cases, e.g. ProcessStoppedDiagnosticResult's snapshot. *)
  let rec field_undefined v path =
    undefined v ||
    match path with
    | [] -> false
    | i :: rest ->
        (match classify_value v with
         | ValueKind.Instruction Opcode.InsertValue
           when Array.length (indices v) = 1 ->
             if (indices v).(0) = i then field_undefined (operand v 1) rest
             else field_undefined (operand v 0) path
         | ValueKind.ConstantStruct -> field_undefined (operand v i) rest
         | _ -> false) in
  let rec array_paths prefix ty =
    match classify_type ty with
    | TypeKind.Struct ->
        List.concat (List.mapi (fun i f -> array_paths (prefix @ [i]) f)
          (Array.to_list (struct_element_types ty)))
    | TypeKind.Array -> [prefix]
    | _ -> [] in
  let phi_splittable phi =
    is_struct (type_of phi)
    && List.for_all (fun path ->
         List.length (List.filter (fun (v, _) -> not (field_undefined v path))
                        (incoming phi)) <= 1)
         (array_paths [] (type_of phi)) in
  (* Field i of v, read through a chain of one-index insertvalue (what a
     constructor builds) because early-cse folds only the matching index. *)
  let rec field_of b v i =
    match classify_value v with
    | ValueKind.Instruction Opcode.InsertValue
      when Array.length (indices v) = 1 ->
        if (indices v).(0) = i then operand v 1 else field_of b (operand v 0) i
    | _ -> build_extractvalue v i "split.ev" b
  in
  (* Build the merged value of type `ty` from its parts: `leaf` makes a
     scalar field from the field's parts, `part` takes field i of a part. *)
  let rec split ~assemble ~leaf ~part parts ty =
    if not (is_struct ty) then leaf parts
    else
      let acc = ref (undef ty) in
      Array.iteri (fun i fty ->
        let field = split ~assemble ~leaf ~part (List.map (part i) parts) fty in
        acc := build_insertvalue !acc field i "split.agg" assemble)
        (struct_element_types ty);
      !acc
  in
  let rewrite_select sel =
    let b = builder_before context sel in
    let c = operand sel 0 in
    let leaf = function
      | [x; y] ->
          if undefined x then y
          else if undefined y then x
          else build_select c x y "split.sel" b
      | _ -> raise (Error "BUG: #893 select with other than two arms") in
    let part i v = field_of b v i in
    split ~assemble:b ~leaf ~part [operand sel 1; operand sel 2] (type_of sel)
  in
  let rewrite_phi phi =
    let bb = instr_parent phi in
    let first_non_phi = fold_left_instrs (fun acc i ->
      match acc with
      | Some _ -> acc
      | None -> if instr_opcode i = Opcode.PHI then None else Some i) None bb in
    let assemble = match first_non_phi with
      | Some i -> builder_before context i
      | None -> raise (Error "BUG: #893 block without a terminator") in
    let at_top = builder_at context (instr_begin bb) in
    let leaf incoming = build_phi incoming "split.phi" at_top in
    (* A predecessor listed twice (two switch cases to one block) must
       bring one value, so each (value, predecessor, field) is extracted
       once. *)
    let extracted = ref [] in
    let part i (v, pred) =
      match List.find_opt (fun ((v', p', i'), _) ->
          v' = v && p' = pred && i' = i) !extracted with
      | Some (_, r) -> (r, pred)
      | None ->
          (match block_terminator pred with
           | Some t ->
               let r = field_of (builder_before context t) v i in
               extracted := ((v, pred, i), r) :: !extracted;
               (r, pred)
           | None ->
               raise (Error "BUG: #893 predecessor without a terminator")) in
    split ~assemble ~leaf ~part (incoming phi) (type_of phi)
  in
  let rewrite i =
    let r = if instr_opcode i = Opcode.Select then rewrite_select i
      else rewrite_phi i in
    replace_all_uses_with i r;
    delete_instruction i
  in
  iter_functions (fun f ->
    iter_blocks (fun bb ->
      let merges = fold_left_instrs (fun acc i ->
        match instr_opcode i with
        | Opcode.Select when is_struct (type_of i) -> i :: acc
        | Opcode.PHI when phi_splittable i -> i :: acc
        | _ -> acc) [] bb in
      List.iter rewrite (List.rev merges)) f) !the_module

(* GitHub issue #962: every fixed-length llvm.memcpy is made
   llvm.memcpy.inline again after optimization.

   Takibi emits only memcpy.inline, which the backend always expands, since
   no memcpy symbol is linked into the kernel or the native tests. SROA
   rewrites the copies it splits as plain llvm.memcpy, and the backend
   lowers one longer than a few hundred bytes to a memcpy call:
   kernel_process_monitor_proc's 528-byte snapshot copy was an undefined
   memcpy at link time. Both intrinsics take the same operands. *)
let keep_memcpys_inline () =
  let ptr = pointer_type context in
  let i64 = i64_type context in
  let fty = function_type (void_type context) [| ptr; ptr; i64; i1_type context |] in
  match lookup_function "llvm.memcpy.p0.p0.i64" !the_module with
  | None -> ()
  | Some plain ->
      let inline = match lookup_function "llvm.memcpy.inline.p0.p0.i64" !the_module with
        | Some fn -> fn
        | None -> declare_function "llvm.memcpy.inline.p0.p0.i64" fty !the_module in
      let calls = ref [] in
      iter_functions (fun f ->
        iter_blocks (fun bb ->
          iter_instrs (fun i ->
            if instr_opcode i = Opcode.Call && operand i (num_operands i - 1) == plain
               && is_constant (operand i 2)
            then calls := i :: !calls) bb) f) !the_module;
      List.iter (fun call ->
        let b = builder_before context call in
        let args = Array.init 4 (fun k -> operand call k) in
        let copy = build_call fty inline args "" b in
        List.iter (fun k ->
          Array.iter (fun a ->
            match repr_of_attr a with
            | AttrRepr.Enum (kind, _) when kind = enum_attr_kind "align" ->
                add_call_site_attr copy a (AttrIndex.Param k)
            | _ -> ()) (call_site_attrs call (AttrIndex.Param k))) [0; 1];
        delete_instruction call) !calls

(* Run IR-level optimization passes.
   - Vectorization is disabled: AArch64 bare-metal may lack NEON.
   - "default<O2>" includes the loop-idiom pass, which replaces memset/memcpy-like loops
     with calls to external symbols -- causing link errors in bare-metal (no stdlib).
   - Custom pipeline with only the necessary passes:
     * mem2reg              : promote allocas to SSA registers (prerequisite for later passes)
     * early-cse            : basic common subexpression elimination
     * simplifycfg          : dead branch elimination for constant OOB (icmp uge const,const -> false -> block removed)
     * correlated-propagation: propagate i<N inside while(i<N){ arr[i] } loop bodies,
                               folding bounds-check icmp uge i, N to false
     * constraint-elimination: stronger constraint-based elimination (deduplicates range checks)
     * always-inline        : honor Takibi `inline fn` without enabling default<O2>/loop-idiom
                              (in -g builds only for a wrapper of one extern call, to keep
                              GDB stepping/locals stable: see [extern_names])
     * simplifycfg          : final cleanup of dead blocks
   - Release builds then split aggregate selects and phis
     (split_aggregate_merges, #893) and run early-cse,simplifycfg again. *)
let run_optimizations machine =
  let opts = Llvm_passbuilder.create_passbuilder_options () in
  Llvm_passbuilder.passbuilder_options_set_loop_vectorization opts false;
  Llvm_passbuilder.passbuilder_options_set_slp_vectorization opts false;
  let run pipeline =
    match Llvm_passbuilder.run_passes !the_module pipeline machine opts with
    | Ok ()    -> ()
    | Error msg -> raise (Error (Printf.sprintf "IR optimization failed: %s" msg))
  in
  if !debug_info_enabled then
    (* Only extern wrappers carry alwaysinline here ([extern_names]). *)
    run "function(mem2reg,early-cse,simplifycfg,\
                  correlated-propagation,constraint-elimination,simplifycfg),\
         always-inline"
  else begin
    (* Private indexed wrappers retain a real proof through a loan transfer.
       Scalar replacement before and after inlining removes their stack
       copies while preserving the ordinary load/store semantics. Keep the
       debug pipeline unchanged so its local-variable locations stay stable.
       globaldce drops region built-ins no code calls (internal linkage,
       #744). Aggregate selects and phis are split per field after the
       second round, then folded (#893). *)
    run "function(sroa,mem2reg,early-cse,simplifycfg,\
                  correlated-propagation,constraint-elimination,simplifycfg),\
         always-inline,\
         function(sroa,mem2reg,early-cse,simplifycfg,\
                  correlated-propagation,constraint-elimination,simplifycfg)";
    split_aggregate_merges ();
    run "function(early-cse,simplifycfg),globaldce"
  end;
  Llvm_passbuilder.dispose_passbuilder_options opts;
  keep_memcpys_inline ()

let emit_object machine output_path =
  run_optimizations machine;
  Llvm_target.TargetMachine.emit_to_file
    !the_module
    Llvm_target.CodeGenFileType.ObjectFile
    output_path
    machine

(* -- Type helpers -------------------------------------------------------- *)

(* GitHub issue #2894: the release store on x86-64. A plain store would do for
   release alone, but x86-64 lets a later load of another word pass it, and
   AArch64's stlr does not let a later ldar pass: code argued there would lose
   that order here. xchg is a locked store, which no later load passes. It is
   the one sequence for every release store the compiler emits, so a site
   cannot keep the weaker one; a plain release for one site is a new operation
   with its own argument and litmus test. The old value is read and dropped,
   so the address is ordinary memory, never a device register. *)
let build_x86_64_store_release usize addr value =
  let fty = function_type usize [| usize; usize |] in
  let inline =
    const_inline_asm fty "xchgq $0, ($1)" "=r,r,0,~{memory}" true false in
  ignore (build_call fty inline [| addr; value |] "atomic.store.old" builder)

(* usize's LLVM width follows the target's pointer size (32-bit on Cortex-M7,
   64-bit on AArch64/RISC-V64). Falls back to i64 when no target machine has
   been set up yet (unit tests construct IR via gen_program with no
   setup_target call -- see the codegen_tests group in test_takibi.ml -- so
   this must not raise/depend on Some). *)
let usize_lltype () =
  match !target_data with
  | Some dl -> Llvm_target.DataLayout.intptr_type context dl
  | None    -> i64_type context

let isize_lltype () = usize_lltype ()

(* The loops of slice_copy ([src] given) and zero_fill ([src] absent) over [n]
   elements of [el] at [dst]. Phi loops, not allocas, so that one inside a
   while loop does not grow the stack; explicit loops, not llvm.memcpy or
   llvm.memset, because with a dynamic length those become libcalls, a link
   error on bare metal, and because a memcpy may not overlap.

   GitHub issue #2517: elements that are integers narrower than the machine
   word move a word at a time where that needs no luck: at least two words
   long, and source and destination at the same offset within a word. Both are
   tested at run time. The elements before the first aligned address and after
   the last whole word move one by one, so no access is misaligned and none
   leaves the slice. The result is that of the element loop even when the two
   overlap: at the same offset their distance is 0 or at least a word.
   AArch64 keeps the element loop: its images were measured and accepted with
   it. No slice covers io storage (#2522), so every element may move with others.
   [unaligned] is zero_fill's own aarch64 case. *)
let emit_element_loop ?src ?(unaligned = false) prefix el dst n =
  let usz = usize_lltype () in
  let name s = prefix ^ "_" ^ s in
  let loop ~start ~stop ~step ty ~align =
    let cur_f   = block_parent (insertion_block builder) in
    let pre_bb  = insertion_block builder in
    let cond_bb = append_block context (name "cond") cur_f in
    let body_bb = append_block context (name "body") cur_f in
    let exit_bb = append_block context (name "exit") cur_f in
    ignore (build_br cond_bb builder);
    position_at_end cond_bb builder;
    let i_phi = build_phi [ (start, pre_bb) ] (name "i") builder in
    let cmp = build_icmp Icmp.Ult i_phi stop (name "cmp") builder in
    ignore (build_cond_br cmp body_bb exit_bb builder);
    position_at_end body_bb builder;
    let aligned i = Option.iter (fun a -> set_alignment a i) align in
    let v = match src with
      | None -> const_null ty
      | Some src ->
          let sp = build_gep el src [| i_phi |] (name "sp") builder in
          let v = build_load ty sp (name "v") builder in
          aligned v; v in
    let dp = build_gep el dst [| i_phi |] (name "dp") builder in
    aligned (build_store v dp builder);
    let i_next = build_add i_phi (const_int usz step) (name "next") builder in
    add_incoming (i_next, insertion_block builder) i_phi;
    ignore (build_br cond_bb builder);
    position_at_end exit_bb builder in
  let elements start stop =
    loop ~start ~stop ~step:1 el ~align:(if unaligned then Some 1 else None) in
  let zero = const_int usz 0 in
  let word_bits = integer_bitwidth usz in
  let narrow = match classify_type el with
    | TypeKind.Integer ->
        let bits = integer_bitwidth el in
        bits >= 8 && bits < word_bits && bits land (bits - 1) = 0
    | _ -> false in
  if not narrow || starts_with (target_triple !the_module) "aarch64" then
    elements zero n
  else begin
    let bytes = word_bits / 8 and size = integer_bitwidth el / 8 in
    let per_word = bytes / size in
    let mask = const_int usz (bytes - 1) in
    let long = build_icmp Icmp.Uge n (const_int usz (2 * per_word))
      (name "long") builder in
    let at = build_ptrtoint dst usz (name "at") builder in
    let by_words = match src with
      | None -> long
      | Some src ->
          let from = build_ptrtoint src usz (name "from") builder in
          let apart = build_and (build_xor at from (name "xor") builder) mask
            (name "apart") builder in
          build_and long (build_icmp Icmp.Eq apart zero (name "same") builder)
            (name "by_words") builder in
    let pre_bb  = insertion_block builder in
    let cur_f   = block_parent pre_bb in
    let word_bb = append_block context (name "words") cur_f in
    let rest_bb = append_block context (name "rest") cur_f in
    ignore (build_cond_br by_words word_bb rest_bb builder);
    position_at_end word_bb builder;
    (* The elements before the first word boundary: fewer than per_word. *)
    let head = build_udiv
      (build_and (build_neg at (name "neg") builder) mask (name "gap") builder)
      (const_int usz size) (name "head") builder in
    elements zero head;
    let whole = build_and (build_sub n head (name "left") builder)
      (const_int usz (- per_word)) (name "whole") builder in
    let words_end = build_add head whole (name "words_end") builder in
    loop ~start:head ~stop:words_end ~step:per_word usz ~align:(Some bytes);
    let done_bb = insertion_block builder in
    ignore (build_br rest_bb builder);
    position_at_end rest_bb builder;
    let start = build_phi [ (zero, pre_bb); (words_end, done_bb) ]
      (name "start") builder in
    elements start n
  end

type dma_cache_op = CacheClean | CacheInvalidate

(* Cortex-M7 exposes cache-line maintenance through the memory-mapped SCB
   DCCMVAC/DCIMVAC registers. The operation covers every 32-byte line touched
   by [ptr, ptr+len); callers must still ensure that DMA buffers do not share
   cache lines with unrelated mutable data. *)
let emit_cortex_m_cache_range op ptr len =
  let fn = block_parent (insertion_block builder) in
  let preheader = insertion_block builder in
  let cond_bb = append_block context "dma.cache.cond" fn in
  let body_bb = append_block context "dma.cache.body" fn in
  let done_bb = append_block context "dma.cache.done" fn in
  let ity = usize_lltype () in
  let addr = build_ptrtoint ptr ity "dma.addr" builder in
  let mask = const_int ity (-32) in
  let start = build_and addr mask "dma.line.start" builder in
  let end_unaligned = build_add addr len "dma.end.unaligned" builder in
  let end_rounded = build_and
    (build_add end_unaligned (const_int ity 31) "dma.end.plus31" builder)
    mask "dma.line.end" builder in
  ignore (build_br cond_bb builder);
  position_at_end cond_bb builder;
  let line = build_phi [(start, preheader)] "dma.line" builder in
  let nonempty = build_icmp Icmp.Ne len (const_null ity) "dma.nonempty" builder in
  let before_end = build_icmp Icmp.Ult line end_rounded "dma.before.end" builder in
  ignore (build_cond_br (build_and nonempty before_end "dma.cache.more" builder)
            body_bb done_bb builder);
  position_at_end body_bb builder;
  let reg_addr = match op with
    | CacheClean -> 0xE000EF68
    | CacheInvalidate -> 0xE000EF5C
  in
  let reg = const_inttoptr (const_int ity reg_addr) (pointer_type context) in
  let line32 = if ity = i32_type context then line
               else build_trunc line (i32_type context) "dma.line32" builder in
  let st = build_store line32 reg builder in
  set_volatile true st;
  let next = build_add line (const_int ity 32) "dma.line.next" builder in
  ignore (build_br cond_bb builder);
  add_incoming (next, body_bb) line;
  position_at_end done_bb builder

(* AArch64 has no memory-mapped cache-maintenance registers (unlike
   Cortex-M7's SCB above); `dc cvac`/`dc ivac` are real instructions, and
   LLVM exposes no intrinsic for arbitrary `dc` sub-operations. Rather than
   re-deriving a CFG loop by hand, this emits ONE self-contained inline-asm
   blob (loop and all) that is bit-for-bit the same algorithm as
   examples/common_rpi3/cache_asm.S's hand-written, hardware-verified
   dcache_clean_range/dcache_invalidate_range: line size read at runtime
   from CTR_EL0.DminLine (not hardcoded -- see that file's own comment for
   why a fixed constant would be wrong), start rounded down to a line
   boundary, end walked up to (not rounded). The assembler's numeric local
   label is scoped to this one inline-asm blob, so repeated DMA operations in
   one generated function cannot collide. *)
let emit_aarch64_cache_range op ptr len =
  let ity = usize_lltype () in
  let addr = build_ptrtoint ptr ity "dma.addr" builder in
  let len =
    let src = type_of len in
    if src = ity then len
    else if integer_bitwidth src < integer_bitwidth ity then
      build_zext len ity "dma.len" builder
    else
      build_trunc len ity "dma.len" builder
  in
  let dc_insn, tail = match op with
    | CacheClean      -> "dc cvac, x13", "dsb ish"
    | CacheInvalidate -> "dc ivac, x13", "dsb ish\n\tisb"
  in
  let asm = Printf.sprintf
    "mrs x9, ctr_el0\n\
    \tubfx x9, x9, #16, #4\n\
    \tmov x10, #4\n\
    \tlsl x10, x10, x9\n\
    \tadd x11, $0, $1\n\
    \tsub x12, x10, #1\n\
    \tbic x13, $0, x12\n\
    1:\n\
    \t%s\n\
    \tadd x13, x13, x10\n\
    \tcmp x13, x11\n\
    \tb.lo 1b\n\
    \t%s"
    dc_insn tail
  in
  let fty = function_type (void_type context) [| ity; ity |] in
  let constraints =
    "r,r,~{x9},~{x10},~{x11},~{x12},~{x13},~{cc},~{memory}" in
  let inline = const_inline_asm fty asm constraints true false in
  ignore (build_call fty inline [| addr; len |] "" builder)

(* GitHub issue #1867 (decision A'): RV32 non-coherent DMA through Zicbom.
   One self-contained inline-asm loop like the AArch64 one above, over every
   32-byte block (Target_info's Cache_line 32, QEMU's cbom_blocksize=32)
   touched by [ptr, ptr+len); an empty range issues no CBO. The CBOs are
   followed by a full `fence iorw, iorw`: the Zicbom spec orders CBOs only
   through FENCE, and the conservative full fence makes the maintenance
   complete before any later MMIO doorbell or load of the buffer (the
   caller's emit_device_barrier adds the usual publish/consume fence). In
   S-mode the CBOs need menvcfg.CBCFE and CBIE from M-mode. *)
let emit_riscv_cache_range insn ptr len =
  let ity = usize_lltype () in
  let addr = build_ptrtoint ptr ity "dma.addr" builder in
  let len =
    let src = type_of len in
    if src = ity then len
    else if integer_bitwidth src < integer_bitwidth ity then
      build_zext len ity "dma.len" builder
    else
      build_trunc len ity "dma.len" builder
  in
  let asm = Printf.sprintf
    "beqz $1, 2f\n\
    \tadd t1, $0, $1\n\
    \tandi t0, $0, -32\n\
    1:\n\
    \t%s (t0)\n\
    \taddi t0, t0, 32\n\
    \tbltu t0, t1, 1b\n\
    2:\n\
    \tfence iorw, iorw"
    insn
  in
  let fty = function_type (void_type context) [| ity; ity |] in
  let constraints = "r,r,~{x5},~{x6},~{memory}" in
  let inline = const_inline_asm fty asm constraints true false in
  ignore (build_call fty inline [| addr; len |] "" builder)

(* Test-only introspection: usize's current bit-width (32 or 64) as a plain
   int, so test_takibi.ml can assert on it without needing the `llvm`
   ocamlfind package linked directly (this library already depends on it). *)
let usize_bitwidth () = integer_bitwidth (usize_lltype ())
let isize_bitwidth () = integer_bitwidth (isize_lltype ())

(* The alignment that a declared `align(N)` gives a value of this type, its
   own or that of a part (GitHub issues #362, #2075). LLVM has nowhere to
   record it, so storage of the type must ask here. None: LLVM's natural
   alignment is right. struct_alignments holds structs and variants. *)
let rec declared_align = function
  | TypeNamed n | TypeIndexed (n, _) -> Hashtbl.find_opt struct_alignments n
  | TypeVariant (n, _, targs) ->
      Hashtbl.find_opt struct_alignments (Generic_variant.instance_name n targs)
  | TypeTuple ts -> List.fold_left (fun acc t -> max acc (declared_align t)) None ts
  | TypeArray (t, _) | TypeIo t | TypeSingleton (t, _) | TypeExists (_, _, t)
  | TypeRefined (_, _, t, _) | TypeMultiple (_, t) | TypeBorrow t | TypeSink t ->
      declared_align t
  | _ -> None

let effective_align dl ty llty =
  max (Option.value (declared_align ty) ~default:1)
    (Llvm_target.DataLayout.abi_align llty dl)

let align_up n a = if a <= 1 then n else ((n + a - 1) / a) * a

(* The LLVM members of an unpacked aggregate with explicit padding, the
   member that holds each part, and the alignment of the whole; None when
   LLVM's own layout puts every part where it belongs. [plain] is that own
   layout. Structs, variants and tuples are laid out here and nowhere else. *)
let explicit_members dl plain (parts : (Ast.type_expr * lltype) list) align_opt =
  let natural llty = Llvm_target.DataLayout.abi_align llty dl in
  if not (List.exists (fun (ty, llty) ->
            effective_align dl ty llty > natural llty) parts)
     && Option.value align_opt ~default:1 <= natural plain
  then None
  else begin
    let members = ref [] and count = ref 0 and offset = ref 0 in
    let most = ref (Option.value align_opt ~default:1) in
    let add llty = members := llty :: !members; incr count in
    let index_of = List.map (fun (ty, llty) ->
      let want = effective_align dl ty llty in
      most := max !most want;
      let at = align_up !offset want in
      if at > !offset then add (array_type (i8_type context) (at - !offset));
      let index = !count in
      add llty;
      offset := at + Int64.to_int (Llvm_target.DataLayout.abi_size llty dl);
      index) parts in
    Some (Array.of_list (List.rev !members), Array.of_list index_of, !most)
  end

(* Tail padding makes the size a multiple of the alignment, which keeps every
   element of an ARRAY of the type aligned. *)
let with_tail_padding dl mk members align =
  let llty = mk members in
  let size = Int64.to_int (Llvm_target.DataLayout.abi_size llty dl) in
  if align_up size align = size then llty
  else mk (Array.append members
             [| array_type (i8_type context) (align_up size align - size) |])

(* GitHub issue #2075: the layout of a variant (tag and payloads) or a tuple:
   its LLVM type, the member of each part, and an alignment above LLVM's. *)
let aggregate_layout (parts : (Ast.type_expr * lltype) list) =
  let own = Array.of_list (List.map snd parts) in
  let plain = struct_type context own in
  let explicit = match !target_data with
    | Some dl when not !Range_obligation.fault_aggregate_align ->
        Option.map (fun part -> dl, part) (explicit_members dl plain parts None)
    | _ -> None in
  match explicit with
  | None -> (plain, Array.init (Array.length own) Fun.id, None)
  | Some (dl, (members, index_of, align)) ->
      (with_tail_padding dl (struct_type context) members align, index_of, Some align)

let rec ltype_of_ast_with_query_loc query_loc = function
  | TypeBool        -> i1_type  context
  | TypeI8  | TypeU8  -> i8_type  context
  | TypeI16 | TypeU16 | TypeU16Be -> i16_type context
  | TypeI32 | TypeU32 | TypeU32Be | TypeSrcLoc -> i32_type context
  | TypeI64 | TypeU64 -> i64_type context
  | TypeIsize       -> isize_lltype ()
  | TypeUsize       -> usize_lltype ()
  | TypeVoid        -> void_type context
  | TypeView (name, _) ->
      (match query_loc with
       | Some loc -> raise (Types.TypeError (loc, Type_inf.erased_view_layout_error))
       | None -> raise (Error (Printf.sprintf
           "internal error: erased view '%s' reached runtime layout" name)))
  | TypeVariant (name, _, targs) ->
      let name = Generic_variant.instance_name name targs in
      (match Hashtbl.find_opt variant_lltypes name with
       | Some llty -> llty
       | None -> raise (Error (Printf.sprintf "Unknown variant type: %s" name)))
  | TypeExists (_, _, body) -> ltype_of_ast_with_query_loc query_loc body
  | TypePtr _       -> pointer_type context   (* LLVM 19: all pointers are opaque ptr *)
  | TypeIo t ->
      (* io T has the same LLVM value type as T. *)
      ltype_of_ast_with_query_loc query_loc t
  | TypeArray (t, n) ->
      (* GitHub issue #2217: LLVM's binding takes a 32-bit element count. *)
      if n > 0xFFFFFFFF then
        raise (Error (Printf.sprintf
          "an array of %d elements is too long: at most 4294967295" n));
      array_type (ltype_of_ast_with_query_loc query_loc t) n
  | TypeFn _        -> pointer_type context   (* function pointers are also opaque ptr *)
  | TypeRefined (_, _, base, _) -> ltype_of_ast_with_query_loc query_loc base
  | TypeMultiple (_, base) -> ltype_of_ast_with_query_loc query_loc base
    (* Representation follows the refined range's own base (see
       types.ml's TRefinedInt comment) -- was unconditionally i32_type
       before "Refinement Numerical Type" generalized TRefinedInt to carry
       a base. For-loop counters likewise retain their inferred or explicit
       integer base, so their refined LLVM width follows that base. *)
  | TypeSlice _     ->
      (* Fat value {ptr, len}: len width follows the target pointer size
         (usize), so the layout is {ptr, i32} on Cortex-M and {ptr, i64} on
         AArch64. Passed by value; LLVM lowers small aggregates to register
         pairs on both targets. *)
      struct_type context [| pointer_type context; usize_lltype () |]
  | TypeNamed sname ->
      (match Hashtbl.find_opt variant_lltypes sname with
       | Some llty -> llty
       | None ->
      match Hashtbl.find_opt enum_underlying sname with
       | Some ut -> ltype_of_ast_with_query_loc query_loc ut
       | None ->
           match Hashtbl.find_opt struct_lltypes sname with
           | Some llty -> llty
           | None -> raise (Error (Printf.sprintf "Unknown named type: %s" sname)))
  | TypeIndexed (sname, _) ->
      (* A variant can carry static indices too (GitHub issue #368's
         branded container node holds one), so look there first, the same
         order TypeNamed above uses. Indices erase either way; what
         differs is only which table holds the layout. *)
      (match Hashtbl.find_opt variant_lltypes sname with
       | Some llty -> llty
       | None ->
      match Hashtbl.find_opt struct_lltypes sname with
       | Some llty -> llty
       | None -> raise (Error (Printf.sprintf "Unknown indexed type: %s" sname)))
  | TypeSingleton (t, _) -> ltype_of_ast_with_query_loc query_loc t
  | TypeTuple ts ->
      (* Function-local product value (OWNERSHIP_KERNEL.md 5.9): an
         anonymous struct, passed/returned by value like TypeSlice's fat
         value just above -- LLVM's ABI lowering handles by-value
         aggregates on both targets. *)
      Hashtbl.replace lowered_tuples ts ();
      let (llty, _, _) = aggregate_layout
          (List.map (fun t -> t, ltype_of_ast_with_query_loc query_loc t) ts) in
      llty
  | TypeBorrow t | TypeSink t -> ltype_of_ast_with_query_loc query_loc t
  | TypeBorrowMut _ -> pointer_type context
  | TypeAlignedPtr _ -> pointer_type context
  | TypeRef _ | TypeRefMut _ -> pointer_type context
    (* Same LLVM representation as *T (GitHub issue #314/#319): the
       distinction is entirely OCaml-side type checking, zero ABI cost. *)
  | TypeKind ->
      raise (Error
        "BUG: 'type' reached codegen unresolved (should have been \
         rejected by type_inf -- generics are not implemented yet, \
         GitHub issue #207)")
  | TypeGenericInst (name, _) ->
      raise (Error (Printf.sprintf
        "BUG: generic instantiation '%s(...)' reached codegen unresolved \
         (should have been rejected by type_inf or resolved by \
         monomorphization -- generics are not implemented yet, GitHub \
         issue #207)" name))
  | TypeIntLit _ ->
      raise (Error
        "BUG: a bare generic value argument reached codegen unresolved -- \
         Monomorphize.run should have substituted it")
  | TypeArraySym _ ->
      raise (Error
        "BUG: a symbolic generic array size reached codegen unresolved -- \
         Monomorphize.run should have substituted it")
  | TypeSliceSym _ ->
      raise (Error
        "BUG: a symbolic generic slice minimum reached codegen unresolved -- \
         Monomorphize.run should have substituted it")

let ltype_of_ast ty = ltype_of_ast_with_query_loc None ty

(* The LLVM member that holds component i of a tuple: padding members make
   the two numbers differ. *)
let tuple_members ts =
  let (_, index_of, _) = aggregate_layout (List.map (fun t -> t, ltype_of_ast t) ts) in
  index_of

(* What storage of this type must be given with set_alignment. The declared
   alignment of a tuple's part may be below the natural one of the tuple, so
   a tuple needs it only when its layout is explicit. *)
let rec storage_align = function
  | TypeExists (_, _, t) | TypeBorrow t | TypeSink t -> storage_align t
  | TypeTuple ts ->
      let (_, _, align) = aggregate_layout (List.map (fun t -> t, ltype_of_ast t) ts) in
      align
  | ty -> declared_align ty

(* DWARF Attribute Type Encoding constants (DWARF5 spec section 7.8, table 7.11).
   Llvm_debuginfo has no named enum for these -- they're stable spec constants,
   not an implementation detail of this compiler, so hardcoding is fine. *)
let dw_ate_boolean        = 0x02
let dw_ate_signed         = 0x05
let dw_ate_unsigned       = 0x07
let dw_tag_structure_type = 0x13

let di_size_align_bits (ty : lltype) : int * int =
  match !target_data with
  | Some dl ->
      (Int64.to_int (Llvm_target.DataLayout.abi_size ty dl) * 8,
       Llvm_target.DataLayout.abi_align ty dl * 8)
  | None ->
      let bits =
        match classify_type ty with
        | TypeKind.Integer -> integer_bitwidth ty
        | TypeKind.Pointer -> integer_bitwidth (usize_lltype ())
        | _ -> 0
      in
      (bits, bits)

let di_struct_placeholder dib file sname =
  match Hashtbl.find_opt di_struct_placeholders sname with
  | Some placeholder -> placeholder
  | None ->
      let (size_bits, align_bits) =
        match Hashtbl.find_opt struct_lltypes sname with
        | Some llty -> di_size_align_bits llty
        | None -> (0, 0)
      in
      let placeholder =
        Llvm_debuginfo.dibuild_create_forward_decl dib ~tag:dw_tag_structure_type
          ~name:sname ~scope:file ~file ~line:0 ~runtime_lang:0
          ~size_in_bits:size_bits ~align_in_bits:align_bits
          ~unique_identifier:("takibi.struct.fwd." ^ sname)
      in
      Hashtbl.add di_struct_placeholders sname placeholder;
      placeholder

let rec di_is_unsigned = function
  | TypeU8 | TypeU16 | TypeU32 | TypeU64 | TypeUsize | TypeU16Be | TypeU32Be -> true
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> di_is_unsigned base
  | _ -> false

(* DIType for a variable's declared type (parameters / `let mut` locals /
   globals). This intentionally favors debugger usability over just enough
   metadata for line tables: globals get named enum types, structs get member
   layout, and slices are represented as their actual {ptr,len} fat value. *)
let rec ditype_of_ast (dib : Llvm_debuginfo.lldibuilder) (file : llmetadata) (ty : Ast.type_expr) : llmetadata =
  let basic_int name bits encoding =
    Llvm_debuginfo.dibuild_create_basic_type dib ~name ~size_in_bits:bits ~encoding
      (Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero)
  in
  match ty with
  | TypeView _ -> Llvm_debuginfo.llmetadata_null ()
  | TypeVariant _ -> Llvm_debuginfo.llmetadata_null ()
    (* Slice 3 preserves the complete runtime aggregate in LLVM IR. A
       source-level tagged-union DIType is deferred until the surface form
       and debugger presentation have settled. *)
  | TypeExists (_, _, body) -> ditype_of_ast dib file body
  | TypeSingleton (base, _) -> ditype_of_ast dib file base
  | TypeIndexed (name, _) -> ditype_of_ast dib file (TypeNamed name)
  | TypeBool -> basic_int "bool" 8 dw_ate_boolean
  | TypeI8    -> basic_int "i8"    8  dw_ate_signed
  | TypeI16   -> basic_int "i16"   16 dw_ate_signed
  | TypeI32   -> basic_int "i32"   32 dw_ate_signed
  | TypeI64   -> basic_int "i64"   64 dw_ate_signed
  | TypeU8    -> basic_int "u8"    8  dw_ate_unsigned
  | TypeU16   -> basic_int "u16"   16 dw_ate_unsigned
  | TypeU16Be -> basic_int "u16be" 16 dw_ate_unsigned
  | TypeU32   -> basic_int "u32"   32 dw_ate_unsigned
  | TypeU32Be -> basic_int "u32be" 32 dw_ate_unsigned
  | TypeSrcLoc -> basic_int "SrcLoc" 32 dw_ate_unsigned
  | TypeU64   -> basic_int "u64"   64 dw_ate_unsigned
  | TypeIsize -> basic_int "isize" (integer_bitwidth (isize_lltype ())) dw_ate_signed
  | TypeUsize -> basic_int "usize" (integer_bitwidth (usize_lltype ())) dw_ate_unsigned
  | TypeVoid  -> Llvm_debuginfo.llmetadata_null ()
  | TypeRefined (_, _, base, _) -> ditype_of_ast dib file base  (* same LLVM-level representation as its base; see ltype_of_ast *)
  | TypeTuple _ -> Llvm_debuginfo.llmetadata_null ()
    (* v1: no DWARF type for tuples (function-local values; -g builds work,
       tuple-typed variables just carry no type info in gdb) *)
  | TypeBorrow t | TypeSink t -> ditype_of_ast dib file t
  | TypeMultiple (_, base) -> ditype_of_ast dib file base
  | TypeBorrowMut t -> ditype_of_ast dib file (TypePtr t)
  | TypeAlignedPtr (_, t) -> ditype_of_ast dib file (TypePtr t)
      (* alignment is a compile-time-only proof (see ltype_of_ast); gdb
         just sees an ordinary pointer *)
  | TypeRef t | TypeRefMut t -> ditype_of_ast dib file (TypePtr t)
      (* &T/&mut T (GitHub issue #314/#319): same LLVM representation as
         *T, so gdb sees an ordinary pointer -- the reference restrictions
         are compile-time-only, same rationale as TypeAlignedPtr above. *)
  | TypeIo t       -> ditype_of_ast dib file t       (* io T is a value type at the LLVM level too; see ltype_of_ast *)
  | TypePtr t ->
      let ptr_bits = integer_bitwidth (usize_lltype ()) in
      Llvm_debuginfo.dibuild_create_pointer_type dib ~pointee_ty:(ditype_of_ast dib file t)
        ~size_in_bits:ptr_bits ~align_in_bits:ptr_bits ~address_space:0 ~name:""
  | TypeArray (t, n) ->
      let elem_bits =
        match !target_data with
        | Some dl -> Int64.to_int (Llvm_target.DataLayout.abi_size (ltype_of_ast t) dl) * 8
        | None    -> 0
      in
      Llvm_debuginfo.dibuild_create_array_type dib ~size:(elem_bits * n) ~align_in_bits:0
        ~ty:(ditype_of_ast dib file t) ~subscripts:[||]
  | TypeFn (params, ret, _) ->
      let ret_ty = ditype_of_ast dib file ret in
      let param_tys = List.map (ditype_of_ast dib file) params in
      let sub_ty =
        Llvm_debuginfo.dibuild_create_subroutine_type dib ~file
          ~param_types:(Array.of_list (ret_ty :: param_tys))
          (Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero)
      in
      let ptr_bits = integer_bitwidth (usize_lltype ()) in
      Llvm_debuginfo.dibuild_create_pointer_type dib ~pointee_ty:sub_ty
        ~size_in_bits:ptr_bits ~align_in_bits:ptr_bits ~address_space:0 ~name:""
  | TypeSlice (elem_ty, min_len, _) ->
      let name =
        if min_len = 0
        then Printf.sprintf "[]%s" (ty_str elem_ty)
        else Printf.sprintf "[%s; %d..]" (ty_str elem_ty) min_len
      in
      (match Hashtbl.find_opt di_slice_types name with
       | Some slice_ty -> slice_ty
       | None ->
           let llty = ltype_of_ast ty in
           let (size_bits, align_bits) = di_size_align_bits llty in
           let ptr_bits = integer_bitwidth (usize_lltype ()) in
           let ptr_ty = ditype_of_ast dib file (TypePtr elem_ty) in
           let len_ty = ditype_of_ast dib file TypeUsize in
           let flags = Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero in
           let ptr_member =
             Llvm_debuginfo.dibuild_create_member_type dib ~scope:file ~name:"ptr"
               ~file ~line_number:0 ~size_in_bits:ptr_bits ~align_in_bits:ptr_bits
               ~offset_in_bits:0 flags ~ty:ptr_ty
           in
           let len_member =
             Llvm_debuginfo.dibuild_create_member_type dib ~scope:file ~name:"len"
               ~file ~line_number:0 ~size_in_bits:ptr_bits ~align_in_bits:ptr_bits
               ~offset_in_bits:ptr_bits flags ~ty:len_ty
           in
           let slice_ty =
             Llvm_debuginfo.dibuild_create_struct_type dib ~scope:file ~name ~file
               ~line_number:0 ~size_in_bits:size_bits ~align_in_bits:align_bits
               flags ~derived_from:(Llvm_debuginfo.llmetadata_null ())
               ~elements:[| ptr_member; len_member |]
               Llvm_debuginfo.DWARFSourceLanguageKind.C
               ~vtable_holder:(Llvm_debuginfo.llmetadata_null ())
               ~unique_id:("takibi.slice." ^ name)
           in
           Hashtbl.add di_slice_types name slice_ty;
           slice_ty)
  | TypeNamed sname ->
      (match Hashtbl.find_opt enum_underlying sname with
       | Some ut ->
           (match Hashtbl.find_opt di_enum_types sname with
            | Some enum_ty -> enum_ty
            | None ->
                let llty = ltype_of_ast ut in
                let (size_bits, align_bits) = di_size_align_bits llty in
                let elements =
                  Hashtbl.find enum_variants_tbl sname
                  |> List.map (fun (vname, value) ->
                    Llvm_ext.dibuild_create_enumerator dib
                      ~name:(sname ^ "::" ^ vname)
                      ~value:(Exact_int.pattern value)
                      ~is_unsigned:(di_is_unsigned ut))
                  |> Array.of_list
                in
                let enum_ty =
                  Llvm_debuginfo.dibuild_create_enumeration_type dib
                    ~scope:file ~name:sname ~file ~line_number:0
                    ~size_in_bits:size_bits ~align_in_bits:align_bits
                    ~elements ~class_ty:(Llvm_debuginfo.llmetadata_null ())
                in
                Hashtbl.add di_enum_types sname enum_ty;
                enum_ty)
       | None ->
           match Hashtbl.find_opt di_struct_types sname with
           | Some struct_ty -> struct_ty
           | None when Hashtbl.mem di_struct_in_progress sname ->
               di_struct_placeholder dib file sname
           | None ->
               let llty = match Hashtbl.find_opt struct_lltypes sname with
                 | Some llty -> llty
                 | None -> raise (Error (Printf.sprintf "Unknown named type: %s" sname))
               in
               let fields = match Hashtbl.find_opt struct_fields sname with
                 | Some fields -> fields
                 | None -> []
               in
               Hashtbl.add di_struct_in_progress sname ();
               let (size_bits, align_bits) = di_size_align_bits llty in
               let flags = Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero in
               let elements =
                 fields
                 |> List.mapi (fun i (fname, fty) ->
                   let f_llty = ltype_of_ast fty in
                   let (f_size_bits, f_align_bits) = di_size_align_bits f_llty in
                   (* Issue #362: same declared-vs-LLVM member mapping the
                      GEPs use -- a debugger reading the wrong offset for
                      a field after alignment padding is exactly the kind
                      of quiet wrongness DWARF is supposed to remove. *)
                   let member = match Hashtbl.find_opt struct_llvm_field_index sname with
                     | Some map when i < Array.length map -> map.(i)
                     | _ -> i
                   in
                   let offset_bits =
                     match !target_data with
                     | Some dl ->
                         Int64.to_int (Llvm_target.DataLayout.offset_of_element llty member dl) * 8
                     | None ->
                         (match const_field_offset sname fname with
                          | Some off -> off * 8
                          | None -> 0)
                   in
                   Llvm_debuginfo.dibuild_create_member_type dib
                     ~scope:file ~name:fname ~file ~line_number:0
                     ~size_in_bits:f_size_bits ~align_in_bits:f_align_bits
                     ~offset_in_bits:offset_bits flags ~ty:(ditype_of_ast dib file fty))
                 |> Array.of_list
               in
               let struct_ty =
                 Llvm_debuginfo.dibuild_create_struct_type dib ~scope:file ~name:sname ~file
                   ~line_number:0 ~size_in_bits:size_bits ~align_in_bits:align_bits
                   flags ~derived_from:(Llvm_debuginfo.llmetadata_null ())
                   ~elements
                   Llvm_debuginfo.DWARFSourceLanguageKind.C
                   ~vtable_holder:(Llvm_debuginfo.llmetadata_null ())
                   ~unique_id:("takibi.struct." ^ sname)
               in
               Hashtbl.remove di_struct_in_progress sname;
               Hashtbl.add di_struct_types sname struct_ty;
               struct_ty)
       | TypeKind | TypeGenericInst _ | TypeIntLit _ | TypeArraySym _ | TypeSliceSym _ ->
           raise (Error (Printf.sprintf
             "BUG: '%s' reached DWARF codegen unresolved (should have been \
              rejected by type_inf or resolved by monomorphization -- \
              generics are not implemented yet, GitHub issue #207)"
             (ty_str ty)))

(* A local-variable DIE, unlike the type positions nested inside other DWARF
   metadata, must have a real DIType.  Keep that eligibility decision beside
   [ditype_of_ast] instead of teaching every caller which source types it may
   safely pass to dibuild_create_{auto,parameter}_variable.  In particular,
   null is meaningful for a void subroutine return type, but malformed for a
   DILocalVariable. *)
let rec ditype_for_local dib file = function
  | TypeView _ | TypeVariant _ | TypeTuple _ | TypeVoid -> None
  | TypeExists (_, _, body) -> ditype_for_local dib file body
  | TypeSingleton (base, _) | TypeRefined (_, _, base, _)
  | TypeMultiple (_, base)
  | TypeBorrow base | TypeSink base | TypeIo base ->
      ditype_for_local dib file base
  | TypeIndexed (name, _) -> ditype_for_local dib file (TypeNamed name)
  | TypeBorrowMut base | TypeAlignedPtr (_, base) ->
      (* These have pointer representation at runtime.  A pointer DIType is
         valid even when its pointee is intentionally not modelled in v1. *)
      Some (ditype_of_ast dib file (TypePtr base))
  | ty -> Some (ditype_of_ast dib file ty)

(* True for unsigned integer types (use udiv/urem/icmp ult etc.). Recurses
   into a refined type's own base -- this is what fixes the BinOp i32/i64
   width-sync's sign- vs zero-extension choice (see CLAUDE.md's
   "Refinement Numerical Type" section): before TRefinedInt carried a
   base, this always returned false for ANY refined value, so widening one
   in a mixed-width BinOp always sign-extended, which only ever happened
   to be safe because the old i32-guess fallback for bare literals never
   produced a refined value with the sign bit set. *)
let rec is_unsigned = function
  | TypeU8 | TypeU16 | TypeU32 | TypeU64 | TypeUsize -> true
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> is_unsigned base
  | TypeSingleton (base, _) -> is_unsigned base
  | _ -> false

(* `< > <= >=` compare addresses as unsigned numbers: the upper half of the
   address space is above the lower one (GitHub issue #2046). An enum has
   the order of its base, and `false < true` holds. *)
let unsigned_order = function
  | TypePtr _ | TypeAlignedPtr _ | TypeBool -> true
  | TypeNamed name ->
      (match Hashtbl.find_opt enum_underlying name with
       | Some base -> is_unsigned base
       | None -> false)
  | ty -> is_unsigned ty

let rec erase_singleton_type = function
  | TypeSingleton (base, _) -> erase_singleton_type base
  | t -> t


(* Widen TypeRefined to its own base type; leave explicit-width types
   unchanged. Mirrors type_inf.ml's canon_ty (sync rule): codegen needs
   this too now that a refined value's LLVM representation width follows
   its base (see ltype_of_ast) -- a "give up on refinement" fallback must
   return the refined value's OWN base, not a hardcoded TypeI32, or the
   returned ast_type would disagree with the actual (possibly i64-wide)
   llvalue just computed. *)
let rec canon_ty = function
  | TypeSingleton (base, _) -> canon_ty base
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> base
  | t -> t

(* A singleton adds an equality fact without discarding the range carried by
   its runtime base. Bounds proof sites must inspect through that checker-only
   wrapper; otherwise `{0..<N} @ n` spuriously regains a runtime trap. *)
let rec refinement_range = function
  | TypeSingleton (base, _) -> refinement_range base
  | TypeRefined (lo, hi, _, _) -> Some (lo, hi)
  | _ -> None

(* GitHub issues #807 and #935, sync rule with type_inf.ml's
   refined_or_base: the one constructor of a propagated range. A range is
   kept only when it was computed without overflow and fits its base
   (an unsigned base needs lo >= 0). Arithmetic and cast rules build their
   result range only through this function
   (scripts/check_refined_range_constructor.py). *)
let refined_or_base ?ob base lo hi =
  match Type_inf.range_within_base (Types.of_ast base) lo hi with
  | Some (lo, hi) ->
      (* GitHub issue #952: the same obligation type_inf.ml records; an
         identical one is solved once (it is keyed by its text). *)
      (match ob with
       | Some ob when !Range_obligation.enabled ->
           ignore (Type_inf.refined_or_base ~ob (Types.of_ast base) (Some lo) (Some hi))
       | _ -> ());
      TypeRefined (lo, hi, base, None)
  | None -> base

let rec obligation_operand = function
  | TypeSingleton (base, _) -> obligation_operand base
  | TypeRefined (lo, hi, _, _) -> Range_obligation.Range (lo, hi)
  | _ -> Range_obligation.Any


(* Widen a loaded value to the arithmetic width (i32 or i64).
   i8/u8/i16/u16 -> i32 (C-style integer promotion).
   i32/u32/int   -> i32 (no-op for i32 values).
   i64/u64       -> i64 (keep as-is).
   Signed types use sext; unsigned types use zext.
   TypeRefined recurses into its own base (sync note: this was MISSED when
   TRefinedInt/TypeRefined was generalized to carry a non-i32 base -- see
   CLAUDE.md's "Refinement Numerical Type" section. Before that
   generalization every TypeRefined value was i32-shaped in memory, so the
   old `| _ -> v` fallthrough here was a harmless no-op (the value was
   already the right width). Once a TypeRefined value can genuinely be
   i8/i16-shaped (e.g. base = u8, from `let x: u8 = a & mask;`), the same
   fallthrough silently returned an UN-widened narrow value to a caller
   that assumes arithmetic-width input -- e.g. a later `x * 4` emitted
   `mul i8 %x, i32 4`, an LLVM type mismatch caught by gen_func's own IR
   verifier. Found via a real regression while testing the new explicit
   -base `{lo..<hi as base}` surface syntax, the first construct to
   exercise an Imm binding holding a genuinely narrow-based TypeRefined
   value used again in later arithmetic.) *)
let rec widen_load (ast_ty : Ast.type_expr) v =
  match ast_ty with
  | TypeSingleton (base, _) -> widen_load base v
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> widen_load base v
  | TypeI64 | TypeU64 | TypeIsize | TypeUsize -> v
  | TypeBool -> v
  | TypeI8 | TypeI16 | TypeI32 ->
      let dst = i32_type context in
      let src = type_of v in
      if src = dst then v
      else build_sext v dst "sext" builder
  | TypeU8 | TypeU16 | TypeU32 | TypeU16Be | TypeU32Be ->
      let dst = i32_type context in
      let src = type_of v in
      if src = dst then v
      else build_zext v dst "zext" builder
  | _ -> v

let ltype_of_ret_ast = function
  | TypeVoid | TypeView _ -> void_type context
  | t        -> ltype_of_ast t

(* GitHub issue #897: the call convention of a variant whose cases carry
   scalar payloads.

   A variant's LLVM type is `{ i32 tag, payload0, payload1, ... }`, one
   field per runtime-bearing case, and LLVM passes a first-class aggregate
   one register per scalar leaf. ProcessEnd (Exited(u8), Signaled(u8))
   therefore took three registers at every call and return, one of them
   always dead, and every caller kept three values alive across its calls.

   Only the active case's payload is ever read, so between Takibi functions
   such a variant travels as `{ i32 tag, iN payload }`: the tag and the
   active case's payload, zero-extended (a pointer as its address). That is
   two registers whatever the number of cases. It applies when at least two
   cases carry a runtime payload and every payload is one integer, bool or
   pointer; N is 64 when one of them is wider than 32 bits or a pointer, 32
   otherwise. The in-memory layout does not change.

   Packing selects the active payload by tag; a constructor's constant tag
   folds that select away, and a value passed straight through unpacks into
   every payload field and packs back to the same register. Unpacking writes
   the payload into every payload field; the inactive ones were undefined
   before and nothing reads them.

   The convention is chosen once, in the function's LLVM type; call sites
   and bodies compare that type with the aggregate type and pack or unpack
   when they differ, so a caller cannot disagree with its callee. Functions
   that non-Takibi code calls or implements keep the aggregate convention:
   `extern fn` and every `--external-entry` (the kernel's assembly and
   debugger entries). *)
let external_entry_names : (string, unit) Hashtbl.t = Hashtbl.create 8

let set_external_entries names =
  Hashtbl.reset external_entry_names;
  List.iter (fun n -> Hashtbl.replace external_entry_names n ()) names

(* The variant a runtime type is, through the wrappers ltype_of_ast sees
   through. *)
let rec variant_name_of_ast = function
  | TypeVariant (name, _, targs) ->
      let name = Generic_variant.instance_name name targs in
      if Hashtbl.mem variant_cases_tbl name then Some name else None
  | TypeNamed name | TypeIndexed (name, _) ->
      if Hashtbl.mem variant_cases_tbl name then Some name else None
  | TypeExists (_, _, t) | TypeRefined (_, _, t, _) | TypeMultiple (_, t)
  | TypeSingleton (t, _) | TypeBorrow t | TypeSink t | TypeIo t ->
      variant_name_of_ast t
  | _ -> None

(* For an eligible variant: its aggregate type, the shared payload type,
   and each payload-bearing case as (tag, field index). *)
let shared_payload_abi name =
  let llty = Hashtbl.find variant_lltypes name in
  let fields = struct_element_types llty in
  let carriers = Hashtbl.find variant_cases_tbl name
    |> List.filter_map (fun (_, layout) ->
         Option.map (fun field -> (layout.variant_tag, field))
           layout.variant_payload_field) in
  let scalar ty = match classify_type ty with
    | TypeKind.Integer | TypeKind.Pointer -> true
    | _ -> false in
  if List.length carriers < 2
     || not (List.for_all (fun (_, f) -> scalar fields.(f)) carriers)
  then None
  else
    let wide = List.exists (fun (_, f) ->
      let ty = fields.(f) in
      classify_type ty = TypeKind.Pointer || integer_bitwidth ty > 32)
      carriers in
    let slot = if wide then i64_type context else i32_type context in
    Some (llty, slot, carriers)

let abi_lltype_of_ast ty =
  match variant_name_of_ast ty with
  | Some name ->
      (match shared_payload_abi name with
       | Some (_, slot, _) -> struct_type context [| i32_type context; slot |]
       | None -> ltype_of_ast ty)
  | None -> ltype_of_ast ty

let abi_ret_lltype_of_ast = function
  | TypeVoid | TypeView _ -> void_type context
  | t -> abi_lltype_of_ast t

(* Pack an aggregate variant value of type `ty` for a slot of LLVM type
   `slot_ty`, or return it unchanged when the slot is the aggregate. *)
let to_abi_slot ty v slot_ty =
  if type_of v = slot_ty then v
  else match Option.bind (variant_name_of_ast ty) shared_payload_abi with
    | None -> raise (Error "BUG: #897 abi slot differs from a non-shared-payload value")
    | Some (_, slot, carriers) ->
        let tag = build_extractvalue v 0 "variant.tag" builder in
        let widen f =
          let p = build_extractvalue v f "variant.payload" builder in
          match classify_type (type_of p) with
          | TypeKind.Pointer -> build_ptrtoint p slot "variant.payload.int" builder
          | _ -> build_zext_or_bitcast p slot "variant.payload.int" builder
        in
        let payload = match List.rev carriers with
          | [] -> raise (Error "BUG: #897 shared payload with no carrier")
          | (_, last) :: rest ->
              List.fold_left (fun acc (t, f) ->
                let is_t = build_icmp Icmp.Eq tag
                    (const_int (i32_type context) t) "variant.is" builder in
                build_select is_t (widen f) acc "variant.active" builder)
                (widen last) rest
        in
        let packed = build_insertvalue (undef slot_ty) tag 0 "variant.abi" builder in
        build_insertvalue packed payload 1 "variant.abi" builder

(* Unpack an argument or result of type `ty` received in `v`. *)
let from_abi_slot ty v =
  let llty = ltype_of_ast ty in
  if type_of v = llty then v
  else match Option.bind (variant_name_of_ast ty) shared_payload_abi with
    | None -> raise (Error "BUG: #897 abi slot differs from a non-shared-payload type")
    | Some (_, _, carriers) ->
        let fields = struct_element_types llty in
        let tag = build_extractvalue v 0 "variant.tag" builder in
        let payload = build_extractvalue v 1 "variant.payload" builder in
        let agg = build_insertvalue (undef llty) tag 0 "variant.unpacked" builder in
        List.fold_left (fun agg (_, f) ->
          let fty = fields.(f) in
          let p = match classify_type fty with
            | TypeKind.Pointer -> build_inttoptr payload fty "variant.payload" builder
            | _ -> build_trunc_or_bitcast payload fty "variant.payload" builder
          in
          build_insertvalue agg p f "variant.unpacked" builder) agg carriers

(* GitHub issue #943: a by-value argument whose type holds an array travels
   between Takibi functions as a pointer to a copy the caller makes.

   LLVM passes a first-class aggregate one register or stack slot per
   scalar leaf, so a [24 x i8] field became 24 eight-byte stack slots: the
   caller stored every byte, the callee loaded every byte and stored it
   into its own copy (#888: +1.8 KiB over seven DDB functions taking a
   ProcessDdbRecord). Instead the caller copies the value into a stack
   temporary of its own and passes the address; the callee uses that
   temporary as its parameter's storage. Copy semantics are unchanged: the
   temporary is fresh at every call, so the callee may write it and the
   caller's value is never aliased.

   When the argument is a load (a variable, field or element read), the
   copy is an llvm.memcpy.inline from the loaded address, placed where the
   load is, so it reads exactly what the load read; the intrinsic is
   always expanded inline (no libcall). Otherwise the value is stored.

   Like #897 the convention is chosen once, in the function's LLVM type,
   and extern fns and --external-entry functions keep the aggregate one.
   Returns are unchanged. *)
let rec lltype_holds_array ty =
  match classify_type ty with
  | TypeKind.Array -> true
  | TypeKind.Struct -> Array.exists lltype_holds_array (struct_element_types ty)
  | _ -> false

(* GitHub issue #962: result slots of the current function. Only the call
   that owns a slot writes it, so a value loaded from one may be re-read
   from the slot at any later point the load dominates. A slot that became
   a written local (#964) is not unchanging any more, and is taken out
   (GitHub issue #2013). *)
let result_slots : (llvalue, unit) Hashtbl.t = Hashtbl.create 16

(* GitHub issue #2014: argument copies made in another block than the call,
   with the block of the load each copy sits at. *)
let distant_arg_copies : (llvalue * llbasicblock) list ref = ref []

(* Storage no other name reaches: result slots, the sret parameter, and the
   caller's copy behind a #943 parameter or argument. *)
let private_storage : (llvalue, unit) Hashtbl.t = Hashtbl.create 16

let abi_param_lltype_of_ast ty =
  let abi = abi_lltype_of_ast ty in
  if lltype_holds_array abi then pointer_type context else abi

(* An alloca at the top of the current function's entry block, so a call
   inside a loop does not grow the stack. *)
(* The storage of a local. The frame offsets of LLVM are signed 32-bit
   numbers: above that it aborts, or splits a value into its elements for
   minutes. *)
let max_local_bytes = 0x4000_0000L

let local_alloca ast_ty name =
  let llty = ltype_of_ast ast_ty in
  Option.iter (fun dl ->
    let size = Llvm_target.DataLayout.abi_size llty dl in
    if Int64.unsigned_compare size max_local_bytes > 0 then
      raise (Error (Printf.sprintf
        "'%s' takes %Lu bytes; a local may take at most %Ld" name size
        max_local_bytes))) !target_data;
  build_alloca llty name builder

(* GitHub issue #2567: in a -g build each local keeps its storage, so that the
   debugger finds it, and LLVM lets two locals share a stack slot only when
   their lives are marked. [Life] marks the storage of a block's locals: from
   the declaration to every way out of the block. *)
let lifetime_mark edge ptr =
  let size = match !target_data with
    | Some dl -> Llvm_target.DataLayout.abi_size (Llvm_ext.allocated_type ptr) dl
    | None -> -1L in
  let fty = function_type (void_type context) [| i64_type context; pointer_type context |] in
  let name = "llvm.lifetime." ^ edge ^ ".p0" in
  let fn = match lookup_function name !the_module with
    | Some fn -> fn
    | None -> declare_function name fty !the_module in
  ignore (build_call fty fn [| const_of_int64 (i64_type context) size true; ptr |] "" builder)

let called_name i = value_name (operand i (num_operands i - 1))

let is_lifetime_mark i =
  instr_opcode i = Opcode.Call
  && String.starts_with ~prefix:"llvm.lifetime." (called_name i)

(* Whether every use of the address [p] reads or writes the storage right
   there. An address that is stored, passed, returned, compared or made part
   of a slice may outlive the block, so its local gets no mark. *)
let rec address_stays p =
  fold_left_uses (fun stays u ->
    stays &&
    let i = user u in
    match classify_value i with
    | ValueKind.Instruction Opcode.Load -> true
    | ValueKind.Instruction Opcode.Store -> operand i 0 != p
    | ValueKind.Instruction Opcode.GetElementPtr -> operand i 0 == p && address_stays i
    | ValueKind.Instruction Opcode.Call ->
        is_lifetime_mark i
        || String.starts_with ~prefix:"llvm.memcpy." (called_name i)
    | _ -> false) true p

let entry_alloca llty name =
  let f = block_parent (insertion_block builder) in
  let entry = entry_block f in
  let b = match instr_begin entry with
    | Before i -> builder_before context i
    | At_end bb -> builder_at_end context bb in
  build_alloca llty name b

(* [dst_align]: LLVM knows the alignment of an alloca or a global and of no
   other address, and reading it from one is undefined. *)
let copy_aggregate_inline ?(volatile = false) ?dst_align ~at ~src_align dst src llty =
  let dl = match !target_data with
    | Some dl -> dl
    | None -> raise (Error "BUG: #943 aggregate copy before the data layout") in
  let size = Llvm_target.DataLayout.abi_size llty dl in
  let i64 = i64_type context in
  let ptr = pointer_type context in
  let fty = function_type (void_type context) [| ptr; ptr; i64; i1_type context |] in
  let fn = match lookup_function "llvm.memcpy.inline.p0.p0.i64" !the_module with
    | Some fn -> fn
    | None -> declare_function "llvm.memcpy.inline.p0.p0.i64" fty !the_module in
  let call = build_call fty fn
      [| dst; src; const_of_int64 i64 size false;
         const_int (i1_type context) (if volatile then 1 else 0) |]
      "" at in
  let attr n = create_enum_attr context "align" (Int64.of_int (max 1 n)) in
  let dst_align = match dst_align with Some n -> n | None -> alignment dst in
  add_call_site_attr call (attr dst_align) (AttrIndex.Param 0);
  add_call_site_attr call (attr src_align) (AttrIndex.Param 1)

(* The argument `v` of AST type `ty` for a slot of LLVM type `slot_ty`. *)
let to_abi_arg ty v slot_ty =
  if type_of v = slot_ty || classify_type slot_ty <> TypeKind.Pointer
     || classify_type (type_of v) = TypeKind.Pointer then
    to_abi_slot ty v slot_ty
  else begin
    let llty = type_of v in
    let tmp = entry_alloca llty "arg.copy" in
    Hashtbl.replace private_storage tmp ();
    Option.iter (fun n -> set_alignment n tmp) (storage_align ty);
    (match classify_value v with
     | ValueKind.Instruction Opcode.Load when not (is_volatile v) ->
         let src = operand v 0 in
         (* The copy reads the source at the load's position, so a later
            argument's side effects cannot reach it. *)
         copy_aggregate_inline ~at:(builder_before context v)
           ~src_align:(alignment v) tmp src llty;
         if instr_parent v != insertion_block builder then
           distant_arg_copies := (tmp, instr_parent v) :: !distant_arg_copies
     | _ -> ignore (build_store v tmp builder));
    tmp
  end

(* GitHub issue #962: a result whose type holds an array is returned
   between Takibi functions through a slot the caller provides, passed
   first with the `sret` attribute (x8 on AArch64), and the function
   returns void.

   LLVM returns a first-class aggregate leaf by leaf: a variant carrying a
   ProcessDiagnosticSnapshot (512-byte command line) was assembled from
   about 500 byte loads and stores in each of five functions. Through the
   slot, `return` is a store into caller-owned memory, which
   `lower_array_holding_stores` turns into memcpy.inline, and the caller
   reads the result from its slot, written only by that call.

   As in #897 and #943, the convention is chosen once, in the function's
   LLVM type: extern fns and --external-entry functions keep the aggregate
   return. A call site recognizes the convention by a void LLVM return for
   a result that has a type. *)
let ret_uses_sret ret_ast =
  not (is_erased_view_type ret_ast)
  && (match ret_ast with
      | TypeVoid | TypeView _ -> false
      | t -> lltype_holds_array (abi_lltype_of_ast t))

let takibi_function_type ret_ast param_lls =
  if ret_uses_sret ret_ast then
    function_type (void_type context)
      (Array.append [| pointer_type context |] param_lls)
  else function_type (abi_ret_lltype_of_ast ret_ast) param_lls

let fn_type_has_sret ft ret_ast =
  ret_uses_sret ret_ast && return_type ft = void_type context

let sret_attr ret_ast =
  Llvm_ext.create_type_attr context "sret" (ltype_of_ast ret_ast)

(* The caller's result slot for a call through `ft`, or None. *)
let sret_slot_for_call ft ret_ast =
  if not (fn_type_has_sret ft ret_ast) then None
  else begin
    let slot = entry_alloca (ltype_of_ast ret_ast) "ret.slot" in
    Option.iter (fun n -> set_alignment n slot) (storage_align ret_ast);
    Hashtbl.replace result_slots slot ();
    Hashtbl.replace private_storage slot ();
    Some slot
  end

let finish_sret_call call slot ret_ast =
  add_call_site_attr call (sret_attr ret_ast) (AttrIndex.Param 0);
  build_load (ltype_of_ast ret_ast) slot "call.result" builder

(* GitHub issue #964: a block copy into a local is cut to the bytes the
   local is ever read at. A `let mut record = table[i]` read for three
   fields copied all of `record` with memcpy.inline, which LLVM does not
   shorten, where the per-leaf stores it replaced lost their unread leaves.

   Every use of the alloca must be understood: a load, a store into it, a
   GEP with constant indices, or a constant-length memcpy into or out of
   it. Reads (loads, and copies out) are bounded by one byte range; each
   copy into the local keeps only its part inside that range, and goes
   away if none is. Bytes outside the range are never read, so whatever
   they hold is unobservable. Any other use (an address passed on, a
   dynamic index) leaves the local's copies as they are. *)
let shorten_copies_into_locals dl f =
  let is_memcpy i =
    instr_opcode i = Opcode.Call
    && (let n = value_name (operand i (num_operands i - 1)) in
        n = "llvm.memcpy.inline.p0.p0.i64" || n = "llvm.memcpy.p0.p0.i64")
    && is_constant (operand i 2) && is_constant (operand i 3)
    && Int64.equal (Option.value ~default:1L (int64_of_const (operand i 3))) 0L in
  let const_len i = Option.value ~default:(-1L) (int64_of_const (operand i 2)) in
  let gep_offset g =
    let n = num_operands g in
    let rec go k ty acc =
      if k >= n then Some acc
      else match int64_of_const (operand g k) with
        | None -> None
        | Some idx ->
            (match classify_type ty with
             | TypeKind.Struct ->
                 let i = Int64.to_int idx in
                 go (k + 1) (struct_element_types ty).(i)
                   (Int64.add acc (Llvm_target.DataLayout.offset_of_element ty i dl))
             | TypeKind.Array ->
                 let e = element_type ty in
                 go (k + 1) e
                   (Int64.add acc (Int64.mul idx (Llvm_target.DataLayout.abi_size e dl)))
             | _ -> None) in
    if n < 2 || not (List.for_all (fun k -> is_constant (operand g k))
                       (List.init (n - 1) (fun k -> k + 1))) then None
    else
      let src_ty = Llvm_ext.gep_source_element_type g in
      match int64_of_const (operand g 1) with
      | None -> None
      | Some first ->
          go 2 src_ty (Int64.mul first (Llvm_target.DataLayout.abi_size src_ty dl)) in
  let shorten a =
    let lo = ref Int64.max_int and hi = ref Int64.min_int in
    let read o len =
      lo := min !lo o; hi := max !hi (Int64.add o len) in
    let copies = ref [] in
    let rec walk p off =
      fold_left_uses (fun ok u ->
        ok &&
        let i = user u in
        match instr_opcode i with
        | Opcode.Load ->
            read off (Llvm_target.DataLayout.abi_size (type_of i) dl); true
        | Opcode.Store -> operand i 0 != p
        | Opcode.GetElementPtr ->
            operand i 0 == p
            && (match gep_offset i with
                | Some d -> walk i (Int64.add off d)
                | None -> false)
        | Opcode.Call when is_memcpy i && const_len i >= 0L ->
            let len = const_len i in
            if operand i 0 == p && operand i 1 != p then
              (copies := (i, off, len) :: !copies; true)
            else if operand i 1 == p && operand i 0 != p then
              (read off len; true)
            else false
        | Opcode.Call -> is_lifetime_mark i
        | _ -> false) true p in
    if walk a 0L then
      List.iter (fun (call, o, n) ->
        let e = Int64.add o n in
        let s' = max o !lo and e' = min e !hi in
        if Int64.compare s' e' >= 0 then delete_instruction call
        else if s' <> o || e' <> e then begin
          let b = builder_before context call in
          let i8 = i8_type context and i64 = i64_type context in
          let shift ptr k =
            let d = Int64.sub s' o in
            let q = if d = 0L then ptr
              else build_in_bounds_gep i8 ptr [| const_of_int64 i64 d false |] "part" b in
            let old = Option.value ~default:1L (List.find_map (fun at ->
              match repr_of_attr at with
              | AttrRepr.Enum (kind, n) when kind = enum_attr_kind "align" -> Some n
              | _ -> None) (Array.to_list (call_site_attrs call (AttrIndex.Param k)))) in
            let low = Int64.logand d (Int64.neg d) in
            let al = if d = 0L then old else max 1L (min old low) in
            (q, al) in
          let (dst, dal) = shift (operand call 0) 0 in
          let (src, sal) = shift (operand call 1) 1 in
          let fn = operand call (num_operands call - 1) in
          let fty = function_type (void_type context)
              [| pointer_type context; pointer_type context; i64; i1_type context |] in
          let c = build_call fty fn
              [| dst; src; const_of_int64 i64 (Int64.sub e' s') false;
                 const_int (i1_type context) 0 |] "" b in
          add_call_site_attr c (create_enum_attr context "align" dal) (AttrIndex.Param 0);
          add_call_site_attr c (create_enum_attr context "align" sal) (AttrIndex.Param 1);
          delete_instruction call
        end) !copies in
  let allocas = ref [] in
  iter_instrs (fun i ->
    if instr_opcode i = Opcode.Alloca then allocas := i :: !allocas) (entry_block f);
  List.iter shorten !allocas

(* GitHub issue #2014: the callee owns its argument copy and may write it, so
   a call that can run again without the load that filled the copy (an
   immutable value bound before a loop) needs a new copy each time. The copy
   at the load then becomes a snapshot, and each run of the call copies it. *)
let refresh_arg_copies () =
  let is_memcpy i =
    value_name (operand i (num_operands i - 1)) = "llvm.memcpy.inline.p0.p0.i64" in
  let runs_again bb ~without =
    let seen = Hashtbl.create 16 in
    let rec from b = match block_terminator b with
      | None -> false
      | Some t -> Array.exists (fun s ->
          s != without
          && (s == bb
              || (not (Hashtbl.mem seen s) && (Hashtbl.replace seen s (); from s))))
          (successors t) in
    from bb in
  List.iter (fun (tmp, load_block) ->
    let (fills, calls) = List.partition is_memcpy
        (fold_left_uses (fun l u -> user u :: l) [] tmp) in
    match fills, calls with
    | [fill], [call] when runs_again (instr_parent call) ~without:load_block ->
        let llty = Llvm_ext.allocated_type tmp in
        let snapshot = build_alloca llty "arg.snapshot" (builder_before context tmp) in
        set_alignment (alignment tmp) snapshot;
        Hashtbl.replace private_storage snapshot ();
        set_operand fill 0 snapshot;
        copy_aggregate_inline ~at:(builder_before context call)
          ~src_align:(alignment snapshot) tmp snapshot llty
    | [_], [_] -> ()
    | _ -> raise (Error "BUG: #2014 an argument copy without one fill and one call"))
    !distant_arg_copies

(* GitHub issues #962/#963: a store of a value whose type holds an array is
   rewritten, after the function is generated, into stores of its parts.

   LLVM splits a first-class aggregate store into one store per scalar
   leaf, so a [512 x i8] field built into a variant became 512 byte
   stores. The value is taken apart along the instructions that built it:
   an insertvalue stores its base and then its element; undef stores
   nothing; a constant struct stores its elements; and a part read by a
   load (through extractvalues) becomes llvm.memcpy.inline from the place
   the load read -- provided that place still holds what the load read
   when the store runs: a result slot (see `result_slots`), or a load in
   the same block with no write or call between it and the store. Any
   other part, and every part without an array, is stored as before.
   Volatile stores are left alone. *)
let lower_array_holding_stores f =
  let dl = match !target_data with
    | Some dl -> dl
    | None -> raise (Error "BUG: #962 store lowering before the data layout") in
  let i32 = i32_type context in
  let may_write i =
    match instr_opcode i with
    | Opcode.Store | Opcode.Call | Opcode.Invoke | Opcode.AtomicRMW
    | Opcode.AtomicCmpXchg | Opcode.Fence | Opcode.VAArg -> true
    | _ -> false in
  let rec unchanged_between i stop =
    if i == stop then true
    else if may_write i then false
    else match instr_succ i with
      | Before next -> unchanged_between next stop
      | At_end _ -> false in
  let source_unchanged load store =
    Hashtbl.mem result_slots (operand load 0)
    || (instr_parent load == instr_parent store
        && (match instr_succ load with
            | Before next -> unchanged_between next store
            | At_end _ -> false)) in
  (* The object an address points into, when it is one this function owns
     or a global: an alloca, a global, or private storage (a result slot
     or the caller's copy behind an sret or #943 parameter). Two distinct
     such objects never overlap, which the piecewise copy relies on. *)
  let rec base_object p =
    match classify_value p with
    | ValueKind.Instruction Opcode.GetElementPtr -> base_object (operand p 0)
    | ValueKind.ConstantExpr when constexpr_opcode p = Opcode.GetElementPtr ->
        base_object (operand p 0)
    | ValueKind.Instruction Opcode.Alloca | ValueKind.GlobalVariable -> Some p
    | _ when Hashtbl.mem private_storage p -> Some p
    | _ -> None in
  let disjoint dst src =
    match base_object dst, base_object src with
    | Some a, Some b -> a != b
    | _ -> false in
  (* The address `path` steps into `ptr` (of LLVM type `ty`), its byte
     offset, and the part's type. *)
  let step b ty ptr path =
    if path = [] then (ptr, 0L, ty)
    else
      let (off, part_ty) = List.fold_left (fun (off, t) i ->
        match classify_type t with
        | TypeKind.Struct ->
            (Int64.add off (Llvm_target.DataLayout.offset_of_element t i dl),
             (struct_element_types t).(i))
        | _ ->
            let e = element_type t in
            (Int64.add off
               (Int64.mul (Int64.of_int i) (Llvm_target.DataLayout.abi_size e dl)),
             e)) (0L, ty) path in
      let idx = Array.of_list (List.map (const_int i32) (0 :: path)) in
      (build_in_bounds_gep ty ptr idx "part" b, off, part_ty)
  in
  let align_at base off =
    if off = 0L then base
    else
      let low = Int64.to_int (Int64.logand off (Int64.neg off)) in
      max 1 (min base low) in
  (* A load, possibly under extractvalues: (load, path). *)
  let rec loaded v =
    match classify_value v with
    | ValueKind.Instruction Opcode.Load when not (is_volatile v) -> Some (v, [])
    | ValueKind.Instruction Opcode.ExtractValue ->
        Option.map (fun (l, p) -> (l, p @ Array.to_list (indices v)))
          (loaded (operand v 0))
    | _ -> None in
  let safe : (llvalue, bool) Hashtbl.t = Hashtbl.create 8 in
  let rec emit b dst_ty dst path dst_align v =
    let (ptr, off, _) = step b dst_ty dst path in
    let align = align_at dst_align off in
    if not (lltype_holds_array (type_of v)) then
      set_alignment align (build_store v ptr b)
    else if is_undef v || is_poison v then ()
    else match classify_value v with
      | ValueKind.Instruction Opcode.InsertValue ->
          emit b dst_ty dst path dst_align (operand v 0);
          emit b dst_ty dst (path @ Array.to_list (indices v)) dst_align
            (operand v 1)
      | ValueKind.ConstantStruct ->
          for i = 0 to num_operands v - 1 do
            emit b dst_ty dst (path @ [i]) dst_align (operand v i)
          done
      | _ ->
          match loaded v with
          | Some (load, src_path) when Hashtbl.find safe load ->
              let src_ty = type_of load in
              let (src, src_off, _) = step b src_ty (operand load 0) src_path in
              let size = Llvm_target.DataLayout.abi_size (type_of v) dl in
              let fty = function_type (void_type context)
                  [| pointer_type context; pointer_type context;
                     i64_type context; i1_type context |] in
              let fn = match lookup_function "llvm.memcpy.inline.p0.p0.i64" !the_module with
                | Some fn -> fn
                | None -> declare_function "llvm.memcpy.inline.p0.p0.i64" fty !the_module in
              let call = build_call fty fn
                  [| ptr; src; const_of_int64 (i64_type context) size false;
                     const_int (i1_type context) 0 |] "" b in
              let attr n = create_enum_attr context "align" (Int64.of_int n) in
              add_call_site_attr call (attr align) (AttrIndex.Param 0);
              add_call_site_attr call
                (attr (align_at (max 1 (alignment load)) src_off)) (AttrIndex.Param 1)
          | _ -> set_alignment align (build_store v ptr b)
  in
  (* GitHub issue #964: a local that only ever holds a copy of (part of) a
     result slot is that part of the slot. `let V::Seen(ring) = f() else`
     stored the payload into `ring`'s alloca, a whole memcpy.inline that
     LLVM does not shorten, and then read one field of it.  The alloca is
     replaced by the address of the part in the slot when:
     - the store is the alloca's only write, and every other use is a load,
       an address into it that is only loaded, or the source of a memcpy;
     - no read of the alloca is reachable from the slot's call without
       passing the store, so wherever the alloca is read after the store,
       the slot still holds what was stored (a read before the store read
       an uninitialized alloca, which any value refines);
     - the address of the part is computed in the entry block's prefix of
       allocas and such addresses, so it dominates every use of the alloca;
     - the part in the slot is at least as aligned as the alloca.
     A local the slot only initializes (`let mut fresh = f()`, the slot read
     by nothing else) may be written too: it becomes the slot, which is then
     an ordinary written local and no source for a later copy (#2013). No
     such write may lie between the call and the store.
     A local forwarded so is itself a part of the slot: a payload bound out
     of it (`let Held::Ready(r) = held else`) is forwarded in turn. A -g
     build keeps the alloca, so the debugger finds the local where its
     declaration says. *)
  let slot_parts : (llvalue, llvalue * int64) Hashtbl.t = Hashtbl.create 8 in
  let slot_part p =
    if Hashtbl.mem result_slots p then Some (p, 0L)
    else Hashtbl.find_opt slot_parts p in
  (* The reads of `p`, and its writes other than `store` when [writes]
     allows them; None if anything else uses it. *)
  let rec reads ~writes ~store p acc =
    fold_left_uses (fun acc u ->
      match acc with
      | None -> None
      | Some l ->
          let i = user u in
          match classify_value i with
          | ValueKind.Instruction Opcode.Load -> Some (i :: l)
          | ValueKind.Instruction Opcode.Store
            when operand i 1 == p && operand i 0 != p
                 && (i == store || writes) ->
              if i == store then acc else Some (i :: l)
          | ValueKind.Instruction Opcode.GetElementPtr when operand i 0 == p ->
              reads ~writes ~store i acc
          | ValueKind.Instruction Opcode.Call ->
              let name = value_name (operand i (num_operands i - 1)) in
              let memcpy = name = "llvm.memcpy.inline.p0.p0.i64"
                           || name = "llvm.memcpy.p0.p0.i64" in
              if memcpy && operand i 0 != p && operand i 1 == p
              then Some (i :: l)
              else if memcpy && writes && operand i 0 == p && operand i 1 != p
              then Some (i :: l)
              else None
          | _ -> None) acc p in
  (* Whether an access in `rd` is reachable from just after `call` on a path
     that does not pass `store`. *)
  let read_after_call ~store rd call =
    let seen : (llbasicblock, unit) Hashtbl.t = Hashtbl.create 16 in
    let rec scan = function
      | Before i when i == store -> false
      | Before i when List.memq i rd -> true
      | Before i -> scan (instr_succ i)
      | At_end bb ->
          (match block_terminator bb with
           | Some t -> Array.exists enter (successors t)
           | None -> false)
    and enter bb =
      if Hashtbl.mem seen bb then false
      else (Hashtbl.replace seen bb (); scan (instr_begin bb)) in
    scan (instr_succ call) in
  let in_entry_prefix p =
    let rec go = function
      | Before i when i == p -> true
      | Before i when (match instr_opcode i with
          | Opcode.Alloca | Opcode.GetElementPtr -> true
          | _ -> false) -> go (instr_succ i)
      | _ -> false in
    go (instr_begin (entry_block f)) in
  let forward_from_result_slot store =
    let v = operand store 0 in
    let dst = operand store 1 in
    match loaded v, classify_value dst with
    | Some (load, path), ValueKind.Instruction Opcode.Alloca
      when not !debug_info_enabled
           && type_of v = Llvm_ext.allocated_type dst ->
        let src = operand load 0 in
        (* The local may also be written when the slot is nothing but
           its initial value: the whole slot, read only by this store. *)
        let sole_reader =
          path = [] && Hashtbl.mem result_slots src
          && fold_left_uses (fun ok u ->
               ok && (let i = user u in
                      i == load
                      || (instr_opcode i = Opcode.Call && operand i 0 == src)))
             true src
          && fold_left_uses (fun ok u -> ok && user u == store) true load in
        (match slot_part src, reads ~writes:sole_reader ~store dst (Some []) with
         | Some (slot, base_off), Some rd when in_entry_prefix src ->
             let calls = fold_left_uses (fun l u ->
               let i = user u in
               if instr_opcode i = Opcode.Call && operand i 0 == slot
               then i :: l else l) [] slot in
             if calls = [] || List.exists (read_after_call ~store rd) calls
             then false
             else begin
               let b = match instr_succ src with
                 | Before i -> builder_before context i
                 | At_end bb -> builder_at_end context bb in
               let (part, off, _) = step b (type_of load) src path in
               let off = Int64.add base_off off in
               if align_at (max 1 (alignment slot)) off < alignment dst then begin
                 if part != src then delete_instruction part;
                 false
               end else begin
                 if part != src then Hashtbl.replace slot_parts part (slot, off);
                 if Option.is_none (reads ~writes:false ~store dst (Some [])) then
                   Hashtbl.remove result_slots slot;
                 replace_all_uses_with dst part;
                 delete_instruction dst;
                 true
               end
             end
         | _ -> false)
    | _ -> false in
  let stores = ref [] in
  iter_blocks (fun bb ->
    iter_instrs (fun i ->
      if instr_opcode i = Opcode.Store && not (is_volatile i)
         && lltype_holds_array (type_of (operand i 0))
         && (match classify_value (operand i 0) with
             | ValueKind.Instruction (Opcode.InsertValue | Opcode.Load
                                      | Opcode.ExtractValue)
             | ValueKind.ConstantStruct -> true
             | _ -> false)
      then stores := i :: !stores) bb) f;
  List.iter (fun store ->
    let v = operand store 0 in
    let dst = operand store 1 in
    let b = builder_before context store in
    (* A store of one loaded value copies one place to another of the same
       type, and two typed places are either the same or disjoint (only a
       raw-pointer cast inside unsafe code can make them overlap
       partially). A value assembled from parts writes some parts before
       it reads others, so there the two objects must be told apart. *)
    let whole = loaded v <> None in
    (* Decide every part's source before emitting a part. *)
    let rec plan v =
      if lltype_holds_array (type_of v) then
        match classify_value v with
        | ValueKind.Instruction Opcode.InsertValue ->
            plan (operand v 0); plan (operand v 1)
        | ValueKind.ConstantStruct ->
            for i = 0 to num_operands v - 1 do plan (operand v i) done
        | _ ->
            Option.iter (fun (load, _) ->
              Hashtbl.replace safe load
                (source_unchanged load store
                 && (whole || disjoint dst (operand load 0))))
              (loaded v) in
    if not (forward_from_result_slot store) then begin
      Hashtbl.reset safe;
      plan v;
      emit b (type_of v) dst [] (max 1 (alignment store)) v
    end;
    delete_instruction store) (List.rev !stores);
  (* Drop the aggregate loads this left unused, and those #943's argument
     copies left: SROA splits a first-class aggregate load leaf by leaf even
     when nothing uses it, and that splits the whole alloca into one slot
     per array element, copies included (VirtioUsed_virtio_used_peek kept
     174 byte loads and stores so). *)
  let dead i =
    use_begin i = None
    && lltype_holds_array (type_of i)
    && (match instr_opcode i with
        | Opcode.Load -> not (is_volatile i)
        | Opcode.ExtractValue | Opcode.InsertValue -> true
        | _ -> false) in
  let rec sweep () =
    let victims = ref [] in
    iter_blocks (fun bb ->
      iter_instrs (fun i -> if dead i then victims := i :: !victims) bb) f;
    if !victims <> [] then begin
      List.iter delete_instruction !victims;
      sweep ()
    end in
  sweep ();
  shorten_copies_into_locals dl f

(* Coerce an llvalue to match a destination AST type.
   Invariant: arithmetic values arrive here at i32 (for <=32-bit types) or i64 (for 64-bit types).
   Handles truncation to narrow types, extension to i64, bool conversion,
   and integer -> pointer conversion (inttoptr) for MMIO addresses.
   [src] is the type of [v]. It alone decides how an integer is extended:
   the value is kept, so a signed source is sign-extended and an unsigned
   one zero-extended, whatever [dst] is (GitHub issues #1753, #2316). *)
let rec signed_source = function
  | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeIsize -> true
  | TypeSingleton (t, _) | TypeRefined (_, _, t, _) | TypeMultiple (_, t)
  | TypeIo t | TypeBorrow t | TypeSink t -> signed_source t
  | TypeNamed name ->
      (match Hashtbl.find_opt enum_underlying name with
       | Some t -> signed_source t
       | None -> false)
  | _ -> false

let rec coerce ~(src : Ast.type_expr) v (dst : Ast.type_expr) =
  if is_erased_view_type dst then v
  else
  let vty    = type_of v in
  let dst_ll = ltype_of_ast dst in
  if vty = dst_ll then v
  else if classify_type vty = TypeKind.Struct
          && classify_type dst_ll = TypeKind.Integer then
    (* An aggregate-to-integer conversion is never a Takibi ABI coercion.
       In particular, do not let the scalar arms below manufacture an LLVM
       zext/trunc with a struct operand when call-site type metadata and the
       generated value disagree.  Correct by-value small aggregates already
       have exactly the callee parameter's LLVM struct type and return above. *)
    raise (Error (Printf.sprintf
      "BUG: cannot coerce aggregate LLVM value %s to integer destination %s"
      (string_of_lltype vty) (string_of_lltype dst_ll)))
  else
  let extend ty =
    if vty <> i1_type context && signed_source src then build_sext v ty "sext" builder
    else build_zext v ty "zext" builder in
  match dst with
  | TypeTuple ts ->
      (* Element-wise re-coercion: a tuple built from unhinted literals can
         carry narrower component widths than the destination expects. *)
      let src_at i t = match src with
        | TypeTuple us when List.length us = List.length ts -> List.nth us i
        | _ -> t in
      let from = match src with
        | TypeTuple us when List.length us = List.length ts -> tuple_members us
        | _ -> tuple_members ts in
      let into = tuple_members ts in
      let (agg, _) = List.fold_left (fun (agg, i) t ->
        let cv = build_extractvalue v from.(i) "tupc" builder in
        (build_insertvalue agg (coerce ~src:(src_at i t) cv t) into.(i) "tupc" builder, i + 1))
        (undef dst_ll, 0) ts in
      agg
  | TypePtr _ | TypeAlignedPtr _ | TypeRef _ | TypeRefMut _ ->
      (* inttoptr auto-truncates/zero-extends the source integer to the
         pointer width per the LLVM LangRef, so no manual width-matching
         step is needed -- this works whether the pointer is 32-bit
         (Cortex-M7) or 64-bit (AArch64) without knowing which. A signed
         source is extended first, as `x as usize as *T` does. *)
      (* GitHub issue #316: reaching this branch at all means an integer
         is being manufactured into a pointer (an already-pointer-typed
         source would have matched `vty = dst_ll` above and returned
         early). When the destination is `*io T`, type_inf.ml's
         check_io_ptr_cast_needs_unsafe / check_io_ptr_literal_needs_unsafe
         (pure type-checker-level gates, same shape as the affine/aligned-
         cast checks this file's own note_unsafe_use comment already flags
         as having "no codegen footprint to hook into") already required
         this to be wrapped in `unsafe` -- record that use here so the
         "unnecessary unsafe" lint does not misreport every *io construction
         site as a no-op wrap, mirroring the slice-cast sizeof-shortfall
         case above. *)
      (match dst with
       | TypePtr (TypeIo _) | TypeAlignedPtr (_, TypeIo _) -> note_unsafe_use ()
       | _ -> ());
      let v =
        if vty <> i1_type context && signed_source src
           && integer_bitwidth vty < integer_bitwidth (usize_lltype ())
        then build_sext v (usize_lltype ()) "sext" builder else v in
      build_inttoptr v (pointer_type context) "inttoptr" builder
  | TypeU8 | TypeI8 ->
      if vty = i32_type context || vty = i64_type context
      then build_trunc v (i8_type context) "trunc" builder
      else v
  | TypeU16 | TypeI16 | TypeU16Be ->
      if vty = i32_type context || vty = i64_type context
      then build_trunc v (i16_type context) "trunc" builder
      else v
  | TypeI32 | TypeU32 | TypeU32Be | TypeSrcLoc ->
      if vty = i64_type context then build_trunc v (i32_type context) "trunc" builder
      else if vty = i1_type  context then build_zext  v (i32_type context) "zext"  builder
      else if vty = pointer_type context then
        let i64v = build_ptrtoint v (i64_type context) "ptrtoint" builder in
        build_trunc i64v (i32_type context) "trunc" builder
      else extend (i32_type context)
  | TypeI64 | TypeU64 ->
      if vty = pointer_type context then
        build_ptrtoint v (i64_type context) "ptrtoint" builder
      else extend (i64_type context)
  | TypeIsize ->
      let dst_ty = isize_lltype () in
      let src_bits = integer_bitwidth vty and dst_bits = integer_bitwidth dst_ty in
      if src_bits > dst_bits then build_trunc v dst_ty "trunc" builder
      else if src_bits < dst_bits then extend dst_ty
      else v
  | TypeUsize ->
      let dst_ty = usize_lltype () in
      if vty = pointer_type context then
        (* ptrtoint auto-adjusts to dst_ty's width, whatever it is. *)
        build_ptrtoint v dst_ty "ptrtoint" builder
      else
        let src_bits = integer_bitwidth vty and dst_bits = integer_bitwidth dst_ty in
        if src_bits > dst_bits then build_trunc v dst_ty "trunc" builder
        else if src_bits < dst_bits then extend dst_ty
        else v
  | TypeBool ->
      if vty = i1_type context then v
      else build_icmp Icmp.Ne v (const_int vty 0) "tobool" builder
  | TypeIo t    -> coerce ~src v t
  | TypeVoid    -> v
  | TypeArray _ -> v
  | TypeFn _    -> v
  | TypeVariant _ -> v
  | TypeExists (_, _, body) -> coerce ~src v body
  | TypeNamed _ ->
      (* A struct-typed value is always carried internally as a pointer
         to its alloca (see Var's TypeNamed case) -- field access, struct
         arguments to `*Struct`-typed parameters, etc. all want that
         pointer, so coerce leaves it alone in every context except the
         two places the ABI genuinely needs the AGGREGATE value itself:
         `return <struct-local>;` from a function whose own return type
         is that struct (by value, not `*Struct`), and passing a struct
         local to a by-value (not `*Struct`) call argument. Both funnel
         through this same coerce call. Loading here whenever the source
         is a pointer but the destination is the bare aggregate type
         fixes both without a separate special case at either call site.
         Enum-typed destinations never reach this branch: Var already
         yields the loaded underlying integer for an enum (not a
         pointer), so `vty = dst_ll` is already true above and this
         whole match arm is skipped. *)
      if vty = pointer_type context then build_load dst_ll v "structval" builder
      else v
  | TypeIndexed _ -> v
  | TypeSingleton (base, _) -> coerce ~src v base
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> coerce ~src v base
  | TypeSlice _ -> v   (* fat values are never numerically coerced *)
  | TypeBorrow t | TypeSink t -> coerce ~src v t
  | TypeBorrowMut _ -> v
  | TypeView _ -> v
  | TypeKind | TypeGenericInst _ | TypeIntLit _ | TypeArraySym _ | TypeSliceSym _ ->
      raise (Error (Printf.sprintf
        "BUG: '%s' reached codegen coercion unresolved (should have been \
         rejected by type_inf or resolved by monomorphization -- generics \
         are not implemented yet, GitHub issue #207)" (ty_str dst)))

(* Normalize an index/offset value to usize width for use as a GEP index --
   used by Index/AssignIndex/SliceOf. The old path unconditionally
   truncated to i32 even for a genuinely i64/usize-typed index. On a
   64-bit target (usize = i64) that silently discarded the index's upper
   bits, corrupting any access into a buffer needing more than 2^31
   elements to address -- a real correctness gap given a genuine 64-bit
   address space, even though no actual bare-metal target this project
   ships for has anywhere near enough RAM to trigger it today.
   is_signed controls sext vs zext when WIDENING a narrower type (matches
   the value's own signedness. Raw-pointer offsets are isize and array/slice
   indices are usize, so both already have target pointer width after type
   checking; the extension logic remains useful for literal/intermediate IR;
   only truncates when the source is genuinely WIDER than usize. *)
let to_index_width ~is_signed v =
  let ty = type_of v in
  let target = usize_lltype () in
  if ty = target || ty = pointer_type context then v
  else
    let src_bits = integer_bitwidth ty and dst_bits = integer_bitwidth target in
    if src_bits > dst_bits then build_trunc v target "idxtrunc" builder
    else if src_bits < dst_bits then
      (if is_signed then build_sext v target "idxsext" builder
       else build_zext v target "idxzext" builder)
    else v

(* Promote a value to its arithmetic width based on its AST type.
   <=32-bit types -> i32.  64-bit types -> i64.  bool -> i1 (unchanged).
   Replaces to_i32 for new explicit-width types. *)
let to_arith_width (ast_ty : Ast.type_expr) v = widen_load ast_ty v

(* All 4 call sites (If/While condition codegen, Or/And operand codegen)
   correspond exactly to type_inf.ml's check_cond call sites, which now
   requires TBool (i1) unconditionally -- no more C-style int-truthy
   fallback (see check_cond's own comment). A non-i1 value here would mean
   the type checker's invariant was violated, not a legitimate case to
   silently coerce via `icmp ne 0` like the old fallback did. *)
let as_cond v =
  if type_of v = i1_type context then v
  else raise (Error (Printf.sprintf
    "internal error: as_cond expected i1 (bool), got %s -- type checker's \
     bool-only condition invariant was violated" (string_of_lltype (type_of v))))

(* GitHub issue #321: the "does this type wrap a struct, and if so by what
   name" pattern used to be duplicated across address, read, and write
   lowering.  Field access now has one typed place/value path, but this
   helper remains the single source of truth for the wrappers that may
   contain a struct type.

   Deliberately does NOT cover TypeIo-wrapped (`*io Struct`, which also
   needs a "field access is volatile" flag no plain string can carry) or
   TypeIndexed (a generic struct's own by-value storage, which needs a
   completely different field-address strategy) -- both stay call-site
   -specific, since each needs handling this shared helper can't express
   in a plain `string option`. Does NOT touch lib/type_inf.ml's own
   `struct_instance` (a different representation, `Types.ty` not
   `Ast.type_expr`, already exhaustiveness-checked by OCaml since it's a
   compiler-internal type this file doesn't independently extend). *)
let struct_name_of_type (ty : Ast.type_expr) : string option =
  (* GitHub issue #299: a publish write token has no runtime existence of
     its own -- it IS the pointer to the record it was minted from, so a
     store through it is the instruction a store through `*Record` would
     have been. The type is the entire mechanism, and it has already done
     its work by the time anything here runs. Resolving the name once, at
     the single place that turns a type into a struct name, is what keeps
     field indexing (which must go through struct_llvm_field_index --
     issue #362) from needing a second copy of this rule. *)
  let resolve s = match Publish_registry.record_of_token s with
    | Some record -> record
    | None -> s
  in
  match Ast.strip_singleton ty with
  | TypeNamed s | TypePtr (TypeNamed s) | TypeAlignedPtr (_, TypeNamed s)
  | TypeRef (TypeNamed s) | TypeRefMut (TypeNamed s) -> Some (resolve s)
  | TypeIndexed (s, _) | TypePtr (TypeIndexed (s, _))
  | TypePtr (TypeIo (TypeIndexed (s, _)))
  | TypeAlignedPtr (_, TypeIndexed (s, _))
  | TypeRef (TypeIndexed (s, _)) | TypeRefMut (TypeIndexed (s, _)) ->
      Some (resolve s)
  | _ -> None

(* Look up a struct field by name; returns (field_index, field_ast_type) *)
let field_info struct_name fname =
  let fields = match Hashtbl.find_opt struct_fields struct_name with
    | Some fs -> fs
    | None -> raise (Error (Printf.sprintf "Unknown struct: %s" struct_name))
  in
  let rec find i = function
    | [] -> raise (Error (Printf.sprintf "No field '%s' in struct '%s'" fname struct_name))
    | (n, t) :: _ when n = fname -> (i, t)
    | _ :: rest -> find (i + 1) rest
  in
  let (ast_index, ty) = find 0 fields in
  (* Issue #362: alignment padding makes these diverge. *)
  let llvm_index = match Hashtbl.find_opt struct_llvm_field_index struct_name with
    | Some map when ast_index < Array.length map -> map.(ast_index)
    | _ -> ast_index
  in
  (llvm_index, ty)

(* Pre-scan only mutable Let bindings -- immutable ones need no alloca.
   For-loop counters ("__for_<name>") are also pre-allocated here.
   Each entry also carries the originating statement's loc, used to give the
   DWARF DILocalVariable (see gen_func) its declaration line -- Let itself
   is the located node, so this is the same loc gen_stmt would attach to it. *)
let rec collect_lets stmts =
  List.concat_map (fun s ->
    match s.desc with
    | Let (true, name, ty_opt, _, align_opt) -> [(s, name, ty_opt, s.loc, align_opt)]
    | Block ss | UnsafeBlock ss   -> collect_lets ss
    | If (_, t, e)                -> collect_lets t @ collect_lets e
    | While (_, b)                -> collect_lets b
    | For (name, _, _, _, body)   ->
        (* type_inf.ml's For case now registers "__for_<name>" in
           raw_locals with the bounds' own base type (sync rule), so
           resolve_local_ast finds the real type via local_types --
           `None` here is a dead fallback, never actually consulted, but
           kept `None` (rather than the old hardcoded `Some TypeI32`) so
           it doesn't misleadingly suggest i32 is still the answer. *)
        (s, "__for_" ^ name, None, s.loc, None) :: collect_lets body
    | ForEach (name, _, body)     -> (s, "__foreach_" ^ name, Some TypeUsize, s.loc, None) :: collect_lets body
    | Match (_, arms)             ->
        List.concat_map (fun arm ->
          match arm with
          | ArmVariant (_, _, _, body) -> collect_lets body
          | ArmWild body | ArmMiss body            -> collect_lets body
          | ArmIntLit (_, body) | ArmByteSliceLit (_, body) -> collect_lets body
        ) arms
    | LetMatch (_, name, ty_opt, _, arms) ->
        (* Always alloca-based internally regardless of the surface
           `mut` (an arm's own `name = e;` needs a memory location to
           assign into no matter what -- see type_inf.ml's LetMatch case
           for where the surface mut/non-mut distinction is actually
           enforced), so this always contributes its own alloca entry,
           unlike Match above which only ever pre-allocates what its
           ARMS separately declare. GitHub issue #207: ty_opt passed
           straight through (rather than always wrapped in Some) mirrors
           the plain Let case just above and the For case's own None-
           passthrough just below -- resolve_local_ast/local_types
           resolves the real (type-inferred) type at alloca time either
           way, exactly the same established mechanism an unannotated
           plain `let` already relies on. *)
        (s, name, ty_opt, s.loc, None) ::
        List.concat_map (fun arm ->
          match arm with
          | ArmVariant (_, _, _, body) -> collect_lets body
          | ArmWild body | ArmMiss body            -> collect_lets body
          | ArmIntLit (_, body) | ArmByteSliceLit (_, body) -> collect_lets body
        ) arms
    | _                           -> []
  ) stmts

(* Mutable variant payloads need stable storage because `borrow mut` passes
   their address to callees. Pre-collect them just like mutable lets so a
   match inside a loop does not execute an alloca on every iteration. *)
let rec collect_mutable_pattern_binders resolution stmts =
  List.concat_map (fun (s : Ast.stmt) ->
    match s.desc with
    | Block body | UnsafeBlock body | While (_, body) | For (_, _, _, _, body)
    | ForEach (_, _, body) -> collect_mutable_pattern_binders resolution body
    | If (_, yes, no) ->
        collect_mutable_pattern_binders resolution yes
        @ collect_mutable_pattern_binders resolution no
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.mapi (fun index arm ->
          match arm with
          | ArmVariant (vtype, cname, binding, body) ->
              let here = match binding with
                | Some (PayloadBind (name, true)) ->
                    (* An arm of a generic variant is written with its bare
                       name; the layout has the name of the instance. *)
                    let vtype = match Type_inf.generic_variant_site_instance s.loc with
                      | Some (generic, targs) when generic = vtype ->
                          Generic_variant.instance_name generic targs
                      | _ -> vtype in
                    let layout = variant_case vtype cname in
                    let schema = match layout.variant_payload with
                      | Some schema -> schema
                      | None -> raise (Error (Printf.sprintf
                          "BUG: nullary variant %s::%s has a mutable binder"
                          vtype cname))
                    in
                    let payload_ty = match_payload_type s.loc cname schema in
                    if is_erased_view_type payload_ty then []
                    else
                      let id = match Local_bindings.id_for_arm resolution s.loc index with
                        | Some id -> id
                        | None -> raise (Error (Printf.sprintf
                            "BUG: no binding identity for mutable variant binder '%s'" name))
                      in
                      [(id, name, payload_ty, s.loc)]
                | _ -> []
              in
              here @ collect_mutable_pattern_binders resolution body
          | ArmWild body | ArmMiss body -> collect_mutable_pattern_binders resolution body
          | ArmIntLit (_, body) | ArmByteSliceLit (_, body) ->
              collect_mutable_pattern_binders resolution body
        ) arms |> List.concat
    | Let _ | LetTuple _ | Return _ | Expr _ | Yield _ | Break | Continue
    | StaticAssert _ -> []
  ) stmts

(* Immutable `let` bindings normally stay as SSA values (Imm) so codegen can
   keep using the existing narrowing/range machinery. Under -g, however, GDB
   needs a stable address for `info locals` / `p name`; Llvm_debuginfo exposes
   dbg.declare but not dbg.value. collect_immutable_lets lets gen_func create
   a debug-only alloca for each immutable binding while leaving the real
   codegen binding as Imm. *)
let rec collect_immutable_lets stmts =
  List.concat_map (fun s ->
    match s.desc with
    | Let (false, name, ty_opt, Some _, _) -> [(s, name, ty_opt, s.loc, 0)]
    | LetTuple (names, _)          -> List.mapi (fun slot name -> (s, name, None, s.loc, slot)) names
    | Block ss | UnsafeBlock ss   -> collect_immutable_lets ss
    | If (_, t, e)                -> collect_immutable_lets t @ collect_immutable_lets e
    | While (_, b)                -> collect_immutable_lets b
    | For (_, _, _, _, body)      -> collect_immutable_lets body
    | ForEach (_, _, body)        -> collect_immutable_lets body
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        (* LetMatch's own bound name is always alloca-based internally
           regardless of surface mut (no entry contributed here), but a
           block-diverging arm can still contain its own nested
           immutable lets needing a debug alloca. *)
        List.concat_map (fun arm ->
          match arm with
          | ArmVariant (_, _, _, body) -> collect_immutable_lets body
          | ArmWild body | ArmMiss body            -> collect_immutable_lets body
          | ArmIntLit (_, body) | ArmByteSliceLit (_, body) -> collect_immutable_lets body
        ) arms
    | _                           -> []
  ) stmts

(* GitHub issue #184: sync rule with type_inf.ml's own
   rewrite_letmatch_arm_bodies (see its comment for the full rationale) --
   LetMatch's arms end in `Yield e`, but the shared `Match` codegen just
   below (switch, per-arm blocks, fall-through-to-merge) has no notion of
   "capture this arm's value into a name"; a bare `Yield e` walked through
   it just evaluates `e` and discards it (correct for an ordinary `match`
   STATEMENT). LetMatch's own codegen case rewrites each arm's terminal
   `Yield e` into `Expr (Assign (Var name, e))` -- the exact `name = e;`
   shape the pre-#184 sentinel-rewrite parser hack used to produce --
   immediately before delegating to the shared Match codegen, so that
   codegen needs no LetMatch-specific awareness at all: it just sees an
   ordinary store into `name`'s alloca via Assign's own existing codegen
   (the new gen_expr case above). *)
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

(* -- resolve helpers: map AST annotation -> Ast.type_expr using HM results -- *)

(* `pt = None` (no type-inference results at all) is a genuine, supported
   mode -- unit tests build IR via gen_program with no prior inference pass
   (see usize_lltype's own comment for the same convention) -- so THAT
   fallback stays a graceful default, not a bug.

   Once `pt = Some _` (a fully type-checked program IS available), the
   ENCLOSING FUNCTION (`fname`) failing to resolve within it is an internal
   inconsistency: gen_program's Pass 1 registers every function's signature
   before Pass 2 ever asks to resolve one of its locals, so this should be
   structurally unreachable -- raise loudly rather than silently guessing.

   A specific LOCAL/PARAMETER `name` failing to resolve within an
   otherwise-found function is different: llvm_gen.ml's own `collect_lets`
   synthesizes names type_inf.ml never registers at all (e.g.
   `"__foreach_" ^ name` for a for-in loop's slice index, paired with an
   explicit `Some TypeUsize` hint) purely for DWARF variable declarations
   -- a real, legitimate case, not a bug. So `ty_opt` (an explicit hint
   from the caller) is still honored here; only "neither inference nor an
   explicit hint has anything to say" is the truly-unreachable case worth
   raising on. *)
let resolve_local_ast (pt : Types.program_types option) fname name ty_opt =
  let resolved = match pt with
    | None -> (match ty_opt with Some t -> t | None -> TypeI32)
    | Some pt ->
        match Types.StringMap.find_opt fname pt.Types.functions with
        | None -> raise (Error (Printf.sprintf
            "BUG: resolve_local_ast: function '%s' not found in type-checked program" fname))
        | Some fi ->
            (match List.assoc_opt name fi.Types.param_types with
             | Some t -> t
             | None ->
                 match Types.StringMap.find_opt name fi.Types.local_types with
                 | Some inferred ->
                     (* local_types is keyed only by source name, so a later
                        binding in a disjoint lexical scope may have replaced
                        this binding's entry.  An explicit annotation belongs
                        to this exact Let node and therefore wins, except for
                        the two immutable proof-strengthening cases preserved
                        by type_inf: refined integers and longer slices. *)
                     (match ty_opt, inferred with
                      | Some declared, TypeRefined (_, _, base, _)
                        when declared = base -> inferred
                      | Some (TypeSlice (decl_el, decl_min, _)),
                        TypeSlice (infer_el, infer_min, _)
                        when decl_el = infer_el && infer_min > decl_min -> inferred
                      | Some declared, _ -> declared
                      | None, _ -> inferred)
                 | None ->
                     match ty_opt with
                     | Some t -> t
                     | None -> raise (Error (Printf.sprintf
                         "BUG: resolve_local_ast: '%s' in function '%s' not found in \
                          type-checked program and no explicit type hint was given"
                         name fname)))
  in
  resolve_special_type resolved

let resolve_ret_ast (pt : Types.program_types option) fname ty_opt =
  let resolved = match pt with
    | None -> (match ty_opt with Some t -> t | None -> TypeVoid)
    | Some pt ->
        match Types.StringMap.find_opt fname pt.Types.functions with
        | None -> raise (Error (Printf.sprintf
            "BUG: resolve_ret_ast: function '%s' not found in type-checked program" fname))
        | Some fi -> fi.Types.ret_type
  in
  resolve_special_type resolved

let function_key (pt : Types.program_types option) (fdef : Ast.func) =
  match pt with
  | None -> fdef.name
  | Some pt ->
      let declared = List.map snd fdef.params in
      let rec abi_type = function
        | TypeView (name, _) -> TypeView (name, [])
        | TypeVariant (name, args, targs) -> TypeVariant (name, args, targs)
        | TypeExists (_, _, body) -> abi_type body
        | TypeBorrow t | TypeBorrowMut t | TypeSink t
        | TypeAlignedPtr (_, t) -> abi_type t
        | TypeSingleton (t, _) -> abi_type t
        | TypeIndexed (name, _) -> TypeIndexed (name, [])
        | t -> t
      in
      let matches _ fi =
        List.length declared = List.length fi.Types.param_types &&
        List.for_all2 (fun d (_, actual) -> match d with
          | Some t -> abi_type t = abi_type actual | None -> true) declared fi.Types.param_types
      in
      (* The exact name, then the contiguous run of keys under the
         instance prefix: a range read of the sorted map rather than a scan
         of every function per function (#917, quadratic in the kernel). *)
      let prefix = "_TK_" ^ fdef.name ^ "__" in
      let exact = match Types.StringMap.find_opt fdef.name pt.Types.functions with
        | Some fi -> [ (fdef.name, fi) ] | None -> [] in
      let instances = match Types.StringMap.find_first_opt
          (fun key -> String.compare key prefix >= 0) pt.Types.functions with
        | Some (key, _) when String.starts_with ~prefix key ->
            Types.StringMap.to_seq_from prefix pt.Types.functions
            |> Seq.take_while (fun (key, _) -> String.starts_with ~prefix key)
            |> List.of_seq
        | _ -> [] in
      let candidates = List.filter (fun (key, fi) -> matches key fi)
          (if instances = [] then exact
           else List.sort (fun (a, _) (b, _) -> String.compare a b) (exact @ instances))
      in
      match candidates with
      | [(key, _)] -> key
      | _ -> fdef.name

(* -- Runtime trap checks -------------------------------------------------- *)
(* The only helpers that emit llvm.trap also record the corresponding source
   obligation.  gen_program additionally compares the final IR call count to
   trap_sites, catching a future direct call or accounting-only edit. *)
let emit_trap_call () =
  let trap_ft = function_type (void_type context) [||] in
  let trap_fn = declare_function "llvm.trap" trap_ft !the_module in
  ignore (build_call trap_ft trap_fn [||] "" builder);
  ignore (build_unreachable builder)

let emit_recorded_trap_when loc what bad ~bad_name ~ok_name =
  record_trap loc what;
  let cur_f  = block_parent (insertion_block builder) in
  let bad_bb = append_block context bad_name cur_f in
  let ok_bb  = append_block context ok_name  cur_f in
  ignore (build_cond_br bad bad_bb ok_bb builder);
  position_at_end bad_bb builder;
  emit_trap_call ();
  position_at_end ok_bb builder

let emit_recorded_trap_block loc what ~bad_bb ~ok_bb =
  record_trap loc what;
  position_at_end bad_bb builder;
  emit_trap_call ();
  position_at_end ok_bb builder

let count_occurrences source needle =
  let nlen = String.length needle in
  let rec loop offset count =
    let k = Text_search.find_sub source offset needle in
    if k < 0 then count else loop (k + nlen) (count + 1)
  in
  if nlen = 0 then 0 else loop 0 0

let assert_trap_accounting_consistent () =
  (* Every use of llvm.trap: the helpers only ever call it. Counting uses
     rather than printing the module and searching it saves seconds on the
     kernel (#917), and a use that is not a call is counted too. *)
  let ir_calls = match lookup_function "llvm.trap" !the_module with
    | None -> 0
    | Some f -> fold_left_uses (fun n _ -> n + 1) 0 f in
  let recorded = List.length !trap_sites in
  if ir_calls <> recorded then
    raise (Error (Printf.sprintf
      "BUG: runtime trap/accounting mismatch: emitted %d llvm.trap calls but recorded %d trap sites"
      ir_calls recorded))

(* Bounds check for [T; N] arrays. Traps via llvm.trap when idx >= N (unsigned compare).
   The unsigned compare also catches negative indices (idx < 0) as too-large unsigned values.
   n_llv is built at idx_v's OWN width (usize width via to_index_width, not
   hardcoded i32): comparing a usize-width idx_v against a hardcoded i32
   constant would be an LLVM type mismatch on a 64-bit target. *)
(* GitHub issue #797: type_inf.ml's reason a range fact was missing at
   this index, appended to the trap-site report (same error). *)
let range_fact_reason idx_loc =
  match Hashtbl.find_opt Type_inf.range_fact_unavailable_at
          (!current_runtime_bounds_key, idx_loc) with
  | Some r -> "; " ^ r
  | None -> ""

let emit_bounds_check ~idx_loc loc idx_ty idx_v n =
  let what = Printf.sprintf
    "array bounds check remains: index type %s cannot prove range {0..<%d}%s"
    (ty_str idx_ty) n (range_fact_reason idx_loc) in
  let n_llv = const_int (type_of idx_v) n in
  let cmp   = build_icmp Icmp.Uge idx_v n_llv "oob_cmp" builder in
  emit_recorded_trap_when loc what cmp ~bad_name:"oob" ~ok_name:"idx_ok"

let byte_swap width v =
  let ty = if width = 16 then i16_type context else i32_type context in
  let ft = function_type ty [| ty |] in
  let fn = declare_function (Printf.sprintf "llvm.bswap.i%d" width) ft !the_module in
  build_call ft fn [| v |] (Printf.sprintf "bswap%d" width) builder

(* An unsigned host-order number wide enough for a signed comparison. *)
let wire_check_value v = build_zext v (i64_type context) "wire_zext" builder

(* Checked refined cast: `expr as {lo..<hi}` where the source type cannot
   prove the target range. Mirrors `int as ExhaustiveEnum` (switch + trap):
   the cast is the explicit, runtime-checked bridge from unproven integers
   into a refined type, and under the trap-site rejection it becomes a compile error
   unless the source range is provable.
   The comparison is the one of the source's values (GitHub issue #2129): a
   signed source is compared as signed; an unsigned one is never below a
   negative bound and never reaches one as its upper end. Where a bound does
   not fit the source's width, both are compared in 64 bits. *)
let emit_refined_cast_check loc src_ty v lo hi =
  let what = Printf.sprintf
    "checked cast remains: %s as {%d..<%d} needs a runtime range check"
    (ty_str src_ty) lo hi in
  let v = if type_of v = i1_type context
          then build_zext v (i32_type context) "zext" builder else v in
  let unsigned = is_unsigned src_ty in
  let lo, hi = if unsigned then max lo 0, max hi 0 else lo, hi in
  let width = integer_bitwidth (type_of v) in
  let fits k =
    width >= 64
    || (if unsigned then k < 1 lsl width
        else k >= - (1 lsl (width - 1)) && k < 1 lsl (width - 1)) in
  let v = if fits lo && fits hi then v
    else (if unsigned then build_zext else build_sext)
           v (i64_type context) "rc_wide" builder in
  let cty = type_of v in
  let below, not_below =
    if unsigned then Icmp.Ult, Icmp.Uge else Icmp.Slt, Icmp.Sge in
  let lt  = build_icmp below v (const_int cty lo) "rc_lt" builder in
  let ge  = build_icmp not_below v (const_int cty hi) "rc_ge" builder in
  let bad = build_or lt ge "rc_bad" builder in
  emit_recorded_trap_when loc what bad ~bad_name:"rc_trap" ~ok_name:"rc_ok"

(* Division and remainder are only defined when the divisor is nonzero.
   Type inference records the shared ValueFacts decision for this exact
   expression; codegen consumes it rather than reconstructing a second proof. *)
let emit_divisor_check loc operation divisor_ty divisor =
  if not (Hashtbl.mem Type_inf.divisor_proven_nonzero_at loc) then begin
    let what = Printf.sprintf
      "%s by zero check remains: divisor type %s does not prove a nonzero value%s"
      operation (ty_str divisor_ty) (range_fact_reason loc) in
    let zero = const_int (type_of divisor) 0 in
    let bad = build_icmp Icmp.Eq divisor zero "divzero_cmp" builder in
    emit_recorded_trap_when loc what bad
      ~bad_name:"divzero_trap" ~ok_name:"divzero_ok"
  end

(* LLVM signed division/remainder is also undefined for MIN / -1.  Keep this
   separate from the zero-divisor obligation: either operand fact can prove
   this pair impossible, and the trap-site rejection should identify the missing proof
   precisely. *)
let emit_signed_division_overflow_check loc operation lhs_ty lhs rhs =
  if not (Hashtbl.mem Type_inf.signed_division_overflow_proven_safe_at loc)
  then begin
    let bits = integer_bitwidth (type_of lhs) in
    let min_value = Int64.shift_left 1L (bits - 1) in
    let min_ll = const_of_int64 (type_of lhs) min_value true in
    let minus_one = const_of_int64 (type_of rhs) (-1L) true in
    let lhs_min = build_icmp Icmp.Eq lhs min_ll "divmin_cmp" builder in
    let rhs_minus_one =
      build_icmp Icmp.Eq rhs minus_one "divnegone_cmp" builder in
    let bad = build_and lhs_min rhs_minus_one "divoverflow_cmp" builder in
    let what = Printf.sprintf
      "signed %s overflow check remains: operand type %s cannot prove MIN / -1 impossible"
      operation (ty_str lhs_ty) in
    emit_recorded_trap_when loc what bad
      ~bad_name:"divoverflow_trap" ~ok_name:"divoverflow_ok"
  end

(* LLVM marks signed MIN % -1 as undefined even though the mathematical
   remainder is representable and uniquely zero.  Define that case directly
   instead of manufacturing a runtime error in the source language. *)
let build_defined_signed_remainder lhs rhs =
  let cur_f = block_parent (insertion_block builder) in
  let minus_one = const_of_int64 (type_of rhs) (-1L) true in
  let is_minus_one = build_icmp Icmp.Eq rhs minus_one "remnegone_cmp" builder in
  let zero_bb = append_block context "remnegone" cur_f in
  let srem_bb = append_block context "srem" cur_f in
  let done_bb = append_block context "srem_done" cur_f in
  ignore (build_cond_br is_minus_one zero_bb srem_bb builder);
  position_at_end zero_bb builder;
  let zero = const_int (type_of lhs) 0 in
  ignore (build_br done_bb builder);
  let zero_end = insertion_block builder in
  position_at_end srem_bb builder;
  let remainder = build_srem lhs rhs "modtmp" builder in
  ignore (build_br done_bb builder);
  let srem_end = insertion_block builder in
  position_at_end done_bb builder;
  build_phi [(zero, zero_end); (remainder, srem_end)] "modtmp" builder

(* Bounds check against a slice's RUNTIME length (a usize-width value).
   The index arrives i32-widened (widen_load invariant); zext to the
   length's width first -- a negative i32 zext-widens to a huge unsigned
   value, so the single unsigned compare catches both directions.
   min_len only feeds the trap-site message. *)
let emit_bounds_check_dyn ~idx_loc loc idx_ty idx_v min_len len_v =
  let what = Printf.sprintf
    "slice bounds check remains: index type %s cannot prove range {0..<%d} \
     (the slice's compile-time minimum length)%s"
    (ty_str idx_ty) min_len (range_fact_reason idx_loc) in
  let lw = type_of len_v in
  let idx_w = if type_of idx_v = lw then idx_v
              else build_zext idx_v lw "zext" builder in
  let cmp = build_icmp Icmp.Uge idx_w len_v "oob_cmp" builder in
  emit_recorded_trap_when loc what cmp ~bad_name:"oob" ~ok_name:"idx_ok"

(* -- Slice (fat value {ptr, len}) helpers --------------------------------- *)

let slice_ptr fat = build_extractvalue fat 0 "s_ptr" builder
let slice_len fat = build_extractvalue fat 1 "s_len" builder

let make_slice ptr len =
  let v0 = undef (ltype_of_ast (TypeSlice (TypeU8, 0, SliceWritable))) in
  let v1 = build_insertvalue v0 ptr 0 "s0" builder in
  build_insertvalue v1 len 1 "s" builder

let gen_slice_eq_values elem_ty av bv =
  let usz = usize_lltype () in
  let i1t = i1_type context in
  let aptr = slice_ptr av and alen = slice_len av in
  let bptr = slice_ptr bv and blen = slice_len bv in
  let cur_f = block_parent (insertion_block builder) in
  let entry_bb = insertion_block builder in
  let cond_bb = append_block context "se_cond" cur_f in
  let body_bb = append_block context "se_body" cur_f in
  let done_bb = append_block context "se_done" cur_f in
  let len_eq = build_icmp Icmp.Eq alen blen "se_len_eq" builder in
  ignore (build_cond_br len_eq cond_bb done_bb builder);
  position_at_end cond_bb builder;
  let i_phi = build_phi [ (const_int usz 0, entry_bb) ] "se_i" builder in
  let at_end = build_icmp Icmp.Eq i_phi alen "se_at_end" builder in
  ignore (build_cond_br at_end done_bb body_bb builder);
  position_at_end body_bb builder;
  let ap = build_gep (ltype_of_ast elem_ty) aptr [| i_phi |] "se_ap" builder in
  let la = build_load (ltype_of_ast elem_ty) ap "se_la" builder in
  let bp = build_gep (ltype_of_ast elem_ty) bptr [| i_phi |] "se_bp" builder in
  let lb = build_load (ltype_of_ast elem_ty) bp "se_lb" builder in
  let eqv = build_icmp Icmp.Eq la lb "se_eqv" builder in
  let i_next = build_add i_phi (const_int usz 1) "se_next" builder in
  add_incoming (i_next, insertion_block builder) i_phi;
  ignore (build_cond_br eqv cond_bb done_bb builder);
  position_at_end done_bb builder;
  build_phi [ (const_int i1t 0, entry_bb);
              (const_int i1t 1, cond_bb);
              (const_int i1t 0, body_bb) ] "se_res" builder

(* Effective compile-time minimum length of the slice named [id]:
   the binding's own minimum, upgraded by any active if-condition narrowing
   (narrowing_ctx, Mut bindings only -- Imm bindings are replaced in the
   locals table directly by apply_narrowing). *)
let effective_slice_min id m =
  match Hashtbl.find_opt narrowing_ctx id with
  | Some (TypeSlice (_, m2, _)) -> max m m2
  | _ -> m

(* GitHub issue #217: what an Index/SliceOf base resolves to -- an array's
   own address and length, a slice's fat value and minimum length, or a
   loaded pointer value (with whether it was reached through an `io`
   field/variable). Mirrors type_inf.ml's place_undecayed_type + its
   TArray/TSlice/TPtr classification, but at the codegen level (an actual
   address/value, not just a type). *)
type index_storage =
  | IdxArray of Ast.type_expr * int * llvm_place * bool  (* volatile *)
  | IdxSlice of Ast.type_expr * int * llvm_value
  | IdxPtr   of Ast.type_expr * llvm_value * bool

(* LLVM's OCaml bindings intentionally expose pointers and ordinary SSA
   values through the same [llvalue] type.  Keep that erasure at the final
   binding boundary, not in Takibi's lowering API: an addressable place must
   be explicitly loaded (or have its address requested) before a value-only
   operation can consume it. *)
and llvm_place = Place of llvalue * int option
and llvm_value = Value of llvalue

type field_access =
  | FieldPlace of Ast.type_expr * llvm_place * bool
      (* declared field type, address, volatile-through-base *)
  | FieldValue of Ast.type_expr * llvm_value

let place_ptr (Place (ptr, _)) = ptr
let value_ll (Value value) = value

(* The alignment of a place (GitHub issue #2160). [Place (ptr, None)] is
   aligned as its type asks. [Place (ptr, Some n)] was reached through a
   field: n is what the struct's own alignment and the offsets on the path
   prove, which is less than the type asks in a `struct packed`. *)
let data_layout () = match !target_data with
  | Some dl -> dl
  | None -> raise (Error "BUG: a place before the data layout")

let rec type_align ty =
  let natural t = Llvm_target.DataLayout.abi_align (ltype_of_ast t) (data_layout ()) in
  match ty with
  | TypeIo t -> type_align t
  | TypeArray (t, _) -> type_align t
  | TypeNamed n | TypeIndexed (n, _) ->
      max (natural ty) (Option.value ~default:1 (Hashtbl.find_opt struct_alignments n))
  | _ -> natural ty

(* The largest power of two that divides both; [offset] 0 changes nothing. *)
let align_at_offset align offset =
  if offset = 0 then align else min align (offset land (- offset))

let field_place_align base_align base_ty llty idx =
  let base = match base_align with Some n -> n | None -> type_align base_ty in
  let offset = Llvm_target.DataLayout.offset_of_element llty idx (data_layout ()) in
  Some (align_at_offset base (Int64.to_int offset))

let element_place_align array_align elem_ty =
  Option.map (fun n ->
    align_at_offset n (Int64.to_int
      (Llvm_target.DataLayout.abi_size (ltype_of_ast elem_ty) (data_layout ()))))
    array_align

(* An address of its own (`&p.f`, a decayed or sliced array) is a pointer
   to [ty], and every user of it relies on [ty]'s alignment. *)
let require_place_align loc what ty (Place (_, align)) =
  match align with
  | Some n when n < type_align ty ->
      raise (Types.TypeError (loc, Printf.sprintf
        "%s needs %d-byte alignment for %s, but only %d is proven here: a \
         struct packed has the alignment that its own align(N) declares, 1 \
         without one; declare align(%d) or larger on the struct if the \
         field's offset allows it, or copy the value"
        what (type_align ty) (ty_str ty) n (type_align ty)))
  | _ -> ()

(* Give a load or store the alignment of its place when that is below the
   type's. A volatile access is one access of a device or of shared memory
   and must stay whole, so it is refused instead of split. *)
let align_access loc ty (Place (_, align) as place) is_volatile inst =
  if is_volatile then
    require_place_align loc "a volatile (`io`) access" ty place;
  (match align with
   | Some n when n < Llvm_target.DataLayout.abi_align
                       (ltype_of_ast ty) (data_layout ()) ->
       set_alignment n inst
   | _ -> ());
  if is_volatile then set_volatile true inst

let load_place ?(name="place") loc ty (Place (ptr, _) as place) is_volatile =
  let storage_ty, is_volatile = match ty with
    | TypeIo inner -> inner, true | _ -> ty, is_volatile in
  let loaded = build_load (ltype_of_ast storage_ty) ptr name builder in
  align_access loc storage_ty place is_volatile loaded;
  Value (to_arith_width storage_ty loaded)

(* A function's name as a value: the function pointer and its type. *)
let function_value name =
  let (ft, f) = Hashtbl.find functions name in
  let param_asts = match Hashtbl.find_opt func_param_ast_types name with
    | Some ps -> ps | None -> []
  in
  let ret_ast = match Hashtbl.find_opt func_ret_ast_types name with
    | Some r -> r | None -> TypeVoid
  in
  (* GitHub issue #897: an indirect call uses the Takibi small-variant
     convention. An extern or external entry that keeps the aggregate one
     cannot become a function value. *)
  let expected = takibi_function_type ret_ast
    (param_asts
     |> List.filter (fun t -> not (is_erased_view_type t))
     |> List.map (fun t -> match t with
          | TypeBorrowMut _ -> ltype_of_ast t
          | _ -> abi_param_lltype_of_ast t)
     |> Array.of_list) in
  if expected <> ft then
    raise (Error (Printf.sprintf
      "function '%s' passes a small variant or an array-holding value in the convention non-Takibi code uses (extern or --external-entry); it cannot be used as a function value"
      name));
  (TypeFn (param_asts, ret_ast, safe_row None), f)

(* What a pointer to a place points to: the checker's rule for a register
   (#2525), so that accesses through the pointer stay volatile. *)
let io_pointee is_volatile = function
  | TypeIo _ as ty -> ty
  | TypeNamed name as ty when Io_struct_registry.is_io name -> ty
  | ty when is_volatile -> TypeIo ty
  | ty -> ty

(* What `*p` reads or writes: the type of the value, and whether the access
   is volatile. Every pointer form is named here and any other type is an
   error: a form that is not known must not store a value at the 32 bits it
   is carried in, or lose the volatile flag (GitHub issue #2281). *)
let pointee_access (loc : Ast.loc) ty =
  match Ast.strip_singleton ty with
  | TypePtr inner | TypeAlignedPtr (_, inner)
  | TypeRef inner | TypeRefMut inner ->
      (match inner with
       | TypeIo value -> (value, true)
       | value -> (value, false))
  | other -> raise (Error (Printf.sprintf
      "line %d: dereference of non-pointer type %s"
      loc.Lexing.pos_lnum (ty_str other)))

(* -- Expression codegen --------------------------------------------------- *)
(* Returns (ast_type, llvalue).  ast_type is needed for Deref to know
   the element type when emitting a load instruction (LLVM 19 opaque ptrs). *)

let rec gen_expr ?expected_ty locals (e : Ast.expr) : Ast.type_expr * llvalue =
  match e.desc with
  | IntLit i ->
      (* When the caller already knows exactly what type this literal must
         become (a Let's declared/resolved type, a function's return type,
         a call argument's parameter type, a struct/array literal field's
         type, ...), construct the LLVM constant DIRECTLY at that width,
         via ?expected_ty -- rather than always guessing from the value's
         own magnitude and coercing after the fact. This is what makes a
         literal in an already-typed position genuinely polymorphic all
         the way through codegen, not just at the HM type-inference level:
         no i32 (or i64) intermediate representation exists to widen/
         truncate away, not even conceptually -- see CLAUDE.md's "64-bit
         Integer Literals" section for the follow-up this closes (that
         section's own example showed the intermediate i32 stage being
         erased only by LLVM's own constant folding, which is invisible
         and not something to rely on architecturally). *)
      let direct_ty = match expected_ty with
        | Some (TypeIo t) -> Some t  (* io is a storage qualifier; values are never tagged io *)
        | other -> other
      in
      (match direct_ty with
       | Some TypeU16Be ->
           (* GitHub issue #186: a literal bound to u16be is written the
              CONVENTIONAL (logical/host-order-looking) way, e.g. 0x0806 for
              an Ethertype -- not the raw wire-order bit pattern. Swap it at
              COMPILE time so `hdr.field == 0x0806` compares correctly
              against the field's own raw, unswapped-at-load stored bytes;
              this is the exact transform an explicit `0x0806 as u16be`
              cast performs at runtime via the Cast case's bswap above, just
              folded away here since the input is already a constant. *)
           let n = Int64.to_int (Int64.logand i 0xFFFFL) in
           let swapped = ((n land 0xFF) lsl 8) lor ((n lsr 8) land 0xFF) in
           (TypeU16Be, const_of_int64 (i16_type context) (Int64.of_int swapped) true)
       | Some TypeU32Be ->
           (* Same compile-time swap as TypeU16Be just above, 32-bit width. *)
           let n = Int64.logand i 0xFFFFFFFFL in
           let b0 = Int64.logand n 0xFFL in
           let b1 = Int64.logand (Int64.shift_right_logical n 8) 0xFFL in
           let b2 = Int64.logand (Int64.shift_right_logical n 16) 0xFFL in
           let b3 = Int64.logand (Int64.shift_right_logical n 24) 0xFFL in
           let swapped = Int64.logor (Int64.shift_left b0 24)
             (Int64.logor (Int64.shift_left b1 16)
                (Int64.logor (Int64.shift_left b2 8) b3)) in
           (TypeU32Be, const_of_int64 (i32_type context) swapped true)
       | Some ((TypeI8|TypeI16|TypeI32|TypeI64
               |TypeU8|TypeU16|TypeU32|TypeU64|TypeIsize|TypeUsize|TypeBool) as ty) ->
           (ty, const_of_int64 (ltype_of_ast ty) i true)
       | _ ->
           (* No usable hint (or an exotic destination -- TypeRefined,
              TypeSlice, a pointer, ... -- already served correctly by the
              guess below): represent the literal at i32 width when it
              fits NON-NEGATIVELY there (0..0x7FFFFFFF), or i64 otherwise
              -- never the FULL signed i32 range. This asymmetry is
              deliberate, not an oversight: with no hint, gen_expr has no
              visibility into what type this bare literal will eventually
              be coerced to (i64/signed vs u64/unsigned), and coerce's
              widening direction (build_sext vs build_zext) depends
              entirely on the DESTINATION type's signedness. An i32
              representation can only be safely widened either way --
              reconstructing the exact same 64-bit value regardless of
              which extension the destination applies -- when bit 31 is
              clear; once bit 31 is set, sign- and zero-extension diverge
              (e.g. 0xFFFFFFFFFFFFFFFF, i.e. Int64 -1, would wrongly
              become 0x00000000FFFFFFFF if zero-extended from a truncated
              i32 -1, instead of staying all-ones). Routing anything with
              bit 31 set through the i64-native path instead sidesteps the
              ambiguity entirely: i64 -> narrower is always a plain,
              sign-agnostic build_trunc (see coerce's and to_i32's
              narrowing branches), so a wide value is always reconstructed
              correctly no matter which narrower type it is eventually
              used as. Never silently truncate to i32 the way an
              unconditional `const_int i32_type i` would for a value
              outside i32's non-negative range -- see CLAUDE.md's "64-bit
              Integer Literals" section for the real, previously-invisible
              bug that was (a plain literal like 5_000_000_000 assigned to
              a u64 local silently became wrong, truncated-then-zero-
              extended, since LLVM's const_int wraps its input to the
              target type's width with no warning). *)
           if i >= 0L && i <= 2147483647L then
             let i32v = Int64.to_int i in
             (TypeRefined (i32v, i32v + 1, TypeI32, None), const_int (i32_type context) i32v)
           else
             (TypeU64, const_of_int64 (i64_type context) i true))

  | BoolLit b ->
      (TypeBool, const_int (i1_type context) (if b then 1 else 0))

  | ViewLit (name, args) ->
      (TypeView (name, args), erased_view_value ())

  | StringLit s ->
      (* Place the null-terminated byte sequence as a global constant array and return a pointer to its start *)
      incr str_counter;
      let name   = Printf.sprintf ".str%d" !str_counter in
      let len    = String.length s in
      let arr_ty = array_type (i8_type context) (len + 1) in
      let bytes  = Array.init (len + 1) (fun i ->
        if i < len then const_int (i8_type context) (Char.code s.[i])
        else             const_int (i8_type context) 0)
      in
      let arr    = const_array (i8_type context) bytes in
      let g      = define_global name arr !the_module in
      set_global_constant true g;
      set_linkage Linkage.Private g;
      let zero   = const_int (i32_type context) 0 in
      let ptr    = build_in_bounds_gep arr_ty g [|zero; zero|] "strptr" builder in
      (TypePtr TypeU8, ptr)

  | ByteSliceLit s ->
      (* Dedicated bounded byte-slice literal. Keep this as its own AST
         case rather than a Cast(StringLit, []u8) desugaring: patterns and
         future surface spelling depend on byte-sequence semantics, not on
         the general cast machinery. Storage still carries a private trailing
         NUL for linker convenience; the slice length excludes it. *)
      incr str_counter;
      let name = Printf.sprintf ".bs%d" !str_counter in
      let len = String.length s in
      let arr_ty = array_type (i8_type context) (len + 1) in
      let bytes = Array.init (len + 1) (fun i ->
        if i < len then const_int (i8_type context) (Char.code s.[i])
        else const_int (i8_type context) 0)
      in
      let g = define_global name (const_array (i8_type context) bytes)
          !the_module in
      set_global_constant true g;
      set_linkage Linkage.Private g;
      let zero = const_int (i32_type context) 0 in
      let ptr = build_in_bounds_gep arr_ty g [|zero; zero|] "bsptr" builder in
      (TypeSlice (TypeU8, len, SliceWritable),
       make_slice ptr (const_int (usize_lltype ()) len))

  | Var name ->
      let local = match local_find_expr_opt locals e with
        | Some binding -> Some binding
        | None -> local_find_opt locals name
      in
      (match local with
       | Some (Imm (ast_ty, v)) ->
           (ast_ty, to_arith_width ast_ty v)
       | Some (Mut (ast_ty, ptr)) ->
           (match ast_ty with
            | TypeArray (elem_ty, n) ->
                let arr_ll = array_type (ltype_of_ast elem_ty) n in
                let zero   = const_int (i32_type context) 0 in
                let ep = build_in_bounds_gep arr_ll ptr [|zero; zero|] (name ^ "_ptr") builder in
                (TypePtr elem_ty, ep)
            | TypeNamed sname when Hashtbl.mem enum_underlying sname ->
                (* Enum variable: load the integer value (unlike struct which returns the pointer) *)
                let ut = Hashtbl.find enum_underlying sname in
                let v  = build_load (ltype_of_ast ut) ptr name builder in
                (ast_ty, v)
            | TypeNamed _ ->
                let v = build_load (ltype_of_ast ast_ty) ptr name builder in
                (ast_ty, v)
            | TypeIo inner_ty ->
                let inst = build_load (ltype_of_ast inner_ty) ptr name builder in
                set_volatile true inst;
                (inner_ty, to_arith_width inner_ty inst)
            | _ ->
                let v = build_load (ltype_of_ast ast_ty) ptr name builder in
                (ast_ty, to_arith_width ast_ty v))
       | None ->
           (match Hashtbl.find_opt global_vars name with
            | Some (TypeArray (elem_ty, n), ptr) ->
                let arr_ll = array_type (ltype_of_ast elem_ty) n in
                let zero   = const_int (i32_type context) 0 in
                let ep = build_in_bounds_gep arr_ll ptr [|zero; zero|] (name ^ "_ptr") builder in
                (TypePtr elem_ty, ep)
            | Some (TypeNamed sname as ast_ty, ptr) when Hashtbl.mem enum_underlying sname ->
                let ut = Hashtbl.find enum_underlying sname in
                let v  = build_load (ltype_of_ast ut) ptr name builder in
                (ast_ty, v)
            | Some (TypeNamed _ as ast_ty, ptr) ->
                let v = build_load (ltype_of_ast ast_ty) ptr name builder in
                (ast_ty, v)
            | Some (TypeIo inner_ty, ptr) ->
                let inst = build_load (ltype_of_ast inner_ty) ptr name builder in
                set_volatile true inst;
                (inner_ty, to_arith_width inner_ty inst)
            | Some (ast_ty, ptr) ->
                let v = build_load (ltype_of_ast ast_ty) ptr name builder in
                (ast_ty, to_arith_width ast_ty v)
            | None ->
                (* Use function name as a function pointer value *)
                match Hashtbl.find_opt functions name with
                | Some _ -> function_value name
                | None when Language_words.is_predeclared_name name ->
                    (match Target_info.dma_cache_line () with
                     | Some n ->
                         (TypeUsize, const_int (usize_lltype ()) n)
                     | None -> raise (Error (Printf.sprintf
                         "target constant '%s' is unavailable on this target" name)))
                | None ->
                    (* GitHub issue #225: `extern symbol name;` -- the bare
                       name is always its own address, never a load. *)
                    match Hashtbl.find_opt extern_symbols name with
                    | Some g ->
                        (TypeUsize, const_ptrtoint g (usize_lltype ()))
                    | None ->
                        raise (Error (Printf.sprintf "Undefined variable: %s" name))))

  | Deref e1 ->
      let (ty1, v1) = gen_expr locals e1 in
      let (inner_ty, is_volatile) = pointee_access e1.loc ty1 in
      let inst = build_load (ltype_of_ast inner_ty) v1 "deref" builder in
      if is_volatile then set_volatile true inst;
      (inner_ty, to_arith_width inner_ty inst)

  | AddrOf inner ->
      (match inner.desc with
       | Call ("guarded_ref", [_; place]) ->
           gen_expr locals { e with desc = AddrOf place }
       | Var name ->
           (match local_find_opt locals name with
            | Some (Mut (ast_ty, alloca)) -> (TypePtr ast_ty, alloca)
            | Some (Imm _) ->
                raise (Error (Printf.sprintf "BUG: addrof immutable '%s' (should be caught by type_inf)" name))
            | None ->
                (* Global variable address: LLVM global value is already a pointer *)
                match Hashtbl.find_opt global_vars name with
                | Some (ast_ty, ptr) -> (TypePtr ast_ty, ptr)
                | None -> raise (Error (Printf.sprintf "cannot take address of '%s'" name)))
       | FieldGet (base_expr, fname) ->
           (match gen_field_access locals base_expr fname with
            | FieldPlace (field_ty, place, is_volatile) ->
                require_place_align e.loc
                  (Printf.sprintf "the address of field '%s'" fname) field_ty place;
                (TypePtr (io_pointee is_volatile field_ty), place_ptr place)
            | FieldValue _ ->
                raise (Error (Printf.sprintf
                  "BUG: field '.%s' has no addressable place" fname)))
       | Deref pointer ->
           (* &*p reborrows the existing address; it does not load p's value. *)
           gen_expr locals pointer
       | Index (base, idx) ->
           let (elem_ty, place, is_volatile) = gen_index_place locals base idx inner.loc in
           require_place_align e.loc "the address of an element" elem_ty place;
           (TypePtr (io_pointee is_volatile elem_ty), place_ptr place)
       | _ ->
           raise (Error
             "& requires a variable, struct field, or array/slice element"))

  | BinOp ((And | Or) as op, e1, e2) ->
      let (_, left) = gen_expr locals e1 in
      let left_end = insertion_block builder in
      let fn = block_parent left_end in
      let rhs_bb = append_block context "logical.rhs" fn in
      let done_bb = append_block context "logical.done" fn in
      let left = as_cond left in
      let skipped = const_int (i1_type context) (if op = And then 0 else 1) in
      (if op = And then
         ignore (build_cond_br left rhs_bb done_bb builder)
       else
         ignore (build_cond_br left done_bb rhs_bb builder));
      position_at_end rhs_bb builder;
      let rhs_guard = if op = And then Some e1 else negate_cond e1 in
      let (_, right) = match rhs_guard with
        | None -> gen_expr locals e2
        | Some guard ->
            let rhs_stmt = { Ast.desc = Ast.Expr e2; loc = e2.loc } in
            let killed = Ast.written_names [rhs_stmt] in
            let saved = apply_narrowing locals guard killed in
            let saved_mut = apply_narrowing_mut locals guard killed in
            Fun.protect
              ~finally:(fun () ->
                restore_narrowing locals saved;
                restore_narrowing_mut saved_mut)
              (fun () -> gen_expr locals e2) in
      let right = as_cond right in
      let rhs_end = insertion_block builder in
      ignore (build_br done_bb builder);
      position_at_end done_bb builder;
      (TypeBool,
       build_phi [(skipped, left_end); (right, rhs_end)] "logical.result" builder)

  (* GitHub issues #186, #2351: a value of a wire type is its stored bytes,
     never swapped at load, and a number beside it is written in host order.
     Both operands are generated at the wire type that inference settled,
     where each number is swapped at compile time. Swapping bytes is a fixed
     permutation of the bits, so & | ^ ~ == != on swapped operands give the
     swapped result, also for a mask across a byte boundary. *)
  | BinOp ((Eq | Ne | Band | Bor | Bxor) as op, e1, e2)
    when wire_operand_base e <> None ->
      let wire = Option.get (wire_operand_base e) in
      let v1 = gen_wire_operand locals wire e1 in
      let v2 = gen_wire_operand locals wire e2 in
      (match op with
       | Eq -> (TypeBool, build_icmp Icmp.Eq v1 v2 "eqtmp" builder)
       | Ne -> (TypeBool, build_icmp Icmp.Ne v1 v2 "netmp" builder)
       | Bor -> (wire, build_or v1 v2 "bortmp" builder)
       | Bxor -> (wire, build_xor v1 v2 "xortmp" builder)
       | _ -> (wire, build_and v1 v2 "andtmp" builder))

  | Bnot e1 when wire_operand_base e <> None ->
      let wire = Option.get (wire_operand_base e) in
      let v = build_not (gen_wire_operand locals wire e1) "bnottmp" builder in
      (wire, if wire = TypeU16Be
             then build_and v (const_int (type_of v) 0xFFFF) "bnotmask" builder
             else v)

  | BinOp (op, e1, e2) ->
      (* A literal operand is generated at the type that inference settled
         for the operands, not at a guess, and not at the expected type of
         the result, which may be a range or, for a comparison, `bool`
         (GitHub issues #232, #1175, #2314). The hint is a plain integer of
         32 bits or more only: a u8 or u16 operand is held in 32 bits, and a
         literal at i8 beside it would be invalid IR. *)
      (* A u8, u16, i8 or i16 is held in 32 bits. `+ - * <<` can leave its
         width, and a wider use must not see that (GitHub issue #1752). *)
      let narrow (ty, v) =
        let i32 = i32_type context in
        let sext t = build_sext (build_trunc v t "narrow" builder) i32 "narrow" builder in
        (ty, match operand_base e with
          | Some TypeU8 -> build_and v (const_int i32 0xFF) "narrow" builder
          | Some TypeU16 -> build_and v (const_int i32 0xFFFF) "narrow" builder
          | Some TypeI8 -> sext (i8_type context)
          | Some TypeI16 -> sext (i16_type context)
          | _ -> v) in
      let operand_hint = match wide_operand_base e, expected_ty with
        | (Some _ as base), _ -> base
        | None, Some ((TypeI32 | TypeI64
                | TypeU32 | TypeU64
                | TypeIsize | TypeUsize) as t) -> Some t
        | None, _ -> None
      in
      let (ty1, v1, ty2, v2) = gen_operand_pair ?hint:operand_hint locals e1 e2 in
      (* IntLit always emits i32 in codegen, but the type inferencer may have unified it
         with usize (i64).  Widen the narrower side before binary operations so that LLVM
         does not see a type mismatch (e.g. `usize_val == 0` or `usize_val & 15`). *)
      let (ty1, v1, ty2, v2) =
        let ll1 = type_of v1 and ll2 = type_of v2 in
        if ll1 = i64_type context && ll2 = i32_type context then
          let v2w = if is_unsigned ty1 then build_zext v2 (i64_type context) "wi" builder
                    else build_sext v2 (i64_type context) "wi" builder in
          (ty1, v1, ty2, v2w)
        else if ll2 = i64_type context && ll1 = i32_type context then
          let v1w = if is_unsigned ty2 then build_zext v1 (i64_type context) "wi" builder
                    else build_sext v1 (i64_type context) "wi" builder in
          (ty1, v1w, ty2, v2)
        else
          (ty1, v1, ty2, v2)
      in
      (* GitHub issue #102: TypeAlignedPtr is also a pointer at the LLVM
         level (see ltype_of_ast) but carries a proof that may or may not
         survive THIS SPECIFIC addition/subtraction -- mirrors (sync rule)
         type_inf.ml's own Add/Sub cases: either the pointee's own element
         stride is itself a multiple of N (Type_layout's struct_alignments
         -- struct `align(M)` tail-pads sizeof to M, so GEP's per-element
         stride preserves *align(N) T for ANY integer offset when M is a
         multiple of N, `eth_rx_descs + i`'s shape) or the offset itself is
         Type_inf.provable_multiple_of N. *)
      let elem_stride_aligned n inner = match inner with
        | TypeNamed sname ->
            (match Hashtbl.find_opt struct_alignments sname with
             | Some m -> m mod n = 0
             | None -> false)
        | _ -> false
      in
      let ptr_result_ty original_ty offset_expr = match original_ty with
        | TypeAlignedPtr (n, inner) ->
            if elem_stride_aligned n inner then original_ty
            else (match Type_inf.provable_multiple_of offset_expr with
                  | Some k when k mod n = 0 -> original_ty
                  | _ -> TypePtr inner)
        | t -> t
      in
      (* GitHub issue #234: a literal Shl/Shr amount >= the operand's own bit
         width is undefined behavior (LLVM `poison`) -- issue #232 fixed one
         codegen path that produced this silently (a literal-only shift
         whose base operand defaulted to the wrong width), but proved
         nothing at the type level, so a different codegen change could
         reintroduce the same failure mode without any compiler error. Check
         here, after v1's width has already been resolved by the widening
         logic above (narrow i8/u8/i16/u16 bases promoted to i32, i32/i64
         mismatches reconciled) -- this is deliberately the ACTUAL LLVM
         bit width the shift will execute at, not e1's AST-level nominal
         type, so it also closes AGENTS.md's documented residual gap for
         narrow-typed contexts (a narrow-typed literal shift still
         materializes its base at i32 today, and a shift amount >= 32 is
         caught here regardless of the narrow nominal type). Only literal
         (compile-time-known) shift amounts are checked here; GitHub issue
         #1927 made every amount a type-level obligation (type_inf.ml's
         shift_amount_check), so this is a second line for literals. *)
      (match op with
       | (Shl | Shr) ->
           (* fold-not-proof: a rejection; a fold at either reading that is
              out of range is refused. *)
           let amounts = List.filter_map Fun.id
               [Const_env.folded_value e2; fold_at_ty ty2 e2] in
           List.iter (fun amt ->
                let width = integer_bitwidth (type_of v1) in
                if amt < 0 || amt >= width then
                  raise (Error (Printf.sprintf
                    "line %d: shift amount %d is out of range for the %d-bit \
                     operand type -- undefined behavior"
                    e.loc.Lexing.pos_lnum amt width))) amounts
       | _ -> ());
      (match op with
       (* refined-range rules begin (#935): a result range here is built only
          through refined_or_base; scripts/check_refined_range_constructor.py *)
       | Add ->
           (* Pointer arithmetic: ptr + isize -> GEP. *io T = TypePtr(TypeIo T) also matches TypePtr *)
           (match ty1 with
            | TypePtr inner | TypeAlignedPtr (_, inner) ->
                (ptr_result_ty ty1 e2, build_gep (ltype_of_ast inner) v1 [|v2|] "ptradd" builder)
            | _ ->
                (match ty2 with
                 | TypePtr inner | TypeAlignedPtr (_, inner) ->
                     (ptr_result_ty ty2 e1, build_gep (ltype_of_ast inner) v2 [|v1|] "ptradd" builder)
                 | _ ->
                     (* Range propagation (interval arithmetic; sync rule
                        with type_inf.ml's Add case, change together):
                        {a..<b}+{c..<d} -> {a+c..<b+d-1}; {a..<b}+k -> shift *)
                     let sum = build_add v1 v2 "addtmp" builder in
                     let ret_ty = match ty1, ty2 with
                       | TypeRefined (a, b, base, _), TypeRefined (c, d, _, _) ->
                           refined_or_base base (Type_inf.checked_add a c)
                             ~ob:(e.loc, Range_obligation.Add, Range_obligation.Range (a, b), Some (Range_obligation.Range (c, d)))
                             (Option.bind (Type_inf.checked_add b d)
                                (fun s -> Type_inf.checked_add s (-1)))
                       | _ ->
                           (match ty1, fold_at_ty ty1 e2 with
                            | TypeRefined (a, b, base, _), Some k ->
                                refined_or_base base (Type_inf.checked_add a k) (Type_inf.checked_add b k)
                                  ~ob:(e.loc, Range_obligation.Add, Range_obligation.Range (a, b), Some (Range_obligation.Const e2))
                            | _ -> (match ty2, fold_at_ty ty2 e1 with
                                    | TypeRefined (c, d, base, _), Some k ->
                                        refined_or_base base (Type_inf.checked_add c k) (Type_inf.checked_add d k)
                                          ~ob:(e.loc, Range_obligation.Add, Range_obligation.Const e1, Some (Range_obligation.Range (c, d)))
                                    | _ -> canon_ty ty1))
                     in
                     narrow (ret_ty, sum)))
       | Sub ->
           (* Pointer difference is measured in elements; pointer - isize
              remains element-addressed GEP with a negated index. *)
           (match ty1, ty2 with
            | (TypePtr inner1 | TypeAlignedPtr (_, inner1)), (TypePtr _ | TypeAlignedPtr _) ->
                (TypeIsize, build_ptrdiff (ltype_of_ast inner1) v1 v2 "ptrdiff" builder)
            | (TypePtr inner | TypeAlignedPtr (_, inner)), _ ->
                let neg = build_neg v2 "negtmp" builder in
                (ptr_result_ty ty1 e2, build_gep (ltype_of_ast inner) v1 [|neg|] "ptrsub" builder)
            | _, _ ->
                (* Range propagation (sync rule with type_inf.ml's Sub):
                   {a..<b}-{c..<d} -> {a-d+1..<b-c}; {a..<b}-k -> shift *)
                let diff = build_sub v1 v2 "subtmp" builder in
                let ret_ty = match ty1, ty2 with
                  | TypeRefined (a, b, base, _), TypeRefined (c, d, _, _) ->
                      refined_or_base base (Type_inf.checked_sub a (d - 1))
                        ~ob:(e.loc, Range_obligation.Sub, Range_obligation.Range (a, b), Some (Range_obligation.Range (c, d)))
                        (Type_inf.checked_sub b c)
                  | _ ->
                      (match ty1, fold_at_ty ty1 e2 with
                       | TypeRefined (a, b, base, _), Some k ->
                           refined_or_base base (Type_inf.checked_sub a k)
                             ~ob:(e.loc, Range_obligation.Sub, Range_obligation.Range (a, b), Some (Range_obligation.Const e2))
                             (Type_inf.checked_sub b k)
                       | _ -> canon_ty ty1)
                in
                narrow (ret_ty, diff))
       | Mul ->
           (* Range propagation (sync rule with type_inf.ml's Mul):
              {a..<b} * k (a positive compile-time constant expression)
              -> {a*k..<(b-1)*k+1} *)
           let k2 = fold_at_ty ty1 e2 and k1 = fold_at_ty ty2 e1 in
           let ret_ty = match ty1, k2, ty2, k1 with
             | TypeRefined (a, b, base, _), Some k, _, _ when k > 0 ->
                 refined_or_base base (Type_inf.checked_mul a k)
                   ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Range (a, b), Some (Range_obligation.Const e2))
                   (Option.bind (Type_inf.checked_mul (b - 1) k)
                      (fun t -> Type_inf.checked_add t 1))
             | _, _, TypeRefined (a, b, base, _), Some k when k > 0 ->
                 refined_or_base base (Type_inf.checked_mul a k)
                   ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Const e1, Some (Range_obligation.Range (a, b)))
                   (Option.bind (Type_inf.checked_mul (b - 1) k)
                      (fun t -> Type_inf.checked_add t 1))
             | TypeRefined (a, b, base, _), _, TypeRefined (c, d, _, _), _ ->
                 (* GitHub issue #807, sync rule with type_inf.ml's Mul:
                    the same refined_product_range decides. *)
                 let (lo, hi) = Type_inf.refined_product_range a b c d in
                 refined_or_base base lo hi
                   ~ob:(e.loc, Range_obligation.Mul, Range_obligation.Range (a, b),
                        Some (Range_obligation.Range (c, d)))
             | _ -> canon_ty ty1
           in
           narrow (ret_ty, build_mul v1 v2 "multmp" builder)
       | Div ->
           emit_divisor_check e2.loc "division" ty2 v2;
           if not (is_unsigned ty1) then
             emit_signed_division_overflow_check e2.loc "division" ty1 v1 v2;
           let result = if is_unsigned ty1
                        then build_udiv v1 v2 "divtmp" builder
                        else build_sdiv v1 v2 "divtmp" builder
           in
           let ret_ty = match Type_inf.fold_at_base (Types.of_ast (canon_ty ty1)) e with
             | Some k ->
                 let ob = match fold_at_ty ty1 e1, fold_at_ty ty1 e2 with
                   | Some _, Some _ -> Some (e.loc, Range_obligation.Div, Range_obligation.Const e1, Some (Range_obligation.Const e2))
                   | _ -> None in
                 refined_or_base ?ob (canon_ty ty1) (Some k) (Type_inf.checked_add k 1)
             | None -> canon_ty ty1  (* #2022: x / 2 has not the range of x *)
           in
           (ret_ty, result)
       | Lt ->
           let cmp = if unsigned_order ty1
                     then build_icmp Icmp.Ult v1 v2 "lttmp" builder
                     else build_icmp Icmp.Slt v1 v2 "lttmp" builder
           in (TypeBool, cmp)
       | Gt ->
           let cmp = if unsigned_order ty1
                     then build_icmp Icmp.Ugt v1 v2 "gttmp" builder
                     else build_icmp Icmp.Sgt v1 v2 "gttmp" builder
           in (TypeBool, cmp)
       | Le ->
           let cmp = if unsigned_order ty1
                     then build_icmp Icmp.Ule v1 v2 "letmp" builder
                     else build_icmp Icmp.Sle v1 v2 "letmp" builder
           in (TypeBool, cmp)
       | Ge ->
           let cmp = if unsigned_order ty1
                     then build_icmp Icmp.Uge v1 v2 "getmp" builder
                     else build_icmp Icmp.Sge v1 v2 "getmp" builder
           in (TypeBool, cmp)
       | Eq  -> (TypeBool, build_icmp Icmp.Eq v1 v2 "eqtmp" builder)
       | Ne  -> (TypeBool, build_icmp Icmp.Ne v1 v2 "netmp" builder)
       | Or  -> (TypeBool, build_or  (as_cond v1) (as_cond v2) "ortmp"   builder)
       | And -> (TypeBool, build_and (as_cond v1) (as_cond v2) "landtmp" builder)
       | Bor  -> (canon_ty ty1, build_or  v1 v2 "bortmp" builder)
       | Bxor -> (canon_ty ty1, build_xor v1 v2 "xortmp" builder)
       | Band ->
           (* Range propagation (sync rule with type_inf.ml's Band case):
              x & k -> {0..<k+1} for a non-negative literal mask k,
              regardless of x's own sign/range. A wire type has its own
              arm above and no range. *)
           let ret_ty =
             match fold_at_ty ty1 e2 with
             | Some k when k >= 0 ->
                 refined_or_base (canon_ty ty1) (Some 0) (Type_inf.checked_add k 1)
                   ~ob:(e.loc, Range_obligation.Band, obligation_operand ty1, Some (Range_obligation.Const e2))
             | _ -> (match fold_at_ty ty1 e1 with
                     | Some k when k >= 0 ->
                         refined_or_base (canon_ty ty1) (Some 0) (Type_inf.checked_add k 1)
                           ~ob:(e.loc, Range_obligation.Band, Range_obligation.Const e1, Some (obligation_operand ty2))
                     | _ -> canon_ty ty1)
           in
           (ret_ty, build_and v1 v2 "andtmp" builder)
       | Shr  ->
           let result = if is_unsigned ty1
                        then build_lshr v1 v2 "shrtmp" builder
                        else build_ashr v1 v2 "shrtmp" builder
           in (canon_ty ty1, result)
       | Shl  -> narrow (canon_ty ty1, build_shl v1 v2 "shltmp" builder)
       (* Range propagation: n % m where m is a positive constant and n is guaranteed non-negative.
          Symmetric condition with type_inf.ml: relaxing only one side causes a mismatch. *)
       | Mod  ->
           emit_divisor_check e2.loc "remainder" ty2 v2;
           let result = if is_unsigned ty1
                        then build_urem v1 v2 "modtmp" builder
                        else build_defined_signed_remainder v1 v2
           in
           let ret_ty = match fold_at_ty ty1 e2 with
             | Some m when m > 0 ->
                 (match ty1 with
                  | TypeRefined (lo, _, base, _) when lo >= 0 ->
                      refined_or_base base (Some 0) (Some m)
                        ~ob:(e.loc, Range_obligation.Mod, obligation_operand ty1, Some (Range_obligation.Const e2))
                  | _ when is_unsigned ty1 ->
                      refined_or_base ty1 (Some 0) (Some m)
                        ~ob:(e.loc, Range_obligation.Mod, obligation_operand ty1, Some (Range_obligation.Const e2))
                  | _ -> canon_ty ty1)
             | _ -> canon_ty ty1
           in
           (ret_ty, result))

       (* refined-range rules end *)
  | Bnot e1 ->
      (* GitHub issue #2350: `~` is computed at the type that inference
         settled, and its result has no range. A u8 or u16 is held in 32
         bits; the complement sets the bits above it, so they are cleared
         again. *)
      let hint = match expected_ty with
        | Some (TypeI32 | TypeI64 | TypeU32 | TypeU64 | TypeIsize | TypeUsize) ->
            expected_ty
        | _ -> wide_operand_base e in
      let (ty1, v1) = gen_expr ?expected_ty:hint locals e1 in
      let ty = Option.value (operand_base e) ~default:(canon_ty ty1) in
      let v = build_not v1 "bnottmp" builder in
      (ty, match ty with
        | TypeU8 | TypeU16 when type_of v = i32_type context ->
            let mask = if ty = TypeU8 then 0xFF else 0xFFFF in
            build_and v (const_int (i32_type context) mask) "bnotmask" builder
        | _ -> v)

  | EnumVariant (ename, vname) ->
      (match Hashtbl.find_opt enum_underlying ename with
       | Some ut ->
           let variants = Hashtbl.find enum_variants_tbl ename in
           let value = match List.assoc_opt vname variants with
             | Some v -> v
             | None -> raise (Error (Printf.sprintf
                 "Unknown enum variant %s::%s" ename vname))
           in
           (TypeNamed ename, const_exact (ltype_of_ast ut) value)
       | None ->
           let ename = generic_variant_instance_at e.loc ename in
           let layout = variant_case ename vname in
           (match layout.variant_payload with
            | Some _ -> raise (Error (Printf.sprintf
                "BUG: payload variant %s::%s reached nullary constructor codegen"
                ename vname))
            | None -> ());
           let llty = ltype_of_ast (TypeVariant (ename, [], [])) in
           let value = build_insertvalue (undef llty)
             (const_int (i32_type context) layout.variant_tag) 0
             "variant.tag" builder in
           (TypeVariant (ename, [], []), value))

  | VariantCtor (vtype, vname, payload) ->
      let vtype = generic_variant_instance_at e.loc vtype in
      let layout = variant_case vtype vname in
      let schema = match layout.variant_payload with
        | Some schema -> schema
        | None -> raise (Error (Printf.sprintf
            "BUG: nullary variant %s::%s reached payload constructor codegen"
            vtype vname))
      in
      let payload_ty = runtime_payload_type schema in
      let (src, payload_v) = gen_expr ~expected_ty:payload_ty locals payload in
      let llty = ltype_of_ast (TypeVariant (vtype, [], [])) in
      let value = build_insertvalue (undef llty)
        (const_int (i32_type context) layout.variant_tag) 0
        "variant.tag" builder in
      let value = match layout.variant_payload_field with
        | None -> value
        | Some field ->
            build_insertvalue value (coerce ~src payload_v payload_ty) field
              "variant.payload" builder
      in
      (TypeVariant (vtype, [], []), value)

  | SizeOf ty ->
      let elem_llty = ltype_of_ast ty in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "sizeof: target data layout not initialized")
      in
      let sz = Int64.to_int (Llvm_target.DataLayout.abi_size elem_llty dl) in
      check_deferred_size e (Int64.of_int sz);
      (* GitHub issue #77: same restricted refined-type treatment as
         type_inf.ml's SizeOf case (sync rule) -- see const_type_size's
         comment. The disagreement check below is a genuine soundness
         guard, not defensive boilerplate: if it ever fires, the
         OCaml-arithmetic formula and the real DataLayout have diverged,
         which would otherwise mean SliceOf could prove a bound using a
         value narrower than what actually gets emitted. *)
      let result_ty = match const_type_size ty with
        | Some v when v <> sz ->
            raise (Error (Printf.sprintf
              "BUG: sizeof(%s) OCaml-computed value %d disagrees with DataLayout value %d"
              (Ast.show_type_expr ty) v sz))
        | Some v -> TypeRefined (v, v + 1, TypeUsize, None)
        | None -> TypeUsize
      in
      let emitted = const_int (ltype_of_ast TypeUsize) sz in
      (* Check the frontend decision independently of the backend's
         duplicate calculation. This applies to ordinary expression
         lowering, before folding or optimization can discard the operand. *)
      check_sizeof_decision e ~actual:(int64_of_const emitted)
        ~describe:(fun () -> "emitted " ^ string_of_llvalue emitted)
        ~reject:(fun message -> raise (Error message));
      (result_ty, emitted)

  | ContainsStableOwner ty ->
      (* GitHub issue #369. A whole-program fact -- which structs were
         registered as stable owner storage -- so it comes from type_inf's
         registry rather than from anything layout knows. Reachable
         because llvm_gen depends on type_inf and not the reverse, which
         is what makes this expressible as a static_assert at all. *)
      let held = if Type_inf.type_contains_stable_owner ty then 1 else 0 in
      (TypeUsize, const_int (ltype_of_ast TypeUsize) held)

  | AlignOf ty ->
      (* The DataLayout is the ONLY source here -- no OCaml-computed
         counterpart to cross-check against, because there deliberately
         is none (see type_inf.ml's AlignOf case). SizeOf needs its
         disagreement guard precisely because it has a second formula;
         alignment avoids the problem by never growing one. *)
      let elem_llty = ltype_of_ast ty in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "alignof: target data layout not initialized")
      in
      (* The DataLayout knows a struct type's NATURAL alignment, computed
         from its members, and has nowhere to record a declared `align(N)`
         -- see register_struct, which is why the padding is emitted here
         rather than deferred. So the effective alignment has to come from
         the same table register_struct records it in, or alignof would
         report 8 for a struct this compiler is placing on 64-byte
         boundaries (GitHub issue #362). Arrays inherit their element's,
         which is what makes an array of aligned structs keep every
         element aligned. *)
      let al = effective_align dl ty elem_llty in
      check_deferred_align e al;
      (TypeUsize, const_int (ltype_of_ast TypeUsize) al)

  | OffsetOf (ty, field) ->
      let (name, llty) = match ty with
        | TypeNamed name -> (name, ltype_of_ast ty)
        | _ -> raise (Error "offsetof requires a named struct type")
      in
      let (field_index, _) = field_info name field in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "offsetof: target data layout not initialized")
      in
      let offset = Llvm_target.DataLayout.offset_of_element llty field_index dl in
      (* GitHub issue #77: same restricted refined-type treatment as
         type_inf.ml's OffsetOf case (sync rule) -- see const_field_offset's
         comment and SizeOf's disagreement-check comment just above. *)
      check_deferred_offset e offset;
      let offset_int = Int64.to_int offset in
      let result_ty = match const_field_offset name field with
        | Some v when v <> offset_int ->
            raise (Error (Printf.sprintf
              "BUG: offsetof(%s, %s) OCaml-computed value %d disagrees with DataLayout value %d"
              name field v offset_int))
        | Some v -> TypeRefined (v, v + 1, TypeUsize, None)
        | None -> TypeUsize
      in
      let emitted = const_of_int64 (ltype_of_ast TypeUsize) offset false in
      (* Same per-occurrence agreement as SizeOf above (issue #1545): the
         frontend decision against the operand emitted for this node. *)
      check_offsetof_decision e ~actual:(int64_of_const emitted)
        ~describe:(fun () -> "emitted " ^ string_of_llvalue emitted)
        ~reject:(fun message -> raise (Error message));
      (result_ty, emitted)

  (* refined-range rules begin (#935): a result range here is built only
     through refined_or_base; scripts/check_refined_range_constructor.py *)
  | Cast (target_ty, src_e) ->
      let (src_ty_raw, v) = gen_expr locals src_e in
      (* GitHub issue #316: any `as *io T` cast reaching codegen at all was
         already required to be inside `unsafe` by type_inf.ml's
         check_io_ptr_cast_needs_unsafe -- record that use here,
         unconditionally, rather than relying on coerce's own
         note_unsafe_use hook (below): coerce short-circuits with an
         unconverted `v` whenever the source is ALREADY a pointer (LLVM 19
         represents every pointer as the same opaque `ptr`, so a
         *T -> *io U reinterpretation, e.g. virtio ring code overlaying a
         `*u8` DMA buffer as `*io VirtqUsed`, never reaches coerce's
         inttoptr branch at all). Placed once, here, so every Cast-based
         *io construction is covered regardless of the source's own shape
         (integer or pointer) -- the implicit direct-literal sugar (`let
         dr: *io u8 = 0x09000000;`, no Cast node at all) still relies on
         coerce's own hook, which stays in place for that path. *)
      (match target_ty with
       | TypePtr (TypeIo _) | TypeAlignedPtr (_, TypeIo _) -> note_unsafe_use ()
       | _ -> ());
      (* Consult narrowing_ctx when the source is a bare Var, same pattern
         as Index/AssignIndex/SliceOf: an if-narrowed Mut variable's proven
         range must be visible here too, since `v as {lo..<hi as usize}` is
         now the standard idiom for carrying a narrowed range across a base
         change (e.g. into a usize-typed array index -- see
         require_usize_index in type_inf.ml). Without this, a narrowed i32
         cast to a usize-based refined type would look unproven here even
         though type_inf.ml (which threads the narrowed tyenv through
         infer_expr) already proved it, silently reopening a runtime check
         that used to be elided -- a correctness gap for the runtime CHECK
         COUNT (not soundness: the check is merely redundant, never wrong). *)
      let src_ty = match src_e.desc with
        | Var n -> (match Hashtbl.find_opt narrowing_ctx n with
                    | Some t -> t | None -> src_ty_raw)
        | _ -> src_ty_raw
      in
      (* GitHub issue #72: a BARE cast target (`x as usize`, not the
         explicit `x as {lo..<hi as usize}` form) is upgraded to the exact
         TypeRefined target type_inf.ml's Cast case now also infers,
         whenever src_ty is already refined and its range fits the target
         base's native representable range -- this is what lets the
         TypeRefined branch below elide the runtime check exactly as it
         already does for an explicitly-written `{lo..<hi as base}` cast,
         with no other change needed anywhere in this function. The
         fits-check below must stay in sync with types.ml's unify
         TRefinedInt-subtyping arms (same independently-computed-twice
         discipline this project already uses for sizeof/offsetof -- see
         llvm_gen.ml's const_type_size/const_field_offset comment). *)
      let target_ty =
        match target_ty, src_ty with
        | (TypeI8|TypeI16|TypeI32|TypeI64|TypeU8|TypeU16|TypeU32|TypeU64
          |TypeIsize|TypeUsize),
          TypeRefined (lo, hi, src_base, _) ->
            (* GitHub issue #935: the same base check as the arithmetic
               rules. The range survives only when every value in it is
               representable in the target, so the cast cannot truncate
               or reinterpret (an i32 target used to keep any range). *)
            let ob = match Type_inf.obligation_width (Types.of_ast src_base) with
              | Some (w, s) ->
                  Some (e.loc, Range_obligation.Cast (w, s), Range_obligation.Range (lo, hi), None)
              | None -> None in
            refined_or_base ?ob target_ty (Some lo) (Some hi)
        | _ -> target_ty
  (* refined-range rules end *)
      in
      (* GitHub issue #186: u16be <-> u16 needs a real byte-swap at the exact
         point of conversion -- the entire reason this cast exists -- instead
         of the ordinary same-width no-op reinterpret every other integer
         pair gets below. Checked on the refined-stripped base of src_ty/
         target_ty since the refined-range-preserving upgrade just above may
         already have wrapped target_ty in TypeRefined; must fire regardless
         of that wrapping, so this has to come before the big dispatch that
         follows (which would otherwise route a TypeRefined target into its
         own branch and never see this pair at all). *)
      let strip_refined_base = function
        | TypeRefined (_, _, b, _) -> b
        | t -> t
      in
      let src_base = strip_refined_base src_ty in
      let tgt_base = strip_refined_base target_ty in
      let wire_be_pair_width = function
        | (TypeU16Be, TypeU16) | (TypeU16, TypeU16Be) -> Some 16
        | (TypeU32Be, TypeU32) | (TypeU32, TypeU32Be) -> Some 32
        | _ -> None
      in
      (match wire_be_pair_width (src_base, tgt_base) with
       | Some width ->
           let narrowed = coerce ~src:src_base v src_base in  (* real i16/i32, not widen_load's i32 *)
           let swapped = byte_swap width narrowed in
           (* The range is about the number, which is in host order on one
              side of the swap (#2021). *)
           (match target_ty with
            | TypeRefined (lo, hi, _, _)
              when not (Local_bindings.Expr_table.mem
                          Type_inf.refined_cast_proven src_e) ->
                let host = match src_base with
                  | TypeU16Be | TypeU32Be -> swapped | _ -> narrowed in
                emit_refined_cast_check e.loc src_ty (wire_check_value host) lo hi
            | _ -> ());
           (target_ty, to_arith_width target_ty swapped)
       | None ->
      (match target_ty with
       | TypeNamed ename when Hashtbl.mem enum_underlying ename ->
           let ut    = Hashtbl.find enum_underlying ename in
           let is_ne = Hashtbl.find enum_nonexhaustive ename in
           let v_coerced = coerce ~src:src_ty v ut in
           let variants_proven () =
             (* A refined source whose entire range consists of variant
                values proves the cast statically -- no switch, no trap.
                E.g. `i as Color` where i: {0..<3} and Color = {0,1,2}
                (linux_user/enum/enum.tkb's for-loop cast). An empty range
                (lo >= hi) is vacuously proven: the value cannot exist. *)
             let variants = Hashtbl.find enum_variants_tbl ename in
             match src_ty with
             | TypeRefined (a, b, _, _) ->
                 let rec all_in v =
                   v >= b
                   || (List.exists (fun (_, dv) ->
                         Exact_int.(equal_integer dv (of_int v))) variants
                       && all_in (v + 1))
                 in
                 all_in a
             | _ -> false
           in
           (* GitHub issue #1159 rule 2: atomic_enum_load's read-back of
              an Atomic(E) code. The word is private to the file that
              declares Atomic and only atomic_enum_store writes it, from an
              E, so the code is one of E's; monomorphize.ml has checked E
              is a u8 enum. Only this exact shape in that file is exempt. *)
           let atomic_enum_readback = match src_e.desc with
             | Cast (TypeU8, { desc = Call (("atomic_word_load"
                                            | "atomic_word_load_relaxed"), [_]); _ }) ->
                 !Atomic_enum_registry.file
                 = Some (Ast.source_file_of_loc e.loc)
             | _ -> false in
           if is_ne then
             (* non-exhaustive enum: any integer is valid; round-trip is guaranteed *)
             (TypeNamed ename, v_coerced)
           else if atomic_enum_readback then
             (TypeNamed ename, v_coerced)
           else if variants_proven () then
             (TypeNamed ename, v_coerced)
           else begin
             (* exhaustive enum: trap on unknown value at runtime *)
             let what = Printf.sprintf
               "enum check remains: %s as %s (exhaustive) needs a runtime variant check"
               (ty_str src_ty) ename in
             let variants = Hashtbl.find enum_variants_tbl ename in
             let cur_f    = block_parent (insertion_block builder) in
             let ok_bb    = append_block context "enum_ok"  cur_f in
             let bad_bb   = append_block context "enum_bad" cur_f in
             let ll_ut    = ltype_of_ast ut in
             let sw = build_switch v_coerced bad_bb (List.length variants) builder in
             List.iter (fun (_, value) ->
               add_case sw (const_exact ll_ut value) ok_bb
             ) variants;
             emit_recorded_trap_block e.loc what ~bad_bb ~ok_bb;
             (TypeNamed ename, v_coerced)
           end
       | TypeRefined (lo, hi, _, _) ->
           (* Checked refined cast. When the source's static range already
              proves the target range, this is a plain subtype coercion and
              no check is emitted (so it stays legal under the trap-site rejection).
              Everything else gets a runtime range check + trap -- previously
              this cast was silently unchecked, which let
              `arr[v as {0..<N}]` elide the bounds check for an arbitrary
              i32 v: an unsound OOB access with no trap at all. This range
              check is base-agnostic by design (matches types.ml's
              subtyping rule): a proven fit is about the VALUE range, not
              whether src's base happens to match the cast target's base,
              selected by `{lo..<hi as base}`. *)
           let checker_proven =
             Local_bindings.Expr_table.mem Type_inf.refined_cast_proven src_e in
           if not checker_proven then
             emit_refined_cast_check e.loc src_ty
               (match src_base with
                | TypeU16Be | TypeU32Be ->
                    let width = if src_base = TypeU16Be then 16 else 32 in
                    wire_check_value
                      (byte_swap width (coerce ~src:src_base v src_base))
                | _ -> v) lo hi;
           (target_ty, to_arith_width target_ty (coerce ~src:src_ty v target_ty))
       | TypeSlice (el, _, _) ->
           (* Slice creation cast. type_inf already proved the minimum-length
              requirement; here we only build the fat value. *)
           (match src_ty with
            | TypeSlice (_, m, _) ->
                (* slice -> slice: min-length relaxation is a no-op on the value *)
                (TypeSlice (el, m, SliceWritable), v)
            | _ when Hashtbl.mem Type_inf.byte_view_len src_e.loc ->
                (* GitHub issue #794: a pointer's pointee viewed as bytes;
                   v is the pointer, the length is sizeof(pointee). *)
                let min_n = Hashtbl.find Type_inf.byte_view_len src_e.loc in
                let pointee = match Ast.strip_singleton src_ty with
                  | TypeRef p | TypeRefMut p | TypePtr p | TypeAlignedPtr (_, p) -> p
                  | _ -> raise (Error "BUG: byte view of a non-pointer source") in
                let dl = match !target_data with
                  | Some dl -> dl
                  | None -> raise (Error "byte view: target data layout not initialized") in
                let n = Int64.to_int
                    (Llvm_target.DataLayout.abi_size (ltype_of_ast pointee) dl) in
                if n < min_n then
                  raise (Error (Printf.sprintf
                    "BUG: byte view proved %d bytes but the layout has %d" min_n n));
                (TypeSlice (el, min_n, SliceWritable),
                 make_slice v (const_int (usize_lltype ()) n))
            | _ ->
                (* array place -> slice: gen_expr already decayed the value
                   to an elem-0 pointer (exactly the ptr half we need); the
                   static length comes from the declared place, which the
                   decayed TYPE no longer carries. *)
                (match src_e.desc with
                 | Var name ->
                     let arr_len = match local_find_opt locals name with
                       | Some (Mut (TypeArray (_, n), _)) -> Some n
                       | _ ->
                           (match Hashtbl.find_opt global_vars name with
                            | Some (TypeArray (_, n), _) -> Some n
                            | _ -> None)
                     in
                     (match arr_len with
                      | Some n ->
                          (TypeSlice (el, n, SliceWritable),
                           make_slice v (const_int (usize_lltype ()) n))
                      | None -> raise (Error
                          "slice cast source must be an array variable, an \
                           array-typed struct field, a string literal, or a \
                           slice"))
                 | FieldGet _ | Call ("guarded_ref", _) ->
                     (* #1159 (2): a guarded_ref field is the field itself.
                        GitHub issue #372: an array-typed struct field is a
                        place with the same static length a binding has, and
                        field_access_value has already produced its
                        elem-0 pointer above -- only the length is missing.
                        Read the one type_inf proved rather than walking the
                        struct's field table again here: the field's declared
                        [T; N] is reachable from this file too, but a second
                        derivation of the same fact is exactly the shape
                        issues #296/#311 found real divergences in, and the
                        base expression would have to be re-generated to get
                        at it (emitting a duplicate GEP). *)
                     (match Hashtbl.find_opt Type_inf.slice_cast_len src_e.loc with
                      | Some n ->
                          (TypeSlice (el, n, SliceWritable),
                           make_slice v (const_int (usize_lltype ()) n))
                      | None -> raise (Error
                          "BUG: no slice length recorded for an array-typed \
                           struct field the type checker accepted"))
                 | StringLit str ->
                     (* v is the literal's global pointer; the compile-time
                        byte length (NUL excluded) becomes the minimum. *)
                     let n = String.length str in
                     (TypeSlice (el, n, SliceWritable),
                      make_slice v (const_int (usize_lltype ()) n))
                 | _ -> raise (Error
                     "slice cast source must be an array variable, an \
                      array-typed struct field, a string literal, or a \
                      slice")))
       | (TypeRef _ | TypeRefMut _) when (match src_ty with TypeSlice _ -> true | _ -> false) ->
           (* GitHub issue #637: a checked header overlay (type_inf.ml
              proved the length and the header's validity); the pointer
              half of the slice. *)
           (target_ty, slice_ptr v)
       | TypePtr pointee_ty when (match src_ty with TypeSlice _ -> true | _ -> false) ->
           (* slice -> pointer: the explicit bridge back into the pointer
              world; just the ptr half of the fat value. GitHub issue #218
              follow-up, sync rule with type_inf.ml's own TSlice Cast case:
              re-derive here whether the proven minimum length actually
              covers sizeof(pointee), using the REAL target DataLayout
              (Type_layout, fully populated by now but not yet at type-
              check time) -- strictly more precise than type_inf.ml's own
              const_type_size fast path, but the two can never disagree on
              a case const_type_size DOES decide (both read the same
              struct/array shape), only add cases it could not. If the
              length is insufficient, this cast could only have reached
              codegen at all because it was wrapped in `unsafe` (type_inf.ml
              would otherwise have rejected it), so that use was genuine,
              not accidental -- record it so the "unnecessary unsafe" lint
              does not misreport it as a no-op wrap. *)
           (match pointee_ty, src_ty with
            | TypeU8, _ -> ()
            | _, TypeSlice (elem, _, _) when elem = pointee_ty ->
                (* Sync rule with type_inf.ml's own same-element-type
                   exemption just above: casting to the slice's OWN
                   element type is a plain pointer-extraction decay, not
                   a reinterpretation, so it needs no sizeof check (and
                   for a target-dependent element type like `usize`,
                   none is even computable here without a real target
                   machine -- see kernel/lib/freelist.tkb#freelist_ref,
                   the regression this exemption fixes). *)
                ()
            | _ ->
                let pointee_llty = ltype_of_ast pointee_ty in
                let dl = match !target_data with
                  | Some dl -> dl
                  | None -> raise (Error "slice cast: target data layout not initialized")
                in
                let need = Int64.to_int (Llvm_target.DataLayout.abi_size pointee_llty dl) in
                (match src_ty with
                 | TypeSlice (_, m, _) when m > 0 && m >= need -> ()
                 | _ -> note_unsafe_use ()));
           (target_ty, slice_ptr v)
       | _ ->
           (* Every other u8/i16/etc-typed expression result (Var, Index,
              FieldGet, Deref) is represented in-flight as an i32-widened
              value per widen_load's invariant ("arithmetic values arrive
              at coerce already widened"); coerce narrows only at the
              point of storage. `as` must match that invariant too: coerce
              to the true narrow width first (so truncation semantics are
              correct, e.g. `300 as u8` really wraps to 44), then widen
              back so the returned value composes correctly with other
              expressions (e.g. `idx_expr == literal_expr as u8`, where
              idx_expr is an i32-widened Index read of a u8 array/pointer
              -- returning a bare narrow i8 here would make the two sides
              of `==` disagree in LLVM type despite matching AST types). *)
           (target_ty, to_arith_width target_ty (coerce ~src:src_ty v target_ty))))

  | FieldGet (base_expr, fname) ->
      field_access_value ~decay:true e.loc
        (gen_field_access locals base_expr fname) fname

  | Index (base, idx) ->
      (* GitHub issue #2208, rule E1 of docs/MEMORY_MODEL.md: the base is
         evaluated (a slice or pointer base is loaded) before the index. *)
      let storage = resolve_index_storage ~op:"Index" locals base in
      let (idx_ty_raw, idx_raw) = gen_expr locals idx in
      let idx_v = to_index_width ~is_signed:(not (is_unsigned idx_ty_raw)) idx_raw in
      (* idx_ty priority: Const_env constant name (e.g. tcp[TCP_FLAGS] --
         sound because check_const_shadowing forbids shadowing, so the value
         is exactly the recorded literal; NOT captured by type_inf.ml's own
         resolved type below, since a `const` reference's registered tyenv
         entry is its declared type, not a refined singleton reflecting the
         literal) > type_inf.ml's own resolved type for this exact index
         expression (GitHub issue #311: Type_inf.index_resolved_ty, the
         same proof type-checking itself used to accept the program --
         trusting it here retires this file's own independent narrowing_ctx
         re-derivation as the primary source, closing the two-implementation
         duplication issue #296/#311 found real gaps in) > the old
         narrowing_ctx/raw-inferred-type fallback, kept only as a defensive
         net for the case (not expected in practice) where type_inf.ml
         never populated an entry for this location. *)
      let idx_ty = match Type_inf.fold_at_base Types.TUsize idx with
        | Some k -> TypeRefined (k, k + 1, TypeUsize, None)  (* idx_v is already forced to usize width via to_index_width above *)
        | None ->
            (match Hashtbl.find_opt Type_inf.index_resolved_ty idx.loc with
             | Some t -> t
             | None ->
                 (match idx.desc with
                  | Var n -> (match Hashtbl.find_opt narrowing_ctx n with
                              | Some t -> t | None -> idx_ty_raw)
                  | _ -> idx_ty_raw))
      in
      (* Array load [T; N]: type inference records the ValueFacts bounds
         decision for this exact index expression. An unsafe access remains
         an explicit "trust me" when that proof is absent. *)
      let load_from_array ~is_volatile elem_ty n (Place (arr_ptr, arr_align)) =
        let checker_proven =
          Hashtbl.mem Type_inf.array_index_proven_in_bounds_at idx.loc
          || Hashtbl.mem Type_inf.arithmetic_array_index_proven_at (!current_runtime_bounds_key, idx.loc) in
        let needs_check = not checker_proven in
        if needs_check && !unsafe_depth = 0 then emit_bounds_check ~idx_loc:idx.loc e.loc idx_ty idx_v n
        else if needs_check then note_unsafe_use ();
        let arr_ll = array_type (ltype_of_ast elem_ty) n in
        let zero   = const_int (i32_type context) 0 in
        let ep = build_in_bounds_gep arr_ll arr_ptr [|zero; idx_v|] "idx_ptr" builder in
        let place = Place (ep, element_place_align arr_align elem_ty) in
        match elem_ty with
        | TypeNamed sname when Hashtbl.mem enum_underlying sname ->
            (* Enum array element: load the integer value (unlike struct,
               which returns the element pointer for further field
               access) -- same distinction the Var case above already
               makes for a plain (non-array) enum variable. Omitting this
               used to return the raw element pointer here, which a
               caller comparing it directly to an enum literal (`arr[i]
               == Variant`) would feed straight into build_icmp: a
               pointer-vs-integer comparison LLVM's verifier rejects,
               crashing the compiler instead of miscompiling. *)
            let ut = Hashtbl.find enum_underlying sname in
            let v  = build_load (ltype_of_ast ut) ep "idx_val" builder in
            align_access e.loc elem_ty place is_volatile v;
            (elem_ty, v)
        | TypeNamed _ ->
            let v = build_load (ltype_of_ast elem_ty) ep "idx_val" builder in
            align_access e.loc elem_ty place is_volatile v;
            (elem_ty, v)
        | _ ->
            let v = build_load (ltype_of_ast elem_ty) ep "idx_val" builder in
            (* An io struct's register array (#637 step A). *)
            align_access e.loc elem_ty place is_volatile v;
            (elem_ty, to_arith_width elem_ty v)
      in
      let load_through_ptr elem_ty ptr_v is_volatile =
        let ep = build_gep (ltype_of_ast elem_ty) ptr_v [|idx_v|] "idx_ptr" builder in
        match elem_ty with
        | TypeNamed sname when Hashtbl.mem enum_underlying sname ->
            (* Same enum-vs-struct distinction as load_from_array above. *)
            let ut = Hashtbl.find enum_underlying sname in
            let v  = build_load (ltype_of_ast ut) ep "idx_val" builder in
            if is_volatile then set_volatile true v;
            (elem_ty, v)
        | TypeNamed _ ->
            let v = build_load (ltype_of_ast elem_ty) ep "idx_val" builder in
            if is_volatile then set_volatile true v;
            (elem_ty, v)
        | _ ->
            let v = build_load (ltype_of_ast elem_ty) ep "idx_val" builder in
            if is_volatile then set_volatile true v;
            (elem_ty, to_arith_width elem_ty v)
      in
      (* Slice load: elide the check only when idx's range fits the slice's
         compile-time MINIMUM length (a lower bound of the runtime length,
         so hi <= min implies hi <= len). Otherwise check against the
         runtime length, unless (P4c-1, same as sub_of_slice below) the
         access is wrapped in unsafe. *)
      let load_from_slice elem_ty min_len fat =
        let proven =
          (match refinement_range idx_ty with
           | Some (lo, hi) -> lo >= 0 && hi <= min_len
           | _ -> false)
          || runtime_index_proven idx.loc

        in
        if not proven && !unsafe_depth = 0 then
          emit_bounds_check_dyn ~idx_loc:idx.loc e.loc idx_ty idx_v min_len (slice_len fat)
        else if not proven then note_unsafe_use ();
        let ep = build_gep (ltype_of_ast elem_ty) (slice_ptr fat) [|idx_v|] "idx_ptr" builder in
        let v  = build_load (ltype_of_ast elem_ty) ep "idx_val" builder in
        (elem_ty, to_arith_width elem_ty v)
      in
      (match storage with
       | IdxArray (elem_ty, n, arr_place, is_volatile) ->
           load_from_array ~is_volatile elem_ty n arr_place
       | IdxSlice (elem_ty, min_len, fat) ->
           load_from_slice elem_ty min_len (value_ll fat)
       | IdxPtr (elem_ty, ptr_v, is_volatile) ->
           load_through_ptr elem_ty (value_ll ptr_v) is_volatile)

  | SliceOf (base, lo_e, hi_e) ->
      (* Sync rule: the proven/checked decision below uses the same
         bound-range formula as type_inf.ml's SliceOf case (constant via
         Const_env.bound_value, else the bound expression's refined range,
         with narrowing_ctx consulted for Mut variables) -- change the two
         together. Codegen re-verifies rather than trusting type_inf
         blindly: an array subslice that fails the proof here is a BUG
         error, not silent emission. *)
      let gen_bound be =
        let (bty_raw, bv) = gen_expr locals be in
        let bty = match be.desc with
          | Var n -> (match Hashtbl.find_opt narrowing_ctx n with
                      | Some t -> t | None -> bty_raw)
          | _ -> bty_raw
        in
        let range = match fold_at_ty bty_raw be with
          | Some k -> Some (k, k + 1)
          | None -> refinement_range bty
        in
        (to_index_width ~is_signed:(not (is_unsigned bty_raw)) bv, range)
      in
      (* Same-base rule: s[v ..< v + w] has lo <= hi and a guaranteed
         length >= lower(w), for ANY w with a known non-negative lower
         bound (a literal, or another refined variable e.g. from a
         min()-clamp) -- sync rule with type_inf's SliceOf, which must
         decompose hi_e identically. io-qualified v is excluded: two
         volatile loads could disagree between the bounds. *)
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
                 let is_io = function TypeIo _ -> true | _ -> false in
                 let base_is_io =
                   match local_find_opt locals v1 with
                   | Some (Imm (t, _)) | Some (Mut (t, _)) -> is_io t
                   | None ->
                       (match Hashtbl.find_opt global_vars v1 with
                        | Some (t, _) -> is_io t
                        | None -> false)
                 in
                 if base_is_io then None
                 else
                   (* w is looked up WITHOUT calling gen_expr/gen_bound on
                      it a second time (it will be evaluated once, as part
                      of hi_e itself, below) -- a direct table lookup only,
                      restricted to a bare literal or a bare variable (sync
                      rule with type_inf.ml's identical restriction; see
                      its comment for why re-evaluating an arbitrary
                      expression here would risk duplicating side
                      effects). *)
                   (* A const reference (GitHub issue #185) resolves the
                      same way type_inf.ml's mirror now does -- sync rule
                      above still applies to everything else. *)
                   (match Type_inf.bound_at_base Types.TUsize w with
                    | Some k when k >= 0 -> Some k
                    | Some _ -> None
                    | None ->
                        match w.desc with
                        | Var w_name ->
                            let wty = match Hashtbl.find_opt narrowing_ctx w_name with
                              | Some t -> Some t
                              | None ->
                                  (match local_find_opt locals w_name with
                                   | Some (Imm (t, _)) | Some (Mut (t, _)) -> Some t
                                   | None ->
                                       (match Hashtbl.find_opt global_vars w_name with
                                        | Some (t, _) -> Some t
                                        | None -> None))
                            in
                            (match wty with
                             | Some (TypeRefined (wlo, _, _, _)) when wlo >= 0 -> Some wlo
                             | _ -> None)
                        | _ -> None))
        | _ -> None
      in
      let ranges_proven lo_r hi_r limit =
        match lo_r, hi_r with
        | Some (la, lb), Some (ha, hb) ->
            la >= 0 && (lb - 1 <= ha || same_base_len <> None)
            && hb - 1 <= limit
        | _ -> false
      in
      let guaranteed_min lo_r hi_r =
        match same_base_len with
        | Some l -> l  (* exact length, proven or once the check has passed *)
        | None ->
            (match lo_r, hi_r with
             | Some (_, lb), Some (ha, _) when ha - (lb - 1) > 0 -> ha - (lb - 1)
             | _ -> 0)
      in
      let finish_sub elem_ty base_ptr lo_v hi_v min_len =
        let ep = build_gep (ltype_of_ast elem_ty) base_ptr [| lo_v |] "sub_ptr" builder in
        let len = build_sub hi_v lo_v "sub_len" builder in
        (TypeSlice (elem_ty, min_len, SliceWritable), make_slice ep len)
      in
      let sub_of_slice elem_ty min_len fat =
        let (lo_v, lo_r) = gen_bound lo_e in
        let (hi_v, hi_r) = gen_bound hi_e in
        let base_name = match base.desc with Var n -> Some n | _ -> None in
        let endpoint_proven e = match e.desc, base_name with
          | Var v, Some s -> Hashtbl.find_opt slice_endpoint_ctx v = Some s
          | _ -> false
        in
        let is_base_len e = match e.desc, base_name with
          | FieldGet ({ desc = Var s; _ }, "len"), Some base_s -> s = base_s
          | _ -> false
        in
        (* A runtime guard such as `end <= s.len` is itself the bounds
           check. Reusing that fact for `s[0..<end]` must not emit a second
           trap; likewise `start <= s.len` proves `s[start..<s.len]`.
           A constant suffix start within the slice's proven minimum is also
           ordered before `s.len`, independently of the runtime tail length.
           Runtime endpoint facts are identity-specific and branch-scoped. *)
        let runtime_endpoint_proven =
          let hi_within = endpoint_proven hi_e || is_base_len hi_e in
          let constant_start_within_min =
            match fold_at_ty TypeUsize lo_e with
            | Some start -> start >= 0 && start <= min_len
            | None -> false
          in
          let ordered =
            same_base_len <> None
            || (fold_at_ty TypeUsize lo_e = Some 0)
            || (is_base_len hi_e && endpoint_proven lo_e)
            || (is_base_len hi_e && constant_start_within_min)
          in
          hi_within && ordered
        in
        if not (ranges_proven lo_r hi_r min_len || runtime_endpoint_proven) then begin
          if !unsafe_depth > 0 then
            (* P4c-1: unsafe skips the check entirely -- an explicit,
               visible "trust me" (same semantics as the pointer-base
               case) for a bound the current interval/same-base tools
               cannot close (e.g. two independently-clamped variables
               whose combination is actually bounded by a relation the
               type system doesn't track -- see CLAUDE.md's P4c section).
               No trap site recorded: this is a deliberate assertion, not
               a residual gap the trap-site rejection should report. *)
            note_unsafe_use ()
          else begin
            (* Runtime-checked subslice (gradual form): one check, one
               recorded trap site, and everything downstream of the
               resulting view is bounds-governed again. *)
            let what = Printf.sprintf
              "subslice bounds check remains: bounds cannot prove range \
               {0..<%d} (the slice's compile-time minimum length)" min_len in
            let inv  = build_icmp Icmp.Ugt lo_v hi_v "ss_inv" builder in
            let over = build_icmp Icmp.Ugt hi_v (slice_len fat) "ss_over" builder in
            let bad  = build_or inv over "ss_bad" builder in
            emit_recorded_trap_when e.loc what bad
              ~bad_name:"ss_trap" ~ok_name:"ss_ok"
          end
        end;
        finish_sub elem_ty (slice_ptr fat) lo_v hi_v (guaranteed_min lo_r hi_r)
      in
      let sub_of_array elem_ty n arr_ptr =
        let (lo_v, lo_r) = gen_bound lo_e in
        let (hi_v, hi_r) = gen_bound hi_e in
        if not (ranges_proven lo_r hi_r n) then begin
          let show_range = function
            | Some (a, b) -> Printf.sprintf "{%d..<%d}" a b
            | None -> "unknown"
          in
          raise (Error (Printf.sprintf
            "BUG: subslice bounds %s..<%s not proven against array size %d \
             (type_inf should have rejected this)"
            (show_range lo_r) (show_range hi_r) n))
        end;
        let arr_ll = array_type (ltype_of_ast elem_ty) n in
        let zero = const_int (i32_type context) 0 in
        let ep = build_in_bounds_gep arr_ll arr_ptr [| zero; lo_v |] "sub_ptr" builder in
        let len = build_sub hi_v lo_v "sub_len" builder in
        (TypeSlice (elem_ty, guaranteed_min lo_r hi_r, SliceWritable), make_slice ep len)
      in
      let sub_of_ptr elem_ty base_ptr =
        (* Slice construction from a raw pointer: UNCHECKED by design (the
           unsafe-gated escape hatch, used once at a driver boundary). The
           claimed minimum is whatever the bounds' static ranges guarantee
           (sync rule: same formula as type_inf's TPtr branch). Reaching
           this function at all means type_inf.ml's own gate (2097-ish,
           "slice construction from a raw pointer asserts a length without
           evidence") already required unsafe_depth > 0 to type-check, so
           this use is unconditional, not re-derived from unsafe_depth here. *)
        note_unsafe_use ();
        let (lo_v, lo_r) = gen_bound lo_e in
        let (hi_v, hi_r) = gen_bound hi_e in
        let min_len = match lo_r, hi_r with
          | Some (la, lb), Some (ha, _) when la >= 0 && lb - 1 <= ha ->
              ha - (lb - 1)
          | _ -> 0
        in
        finish_sub elem_ty base_ptr lo_v hi_v min_len
      in
      (match resolve_index_storage ~op:"SliceOf" locals base with
       | IdxSlice (el, m, fat) -> sub_of_slice el m (value_ll fat)
       | IdxArray (el, n, place, _) ->
           require_place_align e.loc "a slice of this array" el place;
           sub_of_array el n (place_ptr place)
       | IdxPtr (el, ptr_v, _is_volatile) -> sub_of_ptr el (value_ll ptr_v))

  | Unsafe e1 ->
      (* Mostly a type-checker gate (see Ast.Unsafe): for the pointer->slice
         case this is fully transparent to codegen. For a SLICE/ARRAY-base
         subslice whose bounds aren't statically provable (P4c-1), codegen
         DOES look at unsafe_depth (below): inside unsafe, the runtime
         check that would otherwise be emitted is skipped entirely, an
         explicit "trust me" mirroring the pointer case's own semantics
         (an unchecked length assertion), rather than requiring a genuine
         relational domain to discharge a small number of cases like
         tcp_echo's data-echo path or tcp_parse's checksum span (see
         CLAUDE.md's P4c section for why those are correlated-bounds cases
         plain intervals can't close). *)
      in_unsafe_expr e (fun () -> gen_expr locals e1)

  | StructLit _ ->
      raise (Error "BUG: StructLit must be handled in gen_stmt / gen_global, not gen_expr")

  | EmbedFile _ ->
      raise (Error "BUG: EmbedFile must be handled in gen_global, not gen_expr -- \
                     type_inf.ml should have already rejected any other position")

  | TupleLit exprs ->
      (* OWNERSHIP_KERNEL.md 5.9 (GitHub issue #120): build the anonymous
         aggregate via insertvalue. When the consumer's tuple type is known
         (let/return/call argument), thread per-component expected types so
         literal components land at the right width. *)
      let expected_comps = match expected_ty with
        | Some (TypeTuple ts) when List.length ts = List.length exprs ->
            List.map (fun t -> Some t) ts
        | _ -> List.map (fun _ -> None) exprs
      in
      let comps = List.map2 (fun x hint ->
        match hint with
        | Some t ->
            let (src, v) = gen_expr ~expected_ty:t locals x in
            (t, coerce ~src v t)
        | None -> gen_expr locals x
      ) exprs expected_comps in
      let comp_tys = List.map fst comps in
      let tuple_ty = TypeTuple comp_tys in
      let agg_llty = ltype_of_ast tuple_ty in
      let members = tuple_members comp_tys in
      let (agg, _) = List.fold_left (fun (agg, i) (_, cv) ->
        (build_insertvalue agg cv members.(i) "tup" builder, i + 1)
      ) (undef agg_llty, 0) comps in
      (tuple_ty, agg)

  | Call ("dma_publish", []) ->
      emit_device_barrier DmaPublish;
      (TypeVoid, const_null (i1_type context))

  | Call ("dma_consume", []) ->
      emit_device_barrier DmaConsume;
      (TypeVoid, const_null (i1_type context))

  | Call ("signal_fence", []) ->
      let fty = function_type (void_type context) [||] in
      let inline = const_inline_asm fty "" "~{memory}" true false in
      ignore (build_call fty inline [||] "" builder);
      (TypeVoid, const_null (i1_type context))

  | Call ("interrupt_wait", []) ->
      emit_interrupt_event false;
      (TypeVoid, const_null (i1_type context))

  | Call ("interrupt_notify", []) ->
      emit_interrupt_event true;
      (TypeVoid, const_null (i1_type context))

  | Call (name, args) when Instr_spec.is_instruction name ->
      (* GitHub issue #1005: one emitter for every instruction builtin. The
         row gives the asm and its constraints: "=r" for a result LLVM's
         allocator places (#226/#227), "r" for the one value an Xt operand
         carries, and named physical registers where the instruction's ABI
         fixes them (smc4/hvc4's SMCCC x0-x3, svc5's x8 and x0-x4, #228).
         Arguments are evaluated left to right, as the type rule took them. *)
      let spec = Option.get (Instr_spec.find name) in
      let asm = match Instr_spec.asm_for_triple spec
                        (target_triple !the_module) with
        | Ok asm -> asm
        | Error message -> raise (Error message)
      in
      (* LLVM's assembler refuses `smc` for its generic core, without a line. *)
      if String.starts_with ~prefix:"smc " asm && List.mem !configured_cpu [""; "generic"]
         && not (List.mem "+el3" (String.split_on_char ',' !configured_features)) then
        raise (Error (name ^ " needs a target with EL3: name its core in --cpu, \
                              or +el3 in --features"));
      let ity = usize_lltype () in
      let values = Array.of_list (List.map (fun arg_e ->
        gen_expr_as locals TypeUsize arg_e) args) in
      let result_ty =
        if Instr_spec.returns_value spec.shape then ity
        else void_type context in
      let fty = function_type result_ty (Array.map (fun _ -> ity) values) in
      let inline = const_inline_asm fty asm spec.constraints true false in
      if Instr_spec.returns_value spec.shape then
        (TypeUsize,
         build_call fty inline values (name ^ ".result") builder)
      else begin
        ignore (build_call fty inline values "" builder);
        (TypeVoid, const_null (i1_type context))
      end

  | Call (name, cell :: rest) when Atomic_spec.is_cell_op name ->
      (* The cell's address is the intrinsic's: AtomicWord is one usize. *)
      gen_expr ?expected_ty locals
        { e with desc = Call (Option.get (Atomic_spec.cell_intrinsic name),
            { cell with desc = Cast (TypeUsize, cell) } :: rest) }

  | Call (name, args) when Atomic_spec.is_intrinsic name ->
      (* GitHub issue #17. Two lowerings, and which one a given operation
         gets is decided by what LLVM's OCaml bindings actually expose
         rather than by preference.

         The read-modify-write pair goes through `build_atomicrmw`, so the
         BACKEND picks the instruction: cortex-a53 (QEMU `virt`, ARMv8.0)
         has no LSE and gets an ldxr/stxr retry loop, while cortex-a76
         (RPi5, ARMv8.2) gets the single-instruction `swpa`/`ldadd`. Both
         `--cpu` values are already passed by the Makefile, which is why
         this is a fact to verify on emitted assembly rather than a choice
         to make here.

         The pure load and store are inline asm, because the bindings
         expose no way to put an ordering on `build_load`/`build_store` --
         there is no `set_ordering` and no `build_fence` in LLVM 19's OCaml
         bindings. `ldar`/`stlr` are ARMv8.0 baseline with no LSE variant,
         so naming them directly gives up nothing, unlike the RMW pair
         where naming the instruction would cost the a76 its better one.
         That is also the only part that has to know the target: x86-64 is
         TSO, so its load carries the ordering already and the inline asm
         exists there purely for the memory clobber. Its store does not:
         [build_x86_64_store_release]. *)
      let triple = target_triple !the_module in
      let is_aarch64 = starts_with triple "aarch64" in
      let is_x86_64 = starts_with triple "x86_64" in
      (* GitHub issue #1548: RV32 with the A extension. The RMW pair and
         compare-exchange go through the same LLVM atomics (amoswap.w,
         amoadd.w, lr.w/sc.w); without +a LLVM would call __atomic_*
         helpers this kernel does not have, so that is refused here. *)
      let is_riscv32 = starts_with triple "riscv32" in
      if not (Atomic_spec.target_supported triple) then
        raise (Error (Atomic_spec.unsupported_message name triple));
      if is_riscv32
         && not (List.mem "+a" (String.split_on_char ',' !configured_features))
      then
        raise (Error (Printf.sprintf
          "%s on target '%s' needs the A extension (+a in --features)"
          name triple));
      let ity = usize_lltype () in
      let spec = Option.get (Atomic_spec.find name) in
      (match spec.operation, spec.ordering, args with
       | Atomic_spec.Load, Atomic_spec.Acquire, [addr_e] ->
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let fty = function_type ity [| ity |] in
           (* x86-64 is TSO: an ordinary load already has acquire semantics
              in hardware, so what an acquire needs from the compiler is
              only that nothing be moved across it -- which is what the
              memory clobber says. AArch64 is not TSO and needs the
              instruction to carry the ordering itself. *)
           (* RISC-V: the standard acquire mapping, a load then a fence
              that keeps later accesses after it. *)
           let asm =
             if is_aarch64 then "ldar $0, [$1]"
             else if is_riscv32 then "lw $0, 0($1)\n\tfence r, rw"
             else (assert is_x86_64; "movq ($1), $0") in
           let inline = const_inline_asm fty asm "=r,r,~{memory}" true false in
           let v = build_call fty inline [| a |] "atomic.load" builder in
           (TypeUsize, v)
       | Atomic_spec.Store, Atomic_spec.Release, [addr_e; val_e] ->
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let v = gen_expr_as locals TypeUsize val_e in
           let fty = function_type (void_type context) [| ity; ity |] in
           if is_x86_64 then build_x86_64_store_release ity a v
           else begin
             let asm =
               if is_aarch64 then "stlr $1, [$0]"
               else (assert is_riscv32; "fence rw, w\n\tsw $1, 0($0)") in
             let inline =
               const_inline_asm fty asm "r,r,~{memory}" true false in
             ignore (build_call fty inline [| a; v |] "" builder)
           end;
           (TypeVoid, const_null (i1_type context))
       | Atomic_spec.Load, Atomic_spec.Relaxed, [addr_e] ->
           (* GitHub issue #2182: an LLVM atomic, so that every target picks
              its ordinary load or store and LLVM may neither split nor
              repeat it. *)
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let p = build_inttoptr a (pointer_type context) "atomic.addr"
             builder in
           let v = build_load ity p "atomic.load" builder in
           Llvm_ext.set_relaxed v (integer_bitwidth ity / 8);
           (TypeUsize, v)
       | Atomic_spec.Store, Atomic_spec.Relaxed, [addr_e; val_e] ->
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let v = gen_expr_as locals TypeUsize val_e in
           let p = build_inttoptr a (pointer_type context) "atomic.addr"
             builder in
           Llvm_ext.set_relaxed (build_store v p builder)
             (integer_bitwidth ity / 8);
           (TypeVoid, const_null (i1_type context))
       | (Atomic_spec.Exchange | Atomic_spec.Fetch_add), ordering,
         [addr_e; val_e] ->
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let p = build_inttoptr a (pointer_type context) "atomic.addr"
             builder in
           let v = gen_expr_as locals TypeUsize val_e in
           let op = match spec.operation with
             | Atomic_spec.Exchange -> AtomicRMWBinOp.Xchg
             | Atomic_spec.Fetch_add -> AtomicRMWBinOp.Add
             | _ -> assert false
           in
           let ord = match ordering with
             | Atomic_spec.Relaxed -> AtomicOrdering.Monotonic
             | Atomic_spec.Acquire -> AtomicOrdering.Acquire
             | Atomic_spec.Release -> AtomicOrdering.Release
             | Atomic_spec.Acq_rel -> AtomicOrdering.AcqiureRelease
           in
           (* singlethread = false. The whole point is the other core. *)
           let r = build_atomicrmw op p v ord false "atomic.rmw" builder in
           (TypeUsize, r)
       | Atomic_spec.Compare_exchange,
         ((Atomic_spec.Acquire | Atomic_spec.Acq_rel) as ordering),
         [addr_e; expected_e; desired_e] ->
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let p = build_inttoptr a (pointer_type context) "atomic.addr"
             builder in
           let expected = gen_expr_as locals TypeUsize expected_e in
           let desired = gen_expr_as locals TypeUsize desired_e in
           (* Failure stays relaxed: a failed compare publishes nothing.
              Acq_rel's failure ordering may not be stronger than acquire,
              and the caller re-reads with an acquire load anyway. *)
           let success_ord = match ordering with
             | Atomic_spec.Acq_rel -> AtomicOrdering.AcqiureRelease
             | _ -> AtomicOrdering.Acquire in
           let pair = Llvm_ext.build_atomic_cmpxchg p expected desired
             success_ord AtomicOrdering.Monotonic false
             "atomic.cmpxchg" builder in
           let success = build_extractvalue pair 1 "atomic.cmpxchg.success" builder in
           (TypeBool, success)
       | Atomic_spec.Compare_swap,
         ((Atomic_spec.Acquire | Atomic_spec.Acq_rel) as ordering),
         [addr_e; expected_e; desired_e] ->
           (* GitHub issue #613. The same strong cmpxchg as above, but the
              result keeps the value the instruction read: Swapped on
              success, Observed(old) on failure, so no second load stands
              in for the failed observation. The failure ordering is
              acquire, not relaxed: Observed(v) replaces the acquire load a
              caller made after a boolean compare-exchange, and must order
              what the caller does with v as that load did. On AArch64 this
              costs nothing (casa/casal and ldaxr already acquire on
              failure); LLVM allows an acquire failure ordering under both
              success orderings. *)
           let (_, a) = gen_expr ~expected_ty:TypeUsize locals addr_e in
           let p = build_inttoptr a (pointer_type context) "atomic.addr"
             builder in
           let expected = gen_expr_as locals TypeUsize expected_e in
           let desired = gen_expr_as locals TypeUsize desired_e in
           let success_ord = match ordering with
             | Atomic_spec.Acq_rel -> AtomicOrdering.AcqiureRelease
             | _ -> AtomicOrdering.Acquire in
           let pair = Llvm_ext.build_atomic_cmpxchg p expected desired
             success_ord AtomicOrdering.Acquire false
             "atomic.cas" builder in
           let old = build_extractvalue pair 0 "atomic.cas.old" builder in
           let success = build_extractvalue pair 1 "atomic.cas.success" builder in
           let vtype = Atomic_spec.cas_result_type in
           let swapped = variant_case vtype Atomic_spec.cas_swapped in
           let observed = variant_case vtype Atomic_spec.cas_observed in
           let i32 = i32_type context in
           let tag = build_select success
             (const_int i32 swapped.variant_tag)
             (const_int i32 observed.variant_tag) "atomic.cas.tag" builder in
           let llty = ltype_of_ast (TypeVariant (vtype, [], [])) in
           let value = build_insertvalue (undef llty) tag 0
             "atomic.cas.result" builder in
           let value = match observed.variant_payload_field with
             | Some field ->
                 build_insertvalue value old field "atomic.cas.result" builder
             | None -> raise (Error "BUG: CasResult::Observed has no payload field") in
           (TypeVariant (vtype, [], []), value)
       | _ ->
           (* Type inference has already rejected arity errors. Reaching
              this arm instead means Atomic_spec contains a contract for
              which this backend has no matching lowering; fail rather than
              silently emitting an operation with a different ordering. *)
           raise (Error (Printf.sprintf
             "atomic contract %s/%s has no lowering for '%s'"
             (match spec.operation with
              | Atomic_spec.Load -> "load" | Atomic_spec.Store -> "store"
              | Atomic_spec.Exchange -> "exchange"
              | Atomic_spec.Fetch_add -> "fetch_add"
              | Atomic_spec.Compare_exchange -> "compare_exchange"
              | Atomic_spec.Compare_swap -> "compare_swap")
             (Atomic_spec.ordering_name spec.ordering) name)))

  | Call ("dma_cpu_slice" as operation,
          [owner; { desc = Var record; _ }]) ->
      let _ = gen_expr locals owner in
      (match Dma_fixed_registry.allocation_of record,
             Dma_fixed_registry.fields_of record with
       | Some global, Some [(field, TypeArray (elem, count))] ->
           let (_, storage) = Hashtbl.find global_vars global in
           let llty = Hashtbl.find struct_lltypes record in
           let (field_index, _) = field_info record field in
           let ptr = build_in_bounds_gep llty storage
             [| const_int (i32_type context) 0;
                const_int (i32_type context) field_index |]
             "dma.cpu.ptr" builder in
           (TypeSlice (elem, count, SliceWritable),
            make_slice ptr (const_int (usize_lltype ()) count))
       | _ -> raise (Error (Printf.sprintf
           "%s has no fixed allocation for '%s'" operation record)))

  (* GitHub issue #623. Sync rule: type_inf.ml's dma_device_span proved
     offset + length within the extent; this only computes the values. *)
  | Call (name, [source]) when Io_span.constructor name <> None ->
      let (_, source_value) = gen_expr locals source in
      let ptr = build_extractvalue source_value 0 "io.source" builder in
      let length = build_extractvalue source_value 1 "io.length" builder in
      let address = build_ptrtoint ptr (usize_lltype ()) "io.address" builder in
      let name = Option.get (Io_span.constructor name) in
      let llty = Hashtbl.find struct_lltypes name in
      let (ai, _) = field_info name "address" in
      let (li, _) = field_info name "length" in
      let value = build_insertvalue (undef llty) address ai "io.span" builder in
      let value = build_insertvalue value length li "io.span" builder in
      (TypeIndexed (name, [StaticInt 0]), value)
  | Call ("io_span_length", [span]) ->
      let (ty, value) = gen_expr locals span in
      let name = match ty with TypeIndexed (n, _) | TypeNamed n -> n
        | _ -> raise (Error "io_span_length: invalid span type") in
      let (li, _) = field_info name "length" in
      (TypeUsize, build_extractvalue value li "io.length" builder)
  | Call ("io_span_end", [span]) ->
      ignore (gen_expr locals span);
      (TypeVoid, const_null (i1_type context))
  | Call (("io_readv" | "io_writev") as name, fd :: spans) ->
      let fd = gen_expr_as locals TypeUsize fd in
      let values = List.map (gen_expr locals) spans in
      let ity = usize_lltype () in
      let aty = array_type ity (2 * List.length spans) in
      let storage = entry_alloca aty "io.vectors" in
      List.iteri (fun index (ty, value) ->
        let record = match ty with TypeIndexed (n, _) | TypeNamed n -> n
          | _ -> raise (Error "io syscall: invalid span type") in
        List.iteri (fun word field ->
          let (fi, _) = field_info record field in
          let v = build_extractvalue value fi "io.word" builder in
          let at = build_in_bounds_gep aty storage
            [| const_int (i32_type context) 0; const_int (i32_type context) (2 * index + word) |]
            "io.vector.word" builder in
          ignore (build_store v at builder)) ["address"; "length"]) values;
      let ptr = build_ptrtoint storage ity "io.vector.address" builder in
      let count = const_int ity (List.length spans) in
      let triple = target_triple !the_module in
      let reading = name = "io_readv" in
      let asm, constraints, arguments =
        if String.starts_with ~prefix:"aarch64" triple then
          let spec = Instr_spec.syscall_trap in
          List.assoc Instr_spec.Aarch64 spec.lowerings, spec.constraints,
          [| const_int ity (if reading then 65 else 66); fd; ptr; count; const_int ity 0; const_int ity 0 |]
        else if String.starts_with ~prefix:"x86_64" triple && Text_search.contains triple "linux" then
          "syscall", "={rax},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{memory}",
          [| const_int ity (if reading then 19 else 20); fd; ptr; count |]
        else
          raise (Error (match Target_info.io_vector_lowering ~what:name triple with
            | Error message -> message
            | Ok () -> "BUG: " ^ name ^ " lowering table disagrees with codegen"))
      in
      let fty = function_type ity (Array.map (fun _ -> ity) arguments) in
      let inline = const_inline_asm fty asm constraints true false in
      (TypeUsize, build_call fty inline arguments (name ^ ".result") builder)
  | Call ("dma_device_span", [owner; { desc = Var record; _ }; offset_e; length_e]) ->
      let _ = gen_expr locals owner in
      (match Dma_fixed_registry.allocation_of record,
             Dma_fixed_registry.fields_of record with
       | Some global, Some [(field, TypeArray (_, _))] ->
           let (_, storage) = Hashtbl.find global_vars global in
           let llty = Hashtbl.find struct_lltypes record in
           let (field_index, _) = field_info record field in
           let ptr = build_in_bounds_gep llty storage
             [| const_int (i32_type context) 0;
                const_int (i32_type context) field_index |]
             "dma.device.ptr" builder in
           let base = build_ptrtoint ptr (usize_lltype ()) "dma.device.addr" builder in
           let (offset_ty, offset) = gen_expr locals offset_e in
           let (length_ty, length) = gen_expr locals length_e in
           let offset = coerce ~src:offset_ty offset TypeUsize in
           let length = coerce ~src:length_ty length TypeUsize in
           let address = build_add base offset "dma.span.addr" builder in
           let span = Dma_fixed_registry.span_type in
           let span_llty = Hashtbl.find struct_lltypes span in
           let (address_index, _) = field_info span "address" in
           let (length_index, _) = field_info span "length" in
           let value = build_insertvalue (undef span_llty) address
             address_index "dma.span" builder in
           let value = build_insertvalue value length
             length_index "dma.span" builder in
           (TypeNamed span, value)
       | _ -> raise (Error (Printf.sprintf
           "dma_device_span has no fixed allocation for '%s'" record)))
  (* GitHub issue #720 option a: a device protocol's generated cache work,
     span and line-ownership check. Sync rule: type_inf.ml restricted these
     to the generated file, and the generated `where` clause bounds the
     span. The byte extent comes from the target layout, so an unpacked
     struct element is measured as the hardware sees it. *)
  | Call (name, (r :: rest)) when List.mem name Device_protocol_registry.builtins ->
      let entry = match Device_protocol_registry.of_loc e.loc with
        | Some entry -> entry
        | None -> raise (Error (Printf.sprintf
            "%s outside a device protocol's generated code" name)) in
      let size k =
        let dl = match !target_data with
          | Some dl -> dl
          | None -> raise (Error "device protocol: target data layout not initialized") in
        Int64.to_int (Llvm_target.DataLayout.abi_size
                        (ltype_of_ast (TypeArray (entry.elem, k))) dl) in
      let field f = { desc = FieldGet (r, f); loc = e.loc } in
      let int n = { desc = IntLit (Int64.of_int n); loc = e.loc } in
      let cache op =
        let ptr = { desc = Cast (TypePtr TypeU8, field "address"); loc = e.loc } in
        ignore (gen_expr locals { desc = Call (op, [ptr; int (size entry.count)]);
                                  loc = e.loc });
        (TypeVoid, const_null (i1_type context)) in
      if List.mem name Device_protocol_registry.of_one_element then begin
        (* One element's lines; the cache-range lowering rounds them out to
           whole lines, all inside the line-owned region. *)
        match rest with
        | [ index_e ] ->
            let at = { desc = BinOp (Add, field "address",
              { desc = BinOp (Mul, index_e, int (size 1)); loc = e.loc }); loc = e.loc } in
            let ptr = { desc = Cast (TypePtr TypeU8, at); loc = e.loc } in
            let op = if name = Device_protocol_registry.clean_at
              then "dma_prepare_tx" else "dma_finish_rx" in
            ignore (gen_expr locals { desc = Call (op, [ptr; int (size 1)]);
                                      loc = e.loc });
            (TypeVoid, const_null (i1_type context))
        | _ -> raise (Error (name ^ ": wrong arguments"))
      end
      else if name = Device_protocol_registry.clean then cache "dma_prepare_tx"
      else if name = Device_protocol_registry.prepare_rx then cache "dma_prepare_rx"
      else if name = Device_protocol_registry.finish_rx then cache "dma_finish_rx"
      else if name = Device_protocol_registry.own_lines then begin
        (* The region's lines are its own: its extent is whole lines, and
           every region that reaches this P_init starts on a line -- its
           backing global is line-aligned and its element offset is whole
           lines (GitHub issue #779: Line_owner.solve found each one from
           the concrete identity and offset at the calls). *)
        (match Target_info.dma_cache_contract () with
         | Target_info.Cache_line line ->
             let extent = size entry.count in
             if extent mod line <> 0 then
               raise (Types.TypeError (entry.loc, Printf.sprintf
                 "device protocol region is %d bytes, which is not a whole \
                  number of %d-byte cache lines; cache work on it would reach \
                  a neighbour's lines" extent line));
             let proto = Option.value ~default:""
                 (Device_protocol_registry.name_of_loc e.loc) in
             List.iter (fun (g, o, loc) ->
               let a = match Hashtbl.find_opt global_vars g with
                 | Some (_, gvar) when Region_backing.is_marked g -> Llvm.alignment gvar
                 | _ -> raise (Types.TypeError (loc, Printf.sprintf
                     "device protocol '%s' is reached from '%s', which is not \
                      a region backing global" proto g)) in
               if a = 0 || a mod line <> 0 then
                 raise (Types.TypeError (loc, Printf.sprintf
                   "region backing global '%s' backs device protocol '%s''s \
                    region here, so it must be declared align(%d) to own \
                    whole cache lines" g proto line));
               let bytes = o * size 1 in
               if bytes mod line <> 0 then
                 raise (Types.TypeError (loc, Printf.sprintf
                   "device protocol '%s''s region starts at element %d of '%s', \
                    %d bytes in, which is not a whole number of %d-byte cache \
                    lines; its cache work would reach a neighbour's lines \
                    (GitHub issue #779)" proto o g bytes line)))
               (Device_protocol_registry.reaching_of proto)
         | Target_info.Coherent -> ()
         | Target_info.Unsupported -> raise (Types.TypeError (entry.loc,
             "device protocols are unavailable on this target: it has no DMA \
              cache-maintenance contract")));
        (TypeVoid, const_null (i1_type context))
      end
      else begin
        match rest with
        | [ first_e; count_e ] ->
            let (base_ty, base) = gen_expr locals (field "address") in
            let base = coerce ~src:base_ty base TypeUsize in
            let (first_ty, first) = gen_expr locals first_e in
            let (count_ty, count) = gen_expr locals count_e in
            let elem = const_int (usize_lltype ()) (size 1) in
            let first = coerce ~src:first_ty first TypeUsize in
            let count = coerce ~src:count_ty count TypeUsize in
            let address = build_add base (build_mul first elem "proto.span.off" builder)
              "proto.span.addr" builder in
            let length = build_mul count elem "proto.span.len" builder in
            let span = Dma_fixed_registry.span_type in
            let span_llty = Hashtbl.find struct_lltypes span in
            let (address_index, _) = field_info span "address" in
            let (length_index, _) = field_info span "length" in
            let value = build_insertvalue (undef span_llty) address
              address_index "proto.span" builder in
            let value = build_insertvalue value length
              length_index "proto.span" builder in
            (TypeNamed span, value)
        | _ -> raise (Error (Printf.sprintf "%s: wrong arguments" name))
      end
  | Call (("dma_span_address" | "dma_span_length") as operation, [span]) ->
      let field = if operation = "dma_span_address" then "address" else "length" in
      gen_expr locals { desc = FieldGet (span, field); loc = e.loc }

  | Call (("dma_begin_rx" | "dma_finish_owned_rx"
          | "dma_begin_tx" | "dma_finish_owned_tx") as operation,
          [owner; { desc = Var record; _ }]) ->
      let (_, token) = gen_expr locals owner in
      (match Dma_fixed_registry.allocation_of record,
             Dma_fixed_registry.fields_of record with
       | Some global, Some [(_, (TypeArray (_, _) as array_ty))] ->
           let size = match const_type_size array_ty with
             | Some n -> n
             | None -> raise (Error (Printf.sprintf
                 "fixed DMA allocation '%s' has no known byte extent" global)) in
           (* GitHub issue #717: a transmit finish has no cache work; the
              device only read lines dma_begin_tx already cleaned. *)
           let cache_operation = match operation with
             | "dma_begin_rx" -> Some "dma_prepare_rx"
             | "dma_finish_owned_rx" -> Some "dma_finish_rx"
             | "dma_begin_tx" -> Some "dma_prepare_tx"
             | _ -> None in
           (match cache_operation with
            | Some cache_operation ->
                let var = { desc = Var global; loc = e.loc } in
                let ptr = { desc = Cast (TypePtr TypeU8,
                  { desc = AddrOf var; loc = e.loc }); loc = e.loc } in
                let len = { desc = IntLit (Int64.of_int size); loc = e.loc } in
                ignore (gen_expr locals { desc = Call (cache_operation, [ptr; len]);
                  loc = e.loc })
            | None -> ());
           let next_type =
             if operation = "dma_begin_rx" || operation = "dma_begin_tx"
             then Dma_fixed_registry.device_token record
             else Dma_fixed_registry.cpu_token record in
           (TypePtr (TypeNamed next_type), token)
       | _ -> raise (Error (Printf.sprintf
           "%s has no fixed allocation for '%s'" operation record)))

  (* GitHub issue #131 place rule: emptiness is the checker's, so a take
     is the field's ordinary load and a put its ordinary store. *)
  | Call ("field_take", [place]) -> gen_expr locals place
  | Call ("field_put", [place; value]) ->
      gen_expr locals { e with desc = Assign (place, value) }

  | Call (("publish_begin" | "publish_commit" | "publish_abandon"
          | "publish_copy") as name, args) ->
      (* GitHub issue #299: the four operations of the publication record.
         Each is a small fixed instruction sequence rather than a library
         call, for the reason the record itself exists: the ORDER is the
         protocol, and a sequence emitted here cannot be reordered by
         someone editing .tkb.

         The publication field is field 0 of the record, and its address is
         therefore the record's own address -- but the offset still goes
         through field_info, because the AST field order and the LLVM
         member order are not the same thing when alignment padding is
         materialised (issue #362), and hardcoding "it is at zero" would be
         one more place that has to be right.

         The acquire/release pair reuses the same inline asm the atomic
         intrinsics lower to. This is deliberately not a call to those --
         they require `unsafe` at the source level, and the entire point of
         this surface is that its ordering argument was made once, here. *)
      let triple = target_triple !the_module in
      let is_aarch64 = starts_with triple "aarch64" in
      let is_riscv32 = starts_with triple "riscv32" in
      (match Target_info.publication_lowering ~what:name triple with
       | Ok () -> ()
       | Error message -> raise (Error message));
      let ity = usize_lltype () in
      let load_acquire ?(after_payload = false) addr label =
        let fty = function_type ity [| ity |] in
        (* GitHub issue #1866: riscv32 uses the atomics' RVWMO mapping
           (#1548); `fence r, r` is the recheck's dmb ishld. *)
        let asm =
          if is_aarch64 then
            (if after_payload then "dmb ishld\nldar $0, [$1]"
             else "ldar $0, [$1]")
          else if is_riscv32 then
            (if after_payload then "fence r, r\n\tlw $0, 0($1)\n\tfence r, rw"
             else "lw $0, 0($1)\n\tfence r, rw")
          else "movq ($1), $0"
        in
        let inline = const_inline_asm fty asm "=r,r,~{memory}" true false in
        build_call fty inline [| addr |] label builder
      in
      let store_release ?(before_payload = false) addr v =
        let fty = function_type (void_type context) [| ity; ity |] in
        (* GitHub issue #2048: a release orders only what comes before it.
           [before_payload] adds the store barrier that keeps the payload
           stores after this one; x86-64 keeps stores in order by itself.
           GitHub issue #2894: x86-64 uses the atomics' release store. *)
        let emit asm =
          let inline = const_inline_asm fty asm "r,r,~{memory}" true false in
          ignore (build_call fty inline [| addr; v |] "" builder) in
        if is_aarch64 then
          emit (if before_payload then "stlr $1, [$0]\ndmb ishst"
                else "stlr $1, [$0]")
        else if is_riscv32 then
          emit (if before_payload
                then "fence rw, w\n\tsw $1, 0($0)\n\tfence w, w"
                else "fence rw, w\n\tsw $1, 0($0)")
        else build_x86_64_store_release ity addr v
      in
      (* The record pointer, and the address of its publication field. *)
      let record_and_seq e =
        let (ty, ptr) = gen_expr locals e in
        let sname = match struct_name_of_type ty with
          | Some s -> s
          | None -> raise (Error (Printf.sprintf
              "%s: argument is not a publish record pointer" name))
        in
        let seq_field = match Publish_registry.publication_field sname with
          | Some f -> f
          | None -> raise (Error (Printf.sprintf
              "%s: '%s' is not a publish record" name sname))
        in
        let (idx, _) = field_info sname seq_field in
        let llty = Hashtbl.find struct_lltypes sname in
        let seq_ptr = build_in_bounds_gep llty ptr
          [| const_int (i32_type context) 0; const_int (i32_type context) idx |]
          "publish.seq_ptr" builder in
        (sname, ptr, build_ptrtoint seq_ptr ity "publish.seq_addr" builder)
      in
      (match name, args with
       (* Two clears, in this order, and the order is load-bearing.
          
          The COMMIT WORD goes first, with a store barrier after it (GitHub
          issue #2048: another core must see the 0 before any payload store),
          because until it is zero a reader is entitled to accept the record -- and what
          follows scribbles on the payload. Every reader from here until
          the commit sees 0, which is this protocol's "nothing here", so a
          record being written is indistinguishable from an empty slot
          rather than from an old one that still looks plausible.

          The PAYLOAD goes second, and it goes at all because a field the
          writer does not set would otherwise keep the PREVIOUS record's
          value and be published as this one's. That is not a hypothetical:
          it is what linux_user/publish measured before this existed -- an
          event reported a `detail` belonging to an event two writes
          earlier, every field individually plausible and the record as a
          whole never having happened. Which is the exact failure this
          whole feature exists to make impossible, arriving through the one
          gap the linear token does not close.

          The token proves the payload is written only between the clear
          and the commit, and since GitHub issue #476 the type checker
          proves every scalar payload field was assigned on every path to
          the commit. What that leaves to this scrub is an array field,
          written element by element and exempt from that rule: its
          unwritten elements read as zero here rather than as a previous
          record's bytes. *)
       | "publish_begin", [record_e] ->
           let (sname, ptr, seq_addr) = record_and_seq record_e in
           store_release ~before_payload:true seq_addr (const_int ity 0);
           let llty = Hashtbl.find struct_lltypes sname in
           List.iter (fun (fname, fty) ->
             let (idx, _) = field_info sname fname in
             let fptr = build_in_bounds_gep llty ptr
               [| const_int (i32_type context) 0;
                  const_int (i32_type context) idx |]
               ("publish.clear." ^ fname) builder in
             ignore (build_store (const_null (ltype_of_ast fty)) fptr builder))
             (Publish_registry.payload_fields sname);
           (TypePtr (TypeNamed (Publish_registry.token_name sname)), ptr)
       (* The commit, and the only other store to the publication field. *)
       | "publish_commit", [token_e; seq_e] ->
           let (_, _, seq_addr) = record_and_seq token_e in
           let v = gen_expr_as locals TypeUsize seq_e in
           store_release seq_addr v;
           (TypeVoid, const_null (i1_type context))
       (* Nothing to emit: publish_begin already left the field at 0, which
          IS the abandoned state. This exists so that a path which decides
          not to publish can say so and discharge the obligation -- without
          it, `if (...) { return; }` inside a write would be inexpressible
          and callers would contort around the linear check. *)
       | "publish_abandon", [_] ->
           (TypeVoid, const_null (i1_type context))
       | "publish_copy", (src_e :: dst_e :: scratch_arg) ->
           let (sname, src_ptr, src_seq_addr) = record_and_seq src_e in
           let (_, dst_ptr) = gen_expr locals dst_e in
           let scratch_storage = match scratch_arg with
             | [] -> None
             | [scratch] ->
                 let (_, ptr, seq_addr) = record_and_seq scratch in
                 Some (ptr, seq_addr)
             | _ -> assert false in
           let (seq_idx, _) = field_info sname
             (Option.get (Publish_registry.publication_field sname)) in
           let llty = Hashtbl.find struct_lltypes sname in
           let fn = block_parent (insertion_block builder) in
           let result = entry_alloca ity "publish.copy.result" in
           ignore (build_store (const_int ity 0) result builder);
           let copy_bb = append_block context "publish.copy" fn in
           let recheck_bb = append_block context "publish.recheck" fn in
           let ok_bb = append_block context "publish.ok" fn in
           let done_bb = append_block context "publish.done" fn in
           (* First read of the commit word. 0 means the slot was never
              published, or is being written right now. *)
           let first = load_acquire src_seq_addr "publish.first" in
           let live = build_icmp Icmp.Ne first (const_int ity 0)
             "publish.live" builder in
           ignore (build_cond_br live copy_bb done_bb builder);
           position_at_end copy_bb builder;
           let field_address ptr idx label =
             build_in_bounds_gep llty ptr
               [| const_int (i32_type context) 0;
                  const_int (i32_type context) idx |] label builder in
           let fields = List.map (fun (fname, _) ->
             let idx, fty = field_info sname fname in
             (fname, idx, ltype_of_ast fty))
             (Publish_registry.payload_fields sname) in
           let copy_fields src dst prefix =
             List.iter (fun (fname, idx, fty) ->
               let from = field_address src idx ("publish.src." ^ fname) in
               let into = field_address dst idx (prefix ^ fname) in
               if classify_type fty = TypeKind.Array then
                 copy_aggregate_inline ~volatile:true ~at:builder ~src_align:1
                   ~dst_align:(Llvm_target.DataLayout.abi_align fty
                                 (Option.get !target_data)) into from fty
               else begin
                 let value = build_load fty from ("publish.v." ^ fname) builder in
                 set_volatile true value;
                 set_volatile true (build_store value into builder)
               end) fields in
           (* Small copies can stage fields in SSA. An explicit scratch
              uses fixed inline memory transfers to avoid an aggregate live
              across the recheck. Mark the transfers volatile so the
              optimizer cannot forward them back into live SSA values. *)
           let payload = match scratch_storage with
             | None ->
                 List.map (fun (fname, idx, fty) ->
                   let addr = field_address src_ptr idx ("publish.src." ^ fname) in
                   (fname, idx, build_load fty addr ("publish.v." ^ fname) builder))
                   fields
             | Some (scratch, scratch_seq) ->
                 store_release scratch_seq (const_int ity 0);
                 copy_fields src_ptr scratch "publish.stage.";
                 [] in
           ignore (build_br recheck_bb builder);
           position_at_end recheck_bb builder;
           (* The recheck discards an unconfirmed snapshot. On AArch64,
              order the earlier payload loads before this sequence load,
              whose acquire alone orders only later accesses. *)
           let second = load_acquire ~after_payload:true src_seq_addr
             "publish.second" in
           let same = build_icmp Icmp.Eq first second "publish.same" builder in
           ignore (build_cond_br same ok_bb done_bb builder);
           position_at_end ok_bb builder;
           (match scratch_storage with
            | None ->
                List.iter (fun (fname, idx, value) ->
                  let dst_f = field_address dst_ptr idx ("publish.dst." ^ fname) in
                  ignore (build_store value dst_f builder)) payload
            | Some (scratch, _) ->
                copy_fields scratch dst_ptr "publish.dst.");
           let dst_seq = build_in_bounds_gep llty dst_ptr
             [| const_int (i32_type context) 0;
                const_int (i32_type context) seq_idx |]
             "publish.dst.seq" builder in
           ignore (build_store first dst_seq builder);
           ignore (build_store first result builder);
           ignore (build_br done_bb builder);
           position_at_end done_bb builder;
           (TypeUsize, build_load ity result "publish.copy.taken" builder)
       | _, _ ->
           (* type_inf.ml has already rejected every other arity. *)
           assert false)

  | Call (("place_take" | "place_put"), _)
    when Generic_variant.place_exchange e <> None ->
      gen_expr ?expected_ty locals (Option.get (Generic_variant.place_exchange e))

  | Call ("place_is_full", [guard_e; { desc = FieldGet (base_e, fname); _ }]) ->
      (* The tag of the place: Empty is case 0. *)
      ignore (gen_expr locals guard_e);
      let (field_ty, field_place, is_volatile) =
        match gen_field_access locals base_e fname with
        | FieldPlace (ty, place, is_volatile) -> (ty, place, is_volatile)
        | FieldValue _ -> raise (Error "BUG: a place has no stable address")
      in
      let value_ty = resolve_special_type field_ty in
      let tag_ptr = build_struct_gep (ltype_of_ast value_ty)
        (place_ptr field_place) 0 (fname ^ ".tag.ptr") builder in
      let tag = build_load (i32_type context) tag_ptr (fname ^ ".tag") builder in
      align_access e.loc TypeI32 field_place is_volatile tag;
      (TypeBool, build_icmp Icmp.Ne tag (const_int (i32_type context) 0)
         (fname ^ ".full") builder)

  | Call (("%gplace_take" | "%gplace_put") as op, [guard_e; field_e; replacement_e]) ->
      (* The guarded form names no mutex field; the exchange is the same. *)
      let op = if op = "%gplace_take" then "%place_take" else "%place_put" in
      gen_expr ?expected_ty locals
        { e with desc = Call (op, [guard_e; guard_e; field_e; replacement_e]) }

  | Call (("%place_take" | "%place_put"),
          [guard_e; lock_e; { desc = FieldGet (base_e, fname); _ };
           replacement_e]) ->
      (* The erased guard has no ABI value. The lock address is evaluated for
         ordinary left-to-right source semantics; the checker uses its static
         place identity and guarantees it belongs to the stable container. *)
      ignore (gen_expr locals guard_e);
      ignore (gen_expr locals lock_e);
      let (field_ty, field_place, is_volatile) =
        match gen_field_access locals base_e fname with
        | FieldPlace (ty, place, is_volatile) -> (ty, place, is_volatile)
        | FieldValue _ ->
            raise (Error "BUG: a place has no stable address")
      in
      let field_ptr = place_ptr field_place in
      let value_ty = resolve_special_type field_ty in
      let (src, replacement_v) =
        gen_expr ~expected_ty:value_ty locals replacement_e in
      (* Argument side effects complete before the exchange observes the
         slot, matching ordinary left-to-right call evaluation. *)
      let old_value = build_load (ltype_of_ast value_ty) field_ptr
        (fname ^ ".stable_old") builder in
      align_access e.loc value_ty field_place is_volatile old_value;
      let store = build_store (coerce ~src replacement_v value_ty) field_ptr builder in
      align_access e.loc value_ty field_place is_volatile store;
      (value_ty, old_value)

  | Call ("guarded_ref", [_; place]) ->
      (* GitHub issue #1159: the guard is erased; the checker held its lock
         against the field's guarded_by, and the place is the field. *)
      gen_expr ?expected_ty locals place

  | Call ("stopped_read", [_; place]) ->
      (* GitHub issue #1159 rule 1: the authority is erased; the read is the
         place's own value. *)
      gen_expr ?expected_ty locals place

  | Call ("stopped_store", [_; place; value]) ->
      (* No authority value escapes or executes. Compute a checked inline
         destination even inside unsafe; the RHS keeps its ordinary context. *)
      let previous = !unsafe_depth in
      let ty, stored, volatile = Fun.protect
          ~finally:(fun () -> unsafe_depth := previous)
          (fun () ->
            unsafe_depth := 0;
            match place.desc with
            | FieldGet (base, field) ->
                (match gen_field_access locals base field with
                 | FieldPlace (ty, p, io) -> ty, p, io
                 | FieldValue _ -> raise (Error "BUG: stopped_store temporary"))
            | Index (base, index) ->
                gen_index_place locals base index place.loc
            | _ -> raise (Error "BUG: invalid stopped_store place")) in
      let target = match ty with TypeIo t -> t | t -> t in
      let src, v = gen_expr ~expected_ty:target locals value in
      let store = build_store (coerce ~src v target) (place_ptr stored) builder in
      align_access place.loc target stored
        (volatile || (match ty with TypeIo _ -> true | _ -> false)) store;
      (TypeVoid, const_null (i1_type context))

  | Call ("src_loc", []) ->
      (* GitHub issue #1024: an immediate; type_inf checked it packs. *)
      let bits = match Src_loc.pack e.loc with
        | Some b -> b
        | None -> raise (Error "BUG: src_loc() reached codegen unpackable") in
      (TypeSrcLoc, const_of_int64 (i32_type context) bits false)

  | Call ("i32_min", []) ->
      let value = -2147483648L in
      (TypeRefined
         (Int64.to_int value, Int64.to_int value + 1, TypeI32, None),
       const_of_int64 (i32_type context) value true)

  | Call ("wrapping_mul_u32", [left_e; right_e]) ->
      let left = gen_expr_as locals TypeU32 left_e in
      let right = gen_expr_as locals TypeU32 right_e in
      (TypeU32, build_mul left right "wrapping.mul" builder)

  | Call (("checked_add_usize" | "checked_mul_usize") as name,
          [left_e; right_e]) ->
      let left = gen_expr_as locals TypeUsize left_e in
      let right = gen_expr_as locals TypeUsize right_e in
      let ity = usize_lltype () in
      let pair_ty = struct_type context [| ity; i1_type context |] in
      let suffix = string_of_int (integer_bitwidth ity) in
      let intrinsic_name =
        (match name with
         | "checked_add_usize" -> "llvm.uadd.with.overflow.i" ^ suffix
         | _ -> "llvm.umul.with.overflow.i" ^ suffix)
      in
      let fty = function_type pair_ty [| ity; ity |] in
      let intrinsic = get_or_declare_intrinsic intrinsic_name fty in
      let pair = build_call fty intrinsic [| left; right |]
        "checked.usize" builder in
      let value = build_extractvalue pair 0 "checked.value" builder in
      let overflow = build_extractvalue pair 1 "checked.overflow" builder in
      let value_case = variant_case "CheckedUsize" "Value" in
      let overflow_case = variant_case "CheckedUsize" "Overflow" in
      let result_ty = TypeVariant ("CheckedUsize", [], []) in
      let llty = ltype_of_ast result_ty in
      let value_result = build_insertvalue (undef llty)
        (const_int (i32_type context) value_case.variant_tag) 0
        "checked.value.tag" builder in
      let value_result = match value_case.variant_payload_field with
        | Some field -> build_insertvalue value_result value field
            "checked.value.payload" builder
        | None -> raise (Error
            "BUG: CheckedUsize::Value has no runtime payload field")
      in
      let overflow_result = build_insertvalue (undef llty)
        (const_int (i32_type context) overflow_case.variant_tag) 0
        "checked.overflow.tag" builder in
      (result_ty,
       build_select overflow overflow_result value_result
         "checked.usize.result" builder)

  | Call (("dma_prepare_tx" | "dma_prepare_rx" | "dma_finish_rx") as name,
          [ptr_e; len_e]) ->
      let (_, ptr) = gen_expr locals ptr_e in
      let len = gen_expr_as locals TypeUsize len_e in
      let triple = target_triple !the_module in
      if starts_with triple "arm" || starts_with triple "thumb" then begin
        (match name with
         | "dma_prepare_tx" ->
             emit_cortex_m_cache_range CacheClean ptr len;
             emit_device_barrier DmaPublish
         | "dma_prepare_rx" ->
             emit_cortex_m_cache_range CacheInvalidate ptr len;
             emit_device_barrier DmaPublish
         | _ ->
             emit_device_barrier DmaConsume;
             emit_cortex_m_cache_range CacheInvalidate ptr len;
             emit_device_barrier DmaConsume)
      end else if starts_with triple "aarch64" then begin
        (match name with
         | "dma_prepare_tx" ->
             emit_aarch64_cache_range CacheClean ptr len;
             emit_device_barrier DmaPublish
         | "dma_prepare_rx" ->
             emit_aarch64_cache_range CacheInvalidate ptr len;
             emit_device_barrier DmaPublish
         | _ ->
             emit_device_barrier DmaConsume;
             emit_aarch64_cache_range CacheInvalidate ptr len;
             emit_device_barrier DmaConsume)
      end else if starts_with triple "riscv32" then begin
        (* GitHub issue #1867 (decision A'): Zicbom. Like +a for the
           atomics, the extension must be named in --features: without it
           the core may not implement the CBOs, and LLVM's assembler would
           refuse them anyway. *)
        if not (List.mem "+zicbom"
                  (String.split_on_char ',' !configured_features)) then
          raise (Error (Printf.sprintf
            "%s on target '%s' needs the Zicbom extension (+zicbom in \
             --features)" name triple));
        (match name with
         | "dma_prepare_tx" ->
             emit_riscv_cache_range "cbo.clean" ptr len;
             emit_device_barrier DmaPublish
         | "dma_prepare_rx" ->
             emit_riscv_cache_range "cbo.flush" ptr len;
             emit_device_barrier DmaPublish
         | _ ->
             emit_device_barrier DmaConsume;
             emit_riscv_cache_range "cbo.inval" ptr len;
             emit_device_barrier DmaConsume)
      end else if starts_with triple "x86_64" || starts_with triple "i386"
           || starts_with triple "i486" || starts_with triple "i586"
           || starts_with triple "i686" then
        (* Verified no-op, NOT a placeholder (see issue #146, unlike the
           AArch64 gap that issue found): PC-class DMA is cache-coherent by
           chipset/IOMMU snooping in essentially every real x86 deployment,
           so a bare fence is the correct lowering here -- there is no
           missing cache instruction to add. *)
        emit_device_barrier (match name with
          | "dma_prepare_tx" | "dma_prepare_rx" -> DmaPublish
          | _ -> DmaConsume)
      else
        (* Deliberately narrower than emit_device_barrier's own fallback:
           a bare barrier here would silently reproduce the exact
           stale-cache-line hazard issue #146 found on AArch64/RPi3, on
           whatever target hits this next (riscv64 among them: riscv32's
           Zicbom lowering above assumes 32-byte blocks, #1867).
           target-refusal: backed by Target_info.dma_cache_contract, which
           type_inf.ml rejects as Unsupported (#1557). *)
        raise (Error (Printf.sprintf
          "dma_prepare_tx/dma_prepare_rx/dma_finish_rx need real cache \
           maintenance on target '%s' and no implementation exists for it \
           yet (see issue #146)" triple));
      (TypeVoid, const_null (i1_type context))

  | Call ("slice_copy", [d_e; s_e]) ->
      (* Builtin (see type_inf.ml's Call case for the full semantics
         contract): copy min(dst.len, src.len) elements forward, return the
         count as usize. *)
      let (dt, dv) = gen_expr locals d_e in
      let (_, sv) = gen_expr locals s_e in
      let elem_ty = match dt with
        | TypeSlice (el, _, _) -> el
        | _ -> raise (Error "BUG: slice_copy on non-slice (type_inf should reject)")
      in
      let dptr = slice_ptr dv and dlen = slice_len dv in
      let sptr = slice_ptr sv and slen = slice_len sv in
      let lt = build_icmp Icmp.Ult dlen slen "sc_lt" builder in
      let n  = build_select lt dlen slen "sc_n" builder in
      emit_element_loop ~src:sptr "sc" (ltype_of_ast elem_ty) dptr n;
      (TypeUsize, n)

  | Call ("assume_init", [_]) ->
      (* GitHub issue #203: a checker-only assertion; no code. It is what
         its enclosing unsafe exists for. *)
      note_unsafe_use ();
      (TypeVoid, const_null (i1_type context))

  | Call ("zero_fill", [d_e]) ->
      (* GitHub issue #203 (sync rule with type_inf.ml's Call case): store
         zero over every byte of the destination, padding included. A
         slice is cleared by emit_element_loop, as slice_copy copies; a
         pointee is one store of its LLVM zero value.
         GitHub issue #2282: such a store writes the fields only. A type
         with bytes between or after its fields is cleared by integer
         stores of its alignment's width over its whole size instead. *)
      let (dt, dv) = gen_expr locals d_e in
      let rec strip = function
        | TypeSingleton (t, _) | TypeRefined (_, _, t, _) -> strip t
        | t -> t in
      let rec has_gaps dl t = match classify_type t with
        | TypeKind.Struct ->
            let members = Array.to_list (struct_element_types t) in
            let used = List.fold_left (fun sum m ->
              Int64.add sum (Llvm_target.DataLayout.abi_size m dl)) 0L members in
            used < Llvm_target.DataLayout.abi_size t dl || List.exists (has_gaps dl) members
        | TypeKind.Array -> has_gaps dl (element_type t)
        | _ -> false in
      (* The unit and the number of units that cover one value of [t]. *)
      let units t = match !target_data with
        | Some dl when has_gaps dl t ->
            let width = min 8 (Llvm_target.DataLayout.abi_align t dl) in
            Some (integer_type context (8 * width),
                  Int64.div (Llvm_target.DataLayout.abi_size t dl) (Int64.of_int width))
        | _ -> None in
      (* Slicing makes no new alignment promise. The backend can split an
         unaligned store in the existing MMU-off strict-align closure. *)
      let clear_loop el dptr n ~unaligned =
        emit_element_loop ~unaligned "zf" el dptr n in
      (match strip dt with
       | TypeSlice (elem_ty, min_len, access) ->
           let usz = usize_lltype () in
           let dptr = slice_ptr dv in
           (* Recover the exact length from the emitted slice, never from
              a source name or the type's lower bound alone. A named bound
              can still be a load of an initialized LLVM constant global
              before optimization. A shadowing local is a different value. *)
           let constant_bound value =
             match classify_value value with
             | ValueKind.Instruction Opcode.Load when not (is_volatile value) ->
                 let source = operand value 0 in
                 if classify_value source = ValueKind.GlobalVariable &&
                    is_global_constant source then
                   Option.bind (global_initializer source) int64_of_const
                 else None
             | _ -> int64_of_const value in
           let exact_length value =
             match classify_value value with
             | ValueKind.Instruction Opcode.Sub ->
                 (match constant_bound (operand value 0), constant_bound (operand value 1) with
                  | Some hi, Some lo when lo >= 0L && hi >= lo -> Some (Int64.sub hi lo)
                  | _ -> None)
             | _ -> constant_bound value in
           let words =
             match elem_ty, access, d_e.desc, classify_value dv with
             | TypeU8, SliceWritable, SliceOf _, ValueKind.Instruction Opcode.InsertValue
               when !unsafe_depth = 0 &&
                    starts_with (target_triple !the_module) "aarch64" &&
                    min_len > 0 && min_len mod 8 = 0 && indices dv = [|1|] &&
                    exact_length (operand dv 1) = Some (Int64.of_int min_len) ->
                 Some (min_len / 8)
             | _ -> None in
           let el, n = match words with
             | Some count -> i64_type context, const_int usz count
             | None ->
                 let el = ltype_of_ast elem_ty in
                 (match units el with
                  | None -> el, slice_len dv
                  | Some (word, count) ->
                      word, build_mul (slice_len dv) (const_of_int64 usz count false)
                        "zf_words" builder) in
           clear_loop el dptr n ~unaligned:(Option.is_some words)
       | TypePtr t | TypeRefMut t ->
           let whole = ltype_of_ast t in
           (match units whole with
            | None -> ignore (build_store (const_null whole) dv builder)
            | Some (word, count) ->
                clear_loop word dv (const_of_int64 (usize_lltype ()) count false)
                  ~unaligned:false)
       | _ -> raise (Error "BUG: zero_fill on a non-slice, non-pointer \
                            (type_inf should reject)"));
      (TypeVoid, const_null (i1_type context))

  | Call ("slice_eq", [a_e; b_e]) ->
      (* Builtin: lengths equal AND elements equal; length mismatch is
         false, never an error. Same phi-loop construction as slice_copy. *)
      let (at, av) = gen_expr locals a_e in
      let (_,  bv) = gen_expr locals b_e in
      let elem_ty = match at with
        | TypeSlice (el, _, _) -> el
        | _ -> raise (Error "BUG: slice_eq on non-slice (type_inf should reject)")
      in
      (TypeBool, gen_slice_eq_values elem_ty av bv)

  | Call (("min" | "max") as fname, [a_e; b_e]) ->
      (* Builtin (P4c-2): sync rule with type_inf.ml's Call case -- the
         range computed here for the RESULT must match exactly (including
         the asymmetric one-operand-known cases, see that case's comment),
         or codegen could accept an access type_inf never proved. *)
      let (at, av, bt, bv) =
        gen_operand_pair ?hint:(wide_operand_base e) locals a_e b_e in
      (* Width-sync mirroring BinOp's (sync rule): type_inf.ml's min/max
         now unifies its two arguments against EACH OTHER (not hardcoded
         TI32), so a genuinely u32/u64/usize-typed call is legal -- but
         the actual llvalues can still arrive at different LLVM widths
         (e.g. a u32 argument beside a wide one; an untyped literal argument
         is lowered at its sibling's type by gen_operand_pair, #1568), so widen the narrower one
         exactly like BinOp does, using is_unsigned to pick the correct
         extension direction. Previously this unconditionally truncated
         both operands to i32 via to_i32, which would have silently
         corrupted a genuinely-wide argument now that one is possible. *)
      let (at, av, bt, bv) =
        let ll1 = type_of av and ll2 = type_of bv in
        if ll1 = i64_type context && ll2 = i32_type context then
          let bvw = if is_unsigned at then build_zext bv (i64_type context) "wi" builder
                    else build_sext bv (i64_type context) "wi" builder in
          (at, av, bt, bvw)
        else if ll2 = i64_type context && ll1 = i32_type context then
          let avw = if is_unsigned bt then build_zext av (i64_type context) "wi" builder
                    else build_sext av (i64_type context) "wi" builder in
          (at, avw, bt, bv)
        else
          (at, av, bt, bv)
      in
      (* The plain base: min_max_range reads its constructor. *)
      let base = Option.value (operand_base e) ~default:(canon_ty at) in
      let range_of (ae : Ast.expr) (aty : Ast.type_expr) =
        match Type_inf.bound_at_base (Types.of_ast base) ae with
        | Some k -> Some (k, k + 1)
        | None -> refinement_range aty
      in
      let ra = range_of a_e at and rb = range_of b_e bt in
      (* Sync rule: the same range type_inf.ml derives (#961), and the
         same obligation (#984), solved once.
         refined-range rules begin (#935): a result range here is built only
         through refined_or_base; scripts/check_refined_range_constructor.py *)
      let ret_ty = match Type_inf.min_max_range fname (Types.of_ast base) ra rb with
        | Some (lo, hi) ->
            let operand (ae : Ast.expr) r =
              match Type_inf.bound_at_base (Types.of_ast base) ae, r with
              | Some _, _ -> Range_obligation.Const ae
              | None, Some (x, y) -> Range_obligation.Range (x, y)
              | None, None -> Range_obligation.Any in
            let rule = if fname = "min" then Range_obligation.Min
              else Range_obligation.Max in
            refined_or_base ~ob:(e.loc, rule, operand a_e ra, Some (operand b_e rb))
              base (Some lo) (Some hi)
        | None -> base in
      (* refined-range rules end *)
      let cmp = if is_unsigned base then
                  (if fname = "min" then build_icmp Icmp.Ult av bv "mm_cmp" builder
                   else build_icmp Icmp.Ugt av bv "mm_cmp" builder)
                else
                  (if fname = "min" then build_icmp Icmp.Slt av bv "mm_cmp" builder
                   else build_icmp Icmp.Sgt av bv "mm_cmp" builder)
      in
      (ret_ty, build_select cmp av bv "mm_res" builder)

  | Call (fname, args) ->
      let direct_name = match !current_program_types with
        | Some pt -> Option.value
            (Types.StringMap.find_opt (Types.loc_key e.loc) pt.Types.call_targets)
            ~default:fname
        | None -> fname
      in
      (match Hashtbl.find_opt functions direct_name with
       | Some (ft, callee) ->
           (* declare_func/gen_func always populate functions,
              func_ret_ast_types, and func_param_ast_types together (see
              gen_func's own comment) -- direct_name being in `functions`
              guarantees the other two, so a miss below is an internal
              inconsistency, not a legitimate "unknown signature" case. *)
           let param_asts = match Hashtbl.find_opt func_param_ast_types direct_name with
             | Some ps -> ps
             | None -> raise (Error (Printf.sprintf
                 "BUG: Call: '%s' has no func_param_ast_types entry despite being declared"
                 direct_name))
           in
           let arg_vals =
             if List.length args <> List.length param_asts then
               raise (Error (Printf.sprintf
                 "BUG: Call: '%s' called with %d argument(s), expected %d -- type_inf should have rejected this arity mismatch"
                 direct_name (List.length args) (List.length param_asts)));
             List.map2 (fun a param_ast ->
               if is_erased_view_type param_ast then begin
                 ignore (gen_expr locals a);
                 None
               end else match param_ast with
               | TypeBorrowMut _ ->
                   (match a.desc with
                    | Var name ->
                        (match local_find_opt locals name with
                         | Some (Mut (_, ptr)) -> Some (param_ast, ptr)
                         | _ -> raise (Error (Printf.sprintf
                             "BUG: borrow mut argument '%s' has no mutable storage"
                             name)))
                    | _ -> raise (Error
                        "BUG: borrow mut argument is not a bare variable"))
               | _ ->
                   let (src, av) = gen_expr ~expected_ty:param_ast locals a in
                   Some (param_ast, coerce ~src av param_ast)
             ) args param_asts
             |> List.filter_map Fun.id
             |> Array.of_list
           in
           let ast_ret = match Hashtbl.find_opt func_ret_ast_types direct_name with
             | Some t -> t
             | None -> raise (Error (Printf.sprintf
                 "BUG: Call: '%s' has no func_ret_ast_types entry despite being declared"
                 direct_name))
           in
           let sret = sret_slot_for_call ft ast_ret in
           let slots = param_types ft in
           let skip = if sret = None then 0 else 1 in
           let arg_vals = Array.mapi (fun i (param_ast, v) ->
             to_abi_arg param_ast v slots.(i + skip)) arg_vals in
           let arg_vals = match sret with
             | Some slot -> Array.append [| slot |] arg_vals
             | None -> arg_vals in
           let ret_lty = return_type ft in
           let call_name = if ret_lty = void_type context then "" else "calltmp" in
           let v = build_call ft callee arg_vals call_name builder in
           let v = match sret with
             | Some slot -> finish_sret_call v slot ast_ret
             | None -> v in
           if is_erased_view_type ast_ret then
             (ast_ret, erased_view_value ())
           else
             let v = from_abi_slot ast_ret v in
             (ast_ret, to_arith_width ast_ret v)
       | None ->
           (* Indirect call: local or global function pointer variable *)
           let (fn_ast_ty, fn_ptr) =
             match (match local_find_expr_opt locals e with
               | Some binding -> Some binding
               | None -> local_find_opt locals fname) with
             | Some (Imm (ast_ty, v)) -> (ast_ty, v)
             | Some (Mut (ast_ty, ptr)) ->
                 (ast_ty, build_load (ltype_of_ast ast_ty) ptr fname builder)
             | None ->
                 match Hashtbl.find_opt global_vars fname with
                 | Some (ast_ty, ptr) ->
                     (ast_ty, build_load (ltype_of_ast ast_ty) ptr fname builder)
                 | None ->
                     raise (Error (Printf.sprintf "Undefined function: %s" fname))
           in
           (match fn_ast_ty with
            | TypeFn (param_asts, ret_ast, _) ->
                (* GitHub issue #897: a function value always has the
                   Takibi convention; taking one that does not is rejected
                   where the value is formed. *)
                let param_lls = List.map abi_param_lltype_of_ast param_asts
                  |> Array.of_list in
                let ft        = takibi_function_type ret_ast param_lls in
                let ret_ll    = return_type ft in
                let sret      = sret_slot_for_call ft ret_ast in
                let arg_vals  =
                  List.mapi (fun i (a, param_ast) ->
                    let (src, av) = gen_expr ~expected_ty:param_ast locals a in
                    to_abi_arg param_ast (coerce ~src av param_ast)
                      param_lls.(i)
                  ) (List.combine args param_asts) |> Array.of_list
                in
                let arg_vals = match sret with
                  | Some slot -> Array.append [| slot |] arg_vals
                  | None -> arg_vals in
                let call_name = if ret_ll = void_type context then "" else "calltmp" in
                let v = build_call ft fn_ptr arg_vals call_name builder in
                let v = match sret with
                  | Some slot -> finish_sret_call v slot ret_ast
                  | None when ret_ll = void_type context -> v
                  | None -> from_abi_slot ret_ast v in
                (ret_ast, to_arith_width ret_ast v)
            | _ ->
                raise (Error (Printf.sprintf
                  "'%s' is not a function or function pointer" fname))))

  | Assign (lhs, rhs) ->
      (* GitHub issue #184: relocated verbatim from the 4 old dedicated
         `gen_stmt` cases (Assign/AssignDeref/AssignIndex/AssignField),
         dispatched on the unified expr's LHS shape instead of 4 separate
         AST constructors -- same codegen, just reached from gen_expr
         instead of gen_stmt (using the whole Assign expr's own `e.loc`
         wherever the old code used the enclosing statement's `s.loc`).
         Always returns (TypeVoid, <dummy i1>), matching every other
         effect-only expr case in this function (dma_publish/
         interrupt_wait/etc. above). *)
      (match lhs.desc with
       | Call ("guarded_ref", [_; place]) ->
           (* GitHub issue #1159: a store to the guarded field itself. *)
           gen_expr locals { e with desc = Assign (place, rhs) }
       | Var name ->
           let target_ty_opt =
             match local_find_opt locals name with
             | Some (Mut (ast_ty, _)) -> Some ast_ty
             | Some (Imm (ast_ty, _)) when is_erased_view_type ast_ty -> Some ast_ty
             | Some (Imm _) | None ->
                 (match Hashtbl.find_opt global_vars name with
                  | Some (ast_ty, _) -> Some ast_ty
                  | None -> None)
           in
           let (src, v) = gen_expr ?expected_ty:target_ty_opt locals rhs in
           (match local_find_opt locals name with
            | Some (Mut (ast_ty, ptr)) ->
                let inst = build_store (coerce ~src v ast_ty) ptr builder in
                (match ast_ty with TypeIo _ -> set_volatile true inst | _ -> ())
            | Some (Imm (ast_ty, _)) when is_erased_view_type ast_ty ->
                local_replace locals name (Imm (ast_ty, erased_view_value ()))
            | Some (Imm _) ->
                raise (Error (Printf.sprintf "BUG: assign to immutable '%s'" name))
            | None ->
                match Hashtbl.find_opt global_vars name with
                | Some (ast_ty, gvar) ->
                    let inst = build_store (coerce ~src v ast_ty) gvar builder in
                    (match ast_ty with TypeIo _ -> set_volatile true inst | _ -> ())
                | None -> raise (Error (Printf.sprintf "Undefined variable: %s" name)));
           (TypeVoid, const_null (i1_type context))
       | Deref ptr_expr ->
           let (ptr_ty, ptr_v) = gen_expr locals ptr_expr in
           let (inner_ty, is_volatile) = pointee_access ptr_expr.loc ptr_ty in
           let (src, val_v) = gen_expr ~expected_ty:inner_ty locals rhs in
           let inst = build_store (coerce ~src val_v inner_ty) ptr_v builder in
           if is_volatile then set_volatile true inst;
           (TypeVoid, const_null (i1_type context))
       | Index (base, idx) ->
           (* GitHub issue #2208, rule E2 of docs/MEMORY_MODEL.md: the base,
              then the index, then the value, then the store. The bounds
              check and the store both use the base loaded here, so an index
              or a value that replaces the base cannot separate them. *)
           let storage = resolve_index_storage ~op:"AssignIndex" locals base in
           let (idx_ty_raw, idx_raw) = gen_expr locals idx in
           let idx_v = to_index_width ~is_signed:(not (is_unsigned idx_ty_raw)) idx_raw in
           (* GitHub issue #311: same priority as the read-Index case above
              -- see that one's own comment for the full rationale. *)
           let idx_ty = match Type_inf.fold_at_base Types.TUsize idx with
             | Some k -> TypeRefined (k, k + 1, TypeUsize, None)
             | None ->
                 (match Hashtbl.find_opt Type_inf.index_resolved_ty idx.loc with
                  | Some t -> t
                  | None ->
                      (match idx.desc with
                       | Var n -> (match Hashtbl.find_opt narrowing_ctx n with
                                   | Some t -> t | None -> idx_ty_raw)
                       | _ -> idx_ty_raw))
           in
           let elem_ty_hint = peek_index_elem_ty locals base in
           let (src, rhs_v) = gen_expr ?expected_ty:elem_ty_hint locals rhs in
           let store_to_array ~is_volatile elem_ty n (Place (arr_ptr, arr_align)) =
             let checker_proven =
               Hashtbl.mem Type_inf.array_index_proven_in_bounds_at idx.loc
          || Hashtbl.mem Type_inf.arithmetic_array_index_proven_at (!current_runtime_bounds_key, idx.loc) in
             let needs_check = not checker_proven in
             if needs_check && !unsafe_depth = 0 then
               emit_bounds_check ~idx_loc:idx.loc idx.loc idx_ty idx_v n
             else if needs_check then note_unsafe_use ();
             let arr_ll = array_type (ltype_of_ast elem_ty) n in
             let zero   = const_int (i32_type context) 0 in
             let ep = build_in_bounds_gep arr_ll arr_ptr [|zero; idx_v|] "idx_ptr" builder in
             let inst = build_store (coerce ~src rhs_v elem_ty) ep builder in
             align_access e.loc elem_ty
               (Place (ep, element_place_align arr_align elem_ty)) is_volatile inst
           in
           let store_through_ptr elem_ty ptr_v is_volatile =
             let ep = build_gep (ltype_of_ast elem_ty) ptr_v [|idx_v|] "idx_ptr" builder in
             let inst = build_store (coerce ~src rhs_v elem_ty) ep builder in
             if is_volatile then set_volatile true inst
           in
           let store_to_slice elem_ty min_len fat =
             let proven =
               (match refinement_range idx_ty with
                | Some (lo, hi) -> lo >= 0 && hi <= min_len
                | _ -> false)
               || runtime_index_proven idx.loc

             in
             if not proven && !unsafe_depth = 0 then
               emit_bounds_check_dyn ~idx_loc:idx.loc idx.loc idx_ty idx_v min_len (slice_len fat)
             else if not proven then note_unsafe_use ();
             let ep = build_gep (ltype_of_ast elem_ty) (slice_ptr fat) [|idx_v|] "idx_ptr" builder in
             ignore (build_store (coerce ~src rhs_v elem_ty) ep builder)
           in
           (match storage with
            | IdxArray (elem_ty, n, arr_place, is_volatile) ->
                store_to_array ~is_volatile elem_ty n arr_place
            | IdxSlice (elem_ty, min_len, fat) ->
                store_to_slice elem_ty min_len (value_ll fat)
            | IdxPtr (elem_ty, ptr_v, is_volatile) ->
                store_through_ptr elem_ty (value_ll ptr_v) is_volatile);
           (TypeVoid, const_null (i1_type context))
       | FieldGet (base_expr, fname) ->
           let (field_ty, place, through_io) =
             match gen_field_access locals base_expr fname with
             | FieldPlace (field_ty, place, through_io) ->
                 (field_ty, place, through_io)
             | FieldValue _ -> raise (Error (Printf.sprintf
                 "BUG: field assignment '.%s' has no addressable place" fname))
           in
           let (src, val_v) = gen_expr ~expected_ty:field_ty locals rhs in
           let inst = build_store (coerce ~src val_v field_ty) (place_ptr place) builder in
           align_access e.loc
             (match field_ty with TypeIo t -> t | t -> t) place
             (through_io || (match field_ty with TypeIo _ -> true | _ -> false)) inst;
           (TypeVoid, const_null (i1_type context))
       | _ ->
           raise (Error "BUG: not an assignable expression (should have been rejected by type_inf.ml)"))

(* Shared field lowering produces either an SSA value or an addressable
   place. Reads explicitly pass the result through [field_access_value];
   writes, address-of, stable replacement, and indexing require
   [FieldPlace]. Keeping the struct-layout GEP here makes those consumers
   share both layout and place/value classification. *)
(* Both operands of an operator, min or max, at the type that inference
   settled for them (operand_base): an operand made of literals has no type
   of its own to generate (GitHub issues #1568, #2350, #1175). *)
(* The value of an operand that a built-in uses at [ty]. The expected type is
   a hint for literals only: `{0..<8 as u8}` may stand where usize is asked
   for and arrives in 32 bits, and an atomic operation takes its width from
   its operand (GitHub issue #2036). *)
and gen_expr_as locals ty (e : Ast.expr) =
  let (src, v) = gen_expr ~expected_ty:ty locals e in
  coerce ~src v ty

(* An operand at a wire type, held in 32 bits. *)
and gen_wire_operand locals wire (e : Ast.expr) =
  let host = if wire = Ast.TypeU16Be then Types.TU16 else Types.TU32 in
  let e = match Type_inf.fold_at_base host e with
    | Some k -> { e with desc = Ast.IntLit (Int64.of_int k) }
    | None -> e in
  let (_, v) = gen_expr ~expected_ty:wire locals e in
  if type_of v = i32_type context then v
  else build_zext v (i32_type context) "wire" builder

and gen_operand_pair ?hint locals (e1 : Ast.expr) (e2 : Ast.expr) =
  let (ty1, v1) = gen_expr ?expected_ty:hint locals e1 in
  let (ty2, v2) = gen_expr ?expected_ty:hint locals e2 in
  (ty1, v1, ty2, v2)

and gen_field_access locals (base_expr : Ast.expr) (fname : string)
    : field_access =
  match base_expr.desc with
  | Call ("guarded_ref", [_; place]) -> gen_field_access locals place fname
  | _ ->
  let (base_ty, base_v, base_align, inherited_volatile) = match base_expr.desc with
    | Deref inner ->
        let (ty, value) = gen_expr locals inner in
        (match ty with
         | TypePtr (TypeSlice _ as slice_ty)
         | TypeRef (TypeSlice _ as slice_ty)
         | TypeRefMut (TypeSlice _ as slice_ty) ->
             let fat = load_place ~name:"slice_field" inner.loc slice_ty
                 (Place (value, None)) false in
             (slice_ty, value_ll fat, None, false)
         | _ -> (ty, value, None, snd (pointee_access inner.loc ty)))
    | FieldGet (parent, parent_field) ->
        (match gen_field_access locals parent parent_field with
         | FieldPlace ((TypeSlice _ as ty), place, is_volatile) ->
             let fat = load_place ~name:parent_field base_expr.loc ty place
                 is_volatile in
             (ty, value_ll fat, None, is_volatile)
         | FieldPlace (TypeIo ty, Place (ptr, align), _) ->
             (ty, ptr, align, true)
         | FieldPlace (ty, Place (ptr, align), is_volatile) ->
             (ty, ptr, align, is_volatile)
         | FieldValue (ty, value) -> (ty, value_ll value, None, false))
    | Index (indexed_base, index) ->
        let (ty, place, is_volatile) =
          gen_index_place locals indexed_base index base_expr.loc in
        (match ty with
         | TypeSlice _ ->
             let fat = load_place ~name:"indexed_slice" base_expr.loc ty place
                 is_volatile in
             (ty, value_ll fat, None, is_volatile)
         | _ ->
             let Place (ptr, align) = place in
             (ty, ptr, align, is_volatile))
    | Var name ->
        (match local_find_opt locals name with
         | Some (Mut (((TypeNamed _ | TypeIndexed _) as ty), ptr)) ->
             (ty, ptr, None, false)
         | Some (Mut (TypeIo ((TypeNamed _ | TypeIndexed _) as ty), ptr)) ->
             (ty, ptr, None, true)
         | Some _ ->
             let (ty, value) = gen_expr locals base_expr in
             (ty, value, None, false)
         | None ->
             (match Hashtbl.find_opt global_vars name with
              | Some (((TypeNamed _ | TypeIndexed _) as ty), ptr) ->
                  (ty, ptr, None, false)
              | Some (TypeIo ((TypeNamed _ | TypeIndexed _) as ty), ptr) ->
                  (ty, ptr, None, true)
              | _ -> let (ty, value) = gen_expr locals base_expr in
                     (ty, value, None, false)))
    | _ -> let (ty, value) = gen_expr locals base_expr in
           (ty, value, None, false)
  in
  match base_ty, fname with
  | TypeSlice _, "len" ->
      FieldValue (TypeUsize, Value (slice_len base_v))
  | TypeIndexed (sname, _), _ ->
      let (idx, field_ty) = field_info sname fname in
      let llty = Hashtbl.find struct_lltypes sname in
      if type_of base_v = llty then begin
        let v = build_extractvalue base_v idx fname builder in
        let value_ty = erase_singleton_type field_ty in
        FieldValue (value_ty, Value (to_arith_width value_ty v))
      end else begin
        let field_ptr = build_in_bounds_gep llty base_v
          [| const_int (i32_type context) 0; const_int (i32_type context) idx |]
          (fname ^ "_ptr") builder in
        FieldPlace (field_ty,
          Place (field_ptr, field_place_align base_align (TypeNamed sname) llty idx),
          inherited_volatile)
      end
  | _ ->
      let (sname, through_io) = match base_ty with
        (* Field access through *io Struct is volatile, whichever way the
           pointer and the struct are written. *)
        | TypeSingleton ((TypePtr (TypeIo inner) | TypeAlignedPtr (_, TypeIo inner)), _)
        | TypePtr (TypeIo inner) | TypeAlignedPtr (_, TypeIo inner)
          when struct_name_of_type inner <> None ->
            (Option.get (struct_name_of_type inner), true)
        | _ ->
            (match struct_name_of_type base_ty with
             | Some s -> (s, inherited_volatile)
             | None -> raise (Error (Printf.sprintf
                 "field access '.%s' on non-struct type" fname)))
      in
      let io_prefix = "IoHandle__" in
      let lp = String.length io_prefix in
      if fname <> "address" && String.length sname > lp
         && String.sub sname 0 lp = io_prefix
         && Io_struct_registry.is_io (String.sub sname lp (String.length sname - lp))
      then begin
        (* GitHub issue #637 step A: a register reached through an
           IoHandle -- the handle's private address, then the block's
           field, volatile. *)
        let block = String.sub sname lp (String.length sname - lp) in
        let (hidx, _) = field_info sname "address" in
        let hllty = Hashtbl.find struct_lltypes sname in
        let address =
          if type_of base_v = hllty then
            build_extractvalue base_v hidx "io.address" builder
          else
            build_load (usize_lltype ())
              (build_in_bounds_gep hllty base_v
                 [| const_int (i32_type context) 0; const_int (i32_type context) hidx |]
                 "io.address.ptr" builder)
              "io.address" builder
        in
        let block_ptr = build_inttoptr address (pointer_type context) "io.block" builder in
        let (idx, field_ty) = field_info block fname in
        let block_llty = Hashtbl.find struct_lltypes block in
        let field_ptr = build_in_bounds_gep block_llty block_ptr
          [| const_int (i32_type context) 0; const_int (i32_type context) idx |]
          (fname ^ "_reg") builder in
        FieldPlace (field_ty,
          Place (field_ptr, field_place_align None (TypeNamed block) block_llty idx),
          true)
      end else
      let (idx, field_ty) = field_info sname fname in
      let llty = Hashtbl.find struct_lltypes sname in
      if type_of base_v = llty then begin
        let value_ty = resolve_special_type field_ty in
        let v = build_extractvalue base_v idx fname builder in
        FieldValue (value_ty, Value (to_arith_width value_ty v))
      end else begin
        let field_ptr = build_in_bounds_gep llty base_v
          [| const_int (i32_type context) 0; const_int (i32_type context) idx |]
          (fname ^ "_ptr") builder
        in
        (* An io struct is a register block: every field access is
           volatile, however the struct was reached (#637 step A). *)
        FieldPlace (field_ty,
                    Place (field_ptr, field_place_align base_align
                             (TypeNamed sname) llty idx),
                    through_io || Io_struct_registry.is_io sname)
      end

and field_access_value ~decay loc access name : Ast.type_expr * llvalue =
  match access with
  | FieldValue (ty, value) -> (ty, value_ll value)
  | FieldPlace (TypeArray (elem_ty, n), place, is_volatile) when decay ->
      require_place_align loc
        (Printf.sprintf "a pointer or slice to array field '%s'" name) elem_ty place;
      let arr_ty = array_type (ltype_of_ast elem_ty) n in
      let zero = const_int (i32_type context) 0 in
      let ptr = build_in_bounds_gep arr_ty (place_ptr place) [| zero; zero |]
        (name ^ "_decay") builder in
      (TypePtr (io_pointee is_volatile elem_ty), ptr)
  | FieldPlace (ty, place, is_volatile) ->
      let value = load_place ~name loc ty place is_volatile |> value_ll in
      let value_ty = match ty with TypeIo inner -> inner | _ -> ty in
      (value_ty, value)

and gen_index_place locals (base : Ast.expr) (idx : Ast.expr) loc
    : Ast.type_expr * llvm_place * bool =
  (* The base before the index (#2208), as in gen_expr's Index case. *)
  let storage = resolve_index_storage ~op:"Index" locals base in
  let (idx_ty_raw, idx_raw) = gen_expr locals idx in
  let idx_v = to_index_width ~is_signed:(not (is_unsigned idx_ty_raw)) idx_raw in
  let idx_ty = match Type_inf.fold_at_base Types.TUsize idx with
    | Some k -> TypeRefined (k, k + 1, TypeUsize, None)
    | None ->
        (match Hashtbl.find_opt Type_inf.index_resolved_ty idx.loc with
         | Some t -> t
         | None ->
             (match idx.desc with
              | Var n -> Option.value
                  (Hashtbl.find_opt narrowing_ctx n) ~default:idx_ty_raw
              | _ -> idx_ty_raw))
  in
  match storage with
  | IdxArray (elem_ty, n, array_place, is_volatile) ->
      let checker_proven =
        Hashtbl.mem Type_inf.array_index_proven_in_bounds_at idx.loc
          || Hashtbl.mem Type_inf.arithmetic_array_index_proven_at (!current_runtime_bounds_key, idx.loc) in
      let needs_check = not checker_proven in
      if needs_check && !unsafe_depth = 0 then
        emit_bounds_check ~idx_loc:idx.loc loc idx_ty idx_v n
      else if needs_check then note_unsafe_use ();
      let arr_ty = array_type (ltype_of_ast elem_ty) n in
      let zero = const_int (i32_type context) 0 in
      let Place (array_ptr, array_align) = array_place in
      let ptr = build_in_bounds_gep arr_ty array_ptr
        [| zero; idx_v |] "idx_ptr" builder in
      (elem_ty, Place (ptr, element_place_align array_align elem_ty), is_volatile)
  | IdxSlice (elem_ty, min_len, fat_value) ->
      let fat = value_ll fat_value in
      let proven =
        (match refinement_range idx_ty with
         | Some (lo, hi) -> lo >= 0 && hi <= min_len
         | None -> false)
        || runtime_index_proven idx.loc

      in
      if not proven && !unsafe_depth = 0 then
        emit_bounds_check_dyn ~idx_loc:idx.loc loc idx_ty idx_v min_len (slice_len fat)
      else if not proven then note_unsafe_use ();
      let ptr = build_gep (ltype_of_ast elem_ty) (slice_ptr fat)
        [| idx_v |] "idx_ptr" builder in
      (elem_ty, Place (ptr, None), false)
  | IdxPtr (elem_ty, ptr_value, is_volatile) ->
      let ptr = build_gep (ltype_of_ast elem_ty) (value_ll ptr_value)
        [| idx_v |] "idx_ptr" builder in
      (elem_ty, Place (ptr, None), is_volatile)

(* GitHub issue #217: resolve an Index/SliceOf base -- a bare variable
   (the ONLY shape possible before this issue; exact same lookup/error
   messages as before, just now returning index_storage instead of
   dispatching straight into a load/store closure) or a struct field path
   (via gen_field_access, whose FieldPlace/FieldValue result makes the
   address-versus-value choice explicit). `op` names the caller in "BUG"-style
   error messages (these should be unreachable in any program type_inf.ml
   already accepted -- it validates the exact same shapes first). *)
and resolve_index_storage ~op locals (base : Ast.expr) : index_storage =
  match base.desc with
  | Ast.Call ("guarded_ref", [_; place]) ->
      (* GitHub issue #1159: index the guarded field in place. *)
      resolve_index_storage ~op locals place
  | Ast.Var id ->
      (match local_find_opt locals id with
       | Some (Mut (TypeArray (elem_ty, n), ptr)) ->
           IdxArray (elem_ty, n, Place (ptr, None), false)
       | Some (Mut (TypeSlice (elem_ty, m, acc), alloca_ptr)) ->
           let fat = build_load (ltype_of_ast (TypeSlice (elem_ty, m, acc))) alloca_ptr id builder in
           IdxSlice (elem_ty, effective_slice_min id m, Value fat)
       | Some (Imm (TypeSlice (elem_ty, m, _), fat)) ->
           IdxSlice (elem_ty, m, Value fat)
       | Some (Mut (TypePtr (TypeIo elem_ty), alloca_ptr))
       | Some (Mut (TypeAlignedPtr (_, TypeIo elem_ty), alloca_ptr)) ->
           let ptr_v = build_load (pointer_type context) alloca_ptr id builder in
           IdxPtr (elem_ty, Value ptr_v, true)
       | Some (Mut (TypePtr elem_ty, alloca_ptr))
       | Some (Mut (TypeAlignedPtr (_, elem_ty), alloca_ptr)) ->
           let ptr_v = build_load (pointer_type context) alloca_ptr id builder in
           IdxPtr (elem_ty, Value ptr_v, false)
       | Some (Imm (TypePtr (TypeIo elem_ty), ptr_v))
       | Some (Imm (TypeAlignedPtr (_, TypeIo elem_ty), ptr_v)) ->
           IdxPtr (elem_ty, Value ptr_v, true)
       | Some (Imm (TypePtr elem_ty, ptr_v))
       | Some (Imm (TypeAlignedPtr (_, elem_ty), ptr_v)) ->
           IdxPtr (elem_ty, Value ptr_v, false)
       | Some _ ->
           raise (Error (Printf.sprintf "%s: '%s' is not an array or pointer" op id))
       | None ->
           (match Hashtbl.find_opt global_vars id with
            | Some (TypeArray (elem_ty, n), gptr) ->
                IdxArray (elem_ty, n, Place (gptr, None), false)
            | Some (TypeSlice (elem_ty, m, acc), gptr) ->
                let fat = build_load (ltype_of_ast (TypeSlice (elem_ty, m, acc))) gptr id builder in
                IdxSlice (elem_ty, effective_slice_min id m, Value fat)
            | Some (TypePtr (TypeIo elem_ty), gptr)
            | Some (TypeAlignedPtr (_, TypeIo elem_ty), gptr) ->
                let ptr_v = build_load (pointer_type context) gptr id builder in
                IdxPtr (elem_ty, Value ptr_v, true)
            | Some (TypePtr elem_ty, gptr)
            | Some (TypeAlignedPtr (_, elem_ty), gptr) ->
                let ptr_v = build_load (pointer_type context) gptr id builder in
                IdxPtr (elem_ty, Value ptr_v, false)
            | Some _ ->
                raise (Error (Printf.sprintf "%s: '%s' is not an array or pointer" op id))
            | None ->
                raise (Error (Printf.sprintf "%s: undefined variable '%s'" op id))))
  | Ast.FieldGet (base_expr, fname) ->
      (match gen_field_access locals base_expr fname with
       | FieldPlace (TypeArray (elem_ty, n), place, is_volatile) ->
           (* A register array in an io struct stays volatile per element. *)
           IdxArray (elem_ty, n, place, is_volatile)
       | FieldPlace (TypeSlice (elem_ty, m, _) as ty, place, is_volatile) ->
           IdxSlice (elem_ty, m, load_place ~name:fname base.loc ty place is_volatile)
       | FieldPlace ((TypePtr (TypeIo elem_ty)
                    | TypeAlignedPtr (_, TypeIo elem_ty)) as ty,
                    place, is_volatile) ->
           IdxPtr (elem_ty, load_place ~name:fname base.loc ty place is_volatile, true)
       | FieldPlace ((TypePtr elem_ty | TypeAlignedPtr (_, elem_ty)) as ty,
                    place, is_volatile) ->
           IdxPtr (elem_ty, load_place ~name:fname base.loc ty place is_volatile, false)
       | FieldValue (TypeSlice (elem_ty, m, _), fat) ->
           IdxSlice (elem_ty, m, fat)
       | FieldValue (TypePtr (TypeIo elem_ty), ptr_v)
       | FieldValue (TypeAlignedPtr (_, TypeIo elem_ty), ptr_v) ->
           IdxPtr (elem_ty, ptr_v, true)
       | FieldValue (TypePtr elem_ty, ptr_v)
       | FieldValue (TypeAlignedPtr (_, elem_ty), ptr_v) ->
           IdxPtr (elem_ty, ptr_v, false)
       | FieldPlace (t, _, _) | FieldValue (t, _) ->
           raise (Error (Printf.sprintf
             "%s: field '.%s' is not an addressable array, slice, or pointer (has type %s)"
             op fname (Ast.show_type_expr t))))
  | _ ->
      raise (Error (Printf.sprintf
        "BUG: %s base should have been rejected by type_inf.ml" op))

(* GitHub issue #217: a type-only (no codegen) peek at an indexed store's
   element type, used ONLY to seed the RHS with an expected_ty hint. It
   checks `locals` alone (never `global_vars`, and never a struct field's
   layout). Returning None for anything else just means the RHS infers its
   own type instead of being hinted -- type_inf.ml's unify_at already
   proved they match, so this cannot silently accept a wrong RHS type. *)
and peek_index_elem_ty locals (base : Ast.expr) : Ast.type_expr option =
  match base.desc with
  | Ast.Var id ->
      (match local_find_opt locals id with
       | Some (Mut (TypeArray (elem_ty, _), _))
       | Some (Mut (TypeSlice (elem_ty, _, _), _))
       | Some (Imm (TypeSlice (elem_ty, _, _), _))
       | Some (Mut (TypePtr (TypeIo elem_ty), _))
       | Some (Mut (TypePtr elem_ty, _))
       | Some (Imm (TypePtr (TypeIo elem_ty), _))
       | Some (Imm (TypePtr elem_ty, _))
       | Some (Mut (TypeAlignedPtr (_, TypeIo elem_ty), _))
       | Some (Mut (TypeAlignedPtr (_, elem_ty), _))
       | Some (Imm (TypeAlignedPtr (_, TypeIo elem_ty), _))
       | Some (Imm (TypeAlignedPtr (_, elem_ty), _)) -> Some elem_ty
       | _ -> None)
  | _ -> None

(* -- Function codegen ---------------------------------------------------- *)

let gen_func ?prog_types fdef =
  (* This table carries facts only within one function body. *)
  Hashtbl.reset narrowing_ctx;
  let key = function_key prog_types fdef in
  current_runtime_bounds_key := key;
  address_taken_names := Runtime_bounds.address_taken_names fdef.body;
  let res name ty_opt = resolve_local_ast prog_types key name ty_opt in
  let binding_resolution = match prog_types with
    | Some pt ->
        (match Types.StringMap.find_opt key pt.Types.functions with
         | Some info -> info.Types.bindings
         | None -> raise (Error (Printf.sprintf
             "BUG: no binding resolution for function '%s'" key)))
    | None -> Local_bindings.resolve_func fdef
  in
  let res_binding id name ty_opt = match prog_types with
    | Some pt ->
        (match Types.StringMap.find_opt key pt.Types.functions with
         | Some info ->
             Option.value (Types.IntMap.find_opt id info.Types.binding_types)
               ~default:(res name ty_opt)
         | None -> res name ty_opt)
    | None -> res name ty_opt
  in
  let stmt_binding_id stmt slot =
    match Local_bindings.ids_for_stmt binding_resolution stmt with
    | [] ->
        raise (Error (Printf.sprintf
          "BUG: local declaration in '%s' has no resolved binding identity; \
           check for a rebuilt statement after type-checking or a missing \
           Local_bindings registration" key))
    | ids ->
        (match List.nth_opt ids slot with
         | Some id -> id
         | None -> raise (Error (Printf.sprintf
             "BUG: local declaration in '%s' has no resolved binding at slot %d \
              (%d registered); check resolver and codegen slot numbering"
             key slot (List.length ids))))
  in
  let mutable_let_decls = List.map (fun (stmt, name, ty, loc, align) ->
    (stmt_binding_id stmt 0, (name, ty, loc, align))) (collect_lets fdef.body) in
  let immutable_let_decls = List.map (fun (stmt, name, ty, loc, slot) ->
    (stmt_binding_id stmt slot, (name, ty, loc, slot)))
      (collect_immutable_lets fdef.body) in
  let mutable_pattern_decls =
    collect_mutable_pattern_binders binding_resolution fdef.body in

  (* gen_program's Pass 1 (declare_func) registers every FuncDef's signature
     -- in `functions`, `func_ret_ast_types`, AND `func_param_ast_types`
     together -- before Pass 2 calls gen_func on that same fdef; this
     function is never invoked any other way (confirmed: test_takibi.ml's
     codegen tests always go through gen_program, never gen_func directly).
     A missing entry here would mean gen_func ran for a function Pass 1
     never saw -- raise instead of quietly re-declaring it (which used to
     populate `functions`/`func_ret_ast_types` but not
     `func_param_ast_types`, a real asymmetry masked by this fallback). *)
  let (f_ty, f) =
    match Hashtbl.find_opt functions key with
    | Some x -> x
    | None -> raise (Error (Printf.sprintf
        "BUG: gen_func: '%s' not declared by Pass 1 (declare_func)" key))
  in

  let ret_ast = match Hashtbl.find_opt func_ret_ast_types key with
    | Some t -> t
    | None -> raise (Error (Printf.sprintf
        "BUG: gen_func: '%s' has no func_ret_ast_types entry despite being declared" key))
  in

  let entry_bb = append_block context "entry" f in
  position_at_end entry_bb builder;
  Hashtbl.reset result_slots;
  Hashtbl.reset private_storage;
  distant_arg_copies := [];
  (* GitHub issue #962: with a result slot, LLVM parameter 0 is the slot and
     the declared parameters follow it. *)
  let sret = fn_type_has_sret f_ty ret_ast in
  if sret then begin
    set_value_name "result" (Llvm.param f 0);
    Hashtbl.replace private_storage (Llvm.param f 0) ()
  end;
  let param f i = Llvm.param f (if sret then i + 1 else i) in

  (* DWARF: one DISubprogram per function, captured (together with the
     DIBuilder and DIFile used to create it) so gen_stmt and the two
     parameter/local-variable loops below can all attach info scoped to it.
     di_ctx is None whenever -g wasn't passed, making every DWARF-related
     block below a no-op. *)
  let di_ctx =
    if !debug_info_enabled then begin
      let dib = match !dibuilder_opt with Some d -> d | None -> assert false in
      let cu  = match !di_compile_unit with Some c -> c | None -> assert false in
      let file = di_file_for dib (source_file_of_loc fdef.def_loc) in
      let line = fdef.def_loc.Lexing.pos_lnum in
      let param_ast_for_di =
        Option.value (Hashtbl.find_opt func_param_ast_types key)
          ~default:(List.map (fun (n, t) -> res n t) fdef.params)
        |> List.filter (fun t -> not (is_erased_view_type t))
      in
      let subroutine_ty =
        Llvm_debuginfo.dibuild_create_subroutine_type dib ~file
          ~param_types:(Array.of_list
            (ditype_of_ast dib file ret_ast :: List.map (ditype_of_ast dib file) param_ast_for_di))
          (Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero)
      in
      let sp =
        Llvm_debuginfo.dibuild_create_function dib
          ~scope:cu ~name:fdef.name ~linkage_name:key ~file ~line_no:line
          ~ty:subroutine_ty ~is_local_to_unit:false ~is_definition:true
          ~scope_line:line ~flags:(Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero)
          ~is_optimized:true
      in
      Llvm_debuginfo.set_subprogram f sp;
      (* Seed a location before the parameter-alloca/pre-alloca prologue below,
         which runs before the first gen_stmt call would otherwise set one. *)
      let loc = Llvm_debuginfo.dibuild_create_debug_location context ~line ~column:1 ~scope:sp in
      set_current_debug_location builder (metadata_as_value context loc);
      Some (dib, file, sp)
    end else None
  in
  (* The innermost block with locals of its own, or the function. The debugger
     looks a name up by the block that the program counter is in (#2567). *)
  let di_scope = ref (Option.map (fun (_, _, sp) -> sp) di_ctx) in

  (* Emit an llvm.dbg.declare for an alloca-backed parameter/local so it shows
     up with a real value in gdb. Llvm_debuginfo exposes dbg.declare insertion
     but not dbg.value, so immutable SSA lets get debug-only allocas under -g;
     without those, gdb would have no stable location to inspect. *)
  let declare_var ~is_param ~argno ~name ~ast_ty ~line ~ptr =
    let name = Binding_name.source_name name in
    match di_ctx, !di_scope with
    | None, _ | _, None -> ()
    | Some (dib, file, _), Some scope ->
        (match ditype_for_local dib file ast_ty with
         | None -> ()
         | Some ty ->
             let flags = Llvm_debuginfo.diflags_get Llvm_debuginfo.DIFlag.Zero in
             let var_di =
               if is_param
               then Llvm_debuginfo.dibuild_create_parameter_variable dib
                      ~scope ~name ~argno ~file ~line ~ty ~always_preserve:true flags
               else Llvm_debuginfo.dibuild_create_auto_variable dib
                      ~scope ~name ~file ~line ~ty ~always_preserve:true flags ~align_in_bits:0
             in
             let loc = Llvm_debuginfo.dibuild_create_debug_location context ~line ~column:1 ~scope in
             ignore (Llvm_debuginfo.dibuild_insert_declare_at_end dib
                       ~storage:ptr ~var_info:var_di ~expr:(Llvm_debuginfo.dibuild_expression dib [||])
                       ~location:loc ~block:entry_bb))
  in
  (* for-loop counters ("__for_<name>") are an internal implementation detail
     with a mangled name that doesn't correspond to any `let mut` the user
     wrote -- see collect_lets -- so they're deliberately excluded here. *)
  let is_for_counter name = String.length name > 6 && String.sub name 0 6 = "__for_" in

  (* Source names select the currently-visible binding ID; runtime storage
     is keyed only by that ID. *)
  let locals = {
    resolution = binding_resolution;
    visible = Hashtbl.create 16;
    values = Hashtbl.create 16;
  } in
  (* Pre-allocated storage is keyed by resolved binding ID and is not made
     visible until its declaration is lowered. *)
  let mutable_let_allocas :
      (int, Ast.type_expr * llvalue) Hashtbl.t = Hashtbl.create 16 in
  let debug_immutable_allocas : (int, Ast.type_expr * llvalue) Hashtbl.t = Hashtbl.create 16 in
  let mutable_pattern_allocas : (int, Ast.type_expr * llvalue) Hashtbl.t =
    Hashtbl.create 8 in

  (* Apply struct type-level alignment to an alloca if the type has one registered. *)
  let apply_struct_align ast_ty ptr =
    Option.iter (fun n -> set_alignment n ptr) (storage_align ast_ty)
  in

  let rec is_debug_aggregate_ty = function
    | TypeArray _ | TypeSlice _ | TypeTuple _ | TypeVariant _ -> true
    | TypeNamed sname -> not (Hashtbl.mem enum_underlying sname)
    | TypeIndexed _ -> true
    | TypeExists (_, _, body) -> is_debug_aggregate_ty body
  | TypeRefined (_, _, base, _)
    | TypeMultiple (_, base)
    | TypeSingleton (base, _)
    | TypeBorrow base
    | TypeBorrowMut base
    | TypeSink base
    | TypeIo base -> is_debug_aggregate_ty base
    | TypeView _ | TypeAlignedPtr _ | TypePtr _ | TypeFn _ | TypeRef _ | TypeRefMut _
    | TypeI8 | TypeU8 | TypeI16 | TypeU16 | TypeU16Be | TypeI32 | TypeU32 | TypeU32Be | TypeSrcLoc
    | TypeI64 | TypeU64 | TypeUsize | TypeIsize | TypeBool | TypeVoid -> false
    | TypeKind | TypeGenericInst _ | TypeIntLit _ | TypeArraySym _ | TypeSliceSym _ ->
        (* Unreachable in practice -- ltype_of_ast already rejects these
           before codegen gets this far (generics are not implemented yet,
           GitHub issue #207); `false` is a harmless default rather than
           an extra raise on a path nothing should ever take. *)
        false
  in

  (* Runtime parameters use allocas as before. Erased view parameters occupy
     neither an LLVM parameter slot nor stack/debug storage. *)
  let runtime_param_index = ref 0 in
  let param_abi_types = Option.value
    (Hashtbl.find_opt func_param_ast_types key)
    ~default:(List.map (fun (name, ty) -> res name ty) fdef.params) in
  List.iter2 (fun ((name, ty_opt), binding_id) abi_ty ->
    let ast_ty = res_binding binding_id name ty_opt in
    if is_erased_view_type abi_ty then
      local_bind locals name binding_id (Imm (ast_ty, erased_view_value ()))
    else begin
      let i = !runtime_param_index in
      incr runtime_param_index;
      match abi_ty with
      | TypeBorrowMut _ ->
          let ptr = param f i in
          local_bind locals name binding_id (Mut (ast_ty, ptr));
          declare_var ~is_param:true ~argno:(i + 1) ~name ~ast_ty
            ~line:fdef.def_loc.Lexing.pos_lnum ~ptr
      | _ when classify_type (type_of (param f i)) = TypeKind.Pointer
               && classify_type (ltype_of_ast ast_ty) <> TypeKind.Pointer ->
          (* GitHub issue #943: the caller's copy is this parameter's
             storage. *)
          let ptr = param f i in
          Hashtbl.replace private_storage ptr ();
          set_value_name name ptr;
          local_bind locals name binding_id (Mut (ast_ty, ptr));
          declare_var ~is_param:true ~argno:(i + 1) ~name ~ast_ty
            ~line:fdef.def_loc.Lexing.pos_lnum ~ptr
      | _ ->
          let ptr = local_alloca ast_ty name in
          apply_struct_align ast_ty ptr;
          let inst = build_store
              (from_abi_slot ast_ty (param f i)) ptr builder in
          if !debug_info_enabled && is_debug_aggregate_ty ast_ty then set_volatile true inst;
          local_bind locals name binding_id (Mut (ast_ty, ptr));
          declare_var ~is_param:true ~argno:(i + 1) ~name ~ast_ty
            ~line:fdef.def_loc.Lexing.pos_lnum ~ptr
    end
  ) (List.combine fdef.params binding_resolution.param_ids) param_abi_types;

  (* The declaration of each local for the debugger, made when its `let` is
     generated, since it belongs to the block that is open then. *)
  let undeclared : (int, unit -> unit) Hashtbl.t = Hashtbl.create 16 in

  (* Pre-alloca every mutable Let declared in the body *)
  List.iter (fun (binding_id, (name, ty_opt, let_loc, align_opt)) ->
    let ast_ty = res_binding binding_id name ty_opt in
    if not (is_erased_view_type ast_ty) then begin
      let ptr = local_alloca ast_ty name in
      (* An explicit `let ... align(N)` wins over the type's own struct-level
         alignment (if any) -- same precedence as the global case (see
         gen_global's eff_align). *)
      (match align_opt with
       | Some n -> set_alignment n ptr
       | None   -> apply_struct_align ast_ty ptr);
      Hashtbl.add mutable_let_allocas binding_id (ast_ty, ptr);
      Hashtbl.replace locals.values binding_id (Mut (ast_ty, ptr));
      if not (is_for_counter name) then
        Hashtbl.replace undeclared binding_id (fun () ->
          declare_var ~is_param:false ~argno:0 ~name ~ast_ty
            ~line:let_loc.Lexing.pos_lnum ~ptr)
    end
  ) mutable_let_decls;

  List.iter (fun (binding_id, name, ast_ty, _) ->
    if not (Hashtbl.mem mutable_pattern_allocas binding_id) then begin
      let ptr = local_alloca ast_ty (name ^ ".payload") in
      apply_struct_align ast_ty ptr;
      Hashtbl.add mutable_pattern_allocas binding_id (ast_ty, ptr)
    end
  ) mutable_pattern_decls;

  (* Debug-only storage for immutable lets. The real codegen binding remains
     Imm/SSA; this alloca exists solely so GDB has a concrete location. *)
  if !debug_info_enabled then
    List.iter (fun (binding_id, (name, ty_opt, let_loc, _)) ->
      if not (Hashtbl.mem debug_immutable_allocas binding_id) then begin
        let ast_ty = res_binding binding_id name ty_opt in
        match ast_ty with
        | TypeTuple _ | TypeView _ -> ()
        | _ ->
            let ptr = local_alloca ast_ty (name ^ ".dbg") in
            apply_struct_align ast_ty ptr;
            Hashtbl.add debug_immutable_allocas binding_id (ast_ty, ptr);
            Hashtbl.replace undeclared binding_id (fun () ->
              declare_var ~is_param:false ~argno:0 ~name ~ast_ty
                ~line:let_loc.Lexing.pos_lnum ~ptr)
      end
    ) immutable_let_decls;

  (* Recursively initialize a memory location from a possibly-nested literal.
     Handles nested StructLit for struct/array fields; falls back to gen_expr+store. *)
  let rec init_memory ?(preserve_for_debug = false) (ptr : llvalue) (ast_ty : Ast.type_expr) (e : Ast.expr) =
    match e.desc, ast_ty with
    | StructLit exprs, TypeNamed sname
    | StructLit exprs, TypeIndexed (sname, _) ->
        let llty = Hashtbl.find struct_lltypes sname in
        let fields = Hashtbl.find struct_fields sname in
        List.iteri (fun i ((_, ft), ei) ->
          (* Issue #362: declared position is not LLVM member position
             wherever alignment padding was emitted. *)
          let member = match Hashtbl.find_opt struct_llvm_field_index sname with
            | Some map when i < Array.length map -> map.(i)
            | _ -> i
          in
          let fptr = build_in_bounds_gep llty ptr
            [| const_int (i32_type context) 0; const_int (i32_type context) member |]
            ("fld" ^ string_of_int i) builder in
          init_memory ~preserve_for_debug fptr ft ei
        ) (List.combine fields exprs)
    | StructLit exprs, TypeArray (elem_ty, n) ->
        let arr_ll = array_type (ltype_of_ast elem_ty) n in
        List.iteri (fun i ei ->
          let ep = build_in_bounds_gep arr_ll ptr
            [| const_int (i32_type context) 0; const_int (i32_type context) i |]
            ("elem" ^ string_of_int i) builder in
          init_memory ~preserve_for_debug ep elem_ty ei
        ) exprs
    | Unsafe { desc = StructLit _; _ }, _ ->
        in_unsafe_expr e (fun () ->
          init_memory ~preserve_for_debug ptr ast_ty (Ast.bare_literal e))
    | _ ->
        let (src, v) = gen_expr ~expected_ty:ast_ty locals e in
        let inst = build_store (coerce ~src v ast_ty) ptr builder in
        if preserve_for_debug then set_volatile true inst
  in

  (* Stack of (break_bb, continue_bb) for the innermost enclosing loop.
     Pushed when entering While/For, popped on exit. *)
  let loop_stack : (llbasicblock * llbasicblock) Stack.t = Stack.create () in

  (* GitHub issue #638 stage 2: the preempt_off blocks the statement being
     generated is inside, innermost first, each with its exit call and the
     loop depth at its entry. A `return` leaves all of them; a `break` or
     `continue` leaves those entered inside the innermost loop. Each one
     left gets its exit call before the branch, so the preempt count is
     lowered on every exit, not only at the closing brace. *)
  let region_stack : (Ast.stmt * int) list ref = ref [] in

  (* GitHub issue #2567: the storage declared so far in each block that the
     statement is inside, innermost first, with the loop depth at the block's
     entry. As with the regions above, a `break` or `continue` ends the lives
     of the blocks that it leaves; a `return` ends the function's frame. *)
  let life_stack : (llvalue list ref * int) list ref = ref [] in
  let begin_life ptr =
    if !debug_info_enabled then
      match !life_stack with
      | (started, _) :: _ -> lifetime_mark "start" ptr; started := ptr :: !started
      | [] -> () in
  let begin_local binding_id ptr =
    begin_life ptr;
    Option.iter (fun declare -> declare ()) (Hashtbl.find_opt undeclared binding_id);
    Hashtbl.remove undeclared binding_id in
  let end_lives started = List.iter (lifetime_mark "end") !started in
  let leave_lives depth =
    List.iter (fun (started, entry_depth) ->
      if entry_depth >= depth then end_lives started) !life_stack in
  let in_debug_block stmts body =
    let local (s : Ast.stmt) = match s.desc with
      | Let _ | LetTuple _ | LetMatch _ -> true
      | Block _ | UnsafeBlock _ | If _ | While _ | For _ | ForEach _ | Match _
      | Return _ | Expr _ | Yield _ | Break | Continue | StaticAssert _ -> false in
    match di_ctx, !di_scope, List.find_opt local stmts with
    | Some (dib, file, _), (Some scope as outer), Some first ->
        di_scope := Some (Llvm_debuginfo.dibuild_create_lexical_block dib ~scope ~file
          ~line:first.loc.Lexing.pos_lnum
          ~column:(first.loc.Lexing.pos_cnum - first.loc.Lexing.pos_bol + 1));
        Fun.protect ~finally:(fun () -> di_scope := outer) body
    | None, _, _ | _, None, _ | _, _, None -> body () in
  let with_lives body =
    let started = ref [] in
    life_stack := (started, Stack.length loop_stack) :: !life_stack;
    Fun.protect ~finally:(fun () -> life_stack := List.tl !life_stack) body;
    if block_terminator (insertion_block builder) = None then end_lives started in

  (* -- Statement codegen (defined here to access `res` for immutable lets) -- *)
  let rec leave_regions left =
    List.iter (fun (exit, entry_depth) ->
        if left entry_depth then gen_stmt exit) !region_stack
  and gen_stmt (s : Ast.stmt) =
    within s.loc @@ fun () ->
    (* DWARF: every build_* call after set_current_debug_location auto-attaches
       this location, until the next call changes it -- so one call per statement
       here is enough to tag the whole statement, including nested If/While/For/
       Block bodies (they recurse back into gen_stmt with their own s.loc). *)
    (match !di_scope with
     | Some scope ->
         let line   = s.loc.Lexing.pos_lnum in
         let column = s.loc.Lexing.pos_cnum - s.loc.Lexing.pos_bol + 1 in
         let loc    = Llvm_debuginfo.dibuild_create_debug_location context ~line ~column ~scope in
         set_current_debug_location builder (metadata_as_value context loc)
     | None -> ());
    (* Skip dead code after a terminator *)
    if block_terminator (insertion_block builder) <> None then ()
    else
    match s.desc with
    | Return None ->
        leave_regions (fun _ -> true);
        ignore (build_ret_void builder)
    | Return (Some e) ->
        let (src, v) = gen_expr ~expected_ty:ret_ast locals e in
        (* The value is computed inside the region; the region ends after
           it and before the return. *)
        leave_regions (fun _ -> true);
        if is_erased_view_type ret_ast then
          ignore (build_ret_void builder)
        else if sret then begin
          (* GitHub issue #962: the result goes to the caller's slot. *)
          ignore (build_store (coerce ~src v ret_ast) (Llvm.param f 0) builder);
          ignore (build_ret_void builder)
        end else
          let rv = to_abi_slot ret_ast (coerce ~src v ret_ast) (return_type f_ty) in
          ignore (build_ret rv builder)

    | Expr e ->
        ignore (gen_expr locals e);
        (match e.desc with
         | Call (name, _) when Hashtbl.mem noreturn_functions
             (match prog_types with
              | Some pt -> Option.value ~default:name
                  (Types.StringMap.find_opt (Types.loc_key e.loc) pt.Types.call_targets)
              | None -> name) ->
             ignore (build_unreachable builder)
         | _ -> ())

    | Yield e ->
        (* GitHub issue #184: reached when gen_stmt walks a plain `match`
           STATEMENT's arm bodies (LetMatch's own codegen case rewrites
           `Yield` away via rewrite_letmatch_arm_bodies before ever
           recursing into gen_stmt on the arms, so it never sees a bare
           `Yield` itself) -- a plain match discards the arm's value,
           identical to `Expr e`. *)
        ignore (gen_expr locals e)

    | Let (true, name, ty_opt, expr_opt, _) ->
        (* Mutable: alloca was pre-allocated; store the initial value via init_memory *)
        let binding_id = stmt_binding_id s 0 in
        let ast_ty = res_binding binding_id name ty_opt in
        if is_erased_view_type ast_ty then begin
          (match expr_opt with
           | Some e -> ignore (gen_expr ~expected_ty:ast_ty locals e)
           | None -> raise (Error (Printf.sprintf
               "BUG: erased view '%s' has no initializer" name)));
          local_bind locals name binding_id (Imm (ast_ty, erased_view_value ()))
        end else
        (match Hashtbl.find_opt mutable_let_allocas binding_id with
         | None -> raise (Error (Printf.sprintf "BUG: no alloca for %s" name))
         | Some (alloca_ty, ptr) ->
             local_bind locals name binding_id (Mut (alloca_ty, ptr));
             begin_local binding_id ptr;
             let preserve_for_debug = !debug_info_enabled && is_debug_aggregate_ty ast_ty in
             Option.iter (init_memory ~preserve_for_debug ptr ast_ty) expr_opt
        )

    | Let (false, name, ty_opt, expr_opt, _) ->
        (* Immutable: evaluate the init expr and store the SSA value directly *)
        (match expr_opt with
         | None ->
             raise (Error (Printf.sprintf "BUG: immutable '%s' has no initializer" name))
         | Some e ->
             let binding_id = stmt_binding_id s 0 in
             let ast_ty = res_binding binding_id name ty_opt in
             let debug_storage = Hashtbl.find_opt debug_immutable_allocas binding_id in
             Option.iter (fun (_, ptr) -> begin_local binding_id ptr) debug_storage;
             let (src, v) = gen_expr ~expected_ty:ast_ty locals e in
             if is_erased_view_type ast_ty then
               local_bind locals name binding_id (Imm (ast_ty, erased_view_value ()))
             else begin
               let coerced = coerce ~src v ast_ty in
               (match debug_storage with
                | Some (_, ptr) ->
                    let inst = build_store coerced ptr builder in
                    set_volatile true inst
                | None -> ());
               local_bind locals name binding_id (Imm (ast_ty, coerced))
             end)

    | LetTuple (names, rhs) ->
        (* OWNERSHIP_KERNEL.md 5.9: destructure a tuple value into
           immutable SSA bindings via extractvalue -- one Imm binding per
           component, mirroring Let(false, ...) above. Component types come
           from local_types (res with no annotation), the same source any
           unannotated let uses, so kind tracking and codegen agree. *)
        let comp_tys = List.mapi (fun slot n ->
          res_binding (stmt_binding_id s slot) n None) names in
        let tuple_ty = TypeTuple comp_tys in
        List.iteri (fun slot _ ->
          let binding_id = stmt_binding_id s slot in
          Option.iter (fun (_, ptr) -> begin_local binding_id ptr)
            (Hashtbl.find_opt debug_immutable_allocas binding_id)) names;
        let (src, v) = gen_expr ~expected_ty:tuple_ty locals rhs in
        let v = coerce ~src v tuple_ty in
        let members = tuple_members comp_tys in
        List.iteri (fun i n ->
          let cty = List.nth comp_tys i in
          let cv = build_extractvalue v members.(i) ("tup_" ^ n) builder in
          let binding_id = stmt_binding_id s i in
          (match Hashtbl.find_opt debug_immutable_allocas binding_id with
           | Some (_, ptr) ->
               let inst = build_store cv ptr builder in
               set_volatile true inst
           | None -> ());
          local_bind locals n binding_id (Imm (cty, cv))
        ) names

    | Block stmts ->
        (match Per_cpu_registry.preempt_off_block stmts with
         | Some exit ->
             region_stack := (exit, Stack.length loop_stack) :: !region_stack;
             Fun.protect ~finally:(fun () ->
                 region_stack := List.tl !region_stack)
               (fun () -> run_scoped_stmts stmts)
         | None -> run_scoped_stmts stmts)

    | UnsafeBlock stmts ->
        (* GitHub issue #315: mirrors type_inf.ml's UnsafeBlock case (sync
           rule) -- same unsafe_depth widen/narrow around the whole
           statement list that the Unsafe expr case already does around a
           single expr. unsafe_lint_active turns on per-statement
           "unnecessary unsafe" checking (see its own comment, near
           unsafe_depth's declaration) for every statement inside this
           scope, including ones nested arbitrarily deep in if/while/for/
           match bodies -- run_stmts_with_future_writes's own `go` loop is
           the single shared choke point every such nested statement list
           passes through, so hooking in there (guarded by this flag)
           reaches all of them with no per-construct plumbing. Save/restore
           rather than unconditional on/off: a nested `unsafe { }` inside
           this one must not turn tracking OFF when IT exits. *)
        let was_lint_active = !unsafe_lint_active in
        unsafe_lint_active := true;
        incr unsafe_depth;
        run_scoped_stmts stmts;
        decr unsafe_depth;
        unsafe_lint_active := was_lint_active

    | If (cond, then_stmts, else_stmts) ->
        let cond_v   = as_cond (snd (gen_expr locals cond)) in
        let then_bb  = append_block context "then"  f in
        let else_bb  = append_block context "else"  f in
        let merge_bb = append_block context "merge" f in
        let merge_reachable = ref false in
        ignore (build_cond_br cond_v then_bb else_bb builder);
        (* GitHub issue #296 codegen sync: captured NOW, before then_stmts/
           else_stmts's own nested run_stmts_with_future_writes calls below
           overwrite enclosing_future_writes for their own duration -- see
           that function's own comment for why re-reading the ref
           afterward would see the wrong (inner) scope's value instead of
           this If's own position in its enclosing list. *)
        let future_writes_here = !enclosing_future_writes in
        let future_rebinds_here = !enclosing_future_slice_rebinds in

        position_at_end then_bb builder;
        let killed     = Ast.written_names then_stmts in
        let killed_idx = slice_rebind_names then_stmts in
        let saved      = apply_narrowing     locals cond killed in
        let saved_mut  = apply_narrowing_mut locals cond killed in
        let saved_end  = apply_slice_endpoint_narrowing locals cond killed_idx in
        run_scoped_stmts then_stmts;
        restore_narrowing     locals saved;
        restore_narrowing_mut saved_mut;
        restore_slice_endpoint_narrowing saved_end;
        if block_terminator (insertion_block builder) = None then begin
          merge_reachable := true;
          ignore (build_br merge_bb builder);
        end;

        position_at_end else_bb builder;
        run_scoped_stmts else_stmts;
        if block_terminator (insertion_block builder) = None then begin
          merge_reachable := true;
          ignore (build_br merge_bb builder)
        end;

        position_at_end merge_bb builder;
        (* Like Match below, an if whose two branches terminate leaves its
           synthetic merge block without predecessors.  Terminate that block
           explicitly so gen_func's generic fallthrough return cannot invent
           a scalar return for an unreachable aggregate-returning path. *)
        if not !merge_reachable then ignore (build_unreachable builder);

        (* GitHub issue #295/#296 codegen sync: type_inf.ml's own
           continuation_tyenv, reconstructed here -- when then_stmts always
           returns, code from here on (the rest of this enclosing
           statement list) is reached only via the path where `cond` was
           false, so its negation narrows Imm locals/Mut narrowing_ctx the
           same way a wrapping `if` already does, UNION'd with the SAME
           two kill sources type_inf.ml's filter uses: names written
           anywhere in else_stmts itself (a real else branch's own writes
           still invalidate the proof for what follows it) and names in
           future_writes_here (anything written later in this SAME
           enclosing list, captured above -- issue #296's own extension
           covering Mut bindings/parameters, not just Imm locals). Pushed
           onto pending_fallthrough_narrowing_ctx/_locals rather than
           applied-and-immediately-restored like the then-branch above,
           so it survives into this list's LATER siblings; run_stmts_
           with_future_writes' caller restores it once this whole list's
           own iteration completes (see that function's own comment). *)
        if stmt_list_always_returns then_stmts then begin
          match negate_cond cond with
          | None -> ()
          | Some neg ->
              let fallthrough_killed =
                Ast.written_names else_stmts @ future_writes_here in
              let f_saved     = apply_narrowing     locals neg fallthrough_killed in
              let f_saved_mut = apply_narrowing_mut locals neg fallthrough_killed in
              let f_saved_end = apply_slice_endpoint_narrowing locals neg
                  (slice_rebind_names else_stmts @ future_rebinds_here) in
              pending_fallthrough_locals := f_saved @ !pending_fallthrough_locals;
              pending_fallthrough_narrowing_ctx :=
                f_saved_mut @ !pending_fallthrough_narrowing_ctx;
              pending_fallthrough_slice_endpoints :=
                f_saved_end @ !pending_fallthrough_slice_endpoints
        end

    | StaticAssert _ ->
        (* GitHub issue #344: no runtime form at all. Checked by
           check_static_asserts below, in its own pass over the
           already-monomorphized program. *)
        ()

    | Break ->
        let (break_bb, _) = Stack.top loop_stack in
        let depth = Stack.length loop_stack in
        leave_regions (fun entry_depth -> entry_depth >= depth);
        leave_lives depth;
        ignore (build_br break_bb builder)

    | Continue ->
        let (_, continue_bb) = Stack.top loop_stack in
        let depth = Stack.length loop_stack in
        leave_regions (fun entry_depth -> entry_depth >= depth);
        leave_lives depth;
        ignore (build_br continue_bb builder)

    | While (cond, body) ->
        let cond_bb  = append_block context "while_cond"  f in
        let body_bb  = append_block context "while_body"  f in
        let after_bb = append_block context "while_after" f in
        ignore (build_br cond_bb builder);

        position_at_end cond_bb builder;
        let cond_v = as_cond (snd (gen_expr locals cond)) in
        ignore (build_cond_br cond_v body_bb after_bb builder);

        position_at_end body_bb builder;
        (* GitHub issue #313: mirrors type_inf.ml's own While case calling
           narrow_from_cond -- same kill set (Ast.written_names body, "not
           written anywhere in the body"), same two mechanisms narrow_from_
           cond itself wraps (apply_narrowing for Imm/slice-min-length,
           apply_narrowing_mut for Mut via narrowing_ctx). Deliberately NOT
           mirroring the branch order checker -- that is a
           SEPARATE #213 mechanism with no type_inf.ml-side counterpart in
           narrow_from_cond, so adding it here would elide a check
           type_inf.ml never proved for this construct. *)
        (* GitHub issue #770: narrowed with an empty kill set and
           invalidated per statement, mirroring type_inf.ml's While case
           (sync rule): before each top-level body statement, every
           still-narrowed name it writes is put back to its pre-loop
           entry. The final restore below is idempotent for those. *)
        let saved     = apply_narrowing     locals cond [] in
        let saved_mut = apply_narrowing_mut locals cond [] in
        let pending   = ref (saved, saved_mut) in
        let invalidate_before (s : Ast.stmt) =
          let w = Ast.written_names [s] in
          let (imm, mut) = !pending in
          let (imm_hit, imm_keep) = List.partition (fun (n, _) -> List.mem n w) imm in
          let (mut_hit, mut_keep) = List.partition (fun (n, _) -> List.mem n w) mut in
          restore_narrowing     locals imm_hit;
          restore_narrowing_mut mut_hit;
          pending := (imm_keep, mut_keep)
        in
        Stack.push (after_bb, cond_bb) loop_stack;
        run_scoped_stmts ~before_stmt:invalidate_before body;
        ignore (Stack.pop loop_stack);
        restore_narrowing     locals saved;
        restore_narrowing_mut saved_mut;
        if block_terminator (insertion_block builder) = None then
          ignore (build_br cond_bb builder);

        position_at_end after_bb builder

    | For (name, ty_opt, lo_expr, hi_expr, body) ->
        (* Loop counter is pre-allocated in the entry block by collect_lets,
           at whatever type type_inf.ml determined for the bounds (sync
           rule: both sides now unify lo/hi against EACH OTHER instead of
           hardcoding TI32, so the counter's base follows the bounds' own
           type -- e.g. `for i in 0..<s.len` gives i a usize-based type,
           matching s.len itself, instead of failing to compile at all).
           The loop variable name is exposed to the body as an Imm binding
           (no reassignment). When both bounds are integer literals,
           assigns TypeRefined -> bounds check elision (Step 3.4). *)
        (* Looked up by the MANGLED "__for_<name>" key, matching what
           type_inf.ml's For case actually stores in raw_locals -- the
           bare user-visible name is deliberately NOT reused here (a flat,
           whole-function StringMap keyed by plain "i" would collide with
           an unrelated local, or a second for-loop, also named "i"). *)
        let ctr_name     = "__for_" ^ name in
        let counter_ty   = res_binding (stmt_binding_id s 0) ctr_name None in
        let counter_base = canon_ty counter_ty in
        let is_uns       = is_unsigned counter_base in
        let (lo_ty0, lo_v0) = gen_expr ~expected_ty:counter_base locals lo_expr in
        let (hi_ty0, hi_v0) = gen_expr ~expected_ty:counter_base locals hi_expr in
        let lo_w      = to_arith_width counter_base lo_v0 in
        let hi_w      = to_arith_width counter_base hi_v0 in
        let counter_id = stmt_binding_id s 0 in
        let ctr_ptr   = match Hashtbl.find_opt locals.values counter_id with
          | Some (Mut (_, p)) -> p
          | _ -> raise (Error (Printf.sprintf "BUG: for counter '%s' not found" ctr_name))
        in
        ignore (build_store (coerce ~src:counter_base lo_w counter_base) ctr_ptr builder);
        let cond_bb = append_block context "for_cond" f in
        let body_bb = append_block context "for_body" f in
        let incr_bb = append_block context "for_incr" f in
        let exit_bb = append_block context "for_exit" f in
        ignore (build_br cond_bb builder);

        (* GitHub issue #1884: a constant hi one past the base's largest
           value (`for i: i8 in 120..<128`) does not fit the counter's
           width, so `i < hi` compared against the wrapped constant and
           the loop ran zero times, and `i + 1` after the last value would
           overflow. Such a loop runs while i <= max: the entry test always
           holds (lo fits the base), and the increment leaves at i == max
           before adding. *)
        let past_max =
          Type_inf.for_end_past_counter (Types.of_ast counter_base) hi_expr in
        position_at_end cond_bb builder;
        let i_raw = build_load (ltype_of_ast counter_base) ctr_ptr "for_i" builder in
        let i_val = to_arith_width counter_base i_raw in
        (match past_max with
         | Some _ -> ignore (build_br body_bb builder)
         | None ->
             let cmp = if is_uns then build_icmp Icmp.Ult i_val hi_w "for_cmp" builder
                       else build_icmp Icmp.Slt i_val hi_w "for_cmp" builder in
             ignore (build_cond_br cmp body_bb exit_bb builder));

        position_at_end body_bb builder;
        (* Sync rule: type_inf.ml's For case makes the same decision through
           the same Const_env.bound_value helper; keep them identical.
           GitHub issue #312: when the bounds aren't both compile-time
           constants, also mirror type_inf.ml's own fallback -- reuse
           hi_expr's own already-resolved type (hi_ty0, from gen_expr just
           above) when it's already a proven TypeRefined, tying the
           counter to hi_expr's own upper bound, with lo taken from
           whichever of lo_expr's constant value or its own proven
           TypeRefined lower bound is available. *)
        let loop_bounds = match ty_opt with
          | Some _ ->
              (fold_at_ty counter_base lo_expr,
               Type_inf.fold_at_base ~bound:true (Types.of_ast counter_base) hi_expr)
          | None ->
              (* #961: at the resolved base; type_inf.ml rejects a bound
                 whose native reading differs, so the two agree. *)
              let base = Types.of_ast counter_base in
              (Type_inf.bound_at_base base lo_expr,
               Type_inf.bound_at_base ~bound:true base hi_expr)
        in
        let loop_ty = match loop_bounds with
          | Some lo_k, Some hi_k -> TypeRefined (lo_k, hi_k, counter_base, None)
          | lo_c, _ ->
              (match hi_ty0 with
               | TypeRefined (_, hi_hi, hi_base, _) when hi_base = counter_base ->
                   let lo = match lo_c with
                     | Some lo_k -> Some lo_k
                     | None ->
                         (match lo_ty0 with
                          | TypeRefined (lo_lo, _, lo_base, _) when lo_base = counter_base ->
                              Some lo_lo
                          | _ -> None)
                   in
                   (match lo with
                    | Some lo_v -> TypeRefined (lo_v, hi_hi, counter_base, None)
                    | None -> counter_base)
               | _ -> counter_base)
        in
        let old_loop_id = Hashtbl.find_opt locals.visible name in
        local_bind locals name (stmt_binding_id s 1) (Imm (loop_ty, i_val));
        Stack.push (exit_bb, incr_bb) loop_stack;
        run_scoped_stmts body;
        ignore (Stack.pop loop_stack);
        (match old_loop_id with
         | Some prior -> Hashtbl.replace locals.visible name prior
         | None -> local_remove locals name);
        if block_terminator (insertion_block builder) = None then
          ignore (build_br incr_bb builder);

        (* incr_bb: increment counter and loop back. continue jumps here.
           i_val is defined in cond_bb which dominates incr_bb, so the SSA use is valid. *)
        position_at_end incr_bb builder;
        (match past_max with
         | Some max ->
             let last = build_icmp Icmp.Eq i_val (const_of_int64 (type_of i_val)
                          (Int64.of_int max) (not is_uns)) "for_last" builder in
             let step_bb = append_block context "for_step" f in
             ignore (build_cond_br last exit_bb step_bb builder);
             position_at_end step_bb builder
         | None -> ());
        let i_next = build_add i_val (const_int (type_of i_val) 1) "for_next" builder in
        ignore (build_store (coerce ~src:counter_base i_next counter_base) ctr_ptr builder);
        ignore (build_br cond_bb builder);

        position_at_end exit_bb builder

    | ForEach (name, se, body) ->
        (* Element iteration over a slice: the compiler generates the
           counter, the length compare, and the in-bounds element load
           itself -- safe by construction, zero trap sites, no index proof
           ever needed. The slice expression is evaluated ONCE here
           (snapshot semantics; reassigning the slice variable inside the
           body does not affect the iteration -- same as For evaluating its
           bounds once). Block layout mirrors For, including continue ->
           incr_bb. *)
        let (sty, fat) = gen_expr locals se in
        let elem_ty = match sty with
          | TypeSlice (el, _, _) -> el
          | _ -> raise (Error "BUG: for-in over non-slice (type_inf should reject)")
        in
        let ptr   = slice_ptr fat in
        let len_v = slice_len fat in
        let usz   = usize_lltype () in
        let ctr_name = "__foreach_" ^ name in
        let counter_id = stmt_binding_id s 0 in
        let ctr_ptr  = match Hashtbl.find_opt locals.values counter_id with
          | Some (Mut (_, p)) -> p
          | _ -> raise (Error (Printf.sprintf "BUG: foreach counter '%s' not found" ctr_name))
        in
        ignore (build_store (const_int usz 0) ctr_ptr builder);
        let cond_bb = append_block context "fe_cond" f in
        let body_bb = append_block context "fe_body" f in
        let incr_bb = append_block context "fe_incr" f in
        let exit_bb = append_block context "fe_exit" f in
        ignore (build_br cond_bb builder);

        position_at_end cond_bb builder;
        let i_val = build_load usz ctr_ptr "fe_i" builder in
        let cmp   = build_icmp Icmp.Ult i_val len_v "fe_cmp" builder in
        ignore (build_cond_br cmp body_bb exit_bb builder);

        position_at_end body_bb builder;
        let ep = build_gep (ltype_of_ast elem_ty) ptr [| i_val |] "fe_ptr" builder in
        let ev = build_load (ltype_of_ast elem_ty) ep "fe_val" builder in
        let old_loop_id = Hashtbl.find_opt locals.visible name in
        local_bind locals name (stmt_binding_id s 1)
          (Imm (elem_ty, to_arith_width elem_ty ev));
        Stack.push (exit_bb, incr_bb) loop_stack;
        run_scoped_stmts body;
        ignore (Stack.pop loop_stack);
        (match old_loop_id with
         | Some prior -> Hashtbl.replace locals.visible name prior
         | None -> local_remove locals name);
        if block_terminator (insertion_block builder) = None then
          ignore (build_br incr_bb builder);

        position_at_end incr_bb builder;
        let i_next = build_add i_val (const_int usz 1) "fe_next" builder in
        ignore (build_store i_next ctr_ptr builder);
        ignore (build_br cond_bb builder);

        position_at_end exit_bb builder

    | Match (disc, arms) ->
        (* GitHub issue #732: arms name a generic variant by its bare name;
           the checker recorded which instance this match opened. *)
        let arms = match Type_inf.generic_variant_site_instance s.loc with
          | None -> arms
          | Some (generic, targs) ->
              let instance = Generic_variant.instance_name generic targs in
              List.map (function
                | ArmVariant (name, c, b, body) when name = generic ->
                    ArmVariant (instance, c, b, body)
                | arm -> arm) arms in
        (* GitHub issue #608: in `match n as E { ... miss => ... }` the
           cast is not evaluated (it would trap); n itself is switched on
           against E's variant values, and `miss` is the default. *)
        let disc = match disc.desc with
          | Cast (_, inner)
            when List.exists (function ArmMiss _ -> true | _ -> false) arms ->
              inner
          | _ -> disc
        in
        (* GitHub issue #1651 (D67): `match *p` through a `&V` reads the tag
           and addresses the payload through p; the variant is not loaded. *)
        let through_reference = match disc.desc with
          | Deref pointer when Type_inf.is_match_through_reference disc ->
              (match gen_expr locals pointer with
               | (TypeRef vty, ptr) -> Some (vty, ptr)
               | _ -> raise (Error "BUG: match through a non-reference"))
          | _ -> None in
        let (disc_ty, disc_v) = match through_reference with
          | Some (vty, ptr) -> (vty, ptr)
          | None -> gen_expr locals disc in
        if List.exists (function ArmByteSliceLit _ -> true | _ -> false) arms
        then begin
          let elem_ty = match disc_ty with
            | TypeSlice (TypeU8, _, _) -> TypeU8
            | _ -> raise (Error
                "BUG: byte-slice match on non-[]u8 discriminant")
          in
          let literal_arms = List.filter_map (function
            | ArmByteSliceLit (bytes, body) -> Some (bytes, body)
            | _ -> None
          ) arms in
          let wildcard_body = List.find_map (function
            | ArmWild body -> Some body
            | _ -> None
          ) arms in
          let merge_bb = append_block context "match_merge" f in
          let merge_reachable = ref false in
          let finish_body body =
            run_scoped_stmts body;
            if block_terminator (insertion_block builder) = None then begin
              merge_reachable := true;
              ignore (build_br merge_bb builder)
            end
          in
          List.iteri (fun index (bytes, body) ->
            let arm_bb = append_block context
                (Printf.sprintf "match_bs_%d" index) f in
            let next_bb = append_block context
                (Printf.sprintf "match_bs_next_%d" index) f in
            let literal = { Ast.desc = Ast.ByteSliceLit bytes;
                            loc = disc.loc } in
            let (_, literal_v) = gen_expr locals literal in
            let equal = gen_slice_eq_values elem_ty disc_v literal_v in
            ignore (build_cond_br equal arm_bb next_bb builder);
            position_at_end arm_bb builder;
            finish_body body;
            position_at_end next_bb builder
          ) literal_arms;
          (match wildcard_body with
           | Some body -> finish_body body
           | None -> raise (Error
               "BUG: byte-slice match reached codegen without wildcard"));
          position_at_end merge_bb builder;
          if not !merge_reachable then ignore (build_unreachable builder)
        end else begin
        let arm_variant_name = List.find_map (function
          | ArmVariant (name, _, _, _) when Hashtbl.mem variant_defs name ->
              Some name
          | _ -> None
        ) arms in
        let variant_name = match disc_ty with
          | TypeVariant (name, _, targs) ->
              Some (Generic_variant.instance_name name targs)
          (* An existential binder can make the codegen-local expression type
             less precise than the already-checked match arms.  Recover the
             closed variant from those arms instead of misclassifying it as a
             numeric enum and looking it up in enum_variants_tbl. *)
          | _ -> arm_variant_name
        in
        let switch_v = match variant_name, through_reference with
          | Some _, Some (vty, ptr) ->
              let tag_ptr = build_struct_gep (ltype_of_ast vty) ptr 0
                  "variant.tag.ptr" builder in
              build_load (i32_type context) tag_ptr "variant.tag" builder
          | Some _, None -> build_extractvalue disc_v 0 "variant.tag" builder
          | None, _ -> disc_v
        in
        let switch_ll_ty = type_of switch_v in
        let merge_bb = append_block context "match_merge" f in
        let dead_bb  = append_block context "match_dead"  f in
        let merge_reachable = ref false in
        (* Build per-arm basic blocks *)
        let arm_bbs = List.map (fun arm ->
          match arm with
          | ArmVariant (_, vname, _, _) ->
              (arm, append_block context ("match_" ^ vname) f)
          | ArmWild _ ->
              (arm, append_block context "match_wild" f)
          | ArmMiss _ ->
              (arm, append_block context "match_miss" f)
          | ArmIntLit (lits, _) ->
              (* Named after the first literal only -- an OR-pattern arm's
                 several literals (GitHub issue #156) all target this
                 SAME block, so one representative name is enough; the
                 full list is what matters for add_case below, not this
                 cosmetic label. *)
              (arm, append_block context
                ("match_lit_" ^ Exact_int.to_string (List.hd lits)) f)
          | ArmByteSliceLit _ -> raise (Error
              "BUG: byte-slice arm escaped byte-slice match codegen")
        ) arms in
        (* Default target: wildcard arm if present, otherwise dead (unreachable) *)
        let default_bb = match List.find_opt (fun (a, _) ->
          match a with ArmWild _ | ArmMiss _ -> true | _ -> false) arm_bbs with
          | Some (_, bb) -> bb
          | None         -> dead_bb
        in
        (* An OR-pattern ArmIntLit contributes one add_case call per
           literal in its list (all branching to the same block), not
           one per arm -- n_variants is just build_switch's own capacity
           hint, so an undercount would not be incorrect, but summing
           list lengths here keeps it an accurate hint rather than a
           stale one. *)
        let n_variants = List.fold_left (fun n (a, _) ->
          match a with
          | ArmVariant _ -> n + 1
          | ArmIntLit (lits, _) -> n + List.length lits
          | ArmByteSliceLit _ -> n
          | ArmWild _ | ArmMiss _ -> n) 0 arm_bbs in
        let sw = build_switch switch_v default_bb n_variants builder in
        List.iter (fun (arm, bb) ->
          match arm with
          | ArmVariant (ename, vname, _, _) ->
              let value = match variant_name with
                | Some actual when actual = ename ->
                    Exact_int.of_int (variant_case ename vname).variant_tag
                | Some actual -> raise (Error (Printf.sprintf
                    "BUG: match arm variant '%s' does not match '%s'"
                    ename actual))
                | None ->
                    let variants = match Hashtbl.find_opt enum_variants_tbl ename with
                      | Some variants -> variants
                      | None -> raise (Error (Printf.sprintf
                          "BUG: match arm type '%s' is neither a registered closed variant nor a numeric enum"
                          ename))
                    in
                    List.assoc vname variants
              in
              add_case sw (const_exact switch_ll_ty value) bb
          | ArmIntLit (lits, _) ->
              (* One add_case per literal, all pointing at this arm's
                 single shared block (GitHub issue #156's OR-pattern
                 alternation) -- gen_stmt for the body itself still runs
                 exactly once for this block below, not once per literal. *)
              List.iter (fun lit -> add_case sw (const_exact switch_ll_ty lit) bb) lits
          | ArmWild _ | ArmMiss _ -> ()
          | ArmByteSliceLit _ -> raise (Error
              "BUG: byte-slice arm escaped byte-slice match codegen")
        ) arm_bbs;
        List.iteri (fun arm_index (arm, bb) ->
          position_at_end bb builder;
          (match arm with
           | ArmVariant (vtype, cname, binding, body) ->
               (match variant_name, binding with
                | Some _, Some (Ast.PayloadBind (name, is_mutable)) ->
                    let layout = variant_case vtype cname in
                    let schema = match layout.variant_payload with
                      | Some schema -> schema
                      | None -> raise (Error (Printf.sprintf
                          "BUG: nullary variant %s::%s has a match binder"
                          vtype cname))
                    in
                    let payload_ty = match_payload_type s.loc cname schema in
                    let (payload_ty, payload_v) = match through_reference,
                        layout.variant_payload_field with
                      | Some (vty, ptr), Some field ->
                          let field_ptr = build_struct_gep (ltype_of_ast vty)
                              ptr field ("variant." ^ name ^ ".ptr") builder in
                          (match payload_ty with
                           | TypeNamed sname when Hashtbl.mem struct_fields sname ->
                               (TypeRef payload_ty, field_ptr)
                           | _ ->
                               (payload_ty, build_load (ltype_of_ast payload_ty)
                                  field_ptr ("variant." ^ name) builder))
                      | _, Some field ->
                          (payload_ty, build_extractvalue disc_v field
                            ("variant." ^ name) builder)
                      | _, None -> (payload_ty, erased_view_value ())
                    in
                    let old_id = Hashtbl.find_opt locals.visible name in
                    let binding_id = match Local_bindings.id_for_arm
                        binding_resolution s.loc arm_index with
                      | Some id -> id
                      | None -> raise (Error (Printf.sprintf
                          "BUG: no binding identity for variant binder '%s'" name))
                    in
                    with_lives (fun () ->
                    if is_mutable && not (is_erased_view_type payload_ty) then begin
                      let (_, ptr) = match Hashtbl.find_opt mutable_pattern_allocas binding_id with
                        | Some entry -> entry
                        | None -> raise (Error (Printf.sprintf
                            "BUG: mutable variant binder '%s' was not pre-allocated" name))
                      in
                      begin_life ptr;
                      ignore (build_store (coerce ~src:payload_ty payload_v payload_ty) ptr builder);
                      local_bind locals name binding_id (Mut (payload_ty, ptr))
                    end else
                      local_bind locals name binding_id (Imm (payload_ty, payload_v));
                    run_scoped_stmts body);
                    (match old_id with
                     | Some prior -> Hashtbl.replace locals.visible name prior
                     | None -> local_remove locals name)
                | Some _, Some Ast.PayloadIgnore -> run_scoped_stmts body
                | Some _, None -> run_scoped_stmts body
                | None, None -> run_scoped_stmts body
                | None, Some _ -> raise (Error
                    "BUG: numeric enum match arm has a payload binder"))
           | ArmWild body | ArmMiss body            -> run_scoped_stmts body
           | ArmIntLit (_, body)     -> run_scoped_stmts body
           | ArmByteSliceLit _ -> raise (Error
               "BUG: byte-slice arm escaped byte-slice match codegen"));
          if block_terminator (insertion_block builder) = None then begin
            merge_reachable := true;
            ignore (build_br merge_bb builder)
          end
        ) arm_bbs;
        (* dead_bb: only reachable when no wildcard and match is fully exhaustive *)
        position_at_end dead_bb builder;
        ignore (build_unreachable builder);
        position_at_end merge_bb builder;
        (* A fully terminating match still needs an LLVM terminator on its
           synthetic merge block even though no arm branches there. Leaving
           it open made gen_func's generic scalar fallback try to return an
           integer zero from aggregate-returning functions. *)
        if not !merge_reachable then ignore (build_unreachable builder)
        end
    | LetMatch (_, name, ty_opt, disc, arms) ->
        (* GitHub issue #183 follow-up, extended by #184's `Yield`-tail
           sugar: `name`'s alloca already exists -- collect_lets (called
           once, up front, over the whole function body -- see its own
           LetMatch case) already contributed it, exactly like an
           ordinary `let mut name: ty;`. rewrite_letmatch_arm_bodies
           (above) turns each arm's terminal `Yield e` into an ordinary
           `name = e;` statement first -- an ordinary store into that
           alloca via the new Assign gen_expr case above; a diverging arm
           is untouched. So the entire Match codegen below -- switch,
           per-arm blocks, fall-through-to-merge for non-diverging arms,
           no fall-through for diverging ones -- applies completely
           unchanged; nothing LetMatch-specific is needed here beyond
           this one rewrite-then-recurse.
           Erased view types are the one exception: the pre-alloca pass
           deliberately skips them (they have no runtime storage), and
           ordinarily it is `Let(true, ...)`'s own codegen case that
           first registers the `Imm (ty, erased_view_value ())` locals
           entry an Assign later overwrites. LetMatch never runs that
           case (there is no single initializer expression -- each
           rewritten arm's `name = ...;` is itself an ordinary Assign),
           so that first registration must happen here instead, or
           Assign's codegen finds no `locals` entry at all and raises
           "Undefined variable". *)
        let binding_id = stmt_binding_id s 0 in
        let ast_ty = res_binding binding_id name ty_opt in
        if is_erased_view_type ast_ty then
          local_bind locals name binding_id (Imm (ast_ty, erased_view_value ()))
        else
          (match Hashtbl.find_opt locals.values binding_id with
           | Some binding ->
               local_bind locals name binding_id binding;
               (match binding with Mut (_, ptr) -> begin_local binding_id ptr | Imm _ -> ())
           | None -> raise (Error (Printf.sprintf
               "BUG: no storage for let-match binding '%s'" name)));
        let arms = rewrite_letmatch_arm_bodies name arms in
        gen_stmt { desc = Match (disc, arms); loc = s.loc }

  (* GitHub issue #296 codegen sync: drop-in replacement for the plain
     `List.iter gen_stmt stmts` every statement-list site below used to
     call directly (function body, Block, If's then/else, While/For/
     ForEach's body, Match's arms) -- see enclosing_future_writes/
     pending_fallthrough_*'s own comments above for why both exist. Mirrors type_inf.ml's
     own comments above for why both exist. Mirrors type_inf.ml's
     fold_stmts_with_future_writes: set enclosing_future_writes fresh to
     the SUFFIX after each statement (never the statement itself or
     anything before it) right before generating it, so the `If` case's
     own fallthrough-narrowing logic sees the correct enclosing-list
     position regardless of what any earlier sibling's own nested
     processing left the ref as. After the whole list finishes, restore
     every narrowing_ctx/locals entry any `If` in this list pushed onto
     pending_fallthrough_narrowing_ctx/_locals (an `If`'s fallthrough
     narrowing is meant to survive into LATER siblings in the SAME list,
     never past the end of it), then restore the accumulator refs
     themselves so a nested list's own accumulation doesn't leak into the
     list that contains it. *)
  and run_scoped_stmts ?(before_stmt = fun (_ : Ast.stmt) -> ())
      (stmts : Ast.stmt list) : unit =
    let saved = Hashtbl.copy locals.visible in
    Fun.protect
      ~finally:(fun () ->
        Hashtbl.reset locals.visible;
        Hashtbl.iter (Hashtbl.add locals.visible) saved)
      (fun () ->
        in_debug_block stmts (fun () ->
          with_lives (fun () -> run_stmts_with_future_writes ~before_stmt stmts)))

  and run_stmts_with_future_writes ?(before_stmt = fun (_ : Ast.stmt) -> ())
      (stmts : Ast.stmt list) : unit =
    let saved_pending_ctx = !pending_fallthrough_narrowing_ctx in
    let saved_pending_locals = !pending_fallthrough_locals in
    let saved_pending_endpoints = !pending_fallthrough_slice_endpoints in
    pending_fallthrough_narrowing_ctx := [];
    pending_fallthrough_locals := [];
    pending_fallthrough_slice_endpoints := [];
    let rec go = function
      | [] -> ()
      | s :: rest ->
          before_stmt s;
          enclosing_future_writes := Ast.written_names rest;
          enclosing_future_slice_rebinds := slice_rebind_names rest;
          if !unsafe_lint_active then begin
            let before_use = !unsafe_use_marker in
            gen_stmt s;
            (* GitHub issue #328: OR in type_inf.ml's own per-statement
               determination for the type-checker-only categories -- see
               the Unsafe-expr case above for the full rationale. *)
            if !unsafe_use_marker = before_use
               && not (Hashtbl.mem Type_inf.type_checker_consumed_unsafe_at s.loc) then
              record_unnecessary_unsafe s.loc
                "statement inside unsafe { } did not need it: nothing in \
                 it actually elided a check or asserted an otherwise-\
                 illegal construct -- consider moving it outside the scope"
          end else
            gen_stmt s;
          go rest
    in
    go stmts;
    List.iter (fun (name, old_opt) ->
      match old_opt with
      | None     -> Hashtbl.remove narrowing_ctx name
      | Some old -> Hashtbl.replace narrowing_ctx name old
    ) !pending_fallthrough_narrowing_ctx;
    List.iter (fun (name, old) -> local_replace locals name old)
      !pending_fallthrough_locals;
    restore_slice_endpoint_narrowing !pending_fallthrough_slice_endpoints;
    pending_fallthrough_narrowing_ctx := saved_pending_ctx;
    pending_fallthrough_locals := saved_pending_locals;
    pending_fallthrough_slice_endpoints := saved_pending_endpoints
  in

  with_lives (fun () -> run_stmts_with_future_writes fdef.body);

  (* Ensure the exit block has a terminator *)
  if block_terminator (insertion_block builder) = None then begin
    if ret_ast = TypeVoid || is_erased_view_type ret_ast || sret then
      ignore (build_ret_void builder)
    else
      let rv = to_abi_slot ret_ast (const_int (ltype_of_ast ret_ast) 0) (return_type f_ty) in
      ignore (build_ret rv builder)
  end;

  (* Use the non-aborting checker, not Llvm_analysis.assert_valid_function:
     that variant prints a diagnostic to stderr and calls C's abort() (see
     llvm_analysis.mli) on invalid IR, which is not a catchable OCaml
     exception. That took down the entire test process with SIGABRT and no
     indication of which test case triggered it (see git history around
     2026-07 for the codegen bug this caught and the experiment that
     compared both). Raising Error here instead lets both the CLI (which
     already doesn't catch Error specially, same as every other internal
     Error in this file) and the test suite report a normal, attributable
     failure. *)
  refresh_arg_copies ();
  lower_array_holding_stores f;
  if !debug_info_enabled then begin
    let locals = ref [] in
    iter_instrs (fun i ->
      if instr_opcode i = Opcode.Alloca then locals := i :: !locals) (entry_block f);
    List.iter (fun ptr ->
      if not (address_stays ptr) then
        List.iter delete_instruction
          (List.filter is_lifetime_mark (fold_left_uses (fun l u -> user u :: l) [] ptr)))
      !locals
  end;
  if not (Llvm_analysis.verify_function f) then begin
    (* verify_function answers yes/no and nothing else, which leaves the
       reader to spot the defect in a dumped function by eye. verify_module
       returns the verifier's own report, so ask it too and print WHY. It
       covers the whole module rather than this function, which is a
       feature here: the reason is often a reference to something declared
       elsewhere in it. *)
    let why = match Llvm_analysis.verify_module !the_module with
      | Some reason -> reason
      | None ->
          "(the module as a whole verifies; only this function does not)"
    in
    raise (Error (Printf.sprintf
      "internal compiler error: invalid LLVM IR generated for function \
       '%s'\n%s\n-- verifier report --\n%s"
      fdef.name (string_of_llvalue f) why))
  end;
  f

(* -- Top-level codegen --------------------------------------------------- *)

(* Bit width to mask a compile-time integer cast against, mirroring what
   ltype_of_ast would give that AST type -- kept separate from ltype_of_ast
   itself since eval_const_int stays entirely in OCaml int space (see its
   comment below for why). *)
let rec int_bits_of_ast (ty : Ast.type_expr) =
  match ty with
  | TypeI8  | TypeU8   -> 8
  | TypeI16 | TypeU16  -> 16
  | TypeI32 | TypeU32  -> 32
  | TypeI64 | TypeU64  -> 64
  | TypeIsize          -> usize_bitwidth ()
  | TypeUsize          -> usize_bitwidth ()
  | TypeBool           -> 1
  | TypeRefined (_, _, base, _) -> int_bits_of_ast base
    (* Refined constants use their selected/inferred base width. Source
       annotations select it with `{lo..<hi as base}`; propagated
       refinements preserve the operand's primitive integer base. *)
  | _                  -> 64  (* not reached: eval_const only calls this for the cases above *)

(* The value a register of type [ty] holds after [n] is put into it, as 64
   bits: zero-extended from an unsigned type and sign-extended from a signed
   one (GitHub issue #2043), because the next layer reads all 64 bits. *)
let wrap_to_ast_ty ty (n : Int64.t) : Int64.t =
  match ty with
  | Ast.TypePtr _ | Ast.TypeAlignedPtr _ -> n
  | _ ->
      let unused = 64 - int_bits_of_ast ty in
      if unused <= 0 then n
      else
        let top = Int64.shift_left n unused in
        if ty = Ast.TypeBool || is_unsigned ty
        then Int64.shift_right_logical top unused
        else Int64.shift_right top unused

(* The type a constant expression names for itself; None for literals only,
   which are evaluated as signed 64-bit numbers. *)
let rec const_expr_ty (e : Ast.expr) =
  match e.desc with
  | Cast (ty, _) -> Some ty
  | Unsafe inner -> const_expr_ty inner
  | Var name -> Option.map fst (Hashtbl.find_opt global_const_defs name)
  | SizeOf _ | AlignOf _ | OffsetOf _ -> Some Ast.TypeUsize
  | Index ({ desc = Var name; _ }, _) ->
      (match Hashtbl.find_opt global_const_defs name with
       | Some (Ast.TypeArray (ty, _), _) -> Some ty
       | _ -> None)
  | BinOp ((Shl | Shr), a, _) -> const_expr_ty a
  | BinOp ((Add | Sub | Mul | Div | Mod | Band | Bor | Bxor), a, b) ->
      (match const_expr_ty a with
       | Some ty -> Some ty
       | None -> const_expr_ty b)
  | _ -> None

let static_query_ltype in_static_assert loc ty =
  (* Follow the actual layout traversal only for an evaluated query. *)
  ltype_of_ast_with_query_loc (if in_static_assert then Some loc else None) ty

exception Static_sizeof_decision_error of string

(* Reduce a compile-time integer/bool-valued expression (int literal, `as`
   cast chain, or a reference to an earlier immutable global constant) to
   an Int64.t -- the full 64-bit raw bit pattern, matching IntLit's own
   payload type (see CLAUDE.md's "64-bit Integer Literals" section). This
   still works entirely in Int64/OCaml space rather than emitting LLVM
   const_trunc/zext/sext at each cast layer, sidestepping a real gap: the
   LLVM 19 OCaml bindings expose const_trunc but not const_zext/const_sext,
   so a widening step has no direct constant-folding primitive to call.
   const_of_int64's own width-based wraparound already produces the
   correct final bit pattern once a value is embedded at its true
   destination width, so mid-chain it has to happen at every Cast layer:
   wrap_to_ast_ty with that layer's own target type (not the outer
   caller's), so `(300 as u8) as i32` is 44 and `((0 - 5) as i32) as i64`
   stays -5. *)
let rec eval_const_int ?(in_static_assert = false) ?(check_global_sizeof = false)
    (e : Ast.expr) : Int64.t =
  match e.desc with
  | IntLit n -> n
  | BoolLit b -> if b then 1L else 0L
  | EnumVariant (ename, vname) ->
      let variants = match Hashtbl.find_opt enum_variants_tbl ename with
        | Some variants -> variants
        | None -> raise (Error (Printf.sprintf "Unknown enum: %s" ename))
      in
      (match List.assoc_opt vname variants with
       | Some value -> Exact_int.pattern value
       | None -> raise (Error (Printf.sprintf "Unknown variant %s::%s" ename vname)))
  | Cast (target_ty, inner) ->
      (* GitHub issue #186: a u16be<->u16 or u32be<->u32 cast folded at
         COMPILE time (a `const`/global initializer) would need the same
         bswap the runtime Cast codegen above performs, but this function
         has no type environment to tell a wire-order source/target apart
         from an ordinary same-width one -- deliberately left unsupported
         (silently wrong is worse than a clear error) rather than guessed
         at. Not needed for this session's prototype scope; runtime casts
         (the Cast case in gen_expr) are unaffected. *)
      let v = eval_const_int ~in_static_assert ~check_global_sizeof inner in
      wrap_to_ast_ty target_ty v
  | BinOp (Sub, { desc = IntLit 0L; _ }, inner) ->
      (* Unary minus is desugared to this exact shape in the parser (see
         parser.mly's MINUS rule) -- recognized here so a plain negative
         global constant like `let X: i32 = -5;` folds, without taking on
         general compile-time arithmetic folding beyond this one shape. *)
      let v = Int64.neg (eval_const_int ~in_static_assert ~check_global_sizeof inner) in
      (match const_expr_ty inner with
       | Some ty -> wrap_to_ast_ty ty v
       | None -> v)
  | Var name ->
      (match Hashtbl.find_opt global_const_defs name with
       | Some (_, ge) -> eval_const_int ~in_static_assert ~check_global_sizeof ge
       | None -> raise (Error (Printf.sprintf
           "'%s' is not a compile-time integer constant (must be an immutable \
            global with a constant initializer, declared earlier in the source)"
           name)))
  | SizeOf ty ->
      let elem_llty = static_query_ltype in_static_assert e.loc ty in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "sizeof: target data layout not initialized")
      in
      let size = Llvm_target.DataLayout.abi_size elem_llty dl in
      check_deferred_size e size;
      if in_static_assert then
        check_sizeof_decision e ~actual:(Some size)
          ~describe:(fun () -> Printf.sprintf "static_assert evaluated layout %Ld" size)
          ~reject:(fun message -> raise (Static_sizeof_decision_error message))
      else if check_global_sizeof then
        (* A global initializer's cast or negation folds the layout value
           here, before any narrowing mask (issue #1249): compare the
           decision with that pre-conversion layout value. *)
        check_sizeof_decision e ~actual:(Some size)
          ~describe:(fun () ->
            Printf.sprintf "global initializer evaluated layout %Ld before conversion" size)
          ~reject:(fun message -> raise (Error message));
      size
  | ContainsStableOwner ty ->
      (* Same registry as the expression case; this is the path a
         static_assert folds through (issue #369). *)
      if Type_inf.type_contains_stable_owner ty then 1L else 0L
  | AlignOf ty ->
      let elem_llty = static_query_ltype in_static_assert e.loc ty in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "alignof: target data layout not initialized")
      in
      (* Same effective-vs-natural distinction as the expression case
         above (issue #362); static_assert must see the same number. *)
      let al = effective_align dl ty elem_llty in
      check_deferred_align e al;
      Int64.of_int al
  | OffsetOf (ty, field) ->
      let (name, llty) = match ty with
        | TypeNamed name -> (name, ltype_of_ast ty)
        | _ -> raise (Error "offsetof requires a named struct type")
      in
      let (field_index, _) = field_info name field in
      let dl = match !target_data with
        | Some dl -> dl
        | None -> raise (Error "offsetof: target data layout not initialized")
      in
      let offset = Llvm_target.DataLayout.offset_of_element llty field_index dl in
      check_deferred_offset e offset;
      (* Same two evaluated paths as SizeOf above (issue #1545). *)
      if in_static_assert then
        check_offsetof_decision e ~actual:(Some offset)
          ~describe:(fun () -> Printf.sprintf "static_assert evaluated layout %Ld" offset)
          ~reject:(fun message -> raise (Static_sizeof_decision_error message))
      else if check_global_sizeof then
        check_offsetof_decision e ~actual:(Some offset)
          ~describe:(fun () ->
            Printf.sprintf "global initializer evaluated layout %Ld before conversion" offset)
          ~reject:(fun message -> raise (Error message));
      offset
  | _ -> raise (Error "global initializer: unsupported constant expression")

(* GitHub issue #344: the constant folder behind `static_assert`. Layered
   ON TOP of eval_const_int rather than merged into it: eval_const_int's
   own job is global-initializer folding, where refusing anything beyond a
   literal/cast/sizeof chain is deliberate (see its comment), whereas an
   assertion is written specifically to RELATE two such constants
   ("sizeof(Slot(T)) fits in a chunk", "N == SLOTS_PER_CHUNK * MAX_CHUNKS")
   and is useless without arithmetic and comparison. Any leaf it does not
   recognize falls through to eval_const_int, so both stay in sync on
   sizeof/offsetof/const-global/enum handling by construction.

   Comparisons are signed (Int64.compare). Every value these assertions
   compare is a size, an offset or a small count, so the distinction cannot
   arise without an expression that already overflowed into the sign bit --
   at which point a wrong answer from the assert is the least of it. *)
let rec eval_static_int (e : Ast.expr) : Int64.t =
  let bool_of i = if i then 1L else 0L in
  match e.desc with
  | Unsafe inner -> eval_static_int inner
  | Index ({ desc = Var name; _ }, index) ->
      let elements = match Hashtbl.find_opt global_literal_array_initializers name with
        | Some elements -> elements
        | None -> raise (Error (Printf.sprintf
            "global array '%s' does not have a literal-list initializer" name)) in
      let index = eval_const_int ~in_static_assert:true index in
      if Int64.compare index 0L < 0 ||
         Int64.compare index (Int64.of_int (List.length elements)) >= 0 then
        raise (Error (Printf.sprintf
          "global array '%s' static index %Ld is out of bounds for length %d"
          name index (List.length elements)));
      (match (List.nth elements (Int64.to_int index)).desc with
       | IntLit value -> value
       | _ -> assert false)
  | BinOp (Sub, { desc = IntLit 0L; _ }, _) ->
      (* Unary minus: eval_const_int recognizes this exact shape already. *)
      eval_const_int ~in_static_assert:true e
  | BinOp (And, a, b) ->
      if eval_static_int a = 0L then 0L
      else if eval_static_int b = 0L then 0L else 1L
  | BinOp (Or, a, b) ->
      if eval_static_int a <> 0L then 1L
      else if eval_static_int b <> 0L then 1L else 0L
  | BinOp (op, a, b) ->
      let x = eval_static_int a in
      let y = eval_static_int b in
      let nonzero what =
        if y = 0L then
          raise (Error (Printf.sprintf "static_assert: %s by zero" what)) in
      (match op with
       | Add  -> Int64.add x y
       | Sub  -> Int64.sub x y
       | Mul  -> Int64.mul x y
       | Div  -> nonzero "division"; Int64.div x y
       | Mod  -> nonzero "remainder"; Int64.rem x y
       | Lt   -> bool_of (Int64.compare x y < 0)
       | Gt   -> bool_of (Int64.compare x y > 0)
       | Le   -> bool_of (Int64.compare x y <= 0)
       | Ge   -> bool_of (Int64.compare x y >= 0)
       | Eq   -> bool_of (x = y)
       | Ne   -> bool_of (x <> y)
       | And | Or -> assert false
       | Band -> Int64.logand x y
       | Bor  -> Int64.logor x y
       | Bxor -> Int64.logxor x y
       | Shl  -> Int64.shift_left x (Int64.to_int y)
       | Shr  ->
           (* GitHub issue #2043: as at run time, only an unsigned operand
              takes zeros in from the top. *)
           let unsigned = match const_expr_ty a with
             | Some ty -> is_unsigned ty
             | None -> false in
           (if unsigned then Int64.shift_right_logical else Int64.shift_right)
             x (Int64.to_int y))
  | _ -> eval_const_int ~in_static_assert:true e

(* Every static_assert in one function body, including nested blocks. The
   condition has already been type-checked as a bool by type_inf.ml; what
   is settled here is whether it is a compile-time CONSTANT (it must be --
   an assertion that could only be decided at runtime is itself the error)
   and whether it holds. *)
(* GitHub issue #453: failures are COLLECTED, not raised at the first one.
   The point of an assertion on a whole-kernel invariant is that changing
   the invariant produces a worklist -- every site that has to be reviewed,
   in one build. Raising at the first turns a nine-site review into nine
   edit-rebuild cycles, and the ninth is found only after the first eight
   are fixed. Type errors in this compiler already batch this way
   (MultiTypeError); this is the same courtesy one pass later. *)
let static_assert_failures : string list ref = ref []

let rec check_static_asserts_stmts (stmts : Ast.stmt list) : unit =
  List.iter (fun (s : Ast.stmt) ->
    let arms_of arms =
      List.iter (function
        | Ast.ArmVariant (_, _, _, b) | Ast.ArmWild b | Ast.ArmMiss b | Ast.ArmIntLit (_, b)
        | Ast.ArmByteSliceLit (_, b) ->
            check_static_asserts_stmts b) arms
    in
    match s.desc with
    | Ast.StaticAssert (cond, message) ->
        let where =
          Printf.sprintf "%s:%d" (Ast.source_file_of_loc s.loc)
            s.loc.Lexing.pos_lnum in
        let value =
          try eval_static_int cond with
          | Static_sizeof_decision_error msg -> raise (Error msg)
          | Error msg ->
              raise (Error (Printf.sprintf
                "%s: static_assert condition is not a compile-time constant \
                 (%s)" where msg))
        in
        if value = 0L then
          static_assert_failures := !static_assert_failures @
            [(match message with
              | Some m -> Printf.sprintf "%s: static assertion failed: %s" where m
              | None   -> Printf.sprintf "%s: static assertion failed" where)]
    | Ast.Block b | Ast.UnsafeBlock b -> check_static_asserts_stmts b
    | Ast.If (_, t, e) ->
        check_static_asserts_stmts t; check_static_asserts_stmts e
    | Ast.While (_, b) | Ast.For (_, _, _, _, b) | Ast.ForEach (_, _, b) ->
        check_static_asserts_stmts b
    | Ast.Match (_, arms) | Ast.LetMatch (_, _, _, _, arms) -> arms_of arms
    | Ast.Let _ | Ast.LetTuple _ | Ast.Return _ | Ast.Expr _ | Ast.Yield _
    | Ast.Break | Ast.Continue -> ()
  ) stmts

let attach_global_debug name ast_ty decl_loc gvar =
  if !debug_info_enabled then
    let dib = match !dibuilder_opt with Some d -> d | None -> assert false in
    let cu  = match !di_compile_unit with Some c -> c | None -> assert false in
    let file = di_file_for dib (source_file_of_loc decl_loc) in
    let line = decl_loc.Lexing.pos_lnum in
    let ty = ditype_of_ast dib file ast_ty in
    let align_bits =
      match alignment gvar with
      | 0 -> snd (di_size_align_bits (ltype_of_ast ast_ty))
      | n -> n * 8
    in
    let gve =
      Llvm_debuginfo.dibuild_create_global_variable_expression dib
        ~scope:cu ~name ~linkage:name ~file ~line ~ty
        ~is_local_to_unit:false
        ~expr:(Llvm_debuginfo.dibuild_expression dib [||])
        ~decl:(Llvm_debuginfo.llmetadata_null ())
        ~align_in_bits:align_bits
    in
    ignore gve

(* GitHub issue #131: a fixed DMA record's owner slot is created full. Its
   value is Place::Full(Cpu(token)); a token is a zero pointer and Cpu is
   the authority's first case, so the place's tag -- Full's index, read from
   Place's definition -- is the only nonzero member. *)
let dma_slot_initializer record llty =
  let slot = Dma_fixed_registry.slot_type record in
  let fields = match Hashtbl.find_opt struct_fields slot with
    | Some fs -> fs
    | None -> raise (Error (Printf.sprintf "unknown struct '%s'" slot)) in
  let value_index = match List.find_index (fun (f, _) -> f = "value") fields with
    | Some i -> i
    | None -> raise (Error "BUG: DMA owner slot has no value field") in
  let member = match Hashtbl.find_opt struct_llvm_field_index slot with
    | Some map when value_index < Array.length map -> map.(value_index)
    | _ -> value_index in
  let members = Array.map const_null (struct_element_types llty) in
  let place_ty = members.(member) |> type_of in
  let place = Array.map const_null (struct_element_types place_ty) in
  let full_tag = match Generic_variant.place_def with
    | GenericVariantDef (_, _, _, cases, _, _) ->
        (match List.find_index (fun (c, _) -> c = "Full") cases with
         | Some i -> i
         | None -> raise (Error "BUG: Place has no Full case"))
    | _ -> raise (Error "BUG: Place is not a generic variant") in
  place.(0) <- const_int (i32_type context) full_tag;
  members.(member) <- const_struct context place;
  const_named_struct llty members

let gen_global ?prog_types name ty_opt expr_opt align_opt is_mutable decl_loc =
  let ast_ty = match prog_types with
    | None -> (match ty_opt with Some t -> t | None -> TypeI32)
    | Some (pt : Types.program_types) ->
        match Types.StringMap.find_opt name pt.Types.globals with
        | Some t -> t
        | None   -> (match ty_opt with Some t -> t | None -> TypeI32)
  in
  let llty = ltype_of_ast ast_ty in
  (* Recursively evaluate a compile-time constant expression. *)
  let rec eval_const (ft : Ast.type_expr) (e : Ast.expr) : llvalue =
    match e.desc, ft with
    (* `unsafe { ... }` has already done its job by the time codegen runs
       (type_inf.ml's unsafe_depth gate is a checker-only concept with no
       runtime representation) -- a global initializer wrapped in it, e.g.
       `let gicd_ctlr: *io u32 = unsafe { 0x107FFF9000 as *io u32 };`
       (GitHub issue #316), must still fold to the SAME constant its inner
       expression would fold to on its own; strip the wrapper and recurse
       rather than leaving it unhandled (which previously reached the
       catch-all `Error "unsupported constant expression"` below). *)
    | Unsafe inner, _ -> eval_const ft inner
    | IntLit i, TypePtr _ ->
        const_inttoptr (const_of_int64 (usize_lltype ()) i true) (pointer_type context)
    | IntLit i, TypeU16Be ->
        (* Mirror gen_expr's IntLit case (GitHub issue #186): a global
           `const X: u16be = 0x0806;` is written the conventional way and
           must be byte-swapped at compile time, same as any other u16be
           literal -- this is the compile-time constant evaluator used for
           top-level global initializers, a separate code path from
           gen_expr's, and it was missing this case entirely (found via
           kernel/net/tcp.tkb's `eth_hdr.ethertype = ETHERTYPE_IPV4;`,
           which loads the global directly rather than going through
           BinOp's intlit_opt/Const_env shortcut). *)
        let n = Int64.to_int (Int64.logand i 0xFFFFL) in
        let swapped = ((n land 0xFF) lsl 8) lor ((n lsr 8) land 0xFF) in
        const_of_int64 (i16_type context) (Int64.of_int swapped) true
    | IntLit i, TypeU32Be ->
        let n = Int64.logand i 0xFFFFFFFFL in
        let b0 = Int64.logand n 0xFFL in
        let b1 = Int64.logand (Int64.shift_right_logical n 8) 0xFFL in
        let b2 = Int64.logand (Int64.shift_right_logical n 16) 0xFFL in
        let b3 = Int64.logand (Int64.shift_right_logical n 24) 0xFFL in
        let swapped = Int64.logor (Int64.shift_left b0 24)
          (Int64.logor (Int64.shift_left b1 16)
             (Int64.logor (Int64.shift_left b2 8) b3)) in
        const_of_int64 (i32_type context) swapped true
    | IntLit i, _ ->
        const_of_int64 (ltype_of_ast ft) i true
    | BoolLit b, TypeBool ->
        (* Same i1 constant gen_expr's own BoolLit case builds (see that
           case above) -- gen_global's compile-time constant folding never
           exercised a bare `true`/`false` global initializer before
           (every prior affine-token-style global was an integer/pointer),
           so this arm was simply missing rather than deliberately
           unsupported. Found while adding examples/common/fat12.tkb's
           `let mut ff_is_open: bool = false;`. *)
        const_int (ltype_of_ast ft) (if b then 1 else 0)
    | EnumVariant (ename, _), TypeNamed target_name when ename = target_name ->
        let underlying = match Hashtbl.find_opt enum_underlying ename with
          | Some underlying -> underlying
          | None -> raise (Error (Printf.sprintf "Unknown enum: %s" ename))
        in
        const_of_int64 (ltype_of_ast underlying) (eval_const_int e) false
    | StructLit exprs, TypeNamed sname ->
        let llty = match Hashtbl.find_opt struct_lltypes sname with
          | Some t -> t | None -> raise (Error (Printf.sprintf "unknown struct '%s'" sname))
        in
        let fields = match Hashtbl.find_opt struct_fields sname with
          | Some fs -> fs | None -> raise (Error (Printf.sprintf "unknown struct '%s'" sname))
        in
        (* Issue #362: the LLVM type may carry alignment padding members
           the source never mentions, so build the whole member array and
           zero the padding rather than assuming a 1:1 correspondence. *)
        let members = Array.map (fun t -> const_null t) (struct_element_types llty) in
        List.iteri (fun i ((_, ft), e) ->
          let member = match Hashtbl.find_opt struct_llvm_field_index sname with
            | Some map when i < Array.length map -> map.(i)
            | _ -> i
          in
          if member < Array.length members then
            members.(member) <- eval_const ft e
        ) (List.combine fields exprs);
        const_named_struct llty members
    | StructLit exprs, TypeArray (elem_ty, _) ->
        let lelem = ltype_of_ast elem_ty in
        const_array lelem (Array.of_list (List.map (eval_const elem_ty) exprs))
    | SizeOf ty, _ ->
        let size = eval_const_int { Ast.desc = SizeOf ty; loc = Lexing.dummy_pos } in
        (* The evaluation above has no source position; claim the layout
           value for this occurrence before any conversion (issue #1564). *)
        check_deferred_size e size;
        let value = const_of_int64 (ltype_of_ast ft) size true in
        (* Check the scalar installed for this original occurrence, whether
           it is the whole initializer or a field/element of an aggregate
           (issue #1249). Casts and negation fold through eval_const_int,
           which checks the layout value before conversion. *)
        (match canon_ty ft with
         | TypeUsize ->
             check_sizeof_decision e ~actual:(int64_of_const value)
               ~describe:(fun () -> "emitted global initializer " ^ string_of_llvalue value)
               ~reject:(fun message -> raise (Error message))
         | _ -> ());
        value
    | OffsetOf (ty, field), _ ->
        let offset = eval_const_int { Ast.desc = OffsetOf (ty, field); loc = Lexing.dummy_pos } in
        check_deferred_offset e offset;
        let value = const_of_int64 (ltype_of_ast ft) offset false in
        (* As for SizeOf above (issue #1545): check the installed scalar
           against the decision for this original occurrence. *)
        (match canon_ty ft with
         | TypeUsize ->
             check_offsetof_decision e ~actual:(int64_of_const value)
               ~describe:(fun () -> "emitted global initializer " ^ string_of_llvalue value)
               ~reject:(fun message -> raise (Error message))
         | _ -> ());
        value
    | (AlignOf _ | ContainsStableOwner _), _ ->
        (* The evaluator of static_assert and of `as` chains, on this
           occurrence itself (GitHub issue #2990). *)
        const_of_int64 (ltype_of_ast ft) (eval_const_int e) false
    | Cast (_, _), TypePtr _ ->
        const_inttoptr (const_of_int64 (usize_lltype ())
          (eval_const_int ~check_global_sizeof:true e) true) (pointer_type context)
    | (Cast (_, _) | BinOp (Sub, { desc = IntLit 0L; _ }, _)),
      (TypeI8|TypeU8|TypeI16|TypeU16|TypeI32|TypeU32
      |TypeI64|TypeU64|TypeIsize|TypeUsize|TypeBool|TypeRefined _) ->
        (* Cast chains fold via eval_const_int (see its comment for why an
           `as` cast needs its own evaluator); a bare unary minus (desugared
           to BinOp(Sub, IntLit 0L, _) in the parser) reuses the same
           evaluator's matching case rather than duplicating the negation
           here. *)
        const_of_int64 (ltype_of_ast ft) (eval_const_int ~check_global_sizeof:true e) true
    | Call (name, args), _ when Initializer_function.mem name ->
        eval_const ft (Option.get (Initializer_function.value name args))
    | Var name, _ ->
        (match Hashtbl.find_opt global_const_defs name with
         | Some (_, ge) -> eval_const ft ge
         (* GitHub issue #2272: a function's name. No local is in scope. *)
         | None when not (Hashtbl.mem global_vars name) && Hashtbl.mem functions name ->
             snd (function_value name)
         | None -> raise (Error (Const_env.not_constant name)))
    | EmbedFile path, TypeArray (TypeU8, n) ->
        (* GitHub issue #230: re-reads the same file type_inf.ml's global-
           initializer pass already read once to determine `n` (this
           module cannot share that read -- type_inf.ml has no LLVM
           dependency, and this is the only place that needs the actual
           bytes, not just the length). `const_string` gives exactly an
           `[N x i8]` array (NOT null-terminated, unlike its name might
           suggest -- see its own doc comment), matching TypeArray(TypeU8,
           n) exactly with no padding/terminator to account for. A length
           mismatch here means the file changed on disk between the two
           reads (or a real internal bug); either way this cannot silently
           produce a wrong-sized global. *)
        let bytes =
          let ic = open_in_bin path in
          let len = in_channel_length ic in
          let s = really_input_string ic len in
          close_in ic;
          s
        in
        if String.length bytes <> n then
          raise (Error (Printf.sprintf
            "embed_file(\"%s\"): file size changed between type-checking \
             (%d bytes) and codegen (%d bytes)" path n (String.length bytes)));
        const_string context bytes
    (* GitHub issue #1414: src_loc() is a constant, so a global may hold
       one; type_inf checked that it packs. *)
    | Call ("src_loc", []), TypeSrcLoc ->
        (match Src_loc.pack e.loc with
         | Some bits -> const_of_int64 (i32_type context) bits false
         | None -> raise (Error "BUG: src_loc() reached codegen unpackable"))
    | _ -> raise (Error "global initializer: unsupported constant expression")
  in
  let init = match expr_opt with
    | Some e ->
        eval_const ast_ty e
    | None ->
        (match Dma_fixed_registry.record_of_slot_global name with
         | Some record -> dma_slot_initializer record llty
         | None -> undef llty)  (* no initializer -> LLVM undef; startup.S zeroes BSS *)
  in
  (match is_mutable, ast_ty, expr_opt with
   | false, TypeArray (_, _), Some { desc = StructLit elements; _ }
     when List.for_all (fun (element : Ast.expr) ->
       match element.desc with IntLit _ -> true | _ -> false) elements ->
       Hashtbl.replace global_literal_array_initializers name elements
   | _ -> ());
  if (not is_mutable) then
    (match expr_opt with
     | Some e -> Hashtbl.add global_const_defs name (ast_ty, e)
     | None -> ());
  let gvar = define_global name init !the_module in
  let eff_align = match align_opt with
    | Some _ -> align_opt
    | None   -> storage_align ast_ty
  in
  (match eff_align with Some n -> set_alignment n gvar | None -> ());
  if not is_mutable then set_global_constant true gvar;
  attach_global_debug name ast_ty decl_loc gvar;
  Hashtbl.add global_vars name (ast_ty, gvar)

(* Names that LLVM calls without a call in the program: the memory functions
   that a copy or a clear can become, and the functions of the compiler's
   own library, whose names all start with two underscores (__udivdi3 is a
   64-bit division on riscv32). A definition of that name would receive
   these calls, whatever its body does (GitHub issue #2343). `memcmp` is not
   one of them: mark_no_c_library stops LLVM from making calls of it. *)
let llvm_calls_by_name name =
  String.starts_with ~prefix:"__" name
  || List.mem name ["memcpy"; "memmove"; "memset"]

(* An extern declaration and an --external-entry function keep such a name:
   both say that the symbol is an interface to code outside Takibi. *)
let refuse_llvm_callee_names prog =
  let refuse loc what name hint =
    (* The compiler's own source has the names it needs (__region_claim). *)
    if llvm_calls_by_name name
       && not (String.starts_with ~prefix:"<" (Ast.source_file_of_loc loc)) then
      raise (Types.TypeError (loc, Printf.sprintf
        "%s cannot be named '%s': LLVM emits calls of that name by itself, \
         and they would run this definition; use another name%s"
        what name hint)) in
  List.iter (function
    | FuncDef f when not (Hashtbl.mem external_entry_names f.name) ->
        refuse f.def_loc "a function" f.name (Printf.sprintf
          ", or pass --external-entry %s if the function does what C \
           specifies for it" f.name)
    | LetDef (name, _, _, _, _, _, loc) | ConstDef (name, _, _, loc) ->
        refuse loc "a global" name ""
    | ExceptionEntryDef (name, _, loc) | ExceptionRestoreDef (name, _, loc) ->
        refuse loc "an exception entry" name ""
    | _ -> ()) prog

(* GitHub issue #2343: LLVM knows a C library function by its name and
   prototype, and replaces a call of it by what C says it does. No function
   here is one, also not an extern one.
   - `nobuiltin` on the callee keeps every call of it, including an indirect
     call that LLVM makes direct later. It is set only for the names LLVM
     knows (LLVM itself answers that): on every function it changes other
     optimizations too, and bounds checks that LLVM had proven away came
     back in the kernel.
   - "no-builtins" on the caller, as clang -ffreestanding sets it, stops
     LLVM from making a call of such a function itself, for example a memcmp
     from a chain of compares. It changes no code that has none. *)
let mark_no_c_library () =
  let triple = target_triple !the_module in
  iter_functions (fun fn ->
    let name = value_name fn in
    if not (starts_with name "llvm.") then begin
      add_function_attr fn (create_string_attr context "no-builtins" "")
        AttrIndex.Function;
      if Llvm_ext.is_c_library_name ~triple name then
        add_function_attr fn (create_enum_attr context "nobuiltin" 0L)
          AttrIndex.Function
    end) !the_module

let declare_func ?prog_types fdef =
  let key = function_key prog_types fdef in
  if not (Hashtbl.mem functions key) then begin
    let res name ty_opt = resolve_local_ast prog_types key name ty_opt in
    let param_ast = List.map (fun (n, annotation) ->
      let resolved = res n annotation in
      match annotation with
      | Some (TypeBorrowMut _) -> TypeBorrowMut resolved
      | _ -> resolved
    ) fdef.params in
    (* GitHub issue #897: an external entry keeps the aggregate convention
       its assembly or debugger caller expects. *)
    let entry = Hashtbl.mem external_entry_names key in
    let separation = match prog_types with
      | None -> None
      | Some types -> Types.StringMap.find_opt key types.Types.separation_conditions in
    let constrained = match separation with
      | None -> false
      | Some cs -> not (Init_separation_domain.Conditions.is_empty cs) in
    if entry && constrained then
      raise (Types.TypeError (fdef.def_loc, Printf.sprintf
        "--external-entry '%s' would erase inferred separation: %s; export a checked wrapper that discharges the condition"
        key (Init_separation_domain.show
          (Init_separation_domain.Conditions.min_elt (Option.get separation)))));

    let param_lls = param_ast
      |> List.filter (fun t -> not (is_erased_view_type t))
      |> List.map (fun t -> match t with
           | TypeBorrowMut _ -> ltype_of_ast t
           | _ when entry -> ltype_of_ast t
           | _ -> abi_param_lltype_of_ast t)
      |> Array.of_list in
    let ret_ast   = resolve_ret_ast prog_types key fdef.ret_type in
    let ft = if entry then function_type (ltype_of_ret_ast ret_ast) param_lls
      else takibi_function_type ret_ast param_lls in
    let f         = declare_function key ft !the_module in
    if constrained then set_linkage Linkage.Internal f;
    if Option.fold ~none:false ~some:(List.mem "noreturn") fdef.effects then begin
      Hashtbl.replace noreturn_functions key ();
      add_function_attr f (create_enum_attr context "noreturn" 0L) AttrIndex.Function
    end;
    if fn_type_has_sret ft ret_ast then begin
      add_function_attr f (sret_attr ret_ast) (AttrIndex.Param 0);
      add_function_attr f (create_enum_attr context "noalias" 0L) (AttrIndex.Param 0)
    end;
    (* A region built-in is emitted for every element type a program names,
       whole: pool, table and pin operations alike. Internal linkage lets
       LLVM drop the ones the program never calls (#744: two new element
       types brought about 15 KB of unused code). Nothing outside the
       module calls a built-in. *)
    if Ast.source_file_of_loc fdef.def_loc = Ast.builtin_region_file then
      set_linkage Linkage.Internal f;
    (* GitHub issue #786, the generated-code rule (SPEC.md): protocol code is
       derived, so nothing outside the module names it either. *)
    if Ast.is_protocol_file (Ast.source_file_of_loc fdef.def_loc) then
      set_linkage Linkage.Internal f;
    if fdef.is_inline && (not !debug_info_enabled
                          || Extern_call.is_wrapper !extern_names fdef) then
      add_function_attr f (create_enum_attr context "alwaysinline" 0L) AttrIndex.Function;
    if fdef.is_noinline then
      add_function_attr f (create_enum_attr context "noinline" 0L) AttrIndex.Function;
    Hashtbl.add functions key (ft, f);
    Hashtbl.add func_ret_ast_types key ret_ast;
    Hashtbl.add func_param_ast_types key param_ast
  end

(* GitHub issue #227 item 2: emits the target's raw hardware exception
   vector table from a `vector_table { N => target; ... }` declaration
   already fully validated by type_inf.ml (slot range, uniqueness,
   exhaustiveness, and that every target name resolves to a real function or
   `extern symbol` -- this function trusts all of that and does not
   re-check it). AArch64-only for now (type_inf.ml's Target_info check
   already rejects any other target before codegen ever reaches this
   function -- the runtime check here is just defense in depth, matching
   this codebase's usual "assert, don't trust, but do not duplicate the
   real check" pattern for target-gated codegen).

   Genuinely raw, standalone assembly, not a "function body": the table is
   16 fixed-size (128-byte, per AArch64's VBAR_ELn architecture requirement,
   not an LLVM concept -- see Target_info.vector_table_contract's comment)
   slots at a 2KB-aligned base, each just a `b <target>` branch (plus a
   `mov x0, #slot` first when the target is SHARED across more than one
   slot, so it can identify which one fired -- el1_exception_evidence is
   exactly this case; a target used by only one slot must not have any
   register touched before its own frame save, the same real bug a
   uniform "always set x0" version of this function would have reintroduced
   -- see HISTORY.md's issue #227 item 3 entry for the real regression this
   mirrors). Emitted via `set_module_inline_asm` -- a REPLACE, not an
   append, so this must be the only module-level inline-asm producer in
   this file (true today; type_inf.ml also rejects a second `vector_table`
   declaration in the same program, so this only ever runs once per
   compile). *)
let gen_vector_table entries =
  (* target-refusal: backed by Target_info.vector_table_contract, which
     type_inf.ml rejects as Unsupported (#227). *)
  let triple = target_triple !the_module in
  if not (starts_with triple "aarch64") then
    raise (Error
      "BUG: vector_table codegen reached for a non-AArch64 target -- \
       type_inf.ml's Target_info check should have already rejected this");
  let sorted = List.sort (fun (a, _) (b, _) -> compare (a : int) b) entries in
  let uses = Hashtbl.create 8 in
  List.iter (fun (_, target) ->
    let n = match Hashtbl.find_opt uses target with Some n -> n | None -> 0 in
    Hashtbl.replace uses target (n + 1)
  ) entries;
  Buffer.add_string raw_asm_buf
    "\t.section .text.vectors, \"ax\"\n\t.align 11\n\t.global el1_vectors\nel1_vectors:\n";
  List.iter (fun (slot, target) ->
    if Hashtbl.find uses target > 1 then
      Buffer.add_string raw_asm_buf (Printf.sprintf "\tmov\tx0, #%d\n" slot);
    Buffer.add_string raw_asm_buf (Printf.sprintf "\tb\t%s\n\t.align 7\n" target)
  ) sorted;
  Buffer.add_string raw_asm_buf "\t.section .text, \"ax\"\n"

(* GitHub issue #227 item 1 (prototype slice): generates the raw
   save-frame/[before]/dispatch/restore-frame/eret sequence for one
   exception vector's entry point, from a `struct packed` frame declaration
   (type_inf.ml has already validated: frame is a packed struct with
   EXACTLY the closed AArch64 register-name field set, one of each,
   correctly typed; dispatch/before name real functions). Field offsets
   come from the frame struct's OWN declared order (via struct_fields,
   packed/sequential -- no `stp`/`ldp` pairing is attempted, since a
   field's neighbor in that order is not guaranteed to be the adjacent
   physical register; individual str/ldr per register trades a modest
   instruction-count increase for not depending on declaration order,
   correctness over micro-optimization for what is an interrupt/fail-stop
   path, not a hot loop). x9 is used as the system-register shuffle scratch
   throughout, safe because it is always saved/restored as an ordinary GPR
   in the same pass (see the loops below) -- same technique exception_
   context.inc's hand-written macros already use. The restore sequence's
   DAIF-masking-before-ELR/SPSR shape (GitHub issue #229) is replicated
   exactly: `msr DAIFSet` first, `eret` last, nothing in between that could
   take a new exception. *)
(* Shared by gen_exception_entry and gen_exception_restore: looks up a
   validated frame struct's field list and computes each register's byte
   offset from the struct's own declared order (packed, sequential). `who`
   only words the BUG-message if type_inf.ml somehow let something bad
   through -- these are defensive asserts, not real user-facing checks. *)
let exception_frame_offsets ?(word = 8) who name frame =
  let fields = match Hashtbl.find_opt struct_fields frame with
    | Some fs -> fs
    | None -> raise (Error (Printf.sprintf
        "BUG: %s '%s' frame '%s' not found in struct_fields -- \
         type_inf.ml should have already validated this" who name frame))
  in
  let field_size = function
    | TypeUsize -> word
    | TypeArray (TypeU8, 16) -> 16
    | _ -> raise (Error (Printf.sprintf
        "BUG: %s '%s' frame '%s' has an unexpected field type -- \
         type_inf.ml should have already rejected this" who name frame))
  in
  let offsets : (string, int) Hashtbl.t = Hashtbl.create 70 in
  let fields_size = List.fold_left (fun off (fname, fty) ->
    Hashtbl.add offsets fname off;
    off + field_size fty
  ) 0 fields in
  (* AArch64 requires SP to remain 16-byte aligned at every public call
     boundary. The packed register struct may end after one 8-byte system
     register, so reserve anonymous tail padding in the stack frame without
     making padding part of the language-visible register set. *)
  let total = ((fields_size + 15) / 16) * 16 in
  ((fun r -> Hashtbl.find offsets r), total)

(* Public layout query for generated debugger/assembly consumers. Unlike the
   exception-frame helper above this accepts every already type-checked struct
   and delegates both field offsets and total size to LLVM's target data
   layout, so a second tool never has to reimplement Takibi's padding rules. *)
let struct_layout name =
  let fields = match Hashtbl.find_opt struct_fields name with
    | Some fs -> fs
    | None -> raise (Error (Printf.sprintf "struct '%s' not found" name))
  in
  let dl = match !target_data with
    | Some dl -> dl
    | None -> raise (Error "struct_layout: target data layout not initialized")
  in
  let llty = ltype_of_ast (TypeNamed name) in
  (* Issue #362: the declared field order and the LLVM member order differ
     wherever alignment padding was emitted, so go through the same
     mapping every GEP does rather than counting declared fields. *)
  let offsets =
    List.mapi (fun index (field, _) ->
      let member = match Hashtbl.find_opt struct_llvm_field_index name with
        | Some map when index < Array.length map -> map.(index)
        | _ -> index
      in
      (field, Llvm_target.DataLayout.offset_of_element llty member dl)
    ) fields
  in
  let total = Llvm_target.DataLayout.abi_size llty dl in
  (offsets, total)

let struct_member_count name =
  match Hashtbl.find_opt struct_lltypes name with
  | Some llty -> Array.length (struct_element_types llty)
  | None -> raise (Error (Printf.sprintf "struct '%s' not found" name))

(* Machine-readable debugger metadata for source-level discriminants and the
   target layout of closed variants. DWARF already describes enum-typed
   variables, but a retained diagnostic record deliberately stores integer
   ABI fields and therefore needs the same compiler-owned names out of band.
   JSON keeps that sidecar usable from GDB Python without adding reflection
   tables or any other bytes to the target image. *)
let debug_type_metadata () =
  let dl = match !target_data with
    | Some dl -> dl
    | None -> raise (Error "debug_type_metadata: target data layout not initialized")
  in
  let quote text =
    let out = Buffer.create (String.length text + 8) in
    Buffer.add_char out '"';
    String.iter (function
      | '"' -> Buffer.add_string out "\\\""
      | '\\' -> Buffer.add_string out "\\\\"
      | '\b' -> Buffer.add_string out "\\b"
      | '\012' -> Buffer.add_string out "\\f"
      | '\n' -> Buffer.add_string out "\\n"
      | '\r' -> Buffer.add_string out "\\r"
      | '\t' -> Buffer.add_string out "\\t"
      | c when Char.code c < 0x20 ->
          Printf.bprintf out "\\u%04x" (Char.code c)
      | c -> Buffer.add_char out c) text;
    Buffer.add_char out '"';
    Buffer.contents out
  in
  let comma_list render items = String.concat "," (List.map render items) in
  let names table =
    Hashtbl.to_seq_keys table |> List.of_seq |> List.sort String.compare
  in
  let enums = names enum_underlying |> List.map (fun name ->
    let underlying = Hashtbl.find enum_underlying name in
    let llty = ltype_of_ast underlying in
    let size = Llvm_target.DataLayout.abi_size llty dl in
    let cases = Hashtbl.find enum_variants_tbl name in
    Printf.sprintf
      "{\"name\":%s,\"underlying\":%s,\"size\":%Ld,\"cases\":[%s]}"
      (quote name) (quote (ty_str underlying)) size
      (comma_list (fun (case_name, value) ->
         Printf.sprintf "{\"name\":%s,\"value\":%s}"
           (quote case_name) (Exact_int.to_string value)) cases))
  in
  let variant_return_abi name llty =
    if starts_with !configured_target_triple "aarch64"
       && shared_payload_abi name <> None then
      (* GitHub issue #897: a Takibi function returns this variant as
         { i32 tag, payload }: the tag in x0 and the active case's payload,
         zero-extended, in x1. External entries keep the aggregate form;
         the sidecar describes the convention of Takibi functions. *)
      "{\"kind\":\"tag_payload\",\"tag_register\":\"x0\",\"payload_register\":\"x1\",\"return_address_register\":\"x30\"}"
    else if starts_with !configured_target_triple "aarch64" then
      (* A variant without an array is a direct LLVM aggregate return,
         without an sret parameter. LLVM's AArch64 lowering assigns one result register
         to each scalar leaf (PageRunAllocResult is 40 bytes and returns in
         x0..x4). Only x0..x7 are available; a result that needs more scalar
         registers is returned through the incoming x8 buffer. Describe that
         LLVM type tree rather than the C ABI's size-based result rule. *)
      let rec scalar_parts base ty =
        match classify_type ty with
        | TypeKind.Struct ->
            struct_element_types ty |> Array.to_list |> List.mapi (fun i member ->
              let offset = Llvm_target.DataLayout.offset_of_element ty i dl in
              scalar_parts (Int64.add base offset) member)
            |> List.flatten
        | TypeKind.Array ->
            let element = element_type ty in
            let stride = Llvm_target.DataLayout.abi_size element dl in
            List.init (array_length ty) (fun i ->
              scalar_parts
                (Int64.add base (Int64.mul (Int64.of_int i) stride)) element)
            |> List.flatten
        | _ ->
            [(base, Llvm_target.DataLayout.abi_size ty dl)]
      in
      let leaves = scalar_parts 0L llty in
      (* GitHub issue #962: a variant holding an array is returned through
         the caller's sret slot, which AArch64 passes in x8. *)
      if List.length leaves > 8 || lltype_holds_array llty then
        "{\"kind\":\"indirect\",\"pointer_register\":\"x8\",\"return_address_register\":\"x30\"}"
      else
      let parts = leaves |> List.mapi (fun index (offset, size) ->
        Printf.sprintf
          "{\"register\":\"x%d\",\"offset\":%Ld,\"size\":%Ld}"
          index offset size)
      in
      Printf.sprintf
        "{\"kind\":\"registers\",\"return_address_register\":\"x30\",\"parts\":[%s]}"
        (String.concat "," parts)
    else
      "null"
  in
  let variants = names variant_lltypes |> List.map (fun name ->
    let llty = Hashtbl.find variant_lltypes name in
    let size = Llvm_target.DataLayout.abi_size llty dl in
    let cases = Hashtbl.find variant_cases_tbl name in
    Printf.sprintf
      "{\"name\":%s,\"size\":%Ld,\"tag_offset\":0,\"tag_size\":4,\"return_abi\":%s,\"cases\":[%s]}"
      (quote name) size (variant_return_abi name llty)
      (comma_list (fun (case_name, layout) ->
         let payload = match layout.variant_payload_field,
                             layout.variant_payload with
           | Some field, Some schema ->
               let runtime_ty = runtime_payload_type schema in
               let payload_llty = ltype_of_ast runtime_ty in
               Printf.sprintf
                 "{\"type\":%s,\"offset\":%Ld,\"size\":%Ld}"
                 (quote (ty_str runtime_ty))
                 (Llvm_target.DataLayout.offset_of_element llty field dl)
                 (Llvm_target.DataLayout.abi_size payload_llty dl)
           | _ -> "null"
         in
         Printf.sprintf "{\"name\":%s,\"tag\":%d,\"payload\":%s}"
           (quote case_name) layout.variant_tag payload) cases))
  in
  let constants =
    Hashtbl.to_seq global_const_defs |> List.of_seq
    |> List.filter_map (fun (name, (ty, expr)) ->
         match eval_static_int expr with
         | value -> Some (name, ty, value)
         | exception Error _ -> None)
    |> List.sort (fun (a, _, _) (b, _, _) -> String.compare a b)
    |> List.map (fun (name, ty, value) ->
         Printf.sprintf "{\"name\":%s,\"type\":%s,\"value\":%Ld}"
           (quote name) (quote (ty_str ty)) value)
  in
  Printf.sprintf
    "{\"format\":2,\"target\":%s,\"enums\":[%s],\"variants\":[%s],\"constants\":[%s]}\n"
    (quote !configured_target_triple) (String.concat "," enums) (String.concat "," variants)
    (String.concat "," constants)

(* One q register against its frame field. `str` and `ldr` encode an offset up
   to 255, or a multiple of 16; the frame may have any order, so another offset
   goes through x9, the scratch of both sequences (GitHub issue #2205). *)
let emit_frame_q op i offset =
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  if offset <= 255 || offset mod 16 = 0 then a "\t%s\tq%d, [sp, #%d]\n" op i offset
  else a "\tadd\tx9, sp, #%d\n\t%s\tq%d, [x9]\n" offset op i

(* Shared by gen_exception_entry and gen_exception_restore: the
   restore-frame/eret half, assuming sp already points at the frame AND
   DAIF.I is already masked (both are the caller's responsibility -- see
   each caller's own comment on why the masking has to happen at a
   different point relative to the sp switch in each case; `msr DAIFSet`
   is deliberately NOT emitted here, unlike an earlier version of this
   function, found wrong by inspecting el0_context_resume's own existing
   comment on exactly this ordering hazard while wiring gen_exception_restore
   up to it). GitHub issue #229's requirement (`eret` last, nothing in
   between that could take a new exception once masked) still applies to
   everything below. x9 is the system-register shuffle scratch throughout,
   safe because it is restored to its real value in the final GPR loop
   below, same technique exception_context.inc's own hand-written macro
   uses. *)
let emit_exception_restore off total =
  (* Local, not a parameter: Printf.ksprintf's polymorphism over the
     format string's own argument count only survives let-generalization,
     not passing the closure itself as an ordinary function argument --
     found the hard way (a real type error) when this used to take `a` as
     a parameter from the two callers below instead. *)
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\tldr\tx9, [sp, #%d]\n\tmsr\telr_el1, x9\n" (off "elr_el1");
  a "\tldr\tx9, [sp, #%d]\n\tmsr\tspsr_el1, x9\n" (off "spsr_el1");
  a "\tldr\tx9, [sp, #%d]\n\tmsr\tsp_el0, x9\n" (off "sp_el0");
  a "\tldr\tx9, [sp, #%d]\n\tmsr\ttpidr_el0, x9\n" (off "tpidr_el0");
  for i = 0 to 31 do
    emit_frame_q "ldr" i (off (Printf.sprintf "q%d" i))
  done;
  a "\tldr\tx9, [sp, #%d]\n\tmsr\tfpsr, x9\n" (off "fpsr");
  a "\tldr\tx9, [sp, #%d]\n\tmsr\tfpcr, x9\n" (off "fpcr");
  for i = 0 to 30 do
    a "\tldr\tx%d, [sp, #%d]\n" i (off (Printf.sprintf "x%d" i))
  done;
  a "\tadd\tsp, sp, #%d\n\teret\n" total

(* GitHub issue #227 item 1 (prototype slice): generates the raw
   save-frame/[before]/dispatch/restore-frame/eret sequence for one
   exception vector's entry point, from a `struct packed` frame declaration
   (type_inf.ml has already validated: frame is a packed struct with
   EXACTLY the closed AArch64 register-name field set, one of each,
   correctly typed; dispatch/before name real functions). Field offsets
   come from the frame struct's OWN declared order (via struct_fields,
   packed/sequential -- no `stp`/`ldp` pairing is attempted, since a
   field's neighbor in that order is not guaranteed to be the adjacent
   physical register; individual str/ldr per register trades a modest
   instruction-count increase for not depending on declaration order,
   correctness over micro-optimization for what is an interrupt/fail-stop
   path, not a hot loop). *)
let gen_aarch64_exception_entry name frame dispatch tail before after_switch guard dispatch_stack =
  let (off, total) = exception_frame_offsets "exception_entry" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.global %s\n%s:\n\tsub\tsp, sp, #%d\n" name name total;
  (* GitHub issue #377: a kernel stack overflow check that costs one
     branch and touches no memory.
     Every kernel stack in the image occupies the UPPER half of a
     `2 << shift`-aligned region twice its size, so bit `shift` of any
     address inside a stack is 1, and of any address below it is 0 -- with
     no per-stack base to load and compare against. Testing AFTER the frame
     subtraction above is what makes an exactly-full stack the failure
     rather than a false alarm: SP at the top of a run has the bit clear,
     and one frame down has it set.
     The register shuffle is Linux arm64's, and its point is that there is
     nowhere to spill a scratch register when the question is whether the
     stack is usable at all:
       add sp, sp, x0   -> sp' = sp + x0
       sub x0, sp, x0   -> x0' = sp' - x0 = sp        (the SP being tested)
     and on the good path the same two subtractions undo it exactly. On the
     bad path x0 is left holding the offending SP, which is the handler's
     argument, and the interrupted x0 is gone -- acceptable on a path that
     never resumes. *)
  Option.iter (fun (shift, _, _) ->
    a "\tadd\tsp, sp, x0\n\tsub\tx0, sp, x0\n";
    a "\ttbz\tx0, #%d, .L%s_stack_overflow\n" shift name;
    a "\tsub\tx0, sp, x0\n\tsub\tsp, sp, x0\n") guard;
  (match tail with
   | Some symbol -> a "\tb\t%s\n" symbol
   | None ->
  for i = 0 to 30 do
    a "\tstr\tx%d, [sp, #%d]\n" i (off (Printf.sprintf "x%d" i))
  done;
  List.iter (fun sysreg -> a "\tmrs\tx9, %s\n\tstr\tx9, [sp, #%d]\n" sysreg (off sysreg))
    ["sp_el0"; "elr_el1"; "spsr_el1"; "tpidr_el0"];
  for i = 0 to 31 do
    emit_frame_q "str" i (off (Printf.sprintf "q%d" i))
  done;
  List.iter (fun sysreg -> a "\tmrs\tx9, %s\n\tstr\tx9, [sp, #%d]\n" sysreg (off sysreg))
    ["fpsr"; "fpcr"];
  (* The interrupted x29 is already in the ExceptionFrame. Dispatch starts a
     new kernel call-chain root instead of inheriting an EL0-controlled frame
     pointer or accidentally joining the interrupted chain. DDB unwinds the
     interrupted chain from the saved frame, never through its own handler. *)
  a "\tmov\tx29, xzr\n";
  (* GitHub issue #378: run the handler on a stack of its own, so one
     kernel stack no longer has to hold the deepest syscall path and the
     deepest interrupt path at once. The FRAME stays where it was saved:
     it is the interrupted context, and dispatch may hand back a DIFFERENT
     process's frame, so a frame on a stack the next interrupt reuses
     would be a context destroyed by the next tick. Linux's per-CPU IRQ
     stack is the same arrangement for the same reason.

     x19 rather than x0 across `before`, which is an ordinary call and may
     clobber x0-x18. Both are already in the frame by this point, so
     clobbering either is free -- the restore loop below reloads them. *)
  (match dispatch_stack with
   | Some sym ->
       a "\tmov\tx19, sp\n";
       a "\tadrp\tx1, %s\n\tadd\tx1, x1, :lo12:%s\n" sym sym;
       (* GitHub issue #477: THIS core's copy of that stack. The symbol
          names core 0's, the per-core stack groups are contiguous and
          uniform, and each core's entry path put its own byte offset into
          TPIDR_EL1 -- so one add reaches the right one and this sequence
          needs to know nothing about which core is running it.

          Unconditional rather than a declaration option. A dispatch stack
          shared between cores is never right, and on one core the offset
          is zero, so there is no correct use for the form without this.
          The bug it removes was found the expensive way: with one global
          irq_stack_top, core 1's first timer interrupt wrote its own INTID
          over core 0's saved ELR. *)
       a "\tmrs\tx2, tpidr_el1\n\tadd\tx1, x1, x2\n";
       (* GitHub issue #920: an exception taken while this core is already
          on that stack -- the pseudo-NMI world stop arriving inside a
          handler that unmasked DAIF.I -- must not reset SP to its top,
          which is where the interrupted handler's own frames are. The
          stack discipline the guard relies on (every stack is the upper
          half of a `2 << shift`-aligned region) says the frame is on it
          exactly when the frame and the stack's last byte agree from bit
          `shift` up. Then the handler runs on below the frame instead. *)
       let shift = match guard with
         | Some (shift, _, _) -> shift
         | None -> raise (Error (Printf.sprintf
             "BUG: exception_entry '%s' dispatch_stack without a stack guard \
              -- type_inf.ml should have already rejected this" name)) in
       a "\tsub\tx3, x1, #1\n\teor\tx3, x3, x19\n\tlsr\tx3, x3, #%d\n" shift;
       (* GitHub issue #1382: an entry that is not nested starts the
          dispatch stack empty, so it also starts the stack's preempt word,
          the 8 bytes at its top (the kernel's linker scripts reserve them
          above every stack top; scripts/check_kernel_stack_top_reserve.py),
          at zero. A tick that switched resumed another frame without ending
          the span it opened here, and nothing else ever resets this stack.
          A nested entry keeps the word: the handler it interrupted still
          holds its regions. *)
       a "\tcbz\tx3, .L%s_nested\n\tmov\tsp, x1\n\tstr\txzr, [x1]\n.L%s_nested:\n"
         name name;
       Option.iter (fun b -> a "\tbl\t%s\n" b) before;
       a "\tmov\tx0, x19\n"
   | None ->
       Option.iter (fun b -> a "\tbl\t%s\n" b) before);
  (* mov sp, x0 (switching SP_EL1 to the dispatch-selected frame, possibly a
     DIFFERENT process's stack on a scheduler switch) happening BEFORE
     msr DAIFSet is only safe here because DAIF.I is already masked for this
     WHOLE entry point -- unlike the syscall path (see gen_exception_restore's
     own comment), nothing between vector entry and this eret ever unmasks
     it, so no interrupt can land in this window regardless of which stack
     sp already points at. The msr DAIFSet below is then a same-behavior-
     either-way re-assertion, matching exception_context.inc's own
     EXC_CONTEXT_RESTORE macro, which unconditionally re-masks here too. *)
  (* GitHub issue #920: masked BEFORE the switch. A dispatcher that let a
     nested exception in (the pseudo-NMI world stop) re-masks before it
     returns, but this entry does not rely on that: an exception between
     `mov sp, x0` and the mask would build its frame below the resumed
     context's stack, which may be another process's. *)
  (match dispatch_stack with
   | Some _ -> a "\tbl\t%s\n\tmsr\tDAIFSet, #0x2\n\tmov\tsp, x0\n" dispatch
   | None -> a "\tmov\tx0, sp\n\tbl\t%s\n\tmsr\tDAIFSet, #0x2\n\tmov\tsp, x0\n" dispatch);
  Option.iter (fun hook ->
    a "\tmov\tx0, sp\n\tbl\t%s\n" hook) after_switch;
  emit_exception_restore off total);
  (* Placed after the eret so the good path falls straight through the
     entry sequence and never branches over this. DAIF is masked before
     the handler runs: it reports and parks, and an interrupt arriving on
     the way there would re-enter this same check on the guard stack. The
     guard stack has the same shape as every other kernel stack (it is
     held to it by the same runtime check), so re-entry would pass the
     test rather than loop here -- but masking means the question does not
     arise. *)
  Option.iter (fun (_, guard_stack, handler) ->
    a ".L%s_stack_overflow:\n" name;
    a "\tmsr\tDAIFSet, #0xf\n";
    a "\tadrp\tx1, %s\n\tadd\tx1, x1, :lo12:%s\n" guard_stack guard_stack;
    (* GitHub issue #477: this core's guard stack, same reasoning as the
       dispatch stack above. A report about a stack cannot be trusted if it
       is written using that stack -- and on two cores, "that stack" would
       include the other core's, silently, since a shared guard stack is
       exactly as wrong here as a shared dispatch stack and fails in the
       same unattributable way.

       x2 is the interrupted context's, and clobbering it is free for the
       same reason the comment below says x0's loss is: this path reports
       and parks, and never resumes. *)
    a "\tmrs\tx2, tpidr_el1\n\tadd\tx1, x1, x2\n\tmov\tsp, x1\n";
    (* x0 already holds the offending SP: the handler's only argument. *)
    a "\tbl\t%s\n" handler;
    (* The handler is checked to return void and is expected never to come
       back at all. If one ever does, park rather than eret through a
       frame that was never saved. *)
    a "\tb\t.\n") guard

(* GitHub issue #227 item 1 follow-up: generates just the restore-frame/
   eret half, for a standalone resume entry point reached via an ordinary
   call with the frame's own address already in x0 (AAPCS first-argument
   register) -- exactly el0_context_resume's existing shape. *)
let gen_aarch64_exception_restore name frame after_switch =
  let (off, total) = exception_frame_offsets "exception_restore" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.global %s\n%s:\n" name name;
  (* Unlike gen_exception_entry, msr DAIFSet MUST come before mov sp, x0
     here: el0_context_resume is reached via the syscall path, which
     issue #187 deliberately unmasks DAIF.I for -- switching SP_EL1 to the
     (possibly different-process) resumed frame's stack while still
     unmasked would let an interrupt land in that exact window and build
     its own exception frame below the NEW stack instead of the one this
     syscall actually ran on. el0_context_resume's own hand-written
     version (kernel/arch/arm64/kernel/user_entry.S) already documents
     this exact hazard and gets the order right; an earlier version of
     this generator got it backwards (mov sp, x0 first) before that
     comment was found and read closely. *)
  a "\tmsr\tDAIFSet, #0x2\n\tmov\tsp, x0\n";
  Option.iter (fun hook ->
    a "\tmov\tx0, sp\n\tbl\t%s\n" hook) after_switch;
  emit_exception_restore off total

(* GitHub issue #1671: the riscv32 lowering: frame, dispatch, after_switch and
   the stack guard (the type checker refuses every other key on riscv32). The trap has already
   cleared sstatus.SIE; dispatch may set it (a syscall runs with interrupts
   open), so the entry clears it again before it leaves dispatch's stack. x2 (sp) is saved as the interrupted value (sp + total) and
   restored last, since every other load is sp-relative; t0 (x5) is the
   CSR shuffle scratch and is reloaded from the frame afterwards.

   Restore invariant (kernel/arch/riscv/AGENTS.md): SIE is clear before
   the csrw of sepc and sstatus, and only loads follow them before sret.
   The saved sstatus was captured with SIE = 0 (the trap cleared it; SPIE
   holds the interrupted value), so writing it back keeps the mask. *)
let riscv32_frame_csrs = ["sepc"; "scause"; "stval"]

(* GitHub issue #1675: tp is the hart's kernel tp while the
   hart runs in S. A return to U leaves it in the frame's kernel_tp word --
   the frame at the top of the kernel stack, where the next trap from U
   builds its frame -- and that trap reloads tp from there. The store comes
   before the return interval, which stays loads-only. *)
let emit_riscv32_exception_restore name off total =
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  (* GitHub issue #2064: end a load reservation of the interrupted context.
     sret need not do it, and whoever ran since may have stored to the word;
     an SC to any address does. If this one succeeds, it writes what is
     there. *)
  a "\tlw\tt0, 0(sp)\n\tsc.w\tzero, t0, (sp)\n";
  a "\tlw\tt0, %d(sp)\n\tandi\tt0, t0, 0x100\n\tbnez\tt0, .L%s_keep_tp\n"
    (off "sstatus") name;
  a "\tsw\ttp, %d(sp)\n.L%s_keep_tp:\n" (off "kernel_tp") name;
  a "\tlw\tt0, %d(sp)\n\tcsrw\tsepc, t0\n" (off "sepc");
  a "\tlw\tt0, %d(sp)\n" (off "sstatus");
  (* GitHub issue #1671: returning to U (SPP = 0) leaves the kernel stack
     top -- the address just above this frame -- in sscratch for the next
     trap's swap; returning to S leaves sscratch 0. *)
  a "\tandi\tt1, t0, 0x100\n\tbnez\tt1, .L%s_to_s\n" name;
  a "\taddi\tt1, sp, %d\n\tcsrw\tsscratch, t1\n.L%s_to_s:\n" total name;
  a "\tcsrw\tsstatus, t0\n";
  for i = 1 to 31 do
    if i <> 2 then a "\tlw\tx%d, %d(sp)\n" i (off (Printf.sprintf "x%d" i))
  done;
  a "\tlw\tx2, %d(sp)\n\tsret\n" (off "x2")

(* The after_switch hook: sp stands at the frame about to be restored and
   SIE is clear; the restore reads everything from sp again. The hook may
   run long (the kernel's delivers signals), so SIE is cleared once more:
   the restore's mask does not depend on what the hook reaches. *)
let emit_riscv32_after_switch after_switch =
  Option.iter (fun hook -> Printf.ksprintf (Buffer.add_string raw_asm_buf)
    "\tmv\ta0, sp\n\tcall\t%s\n\tcsrci\tsstatus, 2\n" hook) after_switch

(* GitHub issue #1671: sscratch holds the kernel stack top while the hart
   runs in U and 0 while it runs in S. The first swap gives a trap from U
   its kernel stack; a trap from S finds 0 and swaps back. After the save,
   sscratch is read and zeroed in one csrrw: it holds the interrupted user
   sp (from U) or 0 (from S, where the interrupted sp is the frame's top).

   GitHub issue #2063: that value is no test for "from U": a program may set
   sp to 0. The second question is put to sstatus.SPP, which the trap sets.

   GitHub issue #2511: the stack guard, as gen_aarch64_exception_entry has
   it: bit [shift] of sp less the frame is set on a stack and clear below
   one. A trap from U starts at the top of its stack and needs no test. From
   S sp itself is the scratch register while sscratch holds it, so nothing is
   written to memory. *)
let gen_riscv32_exception_entry name frame dispatch after_switch guard =
  let (off, total) = exception_frame_offsets ~word:4 "exception_entry" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.balign 4\n\t.global %s\n%s:\n" name name;
  a "\tcsrrw\tsp, sscratch, sp\n\tbnez\tsp, .L%s_from_u\n" name;
  Option.iter (fun (shift, _, _) ->
    a "\tcsrr\tsp, sscratch\n\taddi\tsp, sp, -%d\n" total;
    a "\tslli\tsp, sp, %d\n\tbgez\tsp, .L%s_stack_overflow\n" (31 - shift) name) guard;
  a "\tcsrrw\tsp, sscratch, zero\n.L%s_from_u:\n\taddi\tsp, sp, -%d\n" name total;
  for i = 1 to 31 do
    if i <> 2 then a "\tsw\tx%d, %d(sp)\n" i (off (Printf.sprintf "x%d" i))
  done;
  (* GitHub issue #2065: a trap leaves SUM as it was, so an interrupt in a
     user copy would run its handler with user pages open. One csrrc closes
     them and reads the interrupted value, which the frame keeps and the
     return writes back. *)
  a "\tli\tt1, 0x40000\n\tcsrrc\tt1, sstatus, t1\n\tsw\tt1, %d(sp)\n" (off "sstatus");
  (* From U (t0 is the user sp): reload the kernel tp the return to U left
     in kernel_tp (#1675). From S, tp already is the kernel's. *)
  a "\tcsrrw\tt0, sscratch, zero\n\tandi\tt1, t1, 0x100\n\tbnez\tt1, .L%s_from_s\n" name;
  a "\tlw\ttp, %d(sp)\n\tj\t.L%s_sp_saved\n" (off "kernel_tp") name;
  a ".L%s_from_s:\n\taddi\tt0, sp, %d\n.L%s_sp_saved:\n\tsw\tt0, %d(sp)\n"
    name total name (off "x2");
  List.iter (fun csr -> a "\tcsrr\tt0, %s\n\tsw\tt0, %d(sp)\n" csr (off csr))
    riscv32_frame_csrs;
  (* Dispatch is a new call-chain root: clear the frame pointer (s0) as
     the AArch64 entry clears x29. *)
  a "\tmv\ts0, zero\n\tmv\ta0, sp\n\tcall\t%s\n" dispatch;
  (* GitHub issues #1841, #1844: the restore, and the hook before it, run
     masked whatever dispatch left in SIE, as the AArch64 entry masks DAIF.I
     here. An interrupt after the csrw of sepc would overwrite it. *)
  a "\tcsrci\tsstatus, 2\n\tmv\tsp, a0\n";
  emit_riscv32_after_switch after_switch;
  emit_riscv32_exception_restore name off total;
  (* Nothing is resumed from here, so a0 and t0 are free. The trap cleared
     SIE. The handler gets the sp that failed the test, and runs on this
     hart's copy of the named stack: the trap came from S, so tp is this
     hart's distance from hart 0's stacks. If it ever returned, there would be nothing to go back to. *)
  Option.iter (fun (_, stack, handler) ->
    a ".L%s_stack_overflow:\n\tcsrrw\ta0, sscratch, zero\n\taddi\ta0, a0, -%d\n"
      name total;
    a "\tlla\tsp, %s\n\tadd\tsp, sp, tp\n" stack;
    a "\tmv\ts0, zero\n\tcall\t%s\n\tj\t.\n" handler) guard

(* Reached by an ordinary call with the frame address in a0. SIE is masked
   before sp moves to the frame, for the same reason the AArch64 restore
   masks DAIF.I before `mov sp, x0`. A frame resumed into U must sit at the
   top of its kernel stack: sscratch gets the address just above it. *)
let gen_riscv32_exception_restore name frame after_switch =
  let (off, total) = exception_frame_offsets ~word:4 "exception_restore" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.balign 4\n\t.global %s\n%s:\n" name name;
  a "\tcsrci\tsstatus, 2\n\tmv\tsp, a0\n";
  emit_riscv32_after_switch after_switch;
  emit_riscv32_exception_restore name off total

(* GitHub issue #2698: the AMD64 lowering. The CPU does not say which vector
   it delivered, so the declaration emits one stub per vector: stub n is at
   the symbol + 16 * n, and an IDT gate points at it. A stub pushes a zero
   error code where the CPU pushes none, then the vector, so every entry has
   the same seven words on its stack: vector, error code, rip, cs, rflags,
   rsp, ss. *)
let amd64_vector_count = 256
let amd64_stub_bytes = 16

(* The vectors for which the CPU pushes an error code (Intel SDM volume 3,
   table of exceptions and interrupts; AMD APM volume 2 for 29 and 30). *)
let amd64_vector_has_error_code vector =
  List.mem vector [8; 10; 11; 12; 13; 14; 17; 21; 29; 30]

let amd64_general_registers =
  ["rax"; "rbx"; "rcx"; "rdx"; "rsi"; "rdi"; "rbp"; "r8"; "r9"; "r10"; "r11";
   "r12"; "r13"; "r14"; "r15"]

(* The seven words above the allocation, lowest first. *)
let amd64_stub_words =
  ["vector"; "error_code"; "rip"; "cs"; "rflags"; "rsp"; "ss"]

(* GitHub issue #2761: the vectors that can arrive in ring 0 while the GS base
   is the program's, where the saved cs does not tell whose it is. That state
   lasts from `syscall`, or from a trap out of ring 3, to the entry's swapgs,
   and from the restore's swapgs to its iretq. Interrupts are masked in both,
   so what arrives is what IF does not mask -- debug (1), NMI (2), machine
   check (18) and a double fault (8) -- and what the iretq itself raises: #NP
   (11), #SS (12) and #GP (13). *)
let amd64_gs_unknown_vectors = [1; 2; 8; 11; 12; 13; 18]

(* GitHub issue #2819: the vectors that have a stack of their own in the TSS
   (IST), all of them among those above: debug, NMI, double fault and machine
   check. The CPU starts such a trap at the top of its stack even while a
   handler is on it: after an iretq inside an NMI handler, by a breakpoint in
   a #DB handler, by a second machine check once MCIP is clear. The entry
   would save its frame over the first one. It marks the stack while a
   handler is on it, and refuses a trap from ring 0 that finds the mark. *)
let amd64_ist_vectors = [1; 2; 8; 18]

(* What the word holds while a handler is on the stack ("ISTB"). *)
let amd64_ist_in_use = 0x49535442

(* GitHub issue #2830: and, on the NMI's stack, once another NMI has arrived
   while the handler of one is there. *)
let amd64_ist_latched = amd64_ist_in_use + 1

let amd64_nmi_vector = 2

(* DR7 with every breakpoint off: bit 10 is always set. *)
let amd64_dr7_off = 0x400

(* How an entry learns whose GS base it starts with. *)
type amd64_entry_gs =
  | Gs_by_cs
      (* Ring 3 has the program's and ring 0 the kernel's. *)
  | Gs_by_base
      (* In ring 0 the GS base itself is read, as Linux's paranoid entry does
         without FSGSBASE: the kernel's is in the kernel half (bit 63 set) and
         a program's never is. %ebx, which dispatch and the hook preserve,
         keeps whether this swapped, for the return to ring 0. *)
  | Gs_swapped
      (* The system call entry has swapped it already. *)

let amd64_msr_gs_base = 0xc0000101

(* Restore from the frame at rsp, with the interrupt flag clear. The CPU reads
   its five words from a place of its own, so they are pushed below the frame
   in iretq's order; every later offset moves by the 40 bytes pushed. swapgs
   runs on a return to user mode, where the low two bits of the cs returned to
   are not zero, and after [Gs_by_base] swapped for ring 0, on the return that
   gives the program's GS base back. The registers are loaded between the test
   and the jump: a mov leaves the flags. *)
let emit_amd64_exception_restore ?(leave_ist_stack = false)
    ?(before_iretq = fun () -> ()) label off ~swap_in_ebx =
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  List.iteri (fun pushed word -> a "\tpushq %d(%%rsp)\n" (off word + 8 * pushed))
    ["ss"; "rsp"; "rflags"; "cs"; "rip"];
  if swap_in_ebx then
    a "\tmovq 8(%%rsp), %%rax\n\tandl $3, %%eax\n\torl %%ebx, %%eax\n";
  (* GitHub issue #2819: %r12 has the mark's address since the entry; the
     loads below give it the frame's value. A mov leaves the flags. *)
  if leave_ist_stack then a "\tmovq $0, (%%r12)\n";
  List.iter (fun reg -> a "\tmovq %d(%%rsp), %%%s\n" (off reg + 40) reg)
    amd64_general_registers;
  if not swap_in_ebx then a "\ttestb $3, 8(%%rsp)\n";
  a "\tjz .L%s_to_kernel\n\tswapgs\n.L%s_to_kernel:\n" label label;
  before_iretq ();
  a "\tiretq\n"

(* The after_switch hook, with rsp at the frame about to be restored. cli
   again: the restore's mask does not depend on what the hook reaches. *)
let emit_amd64_after_switch after_switch =
  Option.iter (fun hook -> Printf.ksprintf (Buffer.add_string raw_asm_buf)
    "\tmovq %%rsp, %%rdi\n\tcall %s\n\tcli\n" hook) after_switch

(* Where stub word [word] stands above an allocation of [allocation] bytes. *)
let amd64_pushed allocation word =
  let rec index i = function
    | [] -> raise (Error (Printf.sprintf "BUG: '%s' is no stub word" word))
    | w :: rest -> if w = word then i else index (i + 1) rest in
  allocation + 8 * index 0 amd64_stub_words

let emit_amd64_save off =
  List.iter (fun reg -> Printf.ksprintf (Buffer.add_string raw_asm_buf)
    "\tmovq %%%s, %d(%%rsp)\n" reg (off reg)) amd64_general_registers

(* The seven words into the frame, through rax, which is saved by then. *)
let emit_amd64_copy_stub_words allocation off =
  List.iter (fun word -> Printf.ksprintf (Buffer.add_string raw_asm_buf)
    "\tmovq %d(%%rsp), %%rax\n\tmovq %%rax, %d(%%rsp)\n"
    (amd64_pushed allocation word) (off word)) amd64_stub_words

(* [Gs_by_base] for a trap from ring 0, after %ebx is cleared: swapgs if the
   GS base is the program's. *)
let emit_amd64_swap_by_base label =
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\tmovl $0x%x, %%ecx\n\trdmsr\n\ttestl %%edx, %%edx\n\tjs .L%s_gs_done\n"
    amd64_msr_gs_base label;
  a "\tswapgs\n\tmovl $1, %%ebx\n"

(* [Gs_by_base]: from ring 3, by the saved cs at [cs] bytes above rsp;
   from ring 0, by the GS base. The paths join before the lfence. *)
let emit_amd64_gs_by_base label cs =
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\txorl %%ebx, %%ebx\n\ttestb $3, %d(%%rsp)\n\tjz .L%s_from_kernel\n" cs label;
  a "\tswapgs\n\tjmp .L%s_gs_done\n.L%s_from_kernel:\n" label label;
  emit_amd64_swap_by_base label;
  a ".L%s_gs_done:\n\tlfence\n" label

(* Dispatch is a new call-chain root, as on AArch64. It may set IF, so cli
   comes before rsp moves. *)
let emit_amd64_call_dispatch dispatch =
  Printf.ksprintf (Buffer.add_string raw_asm_buf)
    "\txorl %%ebp, %%ebp\n\tmovq %%rsp, %%rdi\n\tcall %s\n\tcli\n" dispatch

(* The code after the seven words are on the kernel stack, which a trap and
   a system call share. [gs] says how it finds the kernel's GS base, and
   [label] starts its local labels.

   GitHub issue #2820, CVE-2019-1125: the CPU may run either path of a
   conditional swapgs before the test is settled, and then reach memory
   through the wrong GS base. lfence stands where the paths join, before any
   instruction that could. The restore needs none: iretq, which serializes,
   follows its swapgs. The NMI's return reads its mark and branches between
   the two, and neither way reaches memory through GS before the iretq or the
   next run's own decision. The system call entry's swapgs has no condition.

   The stack: rsp was 16-byte aligned before the seven words, so the
   allocation is the frame plus 8 and dispatch is called on an aligned stack
   with the frame at rsp.

   GitHub issue #2819: with [ist_stack], 16 bytes more, of which the word
   above the frame is the mark that a handler is on this stack. It is tested
   and set after the GS base is the kernel's, so that the refusal is handled
   like any trap, and not for a trap from ring 3, which leaves no handler
   behind. The refusal turns the breakpoints off, since one on the path of
   the report would arrive on this stack again, and raises #UD with the
   second trap's vector in rdi and its rip in rsi. *)
let emit_amd64_entry_body ?(ist_stack = false) label (off, total) dispatch
    after_switch ~gs =
  let allocation = total + 8 + (if ist_stack then 16 else 0) in
  let mark = total + 8 in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  (* A trap leaves DF and AC as the interrupted code had them: compiled code
     needs DF clear, and AC opens user pages under SMAP. popfq of 2 clears
     both and IF, on a CPU with or without SMAP. A system call has them as
     SFMASK left them, and does not rely on it. *)
  a "\tpushq $2\n\tpopfq\n\tsubq $%d, %%rsp\n" allocation;
  emit_amd64_save off;
  let pushed = amd64_pushed allocation in
  (match gs with
   | Gs_by_cs ->
       a "\ttestb $3, %d(%%rsp)\n\tjz .L%s_from_kernel\n\tswapgs\n.L%s_from_kernel:\n\tlfence\n"
         (pushed "cs") label label
   | Gs_by_base -> emit_amd64_gs_by_base label (pushed "cs")
   | Gs_swapped -> ());
  if ist_stack then begin
    a "\ttestb $3, %d(%%rsp)\n\tjnz .L%s_stack_free\n" (pushed "cs") label;
    a "\tcmpq $0x%x, %d(%%rsp)\n\tje .L%s_stack_in_use\n.L%s_stack_free:\n"
      amd64_ist_in_use mark label label;
    a "\tmovq $0x%x, %d(%%rsp)\n\tleaq %d(%%rsp), %%r12\n"
      amd64_ist_in_use mark mark
  end;
  emit_amd64_copy_stub_words allocation off;
  emit_amd64_call_dispatch dispatch;
  a "\tmovq %%rax, %%rsp\n";
  emit_amd64_after_switch after_switch;
  emit_amd64_exception_restore ~leave_ist_stack:ist_stack label off
    ~swap_in_ebx:(gs = Gs_by_base);
  if ist_stack then begin
    a ".L%s_stack_in_use:\n\tmovq %d(%%rsp), %%rdi\n\tmovq %d(%%rsp), %%rsi\n"
      label (pushed "vector") (pushed "rip");
    a "\tmovl $0x%x, %%eax\n\tmovq %%rax, %%dr7\n\tud2\n" amd64_dr7_off;
    a ".L%s_stack_halt:\n\tcli\n\thlt\n\tjmp .L%s_stack_halt\n" label label
  end

(* GitHub issue #2830: the entry of the NMI, which is run again instead of
   being taken over the one whose handler is on the stack. It is the body with
   an IST stack above, with these differences. It is Linux's asm_exc_nmi with
   the latch of exc_nmi, in one place.

   The CPU masks NMIs from the delivery of one to the next iretq, which may be
   that of an exception inside the handler: from there a second NMI can arrive
   at any instruction, this entry's return included.

   - A marked stack, from ring 0: the second NMI writes [latched] into the
     mark and returns. It touches nothing below the mark, so the first one's
     frame and the handler's stack are as they were. The first one's return
     reads the mark, and calls dispatch again with its own frame.
   - Between that reading and the iretq a mark would no longer be seen. An
     NMI that interrupted there does not return: the frame is still whole, so
     it takes the other's place and calls dispatch with it.
   - The frame resumed is the one saved: what dispatch returns is not used,
     so no NMI switches context, and after_switch is not run.

   The words are copied into the frame before any other instruction that
   could be left out, and the GS test reads that copy: a second NMI that only
   marks overwrites the words at the top of the stack. *)
let emit_amd64_nmi_body label (off, total) dispatch =
  let allocation = total + 24 in
  let mark = total + 8 in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  (* Before the allocation: the mark is 16 bytes below the stub's words. *)
  let mark_at_entry = mark - allocation in
  a "\tpushq $2\n\tpopfq\n";
  a "\ttestb $3, %d(%%rsp)\n\tjnz .L%s_first\n" (amd64_pushed 0 "cs") label;
  (* The one scratch register goes where popfq read, below the mark. *)
  a "\tpushq %%rax\n\tleaq .L%s_leaving(%%rip), %%rax\n" label;
  a "\tcmpq %%rax, %d(%%rsp)\n\tjb .L%s_outside\n" (amd64_pushed 8 "rip") label;
  a "\tleaq .L%s_left(%%rip), %%rax\n" label;
  a "\tcmpq %%rax, %d(%%rsp)\n\tjae .L%s_outside\n" (amd64_pushed 8 "rip") label;
  a "\tsubq $%d, %%rsp\n\tjmp .L%s_again\n" (allocation - 8) label;
  a ".L%s_outside:\n\tpopq %%rax\n" label;
  a "\tcmpq $0x%x, %d(%%rsp)\n\tje .L%s_latch\n" amd64_ist_in_use mark_at_entry
    label;
  a "\tcmpq $0x%x, %d(%%rsp)\n\tjne .L%s_first\n" amd64_ist_latched
    mark_at_entry label;
  a ".L%s_latch:\n\tmovq $0x%x, %d(%%rsp)\n\taddq $%d, %%rsp\n\tiretq\n" label
    amd64_ist_latched mark_at_entry (amd64_pushed 0 "rip");
  a ".L%s_first:\n\tmovq $0x%x, %d(%%rsp)\n\tsubq $%d, %%rsp\n" label
    amd64_ist_in_use mark_at_entry allocation;
  emit_amd64_save off;
  emit_amd64_copy_stub_words allocation off;
  emit_amd64_gs_by_base label (off "cs");
  a ".L%s_run:\n" label;
  emit_amd64_call_dispatch dispatch;
  (* The 40 bytes pushed for iretq move the mark. The flags that cmpq leaves
     are not those of the frame, which iretq loads. *)
  let mark_at_return = 40 + mark in
  emit_amd64_exception_restore label off ~swap_in_ebx:true
    ~before_iretq:(fun () ->
      a ".L%s_leaving:\n\tcmpq $0x%x, %d(%%rsp)\n\tjne .L%s_rerun\n" label
        amd64_ist_in_use mark_at_return label;
      a "\tmovq $0, %d(%%rsp)\n" mark_at_return);
  a ".L%s_left:\n.L%s_rerun:\n\taddq $40, %%rsp\n" label label;
  (* rsp is the frame, and the registers are all in it. The GS base may have
     been given back already: it is read again, and %ebx says as before how
     to give it back. *)
  a ".L%s_again:\n\tmovq $0x%x, %d(%%rsp)\n\txorl %%ebx, %%ebx\n" label
    amd64_ist_in_use mark;
  emit_amd64_swap_by_base (label ^ "_again");
  a ".L%s_again_gs_done:\n\tlfence\n\tjmp .L%s_run\n" label label

let gen_amd64_exception_entry name frame dispatch after_switch =
  let layout = exception_frame_offsets "exception_entry" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.balign %d\n\t.global %s\n%s:\n"
    amd64_stub_bytes name name;
  let unknown = name ^ "_gs_unknown" in
  let ist = name ^ "_ist" in
  let nmi = name ^ "_nmi" in
  for vector = 0 to amd64_vector_count - 1 do
    if not (amd64_vector_has_error_code vector) then a "\tpushq $0\n";
    a "\tpushq $%d\n\tjmp .L%s_common\n\t.balign %d, 0xcc\n" vector
      (if vector = amd64_nmi_vector then nmi
       else if List.mem vector amd64_ist_vectors then ist
       else if List.mem vector amd64_gs_unknown_vectors then unknown
       else name)
      amd64_stub_bytes
  done;
  a ".L%s_common:\n" name;
  emit_amd64_entry_body name layout dispatch after_switch ~gs:Gs_by_cs;
  a ".L%s_common:\n" unknown;
  emit_amd64_entry_body unknown layout dispatch after_switch ~gs:Gs_by_base;
  a ".L%s_common:\n" ist;
  emit_amd64_entry_body ~ist_stack:true ist layout dispatch after_switch
    ~gs:Gs_by_base;
  a ".L%s_common:\n" nmi;
  emit_amd64_nmi_body nmi layout dispatch

(* The vector that the frame of a system call holds: no CPU vector. *)
let amd64_syscall_vector = amd64_vector_count

(* GitHub issue #2710: the entry of the `syscall` instruction. The CPU has put
   the return address in rcx and RFLAGS in r11, and has changed neither rsp
   nor the GS base: swapgs brings the kernel's, whose first words are the
   program's struct of kernel_rsp and user_rsp. No register is free until
   the program's rsp is in user_rsp. The seven words are those of a trap, with
   the number in the error code, so that one restore serves both and a
   restarted call finds its number. The program's stack is not touched. *)
let gen_amd64_syscall_entry name frame dispatch after_switch cpu user_cs user_ss =
  let layout = exception_frame_offsets "exception_entry" name frame in
  let (slot, _) = exception_frame_offsets "exception_entry" name cpu in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.balign 16\n\t.global %s\n%s:\n" name name;
  a "\tswapgs\n\tmovq %%rsp, %%gs:%d\n\tmovq %%gs:%d, %%rsp\n"
    (slot "user_rsp") (slot "kernel_rsp");
  a "\tpushq $%d\n\tpushq %%gs:%d\n\tpushq %%r11\n\tpushq $%d\n\tpushq %%rcx\n"
    user_ss (slot "user_rsp") user_cs;
  a "\tpushq %%rax\n\tpushq $%d\n" amd64_syscall_vector;
  emit_amd64_entry_body name layout dispatch after_switch ~gs:Gs_swapped

(* Reached by an ordinary call with the frame address in rdi. cli before rsp
   moves to the frame, as on the other targets. *)
let gen_amd64_exception_restore name frame after_switch =
  let (off, _) = exception_frame_offsets "exception_restore" name frame in
  let a fmt = Printf.ksprintf (Buffer.add_string raw_asm_buf) fmt in
  a "\t.section .text, \"ax\"\n\t.global %s\n%s:\n\tcli\n\tmovq %%rdi, %%rsp\n"
    name name;
  emit_amd64_after_switch after_switch;
  emit_amd64_exception_restore name off ~swap_in_ebx:false

let exception_frame_kind what =
  match Target_info.exception_frame_kind ~what (target_triple !the_module) with
  | Ok kind -> kind
  | Error message -> raise (Error message)

let gen_exception_entry name frame dispatch tail before after_switch guard dispatch_stack syscall =
  match exception_frame_kind "exception_entry" with
  | Target_info.Aarch64_frame ->
      if syscall <> None
         && not (Target_info.exception_frame_key_lowered
                   Target_info.Aarch64_frame "syscall_cpu") then
        raise (Error (Printf.sprintf
          "BUG: exception_entry '%s' is a system call entry on AArch64 \
           -- type_inf.ml should have already rejected this" name));
      gen_aarch64_exception_entry name frame dispatch tail before after_switch guard dispatch_stack
  | (Target_info.Riscv32_frame | Target_info.Amd64_frame) as kind ->
      let lowered key = Target_info.exception_frame_key_lowered kind key in
      if (tail <> None && not (lowered "tail"))
         || (before <> None && not (lowered "before"))
         || (after_switch <> None && not (lowered "after_switch"))
         || (guard <> None && not (lowered "stack_guard_shift"))
         || (dispatch_stack <> None && not (lowered "dispatch_stack"))
         || (syscall <> None && not (lowered "syscall_cpu")) then
        raise (Error (Printf.sprintf
          "BUG: exception_entry '%s' uses a key %s has no lowering for \
           -- type_inf.ml should have already rejected this" name
          (Target_info.exception_frame_arch_name kind)));
      if kind = Target_info.Riscv32_frame then
        gen_riscv32_exception_entry name frame dispatch after_switch guard
      else match syscall with
        | None -> gen_amd64_exception_entry name frame dispatch after_switch
        | Some (cpu, user_cs, user_ss) ->
            gen_amd64_syscall_entry name frame dispatch after_switch cpu
              user_cs user_ss

let gen_exception_restore name frame after_switch =
  match exception_frame_kind "exception_restore" with
  | Target_info.Aarch64_frame -> gen_aarch64_exception_restore name frame after_switch
  | Target_info.Riscv32_frame -> gen_riscv32_exception_restore name frame after_switch
  | Target_info.Amd64_frame -> gen_amd64_exception_restore name frame after_switch

(* Check the target-width values already produced by global initialization. *)
let check_diagnostic_event_ids file prog =
  let _, count = List.fold_left (fun (values, count) -> function
    | ConstDef (name, TypeUsize, _, loc)
      when String.starts_with ~prefix:"DiagnosticEvent" name ->
        let fail message = raise (Types.TypeError (loc, message)) in
        if source_file_of_loc loc <> file then
          fail (Printf.sprintf "diagnostic event ID %s must be declared in %s" name file);
        let _, global = Hashtbl.find global_vars name in
        let value = match Option.bind (global_initializer global) int64_of_const with
          | Some value -> value
          | None -> fail (Printf.sprintf "diagnostic event ID %s must resolve to an integer" name) in
        if Int64.compare value 1L < 0 || Int64.compare value 0xffffL > 0 then
          fail (Printf.sprintf "diagnostic event ID %s=0x%Lx is outside 1..0xffff" name value);
        (match List.assoc_opt value values with
         | Some previous ->
             fail (Printf.sprintf "diagnostic event IDs %s and %s both use 0x%Lx"
               previous name value)
         | None -> ((value, name) :: values, count + 1))
    | _ -> (values, count)) ([], 0) prog in
  if count = 0 then
    raise (Types.TypeError ({ Lexing.dummy_pos with pos_fname = file },
      "no fixed diagnostic event IDs found"));
  Printf.printf "PASS diagnostic-event-ids: %d fixed IDs are unique and 16-bit\n%!" count

(* Issue #1249: the parser folds a concrete sizeof in an array length or
   refinement bound to a literal before any later pass sees it. Compare
   each folded number with the LLVM ABI size of the same type. *)
let check_parser_sizeof_folds () =
  let dl = match !target_data with
    | Some dl -> dl
    | None -> raise (Error "sizeof: target data layout not initialized")
  in
  List.iter (fun (pos, ty, folded) ->
    let actual = Llvm_target.DataLayout.abi_size (ltype_of_ast ty) dl in
    if actual <> Int64.of_int folded then
      raise (Error (Printf.sprintf
        "sizeof frontend/backend disagreement at %s: %s folded %d \
         into a type position for %s, LLVM layout %Ld"
        (if pos == Lexing.dummy_pos then "a generic instantiation"
         else Types.loc_key pos)
        (if pos == Lexing.dummy_pos then "monomorphization" else "parser")
        folded (Ast.show_type_expr ty) actual)))
    (List.rev !Types.parser_sizeof_folds)

let gen_program ?prog_types ?diagnostic_event_file prog =
  error_loc := None;
  let each f = List.iter (fun item -> within (Ast.toplevel_loc item) (fun () -> f item)) in
  current_runtime_bounds_key := "";
  address_taken_names := [];
  (* The declared-type phase is a required boundary: silently repairing an
     unresolved AST here would hide a caller that bypassed it. *)
  Declared_type_resolver.validate prog;
  (* GitHub issue #732: one ordinary variant per generic variant instance
     the checker saw, for layout. *)
  let prog = prog @ Generic_variant.instance_defs prog
                      (Type_inf.generic_variant_site_instances ()) in
  (* GitHub issue #326: dispose and recreate the_module itself before
     anything else, rather than trying to reset the per-program Hashtables
     in place. bin/main.exe only ever reaches this function once per
     process, so this is a no-op there beyond destroying an empty module,
     but test/test_takibi.ml calls gen_program hundreds of times in one
     process; a persistent module made every declared function/global name
     process-global for the whole test run. That in turn meant `functions`
     (declare_func's "already declared" guard, keyed by bare name) had to
     stay unreset to avoid llvm's declare_function returning a bitcast for
     a same-name-different-signature redeclaration -- which then silently
     starved func_ret_ast_types/func_param_ast_types of updates for any
     name reused with a different arity across two tests (the exact
     `Invalid_argument("List.iter2")` crash this issue reports). Disposing
     the module makes every compilation start from the same clean slate
     bin/main.exe always had, so no table needs a name-keyed "already
     declared" guard to survive across separate gen_program calls.
     Every Hashtbl below that can hold a value tied to the disposed module
     (an llvalue, or debug metadata built from a DIBuilder bound to it)
     MUST be reset here too, or it keeps a dangling handle into freed LLVM
     state. The purely-AST-typed tables (func_ret_ast_types,
     func_param_ast_types, struct_fields, struct_alignments,
     struct_is_packed, global_const_defs) hold no LLVM handle and so are
     not a correctness requirement, but are reset anyway to keep them
     bounded across a long test run instead of growing one stale entry per
     reused name forever. *)
  Llvm.dispose_module !the_module;
  the_module := create_module context "takibi_module";
  Hashtbl.reset functions;
  Hashtbl.reset global_vars;
  Hashtbl.reset extern_symbols;
  Hashtbl.reset func_ret_ast_types;
  Hashtbl.reset func_param_ast_types;
  Hashtbl.reset struct_lltypes;
  Hashtbl.reset struct_fields;
  Hashtbl.reset struct_alignments;
  Hashtbl.reset lowered_tuples;
  Hashtbl.reset struct_llvm_field_index;
  Hashtbl.reset struct_is_packed;
  Hashtbl.reset global_const_defs;
  Hashtbl.reset global_literal_array_initializers;
  Hashtbl.reset enum_underlying;
  Hashtbl.reset enum_variants_tbl;
  Hashtbl.reset enum_nonexhaustive;
  (* setup_target/enable_debug_info are one-way switches that may have run
     before this call (or before an earlier gen_program call, in the same
     process) -- both applied their state to the now-disposed module, so it
     must be reapplied to the fresh one. *)
  if !configured_target_triple <> "" then begin
    set_target_triple !configured_target_triple !the_module;
    set_data_layout !configured_datalayout_str !the_module
  end;
  if !debug_info_enabled then setup_debug_info_for_module ();
  current_program_types := prog_types;
  extern_names := Extern_call.declared prog;
  trap_sites := [];  (* fresh per compilation (and per unit test) *)
  Buffer.clear raw_asm_buf;
  unsafe_depth := 0;
  unsafe_use_marker := 0;
  unsafe_lint_active := false;
  unnecessary_unsafe_sites := [];  (* fresh per compilation (and per unit test), mirrors trap_sites *)
  Hashtbl.reset erased_view_names;
  Hashtbl.reset variant_defs;
  Hashtbl.reset generic_variant_cases;
  Hashtbl.reset variant_lltypes;
  Hashtbl.reset variant_cases_tbl;
  Hashtbl.reset noreturn_functions;
  (* Always-on watchdog for issue #326's bug class. Keeping this adjacent to
     the reset preamble makes deleting or forgetting any reset fail on the
     next compilation, before stale LLVM handles or name collisions are used. *)
  assert_codegen_table_empty "functions" functions;
  assert_codegen_table_empty "global_vars" global_vars;
  assert_codegen_table_empty "extern_symbols" extern_symbols;
  assert_codegen_table_empty "func_ret_ast_types" func_ret_ast_types;
  assert_codegen_table_empty "func_param_ast_types" func_param_ast_types;
  assert_codegen_table_empty "struct_lltypes" struct_lltypes;
  assert_codegen_table_empty "struct_fields" struct_fields;
  assert_codegen_table_empty "struct_alignments" struct_alignments;
  assert_codegen_table_empty "lowered_tuples" lowered_tuples;
  assert_codegen_table_empty "struct_llvm_field_index" struct_llvm_field_index;
  assert_codegen_table_empty "struct_is_packed" struct_is_packed;
  assert_codegen_table_empty "global_const_defs" global_const_defs;
  assert_codegen_table_empty "global_literal_array_initializers"
    global_literal_array_initializers;
  assert_codegen_table_empty "enum_underlying" enum_underlying;
  assert_codegen_table_empty "enum_variants_tbl" enum_variants_tbl;
  assert_codegen_table_empty "enum_nonexhaustive" enum_nonexhaustive;
  assert_codegen_table_empty "erased_view_names" erased_view_names;
  assert_codegen_table_empty "variant_defs" variant_defs;
  assert_codegen_table_empty "variant_lltypes" variant_lltypes;
  assert_codegen_table_empty "variant_cases_tbl" variant_cases_tbl;
  assert_codegen_table_empty "noreturn_functions" noreturn_functions;
  List.iter (function
    | ViewDef (name, _, _, _, _) -> Hashtbl.replace erased_view_names name ()
    | VariantDef (name, _, cases, _, _) -> Hashtbl.replace variant_defs name cases
    | GenericVariantDef (name, params, _, cases, _, _) ->
        Hashtbl.replace generic_variant_cases name (params, cases)
    | ExternFuncDef (name, _, _, Some effects, _)
      when List.mem "noreturn" effects ->
        Hashtbl.replace noreturn_functions name ()
    | _ -> ()) prog;
  (* Pass 0a: enums and opaque structs do not depend on aggregate layout. *)
  List.iter (function
    | OpaqueStructDef (name, _, _, _) ->
        Hashtbl.add struct_lltypes name (named_struct_type context name)
    | EnumDef (name, ty_opt, variants, is_ne, _) ->
        let underlying = match ty_opt with Some t -> t | None -> TypeU32 in
        (* Fault control only (GitHub issue #1574): a u16 enum lowered as
           u32, mirrored in type_layout. *)
        let underlying =
          if !Range_obligation.fault_layout_shapes && name = "Skew1574Enum"
          then TypeU32 else underlying in
        let resolved = Const_env.enum_values underlying variants in
        Hashtbl.add enum_underlying    name underlying;
        Hashtbl.add enum_variants_tbl  name resolved;
        Hashtbl.add enum_nonexhaustive name is_ne
    | _ -> ()
  ) prog;
  let register_struct name fields is_packed align_opt =
    let field_lltys = List.map (fun (_, ty) -> ltype_of_ast ty) fields
                      |> Array.of_list in
    (* Fault control only (GitHub issue #1546): a common-mode layout error.
       The first field is lowered one byte wider than declared, so every
       later offset grows by one in the LLVM type itself. *)
    if !Range_obligation.fault_lowered_offset
       && (name = "Skew1546Both" || name = "Skew1546Wide")
       && Array.length field_lltys > 0 then
      field_lltys.(0) <- array_type (i8_type context)
          (1 + Int64.to_int (Llvm_target.DataLayout.abi_size field_lltys.(0)
                               (Option.get !target_data)));
    (* Fault control only (GitHub issue #1564): usize fields lowered as
       32-bit on every target, a common-mode pointer-width error. *)
    if !Range_obligation.fault_pointer_width
       && (name = "Skew1564" || name = "Skew1564Packed") then
      List.iteri (fun i (_, ty) ->
        if ty = Ast.TypeUsize then field_lltys.(i) <- i32_type context) fields;
    (* Fault control only (GitHub issue #1574): Skew1574Aligned loses its
       declared align(N), and Skew1574Fn's function pointer is lowered
       64-bit; type_layout mirrors both. *)
    let align_opt =
      if !Range_obligation.fault_layout_shapes && name = "Skew1574Aligned"
      then None else align_opt in
    (* Fault control only (GitHub issue #1580): a 64-bit SrcLoc field and
       a slice whose length is 64-bit. *)
    if !Range_obligation.fault_more_layouts
       && (name = "Skew1580Loc" || name = "Skew1580Slice") then
      List.iteri (fun i (_, ty) ->
        match ty with
        | Ast.TypeSrcLoc -> field_lltys.(i) <- i64_type context
        | Ast.TypeSlice _ ->
            field_lltys.(i) <- struct_type context
                [| pointer_type context; i64_type context |]
        | _ -> ()) fields;
    if !Range_obligation.fault_layout_shapes && name = "Skew1574Fn" then
      List.iteri (fun i (_, ty) ->
        match ty with
        | Ast.TypeFn _ -> field_lltys.(i) <- i64_type context
        | _ -> ()) fields;
    let mk_struct fltys = if is_packed then packed_struct_type context fltys
                          else struct_type context fltys in
    (* GitHub issue #362: a struct's own `align(N)` has to survive being
       EMBEDDED, not only being a variable or an array element. LLVM takes
       a struct type's alignment from its members and has nowhere to
       record a declared one, so `struct A align(64)` lowered as
       `{i64, [56 x i8]}` has LLVM alignment 8, and a field of type `A`
       landed at offset 8 -- a silently misaligned DMA descriptor or
       cache-line-separated mailbox, which is the entire reason anyone
       writes align(N).

       So the layout is computed here and the padding emitted explicitly,
       rather than deferred to LLVM. This mirrors what lib/type_layout.ml
       already computed for the same struct, which is why the two used to
       disagree about sizeof (40 vs 64 for the issue's example); after
       this they agree, and type_layout was the one that had been right.

       Alignment also PROPAGATES: a struct containing a 64-aligned member
       is itself 64-aligned, or placing it at offset 8 would misalign that
       member. `struct_alignments` therefore records the effective
       alignment rather than only a declared one, which is what carries
       the property up through nesting. *)
    (* Does this struct's layout actually differ from the one LLVM would
       produce on its own? It does exactly when something asks for more
       alignment than its type naturally has: a member whose own type
       carries align(N) (directly or inherited), or this struct's declared
       align(N) exceeding what its members give it. Everywhere else the
       computed offsets and LLVM's agree field for field, and the explicit
       members are pure ABI churn -- see the deferring branch below.
       explicit_members decides it. *)
    let explicit dl = explicit_members dl (mk_struct field_lltys)
        (List.map2 (fun (_, ty) llty -> ty, llty) fields
           (Array.to_list field_lltys)) align_opt in
    let (padded_lltys, llvm_index_of_field, effective_align) =
      match !target_data with
      | None | Some _ when is_packed ->
          (* packed means no inter-field padding, by definition. *)
          (field_lltys, Array.init (Array.length field_lltys) (fun i -> i),
           Option.value align_opt ~default:1)
      | None ->
          (field_lltys, Array.init (Array.length field_lltys) (fun i -> i),
           Option.value align_opt ~default:1)
      | Some dl -> match explicit dl with
      | Some layout -> layout
      | None ->
          (* Nothing here wants more alignment than LLVM already gives it,
             so LLVM's own implicit padding puts every field at exactly the
             offset this code would compute. Emitting that padding as
             members anyway is not a no-op: it changes the LLVM struct
             TYPE, and a by-value struct argument is lowered from the type.
             `DwarfPair { state: u8, count: u32 }` went from two registers
             to five -- one per member, padding bytes included -- which is
             how this was found, as three extra instructions in
             examples/dwarf_debug's prologue that pushed its GDB probe past
             the eight `stepi` it takes to reach the body.
             So: defer to LLVM unless deferring is what was wrong. *)
          (field_lltys, Array.init (Array.length field_lltys) (fun i -> i),
           max (Option.value align_opt ~default:1)
               (Llvm_target.DataLayout.abi_align (mk_struct field_lltys) dl))
    in
    let llty = match !target_data with
      | None -> mk_struct padded_lltys
      | Some dl -> with_tail_padding dl mk_struct padded_lltys effective_align
    in
    Hashtbl.add struct_lltypes name llty;
    Hashtbl.add struct_fields name fields;
    Hashtbl.add struct_is_packed name is_packed;
    Hashtbl.add struct_llvm_field_index name llvm_index_of_field;
    if effective_align > 1 then Hashtbl.replace struct_alignments name effective_align
  in
  (* A Slice 3 variant is a compact tagged aggregate in the semantic sense,
     but deliberately uses one LLVM field per runtime-bearing case for now:
     `{ i32 tag, payload0, payload1, ... }`.  This is target-independent,
     keeps every payload strongly typed, and avoids inventing an untyped byte
     union before Takibi has a settled ABI.  Erased view payloads and
     existential binders add no field; the existential body still does. *)
  let register_variant name cases =
    let runtime_fields = ref [] in
    let layouts = List.mapi (fun tag (cname, payload) ->
      let payload_field = match payload with
        | None -> None
        | Some schema ->
            let runtime_ty = runtime_payload_type schema in
            if is_erased_view_type runtime_ty then None
            else begin
              runtime_fields := !runtime_fields @ [runtime_ty, ltype_of_ast runtime_ty];
              Some (List.length !runtime_fields)
            end
      in
      (cname, {
        variant_tag = tag;
        variant_payload = payload;
        variant_payload_field = payload_field;
      })
    ) cases in
    (* Fault control only (GitHub issue #1580): a 64-bit tag. *)
    let tag_llty =
      if !Range_obligation.fault_more_layouts
         && (name = "Skew1580Variant"
             || name = Generic_variant.instance_name "Skew1580Gen" [Ast.TypeU8]
             || name = Generic_variant.instance_name "Place" [Ast.TypeU16])
      then i64_type context else i32_type context in
    (* GitHub issue #2075: a payload with a declared align(N) gets it. *)
    let (llty, member_of, align) =
      aggregate_layout ((TypeI32, tag_llty) :: !runtime_fields) in
    Option.iter (Hashtbl.replace struct_alignments name) align;
    Hashtbl.replace variant_lltypes name llty;
    Hashtbl.replace variant_cases_tbl name (List.map (fun (cname, layout) ->
      (cname, { layout with variant_payload_field =
                  Option.map (Array.get member_of) layout.variant_payload_field }))
      layouts)
  in
  (* Struct and variant layouts are registered in dependency order: a type
     is laid out after every type it holds by value, whatever order the
     program declares them in. A struct may hold a variant, a variant a
     struct, either one nested through the other at any depth. Pointers and
     function types hold no layout. A by-value cycle has no finite layout. *)
  refuse_llvm_callee_names prog;
  let layout_defs = Hashtbl.create 64 in
  List.iter (function
    | StructDef (name, fields, is_packed, align_opt, _, _)
    | OwnedStructDef (name, _, _, fields, is_packed, align_opt, _, _, _) ->
        Hashtbl.replace layout_defs name
          (`Struct (fields, is_packed, align_opt))
    | VariantDef (name, _, cases, _, _) ->
        Hashtbl.replace layout_defs name (`Variant cases)
    | _ -> ()) prog;
  let rec held_by_value acc = function
    | TypeNamed n | TypeIndexed (n, _) -> n :: acc
    | TypeVariant (n, _, targs) -> Generic_variant.instance_name n targs :: acc
    | TypePtr _ | TypeFn _ | TypeSlice _ | TypeAlignedPtr _ -> acc
    | TypeIo t | TypeArray (t, _) | TypeRefined (_, _, t, _)
    | TypeMultiple (_, t) | TypeSingleton (t, _) | TypeExists (_, _, t) ->
        held_by_value acc t
    | TypeTuple ts -> List.fold_left held_by_value acc ts
    | _ -> acc
  in
  let layout_deps = function
    | `Struct (fields, _, _) ->
        List.fold_left (fun acc (_, ty) -> held_by_value acc ty) [] fields
    | `Variant cases ->
        List.fold_left (fun acc (_, payload) -> match payload with
          | None -> acc
          | Some schema -> held_by_value acc (runtime_payload_type schema))
          [] cases
  in
  let layout_state = Hashtbl.create 64 in
  let rec register_layout name =
    match Hashtbl.find_opt layout_state name, Hashtbl.find_opt layout_defs name with
    | Some `Done, _ | _, None -> ()
    | Some `Visiting, _ ->
        raise (Error (Printf.sprintf
          "type '%s' holds itself by value; a by-value cycle has no layout" name))
    | None, Some def ->
        Hashtbl.replace layout_state name `Visiting;
        List.iter register_layout (List.rev (layout_deps def));
        (match def with
         | `Struct (fields, is_packed, align_opt) ->
             register_struct name fields is_packed align_opt
         | `Variant cases -> register_variant name cases);
        Hashtbl.replace layout_state name `Done
  in
  each (function
    | StructDef (name, _, _, _, _, _)
    | OwnedStructDef (name, _, _, _, _, _, _, _, _)
    | VariantDef (name, _, _, _, _) -> register_layout name
    | _ -> ()) prog;
  (* Pass 1: register all globals and function signatures. Functions first: a
     global may start with the address of one declared after it (#2272). *)
  let signatures, others = List.partition (function
    | FuncDef _ | ExternFuncDef _ -> true | _ -> false) prog in
  each (function
    | FuncDef fdef when Initializer_function.is fdef -> ()  (* no run-time code *)
    | FuncDef fdef                    -> declare_func ?prog_types fdef
    | ConstDef (name, ty, expr, loc) ->
        gen_global ?prog_types name (Some ty) (Some expr) None false loc
    | LetDef (name, ty_opt, expr_opt, align_opt, is_mutable, _, loc) ->
        gen_global ?prog_types name ty_opt expr_opt align_opt is_mutable loc
    | ExternFuncDef (name, params, ret_ty, effects, _) ->
        if not (Hashtbl.mem functions name) then begin
          let param_ast = List.map (fun (_, t) ->
            resolve_special_type
              (match t with Some t -> t | None -> TypeI32)) params in
          let param_lls = param_ast
            |> List.filter (fun t -> not (is_erased_view_type t))
            |> List.map ltype_of_ast |> Array.of_list in
          let ret_ast = resolve_special_type
            (match ret_ty with Some t -> t | None -> TypeVoid) in
          let ret_ll    = ltype_of_ret_ast ret_ast in
          let ft        = function_type ret_ll param_lls in
          let f         = declare_function name ft !the_module in
          (match effects with
           | Some effects when List.mem "noreturn" effects ->
               add_function_attr f
                 (create_enum_attr context "noreturn" 0L) AttrIndex.Function
           | _ -> ());
          Hashtbl.add functions name (ft, f);
          Hashtbl.add func_ret_ast_types name ret_ast;
          Hashtbl.add func_param_ast_types name param_ast
        end
    | ExternSymbolDef (name, _) ->
        if not (Hashtbl.mem extern_symbols name) then begin
          (* Opaque i8: there is no Takibi type for the pointee, only its
             address. declare_global (as opposed to define_global) leaves it
             external, to be resolved against the assembly/linker-defined
             symbol of the same name at link time. *)
          let g = declare_global (i8_type context) name !the_module in
          Hashtbl.add extern_symbols name g
        end
    | StructDef _ -> ()
    | OwnedStructDef _ -> ()
    | OpaqueStructDef _ -> ()
    | ViewDef _ -> ()
    | EnumDef _   -> ()
    | VariantDef _ | GenericVariantDef _ -> ()
    | UseDef _    -> ()
    | VectorTableDef _ -> ()
    | ExceptionEntryDef _ -> ()
    | ExceptionRestoreDef _ -> ()
    | GenericStructDef _ | ProtocolDef _ -> ()
    (* GitHub issue #207: an uninstantiated generic template never reaches
       codegen. Monomorphize.run (once it exists) strips these out of prog
       entirely before this pass runs; until then, this is just a no-op so
       a program containing one still compiles. *)
  ) (signatures @ others);
  Option.iter (fun file -> check_diagnostic_event_ids file prog) diagnostic_event_file;
  (* GitHub issue #344: static_assert runs here, between the two codegen
     passes -- late enough that monomorphize.ml has substituted every
     generic type parameter and the target data layout that sizeof reads is
     configured, early enough that a failed assertion aborts before any
     function body is emitted. `prog` at this point holds one FuncDef per
     INSTANTIATION, so a generic function's assertion is checked once per
     concrete type it is used at, and not at all if it is never used. *)
  static_assert_failures := [];
  List.iter (function
    | FuncDef fdef -> check_static_asserts_stmts fdef.body
    | _ -> ()
  ) prog;
  (match !static_assert_failures with
   | [] -> ()
   | failures ->
       let n = List.length failures in
       raise (Error (Printf.sprintf "%s\n%d static assertion(s) failed"
         (String.concat "\n" failures) n)));
  check_parser_sizeof_folds ();
  (* Pass 2: generate function bodies *)
  each (function
    | FuncDef fdef when Initializer_function.is fdef -> ()
    | FuncDef fdef    -> ignore (gen_func ?prog_types fdef)
    | ConstDef _      -> ()
    | LetDef _        -> ()
    | ExternFuncDef _ -> ()
    | ExternSymbolDef _ -> ()
    | StructDef _     -> ()
    | OwnedStructDef _ -> ()
    | OpaqueStructDef _ -> ()
    | ViewDef _ -> ()
    | EnumDef _       -> ()
    | VariantDef _ | GenericVariantDef _ -> ()
    | UseDef _        -> ()
    | VectorTableDef (entries, _) -> gen_vector_table entries
    | ExceptionEntryDef (name, fields, _) ->
        let frame = ref "" and dispatch = ref "" and tail = ref None
        and before = ref None
        and after_switch = ref None in
        let guard_shift = ref None and guard_stack = ref None
        and guard_handler = ref None and dispatch_stack = ref None
        and syscall_cpu = ref None and user_cs = ref None
        and user_ss = ref None in
        List.iter (function
          | ("frame", v) -> frame := v
          | ("dispatch", v) -> dispatch := v
          | ("tail", v) -> tail := Some v
          | ("before", v) -> before := Some v
          | ("after_switch", v) -> after_switch := Some v
          | ("dispatch_stack", v) -> dispatch_stack := Some v
          | ("stack_guard_shift", v) -> guard_shift := Const_env.find v
          | ("stack_guard_stack", v) -> guard_stack := Some v
          | ("stack_guard_handler", v) -> guard_handler := Some v
          | ("syscall_cpu", v) -> syscall_cpu := Some v
          | ("user_cs", v) -> user_cs := Const_env.find v
          | ("user_ss", v) -> user_ss := Const_env.find v
          | _ -> ()) fields;
        let guard = match (!guard_shift, !guard_stack, !guard_handler) with
          | (Some sh, Some st, Some h) -> Some (sh, st, h)
          | _ -> None
        in
        let syscall = match (!syscall_cpu, !user_cs, !user_ss) with
          | (Some cpu, Some cs, Some ss) -> Some (cpu, cs, ss)
          | _ -> None
        in
        gen_exception_entry name !frame !dispatch !tail !before !after_switch guard !dispatch_stack syscall
    | ExceptionRestoreDef (name, fields, _) ->
        let frame = ref "" and after_switch = ref None in
        List.iter (function
          | ("frame", v) -> frame := v
          | ("after_switch", v) -> after_switch := Some v
          | _ -> ()) fields;
        gen_exception_restore name !frame !after_switch
    | GenericStructDef _ | ProtocolDef _ -> ()
  ) prog;
  if Buffer.length raw_asm_buf > 0 then
    set_module_inline_asm !the_module (Buffer.contents raw_asm_buf);
  mmu_off_roots := List.filter_map (function
    | FuncDef fdef when (match fdef.effects with
                         | Some effects -> List.mem "mmu_off" effects
                         | None -> false) -> Some fdef.name
    | _ -> None) prog;
  if starts_with (target_triple !the_module) "aarch64" then
    apply_mmu_off_strict_align ();
  if Target_info.amd64_kernel_codegen (target_triple !the_module) then
    apply_amd64_kernel_codegen ();
  mark_no_c_library ();
  if !frame_pointers_enabled then
    iter_functions (fun fn ->
      add_function_attr fn
        (create_string_attr context "frame-pointer" "all")
        AttrIndex.Function;
      if not (is_declaration fn) then set_section ".text.takibi" fn
    ) !the_module;
  if !function_sections_enabled then begin
    let text = if !frame_pointers_enabled then ".text.takibi" else ".text" in
    iter_functions (fun fn ->
      if not (is_declaration fn) then
        set_section (text ^ "." ^ value_name fn) fn
    ) !the_module;
    iter_globals (fun g ->
      if not (is_declaration g) && value_name g <> "" then begin
        let init = global_initializer g in
        let kind =
          if is_global_constant g then ".rodata"
          else match init with
            | Some c when is_null c || is_undef c -> ".bss"
            | _ -> ".data" in
        set_section (kind ^ "." ^ value_name g) g
      end
    ) !the_module
  end;
  assert_trap_accounting_consistent ();
  (* Resolve any deferred/forward-referenced DI metadata. Must run after every
     gen_func call above, before the module is optimized or emitted to an object. *)
  (match !dibuilder_opt with
   | Some dib -> Llvm_debuginfo.dibuild_finalize dib
   | None -> ())
