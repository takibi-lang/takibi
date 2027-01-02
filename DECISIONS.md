# Maintainer decisions

- 2026-12-29 OpenCode lands (maintainer): an OpenCode session publishes as a
  Claude Code session does, through `scripts/land.sh` with or without
  `--queue`; its settings deny other spellings, a direct
  `scripts/land_queue.py land` among them, and worker agents and hardware
  publishing stay denied. A checkout that cannot publish still ends with a pull
  request, a direct clone through `scripts/pr_submit.sh`. The maintainer wants
  one workflow under both. [active] #753
- 2026-12-29 agents in use (maintainer): no agent other than Claude's is
  planned before 2027-09; revisit how agents publish then. The settings do not
  limit the model; the maintainer picks a capable one for a merge. [active] #753
- 2026-12-29 Lean, refining 2026-11-27: the compiler and the kernel are both
  products. Dedicated Lean work starts after the milestone "apt install
  takibi-kernel" and is not brought forward; the one exception is the
  condition in the defect-followup skill, item 8. Reason: proofs are
  expensive, the Lean ecosystem is expected to grow by then, and users do not
  choose a product by its proofs; features, time and space benchmarks and
  recurrence prevention come first. When the work starts, each component has
  one original, every connection to the real code answers freshness,
  fidelity, premises and use, kernel definitions are generated from the
  common IR, people review theorem statements, and machine code is out of
  scope. [active] #2867 #955 #1054 #1515
- 2026-12-22 #2131: a normative memory model, docs/MEMORY_MODEL.md, defines a
  correct access. Claim: if every `unsafe` site upholds its obligations, an
  accepted program has no out-of-bounds access, use after free, uninitialized
  read or data race. The compiler checks memory rules on a common IR in
  OCaml, used only for analysis at first; types guarantee only the absence of
  data races, and lock-free ordering is checked by herd7 and TLA+. [active] #2131
- 2026-12-22 #2131 borrows: `&mut T` and writable `[]T` are exclusive while
  lent, and disjointness that cannot be decided is rejected; `&T` and
  `[]const T` are frozen except for cell-type fields. References are not
  stored in fields, globals or array elements. A slice loaded from a global
  has unknown origin and is rejected beside another borrow. No LLVM `noalias`
  for now. [active] #2131 #2135
- 2026-12-22 #2131 shared storage: plain `let mut` globals are banned in every
  program, linux_user included; a slot from a pool is uninitialized; a fact
  learned under a guard ends when it is released. [active] #2138 #2139 #2140
- 2026-12-22 #2131 unsafe: `unsafe { }` is required to make an authority from
  nothing, to read or write through a raw pointer, to call an `extern fn` and
  to call a function whose safety depends on its arguments; a type-checked
  conversion of an authority needs no mark. `unsafe fn` imposes a condition
  on the caller, and `!{unsafe}` is removed. This widens the 2026-10-16 #794
  entry, whose rule for byte views stays. [active] #2137
- 2026-12-26 #2131 closes without the initialization analysis on the common IR
  (maintainer, option A): #2592 moves it, right after #2131 closes and before
  #1009. Until then a change of an initialization rule is made in
  lib/init_flow.ml and on the IR, and the same tests check both. Narrowing, the
  form rules of check_affine_func and the walk for masked interrupts stay in
  #2136 (narrowing and the form rules left it on 2026-12-27). Reason: the claim of #2131 does not need the move. Rejected: keeping
  it as a closing condition, which holds up #2360. [active] #2131 #2136 #2592
- 2026-12-26 #2131 closes without #2141 (maintainer, option A): #2141 stays
  open in the milestone and goes on beside other work, StackOwnership and
  LogRing first. Reason: the claim of #2131 does not need it. Rejected: keeping
  it as a closing condition, which holds up #2360. [active] #2131 #2141
- 2026-12-22 #2132 settled in the model as its issue recommended: plain
  per-CPU fields are accessed by value and only cells are borrowed; arguments
  are evaluated left to right and a lent argument may still be read, not
  written, by later ones; a borrow ends at its last use; a DMA buffer changes
  hands when its token is consumed, and returns only after an observed
  completion or quiescence. [active] #2132

- 2026-12-20 #1783 (A): in a function generic over a value parameter
  discovered from a parameter's generic struct type (`fn f(b: &B(N))`), a
  binder that reuses that name is a compile error, chosen over making the
  substitution scope-aware. Covers ordinary parameters, let, let mut,
  let-match, tuple destructuring, for counters, slice for elements and
  match payload bindings at every nesting depth (the stricter reading;
  expressions hold no statements, so the walk is exhaustive). Checked in
  Monomorphize before the body rewrite. [active] #1783

- 2026-12-19 (A'): riscv32 DMA is non-coherent with standard Zicbom cache
  maintenance, chosen over (A) coherent DMA hardware and (B) DMA on arm64
  only. Market RISC-V SoCs (Allwinner D1, T-Head TH1520, Kendryte K230,
  StarFive JH7110, SpacemiT K1) use non-coherent DMA with cache
  maintenance; Linux supports it through Zicbom and the device tree's
  riscv,cbom-block-size; Takibi already handles Cache_line on arm64 RPi5.
  riscv32 gets DMA_CACHE_LINE = 32; dma_prepare_tx/dma_prepare_rx/
  dma_finish_rx lower to cbo.clean/cbo.flush/cbo.inval on 32-byte blocks
  followed by fences, and need +zicbom in --features. Device circuits carry
  DMA wherever practical, supported by both the Takibi and the Linux driver.
  Risk: QEMU has no cache model, so a missing maintenance step is only
  observable on the FPGA, which must carry an intentional-omission
  negative test (takibi-hardware). [active] #1867

- 2026-12-11 D49/D52: a provisional privacy module is introduced now, as a
  bridge until the M2 syntax edition (#1006/#1009) settles the spelling; it
  stays small and is revised when another use case appears. A root .tkb
  lists its members (`module arch { "mm/mmu.tkb", ... }`, paths relative to
  the root); each member declares `module arch;`; the compiler refuses a
  mismatch in either direction (unlisted member, listed file not declaring,
  file listed by two roots, missing file). No TSV manifest: joining a module
  is an edit to its root. `private` in a member is module-wide; a file with
  no module keeps file privacy. `private(M, ...)` grants a fn/let/const to
  named modules, also from a file with no module. `private const` hides a
  constant (#1649). Names stay flat; `use` stays the dependency closure.
  An allowed_callers.tsv row whose caller set is exactly one scope becomes
  `private`; function-granular rows stay as compiler policy. Every Python
  check or row that module privacy makes redundant is deleted, not kept
  alongside; the migration order is cpu_authority_mints, dma_mint_files
  (function part), slot_pool_entries (block_cache), root_held_entries
  (same-file half), then rule-1 rows in batches. A new "only these files
  may name X" rule is written as privacy, never as a script. [active]
  #1008 #1649 #567

- 2026-12-10 D7 (a): a target's pointer width is part of the meaning of
  a program. On a 32-bit target, a usize/isize literal, cast literal or
  folded constant outside the target's range, and a constant usize/isize
  shift count outside 0..31, are type errors, not silent truncations.
  Code meant for every target spells 64-bit values in u64/i64 or
  width-neutrally. 64-bit targets accept the same programs as before.
  SPEC.md "Pointer-width constants" is the normative rule. [active] #1558

- 2026-12-03 Separate ordinary user leaf updates into fresh publication,
  permission changes of an existing leaf, and retained publication.
  Fresh mappings keep the full-page initialization clause on the
  incoming PageOwner. A permission change derives the physical frame
  from the existing descriptor. A retained installation consumes an
  erased linear witness indexed by the retained frame, or releases
  that reference on failure. Keep the existing break-before-make and
  rollback ordering, add no runtime ownership fields, and verify the
  footprint on both normal links. This uses existing language rules
  and leaves physical frame and hardware visibility premises explicit.
  [active] #1513

- 2026-12-03 Allow a concrete global address on a returned pointer or
  reference when exactly one matching borrowed linear indexed authority
  supplies its lifetime. Reject ambiguous, expired and escaping loans.
  Apply this relation to the page-pool accessor while retaining its layout
  and reference-mint premises. Measure both linked kernels. [active] #637

- 2026-11-29 Keep one retained TCP receive buffer per DMA backend when
  the receive ring and transmit reserve can both be maintained. Use
  the checked pooled-frame path when the handoff is occupied or the
  reserve would be breached. Preserve the same buffer on short reads
  and retryable copy faults. [active] #1513

- 2026-11-27 Defer all dedicated Lean work to Milestone 3, including
  design studies, tooling, the first compiler-rule proof and the review
  of its compiler consumers. Keep collecting examples during ordinary
  defect follow-up. The first pilot uses external proofs of compiler
  rules and requires no Takibi annotations. Ship syntax 1.0 without
  reserving proof syntax. Consider program-level contracts or proof
  annotations separately if a concrete case needs them. [active] #955 #1054 #1515

- 2026-11-23 Reuse the existing affine path proof for unresolved direct
  Takibi `where` obligations over stable 64-bit `usize` arguments. Keep
  static and order-graph checks first, replay accepted arithmetic with Z3,
  and reject any unresolved obligation without adding runtime checks,
  trust, or proof search. [active] #1513

- 2026-11-23 For bounded Pipe field stores, first test the actual arithmetic
  goals with the current OCaml affine proof. Connect successful existing
  path proofs to field stores and replay their arithmetic obligations with
  the existing Z3 gate. Do not add runtime checks or extend proof search
  without a separate decision. [active] #1513

- 2026-11-17 Initialize the 32-byte local buffer in the native alignment
  fixture before inspecting its address. This test-only clear preserves the
  alignment verdict; it does not authorize runtime initialization fallbacks
  in kernel or GrowablePool code. [active] #1508

- 2026-11-17 Defer the native GrowablePool exerciser's console output until
  its pool operations return, preserving the transcript and early-failure
  messages. This is a linux_user test change, not a kernel console change
  or authorization for a new trusted extern frame contract. [active] #1508

- 2026-11-17 Extend the bounded experiment to provenance across the concrete
  GrowablePool chunk-address store/load path. Keep runtime representation
  unchanged and reject corruption, unacquired chunks and unknown writes.
  Compare prior research before choosing if the experiment opens materially
  broader design alternatives. This does not authorize dynamic fallbacks or
  new trusted assertions. [active] #1508

- 2026-11-17 Infer limited initialization-frame separation requirements,
  validate bodies under frozen candidates, and prove or propagate them at
  direct callers. Allow public wrappers and existing checked interfaces that
  discharge the conditions. Internalize only implementations with remaining
  requirements absent from their interface; reject external-entry and
  function-value conversions that erase them. No runtime fallback or new
  trusted assumption is authorized. [active] #1508

- 2026-11-17 Measure a limited combination of body-derived access summaries,
  field/range provenance and SPARK-like harmful-alias checks against the
  current kernel before developing general heap inference. Keep unknown
  external effects conservative; consult before adding dynamic fallbacks or
  a broader trust boundary. [active] #1508

- 2026-11-17 Infer write footprints from function bodies and existing
  pre/postconditions, borrowing and ownership information before adding
  annotations. Keep unknown raw/extern boundaries conservative and report
  concrete inference limits before proposing further contracts. [active] #1508

- 2026-11-16 Linked initialization certifies initialized reads when an index
  is in bounds; existing bounds checking separately authorizes each access.
  Do not require N as the only terminal value. Keep unsafe assertions local
  to audited boundaries and omit redundant caller declarations. [active] #1508

- 2026-11-16 Connect checked scalar `where` contracts to arithmetic array
  bounds verification. Infer concrete capacity relations when possible;
  retain useful static_assert checks and diagnostics that explain when an
  intended compile-time invariant should be stated explicitly. [active] #1508

- 2026-11-16 Allow a leaf assembly adapter only in user_payload ABI fixtures
  to submit a borrowed valid first readv span followed by a null one-byte
  span. Do not link it into the kernel or ordinary programs. Normal vector
  I/O uses typed borrowed descriptors. [active] #1508

- 2026-11-16 Implement checked `noreturn` on Takibi bodies to let output
  helpers reject failures without duplicating per-call proof code. Reject
  any reachable normal return; extern contracts remain audited. [active] #1456

- 2026-11-16 Use audited syscall-specific EL0 output wrappers with success-
  conditioned initialized ranges. Kernel-to-EL0 contract correspondence is
  an explicit cross-image trust boundary, not a Z3 proof. [active] #1508

- 2026-11-16 Mutable aggregate calls conservatively discard pre-call padding
  guarantees; `init_fields` cannot restore byte completeness. Reconsider
  with concrete examples if the annotation or migration cost is excessive.
  [active] #1511

- 2026-11-16 Extend field-only initialization contracts to record array and
  slice ranges. Typed access needs initialized fields; byte views also need
  initialized padding. Keep annotations at API boundaries. [active] #1511

- 2026-11-16 Keep audited assembly output guarantees in narrow uninit
  wrappers, with no runtime clearing or init-state flags. Prioritize checked
  Takibi callers; add targeted assembly checks when concrete defects justify
  them rather than building full assembly verification. [active] #1508

- 2026-11-16 Allow unsigned numerical fields of returned record payloads in
  initialization contracts; preserve existing result APIs and check writes
  against the returned footprint rather than adding per-access annotations.
  [active] #1508

- 2026-11-16 Prototype a restricted linked-initialization contract checked at
  constructor/API boundaries; allow incomplete construction without adding
  runtime clearing or per-access proof annotations. [active] #1508

- 2026-11-16 Pursue compile-time initialization checks before adding runtime
  clearing; consider restricting language expressions and boundary types when
  current contracts cannot express the proof. [active] #1508

- 2026-11-16 Initialization proof annotations at API boundaries are acceptable
  at the measured cost. Use explicit pre/postconditions and extend the Z3
  re-check to tracked uninit coverage; avoid per-access annotations and
  handwritten loop invariants. Whole-byte and field-only guarantees remain
  distinct, and solver claims state their compiler-fact trust boundary.

One line per decision the maintainer made, so any agent or session can find
the current ruling before it proposes or builds something. The reasoning
lives on the linked issue; this file only says what was decided, when, and
whether it still holds.

Rules for keeping it current:

- The coordinator (or whoever records a maintainer decision on an issue)
  adds the same decision here in the same change of work.
- A decision that changes is not deleted. Mark the old line `[superseded by
  YYYY-MM-DD]` and add the new line; the history is part of the record.
- Read this file before proposing an option or recording a decision; an
  option that contradicts an active line needs the maintainer.
- Keep each entry to one or two lines and one issue link. English ASCII.
- The maintainer's latest statement wins. When a new statement contradicts
  an active line, the coordinator points this out to the maintainer, then
  supersedes the old line.

Format: `- YYYY-MM-DD <decision>. [active|superseded by YYYY-MM-DD] #issue`

- 2026-11-16 Express field/guard lock identity with existing types at declarations
  and API boundaries; continue memory-model experiments until a design decision or
  excessive proof-annotation burden appears. [active] #1508
- 2026-11-16 Reject implicit aggregate access to guarded storage; retain explicit
  trusted initialization boundaries and defer a guarded bulk API until needed.
  [active] #1509

- 2026-11-16 Extend no_copy to reject whole-container bulk/byte access, even
  with a guard; preserve ordinary guarded payload access and explicit trusted
  initialization boundaries. [active] #1510

## How the maintainer decides (worked examples)

These are not a complete statement of principles; they are cases where the
maintainer's judgment changed the course, kept so the pattern can be seen.
They are why the matching calls are escalated (see "Escalate to the
maintainer when" below); routine calls follow the coordinator defaults.

- 2026-10-14 Pursue zero-copy and compile-time safety together, at the edge
  where both still hold; copying everything to stay safe weakens the types,
  and choosing an mbuf layout now is premature. [active] #740
- 2026-10-13 No unexplained size growth: every image growth is explained by
  symbol and section before it lands. [active] #720 #786 #790
- 2026-10-13 Every core's role should be as equal as possible; record a
  reason wherever one core stays special. [active] #775
- 2026-10-14 Benchmarks use widely available Linux tools before anything
  custom is written. [active] #520
- 2026-10-12 Surface syntax and grammar are reviewed together later; take
  reversible spellings now and come back if one is costly. [active] #637 #777 #789
- 2026-10-14 Grow existing mechanisms step by step toward the intended
  syntax rather than replacing them all at once. [active] #789
- 2026-10-12 Closed issues stay as project records and leave the active queue. [active] #720

## Direction (maintainer, 2026-12-10)

Workers use these when choosing between options; a choice against them
escalates.

- Keep the Linux-compatible user API; Takibi does not design or maintain a
  separate OS API.
- The differentiation is enforcing hardware/software contracts (register
  maps, DMA, interrupt context) as types, and enforcing kernel-specific
  context rules (sleep, preemption, IRQ, per-CPU, lock order) in the
  language.
- Hardware check infrastructure, an AMD64 port, Linux ABI breadth,
  performance comparison and Lean stay at the minimum the near goals need.
- Near goal: #1628, HDMI slides on the Colorlight board.

## Coordinator defaults (decide without asking)

The coordinator applies these itself, records each call as one line on the
issue, and reports it to the maintainer afterwards in one line. Since
2026-10-18 the coordinator also lands without asking when no escalation
condition below applies, and reports the land afterwards.

- 2026-10-12 Remaining items an audit names become filed issues by default;
  work too big for the current slice is filed, not stretched. [active] #719 #739 #772 #791
- 2026-10-16 Recurrence prevention: every defect met will likely recur, so
  prevent its class by the strongest feasible rung: (1) compile-time static
  check, (2) model check, (3) dynamic lint-like build check, (4) unit or
  integration test. Not absolute, but the audit names the rung taken and why
  higher rungs were not; this loop is how Takibi reaches stronger
  compile-time checking in a practical Unix-like kernel. [active] #753
- 2026-10-25 Rung 5 of the ladder, a run-time check, is admitted for its
  value over a stop, not as a way to shrink the trusted base: a check that
  stops the kernel only pays when it guards a frame site (#1017) or a
  premise no model covers, and every firing is a defect to work back up the
  ladder (a followup, never a tolerated stop). The 119
  `kernel_invariant_stop` sites are classified and ratcheted (#1031);
  generated traps stay forbidden (--forbid-trap). Hardware isolation (WXN,
  PXN, PAN, the IOMMU; #1032) is adopted freely, because it narrows what a
  defect can reach rather than detecting one, and it is not a ratchet
  item. [active] #1031 #1032
- 2026-10-16 Prevention an audit finds at the rung the ladder picks (plus a
  failure-only log) is added before land, not filed; cheapness alone does
  not pick the rung. [active] #753 #772 #789
- 2026-10-16 Urgent issues found mid-work: the coordinator records priority on the
  relevant issue and reschedules. [active] #753
- 2026-10-16 Debugging aids log only on failure; a passing run leaves
  nothing behind. [active] #772
- 2026-10-16 Do not add artifacts that go stale cheaply (for example --help
  on a fast-changing script). [active] #740
- 2026-10-13 Intermittent failures: try to reproduce first; if costly, stop
  and file with a KNOWN_INTERMITTENTS row (open issue) rather than chase. [active] #665 #780 #795
- 2026-10-16 Concurrency or resource claims: prefer a compile-time check,
  else a TLA+ model with a failing control, at least a dynamic test, before land. [active] #740
- 2026-10-16 Models stay at a tractable size; do not push past state
  explosion; state the bound in the audit. [active] #740
- 2026-10-16 Small, closely related follow-ups found mid-slice (including a
  prerequisite fix) are folded into the current slice. [active] #740
- 2026-10-16 Speculative capacity or scope growth (bigger pools, later
  zero-copy steps, size reduction) waits for measurement when an issue holds
  the plan; commit only to near steps. Growth must still be explained. [active] #497 #740
- 2026-10-16 Related diagnostics fold into the nearest open issue rather
  than a new one. [active] #771 #797
- 2026-10-13 Non-fatal, low-impact defects are filed but kept out of the active milestone queue. [active] #768
- 2026-10-13 A trust-relevant change is at minimum recorded in
  TRUSTED_BASE.md before land, so it can be reviewed later. [active] #720
- 2026-10-15 Evidence for a question deferred to a later review is recorded
  on its issue. [active] #775
- 2026-10-16 Land order, clean audits and choices the worker recommends that
  match an active line are not separate questions. [active] #753
- 2026-10-18 The coordinator assigns the next eligible issue itself when it
  needs no design decision, and lands work that meets no escalation condition;
  both are reported afterwards. [active] #753
- 2026-10-18 Rule and instruction changes (DECISIONS.md, .agents/, .claude/)
  also land on the coordinator's judgement when nothing escalates. [active] #753
- 2026-10-16 Low-abstraction details (a specific constant such as a reserve
  count) are not recorded here; record the principle, not the value. [active] #753

- 2026-12-10 Linux first: when a kernel behaviour choice has a Linux
  precedent and the type system cannot do clearly better, follow Linux;
  escalate only a departure from Linux. [active] #1481 #1563 #85 #1586
- 2026-12-10 Rejecting a program whose meaning was already silently wrong
  (truncation, rounding, a smaller alignment than the type's, a narrowed
  value) is a default, not an escalation; new syntax, new semantics and
  accepting more programs still escalate. [active] #1558 #1581 #1589 #1559
  #1565
- 2026-12-10 A new check goes to the cheapest set that catches its class
  before land: the check lane when it costs under 2 s of CPU, else test or
  slowcheck; a new allcheck lane escalates. [active] #1553 #1575 #1621
- 2026-12-10 An implementation adjustment of a decided option that keeps the
  decision's intent and rejects no further programs (a different width
  forced by a type rule, failing safe on out-of-range input, staging the
  rest into follow-up issues) is decided by the coordinator and reported.
  [active] #1559 #1586 #1621
- 2026-12-10 32-bit and 64-bit targets: prefer a separate field or an
  explicit width over packing values into one word. [active] #1559 #1585
- 2026-12-10 Lane CPU budget: the land is judged on its own run (#1598); a
  run over budget files an issue naming the lane that grew. A one-time limit
  raise backed by a quiet-host measurement is a coordinator call up to 2%
  over the constant; more escalates. [active] #1598
- 2026-12-10 Promotion: when the maintainer accepts the recommendation for
  the same kind of decision three times, the coordinator drafts a default
  line here and presents the drafts together at the next status check.
  [active] #753
- 2026-12-10 takibi-hardware defects found from this repo are recorded in
  takibi-hardware/BUGS.md (its own format, with a pointer to the takibi
  issue); the takibi issue stays the place the work is tracked. [active] #1640

### Escalate to the maintainer when

- the call contradicts an active line in this file;
- it is irreversible or outward-facing (publishing, deleting records, ABI);
- it grows image size without an explanation;
- it changes surface syntax or grammar;
- it brings a large language design change beyond surface syntax: new or
  changed semantics, type-system rules, the ownership/linearity model, the
  capability or protocol model, or which programs are accepted (except
  rejecting silently wrong programs, a default above);
- it widens scope beyond the issue;
- it trades zero-copy against compile-time safety;
- it is trust-relevant beyond a TRUSTED_BASE.md note, or the coordinator has
  its own concern about it;
- or no default covers it.

## Language and types

- 2026-10-11 One `protocol` declaration generates both the TLA+ model and the
  sealed owner types. [active] #720
- 2026-10-12 `requires` stays inside protocol bodies; revisit if function
  preconditions are adopted. [active] #720
- 2026-10-12 Initialization tracking uses init/uninit per field, aligned
  with Place Empty/Full; reads of uninit fields are rejected everywhere;
  padded structs allowed with padding tracked. [active] #203
- 2026-10-12 Value-dependent initialization is solved by init state
  conditional on refinement facts, not by variants or path analysis. [active] #203
- 2026-10-12 Checked integer-to-enum is `match n as E { ... miss => }` with
  every variant required. [active] #608
- 2026-10-13 Region backing arrays are declared `region let mut`; the name has
  no other use. [active] #637
- 2026-10-13 Header overlays: a proven-length byte slice cast `as &T` to a
  packed every-bit-valid struct gives a borrow-tied reference. [active] #637
- 2026-10-16 `unsafe` marks only writes that can break a type's claim;
  read-only byte views (`[]const u8`) of any value are safe, and writes
  with no safe meaning (zero_fill of a zero-invalid type) are errors, not
  unsafe. [active] #794
- 2026-10-16 Preemption-disabled regions are checked statically: a lexical
  `preempt_off` block first, sugar over a linear PreemptOff token that is the
  end state; may_block is forbidden inside, and CPU authority is derived
  from the region. [active] #638
- 2026-10-17 ext2 scratch held across blocking block I/O is a pool of
  KERNEL_MAX_CORES slots handed out by a linear slot token (option C), not
  kernel-stack or per-task storage; readers stay lock-free (#533). [active] #638
- 2026-10-18 Atomic compare-and-swap returns the observed value on failure
  (Swapped | Observed(v)), so no second load stands in for it. [active] #613
- 2026-10-18 A boolean compare-exchange followed by a load of the same word
  is a compile error; the boolean forms stay until this class recurs, then
  every caller moves to the observed-value form, whose failure is acquire. [active] #613
- 2026-10-14 Lock order moves toward ranked capability tokens (Fuchsia
  lock_order style), absorbing acquires_lock_<rank>_<name>, after the syntax
  review. [active] #789

- 2026-10-23 Refinement soundness: every propagated range is built through a
  base-checked constructor; unsigned max(a - b, 0) and casts that cannot
  hold the range are rejected (programs rejected only where unsound). [active] #935
- 2026-10-23 A product of two non-negative refined factors gets an interval
  when its maximum fits the base. [active] #807
- 2026-10-23 Comparing two arrays with == is rejected; content comparison is
  a separate API, never ==. [active] #941
- 2026-10-23 `for i in 0..<N { P[i] = e }` (no early exit, store at top
  level) initializes P; a general loop-invariant form is wanted later
  rather than more special shapes. [active] #888

- 2026-10-23 Verification direction: explicit contracts at function
  boundaries, decidable local inference, SMT first as a checker; staged with
  the multicore work, B owns the refinement code. New range rules go through
  refined_or_base and add no special shapes. [active] #954 #952
- 2026-10-23 Proof assistants (Lean/Rocq) start only once #955's evidence
  log justifies it; audits record which defects SMT or a proof assistant
  would have prevented. [active] #955 #952

- 2026-10-24 One meaning per type: `borrow T` is always fully initialized;
  partial initialization is written only as `borrow uninit` with
  requires/ensures. [active] #975 #954
- 2026-10-24 #954's skeleton is confirmed: requires/ensures init(...) with
  linear bounds, exhaustive match conditions, slot-owned scratch globals
  only, an interval-union init predicate, z3 re-check, 5 s cold budget.
  [active] #954

- 2026-10-24 No new checker-only word in the `!{...}` effect row (the
  `dynamic_rule` family: lock ranks, IRQ guards, witnesses, invalidation,
  loan transfer). A new need is a token type in the #789 / #638 shape, or
  waits for #850's review; the existing words migrate to types in #789's
  and #638's order. [active] #850 #789
- 2026-10-24 EFFECTS.md lists the checker-only words too (name pattern,
  what it marks, the analysis that reads it, the replacing token type), so
  a new one changes a tracked contract document. [active] #850

## Trust and safety

- 2026-10-13 Only files in kernel/DEVICE_SEMANTICS_FILES may declare device
  protocols. [active] #720
- 2026-10-13 usb_xhci_bus.tkb (one function; two since #994) replaces
  usb_xhci.tkb on the mint list. [active] #637 #720
- 2026-10-13 Generated `<protocol ...>` files are exempt from raw-authority
  confinement; recorded in TRUSTED_BASE.md. [active] #720
- 2026-10-13 Process stack runs keep their PageRunOwner in the process
  record; linker-bounded stacks wait for a section-axiom decision. [active] #672 #777
- 2026-10-12 Page uniqueness by type with put-by-address (B); holder-tied
  identities (C) are #750's central item. [active] #746 #750

## Memory and DMA

- 2026-10-13 Device protocols: tx/rx/txrx regions, `addressed` writable
  states, E1 snapshots for device-written rings. [active] #720 #740
- 2026-10-13 xHCI DCBAA stayed legacy pending sub-region authority. The
  2026-11-22 option 1 gives boot slot publication transient linear authority
  indexed by the slot and guarded command generation, minted after a
  matching successful Enable Slot completion with a valid slot ID. The
  allocation and output context remain live for the controller session;
  whole-table sub-region authority and concurrent commands remain open.
  [active] #720
- 2026-10-14 Packet buffers are pool elements owned linearly: Free ->
  RxPosted -> Filled -> TxPosted -> Free, Unconfirmed terminal. [active] #740
- 2026-10-14 Sharing for TCP retransmit: keep the owner in TxPosted, read
  through access read; S1 copy is an escape hatch; S2 refcounted read-only
  owners after #750, wanted before multicore network benchmarks. [active] #740 #750
- 2026-10-14 virtio moves to the modern virtio-mmio transport (U2-full)
  after the pool migration. [active] #740

## Multicore

- 2026-10-11 QEMU lanes run on 4 vCPUs; uart-wake pinned to 2 until #757. [superseded by 2026-10-20] #719 #757
- 2026-10-20 uart-wake runs on 4 vCPUs; every scheduler-locked step parks CPU2.. first. [active] #757
- 2026-10-13 #9 closed; affinity follow-ups split into #775 and #776. [active] #9

- 2026-10-18 The kernel log ring is option B: fixed slots with a per-slot
  seq|state word, records may span several slots (no fixed line limit);
  hand-written tokens first, replaced by protocol generation after #720. [active] #613
- 2026-10-18 Memory-ordering checks are herd7 model checks tied to the
  emitted instructions; no litmus7 hardware runs. herdtools7 comes from opam,
  pinned in the devcontainer and CI. [active] #645
- 2026-10-23 #830 lands with the hung-core DDB check recorded as expected-fail
  (it fails the lane once the world stop reaches a core with IRQs masked);
  the pseudo-NMI/FIQ stop gets its own issue. [active] #830
- 2026-10-23 The masked-core stop is a GICv2 priority-mask pseudo-NMI: GICC_PMR
  is the IRQ mask, the stop SGI at 0x80 above all else at 0xA0 (PMR 0xA0
  masked, 0xF0 unmasked); handlers run with PMR masked and DAIF.I clear so
  the stop nests; a new `nmi` effect excludes locks, blocking, allocation
  and logs; cost measured on RPi5 before choosing PMR everywhere or a
  hybrid; GICv3 (#926) slots in later. [active] #920

- 2026-10-24 The IRQ mask is the GIC priority mask everywhere (about
  +20 ns per masking lock pair on RPi5, no measurable suite-time change);
  cost reduction is #966. [active] #920 #966
- 2026-10-24 TCP retransmits for unread connections run in the post-IRQ
  EL0-return hook (IRQs unmasked for the pass) and the idle loop, which may
  try-take the network capability; never on syscall return (Linux/BSD
  precedent). Submit-only NIC TX (#972) waits with TCP throughput work.
  [active] #846 #972

- 2026-10-24 Priorities: DDB and the stop/crash paths aim at "consistent and
  works reasonably" (#933 kept the quiescent-only reboot; #980, #957-#959
  are low priority); spare capacity goes to memory safety, multicore and
  the staged refinement/z3/proof-assistant review (#954, #955). [active] #933 #980

## Size and performance

- 2026-10-13 Dead code is removed by the linker (--gc-sections), not by more
  whole-program optimization in the compiler; generated code is on demand,
  internal, inline when small, and linker-removable. [active] #786
- 2026-10-13 KEEP() for sections tied to assembly or placement;
  KERNEL_DEBUGGER_ENTRIES (--undefined) for functions called by name from
  outside the image. [active] #786
- 2026-10-13 An in-kernel sampling profiler, not a perf port. [active] #497
- 2026-10-17 Be conservative with kernel stack use: .data/.bss can be
  estimated after compile, but stack use is dynamic and harder to bound, so
  prefer static storage over large stack buffers even at some .bss cost. [active] #638

## Interfaces

- 2026-10-13 Takibi-only interfaces live under /proc/takibi/. [active] #497

- 2026-10-23 The lane budget counts elapsed minus vCPU lease wait; lease
  grants are ordered longest lane first. [active] #927
- 2026-10-23 page_alloc_contiguous's linear search is parked until a churn or
  long TCP workload shows max_ticks growing. [active] #812
- 2026-10-23 A temporary +1.8 KiB text from #888's DDB byte array is
  accepted; #943 (byte-array struct copies) is raised to recover it. [active] #888 #943

## Process

- 2026-12-04 Use the current GitHub milestone and its prerequisite issues
  as one shared queue. Run at most two issue workers without fixed subject
  assignments. The coordinator schedules eligible issues and lands serially.
  Finish Milestone 1 before Milestone 2 implementation. [active] #753

- 2026-10-12 Audits include a per-defect table (root cause, debugging aid,
  cheap prevention, model check, compile-time check). [active] #753
- 2026-10-13 Workers run `make langcheck linuxcheck test` in full and pass
  space_checkpoint before reporting done. [active] #753
- 2026-10-16 Territory A owns the two pillars, multicore support and memory
  safety, and pursues only them; Territory B takes issues slightly off the
  pillars, supporting A. [superseded by 2026-10-16] #753
- 2026-10-16 Territory A takes pillar work that comes as chains of dependent
  issues (like the #637 family); pillar issues solvable independently go to
  B, so both lanes run; B also takes issues slightly off the pillars. [superseded by 2026-12-04] #753
- 2026-10-12 Landing .agents/ and .claude/ changes takes the light route. [active] #753
- 2026-10-16 Compiler and tool input either passes or is an error; anything
  suspicious (a stale list entry, a flag that would be ignored) is never a
  warning, because warnings go unread. [active] #796
- 2026-10-19 Kernel work that needs an instruction the compiler has no
  intrinsic for uses a small .S helper with no logic (precedent pmu.S), not a
  new compiler intrinsic. [active] #759 #811
- 2026-10-24 Folding the `.tkb`-reading build checks into the compiler is
  more urgent than it was: #567's Stage 1 (--emit-call-graph, #987) and the
  first two retirements (#988, #989) take priority,
  ahead of #954 stage 2. [active] #567 #987
- 2026-10-25 The pillars need their support lanes: multicore and memory
  safety stay the near-term goal, but they do not grow soundly alone (the
  z3 second judge found existing defects within days; the build checks
  outgrew the compiler they guard; equivalence oracles turn review chains
  into tests). Schedule support work when it advances the active milestone.
  [active]
- 2026-10-25 #742 stage 1 (multicore load with programs Linux distributions
  ship, as a make target outside every aggregate) runs now, before #638's
  stage 2 and #966, which need its baseline; #1014 is measured on that load
  and nowhere else; stages 2 and 3 wait for the #638 flip. [active] #742
- 2026-10-25 The consolidation umbrellas filed by the 2026-10-24/25 review
  (#986, #998, #1002, #1008, #1012, #1027) are decided direction and stay
  out of the active queue except for concrete stop-gaps; #1009, the
  syntax edition, is done last of them, after #1010 (a lossless printer and
  `takibi fmt`), its only prerequisite. [active] #1009 #1010
- 2026-11-01 The syntax review (#1006) is deferred until the kernel landed
  milestone, superseding the 2026-10-25 line that held it until before #789's
  token design and the next split of `process.tkb` or `syscall.tkb`. Work
  before it takes provisional spellings, as FrameRef did. [active] #1006
- 2026-10-25 The evidence a later write-up of Takibi's additions over Rust
  would need is collected as a by-product of ordinary work, never as a
  project: every defect followup answers whether safe Rust, klint, Kani,
  Verus or Flux would have caught the defect (bounded and deductive
  verifiers apart) (#1043, question 9 of the
  defect-followup skill); the trust ledger is a dated series with each
  row attributed to the rule that retired it (#986 slice 1); #742 stage 1
  records each program beside the same program under Linux on the same
  machine. No comparison rewrite is scheduled. [active] #1043 #986 #742
- 2026-10-25 The generated-only `__protocol_dma_*` builtins are hidden from
  user code (a call is an undefined function, `builtin::` does not name
  them, the names stay reserved), the five zero-use builtins are deleted,
  and `stable_replace` moves to a removed-words table. [active] #1004
- 2026-10-25 #1027 step 1's compiler-development flags are spelled
  `--internal-*` (`--internal-range-obligation-fault-control`,
  `--internal-trace-init-flow`). [active] #1027
- 2026-10-25 The solver boundary is fixed and guarded (#1055): obligations
  stay in decidable quantifier-free fragments (QF_BV, QF_LIA); `unknown`
  and timeout fail the build; z3 re-checks and never decides; a goal
  outside the fragment is not met by widening the logic but goes to a
  generated proof-assistant statement or stays a runtime check (#1031);
  an inference engine (abstract interpretation, Spacer) only proposes an
  invariant, and the proposal is re-checked as quantifier-free
  obligations; the SMT-LIB files stay portable so a second solver can run
  the corpus. [active] #1055 #952 #954
- 2026-10-25 Proof assistants, refining 2026-10-23: #955's six
  compiler-level entries justify the meta-level plumbing (#1054, scheduled
  for Milestone 3 by the 2026-11-27 decision): the
  pure rule functions in one first-order module, Lean 4 statements
  generated by the compiler and digest-checked, proofs written against
  them and closed with bv_decide/omega in a lane with Lean pinned like z3,
  Lean outside the trusted base. No in-house prover. Object-level proofs
  (.tkb programs) still wait for a defect in #955 that needs induction or
  a quantifier. [active] #1054 #955
- 2026-10-25 #742 stage 1: one rootfs image for QEMU and the RPi5, sized
  from its content (6 MiB, KERNEL_EXT2_IMAGE_LEN) so the board runs the
  same load; no second RPi5 build variant. The load programs are built
  from SHA-256-pinned sources into ~/.takibi-sessions/cache, so an image
  build on a cold cache needs the network; that is accepted. #638 stage 2
  landed before #742's baseline, which is taken at the commit before it
  (9860071e). ext2 fixes may land ahead of #1034, whose rows flip after.
  [active] #742 #638 #1034
- 2026-10-19 A rebase conflict confined to docs/SPACE_CHECKPOINT.json is
  resolved by code (scripts/checkpoint_rebase.py, used by land.sh and the
  coordinator): main's side, then the branch's own review, current for its
  pre-rebase head, re-recorded for the rebased head and fully checked. Any
  other conflict still stops the land. [active] #832
- 2026-10-14 sched_yield is implemented as a plain reschedule; harnesses fail
  fast on an unimplemented-syscall line. [active] #665
- 2026-10-15 RX capability split is option A (detached kept owner, holder refills,
  spare reserve with copy fallback; ring never fully drained, TLA+-checked);
  socket receive zero-copy waits for #497 measurement. [active] #740
- 2026-10-25 #981's remaining scratch: process_image_contexts becomes an
  explicit parameter (global state kept minimal), and
  kernel_process_claimed_pid takes option 1 so struct per_cpu does not
  grow. [active] #981
- 2026-10-25 #638 stage 2: preempt_off is a per-CPU count reached through
  TPIDR_EL1, with a debug-build runtime assert; the follow-up questions take
  the recommended answers. [active] #638
- 2026-10-25 #638: TPIDR_EL1 is read through a one-move .S helper
  (`kernel_cpu_offset`, its caller fixed by a call-graph build check), under
  the 2026-10-19 rule; no `mrs_tpidr_el1` builtin is added. The runtime
  preempt-count checks stay on in every image. [active] #638
- 2026-10-25 #987: check_model_function_map.py runs as a buildcheck over both
  kernels' call-graph tables (option A). [active] #987
- 2026-10-25 #994: DMA and cache-maintenance builtins move toward #637's
  direction (trust confined to named mint sites), after their relation to the
  DMA ownership model (#740 and related) is checked. [active] #994 #637
- 2026-10-25 #994: only raw-pointer cache maintenance (dma_prepare_tx/_rx,
  dma_finish_rx) is a counted raw site; ordering builtins and the dma_fixed
  finishes (check_dma_mint_files.py) stay as they are. usb_xhci_bus.tkb now
  holds two functions, the span export and the DCBAA clean. [active] #994 #637 #720
- 2026-10-29 #1028: the one-argument translation intrinsics (tlbi_vae1is,
  tlbi_aside1is, msr_ttbr0/tcr/mair/sctlr_el1) are counted raw sites, like
  #994's cache maintenance; zero-argument TLBI and msr_cntp_* are not.
  Chosen by the worker in the authorized B queue; open to the TCB review.
  [active] #1028 #994 #637
- 2026-10-25 #954 stage 2 is scoped by a stage-2 review first; its first item
  is #798 rebuilt inside the confirmed skeleton as linear facts the checker
  decides and z3 re-checks. [active] #954 #798
- 2026-10-25 #954 stage 2 scope: index bounds are in; items in order are
  #798 (order graph first, `entails` fallback), index bounds from versioned
  locals (committed; #798's site count sets when), then retiring the order
  graph. Index obligations share the 5 s z3 budget with their own report
  line. #799 is out and stays deferred until a site needs it.
  [active] #954 #798
- 2026-10-25 #921 closes on the measured front-end speedups; the shared
  multi-variant run is not built. #922 (domain-parallel codegen, at most ~25%
  on a solo build and nothing on a land) stays deferred until
  compile time is felt again. [active] #921 #922
- 2026-10-25 Loop invariants are not introduced for now; #954 stage 2 item 2
  closes without new code. When they come, the compiler infers them by
  default (abstract interpretation, z3 Spacer where its cost fits the 5 s
  budget), and the programmer writes an invariant or a proof only where
  inference fails. Evidence for #955. [active] #954 #955
- 2026-10-25 #1079 option (c): an execve reserves the new image's pages
  (extent, heap, stack, tables) before the old image is torn down, so memory
  exhaustion is refused with ENOMEM before the point of no return; an image
  read error after that point ends the calling process with a fatal signal,
  as Linux does, never the kernel. Exhaustion found by the load programs is
  welcome test evidence. [active] #1079 #1084
- 2026-10-25 #1041 option (A): DISTRO_ELF_SPAN_MAX is 256 MiB. With #1079
  in place a large image fails before commit or ends only its own process,
  so the bound is a sanity limit, not the OOM defence. [active] #1041 #1079
- 2026-10-25 #1035: hostile ext2 images are generated from seeds; the
  e2fsprogs f_* images (GPL data) are not downloaded. The compiler lowers
  dsb_ish/dsb_ishst to mfence on x86-64 for the host build, as the existing
  x86-64 atomics do. [active] #1035
- 2026-10-25 #1095: DDB's precise "no RX pending" on GEM uses a logic-free
  .S helper (dc civac; dsb) called through extern, restricted to DDB by a
  build check like the MPIDR read; no compiler builtin. Ask again if the
  work grows large. [active] #1095
- 2026-10-25 #1096 new effect [superseded 2026-10-26 by the next line].
- 2026-10-26 #1096 adds no effect: #1080 removed exec_args_store, its only
  adopter. #1096 is rescoped to the generator emitting TaskMutex for
  dma_owner slots (with a negative compiler test) and to the spare stack
  (moved out from under the run lock, or recorded as staying masked). A spin
  effect waits for the effect review (#789, #1135). [active] #1096 #789
- 2026-10-25 #1021/#1100 option (b): /pad stays #742's MiB rounding; the
  comparing lane's runner plants a dedicated doubly-indirect fixture on its
  own disk copy with debugfs. [active] #1021 #1100
- 2026-10-25 #1072 option 1 [superseded 2026-10-26 by the next line].
- 2026-10-26 #1072 adds no declaration syntax: #789's ranked capability
  tokens will place masking and unmasked locks relative to a named IRQ level
  and derive may_block from it. #1072 only names the rank-40 band as one
  constant with matching docs and messages; newcomer-readable levels are
  #1135. [active] #1072 #789 #1135
- 2026-10-26 QEMU lanes from a worktree do not run while a land's allcheck
  runs: host CPU contention inflates busy lane-seconds and trips silence
  watchdogs. Until #1145 makes the lanes wait on the land's lease, the
  coordinator holds workers' QEMU runs during a land. [superseded by #1635:
  land.sh holds land.lock for the whole land; no message is needed] #1145
- 2026-10-25 Assembly is a leaf (#1133): called from Takibi it returns to its
  caller and never relays between Takibi functions; asm-started paths save
  state and enter one Takibi function. #1080 option (A) is the first
  instance. A typed boundary declaration with a disassembly-checked register
  pass-through comes only where a value cannot avoid crossing assembly.
  Untrusted FFI re-validates what it returns (#1134). A pseudo-.tkb model of
  assembly is YAGNI: checking it would shake the trusted base.
  [active] #1080 #1133 #1134
- 2026-10-26 Licensing: Takibi stays GPLv3 ("version 3 or any later version",
  maintainer 2026-12-22, in every document as in dune-project), with an additional permission
  for the compiler's output and the listed Linux runtime support files
  (COMPILER_OUTPUT_EXCEPTION.md) so compiled programs are not GPLv3 works
  by compilation alone; the kernel and the compiler keep the GPLv3.
  Commercial licenses are offered on request. External contributions come
  under CLA.md (a broad license grant, copyright kept by the
  contributor), in place before the first external contribution. Sponsors
  go to the parent organization, Metasepi. [active]
- 2026-10-28 #1151 option (A): mmap gets its own region apart from the brk
  heap, MMAP_REGION_PAGES = 4096 (16 MiB), mapped on first touch, with its
  own per-process bitmap held by reference; brk keeps its 128 pages. The
  mmap region is outside #1079's exec-time page reservation (lazy, as on
  Linux). Cheap multicore and memory safety come first; the memory map is
  cheap to revisit later. [active] #1151 #1079
- 2026-10-28 #637 stage 3 order: virtio_net keeps its one DDB site in
  RAW_MINT_FILES (option d); then #1161 (virtio_blk typed queue), #1162 (one
  mint for device-visible addresses), #1163 (rp1_gem's writes), the IOMMU
  (#1032), and last #1164, the stopped-machine observation for DDB's ring
  reads (DDB is irregular; the IOMMU matters more). The file count is a
  proxy: the trusted core should end as protocol codegen, one address mint
  and MMU/IOMMU configuration. [active] #637 #1161 #1162 #1163 #1032 #1164
- 2026-10-30 #992: FrameRef carries its exception level as an enum-valued
  static index, `affine struct FrameRef[process: usize, level: ExceptionLevel]`
  with `enum ExceptionLevel { El0; El1; }`, the mechanism
  ScheduledProcessState already uses; a provisional spelling #1006 may rename
  mechanically. The Pending/Delivered index waits for #1000. [active] #992
  #1006 #1000
- 2026-10-30 #1032: every QEMU lane moves to -cpu cortex-a76, the RPi5's
  core, in its own slice before PAN. PAN uses a typed user_access window
  (option A): the window type is portable, and only its open/close assembly
  leaves are per-architecture (ARM PAN, x86-64 SMAP STAC/CLAC, RISC-V
  sstatus.SUM), keeping a later RISC-V or AMD64 port in view. Alongside PAN,
  a compile-time check that a kernel raw dereference cannot target a user
  address (refinements) is wanted; its feasibility is assessed first.
  [active] #1032

## 2026-10-29 #1032 keep the A53 build; one-interval user-address refinement now (#1184 later)
- Keep compiling for cortex-a53 even though every QEMU lane runs on cortex-a76: running without the newer instructions is a requirement.
- The compile-time user-address check uses the existing single-interval refinement, which works because the kernel range fits in one interval. Refinements over several disjoint intervals are tracked in umbrella #1184, which stays deferred (YAGNI) until a real need appears; its representation (for example a union of intervals) is decided when it is started.

## 2026-10-29 #1032 why the QEMU kernel is still compiled for cortex-a53 (refines the entry above)
- Compiling for cortex-a53 (ARMv8.0) keeps the compiler from emitting ARMv8.1+ instructions such as the LSE atomics, and running that kernel on cortex-a76 lanes checks it.
- PAN (ARMv8.1) is required at boot: a core without FEAT_PAN halts, so the kernel no longer boots on a real A53. The maintainer accepted this rather than pay for a no-PAN fallback: "no newer instructions" now means the code the compiler emits, not boot on ARMv8.0 hardware.
- No active reason to change the compile target, so it stays cortex-a53. Revisit only if a v8.0 board must boot or the A53 target starts costing work.

## 2026-10-29 #1193 lane receipts measure check and guest time only (option a)
- A/B runs showed no lane slowed by #1172 or #1032; the growth was build work and host noise counted as busy lane time.
- Build everything (dune, race-window kernels, buildcheck objects) before the first lane receipt starts, so receipts hold only check and guest time, and re-derive the budget from quiet runs of that measurement. Rejected: subtracting build time inside each lane (b), and re-deriving the number without changing the measurement (c, which #1123 discourages).

## 2026-10-29 #1193 the lane budget is re-derived from the (a) measurement (option 1, provisional)
- Under the new measurement a quiet allcheck spends about 4570 busy lane-seconds with no product cause; busy time follows host contention. The limit becomes the measured total plus the documented 30 % host-load headroom (about 5900), with the derivation in check_lane_budget.py. Provisional: re-measure after the cortex-a76 switch (#1032) lands. A contention-insensitive metric (CPU time per lane) is a separate issue.
- The stale kept green copy (4412) is deleted with the maintainer's approval so a green allcheck can be taken.

## 2026-10-29 maintainer decisions on the away list (coordinator file 2026-10-29_away2.md)
- #638 stage 4: D1 (a) an `!{interrupt}` function may be called only from `!{interrupt}`/`exception` functions or inside a masked region, and mints CPU authority there; D2 (i) a fallible `preempt_off (cpu) { ... } else { ... }` block, the else arm running without authority instead of stopping.
- #954 stage 3 scope: (C) contracts beyond init and index bounds first, starting with #986 slice 2 (region arithmetic and overlay length as z3-checked obligations, now authorized). Sparse-init lemmas (#109) and loop-invariant inference are taken when needed.
- #1089: (A) torn writes stay outside the ext2 recovery model, as on Linux ext2 (fsck after power loss); document the boundary and close.
- #1013: (A) one phase-wide linear BootPhase token minted by main, borrowed for set/read during boot, consumed by `boot_phase_end` immediately before secondaries start (CPU_ON); plain loads after.
- #1032 IOMMU: (B) the RPi5 BCM2712 IOMMU first, then (A) QEMU virtio-pci behind smmuv3, so neither platform is left without IOMMU enforcement. Stack guard pages: D3 (i) the entry switches to the overflow stack and reports; D1/D2 pending a Linux/BSD comparison.
- #1027 steps 2-3: start now. Q1 (b) `--regions` stays explicit (`--internal-regions`) until #750; Q2 (a) `--emit-tla`/`--emit-protocol-source` become `--generate tla|protocol-source <dir>`; D2 (a) struct-layout and exception-frame-offsets become facts files, effect-matrix and doc move to `--generate`; D3 the depfile becomes `facts/deps.d`.
- #779: (b) the region type carries line alignment and the split rules preserve it.
- #774: (A) a linear `IrqClaim[id]` from the IAR read, source clears return `IrqAcked[id]`, EOI takes only `IrqAcked`, the default arm proves `id` is no handled source; (a) the handled set is a const array per platform.
- #926: (c) deferred (a 24-hour GICv3 build host is no longer a priority).
- #901: (b) implement the ppoll sigmask as the first consumer of #1000's delivery chokepoint; (c) now: nfds > 0 with a non-NULL sigmask returns EINVAL (Partial in SYSCALLS.md) instead of spinning.

## 2026-10-29 maintainer decisions, second batch
- #1032 stack guard pages: D1 (a) static stacks first, then (c) process kernel stacks from an L3-mapped arena with permanent guards (#1226); D2 (i) unmap the bottom 4 KiB of the reserved half, keeping 12 KiB of poison for high-water evidence; D3 (i) as recorded.
- #1218: (B) shrink the /pad filler first, then (C) embed the image LZ4-compressed (block format, zero-block elision in front) and expand at boot. The LZ4 codec lives in kernel/lib as a general compressor/decompressor over borrowed regions, reusable for a later zram-like feature. Network boot (#555) comes later.
- #709/#710 (after the #1224 audit found no handle crossing the syscall boundary): #709 (a) at release the slot at the last generation retires instead of returning to Free, public API unchanged, with a test-only boundary injection; #710 (a) the insert outcome gains an `Exhausted` case, refused before any freelist mutation.
- #755: (a) an immutable integer binding keeps one static for its lifetime; (d) versioned statics for mutable bindings is considered later if a consumer needs it.
- #901: (c) now, (b) through #1000's chokepoint as tracked in #1225; no separate mask-restore path (a).

## 2026-10-30 maintainer decisions, third batch
- #779: (c) for now: line alignment is decided at each device-protocol P_init from the concrete b and o after monomorphization; (a), a visible `region line(T)` kind, remains the growth path if #1006 wants it spelled (issue #779 comment).
- #774: (A) with the handled set as a per-platform `enum IrqSource` instead of a const array: the IAR id is converted with the checked `match id as IrqSource { ... miss => ... }` (#608), claims are per-variant (`IrqClaim[Pmu]`), source clears take only their own claim and return `IrqAcked`, EOI takes only `IrqAcked`, `miss` consumes the claim through `irq_unclaimed`. Disequality facts are implemented when a consumer first needs them (issue filed 2026-10-30).

## 2026-10-30 maintainer decisions, fourth batch
- External code: never commit external software source (for example parts of the Linux kernel) to this repository; licensing becomes hard to handle. A reference copy, when needed, lives outside the repository under ~/.takibi-sessions/ so it can be grepped.
- #1027 step 3: (a) non-production compiles (overlays, race windows, fixtures, linux_user and test controls) pass `--internal-allow-unused`; check_kernel_compile_flags.py refuses any opt-out in production kernel recipes and KERNEL_*_COMPILE_FLAGS and allows it elsewhere only through a listed exemption with a reason. The COMPILER_OUTPUT_EXCEPTION.md wording change ("--facts and --generate options") and the trap diagnostic wording are accepted.
- #638 stage 4: nmi functions may also call `!{interrupt}` functions (IRQs are masked there).
- #1013: (2) the phase still ends at CPU_ON; `boot_once_get`'s first-slice check is "this cell has been written" (one written word per cell, value stays the first field). Second group: tcp.tkb's our_mac.
- #1032 IOMMU: confirm on the board whether pcie2/RP1 is behind an IOMMU; if not, try (B') confining RP1's DMA to one DMA arena through the BCM2712 PCIe inbound window.
- #1227: (A) the boot key comes from the device tree's /chosen/rng-seed (or kaslr-seed); the fallback when it is missing is pending.

## 2026-10-30 security configurations and #1227 fallback
- #1227: when /chosen/rng-seed is missing, (A2): derive the key from counter-timing jitter and warn loudly in the boot log; TCP keeps working, as on Linux and the BSDs.
- Configurations: the goal now is A (boot and work without special devices). Every degraded-security fallback goes through one named policy point, `security_floor`, which records each fallback taken (boot log and /proc/takibi); #1227 (A2) is its first consumer. A strict configuration B (require every security device, refuse degraded paths) is deferred; if wanted (for example for a FPGA RISC-V port), it is a const flip of security_floor that removes the fallback code, not a second build tree, plus a build check and one lane.

## 2026-10-30 #1164 stopped observation and #1032 reference
- #1164: (C) both `kernel_net_rx_frame_pending` functions borrow `MachineStopped[&kernel_world_stop]`, so a read outside the stop is a compile error; the two raw reads and their RAW_MINT_FILES rows stay. The `observe ... stopped` construct waits until #1006 takes up #777 and #789; #1164 stays open.
- #1032: the GPL Linux bcm2712-iommu driver may be read as a register-layout reference; the clone stays under ~/.takibi-sessions, outside the repository, and no code is copied.

## 2026-11-01 #1159 the log's partial line
- `kernel_log_core_state` keeps one line per CPU with an owner word: a byte from another owner retains the staged piece as its own record, and each byte is staged in a `preempt_off` region. Space decides it: a task-owned line (#613 option b) costs 640 B per live process. The row stays allow-listed, its cross-CPU reads under the world stop. [active] #1159
- 2026-11-01 #993: the scratch pools stay at KERNEL_MAX_CORES slots under preemption; a full pool is a bounded retry with interrupts unmasked, ended by the tick's switch to a holder (the route review's yield-and-retry; no synthetic voluntary switch). The order is mutation lock, then SyscallSlot or ExecWindowSlot, ProcessImageSlot, Ext2Slot, BlockSlot, lower TaskMutexes. [active] #993 #638
- 2026-11-01 #1323: lifecycle spans hold a linear `PreemptOff` token issued at span start and consumed by the resume path, and after_switch resets the count (the Linux schedule_tail shape). `PreemptOff[0]` is a provisional spelling. [active] #638 #1323
- 2026-11-02 #1350 direction E: PreemptOff spans must not reach may_block, and option A (dropping may_block from the pool locks) is rejected because that label is the handler ban. Short-hold unmasked locks (rank-39 pools, object refcount) hold the preempt count through `preempt_lock_raise`/`preempt_lock_lower`. [active] #1350 #638
- 2026-11-02 #1350: an explicit `no_handler_lock` effect carries the handler ban, derived from lock rank later by #789; may_block then means may wait on something that needs this core. [active] #1350 #789
- 2026-11-02 #1350: a failed fd clone's rollback closes run after the clone window's span ends, landing after #638 stage 8. [active] #1350 #638
- 2026-11-04 #1350 slice 2 option A: `no_handler_lock` is a subeffect of `may_block` only where a function value meets an expected fn type (it may fill a `!{may_block}` slot, not the reverse); every other rule checks each effect by itself. [active] #1350
- 2026-11-05 #638 stage 8 option A: the PMR reset at the resume path is removed; stage 9 asserts the expected PMR on an El1 resume instead (option D), and the type-level guarantee that no resume needs the reset is #850. [active] #638 #850
- 2026-11-07 #1159: the unprotected-global count is not written in prose (including docs/GLOBAL_PROTECTION.md entries): the `PASS global-protection` build line and the trust ledger's `unprotected_globals` are the record; dated entries name what moved. Older figures stay as history. [active] #1159 #1012
- 2026-11-07 #638 stage 9 slice 1: option D's assert (every El1 resume stops on a masked priority-mask shadow) holds without exception; the #1194 boot probe takes no IRQ mask of its own (option F) rather than masking by DAIF.I only (A) or a distinct frame type (G). May be revisited if another hand-made frame appears. [active] #638 #850
- 2026-11-05 #1352: wait4(pid) is fixed before #638 slice 4. A child's exit wakes a parent Blocked in wait4 only when the parent waits for any child or for that child's pid (Linux never returns a different child from wait4(pid)); a two-spinner fixture (fork, SIGKILL both, wait4 each by pid in order) stays as the regression test. [active] #1352 #638
- 2026-11-06 #567 option B: caller sets in allowed_callers.tsv; mint call counting stays in Python until #1376; goal is minimal .tkb-reading Python. [active] #567 #1376
- 2026-11-06 #1198: the lane budget sums each lane's CPU seconds; provisional limit 13800 until quiet re-derivation (two quiet allchecks and one beside a CPU hog, between lands); re-derived 2026-11-07 to 14900 (quiet 11466/11259, hog 12983). #1145: QEMU runners of other sessions wait while a land's allcheck holds land.lock. [active] #1198 #1145
- 2026-11-06 #1373: an EL0 fault in PID 1 fail-stops with the oops record, as Linux panics on killing init; other processes die with the Linux arm64 signal. [active] #1373
- 2026-11-06 #1350 (a)+(d): the span rule keeps rejecting an indirect call with no effect row reached while a PreemptOff value is live (as the preempt_off block and handler roots do), and an indirect call written in the span holder itself is judged by its own row: `may_block` in the row or no row is rejected. [active] #1350
- 2026-11-07 coordinator lands: finished branches land in small batches stacked on origin/main (byte-identical kernels: 4-5 per batch; kernel-changing: 2-3 or alone), ledger and space checkpoint re-recorded once per batch, a red batch bisected by halves. [active] #753
- 2026-11-07 #1416 option A: the net RX capability is an indexed linear struct NetRxCanAcquire[net] owning its device's ring shadows as private fields; NetPacket[pb, po, net], NetRxReplyReady and the stack's result variants carry the index, so a packet released to another device's capability is a type error and a shadow advances only through a borrow mut of that device's token. Two slices: virtio first, GEM on the board second. [active] #1416 #1159
- 2026-11-08 #1159 StopCell: shared words written only under the workload interval's stop are StopCell(T) in kernel/lib/occupancy.tkb (private value; stop_cell_set takes borrow MachineStopped[&kernel_world_stop]; stop_cell_get is a plain load); the classifier names StopCell as `stop`. Library rule, no typing change. [active] #1159
- 2026-11-08 #1159 guarded_ref: guarded_by(L) extends to private plain (non-Place) fields, reached only as guarded_ref(g, r.f) with a borrowed guard indexed by &L; the result is a non-escaping place (no copy) usable only within one statement; any other access is rejected. Ext2MutationGuard's index becomes &ext2_mutation_lock, as for RunGuard. [active] #1159
- 2026-11-08 #1159 step A option D: a value that belongs to one publication (set and used within one submit) is an argument of the protocol action, e.g. `transition xhci_ring_publish(Ready, target: usize, value: u32) -> InFlight`, not owner state data; owner state data is for values that persist across transitions. In-place owner moves are a separate compiler issue. [active] #1159
- 2026-11-08 #638 stage 9 stand-ins: ext2_fixture runs under BootPhase (boot_phase_mint moves before it; BootPhase now also means "boot core only, nothing else running"). The gem_tx fixtures get a test-driver-phase token (1462, milestone 1); until it lands their stand-ins are a reviewed comment plus a TRUSTED_BASE row naming that issue. [superseded by 2026-11-08 #638 stage 9 stand-ins (ext2 like gem)] #638 1462
- 2026-11-08 Annotation-free verification techniques (CHC/Spacer, abstract interpretation, Houdini candidates, k-induction) enter only as proposers under #1055 rule 4, in the cost order of #1456's ladder (checked `noreturn` on Takibi functions first, then wider Houdini candidates, then abstract interpretation with widening, then Spacer); bi-abduction, termination analysis and dynamic invariant detection are not adopted; the technique table on #13 (2026-11-08) is updated by diff, not rewritten. [active] #1456 #13
- 2026-11-08 Re-examining whether a formal method applies is evidence-driven, not calendar-driven: defect-followup question 10 per defect, the #954 stage reviews, #955's decision point, and a stall of the ratchets over a quarter (the #954 guards, scripts/invariant_stop_sites.tsv, docs/UNSAFE_INVENTORY.md, scripts/raw_deref_budget.tsv); a quarterly review by the maintainer, started from the #13 table, is the fallback when none of these fired. [active] #1456 #955
- 2026-11-08 #1159 (1a): a protocol action's value argument may be a borrowed guard `g: borrow G[&L]`, so its lowering reaches guarded_by(L) fields with guarded_ref; owned or sink guards are rejected. Applied to the xHCI transport words under block_device_lock. [active] #1159
- 2026-11-08 #1159 (2): a guarded_ref place of array type may decay to a slice or be sub-sliced only as a call argument to a borrow / borrow mut parameter or to slice_copy / slice_eq; it is never bound, returned or stored. The usb_provision buffers become UsbProvisionBuffers guarded_by(block_device_lock). [active] #1159
- 2026-11-08 #1159 (3): exception_evidence.tkb rows: debugger-set arms get a `debugger_set` class from scripts/debugger_set_globals.tsv; crash-path words become AtomicWord; per-core words become per_cpu (with stopped_read), crash_snapshot_per_core through a published copy; DDB records become DdbState guarded_by(kernel_world_stop), reached by guarded_ref with a borrowed MachineStopped. Debugger support may compromise; do not over-engineer it. [active, except the `debugger_set` class: since #2138 those words are AtomicWord] #1159 #2138
- 2026-11-08 #638 stage 9 stand-ins (ext2 like gem): the ext2 fixture runs from kernel_test_driver_run after boot_phase_end and CPU_ON, not before boot_phase_mint (the earlier line's premise was wrong), so it is treated like the gem_tx fixtures: both borrow the #1462 test-driver-phase token, and BootPhase keeps its meaning. The three static_assert(KERNEL_PREEMPTIBLE == 0) stand-ins are removed. [active] #638 #1462
- 2026-11-08 #1462 TestDriverPhase: a linear TestDriverPhase[&flag] (kernel/kernel/test_driver_phase.tkb), begun once in kernel_test_driver_run and consumed by kernel_process_boot_handoff (or ended where the driver gives up before PID 1 is built); borrowed by the ext2 and gem_tx fixtures. Its premise is checked at the begin by run-time stops (CPU 0, not handed off, the current record is the boot thread) plus one TRUSTED_BASE row; no ProcessCurrent witness (it cannot cross the driver's second execution reset and proves nothing more). The NIC SPI pin is out of scope. [active] #1462 #638

- 2026-11-09 #1159 item 1 (3C), option (a): an exception-only trusted CpuHere mint is confined to exception_evidence.tkb, without a preempt-count change or TPIDR check; the per-core words use per_cpu, stopped_read and a published copy as applicable. [active] #1159
- 2026-11-09 #1159 item 2, option (a): a private linear reset-confirmation token may be accepted and consumed as a protocol action argument; this language extension is authorized for virtio_used_reset_confirmed. [active] #1159
- 2026-11-09 #1159 item 7, option (b): virtio_blk_queue and virtio_net_queues use guarded_by(block_device_lock), with trusted address-of confined exactly to setup/mint sites; this supersedes the earlier whole-ring protocol preference for these queues. [active] #1159
- 2026-11-09 #1159 item 8, option (c): every IoHandle attach borrows BootPhase, enforced by a build check or wrapper, and IoHandle has the handle protection classification; no per-MMIO overhead. [active] #1159
- 2026-11-09 #1159 item 9: investigate private-global naming in guarded_by and narrow classifier boundaries for truly test-only state; distinguish diagnostic/evidence state compiled and used on production paths, evaluate retained trust and coverage, and never infer exemption from a filename or suffix. This is proposal/design only: the detailed exemption rule awaits maintainer review; no blanket production-state exemption or general weakening is approved. [active] #1159
- 2026-11-09 #1159 timeout/xHCI calls are accepted: virtio_blk_timeout_first/last are protected under block_device_lock with DDB reading published copies; xhci_init_description's boot report takes the guard when its callers may block, otherwise SetOnce with a stop on a second attempt. [active] #1159
- 2026-11-09 #1472 option A: require RootHeld at root-activation entries first; option B, broader compiler and PTE-write authority, waits for a concrete need. [active] #1472
- 2026-11-09 #638 ExecutionState: migrate the CPU-indexed execution state and its callers to existing per_cpu/CpuHere authority before the preemption flip; measure hot-path costs on RPi5. Hand-written caller review is not the chosen substitute. [active] #638
- 2026-11-09 #1481: implement scheduler-backed wait-queue sleeping Mutexes before the preemption flip, retaining spin-only short, IRQ and preemption-disabled paths. A yield/retry loop is not the requested replacement; preserve typed lock/stack ownership and measure fast-path and contended costs. [active] #1481
- 2026-11-09 #1330: investigate and remove exceptional core-0 syscall placement now, including the fixture-only refusal and stale descriptor gates where their safety obligations are met; do not adopt blanket core-0 pinning. Explain any concrete remaining blocker instead of silently weakening synchronization. [active] #1330
- 2026-11-09 #1481 lifetime foundation: implement authority-derived lifetime ties for returned linear guards (option A), with borrowed scoped callbacks at the entrances that need them (option B). Reject phase-ended guard use and escaping authority/loans; preserve callback effect and lock contracts. Prefer erased proof and direct dispatch where possible, and measure actual costs. This authorizes the required compiler ownership/callback extensions, not a general closure framework. [active] #1481
- 2026-11-09 #1481 bootstrap: try explicit nonblocking acquisition in the secondary boot probes; ordinary sleepable task paths use the scheduler-backed waiting Mutex. Keep contention outcomes observable and retain the existing phase boundaries. Do not add a dedicated bootstrap stack; its space cost is not accepted. [active] #1481
- 2026-11-09 #1472 compile allocation: investigate allocation reduction briefly first (option C); if no clear inexpensive reduction resolves the ceiling, stop deeper investigation and refresh the budget from the final measurement with about 25 percent headroom (option A, existing #923 policy). Small compiler-performance work and this budget refresh are authorized; preserve the accepted programs and static guarantees. [active] #1472 #923
- 2026-11-09 #1486 publication classification, option A: only exception_evidence.tkb::crash_snapshot_published may receive a scoped publication classification when its existing publication type checks, closed CPU/slot/writer/reader source checks and compiled caller confinement all pass. Fail closed when a premise is missing; no generic publish-record exemption or allowance rename. State the build-checked trust boundary separately from compiler guarantees. [superseded by 2026-12-24 #2138 protected globals: the compiler's class `publish`] #1486

- 2026-11-09 #638 exec reservation: investigate option A, an explicit linear reservation owner borrowed through allocation entrances, before the preemption flip. Preserve pre-teardown reservation and use existing types first; no whole-exec PreemptOff, implicit CPU ownership, generic allocator redesign or new language rule is authorized by this direction. [active] #638
- 2026-11-09 #1488 casts: implement the minimal frontend rejection of struct values, including AtomicWord, cast to raw or aligned pointers, even inside unsafe. Preserve valid integer/pointer/reference/array/slice conversions; cover rejection and valid LLVM generation, and run maintained allbuild. No atomic auto-unwrapping or general cast redesign. [active] #1488
- 2026-11-09 #1159 ASID initialization: proceed with the narrow typed initializer-writer direction for asid_bits/asid_last. Preserve initial 8/255 values, MMU-off ordering, debugger seeds and plain hot-path reads; use existing private types/borrows first. New type rules require a separate proposal; no readiness stop/default change or MMU-off atomic bypass. [superseded by 2026-12-24 #2138 protected globals: a write-once form with an initial value] #1159
- 2026-11-09 #1159 crash trace: choose option A for kernel_crash_trace and its next indices: ordered word protection plus a bounded coherent-snapshot procedure, a bounded model with failing controls, and actual trace-on/off cost measurement. Preserve the reviewed diagnostic format and chronology; no infinite retry or general framework. [active] #1159
- 2026-11-09 #1159 stopped writes: choose option A, a restricted scalar/enum leaf store into real per_cpu storage under a borrowed complete MachineStopped. Check the CPU index and mutable leaf type; return no pointer, reference, view or reusable authority. Preserve stop/reset/report order and verify frontend/lowering, positive/negative tests and allbuild; no new stop or mint is authorized. [active] #1159
- 2026-11-09 #1158 Linux comparison: investigate SWD Linux boot on the same RPi5 and USB device configuration for repeatable comparisons. Kernel delivery and benchmark root/data media are separate boundaries. Preserve and label prior SD/USB observations; use genuine same-board, same-build/argument results and verify the Linux handoff before hardware changes. [active] #1158

- 2026-11-10 #1159 production-reachable boot/selftest state: choose option A, retaining typed guard/owner/phase protection rather than a live-fixture exemption. Review intentional race negatives individually so their test mechanism is preserved. This does not approve a new private-guard naming rule or other unproposed language capability. [active] #1159
- 2026-11-10 #1481 boot mount: implement option A, preserving per-command acquisition, cache/read-ahead, epoch and publication behavior with explicit driver-phase and Busy outcomes. Measure the completed mount path and its I/O, cache, acquisition/wait/hold and parsing costs on the RPi5. Present measured bottlenecks and options including no optimization; do not assume option B or any other optimization is selected. [active] #1481
- 2026-11-10 #1489 immutable global arrays: implement option A, carrying existing readonly provenance from immutable global array roots through indexing, decay, aliases and subviews. Reject safe mutation and writable-alias exposure, preserve valid mutable/readonly uses, update SPEC and test maintained callers with allbuild. No new storage syntax, runtime token or readonly-BSS feature. [active] #1489 #1159
- 2026-11-10 #1489 FDT callers: choose option A, copying immutable fixtures into fresh mutable arrays, provided the required adaptation is confined to native tests. Verify that premise and measure actual frame/storage costs; do not weaken readonly propagation or silently broaden this approval into a production FDT API migration. [active] #1489
- 2026-11-10 #1159 UART registration: implement the recommended short IRQ-safe guarded exchange/snapshot, invoking callbacks after guard release. Safe replacement after boot is required. A callback selected before replacement may finish afterward while its code and referenced resources remain live. Preserve callback effects and IRQ/rank contracts; this does not approve generic dynamic resource reclamation or code unload. [active] #1159
- 2026-11-10 #1491 HTTPd deadline: investigate and implement option A within the root peer, existing host controls and, if necessary, existing aggregate CPU/concurrency scheduling. Preserve the full 31-second accept regression, 270-second ceiling and original ARP/HTTP verdicts; add no lane, budget increase or omitted check. Measure concrete scheduling tradeoffs before choosing a structural restriction, and do not count diagnostic-only admission failure or a passing retry as a fix. [active] #1491
- 2026-11-10 #1159 boot exec scratch: choose option A, reusing the existing slot-owned pool with build checks strengthened for function-value and indirect entry paths. Preserve reacquisition, sleep, return and pool-rank checks. Verify derived-slice and returned-plan lifetime with real-API negative controls; owned_by alone is not evidence of that lifetime guarantee. No new pool, mint, language rule or exemption is approved. [active] #1159
- 2026-11-10 #1491 scheduling: choose option A, a measured capped MODELCHECK_JOBS default only under allcheck, preserving explicit overrides and standalone modelcheck/cicheck-models defaults. Trace controls share the existing model queue; preserve the original network verdicts and budgets. [active] #1491
- 2026-11-10 #1493 function-value effects: choose option B, enforce actual transitive effects at explicit function-pointer contract boundaries and migrate maintained callers. Preserve existing IRQ logging, rank and masking rules; a required logging architecture or new semantic choice must return for review. Current-target build confinement is not the selected guarantee. [active] #1493 #1159
- 2026-11-10 #1493 UART input flow: choose option A, publish bounded STOP/START requests from RX/read/termios and serve them through the existing TX IRQ, without waiting for FIFO/queue space at request sites. Preserve IRQ logging restrictions; review state ordering, queue-full, peer pause and emergency-console behavior with existing models/tests. Add no periodic poll or ordinary-context worker. [active] #1493 #830

- 2026-11-10 #1158 Linux comparison: choose the cold-only SWD handoff and minimal RAM init, then use the same whole-device raw ext2 USB root for the benchmark. Verify the cold handoff and USB read-only first, then perform only the reviewed USB metadata preparation with backup and recovery. Preserve the partition layout and use a physical power cycle for OS transitions. [active] #1158
- 2026-11-10 #1493/#1494 DDB refusal output: on Busy or Partial, print immediately only after acquiring the existing console try-lock. If unavailable, use the existing IRQ-safe diagnostic retention path. Preserve the complete-stop path and normal TX and flow-control behavior. [active] #1493 #1494
- 2026-11-10 #1497 frame checks: use a small private C++ bridge to enable LLVM 19 static stack-size metadata. Require valid metadata for covered generated functions, preserve existing exceptions and the frame ceiling, and verify both targets in normal and debug builds. Consider a future LLVM upgrade separately. [active] #1497

- 2026-11-10 #1500 nested indexed places: choose option A. Apply existing consumed-owner and held-span checks throughout nested indexed places while preserving evaluation and place semantics. Verify faithful rejections and valid live-owner uses. [active] #1500
- 2026-11-10 #1159 boot exec scratch lifetime: explore option A, tracking the scratch owner through aggregate fields, variants and direct-call results. Use the real ELF APIs to measure the reach and limits of static tracking and assess other applicable shapes. Keep the existing pool and require evidence before adopting a broader language rule. [active] #1159

- 2026-11-11 #1159 pin sharing handles: publish all 32 validated handles together through one SetOnce. Read one bounds-checked handle by value without copying the array or returning a reference. Preserve the existing locking, timed loop and late-worker retention. Verify generated copies and the existing frame ceiling on both targets in normal and debug builds. [active] #1159

- 2026-11-11 #1159 boot exec scratch lifetime: adopt option A after the prototype. Design body-checked argument-to-result lifetime dependencies for the direct calls, aggregate copies and variant/match shapes required by the real ELF APIs. Reject unsupported retention and unknown external or indirect transfer. Preserve the pool and runtime representation; validate production callers and measured frame/space costs. [active] #1159

- 2026-11-11 #1502 contains_stable_owner: choose option A. Apply the existing type-syntax checks throughout indexed and sliced bases. Accept the structural predicate on erased views consistently in direct and nested expressions as specified, while rejecting actual runtime layout queries with source diagnostics. [active] #1502

- 2026-11-11 #1481 RetxGuard: choose option A. Migrate the single acquire/release pair to the existing PreemptOff[0] counted short contract, retaining lock identity, rank, handler restrictions and physical unlock before span end. Per-entry retry identity is a separate requirement. [active] #1481

- 2026-11-11 #1481 private-stack admission: choose option B. Design ordinary blocking-acquire APIs to require scoped authority proving eligibility to park, and review boot, driver and idle diversions together. Bind trusted admission minting to the actual private stack, current task generation and physical ownership. Do not treat Running, RootHeld or FrameRef alone as sufficient. [active] #1481

- 2026-11-11 #1159 scratch lifetime origins: choose option B at the direct-reference boundary. Track owner provenance through direct addresses of owned_by places, pointer projections and reborrows as well as slices, aggregates and direct results. Check existing staging and block-write callers under these rules. Preserve explicit external/indirect trust boundaries and reject unsupported retention. [active] #1159

- 2026-11-16 Prevention placement: compiler acceptance rules in OCaml in the compiler; repository checks needing Takibi analysis in standalone OCaml reusing compiler analysis; external-fact checks without Takibi interpretation may stay Python. Classify responsibilities before adding or extending checks; no blanket script rewrite. [active] #567

- 2026-11-17 #1513 ordinary reference lifetimes: proceed with inference of direct-call argument/result dependencies, with finite termination and measured compile time, memory and annotation impact. If inference is impractical, propose concrete annotation additions to the maintainer before switching; no automatic annotation migration. Keep legacy @ contracts separately reviewed. [active] #1513 #1159

- 2026-11-19 #638: keep the general EL1 preemption switch gated while checking CPU affinity at the migration consumer, exec reservation at the allocator debit, and the boot-thread CPU sample under its own entry conditions. Continue preemption implementation and validation while the switch is gated. [active] #638

- 2026-11-19 #1513 page publication: identify the publication boundaries and infer allocation, zeroing and copy facts for the same ownership interval. Bring any additional explicit contract back with its spelling and occurrence count. Validate MMU-table scope and the three-way initialization result independently. [active] #1513

- 2026-11-19 #1513 block completion: require the modern virtio used length to cover the writable data and status before reporting success. A short final completion returns DMA ownership but fails the request. [active] #1513

- 2026-11-19 #1491: lower the allcheck-only default model job cap from 16 to 8. Retain explicit overrides, standalone and CI defaults, the HTTP idle wait and lane budgets. [active] #1491

- 2026-11-19 #1159: prototype a typed FD probe reference while retaining real retain/release operations. Test a narrow PID 1 metadata lifetime contract and measure stack usage, retaining permanent storage if the frame does not fit. Establish the diagnostic ring ordering locally before considering a shared builtin. Use the existing guard for protocol trace report state and row copies, answer concurrent open/close with Busy, and print outside the guard. For the freelist fixture, keep intentional race controls and require test-scoped quiescence for setup and cleanup. [active] #1159

- 2026-11-19 #637 saved_sp: first test retaining the storage format while tying the save/restore API to the process generation and stack owner. Include cross-process and old-generation rejection controls. [active] #637

- 2026-11-19 #1513: use one requires init(page_bytes(page)[0..<PAGE_SIZE]) clause on the common address_space_map_page entry. Interpret the accessor as a body-checked owner projection without runtime evaluation. Infer allocation, zeroing and copy facts in the same ownership interval. [active] #1513

- 2026-11-19 #1513 Pipe publication: pilot one initialized-fields precondition for the current RegionSlot at the Pipe publication boundary. Keep the existing initialization write and its trusted slot-address correspondence. Confine the pilot to Pipe; ring-length checks and other RegionPool consumers remain separate. [active] #1513
- 2026-11-23 #1513 projected Pipe lock: use one lockword declaration, two checked transition clauses, and one projected owner field obligation. Verify acquire and release through resolved bodies, tie the hold to the exact live pin, and retain it across linear owner moves. Keep rank, raw pool, atomic and scheduler trust boundaries. Add no runtime state, checks, or call-site annotations. [active] #1513

- 2026-11-19 #1513 dynamic L3 publication: use one requires init(page_bytes(l3)[0..<PAGE_SIZE]) clause on the owner-checked L3 publication boundary. Keep the existing raw descriptor-store ordering and use one typed clear. AArch64 zero_fill may use 64-bit stores for exact ordinary byte subslices with a full word count, with no alignment promise beyond the byte view. Boot-root and identity-table contracts remain separate. [active] #1513
- 2026-11-29 #1159 milestone acceptance: require zero unreviewed globals and accept the existing named-reader allowances for the diagnostic ring, synthetic scheduler frames and freelist fixture. Retain their separate revisit conditions. Use the build report and trust ledger for the current count. [active] #1159
- 2026-11-29 #1159 diagnostic ring: retain the existing publication protocol. The generation-tagged slot reservation remains an experiment. Revisit on evidence of overlapping same-core writers in a maintained path, with matched RPi5 recording cost and drop behavior. [active] #1159
- 2026-11-29 #1159 boot fixture frames: retain fixed storage. Revisit transient storage when every exit after saved-SP publication is shown to clear the reference before the frame owner ends, including failed fixtures and peers that can observe the record. Check that the saved address cannot outlive the backing owner. [active] #1159
- 2026-11-29 #1159 freelist fixture: defer the registration-role prototype and revisit it at the next review of the remaining global protection allowances. Check whether the existing quiescence and participant authority can confine the remaining raw addresses while keeping the intentionally unlocked control. Compare remaining allowances and generated stack cost before deciding on adoption. [active] #1159
- 2026-12-10 #1586 frame-free sleep (D40): a task sleeps in place, found from the CPU; a TaskMutex sleep departs to idle, is uninterruptible, and a caller with no task or no own stack spins (counted). Language principle: a checker-only word may state a run-time-checked trusted claim when it is confined to one function per kind; `preserves_witness_<Kind>` is that exception to the 2026-10-24 no-new-word rule, and the compiler refuses a second preserving function. Scratch slots may be held across a sleeping lock wait but not across an event wait. In-place event waits are a separate issue. [active] #1586 #850
- 2026-12-21 #1957 slice 2b, D40 extended for one event wait (maintainer decision 2026-12-21, option 1): ppoll with descriptors on an EL0 frame sleeps in place under ProcessWaitReason::PollTable, the first interruptible in-place event wait. It holds one linear PollTable (SPEC's runtime-cardinality transaction over its caller's entry words, at most 8 registrations a call) across the sleep, registering per pass and removing every entry before it scans again or returns; records are held by (address, generation), and an entry whose record was freed meanwhile is forgotten, not pinned. A wait-queue walk (poll_triggered), every tick (#1970's floor and the deadline) and a signal its mask lets through end the sleep; kernel_process_block_would_miss rechecks poll_triggered and a pending caught or terminating signal; wakes do not touch its frame. It ends its ProcessCurrent before the sleep and takes it back from its wait identity after (no new witness-preserving function). No scratch slot is held across it. The ppoll sigmask (#1225) is installed for the whole call through the rt_sigsuspend swap: restored before a ready, expiry or error return, left for the signal frame on EINTR. Other event waits stay rewinding. [active] #1957 #1225 #1586
- 2026-12-22 #1957 slice 2b (maintainer): the init-obligation cold budget goes from 5.0 to 5.5 s (10 s since 2026-12-26); a warning when a share passes 90 percent is separate work (#1999). Poll entries that are generation-checked rather than pinned across the sleep are accepted. [active] #1957 #1999
- 2026-12-26 #1182 #1319 #1186 #1999 init-obligation budget (maintainer): the
  budget is 10 s. A sum of cached cold times over 5 s is measured again, once and
  uncached, before anything is judged or reported, and the new times replace the
  cached ones; past 5 s of new times a NOTE names the kernel and its share.
  Not taken: to leave out times taken at a high host load, because the entry
  would then have no time and the share would be too small. Replaces the 5.5 s
  and the 90 percent of the 2026-12-22 entry. [active] #1182 #1319 #1186 #1999
- 2026-12-10 #1654 takibi-hardware publishing: agents publish takibi-hardware only through scripts/hardware_publish.sh <clone> [<rev>], which refuses unless rev fast-forwards the remote main, runs takibi-hardware's make ci in a clean checkout of exactly rev under the hardware-checkout lease and the land wait, pushes rev to main without force, and commits the hardware.lock bump for the normal land. The permission settings allow only that script, never a bare git push to takibi-hardware. [active] #1654 #1640
- 2026-12-10 #1563 RV32 user ABI (D11): Takibi's RV32 user space is the Linux rv32 ilp32 ABI as is (time64 syscalls only). Bootstrap user binaries come from takibi-hardware's pinned BusyBox/musl. Syscall numbers absent from rv32 return ENOSYS. ELFs needing the C extension or hard float are accepted and take SIGILL. The 451-453 syscall-number collision goes to a separate issue. [active] #1563 #50
- 2026-12-11 #1655 defect ledger: every defect gets a row in docs/defects.tsv (public English summary, never audit text); docs/DEFECTS.md is generated from it and langcheck refuses a stale copy, a malformed row, or a defect-closing commit (Found-by not design) without a row. The backfill (scripts/defect_ledger_backfill.py, input the private audits) is keyword-classified; DEFECTS.md states its coverage periods and that auto class/rung are unreliable (50% / 65% on a 50-row sample) with reviewed-only totals. [active] #1655
- 2026-12-17 #1671 Sv32 scope (slice-(b) plan Q2(a)): the riscv32 harness root keeps its own Sv32 primitives (kernel/arch/riscv/mm/sv32.tkb); kernel/arch/riscv/mm/mmu.tkb against the neutral mm API, and #1610 (root page count as an arch const) with it, are deferred to #1841, because neither can run until the rest of the riscv arch interface exists. #1671 closes with harness slices a-d. [active] #1671 #1841 #1610
- 2026-12-20 #1841 slice 6c AtomicU64Cell (maintainer decisions (A), then (b)): the RV32 cell is a sequence lock whose writers take the sequence even-to-odd by compare-swap with the local IRQs masked, so a cell may have several writers (AtomicU64Cell.tla models two); on AArch64 it stays one AtomicWord. No cell writer and no masking lock may be reachable from an `nmi` root: kernel_world_stop_serve no longer computes the stopped pid (it took process_pool_lock, #1929); DDB looks it up with the world stopped (kernel_process_stopped_frame_pid). scripts/buildcheck_nmi_reachable.py refuses any such path in the four kernel call graphs, with no allowlist. Relation to #1601: the counter AtomicU64 keeps no atomic_u64_store on RV32; values stored outright use the separate cell. Relation to #1921: #1921 adds a compiler-checked writer capability to this cell type (and may narrow it to one writer); 6c's multi-writer CAS is the run-time protocol it would check. [active] #1841 #1929 #1601 #1921
- 2026-12-22 #1841 slice 16 D1 (maintainer, option A): the riscv32 mmu operations over kernel/mm types that kernel/mm/address_space.tkb needs (mmu_init_root, mmu_pte_update, mmu_pte_clear, mmu_pte_reprotect, mmu_user_leaf_install, and the two these uncovered in the same functions, mmu_clear_user_table and mmu_user_leaf_remove) live in a companion file, kernel/arch/riscv/mm/mmu_space.tkb, listed in CORE_SET (scripts/buildcheck_riscv32_compile.py) and type-checked against the real neutral types before the core compiles as a whole. They are not executed until the process core links. core_failures refuses every unpinned diagnostic first, so a type error in them cannot pass. Supersedes the 2026-12-18 condition, recorded on #1841, that they wait for the first slice whose closure compiles. Rejected: splitting address_space.tkb, and keeping that boundary. Open: how the process stack alias tables reach every root (D2). [active] #1841
- 2026-12-22 #1998 (maintainer, option A): the ext2 fixture image goes from
  6 to 8 MiB (8192 blocks of 1 KiB), one full block group and the most this
  ext2 code takes; the floor of 128 free blocks stays. The added blocks are
  in `/pad`, because the boot fixture fills every free block and refuses more
  than 540; a new program takes its room from `/pad`. Replaces the 6 MiB of
  the 2026-10-25 entry on #742. Rejected: a lower floor (the stall at 18 free
  blocks is unexplained) and removing content (stress-ng is about half of the
  image). [active] #1998 #742
- 2026-12-22 #2135 borrows from authorities (maintainer): (1) a guard passed beside a writable view of what it protects is a conflict, also as `borrow`; a function that needs only the view takes only the view. Rejected: accepting it, because the callee can make a second view; a separate "lock is held" witness, which no call needs now. (2) Different constant keys to `region_at` are different places, as constant indices are; other keys may overlap. (3) ProcessRecord is split into parts by what protects them (decided 2026-12-23, instead of declaring its fields one by one; condition: static strength at least that of the declarations). A part is a private field of a state file, and an accessor there returns it only for its authority: the run lock's guard, or the process itself or its owner. What a process alone writes and other CPUs need is kept a second time under the run lock, written by the same functions. A field that no authority protects goes to the maintainer. Pipe and socket records are split too. Open: the notation for a parameter that names the lock of its view. Until it exists, the nine calls whose callee does not use the guard keep the parameter, because dropping it would let a view made without the lock in. [active] #2135
- 2026-12-23 #2322 fan by temperature (maintainer, option D; amends D55, 2026-12-11, #1666, which had no temperature curve): the RPi5 kernel starts the fan at 60 C and stops it at 50 C, full on or off, no PWM. Off at boot, so board tests and overnight lands stay quiet unless the board gets hot. `on` and `off` written to /proc/takibi/fan win until `auto`; benchmarks still command `on` and give the fan back afterwards. No reading means the fan runs. Rejected: leaving the firmware's throttling as the only protection at 2.4 GHz, and running the fan from boot. [active] #2322 #1666
- 2026-12-23 #1841 block device of the riscv32 kernel (maintainer, option A): it starts without one. Both drivers below kernel/drivers/block/memory.tkb answer absent (kernel/platform/soc_i9/block_absent.tkb), as the USB one does on QEMU arm64. Room for storage stays: a driver for the takibi-hardware SoC, its SPI flash for example, takes that file's place without a change to the users of memory.tkb; which storage is decided after the kernel boots. Rejected: virtio-blk on QEMU virt as a stand-in, which the SoC does not have. [active] #1841 #1628
- 2026-12-23 #2449 pull requests end as "Merged" (maintainer): a pull request enters `main` as a merge commit that keeps its author's commits and hashes, so GitHub marks it as merged by itself when the land pushes; "Closed" reads as a refusal to someone who contributed. The land still pushes only the exact commit that passed `make allcheck`, GitHub's Merge button stays unused, and worker branches are still rebased. Rejected: a force-push of the rebased commits to the pull request's branch, and GitHub's merge queue. Accepted cost: `main` branches at pull requests and an author's intermediate commits stay, so a bisect may need `--first-parent`. [active] #2449 #2404
- 2026-12-24 #2136 ownership check on the common IR (maintainer): a linear
  value may stay unconsumed only at a declared kernel stop, not at any other
  call that does not return; an endless loop that holds one is refused; a
  `break` that is right on every path is accepted; code after a stop is not
  judged. A stop is
  declared `!{noreturn, kernel_stop}`. [active] #2136
- 2026-12-24 #2135 step 4 (maintainer): `guarded_by` names a field of the same
  struct, so a lock inside a struct can protect the data beside it. [active]
  #2135
- 2026-12-24 #2135 #2509 which lock a guard holds (maintainer, option C): the
  guard's type names the lock field once, `guards(LockedCell.lock)`, and its
  index is the address of the struct. Signatures do not change; a struct with
  two locks has two guard types. Rejected: Clang's `REQUIRES(c.mu)` form, which
  makes a private lock field part of public signatures. Not covered: a lock in
  another struct than the data. [active] #2135 #2509
- 2026-12-24 #2301 overloads (maintainer): a call is selected by variant
  instance and by slice length. Two overloads that differ only in the range of
  an integer or in the minimum length of a slice are refused, because a test
  of the argument would choose the function. [active] #2301
- 2026-12-24 #2227 (maintainer): giving interrupt guards back out of order is
  refused. The rule covers interrupt guards only. [active] #2227
- 2026-12-24 #2272 function pointers in globals (maintainer): a mutable global
  that holds a function pointer needs an initializer, else it is a compile
  error. An initializer may name a function, and a type with private fields
  may be initialized by a compile-time function of the file that owns it.
  The form of that function is a body that is only `return { ... };`: no new
  word, and no run-time code. Struct literals of such a type stay refused in
  other files.
  Rejected: an "unset" variant, which costs a test at each call for a state
  that should not exist, and a trap at the call. [active] #2272
- 2026-12-24 #2138 protected globals (maintainer): the compiler's class table
  is the definition of "protected". Values written before the MMU is on get a
  write-once form with an initial value that must be safe to read before the
  write; BootOnce stays the normal choice. A private `struct publish` global
  reached only through the publish built-ins counts as protected; no claim
  token for each slot until a real case asks for one. `dma_prepare_tx` counts
  as a publish access: it cleans the cache and changes no byte. [active] #2138
- 2026-12-24 #2137 reach of `unsafe` (maintainer): the compiler derives
  whether making an authority needs `unsafe`, and its error names the reason;
  `&p.f` through a raw pointer needs it only when the result is a reference or
  a slice; an extern that is safe for every argument gets one reviewed wrapper
  instead of a `safe` word, so the wrappers are the boundary of the trusted
  code. [active] #2137
- 2026-12-24 #2137 names of extern wrappers (maintainer): the wrapper takes the
  old name and the assembly symbol is renamed (`_asm`); `kernel/RAW_MINT_FILES`
  has a second kind of entry, `extern <file>`, for files whose `unsafe` only
  calls an extern function. [active] #2137
- 2026-12-26 #2137 form of `unsafe fn` (decided by the maintainer on 2026-12-27,
  first written as a proposal): spelled as in Rust, `unsafe` directly before `fn`, in
  a declaration and in a function type. An ordinary function may stand where an
  `unsafe fn(...)` is expected and not the reverse. An `extern fn` takes no word.
  Whether a built-in counts as an `unsafe fn` is a field of its row in the
  compiler's tables, with the condition as text. `!{unsafe}` is
  removed: which functions reach unsafe code is derived from the bodies. `kernel/RAW_MINT_FILES` has a third narrow kind
  of entry, `call <file>`. [active] #2137
- 2026-12-24 #2209 arch interface (maintainer, option A): an operation that
  neutral code calls is declared once on the neutral side without a body, and
  the compiler refuses an implementation with a weaker signature. Only
  operations that neutral code calls are declared. Rejected: a build check
  that compares two architectures, which misses an annotation dropped on both.
  [active] #2209
- 2026-12-24 long runs of workers (maintainer): workers do not wait on long
  runs. The models named for them on that day are replaced by the entry of
  2026-12-28. [active] #2308
- 2026-12-28 receiving a pull request (maintainer): recurrence prevention
  starts from the diff and covers every defect it fixes or shows in review,
  whatever the author reports. A change to any agent or tool setting, wherever
  it lives (OpenCode's included), or to the trusted lists is shown to the
  maintainer. For an outside author a second subagent without the context reads
  the diff. One runtime reviews for now; several may come later. [active] #2404
- 2026-12-28 pull requests from a direct clone (maintainer): a session that
  cannot land, such as OpenCode's, ends with a pull request in every checkout;
  in a direct clone with write permission `scripts/pr_submit.sh` pushes a
  work branch to takibi-lang/takibi, never `main` and never forced. OpenCode
  may be let publish directly later. [superseded by 2026-12-29] #753
- 2026-12-28 models of agents (maintainer): no skill, agent definition or
  agent instruction file in the repository names a model or an effort level.
  Every subagent inherits both from the session that starts it, so the person
  chooses them in one place, with any provider. [active] #753
- 2026-12-24 #2288 #1754 #2336 #2416 padding and byte views (maintainer): the padding of a struct is undefined after a whole-struct assignment, in a call result and in a by-value parameter; the gap and the unused payload bytes of a variant are padding; a byte view of a struct with padding through a reference (`borrow &S`, also `borrow init &S`) is refused. A struct is still sent as bytes after it is cleared, filled field by field and viewed in one function, or when its padding is a named field or it is packed. [active] #2288 #1754 #2336 #2416
- 2026-12-24 #2493 spelling of a snapshot's read order (agent, on the
  maintainer's rule of the same day): the outcome says `snapshot first <field>`
  or `snapshot unordered`; neither is an error. For `first` the lowering is
  given that field alone, not the element, and the wrapper invalidates the
  element's lines again after the barrier, because a line fetched before the
  field was read stays stale where DMA is not coherent. Rejected: an attribute
  on the struct's field, since one struct can serve two rings and the order
  belongs to the observation; a separate observation for the flag, which is the
  two-copy form that authors got wrong; a load-acquire, which orders loads but
  leaves the stale line; and a rule that `unordered` needs a snapshot with no
  other outcome, which is stricter than what was decided. [active] #2493
- 2026-12-24 #1357 where the rootfs programs come from (maintainer): in this
  order. (1) The BusyBox r35 pins and the CI cache. (2) The project keeps the
  exact packages it uses, in GitHub Releases of this repository, with their
  corresponding source; packages for CPython join when they are first used.
  (3) Beside the CPython milestone, BusyBox, musl and the util-linux part are
  built here from pinned upstream sources without distribution patches. (4)
  After CPython passes L3, Debian programs: static glibc, then dynamic, then
  Debian's python3. (5) Then a Debian rootfs with dpkg and apt. (6) The
  fixture releases are deleted, #2498. CPython stays on Alpine's musl build until L3, because its gaps were measured with it.
  Rejected: a change to Debian now, which mixes glibc's needs into the CPython
  work. [active] #1357 #1533 #1711
- 2026-12-24 #2493 reads of device-written memory (maintainer): a driver must
  not be able to forget the order. Every snapshot observation names the field
  read first, or says that no order is needed, else it is a compile error; the
  compiler emits the order. Then #2494: a device takes a DMA address only from
  a device span. Reason: both places where the order mattered were wrong
  although they used the protocol types. Rejected: a repair and a link check
  for each driver, which a new driver forgets. Speed is looked at when it
  becomes a problem. [active] #2493 #2494
- 2026-12-24 #2494 #1171 type of a register that takes a DMA address
  (maintainer): a register of an `io struct` may have the type of a struct
  with exactly one private u32 field, and nothing wider. Each bus has its own
  types, which only the maker file of that bus makes (reworded 2026-12-27,
  #2764; it named one file). Rejected: `private`
  on a register, because the block's own file could still write a number;
  registers as blocks of their own, because each needs a new trusted mint.
  [active] #2494 #1171 #2764
- 2026-12-24 #2495 user programs at fixed addresses (maintainer): the kernel
  loads ET_EXEC as well as ET_DYN, as Linux does; Takibi's riscv32 programs
  are linked at fixed addresses, which gives slightly smaller code. arm64 stays
  position independent. [active] #2495
- 2026-12-24 #2135 #2509 a lock and its data (maintainer): the guard type names
  the lock field that it guards, once (`guards(LockedCell.lock)`), and its
  index tells which object. Signatures do not change; a struct with two locks
  has two guard types. Rejected: the lock field in each signature, which shows
  a private field to every caller. A lock in another struct is not covered.
  [active] #2135 #2509
- 2026-12-24 #2158 from `&T` to `*T` (maintainer): the step stays free and a
  write through `*T` needs `unsafe`. Later a direct write through a pointer
  made from `&T` is refused for a field not marked as changeable while shared
  (a cell type or `guarded_by`), as only UnsafeCell allows it in Rust.
  The free step and the later rule are replaced by the entry of 2026-12-25;
  a write through `*T` still needs `unsafe`. [active] #2158 #2137
- 2026-12-25 #2158 from `&T` to `*T` (maintainer): the implicit step is
  refused, and a cast written inside `unsafe` stays. `&mut T` still becomes a
  `*T` freely. A pointer type that only reads, for string literals as well,
  follows as an issue of its own. Rejected: that type at once, because the step
  can be closed without it and no maintained code needed the step; and a rule
  on direct writes only, because two of the issue's three programs write in
  another function. Rust, Zig and Swift each ask for a written step to a
  pointer that writes. [active] #2158 #2583
- 2026-12-24 #2160 packed structs (maintainer): a `struct packed` without
  `align(N)` has alignment 1 and its fields are accessed so. A pointer, a slice
  or an atomic on a field needs a proven alignment, and an `io` field needs
  `align(N)`. Rejected: natural alignment as a silent precondition.
  [active] #2160
- 2026-12-24 #2519 index names (maintainer): the name of a constant is refused
  as a new index name now. Later a signature declares each index name with its
  type, a refinement there is optional, and an undeclared name is a constant
  or an error; today a misspelt name silently means "any". [active] #2519
- 2026-12-24 #2511 no keyword to save work (maintainer): a new keyword or key
  is not added when only the effort of changing code speaks for it. So riscv32
  has no stack_guard key of its own; in S-mode `tp` holds the byte offset of
  the hart's stack group, as TPIDR_EL1 does on arm64. [active] #2511
- 2026-12-24 #2391 #2104 #2251 #2311 ownership holes (maintainer): a cast from
  a plain pointer to one over a no_copy, guarded_by or publish record needs
  `unsafe`; a plain read of an affine value from a global, a slice element or
  through a reference is refused; one slots array lent to two parameters is
  refused when the callee borrows an element in place; a place reached through
  a mutable global pointer stays refused. [active] #2391 #2104 #2251 #2311
- 2026-12-24 #2494 #1171 register types (maintainer): the type of a register
  may be a struct with one private u32 field, checked to be exactly one u32.
  [active] #2494 #1171
- 2026-12-24 #2368 random bytes without a seed (maintainer): getrandom answers
  with bytes that can be predicted, the boot log warns, and
  /proc/takibi/security lists `random-key`. [active] #2368
- 2026-12-25 #2138 reach of the global protection rule: it holds for every
  program that the `takibi` command compiles, without a flag, linux_user
  included. The compiler's unit tests meet it by default as well (maintainer).
  The tests that did not meet it that day stand in
  test/plain_global_tests.tsv, a list that can only shrink; they are converted
  together with the syntax edition and not in bulk before it, and a listed
  test that is changed for another reason is converted with it.
  [active] #2138 #2551 #1009
- 2026-12-25 #1937 the 2026-12-20 rule of #1841 and #1929, that no cell writer
  and no masking lock is reachable from an `nmi` root, is the compiler's now,
  still with no allowlist; it replaces scripts/buildcheck_nmi_reachable.py.
  No effect or word is new: `atomic_u64_cell_store` declares the lock class
  `acquires_lock_99_u64_cell` on both architectures. [active] #1937 #1929 #1841
- 2026-12-25 #2182 per-CPU fields and interrupts (maintainer): a plain per-CPU
  field that only the process switch writes may be read with preemption off;
  one that an interrupt function writes itself is accessed masked or is a
  cell; a function that switches from an interrupt takes a value that proves
  that the preempt count was zero. The value is a type, not a keyword, and the
  run-time check stays at the one place that makes it. Linux v6.12 relies on
  the same argument for `rq->curr` in `__schedule()`. [active] #2182
- 2026-12-25 #2472 the order rule of #2227 covers a mask that is saved in a
  plain integer, too: it is not given back under a guard that may be newer. It
  adds no word. [active] #2472 #2227
- 2026-12-25 #2560 an `nmi` function does not unmask interrupts either, and
  what the debug stop's interrupt enters is held to `nmi` by a build check on
  the call graph, because no function type says `nmi`. [active] #2560 #1937
- 2026-12-25 #2550 memory that the device reads while the CPU writes it
  (maintainer): a state kind of its own; its span has the device address, and
  a CPU write goes only through publishing operations whose order the compiler
  emits. `addressed` keeps its meaning. The spelling is an agent's choice and
  adds no keyword: `state Live[req] device access write;` in a `tx` protocol,
  `_store` for a table, and for a ring `_push` with one edge marked
  `first <entries> last <index>`. The index is the owner's private count, so
  no operation moves it before its entries. The notify register's write stays
  in the driver, owed by a linear value that only the submission returns.
  [active] #2550 #2494
- 2026-12-25 #2140 what a lock proves ends with that hold of it. A survey showed
  that ranges, variant cases, references, slices and `Place::Empty` already
  end so; `region_probe_held` does since this entry, as a property of its row
  in Region_spec that the borrow analysis reads. Still open, because it needs a
  word in the language: a witness that a program's own function makes under a
  lent guard, and a function that gives up a lock it was only lent. Both
  kernels make 49 kinds of owner or witness under a lent guard, and 11 of them
  must outlive it (pins, slots, process states, device capabilities), so the
  type cannot tell the two apart. Of the 13 P11 cases of #1712, judged by
  their descriptions and not by ports: this rule refuses 2026-31589 and
  2026-64109, whose stale value is a reference; it would refuse 2025-38234
  with the open part; the guarded-field rule and not this one covers
  2026-72493, 2026-139121, 2026-139120, 2023-53824 and 2026-68374; nothing
  here covers 2026-74591 (a copied index), 2025-39964 (a state left half
  written over a wait), 2026-98981, 2026-63952 and 2025-39977 (an order of
  steps). [active] #2140 #1712
- 2026-12-25 #2140 (maintainer, option B): an owner or witness that a function
  makes under a lent guard is tied to that hold of the lock unless its type says
  that it outlives the guard; a forgotten mark is an error at the use after the
  release. A tie on a variant result can be spelled by hand,
  `-> Maybe(InUse[s]) @ l`. A function that gives up a lock it was only lent
  stays with the reviewer. [active] #2140
- 2026-12-26 #2140 the spelling of that mark (maintainer, option A): the
  contextual word `outlives_guard` after the static parameters,
  `linear struct Operation[k: usize] outlives_guard { ... }` and
  `linear view Current[p: usize] outlives_guard;`, where `guards(S.lock)` stands
  too. It is no keyword. Rejected: an attribute before the item,
  `#[outlives_guard]`, as `#[test_only]`; it stands apart from the type and reads
  as a note to the build. [active] #2140
- 2026-12-26 #2137 (maintainer, option A): an access through `*io T` needs
  `unsafe`, reads and writes together, as an access through `*T` does. The
  number in the pointer is a claim that no type checks, and a read can change
  the device too. An `IoHandle` stays the way without a mark. Rejected: a mark
  on writes only, and no mark. [active] #2137
- 2026-12-24 #2481 byte views of padded structs (maintainer): refused through a
  raw pointer, of a slice element and of a global, as through a reference
  (#2416). `unsafe` does not lift it; views that are only written stay
  accepted. [active] #2481
- 2026-12-26 #2649 #2650 #2651 user space after CPython's threads (maintainer):
  three milestones. BusyBox on QEMU runs beside CPython; its goal is that every
  applet is classified (must work, postponed, out of scope) and all that must
  work do. Debian on QEMU ends with `apt-get update` and `install` over the
  network; its surveys and design start at once, its implementation after
  CPython passes L3 on QEMU, so the order of #1357 stands. Board checks of
  BusyBox, Debian and CPython are a milestone of their own and hold no QEMU
  milestone open; work on QEMU that touches what QEMU cannot show adds its
  board check to #2651. Reason: the root file systems are large and may need
  another way to the board, such as network boot or a USB disk written on the
  host. Rejected: every BusyBox applet as the goal, since some need hardware or
  Linux facilities that do not exist here. [active] #2649 #2650 #2651 #1357 #1711
- 2026-12-26 #2625 #2636 BusyBox classes and Debian's file system (maintainer):
  the classes on #2625 hold (189 must work, 64 postponed, 52 out of scope).
  Debian's root stays on ext2 with 1 KiB blocks; its size fits, and speed is
  measured when dpkg runs. [active] #2625 #2636
- 2026-12-26 #2635 source of Debian's packages in tests (maintainer): the real
  apt line, not a repository of our own. An agent's form of it: a dated
  snapshot.debian.org line, which carries Debian's own signature and does not
  expire, answered from copies on the host in normal runs. [active] #2635
- 2026-12-26 #2386 CPython's L3 pass list (maintainer): it includes the tests
  of pseudo terminals and extended attributes. What can be done on QEMU
  without a board is worked out, also when it is a detour. Rejected: leaving
  these tests out at first. [active] #2386 #2655 #2657
- 2026-12-26 #2656 the date (maintainer): the fixed epoch of November 2023 is
  repaired for its own sake, not worked around for apt. The form is an agent's:
  the RTC is read once at boot, and lanes give QEMU a fixed date so that runs
  stay repeatable; setting the clock is a second step. [active] #2656
- 2026-12-26 #2684 the ultimate goal (maintainer): on an installed Debian
  GNU/Linux, `apt install takibi-kernel` and choosing it in the boot selector
  runs the system on Takibi. It stands beside the aim of turning runtime errors
  into compile-time errors and is where that is shown. Order: CPython and
  BusyBox; Debian on QEMU beside the AMD64 port; the boards; Debian with
  systemd; the package. systemd is out of scope of Debian on QEMU.
  [active] #2684 #2681 #2650
- 2026-12-26 #51 AMD64 early (maintainer): surveys and the machine start now,
  kernel work after CPython L3, in parallel with Debian. The machine is an x86
  Chromebook, because its SuzyQ cable lets an agent control power, console and
  firmware without a person. Debian on hardware is checked there; the Raspberry
  Pi 5 keeps CPython, BusyBox and weak memory order. ARM64 stays the main
  target. Rejected: a ThinkPad, which has no such cable. [active] #51 #2651
- 2026-12-26 #2661 ext4 early (maintainer): in one driver with ext2, designed
  before large ext2 files are written (#1099) so that the write path is rebuilt
  once. The Debian root on QEMU stays ext2 with 1 KiB blocks, but new code does
  not assume that size. [active] #2661 #2662 #1099 #2636
- 2026-12-26 #2612 descriptors: a system call resolves its file descriptor
  once, at its start, to a pinned open file, a linear value that it gives back
  at its end and hands to the handler. A close by another thread removes the
  number at once and the call finishes on the file it began with, as on Linux;
  the last release may then run at the end of that call. First for calls that
  do not sleep: `lseek`, `fstat`, `ioctl`, `read` and `write` of regular
  files. Pipes, sockets and terminals keep the earlier rule until a close
  during a sleeping call is designed, which needs a decision of its own.
  Rejected: leaving it, and pinning the object only once per lookup, which
  keeps the mixed answer. [active] #2612
- 2026-12-27 #2662 Linux first (maintainer): follow Linux's behaviour as far
  as possible, and add a static guarantee where Takibi can hold one. Applied by
  an agent to ext2 and ext4: writes are in place, a mapped block is checked as
  Linux checks it, block sizes are 1, 2 and 4 KiB, disk block numbers are 64
  bits, freed blocks are not zeroed. [active] #2662 #1099 #2691
  Confirmed by the maintainer the same day, and aimed at from the ext2 stage
  on, not left to ext4: writes in place, `fsync` that flushes, and Linux's
  errors.
- 2026-12-27 #2575 the memory map (maintainer): Linux's on AMD64 as on arm64;
  programs linked at fixed addresses run. [active] #2575 #51
- 2026-12-27 #2685 takibi-kernel (maintainer): installing the package leaves
  Linux as the default boot entry. [active] #2685
- 2026-12-27 #2136 narrowing (maintainer): inference stays in the type checker
  and narrowing is no part of #2136; the common IR then verifies the ranges
  the checker proved (#2713), first of indices and divisors, with the compile
  cost measured. Rejected: making the two copies of the kill rule one and
  nothing more, ending facts on named writes only, and refinement checking on
  the IR. [active] #2136 #2713
- 2026-12-27 #2136 form rules (maintainer): the four form rules of
  `check_affine_func` leave #2136 too; #2714 moves them or records that they
  stay. #2136 then has no open part beyond landing. [active] #2136 #2714
- 2026-12-27 #51 RISC-V behind AMD64 (maintainer): the RISC-V slides goal is
  reached on the board, so the worker on that port moves to AMD64 to bring the
  ultimate goal nearer. BusyBox on riscv32 is postponed. The CPython L3
  condition on AMD64 kernel work stays. [active] #51 #1628 #2584
- 2026-12-27 #2670 the boot image (maintainer): a Linux-style image, PE with the
  Linux header, started by GRUB's `linux` command and calling
  `ExitBootServices` itself; x86 first, arm64 in the same format after the
  high-half move. Rejected: multiboot2. [active] #2670 #2685
- 2026-12-27 #2703 masking on AMD64 (maintainer): `cli` from the start, so no
  CPU waits for another with interrupts masked. A check of that rule on the
  arm64 build comes first, then the compiler effect. Rejected: masking by CR8,
  which keeps arm64's contract but is cheap to leave only in one direction.
  [active] #2703 #2737 #2738 #2674
- 2026-12-27 #2689 power off on a PC (maintainer): for now, read `\_S5` from the
  ACPI tables without an AML interpreter, reset by the FADT register with two
  fallbacks, and call no UEFI runtime service. Suspend and a battery monitor
  may come later. [active] #2689 #2672
- 2026-12-27 #2677 firmware (maintainer): coreboot on the Chromebook; network
  boot from it is wanted if it needs no patching. [active] #2677 #2678
- 2026-12-27 #2763 MSI as an interrupt line (maintainer, option A): AMD64's
  `irq_line` operations treat an MSI vector as an `IrqLine`; enable and disable
  mask the table entry, route rewrites the message. Drivers and arm64 stay.
  Rejected: a message case in `VirtioNetIrq`, and enable and route as
  virtio transport operations. [active] #2763 #2671
- 2026-12-27 #2519 constants as indices (maintainer): the name of a constant in
  a static index list means the value of the constant, as in an array size.
  Replaces the first step of the 2026-12-24 entry, which refused the name. The
  second step, an index name declared with its type, stays open. Where a
  declaration binds a static name, a constant's name is still refused. [active] #2519
- 2026-12-27 #2137 literal text, C1 (maintainer): a printer takes `[]const u8`
  and a call site writes `bs"..."`, so no printer walks to a NUL. Reverses D73
  of #1696, which kept literals as `*u8` because the call is smaller. Measured
  price in the production kernels: 3,316 bytes of text on QEMU, 3,852 on RPi5
  (about 5 KB was expected). Text for assembly, a system call or the debugger
  still ends in a NUL. Passing a slice in one register stays open in #1700.
  [active] #2137 #1883 #1700
- 2026-12-28 #2596 a guard beside a witness in one function (maintainer, option
  A): in a function that can end a guard it receives, a parameter that holds an
  owner or witness whose type does not say `outlives_guard` may not be used
  after that guard is consumed or moved. `FrameRef` is declared
  `outlives_guard`, a trusted claim. Rejected: a mark on the parameter, `w:
  InUse[s] @ l` (B), where a forgotten mark is silent. [active] #2596 #2140
- 2026-12-31 #2135 what closes it (maintainer, option A): #2135 stays open
  until rule S2 of docs/MEMORY_MODEL.md section 10 is enforced (every authority
  gives `&mut`, so two pins give two `&mut` of one record with no `unsafe`) and
  the guard-beside-view rule holds. The claim "no data race" is stated only
  after that. Once cells may remain a listed exception. Since 2027-01-01 the
  guard-beside-view rule is the one of the next entry, and the once cells are
  to get a write-only form of `guarded_by` after the write fixes of #2135
  (option A of that day's judgement 68). Rejected: closing #2135 on its four
  checkboxes and stating the rest as premises (B), and moving S2 into a closing
  condition of #2131 (C). [active] #2135 #2131 #2972
- 2027-01-01 #2135 a guard beside a writable view (maintainer, option E): a
  call that takes a guard while a writable view of what it protects is live is
  judged by the places the callee accesses, which is what the compiler does.
  This replaces the sentence of rule B9 that forbade the call. Rejected: a lock
  annotation on the parameter (A), which refused nothing more in the probes,
  and refusing every such call (D), which refuses correct code. [active] #2135
  #2958
- 2027-01-01 #2831 a witness beside its guard (maintainer, option A): the
  witness is tied to the guard returned with it, also when the function is lent
  another guard, as under nested locks. Rejected: refusing every such result (B), which rejects correct code,
  and listing it as a premise (C), which leaves a value usable after the
  unlock. [active] #2831 #2140
- 2027-01-01 #2135 rule S2, plain fields of pooled records (maintainer): where
  the protector of a field is a lock, the field is declared `guarded_by(lock)`;
  where it is not a lock, `guarded_by` names authority types. A site that
  cannot be written either way is brought back for a decision. Rejected:
  requiring the authority form everywhere, which needs new language forms and
  checks no more. [active] #2135
- 2026-12-28 #2564 padding and pointer casts (maintainer, option A): a direct cast from a pointer or reference to a padded struct to a pointer to another type is refused, also inside `unsafe`. No site in the tree did it. The way through `usize` stays unchecked; revisit from the type error if a need comes. [active] #2564
- 2027-01-01 #2564 the same through slices and arrays (maintainer, option A):
  the refusal covers `[]S` and `*[S; N]` with a padded element at any nesting,
  and a cast that keeps the element is allowed. A pointer made from an integer
  stays unchecked, and its `unsafe` asserts that the bytes were written.
  Rejected: naming slices and arrays as unchecked (B), and waiting for #2363
  (C). [active] #2564 #2363
- 2026-12-28 #2803 the stop on AMD64 (maintainer): the `nmi` mask rule skips a
  function that declares `kernel_stop`, while an unmask stays refused.
  Rejected: a trusted declaration or an assembly leaf for the stop. [active]
  #2803 #2703
- 2026-12-28 #2803 instructions on AMD64 (maintainer): the 2026-10-19 rule (a
  small .S helper with no logic, not a new intrinsic) holds for AMD64 too, so
  the preempt word and the CPU offset are leaves in
  arch/amd64/kernel/cpu_stop.S. A compiler primitive is added only if (a)
  knowing it lets the compiler refuse more errors, or (b) it cannot be written
  correctly behind a call, or its cost as a call is a measured problem; and
  never if it would put a layout or convention of this kernel into the
  compiler. Rejected: built-ins for the preempt word. [active] #2803 #759 #811
- 2026-12-28 #2838 the same rule and the primitives there already (maintainer):
  confining a raw site to the mint files counts as "the compiler refuses more",
  and the rule is for primitives added from now on. The 16 AMD64 rows that
  nothing used are deleted and no used row moves to assembly. Rejected: moving
  the 28 used rows that meet neither condition to .S helpers. [active] #2838
  #2803
- 2026-12-30 #2677 the Chromebook (maintainer): the machine is an Acer
  Chromebook Spin 511 R753T (board magolor), write protect Cr50 with a SuzyQ
  cable. The model may change if this unit turns out to be faulty. [active]
  #2677
- 2027-01-02 #2678 use of the Chromebook (maintainer): the machine is for the
  agents only; the maintainer does not use it, leaves it powered and switches
  it off only when asked. The permission did not cover writing the firmware
  flash. [active] #2678
- 2027-01-02 #2679 how a kernel reaches the Chromebook (maintainer): a loader on
  a USB stick receives the image over the application processor's UART, so the
  stick is written once. Revisit when the kernel grows too large for that or the
  machine has to boot on its own. Rejected for now: writing each new kernel into
  the firmware flash. [active] #2679 #2678
- 2027-01-02 #2678 the security chip (maintainer): `ccd reset factory` was run,
  so every capability of the chip is open, no CCD password is set and flash
  write protect is off. The machine holds none of the maintainer's secrets and
  is not carried out. Close the capabilities before the machine is given away or
  put to another use. [active] #2678
