# RISC-V check tiers (GitHub issue #1556)

Maintainer decision on #1556 (2026-12-09): an RTL change runs the full
set (Verilator RTL run, FPGA board, QEMU); a compiler or software change
runs only qemu-system-riscv32 and the FPGA board; the full set also runs
weekly beside the #1158 measurement notice, as a separate job and never
inside land. This note maps change classes to lanes. It places no lane in
an aggregate: placement stays with the maintainer (#908, D10, D14).

## Change classes and how a diff is detected

`scripts/riscv_tier.py` (`--base`/`--head`, or `--paths`) classifies
`git diff --name-only BASE...HEAD`. The highest tier among the paths wins.
`--controls` plants twelve diffs with known tiers.

| Class | Paths | Tier |
|---|---|---|
| RTL (takibi-hardware bump) | `hardware.lock`, `scripts/fetch_hardware.sh`, `scripts/hardware_linux_sim.sh` | full |
| riscv32 arch code | `kernel/arch/riscv32/`, `kernel/tests/riscv32_bare/`, the riscv32 runner and compile-check scripts, `scripts/qemu.sh` | software |
| compiler (incl. riscv32 backend) | `lib/`, `bin/`, `dune-project`, `takibi.opam` | software |
| arch-neutral kernel | `kernel/` other than the rows above and below | software |
| not RISC-V | `kernel/arch/arm64/`, `kernel/models/`, `linux_user/`, `docs/`, `*.md` | none |
| unlisted | anything else (Makefile, other scripts) | software |

The riscv32 backend is not a separate directory (`lib/llvm_gen.ml`,
`lib/target_info.ml` and others serve both targets), so every compiler
change is software tier. Unlisted paths fall to software so a new
directory errs toward running QEMU.

## Lanes per tier and measured cost

Always, in langcheck (so cicheck and allcheck) whatever the tier:
`riscv32-compile-check` (3.2-3.7 s wall) and `hardware-lock-check`
(0.11 s). Costs below are #1553's and #1549's 2026-12-09 measurements
(`docs/BUILD_CHECKS.md`).

| Lane | software | full | Wall cost |
|---|---|---|---|
| `riscv32-bare-qemu` | yes | yes | 0.7 s (one leased vCPU) |
| `riscv32-bare-qemu-controls` | yes | yes | 4.0 s (3 s hang timeout) |
| `fpga-i9-kernel-smoke` (FPGA board, docs/FPGA_I9.md) | yes | yes | not passing yet (flash write blocked, #1631) |
| `fpga-hw-ci` (takibi-hardware make ci set) | no | yes | about 27 min, 18 checks (2026-12-10: board-sim-i9 368 s, riscv-tests 323 s, synth 250 s, netlist-sim-i9 245 s, test 142 s) |
| `riscv32-tools-check` | no | yes | under 1 s |
| `riscv32-bare-soc` (Verilator) | no (see open question) | yes | 25.5 s (20 s model build) |
| `riscv32-bare-soc-controls` | no | yes | 78 s |
| `hardware-linux-sim` (Verilator) | no | yes | about 42 min |

Software tier: about 5 s. Full tier without FPGA: about 45 min, dominated
by `hardware-linux-sim`.

Open question for the maintainer: `riscv32-bare-soc` is a Verilator run,
which the decision excludes from the software tier, but it is the only
takibi-hardware SoC evidence until the FPGA board exists. Option: run it in
the software tier for the riscv32-arch class only, until the FPGA lane
replaces it.

## Lane cache (#1555) and lane budget (#908)

No RISC-V lane is in allcheck, so the lane cache does not apply today. If
one is placed there, it compiles its kernel with the compiler at lane time
and must be keyed like `kernelcheck-debug-return-abi-qemu` (not cacheable,
or with `lib/`, `bin/` and `hardware.lock` in its inventory). The classifier
then adds nothing to allcheck: the cache key already skips an unchanged
lane. The tiers matter for the runs outside land (soc, `hardware-linux-sim`,
FPGA), which no cache covers.

allcheck is over its 15000 CPU-s budget (`scripts/check_lane_budget.py`,
D10 pending), so this slice adds nothing to it. Placement options:

1. No aggregate (recommended now): the coordinator runs
   `scripts/riscv_tier.py` on each branch before land and runs the tier's
   lanes as a separate job. Zero land cost; relies on the coordinator.
2. `riscv32-bare-qemu` and its controls in slowcheck: about 5 s wall and
   one vCPU; no allcheck budget effect; catches software-tier breakage on
   every scripts/ land.
3. The same in allcheck: about 5 s, but needs D10 first and counts as a new
   QEMU lane against `QEMU_LANE_LIMIT`.

The soc lanes and `hardware-linux-sim` stay out of every aggregate in all
three options: they run on RTL bumps and weekly.
