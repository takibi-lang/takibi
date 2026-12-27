# Known intermittents

What a red lane is, before you diagnose it. One row per live intermittent, so
the minute between "CI is red" and "I know which question I am answering" is a
grep rather than a re-derivation.

This suppresses and retries nothing. Every lane still fails rather than warns,
and a row here changes nothing about a red run except how long it takes to
know what it is. The diagnosis lives on the issue; this file is only the map
from a symptom to its owner.

**Symptom** is a literal string the product can emit -- grep a UART log, a
`.actual`, or a lane's `run.log` for it. It must still appear in a kernel
source line, a view expectation, or a runner under `scripts/`;
`scripts/check_known_intermittents.py` refuses a row whose symptom no longer
exists anywhere, because a row that describes nothing is worse than no row.

**Rate** says what was measured over what. "Unmeasured" is an allowed and
honest answer; a borrowed rate is not.

**Issue** must still be open. `scripts/slowcheck_known_intermittent_issues.py`
refuses a row whose issue has closed, so closing an issue forces its row to be
removed or re-attributed. It asks GitHub, which is why it is in `slowcheck`
rather than `langcheck`, and why `make cicheck` needs `gh` authenticated --
an empty table asks nothing at all. That gate passes the closing land itself,
because the issue is still open while it runs, so `scripts/land.sh` also runs
`find_stale_issue_workarounds.py --closing-range` on the candidate. It refuses a
range whose commit messages close an issue that a row still names (#1708).

**Last seen** is what lets a quiet row be retired on evidence rather than on
hope. Nothing enforces it; it is the column a person reads when deciding
whether a row has gone quiet or has merely stopped being looked for.

| Symptom | Rate | Issue | Last seen |
| --- | --- | --- | --- |
| `workload: busy pair STARVED: a wait passed its bound` | 1 land.sh allcheck on 86bf0439 (race-window 609's armed kernel); 0 of 4 standalone | #690 | 2026-10-03 |
| `passed, so the window was not crossed` | 1 land.sh allcheck on 660efe01 (race-window 609's reverted run); 0 of 3 standalone | #685 | 2026-10-03 |
| `the payload never asked for its input` | 1 of 9 cicheck runs after the alloc-rollback split | #607 | 2026-10-04 |
| `workload: peer read 98304 pattern bytes` | line MISSING from peer_filesystem.actual: 2 of 7 local cicheck runs; 0 of 47 standalone. The uart-wake lane reports the same stall as `the peer console writer never delivered its last record`: 1 of 1 cicheck, 0 of 4 standalone, 0 of 30 peer-suites run six at a time | #604 | 2026-09-29 |
| `retired different work in their cold and warm passes` | 1 of 4 local RPi5 runs on 2026-09-29, every warm pass on CPU 2; 1 of 3 on 2026-09-30 in land.sh (4 of 8 rounds disturbed); 1 land.sh on d54eda1e (4 of 8); 1 land.sh on d7e56b6d (4 of 8); 1 land.sh on 6b0bc047 (4 of 8); 1 land.sh on 0cabdb42 (4 of 8, every cold pass on CPU 3, about +19300 instructions), 0 of 1 rerun on the same head | #649 | 2026-10-12 |
| `ARP while HTTPd is listening` | 1 of 30 standalone samples; again in a local allcheck on 8f289250, beside a settings_wake failure (#667) | #605 | 2026-09-30 |
| `the scripted BREAK never fired` | 1 CI run since e824b030 (run 36207501077); 1 land allcheck on aa2b7dd2 with CPU 1 in virtio-blk completion wait; 0 of 10 earlier local runs | #603 | 2026-10-04 |
| `fd refcount contention: failed` | 1 local allcheck aggregate on cf83193d, in race-window 609's armed run (host load 18), secondary one cycle ahead of its limit; 0 of 3 standalone | #670 | 2026-10-01 |
| `BREAK inspection did not resume boot` | 2 local allcheck aggregates (16fecc62, becb8ea6), each after `ddb: continuing` and further guest output; 0 of 3 standalone | #676 | 2026-12-02 |
| `network init contention: failed` | 1 of 2 local allcheck aggregates on 563cb5f0, in `pool_contention`, with no counts line; 0 of 3 standalone | #654 | 2026-09-30 |
| `the shell did not answer an empty line before the phase` | 1 of 2 local allcheck aggregates on 563cb5f0, in race-window 633's churn; 0 of 3 standalone; again on 655f9c49, the console lock's first stage; 2 of 4 land.sh aggregates on 2026-10-02, 0 of 3 standalone each time; 1 land.sh aggregate on 65848844; recorded again in race-window 633 armed on bd067a38 under the QEMU timing policy | #655 | 2026-10-05 |
| `peer exit boundary was not reached within` | 1 land.sh allcheck on a1c020f8 (4085 ticks, QUIET: every vCPU ticked); 0 of 2 standalone on the same stack; 0 of 1 on origin/main 98c997a9 beside 16 host CPU burners | #1544 | 2026-12-06 |
| `idle but no ticks` | core 2, 1 kernelcheck-qemu-main and 1 of about 7000 bring-up boots, silent for about 5 s, both before guests ran without transparent huge pages; no host-side capture of either, so not explained. A new hit archives `vcpu-schedstat.log`, whose `sys` and `flt` say whether the vCPU was stopped in the host kernel | #1946 | 2026-12-20 |
| `ash command response` | 1 land.sh allcheck on 34044bd5c (host load 42 to 53); a silence of 45 s at an unrecorded step, no capture kept, so not explained. Since then the limit counts the guest's own ticks, the failure names the step, and the archive has `vcpu-schedstat.log` | #2004 | 2026-12-21 |
| `race had two winners, so` | 1 land.sh allcheck on 1a5242ac (profile #1339 control); 0 of 2 standalone | #1833 | 2026-12-17 |
| `the guest never announced its HTTP listener` | 1 land allcheck on 7f93e7892 (race-window 1481-selected-busy, silent for 80 s in peer-mutate's truncate race); 0 of the standalone runs of that window that day | #2733 | 2026-12-27 |
| `core 0 did not reach` | affinity-gdb rollover mode, loaded host. 1 closing run on 2c9bbc547 (the message ended "the first tick wait"), passed on the rerun; base not run. 1 closing run and 1 of 3 reruns on 7226d99b9 (ended "disable_irq in secondary_ticks_independent_for"); its kernel.elf is byte-identical to that of 87beff0a1, which passed its 1 run | #2752 | 2026-12-27 |

## Reading a row

`process image: target root FELL BACK TO 0 uses=` and the rest are below.

**A row was removed here on 2026-09-20, and how it ended is worth the space.**
`process table: records MISSING` was this table's first row and its first
re-attribution: from #514 to #569, once splitting the report showed every
reproduction was a RELEASED slot rather than #514's not-yet-written one.

It turned out not to be a race that needed closing. Every slot walk reaches
its slots through a cursor that probes under the pool lock, sees Live, DROPS
the proof, and returns a bare slot number; the caller looks that number up
again. A reap in the gap is a walk that raced -- and the walk already handles
it, because the absent record reads back Free and the walk skips it. The
defect was that the lookup counted it as a missing record, and a view
asserted that counter at zero. An expected race was failing the lane about
three `make cicheck` runs in eight.

The event still happens at the same rate and is now reported as one, on
`process walk: slot freed under a walk`, under a prefix no view asserts. A
counter that fires when nothing is wrong is not a detector, which is the
half worth remembering: the fix was to stop calling it a defect, not to add
a lock. Two rounds of locking were tried first and neither helped -- the
freeing side takes the POOL lock and the walk holds the RUN lock, so they
never excluded each other.

**The settings_wake row was removed on 2026-12-09.**
`workload: settings wake FAILED: the reader is still asleep` (#667) is
retired. The generic UART RX dropped wake it most resembled was fixed in
e4501285 (#1470), and the remaining explanation was starvation under host
load. origin/main's settings path matches the TerminalSettingsWake model,
and every 200-tick capture came from the reverted control
(qemu-race-635-reverted), not from main. The model and the stage diagnostic
483179e96 (published in f79e87ef) remain the guard: a new capture reopens
#667 with those diagnostics attached.

The FAILED line still appears in every allcheck log, and neither occurrence
is the stall. `scripts/check_kernel_ddb_postmortem_controls.py` feeds
`scripts/run_kernel_uart_driver.py` a synthetic copy, which prints four
`[kernel/uart] fixture failed; asking for a serial BREAK: workload: settings
wake FAILED` lines; and the 635-reverted control prints the real line as the
expected signature its PASS requires. Only a capture whose MANIFEST names a
lane other than `qemu-race-635-reverted` reopens #667.

**A second row was removed on 2026-09-20.**
`process image: target root FELL BACK TO 0 uses=` reported
`process_image_root_index` answering root 0 for a target that was not a valid
slot -- and root 0 is BusyBox init's live image, so a reader taking that
answer was inspecting PID 1's address space by accident. The fallback is gone
(#516): every reader opens `ProcessImageTargetRootResult` and refuses.

Removing it found one reader that had been passing by luck. The httpd
loader's `map: pie pages=157 clean` asserted the user window was clear
through that fallback, after `process_image_unmap_pages` had already cleared
the target -- so it was asking about no target and being answered about root
0, which happened to be the root it had mapped into. It names that root now.

**#563's row was replaced on 2026-09-20 by the defect that closing it found.**
The napping-process stall is answered: `/bin/affinity` now checks the status
`wait4` already wrote, and a SIGTERM reaches a napping child -- on the same
core and, in a second arrangement, sent from core 0 to a child pinned to CPU
1. That is asserted on both platforms every run, so the stall's shape fails a
lane instead of holding one for 202 seconds.

Building that second arrangement is what found **#571**: the REAP after the
signal intermittently answered something other than the child's pid, which was
the peer-exit collection path rather than anything about signals. Its row was
removed on 2026-09-21 and the retry loop it stood on is gone.

**The table was empty for a day**, between #571 closing on 2026-09-21 and
#585 being filed on 2026-09-22, and the way it filled again is the part
worth keeping. #571 was closed by making its interleaving happen on purpose:
`kernelcheck-affinity-gdb-qemu`'s reap mode stops core 0 between wait4's two
walks of its child list and lets only the peer run, so the defect fails a
lane on every run instead of three runs in forty. A rate got it filed; only a
deterministic lane keeps it closed.

**#585 was the GATE mode of that same lane, filed and closed on 2026-09-22,
and it was never the kernel.** The check identified the probe's gate hit by
reading the rewound exception frame's saved syscall number, and skipped any
hit whose frame it could not read on the reasoning that such a hit belonged
to another process. gdb reads guest memory through the translation the
stopped CPU has active, which at the gate is the PROCESS's root -- and a
process root maps the kernel image's identity block, not every page the page
allocator hands out for a kernel stack. Whether a boot's stack run landed
inside that block was luck, so the probe's own hit came back `Cannot access
memory at address 0x406afd10` about one boot in ten and was counted as
somebody else's.

The check is register-only now: the dispatcher takes the syscall number as an
argument, so the same condition that already matched core 0's rerun
identifies the call on CPU 1 before the gate fires for it. Worth keeping
because the shape generalises -- **a gdb check that reads kernel memory is
reading it through whatever address space the guest happens to be in.**
