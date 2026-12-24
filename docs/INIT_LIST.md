# Which pool slots are initialized

`lib/ir_init.ml` reads a program's common IR ([COMMON_IR.md](COMMON_IR.md)) and
checks rule S3 of [MEMORY_MODEL.md](MEMORY_MODEL.md): a slot that a pool or a
table hands out is uninitialized until it is zeroed or all of it is written
(GitHub issues #2139 and #2243). Each finding is an error of the compiler
(`lib/ir_check.ml`), in every compile. It changes no generated code and adds no
zeroing. `SPEC.md` has the rule as a program sees it.

## What it follows

A piece of storage is named by where it came from: a `region_alloc`, a slot
parameter, or a call that returns a slot. Its state is the set of its paths
(`k`, `s.x`, `a[2]`) that are written on every path to here. Values and locals
carry which storage they own and which path they point to. A write through a
pointer counts only when the pointer can name one path of one slot; a read
through it needs that path in every slot it can name.

A loop that fills an array is seen by a counter that starts at 0, steps by one
and has no other writes: "the elements below the counter are written" holds at
the head, and where `counter < N` is false the whole array is written.

Each function that handles slots gets a summary, computed until nothing
changes: which paths of a slot argument it reads before it writes them, whether
it writes the whole slot by every return, which slot arguments its result may
hold, and in which state a new slot in its result is. Nothing is annotated.

## What it does not follow

These count as not written, so a correct program can be refused. It then calls
`region_slot_zero`, or `assume_init` in `unsafe`:

- an element at an index that is neither a constant nor such a counter, and an
  array of more than 256 elements that is filled one constant index at a time;
- a write of part of a slice, or through a pointer to another type;
- a write to one of several slots that share a name, for example two slots of
  one struct, or one kept from an earlier turn of a loop.

These are not checked:

- the padding of a slot. Bytes for a user program or a device have the rules of
  `zero_fill` and byte views;
- local variables, which `lib/init_flow.ml` judges on the syntax tree, padding
  included;
- a slot that `region_take`, `region_take_held` or a last unpin hands out. It
  was whole when it was stored, and is taken as initialized.
