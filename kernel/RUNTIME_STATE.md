# Kernel runtime state ownership

This is the inventory GitHub issue #294 asked for: every module-level
mutable global (`let mut`/`private let mut`) retained under `kernel/`
after the #302-#307 consolidation pass, grouped by what actually owns it
and why it stays a global instead of moving behind a per-process/
per-connection/per-slot record.

This file records the state of the kernel as of 2026-08-21 (issue #392's
first three stages). Like `RESOURCE_LIMITS.md`, treat this as a living document:
when a global is added, removed, or its ownership rationale changes,
update this file in the same commit rather than letting it drift into a
stale snapshot.

#294's own motivation was diagnosability: an interactive-ash-plus-
background-HTTPd stall required correlating state scattered across
unrelated globals with no coherent single-process view. #302-#307 fixed
the specific unowned/duplicated cases that caused that -- this file
documents what is left and argues each retained category is either
already record-owned per-slot (just implemented as an array of structs,
not a single scalar) or genuinely singleton by nature (one physical
core, one UART, one boot-time filesystem mount).

## Syscall filesystem service

The syscall path holds one private `SyscallFilesystemContext` in
`kernel/kernel/syscall.tkb`. Its state is `Unconfigured` or
`Configured(Ext2Mount)`; there is no separate ready flag or bare mount global.
A private lookup returns a must-use closed result. Filesystem boundaries
match it before using a descriptor, and lower pathname/exec helpers receive
the extracted descriptor explicitly. UART and procfs handling remain
independent of this context where their existing entry paths allow it.

Shared boot setup calls `kernel_syscall_ext2_configure` before EL0 filesystem
users are admitted. The current call graph writes during boot and reads
thereafter; the type does not enforce write-once setup or concurrent
replacement. The context does not hold the ext2 mutation lock or per-CPU
scratch, whose existing ownership and exclusion rules still apply.

## Boot mount and root image

Boot publishes one root filesystem descriptor through
`kernel_syscall_ext2_configure` before EL0 readers run. The driver,
syscall-return exec preparation, and path syscalls all use the same
`SetOnce(Ext2Mount)` lookup. Failed mount and lookup paths keep their
unconfigured outcomes. The descriptor's publication is separate from
filesystem mutation locking.

PID 1's start (`kernel/init/exec.tkb`) holds its image plan until mapping, with
`Unavailable` and `Ready(Ext2ExecImage)` cases. A mounted filesystem may
lack that image. The plan refers to the permanent rootfs metadata window.
Later execs use the published mount and resolve their own metadata.

The FD service retains its live missing-release counter, but no unused shared
fallback payload records. Checked lookups return their closed failure cases.

## Consolidated behind an explicit owner (#302-#307)

| Issue | What moved | New owner | Why it mattered |
|---|---|---|---|
| #302 | `syscall_block_reason`/`syscall_wait4_status_ptr` (syscall.tkb module globals relaying a block decision across the one-way `.Lsyscall_block` asm tail branch) | The blocking process's own `ProcessRecord` (`kernel/kernel/process.tkb`) | Real bug, not just style: `wait4_status_ptr` was a single global shared by every blocked parent -- a second parent blocking in `wait4()` before an earlier one woke would overwrite the first parent's still-pending status pointer. |
| #303 | 10 pure test/evidence counters (clone/exit/UART-block/scheduler-switch counts) mixed into `process.tkb`'s `execution_*` globals | `kernel/kernel/process_test_evidence.tkb` | Made it possible to tell "state a diagnostic snapshot needs" (`execution_scheduler_enabled`/`execution_reschedule_pending`, left in `process.tkb`) apart from "state only a test assertion reads," which used to be indistinguishable siblings in the same declaration block. |
| #304 | 16 syscall-call-count evidence counters mixed into `syscall.tkb` | `kernel/kernel/syscall_test_evidence.tkb` | Same split, one file over. |
| #305 | `fd_table.tkb`'s 9 parallel `object_*` arrays (kind/offset/inode/readable/writable/listener_state/port/transport_slot/transport_generation), all indexed by the same shared-object slot | One `SharedObject` struct array (`object_records`), mirroring `ProcessFdContext`'s own issue-#264 precedent in the same file | The file's own header comment had already named this exact "globals indexed in lockstep" problem for the per-process case; the shared-object pool right below it had never gotten the same treatment. |
| #306 | N/A (build-tooling, not kernel state) | `--facts deps.d` (`bin/main.ml`) + `-include` in the Makefile | Exposed by #305: the Makefile's hand-written `.tkb` prerequisite list had silently drifted from the compiler's own `use` closure, so a `fd_table.tkb`-only change didn't trigger a rebuild. Fixed for `KERNEL_QEMU_MAIN_O`; other targets still carry hand-written lists (see that commit). |
| #307 | 12 test-driver-bounded lifecycle fields (foreground-server bounding, persistent-shell #289 checkpoints) mixed into `syscall.tkb` | `kernel/kernel/syscall_test_lifecycle.tkb`, with named predicate/mutator functions (`_should_bound()`, `_listener_ready_label()`, ...) replacing direct field access from real dispatch code | Some of this state gates real control flow (whether `accept4()` exits the process early), which is why it needed predicate functions instead of #303/#304's plain counters. |

## Retained as global, by category

### Process/scheduler core (`kernel/kernel/process.tkb`)

`scheduled_process_pool` (`RegionPool(ProcessRecord)`, private; records Held for their process's life;
since #831 the boot thread's and PID 1's too, with no static record beside
it), `thread_group_pool` (`RegionPool(ThreadGroup)`, private to
`kernel/kernel/thread_group.tkb`; since #2372 one record for the threads of a
process, Held while a `ProcessRecord` names it), and
`execution_state: [ExecutionState; KERNEL_MAX_CORES]` -- the four
former `execution_*` scalars (`current_handle`, `current_live`,
`scheduler_enabled`, `reschedule_pending`), grouped and made an array by
issue #222.

**Why global:** the process pool describes the one shared process
namespace. The execution-state backing array is global storage, but
each active CPU selects its own element with `cpu_id()`; core 1 claims Ready
work from its architectural idle loop and then follows the same timer and
syscall-return scheduling paths as core 0.

`execution_state` is no longer global in the sense this section means:
issue #479 made `execution_here()` ask `cpu_id()` and index the array, and
it is sized by `KERNEL_MAX_CORES` rather than by the active count -- which
is Linux's `NR_CPUS` versus `cpu_online_mask`, storage for the most cores a
build could have against participation counted separately. The pid counter
beside it is minted under `scheduled_process_pid_lock`. `ProcessRecord` is already the per-process owner (#264) -- every
process's state, wait reason, parent/child links, and saved SP live in one
record, not scattered scalars. Since #392 that record is a pool allocation
and a process slot is its ADDRESS. Since #831 there is no static record:
the boot fixtures stand on a pooled boot thread and PID 1 is pooled. Root 0,
the kernel's own address space, exists before the MMU is on, so its backing
and image record are statics in `kernel/mm/`. Since #858 a process slot
is typed `ProcessSlot`, minted only in `kernel/kernel/process.tkb`, so a
literal 0 does not type-check where a process is meant. An address space has a
name of its own, `AddressSpaceRoot` (`kernel/mm/address_space.tkb`): the handle
of its backing record, with root 0 for the kernel's (#2372). A process record
holds that handle and the backing record holds the image record's, whose
layout, program break and map table are the address space's and not the
process's. The fd-context table still keys its indexed evidence by the slot
word. Issue
#392 folded the kernel stack's page run in as a field and put the handles
of the pooled per-process records there too, so the parallel arrays those
replaced are gone. The former `scheduled_process_kernel_stacks` `GrowablePool` no
longer exists: kernel stacks are page runs (#377) and that primitive left
`kernel/` entirely (#381). `scheduled_process_store` is gone too, the same
way `tcp_connection_store` went: it was the parking lot, somewhere for a
linear `ScheduledProcessOwner` to live between syscalls, and with the
SlotMap already recording who is live an owner is minted from a handle's
(slot, generation) pair on demand and discharged when the operation ends.
`ExecutionState.current_handle`/`.current_live` name which slot is
"current", and `.scheduler_enabled`/`.reschedule_pending` gate real
scheduling decisions (`kernel_process_schedule`/
`kernel_process_syscall_return_schedule`), so all four stay with the
scheduler they control rather than moving into a per-process record they
are not scoped to.

Issue #222 changed WHERE they live: four sibling scalars became
`ExecutionState`, held in an array sized by `KERNEL_MAX_CORES`
(`kernel/lib/execution_model.tkb`) and reached through one private
`execution_here()`. Issue #479 then taught that function to select with
`cpu_id()`. The active-core count still controls which CPUs may enter the
scheduler; the maximum-core count reserves the storage they will use.

### Diagnostic/trace infrastructure (`kernel/kernel/process.tkb`)

`kernel_crash_trace`/`kernel_crash_trace_next`,
`kernel_process_trace_probe_parent_frame`/`_child_frame`,
`kernel_process_trace_boot_enabled`/`_fail_after_exec`/`_enabled`,
`kernel_process_trace_omit_events`/`_omit_pid_set`/`_omit_pid` (DDB-owned
filters, GitHub issue #652).

**Why global:** this allocation-free process trace maintains a machine-wide
chronology for crash reports. A writer masks IRQs from CPU selection through
publication and advances its own CPU's physical ring cursor. A separate
global atomic sequence lets the reader merge committed records across CPUs.
DDB copies the trace with `MachineStopped` held. Fatal capture reads the
atomic ring into its own CPU's snapshot before asking peers to stop. The
copy accepts records whose commit sequence matches before and after the
payload read. It returns an empty batch if the reset generation was odd or
changed. The boot and probe reset clears all CPUs' ring cursors and commit
words under boot ordering, without a typed stop witness.
`kernel_process_trace_report()` can also take a snapshot without a crash.
It shares the oops formatter and prints outside scheduler and interrupt
writers. The boot probes that inspect the trace (scheduler, block/wake and
ring-wrap) copy it into `process_probe_trace`, a per-CPU store reached only
inside one `preempt_off` region and one claim per copy-and-scan, instead of onto their own
frames (#1571). The live report keeps its stack copy: a GDB call can land
inside a probe's region.

`exception_evidence.tkb` retains typed per-CPU capture/reader scratch and
terminal capture guards, plus a compiler-published `crash_snapshot_published`
mirror. Core 0 uses the same authority-indexed capture as every other core;
GDB reads the flat published mirror. Peer DDB roots require a complete
`MachineStopped` scalar read, with atomic sequence freshness checked around
the payload. The machine-global `ddb_state.snapshot` remains
`guarded_by(kernel_world_stop)`.

**Why global:** the terminal crash record must survive the failing context,
while resumable DDB must retain one bounded trace/FD/VM/process-table copy
and the current compiler-defined IRQ-frame pointer while its polled command
loop is active.
Neither record owns scheduler or process resources. The one-shot capture flag
parks recursive faults before a payload write. Each renderer copies a committed
publication into its own CPU scratch and reads it only after success. Busy or
partial machine stops do not authorize peer-frame or pooled-object inspection;
they retain cached crash-console diagnostics. The claimed-PID fixture supplies
a synthetic selector input while retaining a real stopped-peer frame walk,
rather than temporarily mutating a peer CPU store.

**Four things in this file stopped being machine-global in September 2026,
and the distinction they turn on is worth stating once: a single writer is
not the same claim as a single reader.**

| what | why it could not stay global |
|---|---|
| the crash snapshot's fault order and `valid` publication (#486) | two cores faulting produced one report and kept whichever wrote last, so the first fault -- usually the interesting one -- was lost. A machine-wide ticket orders them; `valid` is published with release and read with acquire |
| the crash report's console and output claim (#486) | two cores rendering to one UART shredded each other's reports. One core runs the console, claimed by a swap that never waits; the rest park having already reported. The output claim is a bounded spin that renders ANYWAY on expiry, because a wedged core must not silence one that still has something to say |
| DDB's guarded-read arming (#456) | its WRITER is the one core inspecting, which the world-stop token guarantees, but its READER is whichever core takes a data abort. A peer's real fault at DDB's armed address was answered by DDB's read |
| the stopped-peer unwind roots (#505) | each core publishes its own as it enters the world-stop holding pen, which is the only moment its interrupted frame is addressable |

`ddb_state.snapshot` itself stays machine-global on purpose: it has exactly one
writer and the complete world-stop token is what says so.

### VM / address-space (`kernel/mm/`, `kernel/arch/arm64/mm/`)

**Locked and per-core since issue #479 (2026-08-30).** Four of this
section's entries stopped being plain unsynchronized globals:

| what | what changed |
|---|---|
| `page.tkb`'s `boot_page_pool` | one acquire of `page_allocator_lock` covers each allocator entry point; `page_alloc_boot`/`page_free_boot` are the MMU-off window's lock-free path, because AArch64 has no exclusives on Device memory |
| `asid.tkb`'s `asid_cell` (next number, generation, each core's running number with its root, and those kept back since the last rollover) | one hold reads a space's number and stamp, takes, records and installs a number and writes both back, so all cores that run one space agree on it (#2373), and no rollover needs another core to stop (#1738); the file's execution-model assertion was deleted, since nothing there is left to assert |
| `address_space.tkb`'s `address_space_active` | a per-CPU store (`struct per_cpu`, #704), reached only with the CPU authority a `preempt_off` block mints -- it was never shared state, it was PER-CORE state stored as one global |
| `process_image.tkb`'s `process_image_contexts` | removed (#981): every image reader takes its root as a parameter -- a map operation its target, a fault the current process's root, an install or unmap the root its `ProcessImagePages` were mapped into. The ext2 exec staging (source, pair source, block buffer) is a `ProcessImageSlot` pool slot (#638), not per-CPU |

No image context remains; the ext2 staging an exec holds across its reads is a slot of the `ProcessImageSlot` pool.
Target/source readers match the closed stored state before extracting its
descriptor. The target root is a parameter, so preemption cannot interleave it.

The last two are the distinction this section should keep: five subsystems
this week were missing exclusion, and three were not shared at all. A lock
on either of those would have made two cores agree on something that has
two correct answers.

`mm/process_image.tkb`'s `process_image_pool` (the built-in
`RegionPool(ProcessImageRecord)` since #672: read as a value copy and
written one field at a time, each under a pin) and its missing-record
counter `process_image_record_missing_count` (issue #392 -- the
per-root `ProcessImageRecord` array of #258/#264 is now pooled, keyed by a
handle in `ProcessRecord`; `process_image_exec_stores`, the per-root
parking lot for a linear exec image, is gone the same way
`tcp_connection_store` went -- the root's own record holds what the reap
path asks of an installed image), the ext2-image-loading staging fields
(the source and pair_source states in `process_image_staging`, one
per `ProcessImageSlot`); `mm/address_space.tkb`'s
`address_space_backing_pool` (the built-in
`RegionPool(AddressSpaceBacking)` since #672: read and written as value
copies under a pin), its missing-backing counter
`address_space_backing_missing_count`, and `address_space_active`;
`mm/boot_root_storage.tkb`'s static `address_space_backing_root0`;
`mm/page.tkb`'s `boot_page_pool`;
`arch/arm64/mm/asid.tkb`'s `asid_pool`.

**Why global:** investigated for #294 and found already well-scoped --
`ProcessImageRecord`'s own header comment states the "one managed
thing, one struct" rule this file already follows (a future
per-address-space field belongs in the struct, not a new parallel
array). What used to sit here and no longer does is the
clone-in-flight group -- a mutex-guarded `process_clone_vm_store`
holding one linear owner, plus a source root, a destination root and a
page count. They were singleton by design, and the design was wrong:
one clone in flight is a ceiling, not a fact, and a second `fork()`
taken before the first child had `execve`d was refused with `-EAGAIN`.
They live in the destination's own `ProcessImageRecord` now, following
that struct's own rule. `clone_last_reaped_count`, the last reap's page
count, was written and never read, and was deleted (#981). The physical pools
(`boot_page_pool`, `asid_pool`) are genuinely global machine resources,
already SlotMap-backed with explicit exhaustion results (see
`RESOURCE_LIMITS.md`).

Found and left alone (not #294 material): `process_image.tkb`'s 3-field
`process_image_exec_reap_count`/`_clean_count`/`_stack_growth_count` is a
small test-evidence group (read only by
`init/test_driver.tkb`'s `process_image_exec_reap_evidence()`), but it
already sits immediately next to its one incrementing function
(`process_image_exec_reap`) and its one reader -- splitting it into a new
file would be ceremony, not a diagnosability improvement, unlike the
#303/#304 cases where dozens of scattered fields made "real vs. test"
state genuinely hard to see.

### FD / socket (`kernel/kernel/fd_table.tkb`)

**Locked since issue #479.** `unified_object_retain`/`_release` take
`object_refcount_lock`, and the acquire covers the handle MATCH as well as
the arithmetic -- checking that a handle still names a live occupant and
then incrementing its counter is two steps, and a core that frees the
object in between leaves the other adding to a recycled slot. Measured
before the lock: two cores took a refcount from a baseline of 2 to 0, so
the object was freed while both still held it, and 978 later operations
found a handle naming nothing. `fd_slot_total` is guarded by the same
lock: its `FdSlotCount.total` field is declared
`guarded_by(object_refcount_lock)`, and `fd_block_alloc`/`fd_block_free`
take `object_refcount_lock` around the block-pool insert or remove that
changes it, so the count and the slots it counts move together. The
block chain of a process, its entries and its limits are under the lock of
its table (`FdTable`, #2372), which `ProcessFdContext` holds, because the
threads of a process use one table on several cores.

`fd_context_pool` (the built-in `RegionPool(ProcessFdContext)` since #672,
reached under a pin) (issue #392 -- the per-process
`ProcessFdContext` array of #264 is now pooled, keyed by a handle in
`ProcessRecord`), `object_pool` (per-shared-object, #305; the built-in
`RegionPool(SharedObject)` since #672, reached under a pin).

**Why global:** already record-owned; what changed in #392 is that the
records are allocations rather than array elements, which is why the
per-process ones no longer need a table keyed by process slot. The pool
allocators themselves are inherently global namespaces (a file descriptor
number is meaningless without the one context it indexes into; a shared
object handle is meaningless without the one kernel-wide object table it
indexes into).

The two `_ready` flags are one-shot initialisation guards, not state:
their entry points are reachable per process configure, and
re-initialising a pool would forget its pages while records still hold
addresses into them (the hazard #257 hit).

### Network (`kernel/net/`)

`net/tcp.tkb`'s `tcp_connection_pool` (the built-in
`RegionPool(TcpConnection)` since #672, private: an owner holds a pin on
its connection, and a freed connection's slot returns to the pool when the
last pin is given up), `tcp_frame_pool` (the built-in `RegionPool(NetFrame)` since
#672: it grows by two-page chunks from the page allocator and gives a chunk
whose frames are all free straight back), `tcp_retx_pool` (also a
built-in `RegionPool(RetxEntry)`, the same way) and `tcp_retx_chain`, which
owns each queued entry's slot permission;
`net/socket_capability.tkb`'s `network_capability_store` (the kernel owns
exactly one physical RX capability, by hardware design, not by choice).

**Updated by issue #257 (2026-08-20/21).** What stood here before --
`tcp_connection_store` and the `conn_*` parallel arrays -- no longer
exists. `tcp_connection_store` was the parking lot: somewhere for a linear
owner to live between syscalls. A pool removes the NEED rather than the
mechanism (the connection IS the slot, the fd table holds its (address,
generation), and an owner is minted on demand), so it was deleted rather
than ported, along with `TcpConnectionValue`, `TcpConnectionGuard` and
`TcpConnectionPutResult`. The `conn_*` arrays are fields of one
`TcpConnection`, which lives in the pool.

**Investigated and explicitly NOT split for #294:**

- The `conn_*` parallel arrays initially looked like a duplicate of
  `tcp_connection_store`. They were not: `tcp_connection_store` held only
  linear ownership/locking bookkeeping (mutex + `TcpConnectionValue`),
  the same ownership-record-vs-data-record split `process.tkb` uses
  deliberately. The `conn_*`-into-one-struct consolidation this bullet
  called "legitimate future work needing its own fresh proposal" is what
  issue #257 did -- and it went further, since a pooled connection needs
  no ownership record beside it at all. Both are gone; see the paragraph
  above.

### Filesystem (`kernel/fs/`)

`ext2/ext2.tkb`'s `ext2_scratch` and `ext2_write_blocks` (one-block staging
buffers and a write's staged block numbers, a pool of `KERNEL_MAX_CORES`
slots since GitHub issue #638: an operation acquires a slot at entry as a
linear `Ext2Slot` and releases it at exit, so two operations never share one
even when one blocks on the device); `ext2_file_maps` (GitHub issue #2521),
one `Ext2FileMap` per slot: the inode, its block pointers and one 1 KiB block of
pointers of the file the slot last read, each held to the write epoch of the
block it came from (`ext2/file_map.tkb`), so that it outlives the operation but
no write; `elf64.tkb`'s
`ELF_IDENT_MAGIC` and `elf32.tkb`'s `ELF32_IDENT_MAGIC` (constant tables, not mutable
runtime state in practice).

`ext2/ext2.tkb`'s `ext2_fenced` and the pending blocks (GitHub issue #595) are
one kernel-wide word and one operation's worth of block numbers: the kernel
mounts one filesystem, callers serialize ext2 mutations under
`ext2_mutation_lock`, and a fenced mount refuses the next mutation, so a second
pending list cannot arise. Since GitHub issue #1159 the pending blocks and the
undo log are `Ext2MutationState`'s `guarded_by(ext2_mutation_lock)` fields,
reached only as `guarded_ref` with the mutation guard.
`drivers/block/memory.tkb`'s `block_fault_*` words are the block-I/O failure
injector of the same issue, armed and read under the block-device lock and
armed only by the boot fixture.

`drivers/block/memory.tkb`'s `block_read_calls`/`block_write_calls` are
per-core for the same reason and for a smaller stake: they are the boot totals
issues #281 and #208 are ordered against, and a lost increment would
understate the number a change is judged by.

`drivers/block/block_store.tkb`'s `block_store` is the 16 MiB store of whole
blocks behind that cache. Its fields are `guarded_by(block_device_lock)`, the
lock every device access holds, so it changes with the device.

`drivers/block/block_cache.tkb` is the block layer's read cache (GitHub issue
