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
| borrowed value moved | a `borrow` parameter is given away |
| lost: overwritten | another value is stored over it |
| lost: scope ends, lost: return | its storage ends while it is still there |
| lost: result not used | a call's result that nothing takes |
| held at a call that does not return | undecided, see below |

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

## What a missing row does not mean

- An owner in a global, behind a pointer or in an array element is not
  followed: a `Place`, a pool, the slot of a DMA record.
- Bodies that the compiler generates for regions and protocols are left out.
- A slice or a pointer that outlives its owner is a matter of borrows
  ([BORROW_LIST.md](BORROW_LIST.md)).
- Handles and their witnesses are not followed yet.

## Where it differs from the compiler

Compared over the programs of the unit tests: the ownership pass of
`lib/type_inf.ml` (`check_affine_func`) on one side, this list on the other.
The pass also has the rules for locks, interrupts, handles and derived values;
only its ownership rules are compared.

| Program | The compiler | This list | Class |
| --- | --- | --- | --- |
| a loop assigns over a value it made in the turn before (#1746) | accepts | lost: overwritten, lost: return | hole in the compiler |
| a loop takes or fills a stored field in each turn (#2332) | accepts | used after move; lost: overwritten | hole in the compiler |
| `_` hides a payload that must be consumed (#2088) | accepts | lost: scope ends | hole in the compiler |
| a fresh holder is stored, then its fields are filled again (#2315) | accepts | lost: overwritten | hole in the compiler |
| a fresh holder is stored and used whole (#2315) | refuses | no row | the compiler refuses a correct program |
| the body of a loop makes what the condition consumes (#2268) | refuses | no row | the compiler refuses a correct program |
| one call borrows a value and consumes it | refuses | no row; the borrow list has it | belongs to borrows |
| `let Place::Empty = place_put(...)` where the place may be full | refuses | no row | not followed: the content of a place |
| a linear `let` without a value, an assignment to a `sink` parameter, a missing `return` | refuses | no row | a rule of form, which stays in the type checker |
| code after a call that does not return | checks it | does not: it is never reached | undecided |

## Undecided

| Program | The compiler today | This list |
| --- | --- | --- |
| an owner from outside of a loop is consumed and the loop is left | refused, as `SPEC.md` says | no row |
| an owner is held at a call that does not return, or in a loop without an exit | refused when it was declared in the same block, or is a parameter and the function ends there. Accepted when it comes from an outer block | a row for the call, none for the loop |

`test/test_takibi.ml`, group `ir-ownership`, has a program for each form, with
a correct one beside it. `Type_inf.fault_ownership` lets the programs that the
compiler refuses reach the common IR; only the tests set it.
