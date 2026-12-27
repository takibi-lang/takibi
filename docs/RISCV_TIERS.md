# RISC-V check tiers (GitHub issue #1556)

Maintainer decision on #1556 (2026-12-09): an RTL change runs the full
set (Verilator RTL run, FPGA board, QEMU); a compiler or software change
runs only qemu-system-riscv32 and the FPGA board; the full set also runs
weekly beside the #1158 measurement notice, as a separate job and never
inside land. This note maps change classes to lanes. Only riscv32-bare-qemu,
riscv32-kernel-qemu (#1671) and riscv32-core-qemu (#1841) are in an aggregate: allcheck runs them as `riscvcheck` when the tier is not
none (D54, #1668, "Lane cache and lane budget" below); other placement
stays with the maintainer (#908, D10, D14).

## Change classes and how a diff is detected

`scripts/riscv_tier.py` (`--base`/`--head`, or `--paths`) classifies
`git diff --name-only BASE...HEAD`. The highest tier among the paths wins.
`--controls` plants twelve diffs with known tiers and checks the lane lists.

| Class | Paths | Tier |
|---|---|---|
| RTL (takibi-hardware bump) | `hardware.lock`, `scripts/fetch_hardware.sh`, `scripts/hardware_linux_sim.sh` | full |
| riscv32 arch code | `kernel/arch/riscv/` (D29), `kernel/tests/riscv32_bare/`, `kernel/tests/riscv32_kernel/`, the riscv32 runners and compile-check scripts, `scripts/qemu.sh` | software |
| compiler (incl. riscv32 backend) | `lib/`, `bin/`, `dune-project`, `takibi.opam` | software |
| arch-neutral kernel | `kernel/` other than the rows above and below | software |
| not RISC-V | `kernel/arch/arm64/`, `kernel/models/`, `linux_user/`, `docs/`, `*.md` | none |
| unlisted | anything else (Makefile, other scripts) | software |

The riscv32 backend is not a separate directory (`lib/llvm_gen.ml`,
`lib/target_info.ml` and others serve both targets), so every compiler
change is software tier. Unlisted paths fall to software so a new
directory errs toward running QEMU.

## Lanes per tier and measured cost

`make riscv-tier` runs the tier of `origin/main...HEAD` (or
`RISCV_TIER=none|software|full`): every lane of the tier in the order below,
then it fails naming each lane that failed. The lane list is
`scripts/riscv_tier.py --lanes TIER`; its controls require every listed lane
to be a make target and the software lanes to be a subset of the full ones.
The FPGA lanes need `FPGA_I9_FLASH_KERNEL=1` (they write the board's flash
kernel slot, docs/FPGA_I9.md) and refuse without it.

Always, in langcheck (so cicheck and allcheck) whatever the tier:
`riscv32-compile-check` (3.2-3.7 s wall) and `hardware-lock-check`
(0.11 s). Costs below are #1553's, #1549's and #1631's measurements
(`docs/BUILD_CHECKS.md`, `docs/FPGA_I9.md`).

| Lane | software | full | Wall cost |
|---|---|---|---|
| `riscv32-tools-check` | no | yes | under 1 s |
| `riscv32-bare-qemu` | yes | yes | 0.7 s (one leased vCPU) |
| `riscv32-bare-qemu-controls` | yes | yes | 4.0 s (3 s hang timeout) |
| `riscv32-kernel-qemu` (#1671, D58) | yes | yes | 0.11 s boot (one leased vCPU) |
| `riscv32-kernel-qemu-controls` | yes | yes | 9.3 s (three 3 s timeouts) |
| `riscv32-core-qemu` (#1841) | yes | yes | ten boots of three compiled images: the first 2.8 s, the slide viewer (#1628), programs that fork (4.1 s), use files (0.3 s) and run others (5.6 s) (#1563), one for more system calls and threads (3 s, #2578, #2585, #2373), the neutral production boot (5.9 s, #1841), one of the other ELF type, two stack overflows (#2501); 55 s wall and 54 CPU-s on a busy host, each image compiled before the vCPU lease (#2486, 2026-12-24). Not covered: no riscv32 test crosses an ASID rollover, and membarrier was tried with one hart only (2026-12-26) |
| `riscv32-core-qemu-controls` | yes | yes | fifty-seven planted faults, five of them for the tick and `pselect6`, two for the production boot, eight for `program/calls.tkb` (#2578, #2585, #2373) and two for the log's queue (#2581); about 20 min wall on a busy host (2026-12-25, #1841) |
| `riscv32-core-soc-slides` (Verilator, #1628) | no | no | in no aggregate; 56 min: a program that draws through `/dev/fb0`, 28 min (193 million cycles), then the slides, 28 min (2026-12-24, with the slides drawn by the kernel; the viewer in U has not run there) |
| `riscv32-linux-slides` (instruction-level model, #2588) | no | no | in no aggregate; the slide viewer on Linux, and on Takibi with a limit on the instructions of a draw (#2591): about 45 s with the kernel build, 10 s when only the program changed; its controls (six more images) 95 s (24 cores, 2026-12-26) |
| `hardware-linux-sim` (Verilator) | no | yes | about 42 min |
| `riscv32-bare-soc` (Verilator) | no | yes | 25.5 s (20 s model build) |
| `riscv32-bare-soc-controls` | no | yes | 78 s |
| `fpga-i9-kernel-smoke` (FPGA board, `fpga-i9` lease) | yes | yes | see docs/FPGA_I9.md (#1631) |
| `fpga-hw-ci` (takibi-hardware make ci set) | no | yes | about 27 min, 18 checks (2026-12-10: board-sim-i9 368 s, riscv-tests 323 s, synth 250 s, netlist-sim-i9 245 s, test 142 s) |

Measured 2026-12-11: `make riscv-tier RISCV_TIER=software` without the
flash flag, 20 s wall and 62 CPU-s including the compiler build, the QEMU
lanes passing and `fpga-i9-kernel-smoke` refused. Full tier: about 70 min,
dominated by `hardware-linux-sim` and `fpga-hw-ci`.

`riscv32-bare-soc` stays out of the software tier, as the decision says:
the FPGA board run is the software tier's SoC evidence now that
`fpga-i9-kernel-smoke` exists (#1631). When the board cannot run (power
cycle needed), the lane fails and the coordinator stops and tells the
maintainer; it does not substitute the Verilator run silently.

## Weekly full set

`scripts/perf_records.py due`, which land prints after a push (#1158),
names `make fullcheck FPGA_I9_FLASH_KERNEL=1` whenever the weekly
measurement is due: the weekly full set (#1637), which runs
`make riscv-tier RISCV_TIER=full` beside `make perf-weekly` and the
production boot. The coordinator runs it as a separate job while no land is
queued; nothing in land runs or waits on it. `scripts/check_perf_records.py`
(langcheck) requires the notice to name it.

## Guards

- Bitstream: every load checks `top.bit.stamp` against `hardware.lock`'s
  commit and the bitstream's sha256 and refuses a mismatch
  (docs/FPGA_I9.md, "Bitstream guard").
- Board lease: every `fpga-i9-*` target holds the host-wide `fpga-i9`
  lease; a board that needs a power cycle is reported to the maintainer
  (docs/FPGA_I9.md, "Leases", "Manual steps").

## Reproducing an FPGA-only failure in Verilator

1. Confirm the failing load printed `fpga-i9: loading ... (hardware
   <commit>, ...)` with `hardware.lock`'s commit; a mismatch is refused
   before the run, so a different commit means a stale or dirty
   `TAKIBI_HARDWARE_DIR`.
2. Run `make riscv32-bare-soc` on the same Takibi HEAD. It compiles the same
   `kernel/tests/riscv32_bare/soc_i9.tkb` image the board gets through the
   same flash kernel slot, and runs it in the pinned SoC's Verilator model
   in lockstep with the golden model. A failure here is a Takibi or RTL bug
   reproduced in simulation: debug it there.
3. If simulation passes, the difference is synthesis, timing or the board:
   run `make fpga-hw-ci CHECKS="synth netlist-sim-i9 board-sim-i9"` to
   compare the synthesized netlist with the RTL, then `make
   fpga-i9-mcu-smoke` to check the board, cable and UART alone.
4. Record which step first differs on the issue; an RTL or synthesis bug
   also gets a takibi-hardware BUGS.md entry.

Known gaps (accepted on #1556): synthesis-vs-simulation differences and RTL
bugs that software does not visibly trigger are caught only by the full
set on an RTL bump and weekly.

## RTL publish tiers (#1689)

`scripts/hardware_publish.sh` checks every takibi-hardware rev before it
pushes it (maintainer decision 2026-12-12). `scripts/riscv_tier.py --rtl`
classifies the diff from main by `scripts/rtl_tiers.tsv`: each pattern has
a class, core or peripheral, and a reason. The longest matching pattern
wins, and a path that no pattern matches is core.

Every tier:
- `make ci` runs in a fresh clone of the rev.
- The SoC-sim lanes (`riscv32-bare-soc`, `riscv32-kernel-soc` and
  `riscv32-kernel-soc-fb`) run on that clone through `TAKIBI_HARDWARE_DIR`. Each lane's log
  must contain a `[sim] ... M instructions in lockstep` line with M > 0.
  `run_riscv32_bare_qemutest.py` requires that line too, and prints it.
- The fmax rule applies to the median over 5 nextpnr seeds (#1692). On
  one soc_i9 netlist, a single seed's fmax moved by up to 10%, so one
  seed is not a measurement. After `make ci`, takibi-hardware's
  `make fmax-seeds` places and routes every synthesized design again with
  each seed. Its `synth` target includes soc_i9 with the framebuffer
  (`FB=1`, build-fb). A clock is keyed by its design and its target,
  because nextpnr's clock net names change with the netlist. Main's
  per-seed figures are cached per published rev under
  `TAKIBI_HARDWARE_HOME/fmax/`, and main is synthesized and seeded only
  on a cache miss. Each table also records, as comments, the rev's
  pinned OSS CAD Suite (`# oss-cad-suite DATE`) and each build's
  nextpnr arguments (`# pnr-args BUILD ARGS`), and a base clock is
  compared only when both match the new table's (#1932); otherwise the
  clock is judged as new, against the goal and the floor. A table
  without the suite comment, written before #1692, is read as the
  current pinned suite, and a build without `# pnr-args` as
  fmax_seed.sh's default arguments: either matches whatever the other
  table records. A seed that did not converge within takibi-hardware's
  per-run timeout (its `seed<n>/result` says `timeout <s>`, #1839) adds
  no figure: the publish output and the cached table (a
  `# not-converged` comment) name it, and its clock then has fewer than
  5 seeds and is refused. The limits, in percent of the clock's target, are set
  in `rtl_tiers.tsv`:
  - A clock's median may never be below its target (floor 0).
  - A new clock needs a 10% median margin (the goal), because nextpnr's
    estimates are optimistic.
  - An existing clock whose median is under the goal may have fallen at
    most 2% below main's median. A clock that keeps the goal may fall
    freely.
    soc_i9 with the framebuffer was at +0.8% (one seed) when this rule
    was set (#1692).

The core tier also requires:
- `hardware-linux-sim` passes on the rev.
- The change's takibi-hardware issue (`--issue N`) has a comment with the
  line `RTL-REVIEW rev=<rev> reviewer=<name>`, the second reader's review.
- The full riscv-formal matrix (`make hardware-formal-rv32` on the rev's
  ci clone, both cores' checks and planted-bug controls, 1-2 h) passes
  and its log shows at least one passing check (#1919, maintainer
  decision (B) 2026-12-20: at publish time, not in slowcheck). The rev's
  own `make ci` carries only the smoke subset, `formal-rv32-smoke`
  (#1947: instruction checks, pc_bwd, causal, unique and the planted-bug
  controls, about 5 min). A peripheral-only diff cannot change the cores,
  so the light tier skips the matrix.

After the push, `fpga-i9-kernel-smoke` runs if the fpga-i9 lease is free.
If the lease is busy, or the smoke fails, `scripts/fpga_smoke_owed.sh`
adds the rev to `scripts/fpga_smoke_owed.tsv`. That row goes in the
`hardware.lock` bump commit, which the lock route still accepts. A
passing smoke on the pinned rev clears every row. `make riscv-tier
RISCV_TIER=full` (the weekly run) prints the rows that are still open.

## Lane cache (#1555) and lane budget (#908)

Maintainer decision D54 (#1668, option 3 on #908 / #1556): allcheck runs
the lane `riscvcheck` beside langcheck, slowcheck, test and linuxcheck.
It classifies `origin/main...HEAD` with `scripts/riscv_tier.py`; at tier
software or full it runs `riscv32-bare-qemu` under `scripts/run_lane.sh`
(receipt `riscvcheck` with its CPU), and at tier none it runs nothing,
prints `SKIP riscvcheck: RISC-V tier none ...` and writes a receipt with
0 CPU-s, so `scripts/check_lane_budget.py` always finds one receipt for
the lane. Under GitHub Actions (no qemu-system-riscv32 in the image) or
with no `origin/main` it skips the same way and says why; a classification
that fails fails the lane. Its controls, the Verilator lanes and the FPGA
lanes stay out of allcheck (weekly, RTL bump, or `make riscv-tier` on
request).

A push whose only changes are `hardware.lock` and record paths
(`scripts/land_lock_paths`, #1687) skips allcheck and takes land's lock
route instead: `make langcheck`, `fb-contract-check`, then every lane of
the full tier except the FPGA ones (`scripts/land_route.sh --lanes`), so
the Verilator lanes run in that land. The FPGA lanes still run only weekly
or on request.

Measured 2026-12-11 (#1668): with the compiler already built, as after
allcheck's prebuild, the lane took 0.9 s wall and 0.9 CPU-s; the skip
receipt 0 CPU-s. From a cold `build` the lane took 15.7 s wall and 58 CPU-s,
nearly all the compiler build that the prebuild does once. Against the
15000 CPU-s budget (recent lands about 13500) the addition is about 1 CPU-s.
Since #1841 slice 26 the lane also runs `riscv32-core-qemu`. Its receipt went
from 6.2 to 49.4 CPU-s (2026-12-24), nearly all of it compiling the linked core;
with `/dev/fb0` in the image the whole lane measured 43 CPU-s and 39 s wall.
langcheck's `riscv32-roots-compile` also compiles the core's roots (five since #1841's production boot) and its
program, 25 CPU-s with two roots, so that a gate that skips `riscvcheck` compiles them too.

`riscvcheck` is not in the lane cache allowlist (#1555), so it runs on
every land whose tier is not none. It compiles its program with the
compiler at lane time; if it is ever made cacheable it must be keyed like
`kernelcheck-debug-return-abi-qemu` (with `lib/`, `bin/` and
`hardware.lock` in its inventory).
