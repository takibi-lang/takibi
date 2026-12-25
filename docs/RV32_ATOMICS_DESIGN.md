# RV32 atomics: inventory of word-width assumptions

RV32 has only 32-bit AMOs and LR/SC. Every Takibi atomic builtin and every
`AtomicWord` cell is `usize` wide (SPEC.md, "Atomic Operations"), so on
riscv32 every cell silently becomes 32 bits. No cell fails to compile: the
ptr32 inventories (`scripts/riscv32_ptr32_inventory*.tsv`) contain no atomic
row, and none can shrink from this work. The risk is semantic: a value that
relied on 64 bits now wraps or loses bits. Maintainer decision D6
(2026-12-09) sets the policy:

1. Packed words and counters stay 32-bit atomics, redesigned with
   wrap-aware comparison where they are compared.
2. (rejected) Hashed-lock emulation of 64-bit atomics.
3. Values that truly need 64 bits (ticks) get a two-word seqlock library
   type.
4. Interim until SMP on RV32: single core, interrupts masked around the
   access.

This file is the inventory that policy is applied to. It was taken on
2026-12-10 from origin/main 4c96aea66 by listing every `AtomicWord`
declaration under `kernel/` (519 named cells, many of them arrays or struct
fields) and every atomic write to it.

## Classes

- **bounded**: flags, enum codes, cpu numbers and masks below
  `KERNEL_MAX_CORES`, slot indices, addresses, values copied from a bounded
  source. 32 bits is enough; no change.
- **evidence counter**: a counter or round number in a boot fixture, probe or
  contention-evidence file (`*_evidence.tkb`, `*_probe*`, `*_scenario.tkb`,
  `kernel/init/test_driver.tkb`, `kernel/tests/`). Bounded by the fixture's
  own constant round or iteration count, far below 2^31; no change.
- **report-only counter**: a lifetime counter that is only printed or
  compared with zero (a defect counter that is zero unless a protocol
  breaks). A wrap changes the printed value modulo 2^32 and nothing else;
  equality with zero becomes "zero modulo 2^32", which needs 2^32 defects.
  No change; listed so that a later comparison against it is noticed.
- **saturating**: a counter that refuses at `~0` instead of wrapping.
  Correct at any width; the 32-bit limit is the number of events.
- **compared sequence**: a sequence or generation compared for order or
  identity. Needs a wrap window: a bound on the distance between the two
  compared values below 2^31 (order) or 2^32 (identity).
- **packed word**: several fields in one word with shifts. Needs each field's
  width to fit 32 bits.
- **tick**: a timer-counter value, deadline, or tick sum. The counter is 64
  bits on both architectures; these are class (3). GitHub issue #1560 made a
  tick a `u64` (`counter_read`, `counter_read_ordered` and
  `counter_frequency` in kernel/arch/@/kernel/timer.tkb) and every tick cell
  an `AtomicU64`; a `usize` holds only a bounded difference, and
  `scripts/check_tick_width.py` refuses a counter read narrowed to a `usize`
  outside kernel/arch.

## Production cells that need a decision or a change

| Cell | File | Class | Wrap window / bound | Verdict |
|---|---|---|---|---|
| `kernel_log_slots[]` state word (seq and state) and `kernel_log_owner[]` | kernel/printk/log.tkb | packed word + compared sequence | The 16-bit seq had no wrap window (inventory finding). Maintainer decisions D32 (H) and D35 replaced it: the CAS word holds the low bits of the record's seq (16 on RV32) and its state only, the cpu and span moved to a per-slot owner word, and the head is a 64-bit `AtomicU64` that the reader rechecks after its copy (`kernel_log_overtaken`), so a wrapped slot seq is never trusted (kernel/models/LogRing.tla, LogRingHead.tla) | resolved (D32 H, D35) |
| `kernel_log_head`, `kernel_log_last_discarded` | kernel/printk/log.tkb | compared sequence | the head is an `AtomicU64` (two words on a 32-bit target, LogRingHead.tla); distances to it are bounded by the ring | resolved (D32 H) |
| `kernel_log_ticks[]`, `kernel_log_boot_tick`, `kernel_log_frequency` | kernel/printk/log.tkb | tick | 64-bit counter | `AtomicU64Cell` (#1560; #1841 6b split) |
| `delta` of log_ring_trace events | kernel/printk/log_ring_trace.tkb | bounded | moved out of the tag's bits 32.. into its own word, saturated at 0xFFFFFFFF (#1559, decision D13 item 2) | bounded |
| `profile_session_settings`: `period << 5 \| depth` | kernel/kernel/profile_session.tkb | packed word | period is user input, checked to lie in 1000..PROFILE_PERIOD_MAX (2^26 - 1); a static_assert ties the maximum to the 27 bits a 32-bit word leaves | bounded (arm64 now refuses larger periods with EINVAL) |
| `kernel_crash_trace_sequence` | kernel/kernel/process.tkb | compared sequence | the crash-trace copy reads the global head once and orders records by age = head - committed modulo the word; a record more than 2^31 - 1 (RV32) behind is dropped as too old to order, since an idle core's segment has no age bound | wrap-aware (bound by construction) |
| `kernel_crash_trace_reset_generation` | kernel/kernel/process.tkb | compared sequence (identity, odd = resetting) | compared for equality across one snapshot; the window is resets during one snapshot, which runs while the machine stops | bounded (< 2^31 resets per snapshot) |
| `protocol_trace_sequence` | kernel/kernel/protocol_trace.tkb | compared sequence | reset to 0 at each trace start; bounded by the trace's own row count | bounded |
| `diagnostic_trace_next[]` | kernel/lib/diagnostic_ring.tkb | compared sequence | the copy reads `next` once and walks the EVENTS sequences ending at it, modulo the word: distance at most EVENTS - 1 by construction; positions past zero (before the first fill, or the last records before a wrap) are kept when they match and otherwise skipped | wrap-aware (bound by construction) |
| `profile_session_epoch`, `synced_epoch` | kernel/kernel/profile_session.tkb | compared sequence (identity) | one increment per start/stop; a core compares its synced copy for equality and syncs on every timer tick. Wrong only if a multiple of 2^32 control writes land between two ticks of one core | bounded (written at the declaration) |
| `kernel_world_stop.generation`/`requested`/`ack[]` | kernel/lib/occupancy.tkb | saturating + identity | `previous == ~0` returns Busy; identity compares only the current generation | correct at 32 bits (2^32 world stops) |
| `kernel_process_trace_omit_events` (`1 << event`) | kernel/kernel/process.tkb | packed word (bit set) | a static_assert keeps ProcessTraceEventLast < 32, and the record path tests only kinds up to it | bounded |
| `participants` (`1 << core`) | kernel/lib/occupancy.tkb | packed word (cpu mask) | KERNEL_MAX_CORES <= 32 | bounded |
| `terminal_flow_controls` (`b26 << 8 \| b25`) | kernel/drivers/serial/terminal.tkb | packed word | 16 bits | bounded |
| `kernel_process_itimer_due`, `kernel_process_tick_wake_due[]`, `..._tick_now[]`, `..._tick_before[]` | kernel/kernel/process.tkb | tick | deadlines | `AtomicU64Cell` (#1841 6b split); the records' `deadline_ticks`, `itimer_real_due` and `itimer_real_interval_ticks` are `u64` (#1560) |
| `tcp_retx_due_at` | kernel/net/tcp.tkb | tick | deadline | `AtomicU64Cell` (#1560; #1841 6b split) |
| `profile_session_started`/`stopped`, irqsoff `opened`/`longest` | kernel/kernel/profile_session.tkb | tick | timestamps and one interval | `AtomicU64Cell` (#1560; #1841 6b split); `longest` is a bounded difference, a usize |
| `virtio_blk_completion_total_ticks`, `..._max_ticks`, `kernel_log_tx_spin_ticks` | kernel/drivers/block/virtio_blk.tkb, kernel/printk/log.tkb | tick sum | lifetime sums of tick differences: report-only, but 2^32 ticks of waiting is minutes on a 10 MHz RV32 timer | report-only counter: printed modulo 2^32 (maintainer decision, 2026-12-10); `_max_ticks` is one bounded difference |
| `secondary_tick_count[]` | kernel/kernel/online_cores.tkb | report-only counter | wraps after 2^32 ticks, 776 days at 64 a second (riscv32 ticks since #1841) | wraps, report only |

The remaining production counters (`*_count`, `*_missing_count`,
`*_timeouts`, `*_submissions`, `tcp_completed_*`, `kernel_log_discarded`,
`kernel_log_commit_lost`, `kernel_log_tx_bytes`, `uart_user_write_*`,
`slot_pool_waits`, `irq_counts`, the profile sample counters and the
`*_irq_taken`/`*_irq_turn` affinity counters) are report-only counters.
Every tick-valued cell in `*_evidence.tkb`, `stall_probe.tkb` and
`kernel/tests/` is a tick; #1560 made the timestamps `AtomicU64` or `u64`
(#1841 slice 6b moved every stored timestamp to `AtomicU64Cell`)
and left per-interval sums (`a_ticks`, `el0_ticks`, ...) as report-only
usize counters of bounded differences.

## Design questions (beyond D6), resolved

- The 64-bit type is `AtomicU64` (D32, kernel/arch/arm64/kernel/atomic_u64.tkb):
  one `AtomicWord` on AArch64, selected per architecture by `--arch-dir`, and
  two lock-free words on a 32-bit architecture (D35-1, LogRingHead.tla):
  kernel/arch/riscv/kernel/atomic_u64.tkb (#1601). RV32 has the head
  operations only; `atomic_u64_store` is not defined there, so a store
  caller is a compile error rather than a tearing two-word store
  (maintainer decision 2026-12-20).
- The type is split (#1841 slice 6b, maintainer decision, option C).
  `AtomicU64` is the counter: load, load_since and advance, plus
  `atomic_u64_init` before concurrent use, and no general store, so D35-1
  stays lock-free. `AtomicU64Cell` is a value stored outright and loaded
  whole (timestamps, due times). On AArch64 both are one `AtomicWord`. On
  RV32 the cell is a sequence lock (AtomicU64Cell.tla): the writer takes
  the sequence odd by compare-swap with the local IRQs masked, so several
  writers exclude each other (#1841 slice 6c, maintainer decision
  2026-12-20 (A)), stores lo and hi, and releases the sequence even; a
  reader retries while the sequence is odd or changed. #1921 later adds a
  compiler-checked writer capability to the cell.
- Tick values are `u64` (GitHub issue #1560, which converted the tick rows
  above; Linux keeps cycles and ktime in a u64 as well).
- The log ring's 16-bit sequence is replaced by D32 (H) and D35 (see the
  first table row).

## Space measurement (2026-12-10)

`scripts/space_delta.py` against origin/main, after the profiler period
bound, the crash-trace age ordering and the diagnostic ring walk: QEMU
text 920084 -> 920444 (+360), RPi5 text 4315212 -> 4315540 (+328); data,
BSS, read-only symbols and `usable_ram_start` unchanged. The growth is the
crash-trace copy's head load and age comparisons, the period check, and the
diagnostic ring's past-zero test.

Re-measured against the merge base d9e897ff2 after D32 (H) and D35. These
changes add the 64-bit log head, the seq+state CAS word with the per-slot
owner word, and the trace owner field. Results:

- QEMU: text 919516 -> 920732 (+1216), data +8, BSS 1355776 -> 1368064
  (+12288). `usable_ram_start` moves 0x40230000 -> 0x40238000 (+0x8000).
- RPi5: text 4314356 -> 4315532 (+1176), data +8, BSS +4096.
  `usable_ram_start` moves 0x7e8000 -> 0x7f0000 (+0x8000).

The BSS growth comes from two symbols:

- `kernel_log_owner`: 2048 B, one word for each of the 256 slots.
- `log_ring_trace_cpus`: 32800 -> 40992 B, one owner word for each traced
  event.

Neither is a pool. The memory-map check passes on both kernels. On
AArch64 the head stays one native word: AtomicU64 is an inline wrapper over
AtomicWord, so the head adds no data.
