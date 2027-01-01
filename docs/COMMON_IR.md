# The common IR

The common IR is one explicit form of a type-checked function. It writes down
what the surface syntax leaves implicit: which place is accessed, in which
order, with which kind of access, and what the checker proved there. The
analyses of #2135 to #2140 and the reference interpreter (#2134) read it.

It is for analysis only: nothing is generated from it. Every compile builds it
after type inference, because rules of the language are decided on it
(`lib/ir_check.ml`). `docs/MEMORY_MODEL.md` defines the terms used here (place,
access, borrow, E1 to E4); this document says how the IR expresses them.

Code: `lib/ir.ml` (types and printer), `lib/ir_lower.ml` (lowering),
`lib/ir_interrupts.ml` (where interrupts are masked),
`lib/region_spec.ml` (what each region and pool operation does),
`lib/ir_events.ml` (what each instruction does to places and values),
`lib/ir_places.ml` (which places are known to be empty),
`lib/ir_guards.ml` (what runs while a guard is held, [GUARD_LIST.md](GUARD_LIST.md)),
`lib/ir_saved_mask.ml` (which calls give back an interrupt mask that was saved in a plain integer),
`lib/ir_bare_mask.ml` (interrupts that may be masked with no guard),
`lib/ir_init.ml` (which pool slots are initialized, [INIT_LIST.md](INIT_LIST.md)),
`lib/ir_per_cpu.ml` (no borrow of a plain per-CPU field),
`lib/ir_raw_read.ml` (a read through a `*T` outside `unsafe`),
`lib/ir_mint.ml` (which types are authorities, and a literal of one outside `unsafe`),
`lib/expr_types.ml` (what the checker records for it).

## 1. Shape

A program is a list of functions. A function has locals, unsafe scopes and
basic blocks. A block is a list of instructions and one terminator.

```ocaml
type place = { root : root; path : projection list; place_ty : Ast.type_expr }
and root =
  | Local of int            (* a binding, a parameter or a compiler slot *)
  | Global of string
  | Pointee of operand      (* the target of a loaded pointer, reference or slice *)
and projection =
  | Field of { owner : string; field : string }
  | Index of { index : operand; bounds : evidence }
  | Case of { variant : string; case : string }   (* a variant's payload *)
  | View_as of Ast.type_expr                      (* the same bytes, another type *)
  | Under of authority                            (* section 4 *)

type instr = {
  id : int;                 (* unique in the function; %id names the result *)
  loc : Ast.loc;
  scope : int option;       (* the innermost unsafe scope *)
  ty : Ast.type_expr option;(* the result's type, when there is a result *)
  op : op;
}
```

**An index on a raw pointer** comes directly after `Pointee` and counts whole
targets: with `p: *[u8; 4]`, `(*p)[2]` is the third array of four. Everywhere
else an index selects an element of an array or a slice.

**A byte view** is `View_as` with a slice of `u8` as its type. It means all bytes
of the place. The minimum length in the type is what the checker could prove;
only the target knows the size.

**Wire order.** A constant or value of type `u16be` or `u32be` is the number it
means. Memory holds its bytes most significant first, so a conversion to or
from the host's type does not change the number.

**Two kinds of name.** A *local* is storage: it has an address, can be
borrowed and can be written many times. A *value* `%n` is the result of
instruction `n`. It is computed once, has no address and never changes. An
operand is a value or a constant.

**A place holds no hidden access.** Reading `h.p[i]`, where `p` is a slice
field, is a load of `h.p` and then a load of `(*%1)[%2]`. A dereference always
goes through a value that an earlier instruction loaded, so the order of every
access is the order of the instructions.

**Aliases.** Two places with the same root are compared by their paths, by B5.
Places under different `Pointee` roots may overlap. The IR does not claim that
they do not; the borrow analysis (#2135) decides from the `Borrow` instruction
each pointer came from.

**Branches and joins.** Terminators are `Goto`, `Branch`, `Switch`, `Return`
and `Unreachable`. There are no phi nodes: a value that joins two paths, as in
`&&`, goes through a compiler slot, which is a local like any other. So one
state per local and per value is enough for every analysis.

**Dead code.** Statements after a `return` are lowered into a block that has
no predecessor. They are not skipped, because skipping would hide a construct
that has no lowering.

### Access, use and borrow

- access: `Plain`, `Volatile` or `Atomic of ordering`
- use of a loaded value: `Copy`, `Move` (a linear or affine type) or
  `Reborrow` with a kind and a phase (a `&mut T` or a writable slice; B4)
- borrow: `Shared`, `Exclusive` or `Raw`, with a phase
- phase: `Active` or `Reserved` (section 3)

**The destination decides the kind.** A writable slice or a `&mut T` given to
a destination that takes `[]const T` or `&T` is lent as `Shared`, with the
read-only type. The checker's expected type is the source of this.

**A base pointer is copied.** A pointer, reference or slice loaded only to
reach a place is a `Copy`. It lives for that access and is not a new borrow.

### Facts

A fact belongs to the instruction that has it:

- The type of a result is the checker's type at that point, narrowed. In
  `if (n < 4) { f(n); }` the load of `n` inside the branch has type
  `{0..<4 as usize}`; the load in the condition has type `usize`. A fact is
  never attached to a variable, so no rule is needed to end it early.
- An operation that can fail carries evidence: `Proved` (the checker recorded
  a proof), `Trusted` (no proof, inside `unsafe`), or `Checked` (neither, so
  it traps when it fails). A compile that rejects traps still has `Checked`
  operations: code generation proves a few ranges by itself, for example
  `s[a..<s.len]` after `a <= s.len`, and records nothing. Such a check cannot
  fail, and reading it as a check is always correct.

## 2. Decisions

**Types come from the checker, not from a second inference.** `type_inf.ml`
computed a type for every expression and then dropped it. `Expr_types` keeps
it: the actual type, the type the destination expected, the type of a place
before array decay, the struct a field was found in, and the type a match arm
binds. Recording is off unless the IR is wanted. The same holds for bounds
proofs, divisor proofs, resolved calls, instance names and `sizeof` values:
the lowering reads the checker's tables.

Not reused: `Local_bindings.id` is reused for locals as it is, but the
checker's flow states (`Takibi_core.Delta`, `Runtime_bounds`) are not copied
into the IR. They are results of analyses that the IR exists to replace.

**The AST after monomorphization is the input.** Generic code is lowered once
for each instance, like every pass after type checking. Lowering runs after
the unused-function check and before code generation.

**Identifiers.** A function is named by `Call_graph.definition_key`, which is
unique per instance. A local keeps its `Local_bindings` id; compiler slots
continue after the last one. Instructions and blocks are numbered in lowering
order, per function. So a change in one function does not renumber another,
and equal input gives equal text. Erased static names that the checker made
(`__static17`) come from a counter of the whole compilation, so the lowering
renames them per function. An id is not stable when its own function is
edited; the source position is what a person or a cache should use then.

**Positions.** Every instruction and terminator has the position of the
expression or statement it came from. A generic instance prints the source
file, not the instance's internal file name.

**No unknown instruction.** The IR has no constructor for "something else".
A construct without a lowering makes the result of the whole function an
error with its name and position:

```ocaml
val lower_func : context -> Ast.func -> (Ir.func, unsupported list) result
```

All unsupported constructs of a function are reported, at most one for each
statement. There is no partial function to use by mistake.

**Checked after lowering.** `Ir.problems` looks for an id used twice, a jump
to a missing block, a local without a declaration, a value that is used where
some path has not computed it, and a `storage_dead` that some path reaches
without the storage of its local live: before a `storage_live`, or a second
time. A problem makes the function an error.

**Running it.** `--internal-ir DIR` lowers the program and writes `DIR/ir.txt`
(section 8, then the functions that lower) and `DIR/ir-coverage.tsv`.
`--require-ir` with `--facts DIR` does the same without the text, for a build
that wants the table of what lowers. With or without them, a function or
global that does not lower is an error for each construct, and the compile
exits with status 1.

**Kept apart from external tools.** The IR has no notion of LLVM, Rust MIR or
an SMT encoding. An adapter for one of them reads this IR (#2141, #2182).

## 3. Evaluation order

**E1.** Operands are lowered left to right, and each result is a value or a
load at that point. For `a[i]` with an array `a`, the place is `a` and only
`i` is evaluated. With a slice or a pointer `s`, `s` is loaded first, then
`i` is evaluated.

**E2.** `p = e` lowers the parts of `p` (pointer loads and index values), then
`e`, then one `Store`. The bounds of an index in `p` are part of the store.

**E3.** The parser turns `p op= e` into `p = p op e`, so the parts of `p` are
lowered twice, and a call inside `p` appears twice.

**E4.** An exclusive borrow that is an argument is made with phase
`Reserved`. After the last argument, one `Activate %n` for each reserved
borrow comes directly before the `Call`:

```text
push(&v, v.len)

  %3 = borrow exclusive reserved v#0 : &mut Vec
  %4 = load copy plain v#0.len : usize
  5: activate %3
  6: call push(%3, %4)
```

Between the two, the borrow behaves as a shared one. The same holds for a
reborrow (`push(r, r.len)` with `r: &mut Vec`) and for a writable slice.
Only the borrow that is the argument is reserved. A borrow made while the
argument is computed, as in `f(a[g(&mut b)])`, belongs to the call of `g`.

**The generated code has the same order.** Code generation loads a slice or
pointer base before the index and the assigned value, as the IR does, so an
index or a value that replaces its own base does not change which storage is
accessed. `linux_user/index_base_order` runs each form.

## 4. Authorities

**An access names its authority.** `Under a` in a path is not a step. It says
that the place before it is reached with authority `a`, and so is everything
after it. A borrow of such a place is derived from `a`.

```text
%3 = borrow exclusive ((*%2).rows under guard g#0 of @lock)[%1 proved] : &mut Row
4: store plain (@slots[%5 proved] under cpu c#1, interrupts not known).value := %6
```

| Authority | Written as | What it carries |
| --- | --- | --- |
| `Guard` | `guarded_ref(g, p)`, `place_*(g, ...)` | the place of the guard; the global lock, or the place of the mutex or of the lock in the same struct (`guarded_by(field)`), also when the guard's type names it (`guards(S.field)`) |
| `Cpu` | `store[cpu]` | the place of the CPU value; whether interrupts are masked |
| `Stopped` | `stopped_read`, `stopped_store` | the place of the `MachineStopped` |
| `Slot_token` | an element of an `owned_by` global | the place of the token |

The holder is a place, not a value, because the place is what ends. Two paths
are compared without their `Under` parts.

**Through a call.** A `Call` says which arguments its result borrows from:
those that the `@` of the return type names (`authority`) and those the
checker's loan inference finds (`data`). The result of an extern or of a call
through a pointer is `unknown` when it can hold a borrow. An analysis must
take `unknown` as "any argument".

**Where an authority starts.** `Mint` makes one from nothing: a literal of a
linear or affine struct, a view literal, or a literal of the CPU authority.
Its operands are the parts, so an authority that is consumed to make another
one is visible there. The unsafe scope is on the instruction, as everywhere. A
load of a part of a place that `unsafe` names, `(unsafe { *p }).f`, is in that
scope.

**Where an authority ends.**

- `Load move` empties the place that held it.
- `Consume` comes directly before the `Call` that takes it, after every
  `Activate`. A borrow derived from it and passed to the same call is
  therefore still live at the `Consume`, which is the violation to report.
  `ends` is true for a `sink` parameter; otherwise the callee may pass the
  authority on. For the caller, borrows end in both cases.
- `Cpu_end` ends the CPU authority of a `preempt_off` block. It is on every
  way out: the end of the block, `return`, `break` and `continue`. The value
  of a `return` is computed before it. A copy of the CPU value ends with it.
- A CPU value or a borrowed authority that is a parameter lasts for the whole
  function.

**Masked interrupts.** Rule P4 asks this of each per-CPU access, so the access
carries the answer: masked `by guard` (a guard of an `irq_masking_guard`
function is live), `by instruction` (this function masked them), `by contract`
(the function is declared `!{interrupt}`, or, in the check of P4 only, every
caller is masked), or `not known`. It holds on every
path to the access. An `nmi` function is not stopped by a mask, so rule P5 asks
for the functions only, and not for this answer. "Not known" does not mean unmasked. `preempt_off` does not
mask, so it changes nothing here.

**What changes the mask.** Every `Call`, every machine instruction that reads
or writes the mask, and every `Consume` of a masking guard carries a note: how
interrupts stand before it, and what it does to them.

```text
%3 = call take() : G[0] [interrupts masked by guard, acquires]
7: consume %6 [interrupts masked by guard, releases, order not known]
0: machine csrw_sstatus(%2) [interrupts not known, writes]
```

| Note | Instruction |
| --- | --- |
| `masks`, `unmasks`, `saves` | `msr_daifset_irq`, `msr_daifclr_irq`, `mrs_daif`; `csrci_sstatus_sie`, `csrsi_sstatus_sie`; `saves` also `csrr_sie` and `csrr_sstatus`; `masks` also a call of a `masks_irq` function |
| `writes` | `csrw_sie`, `csrw_sstatus`: the value, an operand, decides |
| `restores` | a call of a `restores_saved_irq` function |
| `may unmask` | a call that can reach an unmask or a RISC-V write, or a call through a pointer |
| `acquires`, `releases` | a call that returns a masking guard; the `Consume` of one. `order not known`: it is not known to be the newest guard |

A `Call` without a note has "not known" before it and does not change the mask.
The note stands before the call and after its `Consume`s, so a guard that is
given to the callee no longer counts for that call. An `exception` or `nmi`
function starts as masked `by exception`: the hardware masks on entry, but no
rule makes its other callers do so. A check decides whether that is enough.

The answer falls back to "not known" after a call that may unmask, a call
through a pointer, a write to `sstatus` or `sie` on RISC-V, guards released
in another order than their acquires, and a guard stored in a field or a
variant. It trusts what the checker trusts: the
four effect words `irq_masking_guard`, `restores_saved_irq`, `masks_irq` and
`interrupt`, and that an extern function leaves the mask as it was. A store to
an interrupt controller's register is not seen, nor a guard that a call returns
inside a variant or a tuple. "By contract" is the weakest
answer: the checker accepts a call of an `interrupt` function from another
`interrupt` or `exception` function that has unmasked interrupts before it.

**Function effects.** A function carries its declared effects, so an analysis
can find the interrupt functions.

**Result.** `tied to (0, 2)` after the result type lists the parameters that
the signature itself says the result borrows from: by `@`, or by a `borrows`
clause. Nothing is written when the signature does not say, also when a call of
the function has `sources` that the checker inferred.

## 5. Regions and pools

A `Pool` instruction is one public operation of the region library. It has the
arguments and the `sources` of a `Call`, and its `sink` arguments are
`Consume`d in the same way. It also has:

- `spec`, a row of `lib/region_spec.ml`. Its `action` says what the operation
  does to storage and authorities, and `unproven` that the caller must show
  something the compiler cannot.
- `body`, the definition key of the function that implements it.

```text
%11 = pool allocate region_alloc(%10) by ... : RegionPoolAlloc__Rec[&pool]
%31 = pool element shared region_pin_record(%30) borrows authority 0 by ... : &mut Rec
```

| Action | Meaning |
| --- | --- |
| `claim`, `assume` | an authority over memory from a declared array, once; from an address the caller owns |
| `reshape` | other authorities over the same memory. A new element type starts uninitialized, except that `slots_from_bytes` writes the empty places |
| `give_up` | the authority ends and nobody receives the memory |
| `attach` | the memory is a device's registers from here on |
| `element` | a borrow of an element, derived from argument 0 |
| `take_place`, `put_place` | an element's authority out of an array of places and back |
| `zero` | every byte of a slot becomes zero |
| `lock`, `unlock` | the guard of a pool or table |
| `grow`, `shrink` | the pool takes a region; an unused chunk leaves it |
| `allocate` | a free slot to its owner, uninitialized (S3) |
| `store`, `take_out` | the owner gives the slot to the pool, where it stays live; and gets it back |
| `adopt` | an owned slot whose pool is checked at run time |
| `share`, `drop_share`, `retire` | a pin, a held view or an inspection starts and ends. The last `drop_share` may receive the slot |
| `free` | the slot ends |
| `query` | numbers or names only, and no access |

**`element` and `share` give the permission of S2, not that of the type.**
`region_pin_record` returns `&mut T`, but a pin gives shared permission only,
so the row says `shared`. The difference is what #2135 has to report.

**When it can fail.** The result's type has a case for it. The action happens
only in the case that carries the authority.

**The bodies are lowered too.** Inside the library a call of another of its
functions is a `Call`. An analysis of programs reads the `Pool` instruction
and leaves out the functions whose file is `<builtin region>`. An interpreter
may run the body instead of the action.

## 6. Publication, devices and I/O spans

**Publication.** `Publish_begin` marks the record unpublished, clears its
payload and returns the token. A store through the token is an ordinary plain
`Store` to a field of the record; `(*%10) view Event` says that the token has
the record's address. `Publish_copy` is one instruction, because its reads are
the only ones that may overlap a plain write. The copy is written only when
its result is not 0.

**`Dma`** is the closed set of built-ins on device memory: cache work, the
hand-over of a fixed record's token, the CPU's slice, and the address and
length that a device is given. The built-ins that only generated protocol code
may call are in it too.

**`Protocol`** is a call of a function that a `protocol` declaration generates.
It has the arguments, the `sources` and the `body` of a `Pool`. Its
`operation` is recorded by `Protocol_decl` as it writes the function, so the
two cannot differ:

| Operation | Meaning |
| --- | --- |
| `init`, `release` | the region becomes the initial state's owner, and back |
| `element_read`, `element_write`, `element_bytes` | the CPU's access to one element |
| `span` | the address and length for the device, and no access |
| `transition` | consumes a state's owner, and the outcome that it needs. Each target says whether the memory passes to the device (D2), comes back (D3) or stays |
| `observe` | asks the device, and gives an outcome. With `snapshot` it also copies one element that the device still owns (D4) |
| `snapshot_value`, `snapshot_release` | the copy; and telling the device that it was read |
| `witness_drop` | an outcome with arguments is discarded; nothing else happens |
| `field_read`, `field_write` | data that the state's owner carries |

As in section 5, the action gives the permission. `P_S_write` and a writable
`P_S_bytes` or `dma_cpu_slice` take their authority as a shared `borrow`, but
the access is exclusive.

**`IoHandle`.** `h.status` loads the handle's address, converts it to a pointer
to the register block, and is a `Volatile` access of the field.

**`Io_span`** is the loan of a buffer to a system call of a hosted program.
`Io_span_end` ends the loan. The call itself is `Io_readv` or `Io_writev`.

## 7. Lowering of each operation

"Slice" is the implementation slice of section 9 that adds the lowering.
Until then the operation is reported as unsupported.

| Operation of the memory model | Instruction | Slice |
| --- | --- | --- |
| **Values** | | |
| integer, `bool` and enum literals, `const` names, `sizeof`, `alignof`, `offsetof`, `contains_stable_owner` | constant operand; a layout value that only the target knows keeps its question (`sizeof T`) | 1 |
| `src_loc` | constant operand; it keeps the position, not the packed number | 2 |
| `static_assert` | none; it has no effect at run time | 1 |
| string, `bs"..."` | constant operand of a read-only type | 1 |
| `embed_file` | the first value of a global (section 8); it cannot appear in a function | 6 |
| arithmetic, comparison, `~` | `Binary`, `Bitnot`; the operands' type gives the width; division carries evidence that the divisor is not zero | 1 |
| integer and pointer casts | `Convert`; a cast to a range carries evidence | 1 |
| `checked_*`, `min`, `max`, `wrapping_*`, `i32_min` | `Compute` of a closed set | 2 |
| `&&`, `\|\|` | `Branch`; a slot when the result is a value | 1 |
| `if`, `while`, `for`, `match` | `Branch`, `Switch`, `Goto` | 1 |
| struct, array, tuple, variant, enum value | `Aggregate` | 1 |
| `let (a, b) = t` | `Component` for each name | 1 |
| a match arm's payload | `Load` of the `Case` projection | 1 |
| a function named as a value | constant operand | 1 |
| `s.len` | `Length` | 1 |
| **Places** | | |
| declare a local; end of its scope | `Storage_live`; `Storage_dead` | 1 |
| read a variable, field or element | `Load` | 1 |
| write a variable, field or element; `op=` | `Store` (section 3) | 1 |
| copy a whole struct or array | `Load copy` and `Store` of the whole type | 1 |
| move a linear value | `Load move` | 1 |
| index or slice without a proof | evidence `Trusted` or `Checked` | 1 |
| `&place`; an array as `[]T` | `Borrow` | 1 |
| `a[i..<j]` | `Subslice` | 1 |
| header overlay `bytes as &T`, byte view `r as []const u8` | `Borrow` of the pointee seen through `View_as` | 1 |
| `for x in s` | the slice is evaluated once; `Length`; an indexed `Load` for each element | 1 |
| **Raw pointers** | | |
| `&x as *T`, array decay | `Borrow raw` | 1 |
| a reference as `*T`; address to pointer | `Convert` | 1 |
| `p + n`, `p == q` | `Binary` on a pointer type | 1 |
| `*p`, `p.f`, `p[i]` | `Load` or `Store` under `Pointee`; `Volatile` for `io` | 1 |
| `raw as &T` | `Borrow` of `Pointee`, with the type `&T` | 1 |
| `p[a..<b]` | `Subslice` with evidence `Trusted` | 1 |
| **Calls** | | |
| direct call | `Call` of a definition key | 1 |
| an argument for a `borrow` parameter of a linear or affine type | `Borrow` of the owner's place, then `Call` | 1 |
| an argument for a `sink` or by-value parameter | `Load move` | 1 |
| call through a function pointer | `Call` of a value; the type that the pointer is declared with says which arguments are lent | 1 |
| `extern fn` | `Call` marked as external | 1 |
| `return`, `break`, `continue` | `Storage_dead` for the scopes left, then `Goto`; `Return` ends every local | 1 |
| call of a `noreturn` function | `Call`, then `Unreachable` | 1 |
| **Authorities** (section 4) | | |
| `view V[...]`; literal of a linear or affine struct, or of the CPU authority | `Mint` | 3 |
| pass an authority to a `sink` or by-value parameter | `Consume`, then `Call` | 3 |
| `guarded_ref(g, p)` | an access or borrow `Under Guard` | 3 |
| `place_take`, `place_put`; `place_borrow` is a take and a put | `Exchange` `Under Guard` | 3 |
| `let Place::Empty = place_put(...)` | the same `Exchange`, then `Expect_case`: a claim about what it gave back | 3 |
| `place_is_full` | `Discriminant` `Under Guard` | 3 |
| `field_take`, `field_put` | `Load move`, `Store` | 3 |
| `preempt_off (c) { }` | `Cpu_begin`, `Cpu_end`, and calls of the kernel's enter and exit functions | 3 |
| `store[c].f` | an access `Under Cpu` | 3 |
| `stopped_read`, `stopped_store` | `Load`, `Store` `Under Stopped`; its index is checked even in `unsafe` | 3 |
| an element of an `owned_by` global | an access `Under Slot_token` | 3 |
| **Regions and pools** (section 5) | | |
| `region_*`, `places_*`, `slots_*`, `io_handle_attach` | `Pool` with the row of `Region_spec` | 4 |
| `region_of`, `region_of_unlocked`, `region_table_of`, `region_table_lock` | `Pool` with the row `claim` or `lock`; the array, its size and its claimed flag are arguments | 4 |
| `place_take(a[i])`, `place_put(a[i], v)`, `place_borrow(a[i])` | `Pool` with the row `take_place` or `put_place` | 4 |
| **Memory helpers** (`slice_copy`, `slice_eq`, `zero_fill`, `assume_init`) | `Copy_range`, `Slice_equal`, `Zero_range`, `Assume_init`. Their borrows are arguments, so a target is reserved and then activated (E4) | 2 |
| **Cells**: `atomic_word_*`, `atomic_*` | `Atomic` with the row of `Atomic_spec` | 1 |
| `Atomic(T)` | its functions are ordinary code over `atomic_word_*` | 1 |
| **Publication** (section 6): `publish_begin`, `publish_commit`, `publish_abandon`, `publish_copy` | `Publish`; a store through the token is a `Store` | 5 |
| `signal_fence`, `dma_publish`, `dma_consume` | `Fence` | 2 |
| **Devices**: `io` register through a pointer | `Load` or `Store` with `Volatile` | 1 |
| `IoHandle` register | `Load` of the handle's address, `Convert`, then the same | 5 |
| `dma_prepare_*`, `dma_finish_rx`, `dma_begin_*`, `dma_finish_owned_*`, `dma_cpu_slice`, `dma_device_span`, `dma_span_*` | `Dma`; a token that changes hands is `Consume`d first | 5 |
| functions that a `protocol` generates | `Protocol` | 5 |
| `io_read_span`, `io_write_span`, `io_span_*`, `io_readv`, `io_writev` | `Io_span` | 5 |
| **Machine** | `Machine` with the row of `Instr_spec`, whose `role` says whether it masks or unmasks interrupts | 2 |
| `interrupt_wait`, `interrupt_notify` | `Cpu_event`; on riscv32 and an AMD64 kernel target a `call` of `arch_event_wait` or `arch_event_notify` (#85, #2700) | 2 |
| `vector_table`, `exception_entry`, `exception_restore` | not functions; `entry` items of the program (section 8) | 6 |

A call of a compiler-generated function that has no row and no operation is
reported as unsupported, although its body is ordinary code. As an ordinary
call it would lose what the memory model says about the operation.

**What is left out.** `ir-coverage.tsv` has a row for every function, with the
columns `function`, `file`, `defined`, `status`, `at` and `construct`. A
function that lowers has one row with the status `lowered` and is in `ir.txt`.
A function that does not has one row with the status `unsupported` for each
construct, and is not in `ir.txt`. A global whose first value has no form here
has a row with the name `global NAME`. A list of violations is complete only
for the `lowered` functions, so a tool that prints one also prints the others.

After the rows comes the line `# sources`, and then the MD5 and the path of
every source file. A reader stops at that line, or uses the digests to refuse
a table of other sources. The compiler removes an older table when it starts,
so a compile that fails or that does not ask for a table leaves none.

**The gate.** The builds of both kernels, their production images, the EL0
programs, the riscv32 kernels and `linux_user` pass `--require-ir`.
`scripts/buildcheck_ir_coverage.py` then refuses a table that is missing, that
is of other sources, or whose functions are not those of the same compile's
`callgraph.tsv`. `make langcheck` runs its control, which plants each fault.
The variants of a kernel that only a test builds are not in the gate.

## 8. The program around the functions

`Ir_lower.program_of` gives what an interpreter needs before the first
instruction. `ir.txt` starts with it, one item on each line:

```text
struct publish Event { seq: usize; code: usize }
extern fn outside(*u8) -> usize !{}
global mut @slot: Event align 64 = zero  ; a.tkb:12
global @low: i32 = -(5 i32)  ; a.tkb:14
entry main
entry vector 5 el1_irq
```

- **Declarations**: structs (linear or affine, erased parameters, fields,
  packing, alignment, and whether they are `io`, `publish`, `dma_fixed` or
  `per_cpu`), enums with the value of each case, variants, views and opaque
  structs. There are no offsets or sizes: only the target knows them, and
  `sizeof` stays a question. A generic struct is present as its instances. A
  generic variant is present once, with its type parameters.
- **Externals**: functions without a body, and symbols.
- **Globals**: type, `mut`, alignment and the first value. The value is a tree
  of constants, conversions, negations, aggregates and file contents; it is
  not folded, because folding is the target's work. A global without a value
  is `zero`. The place that the compiler makes for a `dma_fixed` record starts
  full, with the CPU's token.
- **Entries**: the functions named by `--external-entry`, and each
  `vector_table` slot, `exception_entry` and `exception_restore` with its
  parts. The generated register code of an exception entry is not in the IR.

Not here: which lock guards a global (each access says it, section 4), and
that some code runs before `main` (assembly).

## 9. Slices

1. Types, printer, recording, driver flag; the rows marked 1.
2. Memory helpers, value built-ins, fences, `src_loc`, machine instructions.
3. Authorities: mints, `guarded_ref`, `Place`, per-CPU storage, `preempt_off`,
   `stopped_*`, `owned_by`.
4. Regions and pools.
5. Publication, device protocols, DMA, `IoHandle`, spans.
6. Globals with their initializers, declarations and roots, so that an
   interpreter can start a program. From here a function that does not lower
   is an error in every build that a land runs.

Each slice lands alone.
