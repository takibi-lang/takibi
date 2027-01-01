# Event waiting on RISC-V and AMD64 (GitHub issue #85)

Design note. It states the
contract the kernel gets from `interrupt_wait()` / `interrupt_notify()` on
arm64, maps it to RISC-V and AMD64 with a lost-wakeup argument for each,
and lists what a RISC-V arch layer must provide.

## 1. The arm64 contract the kernel relies on

Lowering today (`lib/llvm_gen.ml`): `interrupt_wait()` is `WFE`,
`interrupt_notify()` is `SEV`; on riscv32 (2.2) and an AMD64 kernel target
(3) they are calls. Other targets are refused at type checking (#1557). The idle loops use `wfi()` directly
(`cpu_wait_for_interrupt()` on the unlanded #1551 branch).

The properties callers depend on:

- C1 Retained wake. Each core has a one-bit event register. `SEV` sets it
  on every core; an exception return (`ERET`, so every ISR) sets it on the
  local core. `WFE` returns at once and clears it when set. Hence a notify
  or an interrupt that lands between the caller's last false predicate
  read and the `WFE` is not lost.
- C2 Spurious returns are allowed. Every caller is a wake-and-recheck loop
  or returns to a caller that rechecks (`usb_xhci.tkb` event loop,
  `virtio_net.tkb`/`rp1_gem` `net_rx_wait()`, `gem_tx_wait.tkb`,
  `user_entry.S` `.Lsyscall_wait_interrupt` which re-dispatches the
  syscall).
- C3 Interrupts are enabled while waiting, so the publishing ISR runs on
  the waiting core (`user_entry.S` clears DAIF.I on syscall entry, #187).
- C4 Notify is broadcast, but no tick notifies (#1675). A waiter wakes at
  least once per tick of its own core (C3), and no caller counts wakes as
  time: `usb_xhci.tkb`'s `usb_await_event` measures `timeout_ms` tick
  periods on the counter, as `gem_tx_wait` and `virtio_net_tx_wait`
  measure their deadlines.

The scheduler's own lost-wakeup safety does not depend on the
instruction: `kernel_process_block_current` (kernel/kernel/process.tkb,
#667) publishes Blocked under `process_run_lock`, which masks interrupts,
and every waker takes the same lock, so a wake either sees Blocked or the
blocker's recheck sees the wake. The arch wait only decides when an idle
core next looks; with `wfi` and interrupts enabled its worst case is one
tick of latency, never a lost wake.

## 2. RISC-V mapping

Privileged spec facts used:

- `wfi` is a hint: it may be a no-op. It resumes when any interrupt is
  pending and enabled in `sie`, regardless of `sstatus.SIE`; with SIE
  clear the trap is not taken and execution continues after `wfi`.
- There is no event register and no `wfe`/`sev`. Cross-hart wakes are IPIs
  (SBI `sbi_send_ipi`, ACLINT SSWI, or AIA IMSIC), latched in `sip.SSIP`
  until cleared.
- Zawrs (optional): `wrs.nto` / `wrs.sto` stall until the reservation set
  by a prior `lr` is invalidated by a store, an interrupt is pending, or
  (sto) a short timeout; both may also return early.

### 2.1 Idle `wfi` (secondary idle, ToIdle paths)

Direct map. Race argument: the scheduler protocol (section 1) carries
correctness; any device or tick interrupt enabled in `sie` ends `wfi`. A
no-op `wfi` only turns the idle loop into a poll. No change needed.

### 2.2 `interrupt_wait()` / `interrupt_notify()` without Zawrs

A bare `wfi` breaks C1: an ISR that runs between the predicate read and
`wfi` publishes, returns, and the hart sleeps until an unrelated
interrupt (bounded by the tick, but the lost wake #85 forbids).

Required lowering, a software event register per hart:

```
interrupt_notify():  fence rw,rw                        (the caller's predicate first)
                     for each hart h: event[h] = 1
                     fence rw,rw
                     SSWI to every hart whose sleeping[h] == 1
trap return path:    event[self] = 1                    (mirrors ERET)
interrupt_wait():    read and clear sstatus.SIE
                     sleeping[self] = 1 ; fence rw,rw
                     if event[self] == 0: wfi
                     sleeping[self] = 0
                     event[self] = 0 ; fence rw,rw
                     put sstatus.SIE back               (pending trap taken here)
```

`kernel/models/EventWait.tla` checks this sequence with a store buffer per
hart, and one control without each part. Three points differ from the first
version of this note (2026-12-23):

- The fence after the clear of `event`. Without it the caller's next look at
  its predicate can pass the clear: a notify in between sets `event` and
  finds `sleeping` 0, and the late clear then erases it.
- The fence at the start of the notify, for the same reason on the other
  side: a waiter must not consume the event and still miss the predicate.
- SIE is put back as it was found, not set: a caller may wait with
  interrupts masked (the park loops).

The IPI is the ACLINT SSWI (D58).

`kernel/arch/riscv/kernel/event_wait.tkb` implements it as `arch_event_wait`
and `arch_event_notify`; its header says how one SSWI serves both a notify
and a stop. On riscv32 the compiler turns each call of the two builtins into
a call of these functions (`lib/event_call.ml`), and refuses a program that
does not define them.

Lost-wakeup argument: (a) a local ISR before the mask sets `event[self]`
on its return, so the check skips `wfi`; (b) a local interrupt after the
mask stays pending in `sip` and `wfi` resumes at once; (c) a remote notify
is Dekker-ordered against the waiter: the waiter stores `sleeping` then
loads `event`, the notifier stores `event` then loads `sleeping`, both
with full fences, so either the waiter sees the event or the notifier
sees the sleeper and its IPI stays latched in `sip.SSIP`; (d) a notify
that sets `event` before the waiter clears it stored its predicate earlier
still, and the waiter looks at the predicate after the clear. Spurious
returns (C2) remain allowed; a no-op `wfi` degrades to polling.

C4 on RISC-V: no tick sends an IPI. Each hart's own Sstc timer interrupt
ends its `wfi` (C3), and since #1675 no caller counts wakes as time, on
either architecture.

### 2.3 With Zawrs

`wrs.nto` replaces `wfi` only for waits on a known memory word:
`lr.w t, event[self]; bnez t, done; wrs.nto`. The reservation is taken
before the check, so a remote store after it cancels the stall; no IPI and
no `sleeping` mask are needed for cross-hart notify. Device interrupts
still end the stall because they are pending. Zawrs is an optimisation
of 2.2, not a replacement: harts without it use 2.2 unchanged.

## 3. AMD64 mapping

- `hlt` with the `sti` shadow: `cli; check event[self]; sti; hlt`. `sti`
  delays interrupt recognition by one instruction, so an interrupt that
  arrives after the check is delivered after `hlt` starts and wakes it.
  The same software event register and Dekker sleeping mask as 2.2 give
  C1; remote notify is a fixed-vector IPI via the local APIC.
- `hlt` does not end for a pending interrupt while IF is clear, unlike
  `wfi`. So the wait sets IF, and a caller must not be masked:
  `arch_event_wait` declares `requires_irq_unmasked`, which the compiler
  demands of it (2026-12-28). riscv32 accepts a masked caller.
- The pair is the instruction builtin `sti_hlt`, and no builtin is `hlt`
  alone, so no source can halt after a separate `sti`.
- `monitor/mwait` (ring 0): `monitor &event[self]; check; mwait`. A store
  to the monitored line after `monitor` wakes `mwait`, as does an
  interrupt; the argument matches Zawrs. Optional; `hlt` is the baseline.

`kernel/models/EventWait.tla` checks this form as variant `hltfixed`; variant
`hltsplit` makes `sti` and `hlt` two steps and loses a wake.

`kernel/arch/amd64/kernel/event_wait.tkb` implements the one-CPU part: the
event word, set by a notify and by every trap return. The sleeping mask, its
fences and the IPI are for a second CPU, which AMD64 does not start yet; the
model's "remote" runs cover them. The AMD64 boot image checks the wait
(`make amd64-boot-qemu`), and the same target shows that each of its cases
refuses a planted defect.

## 4. What the RISC-V arch layer must provide

1. `cpu_wait_for_interrupt()` = `wfi` (#1551 API).
2. Per-hart `event` and `sleeping` words, and a trap-return hook that sets
   `event[self]`.
3. A cross-hart IPI primitive (SBI or ACLINT/IMSIC) and its handler, which
   only clears `sip.SSIP` (the event is already set by trap return).
4. The 2.2 sequences as the `interrupt_wait` / `interrupt_notify`
   lowering, either inline in `lib/llvm_gen.ml` or as calls into arch
   functions; optional Zawrs fast path behind a build flag.
5. Interrupts enabled across syscall handling that can wait (C3), like
   `user_entry.S` on arm64.

## 5. Uses that need a different lowering

| Use | arm64 today | RISC-V / AMD64 |
|---|---|---|
| `user_entry.S` `.Lsyscall_wait_interrupt` | hand-written `wfe` | the 2.2 sequence in that arch's entry asm |
| `virtio_net.tkb` `net_rx_wait()` check-then-wait | relies on C1 | correct under 2.2 unchanged |
| `usb_xhci.tkb`, `rp1_gem`, `gem_tx_wait.tkb` | RPi5 only | not ported (platform-specific) |
| `test_driver.tkb` notifies | `SEV` | 2.2 notify |
| `exception_evidence.tkb` `while (true) { interrupt_wait(); }` | park | `cpu_wait_for_interrupt()` loop is enough |

## 6. Decision

Builtin semantics. Options:

- A. Keep `interrupt_wait()` / `interrupt_notify()` as they are and give
  them the software event register lowering (2.2 / 3). Language and
  callers unchanged; C1-C4 hold on every target. Cost: an IPI path and two
  per-hart words.
- B. Add an address-based builtin (`wait_on_word(&w, old)`) lowered to
  Zawrs / `monitor/mwait` / `WFE`+`LDXR`. Changes the language and every
  caller; better for heavy cross-core waits.
- C. Narrow `interrupt_wait()` to "wakes on a local interrupt only" and
  drop broadcast notify. Changes semantics (C4) and needs a predicate
  inside the masked region, which the builtin cannot express.

Recommendation: A. It is the only option that changes no language
semantics, and B can be added later as an optimisation if a measured
cross-core wait needs it. The trap-return-sets-event rule should be
written into the builtin's documentation as part of its contract, since
arm64 already provides it implicitly through `ERET`.
