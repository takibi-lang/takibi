# QEMU kernel image inventory (#1802 step 1)

GitHub issue #1802 asks that the kernels QEMU lanes boot in one land be as
close to identical as possible, and that lanes be merged where they can be.
This page is step 1 (inventory) and the draft of step 2 (classification).
It was taken on origin/main 2fe6f1043 (2026-12-17). CPU seconds are the
lane's own CPU time in the last green land
(`.git/takibi-land/lane-timing-green`, one run, so read them as rough).
Wall seconds in that run are dominated by host contention and are not quoted.

## Images a land builds for QEMU

`_kernelbuild-images` plus `kernelcheck-dma-qemu` and
`kernelcheck-invariant-qemu` link 38 distinct QEMU kernel ELFs and compile
54 QEMU kernel objects (16 of them, race-window objects nothing links, exist
only so an anchor break shows at build time, #1685).

| Image | Built from | Differs from kernel.elf by |
|---|---|---|
| kernel.elf | `platform/qemu/init.tkb` test root | (reference) |
| kernel-debug.elf | same sources, `-g` | different code: see below |
| kernel-production.elf | production root | no test driver, probes, ext2 fixture or embedded EL0 payloads (#1800, #1801) |
| kernel-dma-fixture-positive.elf | overlay `_build/qemu-dma-fixture-positive` | replaces `platform/qemu/init.tkb`, `virtio_blk.tkb`, `virtio_blk_dma.tkb`, `virtio_net.tkb`; fixture root `kernel/tests/qemu/dma/virtio_blk_fixture.tkb` |
| kernel-invariant-fixture.elf | overlay `_build/qemu-invariant-fixture` | replaces the QEMU main body with `kernel/tests/qemu/invariant_stop/fixture.tkb` |
| kernel-net-wake-control.elf | overlay `_build/qemu-net-wake-control-overlay` | `secondary.tkb`, `timer.tkb` edited: NetRx scan before its run lock (#587/#829 reverted control) |
| kernel-race-W-armed.elf (10) | `build_qemu_race_window.py W` | `KERNEL_STALL_PROBES = 1` plus a spin or prepared hold at the window |
| kernel-race-W-reverted.elf (22) | `build_qemu_race_window.py W --revert` | the armed edits plus the check under test removed (mutation) |

Every race-window image, armed or reverted, sets `KERNEL_STALL_PROBES = 1`,
which no other image has.

## Race-window entries

`spin` is a ~31 ms counter spin on all cores or on peers only. `prepare` is
extra test-only scaffolding (holds, notes). `revert` is the number of source
edits the reverted kernel makes.

| Window | Booted | spin | prepare | revert | Files |
|---|---|---|---:|---:|---|
| 603 | armed+reverted | all | 0 | 3 | process, process_wait, syscall |
| 609 | armed+reverted | peer | 0 | 1 | process |
| 633 | armed+reverted | all | 0 | 2 | process, syscall |
| 678 | armed+reverted | all | 0 | 2 | freelist_contention_evidence |
| 651 | armed+reverted | - | 16 | 1 | contention_probes, peer_tick_window |
| 1211 | armed+reverted | - | 1 | 1 | init/exec, printk/log |
| 1481-selected-busy | armed+reverted | - | 6 | 1 | contention_probes, process, syscall, tcp |
| 1481-selected-refused | armed+reverted | - | 5 | 1 | contention_probes, syscall, tcp |
| 1481-landed-refused | armed+reverted | - | 7 | 1 | contention_probes, process, syscall, tcp |
| 1517-admitted-drain | armed only | - | 4 | 0 | signal_contention_evidence |
| 2181 | armed only; its revert, 2181-unlocked, is a word of the same image | - | 3 | 0 | process, syscall |
| 635 | reverted | - | 0 | 1 | syscall |
| 705 | reverted | - | 0 | 1 | process |
| 705-missed-arrival | reverted | - | 0 | 1 | process |
| 651-no-peer | reverted | - | 0 | 23 | probes, occupancy, peer_tick_window |
| 651-resume-old | reverted | - | 0 | 25 | probes, occupancy, peer_tick_window |
| 830-core0 | reverted | - | 0 | 1 | nic_irq_affinity (a constant) |
| 761-unbounded | reverted | - | 0 | 1 | syscall |
| 905-late-wake | reverted | - | 0 | 1 | process |
| 1339-load-store | reverted | - | 0 | 2 | profile_session |
| 1194-el0-spsr | reverted | - | 0 | 1 | process |
| 1194-no-pan | reverted | - | 0 | 1 | arch_frame (a constant) |
| 638-no-consult | reverted | - | 0 | 1 | process |
| 1626-no-idle-reclaim | reverted | - | 0 | 1 | syscall |
| 638-zero-pid | compile only | - | 0 | 2 | process |

## Lanes and the images they boot

| Lane | CPU s | Images booted (guests) | What it checks |
|---|---:|---|---|
| kernelcheck-qemu-main | 457 | kernel.elf (suite + shell smoke) | ordinary suite |
| kernelcheck-qemu-fdt-multibank | 27 | kernel.elf | multi-bank FDT boot |
| kernelcheck-dma-qemu | 12 | dma-fixture-positive, kernel-production | DMA fixture; production boots to ash, then boots the fixture disk and runs the EL0 fixture runner (#1801) |
| kernelcheck-invariant-qemu | 5 | invariant-fixture | stop call sites against the ELF |
| kernelcheck-qemu-debug-main | 229 | kernel-debug | the suite on the debug kernel, trace from boot |
| kernelcheck-gdb-helpers-qemu | 47 | kernel-debug | gdb helpers |
| kernelcheck-console-gdb-qemu | 10 | kernel-debug | crash console layout by GDB |
| kernelcheck-churn-gdb-qemu | 9 | kernel-debug | ASID churn by GDB |
| kernelcheck-oops-qemu | 228 | kernel-debug (about 15 modes) | fail-stop paths, GDB-injected faults |
| kernelcheck-ddb-qemu | 819 | kernel-debug x2, race-1481-landed-refused | DDB entry; #1481 refusal |
| kernelcheck-stack-overflow-qemu | 649 | kernel.elf, race-1481-selected-refused | stack guard; #1481 refusal |
| kernelcheck-debug-return-abi-qemu | 8 | 5 small fixture ELFs (not kernels) | debug sidecar return ABI |
| kernelcheck-profile-qemu | 1166 | kernel.elf, race-1339, race-1194 x2, race-638-no-consult | PMU sessions; reverted controls |
| kernelcheck-race-window-603-qemu | 227 | race-603 armed+reverted | #603 |
| kernelcheck-race-window-609-qemu | 575 | race-609 reverted, race-shared-armed with 2181-unlocked | #609, #2181 |
| kernelcheck-race-window-633-qemu | 171 | race-633 armed+reverted | #633 |
| kernelcheck-race-window-635-qemu | 668 | race-635, race-1626, race-1211 armed+reverted | reverted controls, #1211 |
| kernelcheck-race-window-678-qemu | 302 | race-678 armed+reverted | #678 |
| kernelcheck-race-window-705-qemu | 369 | race-705, race-705-missed-arrival | reverted controls |
| kernelcheck-race-window-761-qemu | 820 | race-761, race-1481-selected-busy armed+reverted | reverted control, #1481 |
| kernelcheck-race-window-830-qemu | 302 | race-830-core0, race-905 | reverted controls |
| kernelcheck-probe-ticks-qemu | 517 | race-651 armed+reverted, race-651-no-peer, race-1517 armed, race-651-resume-old | console contention; probe refusals |
| kernelcheck-uart-wake-qemu | 274 | kernel.elf, net-wake-control | GDB-held wake windows; reverted control |
| kernelcheck-affinity-gdb-qemu | 196 | kernel.elf / kernel-debug (5 modes) | migration gate under GDB |
| kernelcheck-alloc-rollback-qemu | 606 | kernel-debug (7 points) | alloc failure rollback by GDB |

## Draft classification (step 2)

- (a) run-time selection in one test image: the DMA and invariant fixture
  roots (a boot-selected fixture main, or an EL0 program per #1801); the two
  constant-only controls 830-core0 and 1194-no-pan could become boot
  parameters.
- (b) one shared race-window image armed at run time by test-only calls the
  production root refuses (the #1743/#1769 root-supplied mechanism): the ten
  armed windows (spins and prepared holds) and `KERNEL_STALL_PROBES`.
- Open: the 22 reverted kernels are mutation controls. Each removes the check
  under test from the source. Folding them into (b) means the shared test
  image carries a run-time switch that disables each check; keeping them as
  (c) keeps 22 images. This is the decision #1802 needs before step 2 is
  implemented.
- kernel-debug.elf vs kernel.elf: measured on 2fe6f1043. They are
  different code, not the same code with DWARF. `.text` is 0xcc6a8 against
  0xb3068 (+104 KB, +11 %). 3327 of the 4431 shared text symbols differ in
  size (+76 KB), and 277 functions exist only in the debug image (+26 KB,
  outlined rather than inlined, for example
  `syscall_getdents64_current_with`). The debug compile also omits flags the
  release compile passes (`KERNEL_RAW_CONFINE`, `KERNEL_EXECUTION_MODEL`,
  `--kernel-allowed-callers`, `--check-ext2-release-log`). Merging the two
  images is therefore a choice between two different binaries, not a free
  dedup. The lanes that boot kernel-debug test code no other lane boots.

## Where reverted runs spend their guest time

Guest seconds from the uart-timing logs of land 279b9092 (one run each).
`sig` is when the reverted signature first appears; `end` is when the run
stops. Every reverted run currently continues the whole ordinary suite after
its signature.

| Window | armed end | reverted sig | reverted end | after sig |
|---|---:|---:|---:|---:|
| 603 | 116 | 44 | 127 | 83 |
| 609 | 114 | 43 | 46 | 3 |
| 635 | - | 121 | 124 | 3 |
| 651 | 169 | 1 | 122 | 121 |
| 678 | 113 | 2 | 112 | 110 (its post-check reads the full suite) |
| 705 | - | 95 | 168 | 73 |
| 705-missed-arrival | - | 71 | 143 | 72 |
| 761-unbounded | - | 80 | 101 | 21 |
| 830-core0 | - | 6 | 113 | 107 |
| 905-late-wake | - | 76 | 113 | 37 |
| 1194-el0-spsr | - | 6 | 9 | 3 |
| 1194-no-pan | - | 6 | 113 | 107 |
| 638-no-consult | - | 65 | 68 | 3 |
| 1211 | 114 | 98 | 99 | 1 |
| 1481-selected-busy | 118 | 62 | 65 | 3 |
| 1481-selected-refused | 118 | 58 | 61 | 3 |
| 1481-landed-refused | 114 | 61 | 64 | 3 |

About 640 of the roughly 1,650 reverted guest seconds come after the
signature (678 excluded). The eight armed runs above take about 980 guest seconds
and cannot end early: each must pass the whole suite.

## Slice 1: reverted runs stop at their signature (decision A, 2026-12-17)

`scripts/uart_signature_stop.py` ends a reverted race-window run as soon as
its signature line is complete; the run still fails. 678 keeps its full run
(its post-check reads the suite's counts), and 633 uses the churn runner,
which this does not touch. Measured in this worktree, guest seconds of the
reverted run (before: land 279b9092; after: issue-1802):

| Window | before | after |
|---|---:|---:|
| 830-core0 | 113 | 6 |
| 905-late-wake | 113 | 83 |
| 705 | 168 | 84 |
| 705-missed-arrival | 143 | 69 |
| 609 | 46 | 40 |

Land CPU seconds before and after come from the lane-timing-green records of
the land before this slice and the land that carries it.

## Slice 2: 830-core0 and 1194-no-pan select a data word (coordinator, option iii)

Both controls now boot a copy of kernel.elf in which
`scripts/patch_reverted_control.py` sets `test_reverted_control`
(kernel/kernel/reverted_control.tkb, linked only by the test root) to 1
(830-core0) or 2 (1194-no-pan). Only `#[test_only]` readers consult it
(`nic_irq_evidence_core`, `kernel_process_probe_tick_state`); the production
root's stubs return false and are not linked. Production `.text` was
byte-identical before and after on QEMU and RPi5 when this was built, and
`buildcheck_production_image.py` refuses the word and both readers in the
production image. The land compiles 44 race-window overlay objects in place of
48 and links 30 race-window kernels in place of 32.

## Slice 3: probe-refusals runner

No change. `run_kernel_probe_refusals_qemutest.sh` already stops QEMU at its
completion marker, so 651-no-peer, 651-resume-old and 1517-admitted-drain
have no suite tail to cut.

## Slice 4: one shared armed race kernel (decision C, 2026-12-17)

`build_qemu_race_window.py --shared` builds `kernel-race-shared-armed.elf`,
one overlay carrying the spins and prepared holds of 603, 609, 633, 678,
651, 1211 and 1517-admitted-drain. Each insertion sits inside
`race_window_selected(K)`, and the lane writes K into `test_race_window` in a
copy of the ELF (`patch_reverted_control.py race:WINDOW`).
`check_race_window_shared.py` proves every insertion is gated by its own
window. The three #1481 windows rewrite the same anchors three ways, so they
keep their own armed overlays. Their reverted kernels and every other
reverted control are unchanged. Production and kernel.elf are not touched;
no kernel source changed.

Counts per land (QEMU race-window overlays): 44 compiled and 30 linked
before, 37 compiled and 24 linked after. Guest time is unchanged.

Evidence: every armed lane crossed its own window when selected (603, 609,
633 churn, 678, 651, 1211 and the 1517 admitted-drain probe-refusals run all
PASS, each with its reverted control failing on its signature). The shared
kernel with no window selected passed the whole ordinary suite in 110 guest
seconds, about the time of the ordinary kernel, with no fixture marker on
its UART.

## Slice 5: lane merges and one combined armed boot (M1 and M2)

M1: the 705 lane is gone. Its two reverted controls (705 and
705-missed-arrival) run in kernelcheck-race-window-830-qemu after 830-core0
and 905-late-wake, with the same commands, ports and signatures.

M2: `test_race_window` is a bitmask. Window K of `SHARED_ARMED` is bit K, and
`race_window_selected(BIT)` tests its bit, so one boot can arm several windows
(`patch_reverted_control.py race:603,609,...`). REVERTED_CONTROL_NONE has
none of these bits, so an unpatched image still arms nothing. Every hold loop
in the shared overlay also stores 1 into its own window's
`race_window_held_BIT`. At the end of the suite the test root prints
`race-window NAME: armed hold ran` (or `never ran`) for each selected window.

kernelcheck-race-window-603-qemu's armed run arms 603, 609, 678, 651 and 1211
together (`KERNEL_QEMU_RACE_COMBINED`). It must pass the whole suite, and
`check_race_window_shared.py --holds` fails the lane unless every one of the
five printed `armed hold ran`. The lanes of 609, 678, 1211 (in 635's lane) and
651 (in probe-ticks) run only their reverted controls
(`KERNEL_QEMU_RACE_WINDOW_ARMED=combined`). 633 (churn) and 1517 (the
probe-refusals runner) keep their own armed runs, each selecting its bit
alone.

#2181 joined the shared image and this combined boot later (six windows). Its
reverted control is a word of the same image, so it added none.

The record proves the hold ran with that window armed in that boot. It does
not prove that the racing event landed inside the hold. That half is still
each reverted control failing on its own signature, which is unchanged.

## Slice 6: image-count ratchet

`check_race_window_builds.py` (langcheck) now records how many race-window
images a land builds: `RACE_IMAGES`, 37 overlay objects compiled and 24
kernels linked, read from make's own expansion of `KERNEL_QEMU_RACE_OBJECTS`
and `KERNEL_QEMU_RACE_WINDOW_ELFS`. A new image fails the check. The first
choice is a run-time selection in an image that already exists: the shared
armed bitmask, or `test_reverted_control`. Otherwise the record is raised,
with a reason, in the same commit. A fall also fails until the record is
lowered, so a saving cannot quietly be spent again.

## Closing #1802: what is left, and why

- The three #1481 armed windows keep their own overlays. Their edits rewrite
  the same anchors three ways, so sharing them needs a hand-written unified
  scaffold. Sharing would save three overlay compiles per land, not guest
  time: each window still needs its own armed boot. YAGNI: the image-count
  ratchet (slice 6) refuses any new race image, so this cost cannot grow
  unnoticed.
- The dma, invariant and debug images are outside the race ratchet. The
  debug kernel differs by construction (-g; see the measurement above). The
  DMA fixture moved to an EL0 program in #1801, and the invariant fixture is
  one small image. YAGNI until one of them grows.
