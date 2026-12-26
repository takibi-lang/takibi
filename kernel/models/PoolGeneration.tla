--------------------------- MODULE PoolGeneration ---------------------------
(***************************************************************************)
(* GitHub issue #2421: one slot of a RegionPool whose generation has a     *)
(* word of its own, as on a target with 32-bit words                       *)
(* (lib/region_builtin.ml). The slot's other word holds its state and its  *)
(* pins. Every change of the state word is one store or one                *)
(* compare-and-swap, and a compare-and-swap no longer covers the           *)
(* generation. The question is what keeps the two words together.          *)
(*                                                                         *)
(* Memory is weak. Each word is the sequence of the values written to it,  *)
(* and each CPU has a place in it: a load may answer with any value from   *)
(* that place on, a compare-and-swap reads the last one. A release store   *)
(* leaves the writer's places beside the value, and an acquire load of it  *)
(* takes them over. The pool's lock does this, and so does the state word. *)
(* The generation word is written and read with plain accesses.            *)
(*                                                                         *)
(* A handle is a generation that anybody may keep for ever and use at any  *)
(* time, on any CPU, with no order: the set `handles`. Each allocation has *)
(* an identity that never repeats (ghost), so a handle that reaches        *)
(* another allocation than the one it was made for shows as `bad`.         *)
(*                                                                         *)
(* fixed: the code. anyorder: the state word neither releases nor          *)
(* acquires, and region_alloc writes the state before the generation; it   *)
(* must pass, which says that the lock alone keeps the words together.     *)
(* Controls, each of which must fail: pinunlocked, region_pin without the  *)
(* pool's lock (the slot is freed and allocated again between the two      *)
(* loads and the swap); noorder, a lock that excludes and orders nothing,  *)
(* with a state word that orders nothing either; nozero, region_pool_grow  *)
(* leaves the generation word as it found it; wrap, the pool's counter     *)
(* starts again after its last value.                                      *)
(*                                                                         *)
(* Bounds: two CPUs with at most one permission or pin each, MAXGEN        *)
(* generations, MAXST writes of the state word.                            *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    \* @type: Int;
    MAXGEN,       \* the last generation the pool hands out
    \* @type: Int;
    MAXST,        \* writes of the state word, in all (finite state)
    \* @type: Bool;
    PIN_LOCKED,   \* region_pin holds the pool's lock
    \* @type: Bool;
    LOCK_ORDERS,  \* the lock is an acquire and its release a release
    \* @type: Bool;
    STATE_ORDERS, \* the state word's loads acquire and its stores release
    \* @type: Bool;
    GEN_FIRST,    \* region_alloc writes the generation, then the state
    \* @type: Bool;
    GROW_ZEROES,  \* region_pool_grow writes 0 to the generation word
    \* @type: Bool;
    COUNTER_STOPS \* region_alloc refuses after MAXGEN

CPUs == {1, 2}
MaxPins == 2

VARIABLES
    \* @type: Seq({s: Str, pins: Int, gp: Int});
    st,        \* the state word's values; gp is the place in `gen` released
    \* @type: Seq(Int);
    gen,       \* the generation word's values
    \* @type: Int -> Int;
    sp,        \* each CPU's place in st
    \* @type: Int -> Int;
    gp,        \* each CPU's place in gen
    \* @type: Int;
    lock,      \* the CPU that holds the pool's lock, 0 for none
    \* @type: Int;
    lsp,       \* the places the last unlock released
    \* @type: Int;
    lgp,
    \* @type: Int -> Str;
    pc,
    \* @type: Int -> Str;
    owns,      \* "none", "slot", "release" (RegionReleaseSlot) or "pin"
    \* @type: Int -> {gen: Int, id: Int};
    hand,      \* the handle region_pin was given
    \* @type: Int -> {s: Str, pins: Int, gp: Int};
    seen,      \* the state word region_pin loaded
    \* @type: Int;
    count,     \* the pool's generation counter, written under the lock
    \* @type: Set({gen: Int, id: Int});
    handles,   \* every handle ever made
    \* @type: Int;
    id,        \* the allocation in the slot, 0 for none (ghost)
    \* @type: Int;
    idGen,     \* the generation that allocation was given (ghost)
    \* @type: Int;
    ids,       \* allocations so far (ghost)
    \* @type: Str;
    bad        \* "no", or the kind of operation that has just reached a
               \* wrong allocation (ghost)

vars == <<st, gen, sp, gp, lock, lsp, lgp, pc, owns, hand, seen, count,
          handles, id, idGen, ids, bad>>

\* @type: (Int, Int) => Int;
Max(a, b) == IF a > b THEN a ELSE b

NoHandle == [gen |-> 0, id |-> 0]
FreeWord == [s |-> "Free", pins |-> 0, gp |-> 1]

Init ==
    /\ st = <<FreeWord>> /\ gen = <<0>>
    /\ sp = [c \in CPUs |-> 1] /\ gp = [c \in CPUs |-> 1]
    /\ lock = 0 /\ lsp = 1 /\ lgp = 1
    /\ pc = [c \in CPUs |-> "idle"]
    /\ owns = [c \in CPUs |-> "none"]
    /\ hand = [c \in CPUs |-> NoHandle]
    /\ seen = [c \in CPUs |-> FreeWord]
    /\ count = 0 /\ handles = {} /\ id = 0 /\ idGen = 0 /\ ids = 0
    /\ bad = "no"

Last == st[Len(st)]
Room == Len(st) < MAXST

\* Where a CPU stands once it has the lock.
\* @type: Int => Int;
LockedSp(c) == IF LOCK_ORDERS THEN Max(sp[c], lsp) ELSE sp[c]
\* @type: Int => Int;
LockedGp(c) == IF LOCK_ORDERS THEN Max(gp[c], lgp) ELSE gp[c]

\* Its place in gen after it loaded the state value number i.
\* @type: (Int, Int) => Int;
AfterLoad(g, i) == IF STATE_ORDERS THEN Max(g, st[i].gp) ELSE g

\* @type: (Str, Int, Int) => {s: Str, pins: Int, gp: Int};
Word(s, pins, place) ==
    [s |-> s, pins |-> pins, gp |-> IF STATE_ORDERS THEN place ELSE 1]

\* The generations a CPU at place g may read.
\* @type: Int => Set(Int);
GenSeen(g) == {gen[j] : j \in {k \in DOMAIN gen : k >= g}}

\* A critical section that ends here with the CPU at places s and g.
\* @type: (Int, Int, Int) => Bool;
Section(c, s, g) ==
    /\ sp' = [sp EXCEPT ![c] = s] /\ gp' = [gp EXCEPT ![c] = g]
    /\ lock' = 0 /\ lsp' = s /\ lgp' = g

\* @type: Str => Bool;
Judge(what) == bad' = what

----------------------------------------------------------------------------
(* region_alloc, in the lock: two stores with a window between them. *)

NextGen == IF count < MAXGEN THEN count + 1 ELSE 1

AllocFirst(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "none" /\ lock = 0 /\ Room
    /\ ids <= MAXGEN
    /\ COUNTER_STOPS => count < MAXGEN
    /\ \E i \in DOMAIN st :
        LET g == AfterLoad(LockedGp(c), i) IN
        /\ i >= LockedSp(c) /\ st[i].s = "Free"
        /\ lock' = c
        /\ count' = NextGen /\ ids' = ids + 1
        /\ IF GEN_FIRST
              THEN /\ gen' = Append(gen, NextGen)
                   /\ gp' = [gp EXCEPT ![c] = Len(gen) + 1]
                   /\ sp' = [sp EXCEPT ![c] = i]
                   /\ UNCHANGED <<st, id, idGen>>
              ELSE /\ st' = Append(st, Word("Out", 0, g))
                   /\ sp' = [sp EXCEPT ![c] = Len(st) + 1]
                   /\ gp' = [gp EXCEPT ![c] = g]
                   /\ id' = ids + 1 /\ idGen' = NextGen
                   /\ UNCHANGED gen
    /\ pc' = [pc EXCEPT ![c] = "alloc"]
    /\ UNCHANGED <<lsp, lgp, owns, hand, seen, handles, bad>>

AllocSecond(c) ==
    /\ pc[c] = "alloc"
    /\ IF GEN_FIRST
          THEN /\ st' = Append(st, Word("Out", 0, gp[c]))
               /\ Section(c, Len(st) + 1, gp[c])
               /\ id' = ids /\ idGen' = count
               /\ UNCHANGED gen
          ELSE /\ gen' = Append(gen, count)
               /\ Section(c, sp[c], Len(gen) + 1)
               /\ UNCHANGED <<st, id, idGen>>
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ owns' = [owns EXCEPT ![c] = "slot"]
    /\ UNCHANGED <<hand, seen, count, handles, ids, bad>>

(* region_give, and region_hold in the same way: the slot's owner reads its *)
(* generation into a handle and stores Live. *)
Give(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "slot" /\ lock = 0 /\ Room
    /\ \E g \in GenSeen(LockedGp(c)) :
        /\ handles' = handles \union {[gen |-> g, id |-> id]}
        /\ st' = Append(st, Word("Live", 0, LockedGp(c)))
        /\ Judge(IF g = idGen THEN "no" ELSE "give")
    /\ Section(c, Len(st) + 1, LockedGp(c))
    /\ owns' = [owns EXCEPT ![c] = "none"]
    /\ UNCHANGED <<gen, pc, hand, seen, count, id, idGen, ids>>

(* region_take, and region_take_held in the same way. The state it read had *)
(* no pin, and only the lock's holder could add one, so its loads and its   *)
(* store are one step. *)
Take(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "none" /\ lock = 0 /\ Room
    /\ \E h \in handles, i \in DOMAIN st :
        LET g == AfterLoad(LockedGp(c), i) IN
        /\ i >= LockedSp(c) /\ st[i].s = "Live" /\ st[i].pins = 0
        /\ h.gen \in GenSeen(g)
        /\ st' = Append(st, Word("Out", 0, g))
        /\ Section(c, Len(st) + 1, g)
        /\ Judge(IF h.id = id /\ Last.s = "Live" THEN "no" ELSE "take")
    /\ owns' = [owns EXCEPT ![c] = "slot"]
    /\ UNCHANGED <<gen, pc, hand, seen, count, handles, id, idGen, ids>>

Free(c) ==
    /\ pc[c] = "idle" /\ owns[c] \in {"slot", "release"} /\ lock = 0 /\ Room
    /\ st' = Append(st, Word("Free", 0, LockedGp(c)))
    /\ Section(c, Len(st) + 1, LockedGp(c))
    /\ owns' = [owns EXCEPT ![c] = "none"]
    /\ id' = 0 /\ idGen' = 0
    /\ UNCHANGED <<gen, pc, hand, seen, count, handles, ids, bad>>

----------------------------------------------------------------------------
(* region_pin: load the state, load the generation, swap the state. An     *)
(* unpin or a retire of the other CPU, which take no lock, can come        *)
(* between any two. A refusal ends the section at once. *)

PinState(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "none" /\ Room
    /\ PIN_LOCKED => lock = 0
    /\ LET s == IF PIN_LOCKED THEN LockedSp(c) ELSE sp[c]
           g == IF PIN_LOCKED THEN LockedGp(c) ELSE gp[c] IN
       \E h \in handles, i \in DOMAIN st :
        /\ i >= s /\ st[i].s = "Live" /\ st[i].pins < MaxPins
        /\ hand' = [hand EXCEPT ![c] = h]
        /\ seen' = [seen EXCEPT ![c] = st[i]]
        /\ sp' = [sp EXCEPT ![c] = i]
        /\ gp' = [gp EXCEPT ![c] = AfterLoad(g, i)]
    /\ lock' = IF PIN_LOCKED THEN c ELSE lock
    /\ pc' = [pc EXCEPT ![c] = "pingen"]
    /\ UNCHANGED <<st, gen, lsp, lgp, owns, count, handles, id, idGen, ids, bad>>

\* The end of a region_pin with the CPU at places s and g.
\* @type: (Int, Int, Int) => Bool;
PinEnd(c, s, g) ==
    IF PIN_LOCKED THEN Section(c, s, g)
    ELSE /\ sp' = [sp EXCEPT ![c] = s] /\ gp' = [gp EXCEPT ![c] = g]
         /\ UNCHANGED <<lock, lsp, lgp>>

PinGeneration(c) ==
    /\ pc[c] = "pingen"
    /\ \E j \in DOMAIN gen :
        /\ j >= gp[c]
        /\ IF gen[j] = hand[c].gen
              THEN /\ gp' = [gp EXCEPT ![c] = j]
                   /\ pc' = [pc EXCEPT ![c] = "pinswap"]
                   /\ UNCHANGED <<sp, lock, lsp, lgp>>
              ELSE /\ PinEnd(c, sp[c], j)
                   /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<st, gen, owns, hand, seen, count, handles, id, idGen, ids, bad>>

\* A swap that fails starts region_pin's loop again: the next PinState.
PinSwap(c) ==
    /\ pc[c] = "pinswap" /\ Room
    /\ IF Last.s = seen[c].s /\ Last.pins = seen[c].pins
          THEN /\ st' = Append(st, Word("Live", Last.pins + 1,
                                        AfterLoad(gp[c], Len(st))))
               /\ owns' = [owns EXCEPT ![c] = "pin"]
               /\ Judge(IF hand[c].id = id THEN "no" ELSE "pin")
               /\ PinEnd(c, Len(st) + 1, AfterLoad(gp[c], Len(st)))
          ELSE /\ PinEnd(c, Len(st), AfterLoad(gp[c], Len(st)))
               /\ UNCHANGED <<st, owns, bad>>
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<gen, hand, seen, count, handles, id, idGen, ids>>

(* region_pin_generation: a pin's holder reads the generation, no lock. *)
PinnedGeneration(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "pin"
    /\ \E i \in DOMAIN st :
        LET g == AfterLoad(gp[c], i) IN
        /\ i >= sp[c]
        /\ \E seenGen \in GenSeen(g) :
            Judge(IF seenGen = idGen THEN "no" ELSE "pinned")
        /\ sp' = [sp EXCEPT ![c] = i] /\ gp' = [gp EXCEPT ![c] = g]
    /\ UNCHANGED <<st, gen, lock, lsp, lgp, pc, owns, hand, seen, count,
                   handles, id, idGen, ids>>

(* region_unpin and region_retire, without the lock. Each is a loop on a    *)
(* compare-and-swap of the whole state word, so the step that succeeds is   *)
(* one change of the last value. *)

\* @type: (Int, Str) => Bool;
Drop(c, live) ==
    /\ pc[c] = "idle" /\ owns[c] = "pin" /\ Room
    /\ LET s == IF Last.s = "Dying" \/ live = "Dying" THEN "Dying" ELSE "Live"
           last == s = "Dying" /\ Last.pins = 1
           g == AfterLoad(gp[c], Len(st)) IN
        /\ st' = Append(st, Word(IF last THEN "Out" ELSE s, Last.pins - 1, g))
        /\ owns' = [owns EXCEPT ![c] = IF last THEN "release" ELSE "none"]
        /\ sp' = [sp EXCEPT ![c] = Len(st) + 1]
        /\ gp' = [gp EXCEPT ![c] = g]
    /\ UNCHANGED <<gen, lock, lsp, lgp, pc, hand, seen, count, handles, id,
                   idGen, ids, bad>>

Unpin(c) == Drop(c, "Live")
Retire(c) == Last.s = "Live" /\ Drop(c, "Dying")

----------------------------------------------------------------------------
(* region_handle_current makes a handle of whatever is in the slot, in any  *)
(* state. For a Free slot the handle belongs to no allocation. *)
HandleCurrent(c) ==
    /\ pc[c] = "idle" /\ lock = 0
    /\ \E i \in DOMAIN st :
        LET g == AfterLoad(LockedGp(c), i) IN
        /\ i >= LockedSp(c)
        /\ \E seenGen \in GenSeen(g) :
            handles' = handles \union {[gen |-> seenGen, id |-> id]}
        /\ Section(c, i, g)
    /\ UNCHANGED <<st, gen, pc, owns, hand, seen, count, id, idGen, ids, bad>>

(* region_pool_shrink gives the chunk away, its next owner writes any value *)
(* to it, and region_pool_grow takes it back at the same address. *)
Regrow(c) ==
    /\ pc[c] = "idle" /\ owns[c] = "none" /\ lock = 0 /\ Room
    /\ \E i \in DOMAIN st, junk \in 1 .. MAXGEN :
        /\ i >= LockedSp(c) /\ st[i].s = "Free"
        /\ gen' = IF GROW_ZEROES THEN gen \o <<junk, 0>> ELSE Append(gen, junk)
        /\ st' = Append(st, Word("Free", 0, Len(gen')))
    /\ Section(c, Len(st'), Len(gen'))
    /\ UNCHANGED <<pc, owns, hand, seen, count, handles, id, idGen, ids, bad>>

----------------------------------------------------------------------------

Next == \E c \in CPUs :
    \/ AllocFirst(c) \/ AllocSecond(c) \/ Give(c) \/ Take(c) \/ Free(c)
    \/ PinState(c) \/ PinGeneration(c) \/ PinSwap(c) \/ PinnedGeneration(c)
    \/ Unpin(c) \/ Retire(c) \/ HandleCurrent(c) \/ Regrow(c)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ Len(st) \in 1 .. MAXST /\ lock \in {0} \union CPUs
    /\ \A c \in CPUs : sp[c] \in 1 .. Len(st) /\ gp[c] \in 1 .. Len(gen)
    /\ count \in 0 .. MAXGEN /\ ids \in 0 .. MAXGEN + 1

\* A handle pins or takes only the allocation it was made for, and
\* region_give and region_pin_generation answer with its generation.
RightAllocation == bad = "no"

\* The part of it that #2421 asks for; pinunlocked and noorder must lose it.
NoStalePin == bad # "pin"

\* What a reader sees that has stopped every CPU between any two steps
\* (region_pool_generation_unproven, region_pool_inspect_unproven): a slot it
\* finds Live has its own allocation's generation beside it.
StoppedReadOk ==
    Last.s = "Live" => gen[Len(gen)] = idGen

Safety == TypeOK /\ RightAllocation /\ StoppedReadOk

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

\* @type: (Bool, Bool, Bool, Bool, Bool, Bool) => Bool;
CInitBase(pin, lockorders, stateorders, genfirst, zero, stops) ==
    /\ MAXGEN = 2 /\ MAXST = 9
    /\ PIN_LOCKED = pin /\ LOCK_ORDERS = lockorders
    /\ STATE_ORDERS = stateorders /\ GEN_FIRST = genfirst
    /\ GROW_ZEROES = zero /\ COUNTER_STOPS = stops

CInitFixed == CInitBase(TRUE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitAnyOrder == CInitBase(TRUE, TRUE, FALSE, FALSE, TRUE, TRUE)
CInitPinUnlocked == CInitBase(FALSE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitNoOrder == CInitBase(TRUE, FALSE, FALSE, TRUE, TRUE, TRUE)
CInitNoZero == CInitBase(TRUE, TRUE, TRUE, TRUE, FALSE, TRUE)
CInitWrap == CInitBase(TRUE, TRUE, TRUE, TRUE, TRUE, FALSE)

=============================================================================
