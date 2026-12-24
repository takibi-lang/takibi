# The list of owners that are used twice or lost

`lib/ir_ownership.ml` reads a program's common IR ([COMMON_IR.md](COMMON_IR.md))
and lists where a linear, affine or `must_use` value is used after it was given
away, or is lost, on any path. It rejects nothing and changes no generated
code. It is step 1 of GitHub issue #2136: the ownership rules of the compiler
move here after every difference between the two is explained.

What an instruction does to a place or a value is in `lib/ir_events.ml`, for
every analysis on the common IR. It has no wildcard case, so a new instruction
does not compile until it is answered there.

## Running it

```sh
main.exe FILES ... --internal-ir-ownership list.tsv -o out.o
```

| Column | Meaning |
| --- | --- |
| form | below |
| paths | `all`: on every path to this point. `some`: on at least one |
| at | where it is used or lost |
| value | the local, and the field of it. `match` is the subject of a `match` |
| moved | where it was given away before, or `-` |
| function | |

| Form | Meaning |
| --- | --- |
| used after move | read, lent or given away when it may be gone |
| handle used after its object may be gone | a handle is read after a call that may destroy what it names; `moved` is that call |
| borrowed value moved | a `borrow` parameter is given away |
| lost: overwritten | another value is stored over it |
| lost: scope ends, lost: return | its storage ends while it is still there |
| lost: result not used | a call's result that nothing takes |
| held at a call that does not return | and that is not declared `kernel_stop` |
| held in a loop without an exit | see below |
| put into a place that may be full | `let Place::Empty = place_put(...)` that is not proved, see below |

Only linear and `must_use` values can be lost. An affine value may be dropped.

## What it follows

- A local, and each field of it that stores an owner, is a part of its own. A
  holder is discharged when all its stored linear fields are taken.
- An ordinary field of a holder is not to be used while one of its owners is
  out.
- An access under a guard or a token uses that guard or token.
- States are joined where paths meet and computed until they are stable. The
  condition and the body of a loop have no rule of their own.
- A `match` narrows its subject to the case of the arm. A `_` arm stands for
  all the cases that are not named.
- A call through a pointer takes what the pointer's type says.
- A `sink` parameter may be dropped only in the file that declares its type.

- A call that reaches a function marked `invalidates_T`, or a call through a
  pointer, ends every handle of type `T`, also one that an earlier operand of
  the same call has read. It does not end one whose witness is held. The
  witness is the authority that `handle_of_witness` was given, not the local it
  was in: when it is given away or replaced, the handle has none.

## What a missing row does not mean

- An owner in a global, behind a pointer or in an array element is not
  followed: a pool, the slot of a DMA record. Of a `Place` only whether it is
  empty is known, see below.
- Bodies that the compiler generates for regions and protocols are left out.
- A slice or a pointer that outlives its owner is a matter of borrows
  ([BORROW_LIST.md](BORROW_LIST.md)).
- A handle in a struct, a tuple, an array or a global is not followed. One that
  is read from there counts as fresh, as `SPEC.md` says.

## Where it differs from the compiler

Compared over the programs of the unit tests: the ownership pass of
`lib/type_inf.ml` (`check_affine_func`) on one side, this list on the other.
The pass also has the rules for locks, interrupts and derived values; only its
rules for ownership and for handles are compared.

| Program | The compiler | This list | Class |
| --- | --- | --- | --- |
| a loop assigns over a value it made in the turn before (#1746) | accepts | lost: overwritten, lost: return | hole in the compiler |
| a loop takes or fills a stored field in each turn (#2332) | accepts | used after move; lost: overwritten | hole in the compiler |
| `_` hides a payload that must be consumed (#2088) | accepts | lost: scope ends | hole in the compiler |
| the local of a handle's witness gets another witness (#1779) | accepts | handle used after its object may be gone | hole in the compiler |
| a fresh holder is stored, then its fields are filled again (#2315) | accepts | lost: overwritten | hole in the compiler |
| a fresh holder is stored and used whole (#2315) | refuses | no row | the compiler refuses a correct program |
| the body of a loop makes what the condition consumes (#2268) | refuses | no row | the compiler refuses a correct program |
| one call borrows a value and consumes it | refuses | no row; the borrow list has it | belongs to borrows |
| a linear `let` without a value, an assignment to a `sink` parameter, a missing `return` | refuses | no row | a rule of form, which stays in the type checker |
| code after a call that does not return | checks it | does not: it is never reached | decided, see below |

In the maintained tree (both kernels, their production images, the riscv32
kernels, the EL0 programs and `linux_user`) the list has no row. A planted #1746 is listed in both kernels, and a
planted #1779 with the handle of a process in the QEMU kernel.

## Decided for the switch

The maintainer decided these four on 2026-12-24 (GitHub issue #2136). The
compiler still behaves as the second column says; they hold when this
analysis refuses programs. A stop of the kernel is a function declared
`!{noreturn, kernel_stop}` (`SPEC.md`).

| Program | The compiler today | This list | Decided | In the maintained tree |
| --- | --- | --- | --- | --- |
| an owner is held at a call that does not return | accepted when it comes from an outer block; refused when it was declared in the same block, or is a parameter and the function ends there | a row, except at a declared stop | accepted only at a declared stop of the kernel | every one calls `kernel_invariant_stop` or `kernel_invariant_stop_with_frame`, which are declared |
| an owner is held in a loop without an exit | the same | a row | refused | none: the mains of two riscv32 test kernels attach the framebuffer only when there is a console |
| an owner from outside of a loop is consumed and the loop is left, or a `break` is taken while one is held | refused, as `SPEC.md` says | no row | accepted when it is right on every path | cannot be there |
| code after a call that does not return, or after a loop without an exit | checked | no row, it is never reached | not judged | returns, and values made only for them, after a stop or after such a loop |

## The content of a place

`let Place::Empty = place_put(g, p, v)` says that `p` was empty. The IR has
the claim as an instruction, `expect_case %r Place::Empty`, for the result of
the exchange. The list reports a claim that some path does not prove, and
`moved` is where the proof ended. The reference interpreter checks the claim
when it runs. `lib/ir_places.ml` has the proof:

- **The fact** is about the local that holds the guard and the name of the
  place. An exchange that stores `Place::Empty` makes it.
- **The name of a place** is made of what selects it: a global, fields,
  constants, reads of locals and immutable globals, and calls of an accessor.
  An accessor is a function whose result type names a parameter's index
  (`-> &mut Rec @ p`). That it returns the same record for the same `p` is
  trusted. A place reached through a mutable global, or through a function
  whose signature does not say which record it returns, has no name and so no
  fact.
- **It ends** when a local that the name reads is written, when the guard is
  given away, stored over or lent to another call, and when a put fills a place
  that may be the same one: the same field, unless the two are in different
  globals or at different constant indices of one array.
- It holds only if it holds on every path, so a loop needs no rule of its own.
- It is asked for after the operands of the put have run, at the exchange.

Compared with the compiler, which has its own proof:

| Program | The compiler | This list | Class |
| --- | --- | --- | --- |
| a loop's bound, collection or condition takes the value, its body puts one (#2334) | accepts | put into a place that may be full | hole in the compiler |
| a global pointer, or what an accessor without a parameter reads, changes between (#2311) | accepts | the same | hole in the compiler |
| the guard is moved away and assigned again (#2310) | accepts | the same | hole in the compiler |
| the value of the put fills the place (#2306) | accepts | the same | hole in the compiler |
| another name of the place is filled between (#2249) | accepts | the same | hole in the compiler |
| the value of the put empties the place (#2306) | refuses | no row | the compiler refuses a correct program |
| the place is behind a local pointer or an index that is not written between | refuses | no row | the compiler refuses a correct program |

A place that is an element of an array (`place_put(a[i], v)`) is an operation
of the region library and has no fact.

`test/test_takibi.ml`, groups `ir-ownership` and `ir-places`, has a program for each form, with
a correct one beside it. `Type_inf.fault_ownership` lets the programs that the
compiler refuses reach the common IR; only the tests set it.
