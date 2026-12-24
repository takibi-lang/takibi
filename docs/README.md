# Documentation

This directory holds durable technical knowledge that should remain useful
after the issue or development session which produced it has ended.

- `compatibility/` records contracts with pinned external software. Each
  document identifies the exact artifact inspected, distinguishes required
  behavior from optional behavior, and states what change requires a new
  audit. `compatibility/METHOD.md` records how to establish such a contract,
  and the evidence ordering that applies to hardware bring-up as well.
- `MEMORY_MODEL.md` defines what a correct memory access is: places,
  permissions, borrows, facts, data races and what `unsafe` must uphold. It is
  normative, and says which rules the compiler does not enforce yet.
- `COMMON_IR.md` is the design of the analysis-only common IR: its types, how
  each operation of the memory model becomes an instruction, and the slices
  still to come.
- `IR_INTERPRETER.md` describes the reference interpreter of the common IR: what
  it checks, what it does not check yet and what it refuses.
- `BORROW_LIST.md` describes the compiler's list of places that break a rule for
  borrows, which of them are errors, and what a missing row does not mean.
- `OWNERSHIP_LIST.md` describes the ownership errors that the compiler finds on
  the common IR, the list of them, and what the type checker still has.
- `GUARD_LIST.md` describes the list of what may not run while a lock or
  interrupt guard is held, computed on the common IR (GitHub issue #2136).
- `INIT_LIST.md` describes how the compiler checks that a slot of a pool is
  initialized before it is read or given back, and what it cannot follow.
- `MEMORY_SAFETY_CONTRACT.md` is the matching inventory of evidence and
  premises at dated revisions. It defines nothing.
- `BUILD_CHECKS.md` is the complete inventory of repository policy checks
  executed by `make langcheck`.
- `SOAK_BACKLOG.md` collects the situations only a long-running soak can
  meet naturally, each beside what the short suite does instead, for the
  continuous soak on dedicated hardware.
- `UNSAFE_INVENTORY.md` is a dated snapshot of the kernel's `unsafe` blocks
  and raw-pointer reach, grouped by the language mechanism that could remove
  them. It is the baseline for the safe-memory design, not a maintained
  contract.
- `wont-compile/` is a catalog of kernel defect classes the compiler rejects,
  one entry per defect, each naming the test case that pins it. It is indexed
  by what goes wrong on the board rather than by language feature; `SPEC.md`
  stays authoritative for syntax and semantics.

Issue discussion remains useful for decisions and work status, but it is not
the canonical location for a current compatibility contract. Historical
events belong in `HISTORY.md`; current language behavior belongs in `SPEC.md`.
