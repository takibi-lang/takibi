# allcheck lane inventory

GitHub issue #908. Each QEMU lane costs a guest boot (often several) and adds
roughly its own time to every land, because allcheck is throughput bound
(#886: 34 lanes on 24 host threads, about 9000 lane-seconds).
`scripts/check_lane_budget.py` holds the number of leaf QEMU lanes at 25 and
the CPU seconds of the allcheck being landed at 15000 (judged on its own run, D39, #1598) (#1587; #1198, re-derived 2026-11-07 to 14900, provisionally raised to 15000; scripts/check_lane_budget.py holds the authoritative value); AGENTS.md says a new error-case
test joins an existing lane and a new lane needs the maintainer.

This page classifies every leaf lane so that a new case knows where to go and
so that the deterministic simulation (#909, lowest priority) knows what it
could take over. Seconds are from the 2026-10-23 allcheck in the main
checkout (`_build/lane-timing`, total 6825 s, QEMU 5598 s).

**Integration** lanes are evidence that only a real boot gives: the boot path,
MMU and exception entry, device models, real interrupt delivery, the debug
toolchain against a real ELF. They stay on QEMU/RPi5 whatever happens to #909.

**Error-case** lanes demonstrate a specific failure or race window: a fault
injected by GDB, a window widened by a source overlay, a reverted check that
must fail-stop. Their value is the interleaving or the refusal, not the
hardware, so a deterministic simulation could absorb them. Until it exists,
a new error case of the same kind is added to one of these lanes (a new
`WINDOWS` entry run by an existing race-window lane, one more alloc-rollback
point, one more GDB stop in affinity-gdb), not to a lane of its own.

| Lane | s | Class | What it proves |
|---|---:|---|---|
| kernelcheck-qemu-main | 335 | integration | boot, init, the ordinary QEMU suite end to end; its linux_file view carries the host-compared signal behavior and expected-fail rows (#999). Kernel fixtures check the reserved signal-frame bytes on ordinary and alternate stacks |
| kernelcheck-qemu-fdt-multibank | 102 | integration | boot with a multi-bank FDT memory map |
| kernelcheck-dma-qemu | 5 | integration | virtio-blk DMA fixture against the device model; then `kernel-production.elf` (no self-test driver, boot probes or ext2 fixture) boots on QEMU to ash readiness on the shell ext2 image, then on the fixture disk, where `kernel/tests/ext2/fixtures.sh` must report every EL0 fixture ok (`scripts/production_fixtures_verdict.py`, #1801 S1, about 2 s more), and once more with one vCPU and `-icount`, where a loop beside 300 sleepers must cost no more instructions than one tick's own work adds (`scripts/run_kernel_sleepers_qemutest.py`, #2154); then on Alpine's unmodified CPython, where `python3 -c`, `pip --version` and the checks of `kernel/tests/cpython/checks.py` (files, threads, child processes, signals, SQLite, a page from a server on the host) must pass (`scripts/run_cpython_canary.py --gate`, #1711, about 32 CPU-s), every land (#1800, D43 revised 2026-12-16; measured below) |
| kernelcheck-invariant-qemu | 1 | integration | kernel stop call sites resolved against the exact ELF |
| kernelcheck-qemu-debug-main | 97 | integration | the same suite on the DWARF debug kernel, lifecycle trace on from main (#965; 2026-10-24 back-to-back runs on 87 and 105 s, off 85, 92 and 136 s: inside host noise) |
| kernelcheck-gdb-helpers-qemu | 5 | integration | documented gdb helpers against a live debug kernel (#744) |
| kernelcheck-console-gdb-qemu | 165 | integration | crash/console layout read back with GDB |
| kernelcheck-churn-gdb-qemu | 235 | integration | process and ASID churn, MMU state read by GDB |
| kernelcheck-oops-qemu | 388 | integration | terminal fail-stop and read-only UART crash console; a frame ELR moved by GDB must be flagged registers-differ, and no ordinary oops may be (#1404) |
| kernelcheck-ddb-qemu | 236 | integration | real PL011 BREAK enters DDB and `continue` resumes; the #1481 D1 refused registration after a landed park, armed (moved from the 761 lane, #1678); its consumed signal is refused at compile time and booted weekly (#2868) |
| kernelcheck-stack-overflow-qemu | 175 | integration | exception-entry stack guard at a real IRQ entry (#377); the #1481 D1 refused registration on the first try, armed (moved from the 761 lane, #1678); its consumed signal is refused at compile time and booted weekly (#2868) |
| kernelcheck-debug-return-abi-qemu | 2 | integration | debug sidecar variant return ABI, executed (#713) |
| kernelcheck-profile-qemu | 47 | integration | PMU sampling session end to end (#497); two writers racing for a start or a stop leave one winner (#1320, #1339); periods outside the limits are refused and every core works on at the shortest (#2212, #1620); a load-then-store claim kernel must show two (#1339); the reverted #1194 EL0t-SPSR and no-PAN controls (moved from probe-ticks, #1678); #638's ignored preempt count is refused at compile time and booted weekly (#2868) |
| kernelcheck-race-window-603-qemu | 388 | error-case | the combined armed boot of the windows 603, 609, 678, 651, 1211 and 2181, each of which must report its hold ran (#1802); 603's reverted fix is refused at compile time and booted weekly (#2868) |
| kernelcheck-race-window-609-qemu | 350 | error-case | window #609 is armed in the 603 lane's combined boot (#1802) and its reverted stack-owner test is refused by a build check and booted weekly (#2868); an exiting child that reads its parent link without the run lock while its parent is reaped takes PID 1's exit (#2181, selected in the shared armed kernel) |
| kernelcheck-race-window-633-qemu | 425 | error-case | child exit vs parent record (#633) |
| kernelcheck-race-window-635-qemu | 164 | error-case | race window #635 reverted; #1211 RX-resume drain lost wake, reverted (#1216; armed in the 603 lane's combined boot, #1802) |
| kernelcheck-race-window-678-qemu | 330 | error-case | race window #678, reverted (armed in the 603 lane's combined boot, #1802) |
| kernelcheck-race-window-761-qemu | 100 | error-case | connected read reporting the wrong count must fail (#761); selected EL0 fatal reap parks on a peer-held connection and is woken, armed (#1481; measured locally about 340 s more); the unpublished waiter is refused at compile time and booted weekly (#2868) (#1481 D1 pairs moved to stack-overflow and ddb, #1678) |
| kernelcheck-race-window-830-qemu | 136 | error-case | NIC fixture pinned to core 0 must fail (#830); a tick-wake one tick late must fail peer_sleep_mask (#905); removing ToIdle and never opening CPU 0 must be observed as failure (#705, merged here by #1802) |
| kernelcheck-probe-ticks-qemu | 499 | error-case | probe refusals including admitted-peer drain (#1194 and #638 controls moved to the profile lane, #1678); window #651 is armed in the 603 lane's combined boot (#1802) and its reverted fix is refused at compile time and booted weekly (#2868) |
| kernelcheck-uart-wake-qemu | 405 | error-case | UART and NetRx publication windows held by GDB (#546, #547, #587); the pre-#829 tick wake by core 0 alone is refused at compile time and booted weekly (#2868) |
| kernelcheck-affinity-gdb-qemu | 387 | error-case | migration gate (#9) and wait4 double walk (#571) under GDB |
| kernelcheck-alloc-rollback-qemu | 270 | error-case | each process-alloc acquisition fails once and rolls back (#414) |
| kernelcheck-rpi5 | 94 | integration (hardware) | the suite on the real board; outside the QEMU budget |
| gemtxcheck | - | error-case (hardware) | runs kernelcheck-gem-tx-rpi5 and kernelcheck-gem-tx-irq-rpi5 only when origin/main...HEAD changes what they exercise (`scripts/gem_tx_lanes.py`: kernel/drivers/net/, kernel/net/, kernel/tests/rpi5/gem_tx/, the gem-tx and RPi5 reset scripts); otherwise a 0 CPU-s skip receipt each. A break through a shared part (interrupt or DMA types) is found by the weekly run (#2938) |

Totals: 13 integration QEMU lanes, 1792 s; 12 error-case lanes, 3807 s, which
is about 68 % of QEMU lane-seconds and the most a simulation could save.

Decision D20 (#1552) aligns checks by layer. The riscv32 compile check
(`riscv32-compile-check`) is a build-layer check run inside
`kernelbuild-check` beside the ARM kernel buildchecks, not a lane of its
own, so it adds no QEMU lane. The riscv32 fixture rerun
(`riscv32-fixtures-check`, #1575) runs in `make test` beside the Alcotest
runs (maintainer decision D18 (b), 2026-12-10). The compile check's z3
replay (`riscv32-ptr32-obligations`) stays in modelcheck. Maintainer
decision D54 (#1668) places the riscv32 QEMU lanes, `riscv32-bare-qemu`,
(#1671) `riscv32-kernel-qemu` and (#1841) `riscv32-core-qemu`, in allcheck as `riscvcheck` beside langcheck, gated by the branch's RISC-V
tier (`docs/RISCV_TIERS.md`): it runs at tier software or full and writes a
0 CPU-s skip receipt at tier none. It is not in `KERNELCHECK_QEMU_LANES`, so
it does not count toward the leaf QEMU lane limit; its cost when it runs is
about 1 CPU-s after allcheck's prebuild (measured 2026-12-11, before
`riscv32-core-qemu`).

Every lane whose runner hands QEMU a writable disk judges that disk after the
guest stops with `scripts/ext2_postcheck.py` (#1033: `e2fsck -fn`, free
counters against the bitmaps, known divergences), a few seconds inside the
lane rather than a lane of its own; `check_ext2_postcheck_lanes.py` refuses a
runner that skips it.

Caveats. An error-case lane boots a real kernel too, so it incidentally
re-proves boot; that is not why it exists, and qemu-main proves it. QEMU's
TCG does not model the weak memory ordering of the Cortex-A76, so none of
these lanes is memory-ordering evidence; that belongs to `make litmuscheck`
and the RPi5 lanes. Keep this table in step when a lane is added, removed or
merged.

## Weekly full set (outside allcheck)

`make fullcheck` runs `FULLCHECK_LANES` (Makefile), the one weekly entry
(#1637): the coordinator runs it every Saturday, never inside land. Its
lanes are in no aggregate and count toward neither budget above. A green
run stamps `<git common dir>/takibi-land/fullcheck-pass`; land.sh prints
"fullcheck due" once the stamp is seven or more days old.

| Entry | Class | What it proves |
|---|---|---|
| riscv-tier-full | integration | `make riscv-tier RISCV_TIER=full` (docs/RISCV_TIERS.md) |
| perf-weekly | measurement | the #1158 time/space record (docs/perf/) |
| kernelcheck-gem-tx-rpi5, kernelcheck-gem-tx-irq-rpi5 | error-case (hardware) | real GEM TX ownership, hidden completions and the closed window, and the primary against the wrong queue enable, on the board (#2938) |
| ir-interp-check | host | every linux_user program gives the same output in the reference interpreter of the common IR (docs/IR_INTERPRETER.md); `make linuxcheck` compares those that are not expensive |
| kernelcheck-reverted-boots-qemu | error-case | eight reverted kernels whose defect the build refuses on every land still fail at run time: #603's idle starvation report, #609's start on an owned stack, #638's ignored preempt count, #651's probe entry hold, #829's NetRx wake by core 0 and #1481's three (lost wake, consumed signal twice) (#2868); `check_race_window_builds.py` holds the wiring on every land |

## Signal probe drain evidence

The admitted-drain case in the existing probe-ticks lane observes actual
admission, timeout, late departure and continued boot with the record left
abandoned. Its host log oracle also refuses synthetic reopen and reset
observations. The native `signal_probe_gate` fixture exercises the same
departure and reuse predicates used by the kernel. It checks that the
last departure permits a drained phase to reopen and leaves an abandoned
phase closed. It does not model atomic ordering or schedule a peer.

Sharing the two pure predicates leaves the normal linked text, data and
BSS sizes and the usable-RAM start unchanged on QEMU and RPi5. The linked
text bytes differ. Frames for the signal probe functions are unchanged on
both targets; the phase takes 64 bytes and departure takes 16 bytes.

## Reused verdicts (#1555)

Under `scripts/land.sh`, a lane on the `cacheable` allowlist of
`scripts/lane_inputs.json` reuses its last green verdict when every declared
input hashes to the same key (`scripts/lane_cache.py`, called from
`scripts/run_lane.sh`). The land log prints each reuse with its key and
source commit, and `figures.jsonl` lists the reused lanes. Only QEMU lanes are
on the list: `kernelcheck-rpi5` and every board lane run on every land, and
`kernelcheck-debug-return-abi-qemu` runs because it compiles at lane time.

Most lanes use the coarse `qemu_default` inventory: the `scripts/` files the
lanes execute, every tracked file under `kernel/tests/`, the whole Makefile,
every file under `kernel/build/qemu/` and `kernel/build/user/`, and the host
and tool fingerprints. It over-invalidates rather than under-invalidates. An
edit to a script a lane executes reruns every QEMU lane. An edit to a build
check or a control does not, and neither does a compiler, document or tool
change that leaves the built kernels and images byte-identical.

The script list (maintainer decision D41, 2026-12-10) is derived from the
Makefile without tracing by `scripts/lane_scripts.py`. The derivation starts
from the lane's recipe and follows sub-make targets (with their
prerequisites), make variables, `scripts/` and `kernel/tests/` paths, file
names under `scripts/`, Python imports, and make calls in a script's command
position. It skips the lane's own prerequisites, which run before the reuse
decision, and comments, docstrings and prose. `check_lane_scripts.py` fails
when a lane executes a script its key omits, or when the list holds a script
no lane needs. `python3 scripts/lane_scripts.py update` regenerates the list,
and `print LANE` shows why each script is needed. On 2026-12-10 the list
holds 119 of 618 files. Replayed over 23 earlier land pairs, it makes 6
of them reuse candidates, against 2 with all of `scripts/`, if the kernels
rebuild byte-identically.

The artifacts exclude `*.o.facts/allocwords`, the compiler's GC allocation
count for each compile (#923). On 2026-12-10 two builds of the same tree
(`make kernelbuild-check`, then `make -B kernelbuild-check`) left 12569 of
12574 files under `kernel/build/qemu/` and `kernel/build/user/`
byte-identical. The other 5 were allocwords files. Keyed, they would have
made every land miss. `check_lane_scripts.py` checks that no lane-executed
script names an ignored artifact.

A miss prints which key components changed, for example `lane-cache: run
kernelcheck-qemu-main: key changed: artifacts, scripts`. The components are
scripts, make, tests, artifacts, other, tools, env and inventory. Each
verdict records its component hashes, but reuse still needs the whole key to
match. Each inventory is hashed once per land run and once more before
recording. If its key moved during the run (a build at lane time), none of
its lanes is recorded. A lane with a
narrow entry of its own uses that entry instead (`kernelcheck-dma-qemu` had one
until #1800 added the production boot; it now uses the coarse key).

No land traces a lane. On 2026-12-09, `strace -f --seccomp-bpf` turned two
traced kernelcheck-qemu-main runs red: the HTTPd listener ceiling margin fell
from 131-140 s to 10-25 s. The backstop for a missed input is the weekly full
land: `TAKIBI_LAND_FULL=1 scripts/land.sh` runs every lane, and land.sh
announces it when none has run in 7 days. A run that reused lanes leaves the
lane-budget baseline at the last full run's receipts.

`python3 scripts/lane_inputs.py trace LANE OUT` and `check LANE OUT` are the
offline audit of a narrow inventory. They trace one green run and name any
file it read that the inventory does not declare. Run them on a quiet host,
outside a land, and only on lanes without a tight time ceiling.
