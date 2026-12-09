----------------------- MODULE TerminalSettingsWake -----------------------
\* GitHub issue #667: a terminal settings change that makes already queued
\* bytes readable (canonical to raw) racing a UART reader that is about to
\* publish Blocked. The settings commit installs the mode, asks
\* terminal_rx_pending and wakes Blocked UartRx readers in one process-run
\* guard section; the reader rechecks terminal_rx_pending (mode-aware) under
\* the guard that publishes Blocked. The reader's guarded section is split
\* into Recheck and Publish only so that a writer that skips the guard
\* (WAKE_LOCKED = FALSE) can fall inside it; with the guard, `held` keeps
\* the commit out of that window.
CONSTANT
    \* @type: Bool;
    RECHECK,
    \* @type: Bool;
    WAKE_LOCKED
VARIABLES
    \* @type: Bool;
    raw,
    \* @type: Bool;
    committed,
    \* @type: Bool;
    held,
    \* @type: Str;
    phase
vars == <<raw, committed, held, phase>>

\* One partial line is already queued; it is readable only in raw mode.
Pending == raw

Init ==
    /\ raw = FALSE
    /\ committed = FALSE
    /\ held = FALSE
    /\ phase = "start"

Decide ==
    /\ phase = "start"
    /\ phase' = IF Pending THEN "read" ELSE "decided"
    /\ UNCHANGED <<raw, committed, held>>

Recheck ==
    /\ phase = "decided"
    /\ ~held
    /\ phase' = IF RECHECK /\ Pending THEN "retry" ELSE "publishing"
    /\ held' = ~(RECHECK /\ Pending)
    /\ UNCHANGED <<raw, committed>>

Publish ==
    /\ phase = "publishing"
    /\ held
    /\ phase' = "blocked"
    /\ held' = FALSE
    /\ UNCHANGED <<raw, committed>>

Commit ==
    /\ ~committed
    /\ WAKE_LOCKED => ~held
    /\ committed' = TRUE
    /\ raw' = TRUE
    /\ phase' = IF phase = "blocked" THEN "retry" ELSE phase
    /\ UNCHANGED held

Retry ==
    /\ phase = "retry"
    /\ phase' = "start"
    /\ UNCHANGED <<raw, committed, held>>

Next == Decide \/ Recheck \/ Publish \/ Commit \/ Retry
Spec == Init /\ [][Next]_vars
NoLostWakeup == ~(phase = "blocked" /\ Pending)
Safety == NoLostWakeup
CInitFixed == (RECHECK = TRUE) /\ (WAKE_LOCKED = TRUE)
CInitNoRecheck == (RECHECK = FALSE) /\ (WAKE_LOCKED = TRUE)
CInitUnlocked == (RECHECK = TRUE) /\ (WAKE_LOCKED = FALSE)

=============================================================================
