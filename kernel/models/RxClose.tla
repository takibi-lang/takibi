------------------------------- MODULE RxClose -------------------------------
(* A retained receive buffer leaves the handoff during reading or close.
   Its private ticket is consumed on entry. The empty storage stays
   reserved through the off-lock recycle until the slot can accept a
   different owner. Two distinguishable candidate buffers suffice. *)

EXTENDS Integers

CONSTANT
    \* @type: Bool;
    ReserveOnClose

VARIABLES
    \* @type: Int;
    parked,
    \* @type: Int;
    owned,
    \* @type: Bool;
    reserved,
    \* @type: Bool;
    closing

\* @type: <<Int, Int, Bool, Bool>>;
vars == <<parked, owned, reserved, closing>>

Init == /\ parked = 0 /\ owned = 0 /\ reserved = FALSE /\ closing = FALSE

Publish ==
    /\ parked = 0 /\ ~reserved
    /\ \E id \in 1..2: id # owned /\ parked' = id
    /\ UNCHANGED <<owned, reserved, closing>>

TakeParked ==
    /\ parked # 0 /\ owned = 0 /\ ~reserved /\ ~closing
    /\ owned' = parked /\ parked' = 0

TakeRead ==
    /\ TakeParked
    /\ reserved' = TRUE
    /\ closing' = FALSE

TakeClose ==
    /\ TakeParked
    /\ reserved' = ReserveOnClose
    /\ closing' = TRUE

Restore ==
    /\ owned # 0 /\ parked = 0 /\ reserved /\ ~closing
    /\ parked' = owned /\ owned' = 0 /\ reserved' = FALSE
    /\ UNCHANGED closing

Recycle ==
    /\ owned # 0 /\ owned' = 0
    /\ UNCHANGED <<parked, reserved, closing>>

End ==
    /\ owned = 0 /\ (reserved \/ closing)
    /\ reserved' = FALSE /\ closing' = FALSE
    /\ UNCHANGED <<parked, owned>>

Next ==
    \/ Publish \/ TakeRead \/ TakeClose \/ Restore \/ Recycle \/ End

Spec == Init /\ [][Next]_vars
Exclusive == parked = 0 \/ owned = 0
CInitFixed == ReserveOnClose = TRUE
CInitUnfixed == ReserveOnClose = FALSE
=============================================================================
