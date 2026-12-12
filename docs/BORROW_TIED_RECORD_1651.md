# Shared borrow of a tied record (#1651): design proposal

Status: D64 stage 1 implemented (option A); see "Measured" at the end.
D50 had deferred the issue; #1650 and #1656 showed that the remaining
exec-chain stack is the by-value record copies this issue removes.

## Today's rule

`&x` where `x` is a local whose value carries an authority or stack tie
(for example a `DistroElfLoadPlan`, whose `image: []u8` borrows the exec
windows) is refused by `require_no_taint_address` (lib/type_inf.ml, the
`Ast.AddrOf` case of the body check; SPEC.md "Indirect local storage
rejected"). The reason given there: a pointer to the slot would let a write
replace the tied field behind the direct-local taint domain's back. So the
exec chain passes `ExecImageResolveResult` (200 B), `Ext2ExecImage` (96 B)
and `DistroElfLoadPlan` (80 B) by value at every level.

## Proposed rule (option A, recommended)

A shared, call-scoped re-borrow of a tied local:

1. `&x` or `&x.f...` of a tied local `x` is accepted only as a direct call
   argument whose parameter is `borrow &T` (shared, non-retaining). Not in a
   `let`, a return, a store, an aggregate literal, a `borrow &mut T`
   parameter, an `extern fn` or an indirect call.
2. The argument's tie is `taint(x)` plus `x`'s stack origin. It joins the
   call's pending region arguments, so an earlier or later argument of the
   same call that would consume or release one of those authorities is
   refused, exactly as for a tied slice argument today.
3. `x`'s type must hold no affine/linear/indexed-owner component (plain
   data, slices and non-resource pointers only); `DistroElfLoadPlan`,
   `Ext2ExecImage` and `DynamicExt2ExecImages` qualify.
4. Callee side, a `borrow &T` parameter already seeds a fresh tie; field
   reads of a slice or pointer keep it, scalar reads drop it. Add the same
   call-argument re-borrow for a parameter's fields: `&p.f` of a
   `borrow &T` parameter forwarded to another `borrow &U` parameter. Loading
   the whole aggregate (`*p`) stays refused
   (`require_no_region_aggregate_load`).

## Soundness argument

- Lifetime: the pointer exists only as an argument. The callee's
  `borrow &T` contract (body-verified, or the trusted builtin set) does not
  retain it, so it dies at the call's return; `x` is a caller local that
  is live for the whole call and cannot be moved by the call (a shared
  argument does not consume it).
- No hidden write: the refusal today guards against a write through the
  slot pointer replacing a tied field. A `&T` (not `&mut T`) pointer admits
  no write, so `taint(x)` stays exact; `&mut` of a tied local stays refused.
- Authority still live: every origin in `taint(x)` is part of the
  argument's tie, so the existing pending-argument check keeps those
  authorities (the exec windows, a guard) from being ended while the
  callee runs; after the call nothing refers to the pointer.
- Escape in the callee: anything the callee derives from `p.image` keeps
  the parameter's tie and cannot be returned, stored or forwarded to a
  retaining parameter -- the existing borrow-body rules, unchanged.
- No resources behind it: rule 3 means duplication of a shared view cannot
  duplicate an obligation.

What A does not do: track a pointer to a tied local across statements
(`let r = &x;`), mutable re-borrows, or component-shaped ties. Those remain
the "weeks" extension D50 describes (options B and C below).

## Kernel sites that would switch

On the deepest path (kernel_syscall_subset_probe >
syscall_vectored_connected_read_probe > exec):

| function | by-value parameter today | becomes |
|---|---|---|
| kernel_process_child_exec_reserved (kernel/init/exec.tkb) | `resolved: ExecImageResolveResult` (200 B) | `borrow &Ext2ExecImage` / `borrow &DynamicExt2ExecImages` (8 B), see Q2 |
| kernel_process_child_exec_commit | `resolved: ExecImageResolveResult` (200 B) | same |
| process_image_pair_map_ext2_in_root (kernel/mm/process_image.tkb) | `primary`, `interpreter: DistroElfLoadPlan` (2 x 80 B) | `borrow &DistroElfLoadPlan` x 2 |
| process_image_pair_probe | `primary`, `interpreter` (2 x 80 B) | same |
| process_image_map_segments | `plan: DistroElfLoadPlan` (80 B) | same |
| process_image_exec_bound_pair / _static, process_image_pair_finish | plans by value | same (off the deepest frame or shallow) |

## Expected gain (estimate, not measured)

AAPCS64 passes an aggregate over 16 B through a caller-made copy, and the
callee's SSA aggregate extraction often spills it again. Argument copies
alone on the path: 200 + 200 + 160 + 160 + 80 = 800 B; with the observed
second copies (#1650: prepare_with 1008 B, reserved 528, commit 688,
pair_map 608) about 1.0 to 1.4 KiB of the release deepest path (QEMU 7936,
RPi5 7824), i.e. 13 to 18 percent, and more in debug. That is 4 to 5 times
the stack-depth MARGIN (256 B), which neither #1656 experiment reached.
A measurement needs the checker change itself (refused today), so it is the
first step of an implementation slice, not of this design slice.

## Questions for the maintainer

Q1. Scope of the rule.
- A: call-argument shared re-borrow only (above). Small: one checker site
  plus the callee field re-borrow; SPEC.md paragraph; negative tests for
  `let r = &x`, `&mut x`, return, store, retaining parameter, consuming a
  sibling argument. Estimate: days, not weeks.
- B: A plus `let r: &T = &x;` tracked as a directly tracked local with
  `taint(x)` (and `x` frozen while `r` is live). More general, needs a
  liveness notion for `r` the checker does not have.
- C: component-shaped region tracking (Rust-like lifetimes in structs).
  Weeks; D50's estimate.
- D: keep deferred.
Recommendation: A. It covers every kernel site found, reuses the existing
pending-argument and borrow-body machinery, and adds no new tracked state.

Q2. The variant argument. `resolved` is an `ExecImageResolveResult`; a
reference to a variant needs match-by-reference, which Takibi lacks.
- (i) Kernel restructure: prepare_with keeps the match and calls
  static/dynamic variants of reserved/commit with `&image` or `&images`.
  No language change beyond A; some code duplication in reserved/commit.
- (ii) Add match through `borrow &Variant` with payload re-borrows.
  A second language change.
Recommendation: (i).

Q3. Does this meet a D50 re-evaluation trigger? The budgets are met today;
trigger (a) (a budget that cannot be met) has not fired, but #1656 showed
no other lever reaches even one MARGIN on this path. Options: reopen now
under A, or keep deferred with this design recorded. Recommendation: reopen
under A if RV32 (smaller kernel stacks) is on the near roadmap; otherwise
record and defer.

D64 answered: A now, Q2 (ii) with stage 2, start now.

## Measured (stage 1, D64)

Implemented as option A (lib/type_inf.ml, `shared_record_borrow` in the
call-argument check). Switched to `borrow &DistroElfLoadPlan`:
process_image_pair_map_ext2_in_root, process_image_pair_probe,
process_image_map_segments, and the callees they forward the plan to
(process_image_pair_finish, process_image_load_page(_ext2),
process_dynamic_prepare_stack, distro_elf_plan_segment). exec_reserved and
exec_commit wait for stage 2 (match through a reference).

Rule 3 (no resource part) is also enforced earlier by existing type rules:
`&T` wraps only a plain struct, and a struct field cannot hold a linear,
affine, must-use or indexed value. The checker's own predicate is kept as
a second line.

| | before | after | delta |
|---|---|---|---|
| deepest path, QEMU release | 7936 | 7392 | -544 |
| deepest path, RPi5 release | 7824 | 7280 | -544 |
| deepest path, RPi5 debug | 11920 | 11488 | -432 |
| deepest path, QEMU debug (old budget base) | 12064 | 11584 | -480 |
| sum of frames, QEMU release | 276496 | 275424 | -1072 |
| sum of frames, RPi5 release | 284576 | 283520 | -1056 |
| sum of frames, RPi5 debug | 599088 | 597760 | -1328 |
| text, QEMU main.o | 934860 | 933716 | -1144 |
| text, RPi5 main.o | 4319630 | 4318502 | -1128 |

Against the 1.0 to 1.4 KiB estimate: the release deepest path fell by
544 B, about half the low end. The estimate also counted exec_reserved and
exec_commit (2 x 200 B argument copies plus their second copies), which stay
by value until stage 2. 544 B is about two stack-depth MARGINs. The frame
sum fell by about the estimated amount (1.0 to 1.3 KiB), but spread over
frames that are not all on the deepest path.

Linked kernels, `scripts/space_delta.py origin/main` (base c15dfd71e):

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 931940 | 930836 | 4327152 | 4326024 |
| data | 4728 | 4728 | 5704 | 5704 |
| bss | 1376256 | 1376256 | 1871872 | 1875968 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

No data, BSS or read-only symbol changed size. The RPi5 bss figure moves by
one page with no symbol change and no usable_ram_start change: section
alignment after the text shrink, not new state. The kernel memory map check
passes.
