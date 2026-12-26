# The reference interpreter

`lib/ir_interp.ml` runs a program's common IR ([COMMON_IR.md](COMMON_IR.md))
one instruction at a time and stops at the first instruction that breaks a rule
of [MEMORY_MODEL.md](MEMORY_MODEL.md). It exists to find disagreements: when a
program that the compiler accepts is stopped here, the document, the checker,
the lowering or the interpreter is wrong. Correct the document first if it is
the document.

It is slow (about 3,000,000 instructions a second) and simple on purpose.

## Running it

```sh
main.exe FILES --external-entry main --internal-ir-run main -o unused.o
```

This checks the program and runs `main` instead of generating code. `-o` is
needed as always, but nothing is written. A program that starts with
`app_main` needs the `linux_user` files that define `main`, as in the
Makefile's rule for `linux_user`.

| Exit status | Meaning |
| --- | --- |
| the program's own | it ran to its end, or called `linux_exit` (the wrapper of the external `linux_exit_asm`). As for a process, the low 8 bits of the integer that the entry function returns; 0 when it returns nothing. Another result type is refused |
| 124 | **violation**: a rule of the memory model, or something the checker claimed, does not hold |
| 125 | **trap**: a check that the program itself makes has failed. This is defined behaviour |
| 126 | **refused**: the interpreter cannot run this |

The reason goes to standard error, with the instruction and the calls that led
to it:

```text
ir-run: violation: 100 is not a value of type '{0..<8 as usize}'
  at 1715.tkb:10:22 in f
  %3 = load copy plain @g_idx : {0..<8 as usize}
  f called at 1715.tkb:14:28 in app_main
```

(The checker rejects this program since #1714. The report is from a checker
without that rule.)

Code generation does not run, so a program that it would reject because a
run-time check remains can run here, and may end as a trap.

## What it checks

Memory is a set of objects. Each has an address that is never used again, a
size, and for each byte whether it was written. A pointer remembers the object
it was made from, also through a cast to `usize`, arithmetic and a cast back.

| Check | Rule |
| --- | --- |
| an access is inside the object its pointer was made from | section 8, obligation 1 |
| that object is live: not a local whose scope or function has ended | obligation 1; section 2, "live" |
| every byte that a read needs was written; padding, and the payloads of other cases, are not needed | obligation 2 |
| a stored struct, variant or tuple brings no padding: a copy, a call result, a by-value argument, a payload and an element that `slice_copy` wrote leave the padding of their target unwritten, also where it was cleared before. A byte read of it is reported (#2468) | obligation 2 |
| a moved value is not read again | section 8, "move a linear value" |
| a value is one of its type: `bool`, an exhaustive enum, a variant's case, `*align(N)`, `multiple(N)` | obligation 3 |
| a value is in the range of its type **at that instruction** | the checker's own facts, F1 to F6 |
| an index, a range, a divisor or a cast that the checker proved, or `unsafe` promised, does not fail | the evidence in the IR |
| the ranges of one `slice_copy` do not overlap | section 8, memory helpers |
| nothing writes a string literal or an immutable global | |
| an atomic access is aligned | section 8, cells |
| a reference or slice is made only of live storage | section 8, raw pointers |

### Borrows

A pointer also remembers the borrow it was made from, and a borrow the one it
was derived from. A raw pointer made from a place is a borrow of that place,
exclusive or shared as `lib/ir_raw.ml` says (#2414); one made from another raw
pointer acts for the same borrow as that one. An address that was kept as a
number acts for the borrow of a cast only while that lasts. A borrow
lends all its bytes and ends at the first access to any of them that conflicts
with it and does not go through it. That alone is legal: by B3 a borrow lasts
until its last use. A later use of the ended borrow, or of anything derived
from it, is the violation, and the report names both places.

| Event | Ends | Rule |
| --- | --- | --- |
| a write, or a new exclusive borrow | every borrow of an overlapping place, except those it goes through | B1, B2, B5 |
| a read, or a new shared borrow | the exclusive ones | B1 |
| an atomic operation on a cell | the exclusive ones | B2 |
| a load of a reference or a writable slice | as a new borrow derived from it | B4 |

Reported at once:

- an access that would end a borrow given to a `borrow` parameter of a call
  that still runs (B3)
- a write to, or a second exclusive borrow of, what a reserved borrow lends
  (E4). Reads are legal until `Activate`
- a write through a shared borrow (B8)
- an access outside the bytes that were lent (obligation 5)

### Authorities

An authority is a value in a local, and what is reached with it borrows that
local (B9). So the rules for borrows apply: when the owner or guard is moved,
everything reached with it ends. A view has no bytes; its local gets one here
so that the same holds for it.

| Check | Rule |
| --- | --- |
| a place `under` a guard, a CPU value, a stop token or a slot token is not used after that is given up | B9 |
| the same for a result whose type names the authority (`-> &mut T @ n`). `!{loan_transfer}` moves it to the authority of the signature | B9 |
| a linear value is not overwritten, and its scope does not end, before it is consumed | section 2, "consumed exactly once" |
| arguments that name one index (`G[l]` and `*T @ l`) have the same index at run time | indexed types |
| a handle is not read after a function that `invalidates_T`, unless its witness is still held | SPEC.md, handles |

The names the checker gives to indices are not compared here, but the numbers
and addresses they stand for. That is how #2087 is found.

No unit test reaches these checks, because the checker rejects every program
tried:

- a second move of a view
- a place reached with a guard that is already gone
- a borrow that outlives a `preempt_off` block
- a result used after the authority that its type names is given up

`!{loan_transfer}` is tested only by `record_loans` in `make ir-interp-check`.

The narrowed types make each value a test of the checker. A fact that a call
made false is reported at the first load that relies on it.

The checker now rejects the programs of #1714, #1715, #1747, #1778, #2015,
#2087, #2254, #2256 and #2257. The unit tests still show that they are reported
here: each checks the rejection, then runs the program with the rule turned
off, and the correct program beside it runs under the same broken checker. The
fault controls are `Type_inf.fault_unnamed_writes` and `Init_flow.fault_silent`. They are only for
the tests; no command line flag sets them.

## What it does not check yet

These run without a report, so a clean run says nothing about them:

- a struct that holds a writable slice and is copied: both copies act for one
  borrow
- a pointer that lost its origin: an access through it ends no borrow
- a raw pointer to plain data with its own lock or atomic word beside it: it is
  an alias without a borrow, and does not end with an authority
- a view inside a struct, a tuple or a variant. Only a view in a local, or a
  parameter, has storage that can be borrowed and moved out of
- S1; what a pin permits (S2); that a new pool slot is uninitialized (S3): it
  holds its old contents here. S4 only as far as a value is moved twice
- indices that are not known here, for example of an owner that came out of a
  variant and has no field of that index
- the alignment of plain accesses, on which the memory model is silent
- a number that lost its pointer, for example because it was copied byte by
  byte, may reach any live object
- data races, orderings, interrupts: there is one flow of control. Fences do
  nothing
- anything about caches and devices

## What it refuses

It stops with status 126. It never skips such an instruction:

- machine instructions, `interrupt_wait` and `interrupt_notify`
- device registers: a volatile access at an address that is in no object.
  An `io struct` in ordinary memory works
- `dma_*` and the protocol functions that use them
- `publish_*` records
- `io_read_span`, `io_readv` and the like
- every `extern fn` except `linux_write` to descriptors 1 and 2, and
  `linux_exit_asm`; external symbols
- a function that does not lower, though none is known
- more instructions than `--internal-ir-run-limit` (100,000,000)
- "internal: ...": the IR contradicts itself. This is a defect. One such check
  compares the type each place is given with the type its path leads to

Some instructions have no effect here and are passed over, because nothing that
is modelled depends on them: the fences, `Cpu_begin`, and `Consume`, because the move
before it already ends what depends on the authority.

## Comparison with the compiled programs

`make ir-interp-check` runs every `linux_user` program both ways and compares
output and exit status. 110 of 123 end the same way. Two break a borrow rule on purpose, which nothing
enforces until #2135: `elf64_validate` rewrites a header while a plan still
borrows it, and `index_base_order` replaces a base while it is being indexed.
The others are refused. `scripts/ir_interp_check.py` lists each with
its reason and also checks that what they printed before that
is right; `byte_slice` runs a loop too long for an
interpreter, and `ext2_host` is not tried because it needs system calls.

It costs about 3 minutes of CPU time, most of it in `fdt`, `uart_rx_ring`,
`pool_container` and `lz4`. `make fullcheck` runs it once a week.
`make linuxcheck`, and so every land, runs `ir_interp_check.py --quick`, which
costs about 8 seconds. It leaves out only the programs that the script names in
`EXPENSIVE` and those that never end in time. So a new program is compared from
its first land. One that needs more than 1,000,000 instructions fails there,
with a message that says what to do. After a change to the lowering or the
interpreter, run all of it by hand.

A difference is a defect of one side. Known differences:

| Program | Compiled | Here | Wrong side |
| --- | --- | --- | --- |
| `(a + b) as u32` with `u8` operands 200 and 100 | 300 | 44 | code generation: #1752 |

The comparison of the nine ends where the report is. When slice 2 was added,
an interpreter without borrow checks ran all of them to the end with the output
of the compiled program. They break the rules in three ways:

- an array is written or lent again by its name while a writable slice of it is
  still used (`user_abi`, `elf64_validate`, `foreach`, `record_loans`,
  `index_base_order`), or is
  given twice to one call (`runtime_bounds`)
- `pool_remove(&pool, guard, owner_new(&pool, ...))`, which E4 rejects
  (`intrusive_pool`, `pool_space_replay`)
- a function borrows a whole pool to return one page of it, while another page
  is lent (`page_pool`)

## Slices

1. Memory, life, initialization, the values of types; the comparison.
2. Borrows.
3. Authorities: guards, views, indices, handles, owners that get lost.
4. `make compiler-fuzz` runs its accepted programs here too, and generates
   programs with owners and borrows (docs/COMPILER_FUZZING.md).
