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
  bits on both architectures; these are class (3) and wait for the tick type
  of GitHub issue #1560.

## Production cells that need a decision or a change

| Cell | File | Class | Wrap window / bound | Verdict |
|---|---|---|---|---|
| `kernel_log_slots[]` state word `seq << 16 \| cpu << 8 \| span << 4 \| state` | kernel/printk/log.tkb | packed word + compared sequence | seq keeps 16 bits on RV32. Order: `kernel_log_previous_done` requires occupant seq < claimer seq. Identity: `kernel_log_slot_view` and the reader's recheck require word seq == seq. The identity window is the number of records written while one reader copies one record; the reader runs in syslog(2), may be switched out, so the window has no bound. The order window is the age of a slot's occupant; a slot that keeps being skipped behind a stalled Reserved slot has no bound either. | **no bound: stop** |
| `kernel_log_head`, `kernel_log_last_discarded` | kernel/printk/log.tkb | compared sequence | head - KERNEL_LOG_SLOT_COUNT etc. are distances to the current head, bounded by the ring; but they feed the 16-bit slot seq above | follows the slot word |
| `kernel_log_ticks[]`, `kernel_log_boot_tick` | kernel/printk/log.tkb | tick | 64-bit counter | tick (#1560) |
| `tag` of log_ring_trace events: `... \| ordinal << 16 \| delta << 32` | kernel/printk/log_ring_trace.tkb | packed word | delta is lost entirely on RV32 | owned by #1559 (decision D13 item 2) |
| `profile_session_settings`: `period << 5 \| depth` | kernel/kernel/profile_session.tkb | packed word | period is user input, checked to lie in 1000..PROFILE_PERIOD_MAX (2^26 - 1); a static_assert ties the maximum to the 27 bits a 32-bit word leaves | bounded (arm64 now refuses larger periods with EINVAL) |
| `kernel_crash_trace_sequence` | kernel/kernel/process.tkb | compared sequence | the crash-trace copy reads the global head once and orders records by age = head - committed modulo the word; a record more than 2^31 - 1 (RV32) behind is dropped as too old to order, since an idle core's segment has no age bound | wrap-aware (bound by construction) |
| `kernel_crash_trace_reset_generation` | kernel/kernel/process.tkb | compared sequence (identity, odd = resetting) | compared for equality across one snapshot; the window is resets during one snapshot, which runs while the machine stops | bounded (< 2^31 resets per snapshot) |
| `protocol_trace_sequence` | kernel/kernel/protocol_trace.tkb | compared sequence | reset to 0 at each trace start; bounded by the trace's own row count | bounded |
| `diagnostic_trace_next[]` | kernel/lib/diagnostic_ring.tkb | compared sequence | the copy reads `next` once and walks the EVENTS sequences ending at it, modulo the word: distance at most EVENTS - 1 by construction; positions past zero (before the first fill, or the last records before a wrap) are kept when they match and otherwise skipped | wrap-aware (bound by construction) |
| `profile_session_epoch`, `synced_epoch` | kernel/kernel/profile_session.tkb | compared sequence (identity) | one increment per start/stop; a core compares its synced copy for equality. Identity is wrong only after exactly 2^32 sessions between two syncs of one core | bounded in practice; needs a written bound |
| `kernel_world_stop.generation`/`requested`/`ack[]` | kernel/lib/occupancy.tkb | saturating + identity | `previous == ~0` returns Busy; identity compares only the current generation | correct at 32 bits (2^32 world stops) |
| `kernel_process_trace_omit_events` (`1 << event`) | kernel/kernel/process.tkb | packed word (bit set) | needs every event number < 32 | check the event count |
| `participants` (`1 << core`) | kernel/lib/occupancy.tkb | packed word (cpu mask) | KERNEL_MAX_CORES <= 32 | bounded |
| `terminal_flow_controls` (`b26 << 8 \| b25`) | kernel/drivers/serial/terminal.tkb | packed word | 16 bits | bounded |
| `kernel_process_itimer_due`, `kernel_process_tick_wake_due[]`, `..._tick_now[]`, `..._tick_before[]` | kernel/kernel/process.tkb | tick | deadlines | tick (#1560) |
| `tcp_retx_due_at` | kernel/net/tcp.tkb | tick | deadline | tick (#1560) |
| `profile_session_started`/`stopped`, irqsoff `opened`/`longest` | kernel/kernel/profile_session.tkb | tick | timestamps and one interval | tick (#1560); `longest` is a bounded difference |
| `virtio_blk_completion_total_ticks`, `..._max_ticks`, `kernel_log_tx_spin_ticks` | kernel/drivers/block/virtio_blk.tkb, kernel/printk/log.tkb | tick sum | lifetime sums of tick differences: report-only, but 2^32 ticks of waiting is minutes on a 10 MHz RV32 timer | report-only counter: printed modulo 2^32 (maintainer decision, 2026-12-10); `_max_ticks` is one bounded difference |
| `secondary_tick_count[]` | kernel/arch/arm64/kernel/secondary.tkb | report-only counter | arm64-only file | arm64-only |

The remaining production counters (`*_count`, `*_missing_count`,
`*_timeouts`, `*_submissions`, `tcp_completed_*`, `kernel_log_discarded`,
`kernel_log_commit_lost`, `kernel_log_tx_bytes`, `uart_user_write_*`,
`slot_pool_waits`, `irq_counts`, the profile sample counters and the
`*_irq_taken`/`*_irq_turn` affinity counters) are report-only counters.
Every tick-valued cell in `*_evidence.tkb`, `stall_probe.tkb` and
`kernel/tests/` is a tick and moves with #1560's sites.

## Open design questions (beyond D6)

- The two-word seqlock type has to be one `AtomicWord` on 64-bit targets to
  keep arm64 code and layout unchanged, and two words with a sequence on
  32-bit targets. The language has no per-target type or file selection
  (decision D12 for #1561 is open), so either the type is two words on
  every target (arm64 layout and code change), or it waits for D12.
- Its value type is the 64-bit tick type of GitHub issue #1560; its
  callers are the tick sites that issue converts.
- The log ring has no wrap window at 16 bits. Options: store the lap
  number instead of the sequence, move the
  sequence to its own word next to the state word (a second CAS target, a
  protocol and model change in kernel/models/LogRing.tla), or bound the
  reader by masking interrupts and preemption on RV32 (D6 (4)).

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
