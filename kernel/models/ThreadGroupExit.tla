-------------------------- MODULE ThreadGroupExit --------------------------
(***************************************************************************)
(* GitHub issue #2373: how the threads of one process end. Thread 1 is the *)
(* leader, which gives back what they share (the address space and the     *)
(* descriptors) when it is the last. Any thread may make another, end by   *)
(* itself, or end the whole process; the leader may execve, which ends the *)
(* others and goes on alone.                                               *)
(*                                                                         *)
(* GitHub issue #2599: another thread's execve is left to the leader. The  *)
(* thread marks every thread, itself and the leader too; the leader, found *)
(* marked or at its own end, takes the call and makes it as its own.       *)
(*                                                                         *)
(* Every step here is one hold of the process-run lock. Whoever ends the   *)
(* process marks every thread on the group's list; a marked thread ends at *)
(* its next way through the kernel. A clone that was under way when the    *)
(* marks were made is the hard case: its new thread joins the list after   *)
(* the walk. The hold that lets the new thread run asks whether its maker  *)
(* is marked, and takes it back then.                                      *)
(*                                                                         *)
(* What holds:                                                             *)
(*   Alone      when the leader gives the shared things back, or execve    *)
(*              replaces them, no other thread has a record: none of them  *)
(*              stands on them any more.                                   *)
(*   MarkedOk   once the process ends, every thread that runs is marked.   *)
(*   WakeOk     the leader does not sleep when it is the last.             *)
(*   Ends       a process that ends gives everything back (liveness).      *)
(*   Taken      an execve that is left is made, or the process ends.       *)
(*                                                                         *)
(* Controls: noask lets the new thread run without the question; early     *)
(* counts a thread as gone when it ends and not when its record is reaped; *)
(* norecheck sleeps without a second look after it has registered; lost    *)
(* has a leader that called exit end without a look at what was left.      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    \* @type: Bool;
    ASK,       \* a clone asks for its maker's mark in the hold that publishes
    \* @type: Bool;
    REAPED,    \* a thread counts until its record is reaped
    \* @type: Bool;
    RECHECK,   \* the leader asks again after it has registered
    \* @type: Bool;
    LOOK       \* a leader at its end looks for an execve that was left

Threads == {1, 2, 3}
Others == {2, 3}
MAXEXEC == 1

VARIABLES
    \* none: no record. new: made, not published. run. enter: in clone, before
    \* the record. clone: in clone, behind it. over: ended, not reaped.
    \* The leader: ask, register, again, park, sleep, alone, done.
    \* @type: Int -> Str;
    st,
    \* @type: Int -> Int;
    maker,     \* who makes a new thread; 0 otherwise
    \* @type: Int -> Bool;
    marked,    \* SIGKILL of its own (kernel_process_thread_kill)
    \* @type: Int;
    members,
    \* @type: Bool;
    ending,    \* the whole process ends (ThreadGroup.exiting)
    \* @type: Bool;
    execing,   \* the leader waits for an execve
    \* @type: Int;
    execs,
    \* @type: Bool;
    left,      \* an execve waits for the leader (ThreadGroup.exec_left)
    \* @type: Bool;
    woken      \* a wake came between the registration and the sleep

vars == <<st, maker, marked, members, ending, execing, execs, left, woken>>
exec == <<execing, execs, left>>

Init ==
    /\ st = [t \in Threads |-> IF t = 1 THEN "run" ELSE "none"]
    /\ maker = [t \in Threads |-> 0]
    /\ marked = [t \in Threads |-> FALSE]
    /\ members = 1
    /\ ending = FALSE /\ execing = FALSE /\ execs = 0 /\ left = FALSE
    /\ woken = FALSE

\* The hold that takes a thread off the count wakes the leader when it is
\* the only one left; `rest` is the new state of the others.
Leave(rest) ==
    /\ members' = members - 1
    /\ IF members - 1 = 1
       THEN /\ st' = [rest EXCEPT ![1] = IF @ = "sleep" THEN "ask" ELSE @]
            /\ woken' = (st[1] \in {"again", "park"})
       ELSE st' = rest /\ UNCHANGED woken

----------------------------------------------------------------------------

CloneEnter(t) ==
    /\ st[t] = "run" /\ ~marked[t]
    /\ \E n \in Others : st[n] = "none"
    /\ st' = [st EXCEPT ![t] = "enter"]
    /\ UNCHANGED <<maker, marked, members, ending, exec, woken>>

\* The new record joins the group.
CloneJoin(t) ==
    /\ st[t] = "enter"
    /\ IF \E n \in Others : st[n] = "none"
       THEN \E n \in Others :
                /\ st[n] = "none"
                /\ st' = [st EXCEPT ![t] = "clone", ![n] = "new"]
                /\ maker' = [maker EXCEPT ![n] = t]
                /\ members' = members + 1
       ELSE /\ st' = [st EXCEPT ![t] = "run"]
            /\ UNCHANGED <<maker, members>>
    /\ UNCHANGED <<marked, ending, exec, woken>>

ClonePublish(t) ==
    /\ st[t] = "clone" /\ ~(ASK /\ marked[t])
    /\ st' = [u \in Threads |->
                IF u = t \/ maker[u] = t THEN "run" ELSE st[u]]
    /\ maker' = [u \in Threads |-> IF maker[u] = t THEN 0 ELSE maker[u]]
    /\ UNCHANGED <<marked, members, ending, exec, woken>>

\* The maker is marked: the record goes, and the maker ends on its way out.
CloneTakeBack(t) ==
    /\ st[t] = "clone" /\ ASK /\ marked[t]
    /\ Leave([u \in Threads |->
                IF u = t THEN "run" ELSE IF maker[u] = t THEN "none" ELSE st[u]])
    /\ marked' = [u \in Threads |-> IF maker[u] = t THEN FALSE ELSE marked[u]]
    /\ maker' = [u \in Threads |-> IF maker[u] = t THEN 0 ELSE maker[u]]
    /\ UNCHANGED <<ending, exec>>

----------------------------------------------------------------------------

LeaderTo(to) == st' = [st EXCEPT ![1] = to]

\* Every thread on the list but `t`, whatever it does.
MarkOthers(t) ==
    marked' = [u \in Threads |->
                 marked[u] \/ (u # t /\ st[u] \notin {"none", "over", "gone"})]

\* Its state after its own end. Counted out at once by the `early` control.
Over(t) ==
    LET rest == [st EXCEPT ![t] = IF t = 1 THEN "ask" ELSE "over"] IN
    IF REAPED \/ t = 1
    THEN st' = rest /\ UNCHANGED <<members, woken>>
    ELSE Leave(rest)

\* exit(2), or a mark that is found on the way through the kernel. The
\* leader's mark may be the word that an execve was left.
ExitOne(t) ==
    /\ st[t] = "run"
    /\ Over(t)
    /\ UNCHANGED <<maker, marked, ending, exec>>

\* exit_group(2) or a fatal signal.
ExitAll(t) ==
    /\ st[t] = "run" /\ (~marked[t] \/ (t = 1 /\ left))
    /\ ending' = TRUE
    /\ MarkOthers(t)
    /\ Over(t)
    /\ UNCHANGED <<maker, exec>>

Reap(t) ==
    /\ st[t] = "over"
    /\ LET rest == [st EXCEPT ![t] = "gone"] IN
       IF REAPED THEN Leave(rest) ELSE st' = rest /\ UNCHANGED <<members, woken>>
    /\ UNCHANGED <<maker, marked, ending, exec>>

Execve ==
    /\ st[1] = "run" /\ ~marked[1] /\ execs < MAXEXEC
    /\ execing' = TRUE /\ execs' = execs + 1
    /\ MarkOthers(1)
    /\ st' = [st EXCEPT ![1] = "ask"]
    /\ UNCHANGED <<maker, members, ending, left, woken>>

\* kernel_process_exec_leave. The thread goes on to its own end.
ExecveLeft(t) ==
    /\ st[t] = "run" /\ ~marked[t] /\ ~ending /\ ~left /\ ~execing /\ execs < MAXEXEC
    /\ left' = TRUE /\ execs' = execs + 1
    /\ marked' = [u \in Threads |-> marked[u] \/ st[u] \notin {"none", "over", "gone"}]
    /\ UNCHANGED <<st, maker, members, ending, execing, woken>>

\* kernel_process_exec_take, by a leader that finds its mark: the call is made
\* again, as its own.
ExecveTake ==
    /\ st[1] = "run" /\ left /\ ~ending
    /\ left' = FALSE /\ execing' = TRUE
    /\ marked' = [marked EXCEPT ![1] = FALSE]
    /\ LeaderTo("ask")
    /\ UNCHANGED <<maker, members, ending, execs, woken>>

----------------------------------------------------------------------------
(* The leader waits to be the last (thread_group_wait_alone).              *)

LeaderAsk ==
    /\ st[1] = "ask"
    /\ LeaderTo(IF members = 1 THEN "alone" ELSE "register")
    /\ UNCHANGED <<maker, marked, members, ending, exec, woken>>

LeaderRegister ==
    /\ st[1] = "register"
    /\ LeaderTo(IF RECHECK THEN "again" ELSE "park")
    /\ woken' = FALSE
    /\ UNCHANGED <<maker, marked, members, ending, exec>>

LeaderAgain ==
    /\ st[1] = "again"
    /\ LeaderTo(IF members = 1 THEN "alone" ELSE "park")
    /\ UNCHANGED <<maker, marked, members, ending, exec, woken>>

LeaderPark ==
    /\ st[1] = "park"
    /\ LeaderTo(IF woken THEN "ask" ELSE "sleep")
    /\ UNCHANGED <<maker, marked, members, ending, exec, woken>>

LeaderEnd ==
    /\ st[1] = "alone" /\ (~execing \/ ending) /\ (~left \/ ending \/ ~LOOK)
    /\ LeaderTo("done")
    /\ UNCHANGED <<maker, marked, members, ending, exec, woken>>

LeaderGoesOn ==
    /\ st[1] = "alone" /\ execing /\ ~ending
    /\ LeaderTo("run")
    /\ execing' = FALSE
    /\ UNCHANGED <<maker, marked, members, ending, execs, left, woken>>

\* The leader had ended when the execve was left, or the call that it makes
\* itself lost to it: it makes that one.
LeaderTakes ==
    /\ st[1] = "alone" /\ LOOK /\ left /\ ~ending
    /\ LeaderTo("run")
    /\ left' = FALSE /\ execing' = FALSE
    /\ marked' = [marked EXCEPT ![1] = FALSE]
    /\ UNCHANGED <<maker, members, ending, execs, woken>>

----------------------------------------------------------------------------

Clone(t) == CloneEnter(t) \/ CloneJoin(t) \/ ClonePublish(t) \/ CloneTakeBack(t)
Leader ==
    \/ LeaderAsk \/ LeaderRegister \/ LeaderAgain \/ LeaderPark
    \/ LeaderEnd \/ LeaderGoesOn \/ LeaderTakes

Next ==
    \/ \E t \in Threads : Clone(t) \/ ExitOne(t) \/ ExitAll(t) \/ Reap(t) \/ ExecveLeft(t)
    \/ Execve \/ ExecveTake \/ Leader

\* A thread that is not marked may run for ever. Everything else moves on.
Fairness ==
    /\ WF_vars(Leader)
    /\ WF_vars(ExecveTake)
    /\ \A t \in Threads :
        /\ WF_vars(CloneJoin(t) \/ ClonePublish(t) \/ CloneTakeBack(t))
        /\ WF_vars(marked[t] /\ (t # 1 \/ ~left \/ ending) /\ ExitOne(t))
        /\ WF_vars(Reap(t))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------

TypeOK ==
    /\ \A t \in Threads :
        /\ st[t] \in {"none", "new", "run", "enter", "clone", "over", "gone", "ask",
                      "register", "again", "park", "sleep", "alone", "done"}
        /\ maker[t] \in 0 .. 3
    /\ members \in 1 .. 3 /\ execs \in 0 .. MAXEXEC

Alone == st[1] \in {"alone", "done"} => \A t \in Others : st[t] \in {"none", "gone"}

MarkedOk == ending => \A t \in Threads : st[t] = "run" => marked[t]

WakeOk == st[1] = "sleep" => members > 1

\* As a state: the leader is not gone while an execve is left.
LeftOk == st[1] = "done" => ~left \/ ending

Safety == TypeOK /\ Alone /\ MarkedOk /\ WakeOk /\ LeftOk

Ends == ending ~> (st[1] = "done")

Taken == left ~> (~left \/ ending)

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(ask, reaped, recheck, look) ==
    ASK = ask /\ REAPED = reaped /\ RECHECK = recheck /\ LOOK = look

CInitFixed == CInitBase(TRUE, TRUE, TRUE, TRUE)
CInitNoAsk == CInitBase(FALSE, TRUE, TRUE, TRUE)
CInitEarly == CInitBase(TRUE, FALSE, TRUE, TRUE)
CInitNoRecheck == CInitBase(TRUE, TRUE, FALSE, TRUE)
CInitLost == CInitBase(TRUE, TRUE, TRUE, FALSE)

=============================================================================
