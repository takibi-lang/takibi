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
| held at a call that does not return | right only at a stop of the kernel, see below |
| held in a loop without an exit | see below |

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
  followed: a `Place`, a pool, the slot of a DMA record.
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
| `let Place::Empty = place_put(...)` where the place may be full | refuses | no row | not followed: the content of a place |
| a linear `let` without a value, an assignment to a `sink` parameter, a missing `return` | refuses | no row | a rule of form, which stays in the type checker |
| code after a call that does not return | checks it | does not: it is never reached | decided, see below |

In the maintained tree (both kernels, their production images, the riscv32
kernels, the EL0 programs and `linux_user`) the list has rows only for
"held at a call that does not return" and "held in a loop without an exit". A planted #1746 is listed in both kernels, and a
planted #1779 with the handle of a process in the QEMU kernel.

## Decided for the switch

The maintainer decided these four on 2026-12-24 (GitHub issue #2136). The
compiler still behaves as the second column says, and the list still has its
rows: they hold when this analysis refuses programs.

| Program | The compiler today | This list | Decided | In the maintained tree |
| --- | --- | --- | --- | --- |
| an owner is held at a call that does not return | accepted when it comes from an outer block; refused when it was declared in the same block, or is a parameter and the function ends there | a row | accepted only at a declared stop of the kernel | every one calls `kernel_invariant_stop` or `kernel_invariant_stop_with_frame` |
| an owner is held in a loop without an exit | the same | a row | refused | the framebuffer in the mains of two riscv32 test kernels (`soc_i9_fb.tkb`, `soc_i9_slides.tkb`), when there is no console |
| an owner from outside of a loop is consumed and the loop is left, or a `break` is taken while one is held | refused, as `SPEC.md` says | no row | accepted when it is right on every path | cannot be there |
| code after a call that does not return, or after a loop without an exit | checked | no row, it is never reached | not judged | returns, and values made only for them, after a stop or after such a loop |

## The content of a place

`let Place::Empty = place_put(g, p, v)` says that `p` was empty. The compiler
proves it with a fact for the guard `g` and the place `p`. The IR has the put,
but neither the claim nor the fact, so this list accepts every such put. A
proposal for both:

- **The claim** is an instruction: `expect_case %r Place::Empty`, for the
  result of the exchange. It takes the value. The list then reports a put into
  a place that may be full, and the reference interpreter can check the claim
  at run time.
- **The fact** needs no instruction. An `Exchange` that stores `Place::Empty`
  makes the place empty while its guard is held, and one that stores
  `Place::Full` ends that. The state of a place is one more part, named by the
  local that holds the guard and by the path of the place.
- **It ends** when the guard is given away, stored over or lent to another
  call, which could fill the place. Paths join as they do for owners, so a
  fact holds only if it holds on every path, and a loop needs no special rule.
- **Two places are the same** when they have the same global root, the same
  fields, and indices that are the same IR value or loads of a local that is
  not written between them. A place behind an accessor call is the hard case:
  two calls give two values. The compiler accepts them when the function and
  its unwritten arguments are the same, so the IR has to say that about a call.

A handle and its witness have the same shape, and the list follows them this
way: a fact about a value that lasts while a local is held, and that some calls
end.

`test/test_takibi.ml`, group `ir-ownership`, has a program for each form, with
a correct one beside it. `Type_inf.fault_ownership` lets the programs that the
compiler refuses reach the common IR; only the tests set it.
