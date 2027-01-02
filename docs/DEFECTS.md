# Defect ledger

Generated from `docs/defects.tsv` by `python3 scripts/check_defect_ledger.py
--write`; do not edit by hand. `make langcheck` refuses a stale copy.

How to read individual defects: `make defects-md` writes one section per
row, with issue and commit links, to `_build/defects.md` (not committed).
Pass filters through `DEFECTS_ARGS`, for example
`make defects-md DEFECTS_ARGS='--since 2026-12-01 --class kernel --reviewed-only'`;
the others are `--found-by CHANNEL` and `--issue N`.

One row per defect: when it was found, by which channel (the Found-by
vocabulary of the github-workflow skill), its class, its root cause, why
the tests missed it, and the strongest prevention rung taken. The
defect-followup skill adds a row for every fixed defect; an issue-closing
commit whose Found-by is not `design` must have a row naming its issue.

## Coverage

Each row records where it came from. The periods are not equally complete:

| provenance | rows | dates | meaning |
| --- | --- | --- | --- |
| `audit` | 3527 | 2026-10-12 .. 2027-01-02 | a row of a session audit's defect table (complete from 2026-10-11) |
| `issue+commit` | 485 | 2026-08-27 .. 2026-12-27 | reconstructed from a closed issue's Found-by and its closing commit only |
| `intermittent` | 13 | 2026-09-29 .. 2026-12-09 | a live row of docs/KNOWN_INTERMITTENTS.md (cause not yet known) |
| `wont-compile` | 11 | 2026-07-04 .. 2026-12-10 | a defect class of docs/wont-compile, enforced by the compiler |

- Issues closed before 2026-08-27 carry no Found-by field, so the
  ledger has nothing for them beyond the wont-compile classes.
- Before 2026-10-11 there are no session audits: those months are
  reconstructed from issues and closing commits only, so defects fixed
  without an issue are missing and the cause columns are not recorded.
- From 2026-10-11 to 2026-12-10 rows come from the audits' defect tables
  (complete as far as each audit recorded its defects). Issues closed in
  that period without an audit are reconstructed rows.
- Backfilled rows were first labelled by keyword; #1658 then checked
  every one by hand against its audit row or issue and rewrote its
  cause in a short public summary, never the audit's text
  (`classified` = `reviewed`; `sample` rows keep the keyword answer).
  Rows added from 2026-12-11 on are written by hand. Where the sources
  are silent a row says "evidence thin" rather than guess.
- The backfilled rows were produced by `scripts/defect_ledger_backfill.py`
  (one-time, re-runnable, not in any check lane). Its input is the
  private session audits and the GitHub issue list; it writes only
  labels, issue titles and ids, never audit text.

### Reliability of the keyword classification

50 auto rows, drawn with a fixed seed, were checked by hand
against their source (the audit row or the issue) and corrected in place
(`classified` = `sample`, the keyword answer kept in `auto_label`):

| column | agreed | judged | agreement |
| --- | --- | --- | --- |
| class | 25 | 50 | 50% |
| rung | 26 | 40 | 65% |

A rung is not judged when the public facts do not show it (10 rows).
**The auto class and rung are unreliable**: 50% and 65% agreement on a sample of 50.
Every other backfilled row has since been checked by hand against its
source and corrected (#1658, `classified` = `reviewed`), so no total
below rests on the keyword classification.

## Excluded from counts

Maintainer decision D62 (#1658): these rows stay in the table, but
every total and trend below leaves them out.

| reason | rows |
| --- | --- |
| class `worker-slip` (a slip in a worker's own procedure) | 594 |
| class `not-a-defect` (the row records no defect) | 88 |
| `duplicate_of` set (a later copy of an earlier row) | 182 |

## Totals

### Class

| class | counted rows |
| --- | --- |
| compiler | 691 |
| kernel | 880 |
| linux_user | 28 |
| model | 56 |
| test | 616 |
| tooling | 721 |
| docs | 130 |
| hardware | 14 |
| other | 36 |
| worker-slip | 0 |
| not-a-defect | 0 |

### Found by

| found_by | counted rows |
| --- | --- |
| type-error | 81 |
| compiler-lint | 45 |
| runtime-check | 11 |
| test | 948 |
| qemu | 79 |
| hardware | 69 |
| review | 1928 |
| design | 11 |

### Prevention rung

| rung | counted rows |
| --- | --- |
| type system | 588 |
| compiler lint | 34 |
| model check | 74 |
| build check | 903 |
| test | 853 |
| none | 720 |

## Trends by month (counted rows)

### Class

| month | compiler | kernel | linux_user | model | test | tooling | docs | hardware | other | worker-slip | not-a-defect | total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 2 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 |
| 2026-08 | 8 | 8 | 0 | 0 | 2 | 1 | 1 | 1 | 0 | 0 | 0 | 21 |
| 2026-09 | 7 | 53 | 1 | 0 | 18 | 9 | 1 | 2 | 0 | 0 | 0 | 91 |
| 2026-10 | 147 | 323 | 7 | 23 | 254 | 226 | 48 | 5 | 5 | 0 | 0 | 1038 |
| 2026-11 | 89 | 165 | 10 | 20 | 127 | 138 | 26 | 0 | 20 | 0 | 0 | 595 |
| 2026-12 | 419 | 296 | 9 | 13 | 194 | 326 | 39 | 6 | 11 | 0 | 0 | 1313 |
| 2027-01 | 19 | 35 | 1 | 0 | 21 | 21 | 15 | 0 | 0 | 0 | 0 | 112 |

### Found by

| month | type-error | compiler-lint | runtime-check | test | qemu | hardware | review | design | total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 | 2 |
| 2026-08 | 1 | 0 | 0 | 0 | 2 | 1 | 15 | 2 | 21 |
| 2026-09 | 0 | 2 | 0 | 21 | 10 | 9 | 48 | 1 | 91 |
| 2026-10 | 31 | 11 | 7 | 367 | 31 | 26 | 560 | 5 | 1038 |
| 2026-11 | 31 | 3 | 2 | 225 | 2 | 0 | 332 | 0 | 595 |
| 2026-12 | 16 | 24 | 2 | 305 | 32 | 31 | 902 | 1 | 1313 |
| 2027-01 | 2 | 5 | 0 | 30 | 2 | 2 | 71 | 0 | 112 |

### Prevention rung

| month | type system | compiler lint | model check | build check | test | none | total |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 2 | 0 | 0 | 0 | 0 | 0 | 2 |
| 2026-08 | 4 | 1 | 0 | 2 | 1 | 13 | 21 |
| 2026-09 | 12 | 1 | 6 | 20 | 14 | 38 | 91 |
| 2026-10 | 157 | 7 | 33 | 355 | 280 | 206 | 1038 |
| 2026-11 | 91 | 2 | 18 | 173 | 84 | 227 | 595 |
| 2026-12 | 309 | 22 | 17 | 340 | 419 | 206 | 1313 |
| 2027-01 | 13 | 1 | 0 | 13 | 55 | 30 | 112 |

## Root cause (rows written from 2026-12-11)

| id | date | class | root cause | rung | issues |
| --- | --- | --- | --- | --- | --- |
| D2611 | 2026-12-11 | tooling | backfill wrote an empty commits cell for audit rows whose issue had no closing commit | build check | #1655 |
| D2612 | 2026-12-11 | test | control fixture with non-ASCII text was written with the ascii codec and raised | test | #1655 |
| D2613 | 2026-12-11 | test | a control patched a fixture with str.replace(..., 1) instead of replace_once | build check | #1655 |
| D2614 | 2026-12-11 | tooling | issue titles quoting removed compiler flags tripped the removed-flag check | build check | #1655 |
| D2615 | 2026-12-11 | kernel | exec chain frames (prepare_with, commit, pair_probe) made the deepest kernel stack path too deep | none | #1650 |
| D2616 | 2026-12-11 | tooling | a new in-process check read its files without source_scan.per_file | build check | #1655 |
| D2617 | 2026-12-11 | test | a control held a literal non-ASCII character and broke a check that reads scripts as ASCII | build check | #1655 |
| D2618 | 2026-12-11 | tooling | the closing-commit rule failed where the ledger base commit is absent (plain copy, shallow clone) | build check | #1655 |
| D2619 | 2026-12-11 | kernel | fd_refcount_probe blocks in fd_table.tkb were not classified as kernel-test in the trusted base | none | #1627 |
| D2620 | 2026-12-11 | tooling | rpi5_linux_swd verify_image failed on bcm2712 because OpenOCD has no checksum_memory for aarch64 | none | #1662 |
| D2621 | 2026-12-11 | tooling | buildcheck_riscv32_compile did not report which compile phase the ptr32 step reached | none | #1588 |
| D2622 | 2026-12-11 | tooling | modelcheck CPU grew 3990 to 4775 s between greens and put allcheck over the lane budget | build check | #1648 |
| D2623 | 2026-12-11 | tooling | checkpoint_rebase left append-only SPACE_REVIEW.md conflicts and stale generated map digests to a stale rerere resolution | none | #1659 |
| D2624 | 2026-12-11 | tooling | RPi5 Linux SWD launch selected serial10 (BCM2712 uart10), but the Debug Probe UART on this board is RP1 uart0 (serial0) that Takibi uses, so Linux booted silently | build check | #1664 |
| D2625 | 2026-12-11 | tooling | rpi5_linux_swd.sh defaulted to 1000 kHz SWD while the Makefile validates 30000 kHz | build check | #1665 |
| D2626 | 2026-12-11 | tooling | scripts/lane_delta.py kept its own copy (ROOTS) of the allcheck lane list, so a lane added to allcheck (riscvcheck) was projected as +0 CPU s | build check | #1668 |
| D2627 | 2026-12-11 | compiler | a const initializer using an operator outside the array_size grammar (e.g. 1 << 6) fell through to the generic parser error, a bare Syntax error | compiler lint | #1645 |
| D2628 | 2026-12-11 | compiler | a constant expression folding outside its u8..u32/i8..i32 type (200 + 100 typed u8) wrapped silently; #1565 checked only literal leaves and #1558 folds only pointer-sized types | compiler lint | #1652 |
| D2629 | 2026-12-11 | compiler | as binds looser than + - * / % << >>, so a + b as T computed the operator in the operand type (128 + signal as usize in u8) while reading as Rust a + (b as T) | compiler lint | #1653 |
| D2630 | 2026-12-11 | kernel | the virtio-blk request deadline was 1 s of counter time, a wall-clock assertion about the host scheduler; QEMU completes requests on a host thread that load can starve past 1 s, so a healthy boot request timed out and the ext2 fixture failed | none | #1642 |
| D2631 | 2026-12-11 | test | the virtio-net TX deadline moved from 1 s to 20 s, but the linux_user virtio_net_tx fixture pins the boundary in fake counter ticks at a 1 MHz fake frequency, so linuxcheck failed (absent completion expires at 1 second) | test | #1642 |
| D2632 | 2026-12-11 | kernel | a poll-mode ext2 reader (openat, close, stat, exec, lseek) refused by a mutation answered WaitInterrupt, a wfe-and-rerun loop that never leaves the CPU; its refusal as last reader made the drain writer Ready, and with the writer pinned to the same CPU and no EL1 preemption the writer never ran to end the mutation | model check | #1647 |
| D2633 | 2026-12-12 | tooling | removing two ledger rows renumbered every later D id, breaking references from commits, audits and issue comments | build check | #1658 |
| D2634 | 2026-12-12 | tooling | the RPi5 readback control required openocd, which the hosted CI runner lacks; the race CI part grew past its time budget; apt had no retry | build check | #1679 |
| D2635 | 2026-12-12 | hardware | takibi-hardware Framebuffer passed a pixel callback reading its own signals (palette, CTRL, both clocks and clears) into Dvi_tx.hierarchical, so hierarchical elaboration gave dvi_tx clashing clock/clear inputs (hardware B-0059, fixed in takibi-hardware 041bb62) | test | #1628 |
| D2636 | 2026-12-12 | hardware | the FB=1 framebuffer timed a 19-block BRAM output mux and the TMDS encoders in one cycle of the 125 MHz clock and the CPU read mux in one 50 MHz cycle, missing both clocks (hardware B-0060, fixed in takibi-hardware 09554a4 by a real 25 MHz pixel clock and registered block muxes) | build check | #1628 |
| D2637 | 2026-12-12 | tooling | check_arch_system_instructions.py walked kernel/build too, so the soc-fb controls' planted copy of a riscv32 bare test (generated under kernel/build) failed langcheck as arch-neutral kernel source | build check | #1628 |
| D2638 | 2026-12-12 | test | the RPi5 shell ext2 fixture kept mke2fs's 5% root reserve (307 blocks) with only 186 free, so on Linux every write by load.sh's non-root `load` user failed (stress-ng exec ENOSPC); Takibi has no uid model and ignored the reserve | test | #1158 |
| D2639 | 2026-12-12 | tooling | the musl toolchain linked stress-ng and hackbench with 4 KiB max-page-size, leaving hackbench's RW PT_LOAD incongruent with its file offset modulo 16 KiB, so it died with SIGSEGV under the 16 KiB-page RPi5 Linux kernel (hypothesis, confirmed by the next board run) | build check | #1158 |
| D2640 | 2026-12-12 | tooling | usb-root receipt lines were split by kernel EXT4 messages on the default-loglevel board console, and the reporter required exactly one receipt before load: args, refusing the documented inspect-then-run transcript | test | #1158 |
| D2641 | 2026-12-12 | compiler | a nested scalar field read p.a.b through a borrow & parameter was refused as an aggregate copy: the inner projection p.a was checked as a value, not as a place | type system | #1651 |
| D2642 | 2026-12-12 | tooling | each source checker walked kernel/ with its own rglob and its own (or no) build filter, so any of them could scan a generated or planted file under kernel/build as source, as check_arch_system_instructions did with the #1628 soc-fb mutant | build check | #1686 |
| D2643 | 2026-12-12 | worker-slip | the first #1680 tool table held qemu executable names as string literals in a .py, which the qemu lease and core-limit scanners read as direct guest runs | build check | #1680 |
| D2644 | 2026-12-12 | tooling | the #1655 backfill filled the commits column of audit and issue+commit rows with the closing commit of the primary issue, which for 95 rows was a space-checkpoint or ledger-only commit unrelated to the defect | build check | #1673 |
| D2645 | 2026-12-12 | tooling | an attribute change broke a reverted race-window overlay (world_stop_probe; the 651 revert inserts globals before the fn line), and no target compiled every overlay object short of a full kernelbuild-check, so only a hand compile of all 46 found it before land (#1669) | build check | #1685 |
| D2646 | 2026-12-12 | tooling | the qemu cicheck part accumulated lanes until it ran 71 to 79 of its 67.5 minute CI budget | build check | #1695,#1681 |
| D2647 | 2026-12-12 | tooling | land.lock stopped only heavy runs started after the land took it; a worker slowcheck or another allcheck already running in another checkout ran on beside the land's allcheck, QEMU lanes stalled under the load (#1651: four lanes; 2026-12-12: race-window 635 at a DDB prompt), and the failure capture named the load but not who made it | build check | #1683,#1651 |
| D2648 | 2026-12-12 | tooling | check_invariant_lines_unviewed found its lines by the call that printed them (kernel_boot_log("...")); when #1696 renamed the call it found none and passed as "no line emitted" while three were | build check | #1697,#1696 |
| D2649 | 2026-12-12 | tooling | check_ci_time_budget_controls.py ran the CI time projection and discarded its status, so setting PROJECTION_FAILS could never fail langcheck | test | #1695 |
| D2650 | 2026-12-13 | tooling | only land.sh ran check_trust_ledger.py with --require-attributed-falls; langcheck ran it bare, which allowed an unattributed trust fall, so #1626 S5 passed every worker gate and was refused at the land | build check | #1702,#1626 |
| D2651 | 2026-12-13 | compiler | an empty-body `sink` parameter ended a linear value in a file other than its type's declaring file, so ext2's last-name-removed proof could be dropped outside ext2 | type system | #1693 |
| D2652 | 2026-12-13 | test | the QEMU main and debug lanes killed the net peer at a fixed 270 s KERNEL_QEMU_CEILING while the guest was still answering, because host load (allcheck, about 2x) moved the HTTPd listener past the room the ceiling left | test | #1554 |
| D2653 | 2026-12-13 | tooling | #1554's closing commit left its docs/KNOWN_INTERMITTENTS.md row; the open-issue gate passed that land because the issue was still open during allcheck, and the next land (land-CK) was refused | build check | #1708,#1554 |
| D2654 | 2026-12-13 | tooling | docs/defects.tsv rows cited pre-land commit hashes (D2652 and eight more) because a land rebases the branch after the row is written, and check_defect_ledger accepted any well-formed hash | build check | #1710,#1708 |
| D2655 | 2026-12-16 | tooling | land.sh's dirty-tree guards used --untracked-files=no and the gates build the working tree, so a source file never git-added could pass every gate and be missing from the pushed commit | build check | #1771 |
| D2656 | 2026-12-16 | compiler | the ownership pass dispatched an assignment on its target shape and had no arm for a bare guarded_ref(g, r.f) target; the fallback arm, believed unreachable, returned the state unchanged, so the guard, the stored value and calls in it went unchecked | test | #1777 |
| D2657 | 2026-12-17 | kernel | kill(2) had no PID 1 exception and process_signal_terminates none either, so kill -9 1 from any process ended init; the terminal path alone skipped pid 1 | test | #1732 |
| D2658 | 2026-12-17 | kernel | syscall 453 answered every fixture tag in every image with no caller check: tag 24 armed the hang-core masked spin and other tags reached fixture code in a production kernel; the production root stubbed only the hooks that lived in test files | compiler lint | #1743 |
| D2659 | 2026-12-17 | kernel | the SVC entry re-read the per-CPU ESR_EL1 after unmasking IRQs, and the wfe retry re-read it with IRQs open; inside a real EL1 preemption window another task's data abort could overwrite it, so the resumed syscall dispatched a foreign syndrome and fail-stopped | build check | #1769 |
| D2660 | 2026-12-17 | kernel | the kernel served its private calls on 451-453, which are Linux's cachestat, fchmodat2 and map_shadow_stack, because AArch64's number map is the identity and had no table; a Linux caller reached a Takibi hook instead of ENOSYS | build check | #1726 |
| D2661 | 2026-12-17 | kernel | RPi5 fan "off" released GPIO45 (NULL function, output disabled) instead of driving it; the released line kept the inverted-polarity fan at full speed while /proc/takibi/fan read "off" | none | #1666 |
| D2662 | 2026-12-17 | test | the new slowcheck_kernel_load_invocation.py control runs make -n under a subprocess timeout, which made it timing-sensitive, and it had no record of a run beside a CPU hog | build check | #1799 |
| D2663 | 2026-12-17 | tooling | scripts/kernel_elf_freshness.sh refuses a QEMU lane when any kernel .tkb is newer than kernel.elf, but make rebuilds the image only from its prerequisites, so a newer mtime on kernel/lib/syscall_number_rv32.tkb (not an AArch64 input, content unchanged) refused kernelcheck-qemu-main even after make kernelbuild-check | none | #1828,#1726 |
| D2664 | 2026-12-17 | test | the new slowcheck_uart_signature_stop.py and uart_signature_stop.py were added without a lane-scripts key entry, a counted PASS line or a hog record | build check | #1802 |
| D2665 | 2026-12-17 | model | StackOwnership.tla had no action for a child exit that takes another Ready process (here its Ready parent, not in wait4) as its successor in the same run-lock hold, which kernel_process_child_exit does on purpose, so the protocol-trace replay refused a correct kernel step (race-window 651 under a loaded land) | model check | #1831,#1834 |
| D2666 | 2026-12-17 | tooling | fpga_i9.sh hdmi-fb captured the image path from stdout of a python call to build_kernel, whose tool runs also print to stdout, so openFPGALoader was handed a PASS line as the file name and refused before writing the flash | none | #1835 |
| D2667 | 2026-12-17 | worker-slip | slowcheck_resource_lease.sh gained two Makefile targets in its land-wait list but its hog record was not refreshed, so check_timing_controls_hogged.py failed langcheck | none | #1835 |
| D2668 | 2026-12-17 | tooling | fpga_i9.sh hdmi-dvi and hdmi-fb handed the bitstream to takibi-hardware hdmi-check, whose recipe runs openFPGALoader itself, so the #1556 stamp guard in load_checked never ran and a bitstream from another hardware commit could be loaded | build check | #1838 |
| D2669 | 2026-12-17 | worker-slip | the new scripts/check_fpga_i9_stamp.sh was added without a docs/BUILD_CHECKS.md table row, so check_agents_paths.py failed langcheck | none | #1838 |
| D2670 | 2026-12-17 | worker-slip | the new scripts/check_fpga_i9_stamp.sh printed a fixed-sentence PASS line inside a conditional, so check_pass_line_counts.py failed langcheck and slowcheck | none | #1838 |
| D2671 | 2026-12-17 | tooling | hardware_publish.sh recorded every non-zero fpga-i9-kernel-smoke exit as a smoke failure, so a smoke that gave up waiting 2700 s for a lease (takibi-hardware #47) was owed under a reason that hid that the board was never reached | test | #1836 |
| D2672 | 2026-12-17 | kernel | execve read the PT_INTERP name up to its first NUL while the exec prepare required a segment of exactly 26 bytes; a 27-byte segment passed execve and fail-stopped the kernel after the exec committed | test | #1723 |
| D2673 | 2026-12-17 | kernel | execve checked only that the musl loader name resolved while the exec prepare validated the loader file; a loader that is no valid ELF fail-stopped the kernel on any dynamic execve | test | #1724 |
| D2674 | 2026-12-17 | tooling | hardware_publish.sh built its fmax table from seed*/nextpnr.log only, so a seed that takibi-hardware #59 records as non-converged (result "timeout <s>", log renamed nextpnr.timeout.log) vanished without a word and surfaced only as a bare seed-count refusal | test | #1839 |
| D2675 | 2026-12-17 | test | slowcheck_kernel_net_readiness.py drove _kernelcheck-production-qemu with a planted ready runner, and #1801 S1 added a fixture verdict to that recipe that read a transcript under _build; the planted runner wrote none, so the land's clean tree failed while the worker's tree passed on a stale real transcript | test | #1801 |
| D2676 | 2026-12-17 | kernel | exit, execve (close-on-exec) and dup3 dropped descriptors through wrappers that asserted an empty inode cleanup batch, but the last descriptor of an unlinked ext2 file queues its inode there, so any process could fail-stop the kernel | build check | #1721 |
| D2677 | 2026-12-17 | kernel | truncate(path) registers an inode operation and gives the ext2 mutation guard back; an unlink on another core in that gap staged the retirement, and the operation's end, which asserted an empty cleanup batch, then owned the inode and fail-stopped the kernel | build check | #1722 |
| D2678 | 2026-12-17 | kernel | openat without O_CREAT takes its ext2 inode reference (ext2_inode_ofd_get) holding no mutation guard, and its rollback after a failed position allocation or descriptor install dropped that reference through wrappers (ext2_inode_ofd_put, ext2_file_position_close, unified_object_free) that asserted an empty cleanup batch; an unlink in the gap made the drop the inode's last, so the kernel fail-stopped | build check | #1842 |
| D2679 | 2026-12-17 | kernel | a failed clone's undo (unified_fd_clone_undo_finish) dropped references to objects the parent shares through a wrapper that asserted an empty cleanup batch; if another parent thread closed and unlinked the file meanwhile, the undo's drop was the last and the kernel fail-stopped | build check | #1842 |
| D2680 | 2026-12-17 | compiler | a use path that cannot be read (an @ arch file the selected --arch-dir lacks) escaped Use_resolver as an uncaught Sys_error from the file reader instead of a diagnostic naming the file that wrote the use | build check | #1841 |
| D2681 | 2026-12-17 | worker-slip | a new riscv32 extern file was committed without its scripts/trusted_modules.tsv row | build check | #1841 |
| D2682 | 2026-12-17 | worker-slip | the first slice 2 tree added a per_cpu field, a cpu_id definition and assembly without their review rows (per_cpu_carried_fields.tsv, check_raw_cpu_id_sites.py, trust ledger) | build check | #1841 |
| D2683 | 2026-12-17 | tooling | two production files gained test_only calls into the test file kernel/kernel/reverted_control.tkb without the scripts/trust_class.tsv hook rows the trust-class classification requires | build check | #1802 |
| D2684 | 2026-12-17 | worker-slip | two new function-less kernel/mm enum files were compiled into both kernels without a KERNEL_UNUSED_NO_FUNCTIONS entry, so the kernel build refused them | build check | #1841 |
| D2685 | 2026-12-17 | tooling | the oops report named activity=syscall but not which syscall: the per-CPU activity word carried no number, so a fail-stop inside a syscall (#1721) had to be traced back to its syscall by hand | test | #1843,#1721 |
| D2686 | 2026-12-18 | tooling | nextpnr-ecp5 0.11 relates no two PLL outputs and ignores SDC false paths, so soc_i9 FB=1's related pixel -> bit path and both system <-> pixel crossings were never timed although the structural CDC check listed the related path as timed by place and route (takibi-hardware #46 slice 2, B-0065) | build check | #1628 |
| D2687 | 2026-12-18 | worker-slip | cdc-timing's first draft did not map a pin-driven clock net named <port>$TRELLIS_IO_IN and assumed every clock has an fmax entry, so its own real-nextpnr control failed (takibi-hardware #46 slice 2, B-0066) | test | #1628 |
| D2688 | 2026-12-18 | tooling | soc_i9's MAX_LC had no HARTS=2 FB=1 case, so the measured 16881 LUT build would fail its 16000 budget (takibi-hardware #60, B-0067) | test | - |
| D2689 | 2026-12-18 | tooling | fmax-seed ran nextpnr with no time bound, so a non-converging route hung make fmax-seeds for hours (takibi-hardware #59, B-0068) | test | #1839 |
| D2690 | 2026-12-18 | tooling | pnr_seeds.sh, the build's seed search, kept its own unbounded nextpnr call after #59 bounded only fmax_seed.sh (takibi-hardware #63, B-0069) | test | #1839 |
| D2695 | 2026-12-18 | tooling | land.sh prechecked langcheck, test and linuxcheck and then ran all three again inside the clean allcheck, about 6-8 min of repeated work per land | test | #1852 |
| D2696 | 2026-12-18 | tooling | the vCPU ticket queue ordered by run origin only, so an earlier worker run's waiting ticket sorted ahead of a land's lanes and held them back | test | #1852 |
| D2697 | 2026-12-18 | tooling | a worker process could hold the suite lease through a land: a repro held it 2.4 h and the land timed out after 2700 s | test | #1852 |
| D2698 | 2026-12-18 | tooling | a re-land of the same commit overwrote allcheck-<sha>.log, so the issue's 76 min land spanned a red and a green run | test | #1852,#1857 |
| D2699 | 2026-12-18 | tooling | a yield-by-nice design (worker make reniced to 9, NICE_HEAVY to 19, ionice idle while a land runs) made wall-clock-bounded gates fail: langcheck members missed their 10 s bound and compiler-fuzz its 60 s campaign during a land, and the reniced slowcheck failed its own control | test | #1852 |
| D2700 | 2026-12-18 | test | kernelcheck-ddb-qemu bounded its armed peer-exit wait, which spans init.sh and the busy pair (about 50 s of host time when idle), by one 3840-tick window. TCG ticks follow host time, so on a loaded host that wait ended QUIET while the boot was still advancing | test | #1855 |
| D2701 | 2026-12-18 | compiler | init flow treated a slice leaf of a local or struct field like a borrow uninit slice parameter: its elements were tracked as a view, so an element store, counted loop, .len, zero_fill or out argument through a never-assigned descriptor was accepted without reading the descriptor | type system | #1786 |
| D2702 | 2026-12-18 | compiler | init flow loop head fed back owner invalidations but not selector invalidations, so a scratch or lease element fact survived a loop body that reassigned its selector | test | #1785 |
| D2703 | 2026-12-18 | compiler | the init flow no-wrap rule for a + b and k * a bounded every sum by the usize range, so a u8/u16/u32 sum that wraps was recorded as an exact linear term and a coverage proof accepted a read of an unwritten element | compiler lint | #1784 |
| D2704 | 2026-12-18 | tooling | the stale-kernel guard searched all of kernel/ including kernel/arch/riscv, which no lane kernel is built from, so a riscv-only edit refused every QEMU lane after a rebuild that correctly rebuilt nothing | build check | #1841 |
| D2705 | 2026-12-18 | kernel | since #1610 every address-space root is a two-page page_alloc_contiguous run, and the aligned scan always started at the lowest address, so process churn rescanned the low pages the boot head pop had filled: 355 visits per call and a 45.76 us IRQ-masked page-lock hold on RPi5 | test | #812,#1841 |
| D2706 | 2026-12-18 | tooling | the land queue ran scripts/checkpoint_rebase.py from whatever the checkout held; after a middle entry's rebase stopped, that was the entry's old base, whose helper had no --chain, so every later entry was dropped as blocked in the first real queue run | test | #1852 |
| D2707 | 2026-12-18 | test | the unseeded fdt-multibank boot reported its /proc security list only after the contention probes, whose thousands of all-core rendezvous print nothing; under land load a vCPU waiting for a host CPU stalled every core past the 10 s no-output window | build check | #1849 |
| D2708 | 2026-12-18 | compiler | the definite-initialization checker looked a callee's borrow uninit and ensures contract up by bare name, where the last overload of that name won, unless the program tracked projected owners | test | #1787 |
| D2709 | 2026-12-18 | tooling | check_timing_controls_hogged.py classified a control as timing-sensitive only by the shell sleep N, a few clock calls and timeout=, so Python time.sleep(), *_ns clocks, shell timeout N, read -t N and numeric .wait(N)/.join(N) went unmatched and six controls, among them slowcheck_lease_wait.py, had no beside-a-hog row | build check | #1796 |
| D2711 | 2026-12-18 | tooling | defect_rebase remapped only the rebased branch's own cited commits; a queue entry stacked on an earlier entry kept that entry's pre-rebase hashes (D2706 and D2707 of the third queue run), so langcheck failed and the entry was blamed as culprit | test | #1852 |
| D2712 | 2026-12-18 | tooling | check_pinned_downloads.py counted a curl or wget as a fetch only when an option followed the command word, and the Makefile recipe rule looked for curl only, so a URL-first or variable-first fetch and a wget recipe passed unexamined | build check | #1795 |
| D2713 | 2026-12-18 | tooling | kernelcheck-dma-qemu built kernel/build/user/ext2-fixtures.img in its recipe after the lane cache had keyed kernel/build/user/, so every land that rebuilt the shell image moved the key during the run and recorded 0 QEMU verdicts | build check | #1861 |
| D2714 | 2026-12-18 | tooling | run_qemu_lanes_under_load.sh grepped only ^FAIL kernel from a failing lane log, so the failing step FAIL lines were dropped and a repro could not name the failing step without a rerun | test | #1862 |
| D2715 | 2026-12-18 | worker-slip | the new #1862 control cleared TAKIBI_RESOURCE_LEASE_HELD only with a per-call env -u and not the land variables at top level, which check_land_env_isolation.py requires | build check | #1862 |
| D2716 | 2026-12-18 | kernel | the ext2 image recipe copied an empty regular file to /dev/null, so shell redirections to /dev/null wrote into ext2 on every image (test, fixtures and production) | build check | #1846 |
| D2717 | 2026-12-18 | worker-slip | the first dev-null fixture called stat, dd and wc by bare name, but the image links only some busybox applets into /bin | test | #1846 |
| D2718 | 2026-12-18 | worker-slip | the /dev/null image check was first named check_* although it spawns mke2fs and debugfs | build check | #1846 |
| D2719 | 2026-12-18 | tooling | land.sh kept every attempt's failed lane captures in one .git/takibi-land/<sha>/ directory, so a re-land of the same commit merged its captures into the earlier attempt's after #1857 split the logs per attempt | test | #1865 |
| D2720 | 2026-12-18 | compiler | the end-of-function owned_by check reported every unchecked index as internal, also when a type error had abandoned the statement holding it, so an undefined callee produced a spurious internal error | test | #1868 |
| D2721 | 2026-12-19 | compiler | riscv32 had no DMA cache contract, so DMA_CACHE_LINE and the DMA builtins were undefined there; Target_info.configure listed only ARM and x86 triples | test | #1867 |
| D2722 | 2026-12-19 | worker-slip | the #1867 worker added QEMU negative controls assuming zicbom=false or a clear menvcfg makes the CBOs trap; QEMU 8.2.2 executes them anyway | test | #1867 |
| D2723 | 2026-12-19 | test | riscv32-kernel-qemu-controls ring and timer controls failed twice under host load (load average 16) and passed on rerun; suspected fixed guest-time ring wait | none | #1870 |
| D2724 | 2026-12-19 | worker-slip | the #1867 QEMU probe first called dma_prepare_rx/dma_finish_rx directly in kernel/tests, which the kernel-wide legacy RX ban (#596) refuses | build check | #1867 |
| D2725 | 2026-12-19 | kernel | tcp_route_received_segment refused every segment without ACK before walking connections, so a bare in-sequence RST (RFC 793 <SEQ=SEG.ACK><CTL=RST>) was dropped whenever another process held RX, while the owner receive path accepted it; the read then waited 30 s and returned EAGAIN | test | #1793 |
| D2726 | 2026-12-19 | kernel | accept and accept4 ignored their addr and addrlen arguments, so on success neither the peer sockaddr_in nor *addrlen was written although the connection recorded the peer address and port | test | #1794 |
| D2727 | 2026-12-19 | worker-slip | the #1794 EL0 fixture first added raw pointer casts to user_payload.tkb beyond its trusted-modules row | build check | #1794 |
| D2728 | 2026-12-19 | tooling | space_delta.py named the two kernel-production.elf file targets beside the locked kernelbuild-* wrappers in one parallel make, so the top-level make built shared kernel/build objects outside the build lock while a locked sub-make wrote the same files; lld linked affinity.elf from an affinity_probe.o the other process had just truncated | test | #1872 |
| D2729 | 2026-12-19 | compiler | monomorphize raised "cannot infer type parameter" (and its generic value counterpart) with Lexing.dummy_pos, so the error printed File "", line 0 and named no call site | test | #1860,#1873 |
| D2730 | 2026-12-19 | worker-slip | the #1860 use-closure control first reported PASS through a literal count (planted=3) instead of a count of refused plantings | build check | #1860 |
| D2731 | 2026-12-19 | test | riscv32-kernel-qemu ran four harts under multi-threaded TCG with guest time following the host clock, so the ring 100 ms wait and the timers 100-tick wait were wall-clock bounds a loaded host could starve (and under load QEMU sometimes lost a Sstc timer interrupt, hanging to the 10 s timeout) | none | #1870 |
| D2736 | 2026-12-19 | compiler | generic_variant erased_key keyed every function-pointer type argument as "fn", so Maybe(fn(u8) -> u64) and Maybe(fn(u64) -> u8) shared one VariantDef and a call through a match binder used the signature of whichever instance was seen first | compiler lint | #1781,#1878 |
| D2738 | 2026-12-19 | compiler | generic_variant erased_key and monomorphize mangle_arg wrote source names unescaped beside _-separated constructor words, so a name holding _ could meet a constructor key (a struct ptr_u8 and *u8; tuples (a_b, c) and (a, b_c); nested instances with several arguments) and two instantiations shared one definition | compiler lint | #1878 |
| D2739 | 2026-12-19 | worker-slip | the #1854 buildcheck pass cache first called ldd without a scripts/ci_executables.tsv row | build check | #1854 |
| D2740 | 2026-12-19 | test | riscv32 boot tests waited for a trap-set flag by enabling sstatus.SIE, testing the flag, then running wfi; a timer taken between the test and the wfi left the hart asleep with its timer disarmed, so the run hung (reproduced with thread=single as well as MTTCG; D2731 had blamed QEMU) | test | #1875,#1870 |
| D2741 | 2026-12-19 | worker-slip | a load-generator experiment started its busy loops before taking the QEMU vCPU lease, so they ran while a land allcheck held the lease | none | #1875 |
| D2742 | 2026-12-19 | compiler | the match-arm literal range check and the match-as-enum case check reused the for-loop bound table, whose hi is exclusive, but its i32 and isize rows stop at 2147483647, so the largest i32 was refused as an arm literal or enum case value | test | #1782 |
| D2745 | 2026-12-19 | worker-slip | the #1860 stage 2 slice 2 commit staged with git add -A and tracked 7610 generated linux_user *_exe.o.facts files; the land rebuilt them, the tree went dirty and a queued bisect aborted | build check | #1860 |
| D2746 | 2026-12-19 | tooling | land_queue.py checked out each bisect probe without --force and its final restore ignored a failed checkout, so a red allcheck whose build rewrote tracked files (a branch had committed generated .o.facts) aborted the bisect via SystemExit and left local main on the unpushed stack with a dirty tree | test | #1885 |
| D2747 | 2026-12-19 | tooling | the wall_clock_hold lint only flagged a while loop whose condition reads the wall clock, so the same wait written as `if (counter_read() - start >= d) { return/break }` in the loop body went undeclared at six sites, among them the arm64 secondary first-tick wait that bounds a cross-vCPU wait by one host second under MTTCG | compiler lint | #1877 |
| D2750 | 2026-12-19 | test | buildcheck_riscv32_asm_invariants.py took call targets from llvm-objdump-20 labels, which sign-extend a negative auipc immediate on rv32 and name every backward far call <stack_top+...>, so the trap-entry reach to an sstatus writer (#1676 rule 3) missed those edges | build check | #1881,#1676 |
| D2751 | 2026-12-19 | worker-slip | the new gdb hart dump turned scheduler-locking on without takibi-park-threads or a waiver comment | build check | #1880 |
| D2752 | 2026-12-19 | kernel | the ext2 write path logged `resource exhausted: ext2 blocks` for every 1 KiB chunk that hit ENOSPC, including the chunk that ended a short write, so a write that stored a prefix logged and the caller's retry logged again; the number of lines followed where the disk filled relative to the caller's buffer, and the linux_file view failed intermittently (race-window lanes, queue lands) | test | #1853 |
| D2753 | 2026-12-19 | test | the #1853 ext2-enospc-log-once fixture fed dd from a pipe, so its single 8 KiB read could return 4 KiB; when the pipe-paced fill left four free blocks the write fit, dd exited 0 and no ENOSPC line was logged, failing the fixtures and linux_file views in the armed race-window kernels of a queue land | test | #1853 |
| D2754 | 2026-12-19 | tooling | the slowcheck recipe ran its worker land.lock wait before lane_timing.sh begin, so the wait fell outside its receipt and the worker lane summary could not charge it | build check | #1879 |
| D2755 | 2026-12-19 | test | the resource-lease fixture symlinked lane_timing.sh to the same recorder that marks work started, so a receipt stamp taken before the land wait read as work during a land | test | #1879 |
| D2758 | 2026-12-19 | tooling | the modelcheck recipe ran its worker land.lock wait before lane_timing.sh begin, the same order #1879 fixed in slowcheck, so the wait fell outside its receipt | build check | #1891 |
| D2759 | 2026-12-19 | compiler | the LLVM 20 OCaml bindings build array results with caml_alloc_tuple_uninit(n), which calls caml_alloc_small(0, 0) for an empty result (param_types of a zero-parameter function type, params, an empty struct); the zero-size minor block corrupts the OCaml 5 heap and the compiler segfaulted in a later GC stack scan, only when heap timing lined up | build check | #1887,#1780 |
| D2760 | 2026-12-19 | compiler | the bare-mask walk (#809) modelled a loop as the join of its entry and the end of its body: break and continue had no case, and a while condition was walked once before the loop, so a masked break or continue and a condition reached after a masking body were accepted and summarized as unmasked | compiler lint | #1780 |
| D2761 | 2026-12-19 | worker-slip | the #1780 regression uses msr_daifset_irq, which has no riscv32 lowering, and was not pinned in scripts/riscv32_fixture_failures.tsv, so the riscv32 fixture rerun failed it | none | #1780 |
| D2762 | 2026-12-19 | compiler | the init-flow pass (#975/#978) gave the state after a while loop the negated loop condition as a path fact even when a break leaves the loop with the condition true, so a read the break path leaves uninitialized was accepted (an element proved only by the false condition) | test | #1888 |
| D2763 | 2026-12-19 | compiler | the ownership pass walked a loop body from the entry taints only (the carried-handle rewalk too), so a loan created late in one iteration was absent at the loop head of the next; a slice used after its authority was released in the next iteration, and an authority rebound while that slice depended on it, were accepted although the unrolled program is rejected | test | #1889 |
| D2765 | 2026-12-19 | compiler | a for loop whose constant hi is one past its counter base largest value (for i: i8 in 120..<128, u8 ..<256, u32 ..<4294967296) compared the counter with the constant wrapped to the counter width and ran zero times; the i32/isize bound-table rows stopped one short so i32 could not even express it | test | #1884 |
| D2766 | 2026-12-19 | worker-slip | the #1884 regression named an isize loop ending at 2147483648, which #1558 refuses as an isize literal on a 32-bit target, so the riscv32-fixtures rerun failed the case | none | #1884 |
| D2767 | 2026-12-19 | tooling | kernel_elf_refuse_stale searched every kernel/platform tree, so an rpi5-only source edit made the QEMU kernel look stale and refused kernelcheck-qemu-main straight after make kernelbuild-check | build check | #1827 |
| D2768 | 2026-12-19 | tooling | scripts/checkpoint_rebase.py let git commit cleanup strip a commit subject starting with '#' when it continued a conflicted rebase, leaving a commit whose message held only the trailers | none | #1827,#1896 |
| D2769 | 2026-12-19 | worker-slip | after the rebase, fan.tkb named counter_frequency outside its use closure (#1860), and the first fix spelled the use as kernel/arch/arm64 instead of kernel/arch/@ (#1561) | build check | #1827 |
| D2770 | 2026-12-19 | worker-slip | the #1892 harness and its planted control named kernel/arch/riscv/kernel/frame_pointer.tkb directly instead of through kernel/arch/@ | build check | #1892 |
| D2771 | 2026-12-19 | worker-slip | the #1892 hook riscv_trap_breakpoint_frame took frame_sp: usize without being declared a frame-address seam | build check | #1892 |
| D2772 | 2026-12-19 | worker-slip | the #1894 harness wrote its sstatus masks as const initializers with |, which const expressions do not accept | compiler lint | #1894 |
| D2773 | 2026-12-19 | worker-slip | the #1894 planted sstatus control called frame_ref.tkb private frame_word from a copied frame_resume.tkb | compiler lint | #1894 |
| D2774 | 2026-12-19 | test | the #1881 wait-helper image check treated every register-source csrs sstatus as a possible SIE set, so the #1894 breakpoint probe setting sstatus.SUM from lui t0 made traps_check fail once the branches met on rebase | build check | #1894,#1881 |
| D2775 | 2026-12-19 | kernel | getpeername answered only fd 0 (the terminal) with a fixed zero AF_INET sockaddr_in and returned EFAULT for every other descriptor, so a connected socket never got its peer and non-sockets or listeners never got ENOTSOCK or ENOTCONN | test | #1864 |
| D2776 | 2026-12-19 | worker-slip | the #1864 EL0 getpeername probe cast its slice to a raw pointer, one cast over user_payload.tkb's trusted-modules row | build check | #1864 |
| D2777 | 2026-12-19 | tooling | the production QEMU boot recipe wrapped its runner in a 120s timeout and the runner took its vCPU lease inside it, so a lane queued behind other guests was killed with exit 124 before its guest started | build check | #1899,#1864 |
| D2778 | 2026-12-19 | kernel | setsockopt never resolved its descriptor, so an unused fd or a non-socket got 0 or EFAULT instead of EBADF or ENOTSOCK | test | #1893 |
| D2779 | 2026-12-19 | kernel | the setsockopt arm read optname (x2) as optval and optval (x3) as optlen, so a valid call with a nonzero optval pointer was EFAULT | test | #1893 |
| D2780 | 2026-12-19 | worker-slip | two failing-first QEMU runs were invalidated because the worker edited sources while the build ran, tripping the kernel and ext2 reproducibility checks | build check | #1893 |
| D2781 | 2026-12-19 | kernel | accept, accept4, bind and listen answered EINVAL for an unused or non-socket fd instead of Linux sockfd_lookup EBADF and ENOTSOCK | test | #1897 |
| D2782 | 2026-12-19 | test | the new EL0 probes incremented the exact bind/listen evidence counters, so the connected-socket fixture line disappeared from the linux_socket view | build check | #1897 |
| D2783 | 2026-12-19 | worker-slip | the #1897 ledger rows were committed without regenerating docs/DEFECTS.md, so slowcheck relayout-fragility found check_defect_ledger red | build check | #1897 |
| D2793 | 2026-12-19 | kernel | shutdown answered EINVAL for an unused fd, a non-socket and an unconnected socket instead of Linux EBADF, ENOTSOCK and ENOTCONN | test | #1902 |
| D2794 | 2026-12-19 | kernel | sendto on a non-socket fd (a pipe or the terminal) performed a write instead of Linux sockfd_lookup ENOTSOCK | test | #1903 |
| D2795 | 2026-12-19 | tooling | land_queue.py rebased every entry with the rebase helpers of main, even an entry already on the stack top, so an old defect_rebase relog rewrote a branch that carried its fix and restored the ledger copies it removed (#1895 land) | build check | #1909 |
| D2797 | 2026-12-19 | tooling | a runner killed by an outer timeout while still queued for its vCPU lease left no lease-wait record, so land.sh reported the red as a plain allcheck failure and the land queue bisect dropped an innocent branch (#1864 in queue 21) | build check | #1907 |
| D2798 | 2026-12-19 | tooling | checkpoint_rebase continued a conflicted rebase with the default core.commentChar, so the commit cleanup stripped a subject starting with # (the #1827 gate fixes commit kept only its trailers) | test | #1896 |
| D2799 | 2026-12-19 | tooling | defect_rebase.relog counted an earlier stack entry's rows as the branch's own when the branch was cut from an older base, and renumbered them after upstream's copies, leaving twelve duplicate rows on main | build check | #1895 |
| D2800 | 2026-12-19 | tooling | defect_rebase.relog rebuilt the table from upstream's rows plus the branch's added and edited ones, so a row the branch removed came back after a rebase (the #1895 duplicate removals were undone) | build check | #1895 |
| D2801 | 2026-12-19 | tooling | checkpoint_rebase.py --stack exited 4 at a conflict outside its resolvable files with no way to resume, so after a hand fix the post-rebase steps (ledger relog, defect renumbering, checkpoint re-record) and the rest of the stack had to be redriven by a one-off script (#1890 rebase) | build check | #1900 |
| D2802 | 2026-12-19 | tooling | run_kernel_shell_qemu.sh stamped QEMU_LAUNCH_NS before its own resource_lease_vcpu_acquire, so make kernelsh-qemu reported the vCPU queue wait as UART-connect and boot-phase time (#1906) | build check | #1906 |
| D2803 | 2026-12-19 | tooling | the #1906 Python-runner scan in check_lane_timing_waits walked kernel/ with rglob, which check_source_scan_cache refuses because it reads kernel/build (#1686) | build check | #1906 |
| D2804 | 2026-12-19 | docs | two distinct defects cited the same audit row and three duplicate rows named another duplicate instead of the first row; the ledger check validated only the shape of the audit and duplicate_of cells | build check | #1905 |
| D2805 | 2026-12-19 | kernel | exec's generic close-on-exec pass dropped a connected socket's last reference without the TCP release, so the connection leaked and no FIN was sent; the generic fd close accepted a connection's last reference at all | test | #1901,#1911 |
| D2806 | 2026-12-19 | kernel | socket() accepted and ignored SOCK_NONBLOCK and any other high type bit, and ignored SOCK_CLOEXEC | test | #1910 |
| D2807 | 2026-12-19 | tooling | a new kernel/arch/arm64 file named like test machinery (refactor 2's el1_resume_probe.tkb, used by process.tkb in every image) had no trust_class row, so allcheck-prebuild's name rule failed the #1841 slice 6 land and dropped it as culprit | build check | #1841,#1869 |
| D2808 | 2026-12-19 | tooling | the riscv32 stub-runner rule matched a stub's bare basename anywhere, so the Makefile's arm64 files of the same names were refused as riscv stub links | test | #1841,#1912 |
| D2809 | 2026-12-19 | worker-slip | the #1723 regression test first copied taskset into the fixture image and ran it out of ext2 blocks (not landed) | test | #1723 |
| D2810 | 2026-12-19 | worker-slip | a load repro's busy loops escaped the guard's process-group kill because timeout puts its child in a new process group, loading a land for about a minute | none | #1849 |
| D2811 | 2026-12-19 | worker-slip | the #1849 slice 2 controls first anchored on indentation and scanned sources without the cache | build check | #1849 |
| D2812 | 2026-12-19 | worker-slip | the #1853 fixture changed the fixtures view and its position without updating the expected views | test | #1853 |
| D2813 | 2026-12-19 | worker-slip | the #1870 load generators left about 90 orphan busy loops because killing the timeout wrapper left its child running | none | #1870 |
| D2814 | 2026-12-19 | tooling | a queued land restored ledger rows a branch had removed because the queue rebased with main's old relog | build check | #1900,#1909 |
| D2815 | 2026-12-19 | tooling | a relog copy marked duplicate_of passed the ledger check because duplicate rows were exempt from the twin check | build check | #1900,#1905 |
| D2816 | 2026-12-19 | worker-slip | the #1901 exec probe first had wrong argv offsets, an extra cast and a wrong pid sequence | test | #1901 |
| D2817 | 2026-12-19 | docs | three audit references named audit files that do not exist and one named the wrong row, and the #1841 slice 6 ledger rows and planted control sat on a ledger branch that was never queued; references are written by hand from private audits | none | #1912 |
| D2818 | 2026-12-20 | kernel | the fcntl gate admitted F_SETFD only on plain and connected descriptors, so a listening or unconnected socket got EBADF where Linux edits FD_CLOEXEC | test | #1913 |
| D2819 | 2026-12-20 | kernel | shutdown implemented only fd 1 with SHUT_WR and answered EINVAL for every other connected case and for a listener, and a read on a connection released by shutdown was EBADF instead of EOF | test | #1908 |
| D2820 | 2026-12-20 | tooling | the riscv32 arch compile in buildcheck_riscv32_compile passed no --features, so any riscv root using an atomic stopped at codegen (needs +a) | build check | #1601 |
| D2821 | 2026-12-20 | docs | the arm64 atomic_u64 header said a 32-bit arch supplies the same operations over two words, including a general store that D35-1 and LogRingHead.tla do not cover and that can tear | build check | #1601,#1921 |
| D2822 | 2026-12-20 | test | the RPi5 shell smoke took one ps right after an HTTP response and required exactly one httpd, but BusyBox httpd -f forks a per-connection worker that exits and is reaped only after the client already has the response, so the snapshot can list it | test | #1920,#1827 |
| D2823 | 2026-12-20 | compiler | Monomorphize rewrote every expression use of a function's implicit value-generic parameter name to the instance constant without looking at bindings, so a let, for counter or ordinary parameter named like it read as the constant (let N = a + 2; return N returned 8 for B(8)) | type system | #1783 |
| D2824 | 2026-12-20 | tooling | the first riscv-formal runner (takibi-hardware formal/rv32/run.sh) took sby's exit status as the verdict, but genchecks.py writes "expect pass,fail" into every .sby, so a failed proof exited 0 and printed PASS (takibi-hardware B-0070) | test | #1690 |
| D2825 | 2026-12-20 | kernel | the RPi5 fan tach read GPIO29 as RP1 RIO bank 0 bit 29 with its pad at 0x78, but RP1 bank 0 holds GPIO0-27 and GPIO29 is bank 1 bit 1, so the count stayed 0 rpm; the hand-written offset table in check_register_offsets.py copied the same wrong values | build check | #1827 |
| D2826 | 2026-12-20 | test | buildcheck_riscv32_compile no_store_failures required the core set to report an undefined atomic_u64_store caller, but the #1841 split had moved every store to AtomicU64Cell, so the rebased check went red | build check | #1841,#1601 |
| D2827 | 2026-12-20 | kernel | the pseudo-NMI root kernel_world_stop_serve computed the stopped pid through process_pool_lock, and via mutex_irq_save and irqsoff_open could reach an AtomicU64Cell store, although the nmi effect is meant to exclude locks | build check | #1841,#1929 |
| D2828 | 2026-12-20 | test | the QEMU shell smoke judged httpd reaping from one ps and required exactly one httpd, safe only because that ps ran long after its HTTP check; a per-connection BusyBox httpd -f worker that had not yet exited would have failed it as a zombie | test | #1926,#1920 |
| D2829 | 2026-12-20 | test | the new helper module scripts/httpd_listener_poll.py was imported by the QEMU shell smoke without regenerating scripts/lane_inputs.json, so kernelcheck-qemu-main's cache key omitted it | build check | #1926 |
| D2830 | 2026-12-20 | tooling | hardware_publish.sh compared each clock's median fmax against the base table regardless of the OSS CAD Suite and nextpnr arguments that produced either figure, so a suite or flag change could read as an RTL regression or improvement | test | #1932,#1692 |
| D2831 | 2026-12-20 | tooling | a worker ran its branch's own scripts/checkpoint_rebase.py, which predated #1900, so its --stack conflict stop recorded no state; --continue then ran upstream's copy from the mid-rebase tree and answered nothing to resume | test | #1922 |
| D2832 | 2026-12-20 | kernel | syscall_poll_fd_ready asked only whether a connected fd had buffered data or a FIN; after #1908 released the connection on SHUT_WR/SHUT_RDWR the pin was stale, so ppoll reported 0 where Linux tcp_poll reports POLLIN|POLLOUT|POLLHUP | test | #1923,#1908 |
| D2833 | 2026-12-20 | worker-slip | the worker edited kernel sources while its own red kernelcheck-qemu-main ran, so buildcheck-user-write-result read tcp.tkb before and syscall.tkb after the edit and failed with an undefined function, voiding the red run | none | #1923 |
| D2834 | 2026-12-20 | tooling | the Makefile defined a variable KERNEL_RPI5_SHELL_ELF (the test kernel-shell.elf path) with the same name as run_kernel_shell_rpi5.sh's override; GNU make re-exports an environment variable with the Makefile's value, so the make kernelsh-rpi5 sub-make that run_kernel_load.py starts handed the test kernel to the runner, and perf-weekly and hwcheck-load-rpi5 booted it | build check | #1799 |
| D2835 | 2026-12-20 | compiler | a shift amount that was not a compile-time constant was never checked against the operand width, so a count at or past it reached LLVM as poison and riscv32 hardware took it modulo 32 | type system | #1927,#1751 |
| D2836 | 2026-12-20 | kernel | the usize hex printers (uart_put_hex_digits, ddb_put_hex) shifted by a fixed 60 and procfs_put_hex by up to 60, which wraps modulo 32 on a 32-bit usize and prints the low word twice | type system | #1927,#1844 |
| D2837 | 2026-12-20 | kernel | siphash_rotl took any u64 count, so a rotation by 0 would also shift by 64; every caller passes a constant in 13..32, so it was unreachable | type system | #1927 |
| D2838 | 2026-12-20 | compiler | check_const_shadowing ended in a wildcard, so a let-match or tuple binder could shadow a const while name-based folding proved a range from the const's value and the machine used the local | type system | #1930,#1713 |
| D2839 | 2026-12-20 | tooling | scripts/resource_lease.sh printed "[lease] waiting" before a board or suite wait but never "[lease] got" after it, and lease_wait.lease_pending() reads a wait as pending until a later got line, so after any board-lease wait every Session.wait_for deadline in the load and churn drivers restarted forever (shell readiness arrived at 190 s of 120 s, a 30 s probe never timed out) | test | #1944 |
| D2840 | 2026-12-20 | kernel | syscall_poll_fd_ready hand-wrote a connected fd's readiness as buffered data or FIN gives POLLIN, apart from the answers read and write act on, so it never reported tcp_poll's POLLOUT, POLLHUP on a reset or POLLERR for a pending reset, and a socket neither connected nor listening was POLLNVAL where Linux reports POLLOUT|POLLHUP | type system | #1938,#1939,#1945 |
| D2841 | 2026-12-20 | kernel | read answered EBADF for a pinned connection record no longer open while ppoll called the same record released (POLLIN|POLLOUT|POLLHUP) and write EPIPE: three call sites classified one record separately | type system | #1939 |
| D2842 | 2026-12-20 | test | kernelcheck-qemu-main's smp_bringup view saw core2 idle but no ticks once under host load; the rerun passed (cause not confirmed, the symptom of closed #851 on another core) | none | #1946,#851 |
| D2843 | 2026-12-20 | kernel | ppoll with a NULL timeout whose only descriptors were sockets returned 0 at once with nothing ready instead of sleeping, since syscall_ppoll_dispatch had a wait only for one pipe and the terminal; the always-POLLIN listener of #1938 decision C hid it | test | #1945 |
| D2844 | 2026-12-20 | kernel | ppoll waited on the network only when untimed and only for a listener: a timed ppoll on a listener drove no handshake (slept its whole timeout and reported 0), and an untimed ppoll asking POLLIN of a connected socket with no data returned 0 at once; the wait was a per-case branch added for the one case #1945 needed | test | #1951,#1952 |
| D2845 | 2026-12-20 | tooling | run_kernel_load.py computed the RPi5 fixture digest only when a Linux transcript was supplied, and the match was defined over the whole embedded ext2, whose SHA-256 changes with every build, so no weekly RPi5 record could match the once-stored Linux reference | build check | #1955,#1158 |
| D2846 | 2026-12-20 | worker-slip | the new fixture identity ran debugfs on every load run without stdin closed; on the non-ext2 bytes check_run_kernel_load_controls plants, debugfs waited on stdin and the fast-gate member exceeded its 10 s bound | build check | #1955 |
| D2847 | 2026-12-20 | kernel | ddb_put_hex and uart_put_hex_digits started at a fixed shift of 60, which on a 32-bit usize wraps modulo 32, so riscv32 printed each word twice (0x0000000500000005) | test | #1844 |
| D2848 | 2026-12-20 | worker-slip | the new arm64 console.tkb (one use line, no functions) was committed without its KERNEL_UNUSED_NO_FUNCTIONS entry, so the kernel builds of that commit failed kernel-unused-coverage | build check | #1934 |
| D2849 | 2026-12-20 | worker-slip | the ns16550 register block gained IER and IIR and THR was renamed without updating the sourced offset table | build check | #1934 |
| D2850 | 2026-12-20 | worker-slip | log.tkb now reaches pl011.tkb through console.tkb, so the pinned pl011/log use cycle became a three-file cycle and the use-closure inventory was stale | build check | #1934 |
| D2851 | 2026-12-20 | kernel | the ns16550 TX paths (uart_tx_fifo_full, debug putc, drain, tx_busy) read LSR, which clears BI, so a TX spin between a serial BREAK and the interrupt service consumed the BREAK and the service delivered its zero byte instead of entering DDB | build check | #1940 |
| D2852 | 2026-12-20 | worker-slip | console_test.tkb reassigned a local declared with let, committed before the riscv32 bare build ran | type system | #1942 |
| D2853 | 2026-12-20 | worker-slip | boot_soc in run_riscv32_bare_qemutest.py gained the #1942 console-line prefix for every caller, but run_riscv32_kernel_qemutest.py also calls it, so riscv32-kernel-soc-controls expected a line the kernel never prints | none | #1942 |
| D2854 | 2026-12-20 | worker-slip | check_ns16550_lsr_reads controls planted by replacing exact source text, so a relayout of the tree would break them | build check | #1940 |
| D2855 | 2026-12-20 | tooling | kernel_elf_freshness.sh searched kernel/tests/riscv32_* for arm64 kernel sources, so a riscv32 bare test edit refused kernelcheck-qemu-main and kernelcheck-rpi5 even after kernelbuild-check | build check | #1942 |
| D2856 | 2026-12-20 | kernel | rt_sigprocmask, rt_sigsuspend, rt_sigtimedwait and sigaction read a u64 sigset and narrowed it with `as usize`, and the masks were usize, so on a 32-bit usize signals 33..64 were silently dropped and their bits shifted out of range | type system | #1931,#1927 |
| D2857 | 2026-12-20 | kernel | prlimit64 copied sizeof(usize)*2 bytes of the 16-byte rlimit64 pair and held the values in usize, so on RV32 it read 8 bytes then loaded 16 and reported RLIM64_INFINITY as 2^32-1 | type system | #1931 |
| D2858 | 2026-12-20 | test | kernelcheck-oops-qemu child_exec waited for a whole boot under a fixed 90 s wall-clock deadline; under host load 37 the guest ran about 8x slower and was still writing to the UART 0.25 s before the deadline, so a progressing guest was failed as if stopped | test | #1956 |
| D2859 | 2026-12-20 | tooling | land.sh copied a red allcheck lane captures to .git/takibi-land/<commit>-<n>/ but said so only on stderr, so a reader of the allcheck log took the oops capture for deleted with the clean tree | test | #1956 |
| D2860 | 2026-12-20 | worker-slip | new riscv PLIC enable code indexed a [u32; 2] by source / 32, which the compiler cannot bound, leaving 8 trap sites | test | #1844 |
| D2861 | 2026-12-20 | worker-slip | the first PLIC control skipped the source silence before complete and expected a re-claim, but QEMU 8.2 PLIC latches pending on a rising edge and does not re-pend an asserted line at complete | test | #1844 |
| D2862 | 2026-12-20 | kernel | closing (or shutting down with SHUT_RD) a listener left the connections on its accept queue, half-open and established, in the TCP pool until the next process reconfigure, and sent the queued peers no RST; listener teardown had no path from the fd object to the connection pool, which belongs to the network layer | model check | #1953 |
| D2863 | 2026-12-20 | worker-slip | the first formal-rv32-smoke ran takibi-hardware formal/Makefile targets under make -j4, and each Verilog rule runs its own dune build in the same tree, so three dune builds aborted on the build lock | test | #1947 |
| D2864 | 2026-12-20 | tooling | validate_kernel_dmesg_timestamps.py took the boot milestone from a dict keeping the last record, so #1953's second listener-ready record moved the RPi5 boot measurement to the re-listen (25.2 s against a 25 s bound; 20.9 s measured correctly) | build check | #1964,#1953 |
| D2865 | 2026-12-20 | worker-slip | the first #1949 guard refused kernels that lanes copy and patch under _build (patch_reverted_control.py) because only Makefile recipes recorded .inputs, so land queue 47 failed race-window 603/830 and probe-ticks | build check | #1949 |
| D2866 | 2026-12-20 | tooling | kernel_elf_freshness.sh pruned every kernel/platform/<other> tree (#1827), but the QEMU kernel imports kernel/platform/rpi5 files (usb_xhci_rings.tkb and others), so an edit to one left a stale QEMU kernel accepted | build check | #1949,#1827,#1841 |
| D2867 | 2026-12-20 | kernel | an abandoned accept handshake (#876) went back to Listen and took any peer's SYN, so while the backlog was full the next SYN replaced it and the first peer, which counted itself connected, was lost; the abandoned state was remembered only for a late ACK, not as a held queue entry | model check | #1961 |
| D2868 | 2026-12-20 | test | the backlog overflow probe judged only that the second client got no SYN-ACK, which also holds when the guest never examined that SYN while the backlog was full | test | #1962 |
| D2869 | 2026-12-20 | test | the churn/load shell-readiness wait (90 s qemu, 120 s rpi5) and the DMA fixture capture (30 s) bounded a whole boot by a fixed wall-clock deadline, so under host load a guest still writing to the UART would be failed as stopped, the class D2858 hit in the oops lane | test | #1958 |
| D2870 | 2026-12-20 | test | the new check_uart_inactivity_controls.py scripted fake DMA lines beginning with "PASS dma:", which the log-expectation scan reads as a host expectation of a kernel line, and was not listed in docs/BUILD_CHECKS.md | test | #1958 |
| D2871 | 2026-12-21 | tooling | make treated a kernel object built before #1949 record_inputs as up to date (newer than its sources), so it never got a .inputs and the freshness guard refused every kernel linking it (caller_frame.o, entry.o and others, seen in #1958) | build check | #1963,#1949,#1958 |
| D2872 | 2026-12-21 | worker-slip | the #1963 include of mk/kernel_records.mk broke slowcheck_resource_lease.sh, whose fixture copies only the Makefile | build check | #1963 |
| D2873 | 2026-12-21 | kernel | ppoll waited only for one descriptor (the pipe and terminal waits name a single object, nfds == 1), and a set of several pipes or terminals with nothing ready fell through to an answer of 0 when untimed and slept to its deadline when timed | test | #1970,#1957 |
| D2874 | 2026-12-21 | test | the new two-pipe probes copied the pointer casts of the one-pipe probe into new buffers, putting pipe_probe.tkb five raw pointer casts over its trusted-module row | build check | #1970 |
| D2875 | 2026-12-21 | tooling | the shift-amount check (#1927) made fb.tkb's unrefined u32 nibble shift a type error, but fb.tkb is compiled only by the SoC simulator lanes riscv32-kernel-soc-fb and riscv32-bare-soc, which are in no langcheck or allcheck gate, so the check landed with main red for them | build check | #1972 |
| D2876 | 2026-12-21 | test | the invariant-qemu lane read a whole boot from QEMU stdout under a fixed 30 s wall-clock deadline, so under host load a guest still writing would be failed as stopped (the D2858/D2869 class) | build check | #1966,#1958 |
| D2877 | 2026-12-21 | tooling | the riscv32 lane roots (bare virt/soc/soc-fb, kernel virt/soc) and their drivers were compiled only by riscvcheck QEMU lanes, which run on some tiers, or by SoC simulator lanes in no gate, so a compiler or shared-source change could break them with every land gate green (same class as D2873) | build check | #1973 |
| D2878 | 2026-12-21 | worker-slip | the #1973 coverage step added a line to allcheck's recipe that check_ci_parts.py's exact recipe regex did not allow, and the new controls script printed PASS through the checker instead of calling pass_line.report_pass itself; slowcheck_model_job_budget.py runs that recipe in a compile-free fixture where the coverage step found no records | build check | #1973 |
| D2879 | 2026-12-21 | test | slowcheck_kernel_net_readiness.py wrapped its nested production-boot make in a 60 s wall-clock timeout, which also counted the time the make spent queued for vCPUs and land.lock before any guest ran | test | #1967 |
| D2880 | 2026-12-21 | tooling | a linux_user host test reached a kernel/arch/<arch> file through the Makefile LINUX_USER_EXTRA_SRCS list instead of a use, so the use-closure check asked for a use that check_arch_neutral_uses refuses, and #1959 pinned inventory rows to get past it | build check | #1971,#1959 |
| D2881 | 2026-12-21 | tooling | check_uart_wait_deadline.py saw only while loops, counted a read only when the call was a stream method or named for the UART, and took any reassignment of a compared deadline as a renewal, so a fixed whole-boot wait written as a for loop, through a reading helper, or recomputing a constant mark (deadline = start + 90) passed | build check | #1974,#1966 |
| D2882 | 2026-12-21 | kernel | ppoll read pollfd.fd as an unsigned word and sent a negative fd to the descriptor lookup, so it answered POLLNVAL and counted it where Linux skips it with revents 0 (do_pollfd fd < 0) | test | #1957 |
| D2883 | 2026-12-21 | kernel | ppoll bounded nfds by the kernel constant POLL_MAX exclusive, not by the soft RLIMIT_NOFILE as Linux does (nfds > rlimit is EINVAL), so nfds 1024 was refused and nfds above a lowered limit accepted | test | #1957 |
| D2884 | 2026-12-21 | kernel | ppoll never wrote the time left back to its timeout on EINTR, expiry or a ready rerun (Linux poll_select_finish, PT_TIMESPEC); only nanosleep had the EINTR write | test | #1957 |
| D2885 | 2026-12-21 | worker-slip | the first conformance build issued pselect6 and rt_sigpending, which the kernel does not dispatch; check_guest_syscalls_dispatched refused it and, once listed, the QEMU lane stopped at DDB on the unimplemented syscall | none | #1957 |
| D2886 | 2026-12-21 | worker-slip | the new check_poll_linux_xfail.py was wired into kernel-lib-check without its lane_inputs.json key entry or a report_pass verdict, and the probe grew raw casts past its trusted_modules row; langcheck refused all three | none | #1957 |
| D2887 | 2026-12-21 | worker-slip | the first #1976 change widened the coverage scope to linux_user but passed the check only kernel/build's depfiles, so a linuxcheck whose executables were up to date wrote no record and every linux_user source was reported uncompiled; ext2_host's recipe also discarded its depfile | build check | #1976 |
| D2888 | 2026-12-21 | worker-slip | the first #1975 cicheck recipe ran the coverage export in an if-block before the timing summaries, which check_await_summary_controls.py requires to precede the recipe's first `if [ $$status`; the controls failed on the uncommitted edit | none | #1975 |
| D2889 | 2026-12-21 | kernel | syscall_poll_fd_ready tested descriptor kinds in an if-chain ending in POLLNVAL, so the ZeroDevice and NullDevice kinds (#1846), which no test named, were reported not open instead of DEFAULT_POLLMASK | type system | #1762 |
| D2890 | 2026-12-21 | worker-slip | the #1762 probe added four raw-pointer casts to ppoll_probe.tkb past its trusted_modules.tsv row of 12 | build check | #1762 |
| D2891 | 2026-12-21 | tooling | lease_wait.lease_pending() read a wait as pending until a line starting "[lease] got ", so any wait ending without that exact line restarted every driver deadline for the rest of the run: a board wait before #1944, the land wait (it ends with "the land's allcheck finished") still, and the vCPU queue wait ("[lease] queued") was never counted as a wait at all | test | #1981 |
| D2892 | 2026-12-21 | kernel | read(2) dispatched through a chain of per-kind lookups ending in EBADF, so a directory descriptor, which no lookup named, answered EBADF where Linux's generic_read_dir answers EISDIR | type system | #1980 |
| D2893 | 2026-12-21 | kernel | openat(/dev/zero) refused O_WRONLY and O_RDWR with EACCES and a create-mode open fell to the ext2 lookup, where Linux opens the device in any mode and discards writes | test | #1978 |
| D2894 | 2026-12-21 | kernel | lseek dispatched through a chain of per-kind lookups ending in EBADF, so /dev/null and /dev/zero descriptors, which no lookup named, answered EBADF where Linux's null_lseek answers 0 for any offset and whence | type system | #1988 |
| D2895 | 2026-12-22 | test | in the console, log storm, pool walk and ext2 mutation boot probes a peer waited for core 0 on its own 16- or 32-tick window while core 0 still waited for the later peers one after another, up to a window each, so on a loaded host the first peer could give up while core 0 was correctly waiting and the probe failed with every core healthy | build check | #854 |
| D2896 | 2026-12-22 | kernel | newfstatat and openat asked only whether dirfd was an open directory, so an open non-directory took the closed descriptor's EBADF where Linux's path_init answers ENOTDIR | test | #1989 |
| D2897 | 2026-12-22 | kernel | openat and newfstatat looked a relative path up in procfs before reading dirfd, so the name proc resolved to /proc under any descriptor, closed ones included | test | #1989 |
| D2898 | 2026-12-22 | kernel | readlinkat dropped its dirfd argument in the dispatcher, so a relative path under a closed or non-directory descriptor answered ENOENT where Linux answers EBADF or ENOTDIR | build check | #1989 |
| D2899 | 2026-12-22 | test | the alloc-rollback lane ran GDB under TIMEOUT_SECS, its UART driver's 90 s budget for a silent guest, so a loaded host that booted slowly had GDB killed in its first continue; the runner dropped the exit status, and GDB's exit message (target is running) read as an attach race | build check | #1832 |
| D2900 | 2026-12-22 | test | the stack-overflow lane retried GDB up to 50 times on any failure, including its own expired 600 s bound, after which the detached guest already runs past the breakpoint | test | #1832 |
| D2901 | 2026-12-22 | test | the gdb-helpers lane opened its gdbstub on the fixed port 18941 outside the per-worktree port blocks and the port guard, so two worktrees running it at once could attach GDB to, and kill, each other's guest | build check | #1832,#2011 |
| D2910 | 2026-12-22 | tooling | every wait for a land shared the 2700 s lease limit, set for a board or suite hold, while a hardware.lock land held land.lock for 3374 s (and a full land up to 3482 s), so worker lanes that only had to wait ended red; 38 of the lock land's 56 minutes were one single-threaded simulator during which the host stood idle | test | #2006 |
| D2911 | 2026-12-22 | worker-slip | the new timing control slowcheck_land_quiet.sh was committed without its recorded run beside a CPU hog, so langcheck and the relayout member that reruns it went red | build check | #2006 |
| D2940 | 2026-12-22 | compiler | code generation loads the slice or pointer base of an indexed place after it evaluates the index, and after the assigned value, so h.p[0] = move_it(&h) stores into the slice that move_it installed | none | #2133 |
| D2941 | 2026-12-22 | worker-slip | the first red ash run of the walk-wake probe was started in the worker's own worktree and kernel sources were then edited while its build checks still ran, so buildcheck-process-current-phase failed on the half-edited tree and the run proved nothing | none | #1957 |
| D2942 | 2026-12-22 | worker-slip | the in-place ppoll first wrote its errno floor as a 64-bit literal and the pipe reader bit as 1 << 32, which do not fit the 32-bit usize the riscv32-ptr32 check types the kernel with | none | #1957 |
| D2943 | 2026-12-22 | tooling | the init-obligation cold-time budget had no headroom left on main (RPi5 4.98 s of 5.0 s), so the first kernel change adding array index and init sites (ppoll's poll table, 43 obligations, 0.11 s) failed kernelbuild | none | #1957,#1999 |
| D2944 | 2026-12-22 | kernel | ppoll never looked at its sigsetsize argument, so a mask of any claimed size was read as 8 bytes where Linux's set_user_sigmask answers EINVAL | test | #1957,#1225 |
| D2945 | 2026-12-22 | worker-slip | the sigsetsize row first took /bin/signal-boundary to 91 raw casts, over its trusted-module row of 86; langcheck refused it | build check | #1957 |
| D2950 | 2026-12-22 | tooling | qemu_shell_gdbserver.py opened its stub on TCP port 18698 by default, which is also the oops lane's serial port and is the same in every worktree, and printed the attach command even when QEMU had refused the port, so GDB could attach to another run's socket | build check | #2011 |
| D2951 | 2026-12-22 | test | the fdt-multibank lane chose its gdbstub port by binding port 0 and closing it before QEMU bound it, so another process could take the port in between and GDB could patch the wrong guest | build check | #2011 |
| D2952 | 2026-12-22 | tooling | buildcheck_riscv32_compile.py compared only the undefined function names and the first diagnostic of the riscv32 mm/process core, which does not compile yet, so an ordinary type error in any of its files, riscv arch files included, passed the check | build check | #1841 |
| D2953 | 2026-12-22 | tooling | a new riscv file that only the type-check-only core set compiles was committed without the exemption row buildcheck_kernel_source_coverage.py requires, so the land failed at the end of allcheck | test | #1841,#1973 |
| D2954 | 2026-12-22 | tooling | no riscv-formal check noticed rvfi_intr set too often: the stock checks read it only to skip a record in pc_fwd and pc_bwd, so an over-reporting core loses checking and fails nothing (takibi-hardware BUGS.md B-0079; the cores report it correctly) | model check | #2005 |
| D2955 | 2026-12-22 | docs | the takibi-hardware formal documents gave a liveness window and a check cycle as the same unit, left out the rv32z liveness bounds and part of what stays uncovered of an interrupt entry, and HISTORY.md had no #1983 entry | none | #2005 |
| D2956 | 2026-12-22 | tooling | the riscv-formal csrw checks passed when a CSR never took the written value, took wrong bits, or lost the other half of a 64-bit counter; csr_ill_fff, _100 and _180 had no failing control; no S1 test wrote x0 or tried more than a few CSR addresses (takibi-hardware BUGS.md B-0080; the cores are correct) | model check | #2002 |
| D2957 | 2026-12-22 | test | the takibi-hardware lockstep bench reported a false mismatch when mcycleh or minstreth was read with bit 31 set (B-0081) | test | #2002 |
| D2958 | 2026-12-22 | tooling | stopping the takibi-hardware UART capture left its loader using the board after the board lease was released (B-0082) | test | #2002 |
| D2959 | 2026-12-22 | tooling | the takibi-hardware Makefile asked for a vCPU lease that takibi refuses when TAKIBI_QEMU_VCPU_BUDGET or TAKIBI_QEMU_WORKER_VCPU_CAP is lowered, and ran three solvers under a lease of one or two on 1 to 5 CPUs (B-0083) | test | #2002 |
| D2960 | 2026-12-22 | tooling | land.sh named each kept failure archive of a red allcheck only by its .git/takibi-land path, so a reader who started from the _build path the lane runner had printed found nothing there after the cleanup and took the archive for lost | test | #1997 |
| D2961 | 2026-12-22 | worker-slip | a new common IR test used AArch64 mask instructions without selecting its target, so the riscv32 fixture run failed | build check | #2133 |
| D2962 | 2026-12-22 | compiler | an exception or interrupt function may run msr_daifclr_irq() and then call an interrupt function, which then runs with interrupts unmasked | none | #2226 |
| D2963 | 2026-12-22 | compiler | two IRQ-masking guards may be released out of order: giving back the first one restores its saved state and unmasks while the second is live, and a call to an interrupt function is still accepted | none | #2227 |
| D2964 | 2026-12-22 | compiler | on RISC-V a function that unmasks through csrw_sstatus may be called while an IRQ-masking guard is live; the same program with msr_daifclr_irq is refused on AArch64 | none | #2228 |
| D2965 | 2026-12-22 | kernel | an exiting process read has_parent and then orphaned of its own record without the run lock, while the reap of its parent on another core clears the first and then sets the second under that lock; a read between the two stores saw neither, and the child took PID 1's exit, which logs the line and spins on its CPU for good, so the child's record, root and pages are never given back | test | #2181,#1345,#2132 |
| D2966 | 2026-12-22 | worker-slip | the first form of the #2181 fix asked a bool helper and then read the parent handle with no visible has_parent test, and langcheck was not run before the kernel build | build check | #2181 |
| D2990 | 2026-12-22 | compiler | the region library reads pool slot words with plain loads under the pool lock (region_alloc, region_pool_shrink and the pool's counts) while region_unpin and region_retire change the same words by compare-exchange without the lock, which docs/MEMORY_MODEL.md calls a data race | type system | #2133,#2229 |
| D3000 | 2026-12-22 | compiler | code generation loaded the slice or pointer base of an indexed place after its index and, for a store, after the assigned value, so an index or value that replaced its own base moved the access to the new storage; where the slice's minimum length had been proved and its address taken before the condition, the accepted access was out of bounds | test | #2208,#2134 |
| D3001 | 2026-12-22 | docs | a new linux_user test failed the use-closure check at the end of make linuxbuild, because the skill that lists the edits a new test needs did not name its use lines and its app_main inventory row | build check | #2208,#1860 |
| D3002 | 2026-12-22 | kernel | core 0's three one-second waits for a secondary (started, first tick, tick while core 0 is masked) read the awaited word, then the clock, and reported failure on the clock alone, so a core 0 that itself lost a second between the two reads reported a core that had started and ticked as failed or as idle but no ticks | test | #1946,#851 |
| D3003 | 2026-12-22 | tooling | QEMU asks for transparent huge pages for guest RAM and its translation buffer, so a vCPU's first touch could compact host memory inside one page fault while the guest's clock ran on; vCPUs were measured in the host kernel for up to 1.3 s on end, past the one-second bring-up deadline | test | #1946 |
| D3004 | 2026-12-22 | worker-slip | two load runs put more busy loops on the shared host than their vCPU lease counted: up to 12 under a lease of 4, and 24 beside three guests under a lease of 12, which took the load average to 70 | none | #1946 |
| D3005 | 2026-12-22 | worker-slip | the new bring-up holds in the affinity-gdb rollover driver were committed without their stage-span and scheduler-locking declarations, and the driver's control did not know the new stage | build check | #1946 |
| D3006 | 2026-12-22 | kernel | the riscv mmu_activate_root flushed only when the ASID read back from satp differed from the requested one, so activating a root under ASID 0 on a hart without ASID bits, where every root is 0, flushed nothing and stale translations of the previous root could stay in use | test | #1841 |
| D3007 | 2026-12-22 | tooling | a new kernel file with extern declarations was committed without its scripts/trusted_modules.tsv row, so langcheck and slowcheck went red after the long lanes had started | test | #1841 |
| D3030 | 2026-12-22 | tooling | the PTY smoke test called a guest stalled after 45 host seconds without UART output, which cannot tell a guest that stopped from one the host hardly ran; the failure named neither the step nor the silence, and its printed margins divided the whole elapsed time by the silence limit | test | #2004 |
| D3031 | 2026-12-22 | tooling | the PTY smoke test looked for a command's output as one unbroken text, while the kernel writes workload evidence lines to the same UART when they are due, so a line landing inside a complete answer would have been waited past until the silence limit | test | #2004,#856 |
| D3032 | 2026-12-22 | worker-slip | the #1946 work stated that a recurrence of #2004 would archive each vCPU's host-side record, but only run_kernel_qemutest.sh started the sampler, not the interactive runner the failing step uses | test | #2004,#1946 |
| D3080 | 2026-12-22 | tooling | the CI time budget judged the whole job, so 20 to 60 minutes of toolchain setup on a slow package mirror read as growth of the checks | test | #2233 |
| D3081 | 2026-12-22 | tooling | each CI part fetched 333 MB of packages afresh, 181 MB of them inside setup-ocaml, with no cache; the opam cache was taken to cover setup | test | #2233 |
| D3082 | 2026-12-22 | compiler | a condition on a local gave a lasting fact (range, nonzero divisor, slice minimum length) although the function had made a pointer to that local, so a store through the pointer, a callee or a call inside the condition changed the value after the check and the access was out of bounds with no trap | type system | #1714,#2015 |
| D3083 | 2026-12-22 | compiler | a condition on a reassigned parameter proved a divisor that had been copied from the parameter's earlier value, so the division by zero check was dropped | type system | #1714,#2148 |
| D3084 | 2026-12-22 | compiler | a condition on a mutable global gave a range or a slice minimum length that survived a call or a store through a pointer that changed the global | type system | #1714,#1715 |
| D3085 | 2026-12-22 | compiler | the compile-time identity of a lock reached through an index survived a write to that index through a pointer, a callee, a field store or a global, so a guard of one element released another element's lock | type system | #1714,#2087 |
| D3086 | 2026-12-22 | compiler | a place taken empty through an accessor call was still known empty after the accessor's index argument was assigned, so the put wrote over another record's live value and lost it | type system | #1714,#2097 |
| D3087 | 2026-12-22 | compiler | two facts keyed by a local survived a store through an earlier pointer to it: the initialized state of a scratch element selected by it, and the witness that keeps a handle alive | type system | #1714 |
| D3088 | 2026-12-22 | worker-slip | the first version of the #1714 fix asked whether a global name was ever bound locally, which an earlier inner shadow defeated, and its lock identity rule covered a bare index only and missed a field index | test | #1714 |
| D3100 | 2026-12-22 | compiler | an index, a field or a slice that only a later part of the same assignment or slice expression initializes was accepted as initialized, so the store went through an unset index | type system | #2256,#2269 |
| D3101 | 2026-12-22 | compiler | a slice or a reference was used after a later operand of the same expression had released its owner: a subslice bound, slice_copy, slice_eq, zero_fill, for-in, and stores through a field or a pointer | type system | #2257,#2184 |
| D3102 | 2026-12-22 | compiler | a handle argument was read by the callee after a later argument had destroyed the object that it names | type system | #2254 |
| D3103 | 2026-12-22 | compiler | a guard given as an argument counted as released while the later arguments still ran, so they could take a lower ranked or the same lock, block, or unmask IRQs under it | type system | #2248 |
| D3104 | 2026-12-22 | compiler | one call could borrow an owner and consume it with a later argument, and the callee used it after the release | type system | #1747 |
| D3105 | 2026-12-22 | compiler | a later argument could give up the guard of a guarded_ref slice that an earlier argument passes, and a replacement value the guard of its own place_put | type system | #1778 |
| D3106 | 2026-12-22 | compiler | an interrupt function could be called with IRQs unmasked when its own argument released the guard | type system | #2200 |
| D3107 | 2026-12-22 | compiler | a place emptied by an argument stayed known empty after the callee, which has the guard, could fill it, so a put could lose an owner | type system | #2256 |
| D3108 | 2026-12-22 | tooling | the reference interpreter did not report a stale handle that was loaded for a waiting argument | test | #2254 |
| D3130 | 2026-12-22 | tooling | the CoreMark board check (takibi-hardware designs/mcu_i9 coremark-check) anchored its UART patterns at the start of a line and compared whole lines, so a NUL byte received before the board's first line hid that line and a complete run was reported as failed (takibi-hardware B-0075) | test | - |
| D3131 | 2026-12-22 | worker-slip | bench/coremark/build.sh (takibi-hardware) resolved its relative output path after cd into its own directory, so the image went to a nested build directory (takibi-hardware B-0076) | test | - |
| D3132 | 2026-12-22 | tooling | kernelcheck-dma-qemu's production boot started the interactive shell runner on its default ports, and so did the shell smoke test at the end of kernelcheck-qemu-main; one make -j runs both, so when the boots overlapped the later one failed with `tcp port ... is already in use` | build check | #2230,#1800 |
| D3133 | 2026-12-22 | tooling | the profile lane's four ports, 18760 to 18763, lay inside the window that repeat_kernel_lane.sh gives to the samples of a repeated lane, so a repeated sample and the profile lane could take one port | build check | #2230,#497 |
| D3134 | 2026-12-22 | tooling | make kernelcheck-qemu-debug-repeat always exited 2 before its first boot: it passed --port-base 18683, and repeat_kernel_lane.sh refuses a base below the session's repeat window; the documented example of the runner had the same mistake with 18724 | build check | #2230 |
| D3135 | 2026-12-23 | compiler | a function with a where clause could be used as a value, so an unproved index read out of bounds in code without unsafe | type system | #2236 |
| D3136 | 2026-12-23 | compiler | a function with requires init could be used as a value, so it read a scratch field that the call never wrote | type system | #2259 |
| D3137 | 2026-12-23 | compiler | after a bare IRQ mask a call through an unknown function value could reach the world-stop back-off | type system | #2264 |
| D3138 | 2026-12-23 | compiler | a function that returns with IRQs masked, or is marked masks_irq, could be used as a value, and the caller then counted as unmasked | type system | #2264 |
| D3139 | 2026-12-23 | compiler | an interrupt function or the start of a debug stop could be called from any context through a value | type system | #2195 |
| D3140 | 2026-12-23 | compiler | a consumer of a linear or affine handle or variant could be used as a value and consumed the same value any number of times | type system | #1745 |
| D3141 | 2026-12-23 | compiler | a linear, affine or must-use result was dropped without a message when the function was called through a value | type system | #2236,#2290 |
| D3142 | 2026-12-23 | compiler | the equality that one static name on two parameters states, or a constant static argument, was lost when the function was passed as an argument | type system | #2236 |
| D3143 | 2026-12-23 | compiler | --external-entry and a vector table slot accepted functions with where or requires clauses, whose premises nobody establishes | type system | #2236,#2259 |
| D3144 | 2026-12-23 | tooling | the network peers accepted TCP frames from the guest without checking their IPv4 and TCP checksums, except in the echo exchange | test | #2135 |
| D3145 | 2026-12-23 | worker-slip | the first packet header branch broke the import in the network readiness control, and its next form lacked the record that the edited control passes beside a CPU hog | build check | #2135 |
| D3146 | 2026-12-23 | worker-slip | the path syscall branch removed one cast from the EL0 test and did not lower the recorded cast count of that file | build check | #2135 |
| D3147 | 2026-12-23 | hardware | the pipelined MCU core (takibi-hardware Rv32.Pipeline) let the commit stage's decode, CSR read and trap decision reach the ALU operand, the branch, the redirect and the fetch queue enables in one cycle, so every nextpnr seed was limited to 41-44 MHz by a path most of whose decisions could not matter (takibi-hardware B-0077) | build check | #2001 |
| D3148 | 2026-12-23 | tooling | the board UART capture (takibi-hardware scripts/uart_capture.sh) looked for the program's first line only after the loader had exited, so a loader that exits late shortened the host's time and a correct CoreMark run was refused (takibi-hardware B-0078) | test | #2001 |
| D3149 | 2026-12-23 | tooling | the kernelsh-qemu HTTP bridge took one connection at a time and waited for its request without a limit, so a speculative connection a browser never used kept the page from loading | test | #2359 |
| D3230 | 2026-12-23 | tooling | every build judged the z3 proof time against a wall budget set on the development host, so a correct tree failed to build on a slower machine: the first build of a new user, and a CI runner on f4bf6949e | build check | #2389 |
| D3231 | 2026-12-23 | tooling | check_per_cpu_carried_fields.py matched its patterns over every kernel file although only a file with a per_cpu struct can declare a field, and so used 1.8 s of its 2 s CPU budget; a loaded host turned a land red | build check | #2397 |
| D3232 | 2026-12-23 | worker-slip | the first form of the RPi5 firmware request did not write the CPU's request back to memory before dma_begin_rx invalidated its lines, while the file header said that it did | build check | #2322 |
| D3233 | 2026-12-23 | worker-slip | the first form of the RPi5 firmware request cut the buffer's address to 32 bits without a check | type system | #2322 |
| D3234 | 2026-12-23 | worker-slip | the load runner treated a clock node that answers `failed` as a kernel without the node, so a load at an unknown clock passed without a word | test | #2322 |
| D3235 | 2026-12-23 | docs | docs/perf and docs/LOAD_SERIES.md gave 1.5 GHz as the clock of the 2026-12-23 load, although xargs and fork ran at 2.4 GHz | test | #2322 |
| D3236 | 2026-12-23 | tooling | the load and churn runners took a text offset while a cursor query or a host notice was still arriving; both are removed from the text once complete, so the offset was too large and a shell that had answered was reported as silent | test | #2322,#655 |
| D3237 | 2026-12-23 | kernel | the RPi5 kernel never asked for a CPU clock, so it ran in the firmware's boot turbo at 2.4 GHz for its first minute and at 1.5 GHz afterwards, and comments and measurements assumed one clock | test | #2322 |
| D3238 | 2026-12-23 | kernel | /proc/takibi/thermal, and on the branch /proc/takibi/clock, stopped the kernel when the boot check had refused the device, although both promise to read as absent | type system | #2322,#1666 |
| D3240 | 2026-12-23 | tooling | the contribute skill gave gh pr create as the only way to open a pull request, which a fine-grained token without write permission for pull requests refuses although the push worked | test | #2404 |
| D3242 | 2026-12-23 | tooling | the RPi5 kernel's report of a fan the temperature switched, printed by an idle core at any time, landed in the shell transcript that kernelcheck-rpi5 compares line by line, and turned a land red | test | #2322 |
| D3243 | 2026-12-23 | compiler | s as &mut T accepted a slice of any element type, so a header write put 200 into a {0..<4} and an index proved by that type read out of bounds | type system | #2234 |
| D3244 | 2026-12-23 | compiler | region_bytes_typed read any bytes as elements with refined, bool or enum fields | type system | #2243 |
| D3245 | 2026-12-23 | compiler | region_slot_zero stored zeros into a slot whose type excludes 0 | type system | #2243 |
| D3246 | 2026-12-23 | compiler | slice_copy, zero_fill and a writable byte view stored the publication field of a publish record, so a reader accepted torn records | type system | #2237 |
| D3247 | 2026-12-23 | compiler | an integer cast to a function pointer, a variant or an array was accepted without unsafe, and as an argument it passed a stack address | type system | #2038 |
| D3248 | 2026-12-23 | compiler | raw bytes were cast to a struct with a slice, a function pointer, a SrcLoc or a multiple(N) field without unsafe, and such a struct gave a writable byte view | type system | #2234,#2276 |
| D3249 | 2026-12-23 | compiler | a global slice with a minimum length, an enum without a 0 case, or a tuple payload that excludes 0, could start zeroed; zero_fill had the first hole too | type system | #1719,#2272 |
| D3250 | 2026-12-23 | compiler | a publish record inside a variant or an indexed struct was assigned as a whole, so a reader accepted a record nobody published | type system | #2279 |
| D3251 | 2026-12-23 | compiler | through a name or an operator a literal became a lock guard, a DMA owner, a &mut T, an *io T, a function pointer or a bool | type system | #2145 |
| D3252 | 2026-12-23 | compiler | through a name, an assignment or an operator an out-of-range literal became a value of a refined type and proved an index | type system | #2144 |
| D3253 | 2026-12-23 | compiler | an out-of-range literal inside a tuple or a generic payload became a refined value | type system | #2146 |
| D3254 | 2026-12-23 | compiler | arithmetic on a value kept its refined type when that type was settled later, so an index or a divisor out of range was proved | type system | #2353 |
| D3255 | 2026-12-23 | compiler | a global with no type and no initializer started as zeros and got its type from a use, so it became a lock guard, a linear handle or a refined integer without 0 | type system | #2354 |
| D3256 | 2026-12-23 | compiler | zero_fill cleared elements whose type excludes 0, or no_copy records, when the element type was settled later | type system | #2355 |
| D3257 | 2026-12-23 | compiler | an arm Just(_) dropped a linear payload whose type was settled later | type system | #2356 |
| D3258 | 2026-12-23 | compiler | a whole copy through pointers copied a lock or a publish record when the pointer type was settled later | type system | #2357 |
| D3259 | 2026-12-23 | compiler | order, arithmetic and casts on a u16be were computed on swapped bytes when the type was settled later | type system | #2358 |
| D3260 | 2026-12-23 | compiler | publish_begin stored zero into payload fields whose type excludes 0 | type system | #2345 |
| D3261 | 2026-12-23 | compiler | an argument for a parameter without a type was compared with nothing, so an integer passed as a pointer | type system | #2347 |
| D3262 | 2026-12-23 | compiler | a call did not consume a linear argument for a parameter without a type | type system | #2348 |
| D3263 | 2026-12-23 | compiler | a cast to `T @ n` was not checked: any value got the range of T and the identity n | type system | #2352 |
| D3264 | 2026-12-23 | compiler | a call through a function value named like a builtin ran the builtin, with the builtin's range and without effect and escape checks | type system | #2340,#2122 |
| D3265 | 2026-12-23 | compiler | min and max compared u16be and u32be by their swapped bytes and proved a range from the numbers | type system | #2344 |
| D3266 | 2026-12-23 | compiler | min and max returned a second owner of a linear or affine handle | type system | #2346 |
| D3267 | 2026-12-23 | compiler | an operand of literals with ~, min or max was computed as signed i32 beside an unsigned or 64-bit value | type system | #2350,#1175 |
| D3268 | 2026-12-23 | compiler | code generation kept the range of x for ~x and x / y, so a subslice or enum check was left out | type system | #2022 |
| D3269 | 2026-12-23 | kernel | a signal frame above 4 GiB was written at the address cut to 32 bits, where Linux ends the process with SIGSEGV | test | #2393 |
| D3270 | 2026-12-23 | compiler | an expression of literals at a refined 64-bit type was computed at i32, while the checker proved its exact value, so an index or a divisor went wrong without a check | type system | #2314,#1175 |
| D3271 | 2026-12-23 | compiler | the common IR lowered `max = max(max, x)` as an indirect call of the variable, so the interpreter refused a correct program or the lowering stopped with an internal error | test | #2340 |
| D3272 | 2026-12-23 | compiler | the sum of two u8 kept its ninth bit until it was stored, so a proved index went past 255 and wider uses had a wrong value | type system | #1752 |
| D3273 | 2026-12-23 | compiler | an operator over literals under a cast to 64 bits was computed at i32, so a divisor proved nonzero was 0 | type system | #1716 |
| D3274 | 2026-12-23 | compiler | a call through a parameter or local named like a function ran the function and ignored the value | type system | #2400 |
| D3275 | 2026-12-23 | kernel | ppoll's look at a connected socket (tcp_connection_ready_hint) read seven plain fields of TcpConnection through a pin while the lock holder on another core could write them, a data race by docs/MEMORY_MODEL.md | test | #2267 |
| D3276 | 2026-12-23 | compiler | a u32 cast to i64 was sign-extended and a signed value cast to u64 zero-extended, so a proved index went 4 GiB below its array and a divisor proved nonzero was 0 | type system | #1753,#2316 |
| D3277 | 2026-12-23 | compiler | an address written as an operator over literals was computed at i32 and lost its upper bits | type system | #2399 |
| D3278 | 2026-12-23 | compiler | a store to a field of an element, through a slice that was never set, was accepted and wrote through a stale stack address | type system | #2271 |
| D3279 | 2026-12-23 | compiler | a function with a borrow mut owner, called through an inferred function value, got the owner by value and used its bytes as an address, so safe code wrote to any address | type system | #2337 |
| D3280 | 2026-12-23 | compiler | a copy of a local that had taken over a call result slot was read after the local was written, so the copy changed too | test | #2013 |
| D3281 | 2026-12-23 | compiler | the by-value copy of an immutable aggregate was made once before a loop, so a callee that writes its parameter changed it for the next call | test | #2014 |
| D3282 | 2026-12-23 | test | two controls of riscv32-kernel-soc-slides-controls (a moved picture, a wrong expected sum) were refused only by the 900 s simulator timeout, so a kernel that hung would have passed them too | test | #1628 |
| D3283 | 2026-12-23 | compiler | a private function could be called from another file after a local of its name was declared anywhere in the function | type system | #1749 |
| D3284 | 2026-12-23 | compiler | a private global could be written from another file after a local of its name in an earlier block | type system | #1750 |
| D3285 | 2026-12-23 | compiler | a name in its own initializer or in the arms of its match read the new empty slot, not the outer value | type system | #2082 |
| D3286 | 2026-12-23 | compiler | a tuple name, counter or payload took the static index of an earlier binding of the name, so an owner was accepted for another index | type system | #2083 |
| D3287 | 2026-12-23 | compiler | a call could block while preemption was off if an argument had the name of the token | type system | #2108 |
| D3288 | 2026-12-23 | compiler | a local or parameter counted as aligned because another variable of its name was, also for a DMA buffer | type system | #2157 |
| D3289 | 2026-12-23 | compiler | a place_borrow arm that gave the index's name to another value put the content back into that other element | type system | #2161 |
| D3290 | 2026-12-23 | compiler | a tuple name hid an index but kept the identity of the place, so another record's lock was released | type system | #2293 |
| D3291 | 2026-12-23 | compiler | the head of a match got the type of the binding the match gives its value to, so an integer passed as a bounded index or as &mut | type system | #2330 |
| D3292 | 2026-12-23 | compiler | a second binding of a name in a block ended the loan of the outer reference, which was then used after its owner was released | type system | #2331 |
| D3293 | 2026-12-23 | compiler | the head of a match could use a reference whose owner was released when the match gave its value to a binding of the same name | type system | #2335 |
| D3294 | 2026-12-23 | kernel | the report of a fan the temperature switched went to the live console at any time, so after the repair of D3242 it could still split the echo of a typed command or the raw echo bytes that kernelcheck-rpi5 compares | test | #2322 |
| D3295 | 2026-12-23 | tooling | scripts/ext2_host.py replay, the command that a failed campaign names, ended in a NameError: an edit meant for the loop of nearfull also reached the loop of replay | build check | #1998,#1086 |
| D3296 | 2026-12-23 | compiler | a kept loop interval could name a binding of the body, and the next iteration read it about the new value | type system | #2017 |
| D3297 | 2026-12-23 | compiler | a kept loop interval could name the counter of its own `for` loop, with the same effect | type system | #2017 |
| D3298 | 2026-12-23 | compiler | a u8 or u32 sum whose atoms cancel was held to the pointer width, so a wrapped value counted as the mathematical one | type system | #2018 |
| D3299 | 2026-12-23 | compiler | the bound of a filling loop was read at its version after the loop, so elements nobody wrote counted as initialized; an `if` whose other arm wrote the index was refused | type system | #2280 |
| D3300 | 2026-12-23 | compiler | padding that a loop body made undefined counted as initialized after the loop and in the next iteration | type system | #2285 |
| D3301 | 2026-12-23 | compiler | what the right operand of && or || made undefined was forgotten, for padding, selectors and owners | type system | #2019 |
| D3302 | 2026-12-23 | compiler | a call result kept for a later match gave padding back that a store in between had made undefined | type system | #2286 |
| D3303 | 2026-12-23 | compiler | a struct stored through a reference, a pointer, an element, a mutable slice or a callee that writes a scratch global left padding initialized | type system | #2287 |
| D3304 | 2026-12-23 | compiler | a range in an ensures over the bytes of a struct made the whole struct initialized at the caller | type system | #2283 |
| D3305 | 2026-12-23 | compiler | an array name passed to zero_fill or as an out pointer made the whole array initialized though one element is written | type system | #2342 |
| D3306 | 2026-12-23 | compiler | zero_fill of a pointee or of a slice of structs stored the zero value of the type, which writes the fields only, while init flow counted the padding as initialized | test | #2282 |
| D3307 | 2026-12-23 | compiler | a function value was an operand of every operator, and two data pointers of the bitwise ones, * / % and shifts: internal errors without a location, and < compared code addresses | type system | #2211 |
| D3330 | 2026-12-23 | test | two common-ir rows parsed without resetting the compilation state, so a declaration of the row before made them fail in a shuffled run | test | #2417 |
| D3331 | 2026-12-23 | tooling | the borrow list and the IR interpreter did not tie a raw pointer made from a place (&x as a pointer, or an array used as one) to that place, so a conflicting write between two uses had no report | test | #2414 |
| D3332 | 2026-12-23 | compiler | a pointer, a writable slice or a function parameter with a range was accepted as the plain integer type, so a store or a call broke a proved range | type system | #1718 |
| D3333 | 2026-12-23 | compiler | a function with a refined u8 result was accepted as one with a usize result, and the caller read undefined bits | type system | #2039 |
| D3334 | 2026-12-23 | compiler | a slice of refined u8 elements was accepted as a slice of u32, also by slice_copy and slice_eq, and was read with the wrong stride | type system | #2307 |
| D3335 | 2026-12-23 | compiler | a writable slice of quiet functions was accepted as a slice of functions that may block | type system | #2294 |
| D3336 | 2026-12-23 | compiler | a callback that takes a quiet function was accepted where it is given one that may block | type system | #2295 |
| D3337 | 2026-12-23 | compiler | a function parameter with the identity of an outer value, usize @ n, was accepted as a plain usize | type system | #1718 |
| D3338 | 2026-12-23 | compiler | a match lost the bounds check of a subslice, or a correct program was refused, depending on the file name | type system | #2299 |
| D3339 | 2026-12-23 | compiler | Maybe::Just(mut v) ended in Unknown variant: Maybe | test | - |
| D3340 | 2026-12-23 | compiler | Maybe(exists l: addr. G[l]) was accepted as Maybe(G[m]), so a guard of one lock released another | type system | #2304 |
| D3341 | 2026-12-23 | compiler | two calls of a function whose result has an exists shared the identity of their arguments; correct programs were refused | type system | #2305 |
| D3342 | 2026-12-23 | compiler | changes_witness ran while a witness was live inside a generic variant | type system | #2105 |
| D3343 | 2026-12-23 | compiler | a lock guard annotation on a function returning Maybe(Guard) had no effect | type system | #2098 |
| D3344 | 2026-12-23 | compiler | a held projected lock was forgotten when its owner passed through a generic variant | type system | #2244 |
| D3345 | 2026-12-23 | compiler | a stack slice matched out of Maybe(Maybe(slice)) could be returned | type system | #2089 |
| D3346 | 2026-12-23 | compiler | a type argument with a wrong index count, an unknown name or an incomplete struct was accepted or ended in an internal compiler error | type system | - |
| D3347 | 2026-12-23 | compiler | (k as i8) as usize proved an index with the value of k | type system | #2309 |
| D3348 | 2026-12-23 | compiler | a proof about one cast was read for the expression around it | type system | #2081 |
| D3349 | 2026-12-23 | compiler | a division was accepted because sizeof stood at the start of the divisor | type system | #2095 |
| D3350 | 2026-12-23 | compiler | a refined cast between wire and host order was not checked | type system | #2021 |
| D3351 | 2026-12-23 | compiler | a usize loop to 2^32 lost its entry test on a 64-bit target | test | #2016 |
| D3352 | 2026-12-23 | compiler | a range computed while the counter's type was open was kept after that type became narrower | type system | #1717 |
| D3353 | 2026-12-23 | compiler | an array of 2^32 or more elements got a shorter length | type system | #2217 |
| D3354 | 2026-12-23 | compiler | n * 2^31 * 2^32 was equal to 0 in static arithmetic | type system | #1529 |
| D3355 | 2026-12-23 | compiler | b[(k * 2) as usize] ended the compiler with an exception | test | - |
| D3356 | 2026-12-23 | compiler | a u16be value cast to a refined u16be was checked by its bytes and not by its number | type system | #2021 |
| D3357 | 2026-12-23 | compiler | a function whose end could be reached returned 0 where its result type excludes 0 | type system | #2023 |
| D3358 | 2026-12-23 | compiler | permit_give(1) made a private linear handle; a null and an unaligned pointer were made the same way | type system | #2147 |
| D3359 | 2026-12-23 | compiler | a cast to a struct with a private handle in a field made that handle | type system | #2328 |
| D3360 | 2026-12-23 | compiler | two parameters, fields or enum cases of one name were accepted and a linear value was lost | type system | #2215 |
| D3361 | 2026-12-23 | compiler | an owner kept from the last iteration passed as the owner of this one | type system | #2084 |
| D3362 | 2026-12-23 | compiler | a guard in a variant or tuple local was not seen by the lock order and IRQ checks | type system | #1776 |
| D3363 | 2026-12-23 | compiler | a holder counted as an IRQ guard after its guard was moved out | type system | #2317 |
| D3364 | 2026-12-23 | compiler | an exception function could unmask and then call an interrupt function | type system | #2226 |
| D3365 | 2026-12-23 | compiler | an unmask to the right of && counted as always executed | type system | #2041 |
| D3366 | 2026-12-23 | compiler | a second root word switched off the check of the first | type system | #2265 |
| D3367 | 2026-12-23 | compiler | an owner lockword with free value 3 could be acquired twice | type system | #2246 |
| D3368 | 2026-12-23 | compiler | a function that borrows an indexed owner could return the address or a slice of an inline field, which points into its own by-value copy on a dead stack frame | type system | #2324 |
| D3369 | 2026-12-23 | compiler | sizeof(Maybe(u8)) stopped with Unknown variant type when no other type named the instance | test | #2422 |
| D3370 | 2026-12-23 | compiler | where i < c - r * 2 was checked as i < (c - r) * 2 | test | #2308 |
| D3371 | 2026-12-23 | compiler | a cast to i8, i16 or i32 in a global initializer or static_assert lost the sign | test | #2043 |
| D3372 | 2026-12-23 | compiler | const K: i32 = 0 - 3 was refused as a literal too large for i32 | test | #2079 |
| D3373 | 2026-12-23 | compiler | a composed number, or one on the left, beside a u16be or u32be kept host byte order | test | #2351 |
| D3374 | 2026-12-23 | compiler | an atomic word operation took its width from a narrower refined operand | test | #2036 |
| D3375 | 2026-12-23 | compiler | addresses, bools and enums over an unsigned base were ordered as signed | test | #2046,#2238 |
| D3376 | 2026-12-23 | compiler | the range check of a refined cast wrapped a bound that did not fit the source width, so 4294967294 passed as -2 | test | #2129 |
| D3377 | 2026-12-23 | compiler | the common IR read the counter of a loop over a slice with the type of the element | test | #2274 |
| D3378 | 2026-12-23 | compiler | a condition did not narrow let k = v, and a loop counter could not be cast to u16be | test | #2298,#2127 |
| D3379 | 2026-12-23 | compiler | code generation stopped with a BUG message at a subslice of a mutable refined binding that the checker had accepted | test | #2125 |
| D3390 | 2026-12-23 | test | the wire_endian lines added for #2351 wrote through a view of a byte array after a newer view of the same bytes had been made | build check | #2351,#2135 |
| D3540 | 2026-12-24 | tooling | hosted jobs fetched the pinned BusyBox r32 packages from Alpine on every run, and Alpine had removed that revision: some CDN edges still served it and others answered 404, so jobs failed at random | test | #1533 |
| D3541 | 2026-12-24 | tooling | the ledger rebase took a one-letter word of a test fixture for an abbreviated commit hash and replaced it | test | #2473 |
| D3542 | 2026-12-24 | compiler | the ownership list of the common IR (step 1 of #2136) counted the copy of a linear pointer, which is only the address of the next access, as a move, so every publish-record write was listed | test | #2136 |
| D3543 | 2026-12-24 | compiler | the same list did not count an access under a guard or a token as a use of that guard, so a guarded store after the unlock was not listed | test | #2136 |
| D3544 | 2026-12-24 | compiler | the same list reported what `let Place::Empty = place_put(...)` gives back as a lost value | test | #2136 |
| D3545 | 2026-12-24 | compiler | the same list accepted an ordinary field of a holder after its stored owner had been taken | test | #2136 |
| D3546 | 2026-12-24 | compiler | the same list did not count a store into an owner that had been given away as a use | test | #2136 |
| D3547 | 2026-12-24 | compiler | a global that names a mutable or a later one was reported as a construct without a lowering when the common IR was asked for: the IR is built before code generation, which has the real message | test | #2136 |
| D3548 | 2026-12-24 | compiler | an overload with a refined integer parameter was never chosen; the plain one was called without a message | type system | #2301 |
| D3549 | 2026-12-24 | compiler | a slice whose known length a test, a literal or its declaration had raised fit no overload | test | #2301 |
| D3550 | 2026-12-24 | compiler | overloads for two instances of a generic variant were accepted and every call was ambiguous | test | #2301 |
| D3551 | 2026-12-24 | compiler | a device protocol could publish a region again under the identity of a finished request, so a spare completion witness of the first request ended the device access of the second one | type system | #2185 |
| D3552 | 2026-12-24 | compiler | a protocol transition could consume a witness about another parameter than the one its observation named | type system | #2329 |
| D3553 | 2026-12-24 | compiler | a protocol could start in a device state, so its generated init published without cache work and its release gave the region back without a witness | type system | #2194 |
| D3554 | 2026-12-24 | compiler | the cache-line check of a device protocol's region was dropped without a message if the region arrived inside an owner struct, a variant or another protocol's owner | type system | #2189 |
| D3555 | 2026-12-24 | compiler | a publication record could be committed with payload fields never assigned if its token was renamed, came out of an expression, or was committed in a tail expression, a later loop turn or after a second begin | type system | #2159 |
| D3556 | 2026-12-24 | worker-slip | a scratch copy of the kernel tree with its build directory filled the shared 64 MB /dev/shm for under a minute | none | #2185 |
| D3557 | 2026-12-24 | compiler | a struct assigned from a cleared one counted as having cleared padding, but the copy moves the fields only | type system | #2288 |
| D3558 | 2026-12-24 | compiler | the padding of a call result and of a by-value parameter counted as initialized, so a byte view read stale stack bytes | type system | #1754 |
| D3559 | 2026-12-24 | compiler | the gap and the unused payload bytes of a variant had no initialization state, so a byte view read stale stack bytes | type system | #2336 |
| D3560 | 2026-12-24 | compiler | a struct with padding could be viewed as bytes through a reference parameter without a check of its padding | type system | #2416 |
| D3561 | 2026-12-24 | worker-slip | a branch on an unlanded base was rebased with plain git rebase after that base had landed under new hashes, so commits of the base were replayed and conflicted | none | #2136 |
| D3562 | 2026-12-24 | compiler | a mutable global or struct field of a function pointer type started as null, and a call of it jumped to address 0 without unsafe | type system | #2272 |
| D3563 | 2026-12-24 | compiler | a function's name in a global's struct literal, or a call of an ordinary function there, passed the type check and stopped code generation with a message without a place | type system | #2272 |
| D3564 | 2026-12-24 | worker-slip | the first version of initializer functions still sent their bodies to code generation, which stopped | test | #2272 |
| D3565 | 2026-12-24 | worker-slip | a kernel library with an initializer function reported it as an unused function in every program that does not call it | test | #2272 |
| D3566 | 2026-12-24 | compiler | two guards that restore the interrupt mask could be given back oldest first, which can unmask interrupts under the newer one while it still counts as proof of masking | type system | #2227 |
| D3567 | 2026-12-24 | kernel | 15 functions that take a masking guard did not declare irq_masking_guard, so the interrupt rules did not see LockedCell, the masked pools and the attempts on a lock | type system | #2227 |
| D3568 | 2026-12-24 | compiler | a struct that holds a guard lost its lock order and interrupt rules when it was declared before the inner holder, or stored the guard under exists | type system | #2227 |
| D3569 | 2026-12-24 | test | three unit tests gave two masking guards back oldest first and expected acceptance or another message | type system | #2227 |
| D3570 | 2026-12-24 | compiler | a variant declared with the name T breaks the built-in Place(T) with an error that has no file and line | none | #2471 |
| D3571 | 2026-12-24 | worker-slip | declaring irq_masking_guard on locked_cell_take made the guard of locked_cell_take_unlocked count as proof of masked interrupts, because both returned one type | type system | #2227 |
| D3572 | 2026-12-24 | compiler | a reference or a slice of a part of a raw pointer's pointee (`&p.f`, `p.f as []T`, `p as []const u8`) needed no `unsafe`, although `raw as &T` does | type system | #2137 |
| D3573 | 2026-12-24 | compiler | an implementation of an arch operation could drop a changes_witness effect or a requires init clause, or borrow a permit instead of consuming it, and both kernels still compiled | type system | #2209 |
| D3574 | 2026-12-24 | kernel | mmu_process_stack_window_init stated the unsafe effect on riscv32 and not on arm64, so neutral code compiled for arm64 could call it where riscv32 refuses the call | type system | #2209 |
| D3575 | 2026-12-24 | tooling | source_scan.function_header matched a declaration without a body, so about a hundred script scans would read the next function's body as its own; one of them crashed | test | #2209 |
| D3576 | 2026-12-24 | compiler | the first version of the interface comparison refused two refined bounds with the same value when different constants spelled them | test | #2209 |
| D3577 | 2026-12-24 | compiler | a store through *align(N) T or *T @ place fell to a wildcard in code generation: it wrote 32 bits over the neighbours of a narrow pointee and dropped the volatile flag of an io pointee | test | #2281 |
| D3578 | 2026-12-24 | compiler | a read through *T @ place type-checked and then stopped in code generation without a location | test | #2130 |
| D3579 | 2026-12-24 | compiler | LLVM took a program's own memcmp or bcmp for the C library function and replaced the call by an inline comparison, so the result left the range proved from the body | test | #2343 |
| D3580 | 2026-12-24 | compiler | a program's own __udivdi3, memcpy, memmove or memset received the calls that LLVM makes by itself, whatever its body did | compiler lint | #2343 |
| D3581 | 2026-12-24 | compiler | publish_begin cleared the commit word with a release and no store barrier after it, so on AArch64 and riscv32 another core could copy the new payload under the old sequence | test | #2048 |
| D3582 | 2026-12-24 | worker-slip | two new tests of emitted instructions counted a frame save as a store of the record and looked for a call target that is only a relocation | test | #2343,#2048 |
| D3583 | 2026-12-24 | worker-slip | a new test in linux_user/mem printed numbers without the use line of the print file | build check | #2343 |
| D3584 | 2026-12-24 | worker-slip | the check of C library names read pos_fname directly and its test used an LLVM binding that corrupts the heap on an empty result | build check | #2343 |
| D3585 | 2026-12-24 | compiler | with two rules together no program could publish a record behind a raw pointer in place: `publish_begin(&p.record)` asked for `unsafe`, which was called unnecessary around the argument and hid the token from the commit check around the call | test | #2137,#2159 |
| D3703 | 2026-12-24 | tooling | the Makefile kept util-linux-misc in a file without its revision, so after a changed pin a warm tree went on with the old package and no message | build check | #2470 |
| D3704 | 2026-12-24 | worker-slip | the first draft of fixture_sources.py read an .apk with tarfile's stream mode, which reads only the first of its gzip streams, and refused every package as without .PKGINFO | test | #1533 |
| D3705 | 2026-12-24 | worker-slip | a new control patched its text with str.replace(..., 1), which can move to another place without notice, instead of replace_once | build check | #1533 |
| D3706 | 2026-12-24 | worker-slip | a loop in check_pinned_downloads.py main() reused the name of the variable that held the text of fetch_pinned.sh, so the control that takes out its sha256 check patched another script; the first round of hand-made mutations then counted that crash as a refusal | test | #1533 |
| D3707 | 2026-12-24 | kernel | fcntl F_DUPFD and F_DUPFD_CLOEXEC of any socket and dup3 of a listener answered EBADF, and dup3 onto a listener, or of a file or a terminal onto a connected socket, was refused, where Linux duplicates any open file and closes any target | test | #1986 |
| D3708 | 2026-12-24 | kernel | execve and execveat answered ENOENT for every relative path, and execveat did not look at its directory descriptor or flags, so a closed descriptor and an unknown flag were ENOENT too | test | #2007 |
| D3709 | 2026-12-24 | kernel | the trap handler of any riscv32 hart added to three counters, and hart 0 read the timer counts of the others, with plain loads and stores, so a count could be lost; the check that refuses unprotected globals never saw RISC-V code | build check | #2418,#2138 |
| D3710 | 2026-12-24 | compiler | region_of and region_table_of tested and set a plain flag, so two cores that claimed one array together could both get its region without unsafe | type system | #2419,#2138 |
| D3711 | 2026-12-24 | kernel | a ProcessRecord view made without the run lock was accepted by callees that assume the lock, so code without unsafe could write a lock-protected signal field | type system | #2325 |
| D3712 | 2026-12-24 | kernel | Ctrl-C during fork missed the new child, and kill could reach a child before it had its signal mask and actions | test | #2401 |
| D3713 | 2026-12-24 | kernel | a process wrote its signal actions and its SIGCHLD-ignored flag without the run lock under which other CPUs read them | type system | #2402 |
| D3714 | 2026-12-24 | kernel | an exiting process resumed a process asleep in the kernel while the reap of the exiting one was still owed to that CPU, and the sleeper's landing, which runs no reap, stopped the kernel; on the RPi5 a run of plain HTTP GETs met it | type system | #1768 |
| D3715 | 2026-12-24 | worker-slip | the first version of the new sigaction contention probe reported a signal left pending although it had sent none, because core 0 had no process yet | test | #2402 |
| D3716 | 2026-12-24 | worker-slip | a new rule in check_process_record_bare_uses.py matched function headers with its own pattern instead of source_scan.function_header | build check | #2135 |
| D3717 | 2026-12-24 | test | the address-space probe set its verdict on the two roots after the last place that read it, so a wrong active root after the probe passed | test | #2135,#2467 |
| D3718 | 2026-12-24 | worker-slip | a commit made from an export of an older tree put the hand-written function header pattern back into check_process_record_bare_uses.py | build check | #2135 |
| D3719 | 2026-12-24 | kernel | EL1 opened the user access window and used a user descriptor it had just stored with only a DSB in between; without FEAT_ETS2 the access may still take the old invalid translation, a fatal EL1 fault | build check | #2106 |
| D3720 | 2026-12-24 | kernel | the virtio block and net drivers stored avail.idx with no barrier after the ring entry and the descriptor, so on a weakly ordered host the device could see the new index with an old descriptor and write into a buffer the kernel had taken back | type system | #2047 |
| D3721 | 2026-12-24 | kernel | the used ring was read with one copy whose loads have no order among them and in the linked code took some entries before idx, so a new idx could be paired with a stale entry and a completion taken for the wrong descriptor | type system | #2484,#2493 |
| D3722 | 2026-12-24 | kernel | the RPi5 xHCI event poll took a TRB with one copy whose loads have no order among them and in the linked code loaded the pointer before the Cycle bit, so a new Cycle bit could be paired with a stale pointer | type system | #2492,#2493 |
| D3723 | 2026-12-24 | compiler | the new proof that a place is empty took two different constant indices for two different places whatever they index, so with p = &a[1] a put through p[0] did not end the fact about a[1] | test | #2136,#2249 |
| D3724 | 2026-12-24 | worker-slip | a helper in the shared base of the new test group had a finding of its own, so every case saw one row too many | none | #2136 |
| D3725 | 2026-12-24 | compiler | a linear value that a loop body assigned over the value of the turn before was accepted: the pass entered the body once, with the value already consumed | type system | #1746,#2136 |
| D3726 | 2026-12-24 | compiler | a handle kept its witness by the name of a local, so the local vouched for the handle again after it had got another witness | type system | #1779,#2136 |
| D3727 | 2026-12-24 | compiler | a `_` arm on a generic variant with a linear payload was accepted: the check read the kind of the generic name, not of its instance | type system | #2088,#2136 |
| D3728 | 2026-12-24 | compiler | a loop could take or fill a stored field of a holder from outside of it: the rule for loops looked for whole locals only | type system | #2332,#2136 |
| D3729 | 2026-12-24 | compiler | a new value in a holder left the marks of its stored fields, so a field_put over a full field was accepted and a correct use refused | type system | #2315,#2136 |
| D3730 | 2026-12-24 | compiler | a loop whose condition consumes what its body makes was refused: the condition was checked again with the state of its own first run | type system | #2268,#2136 |
| D3731 | 2026-12-24 | compiler | a place taken in the bound or the condition of a loop stayed known empty in every turn | type system | #2334,#2136 |
| D3732 | 2026-12-24 | compiler | a place reached through a global pointer stayed known empty after the pointer changed | type system | #2311,#2136 |
| D3733 | 2026-12-24 | compiler | a place stayed known empty after its guard was moved away and another value came back into the same local | type system | #2310,#2136 |
| D3734 | 2026-12-24 | compiler | the claim that a place is empty was judged before the operands of the put ran, and place_is_full did not see that its index gave the guard away | type system | #2306,#2136 |
| D3735 | 2026-12-24 | compiler | a put through a second accessor or a second owner did not end the fact about the same place under its first name | type system | #2249,#2136 |
| D3736 | 2026-12-24 | test | a test gave three sources one file name and the same line numbers, so the checker, which keys what it resolved by position, took a call for another one | none | #2136 |
| D3737 | 2026-12-24 | compiler | the first version of the refusal for a value lent and consumed in one call missed a slice that depends on the value through a guarded access | test | #2136 |
| D3738 | 2026-12-24 | compiler | the list of owners let a handle keep its witness after a store into one of its fields, so a handle of another object was accepted; the older rule had it right | test | #2136 |
| D3739 | 2026-12-24 | compiler | the list of owners named a second local of one name with its internal number, `t%2` | test | #2136 |
| D3740 | 2026-12-24 | compiler | judging borrows in every compile doubled the words that the QEMU main.o compile allocates: every function was analysed twice, with the work for rows that refuse nothing | build check | #2136 |
| D3741 | 2026-12-24 | worker-slip | the claim that the maintained tree has no refused program rested on a list of 204 compile commands without the bare riscv32 programs, one of which held an owner in an endless loop | build check | #2136 |
| D3742 | 2026-12-24 | worker-slip | the compiler fuzzer and one kernel control look for text that moved with the rules: a line of lib/type_inf.ml, and the older words for a span that ends before its walk | test | #2136 |
| D3743 | 2026-12-24 | tooling | the trust entry of the compiler stack had no built counts although a file of RAW_MINT_FILES gained a raw site, so its land would have been refused by the raw-site growth check | build check | #2409 |
| D3744 | 2026-12-24 | tooling | a stop of checkpoint_rebase.py for a conflict to resolve by hand forgot that it had already taken upstream's model digests, so --continue finished without the restamp and said nothing | test | #1659 |
| D3745 | 2026-12-24 | tooling | defect_rebase.py renumbered the rows of a rebased branch but left a duplicate_of column that names one of them with the old id, which the ledger check refuses | test | #1852 |
| D3746 | 2026-12-24 | tooling | kernel_peer_exit_check.py read the outgoing process's pid at its old place after the pid moved into the record's fixed part, so the debugger lane saw no schedule reservation | build check | #2135 |
| D3747 | 2026-12-24 | compiler | since every compile builds the common IR, a global initializer that code generation refuses was reported as a construct with no lowering, so the message named the compiler and not the mistake in the program | test | #2136 |
| D3748 | 2026-12-24 | tooling | six native programs compile kernel/lib/locked_cell.tkb through the pool library, but their Makefile rules did not name it, so an incremental linuxbuild kept objects of the old file | build check | #2476 |
| D3749 | 2026-12-24 | linux_user | a test program lent a cell's record as an exclusive reference, read the whole cell, and used the first reference again; the read had ended it | test | #2135,#2476 |
| D3750 | 2026-12-24 | test | the controls of the global protection check reported the rows of the allow-list as what they had examined, so they failed when the list reached its goal of no row | test | #2476 |
| D3751 | 2026-12-24 | compiler | a value derived from a stored field of an owner, part(h.a), was tied to nothing, so it could be used after field_take(h.a) gave the field to another owner | type system | #2312,#2135 |
| D3752 | 2026-12-24 | worker-slip | the first form of the rule for a stored field refused three correct loan_transfer functions of process.tkb, because it compared the field with the owner it belongs to | none | #2312,#2135 |
| D3753 | 2026-12-24 | compiler | on RISC-V dma_consume was `fence i, r`, whose predecessor set has device input only, so a completion word read from main memory was not ordered before the later reads of the buffer or the invalidate of its lines | test | #2179 |
| D3754 | 2026-12-24 | compiler | on RISC-V dma_publish was `fence w, o`, whose successor set has device output only, so a ring entry was not ordered before an index stored in main memory | test | #2485 |
| D3755 | 2026-12-24 | docs | SPEC.md said that a RISC-V target has no DMA cache contract, which is true for riscv64 only since riscv32 got its Zicbom lowering | none | #2493 |
| D3756 | 2026-12-24 | test | the first form of the linked read-order check took a debug kernel's load through a register set from sp for a load of the ring, and refused a correct kernel | test | #2493 |
| D3757 | 2026-12-24 | compiler | the first fix of the RISC-V dma_publish made it `fence w, ow`, whose predecessor set has no device output, so a store to a device register before it was not ordered | test | #2485 |
| D3758 | 2026-12-24 | tooling | the RPi5 loader kept the core it writes through halted until the end of its command list, after a DDB checkpoint that lies behind the secondaries' bring-up, so core 3 failed and the probes waited out the 90 s | build check | #2503 |
| D3759 | 2026-12-24 | test | the reaper of race window 2181 held for a fixed 62 ms while the reverted child had to read inside it, so a child whose vCPU did not run in that time passed | test | #2502 |
| D3760 | 2026-12-24 | tooling | the race-window runner read the reverted signature from a UART log that an earlier run could have left, so a run that failed before QEMU started was a PASS | test | #2502 |
| D3761 | 2026-12-24 | worker-slip | a loop that repeated a lane reported the status of a later command and left no time for the ports to be free, so runs that never booted were first counted | none | #2502 |
| D3762 | 2026-12-24 | test | the first event form of race window 2181 let the child take a tick while the reaper held the run lock and waited for the child, which fits the one run in three on two host CPUs that missed | test | #2502 |
| D3763 | 2026-12-24 | test | the reverted controls of race windows 678 and 1211 held for a fixed 31 and 62 ms while their peers had to act inside the hold, so a peer whose vCPU did not run in that time let the control pass | test | #2512 |
| D3764 | 2026-12-24 | test | the #1339 control of the profile session widened the gap between a load and a store by a time, so on a loaded host no round had two winners and the lane was red without a defect | test | #1833,#2512 |
| D3765 | 2026-12-24 | test | race window 609 held a core for 31 ms at every idle entry, longer than a tick; every tick wakes an in-place ppoll, so the poller was always Ready again when the hold ended, the idle loop took it first, and the process it waited for did not run on that core | test | #609,#1768 |
| D3766 | 2026-12-24 | worker-slip | nine starved control runs were started with a vCPU budget computed from two host CPUs, which no guest of four vCPUs fits, so none booted | none | #2512 |
| D3767 | 2026-12-24 | worker-slip | the window builder imported two strings from the script that starts the profile session, so the port check gave every race lane that session's ports | build check | #2512 |
| D3768 | 2026-12-24 | tooling | the gem-tx fixture printed the whole status word of an xHCI event as a completion code after usb_bulk_xfer began to return the word (f0f715153), so the board lane refused transfers that had succeeded | test | #1268 |
| D3769 | 2026-12-24 | kernel | ext2: on a volume with several block groups the first change wrote the first group's free counts into the superblock as the whole volume's, so the volume looked full | test | #536 |
| D3770 | 2026-12-24 | tooling | ext2_host.py computed its test pattern byte by byte, which took most of the time of a long run | test | #536 |
| D3771 | 2026-12-24 | kernel | stat and fstat answered 0 for the device and the times of an ext2 inode and for a directory's block size and sectors, and no operation wrote times to disk | test | #2165 |
| D3772 | 2026-12-24 | kernel | stat of an ext2 inode whose block could not be read succeeded with size 0 | type system | #2165 |
| D4180 | 2026-12-25 | tooling | the known-intermittent check asked gh for issues without naming the repository, so in CI on a fork it asked the fork, which has none, and the lang part failed for every push | test | #2535 |
| D4200 | 2026-12-25 | kernel | exec of a program with an interpreter mapped eight stack pages and recorded the top one as the lowest mapped, so the first fault below them met a mapped page and the program got SIGSEGV | test | #2080,#2370 |
| D4201 | 2026-12-25 | compiler | an exclusive reference was used after a second exclusive borrow of the same place had ended it, and the program compiled: the borrow list had the conflict, but only two other forms were errors | type system | #2510,#2135 |
| D4202 | 2026-12-25 | compiler | the borrow list took over the places of a callee's callees with the index "parameter n" as it was, so the caller read it as its own parameter n and got a certain conflict that does not exist | test | #2510 |
| D4203 | 2026-12-25 | compiler | a variable that was given one of two borrows, s = bytes in a loop, conflicted with itself: an access through one borrow counted as a certain conflict with the other | test | #2510 |
| D4204 | 2026-12-25 | worker-slip | the first form of the refusal treated a call result that holds only raw pointers as a reference, and refused a correct program | test | #2510 |
| D4205 | 2026-12-25 | test | six accepted programs in the unit tests used a place while an exclusive slice or reference to it was in use: three slices of one buffer, a store under a slice, two ranges of a frame, a callee that names its argument's place | type system | #2510 |
| D4206 | 2026-12-25 | worker-slip | a control of the compiler fuzzer plants a program that only the interpreter refuses, a store under a slice that is used later; the program became a compile error and the control failed | test | #2510 |
| D4207 | 2026-12-25 | compiler | the rules for lock order, single-instance locks and interrupt masks walked a loop body once, so a guard that one turn takes was not held in the next; two extra rules for loops hid most such programs | type system | #2136 |
| D4208 | 2026-12-25 | compiler | the two rules that stood in for the second turn of a loop refused correct programs: a guard given back before a break, and one held at a break and given back after the loop | type system | #2136 |
| D4209 | 2026-12-25 | compiler | held guards were read before the arguments of a call were evaluated, so mutex_irq_restore(unlock(guard)) counted as a call under that guard and low(put(g)) was refused | type system | #2136 |
| D4210 | 2026-12-25 | worker-slip | the first form of the guard analysis skipped a function in which no local and no result holds a guard, so f(take(), low()) had no row | test | #2136 |
| D4211 | 2026-12-25 | worker-slip | the search for a guard in a type stopped at the name of a generic variant that it had seen, so a guard in Maybe(Maybe(G)) was not found | test | #2136 |
| D4212 | 2026-12-25 | worker-slip | a field of a guard that is passed on, release(guard.held, lock), did not stand for the guard at that call, so a callee that takes a lower lock was not refused | test | #2136 |
| D4213 | 2026-12-25 | worker-slip | a guard moved out of its case of a variant was only maybe held after a join, so it was no proof that interrupts are masked and a correct program would have been refused | test | #2136 |
| D4214 | 2026-12-25 | worker-slip | the analysis ran twice in a compile that writes tables, once for the verdict and once for heldguards.tsv: 45 M words on the QEMU kernel | build check | #2136 |
| D4215 | 2026-12-25 | kernel | reboot(2) acted for a caller of any uid: the ids came with #1176, and the older calls were not read again for a privilege they now need | test | #2151 |
| D4216 | 2026-12-25 | kernel | sched_setaffinity moved any process for any caller, and refused an empty mask before it looked the process up | test | #2151 |
| D4217 | 2026-12-25 | kernel | prlimit64 raised the hard RLIMIT_NOFILE for a caller without uid 0, and answered EINVAL above the system maximum where Linux answers EPERM | test | #2151 |
| D4218 | 2026-12-25 | kernel | kill(2) delivered to any process for any caller; the ids lay in a part of the record that only their own process may read, so no check could be written | test | #1185,#2151 |
| D4219 | 2026-12-25 | kernel | openat opened the writable /proc/takibi nodes for writing without asking for uid 0 | test | #2214 |
| D4220 | 2026-12-25 | kernel | the profile period had a guessed lower bound of 1000 cycles, less than one sample costs, so the overflow interrupt was pending at every return and the cores ran nothing else | test | #2212 |
| D4221 | 2026-12-25 | kernel | the ASID commit answered a rollover finished by another core as Invalid, the same as for a dead root, and execve, the wait4 return and a fork child's first activation stopped the kernel | test | #2026 |
| D4222 | 2026-12-25 | kernel | the ASID commit compared the generation and installed the root with nothing held in between, and execve does so with interrupts open, so a rollover could finish between them | type system | #2026 |
| D4223 | 2026-12-25 | kernel | the switch at a syscall return made the outgoing process Ready before the commit and restarted it after a refusal, which the check for a stack still in use refuses, so the running process stayed Ready | test | #2026 |
| D4224 | 2026-12-25 | compiler | at the end of a loop the older walk dropped the mark that an owner of the body was consumed, so a slice made from it could be used after the loop or in the next turn | type system | #1748 |
| D4225 | 2026-12-25 | compiler | at the end of a match arm the older walk cleared the consumed mark of the payload, so a pointer made from it stayed usable after the arm that released it | type system | #2323 |
| D4226 | 2026-12-25 | compiler | the end of the scope of an affine owner did not end what was made from it, because only a move marked an owner as gone | type system | #2487 |
| D4227 | 2026-12-25 | compiler | the address of an element or a field, &s[0] or &r.key, was kept as a dormant origin that the checks of a use did not read, so it stayed usable after its owner was released | type system | #2143 |
| D4228 | 2026-12-25 | compiler | the older rules for a new value of an owner, a shadow of its name and a witness change lasted to the end of the scope of the derived value, so correct programs were refused; a borrow lasts to its last use | type system | #2136 |
| D4229 | 2026-12-25 | test | five negative tests had a second error in their program, such as a leaked owner on another path, and passed for as long as the wanted error came first | none | #1748 |
| D4230 | 2026-12-25 | worker-slip | a copy of the new compiler over a read-only older copy failed, and the comparison of objects then ran with the older compiler | none | #1748 |
| D4231 | 2026-12-25 | compiler | a result without a pointer that its signature ties to an argument, `-> CpuHere borrows(span -> span)`, could be used after the span ended: the borrow analysis followed only values that can hold an address (never on main) | type system | #1748 |
| D4232 | 2026-12-25 | worker-slip | two unit tests got new names and the pinned riscv32 list kept the old one | build check | #1748 |
| D4233 | 2026-12-25 | compiler | a derived value that is read after its owner was consumed and given to a later call was reported as an operand of the consuming call; the program was refused, with a wrong reason | test | #1748 |
| D4234 | 2026-12-25 | worker-slip | after the join of two lines the test of the snapshot read orders called the borrow list without the argument that the other line had added | build check | - |
| D4235 | 2026-12-25 | compiler | the borrow list found a borrow of a local that is returned, stored outside or used on one path, and only listed it; the older rules did not follow it through an indexed struct, a variant, a tuple or a join | compiler lint | #2085,#2245,#2277 |
| D4236 | 2026-12-25 | compiler | the end of a block ended no borrow of its locals, because only the end of the function did | compiler lint | #2413 |
| D4237 | 2026-12-25 | compiler | an address inside an owner's record given to a callee that keeps it was accepted, and a unit test asked for that | compiler lint | #2143 |
| D4238 | 2026-12-25 | compiler | the check of a loan_transfer body joined the origins of two paths, and a pointer without an authority added nothing | compiler lint | #2245 |
| D4239 | 2026-12-25 | compiler | a lock identity was the text of a place; neither the back edge of a loop nor a write to the pointer on its path ended it | type system | #2284,#2291 |
| D4240 | 2026-12-25 | compiler | the ban on storing the CPU authority looked at declared types and not at a generic variant local or a writable pointer parameter | type system | #2040,#2188 |
| D4241 | 2026-12-25 | compiler | a per-CPU store named without an index was refused only because it had no lowering, with a text that named no rule | compiler lint | #2187 |
| D4242 | 2026-12-25 | compiler | the slot of a temporary of the second operand of && or || was ended on the path that skipped the operand | test | #2273 |
| D4243 | 2026-12-25 | compiler | a summary left out uses through a slice that the caller stored in a struct, and the merge of many parts of a global made a place that overlapped nothing behind its pointers | test | #2296,#2297 |
| D4244 | 2026-12-25 | kernel | bind(2) to a port below 1024 asks for no privilege | none | #2515 |
| D4245 | 2026-12-25 | not-a-defect | the upper bound of the profile period had no test at the limit and one past it | none | #1620 |
| D4246 | 2026-12-25 | worker-slip | the credentials probe got three new raw casts for buffer addresses | build check | #2151 |
| D4247 | 2026-12-25 | worker-slip | the new gdb stage read guest memory without a stated reason, and the control that runs the script with a stand-in for gdb did not know the stage | build check | #2026 |
| D4248 | 2026-12-25 | worker-slip | two test-only kernel functions grew by 36 bytes, over the ceiling of test-only text | build check | #2026,#2151 |
| D4249 | 2026-12-25 | kernel | every tick and every idle pass walked all live processes, each step at a cost linear in their number, so 600 sleeping children stopped a computing process for good | test | #2154 |
| D4250 | 2026-12-25 | kernel | an idle CPU took the first Ready slot, so sleepers in earlier slots that every tick wakes were preferred over a process in a later one | test | #2513 |
| D4251 | 2026-12-25 | kernel | the pick walked the process tree of the running process, and a process whose parent has ended is a tree of its own, so a computing orphan kept its CPU for good | test | #1767 |
| D4252 | 2026-12-25 | worker-slip | a new boot probe repeated the source line that race window 705-missed-arrival edits, so the overlay found two places | build check | #2513 |
| D4253 | 2026-12-25 | worker-slip | the first version lacked rows that belong to the change: a use-closure row, a stop site, a per-CPU field, a lane script, the test-only ceiling and the place of the stack-owner read | build check | #2154 |
| D4254 | 2026-12-25 | compiler | an assignment to a place outside the tracked storage ended only the certificate of that very place, not those of its fields or of its other names | compiler lint | #2333 |
| D4255 | 2026-12-25 | compiler | a guarded array became a slice by [lo..<hi] at every position, although the rule was checked for the cast to a slice | type system | #2313 |
| D4256 | 2026-12-25 | worker-slip | the unit-test fixture that extracts the real signature of scheduled_process_slot_remove did not declare the run lock that the signature now names, so its cases failed | build check | #2154 |
| D4257 | 2026-12-25 | worker-slip | the new timer-wheel host test ran more instructions than linuxcheck lets the interpreter run for one program | build check | #2154 |
| D4258 | 2026-12-25 | kernel | an ASID rollover flushed the TLBs and gave every number out again while the other cores went on running under theirs, and a core fills its TLB again right after the flush | test | #1738 |
| D4259 | 2026-12-25 | kernel | an exit whose successor needed an ASID rollover went idle with its process still current when the world stop was busy or partial, and the idle entry stopped the kernel | test | #1737 |
| D4260 | 2026-12-25 | worker-slip | the first version of the AsidRollover model had too few address spaces to run out of numbers, so its faulty variants passed | model check | #2458 |
| D4261 | 2026-12-25 | worker-slip | four functions lost their last caller in the production kernel and were not marked test-only | build check | #1738 |
| D4262 | 2026-12-25 | compiler | three walks looked for a readonly root of a written place and each knew only immutable arrays, readonly slices and &T, so a field of an immutable struct or of a shared-borrowed owner could be written; field_put into one stopped with an internal error | type system | #2235,#2327,#2403 |
| D4263 | 2026-12-25 | compiler | an element loop bound its element without the rule for copies, and stopped_read judged the type of an array field after it had become a pointer | type system | #2241,#2339 |
| D4264 | 2026-12-25 | compiler | a register access through an IoHandle loads the address in the handle, and the initialization check did not count that load because the source does not show it | compiler lint | #2338 |
| D4265 | 2026-12-25 | compiler | operators and the base of an enum were checked by the width of the value, so an enum took integer operators and any type as its base, and a struct or a function could be cast to an integer up to an internal error | type system | #2210,#2463,#2392 |
| D4266 | 2026-12-25 | compiler | the rule on a cast beside a shift is looked up by position, and the position of a generic instance has the instance in its file name | compiler lint | #2396 |
| D4267 | 2026-12-25 | compiler | the syntax tree of an enum kept no position for its cases, so a duplicate was reported at line 0 | test | #2437 |
| D4268 | 2026-12-25 | tooling | the IR interpreter threw away the result of the entry function and ended with status 0 | test | #2275 |
| D4269 | 2026-12-25 | test | a control of ir-places expected no lost pin and read the number as the status of the interpreter, which was always 0; the program lost one | test | #2275 |
| D4270 | 2026-12-25 | compiler | the tables of private functions and of grants had one entry for each name, so overloads shared a grant and a refusal | type system | #2162 |
| D4271 | 2026-12-25 | compiler | privacy was asked where an expression names a thing, not where a declaration does: vector_table, exception_entry, exception_restore, guarded_by, owned_by, generic arguments and an initializer that is one name | type system | #2202,#2302 |
| D4272 | 2026-12-25 | compiler | the message about two bindings of one name turned both internal names back into the same text | test | #2443 |
| D4273 | 2026-12-25 | compiler | a store whose target has no name was taken to reach the padding state of every tracked place | test | #2442 |
| D4274 | 2026-12-25 | compiler | the IR validator followed values and places, not whether a local has storage where it ends | compiler lint | #2518 |
| D4275 | 2026-12-25 | compiler | initialization was a rule for named locals of one function, so a slot that a pool hands out counted as initialized | type system | #2139,#2243 |
| D4276 | 2026-12-25 | kernel | two evidence functions gave a slot to its pool without writing it | type system | #2139 |
| D4277 | 2026-12-25 | compiler | local arrays were left out of the first initialization tracking; repaired by 7a3c452ce, tests added here | type system | #945 |
| D4278 | 2026-12-25 | kernel | a failed read and a bad file had one answer when execve's prepare reads the headers again, and that answer stops the kernel | type system | #2263,#1837 |
| D4279 | 2026-12-25 | kernel | statfs and fstat read ext2 without a reader count, because the list of counted syscalls is apart from the code that reads | build check | #1761 |
| D4280 | 2026-12-25 | compiler | region_pool_grow published a chunk with a plain store to the walk that takes no lock | none | #2229 |
| D4281 | 2026-12-25 | test | no test held that the crash trace copy leaves out a record in rewrite and drops a batch that a reset overlaps | test | #1426 |
| D4282 | 2026-12-25 | worker-slip | a control script built kernels while the land lease was held, and its runs reached their own time limit in the lease wait | none | - |
| D4283 | 2026-12-25 | worker-slip | two new boot lines pushed the first marker out of the 256-record log ring | test | - |
| D4284 | 2026-12-25 | compiler | one of the ways to make a slice asked whether its elements are io, the type, the cast and the range of an array or of a register block did not, so accesses to registers could be merged | type system | #2522 |
| D4285 | 2026-12-25 | compiler | two lists of pointer types left out *align(N) T and @ place, so publish_begin and a byte view refused correct programs | test | #2499 |
| D4286 | 2026-12-25 | worker-slip | three new tests of generated code looked for AArch64 text without naming the target, so they failed with riscv32 as the default | build check | #2499 |
| D4287 | 2026-12-25 | worker-slip | a planted fault of check_stack_proof_states_controls.py was made with str.replace on two source lines, so it planted nothing once the source was laid out differently | build check | #2154 |
| D4288 | 2026-12-25 | test | the affinity-reap gdb stage waited for kernel_process_signal_send, which kill(2) no longer calls since the permission check moved it to kernel_process_kill, so its breakpoint was never hit | test | #2151 |
| D4289 | 2026-12-25 | kernel | pselect6 was not dispatched, so a program that calls select got no Linux answer and a call stopped the QEMU lane at DDB | test | #1979 |
| D4290 | 2026-12-25 | test | the peer filesystem evidence took for granted that every read of its file reaches the block device; with whole blocks kept in memory its two readers hardly ever waited for the device's mutex, and the boot verdict was missing | test | #1711,#604 |
| D4291 | 2026-12-25 | kernel | execve and execveat did not read envp, so every new program started with an empty environment and a bad pointer was no error | test | #2091 |
| D4292 | 2026-12-25 | kernel | path lookups that create nothing refused a run of slashes and a slash after a directory's name, while mkdirat and openat with O_CREAT took them | test | #2094 |
| D4293 | 2026-12-25 | kernel | clone refused every child stack but 0, so musl's posix_spawn, system and popen started nothing | test | #2258 |
| D4294 | 2026-12-25 | kernel | fchmod and fchmodat were not dispatched, so chmod answered ENOSYS and Python's copy functions stopped | test | #2433 |
| D4295 | 2026-12-25 | test | riscv32-core-qemu took -icount shift=0,sleep=off from the harness lane; a hart asleep with no timer armed then gets no UART input from QEMU 8.2.2, so the key never woke it | test | #1841,#1844 |
| D4296 | 2026-12-25 | worker-slip | slices 26 and 27 were committed without a run of the static gates: an unranked pool lock in a harness fixture, a missing use and inventory row, and four registries without the riscv32 trap, idle and PLIC sites | build check | #2420,#1841,#1844 |
| D4297 | 2026-12-25 | worker-slip | the host test of the 64-bit division ran more instructions than the common IR interpreter allows a linux_user program | test | #1841 |
| D4298 | 2026-12-25 | tooling | the two roots of the linked riscv32 core were not in riscv32-roots-compile, and 18 exemption rows of the kernel source coverage check said that no recorded compile reads files which riscvcheck compiles; allcheck would have failed at its last step, and CI, which skips riscvcheck, would have named the uncompiled roots | build check | #1841,#1563,#1973 |
| D4299 | 2026-12-25 | worker-slip | the new controls of riscv32-core-qemu put their symlink trees under kernel/build, whose link back to kernel/build made the next dune build of the checkout fail | test | #1563 |
| D4300 | 2026-12-25 | tooling | run_riscv32_core_qemutest.py compiles every image and then takes the vCPU lease, which runs the script again from its start: every image is compiled twice, the second time under the lease | build check | #2486,#1563,#1841 |
| D4301 | 2026-12-25 | tooling | scripts/ext2_host.py gives its program the image as fd 3 but named only the original descriptor in pass_fds, so subprocess closed fd 3 again whenever the caller already held one (make under time -o) and linuxcheck failed | test | #1563 |
| D4302 | 2026-12-25 | kernel | the neutral boot prologue logged "takibi kernel: EL1" on every architecture, riscv32 among them | test | #2434,#1841 |
| D4303 | 2026-12-25 | kernel | on a hart without ASID bits (takibi-hardware) mmu_asid_bits gave the ASID allocator a width of 0, so no number existed, every process start asked for a rollover and called itself again until the stack overwrote the process pool in .bss | test | #1628,#1841 |
| D4304 | 2026-12-25 | worker-slip | the worker started a QEMU boot in the same command that printed the land lease as held, against the instruction to start nothing then | none | #1628 |
| D4305 | 2026-12-25 | compiler | a RegionPool stepped its words by 8 bytes while its struct packs usize fields, so on riscv32 its lock-free walk found no slot and its generation was written past the struct | test | #2420 |
| D4306 | 2026-12-25 | kernel | the globals of /dev/fb0 on riscv32 (window, ready flag, base and mapped size) were plain mutable words, written at boot and read by every system call | type system | #1563,#2418 |
| D4307 | 2026-12-25 | kernel | the takibi-hardware SoC keeps its DTB in the flash window, which the riscv32 kernel's page tables did not map: the first DTB read with Sv32 on would have faulted | test | #1844,#1628 |
| D4308 | 2026-12-25 | compiler | the generated riscv32 trap entry relied on dispatch to return with interrupts masked, but the kernel's dispatch opens them: an interrupt between the write of sepc and sret would resume elsewhere | build check | #1844 |
| D4309 | 2026-12-25 | worker-slip | four accessors for /dev/fb0 were added to fb.tkb while resolving a rebase conflict; the bare framebuffer image never calls them | compiler lint | #1563 |
| D4310 | 2026-12-25 | kernel | AT_PHDR was the start of the user window plus e_phoff, which is right only for a program whose first segment starts there at file offset 0; a program linked at 0x40010000 would have been given an address without a mapping | test | #2495 |
| D4311 | 2026-12-25 | worker-slip | two new lines of elf32_validate passed for another reason than their names say: the address of one was not congruent with its offset, and the ET_REL file lay below the user window | test | #2495 |
| D4312 | 2026-12-25 | worker-slip | the riscv32 core runner waits for a line that a new assembly program prints, and the check of host-side log expectations reads strings of Takibi files only | build check | #2495 |
| D4313 | 2026-12-25 | kernel | the static stacks of the linked riscv32 kernel had no guard pages: the linker scripts laid out arm64's runs, but the Sv32 identity mapped every page, so an overflow wrote into .bss without a fault | test | #2501,#1841 |
| D4314 | 2026-12-25 | kernel | the riscv32 trap entry stored its frame through sp without a look at it: with sp in a guard page the store trapped in the entry itself, again and again, until sp was below the page, so the guard of a process stack wrote over what lies there instead of reporting | test | #2501,#1844 |
| D4315 | 2026-12-25 | worker-slip | the first form of the control without guard pages turned one comparison round, and the subtraction after it wrapped: it unmapped pages of .bss instead of no page, and the kernel died before the overflow | test | #2501 |
| D4316 | 2026-12-25 | worker-slip | the new waitid arm of the dispatcher read its argument registers where it used them and not in bindings with Linux's names, so nothing compared them with Linux's order | build check | #1563 |
| D4317 | 2026-12-25 | worker-slip | waitid's branches inside the dispatcher's wait4 arm grew the dispatcher's frame by 112 bytes, and the deepest arm64 call path went 224 bytes over its stack budget | build check | #1563 |
| D4318 | 2026-12-25 | worker-slip | two planted controls of the riscv32 fork and signal tests took away more than their rule: a leaf without its valid bit stopped every fork, and so did a fork without device leaves once each process had one | test | #1563 |
| D4319 | 2026-12-25 | kernel | the slide viewer copied and summed a line of the picture byte by byte through its uncached mapping of /dev/fb0, 173120 accesses a slide, and its line buffer shared a slot of the SoC's direct-mapped data TLB with the file's pages | none | #1628 |
| D4320 | 2026-12-25 | kernel | the riscv32 syscall table listed statx (291), but no arm of the dispatcher answered it, so a program that asks for a file's size got ENOSYS; rv32 has no fstat to fall back on | test | #1563 |
| D4321 | 2026-12-25 | worker-slip | the new statx arm grew the dispatcher's frame by 32 bytes, and the deepest arm64 call path went over its stack budget, as with waitid (D4317) | build check | #1563 |
| D4322 | 2026-12-25 | worker-slip | the test of the viewer's line copy kept a shared borrow of the file across a raw pointer to it, and ran more than the interpreter's 1000000 instructions | build check | #1628 |
| D4323 | 2026-12-25 | worker-slip | the lines that the new riscv32 test programs put together were not named in the list of lines that no kernel literal holds, so langcheck was red | build check | #1563 |
| D4324 | 2026-12-25 | kernel | riscv32's entry.S cleared .bss alone and took its stacks as they were, while the count that says whether preemption is off lives in the 16 bytes above each static stack, outside .bss; on the board, whose RAM is not 0 at power-on, the first blocking lock found a count that was not 0 and stopped the kernel | build check | #2514 |
| D4325 | 2026-12-25 | worker-slip | the function that makes the riscv32 lanes' starting RAM kept its bytes in a functools cache, which scripts may use only through source_scan.py, so langcheck was red | build check | #2514 |
| D4326 | 2026-12-25 | compiler | slice_copy and zero_fill were lowered to a loop of one load and one store per element whatever the length and alignment, so that byte copies were two fifths of the riscv32 kernel's instructions while slides were shown | test | #2517 |
| D4327 | 2026-12-25 | worker-slip | the first version of the word loops' unit test looked for an LLVM value name with a guessed number, so it failed on the right code | test | #2517 |
| D4328 | 2026-12-25 | worker-slip | the new native test range_words calls an assembly function, which the IR interpreter refuses, and was not in the list of such programs | build check | #2517 |
| D4329 | 2026-12-25 | compiler | the generated riscv32 trap entry asked the interrupted sp whether the trap came from U, so a program that trapped with sp 0 was taken for the kernel and its tp for the hart id; one system call stopped the kernel | test | #2063 |
| D4330 | 2026-12-25 | compiler | a riscv32 trap entry left sstatus.SUM set, so a handler that interrupted a user copy ran with user pages open | build check | #2065 |
| D4331 | 2026-12-25 | compiler | a riscv32 exception restore left a load reservation of the interrupted context to the hardware, which need not end it | build check | #2064 |
| D4332 | 2026-12-25 | compiler | the rule against restoring IRQs under a masking guard knew only msr_daifclr_irq, so on riscv32 it never fired | type system | #2228 |
| D4333 | 2026-12-25 | worker-slip | the common IR test for RISC-V interrupt states unmasked under a live guard, which the new rule refuses | test | #2228 |
| D4334 | 2026-12-25 | worker-slip | a control of the riscv32 core lane found a function by a hand-written header pattern, which scripts may do only through source_scan.py | build check | #2063 |
| D4335 | 2026-12-25 | compiler | LLVM 20's RISC-V back end multiplied by 2^32 - 2^k as a shift by 32 when ConstantHoisting had hidden the constant from the folds before it; every u64 multiplication holds such parts | test | #2155 |
| D4336 | 2026-12-25 | kernel | fdt.tkb cast addresses and sizes of the DTB to a 32-bit usize, so RAM, reservations and devices above 4 GiB were read at the low half of their address, and RAM that ends at 4 GiB was refused | test | #2201 |
| D4337 | 2026-12-25 | kernel | the boot seed's two u64 words were kept as usize, so on riscv32 half of the seed was dropped and the TCP key was weaker | test | #2201 |
| D4338 | 2026-12-25 | kernel | setitimer counted microseconds in usize, which end after 4294 s on riscv32: a longer timer rang early and getitimer reported it shortened | test | #2206 |
| D4339 | 2026-12-25 | kernel | four rows of the rv32 syscall table (dup, tkill, tgkill, getrandom) named canonical numbers that no dispatcher arm answers | build check | #2516 |
| D4340 | 2026-12-25 | not-a-defect | riscv32 core lane: 67 pages stay live after the first reset of the process table; 60 are 15 chunks that the record pool keeps and 7 the parked stack | none | #2432 |
| D4341 | 2026-12-25 | worker-slip | a change of trap.tkb and user_entry.S left the riscv32 kernel harness behind: two linker symbols it did not define, and a control whose anchor held the old indentation | build check | #2511 |
| D4342 | 2026-12-25 | compiler | loads and stores of a struct packed field were emitted with the alignment of the field's type, whatever its offset: riscv32 took lw at odd addresses, and so did AArch64 code that runs with the MMU off | compiler lint | #2160 |
| D4343 | 2026-12-25 | compiler | the address of a misaligned field of a struct packed, a slice of its array and an atomic on it were ordinary pointers and slices, which promise their type's alignment | type system | #2160 |
| D4344 | 2026-12-25 | kernel | the four user word functions cast the program's address to *u32 or *u64, so riscv32 used lw and sw there; hardware without misaligned access traps in S-mode, and the kernel stops | test | #2531 |
| D4345 | 2026-12-25 | kernel | dup had no arm in the dispatcher, so the call answered ENOSYS | test | #2530 |
| D4346 | 2026-12-25 | kernel | readv and writev read each iovec field with the u64 function, so on riscv32 the length had the next element's address in its upper half and the last element was EFAULT | test | #2537 |
| D4347 | 2026-12-25 | worker-slip | two steps of the new riscv32 records test expected the wrong thing: a 1000 ns sleep on an image without a tick, and file types in a directory of an ext2 image that stores none | none | #2531 |
| D4348 | 2026-12-25 | worker-slip | the core lane asked QEMU for the framebuffer at the line that a control waits for, and the plugin had ended QEMU with that line | none | #2531 |
| D4349 | 2026-12-25 | kernel | every 1 KiB block of a file read copied the group descriptor, the inode's table block twice and up to two pointer blocks out of the block cache again | test | #2521 |
| D4350 | 2026-12-25 | worker-slip | a new kernel file was in no list of files whose unused functions are checked, the build failed, and the measuring script then ran the kernel of the build before | build check | #2521 |
| D4351 | 2026-12-25 | worker-slip | a kernel build was started while a land held the lease, because the chain printed the lease status and did not test it | none | #2521 |
| D4352 | 2026-12-25 | kernel | pselect6 counted a descriptor set in 64-bit words and read its last argument as two of them; on rv32, whose unsigned long is 4 bytes, a set with an odd last word would have been read and written 4 bytes too far, once the number was served there | test | #1979,#1563 |
| D4353 | 2026-12-25 | kernel | the pselect6 arm and the larger user ranges of main, and the exec source record of the riscv32 line, together made the deepest path of the RPi5 debug kernel 10240 bytes, 32 over its budget | build check | #1979,#1563 |
| D4354 | 2026-12-25 | test | the control of the rv32 syscall table took canonical number 72 for one that no arm serves, and main serves it since pselect6 | build check | #1979,#2516 |
| D4355 | 2026-12-25 | test | the control that leaves the user-access window open replaced a plain assignment in the riscv32 kernel probe, which became an atomic store when the line was joined with main | test | #2065 |
| D4356 | 2026-12-25 | compiler | the address of a field behind *io Struct, a decayed register array, a cast of the pointer and a copy of the whole struct had types without io, so stores to registers could be merged or dropped | type system | #2525 |
| D4357 | 2026-12-25 | compiler | constants, array sizes, range bounds and folds used OCaml's 63-bit int without an overflow check, so 2^32 * 2^32 was 0 and a bound of 2^32 * 2^32 + 4 was 4 | type system | #2439 |
| D4358 | 2026-12-25 | compiler | a literal of more than 64 bits, a constant step above a 64-bit type and an enum value outside its base were cut without a word | type system | #2439 |
| D4359 | 2026-12-25 | compiler | min and max of a composed operand gave a result without a range, so the range asked of the result was asked of each operand | test | #2440 |
| D4360 | 2026-12-25 | compiler | a fold knew literals and constants and not the value of an immutable let, and the second check of a function computed the range of a + 1 from the settled range of a | test | #2441 |
| D4361 | 2026-12-25 | compiler | unify did not ask whether both sides are the same open type variable, so a + a for let a = 3 was an infinite type | test | #2441 |
| D4362 | 2026-12-25 | compiler | sizeof of a generic instance in a const said not implemented yet and named a closed issue | test | #2438 |
| D4363 | 2026-12-25 | worker-slip | two new tests held on one setting only: one compared the text up to the line end, which a debug location follows in the shuffled run, one needed a 64-bit usize | build check | #2439 |
| D4364 | 2026-12-25 | compiler | an affine value read from a global, an element, or through a reference or pointer was moved, but only a part of a local remembers that it is gone, so one handle was released twice | type system | #2104 |
| D4365 | 2026-12-25 | compiler | the rule that a place_borrow arm cannot use its array looked for the array's name only, so a second parameter that names the same array filled the element and the linear value was lost | type system | #2251 |
| D4366 | 2026-12-25 | compiler | a constant's name in a static index list bound a new static name, so T[SIZE] accepted every index | type system | #2519 |
| D4367 | 2026-12-25 | compiler | a guarded array as [lo..<hi] was accepted for a slice parameter that is not a borrow, which SPEC.md refuses | type system | #2313 |
| D4368 | 2026-12-25 | compiler | a cast from bytes to a pointer over a no_copy, guarded_by or publish record needed no unsafe, although the opposite cast did | type system | #2391 |
| D4369 | 2026-12-25 | worker-slip | the first form of a returned guarded_ref address let one guard give two live exclusive references, because the borrow list dropped a place of the struct when only the guard was named as authority | type system | #2509 |
| D4370 | 2026-12-25 | worker-slip | WORDS.md was not generated again after a row was added to lib/language_words.ml | build check | #2509 |
| D4371 | 2026-12-25 | kernel | virtio-net kept the address of the RX used ring that it had given to the device, and DDB's stopped-machine look read memory through it as a CPU address; right only while the bus has no offset | type system | #2494,#1171 |
| D4372 | 2026-12-25 | compiler | an assignment to a field of the value of `unsafe { ... }` was an internal BUG error, because the place check knew the result of a call as a temporary but not that of an unsafe block | test | #2158 |
| D4373 | 2026-12-25 | worker-slip | two files gained an unsafe site and their rows in scripts/trusted_modules.tsv were not raised with it, so langcheck of the closing set was red | build check | #2158 |
| D4374 | 2026-12-25 | worker-slip | the exception access control named an old message for its planted alias of a published record, which the kernel compiled with the global protection rule refuses earlier by another one | build check | #2138 |
| D4375 | 2026-12-25 | tooling | check_slot_pool_entries.py used 1.7 s of its 2.0 s CPU budget alone, so a busy host turned langcheck red with the check itself passing; it blanked each file twice and searched every body again for each name | build check | #1328 |
| D4376 | 2026-12-25 | compiler | match arms and enum case values were OCaml ints, so an arm from 2^62 on was refused, 0xFFFFFFFFFFFFFFFF at i32 was accepted as -1 and -0xFFFFFFFFFFFFFFFF was 1 | type system | #2529 |
| D4377 | 2026-12-25 | compiler | a counted enum value was one more than an OCaml int and never compared with the base, so B after A = 255 was 0 in a u8 enum | type system | #2529 |
| D4378 | 2026-12-25 | compiler | the LLVM binding of DIBuilder createEnumerator takes a 32-bit value, so a debugger showed enum cases from 2^31 on with a wrong value | test | #2529 |
| D4379 | 2026-12-25 | compiler | a type name in a pointer, reference, slice or extern result was never looked up, so fn f(p: *Nope) compiled | test | #2461 |
| D4380 | 2026-12-25 | compiler | void was accepted where a value needs storage, and LLVM died with signal 11 on its size | test | #2074 |
| D4381 | 2026-12-25 | compiler | the lexer had no arm for a character that starts no token and raised Failure for an unterminated string or comment | test | #1756 |
| D4382 | 2026-12-25 | compiler | the lowering to the common IR entered a global in its table before it lowered the value, so let a: u32 = a; looked itself up without end | test | #2461 |
| D4383 | 2026-12-25 | compiler | init_links looked up its first argument among the parameters with List.assoc and raised Not_found for another name | test | #2461 |
| D4384 | 2026-12-25 | compiler | the frame offsets of LLVM are signed 32-bit numbers, and a local above that size ended in LLVM ERROR or in a compile without end | test | #2461 |
| D4385 | 2026-12-25 | compiler | the occurs check of the unifier had a wildcard arm and answered false for a refined type, so x = x & 1 with x of unknown width made a cyclic type and the compiler did not end | type system | #2461 |
| D4386 | 2026-12-25 | compiler | a struct that holds itself by value was refused by the code generator only, and the walks of the checker over its fields did not end | test | #2461 |
| D4387 | 2026-12-25 | compiler | the built-in Place(T) names its parameter T, and a type T of the program was taken for it | type system | #2461 |
| D4388 | 2026-12-25 | compiler | a plain match on an enum put each case in a table without a test, so two arms of one case ended in invalid LLVM IR | test | #2224 |
| D4389 | 2026-12-25 | compiler | two cases of an enum could have one value, and a match that lists both ended in invalid LLVM IR | test | #2073 |
| D4390 | 2026-12-25 | compiler | arithmetic, indexing and slicing on *void reached the code generator, which has no size for void: invalid LLVM IR | test | #2461 |
| D4391 | 2026-12-25 | compiler | the instances of a generic struct that names a larger one of itself were made without end | test | #2461 |
| D4392 | 2026-12-25 | compiler | errors of the monomorphizer, the type conversion and the code generator were raised without a position, so their messages named no file and no line | test | #1873,#2461 |
| D4393 | 2026-12-25 | compiler | a store or a copy of a whole large array is one LLVM store per element, and compile time grows with the square of the size | none | #2549 |
| D4394 | 2026-12-25 | compiler | a plain field of a per-CPU element could be borrowed as a reference, pointer or slice inside its preempt_off block, although an interrupt handler or a nested block has the same element, so two exclusive references could exist | type system | #2182 |
| D4395 | 2026-12-25 | worker-slip | a new kernel file and its test program were committed without the unused-function list, the entry-point row of the use list and the test text ceiling, and a new helper had a shift that only the 32-bit compile refuses | build check | #2182 |
| D4396 | 2026-12-25 | compiler | an nmi function could reach, also through other functions, a function that declares a lock class without `locks`, the save of the interrupt mask, and a writer of a two-word 64-bit cell; only a build check on the call graph refused them | type system | #1937 |
| D4397 | 2026-12-25 | compiler | a plain per-CPU field that an interrupt function uses too could be read or written with only preemption off, so a tick could change it between two accesses; no visible effect was found | type system | #2182 |
| D4398 | 2026-12-25 | tooling | the model row that pins the order of the IRQ-off profiling hooks named functions that no longer hold that order after a refactoring, so its stamp would have pinned nothing | none | #2182 |
| D4399 | 2026-12-25 | worker-slip | the steps of #2182 were committed with a raw source position read, a per-CPU array and a frame seam that no list named, one LF line in a CRLF expectation and a control whose anchor text was gone | build check | #2182 |
| D4400 | 2026-12-25 | tooling | six linux_user programs compile kernel/lib/task_mutex.tkb through locked_cell.tkb and their make rules did not name it, so an incremental build kept old objects | build check | #2158 |
| D4401 | 2026-12-25 | worker-slip | three tests of #2182 and the list of tests with plain globals were written on two branches, so the join had new plain globals in a listed test, a stale row and one test name used twice | build check | #2158 |
| D4402 | 2026-12-25 | compiler | a byte view of a struct with padding was accepted through a raw pointer, of a slice element and of a global, and read bytes that nothing wrote | type system | #2481 |
| D4403 | 2026-12-25 | compiler | a struct with align(N) as the payload of a variant or a part of a tuple lost its alignment, and sizeof had two values | build check | #2075 |
| D4404 | 2026-12-25 | compiler | a local pointer that was never assigned counted as assigned after zero_fill(p) or as an out argument | type system | #2481 |
| D4405 | 2026-12-25 | compiler | the memory copy of an array field of a publish record stated an undefined alignment, another number in each run | test | #2075,#2451 |
| D4406 | 2026-12-25 | worker-slip | the first form of the repair of #2075 gave the result slot of a tuple the declared align(2) of a part, below the 4 that the tuple needs | test | #2075 |
| D4407 | 2026-12-25 | compiler | an interrupt mask saved in a plain integer could be given back under a guard of the mask that was taken after the save, which unmasks interrupts while the guard counts as proof that they are masked; no kernel site did it | type system | #2472 |
| D4408 | 2026-12-25 | compiler | an nmi function could unmask interrupts, so an ordinary interrupt could run on top of the section that the handler interrupted; no kernel handler did it | type system | #2560 |
| D4409 | 2026-12-25 | tooling | nothing held the function that the debug stop's interrupt enters to nmi: with another word it compiled, and irq_count_record ran on the same way without the word | build check | #2560 |
| D4410 | 2026-12-25 | worker-slip | sixteen test programs of #2182 and the rule against plain globals in unit tests were written on two branches, so the join had a plain mutable global in each | build check | #2182 |
| D4411 | 2026-12-25 | compiler | a constant's name in a function's `where` clause was taken for a static name, so the function had a condition that no caller could satisfy | type system | #2519 |
| D4412 | 2026-12-25 | compiler | a protocol that named a constant as an index was refused only if the program reached the generated function, and not at all where it was the protocol's own parameter | type system | #2519 |
| D4413 | 2026-12-25 | kernel | xHCI's device context base address array was aligned to 64 bytes and 520 bytes long, so a relayout could let it cross a 4 KiB page, which xHCI 1.2 table 6-1 forbids; no linked image did | type system | #2550 |
| D4414 | 2026-12-25 | tooling | the frame API check reads functions with a body only, so an extern fn of a mint file that returns an address was not seen | build check | #2137 |
| D4415 | 2026-12-25 | worker-slip | two planted programs of the process phase check called an extern without unsafe after the new rule, so they were refused for another reason than the check wants | build check | #2137 |
| D4416 | 2026-12-25 | worker-slip | the stop symbolizer named kernel_invariant_stop_with_frame, the new inlined wrapper, for the function that stopped in a debug build | test | #2137 |
| D4417 | 2026-12-25 | worker-slip | the list of files that the unit tests read lost virtio_net.tkb though three tests still read it; the branch's own run passed on the copy that an earlier build had left in _build | test | #2550 |
| D4418 | 2026-12-25 | tooling | after a rebase two rows named other rows of their branch by the ids from before the renumbering, which are the ids of other rows now | test | #2566 |
| D4419 | 2026-12-25 | compiler | the interrupt rule for plain per-CPU fields asked only for masked interrupts, so a field shared with an nmi function was accepted | type system | #2562 |
| D4420 | 2026-12-25 | kernel | the debugger's stop request read address, generation and live bit of the scheduler's two handles, which must agree, and could come between their stores; the generation check then refused the handle and DDB showed no process, never a wrong one | type system | #2562 |
| D4421 | 2026-12-25 | tooling | check_rpi5_set_kernel_byte_controls.py used 1.2 s of CPU alone and over 2 s beside other builds, its budget; about 700 short processes, many of them equal in each case | build check | #2559 |
| D4422 | 2026-12-25 | tooling | check_lease_before_deadline.py parsed every Python file of scripts/ and used over 2 s of CPU beside other builds | build check | #2524 |
| D4423 | 2026-12-25 | tooling | slowcheck_model_job_budget.py skipped the prerequisites of modelcheck by name, and a later one ran the compiler, so slowcheck failed in a fresh worktree | build check | #2526 |
| D4424 | 2026-12-25 | tooling | rpi5_jtag_reset.sh ended with status 1 and no message when an OpenOCD log had no mode line, because grep found nothing under pipefail | test | #2559 |
| D4425 | 2026-12-25 | test | test/dune lost virtio_net.tkb, which three compiler cases read, so make test failed in a worktree without an older build | build check | #2550 |
| D4426 | 2026-12-25 | worker-slip | a new control of check_execution_state_publication.py replaced a statement together with its indentation, so it failed on a relaid source | build check | #2562 |
| D4427 | 2026-12-25 | kernel | the deepest path of both debug kernels had used up its stack budget: a copy of the whole used ring passed through three frames, a landing copied the root's record to read one word, and each named local of the dispatcher's arms had a slot in the frame under every call | build check | #2561 |
| D4428 | 2026-12-25 | docs | docs/MEMORY_SAFETY_CONTRACT.md said that the dispatcher writes to the user in 13 places; the source had nine | none | #2561 |
| D4682 | 2026-12-25 | tooling | the IR interpreter copied the padding of a struct with its value, so a byte read of the target's padding was not reported after a copy, a call result or a by-value argument | test | #2468 |
| D4683 | 2026-12-25 | compiler | the view that region_probe_held answers stayed usable after the pool lock was released, so a record could be read while another CPU freed its slot; no kernel site did | type system | #2140 |
| D4684 | 2026-12-25 | compiler | region_pool_grow took a chunk at any address, and a pool reaches its words by atomics, which fault off their alignment | type system | #2444 |
| D4685 | 2026-12-25 | compiler | a pool rounded its first record up to 16 whatever the alignment of the record type, so an align(64) record was handed out off its alignment | test | #2444 |
| D4686 | 2026-12-25 | compiler | a pool whose chunk is shorter than one record compiled, and every allocation then failed at run time | type system | #2540 |
| D4687 | 2026-12-25 | compiler | a riscv32 region pool refused every allocation for good after 16383, because its generation had only 14 bits of a 32-bit word that also holds the state and the pins | test | #2421 |
| D4688 | 2026-12-25 | kernel | the SoC platform with no network kept its answer in a mutable word that no code read; a comment kept it because every kernel global was to be a cell | build check | #2418 |
| D4689 | 2026-12-25 | tooling | the global protection and unread-global checks read the riscv32 harness kernels but not the four roots of the linked core nor the three bare ones, which came later, so five globals were in no checked table | build check | #2418,#2138 |
| D4690 | 2026-12-25 | tooling | the allowed-caller table was applied to the arm64 kernels only, so 36 callers of guarded functions in riscv32 roots had no row | build check | #2489 |
| D4691 | 2026-12-25 | kernel | the trap path of the riscv32 harness served interrupts and system calls in one function that was not declared interrupt, so no rule for interrupt functions applied to it | type system | #2563 |
| D4692 | 2026-12-25 | worker-slip | two checks refused the first form of this work: one walked the kernel tree by itself instead of through the shared list, and the reviewed callers of mmu_activate_root are also named in check_root_held_entries.py | build check | #2489,#2418 |
| D4693 | 2026-12-25 | tooling | the shared list of kernel sources walked kernel/build and then dropped what it found, so every source check slowed with the size of the build output, and one went over its CPU budget in a worktree with 225000 build files | build check | #2418 |
| D4720 | 2026-12-25 | tooling | 45 of the 131 native programs compiled a kernel file that their Makefile rules did not name, atomic_word.tkb most often, so an incremental linuxbuild kept objects of the old file | build check | #2508 |
| D4721 | 2026-12-25 | tooling | the deps.d of ext2_host named the temporary object that its recipe compiles to, so a make that includes the file would take no prerequisite from it, in silence | build check | #2508 |
| D4722 | 2026-12-25 | worker-slip | a new build check ran ocamlc without the row that says where CI gets it | build check | #2450 |
| D4723 | 2026-12-25 | worker-slip | the new source reader links compiler-libs, which the map from library to opam package did not know | build check | #2450 |
| D4724 | 2026-12-25 | worker-slip | kernelbuild-check runs the trust ledger check now, and the scan of what a lane runs followed the name of land.sh in it, so every lane seemed to use the same ports | build check | #2409 |
| D4760 | 2026-12-25 | compiler | the allowed-caller table walked every compiled function once for each of its rows to find test doubles, 55 million words in the compile of the QEMU kernel | build check | #2489 |
| D4761 | 2026-12-25 | compiler | the lists of the interrupt mask instructions were made again at each question, which the mask rules ask at every call of a program, 48 million words in the compile of the joined QEMU kernel | build check | #2228 |
| D4762 | 2026-12-25 | compiler | an extern function could carry a fixed DMA token behind & or &mut, or inside an indexed owner struct | type system | #2568 |
| D4763 | 2026-12-25 | compiler | an extern function could take or return the CPU authority and per-CPU storage | type system | #2568 |
| D4764 | 2026-12-25 | compiler | a register block (io struct) was accepted as a variant payload, and a variant that holds io storage could be copied | type system | #2568 |
| D4765 | 2026-12-25 | compiler | a key given twice in exception_entry or exception_restore was accepted and the last one won | type system | #2218 |
| D4766 | 2026-12-25 | compiler | an exception_entry name with a second body ended in an assembler error without file and line | type system | #2452 |
| D4767 | 2026-12-25 | compiler | a legal frame order that puts a q register at an offset ldr cannot encode ended in an assembler error | test | #2205 |
| D4768 | 2026-12-25 | compiler | a generic struct could repeat a parameter or a field, and share its name with another declaration | type system | #2452 |
| D4769 | 2026-12-25 | compiler | a value argument of a generic struct was not compared with the type of its parameter | type system | #2452 |
| D4770 | 2026-12-25 | compiler | a second _ was accepted in an enum and in a match on an enum | type system | #2452 |
| D4771 | 2026-12-25 | compiler | two _ arms in ensures match result: the callee was held to the first and the caller believed the second, so uninitialized memory could be read | type system | #2452 |
| D4772 | 2026-12-25 | compiler | a protocol could name a parameter twice or like its region base, and some repeated names were reported in the generated source | type system | #2452 |
| D4773 | 2026-12-25 | compiler | model cells 9223372036854775809 was accepted as 1 | type system | #2452 |
| D4774 | 2026-12-25 | compiler | the first value of a protocol state field was not compared with its type | type system | #2452 |
| D4775 | 2026-12-25 | compiler | a lockword value wider than the riscv32 word was accepted | type system | #2452 |
| D4776 | 2026-12-25 | compiler | a use below a module declaration was ignored without a message | type system | #2452 |
| D4777 | 2026-12-25 | worker-slip | the count of match arms fell and its record was not renewed before make allbuild | build check | #2452 |
| D4800 | 2026-12-25 | compiler | a match arm outside the declared range of its value was accepted | type system | #2452 |
| D4801 | 2026-12-25 | tooling | the stack depth check counted the frame of every generic function as 0 bytes | build check | #2446 |
| D4802 | 2026-12-25 | compiler | a debug build gave each local of disjoint blocks a stack slot of its own | build check | #2567 |
| D4803 | 2026-12-25 | compiler | gdb printed the wrong one of two locals with the same name in two arms | test | #2567 |
| D4804 | 2026-12-25 | tooling | the check of the process stack release refused a spill relative to the frame pointer | test | #2567 |
| D4805 | 2026-12-25 | worker-slip | a commit was made before its new unit test had run, and the test was red | none | #2446 |
| D4806 | 2026-12-25 | worker-slip | an edit script stopped at its first step and the lanes ran on the old code | none | #2567 |
| D4807 | 2026-12-25 | worker-slip | the records were committed although the ledger check had refused a row with found_by design; the commit was amended | build check | #2567 |
| D4820 | 2026-12-26 | kernel | the joined riscv32 line and main made the deepest path of the RPi5 debug kernel 10336 bytes, 128 over its budget: both had lengthened exec's path, and the merged exec kept a ProcessImageSourceState in the caller's frame below it | build check | #1563,#2091 |
| D4821 | 2026-12-26 | worker-slip | the join of the riscv32 line left /dev/fb0 out of main's three new matches over the kinds of a descriptor, and git reported no conflict | type system | #1563,#2376,#2433 |
| D4822 | 2026-12-26 | test | the program that riscv32-core-qemu runs by its path expected an empty environment, and main's execve passes one | test | #2091,#1563 |
| D4823 | 2026-12-26 | test | main's host program of the block store declares task_mutex_acquire with *TaskMutex, and the stack's lock takes &TaskMutex | type system | #2369,#2158 |
| D4824 | 2026-12-26 | worker-slip | a conflict in the clock_gettime arm was resolved to the side that does not name the two arguments, which main's order check wants | build check | #2561 |
| D4825 | 2026-12-26 | tooling | three ledger rows of the riscv32 line named other rows by ids from before two renumberings, so D3644, D3827 and D4042 were rows of other defects | none | #2566 |
| D4826 | 2026-12-26 | tooling | the rebase helper appended the branch trust entry again with the reasons for the built raw sites and without their counts, so the built kernels were over the last recorded count | build check | #2409 |
| D4920 | 2026-12-26 | hardware | takibi-hardware's Linux image unpacks its initramfs with bzip2, which takes about 3.6 MB of the 8 MiB for its blocks, and has six decompressors: the configuration names gzip alone as off and tinyconfig leaves the others on | none | #2588 |
| D4960 | 2026-12-26 | kernel | the lock sampler that runs from boot is stopped only by the test boot's report, so the riscv32 images and the arm64 production images sampled every unlock for ever; on riscv32 13 percent of the instructions of a slide | compiler lint | #2591 |
| D4961 | 2026-12-26 | tooling | the slides board check read the serial port in blocks that wait for the port's whole timeout, so its delay from key to line was rounded up to steps of 50 ms | none | #2591 |
| D4962 | 2026-12-26 | kernel | the write count that the read-ahead run is checked against was summed over every core's 64 buckets, 256 atomic loads at each block read | test | #2591 |
| D4963 | 2026-12-26 | kernel | every descriptor lookup asked for the process's context, which pins and unpins it, and then pinned it again; the walk to the descriptor's block did the same with each block | test | #2591 |
| D5080 | 2026-12-26 | kernel | mmap refused MAP_FIXED for a shared mapping and took no address hint, so a program that places shared memory got EINVAL or another address | test | #1150 |
| D5081 | 2026-12-26 | kernel | a syscall whose buffer lay on a stack page not touched yet answered EFAULT where Linux grows the stack, so the getcwd of ash's first prompt failed | test | #1170 |
| D5082 | 2026-12-26 | kernel | every path and execve argument was copied through a buffer of 256 bytes, and a longer one was ENOENT or E2BIG though the file was there | test | #2120 |
| D5083 | 2026-12-26 | kernel | openat heeded O_CLOEXEC for devices alone, so a file or a directory opened with it stayed open across execve | test | #1728 |
| D5084 | 2026-12-26 | kernel | wait4 for a pid that was reaped slept when the caller had another live child: the pid counted as known because it was the last one reaped, and the block asked for any live child | test | #1730 |
| D5085 | 2026-12-26 | kernel | wait4 for a pid that is no child was EINVAL where Linux says ECHILD; WNOHANG without any child is still 0, and pid 0 and __WALL are still refused, so the issue stays open | test | #2150 |
| D5086 | 2026-12-26 | kernel | the check before a block saw only signals with a handler, so a thread went to sleep on a pending signal that ends the process | none | #1736 |
| D5087 | 2026-12-26 | kernel | after an ASID rollover the core that ran a thread kept the old number while another core gave the same address space a new one, so a TLBI by the recorded number missed the first core's entries | model check | #2373 |
| D5088 | 2026-12-26 | kernel | the deadline of a timed futex wait stayed in the record, and the thread's next wait for a signal without a timeout ended with it | test | #2374 |
| D5089 | 2026-12-26 | kernel | a tick counted for membarrier with a relaxed add, and nothing ordered the interrupted thread's stores before it: exception entry is no barrier on Arm | build check | #2375 |
| D5090 | 2026-12-26 | kernel | the check of a syscall's buffer and mprotect outside the mmap region read a descriptor that another thread's copy-on-write had emptied for a moment, and answered EFAULT or EINVAL for a valid range | none | #2372 |
| D5091 | 2026-12-26 | kernel | a store of a thread that met a write-protected page which another thread had dropped meanwhile was SIGSEGV, where Linux looks again | none | #2372 |
| D5092 | 2026-12-26 | kernel | dup3 closed its target in one hold of the descriptor table and filled it in another, so another thread's open could take the number | test | #2601 |
| D5093 | 2026-12-26 | kernel | a descriptor block without a page was reported as a full table, so dup and F_DUPFD answered EMFILE where Linux says ENOMEM | none | #2372 |
| D5094 | 2026-12-26 | kernel | mmap of a file took any file map for its own when it looked again after the read, and mmap of the framebuffer changed descriptors with no hold of the maps | none | #2372 |
| D5095 | 2026-12-26 | kernel | setting an action that ignores a signal cleared it from the process only, so one that tgkill had sent to a thread stayed pending | test | #2375 |
| D5096 | 2026-12-26 | kernel | a thread kept the mark of a signal that another way had taken, and its next futex wait could answer EINTR with no handler run | none | #2375 |
| D5097 | 2026-12-26 | kernel | execve kept the address that set_tid_address had named in the old image, and the exit wrote a zero there in the new one | none | #2373 |
| D5098 | 2026-12-26 | test | the rollover lane asked for one ASID in every core that runs a process, but the boot's fixtures run on core 0 alone, so no thread was installed beside another and the check could not fail | test | #2373 |
| D5099 | 2026-12-26 | test | the control of the rollover driver read the compiler's struct table, so it failed in a tree without a build | build check | #2373 |
| D5100 | 2026-12-26 | test | four faults of riscv32-core-qemu-controls were planted by a kernel text that #2613 to #2616 had changed, so the controls stopped at the first one and tested nothing | build check | #2372 |
| D5101 | 2026-12-26 | test | the fake java of slowcheck_run_tlc.py made its ready file before the text was in it, and the parent could read an empty directory name and report a leak | test | - |
| D5102 | 2026-12-26 | model | OneNumber came into AsidRollover's Safety, and the table still expected Apalache to find nothing for nokeep, which breaks it at 4 steps | test | #2373 |
| D5103 | 2026-12-26 | tooling | the CPython canary runner lost 10 s after every command: it looked for the shell's prompt behind the newline that ends the status marker, and the prompt's pattern needs that newline, so the wait always ran into its limit | test | #2367,#1711 |
| D5104 | 2026-12-26 | tooling | fixture_sources.py collect stopped for every new pin: gitlab.alpinelinux.org answers git with a page for browsers, five APKBUILDs have forms that the script refused, and the URL of one upstream archive is gone | test | #1533,#1711 |
| D5105 | 2026-12-27 | tooling | the intermittent check read the first 2000 issues of 2660, so the six oldest issues of its table were reported as not returned by GitHub and every land was red | test | #2712 |
| D5120 | 2026-12-27 | kernel | on arm64 AT_PHDR was the start of the user window plus e_phoff, which is wrong for a program whose first segment does not start there at file offset 0 (the arm64 half of D4305) | test | #2495 |
| D5121 | 2026-12-27 | kernel | arm64 rt_sigreturn read a signal frame at an SP that is not a multiple of 16 and went on, where Linux ends the program with SIGSEGV | test | #2536 |
| D5122 | 2026-12-27 | docs | MEMORY_MAP.md gave riscv32 a 16 MiB mmap region and the stack after it; the region has been 64 MiB on every machine since #2371 | none | #2495 |
| D5123 | 2026-12-27 | worker-slip | one more word in the load plan took the debug kernels over their stack budget, because copies of the plan lie on the deepest path | build check | #2495 |
| D5124 | 2026-12-27 | worker-slip | elf_plan.tkb named the platform's window constant, which adds an entry to an inventory that may only shrink | build check | #2495 |
| D5125 | 2026-12-27 | worker-slip | two new lines of elf64_validate were refused by another rule than their names say: an entry outside the segment, and an end that did not wrap | test | #2495 |
| D5126 | 2026-12-27 | worker-slip | the first form of the work left four reviewed tables behind: the trusted module casts, the trust ledger, the test code ceiling and the model map digest | build check | #2495,#2536 |
| D5127 | 2026-12-27 | worker-slip | a planted fault did not compile, and the script then ran the lane with the kernel of the build before and reported it green | none | #2495 |
| D5128 | 2026-12-27 | tooling | the compile allocation count followed the length of the checkout's path: each use of a name made the canonical path of two source files again; the QEMU kernel was over its budget on an untouched base | test | #923,#1841 |
| D5129 | 2026-12-27 | compiler | the names of the interrupt instructions were collected again at each call, 59 M words in one compile | build check | #923,#1841 |
| D5130 | 2026-12-27 | worker-slip | the pselect6 test left the SIGCHLD handler of an earlier part in place and failed at its step 18 | test | #1563 |
| D5131 | 2026-12-27 | worker-slip | the control no-switch expected the test to stop one step later than it does | test | #1841 |
| D5132 | 2026-12-27 | worker-slip | the use-closure inventory was not updated when the tick and the idle loop moved to shared files | build check | #1841 |
| D5133 | 2026-12-27 | worker-slip | the control own-mask expected step 15; the call still answers EINTR there, for another signal, and step 16 sees the time left | test | #1563 |
| D5134 | 2026-12-27 | worker-slip | the control kept-mask planted no fault: the return of a system call puts the mask of before back too, so the kernel stayed right | test | #1563 |
| D5135 | 2026-12-27 | kernel | the rv32 table lacked 22 numbers that rv32 Linux has and the shared handlers serve; four of the handlers wrote 64-bit records | test | #2578 |
| D5136 | 2026-12-27 | kernel | the rv32 table lacked rt_sigtimedwait_time64 (421) | test | #2573 |
| D5137 | 2026-12-27 | kernel | setgroups looked at the size before the privilege, so an unprivileged caller got EINVAL where Linux gives EPERM | test | #2578 |
| D5138 | 2026-12-27 | kernel | syslog READ_ALL answered EINVAL for a length of 0 and EFAULT for a null buffer; Linux gives 0 and EINVAL | test | #2578 |
| D5139 | 2026-12-27 | kernel | the id of an ext2 file system was a usize, so a 32-bit kernel lost its upper half | test | #2578 |
| D5140 | 2026-12-27 | kernel | F_GETFL gave the arm64 value of O_LARGEFILE on riscv32 too | test | #2578 |
| D5141 | 2026-12-27 | docs | MEMORY_SAFETY_CONTRACT.md counted 13 direct user writes in the dispatcher; there were 9 | none | #2578 |
| D5142 | 2026-12-27 | kernel | the rv32 table lacked 12 numbers that rv32 Linux has and the shared handlers serve: sendfile64, reboot, the socket calls and faccessat2 | build check | #2585 |
| D5143 | 2026-12-27 | kernel | the dispatcher took vhangup (58), timer_create (107) and clone3 (435) for a fork and read no argument | build check | #1725 |
| D5144 | 2026-12-27 | kernel | no boot step of riscv32 armed the console's transmit queue, so every log byte waited for the UART | test | #2581 |
| D5145 | 2026-12-27 | kernel | the join of record locks (#2377) with fcntl on riscv32 (#2578) let the commands 5 to 7 read and write arm64's struct flock of 32 bytes, where rv32 has one of 16 with 32-bit offsets | test | #2585 |
| D5146 | 2026-12-27 | test | a control of buildcheck_nmi_entry.py planted the first locking function of the call graph and expected the refusal to name the lock effect alone; with the shared tick the first one allocates too | test | #2560 |
| D5147 | 2026-12-27 | compiler | two address helpers of every record pool, pool_word and pool_slots_base, were generated without the word inline, so each header word of each record check was a call (263 instructions for one check on riscv32) | compiler lint | #2593,#786 |
| D5148 | 2026-12-27 | compiler | region_pool_holds compared two bits of a slot's state and a Held slot has both of an Out one, so region_slot_adopt could make a second owner of a held record from its address | test | #2593,#677 |
| D5149 | 2026-12-27 | test | eleven of the checks of the pool operations could each be taken out and every pool test still passed: among them a full pin count, a chunk that left the pool, a slot past a smaller chunk, the state and the generation of a held reference | test | #2593 |
| D5150 | 2026-12-27 | test | the limit of a slide's draw on riscv32 stood 9 % above the cost of its day; once a draw got cheaper, a lock sampler left on fitted under it, so its control would have been accepted | test | #2593,#2591 |
| D5151 | 2026-12-27 | worker-slip | a new compiler module matched every other declaration with a catch-all arm that gave no reason, and the first closing run was red for it | build check | #2593 |
| D5152 | 2026-12-27 | test | the elf64_validate program did not compile after a join: main made its helpers take a reference to the image, and the branch had added four functions that pass a raw pointer to them | type system | #2495,#2158 |
| D5153 | 2026-12-27 | test | a control of the riscv32 core lane planted its fault in a whole line of the tick, which the join with the count proof changed, so the lane stopped before it had tried half of its faults | build check | #2182,#1841 |
| D5154 | 2026-12-27 | test | a new address sweep of the pool test ran more instructions in the interpreter than linuxcheck allows for one program | test | #2593 |
| D5155 | 2026-12-27 | kernel | after a join rv32 answered none of main's five new system calls for threads (futex, tkill, tgkill, prctl, membarrier): its number table is the branch's and the calls are main's | build check | #2373,#2374,#2375,#2585 |
| D5156 | 2026-12-27 | test | the test disk had 126 free blocks after a join, under its floor of 128: each side had added programs and shrunk /pad for its own only | build check | #2593,#658 |
| D5200 | 2026-12-27 | tooling | the debug kernel's idle loop waited through inline fn idle_wait, which a -g build keeps as a function, so takibi-park-threads found no wfi in kernel_idle_loop; gdb -batch went on after the error and concurrent_fault staged with unparked vCPUs, hanging when a frozen one held the run lock | build check | #795,#2593 |
| D5300 | 2026-12-27 | kernel | dup3 answered EINVAL for O_CLOEXEC, a flag that Linux takes, while kernel/SYSCALLS.md called the call Implemented | test | #2706 |
| D5301 | 2026-12-27 | kernel | rt_sigpending was ENOSYS: CPython signal.sigpending() failed and stress-ng --pthread waited for ever for a pending SIGALRM | test | #2604 |
| D5302 | 2026-12-27 | tooling | pull request #2715 committed takibi.opam as a newer or older dune wrote it (a lower bound on menhir); the dune of the landing host writes it without, so a build dirties the tree and land.sh would refuse to push | none | #2715 |
| D5303 | 2026-12-27 | tooling | the cold time of an init obligation was cached as measured on a busy host and added up with others like it, so the sum passed the budget and stopped builds and a land that needed 2.6 s | test | #1182,#1319,#1186,#1999 |
| D5304 | 2026-12-27 | tooling | an entry of the shared solver cache was written in place, and an empty or unreadable time counted as 0 s, so a reader in another worktree could see too short a time | test | #1182 |
| D5305 | 2026-12-27 | compiler | a shared reference became a writable raw pointer without a cast, so a function that takes &T could have it written through, an element of an immutable global in .rodata among it | type system | #2158 |
| D5306 | 2026-12-27 | compiler | publish_begin and publish_copy took a named shared reference to a record as the one to write, so safe code stored through a &T | type system | #2158 |
| D5307 | 2026-12-27 | docs | the row of statx stood in the table of the system calls that are not implemented, although riscv32 serves it | none | #1563 |
| D5308 | 2026-12-27 | worker-slip | a new control with a pause in it was not recorded as run beside a CPU hog | build check | #1182 |
| D5309 | 2026-12-27 | compiler | an owner or witness that a program's own function makes under a lent guard stayed usable after the lock was released and taken again; no kernel site did | type system | #2140 |
| D5310 | 2026-12-27 | kernel | one token type stood for process states that the run lock protects (Ready, Startable, Blocked, Exited) and for states that hold without it (Running, Reapable), so a Startable token could be kept over a release and the process started twice; no site did | type system | #2140 |
| D5311 | 2026-12-27 | compiler | a cast r as *T of a &mut T @ id was refused as a cast of an integer, although the step without a cast is accepted | test | #2140 |
| D5312 | 2026-12-27 | worker-slip | a commit message that only told of a decision had the word closes before the number of the umbrella issue, so a land would have closed that issue | build check | #2140 |
| D5313 | 2026-12-27 | compiler | the borrow analysis took a part cut at k in one turn of a loop and a part cut at another k in a later turn for the two sides of one split, so two slices that overlap were accepted | type system | #2135 |
| D5314 | 2026-12-27 | compiler | a correct split was refused or unproven: the head and the rest of a rest that is cut again in a loop, and the two sides of a split of a part whose own bounds are not constants | test | #2135 |
| D5315 | 2026-12-27 | kernel | exec held a slice for the program path while the directory lookup wrote the same bytes through the call slot, and the attribute calls read byte 0 of the path buffer while a slice that can start there was in use; no wrong value resulted | type system | #2135 |
| D5316 | 2026-12-27 | kernel | four functions held a writable reference to a process record while a call under the same run lock reached the same record again (queue removal in reset and removal, wait state in the poll wake and the signal probe); no wrong value resulted | type system | #2135 |
| D5317 | 2026-12-27 | compiler | `unsafe { *p }` for a pointer with an identity (`*T @ i`) was refused as an unnecessary `unsafe`, and the list of raw accesses left such an access out | test | #2137 |
| D5318 | 2026-12-27 | linux_user | the pool prototype's walk held a shared reference to a chunk header while a call borrowed the pages of the same chunk again; found on the branch, no wrong value resulted | test | #2137 |
| D5319 | 2026-12-27 | compiler | the operations on an atomic word took a raw pointer, so a safe program could make one from a number and read or write any address with no mark; no kernel code did | type system | #2137 |
| D5320 | 2026-12-27 | compiler | the locks and the inspection of a region pool took a raw pointer, so a safe program could take the lock of a pool at any address; no kernel code did | type system | #2137 |
| D5321 | 2026-12-27 | compiler | on the branch, region_alloc and region_pool_shrink wrote the pool's generation and first chunk with a plain store although the pool is now lent shared; no wrong value resulted | test | #2137 |
| D5322 | 2026-12-27 | compiler | the call graph table and the signature table took the parenthesis of `private(module) fn` for the parameter list, so such a function had the module's name as its parameters and no return type | test | #2137 |
| D5323 | 2026-12-27 | test | marking kernel functions `unsafe fn` left texts of the riscv32 kernel lane's controls behind: two anchors matched nothing and two planted texts did not compile, so the controls would have stopped before their first boot | test | #2137 |
| D5324 | 2026-12-27 | tooling | the rule of the payload object was the one of 21 EL0 rules that did not include the compiler's deps.d, so after a change of a file that the payload only uses, make kept the old object and put the old program into the fixture image | build check | #2137 |
| D5325 | 2026-12-27 | worker-slip | the script that turned the calls of svc5 into calls of el0_openat also rewrote the one inside the wrapper, so the wrapper called itself without end; fixed before the commit | build check | #2137 |
| D5326 | 2026-12-27 | test | when the device tree readers took a blob, the riscv32 test kernel read its tree through the word that entry.S stored instead of the boot ROM's argument, so the control that drops the store ended in an access fault in the first check and never reached the memory check that it is for | test | #2137 |
| D5327 | 2026-12-27 | test | the riscv32 test program calls.tkb made its 173 system calls through two ordinary functions that took any number, although user.tkb says that every call that may write memory of the program says `unsafe` where it stands, so none of them said so | none | #2137 |
| D5328 | 2026-12-27 | kernel | thread_group_inherit had a frame of 2080 bytes, over the ceiling of 2048: the copy of the signal actions that the borrow rule asks for was a struct that a function returned, so the caller had the 1 KiB twice | build check | #2137,#2135 |
| D5329 | 2026-12-27 | test | the reviewed list of calls.tkb (940cb9ab1) refused two fcntl lock commands that the test makes through a helper with a variable command, so its descriptor part failed | test | #2137 |
| D5330 | 2026-12-27 | compiler | a lock identity read from a field of an owner survived a `borrow mut` call that writes that field, so a guard of one lock was accepted for another | type system | #2136 |
| D5331 | 2026-12-27 | test | the first form of the regression test of D5330 declared an immutable global with no initializer and then wrote through it, so it failed for a reason it did not test | test | #2136 |
| D5332 | 2026-12-27 | worker-slip | a comment in a new module held the characters that end a comment, so a work-in-progress commit did not build | none | #2136 |
| D5333 | 2026-12-27 | compiler | the first form of the bare-mask check on the common IR made the QEMU kernel compile allocate 60 M words more: it built the message of every call that needs interrupts unmasked, and each walk of a function allocated its arrays | none | #2136 |
| D5334 | 2026-12-27 | worker-slip | the first commit of the slice added a match arm that drops the types inside a parameter mode without saying why, which the record of such arms refuses | build check | #2136 |
| D5335 | 2026-12-27 | test | a new test that uses AArch64 instructions did not say its target, so it failed in the lane that runs the compiler tests with riscv32 as the default | test | #2136 |
| D5336 | 2026-12-27 | test | check_flag_guarded_fields.py asked for a has_ flag before a read only in the file that declares the pair, so the reads of thread_next in thread_group.tkb were never checked | build check | #2135 |
| D5337 | 2026-12-27 | kernel | reading a child link inside the hold of the run lock looked the current record up twice, which made a test-only function 4 bytes larger, over the ceiling of test-only text | build check | #2135 |
| D5338 | 2026-12-27 | test | the race-window overlays 633 and 2181 named fields of ProcessRecord that had moved behind accessors, so their kernels did not compile | build check | #2135 |
| D5339 | 2026-12-27 | tooling | the controls of check_process_record_bare_uses.py took 3.7 s of CPU after two new part files and a second signature scan, over the budget of a member of langcheck | build check | #2135 |
| D5340 | 2026-12-27 | worker-slip | the fix of D5339 left check_process_record_bare_uses in the table of check_source_scan_cache.py that lists the scripts without a per-file cache | build check | #2135 |
| D5341 | 2026-12-27 | tooling | the riscv32 lanes' hart dump reads stimecmp by stepping each hart; a hart asleep in wfi never finishes the step, so gdb ran into its 30 s limit and subprocess.run's TimeoutExpired was reported without the registers and globals gdb had printed | test | #2131 |
| D5342 | 2026-12-27 | worker-slip | a worker booted QEMU for an experiment while its own gate script ran a lane in the same worktree; riscv32-core-qemu refused the second lane chain | build check | #2131 |
| D5343 | 2026-12-27 | tooling | the sleepers lane types its script only when what it has read ends with the shell prompt; on a loaded host one read held the prompt and the kernel's 'interactive shell: uart blocked' line, the runner never typed, and the lane failed after 60 s of silence | test | #2154 |
| D5344 | 2026-12-27 | tooling | check_slot_pool_entries.py and check_flag_guarded_fields.py walked kernel/ through a loop variable and read kernel/build, where the riscv32 controls leave planted copies; in a worktree with that output they exceeded the 2000 ms member CPU budget of langcheck on a loaded host and the lane was red | build check | #1686 |
| D5345 | 2026-12-27 | other | one control of riscv32-kernel-qemu-controls ('a stack slot with no leaf table') did not exit within 10 s once; the cause is not known, and the hart dump of that run had no answer | none | #2131 |
| D5346 | 2026-12-27 | tooling | the self-check added to the sleepers runner wrote two kernel lines as one literal, which check_kernel_log_expectations reads as a line that the kernel must emit; langcheck was red | build check | #2154 |
| D5440 | 2026-12-27 | kernel | a fork read the parent's affinity mask with no hold of the run lock while sched_setaffinity on another CPU writes it; the word is aligned, so no wrong result is known | type system | #2135 |
| D5441 | 2026-12-27 | tooling | check_process_record_bare_uses.py accepted a cell accessor with no guard when a parameter had a bounded type, because its signature patterns stop at a brace | build check | #2135 |
| D5442 | 2026-12-27 | worker-slip | two commits made while a land held the host sized an array with a constant declared later and left two accessors with no caller | type system | #2135 |
| D5443 | 2026-12-27 | kernel | a second lookup of the same record in a test-only probe made the test-only text 4 bytes larger than its ceiling | build check | #2135 |
| D5444 | 2026-12-27 | tooling | a GDB helper of the peer-exit lane still read affinity_mask as a member of ProcessRecord after the field had moved into a part, so every QEMU kernel lane stopped at the build checks | build check | #2135 |
| D5580 | 2026-12-27 | not-a-defect | kernelcheck-qemu failed with No space left on device while the disk of a shared host was nearly full; it passed when run again with space | none | #2135 |
| D5581 | 2026-12-27 | worker-slip | a removal of a test log directory was appended to a test command and the permission rules refused the whole command; nothing was removed | none | #2135 |
| D5700 | 2026-12-27 | test | the rollover and STARVED gdb checks attached to a guest that ran from the moment the check connected its UART; on a loaded host it was past core 1's bring-up waits, or the whole boot, before the breakpoints existed, so they did not stop core 0 or held it in the wait for another core | test | #2752 |
| D5701 | 2026-12-27 | worker-slip | a delayed-attach run set the QEMU port offset to another worktree's port block without reading the block registry | none | #2752 |
| D5702 | 2026-12-27 | worker-slip | a repro loop started on kernel images while the build that writes them was still running; 51 runs failed in 0 s on a missing ext2.img and were discarded | none | #2752 |
| D5703 | 2026-12-27 | worker-slip | a new script that a cacheable lane runs was committed without the lane's cache key being regenerated, because the commit was made before make langcheck | build check | #2752 |
| D5840 | 2026-12-27 | tooling | a control of the RPi5 DDB driver found its resume-echoed row not arrived once in a loaded allcheck; the cause is unknown | none | #2777 |
| D5841 | 2026-12-28 | tooling | scripts/pr_submit.sh piped text into a quiet grep under pipefail, which can let refused text through | build check | #753 |
| D5842 | 2026-12-28 | tooling | a new check printed its own PASS line with no asserted count | build check | #753 |
| D5843 | 2026-12-28 | worker-slip | a changed timing control was queued for a land with neither its record beside a CPU hog nor a langcheck run | build check | #2777 |
| D5844 | 2026-12-28 | tooling | kernel-same-operand-csel refused the RPi5 build: it takes a mov xN, xzr before a bl for a copy that still holds at a csel after the call, though xN is the callee's result there | none | #2692,#893 |
| D5845 | 2026-12-28 | tooling | the new check of the Device Tree's place walked kernel/build and counted each identifier's line from the start of its file, so it took 30s on a built tree | build check | #2692,#1686 |
| D5846 | 2026-12-28 | test | the production machine boundary test builds its program from named declarations of occupancy.tkb and the platform boot files, and did not take the new CpuStartAnswer and psci_cpu_on_answer, so 32 cases failed to type check | test | #2694,#2461 |
| D5847 | 2026-12-28 | test | slowcheck_qemu_vcpu_schedstat.py gives its stand-in process 0.7s of life, and on a loaded host the sampler's first look came at 0.885s, so it took no sample | none | #1946 |
| D5848 | 2026-12-28 | test | slowcheck_worker_lane_timing.sh holds its planted land lease for 2s and expects a wait of 1s or more, and on a loaded host the waiter started late and waited 0.3s | none | #1879 |
| D5849 | 2026-12-28 | compiler | requires_irq_unmasked did not see a mask taken through mutex_irq_save: the saved state leaves the mask guard as a plain usize, so the walk recorded no save and no mask, and a back-off under it was accepted | test | #2737 |
| D5850 | 2026-12-28 | compiler | requires_irq_unmasked does not read masks_irq on an extern fn, against SPEC, so a back-off after a context switch that resumes masked is accepted | type system | #2737,#2740 |
| D5851 | 2026-12-28 | worker-slip | a bare dune build in a nested worktree took the main checkout as its root and did not know the target | none | #2737 |
| D5852 | 2026-12-28 | test | the new irqmask.tsv command-line test compiled its AArch64 program for the suite's default target, which the riscv32 rerun of the suite changes | test | #2737 |
| D5853 | 2026-12-28 | tooling | preflight_kernel_file.py asks a KERNEL_UNUSED_* row of the Makefile for a kernel/lib file that no kernel image compiles, for which buildcheck_kernel_unused_coverage.py would refuse such a row as stale | none | #2709 |
| D5854 | 2026-12-28 | other | llvm.20-static OCaml binding: the CodeModel type lacks Tiny, so TargetMachine.create ~code_model:Kernel passes the C API's Small and an address in an AMD64 kernel object is taken zero-extended (met before the first commit) | build check | #2669 |
| D5855 | 2026-12-28 | test | the red-zone reader of the new AMD64 test took the comment that llvm-objdump writes after a large immediate as an operand, ended the prologue there and reported accesses of a large frame as below rsp (met before the first commit) | test | #2669 |
| D5856 | 2026-12-28 | worker-slip | the cleanup of the new link test removed an output file that a refused link never made, so the refusal showed as a cleanup error | test | #2669 |
| D5857 | 2026-12-28 | test | the RPi5 DDB driver control "missing wake event" reached its 12 s bound on a loaded host and failed with another message than the one it asks for (a red slowcheck; the member passed alone) | none | - |
| D5858 | 2026-12-28 | kernel | the arm64 user data-abort path took the address space's maps lock with IRQs masked since the exception entry, and its comment said the work does not block; with AMD64's interrupt-served TLB flush that shape deadlocks | build check | #2735,#2738 |
| D5859 | 2026-12-28 | tooling | the irq-wait check took entries from el0_sync_body as open on a table of claims about assembly that nothing checked, so removing a DAIFClr would have passed | build check | #2737,#2738 |
| D5860 | 2026-12-28 | worker-slip | the linked asm check first imported the irq-wait check, which put the list it reads into the input keys of three cacheable lanes | none | #2738 |
| D5861 | 2026-12-28 | test | the affinity-gdb rollover check failed once under host load with core 0 did not reach the first tick wait: its breakpoint on core 1's first-tick read never stopped core 0, while the guest booted to its shell; the cause is not established, and the next run of the same head passed | none | #2738,#2752 |
| D5862 | 2026-12-28 | docs | docs/BUILD_CHECKS.md and the Makefile comment of decision D20 say that riscv32-compile-check runs in kernelbuild-check and not in langcheck, but the langcheck prerequisite list still names it, so it runs in both | none | #2754 |
| D5863 | 2026-12-28 | worker-slip | a scratch probe of the AMD64 compile guessed the compiler binary name and a flag name, and a cleanup of trial files used a recursive delete that the session refuses | none | - |
| D5864 | 2026-12-28 | worker-slip | the first names of the two AMD64 interrupt flag rows, cli and sti, met a string literal "cli" in bin/main.ml, which the instruction name check refuses (met before the first commit) | build check | #2697 |
| D5865 | 2026-12-28 | worker-slip | a new linux_user example was built without the two lists that it must join: the use-closure inventory and the programs that the reference interpreter refuses (met before the first commit) | build check | #2698 |
| D5866 | 2026-12-28 | worker-slip | the codegen assertion for an AMD64 key without a lowering was written as a separate raise that no type-check decision backed (met before the first commit) | build check | #2698 |
| D5867 | 2026-12-28 | worker-slip | the compile line of the AMD64 entry image named a kernel target without the kernel flag set and was not listed as exempt (met before the first commit) | build check | #2698 |
| D5868 | 2026-12-28 | worker-slip | first versions of the new harness and tests used an enum value list and an effect position that the grammar does not have, wrong unsafe extents, a library that the test does not link and a wrong expectation for one planted stub fault (all met before the first commit) | test | #2698 |
| D5869 | 2026-12-28 | worker-slip | a command that rebuilt the AMD64 entry image began by deleting its build directory recursively, which the session refuses; the rest was run without the deletion | none | #2698 |
| D5870 | 2026-12-28 | test | the IRQ count fixture raised SGI 2 on core 1 as an interrupt with no handler, and #920 later gave SGI 2 to the debug stop: each test boot ran the debug stop's handler eight times on core 1, and the DDB capture's exact count of 8 held only while no stop escalated to that core | type system | #2693,#920 |
| D5871 | 2026-12-28 | worker-slip | a unit test reads kernel/drivers/virtio_transport.tkb, a new file that was not added to the dependencies in test/dune, so the build sandbox did not hold it and 8 dma-address cases failed | test | #2702 |
| D5872 | 2026-12-28 | worker-slip | the native virtio-net fixture dropped the import of the interrupt line operations and left their stubs in a support file outside the use closure of the generated driver | build check | #2693 |
| D5873 | 2026-12-28 | worker-slip | a gate script named the riscv32 QEMU lanes beside riscvcheck, which runs them itself; make ran both at once in one build directory and one compile lost its IR coverage file | none | #51 |
| D5874 | 2026-12-28 | worker-slip | a script that resolved a conflict in test/test_takibi.ml stopped on its own assertion, and the git add and commit on the next lines ran anyway, so a picked commit holds the conflict markers | none | #51 |
| D5875 | 2026-12-28 | test | the known intermittent row of #2752 named a message that the rollover gdb check composes at run time, so check_known_intermittents.py refused the branch that added it | build check | #2752,#51 |
| D5876 | 2026-12-28 | test | the rollover gdb check failed twice more on a loaded host, at the disable_irq breakpoint: core 0 was not stopped there while the guest booted to its shell; the cause is not established | none | #2752,#51 |
| D5877 | 2026-12-28 | tooling | the joined AMD64 line restamped the model map only in its stage A records commit, so earlier commits that change mapped functions did not build the kernels on the M2 base | none | #51 |
| D5878 | 2026-12-28 | worker-slip | the join completed the AMD64 compile lists in later join commits, so amd64-compile-check failed from the commit that added the check, and from each commit that added neutral files, until them | none | #51 |
| D5879 | 2026-12-28 | test | the join chose the unsafe conditions of the AMD64 instruction rows, and the two GS base writes of the AMD64 entry image were not marked, so make allbuild failed from the commit that added the image | type system | #2698,#51 |
| D5880 | 2026-12-28 | worker-slip | a patch of one hunk that resolved a committed conflict left its closing marker line in test/test_takibi.ml | none | #51 |
| D5881 | 2026-12-28 | worker-slip | a list of commits in an unquoted shell variable reached a verification script as one argument, because zsh does not split words, and both runs stopped at once | none | #51 |
| D5882 | 2026-12-28 | tooling | check_process_record_bare_uses_controls.py used about 1.9 s of its 2 s CPU budget: the owner scan blanked and read all 444 kernel files though 14 name an owner type, and comment blanking ran a second regular expression for each comment | none | #2771 |
| D5883 | 2026-12-28 | test | check_process_record_bare_uses_controls.py overran its check-lane CPU budget (2134 ms of 2000 ms) under host load; it takes about 1.9 s on a quieter host | none | #2135 |
| D5884 | 2026-12-28 | compiler | the new skeleton writer had catch-all match arms with no stated reason | build check | #2141 |
| D5885 | 2026-12-28 | worker-slip | the trust ledger had no entry for the new stamped rows of the model tables | build check | #2141 |
| D5886 | 2026-12-28 | tooling | the model state check kept one message per write site, so its message for a plain store was replaced by the one for a second operation | none | #2141 |
| D5887 | 2026-12-28 | worker-slip | a removal of a scratch directory was part of a longer command and the permission rules refused the whole command; nothing was removed | none | #2141 |
| D5888 | 2026-12-28 | kernel | rt_sigtimedwait did not drop SIGKILL and SIGSTOP from its set: a thread waiting on a filled set could take the SIGKILL that exit_group marks it with, or one sent to the process, between the termination check of the syscall entry and the take, and the leader then waits for that thread for ever | test | #2141 |
| D5889 | 2026-12-28 | model | the Wait4Block row of the model README said the run lock is dropped after Blocked is published; kernel_process_block_current drops it before | build check | #2141 |
| D5890 | 2026-12-28 | worker-slip | a scripted edit put the state table of ThreadGroupExit into the WorldStopRetry section, because the section it aimed at has no Properties line | build check | #2141 |
| D5891 | 2026-12-28 | kernel | close_depart_idle returns with IRQs masked and did not say masks_irq, so the mask walk and the irq-wait list did not see the flushes of the close landing | type system | #2740,#2738 |
| D5892 | 2026-12-28 | worker-slip | an edit script stopped on its own assertion and the commands on the following lines built the partly edited tree | none | #2740 |
| D5893 | 2026-12-28 | worker-slip | a new inline wrapper around an extern call was taken to be inlined in every build; a -g build keeps its call and the linked asm check refused the debug kernel | build check | #2740 |
| D5894 | 2026-12-28 | compiler | irq_masking_guard on an extern fn was accepted and ignored, so a back-off while its guard was held compiled | type system | #2740 |
| D6060 | 2026-12-28 | tooling | scripts/defect_rebase.py silently drops a branch's edit of a ledger row whose id upstream had already renumbered, and keeps a duplicate_of that names such an old id: a branch that stands on an earlier form of a published line lost the rung and fix commit of one row in its relog commit | none | #1852 |
| D6061 | 2026-12-28 | worker-slip | a copy of checkpoint_rebase.py run from outside scripts/ failed on an import after the worker had already detached the worktree at the branch to rebase | none | #51 |
| D6062 | 2026-12-28 | tooling | scripts/checkpoint_rebase.py records the model map restamp in one commit after the rebased branch, so an earlier commit that adds rows over functions that upstream changed fails make kernelbuild on its own | none | #833 |
| D6200 | 2026-12-28 | compiler | the AMD64 row of the stac built-in was safe: any file could open SMAP's window on user pages with no unsafe, and nothing pairs it with clac | type system | #2755 |
| D6201 | 2026-12-28 | worker-slip | first versions of temporary probes for the stac window: the unused function check hid every verdict, and a copied boot file named a symbol that the probe kernel did not define (no tree file) | none | #2755 |
| D6260 | 2026-12-28 | tooling | the changes a received pull request must show the maintainer were a list of directory names, and the OpenCode settings directory was not added to it when OpenCode support was | none | #2404 |
| D6261 | 2026-12-28 | tooling | the land judged 15612 lane CPU seconds against 15000 on a host loaded by parallel worktrees and refused a stack whose lanes were green; the queue blamed the prose branch of the stack | none | #2802 |
| D6340 | 2026-12-28 | compiler | A function that returns &guarded_ref(g, r.f) lent only the caller's r.f: another reference to the same struct, or a callee that was lent the guard, reached the field while the result was used, so two writable paths to one place compiled | type system | #2135 |
| D6341 | 2026-12-28 | compiler | A cast to a slice of an array below a struct beside its lock, guarded_ref(g, r.head).bytes as []u8, was checked only as a value read of the struct, so the slice went to a parameter that is not borrowed and could be stored past the lock | type system | #2135 |
| D6400 | 2026-12-28 | compiler | The borrow list marked a slice as taken from a global only when the loaded value was a slice itself: a struct that holds a slice, copied from a global or out of a guarded field, gave the slice unmarked, so a write through it compiled beside a borrow of the same memory | type system | #2135 |
| D6401 | 2026-12-28 | compiler | A value loaded from a guarded field kept 'under a guard' for what its pointer or slice refers to, so a shared borrow of that memory was passed over, though the guard does not protect it | type system | #2135 |
| D6402 | 2026-12-28 | tooling | check_uart_break_path.py parsed every script and ran at its CPU budget as a fast-gate member, so make allbuild failed once under host load | test | #51 |
| D6480 | 2026-12-28 | tooling | the irq-wait list skipped every call made inside kernel/arch/*/mm/, so a mask that arch/mm took itself around a broadcast TLB invalidation was accepted | build check | #2737 |
| D6481 | 2026-12-28 | tooling | the irq-wait list skipped the acquire inside a function that declares an acquisition, so a wrapper that masked around the maps lock hid the wait | build check | #2737 |
| D6482 | 2026-12-28 | tooling | five kernel files listed in KERNEL_UNUSED_NO_FUNCTIONS defined functions, so the unused-function check never judged them | build check | #2810 |
| D6580 | 2026-12-28 | tooling | the use-closure facts took no notice of a function declared without a body, so a call of it was reported as a missing use of each file that implements it, and each platform needed its own inventory row | test | #2799,#2811 |
| D6581 | 2026-12-28 | tooling | the use-closure facts did not read the signature of a function declared without a body, so a type that it named from outside the closure of its file was not listed | test | #2799,#2811 |
| D6582 | 2026-12-28 | kernel | a page walk in a running kernel lent the allocator tables with place_borrow under a guard taken without the lock; a place_borrow takes the table out of its place, so a page_free on another CPU found none and dropped the page, and some boots ended one kernel stack run short | type system | #2816 |
| D6583 | 2026-12-28 | worker-slip | a boot loop copied the capture of the previous boot when its run never booted, so a run without a boot read as a passing one | none | #2816 |
| D6584 | 2026-12-28 | worker-slip | the first fix was committed before kernelbuild ran, and its test was over the test-only text ceiling | build check | #2816 |
| D6585 | 2026-12-28 | worker-slip | a negative control was built from a diff that left out two files that a checkout of a commit had staged, so it ran the old probe | none | #2816 |
| D6586 | 2026-12-28 | tooling | check_process_record_bare_uses_controls.py used 2148 ms of CPU in one langcheck under host load, over its member budget and over the reference ratio | none | #2816 |
| D6587 | 2026-12-28 | compiler | the initialization analysis counted every modifying AtomicWord operation, and the built-ins that only compute a value, as a write to anything, so a call with one dropped link certificates about memory it does not touch | test | #2577 |
| D6588 | 2026-12-28 | compiler | the initialization analysis took a cast of a stored number or pointer as naming the field that holds it, so a write through the cast kept link certificates and padding facts about the storage that it reaches | test | #2577 |
| D6589 | 2026-12-28 | worker-slip | a new compiler test reused a fixture that has a plain mutable global, which only the older listed tests may have | build check | #2577 |
| D6590 | 2026-12-28 | worker-slip | new match arms of the compiler answered for forms that they did not name, so compiler-matches refused the counts | build check | #2577 |
| D6591 | 2026-12-28 | tooling | allcheck did not build the AMD64 entry image of test/amd64_entry_image; only make allbuild did, and a land runs allcheck, so a commit that broke the image could be published | build check | #2781,#2698 |
| D6592 | 2026-12-28 | worker-slip | a dry run (make -n) of the aggregate targets ran their recipe lines, since GNU make executes a recipe line that names MAKE even under -n; no build or lane ran | none | #2781 |
| D6593 | 2026-12-28 | worker-slip | the coordinator started a land while three workers ran heavy gates; the allcheck spent 16660 lane CPU seconds against 15000 and was refused (the second time, after D6261) | none | #2802 |
| D6594 | 2026-12-29 | docs | the first pass of the BusyBox survey listed no gap for personality(2), so linux32 and linux64, both class A, had no issue for their failure | build check | #2625,#2853 |
| D6595 | 2026-12-29 | worker-slip | the first draft of scripts/qemu.sh gave QEMU another RTC date and no clock=vm instead of the default that the issue states | test | #2656 |
| D6596 | 2026-12-29 | worker-slip | the first implementation of the boot epoch had no floor, did not subtract the uptime and left shells and canaries on the fixed lane date; the subtraction added for it still has no effect at boot | none | #2656 |
| D6597 | 2026-12-29 | kernel | getppid answered a literal 0 instead of reading the parent link, so BusyBox timeout never stopped its command and reported success | test | #2260 |
| D6598 | 2026-12-29 | docs | the wait4 row of the syscall table said that an orphan is not handed to init as on Linux, although Linux does hand it to init | none | #2260 |
| D6599 | 2026-12-29 | kernel | stat of an ext2 symbolic link reported an executable regular file of size 0, a special case left from before the BusyBox applets were hard links | test | #2627 |
| D6600 | 2026-12-29 | kernel | the dispatcher dropped the flags argument of newfstatat, so AT_SYMLINK_NOFOLLOW had no effect | test | #2627 |
| D6601 | 2026-12-29 | test | the host oracle of ext2_eq ran other BusyBox entry points than the guest, so error messages differed | test | #2627 |
| D6602 | 2026-12-29 | worker-slip | new ext2_eq rows used cd in the guest, which chdir refuses | test | #2627 |
| D6603 | 2026-12-29 | worker-slip | the planted ext2_eq tree at the top of the image changed the root listing that the ash view compares | test | #2627 |
| D6604 | 2026-12-29 | worker-slip | fixtures.expected listed the symbolic link and read-directory lines in the other order than the script runs them | test | #2627 |
| D6605 | 2026-12-29 | worker-slip | ext2_host took the new root of ext2_eq, although its own fixture image has no such parent | test | #2627 |
| D6606 | 2026-12-29 | worker-slip | ext2_host had no host form for the new lookup-only rows of ops.eq | test | #2627 |
| D6607 | 2026-12-29 | test | the image replay of ext2_eq assumed a root of one component whose parents exist | test | #2627 |
| D6608 | 2026-12-29 | test | the host oracle of ext2_eq executed the aarch64 BusyBox file directly, which works only where binfmt_misc is registered | test | #2627 |
| D6609 | 2026-12-29 | docs | the getdents64 row of kernel/SYSCALLS.md listed only profile and security under /proc/takibi, which lists six names | build check | #2394 |
| D6610 | 2026-12-29 | kernel | /proc/stat reported the fixed fallback epoch as btime while the wall clock took its boot epoch from the RTC | type system | #2394 |
| D6611 | 2026-12-29 | test | the ash view compared the used-block count of df, which changes with any content of the disk image | test | #2394 |
| D6612 | 2026-12-29 | compiler | the raw translation diagnostic wrote the arm64 MMU file into its format string; the riscv32 and AMD64 rows were added later and reached the same message | test | #2756 |
| D6613 | 2026-12-29 | worker-slip | the boot source name was first passed as a *u8 parameter of a function that is not unsafe fn, although a slice serves | build check | #2732 |
| D6614 | 2026-12-29 | kernel | the dispatcher and the handlers asked the shared descriptor table one question at a time, each under its own hold, so a close or dup3 by another thread between two of them made one call answer from two files | type system | #2612 |
| D6615 | 2026-12-29 | test | slowcheck_qemu_vcpu_schedstat.py took no sample again under host load (load average about 14): its stand-in process ended before the first look; the known failure of #2730 | none | #2730 |
| D6616 | 2026-12-29 | tooling | the RPi5 kernel compile wrote its allocated words and no check read them; on main the figure was already above the ceiling that holds the QEMU compile | build check | #2741 |
| D6617 | 2026-12-29 | test | a new control of the allocation budget planted its error with str.replace, not control_patch.replace_once; langcheck was red | build check | #2741 |
| D6618 | 2026-12-29 | test | a derived control of the signal frame planted the tree's value plus 8, which is the right number when the tree is 8 low, and added a false control-not-refused message | test | #2739 |
| D6619 | 2026-12-29 | worker-slip | a make run with a header path variable was started before the Makefile defined it, so the check read the default path and failed | none | #2739 |
| D6620 | 2026-12-29 | docs | after the RP1 DMA address types moved to rp1_dma_address.tkb, a comment of linux_user/xhci_regs still named dma_address.tkb as their only maker | none | #2764 |
| D6621 | 2026-12-29 | compiler | zero_fill of the 256 KiB AMD64 page table pool lowered to one store for each word: 366072 bytes of code in one function | none | #2671,#2549 |
| D6622 | 2026-12-29 | kernel | a draft of the AMD64 PE entry changed registers that UEFI firmware expects back before the path that returns to it, and gave boot services pointers outside the identity mapping | none | #2671 |
| D6623 | 2026-12-29 | worker-slip | a compound command that held an rm -rf, that added rows to kernel/RAW_MINT_FILES without the reviewed decision on #637 and that added the amd64-boot-image target with its EXEMPT_DEFINES entry was refused whole by the permission rules; the refusal gave no reason, and that the delete triggered it is an inference | none | #2671 |
| D6624 | 2026-12-29 | worker-slip | a command added a kernel build without raw-authority confinement and exempted it from the compile-flags check, without a reviewed decision; auto mode refused it | none | #2671 |
| D6625 | 2026-12-29 | worker-slip | the host test of the AMD64 page tables ran about 1455000 instructions in the common IR interpreter, over the 1000000 that linuxcheck allows one program, from the commit that poisoned its 32768-word pool in a loop | build check | #2671 |
| D6626 | 2026-12-29 | worker-slip | the request for the reviewed decision on #637 about the AMD64 entry path named kernel/RAW_MINT_FILES and the execution model only; the path also needs rows of scripts/trusted_modules.tsv and a frame address seam of scripts/check_stack_proof_states.py | build check | #2671,#637 |
| D6627 | 2026-12-29 | worker-slip | a command that removed a build directory before two gates held an rm -rf, and the permission rules refused all of it | none | #2671 |
| D6628 | 2026-12-29 | worker-slip | the new recipe of the AMD64 boot image wrote a temporary without the make process id, which two make levels would share | build check | #2671 |
| D6629 | 2026-12-29 | tooling | only the EL0 compile recipe had a check requiring its raw dereference ratchet line: the two debug images, the two production images and the net wake control compiled with facts and ran no ratchet, and most kernel rules did not depend on the budget file | build check | #2784 |
| D6630 | 2026-12-29 | tooling | a rule header naming a variable the Makefile defines further down expands to nothing: _kernelbuild-qemu never built the debug object that #1210 added, the frame API stamp did not depend on the AMD64 compile (two new stamp edits repeated it before the commit), and the RPi5 main object did not list virtio_blk.tkb | build check | #2790 |
| D6631 | 2026-12-29 | docs | the build check table said the AMD64 compile runs no raw dereference ratchet, after its recipe had been given one | none | #2778 |
| D6632 | 2026-12-29 | worker-slip | a scripted edit added the budget prerequisite to the first of two rules of the RPi5 main object, the one without the recipe | build check | #2784 |
| D6633 | 2026-12-29 | worker-slip | a new control removed a ratchet line with str.replace of the first occurrence, which two recipes can spell the same | build check | #2784 |
| D6634 | 2026-12-29 | worker-slip | one command both committed and ran a script that plants faults by editing tracked check inputs, and the permission check refused it; the planted faults were not run | none | #2778 |
| D6635 | 2026-12-29 | worker-slip | the first edit made kernelbuild build the AMD64 entry image while allbuild still named it, so two make processes could compile into one directory | none | #2781 |
| D6636 | 2026-12-29 | worker-slip | a probe loop in zsh passed a script and its arguments as one file name, twice, because zsh does not split words | none | #2778 |
| D6637 | 2026-12-29 | docs | BUILD_CHECKS.md gave two frame ceilings for functions that the frame check no longer budgets at those sizes | none | #2786 |
| D6638 | 2026-12-29 | tooling | LLVM's .stack_sizes leaves out the padding of a stack that the prologue realigns for an over-aligned local, and the frame check took the record as the frame | build check | #2786 |
| D6639 | 2026-12-29 | worker-slip | the first form of AMD64's line operations kept each core's local APIC id in a global array sized by the core count, which the per-CPU array check refuses (met before the first commit) | build check | #2763 |
| D6640 | 2026-12-29 | worker-slip | the first form of the message-line slots read a BootOnce through an array element and then used a plain mutable array, both refused by the compiler (met before the first commit) | type system | #2763 |
| D6641 | 2026-12-29 | test | the first interleaving test of the route claim restored the I/O APIC select word inside its hook, which hid the fault it planted, and no line observed a transient unmask of a disabled line (both found by mutating the code, before the first commit) | test | #2763 |
| D6642 | 2026-12-29 | worker-slip | line cases added to linux_user/ioapic needed definitions of platform functions that the use-closure ratchet refuses as new rows (met before the first commit) | build check | #2763 |
| D6643 | 2026-12-29 | worker-slip | the AMD64 compile check's stand-in architecture tree was first made outside the source tree, which the compiler refuses for --arch-dir (met before the first commit) | type system | #2763 |
| D6644 | 2026-12-29 | tooling | the list of raw pointer parameters that stay was checked against kernel files only, so about a hundred functions of linux_user that take a raw pointer were neither moved nor listed | build check | #2137 |
| D6645 | 2026-12-29 | compiler | the list of places that make an authority from nothing held literals only; values that an entry, an extern result, a trusting built-in or a cast brings in were not in it | test | #2137 |
| D6646 | 2026-12-29 | kernel | the arch interface declarations of unsafe fn and one harness function did not state what the caller must uphold | none | #2137 |
| D6647 | 2026-12-29 | worker-slip | a shared linux_user file was removed as compiled by nothing while two programs name it in a use declaration | build check | #2137 |
| D6648 | 2026-12-29 | worker-slip | a staged removal went into a commit of another subject; the worker rebuilt its own unpublished commits | none | #2137 |
| D6649 | 2026-12-29 | worker-slip | two match arms added on this branch dropped forms of the compiler's own types without a stated reason | build check | #2137,#2450 |
| D6650 | 2026-12-29 | worker-slip | a script applied one of its patches again on a second run and put a test case twice into the tree | none | #2137 |
| D6651 | 2026-12-29 | worker-slip | the removal of the effect word took the list of a stand-in function that a linux_user program registers as a handler, so the program no longer compiled | build check | #2137 |
| D6652 | 2026-12-29 | worker-slip | the counts of unsafe blocks of three trusted modules were not updated with the commit that moved them into wrappers | build check | #2137 |
| D6653 | 2026-12-29 | kernel | the join of #2612 with rules that main had gained did not compile: the descriptor test called svc5 where it is an unsafe fn, and two linear types whose values stay good after the hold lacked outlives_guard (#2137, #2141) | type system | #2612,#2137 |
| D6654 | 2026-12-29 | tooling | the run of the effect removal on the joined line left the pinned body digest of syscall_with_position of buildcheck_ext2_reader_self_wait.py stale, because #2612 had changed that body; the script printed that the patch was skipped and ended with success | build check | #2137,#2612 |
| D6655 | 2026-12-29 | linux_user | 33 raw pointer parameters of linux_user programs that main gained after the #2137 branch was cut were not on the list, which on that branch covers the whole tree | build check | #2137 |
| D6656 | 2026-12-29 | worker-slip | the conflict in trusted_modules.tsv was resolved by taking main's table, which dropped the row that #2612 had for its test probe | build check | #51 |
| D6657 | 2026-12-29 | worker-slip | a one-off regular expression that added an effect to signatures matched the brace inside an existing effect list and wrote a broken list | none | #51 |
| D6658 | 2026-12-29 | tooling | scripts/checkpoint_rebase.py stops on docs/SPACE_REVIEW.md when upstream inserted a section in the middle of the file, because it resolves only an appended tail on an unchanged prefix | none | #832 |
| D6659 | 2026-12-29 | tooling | the user ABI check of #2739 had its x86-64 header view under a directory name x86_64 that does not exist, and refused kernel/arch/amd64 on the joined line, so make linuxbuild failed | build check | #2739,#2671 |
| D6660 | 2026-12-29 | test | kernelcheck-ddb-qemu, seen once on the joined line under host load: peer exit boundary was not reached within its tick budget; the same lane passed twice after | none | #1544 |
| D6661 | 2026-12-29 | test | kernelcheck-race-window-635-qemu, seen once under host load: the reverted control stopped on the stall catcher before it printed its expected signature; the same lane passed twice after | none | - |
| D6662 | 2026-12-29 | tooling | two controls of check_ci_parts.py planted their change in the allbuild goal list of one branch, and the joined Makefile, where kernelbuild builds the AMD64 entry image, has no such line, so langcheck failed | build check | #2781 |
| D6663 | 2026-12-29 | tooling | after the join both langcheck and kernelbuild built the AMD64 entry image, the second in a locked sub-make, so make allbuild with parallel jobs could write its object files from two processes at once | none | #2781 |
| D6664 | 2026-12-29 | worker-slip | a replayed commit lost 244 lines of tests from main: rerere staged an earlier resolution and git checkout --theirs then took the whole file of the picked commit | none | #2781 |
| D6665 | 2026-12-29 | worker-slip | a ledger row cited a commit that a later rebase of the same session rewrote | build check | #2739 |
| D6666 | 2026-12-29 | worker-slip | the replay driver compared its continue argument with the whole argument list and picked a commit again over a hand resolution | none | #51 |
| D6667 | 2026-12-29 | worker-slip | a worker was assigned #2764 on 2026-12-29 although the unlanded branch join-nine-2 already held its closing commit | none | #2764 |
| D6668 | 2026-12-29 | kernel | the AMD64 boot image's exception_entry dispatch declared no role, which the rule of #2808 on main asks; the join's allbuild, kernelbuild and QEMU lanes were red | type system | #2671,#2808 |
| D6669 | 2026-12-30 | test | the joined fixture image had 127 free blocks under its floor of 128: the descriptor test of #2612 grew /bin/protocol-trace by nine blocks and main's new programs had taken the slack | build check | #2612,#658 |
| D6670 | 2026-12-30 | tooling | the join's allbuild was red at user-abi-linux because the container had lost linux-libc-dev-arm64-cross, which only the unlanded join's devcontainer.json lists | build check | #2739 |
| D6671 | 2026-12-30 | worker-slip | a land ran its QEMU lanes while five worktrees created during the land made their first builds; the green allcheck of e6f841bee spent 14921 lane CPU seconds against 15000, and the rise from 13841 was first read as a cost of the page walk change of #2816, but the trees before and after spend the same CPU when booted one at a time | none | #2802 |
| D6672 | 2026-12-30 | kernel | the stack growth for a signal frame masked interrupts around the fault handler, which takes the address space's maps lock, on a system call path that runs open | build check | #2738 |
| D6673 | 2026-12-30 | kernel | both return hooks delivered a caught signal with IRQs masked, so a user read or a signal frame write could wait for the maps lock masked, which deadlocks against an AMD64 TLB flush | build check | #2738 |
| D6674 | 2026-12-30 | worker-slip | a probe with a new raw pointer parameter and cast was committed after its targeted tests without make langcheck | none | #2738 |
| D6675 | 2026-12-30 | tooling | the trust ledger append stores a reason given for a category whose count did not change | none | #2798 |
| D6676 | 2026-12-30 | kernel | a removed process kernel stack was unmapped and its remote TLB entries flushed under the spare-stack lock, at slot removal also under the run lock, both masking; with AMD64's interrupt-served flush that shape deadlocks | type system | #2738 |
| D6677 | 2026-12-30 | kernel | the reap of an exited process cleared its user entries and flushed with interrupts masked, at a switch completion, at idle re-entry and after a park, though no CPU had the dead root loaded | type system | #2738 |
| D6678 | 2026-12-30 | worker-slip | the Apalache bounds of two violating StackRetire variants were left at the depth of an earlier shape of the model, too short to reach the violation | none | #2738 |
| D6679 | 2026-12-30 | worker-slip | the reap slice was first committed after make kernelbuild only: the linked L3 retirement check refused the debug kernels, which keep the shared walk steps as calls, and the per-CPU carried-field inventory did not name the new reader of the loaded root | none | #2738 |
| D6680 | 2026-12-30 | kernel | the record made to hold a listed stack takes the slot that the removed record gave back, under the same hold, so a stale handle of the removed process was counted as a recycled read and failed the boot views | test | #2738 |
| D6681 | 2026-12-30 | kernel | the count of stacks owed was published when a stack was listed, after its record had been given back, so a drain that had seen the record gone could answer that nothing was owed | type system | #2738 |
| D6682 | 2026-12-30 | kernel | a SYN received by any TCP waiter other than an accept step of its port was dropped, and waiters of one CPU are woken in the order they blocked, so a reader ahead of the acceptor took every retransmission | model check | #2030 |
| D6683 | 2026-12-30 | test | a host Linux oracle took the end of a 4-level user address space for the end of the user's addresses, and on a host with 5-level paging the program at that address runs | test | #2495 |
| D6684 | 2026-12-30 | worker-slip | a QEMU view was added without updating the view count that kernel/README.md states; make langcheck refused it before any publication | build check | #2030 |
| D6685 | 2026-12-31 | worker-slip | a control of the new boot probe edited the TCP router and ran the QEMU lane without building the edited kernel, then read the log of an earlier run; the lane refused the stale kernel, and the second run built it first | build check | #2030 |
| D6686 | 2026-12-31 | test | a RPi5 boot wrote as many records as the log ring holds before init.sh read it, so the line of one new boot probe evicted the first boot marker | none | #2030 |
| D6687 | 2026-12-31 | docs | the static_assert message of the stack arena lock said that the only global of the file is a lock word after two atomic counts had been added to it | none | #2738 |
| D6688 | 2026-12-31 | worker-slip | the two slot-proof allowance entries were committed before the controls of that check ran; the controls build a tree without process.tkb and needed stand-ins | none | #2738 |
| D6689 | 2026-12-31 | worker-slip | the gate script of the join ran the five cicheck suites in a worker worktree, where they are refused; no result was taken from them | none | #2738 |
| D6690 | 2026-12-31 | kernel | the second lock that a test-only stack page reader takes made the test-only text 8 and 40 bytes larger than the ceilings once the branch was joined with one that had set them to its own size | build check | #2738 |
| D7100 | 2026-12-31 | worker-slip | a throwaway revert compiler built the 678 case from both of its edits, one of which applies only to the armed overlay, and stopped at the missing anchor | none | #2868 |
| D7101 | 2026-12-31 | worker-slip | the same driver compiled with the production flags without --facts and with repository-relative table paths from an overlay directory | none | #2868 |
| D7102 | 2026-12-31 | worker-slip | a run of the new buildcheck in a copy of the tree was given the compiler by a path relative to the checkout and crashed | none | #2868 |
| D7103 | 2026-12-31 | worker-slip | a throwaway script compiled control variants with the production flags plus --internal-allow-unused while --check-unused-file was still among them, and the compiler refused the flags instead of judging any variant | none | #2868 |
| D7104 | 2026-12-31 | worker-slip | a throwaway variant driver removed --facts from the production compile command while --require-ir stayed, and all 16 variant compiles were refused on the flags and judged nothing | none | #2868 |
| D7105 | 2026-12-31 | worker-slip | the classification of the reverted controls listed #609 as not refused by the build although check_stack_proof_states.py refuses its edit, and a view mechanism was written for it before the checks were run | none | #2868 |
| D7106 | 2026-12-31 | worker-slip | the new weekly lane was given ports 18801 to 18808, above the range the per-session port blocks allow | none | #2868 |
| D7107 | 2026-12-31 | worker-slip | the hand-edit script of the slice printers replaced text without checking that it was there, so after main changed linux_user/crc8 it left that program on raw pointers and reported nothing | none | #2137 |
| D7108 | 2026-12-31 | worker-slip | a replayed branch kept the removed effect word unsafe on eight new signatures and one race-window anchor, in lines that merged without a conflict | none | #2868 |
| D7109 | 2026-12-31 | worker-slip | the change that added the linear acquire functions taught the alloc-rollback caller check to look through an inline function, believing it has no frame, so point 6 kept its old caller chain; the debug image keeps the frame and the lane refused the caller | build check | #2868 |
| D7110 | 2026-12-31 | tooling | Python 3.14 makes __conditional_annotations__ in a module by itself; check_python_names did not know the name and failed ten scripts that read only names they define | test | #2910 |
| D7111 | 2026-12-31 | test | the debug return ABI fixture ran with the MMU off without mmu_off on its main, so an unaligned access faulted and the lane hung to its bound; its c-size-rule counterfactual then wrote through whatever x8 held | test | #2910 |
| D7112 | 2026-12-31 | test | the riscv32 boot step 'a notify wakes a sleeping hart' assumed that wfi sleeps until rung; QEMU 10.2.1 with the alignment plugin's memory callbacks returns from wfi early, so the step passed with no sleeping hart and its no-ring control failed | test | #2910 |
| D7113 | 2026-12-31 | test | peer_fault_start_release set a breakpoint on a source line with no code; GDB 15.1 moved it before the CAS, so the mode did not test its window (#556) and a planted later load passed | test | #2910 |
| D7114 | 2026-12-31 | tooling | runner scripts asked date for %s.%3N; uutils date drops the leading zeros of the nanoseconds before it applies a width, so vCPU grant order, lease wait records and lane timing could read a time wrong | build check | #2910 |
| D7115 | 2026-12-31 | tooling | the CI workflow saved the apt package cache from every ref; 28 copies of about 330 MB under pull request refs took the repository past its 10 GB cache limit | build check | #2910 |
| D7116 | 2026-12-31 | worker-slip | the timestamp change edited two timing-sensitive controls and was committed without their run beside the CPU hog; langcheck and slowcheck were red on it | none | #2910 |
| D7117 | 2026-12-31 | tooling | the gem-tx lanes' prerequisites did not build kernel.elf, which the SWD reset reads, so a fresh tree failed at reset | build check | - |
| D7118 | 2026-12-31 | kernel | a readv or writev that moved no byte on a pipe cleared the sleeper's waiting flag, so the peer's wakeup was lost | model check | #2270 |
| D7119 | 2026-12-31 | kernel | recvfrom had no arm and answered ENOSYS | test | #1122 |
| D7120 | 2026-12-31 | kernel | socket() took SOCK_NONBLOCK and did not apply it | test | #1789,#2378 |
| D7121 | 2026-12-31 | kernel | a blocking pipe write or writev longer than the room returned a short count | test | #1625,#1612 |
| D7122 | 2026-12-31 | kernel | a writev of PIPE_BUF bytes or fewer to a pipe was not atomic | test | #2058 |
| D7123 | 2026-12-31 | kernel | ppoll reported POLLOUT for a pipe on which a PIPE_BUF write then slept | test | #2149 |
| D7124 | 2026-12-31 | kernel | two sockets could listen on one port | test | #2051 |
| D7125 | 2026-12-31 | kernel | bind to port 0 or a local address and listen on an unbound or listening socket were EINVAL | test | #2170 |
| D7126 | 2026-12-31 | kernel | rt_sigtimedwait refused a non-null siginfo pointer | test | #911 |
| D7127 | 2026-12-31 | kernel | the set of signals that end a pause or rt_sigsuspend was stored when the thread went to sleep, so a signal whose handler was set later did not wake it | test | #2602 |
| D7128 | 2026-12-31 | kernel | signals 32 to 34 had no action, so setuid in a threaded process was EAGAIN and pthread_cancel did nothing | test | #2602 |
| D7129 | 2026-12-31 | not-a-defect | mremap was not served (a feature gap) | none | #2619 |
| D7130 | 2026-12-31 | not-a-defect | the CPU-time clocks were not served (a feature gap) | none | #2603 |
| D7131 | 2026-12-31 | test | the thread probes ran on one core before dispatch opened, so a race inside a system call could not happen in them | test | #2621 |
| D7132 | 2026-12-31 | not-a-defect | a pipe held one page (a performance limit) | none | #2320 |
| D7133 | 2026-12-31 | kernel | a wake sent nothing to other cores, so an idle core saw a Ready process at its next tick, and the look before wfi was not masked | model check | #2321 |
| D7134 | 2026-12-31 | kernel | a call that slept looked its descriptor up again, so a close in another thread ended it with EBADF or moved it to a new file (terminal reads still do) | type system | #2600 |
| D7135 | 2026-12-31 | kernel | F_SETFL ignored O_APPEND, O_ASYNC, O_DIRECT and O_NOATIME, so a program that asked for O_APPEND wrote over its file | none | #2378 |
| D7136 | 2026-12-31 | kernel | system call 21 (arm64 epoll_ctl) was answered as x86 access | test | - |
| D7137 | 2026-12-31 | test | the end-of-run page balance did not count the empty chunk that the open-file pool keeps | test | - |
| D7138 | 2026-12-31 | kernel | a taken signal's handler was read a second time on entry, and SIG_IGN set in between made the kernel jump to address 1 | none | - |
| D7139 | 2026-12-31 | kernel | a fork child got the lowered RLIMIT_NOFILE before its descriptors, so fork was EAGAIN | test | - |
| D7140 | 2026-12-31 | kernel | wait4 with WNOHANG and no child to wait for answered 0, also for the child waited for last | test | #2150 |
| D7141 | 2026-12-31 | kernel | after each change ext2 recounted every block group between the inode's and the block's, bit by bit, so a create took over 160 ms on a large disk | none | - |
| D7142 | 2026-12-31 | kernel | socket() answered EINVAL for an unsupported type and fcntl ENOSYS for an unknown command | test | - |
| D7143 | 2026-12-31 | test | a linuxcheck case used the last address of 4-level page tables, which a 5-level host accepts | test | #2495 |
| D7144 | 2026-12-31 | kernel | the byte ring gave a page back by its head alone while the wrapped tail used it (never on main) | test | - |
| D7145 | 2026-12-31 | kernel | a send cut short by a reset consumed the error it did not report, so the next was EPIPE (never on main) | test | - |
| D7146 | 2026-12-31 | kernel | accept stopped its walk when the page holding its place was freed, and slept beside a complete connection (never on main) | none | - |
| D7147 | 2026-12-31 | model | the pump kept the old earliest time while it looked for the next one, and a resend timer was forgotten (never on main) | model check | - |
| D7148 | 2026-12-31 | kernel | a socketpair write cut short by the other end's close raised SIGPIPE (never on main) | test | - |
| D7149 | 2026-12-31 | kernel | a pipe's pollers were woken before its new state was published, so epoll could sleep until the tick (never on main) | none | - |
| D7150 | 2026-12-31 | kernel | a pidfd held a pid number that another process could later get (never on main) | none | - |
| D7151 | 2026-12-31 | kernel | sendmsg walked control data of any length (never on main) | test | - |
| D7152 | 2026-12-31 | kernel | a read of a pty master longer than 256 bytes could lose bytes (never on main) | test | - |
| D7153 | 2026-12-31 | kernel | a pty master that failed for memory gave another terminal's number away (never on main) | none | - |
| D7154 | 2026-12-31 | kernel | a pty number was reused while an old slave was open (never on main) | test | - |
| D7155 | 2026-12-31 | kernel | a core on its way to the idle wait did not hear the debugger's stop while it waited for the run lock (never on main) | none | - |
| D7156 | 2026-12-31 | test | the starvation control relied on another process happening to make a worker wait, and with less work after #1957 none did | test | - |
| D7157 | 2026-12-31 | test | the end-of-run page count saw the page of a TIME_WAIT connection on hosts that finished the boot within a minute | test | - |
| D7158 | 2026-12-31 | tooling | a merge of main lost the lines of #2868 that end a race-window lane after its armed boot | test | - |
| D7159 | 2026-12-31 | test | the gem-tx fixtures assumed that no other code sends or holds the network capability at boot; with the idle cores running tcp_pump their send counts and TX descriptor position from boot were wrong (by reading: the extra frame was not captured), and their single non-waiting take could find the capability out | test | - |
| D7260 | 2027-01-01 | kernel | a blocking terminal write, writev or sendfile returned the bytes that fitted the transmit queue instead of sleeping and queuing the rest; the RPi5 linux_file view lost a long line | test | #51 |
| D7261 | 2027-01-01 | tooling | each of the three signal ELFs held the whole probe object, and with the terminal-write cases the ext2 image had 124 free blocks, under its floor of 128 | build check | #51,#658 |
| D7404 | 2027-01-01 | kernel | the boot wait (net_rx_wait) took the GEM RX ring owner out of its slot without the receive capability; the holder, an idle CPU's tcp_pump, read the empty slot as no frame after clearing its wakeup flag, and GEM raised no further interrupt, so the boot echo exchange timed out | compiler lint | #2964 |
| D7405 | 2027-01-01 | worker-slip | a first form of the fix named the capability type outside the file's use closure, and a second moved code into a trusted file without counting its lines; both were refused before a commit | build check | #2964 |
| D7406 | 2027-01-01 | kernel | the CPU-time clock looked the current record up in five holds of the process pool lock at every publication of the current and stopped and restarted on a publication that changed nothing, so a switch took 22 holds where it had 2, raising the measured publication cost from 93 to 251 ns per pair on RPi5 | build check | #2939 |
| D7407 | 2027-01-01 | worker-slip | wrote a mutable borrow as &mut expression, which is not Takibi syntax, and started a kernel build with it | type system | #2939 |
| D7408 | 2027-01-01 | worker-slip | renamed a function that reads the current of this CPU without updating the two review registries that name it | build check | #2939 |
| D7409 | 2027-01-01 | worker-slip | ran a QEMU lane runner outside make for repeat boots, so it had no session port block and two runs refused a busy port | none | #2939 |
| D7410 | 2027-01-01 | worker-slip | continued a rebase with a ledger row that cited the hash from before the rebase | build check | #2939 |
| D7411 | 2027-01-01 | compiler | borrow summaries of functions that call each other were computed with two rounds, so a caller missed an access or a returned place two calls away against that order, and a conflicting program was accepted | test | #2958 |
| D7412 | 2027-01-01 | worker-slip | lines appended to a .expected file of linux_user lacked the carriage return that its other lines have, and linuxcheck failed once | none | #51 |
| D7413 | 2027-01-01 | tooling | check_process_record_bare_uses.py read an authority type named in a guarded_by clause as a value that the struct holds, so it refused the two structs that declare such a field | test | #2135 |
| D7414 | 2027-01-01 | worker-slip | a line appended to a .expected file of linux_user lacked the carriage return that its other lines have, and linuxcheck failed once | none | #51 |
| D7415 | 2027-01-01 | tooling | check_process_record_bare_uses.py searched the joined text of the state files once for each private accessor name, so four more names took its controls past the CPU budget of a fast-gate member | test | #51 |
| D7416 | 2027-01-01 | kernel | four takes of a process record write nothing, so two takes in one hold gave two owners, and an owner opened the record's own fields for writing | type system | #2620,#2135 |
| D7417 | 2027-01-01 | worker-slip | the first cut of the reservation that replaces the owner had no state index, so a new record's or a reaper's reservation gave a Running token and installed a root | type system | #2135 |
| D7418 | 2027-01-01 | worker-slip | a proof-only linear struct with a pointer field was passed in a register, and the test-only text of both test kernels passed its ceiling | build check | #2135 |
| D7419 | 2027-01-01 | worker-slip | slice 3 of #2135 added a run-time stop on a start of a record that is not Ready, and the unlocked phase of the schedule contention probe starts one record from several cores by design, so every boot of the test kernel stopped there | test | #2135 |
| D7420 | 2027-01-01 | worker-slip | a restack of the #2135 slices moved the model-map restamps out of the commits that change mapped functions into a later records commit, so eight commits did not pass make kernelbuild on their own | test | #2135 |
| D7421 | 2027-01-01 | compiler | lending a variant that holds the guard of a lock was not lending a guard, so what a call made under it was not tied and could be used after the variant had given the lock up | test | #2596 |
| D7422 | 2027-01-01 | compiler | the pass that instantiates generic functions kept one table of local types per function and never took an entry off, so a generic call took its type argument from a binding of the same name that was out of scope or hidden, and two forms of this were accepted with the wrong instance | test | #2128 |
| D7423 | 2027-01-01 | compiler | the tie of a witness passed only through an argument that was itself a tied value, so what a function made from a borrowed witness had no loan and outlived the lock hold | test | #2596 |
| D7424 | 2027-01-01 | compiler | liveness did not count a store into a field of a local as a use, so a write through a witness after its guard was given up was accepted | test | #2596 |
| D7425 | 2027-01-01 | compiler | a witness that a function lent no guard returned beside a guard was not tied to it, so it could be used after the guard was given up | type system | #2831 |
| D7426 | 2027-01-01 | compiler | a function lent a guard that returned another guard beside a witness got no tie between the two, so under nested locks the witness could be used after its own lock was given up | type system | #2831 |
| D7427 | 2027-01-01 | compiler | a pointer to a struct with padding could be cast to a byte pointer and read, which gives bytes that nobody wrote, and no check asked about the padding | type system | #2564 |
| D7428 | 2027-01-01 | worker-slip | the linker's addresses went to the AMD64 table code as a struct of 14 words returned by value, which put the deepest static path of the boot image at 608 B over its 544 B budget | build check | #2785 |
| D7429 | 2027-01-01 | worker-slip | two new controls reported PASS with the literal count 1 | build check | #2785 |
| D7430 | 2027-01-01 | worker-slip | a command that showed a control refusing its input without the AMD64 table named a facts directory that does not exist | none | #2785 |
| D7431 | 2027-01-01 | docs | the row of buildcheck_amd64_boot_image.py in docs/BUILD_CHECKS.md said that the AMD64 boot compile runs no raw dereference ratchet, after the commit that added the entry path had put the ratchet into that recipe | none | #2671 |
| D7432 | 2027-01-01 | worker-slip | the first runner of the AMD64 boot lane handed QEMU a writable FAT disk and writable firmware variables, which the ext2 postcheck gate refuses | build check | #2671 |
| D7433 | 2027-01-01 | worker-slip | longer header comments in two raw-mint files and in the entry assembly raised the trust ledger counts of lines | build check | #2671 |
| D7434 | 2027-01-01 | worker-slip | a temporary probe used the vCPU lease function of scripts/qemu_vcpu_lease.py as a context manager, which it is not | none | #2671 |
| D7435 | 2027-01-01 | worker-slip | a temporary gdb probe continued in the background and disconnected, which left the guest stopped, so the planted double fault did not appear | none | #2671 |
| D7436 | 2027-01-01 | worker-slip | a temporary probe gave the monitor command memsave a high-half address as an unsigned number, and the monitor takes a signed 64-bit one | none | #2671 |
| D7437 | 2027-01-01 | tooling | check_slot_pool_entries.py used 2464 ms of CPU against its 2000 ms member budget in a closing run on a loaded host, and langcheck was red | none | #1328 |
| D7438 | 2027-01-01 | worker-slip | new instruction rows were written without regenerating WORDS.md, and the language words control refused the tree | build check | #2699 |
| D7439 | 2027-01-01 | worker-slip | a new io struct for the local APIC had no sourced offset table, which the register offset check asks of every block | build check | #2699 |
| D7440 | 2027-01-01 | worker-slip | a new static_assert of KERNEL_PREEMPTIBLE had no entry in the premise list | build check | #2699 |
| D7441 | 2027-01-01 | worker-slip | the clock arithmetic was put in a new linux_user program, whose app_main reference the shrink-only use-closure inventory refuses | build check | #2699 |
| D7442 | 2027-01-01 | worker-slip | a command raised a trusted-module row by one unsafe block, which is the maintainer's decision; the permission check refused the command | none | #2699 |
| D7443 | 2027-01-01 | worker-slip | an outer timeout around the AMD64 boot lane counted the wait for a vCPU lease, so two of twelve repeat runs ended with no verdict | none | #2699 |
| D7444 | 2027-01-01 | worker-slip | a one-off script that turns Linux's printout of the EFI memory map into descriptors took both listings that Linux prints, so the map reader refused the result as overlapping | none | #2672 |
| D7445 | 2027-01-01 | worker-slip | a slice was committed although make linuxbuild had just failed its use-closure check, because the build and the commit stood in one command joined so that the commit did not depend on the build | none | #2672 |
| D7446 | 2027-01-01 | worker-slip | a worker tried to add a new file to the raw-authority list of the kernel before the maintainer had decided it; the permission check of the session refused the edit | none | #2672 |
| D7447 | 2027-01-01 | tooling | the use-closure check names a call of a function declared without a body as outside the closure of the declaring file, when the definition is in a test program, so each new test that implements an interface adds rows to a list that is to shrink only | none | #2672 |
| D7448 | 2027-01-01 | worker-slip | the first version of the new linux_user test ran more instructions in the reference interpreter than the limit of linuxcheck, because it cleared its buffer byte by byte | build check | #2796 |
| D7449 | 2027-01-01 | worker-slip | the AMD64 boot lane got a guest with four vCPUs without the tick-window declaration that every multi-vCPU runner carries | build check | #2672 |
| D7450 | 2027-01-01 | worker-slip | a trust ledger entry said that the maintainer had approved a rise that the approval did not name, the static_assert premise that a new file needs, because the reasons were written for every raised category at once | none | #2672 |
| D7451 | 2027-01-01 | worker-slip | a command line that opened two here-documents listed their bodies in the wrong order, so a commit took a script as its message and the script, which was to add ledger rows, did not run | none | #2672 |
| D7452 | 2027-01-01 | kernel | the index and data words of an AMD64 I/O APIC, and the read and write of an entry, had no lock: two cores could pair one register number with the other access (found before an AMD64 kernel runs) | type system | #2787 |
| D7453 | 2027-01-01 | worker-slip | the first form of ioapics_open took IoApics by exclusive borrow, which the compiler refused at the call on the global (met before the first commit) | type system | #2787 |
| D7454 | 2027-01-01 | kernel | an AMD64 message line enabled while another core routes it may unmask an MSI-X table entry while it is written (known limitation, not fixed; no AMD64 kernel starts a second core) | none | #2674 |
| D7455 | 2027-01-01 | worker-slip | the new x86-64 system call built-in has a safety condition and was added without its case in the compiler test of those conditions | test | #2710 |
| D7456 | 2027-01-01 | worker-slip | code generation refused the new system call keys on AArch64 without consulting the Target_info decision that type inference makes | build check | #2710 |
| D7457 | 2027-01-01 | worker-slip | a new catch-all arm of type inference was not marked, and the recorded count of catch-all arms grew | build check | #2710 |
| D7458 | 2027-01-01 | worker-slip | a draft of the host test of the system call entry had an unsafe block that guarded nothing and kept a mutable global that nothing protected | type system | #2710 |
| D7459 | 2027-01-01 | worker-slip | two new compiler test cases had a malformed struct declaration and a disassembly string that did not match the listing | test | #2710 |
| D7460 | 2027-01-01 | tooling | preflight_kernel_file.py asks a KERNEL_UNUSED_* row for an AMD64 kernel file that no kernel image compiles, which the unused-function build check does not require | none | #2710 |
| D7461 | 2027-01-01 | worker-slip | a new constant for the frame vector of the AMD64 system call ended in _SYSCALL, which the guest system call check reads as a system call number under kernel/ | build check | #2710 |
| D7462 | 2027-01-01 | tooling | check_process_record_bare_uses_controls.py used 2009 ms of CPU against its 2000 ms member budget in a closing run on a loaded host, and langcheck was red | none | #2710 |
| D7463 | 2027-01-01 | kernel | the joined AMD64 image with the firmware read of #2672 takes a 2,112 byte frame for the command line buffer, above the 2,048 byte ceiling, and a 4,544 byte static stack path against a row of 544 bytes | build check | #51,#2672 |
| D7464 | 2027-01-01 | kernel | the joined AMD64 image has the global amd64_efi, which the firmware writes through its address, with no protection class and no unsafe-form row | build check | #51,#2672,#2785 |
| D7465 | 2027-01-01 | linux_user | eight functions of the AMD64 table and UEFI host tests took a raw pointer parameter with no row on the reviewed list | build check | #51,#2137 |
| D7466 | 2027-01-01 | worker-slip | a conflict resolution of the join left an empty line in place of the row of buildcheck_amd64_compile.py in docs/BUILD_CHECKS.md, and the reading of the lost-line report took the flagged row for a reworded one | build check | #51,#2788 |
| D7467 | 2027-01-01 | worker-slip | the join of the AMD64 unused check of #2785 with the firmware read left kernel/boot/acpi.tkb and kernel/lib/boot_hardware.tkb both in the list of checked files and in the list of exempt files | build check | #51,#2672,#2785 |
| D7468 | 2027-01-01 | worker-slip | the closing script of the join ran make -i to list every failing check and then ran the gates on the objects it left, so the second amd64-boot-qemu run ended with success and did not repeat the frame and stack checks that had failed | none | #51 |
| D7469 | 2027-01-01 | compiler | the AMD64 instruction table had a bare hlt row beside sti_hlt, so a source could write sti_irq() and then hlt() and lose a wakeup between them | type system | #2700 |
| D7470 | 2027-01-01 | kernel | the AMD64 trap dispatch declared no root effect, so a wait anywhere below a handler would have compiled and set IF inside the handler | type system | #2700 |
| D7471 | 2027-01-01 | test | the boot check's notify case passed with a notify that did nothing, because earlier ticks had left the event set | test | #2700 |
| D7472 | 2027-01-01 | test | the boot check took an APIC timer count of zero as a pending interrupt; QEMU raises it later, so the planted split of sti and hlt passed in one of two runs | test | #2700 |
| D7473 | 2027-01-01 | worker-slip | a new static_assert of KERNEL_PREEMPTIBLE had no entry in the premise list | build check | #2700 |
| D7474 | 2027-01-01 | worker-slip | a new local APIC register had no entry in the sourced offset table | build check | #2700 |
| D7475 | 2027-01-01 | test | the qemu vCPU schedstat check took no sample in one allbuild on a loaded host and passed alone afterwards | none | #2700 |
| D7476 | 2027-01-01 | kernel | the new AMD64 user fault syndrome put the leaf-table-present answer on bit 40, inside the nine-bit vector field at bits 32 to 40, so a fault with a present leaf table decoded as Other | build check | #2803 |
| D7477 | 2027-01-01 | worker-slip | the extended amd64_tables test ran more instructions than linuxcheck allows one program in the interpreter | build check | #2803 |
| D7478 | 2027-01-01 | worker-slip | a setter added to page_table.tkb for a file outside the boot image was an unused function of that image | build check | #2803 |
| D7479 | 2027-01-01 | worker-slip | the 64-bit counter moved from its arm64 file to a shared file, and the arm64 file, left with no function, stayed in the list of files checked for unused functions, which the compiler refuses | build check | #2803 |
| D7480 | 2027-01-01 | worker-slip | the AMD64 compile check kept a stand-in definition of uart_putc after the arch file it stands in for came to use the real serial driver, so one of its units defined the function twice | build check | #2803 |
| D7481 | 2027-01-01 | compiler | the AMD64 exception entry chose swapgs by the saved cs alone, so a trap from ring 0 before the entry's swapgs or after the restore's swapgs (NMI, debug, double fault, machine check, or a fault of the iretq) ran its handler with the program's GS base | test | #2761 |
| D7482 | 2027-01-01 | kernel | the AMD64 descriptor tables gave the debug and machine check vectors no IST stack, so one arriving at a syscall before rsp moves would push its frame on the program's stack | test | #2761 |
| D7483 | 2027-01-01 | worker-slip | a scripted edit read a CRLF .expected file in text mode and wrote it back with LF line ends | none | #2761 |
| D7484 | 2027-01-01 | compiler | the AMD64 exception entry took or skipped swapgs by a branch with no serializing instruction after it, so a CPU could speculate the wrong path and address memory through the program's GS base (CVE-2019-1125) | test | #2820 |
| D7485 | 2027-01-01 | compiler | a second NMI, debug or machine check trap on an IST stack in use started at the top of the stack and the AMD64 entry saved its frame over the first one | test | #2819 |
| D7486 | 2027-01-01 | worker-slip | the host test's second trap on vector 8 was pushed without the error code word that the CPU pushes, so the refusal read shifted words | none | #2819 |
| D7487 | 2027-01-01 | worker-slip | a scratch script for evidence began each run with a recursive delete of its own directories, which the permission rules refuse | none | #2819 |
| D7488 | 2027-01-01 | worker-slip | a scratch copy of the entry image's directory included its run script, which finds the repository relative to itself and failed from there | none | #2819 |
| D7489 | 2027-01-01 | tooling | buildcheck_global_protection.py ran the boundary check of root 0's record on every global of UNSAFE_FORM, so any second row would have been judged by it | none | #2672 |
| D7490 | 2027-01-01 | worker-slip | the AMD64 entry image's expected output kept ring 3's old code selector when the selectors changed | none | #2711 |
| D7491 | 2027-01-01 | worker-slip | the AMD64 stack depth control compared a fixed fixture depth with the live row, so raising the row made the control fail | test | #2672 |
| D7492 | 2027-01-01 | worker-slip | the new disassembly expectation for preempt_word_add read the inline asm operand $1 as the immediate 1, while it is the delta register | none | #2803 |
| D7493 | 2027-01-01 | worker-slip | While PhysAddr was introduced, a physical number cast back with `as usize` was used as a kernel address in arm64 init_root, mmu_process_stack_l3 and riscv32 mmu_init_root | none | #2803 |
| D7494 | 2027-01-01 | worker-slip | A conversion call written inside an `unsafe` statement made its arguments not plain, so three mint files gained raw sites | build check | #2803 |
| D7495 | 2027-01-01 | tooling | The AMD64 boot files lack 13 `use` lines that the use-closure check of their image asks for (acpi_walk, pci, pci_msi, device_mmio names) | none | #2803 |
| D7496 | 2027-01-01 | tooling | the AMD64 boot image section of BUILD_CHECKS.md did not name six checks of an arm64 kernel, one of which reads both kernels skeleton facts | build check | #2778 |
| D7497 | 2027-01-01 | worker-slip | planted faults on copied fact tables tested nothing at first: a file that another target lists, one table where the check needs two, and a global appended in the use section | none | #2778 |
| D7498 | 2027-01-01 | kernel | the AMD64 device mapping reserved the interrupt controllers and the configuration windows but not the HPET or the FADT memory registers that the ACPI reader gives, so a BAR over one would be mapped | test | #51,#2701,#2812 |
| D7499 | 2027-01-01 | kernel | an AMD64 configuration window was reserved only after it was mapped, so a window that there was no room to map could be mapped as part of a BAR | test | #51,#2701,#2812 |
| D7500 | 2027-01-01 | kernel | the AMD64 device mapping reserved the kept interrupt controllers and windows only, so one that the hardware description dropped beyond its list size was not reserved | test | #51,#2701,#2812 |
| D7501 | 2027-01-01 | worker-slip | the host test was built with the object's name as the make target, which linked it with the C compiler and failed | none | #51,#2812 |
| D7502 | 2027-01-01 | worker-slip | a size comparison passed a list of files to git as one zsh word, so both measured images were the new one | none | #51,#2812 |
| D7503 | 2027-01-01 | worker-slip | the planted AMD64 images were first compiled by a recipe line without NICE_HEAVY | build check | #2809 |
| D7504 | 2027-01-01 | kernel | the ACPI reader gave only the FADT registers that power off and reset use, and the AMD64 device mapping reserved what the reader gave, so a BAR over an event, PM2, PM timer, general purpose event or sleep register in memory would be mapped | test | #51,#2701,#2835 |
| D7505 | 2027-01-01 | worker-slip | a new host case filled the reservation list with two more entries than a full description, forgetting the two that the case setup reserves | none | #51,#2835 |
| D7506 | 2027-01-01 | worker-slip | a new reader fixture gave the reset register and the sleep control register one address, so the listing could not tell their slots apart | none | #51,#2835 |
| D7507 | 2027-01-01 | worker-slip | searches for users of the instructions to delete were written in forms that printed a shell error and no match (an unquoted glob under zsh, a sed expression that the slash of a branch name ends); the empty result could be read as no user | none | #2838 |
| D7508 | 2027-01-01 | worker-slip | The AMD64 entry image first held the page tables of the kernel half in a mutable global that no type protects | type system | #2803,#2828 |
| D7509 | 2027-01-01 | worker-slip | Three planted programs of the AMD64 compile check expected diagnostics other than the ones the compiler gives for them (an integer literal, an unused must_use value, a witness refused by the confinement rule first) | build check | #2803,#2828 |
| D7510 | 2027-01-01 | kernel | the AMD64 device mapping gave the one mapping of an I/O APIC to any request of its base and size, so a BAR or MSI-X table of 0x20 bytes there took it from the I/O APIC driver and gave a device driver the redirection entries | test | #51,#2812,#2837 |
| D7511 | 2027-01-01 | worker-slip | a loop over branch names wrote a variable directly before a colon in zsh, which read it as a modifier, so the file was not read from each branch and the empty result looked like an answer | none | #51,#2837 |
| D7512 | 2027-01-01 | worker-slip | A scratch probe replaced kernel/mm/address_space.tkb in a tree of symlinks in which kernel/mm was one link to the real directory, so the checkout's file was overwritten with one line | none | #2803 |
| D7513 | 2027-01-01 | worker-slip | The room of the AMD64 direct map was written as 0x410000000000, which reaches 0x8000000000 into the process stack window | type system | #2803 |
| D7514 | 2027-01-01 | worker-slip | A first commit of this slice added amd64_pt_reserve_window with no caller in the boot image, so the AMD64 boot object did not compile at that commit | build check | #2803 |
| D7515 | 2027-01-01 | kernel | mmu_tlb_invalidate_all of AMD64 only loaded CR3, which keeps global translations, while the kernel's leaves are global and arm64's operation of that name drops everything | none | #2803 |
| D7516 | 2027-01-01 | test | linux_user/virtio_pci's case 'notify at an odd address' put the structure past the end of its BAR, so the BAR check refused it and the alignment check was never reached | test | #2673 |
| D7517 | 2027-01-01 | test | linux_user/virtio_pci's case 'capability past the last place' was refused for the zero its fake read past the first 256 bytes, so the bound on a capability's place was never reached | test | #2673 |
| D7518 | 2027-01-01 | compiler | the AMD64 entry's refusal of a second trap on an IST stack cleared the mark before loading the registers and iretq, and an NMI let in by any earlier exception's iretq in the handler could arrive there and was taken as a first one over the frame being restored; SPEC.md said this needed an exception at that instruction | test | #2830,#2819 |
| D7519 | 2027-01-01 | docs | the limitation list of the AMD64 descriptor tables still said that a second NMI, debug or machine check trap overwrites the first frame, after the entry had begun to refuse it | none | #2830 |
| D7520 | 2027-01-01 | test | the first form of the host NMI test let the first handler run overwrite the frame's return words before anything compared them, so a generator that copied the CPU's words too late passed | test | #2830 |
| D7521 | 2027-01-01 | test | the host harness wrote the ring 3 stack selector into the words of an injected NMI whose interrupted context was ring 0 | test | #2830 |
| D7522 | 2027-01-01 | test | a planted control of the stub test changed the stub from which the check itself takes the address of a body, so the control failed for another reason | test | #2830 |
| D7523 | 2027-01-01 | worker-slip | a worker started the full unit suite while it had been told to start none, and the permission check refused the command | none | #2830 |
| D7524 | 2027-01-01 | worker-slip | The AMD64 table layer was listed as a raw mint file while no image that the frame API check reads compiled it, so the check of the slice 6 branch failed | build check | #2803 |
| D7525 | 2027-01-01 | worker-slip | mm/table.tkb and kernel/cpu_control.tkb of AMD64 each declared a private constant named AMD64_CR4_PGE, which is one name in a program that holds both | type system | #2803 |
| D7526 | 2027-01-01 | worker-slip | A first commit of this slice made kernel_to_phys of AMD64 read an atomic word for addresses of the image, which gave the functions of kernel/mm/page.tkb that run before the MMU is on an effect that they may not have | build check | #2803,#2840 |
| D7527 | 2027-01-01 | worker-slip | the joined CPU stop of kernel/arch/amd64/kernel/halt.tkb called the bare hlt builtin, which the event wait branch removes, and that branch declared the effect word unsafe on the trap dispatch, which was gone from main: git merged halt.tkb without a conflict | type system | #51,#2700,#2803 |
| D7528 | 2027-01-01 | worker-slip | the joined list of the instructions with no operand that are safe named hlt and not cli_hlt | test | #51,#2700,#2755 |
| D7529 | 2027-01-01 | worker-slip | amd64_pt_link_directory of the PCI branch had no arm for the KernelHalfSealed step that the user table branch added | type system | #51,#2701,#2803 |
| D7530 | 2027-01-01 | test | the two AMD64 system call dispatch targets of the entry image and of linux_user/amd64_exception_frame declared no interrupt, exception or nmi effect, which the compiler requires of an exception_entry dispatch target | type system | #51,#2710,#2808 |
| D7531 | 2027-01-01 | tooling | kernel/arch/amd64/mm/table.tkb is in kernel/RAW_MINT_FILES and only the AMD64 entry image compiles it, so the frame API check found it in no signature table: kernelbuild failed and the public returns of the file had been judged by nothing | build check | #51,#2803,#2828 |
| D7532 | 2027-01-01 | tooling | the command line with which amd64-boot-qemu compiles its planted images had no --kernel-allowed-callers, so the platform access rows of #2673 judged none of them and the compile flag check refused the Makefile | build check | #51,#2673,#2809 |
| D7533 | 2027-01-01 | worker-slip | a hand resolution of the join doubled one comment line of the Makefile | none | #51 |
| D7534 | 2027-01-01 | docs | SPEC.md and TRUSTED_BASE.md stated no obligation for a ring 3 trap on an IST vector, whose frame stays on the per-CPU stack that the next such trap reuses | none | #2830,#2898 |
| D7535 | 2027-01-01 | docs | SPEC.md said that the AMD64 entry halts if the handler of the #UD of a refused trap returns, but the saved rip is the ud2 itself, so it raises #UD again | none | #2819 |
| D7536 | 2027-01-01 | docs | the event wait, its model and the sti_hlt comments said that no wake is lost without saying that this assumes no NMI between sti and hlt, which the SDM leaves open | none | #2700 |
| D7537 | 2027-01-01 | docs | a comment of the AMD64 boot trap handler kept a reason against the nmi rules that the halt no longer has | none | #2803 |
| D7538 | 2027-01-01 | docs | BUILD_CHECKS.md said that one name of the AMD64 boot image leaves a use closure while the joined inventory had two rows | none | #51 |
| D7539 | 2027-01-01 | docs | SPEC.md and a generator comment said that only iretq follows the restore's swapgs, which the return of an NMI no longer does | none | #2820,#2830 |
| D7540 | 2027-01-01 | docs | no trusted text said that the AMD64 device mappings are uncached only while IA32_PAT entry 3 keeps its reset value | none | #2803 |
| D7541 | 2027-01-01 | docs | the execution model exemption of the AMD64 device file counted three globals where it has five | none | #2701 |
| D7542 | 2027-01-01 | docs | a limitation comment of the AMD64 clock said that no ACPI table is read, while the boot reads several | none | #2803 |
| D7543 | 2027-01-01 | test | amd64-boot-qemu linked its planted images without mm/tlb.S, which the boot image had come to need, so their links would have failed on two undefined symbols | test | #2803,#2809 |
| D7544 | 2027-01-01 | worker-slip | the boot_once stop change put a use declaration after an item of pool_lock_check.tkb, so eight programs did not parse, and left three use closure rows that its new use chain made stale | type system | #51 |
| D7545 | 2027-01-01 | test | the shared QMP reply reader took at most 64 KiB of a line and answered an empty reply for a longer one, so the AMD64 boot lane, whose page listing is 88 KiB, failed with a refused monitor command | test | #51,#880 |
| D7546 | 2027-01-01 | worker-slip | the AMD64 memory set-up added direct map cases to the amd64_tables host test and took it over the 1,000,000 interpreter instructions that make linuxcheck allows one program | none | #51,#2803 |
| D7547 | 2027-01-01 | worker-slip | the QMP reply case was added to check_kernel_ddb_postmortem_controls.py without a new run beside a CPU hog, so its row in timing_controls_hogged.tsv named the old file and slowcheck failed | none | #51 |
| D7548 | 2027-01-01 | kernel | the ACPI reader passed over DMAR and IVRS, so the AMD64 device mapping did not reserve the IOMMU registers and a BAR over them would be mapped | test | #51,#2812,#2836 |
| D7549 | 2027-01-01 | worker-slip | a new host test helper took a case name as a raw pointer, which the raw parameter check refuses without a reviewed row | none | #2836 |
| D7550 | 2027-01-01 | kernel | the typed physical address added a phys_to_kernel call to the arm64 unlink of a user leaf table, which a debug image keeps as a call, so the linked L3 retirement invariant failed and neither arm64 debug image was built | none | #51,#2803 |
| D7551 | 2027-01-01 | tooling | the trust ledger's build-measured judge counts are recorded only by an append with a build and no gate compares them with one, so main's last entry, measured before a rebase over later tcp work, says 4004 range obligations where a build of main gives 4026 | none | #51,#952 |
| D7552 | 2027-01-01 | tooling | the rebase over #2738 took the declaration of mmu_process_stack_release out of address_space.tkb and the AMD64 compile check of the joined branch still read it there | none | #51,#2738 |
| D7553 | 2027-01-01 | kernel | the AMD64 boot image mapped writable data directly below the boot stack guard as soon as .data was not empty, so a fault with the stack pointer at the guard bottom pushed its frame into that data and was reported as a page fault, not a double fault | build check | #2671 |
| D7554 | 2027-01-01 | worker-slip | a rebase loop of the join staged docs/BUILD_CHECKS.md after its resolver had failed, so a commit carries conflict markers, and one intermediate commit carries a marker line in DECISIONS.md | none | #51 |
| D7555 | 2027-01-01 | tooling | the AMD64 compile check recorded its arch compiles under the paths of a temporary symlink tree, so the source coverage check saw five AMD64 files compiled by no gate lane and a land's allcheck would have refused the join | none | #51,#1973 |
| D7556 | 2027-01-01 | kernel | the pipe ring, pty, epoll and mremap code that main had gained took a physical address as usize, which the join had made PhysAddr | type system | #51,#2803 |
| D7557 | 2027-01-01 | kernel | the blocking terminal write fix slept a terminal with O_NONBLOCK, which main gained while the join waited, instead of answering the queued count | test | #51,#2378 |
| D7558 | 2027-01-01 | tooling | checkpoint_rebase.py re-appends trust ledger entries without --build-dir, which the checker needs for raw sites, so it stopped with the ledger uncommitted | none | #51,#1438 |
| D7559 | 2027-01-01 | tooling | measure_trusted_base.py reads every deps.d under the kernel build directories, so one left by a weekly control object that the prebuild does not rebuild named a file main had removed and failed allcheck-prebuild | none | #51,#1622 |
| D7560 | 2027-01-01 | tooling | the clock check of amd64-boot-qemu compares host time with the guest clock, so a loaded host failed it (1.500 s against 1.000 s) and the same image passed alone | none | #2699,#2906 |
| D7561 | 2027-01-01 | worker-slip | #2828 S1 was written while builds were not allowed and would not have compiled: eleven struct values were bound with plain let and two immutable payload binders had their address taken | type system | #2828 |
| D7562 | 2027-01-01 | test | two planted controls of riscv32-core-qemu-controls matched nothing after #2828 S1 changed the text they replace | build check | #2828 |
| D7563 | 2027-01-01 | kernel | the leaf install permit of #2828 S1 as first written was indexed by the address of the leaf value, not by the value that is written, so a let mut leaf could be reassigned between the permit and the write | type system | #2828 |
| D7564 | 2027-01-01 | worker-slip | #2828 S1 made the AMD64 boot image compile mm/user_pte.tkb, which was in no list of the unused-function check | build check | #2828 |
| D7565 | 2027-01-01 | test | the qemu vCPU schedstat check took two samples in one slowcheck on a loaded host and passed alone afterwards | none | #2730 |
| D7566 | 2027-01-01 | worker-slip | an edit script of the #2710 slice rewrote a CRLF expected-output file through Python universal newlines, which turned every line ending and left a whole-file diff | none | #2710 |
| D7567 | 2027-01-01 | worker-slip | a local of the virtio-pci capability check was named with a reserved word, in code committed while builds were not allowed | none | #2870 |
| D7568 | 2027-01-01 | worker-slip | a list of files passed to git as one unquoted zsh word gave an empty diff, which was read as the files being the same on main | none | #2870 |
| D7569 | 2027-01-01 | test | 13d42e4a1 rewrote test/dune and dropped the two stanzas of test_init_link and test_stored_prefix, so their 16 cases were not built or run for three weeks, and the stored-prefix fixtures went stale against the unsafe rule of #2158 | test | #2866 |
| D7570 | 2027-01-01 | compiler | init_flow resolved a contract parameter to no place when the argument lay inside tracked storage that no place names (an element of an array of records, a sub-slice with bounds that are not linear, a slice of a field of an element, a pointer cast of a part), and a requires that resolved to nothing was dropped instead of shown for the enclosing leaf, so a callee read uninitialized memory in a program without unsafe | test | #2988 |
| D7571 | 2027-01-01 | compiler | the rule that a guarded Place field holds linear content matched only the spelling Place(T) as a generic instance, which the declared-type resolver had already rewritten to a variant, so the check never ran | test | #2988 |
| D7572 | 2027-01-01 | test | new negative cases used constructs that only AArch64 has without selecting that target, and the riscv32 rerun of the fixtures refused the three | build check | #2988 |
| D7573 | 2027-01-01 | worker-slip | a second full build was started while the first one of the same worktree still ran, and both wrote one log | none | #2988 |
| D7574 | 2027-01-01 | compiler | a global initializer that is alignof(T) or contains_stable_owner(T) alone is accepted by the checker and refused by code generation as an unsupported constant expression, while the same value with `as usize` and a sizeof or offsetof alone are accepted | test | #2988,#2990 |
| D7575 | 2027-01-01 | worker-slip | a test binary older than its source was run, because only the alias for its input files was built | none | #2988 |
| D7576 | 2027-01-01 | test | drafts of the new negative cases failed their first run: unprotected mutable globals, a runner that did not catch an error of code generation, and a probe flag read as the external entry of the test | test | #2988 |
| D7577 | 2027-01-01 | worker-slip | a background shell command waited on its standard input forever and was stopped later | none | #2988 |
| D7580 | 2027-01-01 | compiler | init_flow decided in one match which contract arguments to leave unread and in another what to ask of them; a sub-slice with bounds that are not linear, or a cast, of a slice binding was unread and asked nothing, so a callee read uninitialized memory in a program without unsafe | test | #2991 |
| D7581 | 2027-01-01 | compiler | requires init of a type with padding asked nothing of an argument that names no place (a reference held in a value), and the callee takes the padding of a borrow uninit parameter as written, so it could view bytes that nothing wrote | test | #2991 |
| D7582 | 2027-01-01 | worker-slip | two catch-all annotations were written on matches that the compiler-matches ledger does not count, and the first full build refused them | build check | #2991 |
| D7583 | 2027-01-01 | worker-slip | the compiler source was edited while a full build of the same worktree ran, so the run mixed two compilers and its linux_user dependency lane failed | none | #2991 |
| D7584 | 2027-01-01 | tooling | check_slot_pool_entries.py is again near its CPU member budget (1.7 s of 2.0 s alone), so a busy host turned one full build red while the check itself passed (not fixed) | build check | #1328 |
| D7585 | 2027-01-01 | test | two drafts of the new padding cases failed their first run for another reason: a reference cannot be a return type, and a let of an address without an annotation is a raw pointer | test | #2991 |
| D7586 | 2027-01-01 | kernel | fork compared a page's mapping count with a number of address spaces read earlier under another lock, so forks on another CPU in between made a right count look too high: EAGAIN and a false INVARIANT BREAK (pull request #2970) | type system | #2261 |
| D7587 | 2027-01-01 | docs | the pull request moved the mapping bound and its probe and left two descriptions behind: the resource table said that one more address space makes a refused retain succeed, and the lock order note of the page allocator named an outward call that had moved away | none | #2261 |
| D7588 | 2027-01-01 | kernel | descriptor lookups read the entry in a hold of the table and looked at the open file after it, so a dup3 that ended the old file in between made a number that was open all the time look closed: EBADF (pull request #2983) | test | #2621 |
| D7589 | 2027-01-01 | test | the dup3 probe put the same file in the place in every round, so after the first round no file ended and a lookup beside it could not fail (pull request #2983) | test | #2621 |
| D7590 | 2027-01-01 | kernel | socket() and accept wrote the port, the address and the address reuse option of a new socket with no lock, while a look for a free port on another CPU reads those fields of every shared object under the reference count lock | type system | #2135 |
| D7591 | 2027-01-01 | worker-slip | a check that runs make was run by name while the coordinator had every make on hold for a land | none | #2935 |
| D7592 | 2027-01-01 | worker-slip | the new file profile_mode.tkb declared a mutable global with no execution model assertion or exemption, so the first kernel build of the branch failed | none | #2934 |
| D7593 | 2027-01-01 | worker-slip | the new neutral file profile_mode.tkb compiles for AMD64 and was not added to the list of covered files, so the AMD64 compile check of langcheck failed | none | #2934 |
| D7594 | 2027-01-01 | test | the qemu vCPU schedstat control took three samples in one slowcheck on a loaded host, fewer than the four it needs, and failed | none | #2730 |
| D7595 | 2027-01-02 | tooling | the devcontainer could not build its opam switch: ocaml-lsp-server 1.26.1 does not compile against stdune 3.25.0 or later and states no upper bound | none | #2910 |
| D7596 | 2027-01-02 | test | the resource lease test killed the children of a background job to end a lease holder, and bash 5.3 execs the holder as the job itself | test | #3009 |
| D7597 | 2027-01-02 | tooling | dune 3.26.0 of the new Ubuntu 26.04 switch writes a lower bound on menhir into takibi.opam, so the first land on it found the tree dirty | test | #2910 |
| D7598 | 2027-01-02 | worker-slip | a changed timing control was queued without its run beside a CPU hog, and the precheck of the land refused it | test | #3009 |
| D7599 | 2027-01-02 | tooling | check_rpi5_set_kernel_byte_controls.py used 4293 ms of CPU in a land on the Ubuntu 26.04 container, over its 2000 ms budget and just over 18 times the reference script, and the land queue dropped the branch as the culprit | build check | #1328 |
| D7600 | 2027-01-02 | compiler | class: a safe program wrote the private fields of a struct through a writable byte view, a header overlay, a raw cast or a typed region over bytes, because privacy was a rule about names and not a claim on the bytes; the IoHandle address was one such field | type system | #2987 |
| D7601 | 2027-01-02 | tooling | make prune-worktrees ALL=1 took the mtime of each logs/HEAD as the time of last use; reflog expiry in Git maintenance rewrites every reflog, so all trees looked just used and none was removed | test | #3004 |
| D7602 | 2027-01-02 | worker-slip | the extended prune-worktrees control reads the clock and was committed without a run beside a CPU hog, so langcheck refused it | none | #3004 |
| D7603 | 2027-01-02 | kernel | rmdir of an ext2 directory that had grown past one block answered EIO: the check before the release still asked for a size of one block after directories had learned to grow through the indirect block | test | #1102,#2629 |
| D7604 | 2027-01-02 | docs | the unlinkat row of kernel/SYSCALLS.md, kernel/README.md and a comment in ext2_syscall.tkb said a file that reaches an indirect block is not released, after the release walk already freed indirect blocks | none | #2629 |
| D7605 | 2027-01-02 | kernel | the UART terminal had no wait queue, so a ppoll of it alone with a timeout armed only its deadline and slept it out although input had come | test | #2099,#1957 |
| D7606 | 2027-01-02 | kernel | the predicate for the in-place sleep of ppoll listed the kinds of file that take it and a pseudo terminal was not among them, so a poll of one pty did not wait | test | #1957 |
| D7607 | 2027-01-02 | kernel | by the same list, a ppoll without a timeout of one negative descriptor, or of a full terminal for POLLOUT alone, returned 0 at once | test | #2049 |
| D7608 | 2027-01-02 | docs | kernel/README.md said that a ppoll timeout is never armed and two comments in syscall.tkb named limits that were gone | none | #1957 |
| D7609 | 2027-01-02 | test | the terminal check of the CPython canary sent ^C once it had read the line of its child, and the child could still be inside that print, so its SIGINT handler entered the buffered standard output again and CPython raised RuntimeError | none | #3002 |
| D7610 | 2027-01-02 | test | the host reference of the CPython canary ran two checks that qemu-aarch64 user mode cannot judge, and any failed check there made the verdict say that the fault was in the image | test | #3001 |
| D7611 | 2027-01-02 | test | the cpu_clocks check of the CPython canary judged one measurement of a thread CPU clock, which also counts the time the host takes from the guest while that thread runs, and its bare asserts did not say what they saw | none | #3002 |
| D7612 | 2027-01-02 | not-a-defect | a raw address of uninitialized output formed in unsafe satisfies a requires init; the maintainer keeps the spelling on the trusted boundary and SPEC.md states it | none | #2996 |
| D7613 | 2027-01-02 | tooling | chromebook_console.py read `$` in --expect as the end of what had arrived, so a pattern could match a line still being received | test | #2678 |
| D7614 | 2027-01-02 | tooling | chromebook_console.py read older output for a fixed 0.3 s before a send, while the security chip keeps unread output and delivers it at open | test | #2678 |
| D7615 | 2027-01-02 | worker-slip | a read loop without the reviewed-wait marker and stand-in byte strings shaped like kernel log lines failed two members of the fast gate | build check | #2678 |
| D7616 | 2027-01-02 | worker-slip | a throwaway script that searched for the boot keys looked for the report only after the last key was released and called a boot a failure | none | #2678 |
| D7617 | 2027-01-02 | worker-slip | ledger rows were appended by a script without regenerating docs/DEFECTS.md, and two fast gate members and the relayout control failed | build check | #2678 |
| D7618 | 2027-01-02 | tooling | the ext2 fixture image recipes copy files with e2cp and e2mkdir, which give an inode the uid and gid of the user who runs them, so each image differed by who built it | build check | #2994 |
| D7619 | 2027-01-02 | tooling | e2cp gives a file the mode 0666 less the umask of the builder, so the files with no execute bit in the ext2 fixture images differed between builders | build check | #2994 |
| D7620 | 2027-01-02 | worker-slip | a worker named a C compiler that is not installed, and the rest of its chained command ran with an unset evidence directory after the built images had been removed | none | #2994 |
| D7621 | 2027-01-02 | test | a symlink fixture expected owner 0:0 of a file that debugfs had written, but the image files carry the uid of the account that built them | test | #2632,#2994 |
| D7622 | 2027-01-02 | kernel | chown and utimensat with AT_EMPTY_PATH and AT_FDCWD named the root directory after the merge of two branches: one resolved that pair to the root, the other made the working directory changeable, and git reported no conflict in the function | test | #2630,#2632 |
| D7623 | 2027-01-02 | docs | the access row of kernel/SYSCALLS.md still said relative paths use the root current directory after chdir was added | none | #2630 |
| D7624 | 2027-01-02 | kernel | stat and fstat answered a constant st_nlink, 1 for a file and 2 for a directory, instead of the count in the inode | test | #2059 |
| D7625 | 2027-01-02 | kernel | a symlink with a target over 60 bytes, as host Linux makes one, was refused as an invalid inode, so a path through it answered EIO | test | #539,#2628 |
| D7626 | 2027-01-02 | kernel | unlink and rename ignored a slash after the name of a file, where Linux answers ENOTDIR | test | #2628,#2629 |
| D7627 | 2027-01-02 | worker-slip | a draft of the branch added the amd64 link and symlink numbers without adding them to the old-call list of the linux_user table test, which then failed | test | #2628 |
| D7628 | 2027-01-02 | worker-slip | a draft of the branch added the splice flags without listing them as constants of no uapi header, and the user ABI build check refused the kernel | build check | #2659 |
| D7629 | 2027-01-02 | kernel | after the merge of two pull requests, copy_file_range and splice wrote a file without taking its set-user-id and set-group-id bits: one had made write and truncate take them, the other added two writers that call the ext2 layer directly, and git reported no conflict | test | #2632,#2659 |
