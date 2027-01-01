# The list of borrows that break a rule

`lib/ir_borrow.ml` reads a program's common IR ([COMMON_IR.md](COMMON_IR.md))
and lists the places that break the rules for borrows of
[MEMORY_MODEL.md](MEMORY_MODEL.md), B1 to B9, E4 and F5, on every path. It changes no
generated code. Some rows are errors, see "What is refused"; the others are
what is left of GitHub issue #2135: the list says what must change before the
compiler can reject these places too.

## Running it

```sh
main.exe FILES ... --internal-ir-borrows list.tsv -o out.o
```

Each row is one conflict:

| Column | Meaning |
| --- | --- |
| rule | the rule that is broken |
| form | the shape of the conflict, below |
| overlap | `certain`: the two places are the same or overlap. `unproven`: they may overlap, and none of the four forms of B5 shows that they do not. Or the access goes through a variable that was given one of several borrows, and may go through this borrow itself |
| through | `pool`: a record or element of a pool or region. `guard`: `guarded_ref`. `authority`: what another owner, guard or token gives. `token`: an `owned_by` element. `-`: an ordinary place |
| at, access | the access that conflicts. `end`: the lent place ends here. `store`, `return`: the borrow leaves here |
| made, loan | the borrow it conflicts with, and its kind |
| function, places | the accessed place and the lent one. `~` means some part of it |
| later | when an owner, a record or a witness ends: the name that is used later, where that use is, and what ends |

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
| write through a shared borrow | B8. Not a write to what a guard gives: the guard makes it exclusive, whatever reference the struct was reached through |
| outlives its place | a borrow is returned, stored, or kept by a callee, and what it refers to ends first: a local of this function (F5), or what a `borrow` parameter or an authority lent (B3). Or an authority is consumed while something it gave is still used (B3) |
| signature does not name it | the result refers to a `borrow` parameter or an authority that the signature does not name (B3). The caller cannot know how long it may use the result. The same for a guard, also one that came in as a parameter |
| guard outlives its authority | a guard or a span is not consumed yet when what it depends on ends (B3): the authority is consumed, also by the call that takes the guard, it is overwritten, its scope ends, or it never had a name |
| callee ends the record | a call can end records (`record_mutates_KIND`, in the callee, below it, or behind a function pointer) while a pointer into such a record is still used (B9) |
| callee changes the witness | the same for `changes_witness_KIND` and a value that a witness of that kind gave (B9) |

## What is refused

`Ir_borrow.refused` says which rows are errors of every compile (GitHub issues
#2136, #2510, #1748, #2413). The maintained tree has none of them.

- **One call is lent a value and the value is consumed for it**, `two(t, t)`
  with `two(keep: borrow Tok[a], last: sink Tok[b])`, or
  `poke(guarded_ref(g, state.batch)[4..<8], give(g))`. The row has the access
  `move`, and the borrow is an operand of the same call.
- **An owner ends and a value made from it is used again** (#1748): the owner is
  consumed or gets another value, or its scope ends, and a slice, a pointer or a
  number made from it is used on some path after that, also in the next turn of a
  loop. These are the rows with something in the column `later`; the error is at
  that use. A row counts here also when its overlap is `unproven`. An owner or
  witness that a call returns while it is lent the guard of a lock counts as made
  from that guard, unless its type is declared `outlives_guard` (#2140). A
  parameter that holds such a type, in a function that can end a guard it
  receives, counts as made from that guard too (#2596).
- **A call can end the record, or change the witness, that a value was made from**,
  and the value is used again: the forms "callee ends the record" and "callee
  changes the witness". The error is at the call.
- **An authority ends before a guard that depends on it**: the form "guard
  outlives its authority".
- **A place is used while a reference or slice to it is still in use**, and the
  overlap is `certain` or `unproven` (#2510, #2135). For an `unproven` one the
  message also says which places are apart and what to write instead. After `let a: &mut Rec = &x; let b: &mut Rec = &x;` a
  use of `a` is an error, which names the line of `b` and the line of `a`. The
  forms are "call conflict", "local reborrow", "subslice overlap", "place used
  by name" and "callee uses the place". The result of a function that returns
  `&guarded_ref(g, r.f)` is a borrow of the caller's `r.f` (#2509), and also of
  the place `guarded(g, S.f)`, the field `f` of whichever `S` the guard is used
  on: two references may be of one record. So a second such result, `q.f`
  through another `q`, and a callee that accesses the field of a record are
  conflicts while the result is used; another field is apart, and so is the
  field of another struct. A call records that its function accesses
  `guarded(g, S.f)` of a guard that it was lent (#2135). For one borrow the
  first conflict is reported.
- **A borrow outlives its place** (#2085, #2143, #2245, #2277, #2413): it is
  returned, or stored outside the function, or kept by a callee, and what it
  refers to is a local or something that a `borrow` parameter or an authority
  lent. Or the scope of a local ends and a borrow of it is used after that. This
  holds for raw pointers too, and when it is so on one path only. An authority
  that ends is covered by the rules above.
- **A `loan_transfer` function returns something else** than what its source
  authority gave, on some path: the form "loan_transfer returns another place"
  (#2245).

These are only listed:

- a conflict that is `unproven` only because the access goes through a variable
  that was given one of several borrows, and may go through this borrow itself:
  `let mut r = &x; if (c) { r = &y; } r.v = 1;` is right. When the borrows in
  it conflict with each other, the error is where the later one was made
- a conflict with a raw pointer, `&x` as a `*T`, or with a call result that
  holds only raw pointers. `linux_user/index_base_order` writes a slice through
  such a pointer on purpose
- the other rows of "view plus owner", and of "outlives its place" for an
  authority that is consumed while nothing uses its borrow later, and "write
  through a shared borrow" and "signature does not name it". The type checker
  rejects many of these programs by its own rules for where a value from an
  owner may go

`certain` speaks of the places, not of the path. When a variable has a borrow of
`x` on only one of two paths, a use of `x` after the paths join is an error if
the variable is used again.

## Sites moved into `unsafe`

Two maintained programs do on purpose what the rules refuse, through a raw
pointer in `unsafe`, which the compiler does not check (GitHub issue #2135):

- `kernel/tests/riscv32_bare/range_words_test.tkb`, `range_slide`: copies
  between two parts of one buffer that may overlap, which is what it tests
- `linux_user/wire_endian/wire_endian.tkb`, `test_wire_endian`: writes a
  field through a pointer into a byte array that is then read by name

## What it follows

- A borrow is live until its last use (B3). A borrow made from it counts.
- A call is seen through a summary of its callee: the globals and the insides
  of authorities it uses, and the places its result refers to. The signature
  decides which argument a result is tied to. Functions that call each other
  are summarized until no summary changes (#2958).
- A raw pointer made from a place, `&x` as a `*T` or an array used as a
  pointer, is a borrow of that place (#2414): shared when the place is a cell
  or was reached through a shared borrow, exclusive otherwise. `&buf[0]` lends
  one element, so a pointer for more of the array is made from the range,
  `buf[0..<n] as *u8`. `lib/ir_raw.ml` decides it for the list and the
  interpreter.
- `*T @ owner` is a loan of what the owner gives, although it is a raw pointer.
  It may alias anything, so it conflicts with no access. It conflicts only with
  the end of its owner or of its record.
- Records of two authorities are apart only when both have a constant index and
  the indices differ. The record of a pool pin ends with the pin alone.
- A local ends with its scope, and an authority also when another value replaces
  it. An authority without a name ends with its statement.
- A guard is a linear value that a signature ties to an authority,
  `-> Guard[id] @ id`. It holds no pointer and is followed by itself, through
  moves and into structs and variants. It must be consumed, so it counts as used
  until then, also on a path that forgets it.
- A slice or pointer that the caller stored in a struct is followed into a
  callee that is lent the struct, or gets it by value (#2296). Which field held
  it is not known when several do, so the row is then `unproven`.
- A callee keeps a parameter when it stores it in a global, behind a pointer,
  or in a callee that keeps it. An extern keeps a `&T` or `&mut T` parameter
  that is not `borrow`.
- A rule is too strict in one known case. A global that is given the address
  of a local and another address before the function returns is refused by F5,
  although nothing refers to the local any more. With `let mut kept: *u32;` and
  `let mut other: u32;` global:
  `let mut x: u32 = 7; kept = &x; kept = &other;`. The store is judged where it
  is made, and a later store to the same global does not end it.
- Places are compared by the four forms of B5 only. An index or a bound is
  known when it is a constant, when its type has one value, or when it is a
  local that is stored once or a field of one. An index into a constant range
  is taken to be anywhere in that range.
- A slice in a local is compared with itself: `t[0..<k]` and `t[k..<t.len]` are
  apart also when nothing is known of the place that `t` refers to, as after
  `let t = s[a..<b];`. Both parts must be made while `t` has the same value, and
  its address must not be lent for writing.
- A name counts as the same number only as long as it keeps its value. When a
  local gets another one, or an instruction runs again in the next turn of a
  loop, the borrows spelled with the old value are compared as if their index
  were not known. So `rest = rest[k..<rest.len]` in a loop is accepted when the
  part before it is not used any more, and a part that is kept for the next turn
  is refused beside it.

## What a missing row does not mean

- An indirect or external callee has no summary. What it does with a global is
  not seen.
- Some raw pointers are aliases without a loan: one that is a parameter, one
  made from a place behind another raw pointer, and one to plain data that has
  its own lock or atomic word beside it, as a pool. For the last, the rule is
  an open question of #2135.
- An address kept as a number is a value from the owner, through arithmetic,
  too: a use after the owner ended is listed. It conflicts with nothing else.
  A comparison of it is no address.
- A result that holds no pointer, but that the signature ties to an argument, as
  `-> CpuHere borrows(span -> span)` does, is followed in the same way. A scalar
  field read from it is a copy and is not followed.
- The list compares the places that pointers name, not how far they reach:
  `p[3]` with `p` made from `&buf[0]` has no row. The interpreter reports it.
- A reference stored outside of the function's locals counts as live to the
  end of the function. When a callee stores it, it is listed if it must not be
  stored there, but it does not count as live.
- A function pointer is taken to keep nothing, and an extern is taken not to
  keep a slice or a `*T`.
- A pointer that was loaded from memory is not tied to the place it was loaded
  from. A slice is, when a parameter lent that place.
- A guard that is stored in a global, behind a pointer or in a slot is not
  followed any more.
- An authority that nothing uses any more may end, although a pointer from it is
  still in scope. Whether a linear authority is lost is a matter of ownership,
  and is not listed here.
- Two parameters are taken not to overlap. The caller is checked for that.
- A summary with more than 24 parts of one global becomes the whole global, and
  with it all that its pointers lead to. Such a row is `unproven` and refused as
  the others are, although the callee may use another part. No row of the
  maintained tree comes from this.
- Other cores and handlers are not looked at. A place without a conflict here
  can still have a data race.

`test/test_takibi.ml`, group `ir-borrow`, has a program that breaks each rule
and must be listed, and a correct one that must not be. A program that the
ownership pass already refuses is listed with that pass turned off. A count of zero means
something only for forms that are planted there.
