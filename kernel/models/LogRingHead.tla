---------------------------- MODULE LogRingHead ----------------------------
(***************************************************************************)
(* GitHub issue #1585, decision D35-1: the log ring's 64-bit head on a     *)
(* 32-bit target, without a lock, IRQ masking or a new preempt-off region. *)
(* LogRing.tla takes `head` as one unbounded counter; this module checks   *)
(* the two-word form of that counter on its own, with a small low word.  *)
(*                                                                         *)
(* The head is (hi, lo), head = hi * LO + lo, lo one word of LO values.   *)
(* A writer reserves k sequences with ONE CAS on lo (l -> (l + k) % LO).  *)
(* Only the writer whose CAS wraps lo then stores hi + 1: hi has a single *)
(* writer, a plain store. Between the wrap and that store the pair reads  *)
(* LO behind the head.                                                     *)
(*                                                                         *)
(* A reader loads hi, lo, hi. If the two hi differ it retries. If the     *)
(* value it forms is below its previous view (the pending hi store above) *)
(* it retries too. Otherwise the view is hi * LO + lo.                    *)
(*                                                                         *)
(* What a view is worth (ViewOk):                                         *)
(* - never ahead of the head;                                              *)
(* - never below the reader's previous view;                               *)
(* - not below the head at the read's start, except: a first view (none  *)
(*   before it) taken while a wrap's hi store is pending is LO behind; and *)
(*   a view taken a whole lap of lo after the previous one may be LO       *)
(*   behind it and still pass the backwards check.                         *)
(* log.tkb's overtaken check reads a head LO behind as overtaken, which   *)
(* loses the record (counted) rather than keeping a torn one.             *)
(*                                                                         *)
(* The residual bound, a model assumption (WrapOk): a second wrap of lo   *)
(* before the first wrap's hi store. Two hi stores would then race and    *)
(* one would be lost. On RV32 the writer that wrapped must stall for 2^32 *)
(* reservations.                                                           *)
(*                                                                         *)
(* Controls: noback (no backwards check) breaks the second clause; nohi   *)
(* (the second hi taken without comparing it to the first) breaks the     *)
(* first.                                                                  *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    LO,          \* values of the low word
    \* @type: Int;
    K,           \* widest reservation
    \* @type: Int;
    MAXH,        \* the head stops here (finite state)
    \* @type: Bool;
    BACK_CHECK,  \* retry a view below the previous one
    \* @type: Bool;
    HI_CHECK     \* retry when the two hi loads differ

VARIABLES
    \* @type: Int;
    lo,
    \* @type: Int;
    hi,
    \* @type: Int;
    total,       \* the head itself (ghost)
    \* @type: Bool;
    pending,     \* a wrap's hi store not yet done
    \* @type: Str;
    rpc,
    \* @type: Int;
    rh1,
    \* @type: Int;
    rl,
    \* @type: Int;
    rstart,      \* the head when this read began
    \* @type: Int;
    rv,          \* the last view
    \* @type: Bool;
    hasView,
    \* @type: Int;
    rprev,       \* the view before rv, while rv is judged
    \* @type: Bool;
    hadPrev

vars == <<lo, hi, total, pending, rpc, rh1, rl, rstart, rv, hasView, rprev, hadPrev>>
rvars == <<rpc, rh1, rl, rstart, rv, hasView, rprev, hadPrev>>

Init ==
    /\ lo = 0 /\ hi = 0 /\ total = 0 /\ pending = FALSE
    /\ rpc = "idle" /\ rh1 = 0 /\ rl = 0 /\ rstart = 0 /\ rv = 0
    /\ hasView = FALSE /\ rprev = 0 /\ hadPrev = FALSE

\* The residual bound: no second wrap while a hi store is pending.
WrapOk(k) == lo + k < LO \/ ~pending

\* The lo CAS: k sequences reserved.
Reserve ==
    \E k \in 1 .. K :
        /\ total + k <= MAXH
        /\ WrapOk(k)
        /\ lo' = (lo + k) % LO
        /\ total' = total + k
        /\ pending' = (pending \/ lo + k >= LO)
        /\ UNCHANGED <<hi, rvars>>

\* The wrapping writer's plain store of hi + 1.
StoreHi ==
    /\ pending
    /\ hi' = hi + 1
    /\ pending' = FALSE
    /\ UNCHANGED <<lo, total, rvars>>

\* A read begins: the first hi load. A retry loads hi again but keeps the
\* start.
LoadHi1 ==
    /\ rpc \in {"idle", "retry"}
    /\ rh1' = hi
    /\ rstart' = IF rpc = "idle" THEN total ELSE rstart
    /\ rpc' = "lo"
    /\ UNCHANGED <<lo, hi, total, pending, rl, rv, hasView, rprev, hadPrev>>

LoadLo ==
    /\ rpc = "lo"
    /\ rl' = lo
    /\ rpc' = "hi2"
    /\ UNCHANGED <<lo, hi, total, pending, rh1, rstart, rv, hasView, rprev, hadPrev>>

\* The second hi load and the decision.
LoadHi2 ==
    LET v == (IF HI_CHECK THEN rh1 ELSE hi) * LO + rl
    IN  /\ rpc = "hi2"
        /\ IF (HI_CHECK /\ hi # rh1) \/ (BACK_CHECK /\ hasView /\ v < rv)
              THEN /\ rpc' = "retry"
                   /\ UNCHANGED <<rv, hasView, rprev, hadPrev>>
              ELSE /\ rpc' = "done"
                   /\ rv' = v
                   /\ hasView' = TRUE
                   /\ rprev' = rv
                   /\ hadPrev' = hasView
        /\ UNCHANGED <<lo, hi, total, pending, rh1, rl, rstart>>

\* The view is judged in "done"; the next read starts from it.
Again ==
    /\ rpc = "done"
    /\ rpc' = "idle"
    /\ UNCHANGED <<lo, hi, total, pending, rh1, rl, rstart, rv, hasView, rprev, hadPrev>>

Next == Reserve \/ StoreHi \/ LoadHi1 \/ LoadLo \/ LoadHi2 \/ Again

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ lo \in 0 .. LO - 1 /\ hi \in Nat /\ total \in 0 .. MAXH
    /\ pending \in BOOLEAN /\ hasView \in BOOLEAN
    /\ rpc \in {"idle", "lo", "hi2", "retry", "done"}

\* A view, judged once it is taken.
ViewOk ==
    rpc = "done" =>
        /\ rv <= total
        /\ (hadPrev => rv >= rprev)
        /\ \/ rv >= rstart
           \/ ~hadPrev /\ rv + LO >= rstart
           \/ hadPrev /\ total - rprev >= LO

Safety == TypeOK /\ ViewOk

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(back, hicheck) ==
    /\ LO = 4 /\ K = 2 /\ MAXH = 12 /\ BACK_CHECK = back /\ HI_CHECK = hicheck

CInitFixed == CInitBase(TRUE, TRUE)
CInitNoBack == CInitBase(FALSE, TRUE)
CInitNoHi == CInitBase(TRUE, FALSE)

=============================================================================
