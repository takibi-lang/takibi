# Kernel resource limits

This is the single authoritative inventory of the fixed-capacity pools and
namespaces used by kernel runtime code, per GitHub issue #295. Each fixed
`_MAX`/`_COUNT` constant that bounds a real runtime resource (a process, a
descriptor, a page, a connection, ...) is listed here with its scope,
allocation/release path, and its *current* exhaustion behavior. Constants
that only bound a syscall argument (not a shared pool) are listed separately
under "Argument bounds (not pools)" for completeness, since `grep -r MAX`
does not distinguish the two.

This file records the state of the kernel as of 2026-08-24. When a limit or its exhaustion behavior changes, update this
file in the same commit -- do not let it drift into a stale snapshot.
Individual source files still carry the detailed sizing rationale (issue
numbers, workload history); this file exists to answer "what is the actual
number and what happens when it runs out" for every pool from one place,
per issue #295's "single authoritative capacity definition" constraint.

## Resource pools

Capacity refusal paths have explicit results and boundary tests. This
coverage does not establish generation-exhaustion behavior for permanent
region tables or the intrusive process pool; their finite-counter contracts
remain separate from the built-in RegionPool budget below.

**Dynamic object pools have no hand-picked object-count capacity**
(2026-08-24, issues #391/#393/#402 finishing what #257/#392/#401/#406
started). Per-process limits such as `RLIMIT_NOFILE`, bounds derived from
memory or address spaces, fixed protocol buffers such as terminal echo,
and finite generation budgets remain distinct limits. Physical-page capacity is
the normalized usable-memory inventory supplied by the boot DTB; no
compile-time constant sizes the runtime page pool.

Built-in `RegionPool(T)` allocators also have a lifetime allocation budget of
`2^46 - 1` successful allocations per pool on the 64-bit kernel and
`2^32 - 1` on riscv32. Their three-word body stores a durable counter, and generations never wrap. The
builtin returns `RegionPoolAlloc(T)::Exhausted` at that limit even when free
slots or pages remain; maintained callers map this to their existing resource
failure and do not grow another chunk. Chunk release does not reset the
budget. The intrusive process pool uses its own generation representation.

The page allocator's three generation counters (bootstrap free list, runtime
free list, runs) and `kernel/lib`'s `FreelistCore` each issue 1 through the
largest `usize` once, then refuse before any mutation: `FreelistPopResult`'s
`Exhausted`, surfaced by `page_alloc` and `page_alloc_contiguous` as
`OutOfMemory`. `page_generation_exhaustion_probe` reaches the runtime pair at
boot; `linux_user/freelist_pool` reaches the core. The descriptor table has no
counter of its own: its generations are its RegionPools'.

| Resource | Constant | Value | Scope | Alloc / release | Exhaustion result |
|---|---|---|---|---|---|
| Terminal echo operations | `TERMINAL_ECHO_OPERATIONS` | 4096 compact operations (16 KiB) | One UART | `terminal_echo_push` / `terminal_echo_read`, under the console guard | `Full`, with a saturating drop count reported by the terminal-echo view; a whole canonical-line kill occupies one operation |
| Scheduled processes | **no constant -- removed** (`kernel/kernel/process.tkb`) | no fixed process count; pages and required RegionPool generation budgets | Global pool | `scheduled_process_alloc()` / `scheduled_process_reap_teardown()` + `scheduled_process_reap_remove()`; `RegionPool(ProcessRecord)`-backed (a record's permission Held for the process's life, GitHub issue #745), generation-checked. **Since issue #437 the release is at `wait4`, not at exit**: an exited child stays as a zombie holding its own record (and its kernel stack run) until its parent collects it, so a record outlives the process it described. | Was `KERNEL_PROCESS_MAX` = 16 -- the array size of the process table and, through four restatements of the same number, of every per-process table beside it. A process record is a pool allocation now and a process slot is that allocation's ADDRESS, so `ScheduledProcessAllocResult::Full` means allocation of a required resource failed, including page capacity or a backing/image/FD RegionPool generation budget, rather than a sixteenth slot being taken. The bootstrap is the one exception and is a static record named by slot value `0`, because root 0 exists before the MMU is on; `scheduled_process_alloc_bootstrap()` is its own entry point so that nothing else can take it by accident. Boundary-tested by `scheduled_process_table_probe`, which now proves the opposite of what it proved: 24 concurrent processes past the old ceiling, each with its own kernel stack run, and every record given back afterwards. **The one way to hold records without a ceiling stopping you is a parent that never waits** -- its zombies accumulate until its own exit drains them, which is Linux's behaviour and is bounded by the page allocator like everything else here. `kernel_process_fanout_probe` covers three siblings collected individually by pid. |
| Kernel stacks (per process) | `KERNEL_PROCESS_STACK_SIZE`, one run per unreaped process | **16 KiB stack + 12 KiB poison + one unbacked 4 KiB guard** in a 32 KiB virtual slot | Global, demand allocated from physical pages in the kernel identity window | A cache miss takes seven independently allocated page owners and maps a guarded alias in the shared page tables. The reap retains one mapped spare after retirement; a hit reuses it without a page-table write or TLB invalidation. Eviction clears the alias and completes inner-shareable invalidation before returning its pages. An empty L3 table is also returned. | Allocation can fail for backing or page-table storage in the identity window. The existing clone resource-exhaustion path returns `EAGAIN`. Unreaped zombies still hold their runs. The 24-process probe checks distinct aligned stacks, invalid guards, and their backing descriptors, and first checks a stack spanning separated physical pages. |
| Address-space roots | **no constant -- removed** (`kernel/mm/address_space.tkb`) | page capacity and the RegionPool lifetime generation budget | Global pool | `address_space_backing_allocate()` from `address_space_ensure_root()` on demand and from `address_space_ensure_root_owned()` in `scheduled_process_alloc()`; built-in `RegionPool(AddressSpaceBacking)`-backed (#672) | Was `ADDRESS_SPACE_MAX` = 16, a restatement of `KERNEL_PROCESS_MAX`. That file is parsed BEFORE `process.tkb`, so it cannot name `KERNEL_PROCESS_MAX` in a bound at all -- it asks `scheduled_process_slot_valid()` instead, which is a function and therefore resolves regardless of file order. `AddressSpaceEnsureResult` lost `AsidExhausted` with issue #402 and is now `{SlotOutOfRange;OutOfMemory;Ok}`: the ASID pool was the only fixed ceiling left on this path, and it rolls over rather than running out. |
| User virtual address space (per address-space root) | `USER_SPACE_PAGE_COUNT` (`kernel/arch/arm64/mm/mmu.tkb`, #1590) | 262144 pages (1 GiB) | Per-process | Bounds check only (`index >= USER_SPACE_PAGE_COUNT`) | Not a depletable pool in practice (no workload maps close to 1 GiB); out-of-range access returns `false` from the relevant accessor. Static bound, intentional; no change needed. |
| mmap region (per address-space root) | `MMAP_REGION_PAGES` (`kernel/mm/process_image.tkb`), `VMA_MAX` (`kernel/mm/vma.tkb`) | 57344 pages (224 MiB) at `MMAP_REGION_FIRST_PAGE`, apart from the 128-page brk heap (`PROCESS_HEAP_PAGES_DEFAULT`), in at most 1280 maps | Per-process | `mmap_region_take()` / `mmap_region_unmap()` / `mmap_region_protect()` from mmap, munmap and mprotect; a `VmaTable`, a sorted array of page ranges, four pages for an address space from a built-in `RegionPool(VmaTable)`, allocated by the first mmap, copied by fork, released by exec and reap. Neighbours with one protection and one source are one map. A private anonymous page is mapped zeroed on its first touch; a `MAP_SHARED` page is mapped at mmap, and so is a file's, as a copy of its own for each mapping (#2371) | `ENOMEM` from mmap when no run of free region pages is large enough, or when the page allocator has no page for the table (or, for a shared or a file mapping, for its pages); `ENOMEM` from mmap, munmap and mprotect, with nothing changed, when the table has no room for the two maps that cutting at both ends of a range may add. Linux has no such region (its mmap area is the address space below the stack) and allows 65530 maps. The size was 64 MiB (#2369) and 16 MiB (#1151); `pip` peaks at 174 maps and 53 MiB. The region is outside execve's page reservation (#1079): its pages are counted when they are touched, as on Linux. Boundary-tested by `mmap_region_kernel_probe` (a 224 MiB + 4 KiB mapping is `ENOMEM`), `mmap_region_probe` (2 MiB shared and 8 MiB private, given back and taken again as one 10 MiB mapping) and `maps_probe` (maps cut, joined and replaced). |
| ASIDs | **no constant -- recycled by rollover** (`kernel/mm/asid.tkb`) | width from `ID_AA64MMFR0_EL1.ASIDBits`; both targets report 16-bit, so 65535 assignable numbers | Global | `asid_install_begin()` at the one moment a root is activated; nothing is ever freed | **This was the last fixed ceiling on the process-creation path, and issue #402 removed it in the two halves that issue named.** The width is asked for rather than assumed -- `TCR_EL1.AS` is set to match in `kernel_mmu_activate`, because the two have to agree or the hardware compares fewer bits than the software writes. And a number is reclaimed by ROLLOVER: assignment is a counter, and passing the last number advances a generation, invalidates every TLB entry and restarts at 2, passing over the numbers that the other cores run under (at most one per core, #1738). An address space whose recorded generation was left behind no longer owns its number, unless a core ran it at the rollover and the number was kept for it (#2373), and is given a fresh one at its next activation, which is the only moment a root reaches TTBR0_EL1 and therefore the only moment handing out a recycled number is safe -- so a root is now created with NO ASID (the lifetime Linux gives an mm) instead of taking one at creation, where a rollover would have aliased a running address space's TLB entries with the new one's. The assignment cannot fail: `AsidAllocResult::Full` and `AddressSpaceEnsureResult::AsidExhausted` are both gone rather than merely unreachable, since a variant nothing can return makes every caller keep an arm that says something untrue. Boundary-tested by `address_space_asid_rollover_probe`, which drives the real allocator past its last number and proves the generation advances exactly once, numbering restarts at 2 or just after a kept number, every earlier stamp goes stale, and the running root gets a current number back. What it costs is one whole-TLB invalidation per 65535 assignments, counted in `AsidState.rollover_count` (DDB `vm`). |
| Process page-table root registration | **no constant -- removed** (`kernel/mm/process_image.tkb`) | page capacity and the RegionPool lifetime generation budget | Global pool | `process_image_record_ensure()` from `scheduled_process_alloc()` and on demand; built-in `RegionPool(ProcessImageRecord)`-backed (#672) | Was `PROCESS_IMAGE_ROOT_MAX` = 16, a restatement of `KERNEL_PROCESS_MAX` rather than an independent limit. Released by `scheduled_process_reap_teardown()`/`scheduled_process_table_clear()`, except for root 0 -- the permanent bootstrap root, whose image state is established once and read on every later stack fault, the same exemption `address_space_release_root` already makes one layer down. It did not always release: the array it replaced kept a root's entry for the life of the kernel, so the lifetime change was made deliberately and separately from the storage change. Making it release moved the installed exec image's teardown into `scheduled_process_reap_teardown` too, since that is the last moment the record still exists; only putting the parent's root back in TTBR0 stays at the parent's return. `scheduled_process_table_probe` is the detector: 24 processes allocated and cycled must leave the image-record pool holding exactly what it held before. Exhaustion is reported through `ScheduledProcessAllocResult::Full` at process creation; a missing record has a counted read-only zero fallback, while field writes require ensure evidence, which carries the handle of its record. Ensure failure is handled before mutation; it does not authorize a silently dropped write. |
| Physical pages | **no runtime capacity constant** (`kernel/mm/page.tkb`) | every page in normalized DTB extents at or above `usable_ram_start`; pages occupied by the live DTB, bootstrap tables, or allocator metadata are retained in the inventory but are not free | Global | `page_alloc()` / `page_free()`; a small fixed bootstrap freelist is replaced after DTB validation by runtime-sized metadata and extent descriptors | `PageAllocResult::OutOfMemory`, explicit, well-named variant. Applying the DTB is fatal unless the high end of one normalized extent can hold all runtime metadata without overlapping the live DTB or a bootstrap table. `page_alloc_contiguous` additionally refuses a logical run that crosses a physical extent boundary. |
| Page-mapping reference count (COW fork fan-out) | **no constant -- computed** (`kernel/mm/page.tkb`) | `address_space_most` (`kernel/mm/address_space.tkb`) = the most address spaces that have existed at once, root 0's static included | Global, per physical page | `page_mapping_retain_physical(physical, most, more)` / release via page free, called from `process_image.tkb`'s clone (fork) path | Was `PAGE_MAP_REF_MAX` = 4194304: `KERNEL_PROCESS_MAX x USER_SPACE_PAGE_COUNT`, an inventory of every PTE that could exist, until #392 removed the process ceiling and left it a bare number. **Not a capacity** -- `map_refcount` is one `usize` per page whatever the bound says. #406 replaced it with the TIGHT bound instead of the faithful-but-vacuous one: a page is mapped into an address space at most once, so it cannot be mapped into more address spaces than exist -- around 2-24 here rather than 4.2 million. Since #2261 the count is compared with the most that have existed at once and not with the number that exists: the two numbers belong to two locks, and a fork on another CPU between two reads made a count that was right look too high. The most only grows and is read after the count, so a count that is right is never refused; one that is wrong shows once it is above the most. That rests on an assumption worth stating: no path in this kernel maps one physical page twice within one address space. Exceeding it is an invariant break, not exhaustion; `process_image.tkb` -- the one real mapping path, and therefore where it is recorded -- logs and counts it and still rolls the clone back, and the boot suite reports POSITIVELY (`resources: page mappings within the address spaces that exist`). `PageMappingRetainResult{NotMapped;RefCeilingReached;Retained}` is unchanged. Boundary-tested by `page_mapping_ref_ceiling_probe`, which proves the bound TRACKS: the most follows the address spaces and does not fall when they go, a retain is allowed one below it and refused at it, and the refused one succeeds with a bound one higher. |
| Per-process descriptor namespace | **no constant -- per-process, settable** (`kernel/kernel/fd_table.tkb`) | `RLIMIT_NOFILE`, initially soft 1024 / hard 4096 | Per-process | `unified_fd_alloc()` / `unified_fd_close()`; storage is a built-in `RegionPool(FdBlock)` chain grown on demand (#672) | Was `PROCESS_FD_MAX` = 16, one global compile-time number shared by every process, so no process could be given a smaller limit than another and none a larger one -- a Linux-visible behaviour difference, not only an internal ceiling (issue #393). What replaces it is the pair Linux uses. The STORAGE grows: a descriptor lives in an `FdBlock` of `FD_BLOCK_SLOTS` = 16 entries, blocks are chained off the process's own context and allocated when a descriptor is installed, so a process pays for descriptors it opens rather than for descriptors it might open, and page capacity or the RegionPool lifetime generation budget can run out (`UnifiedFdInstallResult::NoMemory` -> `LINUX_ENOMEM`, the errno Linux's own `expand_files()` returns). The LIMIT is `RLIMIT_NOFILE`: per-process, inherited by fork, preserved across exec, and read/written by `prlimit64(2)` -- the only rlimit syscall arm64 has. The initial 1024/4096 are Linux's own `INR_OPEN_CUR`/`INR_OPEN_MAX`; they size no storage. What a process may raise itself to is `unified_process_fd_limit_max()` = pages x `FD_BLOCK_SLOTS`, this kernel's `fs.nr_open` -- derived from the memory that exists rather than picked, and needed because a descriptor NUMBER is what sizes the block chain: without it a process could raise its own limit to 2^40, `dup2()` into it, and allocate blocks until the machine was out of memory. `UnifiedFdAllocResult::Full` still means EMFILE, still logged via `kernel_boot_log_resource_exhausted` -- which now prints the limit that actually refused the call, since two processes can be refused at different numbers. Boundary-tested by `unified_fd_table_growth_probe`: 40 descriptors past the old ceiling of 16, then the same table refused at a lowered limit and admitted again at a raised one. **The incident worth remembering about this number** (issue #295 finding 6, and why #409 later removed the second name for it): `kernel/kernel/syscall.tkb` carried a `KERNEL_SOCKET_FD_MAX` that was a hand-written `8` while this table was 16, so `socket()`/`accept()` reported resource exhaustion for fd>=8 while free slots existed -- a wrong refusal rather than a compile error, hit by a shell whose first eight descriptors were already busy. #295 made it a real reference, #409 deleted the second name, and #393 removed the number itself. |
| Process contexts (fd table + heap state) | **no constant -- removed** (`kernel/kernel/fd_table.tkb`) | page capacity and the RegionPool lifetime generation budget | Global pool | `unified_fd_context_ensure()` from `scheduled_process_alloc()`, released by `scheduled_process_reap_teardown()`; built-in `RegionPool(ProcessFdContext)`-backed (#672) | Was `PROCESS_CONTEXT_MAX` = 16, which was a restatement of `KERNEL_PROCESS_MAX` rather than an independent limit -- there can be no more fd contexts than processes. Removing it is a step of the work removing `KERNEL_PROCESS_MAX` itself: a context is no longer an element of an array keyed by process slot, so it no longer has to die with the slot's index. A refused context surfaces as `ScheduledProcessAllocResult::Full` through the same rollback chain as the kernel stack and the address-space root. |
| Thread groups (signals, actions, umask) | **no constant** (`kernel/kernel/thread_group.tkb`) | page capacity and the RegionPool lifetime generation budget | Global pool | `thread_group_create()` from `scheduled_process_alloc()`, left by `thread_group_leave()` in `scheduled_process_slot_remove()`; built-in `RegionPool(ThreadGroup)`-backed (#2372) | One for each process, whatever the number of its threads, so there can be no more of them than processes. The threads have no limit of their own: each is a process record with a kernel stack, so memory is the limit, and `clone` is `EAGAIN` without it. A refused group surfaces as `ScheduledProcessAllocResult::Full` through the same rollback as the fd context. |
| Shared kernel objects (files, dirs, listeners, connections, terminals, pipe ends) | **no constant -- computed** (`kernel/kernel/fd_table.tkb`) | `unified_object_max_files()` = pages x (page bytes / 1024) / 10, evaluated from the boot-time page inventory | Global | `unified_object_alloc_first()` via the built-in `RegionPool(SharedObject)` (#672); released when the last descriptor closes | **This was the exact failure mode issue #295 was filed over, and issue #391 removed the ceiling behind it.** It was `SHARED_OBJECT_MAX` = 16 open file descriptions system-wide, backed by a `RefcountSlotMap(16)` with the records in an `[SharedObject; 16]` beside it -- the one ceiling in this kernel that was a genuine resource limit rather than a restatement of the process table's, and a shell running a pipeline over a few files was not far from it. What #391 recorded as the blocker was the second dimension: `RefcountSlotMap` exists because this resource has several independent holders, and `IntrusivePool` has one generic argument and nothing to say about refcounts. The way out is Linux's own -- the count belongs to the object (`struct file.f_count`), so `SharedObject` carries `refs` and what is left for the container to provide is identity. The system-wide bound that replaces the constant is Linux's too: `fs/file_table.c`'s `files_maxfiles_init()`, one open file description per 10 KiB of RAM, computed from this kernel's own page count rather than picked (Linux's extra `NR_FILE` floor is an order of magnitude below the derived value here, so it is not reproduced). The caller contract is deliberately unchanged: the five open/create entry points still return `UnifiedOpenResult{Invalid;Full;Ok}`, `openat` still maps `Full` to `LINUX_ENFILE` and the socket paths to `LINUX_EAGAIN`, and each still logs the cause. What changed is when `Full` can happen: at the derived ceiling, or when the page allocator is empty. Boundary-tested by `unified_object_pool_probe`, which proves the OPPOSITE of what `unified_object_pool_exhaustion_probe` proved -- 24 concurrent objects past the old ceiling of 16, each its own storage, a freed object's address refused afterwards on the generation, and the pool holding exactly what it held before. |
| Shared-object reference count | **no constant -- computed** (`kernel/kernel/fd_table.tkb`) | `unified_object_ref_bound()` = `fd_slot_total`, the descriptor slots that exist | Global, per shared object | Passed to `unified_object_retain` at each retain (`unified_fd_install`/`unified_fd_duplicate`/`unified_fd_clone`) | Was `SHARED_OBJECT_MAX_REFS`: `KERNEL_PROCESS_MAX * PROCESS_FD_MAX` (256) until #392 removed the process ceiling, then a picked 4096. **It is not a capacity** -- it sizes no storage, and `RefcountSlotMap` no longer carries a `MAX_REFS` parameter at all. What it catches is a reference LEAK. Every reference is held by one descriptor slot, so the number of descriptor slots in existence is an EXACT bound, and #401 computes it instead of picking it. Exceeding it is therefore an invariant break, not exhaustion: `fd_table` logs it as one and counts it, the callers still refuse and map to `LINUX_EMFILE` (a bound computed for the first time should not be able to halt the kernel; promoting it to a fail-stop is a one-line change once trusted), and the boot suite reports POSITIVELY -- `resources: shared-object refs within the descriptor slots that exist` -- so a boot where it happened loses a view line rather than gaining an unmatched one. Boundary-tested by `unified_object_ref_ceiling_probe`, which now proves the bound TRACKS: fill it exactly, be refused one past it, add a process, be allowed exactly `PROCESS_FD_MAX` more. |
| TCP connections | **no constant -- removed** (`kernel/net/tcp.tkb`) | page capacity and the RegionPool lifetime generation budget | Global pool | `tcp_connection_alloc()` / `tcp_connection_free()`, the built-in `RegionPool(TcpRecord)` (#672)-backed | Was `TCP_CONNECTION_MAX` = 2 (deliberately tiny, issue #189), `SlotMap`-backed. Issue #257 removed the ceiling itself rather than raising it: a connection is a pool slot, its three frames and its unacknowledged segments are pool slots too, and nobody picks a number. **The caller contract is deliberately unchanged** -- `TcpConnectionAllocResult::Full` is still an explicit variant, the `accept4` handler still logs exhaustion distinctly via `kernel_boot_log_resource_exhausted` before returning the existing `TimedOut`/`LINUX_EAGAIN`, and the *externally visible* retry behaviour is still the one this accept path's timing has always needed. What changed is when `Full` can happen: when page allocation fails or the RegionPool generation budget is exhausted. Boundary-tested by `tcp_connection_pool_probe`, which now proves the OPPOSITE of what `tcp_connection_pool_exhaustion_probe` proved -- five concurrent connections past the old ceiling of 2, each its own storage, a freed connection's address refused afterwards on the generation, and every page given back. |
| Wait-queue entries (per pollable record) | `WAIT_QUEUE_ENTRIES` (`kernel/lib/wait_queue.tkb`) | 4 entries, 96 bytes | One record's `WaitQueueHead` | `wait_queue_add()` / `wait_queue_remove()`, the remove taking the linear `WaitQueueRegistration` the add returned (#1957); an epoll instance's entry stays, by `wait_queue_watch_add()` / `wait_queue_watch_remove()` (#2381) | `WaitQueueAdd::Full`; the poller keeps ppoll's per-tick rerun (#1970), so a full head costs wake latency, never a lost wakeup. Four covers a record's reader and writer pollers with room for two more; Linux's list has no bound. Pipes, TCP connections and epoll instances embed one, and the terminal has two, for input and for room (`terminal_pollers`). Boundary-tested by `linux_user/wait_queue` (the fifth add refused) |
| Poll-table entries (per ppoll call) | `POLL_TABLE_ENTRIES` (`kernel/lib/wait_queue.tkb`) | 8 registrations, 24 words of the poller's kernel stack | One ppoll pass | `poll_table_add()` / `poll_table_remove()` on the linear `PollTable` (#1957) | the ninth registration of a set is not made, and its descriptor keeps the per-tick wake (#1970): wake latency, never a lost wakeup |
| Pipes | **no constant -- page-backed** (`kernel/kernel/pipe.tkb`) | page capacity and the RegionPool lifetime generation budget; a pipe holds at most `BYTE_RING_BYTES` = 65536, Linux's default, in pages taken as bytes are written (`kernel/mm/byte_ring.tkb`) | Global pool | `pipe_alloc()` from `pipe2`; freed when both ends' shared objects are gone (`pipe_end_close`), and an empty chunk goes straight back to the page allocator | `PipeAllocResult::Full` -> `ENFILE`, logged via `kernel_boot_log_resource_exhausted` ("pipe pool (out of pages)"). No page for a write's first byte is `ENOMEM`. The bound is a behaviour, not only storage: a write of at most 4096 bytes (`PIPE_ATOMIC_BYTES`) waits until it fits whole, and a longer one sleeps and goes on (#1625) |
| Open files and connections held by `AF_UNIX` sockets | **no constant -- page-backed** (`kernel/kernel/unix_files.tkb`) | one page for each message with files, which are at most `UNIX_FILES_MAX` = 253, and for each 253 connections of a listener | One message until it is received; one connection until it is accepted, at most the backlog and one more for each listener | `unix_page_new()` from `sendmsg`, `connect` and a `MSG_PEEK`; `unified_files_drop()` from the receive or from the close of the socket | `ENOMEM` for no page; `ETOOMANYREFS` when more files wait in all sockets than the caller's `RLIMIT_NOFILE`. A ring of sockets that wait in each other is not collected (#2384) |
| Epoll instances | **no constant -- page-backed** (`kernel/kernel/epoll.tkb`) | page capacity and the RegionPool lifetime generation budget; a page for each 32 items | Global pool | `epoll_alloc()` from `epoll_create1` and `epoll_grow()`; freed by `epoll_close()` with the last descriptor | `EpollAllocResult::Full` -> `ENOMEM`, logged via `kernel_boot_log_resource_exhausted` (#2381) |
| Items of an epoll instance | `EPOLL_BLOCKS` (`kernel/kernel/epoll.tkb`) | 32 blocks of 32, the 1024 descriptors that a process has by default | One instance | `epoll_grow()` from `epoll_ctl` | `EpollGrow::Full` -> `ENOSPC`, Linux's answer past `max_user_watches` (#2381) |
| Pending (unacked) TCP segments | **no constant -- removed** (`kernel/net/tcp.tkb`) | page capacity and the RegionPool lifetime generation budget | Per-connection chain off one global queue | `pending_tcp_record()` / acked-segment removal | **Was `PENDING_TCP_MAX` = 4 per connection, and was a real silent-corruption bug before that** -- `pending_tcp_find_free_slot()`/`pending_tcp_record()` used to fall back to slot 0 when all 4 were occupied and unconditionally overwrite whatever occupied it, clobbering an unrelated in-flight segment's still-unacknowledged retransmission record. Issue #295 fixed that by reporting "not tracked" instead of claiming a victim slot. Issue #257 then removed the ceiling itself: an in-flight segment is a `RetxEntry` allocated from the built-in `RegionPool(RetxEntry)` and chained, so nobody picks a number. The caller contract is deliberately unchanged -- `pending_tcp_record` still reports "not tracked" (0, where the sentinel used to be -1), the segment is still sent either way, and both callers still guard their deliberate-drop test injection on getting a real entry. What changed is when that can happen: when page allocation fails or the RegionPool generation budget is exhausted, not at a hand-picked 4. Boundary-tested by `pending_tcp_chain_probe`, which now proves the OPPOSITE of what the old probe proved -- five outstanding segments past the old ceiling, each keeping its own record and in order, and one connection's reset leaving another's alone. |

## Argument bounds (not pools)

These constants cap a single syscall's argument (vector length, poll fd
count, transfer chunk size) rather than a shared, allocatable resource. They
do not have "exhaustion" in the pool sense -- they reject an individual call
with an explicit errno and there is nothing to leak or roll back. No changes
needed for any of these.

| Constant | Value | Location | Behavior |
|---|---|---|---|
| `IOV_MAX` | 1024 | `kernel/kernel/syscall.tkb` | `readv`/`writev` with `iovcnt >= IOV_MAX` returns `LINUX_EINVAL`, matching Linux `UIO_MAXIOV` semantics. Already correctly diagnosable. |
| `POLL_MAX` | 1024 | `kernel/kernel/syscall.tkb` | Same pattern for `ppoll`'s `nfds`, inclusive: `nfds` up to the soft `RLIMIT_NOFILE` is served, as on Linux (#1957). |
| `MSC_MAX_TRANSFER_SECTORS` | 128 | `kernel/platform/rpi5/usb_xhci.tkb` | Caps a single USB mass-storage transfer; larger requests are split into multiple transfers by the caller, not rejected. |
| `EXT2_MAX_DIRECT_BLOCKS` | 12 | `kernel/fs/ext2/ext2.tkb` | On-disk format constant (ext2 direct-block count), not a runtime allocator. |
| `WAIT_POLL_MAX` | 10000 | `kernel/arch/arm64/kernel/user_payload.tkb` | Bounded retry-loop iteration count for the trap-site rejection, not a resource capacity. |
| `MMU_TABLE_ENTRY_COUNT` | 512 | `kernel/arch/arm64/mm/mmu.tkb` | Hardware-fixed page-table entry count (AArch64 architectural constant). |

## Diagnosability fixes landed 2026-08-13

All nine findings from the audit were fixed in this same session across
four rounds (commits `6c85779`, `98fe441`, `a5ee81b`, `0698fcf`, `de4987c`,
`e88126d`, `d45ee56`), rather than split into follow-up issues, per explicit
direction to complete issue #295 without filing separate issues.
`make kernelbuild-qemu` and `make kernelcheck-qemu` are green after every
step (37 views, up from 31 at the start), including two clean rebuilds.
`make kernelcheck-rpi5` / `make kernelcheck` were run on real RPi5 hardware
with the user's explicit go-ahead each time: after round 1 (33 views), round
2 (34 views), round 3 (35 views), and round 4 (37 views) -- all fully green.
Every fix and every boundary test in this file is verified on both QEMU and
real RPi5 hardware.

1. Shared-object pool exhaustion (`SHARED_OBJECT_MAX`) no longer reads as
   `EBADF` -- fixed via `UnifiedOpenResult` and `LINUX_ENFILE`. The exact
   failure mode the issue was filed over. **Superseded 2026-08-24 (#391):**
   the constant is gone rather than better-diagnosed at its boundary. The
   result type this finding established is what made that safe to do --
   `Full` already had a caller contract, so removing the ceiling changed
   only how rarely it is seen.
2. TCP connection-pool exhaustion (`TCP_CONNECTION_MAX`) now logs distinctly
   from an ordinary accept timeout, without changing retry behavior.
3. Per-process fd-table exhaustion (`PROCESS_FD_MAX`) no longer reads as
   `EBADF` -- fixed via `LINUX_EMFILE`. **Superseded 2026-08-24 (#393):**
   the constant is gone; EMFILE now reports a per-process `RLIMIT_NOFILE`
   the process itself can change, which is what EMFILE means on Linux.
4. `growable_pool_ensure` no longer discards its richer result type -- fixed
   via `GrowablePoolEnsureResult`. (That pool has since left `kernel/`
   entirely: kernel stacks were its only consumer, and they outgrew a
   one-page chunk.)
5. `address_space_ensure_root` no longer collapses three failure causes into
   one bool -- fixed via `AddressSpaceEnsureResult`.
6. `KERNEL_SOCKET_FD_MAX` was an unexplained, too-small second fd-capacity
   ceiling -- fixed by raising it to match `PROCESS_FD_MAX` (it never had
   backing storage of its own). **Superseded 2026-08-24 (#409):** the
   second name is gone entirely; the socket paths name `PROCESS_FD_MAX`.
7. `PAGE_MAP_REF_MAX`'s `page_mapping_retain_physical()` collapsed a real
   invariant violation and the (practically unreachable) actual ceiling into
   one bool -- fixed via `PageMappingRetainResult`. **Superseded 2026-08-23
   (#406):** the constant is gone; the bound is the number of address
   spaces that exist, and exceeding it is an invariant break.
8. `SHARED_OBJECT_MAX_REFS` overflow was discarded the same way, **and
   auditing it surfaced an actual leak/partial-state bug**: `unified_fd_clone`
   (fork's fd-table copy) had no rollback on a mid-loop failure, leaking
   retained references and leaving a half-copied fd. Fixed with a proper
   rollback helper, not just better labeling.
9. `PENDING_TCP_MAX` exhaustion was silently overwriting an in-flight
   connection's still-unacknowledged retransmission record -- confirmed via
   the code's own pre-existing comment acknowledging the fallback. First
   logged only (same retry-timing caution as finding 2), then -- per
   explicit follow-up direction to close this out fully rather than leave
   the corruption itself in place -- actually fixed: exhaustion now reports
   `-1` ("not tracked") instead of claiming a slot to overwrite, with both
   callers' test-injection paths guarded so an untracked segment is never
   silently dropped either. **Superseded 2026-08-20 (issue #257):** the
   constant is gone rather than better-behaved at its boundary. The
   contract this finding established is what made that safe to do -- the
   callers already handled "not tracked", so removing the ceiling changed
   only how rarely they see it.

Two additional items were closed in a fourth round after re-reading the
issue's own design constraints more strictly: a reviewed-and-kept static
capacity must still have its "limit and exhaustion behavior... explicit and
covered by tests," which `PAGE_MAP_REF_MAX` and `SHARED_OBJECT_MAX_REFS`
initially were not (both had been judged impractical to boundary-test,
which turned out to be wrong for both -- see the boundary-test section
below).

## Ext2 block exhaustion

The ext2 block bitmap bounds persistent data and pointer-block allocation.
A regular-file write returns Linux `ENOSPC` when no free block can be
claimed and rollback completes, and logs `resource exhausted: ext2 blocks`.
The diagnostic capacity is the volume's total block count, including
metadata, rather than its currently free space. Invalid requests retain
`EINVAL`; a mutation whose consistency cannot be restored fences the mount
and returns `EROFS` on writes.

Writes retain the old blocks until replacement data and the inode are
published. Peak space therefore includes both versions; a volume can refuse
an extension while enough free blocks appear to exist for the final size.
Failure leaves the descriptor offset unchanged. The fixture image's build
check maintains a free-space floor, which prevents the observed undersized
boot image but does not replace runtime exhaustion handling.

On the finite sysinit image, the common boot fixture creates at most two
ordinary filler files with
one-byte range writes, leaving thirteen free blocks. It reuses its existing
13 KiB source to attempt a thirteen-block replacement: data allocation
succeeds, indirect-block allocation returns `NoSpace`, and the original
data, sectors, bitmap and counters must remain unchanged. The existing EL0
syscall fixture then writes seven 1 KiB chunks and requires the eighth to
return `-28`. It checks the committed data, shrinks and unlinks the fillers,
and retries on the same descriptor to verify its offset did not advance.
The existing QEMU lane checks the resulting disk with host `e2fsck` and its
free counters against the bitmaps (`scripts/ext2_postcheck.py`, #1033).
No new guest, lane or persistent source buffer is added. Boot records the
filler preparation's timer ticks, timer frequency and logical I/O call
counts; real elapsed time is measured on the RPi5.

Directory growth, creation and inode allocation still merge exhaustion into
their existing invalid/failure outcomes. Their syscall error contracts do
not yet distinguish full bitmaps from malformed metadata or I/O failure.

## Boundary/exhaustion test coverage

Per issue #295's "exhaustion tests exercise each allocator near its
boundary" acceptance criterion -- which applies even to a reviewed static
capacity that's kept as-is, per the issue's own design constraints -- every
pool in this file that still HAS a boundary has a dedicated boundary test:

- `scheduled_process_table_probe` (24 processes past the old `KERNEL_PROCESS_MAX`)
- `address_space_asid_rollover_probe` (the ASID generation -- was `asid_pool_probe` against `ASID_MAX` until issue #402 removed the constant; proves the rollover past the last number rather than a refusal at it)
- `unified_object_pool_probe` (the shared object pool -- was `unified_object_pool_exhaustion_probe` against `SHARED_OBJECT_MAX` until issue #391 removed the constant; proves the pool goes PAST the old ceiling rather than reporting exhaustion at it)
- `unified_fd_table_growth_probe` (the per-process descriptor namespace -- was `unified_fd_table_exhaustion_probe` against `PROCESS_FD_MAX` until issue #393 removed the constant; proves 40 descriptors past the old ceiling and that the refusal follows this process's own `RLIMIT_NOFILE`)
- `tcp_connection_pool_probe` (the connection pool -- was `tcp_connection_pool_exhaustion_probe` against `TCP_CONNECTION_MAX` until issue #257 removed the constant; proves the pool goes PAST the old ceiling rather than reporting exhaustion at it)
- `pending_tcp_chain_probe` (the retransmit queue -- was
  `pending_tcp_exhaustion_probe` against `PENDING_TCP_MAX` until issue
  #257 removed the constant; still drives the queue directly rather than
  through real TCP timing, since reaching these states via genuine
  network loss/retry would require a materially larger QEMU-peer-driven
  test, but it now proves the queue goes PAST the old ceiling rather
  than reporting exhaustion at it)

Eight resources have no entry here because they no longer have a ceiling
to test at. `TCP_CONNECTION_MAX` and `PENDING_TCP_MAX` (#257) are covered by
the past-the-old-ceiling probes above, and so is the process table itself
now that `KERNEL_PROCESS_MAX` is gone -- `scheduled_process_table_probe`
runs 24 concurrent processes where 16 was the number. The three per-process
records pooled earlier in #392 -- fd contexts, image records, address-space
backings -- never had a number of their own to exceed (each was a
restatement of the process ceiling), so what is checked for them is that
they are genuinely pooled rather than silently falling back: all three
counted fallbacks -- the process record's, the image record's and the
address-space backing's -- are printed at the end of the boot suite and are
0.

The rollback chain inside `scheduled_process_alloc` has five acquisitions,
and each can fail after the preceding ones succeeded. The arrays they
replaced could not fail, so pooling introduced these failure paths; reaching
them honestly would require exhausting the page allocator's 800 MiB.
`make kernelcheck-alloc-rollback-qemu` instead runs one QEMU boot per acquisition and uses
GDB to return the compiler-described `OutOfMemory` variant at one acquisition
per boot, without changing allocator state:

- Process record: `ProcessPoolAlloc::OutOfMemory` before the first
  resource is acquired.
- Kernel stack backing: `PageAllocResult::OutOfMemory` on the seventh request after the process record
  is acquired.
- Address-space root: the second `page_alloc` in `address_space_allocate_root`
  returns `PageAllocResult::OutOfMemory`, after the first root page was
  allocated; the function frees that first page before the outer rollback
  removes the stack run, backing record, and process record. An ASID is not
  assigned until process activation, so this chain has no ASID to release.
- Image record: the image pool's ensure answering false after the process,
  stack run, and root are acquired.
- File-descriptor context: the same pool result after the image record is
  also acquired.

Every run fails `scheduled_process_table_probe`, which reports the refusal
and carries on to the final accounting. The lane requires
`resources: pooled per-process records back to the baseline`, proving the
process, address-space backing, image, and fd records came back;
`resources: pages=0`, checking the page balance after allowing for the
spare stack, PID 1's mmap pages, linked process-pool chunks, and the empty
descriptor-block chunk that pool keeps; and
`resources: no double free`. The syscall subset probe also checks that clone
allocation exhaustion maps to `-EAGAIN` while invalid clone arguments remain
`-EINVAL`.

The boot baseline and final balance both account for process-pool pages
using the pool's linked chunk sizes. The pool-space samples report that
retained capacity alongside record occupancy.

One further boot of the same lane, `cow-read`, is not part of that chain.
It fails the `page_alloc` inside `address_space_resolve_cow` while read(2)
stores into a copy-on-write page that the syscall subset's CoW read probe
shares with a sibling address space. The lane requires the probe's report
that the read returned `-EFAULT` with the file offset unchanged and the
shared page intact, and that a retry delivered the same bytes, together with
the same page and double-free accounting.

The pooled-record baseline is taken BEFORE the probes (the page baseline is
taken after them for the parked-run reason its own comment gives), because
the probes allocate and release processes in bulk. A baseline taken after
them would put the most interesting acquisitions outside the measured
window. Armed at the first process creation of the boot, deleting a rollback
step still passed this lane, so the injection is armed only after the pooled
baseline and on the process-table probe that reports and continues.

- `unified_object_ref_ceiling_probe` (the computed reference bound -- a
  real 256-iteration retain loop, not a shortcut)
- `page_generation_exhaustion_probe` (the page counters' last generation --
  writes the two counters directly under the pool lock, and restores them)
- `page_mapping_ref_ceiling_probe` (the computed mapping bound -- writes the
  pool's own `map_refcount` field directly to reach the 4.2M boundary
  without looping that many times, since only the boundary CHECK, not the
  increment mechanism, needed proving here)

No pool in this file is without a boundary test.
