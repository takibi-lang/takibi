# Verification design: initialization contracts

GitHub issue #954, step 2 (the thin vertical slice). The maintainer approved
the syntax and semantics skeleton on 2026-10-24. SPEC.md, "Initialization
contracts", is the language reference; this file records the design and why
it is shaped this way.

## Direction it follows (#954)

1. Explicit contracts at function boundaries: `requires` / `ensures`.
2. Inference only inside a function, and only in a fragment with a complete
   decision procedure: the init state is quantifier-free linear integer
   arithmetic over the function's immutable bindings.
3. Quantified properties (sparse init, #109) are out of this slice. They
   are left for explicit proof steps later, not trigger-driven instantiation.
4. z3 is a checker outside the trusted base. The compiler decides, and z3
   re-checks each conclusion through #952's obligation channel.
5. Errors name a concrete uncovered element (`element 8 of it (in [0, 16))`
   for constant terms; the first uncovered term otherwise). A failed z3
   re-check prints z3's model for `k`.
6. Verification time has a budget (below).

## Skeleton

```
requires init(P)                         P: a parameter, or a scratch slot
requires init(P[lo..<hi])                   G[s.index].f reached through a
ensures  init(P[lo..<hi])                   held linear owner s
ensures  init(P[lo..<hi]) if (result)    bool result; also result == false
ensures  match result { K(x) => init(...), K2 => true, _ => true }
```

`lo` and `hi` are linear terms over parameters, their `.len`, constants,
`result` and an arm's payload binder.

### Whole records and padding

`init(P)` requires every leaf of whole storage, including padding.
`init_fields(P)` names a whole mutable-reference record parameter, or a
record array/slice and its element ranges. It requires only the fields,
recursively. Array coverage tracks a separate padding interval; typed element
stores and typed slice copies discard destination padding evidence. Mutable
record/reference and writable record-slice calls also discard pre-call
padding evidence, even for field-only writers; explicit whole-byte outputs
restore it. Readonly calls preserve it. Both
predicates support the same conditional return contracts and require a
`borrow uninit` parameter. Ordinary mutable references require initialized
fields and add no post-call initialization fact. This avoids both silently
certifying unwritten padding and adding runtime clearing for typed-only uses.

Finite leaf coverage at reads and contract boundaries is re-checked by Z3
alongside the interval goals below. The leaf state/layout and control-flow
correspondence are compiler premises; the re-check does not prove the flow
engine itself. Raw output initialization remains an explicitly audited
boundary, and forming its address establishes no initialization fact.

### The predicate inside a function

A tracked array or slice leaf that is not wholly `init` carries `Init(k)` for
`k` in a union of half-open intervals with linear bounds (lib/init_pred.ml).
Every fact that initializes a range is an instance of it:

| Source | Interval added |
|---|---|
| `P[j] = x` | `[j, j+1)` |
| `f(P[a..<b])`, `f`'s parameter `borrow uninit` with no ensures | `[a, b)` |
| `f`'s `ensures init(x[lo..<hi])`, argument view at offset `o` | `[o+lo, o+hi)` |
| `let r = slice_copy(P[a..<b], src)` | `[a, a+r)` |
| `for i in lo..<hi { P[i] = e }` (#888's shape) | `[lo, hi)` |
| `zero_fill(P)`, whole assignment | whole leaf |

#888's rule is now the row `for ... lo..<hi` with `lo = 0` and `hi` the
length. Its old restrictions (top-level store, no early exit, the counter as
the index) are unchanged and are what make the row sound. The old "length
equals N" restriction is gone.

Coverage of a goal `[a, b)` is decided by a walk (Init_pred.uncovered)
whose comparisons `x >= y` ask Init_pred.entails whether `x - y >= 0`
follows from the path facts. It is sound and incomplete. It never needs a
quantifier or a solver call, so what it accepts does not depend on a z3
version.

### One meaning per type (#975)

A plain `borrow T` is always wholly initialized; the maintainer decided on
2026-10-24 that partial initialization is expressed only by `borrow uninit`
plus `requires`/`ensures`. Either clause naming a plain parameter is an error,
so reading a signature's type never needs its contracts to know whether
the value is whole.

### Path facts (#975)

A fact is a linear term `t >= 0`, or a definition `x = min(a, b)`. Facts
come from `if` and `while` conditions, `&&` and `||` operands, `for`
counters and `min` bindings (SPEC.md lists the exact sides). Only sides
whose machine value equals their mathematical value give a fact: a
constant, an immutable unsigned binding, a `.len`, or `a - b` once `b <= a`
is already a fact. A sum may wrap, so it gives none. The same rule
holds for every term the walk records (#983): an index, a sub-slice bound,
an argument mapped into a callee's contract and a returned value are
terms only when no step wraps, a literal leaf reads at usize (a
`0xFFFFFFFFFFFFFFFF` argument once read as -1 let a callee's `[n, 8)`
cover `[0, 8)`), and Init_pred's own native arithmetic refuses a step past
2^62. Path equalities from a
contract's own result (`return copied == destination.len`) stay as before.

`entails` is a bounded search (depth 4): `t` holds outright when its
constant and coefficients are nonnegative (atoms are usize); else it
subtracts a fact sharing an atom with `t` with the same sign, or expands a
`min` atom (`k*min(a, b) + r >= 0` needs both `k*a + r` and `k*b + r` for
`k > 0`, and either for `k < 0`). Each step is a valid derivation, so a
yes is sound; a no may be wrong, and then the program is rejected with the
facts listed. Every covering conclusion's obligation asserts the facts it
had (`min` as `ite`), so z3 re-checks the derivation.

A merge keeps a fact that every falling-through arm has, syntactically. A
loop body starts from the loop's head state plus its own condition or
counter range.

### Versioned mutable locals (#978)

A `let mut` unsigned local whose address is never taken is an atom per
version (`v<id>@<k>`), SSA style: an assignment starts a version, so no
fact is ever invalidated, it just stops being about the local. A merge is
a phi: differing versions get a fresh one and each arm's facts are renamed
to it. A loop's head versions carry an inductive invariant over init
intervals only: candidates are what one iteration ends with plus
`[0 or an entry start, x@head)`; a candidate stays if it holds on entry
and after the body (end version renamed to head, the head's own atom moved
aside first), shrinking to a fixpoint, with errors, obligations and the
trace suppressed during the trial runs. The body is then checked once
from the fixpoint, and each kept interval writes two obligations ("on
entry", "preserved"). A body that can leave an iteration early keeps no
candidate. Everything stays quantifier free.

Branch joins also test incoming intervals and prefixes whose endpoints alias
an observed incoming endpoint. They do not guess a prefix for every unrelated
mutable scalar. Every retained candidate must be covered in every live
predecessor, with an emitted arithmetic certificate when coverage is derived.
For a yes/no candidate query, the interval walk rejects early when neither
the start nor any known upper endpoint can reach the requested end. A
successful path must end at one of those points. Diagnostic queries retain
the full walk to locate the gap. This changes search cost, not the coverage
acceptance condition; constant and symbolic equivalence controls cover it.

Representation 2, a bitmask for a constant N, turned out not to be needed:
with constant bounds the interval union is already an exact finite set, and
the walk decides it exactly. A separate bitmask would duplicate it.

### Tracing the state (#976)

`takibi --internal-trace-init-flow FUNC` writes, to stderr, the state after each
statement of every function named `FUNC` (nested statements included, in
check order), one line per tracked leaf:

    init-trace FUNC LINE:COL KIND LEAF: init
    init-trace FUNC LINE:COL KIND LEAF: uninit; known [lo, hi), ...; path facts: ...

`KIND` is the statement form (`let`, `if`, `for`, `return`, ...), the
intervals are the leaf's known-initialized elements and the facts are those
of #975 (`; no path facts` when none). The format is stable; tests match it.
The trace is written before the rejection message, so a rejected function
shows the last statement where the uncovered interval was still covered or
the guard that never became a fact. Without the flag nothing is printed and
the check does one comparison per statement.

### Lowering a contract match (decidability)

`ensures match result { K1(x) => C1, K2 => C2, _ => C3 }` lowers to one
implication per arm, `tag(result) = K1 and payload(result) = x => C1`, and
so on, with `_` covering the remaining tags. Each `Ci` is a conjunction of
`init` intervals with linear bounds, and its membership query is
`exists k. a <= k < b and not (k in union)`. That is quantifier free: `k` is
a free constant, and the payload is one more integer atom. Nothing in the
lowering leaves QF_LIA. Exhaustiveness is checked syntactically against the
variant's cases, like an ordinary match. Two limits keep it decidable rather
than merely satisfiable. A payload that is not an integer cannot appear in a
bound, because the bound must be a linear term. And a caller gets an arm's
facts only in a `match` on the call, or on an immutable binding of it
(#975), where the tag and payload are the arm's.

### Why a scratch-slot contract is tractable (the frame problem)

In VeriFast and ATS2 a pre- or postcondition on global state is hard because
any call in between may change the global. Each callee then needs a frame
condition saying what it leaves alone, and those conditions spread through
the program. Here a contract may name a global only as
`syscall_scratch[slot.index].f` with `slot` a parameter of a `linear struct`
owner (`SyscallSlot`). The frame then comes from ownership, not from
annotations:

- The element is reached only through the slot that indexes it. That is the
  existing per-CPU scratch premise (TRUSTED_BASE.md), and the linear slot
  enforces it at each acquire and release.
- A callee can change the element only if it receives the slot. A callee
  that does not receive it cannot touch the element, so no frame clause is
  needed for it.
- A callee that does receive it can only add initialized bytes. No
  operation makes an initialized byte uninitialized again; staleness is
  reset only at the entry of the next function that sees the scratch global,
  and there `requires` is exactly the statement that the caller hands it
  over initialized.

So an init fact about the slot's element survives every call in the
caller, and the check stays per function. Arbitrary mutable globals have no
such owner, and naming one is an error.

## Applied kernel sites

1. prlimit64 (`kernel/kernel/syscall.tkb`, syscall_prlimit64): the
   zero_fill of `rlimit_buffer` is gone. `syscall_rlimit_store` ensures
   `init(field[0..<8])`; its two calls cover `[0, 8)` and `[8, 16)`, which
   the 16-byte `copy_to_user` reads.
2. `copy_from_user` and `copy_from_user_span` (`kernel/mm/user_memory.tkb`):
   `ensures init(destination[offset..<offset + length]) if (result)`.
   prlimit64's set path then reads `rlimit_buffer` on success without a
   fill. Since #2372 the bytes are stored by the assembly leaf `user_copy`,
   which the compiler does not see into, so `copy_from_user` states it with
   `unsafe { assume_init(destination) }`; the leaf returns 0 only after the
   last byte.
3. path_buffer: `kernel_syscall_path_name` ensures
   `init(syscall_scratch[slot.index].path_buffer)` (its zero_fill stays: the
   NUL tail is wanted), and `syscall_path_view_here` requires it. Its
   `unsafe { assume_init(...) }` is gone, so TRUSTED_BASE.md lists one site
   fewer. The requires is shown at all nine calls.

4. #975 removed the partial-fill staging fills with path facts:
   terminal write (copy_from_user into a chunk alias), file write
   (copy_from_user_span then the same span), the ext2 read loop and
   sendfile (`Ext2ReadResult::Read(n)` ensures `[0, n)`, and
   copy_to_user_span's source is `borrow uninit` with
   `requires init(source[offset..<offset + length])`),
   syslog (`kernel_log_snapshot_copy` ensures `[0, result)`, and
   `staged != chunk` returns, so `staged = chunk` after it), bind's
   sockaddr (`x2 >= 16`, `len = min(x2, 28)`, and the IPv6 bytes after
   `x2 >= 28`), and getdents (`entry_start + 8 <= chunk` and
   `name_length <= record_length - 8` bound every entry read).
6. #977 removed the procfs read branch's fill. `procfs_render_file`
   ensures `init(output[0..<result])`, and the read copies out
   `[offset, offset + min(total - offset, requested))` under
   `offset < total`. Every renderer step (`procfs_put_byte`, `_text`,
   `_usize`, `_hex`, `_comm`) requires `init(output[0..<offset])` and
   ensures `init(output[0..<result])`. The renderers keep their loops and
   their mutable offset: #978's versioned locals carry
   `init(output[0..<offset])` through each loop. Two smaller checker
   changes were needed too: the coverage walk steps through `[lo, hi)` with
   `lo <= cur <= hi` (the prefix `[0, offset)` may be empty), and
   `return g(...)` names `g`'s result.
5. #974 removed the last three `assume_init` sites, execve's
   `file_buffer` staging helpers (`syscall_exec_argv_here`,
   `syscall_exec_path_here`, `syscall_script_line_here`). Each requires
   `init(syscall_scratch[slot.index].file_buffer)`, and so does every
   function between them and `syscall_execve_current`'s zero fill
   (`syscall_exec_format`, `syscall_exec_script_prefix`,
   `syscall_exec_argv_append`, `syscall_exec_argv_append_line`). A whole
   leaf needs no path fact and adds no z3 obligation. The requires also
   reached a caller the old premise ("only the execve path calls them")
   missed: `kernel_syscall_filesystem_unconfigured_probe` called
   `syscall_exec_format` with no fill, and now fills first.

## Census of workarounds before the slice (origin/main a17c1028)

Compiler `zero_fill(...)` sites: 17 (the other 11 grep hits are
`user_zero_fill`, a user-memory store, and its definition).
`unsafe { assume_init(...) }` sites: 4. `borrow uninit` parameters: 0.

| Shape | Sites | Count |
|---|---|---|
| Partial fill of a staging buffer by a callee, partial copy-out | syscall.tkb 2138, 2338, 2624, 3566, 8207, 8371, 4405 | 7 |
| Disjoint sub-slice stores that cover the buffer | syscall.tkb 6039 (rlimit; removed) | 1 |
| Zero is the meaning (NUL tail, ABI padding, cleared frame) | syscall.tkb 947, 983, 1953, 5997, 6127, 8469; frame_ref.tkb 177 | 7 |
| Default value for a path that never fills (struct, not array) | process.tkb 2318 | 1 |
| Cross-function scratch staging, `assume_init` | syscall.tkb 575, 586, 597 (execve, deferred), 1941 (removed) | 4 |

## Budget

The init obligations' cold z3 time is budgeted at 10 s on a kernel build.
`scripts/buildcheck_range_obligations.py` prints the share used
(`init-obligation-budget`). `make allcheck`, and so every land, fails over
the budget; any other build prints a NOTE and goes on, because the seconds
are the landing host's and a first build on a slower machine has no cache.
A cache entry keeps each obligation's cold
time, so the share is reported on warm builds too.

A time taken on a busy host is too long, and several worktrees fill the same
cache, so the sum of the cached times can pass a limit that no kernel reaches
(#1182, #1186, #1319). When the sum passes 5 s, the check therefore solves the
init, index and layout obligations again, once, without the cache. The new
times replace the cached ones, and only they are judged and reported. An
obligation that is not proved in this second run fails, as in the first. A real
overrun still fails. So does one measured while the host is too busy for the
second run as well; the next run on a quieter host repairs that.

When the new times are still over 5 s, a NOTE names the kernel and its share of
the budget, so that growth is looked at before a land is refused (#1999). It
rests on new times only, so old ones cannot raise it. The price is that a kernel
that really needs more than 5 s is solved again by each build; an RPi5 kernel
under the limit pays nothing. `scripts/check_obligation_budget_controls.py`
holds these rules with a cache directory and a solver stand-in of its own.

Measured on the QEMU kernel on
2026-10-24: 7 obligations, 0.19 s cold (4%). After #975: 33 obligations,
0.63 s cold (13%). After #974: unchanged, 0.64 s cold (13%). After #977
and #978: 114 obligations (16 of them loop invariants), 2.2 to 2.3 s cold
(44 to 46%), measured uncached under a load average near 4 on 24 cores;
each obligation is one z3 process of about 20 ms. The budget may grow when a
later change needs it, as long as the build and lane budgets are unaffected.
On 2026-12-21 (#1957 slice 2b) it grew to 5.5 s: the RPi5 kernel stood at
4.98 s cold on main (2146 obligations after the slice), and ppoll's poll
table added 43 obligations, 0.11 s cold on each kernel (QEMU 4.48 s, RPi5
5.09 s). Build and lane time do not change measurably (each is one cached
z3 call). On 2026-12-26 it grew to 10 s: cached times added up to 5.82 s and
stopped a land, while three uncached runs of the same 3256 obligations of the
RPi5 kernel took 2.44 to 2.63 s at a load average near 9.

The layout-value obligations (`size-value`, `offset-value` and, since
#1580, `align-value`) share the
init header but are constant layout arithmetic, not init coverage. Since
#1564 they have their own line, `layout-obligation-budget`, with a 1 s
cold limit, and the init budget measures init and index obligations
alone. Its sum, too, is measured again before it is judged, when it passes that
limit. Measured on 2026-12-09 at a load average near 19: 0.55 s cold for
89 forms on RPi5 and 0.32 s for 68 on QEMU. The limit keeps about 2x
headroom. `make range-obligation-control` checks that these rules are
charged to their own line and that a spent line fails.

## Out of this slice

- Interval merging across arms with different bounds, loop invariants
  over facts other than init intervals, disequalities, and sparse or quantified init
  (#109).

## Stage 2 scope

Decided by the maintainer on 2026-10-25 (DECISIONS.md) after the stage-2
review. Stage 2 reuses the confirmed skeleton: the checker decides with
#975's path facts and `entails`, z3 re-checks each conclusion through #952's
channel, and the cold budget (see Budget) bounds it. No new special shape goes into
lib/runtime_bounds.ml. Stage 2 covers index bounds as well as init.

### Items, in order

1. **#798, indexes from one width check.** The compiler accepts
   `s[off + k]` (constant `k`) once the path facts entail `off + k + 1 <=
   s.len` and `off + k` does not wrap. `bytes.len - offset < K` on the
   false side is already a fact (`a - b` after `b <= a`, #975). The runtime
   order graph is asked first; `entails` is the fallback for what it cannot
   prove. Each index discharged by the fallback writes one QF_LIA
   obligation (facts => `off + k < s.len`). Kernel sites:
   `ext2_slice_u16` and `ext2_slice_u32` (kernel/fs/ext2/ext2.tkb) lose
   their `b1`/`b2`/`b3` re-checks.
   Done: Init_flow.slice_index asks `entails` for `len - j - 1 >= 0` at
   every index into an immutable slice binding left unproven, only in the
   real check (never a loop's trial run), and writes rule `index` under
   the init header; `--internal-range-obligation-fault-control` plants a wrong
   proof that z3 must refute.
2. **Index bounds from versioned locals (#978).** Closed without new code
   (maintainer, 2026-10-25): #978, #798 and #1007 already decide indexes
   through versioned `let mut` cursors. The six kernel guards left
   (syscall.tkb path probe, terminal_probe, diagnostic_ring, procfs and
   exception_evidence counters; about 8-12 B each) need a loop invariant or
   a noreturn call, and loop invariants are not introduced for now.

3. **Follow-up: retire the runtime order graph** for the cases `entails`
   covers, so one checker remains.
   Done (#1007): Init_flow decides every index into an immutable slice
   binding with a linear index (proven, or left to a runtime check); the
   order graph decides only the other shapes (mutable slice bindings,
   region counts, where clauses). Every kernel index the graph proved is
   still proved; the one shape it covered that `entails` did not, an
   immutable `let n = s.len` alias as a for bound, became the let-alias
   equality rule (an immutable unsigned `let x = e` with e a fact side is
   the equation x = e). Kernel index obligations: 42 (QEMU), 56 (RPi5),
   0.25 s cold.

#799 (static sizeof for enums, refined types and non-packed structs) is not
in stage 2 and stays off ROADMAP until a site needs it.

### Loop invariants (deferred)

Not introduced for now (maintainer, 2026-10-25). A rough estimate: hand
annotations add about 600-1200 lines plus tests to the ~2600 lines of
init_flow, init_pred and range_obligation, and inference adds about
1500-3000; both add a soundness surface around per-iteration havoc, where
#935, #956, #961 and #983 were found. The six sites above save about
50-70 B in total.

When they come, the compiler infers invariants by default and the
programmer writes an invariant or a proof only where inference fails. The
inference is a ladder of proposers, each cheaper than the next, and every
rung's output is written as quantifier-free obligations and re-checked by
z3 like any other fact (TAKIBI_CORE.md section 5), so acceptance never
depends on the engine:

1. A checked `!{noreturn}` on Takibi functions (every path ends in a
   `noreturn` call or a `while (true)` with no `break`), so a guard's false
   side is a fact after a call to a fail helper. Measured first: the six
   guards above each end in a fail helper that returns as far as the
   checker knows.
2. Wider Houdini candidates in init_flow: #978's keep-if-preserved fixpoint
   over a candidate language of linear facts about versioned locals, not
   only init intervals.
3. Interval and linear abstract interpretation with widening, for an
   invariant that is not among the body's own facts.
4. z3's CHC engine, Spacer, as a proposer: the loop as CHC over LIA, the
   returned inductive invariant translated to facts and re-checked at
   machine width. `unknown` or a timeout here means no proposal, not a
   build failure. The LIA-to-machine-width step is the defect class of
   #935 and #983, which is why the re-check is not optional.

A guard that only an inductive invariant no rung finds would discharge is
evidence for #955 (proof assistants).

### Budget

Index obligations count against the same cold budget as init
obligations, with their own line in the budget report
(`scripts/buildcheck_range_obligations.py`). An obligation is one z3 call of
about 20 ms cold.

Measured uncached on 2026-10-31 at the head that closed stage 2 (load average
near 4 on 24 cores): QEMU 1.44 s (29%), RPi5 1.61 s (32%); of that, index
obligations 0.09 s and 0.21 s.

### Excluded from stage 2

- Sparse or quantified init and lemmas (D, #109); type-level init (A);
  qualifier sugar (B); contracts other than init and index bounds.
- Nonlinear index terms (`i * k` with a non-constant factor) and
  disequalities.
- z3 as a decider: a goal the checker cannot entail is rejected even if z3
  could prove it.
- Range-rule changes in lib/type_inf.ml's interval arithmetic other than
  routing through refined_or_base (stage 0a).

### Evidence for #955

- Per item: the derivation rules `entails` gained (each is a lemma "facts
  imply goal at width 64"), so #955 can count compiler-level rule lemmas
  and their size.
- Any obligation z3 refuted during development (a checker unsoundness),
  logged on #952 and, as a rule-soundness case, on #955.
- Goals the checker rejected but a human could prove (nonlinear, induction):
  the object-level candidates.

## Stage 3 scope

Decided by the maintainer on 2026-10-29 (DECISIONS.md). Stage 2's list above
has no open item: items 1 and 3 are done, item 2 closed by decision. Stage 3
keeps the same skeleton and the same cold budget: the checker decides, z3
re-checks pure arithmetic through #952's channel, and z3 never decides.

### Taken first: contracts beyond init and index bounds (C)

- **Region arithmetic and overlay length (#986 slice 2).** Done: static-term
  identities and header-overlay lengths write `region` and `overlay`
  obligations (docs/RANGE_OBLIGATIONS.md).
- **The other type-size decisions (#1233).** Done, the same way.
- **Disequality facts (#1231).** Excluded from stage 2 above. Taken when the
  first consumer needs numeric disequality reasoning (maintainer, 2026-10-30).

### Taken when needed

Neither has a date; each starts from a real site that needs it.

- **Sparse or quantified init through explicit lemmas (D, #109).**
- **Loop-invariant inference** ("Loop invariants (deferred)" above): the
  proposer ladder, checked `noreturn` first, under #1055's rule that an
  engine only proposes and the proposal is re-checked as quantifier-free
  obligations. The six guards of stage 2 item 2 are its first candidates.

### Outside stage 3

Type-level init (A), qualifier sugar (B), nonlinear index terms and z3 as a
decider stay excluded as in stage 2. Proof-assistant work follows #955's
evidence and #1054, not this list.
