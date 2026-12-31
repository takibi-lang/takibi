----------------------------- MODULE TcpBacklog -----------------------------
(***************************************************************************)
(* GitHub issue #1957: who handles what arrives for a TCP connection that  *)
(* somebody holds (kernel/net/tcp_pump.tkb, kernel/net/tcp.tkb; Linux's    *)
(* socket backlog, sk_add_backlog and release_sock).                       *)
(*                                                                         *)
(* One connection with a lock, and the pump, which one CPU at a time runs  *)
(* (turn). Three contexts:                                                 *)
(*   "S"  a system call that holds the connection, HOLDS times, and calls  *)
(*        the pump after each hold;                                        *)
(*   "C"  a close of the last descriptor: it asks without the lock         *)
(*        (tcp_connection_close_ask) and calls the pump;                   *)
(*   "I"  the way out of an interrupt and the idle loop: it calls the pump *)
(*        whenever something is due.                                       *)
(* FRAMES frames come on the wire at any time. A pump that finds the lock   *)
(* held never waits: it keeps the frame (arrived), sets `attention`, and   *)
(* looks at the connection once more in its scan. A release looks at       *)
(* `attention` after it let the lock go. Whoever makes something to do     *)
(* sets `work` and calls the pump; when another CPU is in it, that one     *)
(* looks at `work` again after it let its turn go. So there are two pairs  *)
(* of words, and in each the one who stores the first looks at the second: *)
(* attention and lock, work and turn.                                      *)
(*                                                                         *)
(* NothingStranded: when every call is over, a kept frame or an asked      *)
(* close is not left with nothing that will bring the pump back.           *)
(* NothingPutOff: and `work` is left set only by a pass that was cut short *)
(* at its bound (CUTS), which the interrupt or idle context takes up.      *)
(* Handled (liveness): every frame is handled in the end, and the close.   *)
(* InOrder: a frame that came later is never handled before a kept one.    *)
(*                                                                         *)
(* Controls: norecheck, the release does not look at `attention`;          *)
(* nosecondlook, the pump does not look at the connection again after it   *)
(* kept the frame; clearlate, a pass clears `work` after its scan and not  *)
(* before; noturncheck, the pump does not look at `work` after its turn;   *)
(* overtake, a frame is handled though kept ones wait.                     *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    \* @type: Int;
    FRAMES,
    \* @type: Int;
    HOLDS,
    \* @type: Int;
    CUTS,
    \* @type: Bool;
    RECHECK,      \* a release looks at `attention`
    \* @type: Bool;
    SECONDLOOK,   \* the pump scans after it kept a frame
    \* @type: Bool;
    CLEARFIRST,   \* a pass clears `work` before it looks for something to do
    \* @type: Bool;
    TURNCHECK,    \* the pump looks at `work` again after its turn
    \* @type: Bool;
    KEEPORDER     \* a frame goes behind the kept ones

VARIABLES
    \* @type: Str;
    lock,         \* "free" or the context that holds the connection
    \* @type: Str;
    turn,         \* "free" or the context that is in the pump
    \* @type: Bool;
    attention,
    \* @type: Bool;
    work,
    \* @type: Bool;
    closing,      \* the last descriptor has gone, and the pump has not seen it
    \* @type: Bool;
    closed,
    \* @type: Int;
    sent,         \* frames that have come so far, numbered from 1
    \* @type: Int;
    taken,        \* frames that the pump has taken from the wire
    \* @type: Seq(Int);
    arrived,      \* kept frames
    \* @type: Seq(Int);
    handled,
    \* @type: Str -> Str;
    pc,
    \* @type: Str -> Str;
    back,         \* where a release goes on
    \* @type: Int;
    holds,
    \* @type: Int;
    cuts,
    \* @type: Bool;
    cut,          \* the last pass was cut short
    \* @type: Bool;
    served        \* this scan has served the connection

vars == <<lock, turn, attention, work, closing, closed, sent, taken, arrived,
          handled, pc, back, holds, cuts, cut, served>>

Contexts == {"S", "C", "I"}

Wire == taken < sent
Due == work \/ Wire

Init ==
    /\ lock = "free" /\ turn = "free"
    /\ attention = FALSE /\ work = FALSE
    /\ closing = FALSE /\ closed = FALSE
    /\ sent = 0 /\ taken = 0
    /\ arrived = <<>> /\ handled = <<>>
    /\ pc = [c \in Contexts |-> "out"]
    /\ back = [c \in Contexts |-> "out"]
    /\ holds = 0 /\ cuts = 0 /\ cut = FALSE /\ served = FALSE

\* @type: (Str, Str) => Bool;
Go(c, where) == pc' = [pc EXCEPT ![c] = where]

----------------------------------------------------------------------------
\* A frame reaches the NIC's ring.
Arrive ==
    /\ sent < FRAMES
    /\ sent' = sent + 1
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, taken, arrived,
                   handled, pc, back, holds, cuts, cut, served>>

----------------------------------------------------------------------------
\* The system call and the close.

Hold ==
    /\ pc["S"] = "out" /\ holds < HOLDS /\ lock = "free"
    /\ lock' = "S" /\ holds' = holds + 1
    /\ pc' = [pc EXCEPT !["S"] = "unlock"]
    /\ back' = [back EXCEPT !["S"] = "due"]
    /\ UNCHANGED <<turn, attention, work, closing, closed, sent, taken, arrived,
                   handled, cuts, cut, served>>

AskClosing ==
    /\ pc["C"] = "out" /\ closing = FALSE /\ closed = FALSE
    /\ closing' = TRUE
    /\ Go("C", "asked")
    /\ UNCHANGED <<lock, turn, attention, work, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

AskAttention ==
    /\ pc["C"] = "asked"
    /\ attention' = TRUE
    /\ Go("C", "note")
    /\ UNCHANGED <<lock, turn, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

AskNote ==
    /\ pc["C"] = "note"
    /\ work' = TRUE
    /\ Go("C", "due")
    /\ UNCHANGED <<lock, turn, attention, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* The way out of an interrupt, or the idle loop.
Interrupt ==
    /\ pc["I"] = "out" /\ Due
    /\ Go("I", "turn")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, taken,
                   arrived, handled, back, holds, cuts, cut, served>>

----------------------------------------------------------------------------
\* tcp_connection_release_due: the lock goes, then `attention` is looked at.

\* @type: (Str) => Bool;
Unlock(c) ==
    /\ pc[c] = "unlock"
    /\ lock' = "free"
    /\ Go(c, "recheck")
    /\ UNCHANGED <<turn, attention, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Recheck(c) ==
    /\ pc[c] = "recheck"
    /\ work' = (work \/ (RECHECK /\ attention))
    /\ Go(c, back[c])
    /\ UNCHANGED <<lock, turn, attention, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

----------------------------------------------------------------------------
\* tcp_pump and tcp_pass.

\* @type: (Str) => Bool;
LookDue(c) ==
    /\ pc[c] = "due"
    /\ Go(c, IF Due THEN "turn" ELSE "out")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, taken,
                   arrived, handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
TakeTurn(c) ==
    /\ pc[c] = "turn"
    /\ IF turn = "free"
          THEN turn' = c /\ cut' = FALSE /\ Go(c, "clear")
          ELSE UNCHANGED <<turn, cut>> /\ Go(c, "out")
    /\ UNCHANGED <<lock, attention, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, served>>

\* The pass stops at its bound: `work` brings the next one.
\* @type: (Str) => Bool;
Cut(c) ==
    /\ pc[c] = "clear" /\ cuts < CUTS
    /\ cuts' = cuts + 1 /\ cut' = TRUE
    /\ work' = TRUE
    /\ Go(c, "leave")
    /\ UNCHANGED <<lock, turn, attention, closing, closed, sent, taken, arrived,
                   handled, back, holds, served>>

\* @type: (Str) => Bool;
Leave(c) ==
    /\ pc[c] = "leave"
    /\ turn' = "free"
    /\ Go(c, "out")
    /\ UNCHANGED <<lock, attention, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Clear(c) ==
    /\ pc[c] = "clear"
    /\ work' = (work /\ ~CLEARFIRST)
    /\ served' = FALSE
    /\ Go(c, "receive")
    /\ UNCHANGED <<lock, turn, attention, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut>>

\* tcp_receive_one, up to the try of the connection's lock. taken' is the
\* frame in hand.
\* @type: (Str) => Bool;
Receive(c) ==
    /\ pc[c] = "receive"
    /\ IF Wire
          THEN taken' = taken + 1 /\ Go(c, "try")
          ELSE UNCHANGED taken /\ Go(c, "scan")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, arrived,
                   handled, back, holds, cuts, cut, served>>

\* tcp_connection_input: the lock is free, held, or free with kept frames.
\* @type: (Str) => Bool;
Try(c) ==
    /\ pc[c] = "try"
    /\ IF lock = "free"
          THEN /\ lock' = c
               /\ IF arrived = <<>> \/ ~KEEPORDER
                     THEN /\ handled' = Append(handled, taken)
                          /\ back' = [back EXCEPT ![c] = "clear"]
                     ELSE /\ UNCHANGED handled
                          /\ back' = [back EXCEPT ![c] = "keep"]
               /\ Go(c, "unlock")
          ELSE UNCHANGED <<lock, handled, back>> /\ Go(c, "keep")
    /\ UNCHANGED <<turn, attention, work, closing, closed, sent, taken, arrived,
                   holds, cuts, cut, served>>

\* tcp_connection_keep.
\* @type: (Str) => Bool;
Keep(c) ==
    /\ pc[c] = "keep"
    /\ arrived' = Append(arrived, taken)
    /\ Go(c, "attend")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, taken,
                   handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Attend(c) ==
    /\ pc[c] = "attend"
    /\ attention' = TRUE
    /\ Go(c, IF SECONDLOOK THEN "clear" ELSE "drop")
    /\ UNCHANGED <<lock, turn, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* tcp_due_next: connections that have something to do.
\* @type: (Str) => Bool;
Scan(c) ==
    /\ pc[c] = "scan"
    /\ Go(c, IF attention THEN "serve" ELSE "scanned")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, taken,
                   arrived, handled, back, holds, cuts, cut, served>>

\* tcp_serve_due's try. A held one is its holder's to look after.
\* @type: (Str) => Bool;
Serve(c) ==
    /\ pc[c] = "serve"
    /\ IF lock = "free"
          THEN lock' = c /\ Go(c, "attention")
          ELSE UNCHANGED lock /\ Go(c, "scanned")
    /\ UNCHANGED <<turn, attention, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* tcp_serve: `attention` is taken first, then what it stands for.
\* @type: (Str) => Bool;
TakeAttention(c) ==
    /\ pc[c] = "attention"
    /\ attention' = FALSE
    /\ Go(c, "kept")
    /\ UNCHANGED <<lock, turn, work, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Kept(c) ==
    /\ pc[c] = "kept"
    /\ handled' = handled \o arrived
    /\ arrived' = <<>>
    /\ closed' = (closed \/ closing)
    /\ closing' = FALSE
    /\ served' = TRUE
    /\ back' = [back EXCEPT ![c] = "scanned"]
    /\ Go(c, "unlock")
    /\ UNCHANGED <<lock, turn, attention, work, sent, taken, holds, cuts, cut>>

\* The scan is over. Nothing served and nothing noted: the pass is finished.
\* @type: (Str) => Bool;
Scanned(c) ==
    /\ pc[c] = "scanned"
    /\ Go(c, IF served \/ (CLEARFIRST /\ work) THEN "clear" ELSE "drop")
    /\ UNCHANGED <<lock, turn, attention, work, closing, closed, sent, taken,
                   arrived, handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Drop(c) ==
    /\ pc[c] = "drop"
    /\ turn' = "free"
    /\ work' = (work /\ CLEARFIRST)
    /\ Go(c, IF TURNCHECK THEN "due" ELSE "out")
    /\ UNCHANGED <<lock, attention, closing, closed, sent, taken, arrived,
                   handled, back, holds, cuts, cut, served>>

\* @type: (Str) => Bool;
Pump(c) ==
    \/ LookDue(c) \/ TakeTurn(c) \/ Leave(c) \/ Clear(c) \/ Receive(c)
    \/ Try(c) \/ Keep(c) \/ Attend(c) \/ Scan(c) \/ Serve(c)
    \/ TakeAttention(c) \/ Kept(c) \/ Scanned(c) \/ Drop(c)
    \/ Unlock(c) \/ Recheck(c)

Quiet == \A c \in Contexts : pc[c] = "out"

\* Every call is over and nothing is due: a correct rest, not a deadlock.
Rest ==
    /\ Quiet /\ ~Due /\ sent = FRAMES /\ holds = HOLDS /\ closed
    /\ UNCHANGED vars

Next ==
    \/ Arrive \/ Hold \/ AskClosing \/ AskAttention \/ AskNote \/ Interrupt
    \/ (\E c \in Contexts : Pump(c) \/ Cut(c))
    \/ Rest

Fairness ==
    /\ WF_vars(Arrive) /\ WF_vars(AskClosing) /\ WF_vars(AskAttention)
    /\ WF_vars(AskNote) /\ WF_vars(Interrupt)
    /\ \A c \in Contexts : WF_vars(Pump(c))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
TypeOK ==
    /\ lock \in Contexts \cup {"free"} /\ turn \in Contexts \cup {"free"}
    /\ attention \in BOOLEAN /\ work \in BOOLEAN
    /\ closing \in BOOLEAN /\ closed \in BOOLEAN
    /\ sent \in 0 .. FRAMES /\ taken \in 0 .. sent
    /\ holds \in 0 .. HOLDS /\ cuts \in 0 .. CUTS
    /\ cut \in BOOLEAN /\ served \in BOOLEAN

NothingStranded ==
    Quiet /\ (arrived # <<>> \/ closing) => work

NothingPutOff ==
    Quiet /\ work => cut

InOrder ==
    \A i \in DOMAIN handled : handled[i] = i

Safety == TypeOK /\ NothingStranded /\ NothingPutOff /\ InOrder

\* TLC only.
Handled == <>[](Len(handled) = FRAMES /\ closed)

----------------------------------------------------------------------------
(* Constant initializers for Apalache (TLC reads the .cfg files instead). *)

CInitBase ==
    /\ FRAMES = 2 /\ HOLDS = 2 /\ CUTS = 1
CInitFixed == CInitBase /\ RECHECK = TRUE /\ SECONDLOOK = TRUE
    /\ CLEARFIRST = TRUE /\ TURNCHECK = TRUE /\ KEEPORDER = TRUE
CInitNoRecheck == CInitBase /\ RECHECK = FALSE /\ SECONDLOOK = TRUE
    /\ CLEARFIRST = TRUE /\ TURNCHECK = TRUE /\ KEEPORDER = TRUE
CInitNoSecondLook == CInitBase /\ RECHECK = TRUE /\ SECONDLOOK = FALSE
    /\ CLEARFIRST = TRUE /\ TURNCHECK = TRUE /\ KEEPORDER = TRUE
CInitClearLate == CInitBase /\ RECHECK = TRUE /\ SECONDLOOK = TRUE
    /\ CLEARFIRST = FALSE /\ TURNCHECK = TRUE /\ KEEPORDER = TRUE
CInitNoTurnCheck == CInitBase /\ RECHECK = TRUE /\ SECONDLOOK = TRUE
    /\ CLEARFIRST = TRUE /\ TURNCHECK = FALSE /\ KEEPORDER = TRUE
CInitOvertake == CInitBase /\ RECHECK = TRUE /\ SECONDLOOK = TRUE
    /\ CLEARFIRST = TRUE /\ TURNCHECK = TRUE /\ KEEPORDER = FALSE

=============================================================================
