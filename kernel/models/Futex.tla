------------------------------- MODULE Futex -------------------------------
(***************************************************************************)
(* GitHub issue #2374: futex(2)'s wait and wake. Two threads wait for one  *)
(* word while it is 0, each with a timeout or without one; a third changes *)
(* the word and then wakes one of them, twice.                             *)
(*                                                                         *)
(* A waiter puts itself on the queue, reads the word, and sleeps; the hold *)
(* that makes it sleep looks whether it is still on the queue. A waker     *)
(* takes the one that has waited longest off the queue and makes it run.   *)
(* Each step is one hold of the process-run lock, but for the read and the *)
(* write of the word, which take none.                                     *)
(*                                                                         *)
(* What holds:                                                             *)
(*   NoLostWake   when the waker is through, nobody sleeps on the queue    *)
(*                whom it should have found, and nobody sleeps off it.     *)
(*   Counted      as many waiters answer "woken" as the waker has taken:   *)
(*                a wake that meets a timeout is not lost, or the thread   *)
(*                behind it would sleep for ever.                          *)
(*                                                                         *)
(* Controls: readfirst reads the word before the thread is on the queue;   *)
(* noask sleeps without a look at the queue; timeout answers "timed out"   *)
(* without a look at who took the thread off.                              *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    \* @type: Bool;
    QUEUE_FIRST,  \* on the queue before the word is read
    \* @type: Bool;
    ASK,          \* the hold that sleeps looks at the queue
    \* @type: Bool;
    TAKEN         \* a timeout looks whether a waker was there first

Waiters == {1, 2}
WAKES == 2

VARIABLES
    \* @type: Int;
    word,
    \* @type: Int -> Int;
    place,     \* on the queue: when it came, 0 when it is not there
    \* @type: Int;
    order,
    \* @type: Int -> Str;
    pc,        \* first, second (the two steps before the sleep), sleep,
               \* asleep, up, done
    \* @type: Int -> Str;
    answer,    \* none, again (EAGAIN), woken, late (ETIMEDOUT)
    \* @type: Int;
    wakes,     \* how many calls the waker has made
    \* @type: Int;
    taken      \* how many waiters it has taken off (ghost)

vars == <<word, place, order, pc, answer, wakes, taken>>

Init ==
    /\ word = 0 /\ order = 0 /\ wakes = 0 /\ taken = 0
    /\ place = [w \in Waiters |-> 0]
    /\ pc = [w \in Waiters |-> "first"]
    /\ answer = [w \in Waiters |-> "none"]

Go(w, to) == pc' = [pc EXCEPT ![w] = to]

Enqueue(w) ==
    /\ pc[w] = (IF QUEUE_FIRST THEN "first" ELSE "second")
    /\ place' = [place EXCEPT ![w] = order + 1]
    /\ order' = order + 1
    /\ Go(w, IF QUEUE_FIRST THEN "second" ELSE "sleep")
    /\ UNCHANGED <<word, answer, wakes, taken>>

\* The word is another one already: off the queue, and EAGAIN; but a waker
\* that has taken the thread off has woken it.
Read(w) ==
    /\ pc[w] = (IF QUEUE_FIRST THEN "second" ELSE "first")
    /\ IF word = 0
       THEN /\ Go(w, IF QUEUE_FIRST THEN "sleep" ELSE "second")
            /\ UNCHANGED <<place, answer>>
       ELSE /\ Go(w, "done")
            /\ answer' = [answer EXCEPT
                 ![w] = IF QUEUE_FIRST /\ place[w] = 0 THEN "woken" ELSE "again"]
            /\ place' = [place EXCEPT ![w] = 0]
    /\ UNCHANGED <<word, order, wakes, taken>>

Sleep(w) ==
    /\ pc[w] = "sleep"
    /\ Go(w, IF ASK /\ place[w] = 0 THEN "up" ELSE "asleep")
    /\ UNCHANGED <<word, place, order, answer, wakes, taken>>

\* The deadline, or a signal: the thread runs again and is on the queue still.
Timeout(w) ==
    /\ pc[w] = "asleep"
    /\ Go(w, "late")
    /\ UNCHANGED <<word, place, order, answer, wakes, taken>>

\* The thread runs again: whoever took it off decides the answer.
Answer(w) ==
    /\ pc[w] \in {"up", "late"}
    /\ answer' = [answer EXCEPT
         ![w] = IF place[w] = 0 /\ (TAKEN \/ pc[w] = "up") THEN "woken" ELSE "late"]
    /\ place' = [place EXCEPT ![w] = 0]
    /\ Go(w, "done")
    /\ UNCHANGED <<word, order, wakes, taken>>

Change ==
    /\ word = 0
    /\ word' = 1
    /\ UNCHANGED <<place, order, pc, answer, wakes, taken>>

Queued == {w \in Waiters : place[w] # 0}

Wake ==
    /\ word = 1 /\ wakes < WAKES
    /\ wakes' = wakes + 1
    /\ IF Queued = {}
       THEN UNCHANGED <<place, pc, taken>>
       ELSE \E w \in Queued :
                /\ \A v \in Queued : place[w] <= place[v]
                /\ place' = [place EXCEPT ![w] = 0]
                /\ pc' = [pc EXCEPT ![w] = IF @ = "asleep" THEN "up" ELSE @]
                /\ taken' = taken + 1
    /\ UNCHANGED <<word, order, answer>>

Next ==
    \/ Change \/ Wake
    \/ \E w \in Waiters : Enqueue(w) \/ Read(w) \/ Sleep(w) \/ Timeout(w) \/ Answer(w)

\* Nothing has to time out: a wait may have no timeout.
Fairness ==
    /\ WF_vars(Change) /\ WF_vars(Wake)
    /\ \A w \in Waiters : WF_vars(Enqueue(w) \/ Read(w) \/ Sleep(w) \/ Answer(w))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------

TypeOK ==
    /\ word \in 0 .. 1 /\ order \in 0 .. 2 /\ wakes \in 0 .. WAKES /\ taken \in 0 .. 2
    /\ \A w \in Waiters :
        /\ place[w] \in 0 .. 2
        /\ pc[w] \in {"first", "second", "sleep", "asleep", "up", "late", "done"}
        /\ answer[w] \in {"none", "again", "woken", "late"}

NoLostWake ==
    \A w \in Waiters :
        pc[w] = "asleep" => place[w] # 0 /\ (wakes = WAKES => FALSE)

Counted ==
    (\A w \in Waiters : pc[w] = "done") =>
        taken = Cardinality({w \in Waiters : answer[w] = "woken"})

Safety == TypeOK /\ NoLostWake /\ Counted

AllEnd == \A w \in Waiters : <>(pc[w] = "done")

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(first, ask, taken_) ==
    QUEUE_FIRST = first /\ ASK = ask /\ TAKEN = taken_

CInitFixed == CInitBase(TRUE, TRUE, TRUE)
CInitReadFirst == CInitBase(FALSE, TRUE, TRUE)
CInitNoAsk == CInitBase(TRUE, FALSE, TRUE)
CInitTimeout == CInitBase(TRUE, TRUE, FALSE)

=============================================================================
