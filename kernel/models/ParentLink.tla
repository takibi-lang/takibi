----------------------------- MODULE ParentLink -----------------------------
EXTENDS Integers

(***************************************************************************)
(* What a process reads of its own parent state with no lock, while        *)
(* another CPU reaps the parent (GitHub issues #2181, #2935). PID 1 alone  *)
(* is "Root": a process that had a parent must never read that, or it takes *)
(* PID 1's exit, which never finishes.                                     *)
(*                                                                         *)
(* The state is one word, and a reap moves it from "Linked" to "Orphaned"  *)
(* with one store. A read takes no lock, so it can come between any two    *)
(* stores, also two that one hold of the run lock covers.                  *)
(*                                                                         *)
(* SPLIT = TRUE is a reap that stores twice, "Root" and then "Orphaned".   *)
(* That is what the two booleans has_parent and orphaned showed a reader,  *)
(* and what a writer that unlinks a child and then orphans it would show.  *)
(* It loses ChildNeverRoot.                                                *)
(***************************************************************************)

CONSTANT
    \* @type: Bool;
    SPLIT

VARIABLES
    \* @type: Str;
    link,       \* "Root" | "Linked" | "Orphaned": the word
    \* @type: Str;
    life,       \* "Made" | "Running" | "Left": the child
    \* @type: Bool;
    halfway,    \* only the SPLIT reap: its first store is made
    \* @type: Str;
    seen        \* "None", or the last value the child read of itself

vars == <<link, life, halfway, seen>>

Init ==
    /\ link = "Root"
    /\ life = "Made"
    /\ halfway = FALSE
    /\ seen = "None"

\* The hold that publishes a child gives it its parent, before it runs.
Publish ==
    /\ life = "Made"
    /\ link' = "Linked"
    /\ life' = "Running"
    /\ UNCHANGED <<halfway, seen>>

\* The child asks about itself, with no lock.
Read ==
    /\ life = "Running"
    /\ seen' = link
    /\ UNCHANGED <<link, life, halfway>>

\* The parent is reaped, or the child is a thread: one store.
Orphan ==
    /\ ~SPLIT
    /\ link = "Linked"
    /\ link' = "Orphaned"
    /\ UNCHANGED <<life, halfway, seen>>

SplitClear ==
    /\ SPLIT
    /\ ~halfway
    /\ link = "Linked"
    /\ link' = "Root"
    /\ halfway' = TRUE
    /\ UNCHANGED <<life, seen>>

SplitMark ==
    /\ halfway
    /\ link' = "Orphaned"
    /\ halfway' = FALSE
    /\ UNCHANGED <<life, seen>>

\* The child is reaped, or its clone failed. Both take the run lock, which
\* the two stores of the SPLIT reap are under. It does not read after this.
Leave ==
    /\ life = "Running"
    /\ ~halfway
    /\ life' = "Left"
    /\ link' = IF link = "Linked" THEN "Root" ELSE link
    /\ UNCHANGED <<halfway, seen>>

Done ==
    /\ life = "Left"
    /\ UNCHANGED vars

Next ==
    \/ Publish
    \/ Read
    \/ Orphan
    \/ SplitClear
    \/ SplitMark
    \/ Leave
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ link \in {"Root", "Linked", "Orphaned"}
    /\ life \in {"Made", "Running", "Left"}
    /\ halfway \in BOOLEAN
    /\ seen \in {"None", "Root", "Linked", "Orphaned"}

\* A child never answers that it is PID 1.
ChildNeverRoot == seen # "Root"

Safety == TypeOK /\ ChildNeverRoot

CInitFixed == SPLIT = FALSE
CInitSplit == SPLIT = TRUE

=============================================================================
