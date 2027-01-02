# The model state check

GitHub issue #2141. `scripts/buildcheck_model_state.py` compares a TLA+
model under `kernel/models/` with what the compiled kernel writes, and with
the lock that it holds while it writes. `make kernelbuild` runs it on the
skeleton facts of the QEMU and the RPi5 kernel.

`buildcheck_model_function_map.py` asks that a function which a model names
still exists and that it did not change since review. It cannot see a
function that no row names. This check starts from the other side, from the
state.

It covers `LogRing.tla`, `ParentLink.tla`, `StackOwnership.tla`,
`ThreadGroupExit.tla`, `TickWake.tla` and `Wait4Block.tla`. The other models have no state table
yet (#2141 is open). The order follows how many functions write the state
behind each model: after the first two, `Wait4Block`, `TickWake` and
`ThreadGroupExit` had the most writers that a table can say something about.

`TaskMutexAdaptive.tla` has more, and is left out: its state is one private
word, `TaskMutex.word`, and its writers are the lock and unlock functions'
callers, so a table would list every user of a file lock and say nothing
about the protocol.

## The same function in several models

`ProcessStateCell.value` and the other words of a process record are behind
several models. Each covered model classifies every writer of its own, so a
probe, a boot function or a record removal has a row, and a review stamp, in
each of them. A change to one is reviewed against each model.

## The tables

Each covered model has these tables in its section of
`kernel/models/README.md`, beside its action table.

The state table has one row for each TLA+ variable:

| Variable | Kernel state | Changed in |
| --- | --- | --- |

The kernel state is a list of globals and `Struct.field` names, or
`none: <why>` with `-` in the last cell. A variable may have more than one
row, and two variables may share one location (a state and its payload). The
last cell is one of:

- ``hold of `Type` ``: every write is made while a value of the guard type is
  held, and one step does not give the hold up between its writes;
- `one atomic read-modify-write`: every write is a read-modify-write, and a
  step has one;
- `one atomic operation`: a read-modify-write or an atomic store, and one in
  a step.

The accessor table names the functions that write for their caller. Their
writes count as the caller's writes.

The "Writes with no action" table names a function, the variables that it
writes without an action of the model changing them, and why that is safe.
The reason has one of the forms of the dropped column (modelled elsewhere,
guarded, irrelevant to a property). The Reviewed cell is a hash of the
function's compiled body, as in the action table, so `make
model-map-restamp` rewrites it and a changed function asks for a new review.

## What fails

- a variable of the model with no state row, or a state that neither kernel
  declares;
- a function that writes mapped state and is not in an action row, not in the
  "Writes with no action" table and not an accessor;
- a function in an action row that writes a variable which none of its
  actions changes, unless a "Writes with no action" row names that variable;
- a write without the hold, or a write after a hold that already wrote was
  given up;
- a plain store, or a second read-modify-write, where the table asks for one
  atomic operation;
- an accessor or a "Writes with no action" row for a function that writes no
  mapped state.

Each run also plants defects and requires the check to refuse them: every
writer is taken out of the tables in turn, a variable loses its state row, a
hold is split between two writes, a read-modify-write becomes a plain store
and gets a second one.

## The skeleton

`--facts DIR` writes `skeleton.tsv` (`lib/ir_skeleton.ml`) from the common
IR ([COMMON_IR.md](COMMON_IR.md)). For each function it has the block graph,
and in each block the writes, the calls with what their arguments refer to,
and the values that a call gives or takes. It knows no model and no lock. A
new consumer changes the first line, which names the format.

A write is named by where its place starts (a global, a parameter, or
unknown) and by the struct fields on the way. A write of a whole struct
counts as a write of each field that the struct holds by value. A write
that starts at a parameter counts where the function is called. A reference
to mapped state that is stored, returned or given to an extern function
counts as a write.

## Limits

- A write that a machine instruction or assembly makes is not seen.
- A pointer that was loaded from memory, returned by a call or made from an
  integer starts at unknown. A write through it is found only by the field
  names of its own path, so a write of a mapped global through such a
  pointer is not found.
- Only writes are checked. A step that reads in one hold and writes in
  another is not found.
- A write counts whether or not its condition can be true at that call. A
  function that writes only to initialise has to be read through one that
  does not write.
- Writes are told apart by field, not by record. A function that writes the
  state of two processes in one step looks like one that writes one.
- The same instruction after a release counts as the next turn of a loop, so
  a loop that writes one state in two holds by one instruction is not found.
- A call is followed for its holds only when the callee is in a row of the
  same action.
- The check does not show that a function performs the action of its row,
  only that the action changes what the function writes. That stays with the
  review and the trace checks.

## Cost

Measured on 2026-12-27 against 373140220, the commit before the check, with
`scripts/space_delta.py`: text, data, BSS and usable RAM of both linked
kernels are unchanged, and both production images are byte-identical. The
check reads compiler output only and adds nothing to a kernel.

Writing `skeleton.tsv` raises the compile's allocation for the QEMU
`main.o` from 1,014,155,556 to 1,027,245,032 words (1.3%, 93% of its
budget). The check itself runs about 4 s on both skeletons with two models,
and about 8 s with five (measured on 2026-12-27, one host).
