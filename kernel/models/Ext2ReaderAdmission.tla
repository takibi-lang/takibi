----------------------- MODULE Ext2ReaderAdmission -----------------------
CONSTANT
    \* @type: Bool;
    CHECK_FATAL,
    \* @type: Bool;
    ARM_WAIT
VARIABLES
    \* @type: Bool;
    inFlight,
    \* @type: Bool;
    wakeDue,
    \* @type: Str;
    phase,
    \* @type: Bool;
    fatal,
    \* @type: Bool;
    pending
vars == <<inFlight, wakeDue, phase, fatal, pending>>

Init ==
    /\ inFlight = TRUE
    /\ wakeDue = FALSE
    /\ phase = "enter"
    /\ fatal = FALSE
    /\ pending = FALSE

TryEnter ==
    /\ phase = "enter"
    /\ phase' = IF inFlight THEN "busy" ELSE "counted"
    /\ UNCHANGED <<inFlight, wakeDue, fatal, pending>>

ArmWait ==
    /\ phase = "busy"
    /\ phase' = "waiting"
    /\ fatal' = IF fatal THEN TRUE ELSE (ARM_WAIT /\ pending)
    /\ UNCHANGED <<inFlight, wakeDue, pending>>

PublishBlocked ==
    /\ phase = "waiting"
    /\ phase' = IF ~inFlight \/ (CHECK_FATAL /\ fatal) THEN "retry" ELSE "blocked"
    /\ UNCHANGED <<inFlight, wakeDue, fatal, pending>>

Release ==
    /\ inFlight
    /\ inFlight' = FALSE
    /\ wakeDue' = TRUE
    /\ UNCHANGED <<phase, fatal, pending>>

Wake ==
    /\ wakeDue
    /\ wakeDue' = FALSE
    /\ phase' = IF phase = "blocked" THEN "retry" ELSE phase
    /\ UNCHANGED <<inFlight, fatal, pending>>

Fatal ==
    /\ ~pending
    /\ pending' = TRUE
    /\ fatal' = (ARM_WAIT /\ phase \in {"waiting", "blocked", "retry"})
    /\ phase' = IF ARM_WAIT /\ phase = "blocked" THEN "retry" ELSE phase
    /\ UNCHANGED <<inFlight, wakeDue>>

FinishWait ==
    /\ phase = "retry"
    /\ phase' = IF fatal THEN "cancelled" ELSE "enter"
    /\ UNCHANGED <<inFlight, wakeDue, fatal, pending>>

Next == TryEnter \/ ArmWait \/ PublishBlocked \/ Release \/ Wake \/ Fatal \/ FinishWait
Spec == Init /\ [][Next]_vars
NoCancelledSleeper == pending => phase # "blocked"
NoReleasedSleeper == (~inFlight /\ ~wakeDue) => phase # "blocked"
Safety == NoCancelledSleeper /\ NoReleasedSleeper
CInitFixed == (CHECK_FATAL = TRUE) /\ (ARM_WAIT = TRUE)
CInitNoRecheck == (CHECK_FATAL = FALSE) /\ (ARM_WAIT = TRUE)
CInitNoArm == (CHECK_FATAL = TRUE) /\ (ARM_WAIT = FALSE)

=============================================================================
