# Matching a variant through a shared reference (#1651, D64 stage 2): design

Status: implemented. D67 chose Q1 (a), Q2 yes, and Q3 exec first; see
"Measured" at the end. Stage 1 (call-scoped `&x` of a tied record,
docs/BORROW_TIED_RECORD_1651.md) landed earlier.

## Target

kernel/init/exec.tkb passes `resolved: ExecImageResolveResult` (200 B, a
`must_use variant` with payloads `Ext2ExecImage` and
`DynamicExt2ExecImages`, both tied to the exec metadata windows) by value
from prepare_with to exec_reserved to exec_commit. D64 Q2 (ii): these take
`resolved: borrow &ExecImageResolveResult` and match through it; no
static/dynamic split of the functions.

## What the language lacks today

1. `&V` of a variant: `&T` accepts any named type syntactically, but no rule
   covers matching through it, and stage 1 refuses a must_use variant
   (rule 3: no must-use part).
2. Match through a reference: a payload binding is a by-value copy, and a
   copy of a tied aggregate out of borrowed storage is refused
   (`require_no_region_aggregate_load`). So the payload must bind as a
   reference into the variant's storage.

## Proposed rule

R1. `match *p { V::Case(x) => ... }`, where `p: borrow &V` (a parameter or
    a stage-1 call argument), binds each payload `x` as `&Payload`, a
    pointer into the variant's payload, with no copy. Unit cases are
    unchanged.
R2. `x` carries `p`'s tie and is arm-scoped: it may be read (`x.f`), passed
    to a `borrow &U` parameter (`x` or `&x.f`), or matched again through
    R1. It cannot be returned, stored, bound by `let`, placed in an
    aggregate, or passed to a retaining parameter. These are the existing
    borrow-body rules applied to the arm.
R3. Payloads with a resource part (affine, linear, must-use, indexed
    owner, view) are refused. A shared view cannot move or discharge them.
R4. Lending a `must_use` variant by `&v` (stage 1 call argument) is
    accepted when the payloads satisfy R3. The lend does not discharge the
    obligation: the owner must still match or transfer `v` afterwards. Only
    the owner's own match or move counts as handling it.
R5. Exhaustiveness is unchanged. `match *p` yields a value like any match.

Codegen: the binding is a GEP to the payload field of the variant's storage.
The tag read is a load through `p`. No aggregate load.

## Questions for the maintainer

Q1. Syntax of the binding.
- (a) `match *p { V::Case(x) => ... }` binds `x: &Payload` implicitly
  (recommended). The `*p` says "through the pointer". Diagnostics and
  hover show `&Payload`.
- (b) An explicit pattern marker, `V::Case(&x)`. More explicit, but it adds
  a pattern form the parser does not have and that no other construct uses.
- (c) A builtin like `place_borrow`, for example `match ref_borrow(p)`.
  Consistent with #744, but heavier at every site.
Recommendation: (a).

Q2. R4, lending a must_use variant without discharging it. Needed for
exec: `resolved` is must_use. The alternative is to drop `must_use` from
ExecImageResolveResult, which weakens the handling check at its other
callers. Recommendation: accept R4.

Q3. Scope of stage 2. D64 also lists block-scoped `let r = &x` borrows
(stage 2, with `x` frozen while `r` lives). Exec needs only R1-R5, and none
of these needs a liveness notion for `let`. Recommendation: implement R1-R5
and the exec switch first, and leave `let` borrows as a separate stage-2
slice when a site needs them.

Expected gain (estimate, to be measured): exec_reserved and exec_commit each
copy 200 B as an argument, plus second SSA copies (#1650 frames: reserved
528, commit 688). That is about 400 B to 800 B more on the deepest release
path, on top of stage 1's 544 B.

## Measured (stage 2)

prepare_with keeps the `ExecImageResolveResult` and lends it to
exec_reserved, which forwards it to exec_commit; both match through the
reference. A new kernel_process_child_exec_bound computes the reserve
bounds the same way. The plan helpers on that path take
`borrow &DistroElfLoadPlan`: interpreter bias, exec bounds, segment
bounds, map_current, map_ext2_in_root and prepare_stack.

| deepest static path | after stage 1 | after stage 2 | delta |
|---|---|---|---|
| QEMU release | 7392 | 7152 | -240 |
| RPi5 release | 7280 | 7040 | -240 |
| QEMU debug | 11584 | 10064 | -1520 |
| RPi5 debug | 11488 | 9952 | -1536 |

Linked kernels, `scripts/space_delta.py origin/main` (base 82c1c7509):

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 930836 | 929560 | 4326040 | 4324932 |
| data | 4728 | 4728 | 5704 | 5704 |
| bss | 1376256 | 1376256 | 1875968 | 1875968 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

No data, BSS or read-only symbol changed size, and the kernel memory map
check passes. The release depth fell less than the 400-800 B estimate.
The resolved images now live once in prepare_with's frame, which stays on
the path, so only the per-call copies in reserve and commit went away.
Debug builds do not merge those copies, and there the depth fell by about
1.5 KiB. Stages 1 and 2 together cut the release depth by 784 B on both
platforms: QEMU 7936 -> 7152, RPi5 7824 -> 7040.
