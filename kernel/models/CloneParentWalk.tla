--------------------------- MODULE CloneParentWalk ---------------------------
\* Three fixed process roles: a parent, its constructing child, and the
\* parent's own parent (the ordinary reaper). Two CPUs suffice: the clone
\* CPU and a peer that may run the parent. No record slot is reused.
\*
\* The checked ordinary walk holds the cloning CPU's parent stack claim
\* until the child finishes construction or rolls back. A peer can only
\* reserve the parent after that claim is released. Ordinary reap still
\* needs Exited and a released stack, independently of clone admission.
\* The unfixed variant drops only the exclusion on releasing the clone
\* stack claim while the walk is active, so the peer and the ordinary
\* reaper can follow their otherwise unchanged transitions.

CONSTANT
    \* @type: Bool;
    KEEP_CLAIM

VARIABLES
    \* @type: Str;
    child,
    \* @type: Str;
    parent,
    \* @type: Str;
    stack,
    \* @type: Bool;
    walked,
    \* @type: Bool;
    walkOpen,
    \* @type: Bool;
    rootLive

vars == <<child, parent, stack, walked, walkOpen, rootLive>>

Init ==
    /\ child = "Absent"
    /\ parent = "Running"
    /\ stack = "Parent"
    /\ walked = FALSE
    /\ walkOpen = FALSE
    /\ rootLive = TRUE

Begin ==
    /\ child = "Absent"
    /\ parent = "Running"
    /\ stack = "Parent"
    /\ child' = "Walking"
    /\ parent' = "Suspended"
    /\ stack' = "Clone"
    /\ walkOpen' = TRUE
    /\ UNCHANGED <<walked, rootLive>>

WalkLeaf ==
    /\ child = "Walking"
    /\ walkOpen
    /\ ~walked
    /\ walked' = TRUE
    /\ UNCHANGED <<child, parent, stack, walkOpen, rootLive>>

EndWalk ==
    /\ child = "Walking"
    /\ walkOpen
    /\ walkOpen' = FALSE
    /\ UNCHANGED <<child, parent, stack, walked, rootLive>>

Install ==
    /\ child = "Walking"
    /\ walked
    /\ ~walkOpen
    /\ parent = "Suspended"
    /\ stack = "Clone"
    /\ child' = "Installed"
    /\ parent' = "Ready"
    /\ UNCHANGED <<stack, walked, walkOpen, rootLive>>

Rollback ==
    /\ child = "Walking"
    /\ ~walkOpen
    /\ parent = "Suspended"
    /\ stack = "Clone"
    /\ child' = "RolledBack"
    /\ parent' = "Running"
    /\ stack' = "Parent"
    /\ UNCHANGED <<walked, walkOpen, rootLive>>

LeaveCloneStack ==
    /\ stack = "Clone"
    /\ \/ child = "Installed"
       \/ ~KEEP_CLAIM /\ walkOpen
    /\ parent' = "Ready"
    /\ stack' = "Free"
    /\ UNCHANGED <<child, walked, walkOpen, rootLive>>

ReserveParent ==
    /\ parent = "Ready"
    /\ stack = "Free"
    /\ parent' = "Reserved"
    /\ UNCHANGED <<child, stack, walked, walkOpen, rootLive>>

HandoffParent ==
    /\ parent = "Reserved"
    /\ stack = "Free"
    /\ parent' = "Running"
    /\ stack' = "Parent"
    /\ UNCHANGED <<child, walked, walkOpen, rootLive>>

ParentExit ==
    /\ parent = "Running"
    /\ child # "Absent"
    /\ parent' = "Exited"
    /\ UNCHANGED <<child, stack, walked, walkOpen, rootLive>>

LeaveExitedStack ==
    /\ parent = "Exited"
    /\ stack = "Parent"
    /\ stack' = "Free"
    /\ UNCHANGED <<child, parent, walked, walkOpen, rootLive>>

ReaperTake ==
    /\ parent = "Exited"
    /\ stack = "Free"
    /\ parent' = "Reaping"
    /\ UNCHANGED <<child, stack, walked, walkOpen, rootLive>>

RetireParentRoot ==
    /\ parent = "Reaping"
    /\ rootLive
    /\ rootLive' = FALSE
    /\ UNCHANGED <<child, parent, stack, walked, walkOpen>>

RemoveParent ==
    /\ parent = "Reaping"
    /\ ~rootLive
    /\ parent' = "Removed"
    /\ UNCHANGED <<child, stack, walked, walkOpen, rootLive>>

\* Separate labels give TLC coverage of completed reaps of the same
\* parent after success, early rollback, and rollback after observation.
RemoveAfterInstall == child = "Installed" /\ RemoveParent
RemoveAfterEarlyRollback == child = "RolledBack" /\ ~walked /\ RemoveParent
RemoveAfterWalkRollback == child = "RolledBack" /\ walked /\ RemoveParent

Done ==
    /\ parent = "Removed"
    /\ UNCHANGED vars

Next ==
    \/ Begin
    \/ WalkLeaf
    \/ EndWalk
    \/ Install
    \/ Rollback
    \/ LeaveCloneStack
    \/ ReserveParent
    \/ HandoffParent
    \/ ParentExit
    \/ LeaveExitedStack
    \/ ReaperTake
    \/ RetireParentRoot
    \/ RemoveAfterInstall
    \/ RemoveAfterEarlyRollback
    \/ RemoveAfterWalkRollback
    \/ Done

TypeOK ==
    /\ child \in {"Absent", "Walking", "Installed", "RolledBack"}
    /\ parent \in {"Running", "Suspended", "Ready", "Reserved",
                    "Exited", "Reaping", "Removed"}
    /\ stack \in {"Parent", "Clone", "Free"}
    /\ walked \in BOOLEAN
    /\ walkOpen \in BOOLEAN
    /\ rootLive \in BOOLEAN

WalkRootLive == walkOpen => rootLive

Spec == Init /\ [][Next]_vars

CInitFixed == KEEP_CLAIM = TRUE
CInitEarlyLeave == KEEP_CLAIM = FALSE

=============================================================================
