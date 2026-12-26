# Range obligations

GitHub issue #952. The type checker derives a refinement range for the result
of `+`, `-`, `* k`, a constant `/`, `% m`, `& k`, the builtin `min`/`max`
(#984) and a widening cast. Each
derived range is built through `refined_or_base` (lib/type_inf.ml, mirrored in
lib/llvm_gen.ml), and each call names the operation and the operand ranges it
reasoned from. `takibi --facts DIR` turns every such
conclusion into one SMT-LIB file under `DIR/rangeobl/`, and `scripts/buildcheck_range_obligations.py`
asks z3 to refute it. The checker keeps deciding; z3 is a second, simpler judge
of its interval arithmetic, at the machine's own bit width.

## Where it runs

- Every kernel `main.o` build (QEMU and RPi5) emits `main.o.rangeobl/` and runs
  the check. On the QEMU kernel (2026-10-23): 513 distinct obligations from
  1790 sites; 3.6 s cold on 8 threads, 0.1 s with the verdict cache.
- `make range-obligation-control` (in `modelcheck`) compiles a Sub with #935's
  rule planted (`--internal-range-obligation-fault-control`: an unsigned base keeps a
  negative lower bound) and a `max` with #961's placeholder planted (an
  unknown u64 bound read as 10^9, #984), and requires z3 to report each
  counterexample. GitHub issue #960: the same flag plants the three historical
  misreadings of a constant, and z3 must refute each from the obligation's own
  expression: #956's native fold (`x & (0xFFFFFFFFFFFFFFFF / 64)` claims
  `{0..<1 as u64}`), #961's native leaf (`max(x & 3, 0xFFFFFFFFFFFFFFFF)`
  claims `{0..<4 as u64}`) and #983's native init leaf (see below).
- z3 4.13.4 is pinned and sha256-checked by `scripts/fetch_model_tools.sh`,
  which the devcontainer and the CI model-tools step already run.
  `TAKIBI_Z3` names another binary. Only `unsat` verdicts are cached, under
  `<model-tools>/range-obligation-cache-z3-<version>/<digest>`.
- GitHub issue #985: `<digest>` there is the MD5 of `canonical-v1` and the
  obligation's canonical form (comments dropped, init atoms `x_...` renamed by
  first occurrence), so obligations equal up to renaming share one verdict, in
  the cache and within one run. Obligations run in a few long-lived z3
  processes, `(reset)` and an `(echo)` marker after each, so each still gets
  its own verdict; anything but `unsat` is solved again alone, and that run
  gives the report and the counterexample; a query unanswered for 30 s kills
  its process. The range obligation control checks one batch keeps its verdicts
  aligned past a sat answer and a malformed query. Init obligations run first,
  in one process, so their budgeted time is not inflated by the parallel range
  obligations. On the QEMU kernel with 114 init obligations at load average 16:
  2.7-3.0 s before, 0.42-0.53 s after.

## File format, version 2

One file per distinct obligation, named `<md5>.smt2`, where the MD5 is over the
file's text without its `; site:` lines. An obligation derived at many sites, or
by both type_inf.ml and llvm_gen.ml, is one file.

```
; takibi-range-obligation v2
; site: kernel/net/tcp.tkb:812:20         (zero or more, sorted; not hashed)
; rule: sub                               add sub mul div mod band min max cast
; claim: {0..<1461 as usize}              the derived range, lo..<hi, and base
(set-logic QF_BV)
(declare-const a (_ BitVec 64))           operand a, at the operation's width
(assert (and (bvsle #b...0 ((_ zero_extend 2) a))
             (bvslt ((_ zero_extend 2) a) #b...)))   a in its known [lo, hi)
(declare-const b (_ BitVec 64))           operand b (binary rules)
(assert ...)
(define-fun r () (_ BitVec 64) (bvsub a b))
(assert (not (and (bvsle LO (ext r)) (bvslt (ext r) HI))))
(check-sat)
```

Meaning: some input inside its known range makes the machine operation land
outside `[lo, hi)`. `unsat` proves the range; `sat` is a counterexample.

- Operands. A range operand is declared and constrained to its `[lo, hi)`. An
  operand with no known range (`% m` and `& k` on a plain unsigned value) is
  declared unconstrained. A compile-time constant operand is
  `(define-fun a () (_ BitVec W) EXPR)`, where EXPR is the constant's SOURCE
  expression (GitHub issue #960): a literal is the low W bits of its 64-bit
  pattern (`0xFFFFFFFFFFFFFFFF` on u64 is all ones, not -1), a `const` name is
  its declared literal (`Const_env.raw_literal`), and `+ - * /` are `bvadd`,
  `bvsub`, `bvmul`, `bvudiv`/`bvsdiv` at W by the base's signedness. The
  checker's folded value is never written, so z3 evaluates the fold itself: a
  fold that differs from the machine's value (#956's
  `0xFFFFFFFFFFFFFFFF / 64` read as 0) is a counterexample, not an assumption.
  Version 1 inlined the folded value; z3 then checked the rule against the
  checker's own reading and answered unsat for #956, #961 and #983.
- Width and signedness. A binary rule's operands and result share the base's
  width (`usize`/`isize` follow the target's pointer width). A cast's operand
  `a` has the source width; `r` is `a` truncated (`extract`) or extended by the
  source's signedness.
- Operations: `bvadd`, `bvsub`, `bvmul`, `bvudiv`/`bvsdiv`, `bvurem`/`bvsrem`,
  `bvand`, by the base's signedness. `min` and `max` are the machine's compare
  and select, `(ite (bvult a b) a b)` and `(ite (bvugt a b) a b)` (`bvslt`/
  `bvsgt` when signed), the same `icmp` and `select` codegen emits; a bound an
  operand does not give is the base's own, so an unrefined operand is
  unconstrained. These two rules use only QF_BV terms the format already
  allowed, so they are not a version bump.
- Comparisons. Every bound comparison extends the value by two bits
  (`zero_extend` for unsigned, `sign_extend` for signed) and compares signed at
  width + 2, so `hi = 2^w` (u8's 256) is a constant like any other. Constants
  are written in binary (`#b...`).

The format is deliberately plain QF_BV with one existential query, so another
back end can read it unchanged: a Lean `bv_decide` proof of the same statement
(`forall a b, in_range a -> in_range b -> in_range (op a b)`) is the negation
of this query at the same widths. A constant operand's `define-fun` is a
closed QF_BV term, so such a proof would evaluate it by `decide`/`bv_decide`
too; a back end that instead took the constant as a parameter would have to
add the equation `a = EXPR` (#960). Changing anything above is a version bump:
the first line names the version, and the checker refuses other versions.

## Optional independent solver replay

On Linux x86_64, replay existing normal kernel obligation directories
against the pinned Z3 and cvc5 builds:

```bash
python3 scripts/buildcheck_range_obligations.py --compare-solvers \
  kernel/build/qemu/main.o.facts/rangeobl \
  kernel/build/rpi5/main.o.facts/rangeobl
python3 scripts/buildcheck_range_obligations.py --compare-control
```

The optional replay captures the filenames and exact bytes from every
requested directory before any solver runs. It verifies each obligation's
filename digest and sends the same validated text, including comments, to
both solvers over standard input. Every file must return `unsat` on both
sides. The report names the file and source sites for a solver failure.
The replay runs sequentially without the normal verdict cache.

A successful command prints one `solver-replay manifest:` JSON receipt per
directory, with filenames sorted and SHA-256 digests of the source bytes.
Before printing any success receipt it compares the directory contents
against that manifest, failing for added, removed, or changed obligations.
These are observations at capture and verification time. Use a completed
build or a frozen archive to establish the provenance of the captured set.
The control tests verdict handling and corpus changes without fetching or
running either solver. The fetcher downloads checksum-pinned cvc5 only
when explicitly requested. The normal build and `allcheck` do not run this
comparison.

Before either solver runs, the optional replay checks the emitted
QF_BV and QF_LIA subset structurally. It rejects other logics,
quantifiers, non-nullary functions, nonlinear integer products and
nonliteral or zero integer divisors. It supports signed integer
coefficients, literal positive moduli and the emitted indexed
bit-vector operations. The control tests these refusals without
launching a solver. The default checker and emitter still handle
their existing nonlinear receipts as before.

Agreement checks the emitted formulas. The subset check is confined
to the syntax Takibi emits. It does not validate general SMT-LIB,
check the compiler's extraction or apply the default cold
initialization solver budget.

## Initialization obligations (GitHub issue #954)

The same directory holds one file per initialization coverage conclusion of
`lib/init_flow.ml` (lib/init_pred.ml builds it), under its own header:

```
; takibi-init-obligation v1
; site: kernel/mm/user_memory.tkb:302:5
; rule: init
; claim: init(destination[0..<destination.len])
(set-logic QF_LIA)
(declare-const x_len1 Int)                 one Int per atom (a binding, a .len)
(assert (and (<= 0 x_len1) (< x_len1 18446744073709551616)))
...
(assert (= x_len1 x_v4))                   path equalities the checker used
(declare-const k Int)
(assert (and (<= 0 k) (< k x_len1)))       k inside the goal [a, b)
(assert (not (or false (and (<= 0 k) (< k x_v4)))))   k in no known interval
(check-sat)
```

`unsat` proves the goal covered. Terms are mathematical integers: each comes
from a slice bound or index the program bounds-checks, so no wrap is
modelled. The checker prints the share of the cold z3 time budget these use
(`init-obligation-budget`, 10 s on a kernel build; a cache entry keeps each
obligation's cold time, and a sum over 5 s is measured again before it counts; `size-value`, `offset-value` and `align-value` are charged to
`layout-obligation-budget`, 1 s, instead, #1564), and `make range-obligation-control` also plants a
false coverage claim and requires the counterexample `k = 7`.

GitHub issue #960: an init term is exact over mathematical integers (Init_pred
refuses a native overflow), so the one fold it carries is the reading of each
literal or `const` leaf. Each leaf the checker reads gets its own obligation
in the same header, `; rule: leaf`:

```
; takibi-init-obligation v1
; rule: leaf
; claim: literal 0xffffffffffffffff at usize
(set-logic QF_LIA)
(declare-const k Int)
(assert (= k 5))                           the checker's reading
(assert (not (= k 5)))                     the literal's pattern, unsigned at usize
(check-sat)
```

The right-hand value is printed from the source's 64-bit pattern
(`Const_env.raw_literal` for a `const`), not through the checker's reading, so
`sat` (z3's `k`) names a misreading such as #983's -1. A new rule in the same
QF_LIA shape, so not a version bump. `SizeOf` leaves have no literal and are
not checked this way. On the QEMU kernel (2026-10-24, load average 23): 871
obligations, 231 of them leaves; the init share of the cold budget went from
0.33 s to 0.93 s (19% of 5 s), and the whole check runs 2.7 s cold on 8
threads.

GitHub issue #990: a term is built from `a - b`, `a + b` or `k * a` only
when the checker judges that the step does not wrap at usize (#983). Each such
judgement also gets an obligation, `; rule: nowrap-sub` (the term is >= 0) or
`; rule: nowrap-add` (the term is below 2^W), under the same path equalities
and facts that the checker searched:

```
; takibi-init-obligation v1
; rule: nowrap-sub
; claim: m - 1
(set-logic QF_LIA)
...                                        atoms, equalities, facts
(declare-const k Int)
(assert (= k (+ x_v3 (- 1))))
(assert (not (>= k 0)))                    or (not (< k 2^W)) for nowrap-add
(check-sat)
```

The query states the machine property itself, not the checker's sufficient
reason (an atom bound, a fact chain), so `sat` names the wrapped value. Like
the leaf rule, this is a new rule in the same shape, not a version bump.
`make range-obligation-control` plants a checker that judges every `a - b`
not to wrap, and requires `k = -1` for `m - 1`. On the QEMU kernel
(2026-10-24): 85 no-wrap obligations out of 954; the init share of the cold
budget is 1.06 s (21% of 5 s), and the whole check runs 2.6 s cold.

## Region statics and header overlays (GitHub issue #986 slice 2)

Two more memory-safety decisions write obligations in the init format
(`; takibi-init-obligation v1`, so they count against the same cold
budget, docs/VERIFICATION_DESIGN.md):

- `rule: region`. When `Types.unify_static`'s polynomial normal form says two
  different static terms are equal -- the offset and count arithmetic that
  makes a wrong-order `region_merge` or a count mismatch a type error -- the
  terms as written become `(assert (not (= s1 s2)))` over integer atoms
  (`x_p<id>` a rigid parameter, `x_v<id>` an unbound one). The emitter uses
  QF_LIA when both original operands consist of integer constants, atoms,
  sums, differences, or products of a nonnegative numeral and a constant
  or atom. Other expressions retain QF_NIA, even when nonlinear terms
  cancel in the normal form of the difference. The solver rechecks the
  original equation. A variable solved by linking and two identical
  terms have no derived identity to recheck.
- `rule: overlay`. An accepted header overlay (`bytes as &T`) writes the
  header's size as z3 sums it from the field types as written (a recount,
  not `const_type_size`) against the slice's proven minimum length:
  `(assert (not (<= size n)))`.

`make range-obligation-control` plants both: an off-by-one static identity
(a merge whose tail starts one element late) and an overlay that accepts a
slice one byte short, and requires z3 to refute each. On the QEMU kernel
(2026-10-30): 1 region and 8 overlay obligations; the init share is
3.41 s (68% of 5 s).

In the normal QEMU and RPi5 builds of `c0ece0143`, the cast in
`arp_prepare_reply` (kernel/net/arp.tkb) from `frame[14..<42]` to
`&mut ArpHdr` emitted the same site-tagged QF_LIA claim,
`sizeof(ArpHdr) <= 28`. Z3 returned `unsat` for the negated inequality
using the serialized field-size sum. This checks the recount against the
minimum length supplied by the compiler. The source-to-fact trace depends
on correct slice-bound extraction and layout, and covers this emitted site.

## The other type-size decisions (GitHub issue #1233)

The trust ledger category `judge_obligations_region_overlay` counts the
`region`, `overlay`, and `size-*` obligations in the normal QEMU
`main.o` facts. Both normal target builds run the solver gate.

Every other decision that reads `const_type_size`'s figure for memory safety
writes an obligation of the same shape: z3 recounts the size from the field
types as written (packed structs, integers, `bool`, arrays) and the
decision's conclusion over that recount is asserted false.

| rule | decision | asserted false |
|---|---|---|
| `size-cast` | a byte slice cast to `*T` outside `unsafe` | `sizeof(T) <= n` (proven minimum length) |
| `size-byte-view` | a pointer viewed as `[const u8; M..]` | `sizeof(T) >= M` |
| `size-dma-span` | `dma_device_span`'s largest end | `end <= sizeof(allocation)` |
| `size-dma-range` | `dma_prepare_rx`/`dma_finish_rx` on a fixed allocation | `bytes <= sizeof(allocation)` |
| `size-dma-lines` | a fixed DMA allocation's extent | `sizeof(allocation) mod L = 0` |
| `align-value` | `alignof(T)`: the alignment code generation emits (#1580) | `alignof(T) = v` |
| `size-value` | `sizeof(T)` as a refined constant, folded into an array length or refinement bound, or the emitted DataLayout size when the layout is target-dependent | `sizeof(T) = v` |
| `offset-value` | `offsetof(T, f)`: the refined constant, or the emitted DataLayout offset when the layout is target-dependent | `offsetof(T, f) = v` |

When the checker makes a size or overlay decision but the extractor cannot
recount its type, `--facts` records the source site, rule and claim in
`rangeobl/size-omissions.tsv`. The file is sorted, deduplicated and has a
header even when no omissions were recorded. It reports missing solver
evidence. The solver still checks the emitted SMT-LIB files.

A type whose size depends on the target layout (an unpacked struct) has no
recount and writes nothing; `const_type_size` refuses those too. `make
range-obligation-control` plants a size one byte short (a cast then accepts
a 7-byte slice for an 8-byte struct) and one byte long (`sizeof` answers 9)
and requires z3 to refute both. The long-size control uses a separate
`static_assert` input. The compiler rejects the disagreement with the
target layout and still exports the frontend obligation for z3.

In ordinary typed expression lowering, each `sizeof` with a concrete
frontend decision must agree with the LLVM integer operand emitted for
that same occurrence before optimization. An evaluated `sizeof` in
`static_assert` compares the decision with the integer read from the
target layout, before evaluating the enclosing expression. This check
follows immutable constant references reached by the assertion and
preserves short-circuit evaluation. A `sizeof` that a global
initializer installs as a `usize` scalar, either directly or as a field
or element of a struct or array literal, checks that installed constant
against the decision for its original occurrence. When a global
initializer casts or negates a `sizeof`, the decision is compared with
the layout value before that conversion, since the installed constant
may be masked or negated. An explicit target-dependent deferral uses the
backend layout. A concrete `sizeof` that the parser folds into an
array length or refinement bound is recorded with its type and number;
before function bodies are emitted, each number must equal the LLVM ABI
size of that type. A generic `sizeof(T)` in a type position is folded
when monomorphization binds `T`; that fold is recorded with its concrete
type (it has no source position) and checked the same way. Both kinds of
fold also write the `size-value` obligation above, or an omission row
when z3 cannot recount the type; a generic fold's site is the
placeholder position and its claim names the concrete type.

`offsetof` follows the same per-occurrence rule (issue #1545). Type
inference records each `offsetof` occurrence's offset, or a deferral for
a layout it does not compute. Code generation compares that decision with
the emitted operand in ordinary expressions, with the layout value in an
evaluated `static_assert` or a global initializer's cast or negation, and
with the installed `usize` constant of a direct or nested global
initializer. A missing decision is refused. `offsetof` has no type-position
fold.

Each concrete `offsetof` decision also writes the `offset-value`
obligation (issue #1546). z3 recounts the offset as the sum of the field
sizes before `f`, read from the struct declaration as written. The recount
does not use `const_type_size` or the lowered LLVM struct type. The
codegen comparison above checks the frontend against the lowered type, so
it misses an error present in both. The obligation catches that error.
A declaration whose preceding fields z3 cannot size, such as a `SrcLoc`
field, writes an omission row. In the recount, `usize`, `isize` and raw
pointers take the configured target's pointer width from the data layout:
8 bytes on aarch64 and 4 on riscv32. An offset after such a field has no
frontend decision. For a packed struct without `align(N)`, code generation
treats the DataLayout offset it emits as the decision. It writes that
offset against the same recount. The trust ledger counts these
obligations in `judge_obligations_region_overlay`.

Issue #1564 extends the recount to every layout without `align(N)` and
to `sizeof`. The recount is per target. `usize`, `isize` and raw pointers
take the pointer width, and each primitive has its ABI alignment: 64-bit
integers are 8-aligned on aarch64 and riscv32. On i386 they are not, so
64-bit integers are not claimed there. An unpacked struct places each
field at the next multiple of its alignment and rounds its size to the
largest alignment. z3 does the rounding (`(* a (div (+ x a-1) a))`). A
`sizeof` or `offsetof` with no frontend decision, such as an unpacked
struct or a pointer-width field, writes the DataLayout value code
generation emits against that recount. This includes a global
initializer's value. A type-position `size-value` fold uses the same
recount, so an unpacked or pointer-width fold is claimed, not omitted.
Issue #1574 adds the remaining declared shapes. An enum takes its
declared underlying type, or `u32` when none is written. A function
pointer takes the pointer width. A struct's `align(N)` sets its
alignment to the larger of N and its fields' largest alignment, or to N
for a packed struct, and its size is rounded up to that alignment. This
is the layout issue #362 gave code generation. A field whose type is an
`align(N)` struct is placed at that struct's alignment. A reference
cannot be a struct field or a `sizeof` operand (issues #314 and #319), so
no layout decision contains one.

Issue #1580 adds `SrcLoc` (4 bytes), slices and non-generic variants. A
slice is laid out like an unpacked struct of a pointer and a `usize`. A
variant follows SPEC.md's "Runtime representation": an `i32` tag, then
one field per runtime-bearing case in declaration order, with unpacked
alignment and padding. Payload-less cases and erased-view payloads add no
field, and an `exists` binder is erased to its body. A generic variant
instance, the built-in `Place(T)` included, is that layout with its type
arguments substituted, as SPEC.md states for instances. Types outside
this list, such as tuples, still write an omission row. Issue #1580 also adds
the `align-value` rule. `alignof` has no frontend figure, so code
generation writes the alignment it emits against the recount's
alignment. That alignment is an integer the recount computes from the
declaration, without the DataLayout.

`make range-obligation-control` plants three cases. First,
`offsetof(Skew1546, c)` is one byte long in the frontend only (7 instead
of 6). The compiler refuses it in `static_assert`, and z3 must refute the
exported obligation. The other two plant a common-mode error. The first
field of `Skew1546Both` and of `Skew1546Wide` is lowered one byte wider,
and the frontend offset, `llvm_gen`'s mirror and `type_layout` are
planted to agree. Every compiler-side comparison accepts both programs.
z3 must still refute `offsetof(Skew1546Both, c) = 7` and the pointer-width
`offsetof(Skew1546Wide, c) = 10`. Issue #1564 adds a common-mode pointer-width plant. The
lowering and `type_layout`'s mirror make `usize` 32-bit in `Skew1564`
(unpacked) and `Skew1564Packed`. Neither layout has a frontend figure, so
no compiler comparison sees the error. On the 64-bit control host, z3 must
refute `sizeof(Skew1564) = 12`, `offsetof(Skew1564, c) = 8` and
`sizeof(Skew1564Packed) = 5`. Issue #1574 adds a riscv32 compile of three
more common-mode plants, each in the lowering and `type_layout`'s mirror.
`Skew1574Aligned` loses its `align(16)`, `Skew1574Enum`'s `u16` is
lowered as `u32`, and `Skew1574Fn`'s function pointer is lowered 64-bit.
z3 must refute all six emitted values: `sizeof(Skew1574Aligned) = 4`,
`offsetof(Skew1574Holder, s) = 4`, `sizeof(Skew1574Enum) = 4`,
`offsetof(Skew1574EnumHolder, c) = 4`, `sizeof(Skew1574Fn) = 16` and
`offsetof(Skew1574Fn, c) = 8`. No other obligation of that compile may
fail, and none of its shapes may write an omission row. Issue #1580 adds
three more plants to the same compile. The tag of `Skew1580Variant`, the
`SrcLoc` field of `Skew1580Loc` and the slice length of `Skew1580Slice`
are lowered 64-bit. z3 must refute `sizeof(Skew1580Variant) = 16`,
`alignof(Skew1580Variant) = 8`, `sizeof(Skew1580Loc) = 16`,
`offsetof(Skew1580Loc, c) = 8`, `alignof(Skew1580Loc) = 8`,
`offsetof(Skew1580Slice, c) = 16` and `alignof(Skew1580Slice) = 8`.
The generic instance `Skew1580Gen(u8)` and the built-in `Place(u16)` get
the same 64-bit tag, and z3 must refute `sizeof(Skew1580Gen$u8) = 16`,
`alignof(Skew1580Gen$u8) = 8`, `sizeof(Place$u16) = 16` and
`offsetof(Skew1580PlaceHolder, c) = 16`.

On the QEMU kernel (2026-10-30): 3
`size-dma-lines`, 4 `size-dma-span` and 5 `size-value` obligations.
On the QEMU kernel (2026-12-09): 43 `offset-value` obligations (32
frontend decisions and 11 pointer-width layouts), all `unsat`. On RPi5: 41.

For the normal builds of `80004360d`, the fixed-DMA allocation census
starts from the `dma_fixed` declarations in each build's source set.
All three QEMU allocations appear at their declaration sites in three
`size-dma-lines` formulas. All eight RPi5 allocations appear in five
formulas because equal size claims share a formula and retain each
source site. The pinned Z3 returned `unsat` for every formula. Separately,
each linked allocation had its declared size and a 64-byte-aligned base.
This covers cache-line divisibility and linked placement for this set
of allocations. The [trusted base](../TRUSTED_BASE.md) records the
separate premises for DMA bus translation, cache behavior and completion.

The normal builds of `6fda43a69` account for every explicit
`dma_device_span` call in their tracked kernel source sets. QEMU has four
Virtio block sites and four formulas. RPi5 has the same four Virtio sites
and five xHCI sites. Its eight formulas retain all nine source locations,
including both xHCI data-transfer sites on the shared 65536-byte formula.
The four Virtio formulas are byte-identical across targets.

| Span | Largest end | Fixed allocation bytes |
|---|---:|---:|
| Virtio request header | 16 | 64 |
| Virtio output data | 1024 | 1024 |
| Virtio input data | 1024 | 1088 |
| Virtio status byte at offset 1024 | 1025 | 1088 |
| xHCI configuration receive | 256 | 256 |
| xHCI mass-storage data receive and transmit | 65536 | 65536 each |
| xHCI mass-storage status wrapper | 13 | 64 |
| xHCI mass-storage command wrapper | 31 | 64 |

The call arguments and the declared upper bounds on the three variable
lengths give the listed ends. The fixed array declarations and linked
symbol sizes independently agree on the allocation sizes. Pinned Z3
returned `unsat` for every negated end-within-allocation inequality. This
covers the extracted spatial upper bounds at these direct calls. The
solver takes the extracted end as input. Device addressing, completion,
ownership and cache visibility retain their separate premises.

## Not covered

- A wire-endian cast (`u16be <-> u16`) keeps the logical value's range and has
  no arithmetic to check; its `refined_or_base` call carries a
  `no-range-obligation:` comment, which `check_refined_range_constructor.py`
  requires of any call without `~ob`.
- Facts that are not built through `refined_or_base`: Value_facts, narrowing
  from conditions, for-loop counters, and the constant folds other proof sites
  read directly (`Const_env.folded_value`). Moving whole judgments to
  obligations is the later step of #952 and #13.

## Tracked initialization leaves

Whole-record initialization decisions also emit `takibi-init-obligation v1`,
with `rule: init-leaves` and QF_LIA. Each layout leaf has an integer index,
including padding leaves. Comments map indices to names. The query asks for
an index required by the read or contract but absent from the definitely
initialized set. Consecutive indices are emitted as intervals; no user
loop invariant or proof program is added.

Typed reads and `init_fields(P)` require fields only. Byte views, `init(P)`
and implicit whole-output returns require padding too. Conditional contracts
are checked on the corresponding return paths and applied only in matching
caller outcomes. The compiler's normal flow rules select those states;
Z3 checks finite coverage under their facts. Existing element-range goals
continue to check partially filled arrays and slices.

This is deliberately narrower than an independent memory-model proof. The
required footprint is separate from the checker's acceptance decision, but
layout, tracked-place extraction, state transfers, call/branch correspondence
and untracked/raw-memory premises are not independently proved by this query.
The existing range-obligation control plants the historical producer check
that omits padding: it must compile under the internal fault flag while Z3
reports a missing padding leaf. A typed-read-only positive control would not
exercise that distinction.

These obligations use the existing solver runner, canonical cache and 5-second
cold init budget. No separate Python source analysis or test lane is added.

### Initialization certificate premise selection

Initialization certificates retain the transitive arithmetic premises connected
with their goal and coverage intervals, including dependencies through equality,
inequality and `min` definitions. Disconnected assumptions are omitted. Removing
assumptions strengthens the query rather than hiding a counterexample. Branch
joins emit certificates only for facts retained after checking every live arm;
discarded candidates contribute no facts and need no certificate. The 5-second
cold initialization budget is unchanged.
