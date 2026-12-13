------------------------- MODULE Ext2PollReader -------------------------
\* GitHub issue #1647: a poll-mode ext2 reader (openat, close, stat, exec,
\* lseek ...) refused admission by a mutation, on the CPU the mutation's
\* drain writer is pinned to. Before the #1626 flip the kernel is not
\* preemptible at EL1, so the CPU changes hands only when the process on it
\* blocks. PREEMPTIBLE = TRUE is the #1626 flip: a tick may also switch the
\* reader out anywhere outside the run lock (Preempt), and it is fair to the
\* tick (WF on Preempt), since the timer keeps firing.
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
    BLOCK_ON_REFUSAL,
    \* @type: Bool;
    PREEMPTIBLE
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
    wakeDue,
    \* @type: Str;
    resume      \* where a preempted reader goes on: its step when switched out
vars == <<cpu, writer, reader, inFlight, wakeDue, resume>>

Init ==
    /\ cpu = "reader"
    /\ writer = "drain"
    /\ reader = "enter"
    /\ inFlight = TRUE
    /\ wakeDue = FALSE
    /\ resume = "none"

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
    /\ UNCHANGED <<cpu, inFlight, wakeDue, resume>>

\* WaitInterrupt: wfe on the same CPU, then dispatch the syscall again.
WaitInterrupt ==
    /\ cpu = "reader"
    /\ reader = "wfe"
    /\ reader' = "enter"
    /\ UNCHANGED <<cpu, writer, inFlight, wakeDue, resume>>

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
    /\ UNCHANGED <<writer, inFlight, wakeDue, resume>>

\* The idle CPU starts a Ready process.
Schedule ==
    /\ cpu = "idle"
    /\ \/ /\ writer = "ready"
          /\ cpu' = "writer"
          /\ UNCHANGED <<reader, resume>>
       \/ /\ reader = "ready"
          /\ cpu' = "reader"
          /\ reader' = "enter"
          /\ UNCHANGED resume
       \/ /\ reader = "preempted"
          /\ cpu' = "reader"
          /\ reader' = resume
          /\ resume' = "none"
    /\ UNCHANGED <<writer, inFlight, wakeDue>>

\* The writer runs its drained mutation and gives the guard back.
Release ==
    /\ cpu = "writer"
    /\ writer = "ready"
    /\ writer' = "released"
    /\ inFlight' = FALSE
    /\ wakeDue' = TRUE
    /\ UNCHANGED <<cpu, reader, resume>>

\* kernel_process_ext2_wake(Ext2Mutation), then the writer leaves the CPU.
Wake ==
    /\ cpu = "writer"
    /\ wakeDue
    /\ wakeDue' = FALSE
    /\ writer' = "done"
    /\ reader' = IF reader = "blocked" THEN "ready" ELSE reader
    /\ cpu' = "idle"
    /\ UNCHANGED <<inFlight, resume>>

\* PREEMPTIBLE: a tick switches the running reader out between its steps
\* (never inside PublishBlocked, which holds the run lock), leaving it Ready
\* to go on where it was. A tick switches only to a Ready successor; with
\* none it returns to the reader, which is no step at all.
Preempt ==
    /\ PREEMPTIBLE
    /\ cpu = "reader"
    /\ reader \in {"enter", "wfe", "publish"}
    /\ writer = "ready"
    /\ resume' = reader
    /\ reader' = "preempted"
    /\ cpu' = "writer"
    /\ UNCHANGED <<writer, inFlight, wakeDue>>

Next == TryEnter \/ WaitInterrupt \/ PublishBlocked \/ Schedule \/ Release \/ Wake
    \/ Preempt
Spec == Init /\ [][Next]_vars /\ WF_vars(Next) /\ WF_vars(Preempt)

NoReleasedSleeper == (~inFlight /\ ~wakeDue) => reader # "blocked"
Safety == NoReleasedSleeper
WriterFinishes == <>(writer = "done")
ReaderAdmitted == <>(reader = "counted")

CInitFixed == BLOCK_ON_REFUSAL = TRUE /\ PREEMPTIBLE = FALSE
CInitSpin == BLOCK_ON_REFUSAL = FALSE /\ PREEMPTIBLE = FALSE
CInitPreemptible == BLOCK_ON_REFUSAL = TRUE /\ PREEMPTIBLE = TRUE
CInitSpinPreemptible == BLOCK_ON_REFUSAL = FALSE /\ PREEMPTIBLE = TRUE

=============================================================================
