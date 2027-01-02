# Takibi kernel

`kernel/` is the standalone RPi5-first monolithic kernel written in Takibi.
The kernel implements the Linux AArch64 ABI incrementally from real userspace
callers. It currently runs pinned, existing Alpine Linux binaries at EL0,
including static BusyBox and the dynamically linked BusyBox HTTPd applet. On a
real Raspberry Pi 5, HTTPd serves `index.html` from USB ext2 over RP1 Ethernet
and the development container verifies the response with real `curl`.

## Current architecture

- Raspberry Pi firmware and TF-A hand control to a minimal AArch64 EL2 shim.
- The shim performs required architectural setup and drops once to EL1.
- The monolithic kernel and its drivers run at EL1.
- PSCI starts the other cores, up to four in all, each through its own stack
  and EL2-to-EL1 transition. After validating shared-MMU visibility, every
  online core runs ordinary processes.
- RPi5 UART RX, RP1 Cadence GEM Ethernet, and RP1 xHCI USB are all dispatched
  through GIC-400 and RP1 MIP0/MSI-X interrupts; the ARM generic timer (PPI
  #30) provides a periodic wake source so Ethernet's retry loops keep their
  bounded retry behavior. GEM TX waits on interrupts and rechecks the
  descriptor with a 14 ms elapsed-time budget, without busy polling.
  Timeout handling runs on the next wake; the periodic timer ensures a
  recheck when no GEM interrupt arrives.
- Linux-compatible processes run at EL0 with RX text and RW+XN data, heap, and
  stack mappings.
- Ordinary kernel services do not use EL2 HVC as an internal service layer.
- Page, mapping, process, file, socket, and frame lifetimes retain explicit
  affine or linear ownership. Legacy DMA cache builtins prove RX alignment
  and whole-line lengths. The fixed DMA allocation operations also enforce
  CPU/device token handoff for allocations declared with `dma_fixed`.
- A pooled scheduler table (`ProcessRecord`) gives each live process a
  dedicated address-space root, ASID, and unified descriptor table. There is
  no process-count constant: records grow with page capacity, while required
  built-in pools also have finite lifetime generation budgets
  (`RESOURCE_LIMITS.md` carries the full table). Kernel
  stacks are 16 KiB, allocated on a slot's first use as the upper half of a
  32 KiB-aligned page run whose lower half contains an overflow instead of
  letting it reach a neighbour; page-table pages are directly owned by each
  address space. The generic timer preempts EL0
  processes in turn once more than one is runnable; a UART RX wait demonstrates
  a typed Blocked-to-Ready transition.
- Kernel Takibi sources build with trap sites rejected (the default); fallible internal
  operations return variants and convert to Linux `-errno` only at the syscall
  boundary.

The EL0 exception frame preserves general-purpose registers, q0-q31, FPSR,
FPCR, and the TPIDR_EL0 thread pointer across syscalls -- musl derives errno
from TPIDR_EL0, so a context switch that leaves another process's thread
pointer live sends the next errno write into an unrelated mapping. An exited
process's address space is unmapped and reclaimed when its parent reaps it.
PID 1 is an ordinary pooled process started from a saved first frame on its
own kernel stack; it has no parent, and its exit stops the kernel, as Linux's
"Attempted to kill init" does.

Address-space backing writes require a borrowed
`AddressSpaceBackingExists[slot]` produced by successful lookup or publication.
The evidence carries the exact root handle and a value snapshot; a bare
`AddressSpaceRoot` cannot allocate page tables or write the record. Its fields
are private to `mm/address_space.tkb`. Process ownership remains responsible
for preventing record release between validation and a write, and the writer
revalidates the handle under a pool pin. The evidence does not prove lifetime
across release. Activation and release never allocate a missing record.

Process-image field setters borrow a private `ProcessImageRecordExists`
returned by the must-use `ProcessImageRecordReady` ensure result. The evidence
carries the handle of the record it was made for, and a setter takes nothing
else that names one, so a caller cannot substitute a different address space or
skip a failed ensure. Clone, image mapping and teardown share one evidence value
across their writes; each setter still takes a fresh pool pin. Record lifetime
while borrowing remains the duty of whoever holds the address space.

`unified_fd_context_ensure` allocates a process's FD context when needed, while
`unified_fd_context_lookup` validates an existing record without allocation.
Both return the indexed, must-use `ProcessFdContextReady` result, whose
`ProcessFdContextExists[process]` only that file can make. FD writers require a
successfully matched pool pin before accessing the context. Image/FD evidence
cannot be minted for an invalid process slot. A common boot probe checks that
these refusals allocate no records or pages on either platform.

### AArch64 alignment contract

After stage-1 translation is enabled, kernel Normal memory runs with
`SCTLR_EL1.A` clear. Takibi guarantees the natural alignment of each scalar
source access, while LLVM remains free to combine adjacent scalar operations
into pair or vector instructions at an address aligned only for the scalar
elements. `kernelbuild-rpi5` and `kernelbuild-qemu` disassemble
`kernel_mmu_activate` and fail unless the value written to `SCTLR_EL1` clears
the A bit, keeping the runtime policy consistent with that backend behavior.

Before the MMU is enabled, AArch64 treats data accesses as Device memory.
Device memory enforces stricter natural alignment independently of
`SCTLR_EL1.A`; LLVM's `+strict-align` target feature does not prevent it from
forming a 16-byte pair store from two individually 8-byte-aligned stores.
Pre-MMU code therefore avoids redundant aggregate initialization and gives
affected bootstrap objects explicit alignment. Final-ELF checks remain on
objects such as `boot_page_pool`, because neither the post-MMU A-bit policy nor
QEMU can validate this hardware-only boot constraint.

## Implemented system slices

The current RPi5 kernel includes:

- typed page allocation, AArch64 stage-1 page tables, process images, and
  deterministic teardown, backed by real physical RAM addressed directly
  (`kernel/mm/page.tkb`) and sized against the board's own real detected
  RAM (the firmware-resolved DTB captured by the resident SWD stub supplies
  the allocator's normalized runtime extent inventory);
- ELF64 validation, static PIE loading, interpreter-aware PIE plus musl
  loading, initial Linux stack and auxv construction, `brk`, and bounded
  `mmap` behavior, anonymous and of a private file copy;
- the Linux AArch64 syscall subset reached by the current BusyBox, file, and
  socket workloads, plus a typed user-memory boundary (`kernel/mm/
  user_memory.tkb`) enforcing non-RWX process mappings -- see `SYSCALLS.md`
  for the full per-syscall support matrix;
- a block-device boundary shared by the embedded memory fixture, QEMU
  virtio-blk, and RPi5 USB Mass Storage;
- a bounded ext2 implementation with direct, single-indirect, and
  double-indirect regular-file reads, nested path lookup, file creation and
  removal in any directory, nested directory creation and removal, directory
  growth by a block, allocation bitmaps, and symlinks and hard links;
- RP1 PCIe, xHCI/USB Mass Storage, Cadence GEM Ethernet, ARP, IPv4, ICMP, and
  a bounded TCP slice with in-order stream reconstruction, short reads,
  partial writes, duplicate/out-of-order acknowledgement, and timed SYN/ACK,
  data, and FIN retransmission;
- an ext2 root filesystem containing reproducibly pinned Alpine BusyBox,
  BusyBox Extras, and the matching musl interpreter without committing those
  GPL binaries;
- a CPU-bound workload that occupies the scheduler rather than waiting on a
  device: `/etc/inittab` starts `/bin/busy-a` and `/bin/busy-b` as two
  `respawn` entries, each looping on arithmetic and reporting a finished
  round to the kernel, which measures how far ahead of the other either one
  ever got and reports both processes' CPU time, then asks one of them to
  exit and checks that `init` brought back only that one while the other
  kept its pid and its counter;
- a bounded read-only filesystem workload started after that scheduler
  fixture: `/bin/peer-read` validates a 96 KiB pattern file while every read
  is bracketed by `getcpu()` on the platform's admitted secondary CPU, while
  `/bin/core-read` issues the
  competing CPU-0 reads. The common QEMU/RPi5 verdict
  requires both CPUs to have
  failed an initial block-device mutex acquisition. This admission covers
  only `openat`, `read`, `close`, `getcpu`, the private progress
  syscall, and exit in this fixed static-PIE program; arbitrary ext2
  mutation, network, terminal, and general process execution remain on CPU 0;
- a terminal reader on the secondary CPU, once the peer console writer has
  finished: the persistent shell runs `/bin/peer-tty` in the foreground, the
  kernel admits it only on the secondary, and it reads one typed line a byte
  at a time from the UART whose RX interrupt CPU 0 takes. The common view
  compares the kernel's count and position-weighted sum of that line. Every
  other terminal reader, the shells included, stays on CPU 0;
- one-boot integration views that independently compare boot, VM, process,
  syscall, filesystem, USB, Ethernet, BusyBox, HTTPd, and workload-fairness
  evidence.

The rootfs keeps executable files under `/bin`: Alpine's original
`busybox.static` and `busybox-extras` names identify the two real binaries;
`sh`, `cat`, `echo`, `ls`, `od`, `ps`, `dmesg`, `mkdir`, `rmdir`, `sleep`,
and `uname` are hard links to the static binary, while `httpd` is a hard link
to BusyBox Extras. The independent
Takibi test programs are `/bin/user_payload` (the EL0 syscall-ABI fixture),
`/bin/peer-read` and `/bin/core-read` (the read-only block contention
fixture), `/bin/peer-console` (the secondary-CPU console writer),
`/bin/peer-tty` (the secondary-CPU terminal reader), `/bin/peer-settings`
(a terminal settings change that must wake a reader already asleep in a
canonical read on the secondary CPU), and the pair
`/bin/busy-a`/`/bin/busy-b`, which are the same object linked
twice with different ELF entry points so each knows which `respawn` entry it
is without parsing `argv`. The ash session backgrounds a bounded placement
guard pinned to CPU 0, then runs the real `/bin/sleep` BusyBox applet as a
foreground child. At sleep's syscall entry, before affinity exclusion is
checked, the kernel records its actual CPU, exact command line,
unset affinity, and parent. After the shell reports that evidence, it waits
for and reaps the guard. This verifies ordinary placement of the real applet
without teaching a test ELF to imitate one.
`/bin/peer-spin` is a separate UART-wake test fixture: it pins itself to
CPU 1 and stays runnable while `/bin/peer-tty` reads there. The QEMU test
driver starts it explicitly; normal boot does not.
Shell scripts are ordinary
executables here: a script's first line names its interpreter and `execve`
resolves it, so `/bin` also holds `httpd.sh` (the browser demo as one
command) and `script-interpreter-argument.sh` (a fixture pinning `#!` argv
construction), both reachable by bare name through ash's `PATH` search.
`/etc` keeps what is never typed as a bare command: BusyBox init's
`/etc/inittab` and the boot scenario it runs (`/etc/init.sh`),
`/etc/script-shebang.sh`, and the two fixtures that pin what `execve`
refuses (`/etc/not-a-program`, `/etc/bad-interpreter.sh`). `/bin/busybox` exists as a hard link because that
is the name BusyBox re-executes itself through.

The current HTTPd milestone runs the unmodified pinned BusyBox Extras binary
through its `/bin/httpd` hard link as a persistent foreground daemon managed
by BusyBox init: `httpd -f -p 8080 -h /`. Its `/etc/inittab` `respawn` entry
starts it after sysinit and restarts it if it exits.
HTTPd creates its own IPv6 wildcard listener, accepts each connection, and
uses the observed `clone(SIGCHLD)` fork shape. Each child receives a private
copy-on-write view of the parent's initial 331-page VM plus a distinct kernel
stack; it gets private pages only when it writes. It aliases the accepted
socket onto fd 0/fd 1, reads `index.html` from USB ext2, writes the response,
and exits. The same parent accepts every sequential host request while each
completed worker releases its mapping, fd, and socket references. The host
integration runner ends the machine after validation; the kernel never
terminates the server because a request count was reached. The document root
also carries the SD-card demo's `about.html` and
23,658-byte `icon.png`; interactive integration fetches `/`, all three named
assets, checks their complete bodies, and verifies `text/html`/`image/png`
content types. The QEMU integration peer also leaves the listener idle for 31
seconds before its final request, beyond the kernel's 30-second incomplete-
handshake deadline, and requires that request to succeed.
TCP fixtures also split a request across segments, inject bounded drops, and exercise short
`read` plus a 1460+1 partial `write` sequence. The focused EL0 socket fixture
also keeps connection A open while accepting connection B: a two-entry typed
connection pool gives each stream independent TCP/retransmission/buffer state,
and the fixed descriptor table maps them to fd 5 and fd 6 before either is
closed. The physical one-descriptor GEM RX capability remains a singleton and
is borrowed by one sequential syscall operation at a time.

## Tree layout

```text
kernel/arch/arm64/       EL2 entry, EL0 transition, exceptions, MMU, timer
kernel/drivers/block/    block-device interfaces and memory adapter
kernel/drivers/net/      RP1 Cadence GEM driver
kernel/fs/ext2/          ext2 implementation
kernel/fs/procfs.tkb     bounded BusyBox ps/free/mount/df view, plus /proc/takibi
kernel/init/             top-level kernel initialization and integration flow
kernel/kernel/           process and Linux syscall policy
kernel/mm/               pages, address spaces, mappings, and ELF images
kernel/net/              ARP, checksums, IPv4/ICMP/TCP, socket capabilities
kernel/platform/rpi5/    RPi5 PCIe, GIC, UART, xHCI, and platform setup
kernel/tests/            ext2 fixtures and RPi5 expected-file views
kernel/build/            generated images and linked artifacts
```


## Zero device

The absolute path `/dev/zero` opens a read-only device. Reads fill the
checked destination range with zero bytes and consume no file position.
The descriptor can be duplicated and inherited, and participates in
the ordinary close and close-on-exec lifecycle.

## Null device

The absolute path `/dev/null` opens a device in any of O_RDONLY, O_WRONLY or
O_RDWR (O_ACCMODE 3 is EACCES), with or without O_CREAT and O_TRUNC; only
O_EXCL refuses it (EEXIST). Reads return end of file and writes report their
whole length without reading the buffer, as Linux's do; neither touches ext2.
The ext2 image holds no inode at that name, and its build refuses one
(`scripts/slowcheck_ext2_image_no_dev_null.py`, GitHub issue #1846).

With the checked TCP receive queue already in the base, linked text
increased by 652 bytes on QEMU and 2540 bytes on RPi5. RPi5 BSS fell by
4096 bytes. Linked data and usable RAM boundaries were unchanged on
both targets, as was QEMU BSS.
The bounded QEMU boot exercised duplicate, fork, close and read. All 22
pool accounting rows matched that base.

## Framebuffer device

`/dev/fb0` (GitHub issue #1563) is Linux's fbdev interface to a framebuffer of
the takibi-hardware contract: `kernel/drivers/video/fb.tkb` is the device,
`kernel/drivers/video/fbdev.tkb` the ioctls, and `kernel/kernel/syscall.tkb`
the descriptor and `mmap` (`kernel/SYSCALLS.md`, rows 29 and 222). It exists
where a platform calls `fbdev_attach` at boot, which today are the riscv32
images of `kernel/tests/riscv32_core/` that run a program: `core_boot.tkb` and
`slides_boot.tkb` for `riscv32-core-qemu`, whose device is made of memory, and
`soc_i9_program.tkb` and `soc_i9_slides.tkb` on the takibi-hardware SoC, for
`riscv32-core-soc-slides`. The two with `slides` in their names start the slide
viewer, `program/viewer.tkb` (#1628), which also runs on Linux, where it
draws through `/dev/mem` (#2588, `docs/FPGA_I9.md`). arm64 links
`kernel/drivers/video/framebuffer_absent.tkb` (`kernel/arch/@/kernel/framebuffer.tkb`
chooses) and has no such name.

A process can map the whole pages that hold the picture and no other:
`kernel/mm/device_window.tkb` makes every device frame from a page number it
has checked against the window, and `address_space_map_device` maps nothing
else and refuses a frame the page allocator manages. Such a leaf holds no
mapping reference. Its memory type is the architecture's business
(`user_device_leaf`): an Sv32 leaf has none, the physical address decides,
and the takibi-hardware SoC has no cache in front of the framebuffer window;
arm64 has no encoding for it yet and refuses.

## A root file system in memory

A riscv32 image can carry its root file system (GitHub issue #1563): an ext2
image that the root embeds and names with `block_memory_image`, behind
`kernel/platform/soc_i9/block_memory.tkb`. That file is linked where
`block_absent.tkb` stands in the images without files, and answers for QEMU's
virtio disk below `kernel/drivers/block/memory.tkb`, so the block layer and ext2
are the ones arm64 runs. It only reads (`kernel/SYSCALLS.md`, "A read-only
root"). `kernel/tests/riscv32_core/root_files.tkb` and `production_boot.tkb` use it;
`scripts/run_riscv32_core_qemutest.py` makes the image.

## procfs and /proc/takibi

`kernel/fs/procfs.tkb` serves a small, Linux-shaped `/proc`: the root,
`/proc/<pid>`, `/proc/<pid>/stat`, `/proc/<pid>/cmdline`, and the read-only
files `/proc/meminfo`, `/proc/mounts`, `/proc/uptime`, `/proc/stat`,
`/proc/loadavg` and `/proc/version`, enough for the pinned BusyBox `ps`,
`free`, `mount` and `df`. `self` in place of a pid is the caller's process,
though it is not listed and is no link. Nodes are rebuilt from their path on
every lookup.
The root lists `takibi` first, then those files in that order, then the
process ids.

The files report real values where the kernel keeps them. `/proc/meminfo`'s
MemTotal, MemFree and MemAvailable come from the page allocator; its buffer,
cache, swap and shared fields are 0. `sysinfo(2)` reports the same totalram
and freeram in bytes with mem_unit 1, and 0 for the untracked fields.
`/proc/mounts` lists `/dev/root / ext2` (ro on the riscv32 image, rw
elsewhere) and `proc /proc proc rw`, with the access mode as the only option.
`/proc/uptime` reports generic-counter seconds and centiseconds and 0.00
idle time; `/proc/stat` reports the online CPU lines, `btime` as the
wall-clock boot epoch and `processes` as pids minted since boot, with CPU time,
interrupt, context-switch and softirq counters 0. `/proc/loadavg` reports
0.00 for the three averages and 0 for the running count, the live
process-pool records as the thread count and the last minted pid;
`/proc/version` is uname's `Linux version 6.1.0-takibi (takibi) #1`.

`/proc/self/fd`, or the caller's own pid there, lists the open descriptors as
links by number. The links have no names behind them: neither `readlink`, but
for a pseudo terminal's, nor `open` of `/proc/self/fd/3` is served. Another process's `fd` is `ENOENT`, where
Linux asks for the right to trace it. CPython's `subprocess` reads this list in
the child, and closes what is in it before the `execve`; without it, it closes
every number up to `RLIMIT_NOFILE`, 1021 calls for one program.

`readlinkat` accepts the absolute path `/proc/self/exe` and returns the
executable path selected by the last successful `execve`. It also reads
an ext2 symlink without following its final component. It returns at
most the caller's buffer size in bytes, without a terminating NUL. A
forked child inherits the path. The result is a snapshot taken at exec,
so a later filesystem rename or unlink does not update it.

The fixed snapshot grows the process record from 2200 to 2464 bytes.
In the bounded QEMU boot, including the nested exec and fork fixture, the
process pool kept one 16 KiB chunk at boot and four at the final sample.
Capacity fell from 7 to 6 slots per chunk, or from 28 to 24 at the final
sample. Both versions ended with one occupied slot. Linked text increased
by 1060 bytes on QEMU and 1916 bytes on RPi5. Data, BSS and the start of
usable RAM stayed at the same values on both targets.

**Policy (maintainer, 2026-10-12, GitHub issue #497): every Takibi-specific
interface that Linux does not have lives under `/proc/takibi/`.** The rest
of `/proc` stays Linux-shaped, so a Linux tool reading it is never surprised
by a Takibi name, and a Takibi interface is never mistaken for a Linux one.

- `/proc/takibi/security`: every security property this boot took degraded
  through `security_floor` (`kernel/kernel/security_floor.tkb`), one
  `NAME degraded` line each, or `none`. Its members are `tcp-isn-key`
  and `random-key`: the platform found no boot seed (on the Device Tree
  platforms, no `/chosen` `rng-seed` or `kaslr-seed`),
  so the RFC 6528 ISN key (`kernel/net/tcp_isn.tkb`) and the key behind
  `getrandom` (`kernel/kernel/random.tkb`) come from counter-timing jitter.
- `/proc/takibi/profile`: the sampling profiler's control file
  (`kernel/kernel/profile_session.tkb`). Write `start [PERIOD] [SAMPLES]
  [DEPTH]` (decimal; defaults 240000 cycles, 2048 samples per core, 16
  frames; PERIOD 34000 to 67108863 cycles, anything else is `EINVAL`) to start a session on every core, `stop` to stop it (`ESRCH` if none samples); read it for
  the session's mode and each core's stored and lost counts. The samples are
  printed by DDB `profile dump`, which also frees the buffers;
  `scripts/profile_kernel_session.py` captures and folds them. Opening it for
  writing takes an effective uid of 0 (`EACCES`). The lower end of PERIOD is
  four times what a sample costs (about 8500 cycles), and the upper end
  packs into a 32-bit word. A core on which a sample costs more than a
  quarter of the period puts the next one off, so that the interrupted code
  always gets on, and the dump counts it as `throttled`.
  Each core's line also carries the irqsoff tracer (#811):
  `irqsoff_ticks T from A B C to D E F` is the longest span, in
  generic-counter ticks, that the core spent with IRQs masked by an
  outermost `mutex_irq_save` while the session sampled, and three return
  addresses (innermost first, 0 where the frame walk stopped) of the caller
  chain where it opened and where it closed; `fold` symbolizes them. The
  walk starts from `caller_frame.S`'s x29 and reads only the current
  process kernel stack (`frame_current_stack_word`). Not measured: spans
  that mask without `mutex_irq_save` (exception entry to `eret`,
  `syscall.tkb`'s direct `disable_irq`, `user_entry.S`), and sites of a
  span opened on a boot stack (recorded as 0).

## Make targets

Every kernel object is compiled with one section per function (the default) and every kernel
link uses `--gc-sections`, so the linker removes what nothing reaches. The
roots are `_start`, the `KEEP()` sections of the linker scripts
(`.text.boot`, `.text.vectors`), what they reach through relocations, and
the debugger entries GDB calls by name (`KERNEL_DEBUGGER_ENTRIES` in the
Makefile, rooted with `--undefined`). The split: sections tied to assembly
or placement are kept with `KEEP()` in the linker scripts; functions called
by name from outside the image (GDB, host tools) are listed in
`KERNEL_DEBUGGER_ENTRIES` and rooted with `--undefined` -- nothing else
keeps an unreferenced function. Each
production image keeps `kernel/build/<platform>/kernel.elf.gc-sections`,
the linker's list of removed sections: what was compiled but is unreachable.

Run these from the repository root:

```bash
make kernelbuild-rpi5  # build kernel/build/rpi5/kernel.elf
make kernelcheck-rpi5  # build and run the complete RPi5 integration test (needs real hardware)
make kernelbuild-qemu  # build kernel/build/qemu/kernel.elf
make kernelcheck-qemu  # build and run the complete QEMU integration test (no hardware needed)
make kernelcheck-shell-qemu  # PTY smoke test for the interactive QEMU ash path
make kernelbuild-qemu-debug  # build kernel/build/qemu/kernel-debug.elf with DWARF info
make kernelbuild-production  # build kernel/build/{qemu,rpi5}/kernel-production.elf, the production roots
                              # (platform/*/production.tkb: no self-test driver or boot probes, #1630)
make kernelcheck-qemu-debug  # run the complete QEMU integration test against the DWARF build, lifecycle trace on from main
make kernelcheck-trace-from-boot-control  # on demand: a trace-on boot that fail-stops after exec must fail that runner
make kernelcheck-qemu-debug-repeat  # repeat it 5 times, preserving each boot's artifacts
make kernelcheck-oops-qemu  # verify parked QEMU oops records and the retained lifecycle trace
make kernelcheck-ddb-qemu  # enter DDB through a real UART BREAK, inspect, and resume
make kernelcheck-uart-wake-qemu  # type into ash while gdb holds each read inside its way to sleep
make kernelcheck-affinity-gdb-qemu  # force exec argv ENOMEM on both CPUs and verify EL0 retry,
                                   # refuse an exec's page reservation (ENOMEM) and fail
                                   # its image read after the teardown (SIGSEGV, #1079),
                                   # see a syscall dispatch and its handler stay on CPU 1,
                                   # hold core 0 between wait4's two child-list walks
                                   # while a peer child exits in between
                                   # and roll the ASIDs over in every kind of switch
                                   # while other cores run, and in exits while the
                                   # world stop is held (#1738, #1737)
make kernelbuild       # build every maintained kernel target
make kernelcheck       # build and test every maintained kernel target
make amd64-boot-qemu   # boot the AMD64 image under OVMF (needs qemu-system-x86_64 and ovmf;
                       # no aggregate runs it)
make kernelsh-qemu     # boot QEMU and use the current terminal as the ash UART console
make kernelsh-rpi5     # load RPi5 over SWD and use the Debug Probe UART as the ash console
make churn-qemu        # one sample of the process-churn workload (CHURN_ROUNDS=100)
make hwcheck-churn-rpi5  # the same on the board
make churn-asid-qemu    # four cores, 2 x 300 rounds, advance ASID next to 65000
make kernelcheck-churn-gdb-qemu  # seeded diagnostic decoding and injection refusals
```

The two churn targets are a finder for multicore defects, not a check, and
no aggregate runs them. Each boots the interactive-shell image, types
`churn.sh ROUNDS` (the script is `/bin/churn.sh` in the rootfs), and passes
only when every round's fork, exec, exit, SIGTERM and `wait` returns the
status it must, with no oops, starved-CPU report or DDB prompt. One clean
sample says little; take a rate with
`scripts/repeat_kernel_lane.sh N make churn-qemu` (or the RPi5 target), and
give anything it finds a deterministic lane before its issue closes.

`churn-asid-qemu` is also outside every aggregate. It takes three DDB `vm`
readings around two phases and requires an ASID rollover and no page growth
in phase two. After sending the second phase's command, GDB advances only the
next unassigned ASID, with all CPUs stopped and the cell lock unheld; it refuses
a rewind, an out-of-width number, or a lock that remains held. This injection
shortens the path to wrap but is not evidence for an unperturbed long run.

For a custom QEMU run, build `_build/kernel-churn-layout.gdb`, then pass
`--gdb-stall-dump` and optionally `--long --asid-jump N` to
`scripts/run_kernel_churn.py`. These options refuse RPi5. The watchdog writes
`gdb-stall.log` before trying DDB, including each CPU's stack, PC, SP, CPSR,
world-stop owner, generation and acknowledgements. `asid-jump.log` records the
old and new counter. GDB runs under a host timeout; QMP connections close
before GDB or serial BREAK, and the prior guest run state is restored. A failed
diagnostic remains in the artifact and does not replace the original stall.
Offsets come from the compiler's layout sidecar, not handwritten padding.
No interrupt-controller MMIO is read.

The aggregate's `kernelcheck-churn-gdb-qemu` seeds stopped globals and verifies
the actual reader, forward-only write, held-lock refusal and stub cleanup.
It tests the diagnostic transport, not the world-stop protocol or natural
failure rate; the shortened churn finder is the separate workload evidence.

A captured EL0 top PC can be interpreted without another guest run:

```bash
python3 scripts/symbolize_ddb.py --postmortem ddb-postmortem.log \
  --elf-map elf-map.json --output postmortem-symbols
```

The map is an explicit registration for one capture, not a guess from a PID,
filename or PC. Its format is:

```json
{
  "schema": "takibi.ddb.elf-map/v1",
  "capture_sha256": "<SHA256 of the exact raw DDB capture>",
  "processes": [{
    "pid": 76,
    "elf": "captured-user_payload.elf",
    "sha256": "<expected SHA256 from the matching image>",
    "load_bias": "0x80000000",
    "runtime_entry": "0x80010540",
    "load_evidence": "<independent loader observation or exact loader/source evidence>"
  }]
}
```

ELF paths are relative to the map. The caller supplies the PID/image association,
expected identity and independent load evidence. The tool checks ELF bytes,
program-header bounds, executable file-backed segments, and that the registered
runtime entry equals the ELF entry plus the declared bias. Fixed executables
require bias zero; PIE bias must be page aligned. These checks establish
consistency with the registration; they cannot prove a fabricated registration
matches a live process. Do not derive both load anchors from the captured PC.

Only `bt frame=0 ... boundary=user` records with an unambiguous `bt source`
context are candidates. CPU, stopped-peer and saved-process contexts work;
kernel frames are ignored. Unknown PID mappings remain unresolved. Missing,
replaced, truncated or inconsistent artifacts and PCs outside executable
segments are refused explicitly; no nearest ELF or alternate bias is tried.
Symbol names and source locations use the existing flat-PC symbolizer.

The output keeps `postmortem.raw.log`, `symbols.json` and the exact selected
`elfs/<SHA256>.elf` bytes, so `make clean` cannot replace their interpretation.
Save the output outside `_build` when it must survive cleaning. Status 1 means
at least one registered mapping or interpreted PC was refused; unresolved
unregistered PIDs are recorded without assigning symbols. No user-stack unwind
or per-boot symbol table is involved.

The two `kernelsh-*` targets are deliberately interactive and do not run the
automated view suite. RPi5 starts the physical-Ethernet peer needed to keep
the kernel's normal network initialization path from timing out. Both use a
shell-specific root filesystem whose inittab skips the finite integration-test
sysinit and immediately asks BusyBox init to respawn HTTPd and ash. QEMU mounts
that image directly; the RPi5 shell ELF embeds and provisions it onto the USB
test drive. A host bridge carries QEMU browser HTTP over the same UDP-framed
Ethernet transport as the integration tests. Both use pyserial's
`miniterm`; on Debian/Ubuntu install it with `sudo apt-get install
python3-serial`. Press Ctrl-] to leave either console.
Exiting this way also restores the host terminal settings.

Input the shell has not read yet waits in the kernel's 4096-byte UART
receive ring (`kernel/drivers/serial/uart_rx_ring.tkb`), the size Linux's
n_tty buffers, so a pasted line up to that length arrives whole. A byte that
arrives when the ring is full is counted rather than lost without trace, and
every boot's total is printed as `uart rx: capacity=4096 dropped=N`.
The RX interrupt's push, a reader's take, and a reader's last look before it
sleeps all hold the process-run lock. So a reader on any CPU either finds a
byte in the ring or is found Blocked by the interrupt that brings it (GitHub
issue #547).

The shared console continuously flushes the raw UART bytes it receives to
`_build/kernel-shell-qemu/uart-transcript.log` or
`_build/kernel-shell-rpi5/uart-transcript.log`. It prints that path both when
recording starts and when the console exits. A later default session replaces
the corresponding default file. Set `KERNEL_SHELL_TRANSCRIPT` to a unique
path before starting a valuable session; an existing override path is refused
rather than overwritten. The transcript can contain typed shell commands,
command output, addresses, and other sensitive session data, so review it
before sharing.

DDB entry through UART BREAK depends on IRQ delivery to SOME core: the UART
interrupt goes to every online core, so one core spinning masked does not keep
a BREAK out. A finite console critical section may delay entry until its guard
is released; the maintained UART-BREAK lanes exercise this case on QEMU and
RPi5. The IRQ mask is the GIC priority mask (GitHub issue #920), and DDB's
world stop escalates to a pseudo-NMI SGI above it, so a peer that spins with
IRQs masked -- in a lock, or hung inside an interrupt handler -- is still
stopped and inspected (the hung-core BREAK of the QEMU DDB lane and, on
GIC-400 with its shifted non-secure priorities, of the RPi5 DDB lane, #957). What still prevents a
complete stop is a peer with DAIF.I set for good: a fault loop at EL1 or a
core that never came up. DDB does not inspect shared state without the
required acknowledgements; use external SWD or QEMU host diagnostics then.
Because a core the debug stop holds may own any lock, DDB and the crash path
take none once they have stopped the machine (the compiler's
`debug_stopped` rule).

To stop a live kernel in DDB from either `make kernelsh-qemu` or
`make kernelsh-rpi5`, press Ctrl-T and then the ordinary lowercase `b` key.
Neither key is forwarded to ash. On RPi5 the host sends one automatically
released 1 s physical serial BREAK; on QEMU the console asks the PL011
chardev to deliver the equivalent BREAK through a private QMP control socket.
The existing TCP UART/miniterm data path is unchanged. The kernel prints
`ddb>` and accepts the following commands.
<!-- DDB-COMMAND-INVENTORY-START -->
`oops`; `regs`; `intr`; `sched`; `current`; `vm`; `fds`; `ps`; `stacks`; `wait`;
`proc PID`; `bt [PID|cpu N]`; `trace [on|off|all|omit EVENT|pid PID|pid none]`; `events`; `unimpl`; `log`; `xk ADDRESS [COUNT]`;
`xp PHYSICAL [COUNT]`; `xu PID ADDRESS [COUNT]`; `profile stop|dump`; `help`; `continue`.
<!-- DDB-COMMAND-INVENTORY-END -->
`wait` derives who is waiting for what from that same snapshot: a blocked
parent names the child it can collect, and a UART, network, deadline or signal
wait is shown as an event node rather than as a guessed producer. A network
wait carries `frame-pending=yes|no`, read lock-free from the NIC's RX ring:
virtio-net compares the used index with the driver's shadow, and GEM cleans
and invalidates the descriptor line (`dc civac`) before reading its
ownership bit, so neither answers `unknown` once a buffer is posted. A
UART transmit wait carries `queued=` and `low-water=`, and also
`echo-pending=yes|no`, `txim=on|off` and `wake-owed=yes|no` (#1217): a writer
still asleep with an empty queue, no pending echo and the TX interrupt off
is #1211's lost wake. Use
`continue` to return through the saved exception frame. The debugger writes
every byte by spinning on the UART FIFO -- it is entered with interrupts
masked, so it has nothing to drain a transmit queue with -- and `continue`
puts the console back the way it found it, reporting the state it restored as
`ddb: console tx=queued` or `ddb: console tx=spinning`. Ctrl-C remains an
ordinary terminal byte and is not reserved by the debugger. The console
prints this key reminder when it starts. Miniterm's generic Ctrl-T, Ctrl-B
indefinite BREAK toggle is intentionally not the Takibi DDB binding.

A backtrace that ends at `boundary=user` reports a captured EL0 PC rather
than a kernel frame. Resolve that PC against the exact ELF from the captured
filesystem image: copy `/bin/user_payload` with `e2cp` when that is the
process, retain its hash, and subtract the verified ELF load bias from the
reported PC. `llvm-addr2line-19 -f -e ELF ELF_PC` then reports the function
and any available source location. An ELF rebuilt after a diagnostic change
can move the symbol; use the captured artifact. Missing debug lines remain
unknown even when the function symbol is available. Host-side lookup does
not extend DDB's checked unwind across an untrusted user frame.

The QEMU shell also reports the elapsed time from QEMU launch to the kernel's
explicit `interactive shell: uart blocked` readiness marker. This is the
point at which ash is waiting for input, rather than merely the point at which
the QEMU process or UART socket exists.

### BusyBox reference under Linux

For an ash behavior question, run the pinned static BusyBox under QEMU
userspace emulation against the host Linux kernel before changing a boot
fixture:

```bash
make kernel/build/user/busybox-static
scripts/busybox_reference.sh /path/to/probe.sh
```

The devcontainer installs `qemu-user`; an existing container can install it
with `sudo apt-get install -y qemu-user`. The runner also accepts an installed
`qemu-aarch64-static`. It leaves the script's output on stdout, reports its
exit status on stderr, and returns that same status. Relative script paths
and file accesses use the caller's working directory.

This is an on-demand debugging reference, outside all check lanes. It uses
the host filesystem and Linux's behavior through QEMU user emulation, not the
kernel's ext2 image. Explicit paths such as `/bin/sleep` name host programs.
Read `SYSCALLS.md` when comparing results: the maintained kernel implements a
deliberate subset, so a difference is not automatically a defect.

The x86_64 build of the same package runs natively on an x86_64 host, as the
baseline for the AMD64 kernel:

```bash
make kernel/build/user/x86_64/busybox-static
scripts/busybox_reference.sh --x86-64 /path/to/probe.sh
```

`make kernel/build/user/x86_64/ext2.img` builds the small AMD64 root: the
pinned BusyBox, BusyBox Extras and musl loader, the interactive `inittab`
and `/etc`. No kernel reads it yet.

### CPython canary

`make cpython-canary-qemu` runs Alpine's unmodified CPython on the production
QEMU kernel and says what it still lacks (#2367, part of #1711):

```bash
make cpython-canary-qemu
```

It builds `_build/cpython-canary/ext2.img` from pinned packages, types
`python3 -B -c 'print(42)'`, `python3 -B -m pip --version`,
`python3 -B /canary/checks.py` and `python3 -B /canary/app.py` into the shell, and ends with a PASS or FAIL line and the missing syscalls, also when CPython
fails. The report also lists each `EINVAL` and `ENOSYS` the kernel answered and
the last syscalls of a failed command. One of the checks fetches a file from an
HTTP server that the runner has on the host's loopback, which the guest sees as
192.168.20.1 through QEMU's user network, and compares it with its own. The
runner distinguishes a command that is hung (no new syscall and no output for
300 s) from one that is slow (still active at its limit of 1800 s). The files are in `_build/cpython-canary-qemu/`;
`syscalls.txt` there holds every call of the boot. `app.py` is the app script of
#1711, ten times in a row, and a local wheel that `pip install` installs (#2383);
`kernelcheck-dma-qemu`, which runs the others in every land, leaves it out.

- `make cpython-canary-host` runs the same commands under `qemu-aarch64` user
  mode in the unpacked tree, without a kernel. A failure there is a fault of
  the image. A failed guest run does this by itself.
- `CPYTHON_CANARY_FLAGS="--run 'python3 -B -m json.tool --help'"` runs another
  command instead; `scripts/run_cpython_canary.py --help` lists the limits.
- `CPYTHON_CANARY_KERNEL=ELF` boots a kernel built elsewhere.

`make cpythonsh-qemu` boots the same kernel and image with your terminal as the
console, as `make kernelsh-qemu` does for BusyBox. Type `python3` at the prompt;
Ctrl-] ends the session. It has no network device.

The downloaded packages are kept outside the tree
(`~/.takibi-sessions/cache/cpython-canary`, or `~/.cache/takibi/cpython-canary`;
`TAKIBI_CPYTHON_CANARY_CACHE` overrides both), so neither `make clean` nor a
version that Alpine removes stops a later build. Symbolic links are hard links
in this image; path lookup now follows symbolic links, and this recipe keeps
the older hard-link layout.

The pins are in `scripts/cpython_canary_packages.mk`, and `scripts/fetch_pinned.sh`
fetches them as it does the Makefile's own (#1533). The project's release
holds them with their source.

`kernel/tests/cpython/checks.py` holds the checks of what CPython can do today:
files, a file mapping, child processes, threads, signals and SQLite. A change that
makes more of CPython work adds a check there. `kernelcheck-dma-qemu` runs the
three commands with `--gate`, which leaves out the syscall lists, so they run in
every land and CI run.

The syscall answers are read from QEMU's log by `scripts/qemu_syscall_log.py`,
which works for any program and needs no change to the kernel.

### Publish a page from interactive ash

Both shell targets boot an init-managed BusyBox HTTPd automatically.
Wait for `persistent server: listener ready port=8080`; no shell command is
needed. `/bin/httpd.sh` remains available for experiments on a different port,
but starting it unchanged would correctly conflict with the service on 8080.

For QEMU, start the shell and open the forwarded loopback URL in a browser:

```bash
make kernelsh-qemu
```

Open the URL printed after `persistent server: listener ready port=8080` in
Firefox (normally `http://127.0.0.1:18080/`; concurrent sessions use another
port). Its links exercise
`/about.html` and `/icon.png`. The host bridge forwards that port over raw
Ethernet frames to the kernel's fixed `192.168.20.2:8080`; set
`KERNEL_QEMU_SHELL_HTTP_PORT` to choose another host port. The repository's
devcontainer uses host networking, so its printed loopback URL is the Linux
host's loopback URL too. A differently configured container must publish or
forward that port. The automated `kernelcheck-qemu` lane remains on its
deterministic raw-Ethernet peer and continues to run the complete network
fixture.

For RPi5, connect the host Ethernet interface as described in [Host Ethernet
setup](#host-ethernet-setup), then start the shell:

```bash
make kernelsh-rpi5
```

Open `http://192.168.20.2:8080/` in Firefox. The host interface must be on
`192.168.20.1/24` (or use the corresponding configured subnet); the default
kernel address is `192.168.20.2`.

`kernelsh-rpi5` first performs the existing resident-image reset. The SD card
must have booted this project's `jtag_stub.img` at least once; subsequent
shell/check runs may reset and replace an already resident Takibi payload
without another power cycle. The reset command requires an armed PSCI call
and observes the installed MMU-off EL2 stub before loading another image.
If CPU0 cannot read its resident PSCI instruction, an EL1 peer can issue the
reset after matching the built Takibi image's reset code. Power-cycle if
no known peer can reset the board, if the stub does not return, or after
changing the SD-card payload.
The shell kernel overwrites the first 8 MiB of the attached USB Mass Storage
device with its interactive root filesystem, just as `kernelcheck-rpi5`
provisions the ordinary integration image. Attach only the dedicated
sacrificial test drive.
`make kernelcheck-shell-rpi5` is an opt-in smoke test of this same interactive
shell ELF and rootfs. It takes the board lease, waits for ash and the persistent
listener, fetches `/` twice with status, content-type and body checks, and checks
a fresh `ps` response after each request for one HTTPd process. It overwrites
the dedicated sacrificial USB drive. It is outside the default aggregates and
has a 300-second session ceiling after acquiring the lease. Artifacts are in
`_build/kernel-shell-smoke-rpi5/`: UART and terminal transcripts, network peer
log, both HTTP bodies and headers, process snapshots, await timings and
`result.json` with the failure stage and loaded shell ELF SHA-256.

For a checksum-verified bulk transfer comparison on the same shell ELF, run
`KERNEL_RPI5_SHELL_BULK_TCP=1 make kernelcheck-shell-rpi5`. After boot and the
HTTP smoke, it fetches `/bin/busybox-extras` and `/bin/busybox.static` once for
warm-up and three more times each. `bulk-tcp.json` preserves every transfer's
host wall time, size, SHA-256 and warm-up flag; each body must match the local
build's file. The serving ELF must retain its launch digest throughout the
measurement. The final shell prompt must still answer. Both `bulk-tcp.json`
and the session's `result.json` must pass before comparing results. Failed
measurements retain a failed artifact. This is end-to-end
HTTP wall time, including request and headers, rather than CPU classification.
There is no throughput threshold in the functional verdict.

The RPi5 shell prints reset and SWD-load durations and reports the same ash
readiness marker after the UART is attached. It also starts the existing
physical-Ethernet ARP/ICMP/TCP peer after SWD load, so the kernel does not pay
its normal no-peer protocol timeout before reaching ash. This requires a
passwordless `sudo` capability for raw Ethernet access; set
`KERNEL_RPI5_SHELL_NETWORK_PEER=0` to disable it. Configure the peer with the
same `ETH_TEST_IFACE`, `ETH_TEST_SUBNET`, `ETH_TEST_MAC`, and
`ETH_TEST_HOST_IP` variables used by `kernelcheck-rpi5`. The maintained kernel
targets default to 30 MHz SWD on the validated Debug Probe/board setup; set
`RPI5_SWD_SPEED=<kHz>` to use a more conservative speed for another probe or
cable, for example `RPI5_SWD_SPEED=1000`.

`make kernelcheck-race-window-678-qemu` holds the freelist probe's primary
before disarm until every peer has asked for the completed phase again, so
that the secondary idle loop can re-enter it. Both unlocked and locked phases
must finish exactly 4096 allocations per core. The same lane restores the
original secondary loop and requires an incomplete-phase failure. The phase
counter bounds re-entry; disarm and secondary exit precede the next phase's
state reset. The widened window is confined to generated QEMU overlays. The
fast source gate discovers re-entered secondary probe entries and rejects
invocation-local `0..<ROUNDS` batches. It checks that source shape;
helper-hidden or alternative admission protocols still require the runtime
regression.

QEMU integration reports boot duration on every run. `allcheck` and `cicheck`
validate the timestamps, required milestones, network interval and resource
measurements without enforcing the boot-duration performance bound: host
contention can lengthen an otherwise correct boot. For a separate performance
verdict, run `make kernelperf-qemu` on a quiet host. This runs the ordinary
QEMU integration and shell checks with the existing boot-duration bound
enforced. The `KERNEL_QEMU_TIMING_PROFILE` setting selects the existing local
or hosted calibration. Neither the RPi5 time bound nor the runners' timeout
and progress limits are changed by this separation. Reported block-I/O and
console counters remain required; they do not prove a bound on every boot
algorithm's work.

`kernelbuild`/`kernelcheck` run both the RPi5 and QEMU targets. See
"QEMU/AArch64 integration" below for what `kernelcheck-qemu` covers and how
it differs from the RPi5 lane -- in particular, `make kernelcheck` still
needs real RPi5 hardware attached, even though `kernelcheck-qemu` alone does
not.

`kernelbuild-rpi5` does not require a board. It generates the ext2 root
fixture, obtains the pinned Alpine packages, compiles all Takibi
code with trap sites rejected, assembles the minimal AArch64 files, and links the
ELF, then runs `scripts/buildcheck_kernel_asm_invariants.py` against the linked
`kernel.elf` -- a static, hardware-free disassembly check verifying the
kernel identity's UXN/PXN permission bits, SCTLR_EL1.WXN, and the EL0 `eret` path's
DAIF.I masking, catching a class of past hand-written-assembly regression
without needing a board or a probabilistic real-hardware race to
reproduce it. It also links `kernel/arch/arm64/kernel/user_payload.tkb`/
`user_payload_asm.S` into their own real static-PIE ELF (placed on the ext2
fixture image as `/bin/user_payload` and launched from `kernel/tests/ext2/init.sh`
like any other external command) and runs
`scripts/buildcheck_user_payload_no_rw_globals.py` against that link -- a static
check that a top-level mutable global in that file is not guaranteed to be
writable at its runtime address, so writes into it can silently fail.

All standalone EL0 Takibi objects use one audited compile recipe:
`--facts rawderef.tsv` lists their raw-pointer accesses, and
`measure_trusted_base.py --check-raw-deref el0` holds each source to
`scripts/raw_deref_budget.tsv`. A payload with no raw dereferences needs no
budget row; introducing its first access fails the build until a reason and
count are recorded. `check_el0_raw_deref_audit.py` derives the objects from
the PIE link rules and rejects a compile rule that bypasses this gate.

## Raspberry Pi 5 hardware integration

### Destructive-test warning

`make kernelcheck-rpi5` overwrites the first 8 MiB of the USB Mass Storage
device attached to the RPi5 with its generated ext2 fixture. Attach only the
project's dedicated sacrificial test drive. The kernel block adapter exposes
only the first 8192 1-KiB blocks, which bounds this test independently of the
physical device's capacity.

### Equipment

- Raspberry Pi 5;
- Raspberry Pi Debug Probe connected to the board's SWD connector;
- Debug Probe UART connected to RP1 UART0 on GPIO14/GPIO15 and ground;
- microSD card containing Raspberry Pi firmware and the resident spin stub;
- dedicated sacrificial USB Mass Storage device;
- Ethernet cable to a dedicated host NIC;
- Linux development host, preferably the repository devcontainer.

The RPi5 three-pin debug connector carries either SWD or UART, not both. The
suite therefore uses SWD on the debug connector and the separate RP1 UART0
GPIO path for simultaneous injection and logs.

### One-time SD-card preparation

The board boots a small DTB-capturing spin stub from `kernel_2712.img`; test
kernels are then injected into RAM over SWD. The stub preserves firmware's
resolved Device Tree below the injected kernel, and the SWD loader verifies
its FDT magic before changing RAM or restoring its address in `x0`. Build and
install the stub:

```bash
make rpi5-jtag-stub    # writes kernel/build/rpi5/jtag_stub.img
scripts/rpi5_prepare_sdcard.sh /path/to/mounted/boot/partition
```

Run the preparation script where the SD boot partition is mounted, normally
outside the container. It backs up the original `kernel_2712.img` once,
installs the stub, and adds `os_check=0` to `config.txt`.

Power-cycle the RPi5 after changing the SD-card image. PSCI warm reset reliably
reruns an unchanged resident stub but does not reliably reload a different
`kernel_2712.img`.

### Host Ethernet setup

The kernel uses `192.168.20.2/24` and MAC `02:00:20:00:00:02` by default.
Configure the directly connected host NIC:

```bash
sudo ip addr add 192.168.20.1/24 dev <interface>
sudo ip link set <interface> up
```

The runner defaults to `enp5s0`. Select another interface without changing
source:

```bash
ETH_TEST_IFACE=<interface> make kernelcheck-rpi5
```

Host packet checkers require raw-socket privileges and invoke only those
parts through `sudo`. Do not run OpenOCD itself with `sudo` inside the
devcontainer.

### Run

With the spin stub resident, Debug Probe UART available, Ethernet linked, and
the sacrificial USB device attached:

```bash
make kernelcheck
```

The runner performs one reset and one SWD load, then runs all integration
checks in that boot. Host progress remains visible during the SWD transfer;
the duration depends substantially on `RPI5_SWD_SPEED` and the attached
probe/board setup. A successful run includes:

```text
[kernel/rpi5] BusyBox httpd curl passed
[kernel/rpi5] second BusyBox httpd curl passed
[kernel/rpi5] userspace connected I/O passed
PASS kernel/rpi5 (78 views, one boot)
```

It tests negative and positive ARP/ICMP behavior, TCP lifecycle, USB ext2
provisioning and mutation, static BusyBox file access, dynamic musl plus
BusyBox HTTPd, exact `curl` content, Linux socket I/O, VM layout, and complete
resource teardown. After teardown, the host sends `irqtest` over RP1 UART0 and
the final view verifies that EL1 received the line through the interrupt path.

The shared `signal_boundary` view runs a standalone EL0 fixture after the
existing process lifecycle checks. Children exercise corrupted signal frames,
stack overflow during delivery, and PSTATE sanitization; a normal handler
checks siginfo and the restored signal mask while clobbering all vector
registers, FPCR and FPSR. The parent also verifies zero-filled mmap reuse and
brk refusal at a live mapping. These checks use the real syscall boundary on
both platforms.

### Device overrides and artifacts

The Debug Probe serial device is selected by its USB identity rather than
unstable `ttyACM` numbering. Override it when needed:

```bash
RPI5_SERIAL_DEV=/dev/ttyACM1 make kernelcheck-rpi5
```

Useful runner variables include:

```text
RPI5_SERIAL_DEV
ETH_TEST_IFACE
ETH_TEST_SUBNET
ETH_TEST_MAC
RPI5_KERNEL_CAPTURE_SECONDS
RPI5_KERNEL_HWTEST_ARTIFACT_DIR
```

Default logs and projected actual files are written under
`_build/kernel-hwtest-rpi5/`. Load, reset, UART, ARP, ICMP, TCP, curl, and
userspace-socket evidence remain separate for diagnosis. The RPi5 and main
The shared boot fixture also emits `tcp pin cost:` samples: seven passes of
4,096 operations on one private TCP connection on core 0. The
`pin` interval holds the pool guard and reuses a constructed
handle; it includes region_pin validation and pin/unpin, but excludes handle
reconstruction and pool-lock acquisition. `owner` uses the complete
production ownership path, including both locks and handle reconstruction.
The `checksum20` and `checksum1480` intervals call the production TCP
checksum helper with changing sequence bytes and consume every result. Their
combined digest must be 13525568, and every owner acquisition must succeed.
One retained line carries each sample, preserving the boot markers in the
bounded dmesg ring. Counter reads are bracketed by instruction barriers; output is outside the
measured intervals. Raw ticks, counter frequency and round counts remain in
`_build/kernel-hwtest-rpi5/uart.log` or the QEMU lane's UART capture.

These are warm, uncontended CPU costs, not network throughput or a cache-line
contention experiment. The pin-only interval masks local IRQs through the
pool guard; the other intervals keep normal IRQ state. Sample 0 warms the
paths and is retained with all subsequent samples. No timing threshold is a
verdict on either platform: the common view checks completed work, and only
RPi5 timings inform performance decisions.

`tcp pool cost:` adds three 4,096-operation samples. Each online core owns a
distinct private connection. `lock=serial/parallel` compares empty production
pool-lock acquisition/release on CPU 0 alone with the slowest worker's total
when all online CPUs start through a release/acquire rendezvous.
`owner=serial/parallel` compares full production owner take/put in the same
way. All workers must complete every acquisition before CPU 0 frees the
connections. Worker mailboxes have a full cache line of unused padding
between their active fields. The rendezvous bounds progress by peer timer
ticks, and failure retains the connections rather than freeing storage a
late worker might still use.

These tight-loop samples isolate contention on the pool lock only in the
empty-lock interval. Owner intervals also include handle validation, pins,
and object locks; their state words can share cache lines. They do not
isolate false sharing or establish a network-throughput improvement. QEMU
runs with its runtime online prefix, and RPi5 supplies the four-core costs.
One retained record per sample keeps the measurement inside the boot log's
fixed capacity; the common view checks completed work, never a timing bound.

The same three records include `sharing=same-line/separate-lines`, each the
slowest worker's total for 4,096 pin/unpin operations. A private one-page
`RegionPool(PinSharingCell)` uses one-word payloads that are never accessed.
Thirty-two live handles stay allocated throughout. Slots 5..8 put distinct
state words in one 64-byte line; slots 5,13,21,29 put them in four lines of
the same chunk, avoiding its header line in both cases. The fixture checks
page alignment and all allocated payload addresses against the packed ABI;
a changed layout fails rather than silently measuring the wrong locations.
Both arrangements use the same pool lock, one-chunk validation and pin/unpin
path. Their order alternates across three pairs. Completion precedes freeing
all slots, shrinking the chunk, and checking that the page count returned.
No payload lock or payload traffic enters this comparison.

The first four-core RPi5 run measured same-line/separate-line per-operation
times of 1302.45/1196.92, 1280.20/1214.90 and 1297.63/1201.71 ns. The paired
ratios were 1.088, 1.054 and 1.080. This measures packed state-line traffic
in a highly contended generic pool, with the global lock still included;
it is not an isolated CAS cost or a TCP-throughput result. Three pairs do
not establish a production padding policy. The production layout remains
packed while slot-space costs and representative workloads are evaluated.
Records combine the earlier lock/owner sample with each sharing pair to
preserve the bounded retained boot log.

QEMU integration runners also save `busy-pair-profile.json`. It records the
explicit post-warm-up interval, target, active kernel CPU count, Git commit,
input size, completed iterations, PIDs, elapsed counter cycles, and xorshift
correctness checksums. Each CPU record partitions wall time into user, kernel,
IRQ, and idle cycles and includes context switches, blocks, wakeups, syscalls, and
logical block/network byte volumes. The host rejects an artifact unless every
CPU's four time classes sum exactly to its wall cycles, then reports whether
running or idle time dominates in aggregate. RPi5 is the performance authority;
the QEMU artifact only validates the same collection path.

The busy pair's fairness verdict bounds each worker's wait for its own CPU,
not the two workers' round counts. In the measured window each worker is
pinned to its own CPU, so they never compete, and their round skew reflects
what else each core ran; it is printed as a diagnostic only. A wait runs from
the moment the worker's CPU switches to another process until the worker is
picked again, and its ticks are counted on that CPU, so a vCPU the host did
not run adds nothing. The verdict requires that no other process is picked
more than 4 times within one wait, and that no wait takes more than 4 timer
ticks beyond one tick per distinct process picked.

Every pick, an idle CPU's too, takes the process that has been Ready longest
(#2513), so each competitor is picked once. Until 2026-12-24 an idle CPU
walked from the first slot and could pick an earlier-slot competitor a second
time; the bounds below were measured then. A wait may also take one extra tick while a competitor finishes
a syscall. Measured on 2026-09-29: 35 QEMU boots with six running at a time
peaked at 1 pick and 0 excess ticks. Three RPi5 runs showed 2 picks and 0
excess ticks every time. The QEMU starvation control's unstarved worker
reached 2 excess ticks. Both bounds are twice the largest value seen. The
`workload: busy pair waits` line prints the measured values. The negative
control `KERNEL_QEMU_AFFINITY_GDB_MODE=starve` has both next-ready walks pass
over one worker for 64 ticks. For that control alone the two workers share
core 0, so one of them must wait, and the window stays open until the 64 ticks
are spent. That wait runs 61 or more ticks past its
competitors, and the verdict reads `STARVED`.

Render a local revision-comparison chart from any saved artifacts without
rerunning a board:

```bash
make profile-kernel-workload-chart \
  PROFILE_ARTIFACTS="old/busy-pair-profile.json new/busy-pair-profile.json" \
  PROFILE_CHART=_build/busy-pair-comparison.svg
```

Both runners also save `busy-pair-flat-pc.json`: the flat PC profile taken
over the same interval. Every `PROFILE_SAMPLE_PERIOD_CYCLES` CPU cycles the
PMUv3 cycle counter overflows, and the interrupt records the interrupted PC
with its timestamp, CPU, PID, and execution level into a bounded per-core
buffer (`kernel/kernel/profile_samples.tkb`); the buffer is dumped after the
interval's own `profile: end` line, with a lost count for every sample a full
buffer dropped. A CPU without PMUv3 reports `source=none` and an empty
profile rather than faulting. RPi5 is again the performance authority: QEMU's
cycle counter is derived from virtual time, so its capture validates
collection, extraction, and symbolization only.

Each runner additionally saves `busy-pair-perfetto.json`, a standard Perfetto
trace-event JSON timeline over that same start/end counter interval. The kernel
keeps the first 512 relevant events per core and reports stored, lost, and
attempted counts. For the named workload, relevant means schedule transitions
with either busy process, those processes' block/wakeup and syscall
boundaries, and IRQ boundaries while either process is selected. Filtering
out PID 1's unrelated polling is what lets the bounded artifact describe the
whole workload rather than an immediately saturated prefix. The host validates
per-core sequence and timestamp order, interval and CPU bounds, event names,
and loss arithmetic before merging cores by timestamp for a Perfetto viewer.

The first timeline deliberately does not add unused lock, block-device, or
network completion hooks: busy-pair is CPU-bound and exercises none of those
paths. Event records are timestamped instants rather than assumed begin/end
pairs, because a timer IRQ may switch away from a selected busy process before
the IRQ exit. Storage is per-core, but activation and cross-core ordering must
be re-audited when ordinary processes can run on more than one core.

The host-side contract for those dumps is implemented by
`scripts/profile_kernel_samples.py`. Its input record contract preserves
sequence, timestamp, PC, CPU, PID, execution level, and
sample period, followed by explicit stored, lost, and attempted totals.
`kernel` and `irq` addresses are resolved only against `--kernel-elf`; each
`user` PID requires
its own `--pid-elf PID=PATH` mapping. The JSON artifact records the SHA-256 of
every ELF it actually used, and leaves unknown PIDs or addresses unresolved
rather than guessing a symbol. Duplicate PID mappings are rejected, and a
bounded symbolizer timeout prevents a broken external tool from hanging the
collection command. `--min-samples` turns a boot that collected nothing into a
failure where it happened, because a lane that ran the interval and saw no
sample has a broken hardware source rather than an empty profile. This host-side contract is independently testable; QEMU
output is not RPi5 performance evidence.

Both runners also save `move-cost.json`: what one move of a process between
cores costs. `/bin/movecost` runs from init.sh before the busy pair starts. It
walks a 256 KiB working set (one read-modify-write per cache line) and moves
itself between the two highest-numbered online CPUs by its own mask. Each
round has two passes on the CPU it just moved to: a cold pass, the first
there, and a warm pass after it. Workload tag 13 brackets every pass. It
reads two PMUv3 event counters, `CPU_CYCLES` and `INST_RETIRED`, on the CPU
the syscall runs on. These are event counters 0 and 1, never the sampler's
PMCCNTR_EL0 (`pmu_count_*` in `kernel/arch/arm64/kernel/pmu.S`).

The kernel keeps a pass only when both reads ran on one CPU for one process.
It counts any other pass as lost, and prints `profile: move-cost` records
from core 0. The collector refuses the artifact if a pass was lost or a
round did not move. On RPi5 a round whose cold pass retired different
work from its warm pass -- an interrupt inside the interval -- is marked
disturbed and left out of the medians, and the collector refuses the
artifact only when most rounds are disturbed. It then reports the median cold-minus-warm
difference. The counters are not multiplexed, so enabled and running time
are the same interval. QEMU's cycles come from virtual time and its
INST_RETIRED reads zero without icount, so there only the collection path is
checked.

This is an explicit profiling command, not a performance threshold in
`make allcheck`.

Both runners also replay a window of the stack-ownership protocol against
`kernel/models/StackOwnership.tla`. `/bin/protocol-trace` runs from init.sh
after the boot dmesg snapshot, so its variable-length report cannot evict
the first marker used by boot validation. The complete live UART report is
the replay input; timestamped retained-log copies are not replayed. It opens
the window (workload tag 16), clones a napping child and waits for
it twice -- once free to run anywhere, once pinned to CPU 1 with the child
on CPU 0 -- and closes it (tag 17) from CPU 0. Inside the window the kernel
diffs each process's state and stack owner, and each core's current and
stood-on process, at every hold of the process-run lock, and prints the
changes at the close. `scripts/validate_protocol_trace.py` parses the
window and has TLC check it against `kernel/models/StackOwnershipTrace.tla`
(#606, stage 2; the lane needs java and the pinned TLA+ tools that
`scripts/fetch_model_tools.sh` fetches). It fails the lane on a hold no
behaviour of StackOwnership.tla takes, a broken invariant, a lost change,
or a model action the window never exercised. A refused hold is printed with
the model state some behaviour reached before it, including the reserved,
interrupt and wake-pending state TLC chose, which the UART diff does not
carry.
Opening returns 0 while a Running reservation has
not yet appeared in a core's current or stood-on slot; the EL0 probe yields
and retries up to 64 times. It returns 1 only after recording a complete
initial snapshot under the process-run lock. A deterministic candidate
check rejects an off-core reservation before each real opening, and checks
that its subsequent publication permits opening. Later reservations are
inferred from Ready-to-Running transitions as before.
The same steps are held to `Wait4Block.tla` and
`RecordLifetime.tla` on the parent pid each process line carries;
`kernel/models/README.md` says what that does and does not prove.

After closing that window, `/bin/protocol-trace` asks core 0 (workload tag
22) for a window of the kernel log ring (#656): one log storm round in which
every online CPU writes four lines while core 0 reads the ring through the
syslog reader from the window's first record. Every compare-swap and reader
load in `kernel/printk/log.tkb` records its observed slot word and a
system-counter interval into its CPU's static buffer
(`kernel/printk/log_ring_trace.tkb`); outside a window each site costs one
acquire load. `scripts/validate_log_ring_trace.py` has TLC check the window
against `kernel/models/LogRing.tla` through `LogRingTrace.tla`, in the
interleavings the intervals allow, and fails the lane on a transition the
model lacks, a broken invariant, a lost event, or a record wider than the
model's two slots.

## QEMU/AArch64 integration

QEMU/AArch64 lets anyone build and boot a substantial, real integration
suite for this kernel without RPi5 hardware, a Debug Probe, or a wired
Ethernet link. It reuses the same architecture-generic exception/syscall,
MMU, and scheduler code RPi5 runs -- only the earliest boot glue and the
platform drivers (`kernel/platform/qemu/`,
`kernel/drivers/net/virtio_net.tkb`) are QEMU-specific, selected by which
files a given build's compile line lists, the same convention
`kernel/platform/rpi5/` uses for its own drivers. See "Differences from
RPi5" below for the one genuinely different piece of boot-time
architectural setup (the EL2-to-EL1 drop).

### Build and run

```bash
make kernelbuild-qemu  # build kernel/build/qemu/kernel.elf (no hardware needed)
make kernelcheck-qemu  # build, boot, drive a host-side network peer, and verify (no hardware needed)
make kernelcheck-shell-qemu  # PTY smoke test for the interactive QEMU ash path
make kernelcheck-qemu-debug  # run the same integration suite with a -g kernel build
```

Both need `qemu-system-aarch64` (part of the compiler dependencies listed in
the top-level README) and Python's `pyserial` package for the shared UART
driver, but no board, no SWD, no NIC, or raw-socket privileges. To use the
BusyBox ash prompt from a terminal, run
`make kernelsh-qemu`. It launches QEMU with the complete virtio block/network
configuration and connects its UART to pyserial miniterm over a local TCP
chardev; this preserves LF input and local echo. Press Ctrl-] to leave the
console and restore the host terminal settings.

`kernelcheck-qemu` includes `kernelcheck-shell-qemu`, a PTY smoke test that
exercises this interactive QEMU path automatically. Its four boots end in
`halt`, `poweroff`, `reboot`, and `kill -QUIT 1`: the last makes BusyBox init
exec its `::restart:` image (`/etc/restart.sh`) as PID 1, whose exit must
print the fail-stop line `init: PID 1 exited unexpectedly status=7`. The
restart entry is inert in an interactive session unless pid 1 gets SIGQUIT,
and BusyBox's `kill(-1, ...)` before the exec is rejected (`kernel/SYSCALLS.md`),
so the other processes survive into the new image. The standalone target is
also useful when diagnosing a terminal-specific regression without running
the whole QEMU suite.

The aggregate QEMU check also runs a focused boot-DTB lane. It boots QEMU's
ordinary adjacent NUMA banks, a patched two-extent map with a physical hole,
a low-memory machine, and a missing-memory negative control. QEMU's raw-ELF
boot keeps its generated FDT at physical address zero; `-dtb` does not replace
that handoff. The focused runner therefore pauses before the first instruction
and uses the QEMU gdbstub to overwrite address zero, then requires an outcome
specific to the patched tree. This proves the negative control did not merely
boot without a usable DTB.

For an interactive handoff check with `kernel-debug.elf`, source
`scripts/kernel_boot_dtb.gdb` after `_start` has saved `x0`, then run
`takibi-dtb`. The command is read-only: it validates the FDT magic and prints
the total size, structure/string offsets, and version. Use the separately
documented `takibi-pages` command below after memory discovery to inspect the
allocator's normalized extents.

The kernel never exits (a `while (true) {}` park at the end of boot, same as
RPi5). `scripts/kernel_net_test.py <local-port> <remote-port>` is the host-side
peer `kernelcheck-qemu` drives automatically; use the automated runner rather
than an interactive console when exercising its ARP/ICMP/TCP contracts.

### Choose a kernel debugging path

Use the narrowest path that can answer the question. These paths inspect the
same maintained kernel, but they have different availability and trust
boundaries.

- Use resumable UART DDB when the UART still responds and the question is
  about current registers, interrupts, scheduling, processes, VM, file
  descriptors, retained events, or a bounded RAM read. This is the default
  first step for a live kernel failure because it does not require the
  scheduler, filesystem, network stack, or an attached external debugger.
- Use the terminal crash console after a fail-stop. It reads the retained
  crash and lifecycle evidence but cannot resume or mutate the failed kernel.
- Use QEMU's gdbstub for instruction breakpoints, stepping, watchpoints, raw
  registers or memory, and scripted fault injection. Use
  `kernel/build/qemu/kernel-debug.elf` when source lines and typed DWARF data
  are required.
- Use RPi5 UART DDB for the same structured live inspection available under
  QEMU. Use OpenOCD/GDB when a hardware halt, watchpoint, or raw machine view
  is required. A halt is not assumed to stop every active CPU atomically;
  cross-CPU state is not a coherent snapshot unless the debugger explicitly
  reports that it stopped those CPUs.

The maintained smoke tests are the quickest way to distinguish a debugger
regression from the failure being investigated:

```bash
make kernelcheck-ddb-qemu       # UART BREAK and software BRK, inspect, resume
make kernelcheck-ddb-rpi5-software # physical software BRK compiler-frame walk
make kernelcheck-oops-qemu      # fail-stop console, GDB crash-snapshot read, one and two faulting cores
make kernelcheck-qemu-debug     # full QEMU suite against the DWARF kernel
make kernelcheck-rpi5           # includes the maintained physical DDB check
```

For an interactive DDB session, run `make kernelsh-qemu` or
`make kernelsh-rpi5`, wait for the shell prompt, and press Ctrl-T followed by
lowercase `b`. The command inventory and safety rules are documented under
"Resumable UART DDB" below. Both shell runners preserve the complete UART
transcript at the path they print; keep a unique transcript by setting
`KERNEL_SHELL_TRANSCRIPT` before starting the session.

The physical software-BRK driver writes `uart.log.await-boot.jsonl` for
the first DDB prompt and `uart.log.await-commands.jsonl` for command prompts,
continue and same-boot shell resume. The command phase starts after the
external GDB snapshot is released and records the remaining UART deadline;
the snapshot hold is not charged to the command budget. Missing arrivals
are recorded on failure, and a new run removes stale command observations.

The QEMU DDB lane saves `validation.json` beside `uart.log` before boot.
To replay its final capture predicates without QEMU, a port, or a board:

```bash
python3 scripts/validate_kernel_ddb_qemu.py \
  --log _build/kernel-ddb-qemu/uart.log \
  --metadata _build/kernel-ddb-qemu/validation.json
```

The QEMU DDB driver also saves `await-timing.jsonl`: UART connection,
required resume/workload markers and observed prompts are measured against
the total capture ceiling of three inactivity budgets, starting when the
driver starts. UART bytes renew the inactivity deadline within that ceiling;
connection itself retains its original fixed budget. `continue` expects
resumed output rather than another prompt. If the scripted BREAK never fires, normal observations end
at the transition to postmortem; `await-timing.jsonl.postmortem` records the
read-only walk against its separate existing budget and start time. Missing
arrivals remain explicit. More than half a phase's budget used prints a
`RECORDED` margin observation without changing the verdict. These artifacts
measure UART observations, not the GDB rendezvous or QMP transport waits.

Keep the UART log, metadata, and `uart.log.hold-gdb.log` together for UART
BREAK captures. Software BREAK uses its recorded generated-text bounds and
needs no hold log. The metadata records the ELF digest and read-test address;
it must come from the capture's original ELF. For an older capture without
metadata, pass `--elf ORIGINAL_ELF --break-source uart` (or `software`)
instead of `--metadata`. Each missing or invalid requirement is reported
separately. A replay checks retained output and ordering; it does not repeat
interrupt timing or the live GDB comparison.

The checked-in GDB commands are deliberately read-only unless their filename
identifies a focused injection test. Start GDB with the ELF that is running,
connect to the QEMU gdbstub or OpenOCD server, and then source only the helper
needed for the stopped subsystem. Current helpers are:

- `scripts/kernel_crash_snapshot.gdb`: `takibi-oops`, after first sourcing
  `_build/kernel-crash-snapshot-layout.gdb`;
- `scripts/kernel_boot_dtb.gdb`: `takibi-dtb`, after `_start` has saved `x0`;
- `scripts/kernel_page_allocator.gdb`: `takibi-pages`, after runtime memory
  discovery has initialized the allocator;
- `scripts/kernel_state.gdb`: `takibi-kernel [PID]`, after loading the
  target-specific compiler metadata described below. It validates and prints
  the published DDB snapshot, one selected process, per-CPU diagnostic events,
  and any retained crash snapshot;
- `scripts/kernel_console.gdb`: `takibi-console`, after loading the QEMU
  metadata and `_build/kernel-console-layout.gdb`. It reads each core's
  published/consumed peer sequences, unconsumed records and partial line,
  XOFF, echo/TX queue counts, PL011 TX interrupt enable, and pending RX bytes
  with the unfinished canonical line, then every vCPU's PC with its symbol,
  SP, exception level, whether IRQs are masked, and that core's tick count
  (GitHub issue #854: which core a stalled boot probe waits on). Offsets and capacities come from the
  compiler, including the `AtomicWord` wrapper. This command requires QEMU's
  physical-memory mode and stops all CPUs; it does not call guest functions
  or acquire guest locks. A publication caught halfway through is reported
  as unavailable, and overwritten records are counted rather than invented.
  The RPi5 lane has no GDB stub in its failure path; `scripts/rpi5_swd_snapshot.py`
  is its counterpart (GitHub issue #869): it halts each core over SWD, records
  pc with its symbol, CPSR, exception level, DAIF and each core's tick count in
  `swd-snapshot.log`. It also records raw ELR_EL1, ESR_EL1 and SPSR_EL1 where
  OpenOCD can read them. These describe the halted core's current exception
  state, which a repeat fault may already have overwritten. Register failures
  are recorded individually and the script attempts to resume each core before
  the serial BREAK. The existing SWD deadline can interrupt that attempt; an
  expired capture retains its partial raw transcript. Any failure of
  `make kernelcheck-rpi5` after the load asks the UART driver for that snapshot
  and the DDB walk (wait graph included, in `ddb-postmortem.log`), bounded at
  60 seconds. The GEM fixture runner and the shell smoke read the UART
  themselves and call `scripts/rpi5_postmortem.py` for the same snapshot,
  BREAK and walk after a post-load failure (GitHub issue #872); the GEM
  fixtures park core 0 before DDB answers, so there the snapshot is the
  evidence;
- `scripts/kernel_debug_metadata.gdb`: load
  `_build/kernel-debug-metadata.json` with `takibi-debug-metadata`, then use
  `takibi-enum`, `takibi-constant`, or `takibi-variant-layout` to decode
  compiler-owned discriminants and target layout. At a function-entry stop,
  `takibi-force-variant-return TYPE CASE` can force a payload-free case using
  the sidecar's target return ABI. Use `break *FUNCTION` to stop at the first
  instruction: an indirect result uses incoming `x8`, which the prologue or
  a nested call may reuse. The command rejects an indirect return unless the
  innermost frame is stopped at that entry, before writing guest memory.
  AArch64 direct LLVM integer aggregates use at most
  eight result registers, even when their size exceeds the C ABI threshold.
  The sidecar is generated by the compiler
  and is not linked into the kernel.

The console reader restricts MMIO to the QEMU `virt` PL011 window. A damaged
or different UART base is reported as unavailable rather than followed into
another device's registers.

The ordinary/debug QEMU integration runner takes `console-state.log` once
before requesting serial BREAK, so DDB's TX flush does not erase the original
queue state. A spontaneously reached DDB prompt is labelled `already-ddb`:
that snapshot is useful but cannot recover the pre-DDB TX state. Failure
archives retain the file and include it in `MANIFEST`. Collection is bounded;
a missing QMP connection, sidecar, or incomplete GDB read is recorded as
unavailable without replacing the lane's original failure. The collector
disconnects GDB and restores the guest's previous running/paused state.
It opens a temporary Unix GDB socket only on failure, adding no fixed port.
Do not run it on a guest with another debugger attached.

For a manual QEMU snapshot, build the matching ELF and sidecars first, then
run `python3 scripts/capture_kernel_console.py --qmp-port PORT --elf ELF
--output console-state.log`; `--qmp-socket PATH` supports a Unix QMP monitor.
`make kernelcheck-console-gdb-qemu` verifies the actual compiled storage with
empty queues, wrapped RX, partial input, a staged per-CPU kernel line, XOFF,
TX interrupt enable and corrupt bounds. Those seeded states prove decoding,
not the cause of a naturally occurring console stall or hardware ordering.

For repeated individual QEMU lanes under host load, use
`scripts/run_qemu_lanes_under_load.sh -r 4 -p 20 -l 18 -w 180 LANE...`.
The script owns the suite lease while loading the host and stops its own
bounded burners on exit. `-l` waits for the one-minute load average to reach
a minimum before starting the lanes; `-w` bounds that wait. It reports actual
load each round and fails setup when the floor is not reached. This is not
an exact load setpoint: other host work and core speed remain uncontrolled.

For example, against a QEMU instance whose gdbstub listens on port 1234:

```gdb
gdb-multiarch kernel/build/qemu/kernel-debug.elf
(gdb) target remote :1234
(gdb) source scripts/kernel_boot_dtb.gdb
(gdb) takibi-dtb
(gdb) source scripts/kernel_debug_metadata.gdb
(gdb) takibi-debug-metadata _build/kernel-debug-metadata.json
(gdb) takibi-enum ProcessWaitReason 2
ProcessWaitReason::ChildExit (2)
(gdb) source scripts/kernel_state.gdb
(gdb) takibi-kernel 1
```

The command above uses QEMU's `_build/kernel-debug-metadata.json`. For RPi5,
run `make kernelbuild-rpi5-debug`, load
`kernel/build/rpi5/kernel-debug.elf` itself, and load
`_build/kernel-debug-metadata-rpi5.json`; the ordinary and DWARF ELFs do not
have interchangeable addresses. The maintained physical software-BRK lane
does exactly this and has checked current process, scheduler, VM, descriptor,
process, lifecycle-trace, and diagnostic-event views against UART DDB from the
same stop.

`takibi-kernel` accepts a DDB snapshot only when its valid-last publication
sequence matches before and after the read. It likewise checks bounded counts,
boolean and truncation fields, per-record diagnostic sequences, and crash
validity. It prints `unpublished`, `in-progress`, `replaced`, `invalid`, or
`not-captured snapshot-truncated` rather than interpreting incomplete state.
Descriptor output always names the bounded captured width and says that the
remainder was not captured. The CPU line maps stopped GDB threads to CPU IDs
through the debugger's MPIDR, thread name, or bounded remote CPU ID; on OpenOCD
it also reads the target-state table because an SMP group may expose only its
selected core as a GDB thread. It derives the online set from the
compiler-owned secondary boot publication and reports coherence only when
every online CPU is stopped. Diagnostic events remain individually coherent
per CPU rather than a cross-CPU instant.

The focused QEMU runners are the executable reference for launching the full
kernel device configuration under `-S -gdb`: notably
`scripts/run_kernel_oops_qemutest.sh`,
`scripts/run_kernel_ddb_qemutest.sh`, and
the focused QEMU GDB runners. On RPi5, use the repository's
`kernel/platform/rpi5/jtag/bcm2712.cfg` with a CMSIS-DAP probe; the maintained load
and target-selection sequence is in `scripts/rpi5_jtag_load.sh`. Stock host
GDB is not an AArch64 substitute in this environment; use `gdb-multiarch`.

The kernel build keeps the compiler's default frame-pointer contract. Every compiler-generated AArch64 function has the canonical `[previous x29,
saved x30]` frame record and is emitted in `.text.takibi`. Linker-owned bounds
around that section distinguish those records from hand-written assembly
without relying on object filenames. Boot entry is an explicit assembly
boundary and clears x29 before entering Takibi; DDB reports that boundary
without decoding it as another compiler frame. The deliberate
`kernel_ddb_breakpoint` helper is the sole explicit assembly bridge: it creates
one canonical record so the Current-EL exception root can rejoin its compiler
caller. An asynchronous stop in the short prologue or
epilogue window may omit that function's record; frame 0 still reports the
exact interrupted PC, and DDB makes no source-level completeness claim for
that window.

### Terminal fail-stop diagnostic

Each QEMU oops mode saves `await-timing.jsonl` beside its UART capture.
It records the UART connection, configured report markers, and each console
prompt against the same driver-start timeout, including connection and boot
time. `elapsed_seconds` and `fraction` describe an observed arrival;
`not-arrived` entries retain a null arrival and the elapsed observation time
when the driver exits. Prompt times describe received prompt bytes, not a
separate proof of command-response attribution. A marker may arrive before
all reports allow the first command to be sent. More than half the common
timeout used prints `RECORDED kernel/oops await margin` with the awaited item
and elapsed/timeout; this timing observation does not change the verdict or
extend the deadline. An unavailable timing artifact is reported without
replacing the console verdict.

Explicit invariant stops use `kernel_invariant_stop()` or
`kernel_invariant_stop_with_frame(borrow FrameRef[p])`. Neither claims to be
an exception. Their assembly entries mask interrupts and retain incoming LR
before any call, then tail-transfer to the private evidence boundary.
`CrashSnapshot.origin` is 0 for trusted exception entry and 1 for explicit
stops; `caller_return_pc` is meaningful only for the latter. Architectural
ESR/FAR/ELR/SPSR remain raw evidence. The legacy vector-slot value of an
explicit stop is 8 and does not identify an exception vector. UART, DDB
`oops` and the generated-layout GDB reader print the origin separately.

An explicit frame is optional context, never the invariant's origin. It is
read only after complete world stop, a non-busy live pool-generation check,
and an aligned full-frame bound inside the current process's kernel stack.
Missing, stale, out-of-stack and partial-stop context prints unavailable.
The FrameRef address/index mint is still trusted: its erased index does not
prove runtime address freshness. A context for a different process or a
transition with no live current process can therefore be unavailable.
The two activation-failure paths that formerly passed an untyped saved-SP
snapshot now stop without claiming frame evidence.

`scripts/symbolize_invariant_stop.py --capture capture.json --elf kernel.elf
--out archive` reads a `takibi.kernel-stop/v1` manifest with `origin`,
`caller_return_pc`, and independently retained `elf_sha256`. It verifies the
exact AArch64 executable and the BL at LR-4 targeting one of the two stop
entries before resolving that instruction. Wrong ELF, missing PC and
unsupported assembly boundaries remain unresolved; raw ELR is never a
fallback. The manifest is archived verbatim, preserving any per-CPU register
rows. Optional `ram` records carry `file`, `base`, `extent`, and `sha256`;
truncated or inconsistent archives are refused without reading guest memory.
No frame-chain unwind, active translation or MMIO read is performed.

`make kernelcheck-invariant-qemu` retains the ELF, UART, register manifest and
resolved actual call from an ordinary no-frame fixture. The oops lane also
checks genuine exceptions, valid explicit context, and debugger-injected
invalid address/current generation at the real exec-failure entry.

The kernelcheck-oops-qemu target is a focused QEMU regression for the terminal
exception path. It checks an injected EL0 BRK, an injected EL0 data abort, and
a fail-stop immediately after a real child exec commit. GDB only arms the
fault or the default-false test switch, then detaches; the kernel itself saves
the Lower-EL exception frame, emits the UART oops report, retains
CrashSnapshot, and enters a read-only UART crash console with interrupts
masked. Its initial commands are `oops`, `trace`, `ps`, and `proc PID`;
unknown commands cannot mutate memory, registers, processes, or resume a
terminal failure. The focused regression drives all four commands over the
real QEMU UART connection. Two modes fault the peer: one where core 1 faults
alone during bring-up and its report stops core 0 for good, and one where GDB
holds both online cores inside the fail-stop path before releasing them
together. The bring-up case also fixes two CPU-start windows: a held reservation,
and a release between the failed stop CAS and its separate holder load.
Both must retry acquisition within the existing deadline and stop core 0;
a released observation grants no claim itself. The simultaneous-fault case
requires both records, listed in fault order, a report
claim that was contended and never abandoned, and a Partial console world
stop, because the other core has interrupts masked and cannot acknowledge.
The test also sources the compiler-generated
_build/kernel-crash-snapshot-layout.gdb and then
scripts/kernel_crash_snapshot.gdb's read-only takibi-oops command to inspect
that retained record. The helper reads the snapshot's generated layout only;
it does not reproduce the exception-frame ABI.

### Resumable UART DDB

The QEMU suite UART driver treats a complete settings-wake fixture failure
line as a request for diagnostic capture. It sends one serial BREAK, then
runs the read-only `oops intr bt`, `bt cpu 0`, `bt cpu 1`, then
`sched current ps stacks events` walk within the existing postmortem budget (including the BREAK request). The lane still
fails with the original fixture reason, even if the monitor or debugger
does not answer. A partial line or echoed command cannot trigger this path.
On runners without QMP, an existing DDB prompt can still be inspected;
otherwise the driver reports that this diagnostic transport is unavailable.

A serial BREAK enters a separate, resumable DDB path from UART IRQ context.
The interrupt controller and UART source are acknowledged first, but DDB
deliberately remains typed `!{interrupt}`: it does not pretend that
acknowledgement turns an interrupt frame into ordinary kernel context. Every
reachable operation is fixed-size and polling-only, with no allocator, lock,
scheduler, sleep, filesystem, network, or ordinary logging dependency. Its
prompt echoes each printable byte that fits in its fixed command buffer.
The public command inventory follows.
<!-- DDB-COMMAND-INVENTORY-START -->
`oops`; `regs`; `intr`; `sched`; `current`; `vm`; `fds`; `ps`; `stacks`; `wait`;
`proc PID`; `bt [PID|cpu N]`; `trace [on|off|all|omit EVENT|pid PID|pid none]`; `events`; `unimpl`; `log`; `xk ADDRESS [COUNT]`;
`xp PHYSICAL [COUNT]`; `xu PID ADDRESS [COUNT]`; `profile stop|dump`; `help`; `continue`.
<!-- DDB-COMMAND-INVENTORY-END -->
`help` lists the same inventory.

DDB inspects only after stopping every other core. When another core already
holds the world stop it refuses (`ddb: world-stop busy; inspection refused`)
and prints who holds it, from atomic loads with no lock:
`ddb: world-stop held claimed= owner= requested= acks=`. `owner` is the
holding CPU plus one, `requested` the generation it is waiting on, and each
ack the generation that core last acknowledged, 0 when it is not stopped. A
stop that stays held with no acks names the core to look at. `vm` also prints
`ddb: vm-global`: the ASID width, generation, next number and rollover count,
and the pages in use and owned by the allocator; and `ddb: page-runs`:
`page_alloc_contiguous` calls since boot, the generic-counter ticks they
spent holding the IRQ-masking page lock, the longest single hold, and the
counter frequency. The bounded suite prints the same counters as a
`RECORDED page run allocator:` line.
Beside it, `RECORDED pool lock wait:` gives, per production region pool,
how many acquires found the lock already held, outside the deliberate
contention probes (`kernel/kernel/pool_lock_wait.tkb`, #953).
On RPi5, `scripts/validate_parked_triggers.py` fails the lane when either
line passes a parked issue's reopen threshold (#812, #680).
It also fails it when `RECORDED execution publication cost:` shows that
publishing what a CPU runs, which every switch does, costs more than 150 ns
per pair (#2939).
`RECORDED irqsoff:` and `RECORDED irqsoff class:` give, per core, the
longest span IRQs stayed masked by an outermost `mutex_irq_save` from boot
to the report, and the longest per closing call chain, measured by the
standing sampler in `kernel/kernel/profile_session.tkb` (#958). Both lane
runners pass the log to `scripts/report_irqsoff_spans.py`, which symbolizes
the chains, folds each to the first function outside the lock wrappers,
and prints the longest span per lock class; it fails when the lines are
missing and, on RPi5 only (`--judge`, #1093), when a class exceeds 3x its
baseline in `BASELINE_RPI5_US` (QEMU spans spread too widely to judge). `irq mask cost:` carries the sampler's own cost as `sampled`
(the `pmr` pair with the sampler on).

`regs` reads the compiler-defined `ExceptionFrame` directly. DDB does not
copy registers with handwritten assembly and does not duplicate frame
offsets; the compiler-generated exception entry and return path remain the
only owner of register save/restore. `trace` takes a bounded copy of the
committed lifecycle ring. Its events are 1 fork, 2 exec prepare, 3 exec
commit, 4 schedule, 5 block, 6 wake, 7 resume, 8 exit, 9 reap, 10
address-space activation, 11 signal raised (peer: the sender, or the child
whose exit raised SIGCHLD; aux: signal number, outcome in bits 8-15: 1
pending, 2 merged into a pending one, 3 discarded as ignored), 12 signal taken
into its handler at a return to EL0 (aux outcome 1 handler, 2 unwritable
frame), and 13 the value wait4 returns to EL0 (peer: the pid, 0, or the
negative errno; aux: the status word). The ring is off in an ordinary boot and
prints nothing unless asked (GitHub issue #652): `trace on`/`trace off` switch
it from the next event on and survive an execution reset, `trace omit EVENT`
leaves one kind out, `trace pid PID` leaves out the events whose subject is
that pid (`trace pid none` undoes it), and `trace all` clears both filters;
each prints the resulting state. `scripts/run_kernel_churn.py` switches it on
before its workload, leaving out event 10 and HTTPd's pid, so a hang's
capture holds the last exits, reaps and wait4 results. `kernelcheck-qemu-debug-main`
runs the whole ordinary suite with the trace on from `main` (GitHub issue #965,
`scripts/kernel_trace_from_boot.py`) and fails unless both switches are still on
and the ring recorded events at the end. `continue` returns through the existing IRQ restore
path. `intr` identifies IRQ versus deliberate BRK entry and reports both the
live and interrupted DAIF masks; ESR/FAR are shown only for synchronous entry,
because those registers do not describe an IRQ. It then prints one `intr
count` line per nonzero per-CPU INTID count (`kernel/kernel/irq_counts.tkb`):
every SGI and PPI by INTID, a few SPIs by INTID as each CPU first sees them,
and `other` for the rest. A count that climbs between two BREAKs names an
interrupt storm. The boot raises SGI 2 on CPU 1 eight times, each after the
last was counted, and the DDB lane requires exactly that count on CPU 1 and
none on CPU 0. `sched` reports the frozen
scheduler enable/pending bits and process-state counts from the same bounded
snapshot as `ps`, including its truncation flag. It adds three lines only
when they are nonzero: `start-refused` (Ready processes a CPU took and gave
back unstarted because its address space was refused), `virtio-blk
completions` (the boot's completion count, slowest and total wait in ticks),
and `virtio-blk timeouts` (the queue indices, STATUS and INTERRUPT_STATUS at
the first and latest 20 s request timeout). `current`, `vm`, and `fds`
read only the fixed snapshot captured at DDB
entry: process identity/state/wait reason, a lookup-only address-space view,
and the first 16 descriptor slots. The VM lookup cannot allocate a missing
backing. `ps` and `proc PID` use a separate bounded entry snapshot: at most 64
physical pool slots are probed and at most 32 live process summaries retained.
The header prints `truncated=1` when either budget prevents a complete view;
`proc PID` then says that an absent PID was not captured rather than claiming
it does not exist. Each line also carries `pending=` and `masked=`: the
process's pending-signal set and the set its `rt_sigprocmask` blocks, which is
what separates a signal that was never sent from one that was sent and cannot
be taken. Both are printed even when they are zero, because "no signal is
pending" and "this view does not say" are two different answers and a field
that disappears when it is zero merges them. Each set names the signals
`kill(2)` accepts and prints whatever bits are left as one hex word, so a mask
carrying bits no accepted signal number stands for is shown rather than
dropped: `masked=sigterm,sigchld+0x0000000020000a07` is BusyBox init's own
mask. Each line ends with `owner=`, the CPU that holds the process's kernel
stack (`none` when no CPU does), `mask=`, its affinity mask (0 is every
online CPU). Affinity and stack ownership determine whether an idle CPU
may start a Ready process; there is no separate forced-core syscall state. After those comes `cmd="..."`: the first 24 bytes of the command
line the process record caches for procfs, argv joined by spaces, a byte the
quoting could misread printed as `?`, and a `+` after the closing quote when
the line goes on. The kernel log names each exit of a direct child of PID 1
as `exit: init child pid=N image="/bin/x" code=C withheld=W` (or `signal=S`),
at most eight lines per second, `withheld=` counting the lines that bound
dropped since boot. A respawn loop is then one image under rising pids in
both. The terminal crash console above intentionally has no `continue`.

`stacks` cross-checks each stopped CPU's published process frame against that
same process snapshot. It reports the CPU, PID, stack range, and scheduler
physical-stack owner, then separately counts missing records, owner or range
mismatches, duplicate PIDs, and duplicate stack ranges.

`bt` walks the interrupted CPU's compiler-generated frame chain. `bt PID`
uses the same walker with a non-current process's saved exception frame.
Every read must remain in the one captured stack range, saved contexts and
frame addresses must be 16-byte aligned, frames must move monotonically
upward, and return PCs must remain in compiler-generated kernel text. The walk
is capped at 32 frames. Corruption, an assembly or unsupported boundary, an
invalid saved context, and truncation all stop with an explicit reason;
DDB never scans the stack or guesses a caller. A saved EL0 context reports
its user boundary explicitly; it does not reinterpret the user's x29 as a
kernel frame pointer. A non-current `Running` process is refused because its
saved SP may be historical; a future per-CPU capture must supply that CPU's
live root. The root includes a CPU
identity independently of the walker, so a future cross-CPU stop protocol can
provide one `source=cpu` captured exception root per stopped CPU without
defining another unwind format. A process-only root is reported as
`source=saved` and is not falsely attributed to the CPU running DDB.

`xk` reads 1 to 64 bytes from a hexadecimal kernel virtual address. It is
limited to the identity-mapped ordinary-RAM span occupied by the kernel image
and page allocator; addresses in device mappings are rejected before access,
because an MMIO read may itself change device state. Each byte is printed with
its address so output remains unambiguous across page boundaries. A guarded
load that still takes a Current-EL data abort is recovered only when FAR
matches the one address DDB published immediately before the load; every other
synchronous exception retains the normal fail-stop path. Current-EL sync
dispatch stays on the interrupted stack so a nested guarded fault cannot
overwrite the suspended DDB call frames on the IRQ stack.

`xu` reads the same bounded byte count from a captured process's user virtual
address space. DDB freezes each captured root's lookup-only L2 address at
entry, walks L2/L3 descriptors without activating the root or changing a TLB,
and re-translates every byte so crossing a page boundary is explicit. Page
table addresses and resolved data pages must themselves lie in ordinary RAM;
bad descriptors stop with `page-table fault` rather than becoming an MMIO or
unmapped dereference. A PID absent from a truncated process snapshot is
reported as not captured, not nonexistent.

`xp` reads a physical address directly. It is independently classified as
managed ordinary RAM before the guarded load; the present identity mapping is
only the mechanism used to access that physical byte, not part of the command's
address semantics. Physical MMIO and addresses outside managed RAM are denied.
Malformed commands, address-range overflow, and byte counts outside 1 through
64 are rejected without attempting a load. The QEMU DDB lane exercises those
parser boundaries as well as a real guarded translation fault, then issues
further commands and `continue`; an accidental address must not consume the
debugging session that exposed the failure.

`events` renders each CPU's independent fixed-record diagnostic tail. It
reports valid, damaged/in-progress, and overwritten counts separately and
does not imply a total order between CPUs. Recording is disabled by default;
the current first producer records UART BREAK entry when explicitly enabled
by the debugger integration test. Process UART wake decisions use a second
event range and retain the input byte, current PID, selected waiter PID, and
outcome. This distinguishes no-current/no-waiter/ownership-loss from consumed
and retry-read outcomes without printing from the interrupt path.

`kernelcheck-ddb-qemu` asks QEMU to deliver a real chardev BREAK to the PL011,
drives all inspection commands over its UART socket, and verifies that boot
continues afterward. A second lane executes Takibi's reserved deliberate
`brk #0x544b`, enters through a compiler-generated Current-EL synchronous
`ExceptionFrame`, advances ELR past that instruction, and proves the same
resume behavior. Other Current-EL synchronous exceptions remain fatal.

The UART BREAK lane lands while a peer holds the console lock. That hold
begins only once PID 1 is back in its signal wait with no deadline (GitHub
issue #873): BusyBox init sleeps one second after each child it reaps, and a
BREAK at the end of that sleep found init Running on a third CPU, or taken by
an idle CPU that had not yet made it current, so the two-root and saved
user-frame checks failed. The wait is bounded at five seconds as a
fallback. On RPi5 init once never parked (GitHub issue #881): every busy
worker init respawned was told to exec a filesystem reader again, the
reader exited at once, and init reaped, slept and respawned it every
second. The kernel now hands each reader image to one worker lifetime, and
the RPi5 DDB driver requires DDB's `wait` to show PID 1 in its signal wait,
so a respawn loop fails the lane rather than hiding behind the fallback.
Waiting for that wait lets init respawn a busy
worker first, which may hold a third CPU, so the root check asks that every
root is a distinct process matching its record, and that none is PID 1,
rather than for a fixed count. A failed root check prints every CPU's root
and activity and PID 1's record.

The QEMU DDB capture renews its UART inactivity budget when bytes arrive, with a
total ceiling of three budgets. `KERNEL_QEMU_DDB_TIMEOUT` selects the inactivity
budget (180 seconds by default); network and snapshot helpers share the total
ceiling. Before an unfulfilled UART BREAK, the end of the remaining budget is
reserved for a bounded read-only postmortem. Postmortem output cannot renew
that diagnostic budget. Await timing records use the total capture ceiling,
and postmortem observations use their separate start and budget.

The RPi5 implementation uses the same PL011 DR.BE/BEIM
path. The normal RPi5 integration enables the test-only ring byte over SWD
after its ordinary workload together with the test-only guarded-fault command,
then sends an ordinary byte followed by timed CDC BREAK. It runs the guarded
fault command, verifies the recovered prompt with `events` and `bt`
inspections,
continues, and executes a shell command in the same boot. This verifies the
process-wake and platform-BREAK records, fault recovery with the debugger
environment intact, undamaged per-CPU reading, and resumed workload on the
physical board.

The RPi5 integration then performs a separate boot with an SWD hardware
breakpoint at the deliberate software-BRK checkpoint. After boot-time BSS
initialization, OpenOCD halts at the checkpoint, arms its test byte before the
condition is evaluated, and resumes into DDB. OpenOCD then halts the DDB stop,
and `takibi-kernel` reads the compiler-owned DWARF and RPi5 metadata before the
CPU is explicitly resumed. DDB must report the explicit assembly bridge, one
or more return PCs within the linker-owned compiler-generated text range, and
the terminal boot-assembly boundary. Its structured state must agree with the
GDB view, and `continue` must reach a shell marker in the same boot. This
focused path prevents the ordinary asynchronous UART BREAK's root-only or
user-boundary walk from being mistaken for hardware coverage of compiler frame
chaining or external state inspection.

When enabled for a boot test, the process layer records a fixed 16-entry,
allocation-free lifecycle ring: fork, exec prepare/commit, schedule, block,
wake, resume, exit, reap, and address-space activation. Each numeric record
contains a local sequence, CPU, process and peer identities, state, wait
reason, root, saved SP, and event-specific auxiliary value. Writers never
print; a record publishes its sequence last, so a fail-stop copy skips an
IRQ-interrupted in-progress record and presents committed entries oldest to
newest. `kernel_process_trace_report()` snapshots and prints that same tail on
demand without crashing; it is callable from a fixture or as
`call (void) kernel_process_trace_report()` in GDB. The live report and the
oops report use one row formatter, so their field order cannot drift. Ordinary
boots leave tracing and the report disabled. Both scheduler CPUs write their
own ring and a global atomic sequence preserves the cross-CPU order.

Archived physical UART captures can be checked without resetting a board:

```sh
python3 scripts/run_kernel_ddb_rpi5_driver.py --validate-log _build/kernel-hwtest-rpi5/ddb-uart.log
```

This runs the same final capture predicates as the live driver. It does not
reproduce IRQ timing or the live retry loop; the saved event order and record
contents are the evidence it checks. Since GitHub issue #957 an archive must
also hold the hung-core session after the resume; an older archive fails
that requirement.

### Init-managed HTTPd lifecycle

PID 1 is the pinned BusyBox `init` applet. It reads `/etc/inittab`, runs the
bounded self-test suite as its `sysinit` action (`/etc/init.sh`), waits for
it, then starts HTTPd and an interactive ash as separate `respawn` entries.
init stays PID 1 for the life of the kernel: there is no `exec` self-replace
and no wrapper shell. The UART driver publishes HTTP readiness from the
service's own `listen(2)` marker and shell readiness from ash's UART block;
neither one depends on the shell launching the other.

The QEMU network peer observes the same UART capture as the console driver.
Each readiness wait renews its no-progress deadline only when that capture
receives bytes; touching the file does not renew it. The process ceiling
still bounds a guest that prints without reaching the required marker, and
the wait leaves ten seconds to report its failure before the outer kill.
Readiness waits publish their finite deadline through the existing HTTP peer
guard so the UART watchdog does not interrupt a progressing wait. A silent
wait expires, allowing the normal DDB postmortem. Packet retry windows and
the deliberate HTTP idle interval retain their existing bounds.
The interactive PTY smoke driver likewise measures its 45-second silence
budget from the last received bytes, under `KERNEL_QEMU_CEILING` when that is
set (it is not by default). When the budget runs out it reads each core's tick
count through QMP without stopping the guest: a guest whose cores had fewer
ticks than 45 seconds' worth is given the rest, up to three budgets of silence;
one that had them, or a core that took none, is refused. The failure names the
step it waited for. The STARVED injection driver renews its existing
120-second UART budget under the runner's `GDB_BATCH_TIMEOUT` ceiling (600
seconds by default), leaving ten seconds to report. The STARVED verdict
still requires the injected tick excess and the later restart report.
The UART-wake GDB driver also renews its 120-second boot-readiness waits
on new UART bytes, under its existing 720-second batch ceiling with ten
seconds left for reporting. The scalar buffering success report arrives at
the end of initialization, so this wait covers the remaining boot fixtures.
Breakpoint steps and command-response waits keep their fixed deadlines.
Each boot phase writes `uart.log.await-<phase>.jsonl` with arrivals measured
against the remaining batch ceiling, including an explicit missing arrival.
The affinity dispatch, reap and rollover GDB drivers use the same boot-progress
rule under their existing 600-second batch ceiling. Rollover first holds core 0
inside each of its three one-second waits for core 1's bring-up while core 1
takes 120 ticks, and requires core 1 to be reported started and ticking.
The rollover and STARVED drivers start QEMU with `-S` and attach gdb while
the guest stands at its reset, so no part of the boot can pass before their
breakpoints and injected values are in place; they refuse a guest that has
already run (`scripts/gdb_from_reset.py`, #2752).
Dispatch and reap record
shell readiness against the remaining batch time; dispatch records its final
answer against the separate fixed response budget. Rollover and STARVED
record their required reports against the shared batch ceiling.
The churn finder records each finite readiness, prompt, DDB and
heartbeat/verdict wait in `churn-transcript.log.await-<sequence>.jsonl`.
Each observation uses that wait's existing deadline; deliberate settling
and post-failure capture intervals are excluded. These records also join
the aggregate await summary when the finder runs inside a lane. They do not
change the heartbeat verdict or make QEMU timing a hardware guarantee.

### What this verifies

`kernelcheck-qemu` boots the kernel once and projects that single UART
transcript through the common views plus the QEMU-specific views, comparing
each exactly against its `.expected` file -- the identical "one boot, many
independent contracts" pattern `kernelcheck-rpi5` uses (see "Expected-file
integration views" below), just without the SWD reset/load dance: QEMU's
TCP-backed serial chardev is read by the shared pyserial driver.
Forty-seven views currently pass; the lane prints the live count on every
run, which is the number to trust when this one has drifted. The target then
runs a separate ash smoke lane using the same pyserial driver and the shared
`kernel/tests/common/ash/ash.stdin` and `ash.expected` fixtures; the RPi5
runner drives those fixtures during its one boot as well. They cover:

- the full hardware-independent self-test bundle (FP/SIMD-across-IRQ, a
  real second-core PSCI bring-up, VM layout, user memory + root isolation,
  syscall subset, fd table, scheduler, growable pool, ASID pool);
- a real ext2 mount, read, write, symlink, and multi-block file read
  against a QEMU virtio-blk device backed by the same ext2 image passed to
  the harness;
- the pinned Alpine BusyBox static-PIE image, loaded and run for real
  (`cat`, `uname`, `od`, `execve`, a forked child) with real Linux syscalls;
- real ARP, ICMP echo, and a full TCP handshake/data-echo/close/reconnect
  sequence against a host-side Python peer (`scripts/kernel_net_test.py`)
  over a private `-netdev dgram` transport.
- the init-managed BusyBox HTTPd accept/serve loop, split requests,
  retransmission recovery, repeated requests, and exact HTML/PNG bodies and
  content types;
- the ext2-resident `init.sh` scenario, run as BusyBox init's `sysinit`
  action, including connected socket I/O,
  overlapping connections, partial writes, UART input, and process/VM
  lifecycle checks;
- resource-limit boundary probes (issue #295): each fixed-capacity pool
  (shared object pool, TCP connections, per-process fd table, the
  pending-TCP retransmit queue, and the two large reference-count
  ceilings) is driven to exactly its documented capacity, proving the
  returned variant/error and that a clean rollback/reuse follows --
  `RESOURCE_LIMITS.md` is the full inventory these probes cover.

### Differences from RPi5

QEMU is a design and regression-testing aid, not a hardware-fidelity
replacement -- RPi5 stays the real-hardware lane, and the differences below
are deliberate, not gaps to silently close:

- **No cache-coherency modeling.** QEMU (TCG, the only mode this project
  uses) does not model caches as physically separate from RAM, so a missing
  cache-maintenance operation is invisible here and can only be found on
  real hardware. A change to `kernel/arch/arm64/mm/mmu.tkb` or any DMA path
  passing under QEMU is not evidence it is cache-safe.
- **Boot model differs from RPi5's TF-A hand-off.** QEMU `virt` (with a
  plain `-cpu cortex-a76`, no firmware) starts the guest directly at EL1,
  not EL2, so `kernel/arch/arm64/boot/entry_qemu.S` skips the EL2-drop
  sequence `entry.S` needs for RPi5's real TF-A hand-off. Its PSCI conduit
  is HVC, not RPi5's real-firmware SMC, and its per-core MPIDR numbering
  puts the core index in Aff0, not RPi5/BCM2712's Aff1.
  Both platforms decode the mandatory PSCI `method` from the boot DTB and
  route CPU_ON through the selected compiler intrinsic; the QEMU contract
  requires `hvc`, while the RPi5 contract requires `smc`, and either platform
  halts before SMP bring-up if the enabled node is missing or disagrees.
- **Storage uses virtio-blk, not RPi5's USB Mass Storage path.** The harness
  attaches `kernel/build/user/ext2.img` as a modern (Version 2) virtio-mmio block device,
  and the kernel mounts it through `kernel/drivers/block/virtio_blk.tkb`.
  There is no RP1, PCIe, or xHCI/USB Mass Storage under QEMU, so the real USB
  provisioning and hardware-specific storage checks remain RPi5-only.
  Each request carries one whole 1 KiB block and is waited for synchronously
  by polling, bounded at 20 s of counter time (a dead-device backstop sized to host
  stalls under load, #1642); the boot prints
  `virtio-blk wait: completions= total_ticks= max_ticks= timeouts=` after
  `block io:`, the sum being what a loaded host turns into minutes of UART
  silence; a timed-out request is counted as a read or write but not as a
  completion, and the dmesg check names it (issue #1435). The USB mass-storage and network transmit paths
  follow it on both platforms, `usb-msc wait: commands= timeouts=` and
  `net tx wait: submissions= timeouts=`, and on the board the dmesg check
  names a nonzero timeout count (issue #1440).
- **RAM discovery uses the boot DTB on both platforms.** RPi5 firmware passes
  its resolved FDT to the resident SD stub, which preserves it across SWD
  injection. QEMU's direct-kernel loader generates an FDT from the selected
  machine and `-m` value and passes its physical address in `x0`. Both
  platforms read the `/memory` node through the bounded common reader in
  `kernel/boot/fdt.tkb`. Its memory view validates the header memory
  reservation map and subtracts those entries together with every enabled
  `/reserved-memory` child `reg` tuple, including overlapping entries,
  without a fixed region-count ceiling. The resulting view is ordered by
  physical address and merges overlapping or adjacent memory tuples before
  subtracting reservations. An invalid DTB or missing usable memory node is
  a fatal boot-contract violation, not a reason to switch data sources.
  A small bootstrap allocator first supplies the page tables required to
  enable the MMU. The runtime allocator then sizes its `PageMeta` storage
  from every page in the normalized view and places that metadata in
  discovered RAM before any workload allocation. Logical page indices map
  through runtime extent descriptors, so a hole between DTB regions is not
  mistaken for allocatable RAM. The linker-owned image and stacks lie below
  `usable_ram_start`; firmware reservations, allocator metadata, and any page
  overlapping the live DTB are excluded from allocation. The current metadata
  layout requires the high end of one normalized extent to hold all
  `PageMeta` and `PageExtent` records without overlapping the live DTB or a
  bootstrap table; failure to place it is fatal.
  When debugging that path with `kernel-debug.elf`, source
  `scripts/kernel_page_allocator.gdb` and run `takibi-pages`. The read-only
  command prints the runtime metadata and extent addresses and checks their
  alignment, indexing, range, and total-page invariants without walking a
  possibly damaged free list.
- **The MMU device/RAM layout is inverted from RPi5's.** RPi5's real RAM
  starts at physical address 0; QEMU `virt`'s starts at `0x40000000`, with
  device MMIO below it -- roughly the opposite of RPi5's layout. See
  `kernel/platform/qemu/mmu_layout.tkb`'s own header for the resulting L1
  block-index choices, including why `USER_TEXT_VA` differs from RPi5's.
- **The RP1 GEM Ethernet and USB Mass Storage drivers are not exercised.**
  QEMU verifies equivalent network and storage behavior through virtio-net
  and virtio-blk, while the RPi5 lane remains authoritative for those
  hardware-specific drivers and their interrupt/DMA behavior.

## Expected-file integration views

The hardware runners capture UART once and project that transcript through the
union of `kernel/tests/common/views/*.filter` and the target's
`kernel/tests/<platform>/views/*.filter`. A platform view overrides a common
view with the same name. Each projection is compared exactly with the
same-named `.expected` file, using the platform file when present and otherwise
the common file. A subsystem can therefore gain a focused contract without
adding another expensive reset and SWD load.

Each platform's boot expectation retains the hand-written machine inventory
in `kernel/tests/<platform>/views/boot.expected`. Its `<allocator_pages>` field
is rendered from the loaded ELF's `usable_ram_start` and the platform's managed
RAM end, then compared exactly against UART. Ordinary and debug builds use the
same template; image growth requires no debug-only view. The rendered file
is saved as `expected-views/boot.expected` in each lane's artifact directory.
`kernel/tests/check_fdt_multibank_qemu.py` renders its three memory lines the
same way, from the RAM layout of each boot.

Stable operator-visible kernel status uses `kernel_boot_log`. Temporary debug
UART messages are not accepted as expected-file evidence and are removed after
bring-up. Host-side progress output is separate from kernel UART output.

## Kernel text log and multicore publication boundary

`kernel_boot_log()` writes its unchanged text to UART and retains the same
logical line in a fixed ring of 256 slots of 160 bytes (GitHub issue #613,
`docs/LOG_RING_DESIGN.md` option B). Each record carries the architectural
monotonic-counter time of its first byte; BusyBox `dmesg` retrieves a bounded
snapshot through Linux `syslog(2)`. The printed form is
`[ssssss.uuuuuu] text`. A line longer than a slot spans up to four
consecutive slots, reserved together; a line longer than that is split into
continuation records, printed as one line, never truncated. A line is
retained when it ends, so a partial line is never visible. Overwritten
oldest records, records in flight or overwritten while a snapshot copied
them, and records a writer gave up are each reported explicitly. The ring
and its 64-KiB formatting snapshot are static storage: logging does not
allocate.

The ring is lockless and multi-writer by protocol: one compare-swap on the
head reserves a record's sequences, a compare-swap per slot claims it from
its finished previous occupant (a stalled one is never waited for: the
reservation is refused and counted), and a release compare-swap commits it.
The writer holds a linear `LogReservation` token from reservation to commit
or discard, so writing a committed record or abandoning a reserved one does
not compile. Readers on any CPU take no lock: they acquire-load a slot's
state word, copy, and re-check it (`kernel/models/LogRing.tla`; the AArch64
orderings are the herd7 tests under `kernel/models/litmus/`, tied to the
emitted instructions). DDB's `log` command reads the same slots raw under
the world stop and shows a slot a stopped writer holds as in flight.

Every CPU's ordinary context writes the ring directly (#613 slice 5): a
`kernel_boot_log()` line is staged in that CPU's static line buffer across
its fragments, reserved and committed at its newline through the same token,
attributed to the writing CPU and the tick of its first byte, and then
written to the UART whole under one console-lock hold, starting on a fresh
wire line. One CPU's lines keep their order on both the ring and the wire;
lines of different CPUs are in reservation order in the ring and in
console-lock order on the wire, which may differ. The end of a boot prints
`kernel log: records=N discarded=D [last_discarded_seq=S] commit_lost=C`,
and the boot's log storm (`kernel/kernel/log_storm_evidence.tkb`) has every
online CPU write the ring at once and accounts for each sequence of each
round. A partial line is in neither the ring nor the UART until its newline;
DDB's `log` and `takibi-console` show it per CPU. Interrupt-context
diagnostics continue to use the fixed-width diagnostic event ring; crash and
DDB output continue to use their direct polled UART path. A single global
spinlock around UART plus the ring is not the intended extension: a stalled
polled console must not become the serialization mechanism for retaining
diagnostics from another core.

## Current limits

The passing HTTPd test is a concrete Linux compatibility milestone, not a
claim of general Linux compatibility. `SYSCALLS.md` is the per-syscall
authority, `TEST_MACHINERY.md` inventories the remaining kernel-side test
hooks and their reasons, and `RESOURCE_LIMITS.md` is the per-resource-pool
authority (every resource pool -- process slots, descriptors, shared objects,
connections, pages, and more -- with its exhaustion behavior and its boundary
test where it still has a boundary), `RUNTIME_STATE.md` is the per-global-
state-ownership authority (every retained runtime `let mut` global, grouped by
owner and why it stays global instead of moving behind a per-slot record),
`MEMORY_MAP.md` is the where-is-this-address authority (both platforms'
physical and virtual layouts, with the rows a build check verifies marked
apart from the ones nobody verifies), and the
common/platform view `.expected` files are the actual contracts; the
list below is orientation for a reader deciding whether a workload will
run, not a specification.

- **Execution model: up to four scheduler cores, and a kernel that does not
  preempt in EL1.** A process may run on every online core unless
  `sched_setaffinity` restricts it (`SYSCALLS.md`). A timer interrupt taken
  inside a syscall only *requests* a reschedule, so the switch
  happens on the way out and a syscall handler always runs to completion
  (Linux's `CONFIG_PREEMPT_NONE`). An interrupt handler may take a lock whose
  holders mask interrupts; the effect system rejects one that reaches a lock
  taken with interrupts open, or that may block, allocate or log
  (`../EFFECTS.md`). The core count and the preemption setting are constants in
  `kernel/lib/execution_model.tkb`; mutable-state coverage checks require each
  remaining single-context assumption to be explicit, so changing
  either one fails the build at every site that depends on it rather than
  becoming a race. See GitHub issue #453.
- **Filesystem.** Ext2 with any number of block groups (#536), nested path
  lookup, file creation and removal in any directory, allocation bitmaps, and
  symlinks and hard links. The mount checks the whole group descriptor table: each
  group's bitmaps and inode table must lie inside the group. An inode or a
  block is reached through the descriptor of the group that owns it, read
  through the block cache each time. A new block or inode is the first free
  one of the first group that has one, where Linux spreads files over the
  groups.
  Regular-file reads cover twelve direct blocks plus single- and
  double-indirect blocks; the maximum is derived from the 1-KiB block
  geometry rather than a file-size literal. Kernel ext2 replacement and
  truncation cover direct and single-indirect blocks; each regular-file
  `write(2)` call accepts at most one block, advancing its file offset. A
  write overwrites the bytes it covers, at offset zero too, and extends the
  file only past EOF (#1019); only `O_TRUNC` shrinks it. A block-device
  read or write that fails part-way through such a mutation ends in one of
  three states, and `write(2)` answers each differently: the file is
  unchanged and the bitmaps and counters are back where they were (`EINVAL`),
  the file is the new one and the old space has been given back (success), or
  the repair itself could not complete (`EROFS`). In the last case the mount
  is fenced: every further ext2 write is refused until `ext2_recover` clears
  the blocks the failed operation had staged or was releasing and rewrites the
  free counts from the bitmaps. `O_TRUNC`, the last unlink of a file,
  rename over a regular file and `rmdir` are all or nothing under a rejected
  write (#1088): they log every range they rewrite and free their blocks last,
  in one block-bitmap write for each group they lie in; a failure before the
  first of these writes puts the log back and
  the call answers `EIO` with the disk as it was, and a rollback that itself
  fails fences the mount, which `ext2_recover` finishes before it recounts.
  When a later group's bitmap write is rejected, the operation has happened,
  the mount is fenced, and `ext2_recover` frees the blocks left over (#536).
  Create (`O_CREAT`), `mkdir` and rename to a new name are all or nothing
  the same way (#1120): the inode record, its bit, the directory entry, a
  grown directory's inode and pointer block and the parent's link are
  logged, a block they claim is written while its bit is still clear, and
  the bits of those blocks are set last, in one block-bitmap write; bits in
  another group than the last block's go through the log just before it.
  Allocation exhaustion with successful rollback
  instead returns `ENOSPC` and logs the ext2 block pool. The old allocation
  stays live until publication, so peak space includes both versions.
  Bitmaps are the truth and the counters are derived from them. A rejected write is assumed to leave its block as it
  was; a torn sector or power loss is not covered. The boot fixture moves one
  failed access across every device write and read of a two-block
  replacement, and across the pointer-block, inode and release writes of a
  thirteen-block one, and reads each verdict back through a fresh mount
  (`block_fault_arm` in `kernel/drivers/block/memory.tkb` is the injector;
  nothing else may arm it). A directory grows a block at a time when none of its blocks has room,
  through its twelve direct blocks and then its singly-indirect block, 268
  blocks in all, past which it is `ENOSPC` where Linux would go on into the
  doubly-indirect block (#968); removing the first entry of a block leaves a dead record
  there, as Linux's ext2 does, and a
  later add reuses it. A directory can be made in any directory, with `.`,
  `..`, the parent's link count and the group's used-directories count, and
  removed, however many blocks it grew to, once it holds only `.` and `..`; a non-empty one is refused and its
  owner handed back. `..` in a path resolves through each directory's own
  `..` entry. Userspace reaches it through `mkdirat` and `unlinkat`, which
  is BusyBox `mkdir`, `rmdir` and `rm`; `unlinkat` releases the blocks
  of a file or a symlink with its last name. `symlinkat` and `linkat` (#2628)
  make the two kinds of link; a target of 60 bytes or more is in a block of
  its own, as Linux's ext2 keeps it. Extended attributes (#2657) are in one
  block a file, in Linux's format (`kernel/fs/ext2/attributes.tkb`); the first
  one sets the superblock's `ext_attr` feature, the one feature a mount accepts.
  Path lookup follows symlinks in middle and final components, absolute
  or relative, up to Linux's 40 links; a loop is `ELOOP`, a dangling link
  `ENOENT`, and `O_NOFOLLOW`/`AT_SYMLINK_NOFOLLOW`/`readlinkat` act on the
  link itself.
  Every QEMU runner that gives the guest a writable disk runs
  `scripts/ext2_postcheck.py` over it once QEMU has stopped (#1033): the
  host's `e2fsck -fn`, the superblock and group-descriptor free counts
  against the bitmaps (the kernel keeps no cached copy, so those on-disk
  counters are its own accounting), any `ext2 blocks capacity=` line against
  the superblock, and the known divergences in
  `scripts/ext2_known_divergences.tsv`, each a fact that must not yet hold
  (none is open; in the comparing lane `/etc/init.sh` grows `/grow` to a
  thirteenth block, asserted named through the indirect block, #968).
  qemu-main also
  checks that the fixture's grown `/etc` and the directories the shell made
  through `mkdirat`, `/etc/moved` and `/kept`, are on it.
  Block reads go through a write-through, least-recently-used cache of
  sixteen 1 KiB blocks per core (`kernel/drivers/block/block_cache.tkb`),
  which is what keeps ext2's per-chunk metadata re-reads from reaching the
  device. A write on either core retires the other's copies. Behind it, one
  16 MiB store of whole blocks for all cores (`kernel/drivers/block/block_store.tkb`,
  8-way, least recently used, on arm64 only) keeps what a device access moved,
  so a second exec of a program reads it from memory. It is a stopgap until the
  page cache (#2369).
- **Sessions.** `setsid` creates a session whose ID is the caller's PID;
  `getsid` reads the caller's or another existing process's session. Fork
  inherits it and exec preserves it. A session has one process group with
  the same ID, and a group leader cannot call `setsid` again (`EPERM`).
  PID 1 starts in session/group 0, so BusyBox init can create session 1.
  procfs reports these IDs in `/proc/PID/stat`. There is no `setpgid`,
  controlling terminal, or foreground/background job control.
- **Processes.** A pooled `ProcessRecord` scheduler table with no
  process-count ceiling, with lazily backed kernel stacks and directly owned
  address-space page tables. Every online core runs ordinary processes once
  it has proved autonomous EL1 entry and shared-MMU visibility.
  `execve` resolves `argv[0]` as an ext2 path, validates a bounded ELF
  metadata window, and streams each PT_LOAD page from the file. Static
  BusyBox applets such as `/bin/echo` are hard links to its ELF, so their
  argv[0]-driven multi-call dispatch works without a separate registry; an
  `argv[0]` naming no ext2 file falls back to that same static image, which
  is what makes a bare applet name work after ash's own `PATH` search. The
  pathname is a separate question and is answered before that fallback is
  reached: an absent one is `ENOENT`, not a fallback. `wait4` blocks
  the caller until its live child exits (by specific pid or `-1`/
  `WAIT_ANY`), delivering the real reaped pid and exit status, tracked
  per-slot so any live process (not just the tree root) can wait for its
  own child. A process may have as many children as the page allocator
  allows (issue #437), each keeping its own exit status: an exited child
  stays as a zombie until `wait4` collects it, and `wait4(pid)` selects
  among siblings. `wait4(-1)` takes the newest zombie rather than the
  earliest, matching Linux's "some terminated child" rather than promising
  an order. The two process-GROUP selectors Linux also accepts here,
  `pid == 0` and `pid < -1`, are `EINVAL` rather than wrong answers,
  because process-group wait selection is not implemented. A parent that never waits keeps its zombies until its own exit
  drains them, which is also Linux's behaviour.
  Scheduling is first come, first served: a CPU that switches or idles takes
  the process that has been Ready longest of those whose affinity mask names
  it, and a process that used up its quantum goes behind every waiting one.
  Relatives do not matter, so a process whose parent has ended takes its turn
  like any other. A tick does no work for a process that waits, apart from a
  look at each deadline once in 64 ticks and at every tick for a wait that
  each tick ends (`ppoll`, a socket's retry). Each switch re-arms
  the scheduler tick, so the incoming process starts a whole quantum rather
  than inheriting the remainder of the outgoing one's -- without that, a
  switch taken at syscall return (because the tick landed inside a syscall)
  systematically shortchanged whichever process follows a syscall-heavy one, measured at 2.3x between two identical CPU-bound
  processes. UART `read(2)`
  blocks and wakes on received input, sufficient for the foreground
  interactive BusyBox ash REPL; there is no controlling-TTY job control. A
  process waiting for UART input yields whenever anything else is runnable,
  and the arriving byte is delivered to the waiter wherever it sits in the
  process tree, including a sibling's; only when nothing else can run does
  the kernel wait for the byte in place. An exiting process hands the CPU
  to its parent when the parent is waiting for it, and to whoever the
  scheduler picks otherwise -- which is what a background job needs, since
  its parent is off at its own prompt. An exit that would leave nothing at
  all runnable waits for an interrupt and asks again instead of proceeding.
- **Signals.** Signal masks and pending SIGCHLD state are per-process.
  The maintained `rt_sigaction` subset records `SIGCHLD=SIG_IGN`, inherits it
  across clone, and discards exited children after leaving their kernel stack;
  BusyBox HTTPd uses that Linux rule for its per-connection workers.
  A child exit queues SIGCHLD for a parent that blocked it, wakes a parent in
  `rt_sigtimedwait`, and lets BusyBox `init` reap and respawn the child without
  spinning. With a null `siginfo` pointer, `rt_sigtimedwait` supports a
  null timeout for an indefinite wait, a zero timeout for polling, and a
  finite timeout at scheduler-tick resolution. It returns `EINVAL` when
  `siginfo` is non-null. `kill(pid, 0)` performs an existence check, and `kill`
  sends any standard signal 1-31 except the job-control ones (`SIGCONT`,
  `SIGSTOP`, `SIGTTIN`, `SIGTTOU`). Every standard signal keeps its own
  `rt_sigaction` action: an ignored one is discarded, one with no handler
  and a terminating default ends the process by that signal (Linux WTERMSIG status), and a
  handler is entered at a return to EL0 through a Linux arm64 signal frame
  and left through `rt_sigreturn`. `rt_sigsuspend` waits for any caught
  signal, which is what ash's `wait` builtin and `trap` need. Both a
  handler and a terminating signal reach a process computing without
  syscalls at the return from its next timer interrupt
  (`kernel/SYSCALLS.md`).
- **Memory.** `mmap` maps anonymous memory, and a file only privately, as a
  copy made at `mmap` (#2371): there is no page cache (#1406) and no shared
  file mapping. `mprotect` performs exactly one
  permission transition (`RW+XN` <-> `R+XN` on data, heap, and stack) and
  returns a real error for anything else. `munmap` is unsupported by
  design: the process arena is reclaimed as a unit.
- **Scatter/gather I/O.** `readv` and `writev` share the scalar fd operations,
  including TCP aliases and files. Empty segments
  are skipped and a short segment ends the call. An error or wait after a
  completed prefix returns that prefix, so a retry cannot replay its bytes.
  The scalar transfer limits also apply to each segment.
- **`ppoll`.** Sleeps until a descriptor of the set changes, its timeout is
  over or a signal comes. The terminal wakes it for input and for room to
  write. A call registers on at most eight wait queues; what it has no room
  for, a timerfd and a pidfd are looked at on every tick
  (`kernel/SYSCALLS.md`, 73).
- **A number in a boot log is a number, on both platforms.** It was not:
  `uart_put_udec` was a copy per platform and the copies had drifted, so on
  RPi5 every value of six digits or more printed as its low five --
  54000000 as `0`, 843750 as `43750`. There is one implementation now
  (`kernel/printk/number.tkb`, which also holds the hex digits after the same
  sweep found that pair duplicated), it covers the whole `usize` range, and
  `linux_user/number` fails if it stops doing so. Any RPi5 boot-log number
  above 99999 recorded before this is truncated, whatever it says.

- **Network receive and accept wait outside the kernel.** Each `read(2)` or
  `accept(2)` entry takes one bounded receive step and returns the physical RX
  capability before blocking on `NetRx`. The timer wakes the process to retry
  the same syscall. This lets a worker on another CPU read or write while the
  HTTPd parent waits in `accept`, even when no process is Ready on the
  parent's CPU. A blocking `accept` does not answer `EAGAIN` merely because
  its handshake is incomplete; the EL0 fixture calls it once and checks the
  descriptor it gets back. Connected `write(2)` also blocks and retries when
  another connection temporarily holds the RX capability.
- Unrecognized Linux calls return `-ENOSYS`.

Filesystem, TCP, process, and VM features continue to be added only when an
executable workload requires them.

Planned and in-progress work is tracked on the
[GitHub milestones](https://github.com/takibi-lang/takibi/milestones) and
the [project board](https://github.com/orgs/takibi-lang/projects/2).
[`../HISTORY.md`](../HISTORY.md) carries the per-milestone engineering record.

## Future kernel targets

RPi5 and QEMU/AArch64 (see "QEMU/AArch64 integration" above) are both
implemented today. The next port is 32-bit RISC-V (RV32IMA, Sv32). Its
architecture code is under `arch/riscv/`; `make riscv32-kernel-qemu` boots a
test harness that takes traps, timer interrupts and inter-hart interrupts,
turns Sv32 on and enters a small user program. `make riscv32-core-qemu` boots
the kernel itself on one hart, the production boot (`init/production.tkb`)
included: it mounts an ext2 image that the kernel image carries, starts PID 1
from it, and runs processes under the same scheduler, tick and system calls as
arm64. There is no BusyBox for riscv32, no storage or network device, and no
second hart yet.

The AMD64 port has a boot image only. `make amd64-boot-image` builds
`kernel/build/amd64/takibi.efi` from `arch/amd64/`, and `make amd64-boot-qemu`
starts it from UEFI under OVMF: it loads its GDT, TSS and IDT, reports the
UEFI memory map, the command line and what the static ACPI tables say about
CPUs, interrupt controllers, PCI windows, power registers and the HPET, loads
its page tables, which hold a direct map of RAM in which the image's text and
read-only data are read-only, publishes their top table and runs the rest of
the boot under a process root built from it, lists the PCI functions and their BARs through the ECAM
windows and sets one masked MSI-X entry in each virtio function, measures its
TSC and local APIC timer against the PIT, counts one second of timer ticks,
writes to a guard page and reports that fault on COM1. The same target boots a
second guest with a planted stack overflow, which must be reported as a double
fault, and a third that QEMU gives four CPUs, a command line and more PCI
devices; the PCI report is compared with QEMU's own `query-pci`. In the tables
that it reads back, no writable page may reach a frame of the image's text or
read-only data. It also builds and boots one image for each plant of
`scripts/amd64_boot_plants.py`: a source edit of the event wait or of its check,
which the case it names must report, or a direct map with nothing sealed, whose
tables must be refused. There is no scheduler tick, page allocator, user mode,
second CPU or PCI driver yet, and no interrupt of a device has been delivered.

The operations that change the page tables of a user process and the process
stack window (`arch/amd64/mm/mmu.tkb` and `mm/stack_slot.tkb` over the typed
layer of `mm/table.tkb`) are in no kernel yet: the boot image's process root
has an empty user window and no program. `make amd64-entry-qemu` loads one
such root, changes its leaves, maps a stack page and runs a program in ring 3
in its user window; no aggregate runs it.

The clock is the TSC where the CPU states an invariant one, and the count of
timer ticks (1/64 s) where it does not; a CPU without one is not refused,
as Linux does not refuse it. QEMU's TCG states none, so only the tick clock
has run. Under TCG the guest's PIT and APIC timer follow the host's clock and
its TSC is the host's, so the lane's agreement judges the kernel's programming
and arithmetic, not a machine's clocks.

## Additional dependencies

Beyond the compiler dependencies listed in the top-level README, kernel
workflows use:

```text
llvm-mc-20 and ld.lld-20
openocd and gdb-multiarch
curl
e2fsprogs and e2tools
Python 3 and host raw-socket access
```

The repository devcontainer contains the maintained environment. Detailed
design decisions and hardware debugging history are retained in
[`../HISTORY.md`](../HISTORY.md); this README describes the current supported
workflow rather than replaying every intermediate milestone.

## Userspace system stop

From interactive ash, run `/bin/busybox halt -f`,
`/bin/busybox poweroff -f`, or `/bin/busybox reboot -f`. These call
`reboot(2)` directly. The signal-driven PID 1 shutdown sequence is not
implemented. Each successful request stops every online peer through the
world-stop controller, then parks core 0 with interrupts masked. The final
UART line is `system stop: halt (all cores parked)`,
`system stop: poweroff (all cores parked)`, or
`system stop: restart (all cores parked)`. On both QEMU and RPi5, restart
parks rather than re-entering boot, and poweroff does not remove physical
power. The host runner ends its capture on the marker.

The order is Linux's (#980): the console drain, which takes locks, runs
first; then the debug stop (`world_stop_debug_begin`), which escalates to
the pseudo-NMI, so a peer spinning with IRQs masked is stopped too; then
only lock-free work, checked by the compiler (`debug_stopped`). Before the
marker the kernel prints `system stop: mask=0x... masked-spin=none|cpuN`:
the cores held and the core the hung-core lane made spin. A stop that is
still partial after the escalation is released and returns `EAGAIN`,
without printing a success marker.

The normal QEMU integration suite tests all three commands in separate
interactive boots, after HTTP and DDB resume checks. The restart boot runs
`/lib/hang-core` instead of BusyBox: it makes CPU 2 spin with IRQs masked
and reboots from CPU 1, and the run requires the stop to hold CPU 2 while
it spins. The RPi5 suite tests
poweroff on its existing integration boot after DDB resumes. The common
EL0 payload checks invalid magic, unsupported commands, all four magic2
values, CAD no-ops, and the 32-bit argument boundary without stopping.

## Nested script execution

`execve` follows up to five shebang interpreters before committing the new
image. Each level prepends its interpreter, optional single argument, and
script name, replacing the preceding interpreter name. The deepest
interpreter therefore precedes all script names and the caller's arguments
from argv[1]. A sixth script or a cycle returns `ELOOP`. A missing,
unexecutable, or non-image interpreter returns `ENOENT`, `EACCES`, or
`ENOEXEC` before image replacement. The strings of these levels must fit 512
bytes, and all of argv and envp 128 KiB, with NUL terminators and eight bytes
per pointer; overflow returns `E2BIG`.

The normal integration boot checks a five-level chain, alone and with seven
arguments. A syscall probe runs on core 0 and a peer, checks refused chains
and the 128 KiB limit, checks that a program at a fixed address of the user
window runs where it was linked (#2495), and that one linked at a Linux
linker's usual address and one with a PT_LOAD span over 256 MiB are each
`ENOEXEC` (#1040), then, through `sh -c`,
runs a generated static PIE whose PT_LOAD span is 3 MiB, past the 2 MiB
bound before #1041, and execs echo to prove its child lifecycle survived.

The UART terminal implements the Linux termios subset BusyBox init needs,
including canonical input, echo, line editing, software flow control and
input-generated signals. See [TERMINAL.md](TERMINAL.md) for accepted
attributes, limits and the shared CPU 0/1 UART verification scenario.

### Aggregate await margin observations

`make allcheck` and `make cicheck` print an await-margin summary after the
lane durations. Instrumented oops and QEMU DDB drivers contribute independent
capture records under `_build/await-timing/`, which is cleared for each
aggregate. The summary names the lane, original budget phase, latest arrival
relative to its timeout, waits using more than half the budget, and waits
that never arrived. Per-lane UART artifacts retain the detailed observations.
The RPi5 UART DDB driver also contributes its wake acknowledgement, first
debugger prompt, continue response and resumed-shell response against the
existing session budget. It saves these under `<ddb-log>.await-timing.jsonl`,
including unfinished waits on error paths. Archived-capture validation does
not produce live timing observations.
The common UART driver records its connection against the fixed connection
budget in `<uart-log>.connection-await.jsonl` and its stop-marker arrival
against the capture ceiling in `<uart-log>.await-timing.jsonl`. The capture
record names the separate inactivity limit; elapsed boot time is not divided
by that progress-renewed limit. Ash-only captures observe the shell-exit
marker instead. Missing markers remain explicit even when DDB supplies the
failure diagnosis.
The interactive QEMU PTY driver records shell readiness, command response and
all-core parking against its startup ceiling in `await-<command>.jsonl` under
the shell smoke artifact directory. `await-<command>-exit.jsonl` records child
exit against the separate Ctrl-] cleanup budget. A startup failure removes a
previous exit observation rather than attributing it to the current run.
Other console drivers do not yet contribute; zero observations do not establish
that their margins are sufficient. These observations do not alter deadlines
or functional verdicts.

## Pool space observations

The shared boot driver samples all nine production object pools at `boot`
(after the permanent root-0 FD/image records exist, before common probes) and
`bounded_end` (after bounded user fixtures and zombie collection, before the
persistent demo shell). Each sample holds only its pool allocation guard and
releases it before printing. These are separate-pool observations, not an
atomic global snapshot, a peak measurement, or caller payload-byte usage.
Root-0 records outside the pools, physical pages, and fixture-only pools are
excluded. Pool allocation policy and placement are unchanged.

The common `pool_space` view requires both phases and validates all numeric
rows. The runner writes `pool-space.tsv` beside its UART capture; every chunk
byte is accounted for as occupied/free object storage, slot metadata, reserved
headers, alignment padding, or unused tail. `total` adds the static pool body.
The intrusive header column includes its entire 128-byte reservation, not just
the 72-byte header fields. The built-in pool state word is eight bytes and
packs state, pin count, and generation; it is not eight bytes of generation
alone. The parser describes the current AArch64 allocator layouts explicitly
and refuses a changed layout until its accounting is reviewed.

Recompute from a captured bounded boot:

```bash
python3 scripts/measure_kernel_pool_space.py _build/kernel-hwtest-qemu/uart.log
python3 scripts/measure_kernel_pool_space.py _build/kernel-hwtest-rpi5/uart.log
```

The native region fixture separately exercises empty, grown, shrunken, Out,
Dying, and retained-free samples. Linux SLUB and FreeBSD UMA measurements must
use a declared matching workload and accounting boundary before their totals
can be compared with these observations.

### Boot-probe rendezvous budgets

Contention and occupancy boot probes use `kernel/lib/peer_tick_window.tkb`
for peer arrival, completion and exit. The CPU 0/1 participants do not migrate;
each window captures the other participant's timer count. Budgets preserve the
old nominal intervals at 64 Hz (16, 32, 64 or 128 peer ticks). Host time in
which the peer takes no interrupts cannot consume that tick budget. A separate
ten-second wall-clock backstop bounds a peer with masked interrupts or no
progress; it is recovery policy, not a liveness proof.

`PeerTickPolicy` names the four budgets. `PeerTickWindow[p]` carries the
peer index and private peer/wall snapshots; polling borrows it, and
`peer_tick_window_end` consumes it on both success and timeout. Its linear
kind also rejects a declaration without an initializer. Wall-clock hold
budgets and peer-tick budgets are different types.

The world-stop probe consumes `WorldStopped` through
`world_stop_release_for_tick`, which samples the acknowledged peer before
release and returns a linear `WorldResumeTick[stop, peer]`. It polls this
ticket and cancels the local observation obligation when the wait ends.
An older scalar measurement cannot be passed as a ticket. Cancellation does
not prove progress: correct peer selection, stop acknowledgement and baseline
sampling remain trusted implementation obligations. The frozen-observation
negative control checks that using the pre-stop baseline is refused.

Intentional IRQ-masked collision holds, ext2 reader lingers, the stopped-peer
hold, and the scheduler's whole-phase collision retry budget retain their
stated wall-clock duration. The source gate checks direct counter waits in
probe bodies and the shared helper's tick bound; it does not prove arbitrary
callee behavior or protocol ordering.

`make kernelcheck-probe-ticks-qemu` delays secondary entries for 750 ms with
IRQs masked and requires all ordinary views to pass. The console and ext2
mutation entries hold every core above CPU 1 for another 750 ms, so CPU 1
waits for core 0 while core 0 still waits for the later peers. Restoring the old
wall-clock predicate must make that same run fail with an entry diagnosis.
A separate overlay suppresses secondary probe entries while leaving real
timer interrupts enabled; seventeen public probes must refuse the missing
participant (including the existing world-stop non-ACK control), retaining their existing entry diagnoses. These controls are
forced schedules, not physical cache-coherence or natural host-load evidence.

The isolated DMA branch fixture runs with `make kernelcheck-dma-qemu` and is
also part of the QEMU aggregate. Its dedicated one-core kernel keeps IRQs
masked, starts no peers, and substitutes device-side virtio-blk MMIO and
completion responses. It calls the maintained driver, checks receive,
request-header and write-data authority after completed error and both reset
outcomes, successfully reuses a confirmed-reset queue, and refuses another
submission after failed reset. Production boot sources contain no test hook.
This is branch evidence against simulated device observations, not evidence
for physical cache coherence or the real device's reset guarantee.

The build-only aggregate links this fixture too. On-demand negative controls
are `kernel/build/qemu/kernel-dma-fixture-{error,reset,failed,disabled}.elf`;
run each through `python3 scripts/run_kernel_dma_qemutest.py ELF`. They must
exit nonzero and report, respectively, `request authority`, `data authority`,
`receive authority`, and `disabled driver reused`. Each changes an actual
maintained branch in the generated overlay. Captures go to
`$TAKIBI_LANE_ARTIFACT_ROOT/dma-qemu/uart.log` (default `_build/dma-qemu/`).

The on-demand physical GEM branch fixture runs with
`make kernelcheck-gem-tx-rpi5`. Four isolated images exercise both ready-frame
and RX-reply entry points with confirmed and unconfirmed halt observations.
A fifth, `window-closed`, tests the PCIe inbound window that confines RP1's DMA
to its arena. It reads back all ten inbound BAR slots and requires every one
but MSI's and the arena's disabled. It moves the window and requires no frame
and no USED, the read direction. It then restores the window and receives real
frames twice through one descriptor: into a buffer inside the arena, which must
hold a frame, and into a sentinel outside it, which must stay intact while the
MAC's frame counter rises, the write direction. Only those bytes decide that
stage: GEM sets the descriptor's ownership bit for the dropped write, and RSR
and ISR report no error. xHCI shares the window and gets the same test:
READ(10) of one sector into a buffer inside the arena must change it, into a
sentinel outside must leave it intact although the data and status stages report
success, and with the window moved even the command block must complete nothing.
The overlay hides real USED and, for the unconfirmed cases, real TGO
observations; it preserves the maintained ownership exchanges, wait bound
and halt body. It never fabricates completion or quiescence. The runner
checks exactly seven physical Ethernet transfers (six in `window-closed`) with
matching payloads,
then checks retained Cpu or Device authority and refusal of later sends.
UART, Ethernet bodies, ELF digests and verdicts are kept under
`$TAKIBI_LANE_ARTIFACT_ROOT/gem-tx-rpi5/` (default `_build/gem-tx-rpi5/`).
These controls exercise the actual MAC stop and failure branches on hardware;
hiding an observation is not a naturally hung MAC or proof of its quiescence
contract. Ordinary checksum-verified bulk transfers can be measured with
`KERNEL_RPI5_SHELL_BULK_TCP=1 make kernelcheck-shell-rpi5`.
`make kernelcheck-gem-tx-api` requires the real generated Device token to
reject CPU-buffer access. It also rejects an undeclared queue interrupt
register and the removed arbitrary-offset GEM read API. Each negative
control requires both its expected diagnostic and a nonzero status. The
driver uses named primary queue-zero registers through an IoHandle attached
by the platform device map before the GEM interrupt is enabled; register
offsets and the external window remain trusted.

`make kernelcheck-gem-tx-irq-rpi5` runs the polling-free GEM IRQ regression.
It records 32 bounded submit/TCOMP/wake/first-observed-USED timestamp rows
without UART output in the timed path, after a genuine RX/reply handshake.
The primary-bank image must receive genuine TCOMP interrupts and finish
promptly; a wrong-additional-queue-enable control must reproduce their
absence and timer-period waits. Both require exactly 33 checked physical
frames. Artifacts use the same GEM directory as the ownership fixtures.
The control keeps primary ISR/IDR correct to avoid a retained level-IRQ
storm on warm reload; it is an enable-bank regression, not a bus hang.
The 14 ms completion budget is an elapsed-time failure policy informed by
Linux's 16 KiB / 10 Mbps stop budget, not a proven DMA latency ceiling.
Completion is rechecked before declaring timeout, and timeout processing
can lag the budget by one periodic wake plus interrupt/scheduling delay.

### virtio-net unconfirmed TX completion

Both QEMU virtio-net TX paths wait on the device's used index with a 20 s
elapsed-counter dead-device backstop, following virtio-blk's request
deadline (#1642: QEMU's host thread can stall for seconds under load). This is a failure policy, not a virtio-specified completion
bound. Timer and unrelated interrupt wakes only trigger a recheck. A final
observed used entry wins at the deadline; expiry processing can lag until a
later wake.

Without observed completion the driver logs once and disables this boot's
network queues. It leaves the descriptor, scratch payload and in-place RX
buffer intact: no used shadow advance, RX repost, new payload copy or new
notification. A late used entry or RX interrupt cannot revive the queues.
The current raw virtio ring/buffer implementation enforces this with private
submission and guarded entry points; it does not yet carry fixed DMA owner
tokens. Timeout alone grants no reuse, and no device reset is attempted.

`linux_user/virtio_net_tx` and `linux_user/virtio_net_reply` compile the real
driver with a deterministic clock and device-written RAM oracle. The only
source substitution is the unused IRQ handler's AArch64 notification builtin,
which has no AMD64 lowering. These tests check normal completion, elapsed
expiry, frequent unrelated wakes, boundary completion, both retained-buffer
paths, blocked later sends and late RX refusal. They do not prove hardware
DMA/cache or interrupt behavior; ordinary QEMU integration exercises the
actual MMIO and interrupt path.
