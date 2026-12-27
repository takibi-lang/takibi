# The list of what may not run while a guard is held

`lib/ir_guards.ml` reads a program's common IR ([COMMON_IR.md](COMMON_IR.md))
and lists the calls that may not run where they are, because of a guard that is
held there (GitHub issue #2136). Each row is an error of the compiler
(`lib/ir_check.ml`), in every compile. The list has the rows for a program that
is refused, too. It changes no generated code. `SPEC.md` has the rules as a
program sees them.

## Running it

```sh
main.exe FILES ... --internal-ir-guards list.tsv -o out.o
```

`--facts DIR` writes `DIR/heldguards.tsv` from the same analysis: every call
with the lock guards that are held there.

| Column | Meaning |
| --- | --- |
| form | below |
| at | the call |
| guard | what is held: a local, `result of 'f'`, or `-` |
| callee | what is called, or `-` |
| function | |

| Form | Meaning |
| --- | --- |
| lock order | the call may acquire a lock of a lower rank than one that is held |
| single-instance lock taken again | it may acquire a lock class with one instance, and that one is held |
| unknown call under a lock | it is, or may reach, a call through a function pointer, so what it acquires cannot be seen |
| interrupts restored under a mask guard | it may unmask interrupts, and a guard that will restore the mask is held |
| needs interrupts open | it reaches a function marked `requires_irq_unmasked`, and a mask guard or a lock is held |
| interrupt function called unmasked | an `interrupt` function is called where the mask is not surely set |
| mask guard given back before a newer one | the call is given a mask guard while one is held that may have been taken later |
| plain saved mask given back under a mask guard | the call gives back a saved mask that no guard holds, while a mask guard is held that may have been taken after the save (`lib/ir_saved_mask.ml`, #2472) |
| several mask guards in one value | a local, a tuple, a parameter list, a result or the arguments of a call can hold more than one |
| mask guard in a place | a mask guard is stored by `place_put` |
| may block under PreemptOff | the call may block, or it cannot be seen that it does not, and a PreemptOff token is held |
| witness changed while held | the call reaches a function marked `changes_witness_K`, and a value of type `K` is held |

## What it follows

- Which types are guards comes from the type checker (`Expr_types.lock_guards`
  and `irq_guards`): what a function marked `lock_guard_*` or
  `irq_masking_guard` returns. A guard inside of a struct, a tuple or a variant
  is found by the type of the holder.
- A guard is in a part of a local or in a value. An operand that waits for its
  operation is a value, so `f(take(), g())` holds the guard while `g` runs.
- A field of a guard that is passed on still stands for the guard until the
  call that takes it.
- States are joined where paths meet and computed until they are stable. A
  guard is held after a join if it is held on one path, and surely held if it is
  on all. Loops have no rule of their own.
- A `match` narrows its subject to the case of the arm, and a payload that is
  taken out of a case is surely there.
- A guard that the call itself is given counts for the lock rules, because the
  callee holds it. For the rules about interrupts it is handed over and does
  not count.
- What a call may reach is closed over the calls of the program. A scoped
  callback stands for the functions that its callers give.
- Code that no path reaches is not judged.

A rule names the lock class of a guard, which is in its type. No rule asks which
instance of the class it is. That stays with the type checker, which compares
the index of the guard with the lock of a `guarded_by` field; the common IR
carries the index only as part of the type.

## What the type checker still has

- What the annotations may stand on, and which types are guards.
- Where a value that is derived from an owner may go (`check_affine_func`). A
  change of a witness while such a value is used again is in
  [BORROW_LIST.md](BORROW_LIST.md).

The rule for interrupts that are masked without a guard, and for a function
that returns a guard without saying so (#809, #2227), is on the common IR in
lib/ir_bare_mask.ml. The checker says which calls need interrupts unmasked,
from its effect closure.

## What the move changed

Verdicts over the programs of the unit tests, against the older pass:

| Program | Before | Now | Why |
| --- | --- | --- | --- |
| a call breaks a rule only in a later turn of a loop, with the guard of the turn before | accepted by these rules, refused because the guard is lost | refused by both | it was a hole |
| a guard is given back in a loop, and the loop is left | refused | accepted | it is correct |
| a guard is held at a `break` or `continue` and given back after it | refused | accepted | it is correct |
| `low(put(g))`: an argument gives the guard back before the call runs | refused | accepted | it is correct |
| a call that no path reaches | judged | not judged | as for owners |

The maintained tree has no row: both kernels with their production images and
fixtures, the riscv32 kernels and `linux_user`. Every row of `heldguards.tsv`
that names a call stayed the same, but for the type of a guard inside of a
struct: it is the guard now and not the struct.
