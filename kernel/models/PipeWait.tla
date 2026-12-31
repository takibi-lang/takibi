----------------------------- MODULE PipeWait ------------------------------
EXTENDS Integers

(***************************************************************************)
(* A pipe's reader and writer on two CPUs (GitHub issue #1042).            *)
(*                                                                         *)
(* The writer makes one write of each size in Writes and closes its end;   *)
(* the reader reads until end of file, any number of the buffered bytes at *)
(* a time. The pipe holds CAP bytes. A write of at most ATOMIC bytes waits *)
(* until all of it fits; a larger one puts what fits once that is ATOMIC   *)
(* bytes, and goes on after a wait where it stopped (GitHub issue #1625).  *)
(* A look at the pipe is one critical section under the pipe's lock. One   *)
(* that must wait names the pipe in its process record and sets the pipe's *)
(* waiting flag (pipe_put_waiting), and then publishes Blocked in a later  *)
(* critical section under the run lock.                                    *)
(*                                                                         *)
(* Three changes end a wait: a byte into the empty pipe and the write      *)
(* end's close, for the reader, and the room reaching ATOMIC bytes, for    *)
(* the writer. Such a change reads and clears the waiting flag under the   *)
(* pipe lock, and when it was set walks the process records under the run  *)
(* lock (pipe_put_changed, kernel_process_pipe_wake): each record naming   *)
(* the pipe loses the name, and one Blocked on it becomes runnable and     *)
(* looks again. Another change leaves the flag alone.                      *)
(*                                                                         *)
(* NAMED_UNDER_LOCK = FALSE names the pipe after the pipe lock is let go,  *)
(* in a section of its own: a change between the look and the name finds   *)
(* the flag clear and wakes nobody. RECHECK = FALSE is a Blocked           *)
(* publication that does not ask whether a wake already took the name: a   *)
(* change between the name and the block clears it while the waiter is     *)
(* still Running, and it then sleeps. FLAG_KEPT = FALSE lets every change  *)
(* clear the flag, also one that wakes nobody, as a writev of nothing did  *)
(* (GitHub issue #2270). TLC must find NoLostWakeup violated by each.      *)
(*                                                                         *)
(* POLL = TRUE makes the reader a ppoll-then-read loop (GitHub issue #638 *)
(* R2, maintainer D31): its scan reads the pipe's state without the pipe   *)
(* lock, as Linux's pipe_poll, from a word every change publishes inside   *)
(* its critical section, so between sections the word is the state. A     *)
(* scan that finds the pipe ready reads; one that finds it not ready takes *)
(* the locked look, whose wait branch is ReaderLook's (the poll wait names *)
(* the pipe under the lock). POLL_RECHECK = FALSE trusts the lockless scan *)
(* and names the pipe in a section of its own: TLC must find NoLostWakeup  *)
(* violated.                                                               *)
(*                                                                         *)
(* Bytes are a count, not data: the ring's order is the user copy's, under *)
(* the same lock, and no wait depends on it.                               *)
(*                                                                         *)
(* kernel/models/README.md maps each action to the functions it abstracts. *)
(***************************************************************************)

CONSTANTS
    \* @type: Bool;
    NAMED_UNDER_LOCK,
    \* @type: Bool;
    RECHECK,
    \* @type: Bool;
    POLL,
    \* @type: Bool;
    POLL_RECHECK,
    \* @type: Bool;
    FLAG_KEPT

CAP == 4
ATOMIC == 2
\* The sizes of the writes, and their sum.
\* @type: Int -> Int;
Writes == [n \in 1..3 |-> IF n = 1 THEN 1 ELSE IF n = 2 THEN 6 ELSE 2]
ITEMS == 9
Procs == {"r", "w"}
\* Where the reader starts each call: the ppoll scan, or the read itself.
RStart == IF POLL THEN "poll" ELSE "look"
\* @type: (Str) => Str;
Start(p) == IF p = "r" THEN RStart ELSE "look"

VARIABLES
    \* @type: Int;
    buf,         \* bytes buffered, 0 .. CAP
    \* @type: Int;
    call,        \* the writer's write, 1 .. 3, and 4 after the last one
    \* @type: Int;
    left,        \* bytes of it still to put
    \* @type: Int;
    got,         \* bytes the reader has read
    \* @type: Bool;
    writerOpen,  \* the write end is open
    \* @type: Bool;
    waiting,     \* the pipe's waiting flag
    \* @type: Str -> Bool;
    named,       \* per process: its record's pipe_wait names this pipe
    \* @type: Str -> Str;
    pc           \* per process: "poll" | "look" | "decided" | "named" | "asleep" |
                 \* "walk" | "done"

vars == <<buf, call, left, got, writerOpen, waiting, named, pc>>

Init ==
    /\ buf = 0
    /\ call = 1
    /\ left = Writes[1]
    /\ got = 0
    /\ writerOpen = TRUE
    /\ waiting = FALSE
    /\ named = [p \in Procs |-> FALSE]
    /\ pc = [p \in Procs |-> Start(p)]

----------------------------------------------------------------------------
(* Actions *)

\* After a change: walk only when it ends a wait and somebody waited, else
\* carry on.
\* @type: (Str, Str, Bool) => Bool;
Changed(p, next, ends) ==
    /\ pc' = [pc EXCEPT ![p] = IF ends /\ waiting THEN "walk" ELSE next]
    /\ waiting' = IF ends \/ ~FLAG_KEPT THEN FALSE ELSE waiting

\* pipe_writable.
\* @type: (Int) => Bool;
Writable(held) == CAP - held >= ATOMIC

\* The look that must wait: name the pipe now (under the lock) or decide
\* only, and name it in a later section.
\* @type: (Str) => Bool;
MustWait(p) ==
    IF NAMED_UNDER_LOCK
      THEN /\ named' = [named EXCEPT ![p] = TRUE]
           /\ waiting' = TRUE
           /\ pc' = [pc EXCEPT ![p] = "named"]
      ELSE /\ pc' = [pc EXCEPT ![p] = "decided"]
           /\ UNCHANGED <<named, waiting>>

\* A read under the pipe lock: take bytes, read end of file, or wait.
ReaderLook ==
    /\ pc["r"] = "look"
    /\ UNCHANGED <<call, left, writerOpen>>
    /\ IF buf > 0
         THEN \E n \in 1..CAP :
                /\ n <= buf
                /\ buf' = buf - n
                /\ got' = got + n
                /\ Changed("r", RStart, ~Writable(buf) /\ Writable(buf - n))
                /\ UNCHANGED named
         ELSE IF ~writerOpen
           THEN /\ pc' = [pc EXCEPT !["r"] = "done"]
                /\ UNCHANGED <<buf, got, waiting, named>>
           ELSE /\ MustWait("r")
                /\ UNCHANGED <<buf, got>>

\* pipe_write_amount.
Amount ==
    IF left <= CAP - buf THEN left
      ELSE IF left <= ATOMIC \/ ~Writable(buf) THEN 0
        ELSE CAP - buf

\* A write under the pipe lock: put bytes, or wait for room; after the last
\* write, close the write end (pipe_end_close).
WriterLook ==
    /\ pc["w"] = "look"
    /\ UNCHANGED got
    /\ IF call > 3
         THEN /\ writerOpen' = FALSE
              /\ Changed("w", "done", TRUE)
              /\ UNCHANGED <<buf, call, left, named>>
         ELSE IF Amount > 0
           THEN /\ buf' = buf + Amount
                /\ call' = IF left = Amount THEN call + 1 ELSE call
                /\ left' = IF left # Amount THEN left - Amount
                             ELSE IF call < 3 THEN Writes[call + 1] ELSE 0
                /\ Changed("w", "look", buf = 0)
                /\ UNCHANGED <<writerOpen, named>>
           ELSE /\ MustWait("w")
                /\ UNCHANGED <<buf, call, left, writerOpen>>

\* syscall_poll_fd_ready's lockless look (pipe_poll_state): ready goes to
\* the read; not ready goes to the locked look (syscall_pipe_poll_wait),
\* or, in the control, straight to a name outside the lock.
PollScan ==
    /\ pc["r"] = "poll"
    /\ pc' = [pc EXCEPT !["r"] =
                IF buf > 0 \/ ~writerOpen \/ POLL_RECHECK THEN "look" ELSE "decided"]
    /\ UNCHANGED <<buf, call, left, got, writerOpen, waiting, named>>

\* NAMED_UNDER_LOCK = FALSE only: the name, after the pipe lock is gone.
\* @type: (Str) => Bool;
Name(p) ==
    /\ pc[p] = "decided"
    /\ named' = [named EXCEPT ![p] = TRUE]
    /\ waiting' = TRUE
    /\ pc' = [pc EXCEPT ![p] = "named"]
    /\ UNCHANGED <<buf, call, left, got, writerOpen>>

\* kernel_process_block_current under the run lock: publish Blocked, or,
\* with RECHECK, rerun the call when a wake already took the name
\* (kernel_process_block_would_miss).
\* @type: (Str) => Bool;
Block(p) ==
    /\ pc[p] = "named"
    /\ pc' = [pc EXCEPT ![p] = IF RECHECK /\ ~named[p] THEN Start(p) ELSE "asleep"]
    /\ UNCHANGED <<buf, call, left, got, writerOpen, waiting, named>>

\* kernel_process_pipe_wake under the run lock: every record naming the pipe
\* loses the name, and one Blocked on it looks again.
\* @type: (Str) => Bool;
Walk(p) ==
    /\ pc[p] = "walk"
    /\ named' = [q \in Procs |-> FALSE]
    /\ pc' = [q \in Procs |->
                IF q = p
                  THEN (IF p = "w" /\ ~writerOpen THEN "done" ELSE Start(p))
                  ELSE IF named[q] /\ pc[q] = "asleep" THEN Start(q) ELSE pc[q]]
    /\ UNCHANGED <<buf, call, left, got, writerOpen, waiting>>

\* Both finished: nothing left to do.
Finished ==
    /\ pc["r"] = "done" /\ pc["w"] = "done"
    /\ UNCHANGED vars

Next ==
    \/ PollScan
    \/ ReaderLook
    \/ WriterLook
    \/ \E p \in Procs : Name(p) \/ Block(p) \/ Walk(p)
    \/ Finished

Fairness ==
    /\ WF_vars(PollScan)
    /\ WF_vars(ReaderLook)
    /\ WF_vars(WriterLook)
    /\ \A p \in Procs : WF_vars(Name(p)) /\ WF_vars(Block(p)) /\ WF_vars(Walk(p))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ buf \in 0..CAP
    /\ call \in 1..4
    /\ left \in 0..6
    /\ got \in 0..ITEMS
    /\ \A p \in Procs : pc[p] \in {"poll", "look", "decided", "named", "asleep", "walk", "done"}

\* A sleeper beside what it waits for -- a byte or end of file for the
\* reader, ATOMIC bytes of room for the writer -- is still named, and the
\* other side is on its way to the walk that wakes it.
NoLostWakeup ==
    /\ (pc["r"] = "asleep" /\ (buf > 0 \/ ~writerOpen))
           => (named["r"] /\ pc["w"] = "walk")
    /\ (pc["w"] = "asleep" /\ Writable(buf))
           => (named["w"] /\ pc["r"] = "walk")

\* Every byte written is read, then end of file.
AllRead == <>(pc["r"] = "done" /\ got = ITEMS)

----------------------------------------------------------------------------
(* Constant initializers for Apalache (TLC reads the .cfg files instead). *)

CInitFixed == NAMED_UNDER_LOCK = TRUE /\ RECHECK = TRUE /\ POLL = FALSE /\ POLL_RECHECK = TRUE /\ FLAG_KEPT = TRUE
CInitUnlocked == NAMED_UNDER_LOCK = FALSE /\ RECHECK = TRUE /\ POLL = FALSE /\ POLL_RECHECK = TRUE /\ FLAG_KEPT = TRUE
CInitNoRecheck == NAMED_UNDER_LOCK = TRUE /\ RECHECK = FALSE /\ POLL = FALSE /\ POLL_RECHECK = TRUE /\ FLAG_KEPT = TRUE
CInitPoll == NAMED_UNDER_LOCK = TRUE /\ RECHECK = TRUE /\ POLL = TRUE /\ POLL_RECHECK = TRUE /\ FLAG_KEPT = TRUE
CInitFlagLost == NAMED_UNDER_LOCK = TRUE /\ RECHECK = TRUE /\ POLL = FALSE /\ POLL_RECHECK = TRUE /\ FLAG_KEPT = FALSE
CInitPollNoRecheck == NAMED_UNDER_LOCK = TRUE /\ RECHECK = TRUE /\ POLL = TRUE /\ POLL_RECHECK = FALSE /\ FLAG_KEPT = TRUE

=============================================================================
