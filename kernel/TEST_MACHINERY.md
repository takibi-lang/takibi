# Kernel-side test machinery

This inventory describes test-only behavior and evidence in the maintained
kernel as of 2026-09-24. DDB and boot probes that measure kernel internals,
including contention, allocator, and virtio probes, are ordinary kernel
evidence and are outside this inventory.

## Userspace checks for ext2 behavior

The checks that exercise Linux-visible directory operations run through
BusyBox in the shared ash fixture, `kernel/tests/common/ash/ash.stdin`:

| Behavior | Userspace check |
|---|---|
| `mkdirat` and `unlinkat` for `mkdir`, `rmdir`, and `rm` | Creates, checks error cases, and removes entries in `/etc` on both platform lanes |
| `renameat` for `mv` | Renames files and a directory, replaces a file, and checks refused cases |
| Directory growth, enumeration, and dead-record reuse | Creates five 200-byte child names directly in `/etc`, lists all five, removes the last one, recreates that same 200-byte name, and lists again. BusyBox `stat` observes `/etc` at `st_size=2048` before and after reuse through `newfstatat` |
| File reads, including multiple data blocks | BusyBox `cat` checks `/hello.txt` and the complete 3200-byte `/large.txt` |
| File truncation and extension | `/bin/user_payload` opens `/mutable.txt` with `O_TRUNC`, writes `tiny\n`, reads it back and checks EOF, then writes and reads `extended ext2\n` and checks EOF again, then writes `EX` at offset 0 without `O_TRUNC` and reads `EXtended ext2\n` (#1019) |

The shell outputs for the long directory names are compared exactly. This
proves `ls` walks both directory blocks and that userspace can remove an
entry from the newly allocated block. `newfstatat` exposes the
directory's `st_size`; the ash fixture verifies the second block remains the
same size after the dead record is reused. It removes every probe directory
but leaves `/etc` grown on disk. The QEMU runner checks the guest's whole disk
after the session with `scripts/ext2_postcheck.py` (`e2fsck`, free counters
against the bitmaps, known divergences; #1033), as every runner with a
writable disk does.

## ext2 equivalence with Linux (tier B)

`kernel/tests/ext2_eq/ops.eq` lists rows of file operations, each recorded
as matching Linux or as a known divergence naming its issue (GitHub issue
#1034). `scripts/ext2_eq.py gen-sh` turns it into `/lib/ext2-eq.sh`, which
`/etc/init.sh` runs after `/bin/user_payload`, logging to `/eq-log`, only
when `/lib/ext2-eq.enable` exists: `scripts/run_kernel_qemutest.sh`, the one runner
that compares the rows, plants it in its copy of the disk (and not under
`KERNEL_QEMU_EXT2_EQ=off`, which the race-window lanes set), so no other
lane pays for them (#1075). The same runner plants the sparse
doubly-indirect `/lib/ext2-eq-dind` (`ext2_eq.py fixture`) that row
`truncate_dind` adopts, since the kernel cannot write one (#1021). The
expected log is host Linux's: `make linuxcheck` runs the same script under
the pinned BusyBox in qemu-aarch64 user mode and refuses a committed
`host.expected` that differs. After the qemu-main session the runner writes
the tree host Linux left onto a pristine image with `debugfs -w` and
compares the two disks logically (types, modes, sizes, link counts,
`i_blocks`, contents, directory entries, counters against bitmaps, and no
unreachable allocated block or inode). A row whose outcome differs from the
one recorded fails, so a fix flips its row in the same commit. Host Linux is
not loop-mounted: the host offers no loop device and no root.

RPi5 provisions the ext2 root onto the USB medium, verifies the copy, and
mounts that same device as the root filesystem. The shared userspace checks
therefore exercise the USB backend directly; there is no separate unmounted
USB mutation fixture.

## Direct ext2 fixture entries that remain

`kernel/init/ext2_fixture.tkb` runs the remaining checks before userspace
starts:

| Probe | Why it remains in the kernel fixture |
|---|---|
| `ext2_bitmap_roundtrip_check` | Allocates and releases a block and inode, then checks the ext2 free counts returned to their starting values. Those bitmap counts are not exposed by a Linux syscall. |
| `ext2_owner_roundtrip_check` | Checks that linear block and inode owners can be claimed and returned. Owner tokens are a kernel-side resource contract. |
| `ext2_create_check` and `ext2_create_in_directory_check` | Exercise regular-file creation with initial content through the ext2 API, a shape no syscall has: `openat` with `O_CREAT` makes an empty file (`ext2_create_empty_file_in`), which the userspace payload exercises. |
| `ext2_read_fast_symlink` for `/latest` | The ext2 path walker does not follow symlinks, so userspace cannot read the target through this path yet. |

The direct reads of `/hello.txt` and `/large.txt`, the directory-growth
fixture, and the write/truncate check for `/mutable.txt` were removed. The
ash fixture now checks the first two through `cat` and the directory through
`mkdir`, `rmdir`, `getdents64`, and `stat`; the EL0 payload checks truncate and
extend through `openat`, `write`, `read`, and `close`. The old file-syscall
counters and partial-write flag were removed at the same time: userspace now
prints success lines only after checking the syscall return values.

## Test-only syscalls

The private AArch64 syscall numbers are 451 through 453 in
`kernel/kernel/syscall.tkb`. They are not Linux ABI promises.

| Number | Name | Why a userspace fixture uses it |
|---|---|---|
| 451 | UART RX wait | The forked child in `/bin/user_payload` blocks for serial bytes so the parent can stay runnable. The fixture needs a single explicit wait/wake point to prove the scheduler moves that child from blocked to ready. |
| 452 | Parent progress | The parent reports after its compute section while the child is still blocked. This proves the two-process ordering that the UART scheduler probe requires; ordinary userspace output cannot establish the child's kernel wait state. |
| 453 | Workload progress | Busy-pair and peer workloads report checksums, completed rounds, and wake milestones. The kernel compares the reports and directs the fixture's stop, exit, or respawn boundary. |

The scalar UART fixture selects noncanonical input with echo off before its
fork and restores the inherited attributes after collecting the child. Its
IRQ path delivers directly into a blocked syscall frame; queued bytes must
therefore also be readable without a line delimiter. The UART-wake QEMU lane
stops the real scalar calls and seeds a queued prefix and suffix after the
first IRQ-delivered byte. Every byte must be consumed in order without another
interrupt. A canonical-input control must fail nonzero with the queued-byte
diagnosis before the lane can pass.

The DDB QEMU lane stops the armed busy worker between its peer-exit reply
and its exit syscall. Its affinity must admit only that peer. The lane sets
a pending reschedule at the reply and requires the exit syscall to remain
on the same CPU; the later UART milestone still requires physical stack
release before init collects the child. `KERNEL_PEER_EXIT_CONTROL=unpin`
restores the former wide mask at the reply and must fail with the migration
diagnosis. The reply breakpoint is inserted only after a write watchpoint
sees `workload_busy_pair.peer_exit_cpu` set, so earlier syscall returns do
not stop the VM (#876). That first wait spans init.sh and the busy pair,
longer than one tick window on a loaded host (TCG ticks follow host time),
so a window in which the guest wrote UART output starts another; it ends
QUIET only after a whole window with neither the write nor any guest output
(#1855). A missing DDB checkpoint also preserves live workload state,
per-core execution state, and registers in `checkpoint-failure-gdb.log`.
A failing run's whole capture is archived under
`_build/kernel-ddb-qemu-failures/`, and a scripted BREAK that never fired
quotes the host peer's `init.sh` fixture lines from `net-peer.log`. The
`wait` edge of a NetRx waiter adds `tick-wake=` (the core whose tick-wake
list holds it, or `none`), `due=` (that core's due word), and `rx-cap=`
(whether the one RX capability is in its store) (#876).

The shared scheduler fixture also reserves a Ready parent with a pending
wait4 continuation through the exit handoff's ordinary-successor path. It
collects that parent's zombie and asks the production Ready selector to take
the parent again. A continuation marker left behind by the exit handoff
would refer to the collected child and permanently refuse this later take;
the common scheduler verdict requires the complete sequence on both platforms.

`kernelcheck-race-window-qemu` makes a race window that QEMU crosses only
by chance cross on every run (GitHub issue #615).
`scripts/build_qemu_race_window.py` copies the files a named window touches
into an overlay and inserts a spin of about 31 ms at the window's opening.
It builds two QEMU kernels: "armed", with only the spin, and "reverted",
with the check the window exercises also removed. The ordinary QEMU suite
must pass on the armed kernel. On the reverted kernel it must fail, and the
UART must show that check's own signature. The spin exists only in the
overlay; `scripts/check_race_window_overlay_only.py` refuses it in kernel/,
so no ordinary kernel carries it.

The `635` entry is a control with no window and no spin: only the reverted
kernel is built and run, with the terminal settings change's wake of a
sleeping reader removed, and its armed run is the ordinary suite. The
ordinary suite's `/bin/peer-settings` step (GitHub issue #635) forks a reader
onto the secondary CPU in a canonical read, waits until the kernel reads that
reader's process record as asleep with three uncommitted bytes queued, first
tries a change the kernel must refuse and checks that neither the settings nor
the blocked read moved, and then switches the terminal to raw with no further
UART byte. The reader must read the queued bytes in order. The kernel bounds
the failure, not the success: a reader still asleep 200 secondary ticks after
the change is reported as never woken.

- Window 609 opens, on a peer only, where the peer has published its process
  Blocked in wait4 but still stands on its stack. Its reverted kernel drops
  `kernel_process_child_exit`'s stack-owner test on the direct start, and
  fail-stops with `start-on-owned-stack`. `check_stack_proof_states.py`
  refuses that edit on every land, and the reverted kernel boots weekly (#2868).
  The hold is for a wait4 sleeper only. It outlasts a tick, and every tick wakes
  an in-place ppoll, so a held poller kept its core from the process it waited
  for.
- Window 603 opens where wait4 has recorded ChildExit and chosen to block,
  so the child exits first and the block is abandoned. The decision is kept
  apart from the published wait, so an abandoned block leaves nothing for
  the scheduler. Its reverted kernel publishes the decision again, as one
  `wait_reason` field once did, and drops the clear in
  `kernel_syscall_block_return`; the shell is left Ready and refused on every
  CPU: `sched: STARVED ... idled beside Ready`. The compiler refuses the
  write that this needs on every land, so the reverted kernel boots only
  weekly (`kernelcheck-reverted-boots-qemu` in `make fullcheck`, #2868), with
  those of 609, 651, 638-no-consult and the three 1481 windows, and the #829
  NetRx control.
- Window 633 opens in wait4 between reaping a zombie and returning its
  pid, where a sibling exiting on another CPU used to write the parent's
  `last_child_pid`. Only concurrent siblings reach it, so this window runs
  the churn workload (`scripts/run_kernel_churn.py`, 100 rounds, a
  120-second stall bound) through the QEMU shell instead of the suite. A
  child's exit no longer writes its parent's record; the reverted kernel
  puts that write back and returns the pid read afterwards, and the churn
  shell is left waiting on a signal with no children, which DDB reports as a
  pid of 3 or more blocked on `event=signal`.
  The holds of 609, 603 and 633 are times and stay so: they open at every such
  block or wait, and nothing there says whether a peer is on its way. A
  reverted run that is not crossed is recorded, not a failure.
- Window 678 opens where the freelist probe's primary has done its rounds. It
  waits until every peer has asked for the phase again and was refused, or, in
  the reverted kernel, has done a round too many; the probe judges the least of
  the peers' counts, so the control needs all of them.
- Window 1211 opens where the UART receive interrupt has echoed a line end. The
  drain that follows waits until a writer sleeps on that echo; the reverted
  kernel does not wake it.
- Window 1339-load-store holds a claim of the profile session between its load
  and its store until the second of two writers has loaded.
- In 678, 1211 and 2181 a limit only ends a boot whose two sides did not meet.
  That boot says `armed hold never ran`, and the lane reports a missed window
  instead of a control that passed.
- Window 2181 opens in `kernel_process_orphan_children`, between clearing an
  orphan's `has_parent` and setting its `orphaned`. The orphan check of
  `/lib/syscall-fixture` forks a parent whose child exits with status 118, and
  the overlay holds that exit until the reap has done the first store. The
  parent's exit waits until the child is held, and the reaper holds until the
  child has seen the first store (in the control: until it has read the pair),
  so no length of time decides whether the two meet. The child masks its
  interrupts for that step, because a tick of its own would wait for the run
  lock that the reaper holds. The child must wait for the run lock and exit as an orphan. The reverted control,
  `2181-unlocked`, selects the read without the lock in the same armed kernel:
  the child takes PID 1's exit, `init: PID 1 exited unexpectedly status=118`.

## Syscall evidence counters

`kernel/kernel/syscall_test_evidence.tkb` has twelve counters and one socket
fixture phase flag. The socket counters stop recording after the core-0
fixture, before concurrent HTTPd workers start.
They only feed test messages or one-shot wait markers; syscall behavior does
not branch on these counters.

The former open/read/write/close counters and partial-write flag were removed.
The EL0 payload now checks file bytes and EOF through the syscall ABI and
checks the 1460-byte short write followed by the remaining one-byte write;
its success lines replace the old kernel-generated verdicts.

| Fields | Why kernel-side evidence remains useful |
|---|---|
| `ppoll_uart_waits`, `ppoll_uart_blocks`, `read_uart_waits` | Emit one-time markers when the interactive shell reaches the UART wait path, distinguishing a real block from a retry. The host driver uses the marker to send input at the intended point. |
| `socket_calls` | Requires at least one socket while allowing extra BusyBox syslog attempts that do not belong to the fixture. |
| `bind_calls`, `listen_calls` | Require the fixture's listener setup to occur exactly once. |
| `accept_calls`, `accept_capability_roundtrips` | Require two accepts and verify the kernel's accepted-connection ownership handoff for each one. |
| `socket_close_calls`, `connected_close_calls` | Check the listener and both connected descriptors are closed after the fixture. |
| `connected_read_calls`, `connected_write_calls` | Check the expected operations reached each connected socket handler while two connections overlap. The host peer checks the response bytes separately. |

## Persistent-shell lifecycle checkpoints

Four log-once checkpoints in `kernel/kernel/syscall_test_lifecycle.tkb`
report the persistent shell's fork child pid, the child's first scheduled
syscall, exec preparation, and exec commit. The host can locate the last
completed kernel boundary when a lane stalls; a shell's output cannot report
which internal transition it reached.

## Exec image selection

execve maps the ELF that its pathname's inode names, resolved through any
`#!` chain at syscall time, and nothing else (#1065). `argv[0]` is the
caller's to choose and never picks the image: there is no BusyBox fallback.
BusyBox ash finds a bare applet name through `PATH` and execs the applet's
path, an ext2 hard link to BusyBox, while passing the bare name as `argv[0]`;
BusyBox's multi-call dispatch reads that `argv[0]`. The nested exec view
checks it: `execve("/bin/sh", {"/nested/sh", ...})` runs the shell, not the
distinct ELF at `/nested/sh`.

## Build-check decision

The source audit measured three private syscall numbers, twelve evidence
counters, one phase flag, and four lifecycle
checkpoint functions. A name-based check could catch additions that follow
those exact naming patterns, but it would miss a new hook named differently,
a test-only branch added to an existing function, or a stale reason in this
document. Requiring a second list of identifiers in a build script would not
enforce the semantic distinction between a userspace check and a kernel
internal probe, so this inventory remains a review item and has no build gate.
