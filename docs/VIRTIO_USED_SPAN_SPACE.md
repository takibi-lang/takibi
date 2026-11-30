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
