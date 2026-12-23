# The list of borrows that break a rule

`lib/ir_borrow.ml` reads a program's common IR ([COMMON_IR.md](COMMON_IR.md))
and lists the places that break the rules for borrows of
[MEMORY_MODEL.md](MEMORY_MODEL.md), B1 to B9 and E4, on every path. It rejects
nothing and changes no generated code. It is step 1 of GitHub issue #2135: the
list says what must change before the compiler can reject these places.

## Running it

```sh
main.exe FILES ... --internal-ir-borrows list.tsv -o out.o
```

Each row is one conflict:

| Column | Meaning |
| --- | --- |
| rule | the rule that is broken |
| form | the shape of the conflict, below |
| overlap | `certain`: the two places are the same or overlap. `unproven`: they may overlap, and none of the four forms of B5 shows that they do not |
| through | `pool`: a record or element of a pool or region. `guard`: `guarded_ref`. `authority`: what another owner, guard or token gives. `token`: an `owned_by` element. `-`: an ordinary place |
| at, access | the access that conflicts |
| made, loan | the borrow it conflicts with, and its kind |
| function, places | the accessed place and the lent one. `~` means some part of it |

One borrow often gives several rows. Count distinct pairs of `function` and
`made`, not rows.

| Form | Meaning |
| --- | --- |
| call conflict | two arguments of one call |
| local reborrow | a borrow used after another one was made from the same place |
| subslice overlap | the same between two slices |
| place used by name | the place itself is used while it is lent |
| callee uses the place | a call reads or writes the place while it is lent |
| view plus owner | an owner is given to a call while a writable view of what it gives is live. The callee is not seen to use the place |
| write through a shared borrow | B8 |

## What it follows

- A borrow is live until its last use (B3). A borrow made from it counts.
- A call is seen through a summary of its callee: the globals and the insides
  of authorities it uses, and the places its result refers to. The signature
  decides which argument a result is tied to.
- Places are compared by the four forms of B5 only. An index or a bound is
  known when it is a constant, when its type has one value, or when it is a
  local that is stored once or a field of one. An index into a constant range
  is taken to be anywhere in that range.

## What a missing row does not mean

- An indirect or external callee has no summary. What it does with a global is
  not seen.
- A raw pointer is an alias without a loan. A write through one is seen only
  while its origin is known.
- A reference stored outside of the function's locals counts as live to the
  end of the function.
- Two uses of one name in different turns of a loop count as the same index,
  so a split at `k` in one turn and at another `k` in the next is not seen.
- Two parameters are taken not to overlap. The caller is checked for that.
- A summary with more than 24 parts of one global becomes the whole global.
- Other cores and handlers are not looked at. A place without a conflict here
  can still have a data race.

`test/test_takibi.ml`, group `ir-borrow`, has a program that breaks each rule
and must be listed, and a correct one that must not be. A count of zero means
something only for forms that are planted there.
