# Virtio used-slot preemption span

Each take or park enters a counted preemption span before acquiring the
used-slot TaskMutex. The returned linear guard borrows the span. The
slot transfers the parked owner before the mutex is released and the
span ends. Callers receive the owner after this sequence. DMA prepare,
cache publication and completion waits are outside this span.

Both production targets build. Moving the span end before release in
the maintained take body causes the compiler to reject consumption
while the derived guard is live. The linked QEMU take and park each
increment the count, acquire, transfer the slot contents, release the
mutex and decrement the count in that order. The native Virtio transmit
and reply fixtures check span balance at completion wait and teardown
and match their maintained outputs.

Compared with `59dc935ba`, the production links each add 64 bytes of
text and read-only data. Data, BSS and usable RAM start are unchanged.
The allocation workload and slot storage are unchanged. These checks
do not measure how long preemption stays disabled on hardware.

## Packet and block receive slots

The packet pool and retained receive handoff now use the same
scope. The retained handoff reads or updates its reservation under
the same lock as before. Each path drops the lock before ending
the span. For block I/O, the fixed owner slots for receive, request
and transmit use the span only while taking or parking their owner.
Completion wait and cache synchronization retain their prior placement.

The QEMU compiler rejects ending the span with a live guard at both
the retained packet handoff and the fixed block receive slot. Both
targets build, and the native transmit and reply fixtures match
their expected outputs. The reviewed receive and block model
correspondence stamps refer to the same update boundaries.

Compared with `9d65cadf5`, the QEMU and RPi5 links increase by 336
and 96 bytes of text and read-only data, respectively. The retained
Virtio net handoff is linked only in the QEMU image. Data, BSS and
usable RAM start are unchanged on both platforms.
