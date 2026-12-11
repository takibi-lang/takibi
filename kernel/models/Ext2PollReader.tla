------------------------- MODULE Ext2PollReader -------------------------
\* GitHub issue #1647: a poll-mode ext2 reader (openat, close, stat, exec,
\* lseek ...) refused admission by a mutation, on the CPU the mutation's
\* drain writer is pinned to. The kernel is not preemptible at EL1 (#1626),
\* so the CPU changes hands only when the process on it blocks.
\*
\* One CPU, one writer that holds the mutation Blocked in Ext2ReaderDrain,
\* one reader that is Running on the CPU. The refused reader's admission
\* drops its count as the last reader and makes the writer Ready.
\* BLOCK_ON_REFUSAL = FALSE is the kernel before #1647: the syscall answers
\* WaitInterrupt, whose wfe-and-redispatch never leaves the CPU, so the
\* Ready writer never runs and never ends the mutation (TLC: temporal).
\* BLOCK_ON_REFUSAL = TRUE publishes the reader Blocked in
\* Ext2ReaderAdmission after rechecking the mutation under the run lock;
\* the switch runs the writer, whose release wakes the reader.
CONSTANT
    \* @type: Bool;
    BLOCK_ON_REFUSAL
VARIABLES
    \* @type: Str;
    cpu,
    \* @type: Str;
    writer,
    \* @type: Str;
    reader,
    \* @type: Bool;
    inFlight,
    \* @type: Bool;
    wakeDue
vars == <<cpu, writer, reader, inFlight, wakeDue>>

Init ==
    /\ cpu = "reader"
    /\ writer = "drain"
    /\ reader = "enter"
    /\ inFlight = TRUE
    /\ wakeDue = FALSE

\* Admission: count, see the mutation, drop the count as the last reader and
\* wake the drain waiter, then choose how to wait.
TryEnter ==
    /\ cpu = "reader"
    /\ reader = "enter"
    /\ IF inFlight
       THEN /\ writer' = IF writer = "drain" THEN "ready" ELSE writer
            /\ reader' = IF BLOCK_ON_REFUSAL THEN "publish" ELSE "wfe"
       ELSE /\ reader' = "counted"
            /\ UNCHANGED writer
    /\ UNCHANGED <<cpu, inFlight, wakeDue>>

\* WaitInterrupt: wfe on the same CPU, then dispatch the syscall again.
WaitInterrupt ==
    /\ cpu = "reader"
    /\ reader = "wfe"
    /\ reader' = "enter"
    /\ UNCHANGED <<cpu, writer, inFlight, wakeDue>>

\* Blocked publication under the run lock; the recheck closes the window
\* against a release that came after TryEnter. The same critical section
\* takes the next Ready process of this CPU, or leaves it idle.
PublishBlocked ==
    /\ cpu = "reader"
    /\ reader = "publish"
    /\ IF ~inFlight
       THEN /\ reader' = "enter"
            /\ UNCHANGED cpu
       ELSE /\ reader' = "blocked"
            /\ cpu' = IF writer = "ready" THEN "writer" ELSE "idle"
    /\ UNCHANGED <<writer, inFlight, wakeDue>>

\* The idle CPU starts a Ready process.
Schedule ==
    /\ cpu = "idle"
    /\ \/ /\ writer = "ready"
          /\ cpu' = "writer"
          /\ UNCHANGED reader
       \/ /\ reader = "ready"
          /\ cpu' = "reader"
          /\ reader' = "enter"
    /\ UNCHANGED <<writer, inFlight, wakeDue>>

\* The writer runs its drained mutation and gives the guard back.
Release ==
    /\ cpu = "writer"
    /\ writer = "ready"
    /\ writer' = "released"
    /\ inFlight' = FALSE
    /\ wakeDue' = TRUE
    /\ UNCHANGED <<cpu, reader>>

\* kernel_process_ext2_wake(Ext2Mutation), then the writer leaves the CPU.
Wake ==
    /\ cpu = "writer"
    /\ wakeDue
    /\ wakeDue' = FALSE
    /\ writer' = "done"
    /\ reader' = IF reader = "blocked" THEN "ready" ELSE reader
    /\ cpu' = "idle"
    /\ UNCHANGED inFlight

Next == TryEnter \/ WaitInterrupt \/ PublishBlocked \/ Schedule \/ Release \/ Wake
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

NoReleasedSleeper == (~inFlight /\ ~wakeDue) => reader # "blocked"
Safety == NoReleasedSleeper
WriterFinishes == <>(writer = "done")
ReaderAdmitted == <>(reader = "counted")

CInitFixed == BLOCK_ON_REFUSAL = TRUE
CInitSpin == BLOCK_ON_REFUSAL = FALSE

=============================================================================
