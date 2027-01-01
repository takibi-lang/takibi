# Compiler library

These instructions apply to compiler implementation work under `lib/`.

## Synchronized implementations

`type_inf.ml` and `llvm_gen.ml` independently derive several properties,
including `sizeof`/`offsetof`, literal materialization, and struct field
indexing. A change to one often requires the corresponding change in the
other; `scripts/check_compiler_sync_rules.py` checks declared pairs.

Struct layout has three implementations: `type_layout.ml`, LLVM generation's
size computation, and LLVM DataLayout. Preserve agreement between all three;
`Type_layout.check_against_codegen` rejects divergence.

Because inter-field alignment padding is emitted as explicit members, a
declared field position is not an LLVM member position. Every path from a
field name to a member index must go through `struct_llvm_field_index`:
`field_info` and its callers, the runtime struct-literal initializer, the
constant struct-literal evaluator, the struct-layout reporter behind
`--facts structs.tsv`, and the DWARF member-offset loop. A new path that
skips the mapping breaks struct literals long before anyone notices an
offset. `alignof` reports the effective alignment rather than the ABI
alignment, because LLVM has nowhere to record a declared `align(N)`, and
alignment propagates outward from a member to its containing struct,
variant or tuple. `explicit_members` lays out all three, `tuple_members` maps
a tuple component to its LLVM member, and storage of any type takes its
alignment from `storage_align` (#2075).

Struct offsets are the ABI; the LLVM member list is not. A by-value argument
is nevertheless lowered from the member list, so materializing padding as
members changes calling conventions while changing no offset. Emit padding
only where it changes an offset. When changing struct lowering, inspect the
emitted argument registers and prologue, not only `sizeof` and `offsetof`.

## AST identity after type checking

`Local_bindings` keys statement binders and expression uses by physical
object identity. Codegen reuses the resolution saved during type checking.
Even a structurally identical copy with the same source location loses
the lookup. Finish AST rewrites before type checking, or rerun type checking
and its dependent analyses on the rewritten program before codegen.

A missing declaration entry can also mean the resolver never registered that
statement. If an entry exists but a requested slot is missing, compare the
resolver's binder order with what codegen requests. Match arm binders use the
separate match location and arm index key.

## Adding a type the compiler did not have

Exhaustiveness checking catches a forgotten case, never a case handled with
the wrong semantics. Two distinct checklists apply.

For a new primitive integer type that deliberately does not unify with an
existing one:

- binary-operation codegen does not thread a type hint to literal operands, so
  a type-specific literal transform must be applied at the operation site, not
  only in the generic literal case;
- range-proving optimizations tied to a specific operator may be sound for
  ordinary integers and unsound for the new type; re-derive each one's
  justification against what the new bit pattern means;
- any "value arrives at a fixed arithmetic width" helper needs the type added
  explicitly, because a wildcard fallback produces mixed-width IR that fails
  only when real code runs;
- compile-time `sizeof` and `offsetof` exist in several independent duplicated
  copies across `parser.mly`, `type_inf.ml`, and `llvm_gen.ml`, and a fix
  applied to one looks complete while the others still reject the type;
- literal materialization likewise has a separate evaluator for global and
  constant initializers. Grep every site that turns a literal into an LLVM
  constant, not only the one already being edited. Comparisons resolve a
  constant back to its literal inline, so a bug here can stay invisible until
  the first assignment of such a constant into a field.

For any new type an integer literal must not inhabit (an opaque scalar such
as `SrcLoc`, an aggregate): `infer_expr` types `IntLit` as a fresh variable,
which unifies with anything, so `return 5;` from a `-> T` function type-checks
unless `type_inf.ml`'s `check_integer_literal_target_shape` names `T`. Add its
arm, and an Alcotest case per literal position (return, `let`, argument,
struct literal field, assignment); #1024 found `SrcLoc` accepting `5` this way.
`open_number_error` judges the same literal by its final type when a name, an
operator, a tuple or a payload stands between it and the use (#2145). An
operator that can return an open type must be in `record_open_number`.

A rule may read a type once, where it meets the expression, although a later
statement can still settle it. `infer_program` notes each binding that is open
when it is bound (`settle_binding`, `note_open_binding`). If one settles to
anything but a native integer, it checks the program again with the settled
types at the bindings, and refuses what is open even then (#2353 to #2358).
So a new rule needs no deferred copy, but a new binding form must call one of
the two functions before any rule sees its type. State that one check leaves
for the next must be cleared in `reset_compilation_state`.

Code generation does not guess the type of an operand made of literals.
Inference records the type that an operator, `min` or `max` computes at in
`operand_bases`, and `operand_base` in `llvm_gen.ml` reads it (#2350, #1175).
The operands of an operator whose type is still open are in `open_operands`:
they get the base type of the result later, but not its range (#2314).

What a type claims beyond its bytes is decided in one place,
`byte_claim.ml`: whether every byte pattern is a value, whether zero bytes
are, and whether the storage holds a permission or a publish record. A new
operation that changes the type of memory (a cast, a view, a built-in over a
region) asks it, and does not carry a list of its own. It names every
`Ast.type_expr` constructor, and a missing one is a build error.

For a new wrapper or pointer-shaped `Ast.type_expr` constructor, check
`type_inf.ml`'s core type matches, which the compiler checks for
exhaustiveness; `llvm_gen.ml`'s `Ast.type_expr` matches, which it does not;
and `monomorphize.ml`'s pre-typecheck generic inference, which works on raw
syntactic shape and is likewise unchecked.

Exercise a new type end to end through a `linux_user/` program, and through
real kernel code when it will appear inside a `packed` struct, rather than
relying on a clean `dune build`.

When unsure whether a new type should unify implicitly, start strict.
Loosening later deletes now-redundant casts incrementally; tightening later is
a simultaneous breaking change across every call site.

Routing a new caller through a shared checking function can let the accepted
program set outpace what code generation supports. Confirm codegen handles
every construct the newly shared path now admits.

When a change to `type_inf.ml` alters what can be proven, add a codegen-level
regression test that consumes the new proof through an index or indexed
assignment, not only through a function call: call arguments read the resolved
type environment directly, while indexing goes through code generation's own
separate re-derivation.

## Catch-all arms and dropped types

An arm `| _ -> false` in a match on a type, an expression or the IR answers
for every form that nobody named, and `TypeVariant (name, _, _)` drops the
types inside. `make compiler-matches-check` (in `make langcheck`, #2450) counts
both for each file in `scripts/compiler_match_ledger.tsv`; the counts only
fall, and a new file starts at zero. Name the forms. When the answer does hold
for every form, say why in the pattern, and the arm is not counted:

```ocaml
| (TypeRef _ | TypeRefMut _) [@catch_all "the claim is about the pointer"] -> ...
```

After a count fell, and after a join of two branches,
`python3 scripts/buildcheck_compiler_matches.py --renew` writes the record.
The files go to zero in the order that `--order` prints.

## Facts about a named value

A fact learned from a condition or a call and kept under a variable's name
must also end when the variable is written without being named: through a
pointer made earlier, or by a callee. Do not write another scan for this.
`Runtime_bounds.address_taken_names` is the function's list of such names,
held in `address_taken_names` by `type_inf.ml` and by `llvm_gen.ml`, and
`is_mutable_global` covers globals. A new kind of fact consults both and
adds a rejection test for a pointer made before the condition (GitHub issue
#1714; `docs/MEMORY_MODEL.md`, F1, F2 and F4).

## Evaluation order

`Ast.operands` lists the operands of an operation in the order they run. An
analysis walks them in that order and judges an operand again when the
operation uses it, after the last one. In the ownership pass `check_operands`
does both; a new operation uses it and does not walk its operands by hand.
`init_flow.ml` has its own walk and must follow the same order. A new form
adds a program to the `operand-order` tests whose later operand releases or
initializes what an earlier one uses (GitHub issue #2256).

## Function values

A rule that finds the callee by name does not see a call through a value.
`Function_value` classifies every part of a declaration, and
`Effect_rules.as_value` every effect word: a caller must obey it (the function
is refused as a value), the function type carries it, or it asks nothing of a
caller. A new field of `Ast.func`, a new `type_expr` and a new effect do not
compile until they are classified. A contract kept outside the record, in a
side table or inferred from the body, is not covered by that: add it to
`Function_value.demands`, or refuse its functions at
`Type_inf.function_value_sites`, in the same change (GitHub issue #2236).

## Diagnostics

A construct the compiler can establish is invalid, dangerously ambiguous,
redundant at a trust boundary, or contrary to a maintained invariant is a
compile error by default. Do not introduce warnings as a migration mechanism
for in-repository callers. A warning requires a concrete legitimate program
that rejection would exclude and repo-wide evidence that false positives are
understood. Prefer no diagnostic until the analysis is precise enough.

When language behavior changes, update `SPEC.md` in the same change and add
the appropriate compiler tests. Use the `add-takibi-test` skill to select the
test tier.

## Target limitations

- Literal shift amounts are checked against the actual LLVM operand width and
  rejected when out of range. Preserve the narrow-integer widening behavior:
  narrow non-literal operands execute as i32, so literal siblings must not be
  materialized at an incompatible i8 or i16 width.
- `interrupt_wait` and `interrupt_notify` are instructions on ARM/AArch64. On
  riscv32 and an AMD64 kernel target `event_call.ml` turns them into calls of
  the program's `arch_event_wait` and `arch_event_notify` before type inference
  (#85, #2700), so no later stage needs a case for them there. riscv64 and
  hosted x86-64 must reject them until an equally race-free retained-event
  protocol exists; a bare `hlt` or `wfi` is not equivalent.
- RISC-V has no lowering for `dma_prepare_tx`, `dma_prepare_rx`, or
  `dma_finish_rx`. Reject these operations instead of silently lowering them
  to a barrier. AArch64 uses real VA-range cache maintenance.

Language-level limitations belong in `SPEC.md`; historical investigations
belong in `HISTORY.md`, not in this file.
