# takibi Language Specification

This file documents **the current behavior** of the takibi language: types,
syntax, and semantics as they exist today. It is a reference, not a
tutorial or a history.

For *why* the language looks this way -- design rationale, bugs found and
fixed, the chronological engineering log -- see `HISTORY.md`. That file is
allowed to keep growing; this one is not: whenever a language feature
changes, update the relevant section here directly rather than appending a
new one.

No formal BNF grammar is included. The grammar is still evolving quickly
enough that a hand-maintained BNF would fall out of sync faster than it
would be useful; `lib/parser.mly` is the authoritative grammar. This file
describes behavior in prose instead.

File extension: `.tkb`. Compiler invocation: `takibi <file1.tkb>
[file2.tkb ...] [flags]`; [`CLI.md`](CLI.md) is the generated list of every flag
(`takibi --generate cli`). Multiple `.tkb` files are
concatenated (flat global namespace) before compilation -- there is no
module/import system beyond `use` (see "Known Limitations" below).

By default the build fails for a function that nothing
reachable calls or takes the value of. Reachability starts at each
`--external-entry` (a function called from outside Takibi, such as
assembly), at `!{interrupt}` and `!{exception}` roots, at vector-table and
exception-entry declarations, and at global initialisers. With
`--check-unused-file`, only functions defined in the named files are
reported. A function whose body consists only of `static_assert`
statements is never reported (GitHub issue #540): its assertions are
evaluated whether or not it is called, so being compiled is its whole use.

`-g` emits full DWARF debug information for source-level debugging. The
current implementation prioritizes practical GDB value inspection, so it
may preserve extra debug-only storage compared with an optimized build
without `-g`. A block that declares locals is a scope of its own for the
debugger, which finds a local by name while the program is inside its block.
Locals of blocks that do not overlap may share stack storage, so a value is
gone when its block ends; a local whose address is passed on, stored or made a
slice keeps storage of its own (GitHub issue #2567). Where the compiler merged
the equal ends of two blocks into one piece of code, neither block is open.

For AArch64, the backend preserves each source access's scalar alignment but
does not promise that a combined pair/vector instruction is aligned to its
total transfer width. For example, two adjacent 8-byte stores may become one
16-byte `stp` at an address that is 8 modulo 16. A strict-alignment target feature would not change that
legal instruction selection either: each component access is still naturally
aligned. A kernel using Normal memory must configure
its architectural alignment policy accordingly. Code that runs before the MMU
is enabled must separately satisfy Device-memory alignment; this is a target
boot contract, not a stronger source-level struct-member alignment guarantee.

The implementation still has a Hindley-Milner-style inference core for
ordinary values, but the language is no longer a pure HM type system:
refinement intervals, effects, affine/linear ownership, static indices,
file privacy, and authority-region checks add Takibi-specific static
semantics on top.

Type checking reports independent errors across function definitions and
across the outer statement list of each function. If an outer `let` fails,
the checker retains its explicit declared type, or an unconstrained temporary
type when no annotation exists, solely so later statements can be checked
without an additional unknown-name cascade. Recovery inside nested blocks,
branches, loops, and subexpressions is not performed; each such construct is
one recovery unit at its enclosing function-body boundary. One error is
reported as the ordinary single type error, while two or more are emitted
together.

The synthetic source name `<builtin region>` is reserved for compiler-generated
region authorities. User input files resolving to that provenance, including a
name with an instantiation suffix, are rejected before loading. This prevents
user code from acquiring builtin-private authority privileges by filename.

Every top-level definition -- `fn`, global `let`, `struct`, `opaque
struct`, and `enum` -- shares this ONE flat namespace, deliberately.
Unlike C (which has a separate TAG namespace for `struct`/`union`/`enum`,
reached only via the keyword, e.g. `struct Foo`, distinct from the
"ordinary identifier" namespace functions/variables/typedefs share) or
Rust (which has a separate TYPE namespace for struct/enum/trait from the
VALUE namespace for fn/static/let), takibi's model is closer to Zig's:
one identifier, one meaning, no keyword needed to disambiguate which
namespace a bare name refers to. Two top-level definitions sharing a
name is a compile error regardless of which KIND each one is, which one
is defined first, or which of the two (or more) files each comes from
-- `struct Foo {...}` colliding with `fn Foo() {}`, `enum Foo {...}`,
`opaque struct Foo;`, or `let Foo` are all rejected the same way a
`struct`/`struct` or `let`/`let` collision is. The one exception:
`fn`/`fn` sharing a name is fine when the parameter types genuinely
differ (a valid overload, see "Function Pointers, extern fn, and
Overloading" below) -- only an identical name+signature pair, or a
function colliding with a non-function kind, is rejected.

## Declaration Rules

[`DECLARATIONS.md`](DECLARATIONS.md) says for every declaration form, and for
the arms of every kind of `match`, which name or value may not stand twice,
which constants are checked, and which order is free. It is generated from
`lib/declaration_rules.ml` by `takibi --generate declarations`, and
`declaration-rules-control` in `make langcheck` keeps it current. For each rule
`test/declaration_examples.txt` holds a program that is accepted and one that
is refused.

## Compiler-Owned Words and Names

Source words have four distinct classifications. The complete inventory is
[`WORDS.md`](WORDS.md), generated from `lib/language_words.ml` by `takibi
--generate words` and kept fresh by `language-words-control` in `make
langcheck`; lexer and name-resolution tests fail if its categories overlap or
a hard keyword is tokenized as an ordinary identifier.

- **Hard keywords** always introduce or delimit grammar and can never be used
  as identifiers. This includes declaration/control-flow words, type spellings,
  literals, modifiers, and grammar-level operators such as `sizeof`. A parser
  failure on one is reported as an unexpected hard keyword rather than as an
  unresolved identifier.
- **Contextual keywords** are reserved only where their grammar production
  expects them. `protocol` is the only one: it introduces a protocol
  declaration at the start of a top-level item and is an ordinary identifier
  elsewhere (see "Protocol Declarations"). A modifier is not put
  in this class merely because contextual treatment might be useful later; the
  lexer and parser must actually implement that behavior first.
- **Compiler builtins** use call syntax but have compiler-defined typing and
  lowering. Existing bare calls remain supported. The explicit
  `builtin::name(...)` spelling selects this namespace regardless of local,
  parameter, global, type, or function names. An unknown name after
  `builtin::` is a compile error identifying the builtin namespace. New
  callable compiler facilities use this namespace unless they genuinely need
  a new grammar boundary.
- **Predeclared ordinary names** enter a normal source namespace with a value
  supplied by the selected target. `DMA_CACHE_LINE` is currently the only one.
  The checker-only static sort `addr` is classified separately because it is
  neither a runtime name nor a callable builtin.

This is not a general namespace or module system. In particular,
`anything_else::name` retains its existing enum/variant-constructor meaning.

## Design Principle

In embedded targets, an unhandled runtime trap (`brk`/Synchronous Abort on
AArch64) is not an acceptable failure mode. takibi's type system exists to
turn as many potential traps as possible into compile-time errors instead:

- `i32` (or any bare, unrefined integer type) means "range unknown" (MMIO,
  external/wire input, etc.) -- indexing or casting with it gets a runtime
  check. This is correct, not a compiler weakness.
- `{lo..<hi as base}` means "range and representation are known" -- if the
  compiler can prove the access is in range, no check is generated at all.
- By default (see "Trap sites" below) "no proof exists" is a compile
  error; `--allow-trap` is the bring-up exception.

## Memory safety: the claim and its premises

[docs/MEMORY_MODEL.md](docs/MEMORY_MODEL.md) defines a correct memory access
and is normative. Its goal for the language is that, as long as every `unsafe`
site upholds the obligations in its section 8, a program the compiler accepts
has no out-of-bounds access, no use after free, no uninitialized read and no
data race (GitHub issue #2131).

**Takibi does not claim yet that there is no data race.** Rule S2 is not
enforced: two pins give two `&mut` of one record with no `unsafe` (GitHub issue
#2135). What is claimed today is this:

> As long as every `unsafe` site upholds its obligations, and under the
> premises below, a program the compiler accepts has no out-of-bounds access,
> no use after free and no uninitialized read.

Where a premise is broken, none of these is assured: a data race on a value of
several words, such as a slice, can put an access out of bounds. What the
compiler enforces today, rule by rule, is the table in section 10 of the memory
model.

The claim does not cover stack overflow, deadlock, leaks, side channels,
integer truncation that no range proof depends on, reading user memory twice
and trusting that both reads agree, whether a lock-free algorithm is correct,
or errors in the compiler, LLVM or assembly code.

**1. What `unsafe` asserts.** Every `unsafe` block, and every call of an
`unsafe fn`, meets the obligations. The compiler finds the sites and checks
none of the obligations. The site also answers for what carries no mark of its
own: which functions have to be `unsafe fn` is a judgment, that a built-in
without a condition is safe for every argument is reviewed, and a value that
the compiler does not count as an authority, but that a site takes as a
witness, is made without `unsafe`. So is an address that reaches an authority
through a function that takes a number.

**2. Declarations that the compiler believes.** No `unsafe` marks these:

- `outlives_guard` on a type (see "Witnesses made under a guard").
- A function that is lent a guard does not give the lock up inside.
- A signature that ties its result to an authority, such as the record that
  an accessor returns as `&mut T @ p`.
- What an `extern fn` declares, and what a function declared
  `irq_masking_guard`, `masks_irq` or `restores_saved_irq` does. Which
  functions an interrupt enters, and that one `nmi` function does not
  interrupt another (section 6 of the memory model).
- About devices: an observed completion is real, an element written in a table
  that a device reads is not in use by it, a snapshot's declared read order,
  or `unordered`, is right, and the code that writes page tables is correct
  (section 7).
- `SetOnce`, `StopCell`, `BootOnce` and `InitOnce` write their value through
  `&mut` of the whole cell while other code may hold `&` of it. That their
  claim, stopped machine, boot phase or mutex keeps the accesses apart is the
  library's statement.

**3. Duties of the program that the compiler does not check.** A program
without any `unsafe` of its own can break these:

- **A pin gives `&mut`** (rule S2 is not enforced; GitHub issue #2135). Every
  authority gives `&mut`, and many pins of one pool element may exist. Two
  pins, or two held views, give two `&mut` of one record, and the record
  functions of a pool return `&mut` to the whole record. The program sees to
  it that a plain field is not accessed through one while it is written
  through another. A field declared `guarded_by` is checked at each access,
  and a cell is used by atomic operations; a field that is neither rests on
  this duty.
- `zero_fill` and zeroed storage make a struct with private fields in any
  file (see "Writing the bytes of a struct with private fields"). An `unsafe`
  site that relies on private fields holds for zero bytes too, or a field's
  type excludes them.
- The padding of a reused pool slot is not followed. The program initializes
  the padding of bytes that it gives to a user program or a device.
- In the file that declares a guard, reading a private field of the guard
  consumes it and ends no tie to it, so a value made under it stays usable
  after the lock is taken again (GitHub issue #2965).

## Types

`bool`, `i8`, `i16`, `i32`, `i64`, `u8`, `u16`, `u32`, `u64`, `isize`,
`usize`, `void`, `*T`, `io T`, `*io T`, `[T; N]`, `[]T` / `[T; N..]`
(slice), `fn(T...) -> R`, `Name` (struct or enum), `{lo..<hi as base}`
(refined integer subtype), `multiple(N) usize` (divisible value),
`T @ n` (runtime integer or pointer singleton),
`Name[n]` (indexed affine/linear runtime struct or erased view), and
`SrcLoc` (an opaque source location; see "Source Locations").

A type name must be declared, also behind a pointer, reference or slice.
`void` is the type of no value: it stands only as the result of a function or
as the target of a raw pointer. A parameter, variable, field, element or tuple
component of type `void`, and a binding of a call that returns nothing, are
compile errors (GitHub issue #2074). Arithmetic, indexing and slicing on a
`*void` are errors too, since `void` has no size.

A struct or variant that holds itself by value, directly, in an array, or
through other types, has no layout and is a compile error. So is a generic
struct whose instances do not end, as one that names `B(*T)` in `B(T)`.

`addr` is a reserved checker-only static sort, not a runtime type. It may
appear as a static parameter sort (`lock: addr`) but not as a variable, field,
parameter value, or top-level declaration name.

- **`isize` / `usize`** are pointer-sized signed/unsigned integers. Their
  LLVM width follows the target's actual pointer size via LLVM
  DataLayout: 64 bits on AArch64/RISC-V64, 32 bits on Cortex-M/STM32
  (falls back to 64 bits when no target machine is configured, e.g. in
  unit tests). `usize` represents addresses, lengths, and non-negative
  sizes; `isize` represents relative pointer offsets and pointer
  differences. There is no implicit coercion between them or into/out of
  fixed-width integer types -- use `as`.
- **`*T`** is a regular, non-volatile pointer. **`io T`** is a
  volatile-qualified value type (same LLVM representation as `T`). **`*io
  T`** (`= *(io T)`, i.e. `TypePtr(TypeIo T)`) is a volatile MMIO pointer.
  See "MMIO / Volatile" below.
- **`[T; N]`** is a fixed-size array, declared only at local or global
  scope, never as a function parameter type directly. Local arrays and
  mutable global arrays decay to `*T` in ordinary expressions (e.g. as
  function arguments). Immutable global arrays retain readonly access
  instead, as described below.
- **`[]T` / `[T; N..]`** is a slice: a fat value (`{ptr, usize}` pair)
  carrying a compile-time-known *minimum* length. `[]T` means "minimum 0,
  length unknown at compile time"; `[T; N..]` means "at least N elements,
  guaranteed". See "Slices" below.
- **`[]const T` / `[const T; N..]`** is a readonly slice (GitHub issue
  #724): the same fat value, admitting reads only. A writable slice widens
  into it implicitly; the reverse direction is a compile error.
- **`fn(T...) -> R`** is a function pointer with unknown call effects.
  **`fn !{}(T...) -> R`** is explicitly operational-effect-free; rows such
  as **`fn !{may_block}(T...) -> R`** state the permitted call effects. LLVM
  19 has a single opaque
  pointer kind, so signatures and effect contracts are checker-only; every
  form is the same runtime `ptr`.
- **`{lo..<hi as base}`** is a refined integer subtype: a value of type
  `base` statically known to lie in `[lo, hi)`. See "Refined Integer
  Types" below. The bare form `{lo..<hi}` (no explicit `as base`) is
  rejected -- the base must always be spelled out. Refined ranges follow
  interval containment: `{a..<b as T}` is a subtype of `{c..<d as T}`
  when `[a,b)` is contained by `[c,d)`. This is about a value, which is
  converted where it is passed. What lies behind a pointer, in a slice or an
  array, or in the signature of a function value is not converted: there the
  bases must be the same type. Behind a writable pointer or slice the whole
  type must be the same, range and minimum length included, because a store
  through a wider type would break the narrower one; a `[]const` slice may
  forget a range (GitHub issues #1718, #2039, #2307). The parameters of a
  function value go the other way; see `fn !{}` contracts below.
- **`multiple(N) usize`** is a `usize` value proven divisible by the
  positive power-of-two compile-time constant `N`. It has the same runtime
  representation as `usize`, widens to `usize`, and can satisfy
  `multiple(K) usize` when `K` divides `N`. The compiler proves literals,
  named constants, multiplication by a known factor, sums or differences
  of proven multiples, and values already carrying this type. An unproven
  value, including an explicit cast, is rejected at the destination; no
  runtime check is inserted. The power-of-two restriction keeps these
  proofs valid under fixed-width integer wraparound. `align(N)` describes
  storage addresses and does not prove this value property.

## Literals

- Integer literals: decimal and hex (`0x...`). Internally stored as
  `Int64.t` (a full 64-bit bit pattern, not OCaml's 63-bit native `int`),
  so a bare `0xFFFFFFFFFFFFFFFF` is representable and means exactly that
  bit pattern -- which signed/unsigned interpretation applies depends on
  the type the literal ends up unified with, not on the literal itself.
  An integer literal used directly in a context with a known expected
  type (a `let` annotation, a `return`, a function argument, an
  assignment, a struct/array literal field) is generated directly at that
  type's width. When that expected type is refined, the literal's full
  mathematical signed or unsigned value is checked against the interval;
  this check does not narrow the 64-bit bit pattern through a host-sized
  integer. Otherwise the literal defaults to `i32` if it fits in
  `0..0x7FFFFFFF`, `i64` otherwise.
- An operand made of literals only, also with `~`, `min` or `max`, has the
  type of the other operand. Every operator, `min` and `max` compute at that
  type, so `min(min(7, 9), i)` with `i: usize` compares as unsigned and
  `x & ~(1 << 3)` with `x: u64` keeps bits 63:32. An expression of literals
  only, used where a refined type is expected, is computed at the base of
  that type; the range is asked of its result, not of its steps (GitHub
  issues #1175, #2314, #2350). The compiler computes such an expression with
  every integer operator, `min` and `max`, so `1 << 32` is a value of
  `{0..<8589934592 as u64}`; it is refused if a step leaves the base (GitHub
  issue #2395). As the operand of a cast to an integer type
  of 32 bits or more, such an expression is computed at the target type:
  `(65536 * 65536) as u64` is 4294967296 (GitHub issue #1716).
- A number under a name without an annotation (`let g = 7;`), and an
  operator over such numbers (`g + 1`), take their type from a later use.
  That type is checked when it is known (GitHub issues #2145, #2144,
  #2146). It must be an integer type. If it is refined, the literal must be
  in the range, and an operator's result must be a constant that the
  compiler can compute and that is in the range. It knows the value of a
  `let` name whose initializer is made of numbers, constants and such names
  (GitHub issue #2441): `let a = 3; g(a + 1);` is right. The name itself has
  the type of the result, so `let a = 100; g(a - 98);` is refused for
  `{0..<8 as u32}`. It does not know a `let mut` or a name bound by a tuple
  pattern; annotate the binding and test the range. A number written as a side of
  a comparison (`k < 8`) is not asked for the range. The rule covers a literal
  inside a tuple or a variant payload. A pointer takes a literal only where
  the literal is written, never through a name or an operator. At a
  wire-order type (`u16be`, `u32be`) the result of an arithmetic operator is
  refused (GitHub issue #2358).
- A local binding whose type is settled by a later statement (`let mut o =
  Maybe::Nothing;` and then `o = Maybe::Just(x);`) is checked as if the
  settled type were written at the binding, also in the uses before that
  statement (GitHub issues #2353, #2355 to #2358). If the compiler cannot do
  so, it asks for the type.
- Every parameter of a function has its type written; it is not inferred
  from the body (GitHub issues #2347, #2348).
- Pointer-width constants (GitHub issue #1558): when the configured
  target's `usize` is 32 bits (riscv32, thumbv7em, and the
  `--internal-check-pointer-bits 32` check), a type error names the value
  and width for: a literal unified with `usize` outside `0..0xFFFFFFFF`
  or with `isize` outside `0..0x7FFFFFFF` (`-0x80000000`, written `-N`
  or `0 - N`, is allowed); a literal cast `as usize`/`as isize` under the
  same ranges; a constant `+`/`-`/`*` expression of type `usize` whose
  value is outside `-2^31..<2^32` (`isize`: `-2^31..<2^31`); and a
  constant shift count of a `usize`/`isize` operand outside `0..31`.
  An operand of literals under a cast to `usize`/`isize` is such an
  expression, so `(65536 * 65536) as usize` and `(1 << 40) as usize` are
  refused there (GitHub issue #1716).
  On 64-bit targets the rule for 64-bit constants below applies (a `usize`
  shift by 64 or more stays a code generation error).
- Fixed-width literals (GitHub issue #1565): on every target, a literal
  unified with `u8`/`u16`/`u32` (and `u16be`/`u32be`) outside
  `0..2^N-1`, or with `i8`/`i16`/`i32` outside `0..2^(N-1)-1`, is a type
  error naming the value and type; it used to be truncated silently. The
  signed minimum written `-N` or `0 - N` is allowed, and so is a `for`
  loop's literal exclusive end one past the counter's largest value
  (`for i in 0..<256` over a `u8`). An explicit cast (`0x1FF as u8`) is
  not covered by this rule. A constant `+`/`-`/`*` expression of one of
  these types whose folded value (or a folded sub-expression's) lies
  outside the type's range is also a type error (GitHub issue #1652):
  `let v: u8 = 200 + 100;` and `let w: u32 = 0 - 1;` are rejected.
- 64-bit constants (GitHub issue #2439): the compiler computes constants
  exactly. A literal of more than 64 bits is an error. So is a constant
  `+`/`-`/`*` step above the largest value of `u64`, `i64`, or a 64-bit
  `usize`/`isize`, or below the smallest value of `i64`/`isize`. A step
  below zero at `u64` or `usize` wraps: `const M: usize = 0 - 8;` is
  2^64 - 8 on a 64-bit target, and `M / 2` is 2^63 - 4. In an expression
  whose type nothing else decides, a step has to fit `i32`, or `i64` if a
  literal needs it. In an array size and in the bound of a range, every step
  has to fit 64 bits and the result has to be below 2^62. The value of an
  enum case has to fit the enum's base.
- `sizeof` of an instance of a generic type (`sizeof(Maybe(u8))`) has no
  value in a declaration (a `const`, an array size, a range bound); write it
  in a function (GitHub issue #2438).
- Character literals: `'a'`, `'\n'`, `'\r'`, `'\t'`, `'\0'`, `'\\'` --
  desugared to an integer literal (`Char.code c`).
  Array/slice indices and subslice bounds use `usize` exclusively; bare
  literals infer as `usize` in these positions. Raw-pointer indices and
  raw-pointer slice bounds use `isize` exclusively (signed pointer
  displacement); bare literals infer as `isize` there.
- String literals: `"..."`, with `\n` `\r` `\t` `\0` `\\` `\"` escapes. Can be
  cast directly to a slice (`"..." as []u8`): the compile-time byte
  length (NUL excluded) becomes the minimum.
- Byte-slice literals: `bs"..."`, with the same escapes. Their type is
  `[u8; N..]`, where `N` is the decoded byte count; no implicit trailing
  NUL is part of the slice. Unlike `"..."`, they are bounded fat values,
  not raw `*u8` pointers.
- Comments: `// line comment`, `/* block comment */`.

## Statements

- `let x = e` / `let x: T = e` -- immutable binding (initializer
  required, no reassignment, `&x` is a compile error).
  An immutable binding is a value with no address, so an array field of a
  by-value record bound this way (or returned by a call) cannot be indexed,
  sliced, or decayed: use `let mut`. Its scalar fields can be read.
- `let mut x = e` / `let mut x: T = e` -- mutable binding (reassignment
  allowed).
- A second binding of a name in a function (a `let`, a loop variable, a
  tuple name) is a binding of its own: what is known or refused
  about one, such as its range, alignment, index or loan, says nothing about
  the other. Until the new binding has its value the name means the outer
  one: in the initializer, and in the head and the arms of a `match` that
  gives the value (GitHub issue #2082). Some shadows are refused: of a
  constant, of a region backing global, by a match payload, and of a scoped
  callback parameter.
- At **global** scope: `const NAME: IntType = INTEGER_LITERAL;` declares
  a named compile-time integer constant, where `IntType` must be one of
  the primitive integer types (`i8`/`u8`/.../`isize`/`usize`). It is the
  only user declaration form recorded for type-level integer positions
  such as array sizes, refined integer bounds, and compile-time-proven
  `for` bounds. The initializer may also be a constant expression over
  integer literals, earlier `const` names and `sizeof(T)` combined with
  `+`/`-`/`*`/`/` and parentheses (the array-size grammar), folded at
  parse time; any other operator (`<<`, `&`, ...) is an error that names
  these forms (GitHub issue #1645). No pointers, `io`, arrays, structs,
  `offsetof` values or forward references are supported here; use a
  global `let` for those runtime constants.
- At **global** scope: plain `let NAME: T = e;` is an immutable runtime
  global (reassignment and `&NAME` are compile errors, and it must have
  an initializer); `let mut NAME: T = e;` is a mutable global variable.
  `let mut x: T;` (no initializer) is allowed at global scope, relying on
  BSS zero-clearing. The type must have a zero value: a global that holds a
  function pointer needs an initializer, since zero would be a null function
  (GitHub issue #2272; "Plain variants in storage" has the whole list).
  A global without an initializer needs its type written,
  and a global with an initializer may omit it only if its type is known
  from the initializer or is a native integer type (GitHub issue #2354).
  An immutable global array's elements are readonly:
  indexing may read them, and slice casts, aliases and subviews retain
  readonly access even when spelled `as []T`. They cannot be stored through,
  passed as writable slices, or decay to writable raw pointers. A shared
  reference to a struct element is permitted; a writable reference or raw
  element address is not, and the shared reference becomes a `*T` only by a
  cast in `unsafe` (GitHub issue #2158). A write through such a pointer needs
  `unsafe` too and is wrong there: the element is read-only storage. The
  compiler does not refuse that marked write.
  This adds no uninitialized immutable storage form
  and does not make a pointer stored in an element's value deeply readonly.
  The same rule applies when the array type is inferred from `embed_file`
  or an array value copy, including uses in later global initializers.
- **Who may write a place.** A binding without `mut` owns no writable storage,
  at any depth: not an immutable global of struct type (`let a: S = {...};`,
  GitHub issue #2235), not a `let`, pattern or `for x in s` binding, and not
  the by-value copy that a shared `borrow` parameter is (GitHub issue #2327).
  `a.x = v`, `a.x += v`, `a.y[i] = v`, `&a.x` as a `*T` or `&mut T`,
  `field_put(a.f, v)` and an array field as a pointer are errors, and a slice
  of a part of it is readonly. Reading a part, `&a.x` as a `&T` and
  `a.y as []const T` are allowed. A pointer, a `&mut T` or a writable slice on
  the way ends the question: what it refers to is not the binding's storage.
  A by-value parameter is a mutable copy.
- `let mut x: T;` (no initializer) is *also* allowed at **local** scope,
  for any `T` including scalars, arrays, and structs -- unlike the global
  case, the initial content is undefined (whatever was already on the
  stack), not zero-cleared. Useful for a scratch buffer/struct about to be
  fully overwritten by the next few statements (e.g. a sector-sized `[u8;
  512]` about to be filled by a block-device read, or a struct about to be
  populated field-by-field) where a throwaway initializer would just be
  immediately discarded work.
  Reading it before it is written is a compile error; see "Definite
  Initialization" below.
- A local variable may take at most 1 GiB (2^30 bytes).
- `let mut x: T align(N);` -- N-byte-aligned global or (GitHub issue #27)
  **local** variable (N must be a power of two; a compile error otherwise,
  for every `align(N)` form, GitHub issue #1581; at most 2^30). Optional initializer
  (`let mut x: T align(N) = e;`). Local alignment requires `mut`: an
  immutable local is an SSA value with no memory location for LLVM's
  alignment attribute to attach to, unlike a global (always memory-backed
  regardless of mutability). An explicit `align(N)` on a variable of a
  type may use either an integer literal or an earlier compile-time integer
  `const`. The compiler-supplied `DMA_CACHE_LINE` constant is also available:
  32 on the STM32F7 profile and 64 on AArch64. It is reserved and cannot be
  redefined by source code. N can only raise alignment (GitHub issue
  #1589): an N below the type's alignment on the target -- including a
  struct's own `align(M)` (see "Structs" below) -- is a compile error at
  the declaration, global or local (`variable 'x' declares align(N),
  below the M-byte alignment its type needs on this target`). It is
  checked per target, so `let mut p: usize align(4);` is accepted on
  riscv32 and rejected on aarch64. A larger N on a variable of a struct
  type with its own `align(M)` overrides that struct's alignment for this
  one variable. Typical use: a stack-resident
  DMA buffer that must never share a cache line with unrelated data (a
  cache-line invalidate on an unaligned buffer can silently discard
  adjacent live stack data -- see the retired `examples/common_stm32/sdmmc.tkb`'s
  `disk_read` contract and `linux_user/align/align.tkb` for the local form).
- **`*align(N) T`** -- a pointer PROVABLY a multiple of N bytes (GitHub
  issue #102), the pointer analogue of a refined integer's
  `{lo..<hi as base}`. `align(N)` sits between the pointer sigil and the
  pointee type (Zig-style), distinct from the `let ... align(N)` variable
  syntax just above, which this type's proof sources build on:
  ```
  fn touch(p: *align(32) u8) { ... }

  let mut buf: [u8; 128] align(32);
  touch(buf);                        // OK: buf's own name is *align(32) u8
  touch(&some_align32_scalar);       // OK: &x on an align(N) variable
  touch(0x1000 as *align(32) u8);    // OK: literal address, 0x1000 % 32 == 0
  touch(buf + i * 32);               // OK: offset provably a multiple of 32
                                      //     (i's own value does not matter)
  touch(some_plain_ptr);             // compile error: unproven
  touch(unsafe { some_plain_ptr as *align(32) u8 });  // OK: marked unsafe
  ```
  - **Not on an opaque struct** (GitHub issue #1421): `*align(N) H` for an
    `opaque struct H` (plain, affine or linear) is a compile error. H has no
    layout to align, and a handle's ownership is tracked as `*H`.
  - **Proof sources**: `&x` or an array's own bare name, when `x`/the array
    was declared `align(N)` (or a stricter multiple of N); a literal
    address cast (`LITERAL as *align(N) T`, checked against N directly);
    pointer arithmetic `aligned_ptr + offset` (or `-`) when `offset` is
    provably a multiple of N -- a compile-time literal or named constant
    (`Const_env`-resolvable, e.g. `idx * BUF_SIZE` the same way a for-loop
    bound or `Mul`'s own range propagation already resolves named
    constants), or a sum/difference of two such provable multiples;
    `unsafe { ... as *align(N) T }` for everything else. Deliberately NOT
    a general symbolic/congruence solver -- an offset built from anything
    else (a bare non-constant variable, a function call, multiplying two
    non-constant operands) simply does not prove alignment, and
    `aligned_ptr + unproven_offset` silently DECAYS to a plain `*T`
    (not an error) rather than requiring `unsafe`, the same way refined
    integer arithmetic elsewhere in this language loses a tight range
    without erroring when it can't keep one.
  - **Subtyping**: `*align(N) T` is usable anywhere a plain `*T` is
    expected (always-safe widening); usable where `*align(K) T` is
    expected when `K` divides `N`; a plain `*T` (or an insufficiently
    aligned `*align(K) T`) used where `*align(N) T` is required is a
    compile error pointing at the proof sources above and `unsafe` as the
    escape hatch.
  - **Access**: `*p` and `*p = v` read and write exactly the bytes of `T`,
    as through `*T`.
  - **Element-stride proof** (Stage 2): `aligned_array + i` for ANY
    integer `i` (not just a provable multiple of N) stays `*align(N) T`
    when the pointee is a struct declared with its own `align(M)` where
    `M` is a multiple of N -- struct `align(M)` tail-pads `sizeof` to `M`
    (see "Structs" above), so GEP's per-element stride is itself always a
    multiple of N regardless of the index. This is what proves
    `eth_rx_descs + i` in the retired `examples/common_stm32/eth.tkb`'s real DMA
    descriptor ring (`EthDmaDesc` is `align(32)`), distinct from the
    literal/named-constant offset proof above (which reasons about a byte
    OFFSET, not an element TYPE's own size).
  - **Scope still open**: a struct FIELD read through an `align(N)`
    struct is not automatically proven (only the struct's own instances/
    array elements are); general symbolic congruence beyond literal/
    named-constant multipliers and this element-stride rule remains out
    of scope. See `linux_user/align_ptr_proof/align_ptr_proof.tkb` for a
    worked example and HISTORY.md's issue #102 entries for the full
    design history, including Stage 2's retrofit of
    the retired `examples/common_stm32/sdmmc.tkb`'s `disk_read` (no longer needs its
    own bounce buffer) and every real caller reaching it through
    the retired `examples/common/fat12.tkb`.
- **Undetermined types are a compile error, not a silent `i32` default.**
  If nothing pins a bare `let`/`let mut`'s type (no annotation, and no
  later use that determines it), the compiler rejects it rather than
  defaulting to `i32`. Add an explicit `: T` annotation.
- `while (cond) { ... }`.
- `for i in lo..<hi { ... }` / `for i: T in lo..<hi { ... }` -- see "For
  Loops" below.
- `for x in slice_expr { ... }` -- element iteration over a slice; see
  "Slices" below.
- `return e` -- returns a value from a non-void function.
  Every path of such a function ends in one, in a `noreturn` call or in a
  loop that never ends; a function whose end can be reached is an error.
- `return;` (GitHub issue #153-adjacent fix) -- bare early return, legal
  only inside a function with no declared return type (void). A bare
  `return;` inside a value-returning function is a compile error ("bare
  `return;` requires a void return type... use `return e;`"). Ordinary
  linear/affine consumption rules still apply at a bare `return;` exactly
  as at any other return: every linear value live at that point must
  already be consumed on that path.
- `break` / `continue` -- exit/continue the innermost `while`/`for(-in)`
  loop. Compile error outside a loop. For `for`, `continue` increments
  the counter first.
- `if (cond) { ... }`, `if (cond) { ... } else { ... }`, `if (cond) { ...
  } else if (cond) { ... } else { ... }`. `if`/`else` is a **statement
  only** -- there is no if-expression/ternary form (`let x = if (c) {a}
  else {b};` is a syntax error). Assign a `let mut` from each branch
  instead: `let mut x: T = default; if (c) { x = a; }`.
- **`cond` (in `if`/`while`, and both operands of `&&`/`||`) must be
  `bool`** -- no C-style implicit int-truthy coercion. `while (1) { ... }`
  and `if (0) { ... }` are compile errors ("condition must be bool -- a
  bare integer literal has no boolean value"), matching Rust/Zig rather
  than C; write `while (true) { ... }` / `if (x != 0) { ... }` instead. A
  concretely-typed non-bool value (e.g. `if (x)` where `x: i32`) is
  likewise rejected ("cannot unify i32 with bool"). The same rule applies
  anywhere else a bare integer literal flows into a `bool`-typed target
  (`let x: bool = 1;`, `return 1;` from a `-> bool` function, passing a
  literal for a `bool` parameter) -- all rejected the same way.
- Assignment: `x = e`, `*p = v`, `arr[i] = v`, `s.field = v`. Compound
  assignments `+=` `-=` `|=` `&=` `^=` `<<=` `>>=` desugar to `x = x op
  rhs` and are supported on all five assignable forms above (`*p`,
  `*(expr)`, `arr[i]`, `s.field`, and a plain variable).
- `match expr { arms }` -- see "Enums" below.
- `static_assert(cond);` / `static_assert(cond, "message");` -- a
  compile-time-only check with no runtime form and no emitted code.
  `cond` must type-check as `bool` (the same rule as `if`/`while`) and
  must additionally reduce to a compile-time constant; one that could
  only be decided at runtime is itself an error ("static_assert condition
  is not a compile-time constant"). The folder accepts integer and bool
  literals, `sizeof`/`offsetof`, `const` globals and immutable global
  constants, enum variants, `as` casts, and arithmetic, bitwise,
  comparison and `&&`/`||` operators over those; comparisons are signed.
  A cast gives the value it has at run time, so `(-5 as i32) < 0` holds, and
  `>>` takes in zeros only for an unsigned operand (GitHub issue #2043).
  A literal or `const` index may also read an element of an immutable global
  array initialized directly with an integer-literal list. Mutable arrays and
  general computed array initializers are not compile-time constants.
  It is a **statement**, not a top-level item, so that it can name a
  generic function's own type parameter -- which is the motivating case:

  ```takibi
  fn pool_slots_per_chunk(T: type, pool: &mut Pool(T)) -> usize {
      static_assert(sizeof(Slot(T)) <= PAGE_SIZE - HEADER_SIZE,
                    "one T-sized slot does not fit in a single chunk");
      return (PAGE_SIZE - HEADER_SIZE) / sizeof(Slot(T));
  }
  ```

  Assertions inside a generic function are checked **once per
  instantiation**, after monomorphization has substituted concrete types,
  so the same body can pass for one `T` and fail for another; a generic
  function that is never instantiated is never checked. Statements after
  a failed assertion are irrelevant -- compilation stops before any
  function body is emitted.

## Expressions and Operators

- Arithmetic: `+` `-` `*` `/` `%`. Comparison: `<` `>` `<=` `>=` `==`
  `!=`, defined on scalar operands only: integers (wire-endian ones take
  only `==`/`!=`), `bool`, enums, and pointers. A data pointer
  takes `+`, `-` and the comparisons only, a function value `==` and `!=`
  only, and a reference no operator (GitHub issue #2211). `<` `>` `<=` `>=`
  order addresses as unsigned numbers, an enum by its base type, and `false`
  before `true` (GitHub issues #2046, #2238). Comparing a struct,
  variant, array, slice, tuple, or other aggregate is a compile error;
  compare a field or element, or call an equality function (GitHub issues
  #884, #941). An array operand is classified before it decays to its
  element pointer, so `a == b` on two arrays is rejected rather than
  comparing their addresses. Arithmetic and bitwise operators likewise
  reject aggregate operands (GitHub issue #942). Logical: `||`,
  `&&` -- both operands and the result are `bool` (see the `cond` rule
  under "Statements" above).
  Bitwise: `~` (unary NOT), `>>` (right shift -- arithmetic/sign-extending
  for signed types, logical/zero-extending for unsigned), `<<`, `&`, `|`,
  `^`. Both operands of a bitwise op must be the same integer type. Left
  shift is a fixed-width bit operation: result bits above the left operand's
  width are discarded rather than treated as arithmetic overflow. Every
  shift amount must be proved inside `0..<W`, where W is the left operand's
  nominal width (8/16/32/64; `usize`/`isize` at the configured target's
  pointer width) (GitHub issue #1927): a compile-time constant in that
  range, or an amount whose refined range lies inside it -- a loop counter
  (`(15 - i) * 4` over `i in 0..<16`), a mask (`b & 63`), a refined
  parameter (`b: {1..<64 as u64}`), or a branch-narrowed value
  (`if (c < 8) { 1 << c }`, or `v != 0` for an unsigned `v`, GitHub issue
  #1936). A `const` reference is a compile-time constant here and as a
  refined argument (GitHub issue #1935). Anything else, a constant out of range
  included, is a compile error on every target. There is no wrapping or
  masked shift operator; write the mask when a modulo shift is meant. A
  `usize` shift by up to 63 that type-checks on aarch64 is therefore
  rejected on 32-bit targets (a hex printer that shifted a `usize` by 60
  wrapped modulo 32 on riscv32 and printed every word twice).
- Unary minus (`-expr`) desugars to `BinOp(Sub, IntLit 0, expr)` in the
  parser; no separate AST node.
- The result of `+`, `-`, `*` and `<<` at `u8`, `u16`, `i8` or `i16` wraps at
  that width before any use: `(a + b) as u32` with `a, b: u8` is at most 255
  (GitHub issue #1752).
- `as` binds looser than `+ - * / % << >>`, so `a + b as T` is
  `(a + b) as T` (Rust reads it as `a + (b as T)`). When the cast target's
  base type differs from the type that unparenthesized operator is computed
  in, the program is rejected and must write either `(a + b) as T` or
  `a + (b as T)` (GitHub issue #1653, decision D48). A same-type cast and
  unary minus (`-x as T`) need no parentheses.
- `expr as T` -- explicit cast: integer widths (including `isize`/
  `usize`), `*T -> usize`, `usize -> *T`, `*T -> *U`, refined-type
  coercions (see below). Between host-order integers the result is the value modulo
  2^N, N the width of `T`, read at `T`. So the source decides how a value is
  extended: a signed one is sign-extended and an unsigned one zero-extended,
  whatever `T` is. With `x: i8` = -1, `x as u64` is 2^64 - 1; with
  `y: u32` = 2^32 - 1, `y as i64` is 2^32 - 1. The same holds where a value
  with a proven range is used at a wider type without a cast (GitHub issues
  #1753, #2316). An integer cast to a pointer is cast to `usize` first, also
  an operand of literals (GitHub issue #2399). A cast to a *bare* (non-refined-syntax) target
  infers the tightest refined type on its own whenever the source
  expression's range is already known and fits `T`'s representable range
  -- e.g. `ihl as usize` behaves exactly like `ihl as {20..<21 as usize}`
  when `ihl` is already `{20..<21 as u16}`, with no explicit range to
  restate. A source range that does NOT fit `T` (a genuine narrowing/
  truncating cast) falls back to a plain unrefined `T`, discarding the
  range with no error, same as an UNPROVEN source always has. This
  inference is local only -- it never crosses a function boundary, so
  function parameter/return types and global `let` declarations still
  require an explicit `{lo..<hi as base}` annotation when a refined type
  is wanted there.
  Pointer-to-fixed-width-integer casts (`*T as i32`) are a compile error;
  only `*T as usize` and `*T as *U` are allowed (`(ptr as usize) as i32`
  makes the truncation explicit). The same holds for a function, whose
  address is a `usize` (`(f as usize) as u16`). An ordinary struct value,
  including an `AtomicWord` cell value, cannot be cast to an integer (GitHub
  issue #2392) or to a raw or aligned raw pointer, even inside `unsafe`. Take the storage address when that is intended, or
  explicitly load an integer value and use the existing integer-address
  conversion rules. Pointer/reference-to-struct and array/slice conversions
  remain separate operations; a cast does not implicitly unwrap a cell.
- `sizeof(T)` -- compile-time size of `T` in bytes, type `usize` (a
  fixed type, not a polymorphic literal -- compare/assign against another
  integer type needs an explicit `as` cast). Reflects `packed`/`align(N)`
  layout correctly (reads the same LLVM DataLayout used for struct
  codegen). Usable in an array-size position (`[u8; sizeof(Foo)]`), where
  it folds to a literal in the parser. Inside a `generic struct`, a
  `sizeof` naming one of that generic's own type parameters
  (`[u8; sizeof(T)]`, or `sizeof(Slot(T))`) has no layout to read yet, so
  it stays symbolic and is resolved per instantiation by
  `Monomorphize.run` -- the type-parameter counterpart of the value
  parameters an array size could already reference symbolically. This is
  what lets a generic container size a field from its payload type
  without the caller passing that size in (GitHub issue #348).
- `alignof(T)` -- compile-time ABI alignment of `T` in bytes, type
  `usize`. Reports the alignment the emitted layout actually has,
  including a struct's declared `align(N)` and any alignment it inherits
  from a member. An array reports its element's. Expression position
  only: it is not usable in an array size.
- `contains_stable_owner(T)` -- 1 if `T` is, or reaches through arrays,
  tuples and the other transparent wrappers, **stable owner storage** (a
  `private` field whose type is a linear variant -- see "Stable Owner
  Slots" below); 0 otherwise. Type `usize`. Its purpose is to let a
  `static_assert` reject such a `T` in a position that cannot honour the
  zero-initialisation its empty state depends on: the empty state is
  declaration-order tag zero, inherited from a zero-initialized global
  rather than written by anyone, so a `T` placed in recycled storage
  would read a previous occupant's tag as a live payload. Erased views
  yield 0 because this structural predicate does not query runtime layout.
  Expression position only.
  `linux_user/intrusive_pool/intrusive_pool_lib.tkb`'s two allocation entry
  points are the worked example (GitHub issue #369).
- `offsetof(StructName, field)` -- compile-time byte offset of `field`
  within `StructName`'s actual layout, type `usize`. Same DataLayout
  -based resolution as `sizeof`. It has no symbolic form: unlike
  `sizeof`, it names a specific field of a specific struct, so it cannot
  appear in an array size that depends on a generic's own type parameter.
- Function call, `*expr` (dereference), `&ident` (address-of; taking the
  address of an immutable *local* variable is a compile error, but
  `&global_var` requires a mutable global binding). A shared reference
  to a struct element of an immutable global array is allowed; it cannot
  grant writable access to that element. `&` accepts a bare variable, a
  struct field, or an array/slice
  element (`&s`, `&s.field`, `&arr[i]`). Element addressing carries the same
  compile-time or runtime bounds obligation as reading `arr[i]`. Indexing a
  raw pointer is excluded: `&raw[i]` cannot mint a safe reference from an
  unproven address; use the raw pointer directly.
- The name of a compiler builtin cannot name a function, and a call of that
  name is a compile error while a function value of that name is in scope: a
  parameter, a local, a match payload or a global (GitHub issue #2340).
  Rename the binding, or write `builtin::name(...)` for the builtin. A
  variable that is not a function may have the name, since it cannot be
  called: `max = max(max, x)` calls the builtin.
- `min(a, b)` / `max(a, b)` -- compiler builtins (reserved names; defining
  a user `fn`/`extern fn` with either name is a compile error). Both operands
  are integers in host byte order, of one type; `u16be`/`u32be`, enums,
  `bool`, pointers, handles and aggregates are refused (GitHub issues #2344,
  #2346). Clamp a
  value's provable range: `min(x, LITERAL)` proves an upper bound of
  `LITERAL` regardless of `x`'s own range; `max(x, LITERAL)` proves a
  lower bound, similarly. When both arguments have a known bound, the
  tighter combined range is proven; an unconstrained operand falls back
  to a wide (but not unsound) sentinel range.
- `builtin::i32_min()` -- the exact `i32` minimum. It
  carries a singleton value fact, so they can be used directly in comparisons
  and overflow guards without repeating width-dependent decimal literals.
  The explicit namespace is preferred at call sites for these constant-like
  zero-argument builtins. Other primitive widths are added only when a
  maintained source use requires them.
- `builtin::wrapping_mul_u32(a, b)` -- explicit fixed-width multiplication
  modulo 2^32 for algorithms whose specified result wraps. This initial
  operation and width are the concrete form used by the maintained DJB2
  implementation; this is deliberately not a maximal wrapping API.
- `checked_add_usize(a, b)` / `checked_mul_usize(a, b)` -- reserved
  compiler builtins for native-width unsigned arithmetic. Both operands
  must be `usize`, and the program must declare the standard result shape
  `must_use variant CheckedUsize { Value(usize); Overflow; }` (the
  reusable declaration is in `linux_user/common/checked_usize.tkb`). The
  operation returns `Value(result)` when representable and `Overflow`
  otherwise; it never wraps silently and never emits a trap. Matching the
  result is exhaustiveness-checked like any other closed variant.
  Declaring `CheckedUsize` as `must_use` (see "Closed Variants and
  Existential Owners" below for the general `must_use` mechanism) means
  an entirely ignored result is already a compile error today, the same
  all-path consumption check every other `must_use variant` gets -- not
  separate design work.
- `unsafe { expr }` -- see "unsafe" below. Also accepts a statement list,
  `unsafe { stmt* }` (GitHub issue #315) -- see "unsafe { stmt* }" below.

### Operator Precedence

Low to high: `||` < `&&` < `|` < `^` < comparison < `&` < `as` <
`+`/`-` < `>>`/`<<` < `*`/`/`/`%` < unary (`~` `-` `*` `&`) <
postfix field access and indexing. Assignment (`=`, `+=`, `-=`, `|=`,
`&=`, `^=`, `<<=`, `>>=`) binds below `||`.

Notably different from C: `&` (bitwise AND) binds **tighter** than
comparison, so `n & mask == 0` means `(n & mask) == 0` (this avoids a
well-known C footgun). `^` and `|` are looser than comparison, matching
C. Mixing `&`, `|`, or `^` directly with a comparison without parentheses is
a compile error that states the grouping selected by these rules; add
parentheses around either reading to make it explicit. `%` shares precedence
with `*`/`/`.

## Structs

```
struct Name { field: type; ... }             // plain struct
struct packed Name { field: type; ... }      // no inter-field padding
struct Name align(N) { field: type; ... }    // every instance, array element, and embedded field aligned to N
struct Name[n: usize] { field: type; ... }   // ordinary struct carrying erased static parameters
struct packed Name align(N) { ... }          // both
struct packed be Name { field: u16; ... }    // packed + auto-promote u16/u32 fields to u16be/u32be
struct packed be Name align(N) { ... }       // packed + be + align, all three
struct publish Name { seq: usize; ... }      // fixed-layout record with an atomic commit field (see "Publication Records")
struct no_copy Name { private state: usize; }  // whole-value stores and copies are forbidden
opaque struct Name;                          // incomplete type, pointer-only
affine opaque struct Name;                   // opaque + ownership-handle semantics, see below
affine struct Name[n: usize] { field: T; }   // indexed runtime owner
linear struct Name[n: usize] { field: T; }   // indexed runtime obligation
```

- A positional struct or array literal (`{ e, ... }`) is an initializer
  only: the initializer of a `let mut` local or of a global, or a field or
  element nested inside one. Anywhere else -- an assignment, a `return`, a
  call argument -- it is a type error; bind it first (`let mut tmp: Name =
  {...};`) and use `tmp`.
- An ordinary struct may carry static parameters (`struct Name[n: sort]
  { ... }`), the same erased indices an `affine`/`linear` struct or a
  variant can. They let a container name the identity of what it holds --
  a cell storing `Owner[pool]` rather than `exists p. Owner[p]` -- and
  they erase exactly as elsewhere. The field restrictions an owned struct
  carries (no nested view or indexed owner) do NOT apply: those exist
  because an owned aggregate tracks its fields' ownership, which an
  ordinary one does not. The variant rule does apply (GitHub issue #907):
  like every ordinary struct, an indexed one holds a variant only if it is
  plain ("Plain variants in storage") and only as a field's whole type, so
  a variant with static parameters or a linear payload is held by an owned
  struct instead. A static argument is a name bound by the
  enclosing signature, an integer, an enum case, or `&global`. The last
  form has sort `addr` and identifies a top-level `let` object, including
  one declared later in the file. It always names a global, even when a
  local binding shadows its name; a runtime address of that local does
  not match the global identity. Private globals may be named only from
  their declaring file. Generic substitution preserves that reference's
  original source location and identity. A bare name in an `addr` slot
  that the signature does not bind would bind a new parameter; when it is
  also a global's name it is refused (#1207), so `Guard[lock_name]` can
  never read as the global it is not: write `&lock_name`, or name the
  parameter for what it is.
- `private let mut cell: Cell[&pool];` anchors a container to one global
  pool. A handle inferred from `&pool` matches that identity; a handle
  from another pool is a type error. The identity is erased: no runtime
  address, tag, or layout change is introduced. An ordinary indexed struct
  can be a pointed-to pool payload and a concrete generic type argument.
  Its private stable owner fields retain the usual copy and exchange rules.
  Reinterpreting a pointer into a different branded container requires
  `unsafe`, including integer or untyped-pointer minting. Such raw mint
  sites remain trusted; the brand does not prove allocation, lifetime,
  mutual exclusion, or memory ordering. Synchronization still requires
  the corresponding lock/view and ownership protocol.
- A self-storing pool such as `nodes: IntrusivePool(Node[&nodes])` is
  supported when its node links contain owner handles rather than inline
  nodes. Global identity is resolved independently of the object's type,
  and the erased index adds no recursive runtime layout. Actual recursive
  by-value payload layouts are not enabled by this syntax. Local or
  dynamically chosen pool identities cannot be named with this concrete
  syntax. Region-return authority contracts still require a bound static
  parameter, rather than `&global`.
- **Inside an index list, an integer static argument may be a sum,
  difference or product** of names and integers: `Region[b + k * S, S]`.
  `*` binds tighter than `+` and `-`, as in an expression, here and in a
  `where` clause; there are no parentheses.
  Two such arguments are equal when their polynomial normal forms are equal
  (`b + k + (l - k)` is `b + l`), and an unknown static is solved for when
  it appears once, alone, with coefficient 1 or -1. A product of two
  unknowns is matched factor by factor against a term of the same shape.
  Nothing beyond that is attempted: no division, no solver call, and no check that a
  difference is non-negative -- the function that builds such a value
  states that with a run-time test (`linux_user/region_proto`). After `@`
  a static argument is still a single name, integer, enum case or `&global`.
- `struct no_copy Name` declares a struct whose storage identity matters, such
  as a lock. Whole-value assignment and copying an existing value through an
  initializer, argument, return, or containing aggregate are compile errors.
  Typed bulk operations (`zero_fill`, `slice_copy`, `slice_eq`) and readonly
  or writable byte views are also rejected when their target/element contains
  inline `no_copy` storage. This includes a containing record or array, applies
  even inside `unsafe` or with a live lock guard, and does not follow pointer
  or reference fields to their pointees. A guard authorizes its payload API,
  not the enclosing lock's representation.
  Reinterpreting a raw pointer or slice element as a different raw pointee
  requires `unsafe` when it erases `no_copy` or `guarded_by` storage protection.
  Widening to the same raw pointee preserves that protection and is unchanged.
  Fresh static zero initialization and new literal initialization remain
  available, subject to ordinary field privacy. `&mut` does not establish
  freshness, so it does not exempt a bulk operation. Explicit raw initialization
  remains a trusted boundary with an unpublished-storage precondition.
  Address-taking and field operations remain available. An ordinary payload
  reached through a guard-derived accessor can still have a byte view, subject
  to its own representation rules and the guard's lifetime. Ordinary structs,
  including private-field value handles, remain copyable.
- `let mut s: Name;` -- struct variable (local or global). A global struct
  may also be immutable, `let s: Name = {...};`: its fields can then only be
  read (see "Who may write a place"). A local struct needs `let mut`.
- `s.field` -- field read (works uniformly whether `s: Name` or `s:
  *Name`, Zig-style).
- `s.field = v` -- field write to struct storage. A struct-valued call
  result is a temporary: assigning its field, including an embedded struct
  field such as `get().inner.field`, is a located compile error. Taking
  that temporary field's address is also rejected. A pointer-valued call
  denotes storage and permits field assignment and address-taking. Bind a
  returned struct with `let mut` before modifying it. `arr[i].field
  = v` also works (bounds-checked element GEP, then field GEP);
  `ptr[i].field = v` on a raw pointer skips the array bounds check. The
  reverse nesting `s.field[i] = v` also works for array/slice fields of
  struct storage, with checked indexing. A shared reference still forbids
  writes; an exclusive `&mut` reference permits them.
- `&s` -- address of a struct variable, type `*Name`.
- **A field's declared `type` may itself be a refined `{lo..<hi as
  base}`** (GitHub issue #100), e.g. `struct Name { idx: {0..<8 as
  usize}; }`. A read (`s.field`, including through `s: *Name`, an array
  element `arr[i].field`, or repeated reads of the same field) carries
  that proven range forward exactly like a refined local or parameter,
  usable directly as an array index or passed to an exact-match refined
  parameter with no runtime check. A write (`s.field = v`, a struct
  literal's positional field value, or an assignment through a pointer)
  is checked the same way as any other refined-typed target: an
  already-proven value or a compile-time constant that fits `{lo..<hi}`
  is accepted with no runtime check; an unproven runtime value is
  rejected at compile time (narrow it first, e.g. `if (v >= lo && v <
  hi) { s.field = v; }`); a compile-time constant that does NOT fit is a
  compile error, not silently truncated. A compile-time constant counts
  only when it has an exact value at the target's base: every literal and
  every intermediate step of its arithmetic must lie in the base's range
  (GitHub issue #956). `0 - 2 + 5` fits `{0..<4 as i32}` but is refused
  for `{0..<3 as u32}`, where `0 - 2` leaves the base; so is any constant
  whose literal is a 64-bit pattern above the signed range, such as
  `0xFFFFFFFFFFFFFFFF / 64`. Range propagation folds constant operands the
  same way, so such an operand derives no range.
  A direct field assignment to a refined `usize` can also use the affine
  path proof, on 32-bit and 64-bit targets alike (#1552). The right-hand side may use stable
  locals, constants, and addition, subtraction, or multiplication by a
  constant. Each intermediate operation must fit the machine width (at
  most 2^32 - 1 on a 32-bit target), and
  the target's lower and strict upper bounds must both follow from the
  path facts. An aliased load can be bound to an immutable scalar first.
  This proof emits no runtime check; its bounds and no-wrap claims use the
  existing Z3 replay.
- **`opaque struct Name;`** has no constructible value, fields, or size
  -- usable only behind a pointer. Intended for driver-owned state
  handles the application never inspects directly. Two distinct opaque
  types never unify with each other, even though both are represented
  identically (a bare pointer) at the LLVM level -- opaque handles are
  nominally typed, not structurally.

**`&&` and `||` short-circuit in left-to-right order.** `a && b` evaluates
`b` only when `a` is true; `a || b` evaluates `b` only when `a` is false.
The result is always a `bool`. `linux_user/logical_eval` counts calls in
all four left-operand cases. Use separate statements when both operations
must run regardless of the first result.

**An indexed place evaluates its base first.** `base[i]` evaluates `base`,
then `i`; `base[i] = e` evaluates `base`, `i`, then `e`, and then stores.
When `i` or `e` replaces a slice or pointer `base`, the access still goes
through the one `base` held at the start. `linux_user/index_base_order` runs
each form; `docs/MEMORY_MODEL.md` rules E1 to E3 are normative.

**The checks follow the same order.** The operands of a call, an operator, a
place, a literal or an assignment are checked from left to right, and an
operand counts as an immutable `let` made at its turn and used when the
operation runs, after the last operand (#2256). So these are compile errors:

- `g[p.n] = fill(&p)` when only `fill` initializes `p.n`: the index is read
  first.
- `use(q[give(o)..<8])` and `r.key = give(o)` when `q` and `r` depend on the
  owner `o`: it is gone when the slice is used or the store runs. The same
  holds for `f(o, give(o))` and `f(o, o)` with a `borrow` and then a `sink`
  parameter, and for a slice of a `guarded_ref` place whose guard a later
  argument gives up.
- `read(h, reap())` when `reap` invalidates the handle `h` and no live witness
  vouches for it.
- `finish(guard, f())` when `f` may not run under `guard`: a guard argument is
  held until the call starts, so the lock order, single-instance and IRQ rules
  apply to `f`.

A scalar that was copied out is not affected: `f(q.len, give(o))` is accepted.
Compute the later value in a `let` before the expression to have it run first.

The refinement checker uses the left operand's established condition while
checking a right operand that can run. For example, `i < 4 && arr[i] == 7`
proves the index is in range on the right-hand path, as does
`i >= 4 || arr[i] == 7` when the left operand is false. A conditional
right operand's affine or linear effects are joined with the path that
skips it; they do not count as effects on every path.

- **`packed`** removes inter-field padding: use for protocol headers and
  MMIO register maps where layout must match hardware/wire format
  exactly. **`packed be`** additionally auto-promotes eligible fields to
  `u16be`/`u32be` (see "Endian-Aware Integer Types" below) -- pure sugar,
  not a distinct mechanism.
- **A `packed` struct has alignment 1** unless it declares `align(N)`
  (GitHub issue #2160). A field at offset F of a place aligned to A is
  aligned to the largest power of two that divides both; the same holds for
  an element of an array field, with the element's size. That is the proven
  alignment, and it is worked out per target:
  - A field is read and written with its proven alignment. Below the
    alignment of its type this costs several accesses on riscv32 and in
    AArch64 code that an `!{mmu_off}` function reaches: bytes, for a word.
  - `&p.f`, `&p.a[i]`, an array field as a pointer, `p.a as []T` and
    `p.a[x..<y]` are compile errors when the proven alignment is below that
    of the type they give, since a `*T`, a `&T` and a `[]T` carry no doubt
    about their alignment. So is an atomic operation, which takes `&p.f`.
    Bytes can always be addressed. Copy the value, or declare `align(N)`.
  - An `io` field, and a field reached through `*io P`, is one access and
    must stay whole: a proven alignment below its type's is a compile error.
  - `align(N)` of the struct is a promise about every address the struct is
    used at. The compiler keeps it for variables, elements and fields. A cast
    of an address to `*P` makes it without a check, as a cast to `*u32`
    promises a multiple of 4. A header overlay cannot make it (see "Header
    overlays"). `align(N)` on one variable of the type proves nothing here.
- **`align(N)`** (N a power of two) aligns every variable, every element
  of a `[Name; K]` array, and every embedded field of that struct type to
  N bytes, with tail padding automatically appended so
  `sizeof(struct) % N == 0` (GitHub issue #362). The alignment
  PROPAGATES: a struct holding an N-aligned member is itself N-aligned,
  since otherwise placing IT at a smaller boundary would misalign that
  member. The same holds for a variant with an N-aligned payload and for a
  tuple with an N-aligned component (GitHub issue #2075). Use for DMA descriptor rings, cache-line-separated data, SIMD
  types.
  - **N can only raise alignment** (GitHub issue #1581): on a non-`packed`
    struct, an N below the alignment its fields need (the largest field
    alignment, including alignment inherited from an `align(M)` member)
    is a compile error at the declaration -- `struct 'S' declares
    align(N), below the M-byte alignment its fields need on this
    target`. It is checked per target, so `align(4)` on a struct holding
    a `usize` is accepted on riscv32 and rejected on aarch64. A `packed`
    struct's fields need alignment 1, so any N is accepted there.
  - Padding is materialized as explicit members **only for structs that
    ask for more alignment than their fields already have**. Everywhere
    else the compiler defers to the backend's own layout, which produces
    identical offsets. This is not an implementation detail: a struct's
    member list is what a by-value argument is lowered from, so
    materializing padding that changes nothing about offsets still
    changes how the struct is PASSED (`{u8, u32}` in two registers versus
    five, one per member with the pad bytes counted). Offsets are the
    contract; the member list is not.
- **A struct field of pointer type is rejected unless that pointer is
  already structurally incapable of forgery** (GitHub issue #240): `*T`,
  `*align(N) T`, or `*io T` is a compile error there unless `T` is an
  affine or linear opaque struct -- the one pointee kind that already
  unconditionally rejects arithmetic, indexing, dereference, and cast-
  away regardless of where the pointer value lives, so storing it in a
  field hides no more than storing it in a local already would. `*io T`
  used to be exempt, pending issue #316's MMIO scoping decision; #316
  extended this rule to `*io T` too (same reasoning: `*io T` supports
  the identical arithmetic/indexing as ordinary `*T`, so a `*io T` field
  can hide the same ownership hazard via a paired, unenforced length
  field). An ordinary raw-pointer field (`buf: *i32` alongside a
  separate, unenforced length field) is exactly the hazard this rejects
  -- use a slice (`[]T`, which bundles and enforces the length itself)
  or an owned array field instead. For individually named hardware
  registers previously grouped into one struct purely for cross-file
  type sharing, use separate module-level `*io`-qualified globals
  instead (the retired `examples/common_qemu/gic_regs.tkb`'s migration is the
  reference example). A single, large, OFFSET-CONSISTENT register block
  is unaffected either way: that is a `*io Struct` POINTER VARIABLE
  (`let regs: *io BigRegBlock = ...;`, see "MMIO / Volatile" below for
  its own already-checked field-offset access), not a struct field, and
  this rule only governs pointer types stored INSIDE another struct's
  fields.

## Definite Initialization (GitHub issue #203, stages 1 and 2)

The checker tracks, per function, which parts of a place may still be
uninitialized. It is a static, erased init state on storage (`init` or
`uninit`), the compile-time counterpart of `Place(T)`'s runtime Empty/Full,
and it changes no representation.

A tracked place splits into leaves. A scalar, pointer, slice, variant or
array is one leaf. A struct is the leaves of its fields plus one padding leaf
when its layout has bytes between or after its fields. A variant has a
padding leaf besides its own when some case leaves bytes of it unwritten: the
gap between tag and payload, and the payload of another case (GitHub issue
#2336). A variant without payloads has none. Tracked places are:

- a local declared without an initializer, including a fixed array: all of
  its leaves start `uninit`;
- a local initialized by a struct literal, and a local, a `mut` payload binder
  or a by-value parameter whose type is a struct or an array with padding:
  its fields are `init`, its padding `uninit`;
- a `borrow uninit` parameter (below): `uninit` on entry;
- a `scratch` global (below): `uninit` at the entry of every function.

Rules:

- Reading a place requires every field leaf under it to be `init` on every
  path to the read, as in C#'s definite assignment. Reading a whole struct
  value copies fields, so padding is not required, and neither does taking
  a typed address `&p`. Reinterpreting a place with `as` -- `p as []T`,
  `&p as *u8`, `&p as usize` -- or sub-slicing it `p[lo..<hi]` exposes its
  bytes and also requires its padding.
- Assigning a place makes every field leaf under it `init` and its padding
  `uninit`, whatever the value is: another place, a call result or a
  parameter (GitHub issues #2288, #1754). Copying a struct copies its fields,
  so a struct whose bytes are viewed is cleared first and then filled field by
  field. A field store never writes padding, and does not undo a clear, except
  that storing a variant leaves the padding of that variant `uninit`.
- A byte view (`p as []u8`, `p as []const u8`) of a struct or an array with
  padding is an error when the storage is no tracked place (GitHub issues
  #2416, #2481): nothing says there whether the padding was written. That is
  storage behind a `&T` or `&mut T` reference, `borrow init &S` included,
  behind a raw pointer, in an element of a slice, or in a global that is not
  `scratch`; `unsafe` does not lift the rule. Clear, fill and view a local
  struct in one function, or name the padding as a field, or declare the
  struct `packed`. A `borrow uninit` parameter is a tracked place, so its
  padding is known. `zero_fill`, the destination of `slice_copy` and a
  `borrow uninit` argument only write the bytes, so they accept such a view.
  A pointer, reference or slice that leads to a struct with padding, directly
  or through arrays (`*S`, `&S`, `[]S`, `*[S; N]`, `*[[S; N]; M]`), cannot be
  cast to a pointer to another element, also inside `unsafe` and also after the
  struct was cleared (GitHub issue #2564). A cast that keeps the element, such
  as `as *S` from `[]S` or from `*[S; N]`, is allowed. What stays unchecked is
  a pointer made from an integer, which includes the address of a struct taken
  as a `usize` and cast back: the cast needs `unsafe` unless the integer is a
  literal, every read through the pointer needs `unsafe`, and that `unsafe`
  asserts that the bytes read were written.
- An array or slice leaf that is `uninit` also carries the set of its
  elements known `init` (GitHub issue #954). A slice leaf is a pointer/length
  descriptor, so only a `borrow uninit` slice parameter, whose descriptor the
  caller supplies, has such elements; for a slice local, field or pointee
  field the descriptor itself is unwritten, and indexing it, storing through
  it, reading its `.len` or passing it or a sub-slice of it as an argument
  reads it (GitHub issue #1786). The set is a union of intervals
  `[lo, hi)` whose bounds are linear integer terms -- literals, `const`s,
  `sizeof`, immutable integer bindings and parameters, versioned mutable
  locals (below), `.len` of a slice binding, `+`, `-` and `*` by a constant. Reading element `P[j]` needs `j`
  in the set, reading or viewing `P[a..<b]` needs `[a, b)`, and reading the
  whole leaf needs `[0, len)`; once the set covers `[0, len)` the leaf is
  `init`. A binding that is assigned or whose address is taken is not a
  term. Each covering conclusion is also a z3 obligation (below).
- Writes that add intervals: an element store `P[j] = x` adds `[j, j+1)`;
  passing the view `P[a..<b]` to a `borrow uninit` parameter adds `[a, b)`
  (or what the callee's `ensures` states); `slice_copy(P[a..<b], src)` adds
  `[a, a + r)` when its result is bound to an immutable `r`; and a counted
  loop (GitHub issue #888, generalized by #954)

  ```takibi
  for i: usize in lo..<hi { ...; P[i] = e; ... }
  ```

  adds `[lo, hi)` after the loop when all of these hold: `P` is a view
  named by a variable and field chain with no index in it, or an alias (the
  same place on every iteration); `lo` and `hi` are linear terms; the store
  is a statement at the top level of the body (plain or `unsafe` blocks
  allowed, not under an `if`, `match` or inner loop) and indexes with the
  loop's own counter; and the body has no `return`, and no `break` or
  `continue` outside an inner loop. The counter is immutable, so iteration
  `k` stores element `k` for every `k` in `lo..<hi`. With `lo = 0` and `hi`
  the array's length the whole leaf becomes `init`. The body is checked
  against the state before the loop plus its own stores, so it may read the
  element it already stored in the same iteration and nothing later. Any
  other loop -- a `while`, a conditional store, an early exit -- leaves `P`
  as it was before the loop.
- An immutable binding of a slice view of a tracked leaf, `let v = P as []T`
  or `let v = P[a..<b]` (linear bounds; `T` the leaf's element type), is an
  alias: it reads nothing when bound, and each later use reads its own
  range of `P`.
- `zero_fill(dst)` stores zero over every byte of a writable slice or of a
  pointer's pointee, padding included, and makes what it cleared `init`. The
  target's type must accept all-zero bytes (GitHub issue #794): a refined
  range or singleton without 0, an exhaustive enum without a 0 case, a
  slice with a minimum length, a variant, a reference, a function pointer or
  an affine or linear handle anywhere in it is an error, with no `unsafe`
  escape -- initialize such a place with a value of its type.
  `assume_init(dst)` emits nothing and asserts the same inside `unsafe`; an
  `unsafe` region holding only `assume_init` calls is not a raw-authority
  assertion, and TRUSTED_BASE.md lists every such site.
- Passing `p`, `p as []T` or `&p` to a `borrow uninit` parameter makes `p`
  `init` after the call, padding included, unless explicit contracts replace
  that default. A pointer covers one pointee, so a pointer argument does this
  only when its pointee is `p` itself. The bare name of an array is a pointer
  to its first element: `f(a)` and `zero_fill(a)` make element 0 `init`,
  while `a as []T` and `&a` cover the array. A cast to a pointer of another
  type, `&s as *u8`, makes nothing `init` (GitHub issue #2342). A range in an
  `ensures` over an argument that has no elements here, such as the bytes of
  a struct, gives the caller no fact either; it is less than the whole place
  (GitHub issue #2283). An ordinary `&mut T` argument requires initialized fields
  and establishes no initialization fact. Output APIs use `borrow uninit`
  with checked contracts; a mutable reference alone is not an output contract.
- At an `if` or `match`, a leaf is `uninit` after the merge if it is `uninit`
  at the end of any arm that reaches the merge. A loop body may run no times,
  so what it initializes does not count after the loop. Padding that it
  leaves undefined does: that padding is `uninit` at the start of every
  iteration and after the loop (GitHub issue #2285). The right operand of
  `&&` or `||` may not run either, and the state after the expression is the
  merge of both ways (GitHub issue #2019).

`borrow init T` and `borrow uninit T` qualify a parameter. `init` states that
the argument is fully initialized; since every read already requires that,
it documents the contract (for example `copy_to_user`'s source). `uninit`
is an out parameter, as C#'s `out`: the callee may not read it before it
writes it. Without an explicit postcondition it must be fully `init` on
every return. An explicit postcondition can instead guarantee a prefix,
field-only storage, or an output only on a specified return outcome (below).

An `unsafe` raw-pointer cast of the address of a whole `borrow uninit`
output place, one of its inline fields, or a borrowed output slice may name
storage before it has been
initialized. This is address formation, not a pointee read, and establishes
no initialization fact. It does not permit a checked reference/byte-slice
view or traversal through an uninitialized pointer field. A raw initializer
must still establish its output contract; writes the checker cannot follow
require a separately audited `assume_init` after the writes. The pointer's
validity, bounds and unpublished-storage precondition remain trusted at this
explicit raw boundary.

Such a raw address also satisfies a callee's `requires init` on a raw pointer
parameter, whether it is passed directly or through a local (GitHub issue
#2996). The checker does not show that the callee reads only what was written;
the `unsafe` asserts it.

`scratch let mut g: T;` (or `private scratch let mut ...`) declares per-call
scratch storage. Whatever an earlier call left in it counts as stale, so
every function that touches it sees it `uninit` on entry and must zero-fill
or establish the requested initialized range before reading it or copying it
out. Scratch-array elements have separate initialization facts keyed by a
local selector binding and its field path, or by a constant index. Different
bindings are conservatively distinct. Rebinding or writing the selector,
consuming its owner, or passing that owner mutably invalidates dependent
facts. Exclusivity alone does not equate different slots or acquisitions.
A selector whose address the function takes, or a field read through a
pointer or reference, can move without being named, so each use of it is a
separate element (GitHub issue #1714).
Other selector expressions must first be bound to a local value.

```takibi
struct Pair { a: u8; b: u64; }
fn bad() -> u64 {
    let mut v: Pair;
    v.a = 9;
    return v.b;          // error: 'v.b' is uninitialized
}
fn bytes() -> usize {
    let mut v: Pair;
    v.a = 9; v.b = 1;
    return &v as usize;  // error: the padding of 'v' is uninitialized
}
fn view(s: borrow &Pair) -> usize {
    return (s as []const u8).len;  // error: 'Pair' has padding
}
fn fill(dst: borrow uninit []u8) { zero_fill(dst); }   // init on return
```

Local arrays declared without an initializer are tracked. Element stores
establish singleton intervals; checked output contracts and counted loops
can establish wider ranges. A counted loop needs a store on every normally
completing body path; a function return does not reach the post-loop read,
while an outer `break` or `continue` prevents this summary. Reads inside the
loop may use the preceding initialized prefix, not the current element
before its store. Initialization inference remains incomplete: an unproved
read is rejected even when the program could be safe. Path facts and loop
inference are described below; arbitrary alias equivalence is not inferred.

### Initialization contracts (GitHub issue #954)

For slice indexing, initialization-flow arithmetic can use the declared
unsigned refinement of an immutable, non-address-taken scalar parameter and
the slice type's minimum length. These are existing type premises, not runtime
assertions. A copy from a named global byte array retains its exact length
when converted to a byte slice; this does not initialize a destination suffix
beyond the copied range.

`init_links(p.next, p.head)` is an unconditional initialization contract on
an inline `usize` array and a `usize` head field of the same `borrow uninit`
record parameter. It states that following an in-range link reads initialized
storage. Bounds remain independently checked; the relation does not assert
acyclicity, allocation uniqueness or termination. A fully initialized array
satisfies it regardless of successor values. Any proved terminal value at or
above capacity ends traversal, rather than only capacity itself.

The current connection checks entry, exit and call boundaries. An empty
constructor can establish a constant terminal head without clearing the
array. It transfers only the initialized head and the linked relation, never
a whole-array or byte-view guarantee. Calls invalidate certificates before
applying their checked postconditions; body-derived write footprints can
preserve unaffected certificates without a new annotation. The summary
records inline field paths relative to reference parameters or named globals
and composes them through direct calls. It follows immutable aliases with
recoverable addresses; pointer arithmetic, mutable aliases, unknown calls and
recursive edges remain unproved. Array element writes conservatively affect
the whole array. Local scalar assignments have an empty external footprint.
Writes invalidate both overlapping link storage and overwritten scalar
certificate values, with every field below a value that is replaced. A write
through a reference also ends the certificates of what it may name. Calls use resolved targets, including overloads, and
argument evaluation is checked before any certificate is preserved.
Distinct reference parameters are not assumed disjoint: a write may invalidate
certificates rooted in other reference parameters or scratch globals. A
scalar-only call can mutate globals, so its signature alone proves no frame
property. Known global writes can preserve fresh local storage, but still
invalidate potentially aliasing reference parameters. Loading a global pointer
does not identify the storage it points to. Atomic loads and system-register
reads have no own memory writes according to the builtin instruction tables,
and neither have `min`, `max`, `i32_min`, `wrapping_mul_u32`,
`checked_add_usize`, `checked_mul_usize` and `src_loc`; argument effects still
apply. Every other `AtomicWord` operation writes the cell that it is given,
and nothing else: a certificate about other storage survives it, and one about
that storage does not. A raw atomic takes a bare address, which names no
storage, so its footprint is unknown. A cast of a number, or of a pointer, a
reference or a slice that is held in storage, names none of that storage: what
is written through it is unknown. This does not prove concurrent stability.
The checker can recover the named global array backing a returned slice when
all returns identify that same array and the accessor has a body-derived empty
write footprint. Immutable slice aliases and direct accessor wrappers retain
this origin. Element writes through the slice affect the whole backing array;
this does not prove that two slices of that array are disjoint. Mixed return
origins, mutable aliases, pointer casts and external accessors remain unknown.
Unknown write footprints discard all linked certificates.
A certified node permits a typed successor read,
while a store preserves the relation only when its successor is certified
for that same storage. Loop entry certificates are retained only when all
backedges preserve them; abrupt loop exits conservatively retain none.
This connection currently recognizes source-constant terminal expressions;
it does not re-evaluate a mutable arithmetic expression after assignment.

A function may state, after its signature and `where` clause, which elements
are `init` on entry and on return. `requires` and `ensures` are keywords.

```takibi
fn copy_from_user_span(range: borrow UserReadRange[process],
                       destination: borrow uninit []u8,
                       offset: usize, length: usize) -> bool
        ensures init(destination[offset..<offset + length]) if (result) { ... }

fn read(buf: borrow uninit []u8) -> ReadResult
        ensures match result { ReadResult::Read(n) => init(buf[0..<n]),
                               ReadResult::Eof => true, _ => true } { ... }

fn path_view(slot: borrow SyscallSlot[0]) -> [u8; 256..]
        requires init(syscall_scratch[slot.index].path_buffer) { ... }
```

- `init(P)` or `init(P[lo..<hi])` names a parameter, an inline field path
  of a tracked `borrow uninit` record parameter, or a field of a
  `scratch` global indexed by a held slot capability: `G[s.index].f...`
  where `s` is a parameter of a `linear struct` owner type. Any other
  global is an error: the slot's linear ownership is what keeps another
  function from changing the element between caller and callee. `lo` and
  `hi` are linear terms over the parameters, their `.len`, constants and
  `result` (for an integer result) or an arm's payload binder. Unsigned
  numerical fields of a returned record are also allowed: `result.count`
  or `counts.output_bytes` for a variant payload binder. Projections are
  one level deep for these returned numerical values. The body must relate the actual writes to the returned
  field value; caller facts use a stable record snapshot. A mutated record
  does not retain a prior field-based initialization guarantee.
- A plain contract can name the initialized prefix of a linear owner's
  byte view as `requires init(bytes(owner)[0..<count])` or
  `ensures init(bytes(owner)[0..<count])`. An ensures clause is checked against
  the body's writes and gives the caller that prefix when the call returns.
  The public accessor
  must borrow that owner and return a fixed byte range beginning at zero
  in one element of a region or in a region slot held in its field.
  The checker resolves
  the accessor and checks that projection against its body. It does not
  execute the contract expression. Each linear owner type can opt in with
  one such accessor. The endpoint uses the same linear terms as an ordinary
  slice contract. Initialization facts track the live owner
  through a direct immutable move and are discarded on consumption.
  Direct, checked helpers can establish the fact unconditionally or on
  specific Boolean or variant outcomes. A direct forwarding wrapper
  inherits the condition. A function value or external entry cannot
  erase the condition.
- A device RX accessor can declare
  `ensures init(result[0..<result.len])` for a readonly byte slice. Its
  body must project the registered byte view of one borrowed, indexed
  linear owner and clip it to that owner's private immutable extent.
  The owner has one constructor in an authorized device semantics file.
  The constructor must pair the result of a registered RX completion
  transition with the extent from the same completion boundary. The
  projection starts at zero for a reported payload extent or after the
  same constant header subtracted from a reported total extent. The
  latter clips a negative payload extent to zero and caps it at the
  declared maximum. Each owner has one certified projection. A direct
  readonly forwarding accessor through a field of the same borrowed
  owner preserves the contract, and a copy can use its initialized
  prefix only within that owner's live loan. The kernel caller policy
  confines each such constructor to one reviewed receiver per target.
  The reported extent, device completion, and cache visibility are
  premises of the device boundary.
- An indexed linear struct can preserve an initialized owner prefix through
  storage and moves. Declare the owner and the extent as distinct private
  fields and attach `requires init(bytes(owner)[0..<length])` after the
  field list. The owner field is an indexed linear owner with a checked
  byte accessor, and the extent field has type `usize`. Construct the
  struct in a local initializer. The checker verifies the extent against
  the owner's capacity and verifies initialization of the whole prefix
  before the initializer moves the owner. Both fields are fixed while
  packaged. To access the byte storage, move the owner field into a local.
  Reading the extent and moving the owner from the same packet, including
  after opening a variant payload from a `Place`, gives the extracted owner
  the prefix through that extent. The declaration and its checks have no
  runtime evaluation. Such packets cannot cross external function
  signatures.
- An entry can require initialized fields of a live region slot as
  `requires init_fields(region_slot_record(slot))`. The generated record
  accessor names the storage of the current `RegionSlot` parameter. The
  condition has no runtime evaluation. One slot specialization may opt in
  per program. Direct calls to its generated `region_give` also require
  the same fact. The existing generated `region_slot_zero` establishes
  it through the trusted slot address and write recipe. Allocation or
  reacquisition starts without the fact, and consumption ends it.
  Unknown writes through the slot or its direct aliases discard the fact.
  This condition covers the stored fields and carries no padding claim.
- Parameter field contracts can name nested inline fields, such as
  `init(pool.core.free_head)` or `init(pool.flags[0..<n])`. Field ranges
  require a fixed array; they cannot initialize a slice descriptor by
  claiming writes to the memory it would point at. Pointer fields cannot
  be traversed as inline storage. Only named fields/ranges become initialized;
  ordinary whole-record borrows still require all typed fields initialized.
  A whole nested-record `init` includes that record's padding.
- `init(P)` for a whole record includes its padding, both when checking the
  producer and when applying the guarantee. `init_fields(P)` instead names
  all recursively stored fields, excluding padding. It currently accepts
  a whole mutable-reference record parameter (including a borrowed or
  address-indexed reference), or a record array/slice parameter and ranges
  such as `init_fields(records[0..<n])`. A range initializes the typed
  fields of each covered element, not its padding. Typed aggregate element
  stores and `slice_copy` conservatively discard destination padding facts;
  `zero_fill` and audited `assume_init` cover both fields and padding. A
  parameter that is assigned a whole struct, or a variant with padding, needs
  `init_fields`: the default promise of `borrow uninit` includes padding.
  It works in `requires`, unconditional `ensures`, and bool/variant-conditional
  `ensures`. Parameters named by either predicate in a pre/postcondition must be
  `borrow uninit`, so the body tracks and checks their state. An unchecked
  postcondition on an ordinary reference cannot invent initialized padding.
  A call through a mutable record reference or writable record slice
  discards pre-call padding facts, because aggregate replacement may bring
  undefined padding. A field-only guarantee restores no padding; a subsequent
  byte view needs an explicit whole-byte guarantee. Readonly calls retain
  padding facts. This is conservative even for a field-only writer.
  The same holds for the facts that a binding of an earlier call's result
  keeps for a later `match` (GitHub issue #2286).
- A struct with padding that is stored where the text names no tracked place
  may land in any of them (GitHub issue #2287). A store through a reference,
  a pointer or a mutable slice, and a call that can store such a struct
  through an argument of that kind, make the padding of every place that it
  may reach `uninit`. A reference or a slice reaches a local whose type has
  the stored struct inside, and a scratch element or what a `borrow uninit`
  parameter refers to also when the stored struct has that type inside
  (GitHub issue #2442). A raw pointer reaches every tracked place, because a
  cast can change its type. A branch that may have made the store counts, as
  in every merge. An argument that names a tracked place or a part of it (`&v`,
  `&v[i]`, `&v.f`) affects that place only, and one that names a global
  affects none. A type without padding never does. A call also makes the
  padding of the `scratch` globals its body may write `uninit`; when its
  writes are not known, of all of them.
  This keeps typed field access usable without adding runtime zeroing just
  to satisfy a byte-complete contract.
- `ensures C` holds at every return. On a `borrow uninit` parameter it
  replaces the default "whole parameter `init` at every return". At a call
  it is applied to the arguments: the callee's element `k` of parameter `x`
  is element `off + k` of the view the caller passed for `x`.
- `ensures C if (result)` (or `result == true/false`) needs a `bool` result.
  The caller gets `C` in the branch of an `if` whose condition is the call
  itself or `call == true/false`, and in the callee a `return false` needs
  nothing, `return a == b` may use `a = b`, and `return g(...)` may use `g`'s
  own conditional ensures.
- `ensures match result { K(x) => C, ..., _ => C }` needs a variant result.
  The arms are checked like an ordinary match: every case once, or a `_`,
  which also stands once.
  Each arm means `tag == K and payload == x implies C`, which stays
  quantifier free. A `return K(e)` must show its arm's `C` with `x := e`;
  a `match g(...)` arm `K(x)` in the caller gets `C` with `x` the arm's
  binder.
- `requires C` is unconditional. It is shown at every call against the
  caller's state and assumed at the callee's entry. One meaning per type
  (GitHub issue #975, maintainer 2026-10-24): a plain `borrow T` is always
  wholly initialized, and partial state lives only in contracts, so a
  `requires` may name a parameter only if it is `borrow uninit` (anything
  else is an error). Such a parameter is initialized at entry exactly where
  `C` says, the body may read only there, it owes nothing at return unless
  an `ensures` names it, and a caller shows only `C` for that argument.
  When the clause's bounds are not terms at the call, the caller shows the
  whole argument's leaf instead. An argument that names no tracked place --
  a reference or pointer held in a value, a global, a call result, a
  sub-slice of a slice binding with bounds that are not terms -- is read like
  any other argument, so everything it views is initialized. A read never
  shows padding: for such an argument, `requires init` of a type that has
  padding is an error (`init_fields` asks only for the fields).
- A call result bound to an immutable `let` keeps the facts that depend on
  it: a `match` on the binding gets each arm's facts, and `return` of it
  meets an `ensures match result` arm by arm.
- `return g(...)` in a function with an unsigned integer result names
  `g`'s result as this function's `result`, so `g`'s `ensures` over its
  `result` meets this function's (GitHub issue #977).
- Coverage of `[a, b)` walks the known intervals from `a`: an interval
  `[lo, hi)` with `lo <= cur <= hi` moves `cur` to `hi`, each interval at
  most once, so a possibly empty prefix `[0, n)` chains into
  `[n, n + 1)`. This is the cursor shape (GitHub issue #977): a step
  `requires init(o[0..<at]) ensures init(o[0..<result])`, and a caller
  advances a cursor through it.

#### Versioned mutable locals (GitHub issue #978)

A `let mut` binding of an unsigned integer type whose address is never
taken is a term too, one atom per version. `let mut x = e` and every
`x = e` start a new version; a fact about an earlier version stays true
but no longer speaks of `x`. The new version equals `e` when `e` is a fact
side (below), and is the callee's `result` when `e` is a call, so
`offset = put(o, offset, b)` gets `put`'s `ensures` for the new offset.
Any other `e` (a sum, say) gives no fact. Where arms of an `if` or `match`
leave `x` at different versions, the merge gives `x` a fresh version and
restates each arm's facts for it before keeping the common ones.

A loop (`while`, `for`, `for ... in`) gives every versioned local its body
assigns one head version, and keeps as its invariant the intervals that
hold on entry (head version = entry version) and that every iteration
re-establishes (end-of-body version = head version). The candidates are
the intervals one iteration ends with and `[s, x)` for `s` 0 or an entry
interval's start; the set shrinks to a fixpoint. An interval that names a
binding made in the body, or the loop's own counter, is no candidate: the
name has another value in the next iteration (GitHub issue #2017). A body
that leaves an iteration by `break` or `continue` keeps none. Both checks of a kept interval are z3
obligations. After the loop the locals are at their head versions (with a
`while` condition false unless a `break` leaves that loop, GitHub issue
#1888), so

```takibi
let mut offset: usize = at;
for byte in text { offset = put_byte(output, offset, byte); }
return offset;   // init(output[0..<offset]) holds here
```

#### Path facts (GitHub issue #975)

Coverage may use linear facts that hold on the path, all quantifier free:

- an `if` condition in its then branch and its negation in the else branch
  (and after the `if` when the other branch cannot fall through); a `while`
  condition in its body; the right operand of `&&` (`||`) under the left
  one true (false); operands of a true `&&` or a false `||` are taken left
  to right;
- the comparisons `<`, `<=`, `>`, `>=`, `==` and, when false, `!=`, between
  sides that are a nonnegative constant, an immutable binding of an
  unsigned integer type (a parameter, `let`, payload binder or `for`
  counter), a view's `.len`, or `a - b` of such sides once the facts
  already show `b <= a`, or a versioned mutable local (its current
  version). Any other side (a sum, a signed value, a call) gives no fact, because its machine value may differ from
  its mathematical one;
- `for i in lo..<hi`: `lo <= i < hi` in the body, for such sides;
- `let x: usize = min(a, b)`: `x = min(a, b)`, or `x <= a` when only `a`
  is such a side.

A linear term of the body (an index, a sub-slice bound, an argument, a
returned value) stands for the machine value of its expression (#983):
a literal or constant leaf is a `usize` value at most 2^60 (so
`0xFFFFFFFFFFFFFFFF` is not read as -1), `a - b` is a term only when the
path facts show `b <= a`, and `a + b` or `k * a` only when they show the
result at most 2^60 or at most some other term's atom. A `u8`, `u16` or
`u32` operation must also fit its own width, taken from the operands as
written: `a + (200 - a) + 61` over `u8` wraps although `a` cancels (GitHub
issue #2018). Anything else is no
term, so its interval or equality is not recorded. A contract's own bounds
are mathematical over its atoms; their literal leaves read the same way.

A fact survives a merge only when every arm that falls through has it. A
sub-slice bound with an end that is not a linear term (`let s = v[0..<m]`
with `m` mutable) is an alias whose length is its own `.len`. When a read
is rejected, the message lists the path facts the checker had.

Every covering conclusion becomes a `; takibi-init-obligation v1` file under
`--facts rangeobl` (docs/RANGE_OBLIGATIONS.md), with the path facts
it used as assertions (a `min` as an `ite`): z3 re-checks the checker's
interval reasoning in QF_LIA, outside the trusted base, and a failed one
reports the uncovered element `k`. docs/VERIFICATION_DESIGN.md
records the design and its budget.

## Indexed Runtime Owners

The implemented Slice 1 subset supports first-class runtime owners whose
types retain erased static integer identities:

```takibi
private linear struct SlotLease[n: usize] {
    private idx: {0..<4 as usize} @ n;
}

fn slot_lease(idx: {0..<4 as usize} @ n) -> SlotLease[n] {
    let mut lease: SlotLease[n] = { idx };
    return lease;
}

fn slot_read(lease: borrow SlotLease[n]) -> i32 {
    return slots[lease.idx].value;
}

fn slot_unlease(lease: sink SlotLease[n]) {}
```

- A static parameter is declared in brackets on an `affine struct` or
  `linear struct`. Slice 1 supports primitive integer sorts only and requires
  at least one static parameter.
- `T @ n` is a runtime integer `T` with the compile-time equality "this
  value is `n`". It has exactly the same LLVM representation as `T` and
  preserves any refinement range already carried by `T`; for example,
  `{0..<4 as usize} @ n` proves both identity and array bounds.
- A cast cannot make a `T @ n` (GitHub issue #2352): `x as usize @ 3` is a
  compile error, because a cast does not compare the value with the index.
  Cast to `T`, and take the index from a value that has it, such as a
  parameter or a field declared with `@ n`.
- When `T` is a pointer or a reference (`&T`/`&mut T`, GitHub issue #347),
  `T @ place` instead relates that value to a static value of sort `addr`.
  It has the same representation as `T`; the address identity is
  checker-only, and `*p` reads and writes as through `T`. The annotation binds OUTSIDE the qualifier: `*T @ place`
  and `&mut T @ place` are "the pointer/reference to T, indexed by place",
  never a singleton stored behind it. Address singletons are used by the
  indexed lock guards described below, and by any API that ties a handle
  to the resource that minted it (see "Indexed Variants").
- `Name[n]` has the declared struct fields at runtime. Its static arguments
  do not add fields or ABI words. Unbound static names in function signatures
  are implicitly universally quantified and instantiated freshly per call.
- The name of a constant in a static argument means the constant's value, as in
  an array size (GitHub issue #2519): with `const SIZE: usize = 8;` the types
  `T[SIZE]` and `T[8]` are the same, and so are `usize @ SIZE` and `usize @ 8`,
  `T[k + SIZE]` and `T[k + 8]`, and the two sides of a `where` clause. The
  `const` comes earlier in the source; the name of one declared later is
  refused. The value must fit the sort of the static parameter. When an index
  does not match, the message names the constant beside the number.
- The name of a constant is refused where a declaration binds a static name: a
  declared static parameter, `exists`, and every name in a `protocol`, whose
  region count alone reads a constant.
- Integer literals have their literal static identity. Reusing one immutable
  runtime variable preserves one hidden rigid identity; two independent
  unknown runtime expressions receive distinct identities. Slice 1 does not
  equate computed expressions by arithmetic reasoning.
- An immutable integer binding keeps one static for its lifetime (GitHub
  issue #755): a `let` without `mut`, and a parameter the body never assigns
  or takes the address of. Every use of such a binding
  passed to a `usize @ k` parameter names the same `k`, so a
  `place_take(arr[i])` and a later `place_put(arr[i], v)` name the same
  element with a plain `i: usize`. A mutable local, and a parameter the body
  writes, get a fresh static at each use, because the value may change
  between them.
- The address of a place, `&s[i].m`, is one identity only while the path keeps
  naming the same storage. A pointer, reference or slice on the way counts like
  an index: when it is a mutable global, a field loaded from memory, or a local
  whose address was taken, each mention is a fresh identity. Bind the pointer to
  an immutable local first. An assignment to a name ends the identities below
  it, and one inside a loop ends them before the loop's condition and body
  (GitHub issues #2284 and #2291).
- Field projection substitutes actual static arguments for the declaration's
  formals. Thus `lease.idx` above retains both `{0..<4 as usize}` and the same
  `n`, so indexing emits no bounds trap under the trap-site rejection.
- `borrow Name[n]` is non-consuming and `sink Name[n]` is the designated
  terminal consumer. In Slice 1 both are runtime aggregate parameters passed
  by value; the mode changes ownership checking, not ABI representation.
- Moving a value transfers its affine/linear obligation. A borrowed owner
  cannot be returned or passed to a consuming parameter as a second owner.
  An owned call result must be bound, returned, or passed directly to an
  owning consumer; it cannot be discarded or borrowed as an untracked
  temporary. Indexed owners must be initialized, and assigning over a live
  one is rejected for both affine and linear kinds.
- `borrow` and `sink` may wrap only the complete parameter type, not a tuple
  component or another nested type. Owner fields are writable only through a
  mutable local or parameter, and singleton-typed fields can receive only the
  same static identity.
- `private` on the owner and private fields enforce smart construction and
  accessor APIs across source files. Casts cannot mint or launder indexed
  owners.
- Constructing an owner creates a new ownership obligation. Slice 1 does not
  require a pre-existing permission to do so, so a private constructor is part
  of the trusted implementation of an external-resource invariant. `linear`
  checks every value that was minted; by itself it does not prove that the
  declaring module never mints two `SlotLease[n]` values for the same `n`.
  A later erased-view/permission slice supplies that stronger constructor
  precondition.
- Until storage/place tracking is generalized, indexed owners may occur only
  as local values, parameters, returns, and components of value tuples. They
  cannot be addressed, cast, placed behind pointers, or stored in globals,
  fields, arrays, or slices.
- To prevent mutation through a widened pointer from invalidating an integer
  `T @ n`, singleton values cannot be addressed or placed in globals,
  ordinary struct fields, pointer targets, arrays, or slices. A direct field
  of an indexed owner is the supported persistent carrier in this slice. The
  outer pointer singleton spelled `*T @ place` is a pointer value, not a
  singleton stored behind that pointer.

Static address/enum sorts, explicit universal or existential syntax,
`where`/propositions, erased `view` values, mutable borrowing, and SMT/prover
integration are not part of Slice 1.

## Affine Values (Optional Ownership)

```
affine opaque struct Token;

fn make() -> *Token { ... }
fn inspect(t: borrow *Token) -> usize { ... }   // non-consuming
fn release(t: sink *Token) { ... }               // consuming, and the designated terminal consumer

fn good() {
    let t: *Token = make();
    inspect(t);      // OK: borrow does not consume
    inspect(t);       // OK: still not consumed, may be borrowed any number of times
    release(t);        // consumes t
    // release(t);     // would be a compile error: "affine value 't' was already consumed"
    // inspect(t);     // likewise, after release
}

fn may_drop() {
    let t: *Token = make(); // OK: affine permits weakening
}
```

`affine` has its standard structural meaning: **contraction is forbidden,
weakening is allowed**. A value may be moved at most once, but it may be
dropped without a terminal call. Use `linear`, not `affine`, when every
path must release, close, answer, or forward a resource.

The kind applies uniformly to opaque handles, indexed runtime-owner structs,
erased views, tuples, and variants. A tuple or variant takes the strongest
kind of any component/payload (`linear > affine > unrestricted`).

An opaque struct still has no fields or size. Real per-instance state cannot
live in `*Token`; a driver using that representation must keep it elsewhere.
Resources whose runtime identity matters use an indexed runtime owner such as
`SlotLease[n]`, `NetRxCpuOwned[desc]`, or `FatFile[file]`, whose private
runtime fields travel with the ownership permission.

`affine opaque struct Name;` marks pointers to that type (`*Name`) as
affine handles. It statically rejects use after move and double move while
allowing deliberate abandonment.

- A function parameter of plain affine-pointer type (`t: *Name`, no
  `borrow`/`sink`) **consumes** the argument: after such a call, using the
  same local variable/parameter again anywhere in the function (another
  call, a `return`, another consuming use) is a compile error ("affine
  value 'NAME' was already consumed"). A `return` of the affine value
  itself consumes it, exactly like passing it to a consuming parameter,
  when the function's own return type is affine.
- **`borrow T`** -- valid **only** as a function parameter type, where `T`
  is an affine/linear opaque pointer, indexed owner, or erased view. Calling through a
  `borrow *Name` parameter does **not** consume the argument, so it may
  be borrowed an unlimited number of times before (or without ever)
  being consumed. The `*Name` spelling shown here is the opaque-handle case.
- **`borrow mut T`** -- valid only for an affine/linear indexed runtime-owner
  parameter. It grants scoped exclusive mutation without consuming ownership.
  A call argument must be a bare mutable local/parameter; use
  `Case(mut owner)` for a variant payload. The same place cannot also occur in
  another argument of that call, and a shared-borrow parameter cannot be
  forwarded as mutable. The scope ends when the direct call returns.
- **`sink T`** -- has the same parameter-only/kinded-type restriction.
  Unlike `borrow`, it consumes at the call site. For affine values it is
  an explicit API marker for terminal intent; for linear values it also
  exempts the callee from forwarding the received obligation.
- **Weakening**: affine locals and plain affine parameters may leave scope
  unused. An initializer-free affine declaration obeys construction visibility:
  outside its defining file it cannot construct a private ownership-bearing
  representation. This includes indexed owners with private fields, private
  affine/linear opaque handles and private erased views, and values containing
  them by value (including tuples and variant payloads). The checker uses final
  inferred binding types after generic substitution, with distinct identities
  for shadowed declarations. Unsafe does not bypass this boundary.
  Zero-initialized globals construct only a variant's first case; an empty
  Place field therefore does not construct its absent payload. Ordinary private
  structs, ordinary indirection and permitted same-file defaults remain legal.
  Affine values obtained from constructors may still be dropped. This checks
  construction visibility, not initialized contents or the validity/liveness of
  an address supplied by a mint. Assigning over a live
  affine value drops it; assigning to a binding whose prior value was moved
  reinitializes that binding. None of these permissions allow a moved value
  to be read or moved again.
- **Bit opacity**: an ownership-bearing value cannot be cast to an integer,
  pointer, or any other type, including inside `unsafe`. A cast would
  detach its permission from resource tracking. Fallible ownership uses a
  closed variant instead of a null sentinel.
- **Loops** have no rule of their own. The state of an owner is followed
  along every path, also from the end of the body to its start, so a value
  that one turn consumed is gone in the next one ("was already consumed here,
  in an earlier turn of a loop"). A value declared outside of the loop may be
  consumed in the body when the loop is then left, by `break` or `return`, or
  when the body stores a new value before the next turn (`t = step(t);`).
- **Guards in loops** keep a stricter rule for now: a value that a lock, IRQ,
  `preempt_off` or witness rule asks for (a type that a function with
  `lock_guard_*` or `irq_masking_guard` returns, for example) and that was
  declared outside of a loop cannot be consumed in its body, unless the body
  stores a new one in the same turn.
- **Runtime-cardinality transactions**: a loop that acquires an unknown
  number of homogeneous resources can keep one linear transaction value
  whose ordinary runtime fields describe the acquired prefix. A step consumes
  that value and returns `(status, replacement_transaction)`; tuple
  destructuring followed by reassignment carries the one obligation through
  the next iteration. Every failure path must consume it with rollback, and
  the successful exit must consume it with commit. This proves that cleanup
  cannot be omitted without placing one linear value in an array or field.
  The transaction implementation remains responsible for making its runtime
  prefix agree with the resources it acquired.
- **`if`/`else` and `match`**: moving an affine handle in only one branch
  is allowed because the other branch may weaken it. After the branch, the
  value is conservatively treated as "possibly consumed", so a later use is
  rejected even on the runtime path that did not move it.
  A branch/arm that always `return`s on every one of its own paths is
  excluded from this union: it can never reach the code after the
  enclosing `if`/`match`, so what it consumed does not carry forward.
  This is what lets `if (cond) { release(t); return -1; } return
  release(t);` compile with no `else` needed -- the two `release(t)`
  calls are on mutually exclusive paths, and the checker can now see
  that syntactically (`Return`, an `If` where both branches return, a
  `Match` where every arm returns, and `Block` are recognized as
  terminating; anything else, including loops, conservatively is not,
  falling back to the plain union above).
- **Deliberately restricted, not a general place/borrow checker**: current
  flow tracking is function-local. Indexed owners and variants therefore
  remain direct locals, parameters, and results rather than values stored
  in globals, arrays, or arbitrary nested places.
- **Struct-field tracking (OWNERSHIP_KERNEL.md Stage 3a, GitHub issue
  #89 Hurdle 3)**: `h.t` -- one level of field projection through a bare
  local/parameter `h` -- is tracked exactly like a bare variable would
  be, when `h`'s field `t` has an affine pointer type. This closes a real
  hole: before Stage 3a, storing an affine handle in a struct field was
  legal but completely untracked (double-consuming the same field
  compiled with no error). A field of a field (`h.a.b`) is tracked the same
  way.
- **An owner is not moved out of other memory** (GitHub issue #2104). Reading
  an affine value out of a global, an array or slice element, or a place
  behind a reference or a pointer is an error, and so is a copy of a whole
  struct that holds one: nothing would remember that the value is gone, and a
  second read would give the same owner again. Such a value can be stored
  there, lent to a `borrow` parameter, and dropped by a later store. To take it
  out again, keep it in a local or in a field of a local.
  Two different local variables of the same struct type are always
  distinct paths (keyed by name, not a resolved address). LINEAR fields
  stay banned outright (see "Linear Opaque Structs" below) -- extending
  linear's all-paths guarantee through fields is a larger future step.

## Linear Opaque Structs (Obligations)

```
linear opaque struct PendingEvent;
```

The stronger sibling of `affine` (OWNERSHIP_KERNEL.md Stage 1, GitHub
issue #117): a linear value is an obligation that must be consumed
**exactly once on every control-flow path**. Use linear when dropping the
value must be impossible. Current runtime-owner examples include
`NetRxCpuOwned[desc]` and `FatFile`; `PendingTcpEvent`, `MutexGuard`, and
`KGuard` use the erased linear-view representation described below.

Consumption events are the same three as affine (pass as a plain
non-`borrow` argument, pass to `sink`, return it), and `borrow`/`sink`
parameter modes work identically. Everything else is stricter:

- **All-paths consumption**: at every scope end, branch merges use
  intersection, not union -- `if (c) { discharge(t); }` with no `else`
  discharge is a compile error ("consumed on some paths but not on every
  path"). Consuming differently per branch/arm is fine; every branch/arm
  must consume.
- **Early exits**: a linear value that goes out of scope at a `return`,
  `break`, or `continue` must be consumed before it. A `break` may be taken
  while a value from outside of the loop is held, if it is consumed after the
  loop.
- **Calls that do not return**: a linear value may be held only at a call of a
  declared stop of the kernel (`!{noreturn, kernel_stop}`). At any other
  `noreturn` call, and at a loop that no path leaves, it must be consumed
  first.
- **Unreachable code**, such as what follows a call that does not return, is
  not judged.
- **No cast-away**: as for affine, casting a linear value to anything
  (`t as usize`, `t as *Other`) is a compile error with no `unsafe`
  escape. Minting an opaque handle
  (integer -> `*L`) follows affine's existing rules (literals fine,
  computed values need `unsafe`) and may be restricted to a private
  declaring file.
- **No storage**: a linear value cannot be stored into a struct field,
  array/slice element, global, or through a pointer, and `&t` is
  rejected -- all of these would escape the function-local tracking
  (later place/storage work may lift selected cases).
- **No silent overwrite**: assigning over a linear variable whose
  obligation is undischarged is a compile error; the self-transform
  idiom `t = transform(t);` stays legal because the right-hand side
  consumes the old obligation first. A linear `let` must be initialized
  at its declaration. Once discharged, a mutable binding may be
  reinitialized with a fresh linear value.
- **Plain linear parameters** promise consumption on every path of the
  callee (the signature is a binary contract: `borrow` = never consumes,
  plain/`sink` = always consumes; "conditionally consumes" is
  deliberately inexpressible).

Matching a linear variant consumes the outer package and creates a fresh
obligation for the selected payload. That payload must be discharged in its
arm. See `linux_user/linear_obligation` (positive) and
the retired `examples/linear_never_consumed`, `linear_branch_missed`,
`linear_cast_discard`, `linear_overwrite`, and
`variant_linear_payload_missed` (compile-error companions).

## Erased Affine/Linear Views (Takibi Core Slices 2, 6, and finite-state dispatch)

An erased view is a compile-time permission or obligation with no runtime
payload:

```
private linear view PendingEvent;

fn accept_event() -> PendingEvent {
    return view PendingEvent;
}

fn inspect_event(p: borrow PendingEvent) {}  // non-consuming
fn finish_event(p: sink PendingEvent) {}     // terminal consumer

fn dispatch() {
    let pending: PendingEvent = accept_event();
    inspect_event(pending);
    finish_event(pending);
}
```

Slice 2 introduced non-indexed `affine view Name;` and `linear view Name;`.
`view Name` explicitly mints a value. If the declaration is `private`, only
expressions in the declaring file may mint it; other files may name, receive,
borrow, forward, and sink it. A non-private view can be minted wherever it is
visible. Minting is a trusted assertion: the compiler checks the subsequent
affine/linear flow, not whether an external event really occurred. It needs
`unsafe` when the type is an authority to access memory ("Making an authority").

Slice 6 adds integer-indexed views and universal view change:

```takibi
private linear view SlotWrite[slot: usize, state: u8];

fn begin(index: {0..<2 as usize} @ slot) -> SlotWrite[slot, 0] {
    return view SlotWrite[slot, 0];
}

fn write(permission: sink SlotWrite[slot, 0],
         index: {0..<2 as usize} @ slot,
         value: u8) -> SlotWrite[slot, 1] {
    slots[index] = value;
    return view SlotWrite[slot, 1];
}
```

Static parameters may use a primitive integer sort, an exhaustive enum, or
the checker-only `addr` sort. Enum constants are qualified, for example
`TcpConn[conn, TcpState::Listen]`; a non-exhaustive enum cannot be a finite
static sort. Enum static terms are nominal, so cases from two enum types do
not unify merely because their runtime discriminants are equal. Static names
in a function signature are implicitly
universally quantified and instantiated freshly at each call. The example's
one `slot` therefore ties the erased permission to the runtime singleton
index without a separate proof argument. Arity, literal range, static sort,
identity, and state are checked; `SlotWrite[0, 0]` cannot authorize an access
through index 1 or enter a transition requiring state 1. `view Name[args]`
is the indexed mint expression. A declaration with static parameters cannot
be named or minted without all of its arguments.

Views use the same resource-flow rules as other kinded values. A plain
parameter takes ownership, `borrow` does not consume, `sink` is a terminal
consumer, and returning a view moves it to the caller. A `linear view` must be
consumed exactly once on every path, including early exits. A function whose
result is a view must explicitly return on every path. A producing call cannot
be used as a discarded expression. An `affine view` may be weakened but may
not be used after it has been moved.

A `sink` parameter ends a linear value only in the file that declares the
value's type (struct, owned struct, opaque handle, view or variant). In any
other file a `sink` parameter of a linear type keeps the all-path obligation:
the function must pass the value on, so it reaches an end the declaring file
wrote (GitHub issue #1693, maintainer D70 (b)).

The representation rule is strict:

- a view has no fields, size, alignment, address, null value, or integer/pointer
  cast;
- it cannot appear in a global, struct field, array, slice, tuple, pointer, or
  function-pointer type, nor be stored indirectly;
- direct local bindings, direct function parameters, and direct function
  results are the supported positions;
- LLVM omits view parameters and their call operands, lowers a view result to
  `void`, and allocates no local or debug storage for a view.

Thus `fn f(p: sink PendingEvent, n: i32) -> PendingEvent` has runtime ABI
`void f(i32)`. Source evaluation order and runtime side effects of calls are
preserved even when their view inputs/results erase.

`MutexGuard` and `KGuard` are address-indexed linear views. Their lock pointers
remain explicit runtime arguments, while lock/unlock balance and pointer
identity are checked in Delta/Phi without a forged null pointer, runtime
guard result, guard parameter, alloca, or debug value:

```takibi
private linear view MutexGuard[lock: addr];

fn mutex_lock(m: *i32 @ lock) -> MutexGuard[lock] !{may_block} {
    sem_wait(m);
    return view MutexGuard[lock];
}

fn mutex_unlock(g: sink MutexGuard[lock], m: *i32 @ lock) {
    sem_post(m);
}
```

For pointer types, `T @ lock` is an erased address identity rather than an
integer-value equality. At a call site the first address slice recognizes
these stable syntactic forms:

- repeated `&name` and `&name.field...` expressions in one function share a
  rigid identity;
- repeated use of one immutable pointer binding shares that binding's hidden
  identity;
- different syntactic paths are different identities. The checker does not
  resolve aliases, dereferences, indices, or pointer arithmetic back to an
  original place;
- assigning a base binding invalidates identities for its field projections.
  Taking the address of a pointer binding does the same because a callee may
  rebind it through the resulting pointer-to-pointer;
- unsupported pointer expressions receive a fresh identity, so failure to
  prove equality is conservative rather than an alias claim.

The singleton annotation and `addr` term erase. Both lock and unlock retain
one ordinary runtime pointer, and the guard contributes no ABI operand or
result. The retired `examples/mutex_guard_identity_wrong` demonstrates rejection of a
guard acquired from one mutex and passed with another.

An erased view travels only on its own: as a parameter, a return value, or
a variant payload. It cannot be a tuple element ("an erased view cannot be
stored in a runtime tuple") or a struct field ("cannot hold a nested erased
view"), so a function cannot return a view together with a linear value.
The current pattern is to park the linear value where both sides can name
it and return only the view. `net_transmit_keep` (kernel/drivers/net,
GitHub issue #740) parks the sent packet in its pool slot's place and
returns `NetTxKeep::Kept(NetRxCanAcquire)`. The caller names the slot
beforehand (`net_tx_keep_slot`) and later takes the owner out with
`net_packet_kept_claim(slot)`, which returns it, or `None` if the slot
holds no kept packet.

An indexed view may be the direct body of an outermost variant-payload
`exists`. A closed variant can therefore retain a runtime state tag while
each case carries an erased, state-specific permission:

```takibi
enum TcpState: u8 { Listen; SynRcvd; }
linear view TcpConn[conn: usize, state: TcpState];

variant TcpConnDispatch {
    Listen(exists conn: usize. TcpConn[conn, TcpState::Listen]);
    SynRcvd(exists conn: usize. TcpConn[conn, TcpState::SynRcvd]);
}
```

Matching consumes the dispatch package and opens a fresh connection identity
with the case's exact static state. Every arm must preserve, transition, or
sink that linear view. The variant's tag remains at runtime; the existential
binder, view payload, connection identity, and enum static state all erase.
The HTTP server's private `tcp_conn_dispatch` is the exhaustive bridge from
its runtime `ConnState` byte into this package. `linux_user/tcp_conn_view` is
the focused executable state-dispatch fixture;
`tcp_conn_state_wrong` and `tcp_conn_dispatch_missed_wrong` fix the state and
all-path obligation failures.

Explicit `forall`, direct/general existential types outside variant payloads,
propositions, and solver discharge are not implemented. See
the retired `examples/common/http_conn_state.tkb` for the non-indexed
`PendingTcpEvent` use and `linux_user/indexed_view` for integer-indexed view
change.

### Checked projected locks

A checked projected lock associates the existing pin of a linear owner with
an exclusive hold. The hold is erased. It has no representation in the
owner, in a case carrying the owner, or in the calling convention.

```takibi
struct no_copy RecordMutex {
    private word: AtomicWord lockword(0, 1);
}
struct Record { mutex: RecordMutex; }
linear struct HeldRecord[pool: addr, record: usize] {
    private pin: RegionPin(Record)[pool, record]
        owns_lock(region_pin_record, mutex);
}
```

A lockword is a private AtomicWord member of a no_copy plain struct. Its
distinct literals specify the free and held states. The form
`lockword(0, owner)` instead makes every word other than free a held one,
so the word can name its holder and carry flags beside it (the TaskMutex
owner word). The free value of this form must be 0. Each written value must
fit the target's word. A linear owner can
declare one private pin field with owns_lock. The named generated pin
projector must resolve to the field's RegionPin specialization. The
projected member must have a declared lockword. The declaration relies on
the existing generated projection and pin-to-address correspondence.

A function with one lock pointer parameter and no value result can declare
acquires(parameter) or releases(parameter) alongside the locks effect. The
checker resolves its body and direct forwarding calls. Every normal path
returning from acquire must establish the hold. Only a successful Acquire
or AcqRel compare-exchange from the declared free value to the declared held
value establishes it. Failure and polling loads establish no hold. A
release requires a hold on entry and must discharge it on every normal
return with a Release store of the free value to that same cell.

In the owner form the acquiring compare-exchange writes either a nonzero
literal or a local or literal value or-ed with a nonzero literal, so the
word it writes cannot be the free one. The release may instead be a
successful AcqRel compare-exchange from a local value to free; its failure
keeps the hold. A function that holds nothing may compare-exchange the
cell from a local value `v` to `v | k` for a nonzero literal `k`, which
sets a flag and establishes no hold on either outcome. That `v` was a held
word, so the flag is not written into a free one, is the caller's
obligation. The checked functions may also bind locals, assign them, match
and evaluate arithmetic, and call functions that are not handed the cell;
such a call leaves the hold unchanged. The cell itself cannot be copied,
cast or bound to a local. Other parameters besides the lock pointer are
allowed. Ordinary
rank effects, such as acquires_lock_30_connection, remain independent.

At a call to such a function the address must be the declared lock
projection of a live local pin. The fact is tied to that pin binding, the resolved projector, and the
exact lock member. Constructing the declared linear owner moves the fact into the
owner along with the pin. A direct factory that constructs the owner from a
sink pin and returns it inherits the same input requirement. Ordinary moves,
returns and variant payload transfers of the owner retain its obligation.
Moving its pin field into a local binding exposes the obligation again. A
bare pin with that obligation cannot escape or be consumed before transfer
into an owner or release of the same lock. A borrowed pin can be used by
resolved borrowing calls without transferring the obligation.

Replacing or addressing the protected pin field is rejected. The
projected lock address can only be taken for a checked transition. Unknown
transfers cannot erase the contract. A foreign declaration cannot carry the protected owner, its generated pin
specialization, the projected record, or an aggregate or reference
carrying any of them. Lock transitions,
charged factories, and functions whose type carries these protected values
cannot be used as function values in this slice. Branches must agree on the outstanding
bare-pin obligations at a join.

This slice checks direct forwarding, the test-and-test-and-set loop, and the
normal control-flow paths of the projected owner. There is no implicit
unlock. A handler does not inherit the interrupted function's local
obligation. The machine lock instructions, scheduler, pool and explicit raw
authority retain their existing trust boundaries. Initializing an unpublished
slot still uses its existing trusted zeroing. Unrelated uses of the mutex
type keep their ordinary locking rules.

## Closed Variants and Existential Owners (Takibi Core Slice 3)

`variant` declares a closed tagged sum. Unlike a numeric `enum`, it may
carry a payload and its value is represented by a runtime tag plus runtime
payload storage:

```
variant FatOpenResult {
    Error(i32);
    Opened(exists file: usize. FatFile[file]);
}

fn consume(result: FatOpenResult) -> i32 {
    match result {
        FatOpenResult::Error(err) => { return err; }
        FatOpenResult::Opened(file) => {
            fat_close(file);
            return 0;
        }
    }
}
```

A case has either no payload or exactly one directly supported payload.
An unrestricted ordinary concrete struct may be copied as a payload. A tuple
may be used as that one payload, including a linear tuple of indexed owners;
this is the aggregate-owner-transfer form used by the VM scheduler. A plain
variant (below) may be the whole payload. Arrays, other nested variants, and
structs containing affine/linear fields are still rejected. Construct a case with `Name::Case` or
`Name::Case(expr)`. A payload-bearing arm must either bind its payload or
explicitly ignore it with `Case(_)`; a payload-less arm must do neither. A
named payload binding remains valid even when its body does not reference the
name; Takibi does not otherwise diagnose unused local bindings. `Case(_)`
provides a clearer opt-in spelling without introducing a variant-only unused
variable rule. `mut _` is rejected because an ignored value cannot be mutated.
Ignoring a linear payload is also rejected: `_` does not discharge an
exactly-once obligation. A closed match
without a whole-arm `_` must cover every case; duplicate cases are rejected.
A whole-arm wildcard is allowed for unrestricted or affine variants, but not
for a linear variant because it could hide a mandatory payload obligation.

To bind one payload and handle the other cases without repeating its type,
write `let Name::Case(value) = expression else { arms };`. The successful
case binds `value` in the enclosing scope. Every arm in `else` must end in
`return`, `break`, or `continue`; the ordinary match exhaustiveness and
payload-consumption rules still apply. A failure arm that exits the loop does
not contribute ownership state to the successful binding; each iteration
produces a fresh payload. Consumption and handle invalidation on a loop-exit
path still reach the matching loop boundary, even when they do not reach the
statements after that branch. Values produced before `break` or `continue`
must still be consumed before that exit. `let mut` also works. For example:

```takibi
let PageAllocResult::Allocated(page) = page_alloc() else {
    PageAllocResult::OutOfMemory => { return CreateResult::OutOfMemory; }
};
```

An `else` wildcard follows the ordinary match rule above, so it cannot hide
a linear payload. Name every remaining case of a linear variant explicitly.
The payload's existential identity is inferred from its variant case.

A function returning a variant must explicitly return one on every
control-flow path; there is no implicit zero/default package.

Prefix a declaration with `must_use` when dropping the whole outcome must be
a compile error:

```
must_use variant FatIoResult {
    Ok;
    Err(i32);
}
```

Every produced value of a `must_use variant` must be matched, returned, or
moved into another directly tracked binding or parameter on every control-flow
path. A discarded call result, an unmatched local at scope exit, handling on
only one branch, overwriting a pending result, and reusing an already handled
result are compile errors. A function parameter of this type carries the same
all-path obligation. This policy is checker-only and does not change the
variant's runtime representation or claim that the status owns a linear
runtime resource; payload kind and ownership continue to follow the ordinary
rules below. Matching (including a wildcard arm where otherwise permitted)
counts as handling the outer result.

The variant's kind is the strongest kind among its payloads. Matching a
kinded variant consumes the package. The selected payload then becomes a new
arm-local value with the same affine/linear rules as if it had been returned
directly. In particular, every arm that opens a linear payload must consume
it on every path. A payload binder is immutable by default; write
`Case(mut payload)` when it must be passed to `borrow mut`.

An existential payload hides a static identity while retaining its runtime
owner:

```
private linear struct NetRxCpuOwned[desc: usize] {
    private index: {0..<8 as usize} @ desc;
    private len: i32;
}

private affine view NetRxCanAcquire;

variant NetInitResult {
    Failed;
    Ready(NetRxCanAcquire);
}

variant NetRxAcquire {
    None(NetRxCanAcquire);
    Acquired(exists desc: usize. NetRxCpuOwned[desc]);
}

fn net_rx_acquire(ready: sink NetRxCanAcquire) -> NetRxAcquire;
```

Several identities may be hidden by nested outer binders when one payload
transfers a tuple of owners:

```takibi
variant SchedulerVmState {
    Empty;
    Running(exists core: usize. exists a: usize. exists b: usize.
            (CpuLease[core], VmLease[a], VmLease[b]));
}
```

All `exists` binders erase. Matching opens every binder as a distinct rigid
identity, then binds the tuple as one linear value. Destructuring consumes the
tuple and creates one obligation per linear component; every component must be
consumed on every path. Existentials remain restricted to variant payloads.

Constructing `Acquired(owner)` packages the owner's static index without
adding runtime data. Matching `Acquired(frame)` opens the package with a
fresh rigid identity known only through `frame`'s inferred
`NetRxCpuOwned[desc]` type. Accessors can use that identity implicitly:

```
fn net_rx_len(frame: borrow NetRxCpuOwned[desc]) -> i32 {
    return frame.len;
}

fn net_rx_release(frame: sink NetRxCpuOwned[desc]) -> NetRxCanAcquire { ... }

private linear struct NetTxInFlight[desc: usize] {
    private index: {0..<8 as usize} @ desc;
    // Backends may retain additional completion state, such as a TX slot.
    private tx_index: isize;
}

fn net_transmit(frame: sink NetRxCpuOwned[desc], len: i32)
    -> NetTxInFlight[desc] { ... }
fn net_tx_complete(in_flight: sink NetTxInFlight[desc])
    -> NetRxCanAcquire !{may_block} { ... }
```

The two current Ethernet backends intentionally allow one CPU-owned RX frame
at a time. Successful initialization creates the private affine
`NetRxCanAcquire` permission. `net_rx_acquire` consumes it: `None` returns a
replacement, while `Acquired` replaces it with the linear descriptor owner;
only `net_rx_release`, or TX completion after consuming that owner, restores
the permission. The
permission is affine because abandoning future acquisition is safe, but it
cannot be copied or reused after move. The owner is linear because returning
an active descriptor to DMA is mandatory. This prevents duplicate owner
minting; the added permit contributes no runtime payload to either result
variant. A private runtime initialization flag supplies the trusted base case:
on the current single-threaded boot path, only the first successful `net_init`
can mint the initial permission. Failed device discovery or link setup leaves
the flag clear and may be retried. Concurrent initialization is not guaranteed
without a future atomic/lock invariant.

`net_transmit` consumes the RX owner and returns immediately with a distinct
`NetTxInFlight[desc]` owner. QEMU transmits the in-place reply and therefore
keeps the RX descriptor until completion. STM32 copies the reply to a
dedicated TX buffer and re-posts the RX descriptor before starting TX, which
lets RX DMA absorb new traffic while TX is in flight. In both backends a
caller can no longer satisfy the API with an unrelated raw pointer or release
the consumed owner. `net_tx_complete` consumes the in-flight owner, waits for
the retained TX descriptor, re-posts the RX descriptor on QEMU, and restores
the acquisition permission. Under the current ABI the static `desc` erases.
STM32 retains its selected TX descriptor index, while QEMU's fixed descriptor
zero needs only the RX index. The current examples complete directly after
starting TX, but there is a real interval after `net_transmit` returns in
which only the in-flight owner exists.

The slice returned by `net_rx_frame` is separately tied to `desc` by its
region-annotated return type. Consuming the RX owner, whether for release or
TX start, invalidates later use of that slice in the caller.

The parameters of a function, the fields of a struct and the cases of an
enum have different names.

A value made in a loop body, by a `let`, a binder or an opened package, is a
new one in every iteration, so its identity may not occur in the type of a
binding declared outside that loop (GitHub issue #2084). Declare the binding
in the body, or give it a type with an `exists`.

Two independently opened packages receive distinct identities. They cannot
be passed to a function requiring the same static index merely because their
runtime values happen to be equal. This is the B1/Core property that an
index hidden at an API boundary can later constrain refinement and ownership
operations without threading a loose runtime index through call sites.

### Runtime representation

The current Slice 3 ABI is explicit but provisional:

- the first field is an `i32` case tag, numbered in declaration order;
- each runtime-bearing case contributes one typed aggregate field, also in
  declaration order;
- payload-less cases, erased-view payloads, and existential erased-view
  payloads contribute no field;
- an `exists` binder is erased, but its indexed owner's ordinary runtime
  fields remain;
- normal target alignment and padding apply, and `sizeof(VariantName)`
  observes this layout. A payload whose struct declares `align(N)` is placed
  at a multiple of N, and the variant is itself N-aligned, as a struct that
  holds such a member is (GitHub issue #2075).

For example, `NetRxAcquire` retains the tag plus
`NetRxCpuOwned`'s `{index, len}` runtime aggregate; `desc`, the singleton
equality, range proof, and linear obligation have no separate runtime field.
A variant whose only payload is an erased view lowers to the tag alone, so
`NetInitResult` is tag-only and `NetRxAcquire::None` adds no payload field.
The layout above is the in-memory form. Between Takibi functions, a variant
in which at least two cases carry a runtime payload, each a single integer,
`bool` or pointer, is passed and returned as `{ i32 tag, payload }`: the
active case's payload, zero-extended to 32 bits, or to 64 when any payload
is a pointer or wider than 32 bits. That is two registers however many cases
there are. `extern fn` declarations and `--external-entry` functions keep
the aggregate form, which LLVM passes one register per scalar field, and a
function that does cannot be used as a function value. The debug sidecar's
`return_abi` names the first form `tag_payload` (GitHub issue #897).

Any by-value parameter whose runtime type holds an array, at any depth (a
struct with a `[u8; 24]` field, a variant with such a payload, an array
itself), is passed between Takibi functions as the address of a copy the
caller makes on its own stack; the callee uses that copy as the parameter's
storage. Semantics are those of a by-value copy: the callee's writes never
reach the caller's value. `extern fn` declarations and `--external-entry`
functions keep the aggregate form, and a function that does cannot be used
as a function value (GitHub issue #943).

A result whose runtime type holds an array is returned the same way in
reverse: the caller passes the address of a result slot on its own stack as
a hidden first argument (LLVM `sret`, `x8` on AArch64) and the function
returns nothing in registers; the debug sidecar describes such a variant's
`return_abi` as `indirect` through `x8`. `extern fn` and `--external-entry`
functions keep the aggregate result (GitHub issue #962). Copies of values
that hold an array -- assignment, a returned or constructed value, a
binding -- are emitted as inline block copies rather than one load and store
per element (GitHub issue #963), and never as a call to a `memcpy` symbol.
A binding that only holds a copy of a result is read in the result slot,
and a copy into a local is cut to the bytes the local is read at (GitHub
issue #964).

Full source-level tagged-union DWARF metadata and a compact union ABI are
deferred; code must not treat this first implementation as a stable C ABI.

### Indexed Variants (GitHub issue #345)

A variant may declare erased static parameters in brackets, exactly like an
indexed runtime owner or an indexed erased view, so that a case payload can
name them:

```takibi
private linear struct PoolOwner[pool: addr, allocation: usize] {
    private slot: usize;
    private generation: usize @ allocation;
}

must_use variant PoolTake[pool: addr] {
    Empty;
    Got(exists allocation: usize. PoolOwner[pool, allocation]);
}

fn pool_take(T: type, p: &mut Pool(T) @ pool) -> PoolTake[pool] { ... }
fn pool_give(T: type, p: &mut Pool(T) @ pool, o: sink PoolOwner[pool, allocation]) {}
```

This is what makes a **fallible** acquire brandable. Without it, the
`*T @ place` identity mechanism (see "Erased Affine/Linear Views" above)
covered only an infallible acquire, because the failure case forces a
variant return, and the returned handle then lost the identity of the
resource it came from. The payoff is that returning a handle to the wrong
pool is a compile error:

```takibi
match pool_take(&pool_a) {
    PoolTake::Empty => {}
    PoolTake::Got(o) => { pool_give(&pool_b, o); }
    //                             ^ static value mismatch: &pool_a vs &pool_b
}
```

- Sorts are the same ones a linear/affine struct accepts: `addr`, a
  primitive integer, or an exhaustive enum. Duplicate parameter names are
  rejected.
- A variant that declares parameters must be written `Name[args]`
  everywhere it is named; the bare `Name` form is an error stating the
  required arity. A variant that declares none keeps working unchanged --
  every existing variant in this codebase does.
- At a constructor (`PoolTake::Got(o)`, `PoolTake::Empty`) the arguments
  are inferred: from the payload's own type where there is one, and
  otherwise from the destination the value flows into.
- `match` substitutes the scrutinee's actual static arguments into each
  arm's payload type, which is what carries the identity out of the
  variant. Field projection on an indexed owner already works this way.
- Static arguments are erased: no field, no ABI word, no change to the
  tag-plus-payload layout described above.

### Slice 3 limits

This slice intentionally implements only the shape needed by the current
examples:

- variants are not generic over TYPE parameters (`Option[T]`/`Result[T,E]`);
  they may carry erased static VALUE/address parameters -- see "Indexed
  Variants" above;
- each case has at most one payload; unrestricted ordinary concrete structs
  are supported by value, while arrays, indexed owner structs, and structs
  containing affine/linear fields are not;
- `exists n: StaticSort. T[n]` is legal only as the outermost case payload.
  `StaticSort` is `addr`, a primitive integer, or an exhaustive enum, and the
  body must directly package an indexed runtime owner or indexed erased view;
- there is no explicit `forall`; static names in function signatures remain
  implicit universals;
- a plain variant (defined below) may be the whole type of an ordinary
  struct's field, indexed or not, and is copied through it; must_use,
  static-parameter and other non-plain variants, and variants inside
  arrays or pointers, are rejected there (GitHub issue #907). A linear
  variant has only the private stable owner-slot exception described
  below. A plain variant may also be an owned struct's field, another
  variant's whole payload, or a mutable zero-initialized global. Variants cannot otherwise
  be nested in arrays/slices, tuples, pointers, other variants, or globals;
- variants cannot be addressed or cast, and payload schemas cannot contain
  `borrow`/`sink`;
- existential opening occurs only through `match`.

These restrictions keep ownership tracking honest while general place
tracking, quantifiers, and solver/prover integration remain future Core
slices. Slice 4 adds the narrow mutable-owner borrow described below. The
copy-channel increment lifts only the plain struct-payload and ordinary-field
storage restrictions; the stable owner-slot increment adds the one sealed
linear-variant exception described below. Real positive uses are
`NetRxAcquire` in the QEMU and
STM32 Ethernet drivers, `FatOpenResult` in FAT12, and `TcpConnDispatch` in
`linux_user/tcp_conn_view`. `http_server_sdcard_rtos` additionally uses a
private `SdRequestChan` whose slot copies the plain
`Init | ReadChunk(SdReadChunkRequest) | FileSize(*u8)` variant under its mutex.
This replaces the former multi-channel pointer-to-`usize` request encoding;
the response remains the existing `i32` rendezvous channel. Focused failures live in
the retired `examples/variant_linear_payload_missed`,
`variant_existential_identity_wrong`, and
`variant_nonexhaustive_wrong`, plus the two `tcp_conn_*_wrong` fixtures; each
source explains the rejected rule in English.

#### Plain variants in storage

A variant is plain when it is declared with `variant` (not `generic
variant`, not `must_use`), has no static parameters, and every case payload
is either a plain variant itself or a type that mentions no variant, erased
view, indexed owner, `exists`, `borrow`/`sink`, singleton, stable owner
storage, or affine/linear value. Such a value carries no ownership state, so
it is stored like an integer or a plain struct:

- as the whole type of an ordinary struct's field (#907: one predicate
  for every storage site);
- as the whole type of an `affine`/`linear` struct's field;
- as the whole payload of another variant's case;
- as the whole type of a global. The global must be `let mut` with no
  initializer: zeroed storage selects case zero with a zeroed payload, and a
  variant initializer is rejected. Like every global without an
  initializer, its type must admit the zeroed value: a refined integer
  whose range excludes zero, an exhaustive enum without a 0 case, a slice
  with a minimum length (`[T; N..]`), a reference, or a function pointer
  (GitHub issue #2272), reached through a struct field, an array element, a
  tuple or case zero's payload is rejected (GitHub issue #1719). A shared global still needs the ordinary synchronization
  rules; a tag and payload read without them can tear like any multi-word
  struct.

A variant that is not plain stays rejected in all four places. The kernel's
`ProcessEnd` is stored this way in `TakenSignal` and a boot-fixture global;
`linux_user/plain_variant` executes each form.

## Generic Variants (GitHub issue #732)

A variant may take uniform type parameters:

```
generic variant Maybe(T: type) { Nothing; Just(T); }
must_use generic variant Snapshot(T: type) { Unpublished; Copied(*T); }

fn just(x: usize) -> Maybe(usize) { return Maybe::Just(x); }
fn or_zero(m: Maybe(usize)) -> usize {
    match m { Maybe::Nothing => { return 0; } Maybe::Just(v) => { return v; } }
}
```

- `Name(T, ...)` names an instance. A type argument is any type --
  integers, structs, pointers, tokens, views, other instances, and
  existentials such as `exists p: usize. PageOwner[p]`.
- Instances are distinct types compared structurally, and invariant in
  their arguments: a `Maybe(usize)` is not a `Maybe(u8)`.
- Constructors and match arms use the bare name (`Maybe::Just(x)`,
  `Maybe::Nothing =>`); the type arguments come from the payload, the
  expected type, or the scrutinee.
- `exists` in a type argument hides its own binder and nothing else. Another
  static of the body belongs to the signature, so it is the caller's own
  identity at each call. A value whose identity is hidden cannot be used
  under a name: `Maybe(exists l: addr. Guard[l])` is not a
  `Maybe(Guard[m])`, while the other direction only forgets an identity.
- A type argument is checked as the same type written anywhere else: the
  number and the sorts of its static arguments, names in scope, no
  incomplete struct. What an instance holds (a guard, a witness, a lock's
  owner, a pointer) is read from its type arguments too, so the rules for
  that thing hold inside the variant.
- An instance is linear (or affine) if any type argument is, as well as
  when the declaration's own payloads make it so; `must_use` comes from the
  declaration.
- Static parameters (`[k: sort]`) are not yet accepted on a generic
  variant, and type arguments cannot be written in a match arm.

Unlike a generic struct, a generic variant is not instantiated before type
checking. After checking, each instance becomes one ordinary variant for
code generation, laid out by its arguments' runtime representation (statics
are erased, so instances differing only in statics share a layout).

## Stored Owner Fields (GitHub issue #131, first slice)

A LINEAR struct may hold one linear indexed owner whose static indices are
all the struct's own, so the field names exactly the identity the struct
carries:

```
linear struct Owner[b: addr, k: usize] {
    private pin: RegionPin(Conn)[b, k];
}

fn conn_of(o: borrow Owner[b, k]) -> *Conn @ k {
    return region_pin_at(o.pin);              // borrowed while o lives
}

fn owner_release(o: sink Owner[b, k]) -> RegionPin(Conn)[b, k] {
    return o.pin;                             // moving it out consumes o
}
```

- Constructing an owning struct literal moves its tracked components into
  the new owner. The original binding cannot then be consumed or used again;
  a discarded literal does not discharge an obligation.
- A holder's single stored lock or IRQ guard retains that guard's contract.
  Call checks and the held-guard report follow the holder while it lives,
  including through a borrow, and stop treating it as held after release.
  Once `field_take` has moved the guard out, the holder no longer counts,
  even while its other owners keep it alive.
- Through a `borrow` of the struct the field can only be borrowed; moving
  it out is an error.
- Moving the field out consumes the whole struct: it moves once, and the
  struct is not used afterwards.
- A struct holding one is never dropped with it, not even as a `sink`
  parameter: the field must be moved out on every path.
- An integer index is fixed and names nothing, so it may appear among the
  field's indices (`private pkt: GemPkt_Filled[pb, po, 1];`, a device
  protocol owner's literal count; GitHub issue #740).
- A field indexed by a static the struct does not carry, or any other
  nested owner, is still refused.

**Places (GitHub issue #131, 2026-10-09).** A linear struct may hold
several stored fields, and their content may also be a linear token -- a
pointer to a linear opaque struct, such as a fixed-DMA CPU token. Each
stored field is a place:

```
private linear struct Frame[desc: usize] {
    private slot: {0..<1 as usize} @ desc;
    private cpu: *GemRxCpu;                 // a token held in the owner
}

fn frame_bytes(frame: borrow Frame[desc]) -> [u8; 1514..] @ desc {
    let bytes = dma_cpu_slice(frame.cpu, GemRx);   // borrowed in place
    return bytes[0..<1514];
}

fn swap_cpu(frame: sink Frame[desc], next: sink *GemRxCpu) -> *GemRxCpu {
    let old = field_take(frame.cpu);        // the place is now empty
    field_put(frame.cpu, next);             // and full again
    frame_release(frame);
    return old;
}
```

- `field_take(h.f)` moves the content out of a local (or `sink`) holder and
  leaves the place empty; `field_put(h.f, v)` moves `v` into a place that is
  empty on every path. Both are checked at compile time and cost nothing at
  run time: a take is the field's load and a put its store.
- While any place of `h` is empty, `h` cannot be used whole -- passed,
  returned, borrowed or moved -- and the empty field cannot be read. Put it
  back first. A holder whose every stored field has been taken is
  discharged.
- A value derived from a field borrowed in place (`dma_cpu_slice(h.f, ...)`,
  or a call of an accessor `-> &mut T @ n` with `h.f`) is tied to `h` and to
  that field: it cannot be used after either is taken or consumed, also not when the
  field was filled again. Through a
  `borrow` holder it may be returned with the holder's `@` index.
- A borrowed holder's fields can only be borrowed. With one stored field,
  moving it out with a plain read (`return o.pin;`) still consumes the
  holder; with several, use `field_take` for each.
- The fields are filled at construction; the function forms are
  provisional and may get lighter syntax later.

## Places: `Place(T)`, `place_take`, `place_put`

A place is the implemented narrow exception to the general ban on linear
values in durable storage (GitHub issue #131). It is a private
ordinary-struct field of the built-in generic variant `Place(T)`:

```takibi
generic variant Place(T: type) { Empty; Full(T); }   // built in
```

A struct field holding linear state any other way is rejected, and the
diagnostic names `Place`:

```takibi
linear struct OwnerMessage[id: usize] {
    private id: usize @ id;
    private value: i32;
}

struct OwnerChan {
    private mutex: i32;
    private full: i32;
    private value: Place(exists id: usize. OwnerMessage[id]);
}

private let mut owner_chan: OwnerChan;
```

`Empty` is the first case. Stable containers are zero-initialized globals
without an explicit initializer, so a place starts empty. (The one place
created full is a fixed DMA record's owner slot; see "Fixed DMA records".)

**That premise is a caller obligation where it cannot be checked.** The
container rules below are enforced where the storage is syntactically
visible -- a local is rejected, and so is passing one by value -- but
"passing a pointer to its stable global location is supported", and
nothing distinguishes such a pointer from one into any other storage.
A container reached through a pointer into memory that is neither
zero-initialized nor fresh therefore compiles, and its first
`place_take` reads whatever was there as the previous value: for a
recycled slot that means a linear payload nobody created. Proving the
pointer names a stable global is place tracking, which is outlook (see
`OWNERSHIP_KERNEL.md`). Until then, an allocator handing out such storage
owes the zeroing itself -- `linux_user/intrusive_pool/intrusive_pool_lib.tkb` does, and
rejects the unzeroed path with `contains_stable_owner(T)` (GitHub issue
#369). The container itself must be a `private let mut`
global, OR a fixed-size array of one (`private let mut slots: [OwnerChan; N];`
-- GitHub issue #158): each array element is then its own independently
exchangeable place, addressed by a runtime index (`&slots[i].mutex`,
`slots[i].value`), with the same-container check below verified structurally
(both operands must index the SAME variable, e.g. `i`, not merely the same
array). A stable owner container -- bare or arrayed -- cannot be local,
passed or returned by value, assigned as a whole, or contained in a slice,
tuple, variant, or another struct (including as a struct field of array
type). Passing a pointer to its stable global location is supported.

The place cannot be read, assigned, or addressed directly. Its two
operations are reserved compiler builtins, each an exchange under the
container's lock that answers the place's previous content:

```takibi
place_take(guard, &container.mutex, container.value)          // leaves Empty
place_put(guard, &container.mutex, container.value, value)    // leaves Full(value)
```

Both return `Place(T)`: `place_take` returns `Full(v)` with the content it
removed, or `Empty`; `place_put` returns `Empty` when it stored into an
empty place and `Full(old)` with the content it displaced otherwise. There
is no general exchange: `stable_replace`, the earlier four-operand form,
was removed from the source language when every slot became a place.

A put the checker can prove lands in an empty place is written without the
displaced arm:

```takibi
let previous = place_take(guard, &c.mutex, c.value);
match previous {
    Place::Empty => {}
    Place::Full(old) => {
        let Place::Empty = place_put(guard, &c.mutex, c.value, old);
    }
}
```

`let Place::Empty = place_put(...);` is accepted only when the place was
taken under the same guard on every path to the exchange, after the operands
of the put have run. Since then the guard was not given away, replaced or lent
to another call, no variable that names the place was written, and no put
filled a place that may be the same one. The place is named by a global,
fields, constants, variables, and calls of an accessor, a function whose result
type names an index of a parameter (`record_of(owner).pin`). A place that is
reached through a mutable global pointer (`rp.pin` with `let mut rp: *Rec;`),
or through a function without such a result type, has no name that can be
proved, also when nothing writes the pointer in between: a callee or another
CPU could, and the name would then mean another record. Match both cases
there. The exact rules are in [docs/OWNERSHIP_LIST.md](docs/OWNERSHIP_LIST.md), "The
content of a place". Otherwise it is a type error,
and the result has to be bound and matched as above. A `let` with a
variant pattern and no `else` is accepted in no other form. The proof
erases: the statement is the same exchange, and the displaced value, Empty
by the proof, is discarded (GitHub issue #131, slice 3).

The operands are checked the same way for both. `guard` is a bare variable whose type is a
linear erased view carrying exactly one `addr` index. The second operand must
be the address of an ordinary field, and its static place identity must equal
that guard index. The mutex field and registered stable owner field must have
the same syntactic container base; aliases and unrelated containers are
conservatively rejected. For an arrayed container this base identity check is
purely structural: `slots[i].mutex` and `slots[i].value` are the same
container exactly when both spell the same index expression (itself a bare
variable, or a field/index chain rooted in one, e.g. `slots[i].mutex` and
`slots[i].value` match but `slots[i].mutex` and `slots[j].value` do not) --
this proves the two occurrences observe the same call-site value, not that
any particular runtime index is involved, and it is re-checked (not cached
past a reassignment) if the index variable is written between the guard's
own construction and the place operation. An index that can be written
without such an assignment has no lasting identity, so no guard matches it:
a variable whose address the function takes, a struct variable's field when
the function takes that address or assigns the field, a field reached
through a pointer or reference, and a mutable global (GitHub issue #2087).
Copy the index to an immutable `let` and use the copy in both places. `place_put`'s `value` has the
place's payload type `T`; it is moved into the place. The returned place
cannot be discarded: it must be placed in an owning binding, returned, or
matched, after which the usual all-path rules apply to every payload. Both
operations borrow rather than consume the guard.

The LLVM operation is one typed load of the old aggregate followed by one
typed store of the replacement. The guard, static indices, and existential
binders erase; there is no pointer/integer ownership encoding. The explicit
mutex address contributes no ownership representation. The operation is not
a hardware atomic primitive.

This invariant remains intentionally limited. It statically seals the owner
field, makes every transfer explicit and linear, and associates the exchange
with the same-container lock address carried by the guard. It does not prove
that the guard-producing function actually acquired a runtime lock or that a
private runtime flag is equivalent to the variant tag. Those remain trusted
module obligations. The retired `examples/rtos_demo` provides the positive
ownership-bearing rendezvous; the focused failures are
the retired `examples/stable_owner_without_guard_wrong` and
the retired `examples/stable_owner_result_dropped_wrong`, plus
the retired `examples/stable_owner_wrong_lock_wrong` for cross-lock exchange. The arrayed
form's own positive/negative coverage (GitHub issue #158) lives inline in
`test/test_takibi.ml` rather than as separate `examples/` fixtures (a full
codegen-through-LLVM-IR-verification positive case, plus mismatched-index,
stale-index-after-reassignment, local-array, and struct-nested-array
negatives) -- the retired `examples/el0_shell/el0_shell.tkb`'s own per-page
copy-on-write fd/page table is the first real consumer.

### Places guarded by a global lock (GitHub issues #131, #686)

A Place field may name the global lock that serializes it, instead of a
mutex in its own struct, and its content may be indexed by the identity of
the record that holds it:

```takibi
private let mut run_lock: i32;
linear view RunGuard[lock: addr];
linear struct Pin[p: usize] { private generation: usize @ p; }

struct ProcessRecord {
    generation: usize;
    private pin: Place(Pin[self]) guarded_by(run_lock);
}

fn record_of(owner: borrow Owner[p]) -> &mut ProcessRecord @ p { ... }

let previous = place_take(guard, record_of(owner).pin);
let displaced = place_put(guard, record_of(owner).pin, pin);
```

- `guarded_by(L)` is accepted on a private field of a plain or generic
  struct. `L` is a global, or a field of the same struct (below, for plain
  data only). A plain field has the same rules under both (GitHub issue
  #2135). A plain field may name types of authorities instead of a lock
  ("A field that authorities protect", below). A Place field so guarded must hold linear content;
  a plain field is reached through `guarded_ref` (below). The two-operand forms
  `place_take(guard, r.f)` / `place_put(guard, r.f, v)` require the
  guard's one `addr` index to be `&L`; a guarded field is not accepted in
  the mutex form, and an unguarded one not in this form.
- `self` in the field's type names the holder. It is bound at each
  operation to the static that the accessor's `-> &mut S @ p` return names,
  through that call's arguments, so a token indexed by another holder does
  not fit. A guarded field whose type mentions `self` must be reached
  through such an accessor call. `self` is accepted nowhere else: not in an
  unguarded field, not in a function signature.
- Field level, as Clang's `GUARDED_BY` and Rust for Linux's `LockedBy`: the
  declaration claims only the field it is written on. The lock identity is
  checked statically, because the lock is a named global and the guard
  carries its address.
- `place_is_full(guard, r.f) -> bool` reads whether a guarded_by place
  holds its content, under the guard of its lock. It does not touch the
  content, so `r` may be any reference to the record (a slot-indexed
  scheduler gate has no holder identity) and `self` is not bound.
- Trusted: the accessor's `@ p` (that the record it returns is holder p's)
  and the guard's mint, as for every authority-derived reference. The
  operation lowers to the same load and store as any place.

#### Guarded plain fields (GitHub issue #1159)

```takibi
struct Ext2MutationState {
    private undo: [Ext2UndoRow; EXT2_UNDO_ROWS] guarded_by(ext2_mutation_lock);
    private fence_count: usize guarded_by(ext2_mutation_lock);
}
private let mut ext2_mutation_state: Ext2MutationState;

guarded_ref(guard, ext2_mutation_state.undo)[row].block = block;
let n: usize = guarded_ref(guard, ext2_mutation_state.fence_count);
```

- A private plain field declared `guarded_by(L)` is reached only as
  `guarded_ref(g, r.f)`. `g` is a bare guard binding whose one `addr`
  index is `&L`, the check `place_take` makes. Any other access -- `r.f`,
  `&r.f`, `r.f` as a call argument -- is rejected, also in the declaring
  file.
- The result is a place, not a value: an assignment to it, or an index or
  field below it, works on the field itself, with no copy. It lives for
  that one expression. It cannot be addressed (`&guarded_ref(...)`, also
  through an index or field below it), except in the one `return` that "Which
  lock a guard holds" below describes.
- `&S` is enough to write a guarded field (GitHub issue #2135): every
  access of the field needs the guard, so the reference that reaches the
  struct gives nothing by itself. The other fields still need `&mut`.
- Read as a value, the place is copied, so it must be a type that can be
  copied: a scalar, an enum, or a struct, variant or tuple with no linear,
  affine or `no_copy` part,
  `let mut h: Header = guarded_ref(g, table.head);`. An array, a slice, a
  reference and a pointer are not copied out, so no reference to the field
  outlives the guard; a pointer that is a part of a copied struct points to
  what it pointed to, which `guarded_by` never claimed. The struct that has
  the guarded field is still never copied as a whole.
- A guarded array field (or an array below it) may become a slice, `as
  []T` or `[lo..<hi]`, in one position only (2026-11-08, #1159 (2)): a
  call argument whose parameter is `borrow` or `borrow mut`, or an operand
  of `slice_copy` or `slice_eq`. A callee cannot keep a borrow, so the
  slice ends with the call, inside the caller's guard. Bound to a local,
  returned, stored or passed to an owning parameter, it is still refused.
  Two such arguments of one call over the same guarded field, one of them
  writable, are refused (they would alias).
- A value containing a `guarded_by` field cannot be copied, passed or
  returned by value, or overwritten as a whole. This follows inline fields,
  arrays, tuples and variant payloads, but not pointers or references.
  `zero_fill`, `slice_copy`, `slice_eq` and byte views of that protected
  storage are rejected too, including readonly byte views and within
  `unsafe`. Holding a guard does not authorize an implicit aggregate access;
  use the field API. Addresses of enclosing records remain usable.
- Static zero initialization and fresh local/global literal initialization
  remain available. They do not permit copying an existing protected value
  into fresh storage. A plain `&mut` is not evidence of freshness or exclusive
  ownership, so it does not exempt `zero_fill`. Initialization through an
  explicit unsafe raw-byte API remains a trusted boundary.
- `stopped_read(stopped, r.f...)` copies a guarded field, or a path below
  it, with no guard (see "Stopped-world reads").
- The guard is erased in code generation. Trusted: the guard's mint, as
  for every guarded_by place.

#### A lock in the same struct (GitHub issue #2135)

```takibi
struct Pipe {
    private count: usize guarded_by(lock);
    private head: Header guarded_by(lock);
    private lock: Lock;
}
fn lock_take(m: &Lock @ l) -> LockGuard[l] { ... }

fn add(p: &Pipe, n: usize) {
    let g = lock_take(&p.lock);
    guarded_ref(g, p.count) = guarded_ref(g, p.count) + n;
    lock_give(&p.lock, g);
}
```

`guarded_by(F)`, where `F` is a field of the same struct, ties the data to
the lock beside it. The rules of `guarded_ref` above apply, with these
differences:

- The guard's `addr` index must be the address of the lock field of the same
  struct: `guarded_ref(g, p.count)` needs a guard indexed by `&p.lock`. The
  guard of another `Pipe`, or of another lock in `p`, is refused.
- The struct must be named by something that cannot change: a global, a local
  struct, or an immutable pointer, reference or slice (or a parameter that
  the function never writes). An index on the way must be such a name too,
  and no pointer may be loaded from memory on the way. Bind a changing
  reference to an immutable `let` first, and take the lock through that name.
- Every instance of a generic struct has the declarations of its template.
- The lock may not be a guarded field itself, a pointer, or a name that is
  also a global. A Place field beside its lock declares nothing; it names the
  lock at each operation, `place_take(g, &r.lock, r.f)`.

#### Which lock a guard holds (GitHub issues #2135, #2509)

```takibi
private linear struct PipeGuard[p: addr] guards(Pipe.lock) { private flags: usize; }

fn pipe_take(p: &Pipe @ i) -> PipeGuard[i] { ... }
fn pipe_head(g: borrow PipeGuard[i], p: &Pipe @ i) -> &mut Header @ i {
    return &guarded_ref(g, p.head);
}
```

`guards(S.F)`, after the static parameters of a linear struct, says that each
guard of this type holds the lock field `F` of an `S`. The index of the guard is
then the address of the `S`, not of the lock, so a signature relates a guard to a
struct that is another parameter. `guards` is an ordinary name everywhere else.

- `guarded_ref(g, p.f)` with such a guard asks that `f` is `guarded_by(F)` and
  that the guard's index is the address of `*p`. The guard of another `S`, and
  a guard whose type names another lock of `S`, are refused. A struct with two
  locks has two guard types.
- `S` is a plain struct, or a generic one, and then the clause holds for every
  instance. The guard's type is a linear struct with exactly one `addr` index.
  Some field of `S` must be `guarded_by(F)`. A private `F` can be named only
  where its file's fields can.
- Two guard types may name the same lock, one of them for a time when the lock
  cannot be taken (`LockedCellUnlocked`).
- A guard type without the clause keeps the rule above: its index is the address
  of the lock field.
- A lock that lies in another struct than the data cannot be named.
- Trusted: that the function that makes the guard has taken that lock of that
  struct. So the guard's type is `private`.

### A field that authorities protect (GitHub issue #2135)

`guarded_by(...)` may name types of authorities instead of a lock. Each is a
linear view or a linear struct with indices, one of which is written `self`.
No lock protects the field; a value of one of these types does:

```takibi
struct IdentityCell {
    private part: IdentityPart
        guarded_by(ProcessCurrent[self, phase], ProcessReserved[self, held]);
}

fn identity_of_current(running: borrow ProcessCurrent[process, phase])
        -> &mut IdentityPart @ process {
    let record: &ProcessRecord = scheduled_process_record_current(running);
    return &guarded_ref(running, record.identity.part);
}
```

- The other written names (`phase`) only bind, so none is a constant. The
  clause stands on a plain field, not on a Place.
- The field is reached only as `guarded_ref(a, r.path.f)`, where `a` is a bare
  value of one of the named types and its index at `self` is the index of the
  reference `r`. The other rules of a guarded field are those of a field under
  a lock: written through `&S`, copied when its type can be copied, returned as
  `&guarded_ref(a, r.path.f)` tied to the authority, copied by `stopped_read`.
- The index of `r`: `r` is an immutable `let` that got its value from a call of
  a function that is declared in the file of the struct of `r`, returns
  `&T @ i` or `&mut T @ i`, and borrows an authority with the index `i`. The
  reference then has that authority's index. A parameter, a `let mut`, a second
  name of `r` and a call of a function in another file give none. Only struct
  fields may stand between `r` and `f`: no array element and no pointer.
- Every type that such a clause names is an authority: making one from nothing
  needs `unsafe`.
- A global whose fields are so guarded is not protected by that
  (GitHub issue #2138): no reference to it has an authority's index.
- Trusted: each authority's mint; the `@ i` of the functions of the struct's
  file that find a record; and that no two authorities with one index, of the
  same or of different named types, stand for two writers at once. The borrow
  check keeps one writable view of the field live per authority value, not per
  index: from two values with one index it accepts two.

**The address of a guarded field** may leave a function in one form,
`return &guarded_ref(g, r.f);`, where `g` is a `borrow` or `borrow mut`
parameter and the result is `&T @ i` or `&mut T @ i` with an index `i` of `g`,
`&L` for a global lock. The rules under "Guard-derived pointers" then end the
result with the guard. `r` may be a parameter `&S @ i`, because a guard with
the index `i` does not outlive that struct; `borrow &S` is lent for the call
only and is refused, and so is a parameter `r` whose reference has no such
index. Any other address of a guarded field is refused as before.

The result is an exclusive borrow of `r.f` in the caller. While it is used, a
second result for the same field, an access to the field by name, and a new
borrow of the struct are compile errors ([BORROW_LIST.md](docs/BORROW_LIST.md)).
Two references may be of one record, so "the same field" is the field of any
`S` (GitHub issue #2135): under the same guard, a second result, an access of
`q.f` through any other `q: &S`, and a call that accesses it are refused while
the first result is used. Another field, and the same field after the last use
of the result, are accepted:

```takibi
let a: &mut Part = part_of(g, first);    // returns &guarded_ref(g, r.part)
guarded_ref(g, second.part).count = 1;   // error: `second` may be `first`
guarded_ref(g, second.other).count = 1;  // accepted: another field
a.count = 2;                             // the last use of `a`
guarded_ref(g, second.part).count = 1;   // accepted
```

A guarded value of a record that a function of the guard finds is reached the
same way, with the record passed on as `&S`. A `&S` that borrows the guard and
is still used conflicts with a write through it, as any shared borrow does.
What a pointer or slice inside a guarded field refers to is not protected by
the guard: an access through it follows the rules of an access with no guard.

`linux_user/guarded_ref` stores through the place and reads it back under
a later guard.

`linux_user/pin_placement` exercises the lifecycle: a pin taken in one
action, kept across a return to user space, refusing a migration, and
released with the evidence that the stack is gone.

### Borrowing a place's content (GitHub issue #744)

`place_borrow` lends a place's content for one match arm without emptying
the place. It takes the same operands as `place_take`, either form:

```takibi
match place_borrow(guard, store.meta) {
    Place::Empty => { ... }
    Place::Full(meta) => { region_at(meta, i).occupied = true; }
}
```

- It is a `place_take` and a proven-empty `place_put` around the Full arm:
  the put is inserted at the arm's end. The existing rules therefore give
  it its meaning. The content cannot be consumed, and the arm cannot
  `return` or `break` past it. The guard cannot be given to another call or
  a loop inside the arm. Nothing derived from the content (a `region_at`
  element) outlives the arm.
- The proven-empty rule applies: the place is a global named directly or a
  `guarded_by` field reached through the same accessor call.
- A `match` statement or a match that yields a value (`let v = match
  place_borrow(...) { ... };`) takes `place_borrow`. In the yielding form
  the Full arm's value is computed before the put. The lowering is the
  take's load and store and the put's store.

## Per-CPU Storage (GitHub issue #704)

A handoff that belongs to one CPU is stored per CPU, and the compiler checks
that each CPU reaches only its own element. Two struct modifiers declare it:

```takibi
struct cpu_authority CpuHere {
    private id: {0..<KERNEL_MAX_CORES as usize};
}

struct per_cpu HandoffStore {
    private mutex: Mutex;
    private value: Place(exists page: usize. PageOwner[page]);
}

private let mut handoff_store: [HandoffStore; KERNEL_MAX_CORES];

fn handoff_take(cpu: CpuHere) -> Place(exists page: usize. PageOwner[page]) {
    let guard = handoff_lock(&handoff_store[cpu].mutex);
    ...
}
```

- A program has at most one `cpu_authority` struct. It has exactly one field,
  private, of type `{0..<N as usize}`; N is the number of CPUs. Because the
  field is private, only the declaring file constructs one: that file is the
  mint, and it is trusted to hand out the CPU it is running on.
- A local containing `cpu_authority` by value requires an initializer,
  including arrays and tuples, in every scope and in the defining file.
  The check uses the final inferred type after generic substitution.
  `unsafe` does not exempt construction. Pointers, references, slices and
  function pointers do not construct the authority they refer to or return;
  this rule does not prohibit their initializer-free declarations.
  A cast cannot construct CPU authority by value, including inside aggregates
  or in its defining file. Ordinary storage and valid initialized authority
  constructors are unchanged.
- A `per_cpu` struct type appears in exactly one form, a global
  `private let mut g: [S; N];` with the authority's N and no initializer. A
  singleton global, a different length, a struct field, a variant payload,
  or a function parameter or return of that type (including a pointer to it)
  is rejected, and so is a cast whose target type names it (even inside
  `unsafe`), so no shared slot can stand in for the per-CPU one and no
  element can be carried away from its index.
- An element is reached only as `g[a]`, where `a` is a bare variable holding
  the authority. A constant, an integer of the right range, or any other
  expression is rejected. `g[a]` reads the authority's private index; the
  place rules then apply to `g[a].field` as to any container.
  The name `g` alone, `&g` and a slice of `g` reach every CPU's element, so
  they are rejected too.
- A plain field of an element is read and written by value:
  `store[cpu].count = store[cpu].count + 1;`. A reference, a pointer or a slice
  into one is an error, also for one call and inside `unsafe`: an interrupt
  handler, or a second `preempt_off` inside the first, has the same element,
  so no borrow of it is exclusive (GitHub issue #2182).
- `preempt_off` does not mask interrupts. An access of a plain field where
  interrupts are not known to be masked is an error if a function that an
  interrupt reaches accesses the same field and one of the two writes. Mask the
  interrupt for the access, or make the field a cell. "Known to be masked"
  means that a guard from an `irq_masking_guard` function is live, that this
  function masked them, that the function is declared `interrupt`, or that
  every caller is masked. "Reaches" follows all calls, and a function used as a
  value counts as called (GitHub issue #2182).
- An access is not counted for the interrupt if every way to it from the
  interrupt goes through a function with a parameter of type
  `PreemptCountZero`. The value proves that the interrupted code had no
  `preempt_off` block open. The compiler knows the type by its name, as
  `MachineStopped`, and requires a `private linear view`, so only the file that
  declares it can make one. A function that switches the process from an
  interrupt takes it.
- A cell is borrowed with `&`: an `AtomicWord`, a struct or an array of cells,
  such as a lock, and a struct whose other fields are all `guarded_by` a cell
  beside them. The borrow ends with the block, or the parameter, that supplied
  the CPU. What a guard gives (`guarded_ref`, a function that returns
  `&guarded_ref(g, r.f)`, a place) may be used in place while the guard is
  held. So a large buffer goes behind a claim: `ClaimCell(T)` of
  `kernel/lib/claim_cell.tkb` in the kernel.
- An `extern fn` cannot take or return the authority or per-CPU storage, by
  value or behind a pointer or a reference: nobody checks its body.
- The authority is never stored: a global, a struct field, a variant payload
  or a place cannot hold one, and neither can a local of a generic variant type
  such as `Maybe(CpuHere)`. It lives in locals, parameters and returns
  only, so it ends with the kernel action that minted it. A pointer to it cannot
  be used after its block, and a parameter cannot be a writable pointer to it.

#### Stopped-world reads (GitHub issue #1159)

```takibi
fn kernel_activity_of(stopped: borrow MachineStopped[&kernel_world_stop],
        core: {0..<KERNEL_MAX_CORES as usize}) -> KernelActivity {
    return stopped_read(stopped, kernel_activity[core].activity);
}
```

`stopped_read(stopped, g[i].f...)` copies a scalar from another CPU's
element of a `per_cpu` global: with every other CPU stopped, no owner can
be writing it.

- `stopped` is a bare variable naming a parameter of type
  `borrow MachineStopped[...]`; a local of that name that shadows the
  parameter is rejected. A borrowed parameter cannot be consumed in the
  body, so the stop holds for every read in it. The compiler knows the
  authority by its name, `MachineStopped`, and requires that type to be a
  linear struct whose fields are all private, so only its defining file
  makes one.
- The second argument is `g[i]` or a field and index path below it, with
  `g` a `per_cpu` global; `i` is any index the ordinary array rule accepts.
  Only that root index is exempt from the authority rule above.
- The second argument may also be a path through a field declared
  `guarded_by` (GitHub issue #2135), `stopped_read(stopped, r.f...)`. No
  guard is asked: with the other CPUs stopped, nothing changes the value. The
  CPU that stopped them may hold the lock itself and have changed a part, so
  the reader takes the value as it is, with no promise of the lock's invariant.
- The result is a copy: `stopped_read(...)` is not a place, so the read cannot
  be assigned through or borrowed. From a `per_cpu` element its type is a
  scalar or an enum (not a reference); from a guarded field it is any type
  that `guarded_ref` copies.

`stopped_store(stopped, g[i].f..., value)` writes one inline scalar or enum
leaf and returns `void`. It requires the actual bare parameter of type
`borrow MachineStopped[...]` and the actual mutable global binding `g`;
a shadowing local, parameter, alias or unrelated authority is rejected.
The destination follows only inline struct fields and fixed-array indices,
not pointers, references or slices. Whole records and arrays, `AtomicWord`,
pointers, references and authority values cannot be stored by this operation.
Only the root CPU index receives the foreign-per-CPU exemption. Ordinary
field privacy, `guarded_by`, mutability, value type and refinement checks
still apply; complete-stop authority does not supply an unrelated lock.
Root and nested array bounds remain checked, including inside `unsafe`.
The call is not a place and exposes no reference, pointer or reusable view.
The stop's defining file and complete-stop protocol remain trusted: this
operation permits bounded access, not arbitrary semantic invariants of
CPU-state mutations. Existing `stopped_read` behavior is unchanged.

### Preemption-disabled regions (GitHub issue #638)

```takibi
preempt_off (cpu) {
    handoff_put(cpu, page);
}
```

`preempt_off (name) { body }` is a statement. It binds `name` to the
current CPU's authority for `body`: it is sugar for a block whose first
statement is `let mut name = preempt_off_enter();`, where
`preempt_off_enter` is a private function of the authority's file. Only a
call written by a `preempt_off` block may reach that function from another
file; a direct call or a function-pointer reference is rejected by the
ordinary private-function rule.

- Nothing reachable from the body may block. The body's calls are
  summarized as a function body is, and the block is rejected when
  `may_block` is reachable from a direct call, an indirect call's effect row
  declares it, or an indirect call has no effect row. A function that takes
  the authority as a parameter is reached only from inside a block, so its
  callees are covered through that block.
- The authority does not leave the block. A function outside the
  authority's file cannot return a type containing it, and a function
  containing a `preempt_off` block cannot return one anywhere.
- Every exit of the body ends the region, including `return`, `break` and
  `continue`. The block also ends with a call of `preempt_off_exit()`, the
  authority file's second private function (a file declaring the authority
  without it is rejected at the first block), and code generation repeats
  that call before every `return` (after its value is computed), and before
  every `break` or `continue` whose loop encloses the block. Blocks nest: a
  `return` ends every enclosing block, innermost first.

**The fallible form** (GitHub issue #638 stage 4):

```takibi
preempt_off (cpu) {
    shadow[cpu].masked = 1;
} else {
    mask_without_shadow();
}
```

`preempt_off (name) { body } else { fallback }` first calls the authority
file's third private function, `preempt_off_available() -> bool`, reachable
only from such a statement. When it answers true the body runs as the
region above; when false, `fallback` runs with no authority bound and is not
a region (it may block). The kernel's test answers true exactly when the
mint would neither stop nor find TPIDR_EL1 naming another CPU than MPIDR, so
a caller that must not stop -- the IRQ mask, whose stop path masks IRQs
again -- keeps a fallback instead.

The region is the lexical form of the linear `PreemptOff` token the kernel's
authority file declares for spans that end at an exception return in another
function (GitHub issue #1323): an ordinary linear struct, so a path that drops
one does not compile, with no language rule of its own. Unlike the block, a
token span's ban on blocking is checked at compile time too (GitHub issue #1350): a call made while a binding whose type carries `PreemptOff` (the token, or a struct, variant or tuple holding one) is live, possibly live, and not handed to that call is rejected if its callee may reach `may_block` or an unknown indirect call; an indirect call made there through a function value is judged by that value's own effect row, rejected when the row has `may_block` or there is no row. Liveness is read from the linear checker's own ownership flow, so a span ends where the token is consumed. `no_handler_lock` alone does not trip it (a short lock raises the preempt count itself). The
kernel's pair raises and lowers a per-CPU preempt
count, as Linux's `preempt_disable`/`preempt_enable`, independent of the IRQ
mask. It finds the count through TPIDR_EL1 rather than through an
authority, read by a one-instruction assembly helper
(`kernel_cpu_offset`, in `user_entry.S`); the compiler has no builtin for
that register. While
`KERNEL_PREEMPTIBLE == 0` nothing consults the count to decide a switch, and
the mint file asserts the constant; that dependency is trusted, not checked. The mint
file may also publish mints that bypass a block. Each such mint must be
`private` or `private(M)` (a result borrowed from a parameter, such as
`preempt_span_start_cpu`, mints nothing and is exempt), and its exact
callers are `direct` rows of `scripts/allowed_callers.tsv` (#1008). Reading another CPU's element (a debugger walking every CPU's
diagnostics) is not expressible; such a diagnostic array holds atomic words.

## Mutable Globals (GitHub issue #2138)

Any core and any interrupt can reach a `let mut` global, so its type or its
declaration must state what protects it. Anything else is a compile error at
the declaration, in every program that the `takibi` command compiles, and no
flag turns it off (docs/GLOBAL_PROTECTION.md). The compiler's own unit tests
(test/test_takibi.ml) meet the rule too, except those that
test/plain_global_tests.tsv names. That list only shrinks, and it is emptied
together with the syntax edition (#1009, #2551). An example elsewhere in this document may leave the protection out.

```takibi
let mut ticks: usize;                         // error: nothing protects it
let mut dr: io u8;                            // error: volatile is not atomic

let mut ticks: AtomicWord;                    // ok
private let mut state: LockedCell(State);     // ok
private region let mut ring: [Desc; 64];      // ok
```

- These protect a global: `AtomicWord` and `Atomic(E)`; `LockedCell(T)`,
  `RegionPool(T)` and `InitOnce`; `Place(T)`; `BootOnce(T)` and `SetOnce(T)`;
  `StopCell(T)`; `IoHandle(T)`; a `struct per_cpu`; a `struct dma_fixed`;
  a `protocol` record; `region let mut`; `owned_by`. So does an array of a
  protected type, and a struct whose every field is protected or `guarded_by`
  a lock.
- A `struct publish` global is protected when it is `private` and only
  `publish_begin`, the source of `publish_copy`, and `dma_prepare_tx` reach it.
- A `scratch` global needs `owned_by` as well.
- A global that assembly or a debugger must see, and that no form above fits,
  is accepted when it is used and every use is inside `unsafe`. The use is
  then a reason for that `unsafe`.
- What one function uses is a local. What one flow uses is a local struct,
  passed by `&mut`. What nothing writes is a `let`.

`--facts DIR` writes the class of each global to `globals.tsv`
(docs/GLOBAL_PROTECTION.md). The words that `region_of` generates to claim an
array are the compiler's own, and only its atomic claim reaches them.

## Slot-Owned Globals (GitHub issue #1159)

A global whose elements are split among the holders of a linear slot token
declares the token and the stride:

```takibi
linear struct BlockSlot[unit: usize] { private index: {0..<KERNEL_MAX_CORES as usize}; }
private let mut block_cache_valid: [bool; KERNEL_MAX_CORES * BLOCK_CACHE_SLOTS]
    owned_by(BlockSlot.index, BLOCK_CACHE_SLOTS);
private let mut block_cache_tick: [usize; KERNEL_MAX_CORES] owned_by(BlockSlot.index, 1);
```

- `owned_by(T.f, S)` is accepted on a `let mut` array global with no
  initializer. `T` must be a `linear struct` and `f` a private field of it,
  so only `T`'s declaring file can mint a `T`. `S` is an integer literal or
  a `const` name, at least 1.
- Every use of the global is an element access `g[i]` -- read, assignment
  target, `&g[i]`, or the base of a slice of that element -- whose index
  is written `t.f * S + k`, `t.f * S` (k = 0), or `t.f` when S is 1. `S` is
  the declared stride, spelled as a literal or a const of that value.
- `t` is a variable of type `T` (owned, `borrow` or `borrow mut`), and `t.f`
  may be read in this position even outside `T`'s file: the declaration
  names the field, and only to select. The token must still be live when
  the selector is evaluated, including in a nested place such as
  `g[t.f].bytes[j]`. Evaluating the selector does not consume the token.
- `k` is an integer literal, a const, or a variable proven in `0..<S` by
  its type or the value facts at that point (a `for` variable over
  `0..<S`, a `{0..<S as usize}` parameter).
- Any other use is an error: a bare `g`, `&g`, a slice `g[a..<b]` of the
  global, a cast of it, or an index of another shape.

So a holder of `t` reaches only elements `t.f * S` through `t.f * S + S - 1`.
What stays trusted is the token's mint: that two live `T` never carry the
same `f` (the slot pool's compare-exchange). `--facts globals.tsv` reports
such a global with protection `slot_owned`.

A per-call scratch array can also declare slot ownership:
`scratch let mut g: [T; N] owned_by(Slot.index, 1);`. Both checks apply.
Initialization contracts for an element use the declared index of a shared
`borrow Slot` parameter. Each call still establishes initialization before
reading the slot, unless a checked contract supplies it. The scratch form
requires stride 1. The global facts retain the `scratch` qualifier and report
`slot_owned` protection.

## Scoped Mutable Owner Borrows (Takibi Core Slice 4)

`borrow mut` exposes the caller's indexed runtime-owner place for one direct
call. It is distinct from ownership transfer and from an erased view:

```takibi
private linear struct FatFile[file: usize] {
    private dir_index: {0..<16 as usize} @ file;
    private cursor: u32;
    private size: u32;
}

fn fat_read(fp: borrow mut FatFile[file], buf: *u8, n: u32) -> i32 {
    fp.cursor = fp.cursor + n;
    return 0;
}

fn read_then_close(name: *u8, buf: *u8) {
    match fat_open(name, FA_READ) {
        FatOpenResult::Opened(mut fp) => {
            fat_read(fp, buf, 64);
            fat_close(fp);
        }
        FatOpenResult::Error(err) => {}
    }
}
```

At runtime an indexed owner is its ordinary aggregate with all static indices
erased. A shared `borrow` currently passes that aggregate read-only by value;
`borrow mut` instead lowers to a pointer to the caller's owner storage, so
field writes are visible after return. It adds no runtime token, index, or
borrow object. `FatFile[file]` uses this representation for its directory
index, cluster/cursor, size, and write mode, allowing simultaneous open files
without `ff_*` singleton globals.

This is intentionally not a general borrow checker: projections and
temporaries cannot be mutably borrowed, borrows cannot escape a direct call,
and indexed owners still cannot live in arbitrary storage.

## Operational, Unsafe, Interrupt, and Exception Effects

The complete checker-generated relation table is in [`EFFECTS.md`](EFFECTS.md).
It is emitted from the same data the checker consumes and is freshness-checked
by `make langcheck`.

Checker effects are written after the return type:

```takibi
extern fn sem_wait(s: *i32) !{may_block};
extern fn heap_allocate(bytes: usize) -> *u8 !{allocates};
extern fn mutex_take(m: *i32) !{locks};
extern fn console_write(s: *u8) !{logs};
fn mutex_lock(m: *i32 @ lock) -> MutexGuard[lock] !{may_block} { ... }
fn raw_bytes(p: *u8) -> []u8 { return unsafe { p[0..<16] }; }
fn IRQ_Handler() !{interrupt} { acknowledge_irq(); }
fn Sync_Handler() !{exception} { dispatch_sync_exception(); }
fn poll_callback() !{} { acknowledge_irq(); }
```

`no_handler_lock` marks an unmasked lock whose holder keeps the preempt count
(GitHub issue #1350): it never waits for its own core, but a handler on the
holder's core would spin forever. It is inferred like `may_block` and refused
wherever `may_block` is: interrupt, nmi, exception and debug-stopped roots, a
bare `!{}` contract, and a `preempt_off` block.
Where a function value meets an expected function type, and only there,
`no_handler_lock` counts as a subeffect of `may_block`: such a function may
fill a `fn !{may_block}` slot. The reverse is an error, and every other rule
checks each effect by itself.

The operational call effects are `may_block`, `allocates`, `locks`, and
`logs`. Each is inferred transitively through resolved direct calls and
effect-contracted indirect calls. An explicit annotation is therefore an API
contract and a seed, not a required annotation on every caller.
`interrupt` and `exception` mark roots whose complete reachable call graphs
must not contain `may_block`, `allocates` or `logs`; `interrupt_wait()` is
intrinsically `may_block`. Diagnostics include one offending call path.

**An `interrupt` function is called only masked** (GitHub issue #638
stage 4). It runs with ordinary IRQs masked, which is what makes interrupt
context non-preemptible, so every direct call to one must come from a
function that declares `interrupt`, `exception` or `nmi`, or be made while
a guard returned by an `irq_masking_guard` function is live in the caller
(a borrowed guard parameter counts). Any other call is a type error. A test
that drives a tick path from task context holds such a guard
(`irq_mask_take` / `irq_mask_give` in `kernel/lib/pool_lock.tkb`). A
declaration covers the function from its start until a path may have
unmasked IRQs; a later call needs a new mask or a live guard. A guard that a
variant may hold is no proof before it is matched.

**`locks` is the exception, and deliberately so** (GitHub issue #449). It
propagates like the others -- "does this call path take a lock" is the
question it exists to answer, and an `!{}` effect-free contract still
forbids it -- but it is NOT forbidden inside an interrupt or exception
root. A lock whose acquire masks interrupts composes with a handler: the
handler cannot interrupt a holder on the same core. That is a property of
the lock, not of the call site, and it is why
`linux_user/intrusive_pool` carries an `!{interrupt}` probe that takes a
pool guard. A lock whose acquire does NOT mask is a different matter and
says so with `may_block`, which is forbidden there --
`kernel/lib/task_mutex.tkb` and the kernel's unmasked pool wrappers (#966)
are these, and an interrupt handler reaching one is rejected with the call
path.

`nmi` is the one root that forbids it (GitHub issue #920). The kernel's
world-stop interrupt is a pseudo-NMI: it is raised above the interrupt
controller's priority mask, so it reaches a core whose ordinary IRQs are
masked -- including one that holds a masking lock. Masking is then no
defense, and a handler that took a lock could wait for a holder it has
interrupted on its own core. An `nmi` root's reachable call graph must not
contain `locks`, `may_block`, `allocates`, `logs` or
`requires_irq_unmasked`, and an unknown indirect call is rejected as for
`interrupt`. `nmi` cannot be combined with `interrupt` or `exception`.

Two more things are refused in that graph (GitHub issue #1937). One is a
function that declares `acquires_lock_<rank>_<name>`, whether or not it also
says `locks`. The other is a call that may mask interrupts: `msr_daifset_irq`,
`csrci_sstatus_sie`, a write of the RISC-V `sstatus` or `sie` register, the
AMD64 `cli_irq` or `cli_hlt`, or a function that
declares `masks_irq`. The save under a masking lock is such a call, so a lock that
only tries and never waits is refused too. No function type says whether a
function masks, so every call through a function value counts as one that may,
whatever its effect row says. So does a call of an `extern fn` without an
effect row; a row, `!{}` included, is trusted. A function value that the
handler only stores or passes on is not a call.

A function that declares `kernel_stop` is not counted, nor is a mask that the
graph reaches only through it (GitHub issue #2803): the machine does nothing
after the call, so no code sees that mask. This is what lets an `nmi` handler
reach an invariant stop that masks before it halts. A function that does not
return and does not declare `kernel_stop` is counted as any other.

Nor may the graph contain a call that may unmask interrupts, on the way to a
`kernel_stop` function too (GitHub issue #2560): `msr_daifclr_irq`, `csrsi_sstatus_sie`, a whole write of the RISC-V
`sstatus` or `sie`, the AMD64 `sti_irq` or `sti_hlt`, or a function that
declares `restores_saved_irq`. An
ordinary interrupt would run on top of the section that the handler
interrupted. No function type says `nmi`, so the compiler does not know which
function a non-maskable interrupt enters; in the kernel
`scripts/buildcheck_nmi_entry.py` holds that place to `nmi` functions.

A plain field of a `struct per_cpu` that an `nmi` function reaches may not be used
by other code where one of the two writes, whether or not that code masks
interrupts (GitHub issue #2562; docs/MEMORY_MODEL.md, P5). Make the field a cell.

`debug_stopped` is the same rule for the side that STOPS the machine for a
debugger or a crash report (GitHub issue #920). That stop escalates to the
pseudo-NMI, so a core it holds may own any lock, and the stopping side must
never wait on one. A function that begins such a stop declares the
checker-only word `starts_debug_stop`; every direct caller of it must declare
`debug_stopped`, whose reachable call graph must not contain `locks`,
`may_block`, `allocates` or `requires_irq_unmasked` (an unknown indirect call
is rejected). A `debug_stopped` function may not return a linear value or a
variant carrying one, so the stop token it obtains is spent inside the
checked root and every function it is lent to is reachable from it.
`debug_stopped` combines with `interrupt` and `exception`.

`logs` covers UART and console emission, including recursion through a
logging helper, without a second redundant "reentrant logging" effect. It
stays forbidden in a handler for a reason worth stating: at 115200 baud a
forty-character line is 3.5 ms, and the scheduler tick is 15.6 ms.

`requires_mmu` is another compositional call effect, used by operations such
as intrusive-pool growth whose memory accesses are valid only after the MMU is
enabled. `mmu_off` is a declaration root for the early boot window; it rejects
transitive `requires_mmu` and effect-unknown indirect calls with a concrete
path. It deliberately does not reject every `allocates` effect: bootstrap must
allocate the initial page-table pages through the reviewed static page
allocator. `mmu_off`, like `interrupt` and `exception`, is not legal in a
function-pointer row; `requires_mmu` is.

`unsafe` is no effect (GitHub issue #2137). `unsafe { }` discharges what the
types do not prove, `unsafe fn` states what a caller must show, and which
functions reach unsafe code the compiler derives from the bodies. A function
reaches it when it contains `unsafe { }`, when it calls a function that reaches
it, or when it calls through a value while some function that the program uses
as a value reaches it: a function type does not say which function it holds.
No declaration states it and no function type carries it. `--facts DIR` writes
`DIR/unsafereach.tsv` with each such function: its file and line, `contains`,
`calls` or `value call`, and the callee through which it gets there.
`--forbid-unsafe` refuses a program that has any. The word `unsafe` in a
`!{...}` list is refused.

`noreturn` is a checked contract on a Takibi function and a trusted contract
on an extern function. A Takibi body must have no reachable normal return or
fallthrough path: direct calls to declared non-returning targets and
`while (true)` loops with no exit establish this structurally. A reachable
`return` inside such a loop still rejects; a nested loop's `break` exits only
that nested loop. Branches are checked on every reachable arm. Calls use their
resolved target, not a possibly overloaded or shadowed source name.

Non-returning calls end initialization and ownership paths, and LLVM receives
the function attribute. This proves no normal return, not termination,
progress, or memory safety of the body. Function-pointer rows still cannot
claim this contract. Unknown call targets remain conservative.

`!{noreturn, kernel_stop}` declares a stop of the kernel: after the call the
machine does nothing that needs a value the caller still holds. The word is
an error without `noreturn`, is never inferred, and cannot be written in a
function-pointer row. A Takibi body that declares it may end in another
`kernel_stop` function or in a loop that never ends; a call of a `noreturn`
function without the word is an error there, because resuming a process does
not return either and leaves the kernel running. On an extern function the
claim is trusted. A linear value may be held at such a call, and at no other
call that does not return.

Lock order is checked with two structured checker annotations. An acquisition
function declares `acquires_lock_<rank>_<name>`; its minimum reachable rank is
inferred through resolved direct calls. A function returning the linear token
for a held lock also declares `lock_guard_<rank>_<name>`. While such a token is
live, calling a function whose minimum acquisition rank is less than the held
rank is a compile error naming both lock classes. Consuming the linear token
ends the held-lock fact. Shadowing its source name does not end that fact:
the checker follows the guard until it is given away. It does so on every
path and in every turn of a loop, also while the guard is a value between two
operands of one call. Ranks therefore increase with nesting;
for example, a connection guard at rank 30 may nest a pool guard at rank 40,
while the reverse order is rejected. Rank 40 is the IRQ level (#966): kernel
locks that leave interrupts unmasked rank below it and masking locks at or
above it, a band `scripts/check_lock_rank_wrappers.py` checks. Equal-rank acquisitions are allowed: a
rank identifies a lock class rather than a particular instance, and the
kernel deliberately holds several independent connections in its pool probe.
A lock class with exactly one instance is declared by adding
`single_instance_lock` to its acquisition function. For such a class there is
no exemption: while its guard is live, calling a function from which that
class's acquisition is reachable through resolved direct calls is a compile
error naming the callee, the lock, and the guard binding, because the only
instance is already held and the lock is not recursive. The single-instance
claim is trusted at that one annotation.
These annotations are checker-only and do not appear in function-pointer
effect rows. Because both checks see only resolved direct calls, a call
through a function pointer while any annotated guard is live is a compile
error, and so is a call to a function from which such an indirect call is
reachable through resolved direct calls. Release the guard first, or call
the target directly.

`--facts DIR` writes `DIR/heldguards.tsv`, a TSV report, after type checking,
without changing program acceptance. The columns are `file`, `line`, `column`,
`caller`, `callee`, `guard`, `binding_id`, `guard_type`, `rank`, `lock`, and
`state`. Locations are one-based; caller and callee use the checked function
names (including lowered generic names); an unresolved indirect callee keeps
its source binding name. Sites and guards have deterministic
ordering. Each call that some path reaches gets one row for each lock guard
that is held there, or a row with empty guard columns and state `none`.
Operations that are not calls (an atomic access, `guarded_ref`) are not
included.

The snapshot precedes argument ownership transfer: a guard passed to a release
function is still listed at that call, and disappears at subsequent calls.
Borrowed guard parameters and shadowed outer owners are included; `binding_id`
distinguishes same-named bindings within the caller and is compilation-local.
A guard that a variant may hold is `maybe-held`. A guard inside of a struct is
listed under its own type and the name of the local that holds the struct; one
that has no name yet is `result of 'f'`. Locks acquired without an annotated
token are not listed. The report does not propagate a caller's
held guard into an unannotated callee's body. `held` means live on every incoming
path; `maybe-held` means that some incoming path lacks it. A build assertion requiring a guard must check `held`,
not just a matching guard name. This is a static ownership report, not evidence
of physical lock state or arbitrary control-flow reachability.

`--facts` also writes `DIR/irqmask.tsv` (GitHub issue #2737): at every call whether
interrupts may be masked there, however the function was entered and when it
was entered masked, with the mask guards held, and the functions entered from
outside. It reads the same walk as `requires_irq_unmasked`.

IRQ restoration under an IRQ-masking guard is checked the same way (GitHub
issue #528). A function returning the linear token of a guard whose acquire
saved and masked the interrupt state declares `irq_masking_guard`. A
function that restores exactly a state its caller saved -- the kernel's
`mutex_irq_restore(flags)` -- declares `restores_saved_irq`, and the check
trusts that claim. While a marked guard is live, calling a function from
which `msr_daifclr_irq` is reachable through resolved direct calls, without
passing through a `restores_saved_irq` function, is a compile error naming
the guard. On riscv32 the same holds for `csrsi_sstatus_sie`, which sets
`sstatus.SIE`, and for `csrw_sstatus` and `csrw_sie`
(#2228): one write masks or unmasks as its value says, which is not judged,
so a function that only masks with one declares `masks_irq`.
`csrci_sstatus_sie`, which clears `sstatus.SIE`, only masks. On an AMD64 kernel
target the unmasking instructions are `sti_irq` and `sti_hlt`, and `cli_irq`
and `cli_hlt` only mask (#2697). So is calling one of
these unmasking instructions directly or calling through a
function pointer whose target may be unknown. This also applies when a direct
callee contains an indirect call. A guard passed to the
call is being released rather than held across it, and is not counted. This
exemption uses binding identity: passing a same-named inner variable does not
exempt a shadowed outer guard. With
no guard marked, nothing is checked: a local save and conditional restore
with no outer guard is unaffected. Both words are checker-only.

Guards that save the interrupt mask are given back newest first (GitHub issue
#2227). Each one restores the state it found, so giving back the older of two
first can unmask interrupts under the newer:

```takibi
let a = irq_mask_take();
let b = irq_mask_take();
irq_mask_give(a);   // error: 'b' was taken later and is still held
```

The rule covers the types that an `irq_masking_guard` function returns and the
structs that hold one. Locks that save no mask may be released in any order,
also under such a guard.
- To give a guard back is to pass it to a call that takes it, whatever the call
  does with it. What a call returns counts as the newest guard.
- A guard that moves without a call (`let`, assignment, a struct, a tuple, a
  variant, a `match` arm, `field_take` and `field_put`) keeps its place in the
  order.
- The order is followed on every path. Where paths join and at the head of a
  loop, "taken later on some path" is enough to refuse.
- Refused, because the order would be lost: a value, a parameter list or a
  result with more than one such guard, and such a guard in a `Place`. The
  cases of a variant count one by one.
- A function that may return a linear value while a save of the mask
  (`mrs_daif`) is not yet restored must declare `irq_masking_guard`; otherwise
  its guard would escape the rule.

A saved state in a plain integer has no place in that order, so it may not be
given back under a guard that may be newer (GitHub issue #2472):

```takibi
let f = mutex_irq_save();
let g = irq_mask_take();
mutex_irq_restore(f);   // error: 'g' may have been taken after the save
```

- This holds for every call of a `restores_saved_irq` function, and of a
  function that gives back a saved state that it got as an argument, from a
  global or behind a pointer, or as a constant.
- Accepted: a save after the guard was taken, on every path to the restore, and
  a function that saves and gives back by itself.
- The error advises to keep the saved state in a guard, too.

Trusted: the file that declares a guard type, which builds it from the saved
state and reads that state back, and the claim of `restores_saved_irq`. A
target that saves the mask without `mrs_daif` gets no error for a missing word.

The IRQ mask the kernel uses need not be `DAIF.I` (GitHub issue #920). With
a priority-mask pseudo-NMI, masking is a store to the interrupt controller's
priority-mask register, which nothing here can recognise from its body. A
function with a body declaring `masks_irq` is that store: both this rule and the one
below read every call to it as they read `msr_daifset_irq`, and its body is
trusted rather than summarised -- in particular a `msr_daifclr_irq` inside
it, handing the mask from `DAIF.I` to the priority mask, is not a restore.
On an `extern fn` the word says that the call returns with IRQs masked, as a
context switch does that resumes under the mask, and it is trusted (GitHub
issue #2740). The word is checker-only. `irq_masking_guard` on an `extern fn`
makes its linear result a guard, as on a function with a body.

The `requires_irq_unmasked` walk joins the arms of a `match`, so one mask state
cannot say that a function returns masked in one variant case only. Give the
mask to a guard of that case. A function that masks and returns the guard
declares `irq_masking_guard`, the walk leaves its caller's state alone, and the
guard rule below follows the guard in the case that holds it:

```takibi
extern fn depart() -> usize !{masks_irq};

linear struct Landing[id: usize] { from_irq: usize; }

fn leave() -> Landing[1] !{irq_masking_guard} {
    let from_irq: usize = unsafe { depart() };
    let mut landing: Landing[1] = { from_irq };
    return landing;                    // interrupts are masked while this lives
}

must_use variant Park { Retry; Resumed(Landing[1]); }
```

A `requires_irq_unmasked` call is refused in the `Resumed` arm while the
landing is live, and between the call that returns `Park` and the `match`. It
is accepted in the `Retry` arm and after a landing function consumed the
guard. That the consumer also unmasks is trusted.

A function that must run with IRQs unmasked declares
`requires_irq_unmasked` (GitHub issue #809). A world-stop
back-off needs it: it waits for the other cores to take the stop's interrupt,
and two cores retrying with IRQs masked time each other out forever
(`kernel/models/WorldStopRetry.tla`, variant `maskedbackoff`). The effect
propagates to every caller, like `requires_devices`, and a function-pointer
row may carry it. Reaching it is a compile error in three places:
- from an `interrupt` or `exception` root, which runs masked;
- while an `irq_masking_guard` or `lock_guard_<rank>_<name>` guard is live,
  unless the guard is passed to the call (the callee holds it and is checked
  the same way);
- after a bare mask on the same path: `msr_daifset_irq`, `csrci_sstatus_sie` or a `masks_irq`
  function reached with no guard, or a save (`mrs_daif`, as `mutex_irq_save` does,
  or `csrr_sstatus` outside a `csrw_sstatus` argument) whose
  `restores_saved_irq` restore has not yet run. A function that takes an
  `irq_masking_guard` guard by `sink`, returns a `usize` and is not
  `restores_saved_irq` hands the saved state on as a plain value, so a call of
  it is such a save and a mask (GitHub issue #2737). Saves nest; an inner restore
  leaves IRQs masked. Branches join as "may be masked", and so do the ways
  past the right operand of `&&` and `||`; a loop body's end
  and every `continue` count at the top of its next iteration, where a
  `while` condition is evaluated again, every `break` counts after the
  loop, and a path that ends in a `noreturn`
  call or a `while (true)` with no break masks nothing after it. The
  states follow the paths of the common IR (`lib/ir_bare_mask.ml`): behind a
  `while (true)` only the states at its `break`s count, and a condition that
  is a literal goes one way. A guard
  acquire and a restore with no visible save leave the state alone; the
  guard rule above covers that span. A callee's effect on the mask is
  summarized from its body; an indirect call or a callee with no body
  leaves the state alone. In the masked state a call that may reach a
  function value with an unknown effect row is an error as well, since the
  value may be such a function (GitHub issue #2264): give the function type a
  row, or unmask first. A function that may return with IRQs masked is not a
  value.
The effect set is reviewed in GitHub issue #850.

Effect-indexed invalidation (GitHub issue #493) covers plain handles: the
copyable structs that name a pooled object by slot and generation.
- A function after which a handle of struct type `T` may name a destroyed
  object declares `invalidates_T`. The checker extends that to every function
  from which it is reachable through resolved direct calls. An indirect call
  may invalidate every marked handle kind, including when a direct callee
  contains the indirect call.
- After a call to any of them, every local binding of type `T` is dead.
  Reading one is a compile error naming the call. Shadowing a binding
  does not protect it from invalidation; the rule follows its binding identity.
- A use on any path that may follow the call counts, including the next
  iteration of a loop.
- Assigning the binding, or binding a fresh value, makes it live again.

A handle survives when a linear witness vouches for it.
- A function marked `handle_of_witness` takes exactly one borrowed linear or
  affine argument and returns the handle of the object that argument proves
  alive. The check trusts that claim.
- A binding initialized from such a call, or copied from one that was, and
  not written since, whole or in a field, nor lent for writing, survives every
  invalidating call during which its witness stays live.
- Destroying the object has to consume the witness, so the handle dies with
  it. The witness is the value, not the binding that held it: when the
  binding gets another witness, the handle has none.

The rule covers local bindings of type `T` itself. A handle read from a
record or a global is a fresh value. Whether that value is stale is a
question for run time, and #492's generation checks answer it. Arrays and
structs that contain a `T` are not tracked. Both words are checker-only,
and with neither in use nothing is checked.

`exception` marks a synchronous-exception handler root. Like `interrupt`, it
is a declaration role rather than a callable function-pointer effect, and an
extern function cannot claim it because there is no Takibi body to check.
Its complete reachable call graph must be free of the operational effects and
must not contain an effect-unknown indirect call. It also must not call,
directly or transitively, itself or any other `exception` root. This gives
handlers a statically checked non-reentrant contract; ordinary helper recursion
remains legal when it does not lead back to an exception root.

The masked-caller rule for `interrupt` does not apply to `exception`.
Masking ordinary IRQs establishes the interrupt caller's mask premise.
It does not establish that a synchronous exception occurred or that the
caller has its saved frame. The declaration checks the handler body.
Generated and hand-written entry code supplies the entry context and frame
under its separate ABI and provenance rules.

The RPi3 COW example makes handler installation explicit with a linear
`ExceptionRegistration[core]` supplied once by the privileged boot-entry ABI.
`exception_handler_install` consumes it and returns the installed-handler
lifetime owner. Both structs have private fields in the VM module, so ordinary
Takibi application files can receive and move the capabilities but cannot mint
one. This is a source-level capability protocol over the statically linked
exception symbol; it adds no dynamic handler table.

Its stable COW resource cell is CPU-indexed at the access boundary.  The
erased `CowSlotGuard[core, lock]` carries both the CPU identity delivered by
the exception-entry ABI and the stable cell's address identity.  Every take
and put operation requires the same `core` singleton; the place operation
still uses the guard's one `addr` index to authorize the concrete exchange.
This keeps the current one-cell/core-0 implementation honest without putting
linear owner variants in an array or pretending a multicore cell allocator is
already needed.

Taking a stable cell returns its direct linear variant state together with a
CPU-indexed linear vacancy owner.  Returning the successor state requires
consuming that vacancy; abandoning any handler path is therefore a compile
error.  Takibi permits the required transient direct tuple of
the form `(Variant, LinearOwner)` in function parameters, locals, and return
values.  This does not permit variants behind pointers or inside arrays,
slices, structs, function pointers, or nested tuples.  The tuple's joined
linear kind makes both components ordinary all-path obligations.

The COW handler returns `ExceptionResume[elr]`, a linear one-word owner whose
singleton payload is constructed only from its incoming saved ELR. Assembly
compares that word with the frame's saved `ELR_EL2` before `eret`. An
unhandled fault instead calls the trusted `!{noreturn}` assembly fail-stop, so
it cannot manufacture a resume outcome or reach a normal Takibi return.

Slice 5 adds explicit call-effect contracts to first-class function types:

```takibi
fn discard() !{} {}
let mut uart_rx_handler: fn !{}() -> void = discard;

fn uart_set_rx_handler(handler: fn !{}() -> void) !{} {
    uart_rx_handler = handler;
}

fn USART1_IRQHandler() !{interrupt} {
    uart_rx_handler();
}
```

The row follows `fn` in a function-pointer type so it cannot be confused
with the enclosing function declaration's postfix row. No row means
**unknown**, not effect-free. `!{}` is a checked operational-effect-free
contract; `!{may_block}` permits blocking, `!{allocates}` allocation,
`!{locks}` lock acquisition, `!{logs}` logging and `!{requires_mmu}` an
MMU-dependent operation.
`interrupt`, `exception`, and `mmu_off` are declaration roles and are not
legal in a function-pointer row.

A callback's actual effects must be a subset of the destination contract.
For a concrete Takibi function value, actual means its inferred transitive
body/call-graph effects, not only its declaration row. The checker retains
its concrete source through inferred aliases and static instantiation and
checks each explicit destination after inference: arguments, initializers,
assignments and returns follow the same rule. A nonempty declaration row is
not a closed upper bound on ordinary direct calls. For example, a callback
marked `!{locks}` that calls a `!{may_block}` helper cannot enter a
`fn !{locks}() -> void` contract. A reachable effect-unknown indirect call also
prevents verification of an explicit destination contract. Inferred aliases
called indirectly retain the concrete body's transitive effects; an unknown
row remains unknown. An inferred mutable function value keeps the actual row
of its initial value: later assignments must fit that row. Inferred joins use
the same directional row compatibility; they do not silently union effects
that the initial row does not allow.

An effect-free callback may therefore enter a slot permitting operational
effects, but the reverse is rejected. The result of a function value goes the
same way as the function; a parameter goes the other way, because the caller
passes what the destination type names. So `fn(usize) -> u8` may stand where
`fn({0..<8 as usize}) -> u8` is expected and not the reverse, and a callback
that takes a `fn !{}()` may not stand where it would be given a
`fn !{may_block}()` (GitHub issues #1718, #2295). A parameter written
`usize @ n` for an outer `n` may not become a plain `usize`.

An unannotated Takibi function cannot enter a `fn !{}(...)` slot until its declaration states `!{}`; that assertion
is checked against its complete body/call graph. An extern without an
operational effect remains a trusted effect-free contract.

Indirect calls through explicit contracts use their function-pointer row
during transitive effect analysis. Inferred concrete aliases use their actual
initial row, with every replacement checked against it. An unannotated function pointer remains effect-unknown and is
rejected below `!{interrupt}` or `!{}`. Effect rows cannot be invented with a
cast, and are invariant behind writable pointers and slices so an alias cannot
replace a non-blocking callback with a blocking one. Invariance compares both actual
initial rows when a pointee type is inferred; equal declaration rows alone
are insufficient. Effects still erase completely:
they add no LLVM parameter, field, instruction, or metadata.

### Which functions can be values

A function type holds the parameter types, the result type, an effect row and
whether a call needs `unsafe` (see "unsafe fn" below). A declaration can ask more of its caller, and only a direct call is checked
against that. A function that asks more cannot be used as a value (GitHub
issue #2236). It is a compile error to name one as a local value, an argument,
a field, an element or an assigned global when its declaration has:

- a `where`, `requires` or `borrows` clause;
- a static argument that relates its parameters: a name written in two
  places (`a: usize @ k, b: usize @ k`), a constant, `&global` or an
  expression. A name written once accepts any argument and is allowed;
- a parameter or a result of an affine, linear or must-use type (GitHub issue
  #1745), a result that borrows from an argument, or an erased view;
- the word `interrupt`, or any checker-only word of
  [`EFFECTS.md`](EFFECTS.md) (GitHub issue #2195);
- a body that may return with IRQs masked, in a program that has a
  `requires_irq_unmasked` function (GitHub issue #2264).

Call such a function by name, or name a wrapper that establishes the contract
itself. What a declaration only promises, such as an `ensures` clause or
`noreturn`, does not stop it from being a value; a caller through the value
does not get the promise. `mmu_off`, `exception`, `nmi`, `debug_stopped` and
`devices_unmapped` restrict the function's own body and are allowed.

`--external-entry`, a `vector_table` slot and a function named by
`exception_entry` or `exception_restore` are entered by code that the compiler
does not check. There a `where` or `requires` clause and a relation between
static arguments are errors too. Ownership, effects and the IRQ mask are the
responsibility of the code outside, as they are for an `extern fn`.

### Named synchronous borrowed callbacks

A Takibi function parameter may have an explicit-effect function type whose
arguments include `borrow IndexedOwner[...]`, for example:

```
fn with_guard(phase: borrow BootPhase[ended],
              body: fn !{}(borrow RealGuard[lock]) -> usize) -> usize {
    let guard = bootstrap_take(phase);
    let result = body(guard);
    release(guard);
    return result;
}
```

This is a synchronous scoped parameter, not a closure. Each actual argument
must be an ordinary named Takibi function body with matching borrowed-owner
modes and compatible effects. A consuming target cannot impersonate a borrow.
The indices of a borrowed owner are compared with the parameter's type. Any
other contract that a function value may not have is refused here as well.
The parameter may only be invoked directly: alias, cast, storage, return,
forwarding to another entrance and capture are rejected. Rebinding or
shadowing it is rejected too. The entrance itself cannot escape as a function
value, and an extern cannot declare such an entrance. Ownership/authority
results and nested callback parameters are not accepted by this contract.
Existing erased-view function-pointer restrictions remain in force; no view
representation changes are required by this runtime-guard entrance.

The compiler unions all named targets supplied to each entrance parameter.
Existing lock-rank, single-instance, IRQ-restore, record-mutation and witness
checks use that closed target set. There is no per-caller context
specialization. Unknown or unused target sets keep an opaque-call edge, and
ordinary opaque function pointers remain rejected under a held lock. Each
callback body is still checked under its declared borrow/effect contract;
entering a callback does not grant implicit authority to its callees.

The runtime representation is an ordinary function pointer, without a closure
environment or new allocation. Existing inlining can turn a known callsite
into direct dispatch; a retained generic body or multiple-target entrance may
still contain an indirect call. Inspect the actual generated code before
claiming erasure or cost.

## Cross-File Name Resolution

Function names resolve globally and without regard to the order of files on
the command line. A file may call a function defined in a file that is parsed
later, and no `use` declaration is required for the call to resolve. An
apparent dependency cycle between two files is therefore not a blocker when
what is needed is an accessor.

Compile-time integer constants do not share that property. The constant
environment is populated as the parser walks the file list from left to right,
so a `const` named in a refined bound or an array size must be declared in a
file parsed earlier:

```
File "a.tkb", line 3: refined type bound 'B_LIMIT' is not a known
compile-time integer constant (declare it earlier as `const B_LIMIT: T = N;`)
```

Sharing one ceiling constant across several files therefore requires a file
that precedes all of them. `private` globals remain file-scoped either way;
cross-file access goes through an accessor function, which the first rule
makes free.

Modules (next section) do not change name resolution: names stay flat and
global, a duplicate name is an error whichever modules declare it, and
`use` stays the dependency closure without granting visibility.

## Module and File Privacy (`private`)

### Modules (provisional, GitHub issue #1008, D49/D52)

A module is a privacy unit spanning several files. Its spelling is
provisional until the M2 syntax edition (#1006/#1009).

```
// kernel/arch/arm64/arch.tkb -- the module root
module arch { "mm/mmu.tkb", "mm/user_pte.tkb" }

// kernel/arch/arm64/mm/user_pte.tkb -- a member
use "kernel/arch/@/arch.tkb";
module arch;
private const USER_COW_BIT: usize = 0x0080000000000000;
private(net) fn shared_helper() -> u64 { ... }
```

- The root lists its members, with paths relative to the root file. The
  root belongs to the module, and so does every file it lists. Adding a
  member is an edit to the root.
- Each member declares `module NAME;` before every item except its
  leading `use` lines. A `use` below a module declaration, or below any other
  item, is an error. A member `use`s its root, because a member whose
  root is not in the compile set is refused.
- In a member, `private` means visible to every file of the module. All
  six rules below take this scope (global, function, opaque, view,
  struct field, constant). A file in no module keeps file privacy.
- `private(M, ...)` on a `fn`, `let` or `const` also opens it to the
  named modules. It is allowed in a file with no module. A named module
  whose root is not in the compile set opens nothing there (the grant
  fails safe). A grant opens the declaration that it is written on: another
  overload of the name keeps its own privacy. A declaration may not grant to its own module or name a
  module twice.
- `private const` hides a compile-time constant from every other file or
  module. This covers expressions, array sizes, refined bounds and
  alignments.
- Membership is checked in both directions. The compiler refuses:
  - a member that its root does not list;
  - a listed file in the compile set that does not declare the module, or
    that declares another module;
  - a file that two roots list;
  - a listed file that does not exist;
  - two roots for one module, or a root that also declares a module;
  - two `module` lines in one file, or one after another item.

### File privacy


Without a module, the file is takibi's privacy and trust boundary (GitHub issue #108,
OWNERSHIP_KERNEL.md Stage 2): a narrow, human-reviewed file can force
everything outside it to go through its functions. `private` appears in
six places, all checked at compile time against the referencing
expression's own source file (or module, above), with zero runtime/layout
footprint. A name in a declaration is a reference as one in an expression is:
a target of `vector_table`, `exception_entry` or `exception_restore`, the lock
of `guarded_by`, the stride of `owned_by`, a generic argument, and the global
that an initializer copies:

```
private let mut conn_state: ConnState = ConnState::Listen;   // global
private linear opaque struct PendingTcpEvent;                // opaque type
private linear view EventPending;                            // erased view
struct Chan { private mutex: i32; ... }                      // struct field
private fn address_space_root_slot(root: AddressSpaceRoot) -> usize { ... } // function
private const USER_COW_BIT: usize = 0x0080000000000000;      // constant (#1649)
```

- **Constant** (GitHub issue #1649): every use of a `private const` --
  expressions, array sizes, refined bounds, alignments -- must come from
  its declaring file or module.

- **Global**: every reference (read, write, index, slice, address-of) to
  a `private let` global must come from its declaring file.
- **Function** (GitHub issue #269): every direct call and every use of the
  function's bare name as a value (function pointer) must come from its
  declaring file. Of several overloads, the one that the argument types
  choose is judged. The function's own body, and any file that already holds
  a value the function returned, are unaffected -- privacy gates the
  reference to the function itself, the same "construction-only" shape the
  opaque-type and struct-field rules below already have. Pairs naturally
  with a private representation constructor/unwrap (e.g. an opaque or
  private-fielded capability type) plus one deliberately public accessor
  function in the same file, so outside code gets the capability only
  through that sanctioned path.
- **Opaque type** (any kind: plain/affine/linear): value CONSTRUCTION --
  any cast whose target type mentions the name (`0 as usize as *T`,
  `&x as *T`) -- must come from the declaring file. NAMING the type stays
  legal everywhere (annotations, parameters, passing values through), so
  other files can hold and relay handles; they just cannot forge them.
  The declaring file's functions are the only source.
- **View**: `view Name` / `view Name[args]` minting must occur in the
  declaration's file. Naming and moving the erased permission across files
  stays legal, like opaque handles; only the explicit production site is
  private.
- **Struct field**: reading (`s.f`, `&s.f`), writing, and `offsetof` on a
  `private` field must come from the struct's declaring file; so must
  constructing the struct via a struct literal when it has ANY private
  field (a positional literal writes every field). Non-private fields of
  the same struct stay freely accessible. This is what the accessor
  idiom (a getter taking `borrow KGuard`) and smart constructors
  (`chan_init` establishing Chan's rendezvous invariant) rest on, together
  with the rule for bytes below. Zero bytes are outside that rule.

#### Writing the bytes of a struct with private fields

A private field is a claim on the bytes of its struct outside the declaring
file or module (GitHub issue #2987): no bytes that the file did not write
may stand for the field there without `unsafe`. The rule holds for the
struct and for every type that holds it by value: a struct field, an array
element, a tuple component or a variant payload. It holds for the structs
that the compiler declares too, such as `IoHandle(T)`. These operations need
`unsafe { ... }` outside the file:

- a raw cast that lays the struct over other bytes: `*T as *S`,
  `bytes as *S`, or a literal address `as *S`;
- a writable raw pointer of another type over it: `p as *u8`,
  `slice as *u8`;
- a writable byte view, `p as []u8`, and so every copy or fill through one,
  such as `slice_copy(s as []u8, src)`;
- a header overlay, `bytes as &S` and `bytes as &mut S` (see "Header
  overlays");
- `region_bytes_typed__S(bytes)`, a typed region over bytes.

These need no mark: a read-only byte view (`p as []const u8`), a cast to the
source's own pointee, a copy of a whole value, and `region_into_bytes`,
which consumes the typed region, so that the only way back to `S` is
`region_bytes_typed__S`.

Zero bytes are not covered. `zero_fill`, a global without an initializer,
`region_slot_zero` and the scrub of `publish_begin` make a struct with
private fields in any file, and are refused only when a field's type does
not admit zero (GitHub issue #2986). A field that must never be zero needs
such a type, for example an enum without a 0 case. Writes by a device,
including those of a device protocol or a DMA builtin, by an `extern fn` and
by assembly are trusted.

Two related hardening rules apply (OWNERSHIP_KERNEL.md Stage 2 Part C,
as superseded by Slice 3):

- **Pointer arithmetic/indexing on a pointer to any opaque struct is a
  type error** (`t + 1`, `t[i]`): an opaque type has no size, and for
  affine/linear handles the arithmetic result would be a second tracked
  value conjured without consuming the first.
- **Casting any affine/linear value away is rejected**, including inside
  `unsafe`. Closed variants are the supported Option/Result-shaped
  encoding; null-sentinel ownership is no longer sanctioned.

Known limitation: these checks (opaque handle/view minting, struct field
privacy) are by name/type identity, not by resolved binding, so a local
parameter/let of the same name in a DIFFERENT file could in principle be
misidentified the same way private globals' own check once was (GitHub
issue #214, 2026-08-15, fixed for private globals specifically -- see
HISTORY.md -- a local binding of any kind now shadows a same-named
private global from another file instead of triggering a false-positive
privacy violation; the opaque-handle/view/struct-field checks above were
not part of that fix and may still have the same false-positive gap in
principle, unconfirmed). Private functions (issue #269) were built with
the same locally-bound-names shadowing check from the start, so they do
not have this gap. The declaring file itself remains the trusted
island regardless -- privacy narrows the audit surface to that file, it
does not verify the file's own bodies.

## Tuples

```
(T1, T2, ...)         // tuple type, 2+ components
(e1, e2, ...)         // tuple literal
let (a, b) = e;       // destructuring -- the ONLY elimination
```

Function-local product values (OWNERSHIP_KERNEL.md 5.9, GitHub issue
#120): legal as return types, parameter types, and local `let`
annotations; a bare (untyped) `let (a, b) = e;` also works when `e`'s
type is already concrete (e.g. from a function call whose return type is
annotated). Rejected everywhere storage would be involved: struct fields,
array/slice elements, globals, behind a pointer (either direction), and
casts (to or from a tuple). At least 2 components (`(x)` stays plain
parenthesized grouping, not a 1-tuple). Nesting is allowed at the
type/value level (`(i32, (i32, i32))`), but destructuring itself is not
recursive -- unpack one level per `let`, then destructure the inner tuple
with a second `let`.

**Kind = join of component kinds**: a tuple containing an `affine` or
`linear` component is itself that kind, and inherits every relevant rule
(for `linear`: all-paths consumption, no cast, no storage, no overwrite
while live) at the granularity of the tuple variable -- not per
component. This is what makes returning `(data, obligation)` together
safe: the pair travels as one value through a function boundary and must
be destructured and its tracked component discharged, exactly as if it
had been returned alone.

**Why destructuring only, no `.0`/`.1` projection**: projecting a single
component out of a kinded tuple is partial access -- the same
place-tracking question OWNERSHIP_KERNEL.md's Stage 3 (struct
fields/array slots holding affine/linear values) is scoped to answer.
Restricting v1 to whole-tuple destructuring keeps kind tracking
variable-granular and function-local, with no new machinery.

This was deliberately chosen over Go-style "multiple return values" that
never exist as a value (only at a call boundary): the whole point of
pairing data with an obligation is to observe how the pair is actually
used in real code, which requires the pair to be a value manipulable
inside function bodies, not one that scatters into separate locals at
every call site.

See linux_user/tuple_pair (positive: try-style `(bool, i32)`, a
`(data, obligation)` pair, and nesting); the compile-error companions are
Alcotest cases in `test/test_takibi.ml`.

## Enums

```
enum Name: u16 { V1 = n1; V2 = n2; ... }        // exhaustive
enum Name: u16 { V1 = n1; ...; _; }             // non-exhaustive (trailing `_;`)
```

- The base of an enum is a primitive integer type: `i8` to `i64`, `u8` to
  `u64`, `isize`, `usize`, `u16be` or `u32be`; without one it is `u32`.
  Anything else, `bool` and another enum included, is a compile error
  (GitHub issue #2463).
- A case without a value has the value of the case before it plus one, the
  first one 0. A written or counted value that does not fit the base, or that
  another case has, is a compile error (GitHub issue #2073). `_;` stands once,
  at any place in the list.
- Comparisons are the only operators on an enum. Arithmetic, `&`, `|`, `^`,
  shifts, `~` and unary minus would give a value of the enum that no check has
  seen, so they are errors on every enum, open ones included: cast to the base
  type, compute, and cast back (GitHub issue #2210). On `bool`, `&`, `|` and
  `^` are allowed as well; the others are errors.
- **Exhaustive** (no trailing `_;`): the type guarantees the value is one
  of the named variants. `int as Enum` inserts a runtime switch + trap on
  an unrecognized value (unless the source's static range is already
  provably a subset of the variants, in which case no check is emitted).
  A `match` names a case, and `_`, at most once.
  `match` requires either all variants covered or a `_` wildcard arm; an
  uncovered case with no `_` compiles to LLVM `unreachable`, not a
  runtime trap -- so on an exhaustive enum, the *cast*'s check is the only
  thing standing between an invalid value and real undefined behavior.
- **Non-exhaustive** (trailing `_;`): models an open set (e.g. an
  IANA-registered protocol field). `int as Enum` never traps -- any
  integer is a valid value. `match` requires a `_` arm (listing every
  currently-known variant is not sufficient, since the compiler enforces
  that assumption cannot be made). Round-trip is guaranteed:
  `(raw as Enum) as u16 == raw` for any `raw: u16`, including values
  that only match the `_` arm.
- An empty non-exhaustive enum is a nominal scalar domain over its complete
  underlying representation: `enum GicIntid: i32 { _; }`. Two such domains
  with the same underlying type do not implicitly assign, compare, or perform
  arithmetic with each other. Cross a domain boundary with an explicit cast,
  preferably inside a named conversion function. These casts have no runtime
  representation or validation. A refined integer may be narrowed before it
  is cast into the domain, but refinements themselves still require a
  primitive integer base; there is no `{lo..<hi as GicIntid}` type. Convert
  back to the underlying integer for arithmetic, then validate or narrow the
  result as needed before casting it into a domain. This also models modular
  protocol counters: keep both the wire field and its software shadow in one
  domain, and put wrap arithmetic in a named helper. A comparison with a wider
  shadow is then a type error. Intentional numeric widening crosses two explicit
  boundaries, for example `(index as u16) as isize`.
- `Name::Variant` -- enum variant literal, valid as a compile-time
  constant global initializer.
- `EnumVariant as underlying_type` -- cast to the enum's declared
  underlying integer type. An exhaustive enum whose underlying type is
  unsigned (`u8`..`u64`) also casts directly to `usize` (GitHub issue
  #608): `KernelActivity::IdleLoop as usize`. Every other width, and every
  non-exhaustive enum (including an empty nominal domain), still crosses
  two explicit boundaries.
- Checked integer-to-enum match (GitHub issue #608), exhaustive enums only:

  ```
  match code as KernelActivity {
      KernelActivity::IdleLoop => { ... }
      KernelActivity::Syscall  => { ... }
      miss                     => { ... }   // code names no variant
  }
  ```

  The discriminant `n as E` is not evaluated as a cast and never traps:
  the integer `n` itself is switched on against `E`'s variant values, and
  a value that names no variant takes the `miss` arm. Every variant must
  have its own arm, so adding a variant breaks every decoder until it is
  handled; `_` is rejected in this form, because in an ordinary match it
  means "the rest" and would hide a new variant. `miss` is required -- it
  is what makes this form a match rather than a trapping cast -- and is a
  contextual word, legal only as an arm of this form. `n` is a primitive
  integer or a refinement of one, and every variant value must fit its
  base type. A non-exhaustive enum is rejected: `n as E` already accepts
  every integer there, so use an ordinary match with a `_` arm.

## Match on Primitive Types (GitHub issue #151)

```
fn classify(v: i32) -> i32 {
    match v {
        0 => { return 100; }
        1 => { return 101; }
        -1 => { return 102; }
        _ => { return 999; }
    }
}
```

`match` also accepts a discriminant of a primitive integer type
(`i8`/`i16`/`i32`/`i64`/`u8`/`u16`/`u32`/`u64`/`isize`/`usize`) or a
`{lo..<hi as base}` refinement of one, with each arm naming a literal
value (`N => { ... }` or `-N => { ... }`) instead of an enum/variant case.
Lowers to the same LLVM `switch` instruction an enum/variant match already
uses -- the literal arms become `switch` cases and, when present, the `_`
arm becomes the default target.

An arm may name several literals separated by `|`, sharing one body
(GitHub issue #156 -- OCaml's/Rust's own pattern-alternation syntax,
picked over a comma-separated or brace-set alternative specifically to
avoid this project's own conventions elsewhere: `,` already reads as a
plain list/tuple separator, and `{...}` immediately after `=>` would be
visually confusable with the arm's own body block):

```
fn el0_dispatch(syscall_num: usize) -> i32 {
    match syscall_num {
        64 | 68 => { return 1; }             // write, pwrite64
        99 | 134 | 135 | 167 | 293 => { return 0; } // accept-and-succeed group
        _ => { return -1; }
    }
}
```

Positive and negative literals may mix freely within one arm's list
(`10 | -1 => { ... }`). Lowers to one `switch` `add_case` per literal, all
targeting the same arm block -- the body itself is still emitted once per
arm, not once per literal.

- **A `_` wildcard arm is always mandatory here**, unlike an
  exhaustive enum/variant match: an integer's value space can never be
  exhaustively listed the way a closed set of named cases can, so there
  is no "every case covered, no wildcard needed" path. This holds even
  when the discriminant is a `{lo..<hi as base}` refinement with a small,
  fully enumerable proven range -- the refinement narrows what values can
  actually reach the match, not what the match's own case-completeness
  rule requires.
- **Duplicate literals** (the same value named twice, whether by two
  separate arms or twice within one OR-pattern arm's own `|`-separated
  list) are a compile error.
- **A literal is checked against the discriminant's own base type's
  width** (its full `i8`/.../`usize` range, both ends included:
  `2147483647` is a valid `i32` arm; `isize` and `usize` take their
  narrowest supported width, 32 bits). A negative literal against an unsigned base
  type is out of range and rejected (no wraparound-bit-pattern
  reinterpretation). A literal names its exact value, up to 2^64 - 1 for
  `u64` (GitHub issue #2529). Only at `i64` is a number above the range a
  bit pattern, as in every other literal: `0xFFFFFFFFFFFFFFFF` is -1 there,
  and a second arm of `-1` is a duplicate.
- **A literal outside the declared range of the discriminant is a compile
  error** (GitHub issue #2452): `9 => { ... }` for a value of type
  `{0..<4 as u8}` can never run. The declared range is the one that the
  program writes: in the type of the parameter, the annotated `let`, the
  global or the variant payload that the discriminant names, or in the type
  of the field, element, pointee, function result or cast that it is. A range
  that only a condition, an operator or an initializer gives refuses nothing:
  after `if (c < 4)`, an arm `9` on a `c: u8` compiles, and so does an arm on
  a `let` without a written range.
- Mixing a literal arm and an `enum`/`variant` case arm in the same
  `match` is a compile error: the discriminant's type picks one arm
  grammar, not both.
- Integer patterns do not support ranges (`0..<10 => { ... }`).

## Match on Byte Slices

`match` accepts an `[]u8` (including a `[u8; N..]` refinement) with exact
`bs"..."` content patterns:

```
match component {
    bs"stat" => { return 1; }
    bs"cmdline" => { return 2; }
    _ => { return 0; }
}
```

Each literal arm first compares the runtime length, then compares bytes only
within that proven length. It performs no allocation, raw-pointer indexing,
NUL scan, or bounds trap. Embedded `\0` is an ordinary byte and participates
in equality. The discriminant expression is evaluated once even with several
literal arms.

A `_` wildcard arm is mandatory because byte slices have an open value space.
Duplicate byte sequences are a compile error, including two differently
escaped literals which decode to the same bytes. Integer and enum/variant arms
cannot be mixed with byte-slice arms. A literal shorter than the scrutinee's
proven minimum length is a compile error because that arm cannot match.
Prefix, suffix, delimiter, capture, rest,
glob, regular-expression, and raw-`*u8` content patterns are not supported.
A raw pointer carries neither a readable bound nor a NUL-termination proof and
must cross an explicit bounded slice construction/copy boundary before its
contents can be matched.

## Slices

`[]T` (minimum length 0) and `[T; N..]` (minimum length N) are a fat
`{ptr, usize}` value. `.len` (type `usize`) is the *runtime* length; the
type's own `N` is a compile-time-proven *lower bound* on that runtime
length, not the exact length.

`[]const T` and `[const T; N..]` are the readonly forms (GitHub issue
#724). They admit indexing reads, iteration, subslices (which stay
readonly), `.len`, `slice_eq` and `slice_copy`'s source side; they reject
element stores and every conversion to a writable slice or raw pointer
outside `unsafe`. `[]T` flows into a `[]const T` position; the minimum
length rule applies unchanged. A slice made from an array place reached
through a shared `&T`, or rooted in an immutable global array, is readonly
whatever slice type the cast spells.

A pointer to a struct or array (`&T`, `&mut T`, `*T`, `*align(N) T`, and each
of them with `@ place`) can be
viewed as its bytes with `p as []const u8` (GitHub issue #794): the length
is `sizeof(T)` on the target, and the static minimum is what `sizeof` can
prove without the target layout (0 otherwise). Both access modes reject
inline `no_copy` or `guarded_by` storage. For other storage, reading bytes
cannot invalidate their type's value claims; initialization and lifetime
checks still apply. `p as []u8` needs a mutable source, and `unsafe` when `T`
holds a field whose type claims more than its bytes (Unsafe Operations), or
is or holds a struct with private fields of another file ("Writing the bytes
of a struct with private fields").
When the pointer is a raw one, either view needs `unsafe`, unless it is the
address of a place written there (`&x as []u8`) that no raw pointer reaches.

**No slice covers `io` storage** (GitHub issue #2522): the accesses through a
slice are not volatile, so one over registers would silently drop `io`. The
type `[]io T` is a compile error wherever it is written, as are the slice,
cast or range of an array of `io` elements, of a field reached through
`*io Struct` or an `IoHandle`, and the bytes of a value that holds an `io`
field. `unsafe` does not change that. A slice of structs that have an `io`
field, and a slice of pointers `*io T`, are accepted: their registers are
still read and written as `io`.

**Creation**:
- `bs"literal"` -- a readonly bounded byte-slice literal with compile-time minimum
  length equal to its decoded byte count. This is the concise/default form
  for new bounded literal uses and is also valid as an exact `match` pattern.
- `arr as []T` / `arr as [T; N..]` -- from an array-typed **place**; the
  array's static size becomes the slice's minimum. A place is a variable,
  or (GitHub issue #372) a struct field of array type, reached through a
  pointer (`frame.bytes`), a value struct (`one.remote_ip`), or an array
  element (`conns[i].remote_ip`). A field carries the same static length
  a binding does, so a pooled buffer, whose payload has no variable to name
  it, is usable without `unsafe` through the `&T` or `&mut T` of its slot or
  pin. Through a raw `*T` the slice needs `unsafe` (GitHub issue #2137).
- `s[a..<b]` on a slice or array -- subslice. When `a`/`b` are provably
  in range (constant bounds, including checked `+`/`-`/`*`/`/` expressions
  over literals and `const` names, or a proven `{lo..<hi}` range, including the
  "same-base" pattern `s[v..<v+k]` for the same variable `v` reused on
  both sides), no runtime check is generated and the result's minimum is
  the proven exact length. Otherwise a runtime check against the base's
  actual length is generated (recorded as a trap site).
- `unsafe { p[a..<b] }` on a raw pointer -- UNCHECKED slice construction:
  the length assertion has no compiler evidence behind it, so `unsafe`
  is mandatory. This is the standard way a driver turns a raw MMIO/DMA
  buffer pointer into a slice at a driver boundary, after which every
  further access through the slice is bounds-governed normally. Rejected
  on `*io T`, as every slice of `io` storage is (next paragraph).
- `"literal" as []u8` -- the older explicit conversion remains valid;
  compile-time byte length (NUL excluded) becomes the minimum. It produces
  a readonly slice even when the cast spells `[]u8` or `[u8; N..]`.
  Use `[]const u8` / `[const u8; N..]` for literal-consuming signatures;
  neither literal form can supply a writable slice. Copy into an array-backed
  writable slice with `slice_copy` when mutation is required.
- `s as *T` -- explicit bridge back to the raw-pointer world (the `ptr`
  half only). Casting a slice to anything else is a compile error.
  **When `T` is `u8`, or is exactly the slice's own element type, this
  is unconditionally free** (a byte pointer's size is 1, and casting to
  the slice's own element type is a plain pointer-extraction decay, not
  a reinterpretation, so no proof is needed either way -- this also
  means it works for a target-dependent element type like `usize`, which
  `sizeof` itself cannot resolve at compile time). **Casting to any
  OTHER type `U`** (GitHub issue #218 follow-up, "slice-to-struct-
  pointer" variant) requires the slice's proven minimum length to cover
  `sizeof(U)` -- provable only when `U`'s size is itself target-
  independent (the same fixed-width-primitive/array/packed-struct rules
  `sizeof(...)` uses, via `const_type_size`) and the slice's own minimum
  is a real nonzero lower bound (not a dynamic `[]T` with no proven
  floor). If either is missing, `unsafe { s as *U }` is required; the
  error message distinguishes "proven length too small," "length not
  provable at all," and "size itself not provable here" since each
  calls for a different fix (tighten the type / add a runtime length
  check / this specific cast just can't be proven target-independently).

  **The bridge is one-way.** A bare `*T` carries no length evidence, so
  `p as []T` for a raw pointer `p` is a compile error -- only an
  array-typed place (variable or struct field), a string literal, or an
  existing slice can become a slice (see the forms above). If a length is known some other way,
  `unsafe { p[lo..<hi] }` is the escape hatch, same as any other raw-
  pointer slice construction.

**Stack lifetime**: a slice derived from a local array is tied to the current
stack frame. It may be used locally and passed through a verified `borrow`
slice parameter, but cannot be returned, stored in a global or aggregate,
written through a pointer, or
passed to a potentially retaining plain slice parameter. Subslice, alias, and
slice-to-pointer cast preserve this tie. Global-array and string-literal
storage are not stack-tied. The same holds for every reference, slice and raw
pointer that is made from a local, also inside a struct, tuple or variant, and
on one of several paths: it cannot be returned or stored outside the function,
and it cannot be used after the scope of the local ends (GitHub issues #2085,
#2277 and #2413). An address that became a number is not followed.

**Indexing**: `s[i]` needs no runtime check when `i`'s proven range
satisfies `lo >= 0 && hi <= minimum`, or when one of two checkers proves
`i < s.len`, chosen by the shape of the index (GitHub issue #1007):

- An index into an immutable slice binding, with `i` a term whose steps do
  not wrap, is decided by the linear path facts of "Initialization
  contracts" alone (branch conditions joined by `&&` or `||`, loop
  counters, `min` bindings, immutable `let` aliases of such values and of
  lengths): it is trap-free when they entail `i < s.len` (GitHub issue
  #798). After `if (off >= s.len || s.len - off < 4) { return; }` the reads
  `s[off]` through `s[off + 3]` need no check; so does `s[i]` under
  `if (i < s.len)`, or in `let n = s.len; for i in 0..<n`. z3 re-checks each
  such proof as an index obligation under `--facts rangeobl`.
- Any other index (a mutable slice binding, a region count) is decided by
  the bounded order-contract checker, which proves `i < s.len` for the
  current bindings, including `prefix.len <= s.len && i < prefix.len`, an
  equality such as the fallthrough of `if (n != s.len) { return; }`
  followed by `i < n`, and immutable aliases of numeric values/lengths.

Index loads, stores and element addresses consume the same proof.
Otherwise a runtime check against the actual `.len` is generated.
See "where constraints" for the supported relations and invalidation rules.

**Length narrowing**: `if (s.len >= K) { ... }` upgrades the binding's
proven minimum to `K` for the branch, the same way integer narrowing
upgrades a value's range (see "Refined Integer Types"/narrowing below),
and is subject to the identical kill rule (an assignment to the slice
inside the branch invalidates the narrowing, a second binding of its name
is another variable without the narrowed length, and a slice whose
address the function takes anywhere, or a mutable global one, is not
narrowed at all). `K`
may be a literal, a compile-time `const`, or a target-independent
`sizeof(...)`/`offsetof(...)` value. The fallthrough after an early-return
guard such as `if (s.len < sizeof(Header)) { return; }` carries the same
minimum-length proof. Equality in either order also provides the lower-bound
half of its fact, so `if (s.len == 2) { s[1] }` is trap-free.

**Runtime endpoint evidence**: a guard comparing a `usize` endpoint with
the same slice's runtime length proves a following subslice without adding
a second bounds check. Thus `if (end <= s.len) { s[0..<end] }` and
`if (start <= s.len) { s[start..<s.len] }` are trap-free. The mirrored
comparisons and the fallthrough after an early-return guard are equivalent.
The evidence is tied to the exact endpoint and slice bindings and is killed
if either is reassigned or aliased. Taking either binding's address anywhere
in the function conservatively disables this evidence, including an alias
created before the guard; it cannot justify a subslice of another
slice. Equality with `.len` is valid for an endpoint, but does not make the
same value a valid single-element index. A constant suffix
`s[K..<s.len]` is likewise trap-free when the slice's proven minimum length
is at least `K`; the minimum-length guarantee proves that `K <= s.len` for
every runtime length of the slice.

**`for x in slice_expr { ... }`** -- safe-by-construction element
iteration: the compiler generates the counter, length compare, and
bounds-safe load itself, so there is no index expression to prove safe
in the first place. The slice expression is evaluated once, at loop
entry. `x` is an immutable copy of the element, so a slice whose elements may
not be copied (`struct no_copy`, or a struct with a `guarded_by` field, at any
depth) is an error here (GitHub issue #2241).

**Builtins**: `slice_copy(dst, src) -> usize` copies
`min(dst.len, src.len)` elements forward and returns the count (a
length mismatch shows up only in the return value, never as a trap);
`slice_eq(a, b) -> bool` is `false` on a length mismatch, `true` iff
every element matches. Both names are reserved (defining a `fn`/`extern
fn` with either name is a compile error).
How many bytes one access of `slice_copy` or `zero_fill` moves is not
specified, but the result is always that of moving the elements forward one
by one: elements that are integers narrower than a machine word may
move a word at a time (GitHub issue #2517; not on AArch64). No such access
is misaligned or touches memory outside the slices. A reader on another core
can therefore see any mixture of old and new elements, as before.

**Subtyping**: a slice with a larger proven minimum is a subtype of one
with a smaller minimum (passable wherever the smaller minimum is
required). An immutable `let` binding's annotation never *weakens* an
already-proven minimum (the initializer's stronger proof survives); a
`let mut` binding always uses its declared (possibly weaker) type, since
reassignment can genuinely bring a shorter slice later.

**Design principle -- keep `[]T`/`[T; N..]` to exactly this one shape.**
GitHub issue #318 (string-literal `*u8` casts) considered, then
deliberately rejected, tagging `[]u8` with an additional proof (e.g. a
"NUL-terminated" flag, via the same construction-path-limiting + kill-
rule pattern `embed_file` already uses for its own position
restriction). Multiplying slice/string type variants by proven property
is exactly the usability trap ATS2's `string`/`strptr`/`strnptr` split
became in practice (see HISTORY.md's 2026-08-17 entry) -- a caller has
to know which variant a given call site wants and convert between them,
which stops being "the safe default" and starts being its own tax. If a
stronger guarantee is ever genuinely needed, prefer expressing it as an
ordinary refinement on the existing `usize` minimum (the same literal-
arithmetic folding `[T; N]`'s own array-size position already allows,
see "Arrays and Pointers" below) over introducing a new type or tagged
variant.

## Authority-Derived Region Returns

### Synchronous borrowed byte-I/O descriptors

`io_read_span(bytes)` creates a linear `IoReadSpan[0]` from a writable
byte slice, including an uninitialized output slice. `io_write_span(bytes)`
creates a linear `IoWriteSpan[0]` from an initialized writable or readonly
byte slice. Each descriptor retains the source storage's loan until
`io_span_end(span)` consumes it. End each descriptor on every returning path;
construction alone never establishes output initialization.

The compiler owns the address/length representation. Source code cannot
construct, project, or mutate its private fields. The erased index `0` is
not a storage identity; the checker tracks the originating binding and its
owner loan. `io_span_length(span)` returns ordinary `usize` metadata and
borrows the descriptor, so returning the length does not return the loan.
Helpers may accept `borrow IoReadSpan[0]` or `borrow IoWriteSpan[0]`.

`unsafe { io_readv(fd, span1, ...) }` and
`unsafe { io_writev(fd, span1, ...) }` submit one or more matching spans
synchronously. The descriptor count is the source argument count. Submission
borrows each span without consuming it. Submission arguments and length
access arguments must be named bindings or integer literals; nested
expressions that could consume another argument's loan are rejected.

The backend builds a stack iovec array and invokes the AArch64 syscall ABI
(numbers 65/66) or Linux AMD64 ABI (19/20). Other targets reject these
operations. The raw `usize` result follows the syscall ABI. This boundary
trusts the execution environment to consume the descriptors synchronously
without retaining their addresses. It is not a proof of the syscall body.
Submission grants no initialization facts: an audited output wrapper must
relate successful results to the actual written ranges. In particular, a
total byte count does not automatically certify arbitrary overlapping spans.

### Body-checked argument provenance

A function may place one `borrows` clause after its effects and `where`
clause and before initialization contracts or the body:

```takibi
fn decode(image: []u8) -> ImageResult borrows(image -> image) { ... }
fn map(plan: ImagePlan) -> MapResult borrows(plan) { ... }
fn pair(a: ImagePlan, b: ImagePlan) -> ImagePair
    borrows(a, b -> a, b) { ... }
```

For supported ordinary reference, slice and non-resource pointer parameters,
the compiler also infers non-retention and direct-call result dependencies
from Takibi bodies. A function need not spell `borrows` to preserve a local
referent through such a helper. Explicit clauses remain checked contracts;
the inferred proposal is independently checked by the same provenance rules.

Inference uses finite sets of parameter dependencies for local bindings,
returned values and possibly retained arguments. Branches and loop updates
join dependencies conservatively. A worklist revisits a caller only after a
callee summary changes; recursion is solved by the same monotone process,
not by executing or unfolding the program. Unknown external or indirect
calls may retain their arguments. Failure to establish non-retention does
not mean an empty lifetime dependency: checked local reference arguments
cannot enter the potentially retaining boundary.

Legacy `@` returns retain their separately reviewed authority relation;
inference does not invent a new relation between a guard and raw backing.
Returned dependencies at that boundary are treated as potentially escaping
for automatic non-retention. Separately owned resource results do not become
ordinary borrowed data. Pointer-derived integer results remain conservative:
inference does not erase address provenance or prove integer-address recovery.
Function values cannot erase an inferred result dependency. A function whose
inferred result has no such dependency may still be a function value, but an
indirect call gains no non-retention summary from knowing that implementation.

The inference is a conservative proposal, not general heap alias inference.
Unsupported storage and transfer shapes remain errors. In an inferred
non-resource referent, reassigning or shadowing the local reference wrapper
does not end the original referent lifetime; aliases retain their origins.
Scalar element iteration of an alias-free inferred input or known local
storage view copies values and retains no element alias. These facts do not relax owner consumption or the
explicit-contract loop/storage restrictions below.

Inputs and result sources are distinct parameter names. Result sources must
be drawn from the inputs; omitting the arrow declares no retained result.
These are checked Takibi bodies, not trusted external summaries. A function
with a `borrows` clause cannot also use an authority-derived `@` return
contract or be converted to a runtime function value. Function-pointer types
have no provenance summary, and external declarations cannot carry this clause.

The checker gives each declared input an abstract referent lifetime. It
checks every return and transfer against that lifetime. Consuming a by-value
variant wrapper in a match transfers its payload; it does not end the input's
abstract referent lifetime. This exception does not keep a resource authority
alive after it is consumed. The inline storage of a by-value record or array
is a separate callee-local lifetime: a contract cannot let a slice into that
copy escape by naming the argument as a result source. At a direct call, the result inherits the union
of provenance from the declared result-source arguments. Undeclared input
positions remain potentially retaining. Existing `borrow` pointer/slice
parameters remain non-retaining boundaries for alias-free pointee data.

A checked call also retains the caller-local storage dependency of a fresh
address, including a local reference alias or field projection. A named
`borrow` data parameter remains non-retaining for field/element addresses as
well as the parameter value itself. Activating a checked or non-retaining
data boundary checks that its known authority is still live before the call.

Checked `owned_by` element places seed provenance from their selector owner
when converted to slices, subsliced or directly addressed. Direct references,
pointer projections, reborrows, casts, local struct copies and variant payloads
preserve it. Transfers retain the complete dependency set, including ordinary
stack origins and the separate inline storage of a by-value argument. They
must not retain only the named contract/owner subset. Copying a wrapper value
does not add a dependency on that wrapper's own storage. A shadowed outer
binding recovers its original dependencies when its scope becomes visible
again. An alias-bearing aggregate or variant conservatively carries a
union for the whole value; extracting a scalar checks the source and returns
ordinary copied data. Branches join by union, excluding paths that terminate.
An independent variant case has no provenance; a join with a dependent case
still has the union, even when later code reads only a tag.

Using a derived binding after any of its owners ended is rejected: the owner
was consumed or got another value, or its scope ended. A loan lasts until its
last use, not until the end of its scope, and the rule holds on every path,
also from one turn of a loop to the next. So an owner's name may be used again
when nothing uses the old derived values any more. A reborrow of
a referent (`&p.field`, `&p.array[i]`, or `&*p`) keeps the original provenance.
`&*p` returns the existing address without a load. It cannot turn a raw
pointer into a safe reference or a shared reference into a mutable one.
Taking the address of the local slot holding a loan remains rejected because
writes through that alias would bypass local provenance tracking.

Durable stores, unknown external or indirect transfers, tuple/array loan
storage and foreach traversal of alias-bearing elements remain unsupported
and are errors. Owned/contract-input foreach loans remain unsupported; ordinary local-slice
scalar iteration and standalone local assignments, also in a loop, are
accepted. Compiler builtins are
synchronous boundaries only where their checked operation cannot retain an
alias; `slice_copy` requires alias-free source elements. AtomicWord cell
operations synchronously borrow their cell address, but scalar operands of
cell operations or raw atomic intrinsics cannot carry borrowed-address
provenance, including after a pointer/integer conversion. This conservative
scalar-operand boundary does not prove atomic protocol ordering. `unsafe` cannot
erase provenance. Existing `@` driver contracts keep the separate reviewed
semantics described below; the new aggregate rules apply to checked argument
and `owned_by` provenance, not arbitrary preexisting region sources.

Provenance and clauses erase before LLVM lowering: they add no runtime
metadata or layout fields. The selector mint's uniqueness and its physical
correspondence to the declared storage remain trusted. This is lifetime
checking, not proof of every pointer's physical validity or bounds.

### Owner-derived slices

```
fn net_rx_frame(frame: borrow NetRxCpuOwned[desc]) -> [u8; 1514..] @ desc { ... }
```

A slice RETURN type may carry `@ name` (GitHub issue #106, TAKIBI_CORE.md
post-Slice-6 order item 1), where `name` is a static index appearing in
some `borrow`/`borrow mut` indexed-owner parameter of the same function
(a compile error otherwise, and an integer `@ 3` is rejected too). The
annotation ties the returned slice to that owner: **once the owner is
consumed (released/moved), any later use of the slice -- or of anything
derived from it -- is a compile error** ("slice 'f' is derived from
linear value 'o' and cannot be used after 'o' is consumed"). This is what
makes `net_rx_frame`'s buffer unusable after `net_rx_release` hands it
back to DMA.

- **Caller-side restriction only.** The callee body has no new proof
  obligation -- it may return a slice of a global (as both real backends
  do). An annotation on an unrelated slice only makes callers more
  conservative, never unsound. The annotation is therefore part of the
  declaring driver file's reviewed API contract, consistent with the
  trusted-file doctrine.
- **Checker-only.** Stripped before HM typing; no LLVM/ABI/DWARF
  footprint. Only the `->` return form can carry it (the legacy
  no-arrow return grammar cannot). Everywhere OTHER than a whole slice
  return type, `@` on a slice keeps its existing rejection.
- **Taint propagation** (function-local): binding the call result
  (`let f = net_rx_frame(o);`), an immutable alias (`let g = f;`), and a
  subslice (`let s = f[a..<b];`, including under `unsafe`) all carry the
  tie. Reassigning a `mut` binding to an unrelated value clears it. A use is rejected
  when the owner may have ended before it on some path, also in an earlier turn
  of a loop (GitHub issue #1748).
- **Escapes rejected**: returning a tied slice from the enclosing
  function, or storing one into a global, struct field, array element,
  or through a pointer, is a compile error -- the tie is function-local
  and those would outlive it.
- **A new owner does not revive an old tie**: when the owner's binding gets
  another value, or an inner binding has its name, a value from the first owner
  stays tied to that first owner. It can be used until the first owner ends and
  not after. Reassigning a mutable derived binding clears its tie.
- **Aggregate storage rejected outside checked provenance**: a region source
  outside the checked argument/slot-owner domain above cannot be placed in a
  tuple, variant payload, or struct literal, including
  through nested aggregate literals. The current taint domain tracks direct
  local bindings, not tuple components or variant cases; rejecting the store
  is sounder than silently losing the tie during destructuring or matching.
  Component-shaped aggregate region tracking remains demand-led.
- **Representation changes retain authority**: casts do not discard a
  lifetime tie, including slice-to-pointer, pointer reinterpretation, and
  pointer-to-integer conversion followed by a later cast back. Arithmetic
  and bitwise transformations of a tied address value propagate the same
  tie. A raw pointer may still discard bounds or alignment information; this
  rule preserves only the authority lifetime, so `unsafe` does not become a
  lifetime escape hatch.
- **Indirect local storage rejected**: taking the address of an
  authority-derived local is rejected. A pointer-to-local would otherwise
  hide the tied value behind storage that the direct-local taint domain cannot
  follow. Dereferencing, indexing, or reading a field from a live tied value
  produces ordinary copied data when the result is scalar. A pointer or slice
  result remains tied because it is another address alias.
- **Call-scoped shared record borrow** (GitHub issue #1651, D64 stage 1):
  one exception to the rule above. `&x` or `&x.f` of a local record that
  carries a borrowed slice or pointer is accepted when it is written directly
  as a call argument whose parameter is `borrow &T`, the callee is a named
  Takibi function (not an `extern fn` or an indirect call), and the record
  type holds no affine, linear, must-use, indexed-owner or view component.
  The argument keeps `x`'s ties and its storage: an earlier or later argument
  of the same call cannot consume or release those authorities, and the
  argument itself cannot be checked after they ended. The pointer lives only
  for the call, the callee's `borrow &T` is body-verified non-retaining, and
  slices it reads through the parameter keep the parameter's tie. Inside the
  callee, the parameter, or `&p.f` of it, may be forwarded to another
  `borrow &U` parameter. A `let` binding of the address, a return, a store,
  an aggregate, a retaining `&T` parameter and a `borrow &mut T` parameter
  stay refused. Block-scoped `let` borrows are a later stage of D64.
- **Matching a variant through a reference** (GitHub issue #1651, D67):
  a closed variant `V` without static or type arguments may be a
  `borrow &V` parameter, and `&v` of a local variant, `must_use` included,
  is accepted under the call-argument rule above. Lending a `must_use`
  variant does not handle it: its owner must still match or move it.
  `match *p` with `p: borrow &V` reads the case through the reference
  without copying the variant. A struct payload binds as `&Payload`, a
  pointer into the variant's storage that carries `p`'s tie; other payloads
  bind by value. The binder cannot be `mut`. A payload with an affine,
  linear, must-use, indexed-owner or view part cannot be matched through a
  reference. Anywhere else, `&v` of a variant is refused. In a projection
  chain `p.a.b`, the inner `p.a` is a place, so a scalar or slice field
  may be read through a borrowed record. Copying an aggregate field that
  holds a slice out of it is still refused.
- **Callee retention boundary**: an authority-derived pointer or slice may be
  passed to a named Takibi function only when the corresponding parameter is
  declared `borrow &T`, `borrow &mut T`, `borrow *T`,
  `borrow align(N) *T`, or `borrow [T; N..]`. A plain
  pointer or slice parameter is potentially retaining and rejects such an
  argument. This `borrow` means non-owning and non-retaining for the duration
  of the call; it does not make the pointee immutable.
- **Borrow body verification**: a `borrow` pointer/slice parameter seeds a
  fresh function-local region tie in the callee. Returning it, storing it
  durably, placing it in an aggregate, or forwarding it to a potentially
  retaining parameter is rejected. Pointer/slice aliases loaded through
  dereference, index, or field access retain the tie, while scalar copies do
  not. Copying an aggregate that contains a pointer or slice from borrowed
  storage is conservatively rejected because component-shaped region tracking
  is not implemented. Compiler builtins are a trusted synchronous/non-retaining
  set; `min`/`max` additionally propagate any address taint to their result.
- **Indexed-owner handoff exception**: inside a function with a matching
  `sink IndexedOwner[id, ...] -> LinearIndexedOwner[id, ...]` signature,
  values derived from that sink may be stored durably or passed onward. The
  returned linear owner represents the outstanding retention obligation, as
  in `net_transmit`. This is a narrow reviewed signature contract, not general
  heap inference or proof that a particular stored address is cleared on
  completion.
- **Trusted declarations and ABI**: an `extern fn` body is unavailable, so a
  `borrow` pointer/slice parameter there is a trusted declaration. Borrow
  modes and region ties erase; raw pointers and slices retain their ordinary
  LLVM calling convention.

See the retired `examples/net_rx_use_after_release_wrong` for the focused
compile-error fixture; the real positive fixtures are the network
examples themselves, whose frame access all flows through the annotated
`net_rx_frame`.

### Authority-derived linear guards

A whole return type may use `-> Guard[lock] @ phase` when `Guard` is a
linear indexed runtime owner or linear erased view, and `phase` names a
static index of a borrowed indexed authority parameter. The guard's own
indices need not equal the authority index. All matching borrowed arguments
constrain the returned guard. The authority argument must be a directly
tracked binding, not a temporary or a field projection.

The returned guard and its moves retain that authority loan. Consuming the
authority, or leaving a local authority's lexical scope, is rejected while a
derived guard remains live. Release the guard before ending the phase:

```
let guard = bootstrap_take(phase);
use_guard(guard);
release(guard);
end_phase(phase);
```

A type used by such a return is a scoped-guard family. Borrowed and terminal
`sink` parameters of that family are checked as non-retaining: they cannot
return the received guard, store it durably, hide it in an aggregate or behind
an address, or forward it to an owning retaining parameter. A terminal sink
may release it or forward it to another checked terminal sink. Returning a
newly derived guard requires an explicit return relation to a borrowed
parameter. An extern terminal declaration remains trusted, as with existing
borrowed pointer declarations; an annotated guard constructor itself must
have a Takibi body.

A call cannot take both a tied guard and its consumed authority as sibling
arguments, including a temporary guard. An authority cannot get another value while a guard from it is not
consumed. A new binding with the name of either one hides it and ends nothing. Aggregate/global/return
escape and function-value erasure remain rejected. The existing pointer and
slice lifetime rules are unchanged.

This relation erases completely: a runtime guard keeps its existing layout,
and a view stays erased. The constructor's claim that its returned guard
represents the borrowed authority remains a reviewed API contract, not a
proof of the physical resource or scheduler state.

### Witnesses made under a guard

What a function finds out while it is lent the guard of a lock is known for that
hold of the lock (GitHub issue #2140). When a call is lent a guard, by `borrow`
or `borrow mut`, and its result is or contains a linear or affine value, the
result is tied to that guard. A use of it after the guard is consumed is a
compile error, also when the lock is taken again, or on one path only:

```
affine view InUse[slot: usize];
fn check(g: borrow PoolGuard[l], slot: usize @ s) -> Maybe(InUse[s]) { ... }

let mut g = pool_take();
let Maybe::Some(w) = check(g, slot) else { ... };
pool_give(g);
g = pool_take();
use_slot(g, w, slot);      // error: 'w' is of the earlier hold; check again
```

A type whose values stay good without the lock says so after its static
parameters:

```
linear struct Operation[pool: addr, key: usize] outlives_guard { ... }
private linear view Current[process: usize] outlives_guard;
```

`outlives_guard` is a claim that the reviewer checks: something other than the
lock keeps the value true, such as an owner that is the only one, a count in the
record, or a state that was written into the record under the lock. It may stand
on a linear or affine struct, view or opaque struct, and is an ordinary
identifier elsewhere. The types that the compiler makes for regions, slots,
tables and pins have it; `RegionHeldView` does not.

- A guard is the result of a `lock_guard_*` function, a type declared with
  `guards(S.lock)`, or a type that some access of guarded storage is made with.
  A guard is not itself such a result. A struct, tuple or variant that holds a
  guard is lent as the guard is.
- An owner taken out of a tuple, struct or variant is judged by its own type. A
  number beside a witness is a copy and free.
- A function that takes a tied value, by value or by `borrow`, and returns a
  linear or affine value whose type has no `outlives_guard` passes the tie on.
- A function may return a guard beside a witness, after it took the lock or was
  given the guard (GitHub issue #2831). The witness is tied to that guard where
  the caller takes a tuple apart into names, `let (g, w) = check(slot);`, and it
  ends when that name gives the guard up, also when it moves the guard to another
  name. A function that is lent another guard, as under nested locks, ties the
  witness to both. A guard beside a witness in a struct or a variant case, or a
  tuple that is used as a whole, is refused at the call.
- A call may take the witness together with the guard that it is tied to:
  `finish(g, w)`. The called function is checked by the rule for parameters
  below. Whether a function that is lent a guard gives the lock up and takes it
  again is not checked.
- A variant result may be tied by hand, `-> Maybe(InUse[s]) @ l`, with the
  `@ name` of a guard-derived pointer. That tie holds also for a type that is
  declared `outlives_guard`. An `extern fn` cannot have it, and a function with
  it is no function value.

The same holds for a parameter (GitHub issue #2596). A function that receives a
guard by value, `sink` or `borrow mut` can end it. Such a function may not use,
after it consumes or moves the guard, another parameter whose type is or
contains a linear or affine value without `outlives_guard`, nor a value that it
made from one:

```
fn finish(g: sink PoolGuard[l], w: InUse[s], slot: usize @ s) {
    pool_give(g);
    let g = pool_take();
    use_slot(g, w, slot);  // error: 'w' came in beside the guard that ended
}
```

Nothing is written on the parameter or at the caller. With two guard
parameters the end of either one counts. A move of the guard counts also when
the lock stays held, as in a transition that gives the guard back in its
result. Use the parameter before that move, or declare its type
`outlives_guard`. Not checked: a parameter that is a `&T` or `&mut T`, and one
value that holds both a guard and a witness.

### Guard-derived pointers

```
fn shared_access(g: borrow KGuard[lock]) -> *Shared @ lock { ... }
```

A pointer RETURN type may use the same checker-only `@ name` relation
(GitHub issue #128), with `name` supplied by a `borrow`/`borrow mut` indexed
owner or view parameter. The returned pointer and its local aliases become
unusable once that authority is possibly consumed. In particular, consuming
`g` with `kunlock` before `data.field`, `*data`, or an alias use is a compile
error. Returning the tied pointer or storing it durably has the same escape
rejection as a tied slice.

A shared `borrow` of a struct or an indexed owner is passed by value, so its
inline fields lie in the called function's own copy. Returning the address of
such a field, or a slice of it, is a compile error, also through a local alias
and under a matching `@ name` (GitHub issue #2324). Take `borrow mut` to return
a part of the caller's owner. A pointer or slice that is stored in a field does
not point into the copy and may be returned.

A pointer or reference result may also name a concrete global address,
for example `fn shared_access(g: borrow KGuard[&shared_lock]) -> &Shared @ &shared_lock`.
The declaration must be a Takibi function body and have exactly one
`borrow` or `borrow mut` linear indexed owner or view with that same
global address among its static indices. An ordinary pointer argument
with the same address identity does not satisfy this rule. The call must
use a tracked authority binding, and the result has the same expiry
and non-escape rules as a named-index result.

Only return position gives `*T @ name` this region meaning. In parameter
position it retains the static address-identity meaning described under
"Static address/place identities": the pointer is still an ordinary runtime
argument related to the erased `name`. A region-annotated pointer return is
stripped before HM typing and LLVM lowering, so the accessor returns exactly
one plain pointer and its guard parameter remains erased.

This is a caller-side lifetime contract, not a proved lock invariant. The
declaring module is responsible for making the accessor return data actually
protected by that lock. The return relation establishes that callers obtained
the pointer through the annotated accessor and cannot use it after consuming
the particular guard. Marked destructive calls additionally undergo the loan
check below, even when the guard stays live. Representation changes preserve
this lifetime tie, and the aggregate-storage barrier applies identically to
guard-derived pointers. Passing one across a direct named call is governed by
the same verified `borrow` callee boundary as an owner-derived slice.

The retired `examples/rtos_demo` is the real positive use: its private `Shared` value is
reachable only through `shared_access(g)`. The focused
the retired `examples/guard_pointer_after_unlock_wrong` fixture consumes the guard and
then attempts a field read through the old pointer.

## Explicit Loan Transfer

A private Takibi function annotated `!{loan_transfer}` transfers the returned
pointer's lifetime from its first borrowed authority to its second:

```takibi
private inline fn record_transfer(source: borrow PoolLive[g],
                                  destination: borrow ProcessRunning[g])
    -> *Record @ g !{loan_transfer} {
    return pool_payload(source);
}
```

The signature must have exactly two `borrow` parameters of indexed affine or
linear struct/view types and a pointer return annotated with a named static
index present in both authorities. `sink`, `borrow mut`, plain values, extra
parameters, public definitions, externs, and slice returns are rejected.
The body must return a pointer derived only from the original first parameter;
raw global/stack pointers, pointers derived from the destination, and loans
of a shadowing binding do not satisfy this obligation, on any path. Ordinary retention and
aggregate barriers still apply. The annotation cannot be carried through a
runtime function pointer; taking the annotated function as a value is rejected.

Both transfer arguments must be directly tracked local/parameter bindings.
Ordinary region-returning calls also support the stored linear owner field of
an indexed holder; the result depends on that whole holder, whose consumption
moves the field. Temporaries and other projections cannot silently lose the
lifetime dependency.
At a direct call, only the second authority becomes the returned pointer's
lifetime dependency. The first proof may subsequently be consumed, while all
pre-existing pointer aliases retain their dependency on it. Consuming the
second authority forbids further use of the transferred pointer. Destructive
record calls retain their independent overlapping-loan checks.

An ordinary pointer-returning wrapper may return a loan tied only to its
borrowed authority parameters named by its own `@ index` result. Local proof
loans cannot escape this way. At its caller the ordinary result remains tied
to every matching borrowed parameter; only `loan_transfer` selects just the
second parameter. Functions with authority-derived return contracts cannot
be used as runtime function pointers, whose types cannot carry that relation.
Returning a loan does not permit retaining it in a field,
global, or other durable storage.

The annotation is a reviewed assertion that the destination protects the
same allocation or domain throughout its lifetime. Equality of an erased
index does not prove this physical relationship, lock exclusion, or mint
uniqueness. Private source/destination mints and the transfer boundary must
establish it. The checker verifies the signature, original source provenance,
and caller lifetime; it does not infer the scheduler's remote-free protocol.
The annotation itself adds no runtime operation, pin, or lock. The function
still has its ordinary runtime arguments and call unless inlined.

## Destructive Record Calls and Authority Loans

`record_mutates_<Authority>` is a checker-only destructive-boundary annotation.
The function must have a Takibi body and exactly one indexed affine/linear
parameter of that authority kind; `borrow`, `borrow mut`, owning and `sink`
forms are supported. Only one such annotation is permitted per function.
The first static index identifies the affected record incarnation or protected
record domain (a guard may cover many records). Mints must ensure that distinct
indices within one authority kind protect disjoint records. Later indices, such
as lifecycle state, do not establish record separation. The annotation asserts a footprint, not that the compiler
has inferred a physical free from arbitrary writes or raw-pointer operations.

For example, a destructor may have this signature:

```takibi
fn release_record(owner: sink RecordOwner[record])
    !{record_mutates_RecordOwner} { ... }
```

A local pointer obtained through `record_at(owner) -> *Record @ record` cannot
be used after `release_record(owner)`. The destructive call is rejected
even when it merely borrows the authority, or destruction occurs through an
aliasing owner minted separately. Use the pointer for the last time
before releasing the record; copying a scalar out of the record does not retain
a loan.
Pointer/slice aliases and address-preserving casts retain the source authority.

The check includes borrowed pointer/slice parameters, unnamed arguments of the
destructive call, and earlier argument temporaries while later arguments execute.
Thus `read(record_at(owner), release_value(owner))` is rejected if the second
argument can reach a marked destructor. This does not depend on a local pointer
binding. Existing aggregate-storage and lifetime-escape rejection still apply.

Different literal first indices of the same authority kind establish separation
under the mint's identity contract. Different symbolic or existential names do
not; reopening one numeric handle twice must not manufacture physical separation.
Different authority kinds are conservatively possibly aliased, regardless of the
pointee type or casts used by their accessors. A guard index naming a lock, a
Running index naming a slot, and an owner index naming a generation therefore
cannot be compared as though they were one identity domain.

A built-in `RegionPin(T)` independently keeps its payload allocated until that
pin is consumed. A loan through such a pin survives destructive calls named for
other authority kinds, while consuming the pin still invalidates the loan.
The exception recognizes compiler-generated pin provenance, not a user type
with a similar name. A call explicitly naming that pin kind as its destructive
authority still undergoes the ordinary same-kind check.

Direct-call reachability propagates destructive effects into wrappers. Wrapper
footprints and unknown indirect calls are conservative: while a loan is live,
they may destroy any relevant record rather than inferring separation from
parameter names. Precise helper-footprint substitution and general dynamic
separation witnesses are not implemented.

The checker inserts no pin, counter, branch, ABI operand or lock operation.
Correct authority mints, complete destructor marking, the allocator/reclamation
protocol, and cross-core state transitions remain trusted. The rule excludes
local overlapping lifetime loans at marked boundaries; it is not a proof of
field-race exclusion or that an arbitrary remote free honors the protocol.

## Arrays and Pointers

- `[T; N]` decays to `*T` when used as an ordinary value (e.g. a function
  argument). Can only be *declared* at local/global scope.
- Array-size `N` may be a literal integer, the name of an earlier
  `const` declared with a bare literal integer initializer, or
  `+`/`-`/`*`/`/` combining those (parentheses allowed), e.g.:
  ```
  const QUEUE_SIZE: usize = 16;
  let mut ring: [T; QUEUE_SIZE];
  let mut pair: [T; QUEUE_SIZE * 2];
  ```
  A negative constant of a signed type is written `const K: i32 = 0 - 3;`;
  its value must fit the type (GitHub issue #2079).
  Resolved entirely in the parser; no forward references. This arithmetic
  folding applies only to the `[T; N]` grammar position -- an ordinary
  global `let`'s own initializer cannot fold arithmetic between two
  named constants (`let X: i32 = A + B;` is a compile error; a plain `as`
  cast chain or a same-value reference to one earlier global *is*
  supported as an initializer, see "Global Constant Folding" below).
- An uninitialized global array/variable (`let mut heap: [u8; 256];`) is
  emitted as LLVM `undef`, relying on `startup.S`'s BSS zero-clear for a
  well-defined runtime value.
- `unsafe { p[i] }`, `unsafe { p[i] = v }`, and `unsafe { p[lo..<hi] }` on a raw pointer `*T`
  are low-level signed-displacement operations, distinct from array/slice
  indexing: they require `isize` (or a refined integer whose own base is
  `isize`), carry no array-length guarantee, and get no runtime bounds
  check at all (raw pointers are the unsafe escape hatch; the compiler
  does not track allocation provenance, so `ptr1 - ptr2` is only
  meaningful when both derive from the same allocation).
- **`*T` where `T` is itself pointer-shaped is always a compile error**
  (`**T`, `*align(N) *T`, `*io *T`, and so on through any struct/array/
  field nesting, GitHub issue #239) -- no `unsafe` escape, unconditional.
  Nested indirection introduces ownership/lifetime/provenance questions
  the language does not otherwise need to solve, and a repo-wide survey
  found zero genuine uses. Enforced at both the type-annotation level
  (`lib/types.ml`'s `of_ast_in_scope`, the sole `Ast.type_expr -> ty`
  conversion point) and at the four `ty`-level "minting" sites where a
  `**T` can arise purely through inference with no `Ast.TypePtr` AST node
  to catch it: a bare array-of-pointers variable decaying to a pointer,
  address-of on a pointer-typed local or pointer-typed struct field, and
  an array-of-pointers struct field decaying on read (`let mut p: *u8 =
  ...; let pp = &p;` used to compile to a working `**u8` binding before
  this closed). `io` is a qualifier, not a pointer layer, so it is
  stripped before checking -- `*io T` stays legal as long as `T` itself
  is not pointer-shaped.

### Global Constant Folding

An immutable global's initializer can be a bare literal/struct literal
(always supported), an `as`-cast chain (`let X: i32 = 0x80000000 as
i32;`), a unary-minus literal, or a reference to an *earlier* immutable
global with its own constant initializer (`let Y: [u8;4] = X;` --
supported uniformly for scalars, arrays, and structs). Where the type is a
function pointer, the initializer, or a field or element of one, may be a
function's name (`let mut hook: fn(u8) -> void = discard;`), declared before
or after the global; its type, effects and contract are checked as for any
other function value (GitHub issue #2272). It can also be a call of an
initializer function, below. General
constant-expression arithmetic between two named constants
(`let X: i32 = A + B;`) is deliberately **not** supported here --
`static_assert`'s own condition folder (see "Statements" above) does
support arithmetic between compile-time constants, but only to decide a
boolean, never to produce a new named constant a later declaration could
use. Referencing a `let mut` global, or a global declared later in the
(concatenated) source, is a compile error.

**Initializer functions** (GitHub issue #2272). A function whose whole body is
`return { ... };`, a struct literal, gives a global its first value:

```takibi
fn locked_cell_initial(T: type, value: T) -> LockedCell(T) {
    return { value, mutex_initial() };          // in locked_cell.tkb
}
let first: Handler = { discard };               // in another file
let mut handler: LockedCell(Handler) = locked_cell_initial(first);
```

The literal obeys the rule for private fields, so only the file that owns the
type can write such a function, and any file can call it. The compiler works
the call out: the parameters are replaced by the arguments, which are
themselves initializers. The function has no run-time code. A call at run
time, its use as a function value and as an `--external-entry` are errors, so
it can return a `no_copy` struct without copying one, and cannot store a fresh
lock over a live one. One that nothing calls is no unused function, as an
unused constant is none. Each part of the literal is a literal, a parameter, an
immutable global, a function's name, or a call of another initializer
function. The function has no effect, no `where` or `requires` clause and one
definition, and its result cannot be or hold a permission: an affine or linear
value, or an erased view. A call of any other function in a global's
initializer is an error.

## Non-Raw Reference Types: `&T` / `&mut T` (GitHub issues #314/#319)

`&T` (shared) and `&mut T` (exclusive) are references to a plain named
struct value -- structurally distinct from `*T` (a separate `Ast.type_expr`/
`Types.ty` constructor, not a qualifier on `TypePtr`), so a raw-pointer
`unsafe` mandate that might land in the future (see "Known Limitations")
never has to special-case them. They exist to give ordinary
pass-by-reference parameters (`pool: *GrowablePool`, passed purely to avoid
copying and dereferenced only through ordinary field access) a type that is
provably non-arithmetic and non-forged, without disturbing `*T`'s own,
already-pervasive, arithmetic-capable role in drivers and wire-format code.

```takibi
struct Pool { count: usize; }

fn bump(p: &mut Pool) { p.count = p.count + 1; }   // may write fields
fn peek(p: &Pool) -> usize { return p.count; }      // read-only

fn f() {
    let mut pool: Pool = {0};
    bump(&pool);           // &pool synthesizes &mut Pool here (parameter-directed)
    let n = peek(&pool);   // &pool synthesizes &Pool here -- same call-site spelling
}
```

- **Minting is unchanged `&expr`.** There is no separate mint syntax:
  `&expr` (`AddrOf`) keeps its existing grammar and restrictions exactly
  (a bare variable, struct field, array/slice element, or explicit
  reborrow -- `&s`, `&s.field`, `&arr[i]`, `&*p`; a local must be mutable
  to be addressed, globals are always
  addressable; linear/indexed-owner/erased-view/variant/singleton targets
  are rejected). Only the *type* `&expr` produces changes, resolved from
  context: a function argument or `let` annotation of type `&T`/`&mut T`
  directs `&expr` to mint that type; with no such directing context (an
  unannotated `let`, a not-yet-migrated `*T` parameter, any other use)
  `&expr` still synthesizes plain `*T` exactly as it always has. This is
  why migrating one function's parameter from `*T` to `&T`/`&mut T`
  requires no changes at any of that type's existing `&expr` call sites.
- **Field access.** `r.field` (read) works through either `&T` or
  `&mut T`. `r.field = v` (write), and `*r = v` through a `&`/`&mut`-typed
  place, is a compile error for `&T` -- only `&mut T` may write. This is a
  real, new correctness guarantee `*T` never had (no const/mut pointer
  distinction exists for `*T`).
  The same restriction applies to nested fields, inline array elements and
  explicit `(*r).field` places. Their addresses may produce a shared
  reference, but cannot produce a mutable reference or a writable raw alias
  through a shared reference. The shared reference itself does not become a
  `*T` either, except by a cast in `unsafe` (GitHub issue #2158; see
  "Widening/narrowing casts" below), and a write through any `*T` needs
  `unsafe` as well (see "unsafe { ... }"). So safe code cannot write what a
  `&T` names. Inside `unsafe` the compiler does not refuse a write through a
  pointer made from `&T`, although the write breaks the memory model unless
  the storage is a cell.
  An inline array reached through a shared reference becomes a readonly
  slice (`[]const T`) when converted with `as []T` or subsliced, at any
  field, index, or `(*r)` depth (GitHub issue #724). The readonly type
  travels with the value through copies, subslices, struct fields and call
  arguments: element stores, `&s[i]` as a writable alias, a cast to a raw
  pointer outside `unsafe`, a cast back to `[]T`, and passing it where `[]T`
  is required (including `slice_copy`'s destination) are compile errors.
  Such a field cannot decay to a bare `*T` either. This is a permission
  guarantee for the slice derived from `&T`. A write of the storage while
  such a slice is in use is a conflict like any other (see "Exclusivity"
  below).
- **No arithmetic, no indexing, no other casts -- bit-opaque, no `unsafe`
  escape.** `r + 1`, `r[i]`, and any cast into `&T`/`&mut T` other than
  the two forms below are compile errors, unconditionally (forgery
  -proofness is the entire point of this type, so there is no `unsafe`
  override, mirroring affine/linear's own "no cast-away" rule).
- **Widening/narrowing casts, asymmetric.** `&mut T` widens to `*T`, with or
  without a cast, and `&T` and `&mut T` cast to `usize`, with **no** `unsafe`
  -- an address that
  really did come from `&x` needs no further justification, the same
  principle already established for affine-handle casts built from a real
  object's address. `&T` does not widen to `*T` (GitHub issue #2158): `*T` has
  no read-only form, so the step would drop the promise that `&T` only reads.
  It is refused wherever a value meets the type of its destination (argument,
  assignment, `let`, result, element, part of a tuple, payload), inside
  `unsafe` too, and has to be written as `unsafe { r as *T }`. A function that
  only reads takes `&T` instead. A string literal is still a `*u8` although
  its bytes are read-only; a write through it needs `unsafe` as through any
  raw pointer.
  The reverse -- asserting a raw `*T` is actually a
  live, correctly-typed, non-aliased value and building a `&T`/`&mut T`
  from it -- is legal ONLY from the exact same pointee type, and always
  needs `unsafe`:
  ```takibi
  fn take(p: &Pool) -> usize { return p.count; }
  fn f(raw: *Pool) -> usize {
      return take(unsafe { raw as &Pool });   // asserts raw is live
  }
  ```
  A part of the pointee is the same assertion (GitHub issue #2137):
  `&raw.field` or `&raw.items[i]` as a reference needs `unsafe`, and
  `&raw.field` as a raw pointer does not.
  An already-`&`/`&mut`-typed source may also cast to `&T`/`&mut T` of the
  same referent with no `unsafe` (an explicit reborrow); `&mut T` widens to
  `&T` this way (and via ordinary argument passing), never the reverse.
  A byte slice may also be viewed as a wire header (GitHub issue #637):
  see "Header overlays" below. No other source type may cast to
  `&T`/`&mut T` at all, not even under `unsafe` -- fabricating a reference
  from an arbitrary integer or an unrelated pointer type would defeat the
  entire point of this type.
- **Header overlays.** `bytes as &T` / `bytes as &mut T`, where `bytes` is
  a `u8` slice, views the slice's first bytes as a header, without
  `unsafe`:
  ```takibi
  struct packed be TcpHdr { src_port: u16; dst_port: u16; seq: u32; ... }
  fn ack_of(tcp: borrow [u8; 20..]) -> u32 {
      let h: &mut TcpHdr = tcp as &mut TcpHdr;
      return h.ack as u32;
  }
  ```
  Accepted only when every byte pattern is a valid `T` and the bytes are
  there: `T` is a `packed` struct with no declared `align(N)`, every field
  is an integer (host or wire order, unrefined), an array of such, or such
  a header in turn. The slice's elements must be `u8` (GitHub issue
  #2234): the minimum length counts elements, and a header over other
  elements could write bytes that their type excludes (no `bool`, enum, refined integer or pointer field); and
  the slice's proven minimum length covers `sizeof(T)`. `&mut T` needs a
  writable slice; a readonly `[]const u8` gives only `&T`. A header that is or
  holds a struct with private fields needs `unsafe` outside their file, for
  `&T` as for `&mut T` (GitHub issue #2987). The reference is
  derived from the slice, so it carries the slice's borrow like any
  slice-derived pointer: it cannot be stored in a global, a field or a
  place, or returned past the slice's lifetime. Field access through it is
  not raw access.
- **Legal positions.** Function parameters and local `let` bindings remain
  supported. An authority-indexed return `&T @ g` or `&mut T @ g` is also
  legal when `g` identifies the borrowed or sunk lifetime authority required
  by the existing region-return rules. The result and address aliases copied
  from its fields retain that authority: consuming or invalidating the owner
  before a subsequent read or write is a compile error. Converting or slicing
  an inline array field borrows its containing place, including nested fields
  and explicit dereferences; it retains that place's authority. Slices of
  inline arrays in local or by-value parameter records cannot escape the
  function. Copying a whole record or array remains a value operation. Private
  `loan_transfer` functions may transfer this loan to their destination guard
  under the same rules as indexed pointers. An unindexed reference return,
  struct field, global, or array/slice element remains rejected. This is an
  authority loan check, not a general lifetime analysis for local references.
  Returning a local address or its aliases, or relabelling an unindexed
  reference parameter with an unrelated authority, is rejected. Raw-pointer
  to reference conversion remains an explicit unsafe mint assertion.
- **Exclusivity.** While a place is lent as `&mut T`, nothing else may access
  it; while it is lent as `&T`, nobody may write it, except cells through
  atomic operations. A borrow lasts until its last use, not to the end of its
  scope. [docs/MEMORY_MODEL.md](docs/MEMORY_MODEL.md) section 3 states the
  rules, also for slices. A conflict is a compile error that names both places
  (#2510, #2135):

  ```text
  let a: &mut Rec = &x;
  let b: &mut Rec = &x;  // error: the borrow in a is still in use
  b.v = 2;
  a.v = 3;
  ```

  With `a.v = 3;` before `b` is made the program is accepted. `two(&p, &p)` is
  an error too. So are two places that only may overlap, as
  `two(&rows[i], &rows[j])`, on every path, in every turn of a loop, and when
  the second access is in a function that is called. Two places are apart in
  these four forms and in no other:

  1. different constant indices, `rows[0]` and `rows[1]`
  2. different fields, `rows[i].a` and `rows[j].b`
  3. constant ranges that do not overlap, `s[0..<4]` and `s[4..<8]`
  4. the two sides of a split, `s[0..<k]` and `s[k..<n]`, with the same `k`: a
     local that got another value in between, also in another turn of a loop, is
     another `k`

  A check such as `if (i != j)` is none of them. The program uses the first
  borrow for the last time before it makes the second one, reads what it needs
  by value first, or makes both slices from one split:

  ```text
  let head = s[0..<k];
  fill(head, s[k..<s.len]);  // accepted
  fill(head, s[m..<s.len]);  // error: nothing shows that the two are apart
  ```

  A slice taken from a mutable global that holds a slice may be of any
  memory, so it is not used beside another borrow unless both are read-only.
  The same holds for a slice inside a value that was copied from the global.
  Two calls of `region_at` with different constant keys give two places; other
  keys may be one.

  Not checked, and code must follow the rules there as well (#2135):

  - raw pointers made from a place, which only code in `unsafe` writes through
  - a guard passed to a call beside a `&mut` view of what it protects, when
    the call does not borrow the protected place too: a parameter cannot say
    which lock its view came from
  - two pins, or two held views, of one pooled record: each gives `&mut`
  - a value beside its own word in `SetOnce`, `StopCell`, `BootOnce` and
    `InitOnce`, whose writers take `&mut` to the whole
- **Codegen: identical to `*T`.** Same bare pointer representation, same
  calling convention, zero runtime cost -- the distinction is entirely in
  the OCaml-side type checker.

Migrated so far: `linux_user/growable_pool/growable_pool_lib.tkb`
(`pool: *GrowablePool`),
`kernel/lib/freelist.tkb` (`FreelistCore`/`Freelist`), `kernel/lib/
slotmap.tkb` (`SlotMap`), `kernel/lib/refcount_slotmap.tkb`
(`RefcountSlotMap`) -- every parameter of these four small "resource pool"
libraries is now `&mut`. Caller sites needed no changes except where an
existing intermediate `let core: *FreelistCore(N) = &x.core;`-shaped local
(a pre-existing, unrelated workaround for a separate generic-inference
limitation: a generic call's static parameters cannot be inferred from a
nested-field address, only from a plain local/global or its address) also
had its own annotation updated to `&mut` -- `kernel/mm/page.tkb` needed
this, every other caller (`kernel/kernel/process.tkb`, `kernel/kernel/
fd_table.tkb`, `kernel/net/tcp.tkb`, `kernel/mm/asid.tkb`)
already called through a plain `&global` and needed no change at all.
Further files migrate incrementally, one narrow issue at a time, per this
project's usual practice.

## MMIO / Volatile

- `io T` is a volatile-qualified *value* type (same LLVM representation
  as `T`). `*io T` (`= TypePtr(TypeIo T)`) is a volatile pointer.
- `*p` where `p: *io T` is a volatile load; `*p = v` is a volatile store.
  Each needs `unsafe` ("unsafe { ... }" below).
  The same holds for `p: *align(N) io T` and for `p: *io T @ place`.
- `*p` where `p: *T` (regular pointer) is non-volatile (LLVM may
  optimize/reorder/eliminate it).
- Any direct access to a variable declared `io T` (e.g. `let flag: io
  i32;`) is volatile.
- `&io_var` automatically produces `*io T` -- no `as *io T` cast needed,
  and no `unsafe` either: taking the address of a real, already-existing
  `io`-qualified variable is not the unprovable "this integer denotes a
  valid register" assertion the `unsafe { ... }` gate below is about.
- `io` is stripped on dereference: `*p` where `p: *io i32` has result
  type `i32` (not `io i32`); volatility is confined to the load
  instruction itself.
- `io` is for device registers only. Do not use it for a variable shared
  with an interrupt handler or another core: a volatile access is neither
  atomic nor ordered with other memory, so it does not prevent a data race.
  Use an atomic cell (`AtomicWord`) for a flag, or a lock guard that masks
  the interrupt. An `io` type protects nothing, so a mutable `io` global is
  refused as any unprotected global is ("Mutable Globals").
- `p.field` where `p: *io Struct` is a volatile field load. So is every
  access below it (`p.sub.field`, `p.regs[i]`, `p[i].field`).
- **No access loses `io`** (GitHub issue #2525). A place is `io` storage when
  it is reached through `*io T`, lies in an `io struct` or in a variable or
  field of an `io` type. For such a place:
  - `&p.field`, `&p.regs[i]` and an array field used as a pointer have the
    type `*io T`. They take no `unsafe`, as `&io_var` takes none.
  - A reference (`&T`, `&mut T`) is a compile error, also in `unsafe`:
    accesses through a reference are not volatile. A reference to a whole
    `io struct`, whose declaration makes each field volatile, is accepted.
  - No slice covers it; see "Slices".
  - A register behind an `IoHandle` has no address at all: `&h.reg`,
    `&h.regs[i]` and `h.regs` as a pointer or a number are compile errors,
    since the address is private to the handle.
- A cast of a pointer to `io` storage must keep `io` (`p as *io u8`); a cast
  to `*T` is a compile error, also in `unsafe`. `p as usize` is accepted, and
  a pointer made from that number needs `unsafe` by its own rule.
- A value that holds registers (an `io struct`, or a struct with an `io`
  field) cannot be copied, assigned, passed or returned as a whole, because
  that copy is not one volatile access per register. A plain struct behind
  `*io Struct` can be: the copy of the whole struct is volatile.
- An integer literal can be assigned directly to an MMIO pointer type
  (`let dr: *io u8 = unsafe { 0x09000000 };`) -- coerces via `inttoptr`.
  As of GitHub issue #316, this requires `unsafe` like any other `*io`
  construction (see "unsafe { ... }" below) -- there is no bare-literal
  exemption for `*io`, matching affine/linear handle casts (#325) but
  unlike an ordinary (non-kinded) pointer, which still keeps one (#218).

**DMA / synchronization builtins** (no user-callable `extern fn`
needed): `dma_publish()` orders the CPU's earlier writes
before its later ones as a device sees them; `dma_consume()` orders the read
that observed a completion before the CPU's later reads of the buffer. They
are lowered per target (ARM/AArch64
lower to `DSB SY`; AMD64 to `MFENCE`; RISC-V uses direction-preserving
fences: `fence ow, ow` to publish and `fence ir, iorw` to consume, so that an index
or a completion word in main memory is ordered like a device register,
GitHub issue #2179). Cache-aware: `dma_prepare_tx(ptr, len)`, `dma_prepare_rx(ptr,
len)`, `dma_finish_rx(ptr, len)` (Cortex-M7 rounds to 32-byte cache
lines and issues SCB DCCMVAC/DCIMVAC plus barriers; riscv32 has
`DMA_CACHE_LINE` = 32 and issues Zicbom `cbo.clean` / `cbo.flush` /
`cbo.inval` on 32-byte blocks followed by `fence iorw, iorw` and the
publish/consume fence, and needs `+zicbom` in `--features`, GitHub issue
#1867). On cache-maintained
targets, `dma_prepare_rx` and `dma_finish_rx` require a pointer proven as
`*align(DMA_CACHE_LINE) T`; AArch64 therefore rejects a merely
`*align(32) T` RX buffer while STM32F7 accepts it. Their length must also
be a `multiple(DMA_CACHE_LINE) usize` on cache-maintained targets. The
device's own transfer length may be shorter if cache maintenance uses a
separate, isolated full-line buffer range. `dma_prepare_tx` remains
valid for a plain `*T`, because cleaning rounded endpoint lines does not
discard adjacent dirty data. Targets without either a cache-maintenance
contract or coherent DMA reject these builtins during type checking.
When an RX builtin receives a fixed array directly or through an immutable
local pointer alias, and its maintenance length is a compile-time constant,
the length must fit that array's provable byte extent. Address-preserving
pointer casts and chains of immutable local aliases retain the extent proof;
pointer arithmetic, mutable aliases, calls, returned pointers, and dynamic
lengths do not. This check does not establish CPU/device ownership.

A live metadata refresh is a device protocol's `refresh` step (see
"Protocol Declarations"); the former `dma_refresh_live` builtin was removed
with no remaining use (GitHub issue #1004).

**Protected fixed DMA allocations.** `struct dma_fixed Name { private
data: [T; N]; }` marks a record with exactly one nonempty fixed array
field. Exactly one `private let mut` global of that record type must be
declared with `align(...)` and no initializer. On a cache-maintained target,
both the alignment and the array's byte extent must be multiples of the
target cache-line size. The element type must have a byte extent the type
checker can compute; arrays of ordinary unpacked structs are not currently
accepted by this ownership form. The compiler rejects a marked declaration
on a target without a DMA cache-maintenance contract.
In the linked image such an allocation therefore owns whole cache lines:
code generation gives the global its declared alignment and the linker
keeps every object's alignment, so an allocation that starts and ends on
line boundaries cannot share a line without overlapping another object.
This is a static placement property. It does not prove the runtime physical
mapping, device cache coherence, or the ordering of cache maintenance.

For each record, the compiler creates linear opaque `NameCpu` and
`NameDevice` token types, a linear `NameAuthority` variant with `Cpu` and
`Device` cases, and a private global `dma_owner_Name` with a `mutex` field
and a `value` field of type `Place(NameAuthority)`. The global is created
full: its place holds `Full(Cpu(token))`, the only initial CPU token. The
token's runtime pointer payload is zero and must never be dereferenced. No claim function can mint a
second token. Casts to either token, extern functions carrying a token (by
value, behind a pointer or a reference, or inside another type), and
additional zero-initialized authority globals are rejected. The declaring
program must provide a zero-initializable `TaskMutex` type for the slot's
lock field (GitHub issue #1096): the kernel's `TaskMutex` does not mask and
its blocking acquire is `!{may_block}`, so no `!{interrupt}` path may take a
slot. A `place_take` or
`place_put` on this slot must spell the compiler-created global directly
for both the mutex and the place field. The guard still represents a
real lock acquisition supplied by the caller, as for other stable slots.

Ordinary reads, writes, address-taking, field access, and casts of the
protected record are rejected, including through a pointer to that record.
`dma_cpu_slice(cpu, Name)` borrows a live `*NameCpu` token and returns a
slice with the array's static minimum length. The returned slice and its
pointer/integer
aliases are tied to the CPU token: they cannot be returned, retained by a
call, stored durably, or used after the token is consumed. Calls may use a
derived pointer through an explicitly nonretaining borrowed parameter while
the CPU token remains live.

`dma_begin_rx(cpu, Name)` consumes the CPU token, prepares the entire fixed
array for device writes, and returns `*NameDevice`. On a cache-maintained
target the preparation invalidates and does not write back, so a CPU write
made just before it may be lost: a device that must read that write needs
`dma_prepare_tx` on the array first. `dma_finish_owned_rx(dev,
Name)` consumes the device token, finishes the same RX range, and returns
`*NameCpu`. The latter is accepted only in the file that declares `Name`;
anywhere else it is a type error, `unsafe { ... }` included. That file is
the record's mint file (GitHub issue #716): calling the builtin asserts
that the caller observed completion, including a completed error, or
confirmed device quiescence/reset, and an unobserved timeout alone is not
sufficient evidence. Keeping the record, its allocation, the owner-slot
exchanges and the few functions that make those observations in one small
file makes that file the whole trusted claim; driver code elsewhere
receives CPU authority back only through those functions. What the file
asserts is a device fact the compiler cannot check: the file names the
observations it trusts in its header.
**Transmit (GitHub issue #717).** The same record form protects an
allocation the device reads. `dma_begin_tx(cpu, Name)` consumes the CPU
token, cleans the entire fixed array to memory, and returns `*NameDevice`.
`dma_finish_owned_tx(dev, Name)` consumes the device token and returns
`*NameCpu` with no cache work; like the receive finish, it is accepted only
in the file that declares `Name`, because it asserts that the device has
finished reading. A record has one direction: the type checker refuses a
record used with both the receive and the transmit builtins, since only a
receive finish invalidates the CPU's cached lines. While the device token is
live the CPU token is consumed, so every pointer, slice or integer derived
from it is unusable: a CPU write during a transmit is a type error.
`dma_device_span(dev, Name, offset, length)` borrows the device token and
returns a `DmaDeviceSpan`: the address of byte `offset` of the array and
`length`. Both `offset` and `length` must be `usize` with a static bound (a
constant `k`, read as `[k, k+1)`, or a refined `{lo..<hi as usize}`), and the
largest offset plus the largest length must not exceed the array's byte
extent; otherwise the call is a type error. A length of zero is accepted.
`DmaDeviceSpan` is compiler-declared with private fields: no source file can
construct one, read its fields, or obtain one any other way. A span is tied
to the device token like a CPU pointer is to the CPU token: it cannot be
used after the token is consumed, stored durably, or passed to a retaining
parameter. A descriptor writer takes it as `span: borrow DmaDeviceSpan`.
`dma_span_length(span)` returns the length as `usize`.
`dma_span_address(span)` returns the address as `usize` and requires
`unsafe { ... }`: it is the trusted export to a descriptor or MMIO boundary,
where any bus translation is applied. Converting the exported integer back
to a CPU pointer, or pairing it with a length other than the span's, is
outside the proof.
The unprotected `dma_prepare_rx` and
`dma_finish_rx` builtins above
remain available for legacy allocations but do not carry this guarantee.

`signal_fence()` is
a compiler-only ISR/normal-context memory boundary (side-effecting empty
inline asm with a memory clobber, no hardware barrier instruction).
`interrupt_wait()` / `interrupt_notify()` are a race-free event-wait pair
on ARM/AArch64 (`wfe`/`sev`). On riscv32 and on an AMD64 kernel target, which
have no retained event, they are calls of two functions the program must
define, `arch_event_wait()` (declared `!{may_block}`) and
`arch_event_notify()`, whose effects count as in any call; the kernel's are in
`kernel/arch/riscv/kernel/event_wait.tkb` (#85) and
`kernel/arch/amd64/kernel/event_wait.tkb` (#2700). On AMD64 the wait sets IF,
so `arch_event_wait` must also declare `requires_irq_unmasked`, and a masked
caller of `interrupt_wait()` is refused there. No parameter, local or payload
of a program that defines one may have its name there, so the call always
means the function, and neither builtin may stand in a global's initializer. A
program of those targets without the function, and any other configured target
(riscv64, hosted x86), is a type error rather than a silent lowering to a racy
`wfi` or `hlt` (#1557). `dma_prepare_tx` / `dma_prepare_rx` / `dma_finish_rx` are
likewise rejected at type check on a target with no DMA cache-maintenance
contract, which includes riscv64; so are a device protocol's generated
cache steps and a `dma_fixed` record's allocation. The same rule covers
`exception_entry` / `exception_restore` declarations (AArch64, riscv32 and
AMD64 kernel targets), the
publication record operations `publish_begin` / `publish_commit` /
`publish_abandon` / `publish_copy` (AArch64 and x86-64), and
`io_readv` / `io_writev` (AArch64 or native Linux/AMD64), and
`dma_publish` / `dma_consume` (ARM, x86 and RISC-V): on any other
configured target they are a type error, not a codegen failure (#1578).

**AArch64 system-register and barrier builtins**, also with no
`extern fn` needed, each lowering to the one instruction it names with
the register chosen by LLVM's allocator rather than by the caller:
`mrs_cntfrq_el0`, `mrs_cntpct_el0`, `mrs_sctlr_el1`, `mrs_esr_el1`,
`mrs_far_el1`, `mrs_elr_el1`, `mrs_spsr_el1`, `mrs_id_aa64mmfr0_el1`,
`mrs_mpidr_el1`, `mrs_daif`;
`msr_cntp_tval_el0`, `msr_cntp_ctl_el0`, `msr_sctlr_el1`, `msr_mair_el1`,
`msr_tcr_el1`, `msr_ttbr0_el1`, `msr_daifclr_irq`, `msr_daifset_irq`;
`tlbi_vmalle1`, `tlbi_vmalle1is`, `tlbi_vae1is`,
`tlbi_aside1is`;
`dsb_ish`, `dsb_ishst`, `isb`, `wfi`; and the call gates `smc4`, `hvc4`,
`svc5`. These are AArch64 instructions; `dsb_ish` and `dsb_ishst` also
lower on x86-64 (`mfence`, for host-native kernel code) and `wfi` also on
RV32.

**`syscall5(nr, a0, a1, a2, a3, a4) -> usize`** (#2710) is the x86-64
counterpart of `svc5`: the `syscall` instruction with the number in `rax` and
the arguments in `rdi`, `rsi`, `rdx`, `r10` and `r8`; `rcx`, `r11` and the
flags are clobbered. It lowers on an x86-64 triple spelled `x86_64`, hosted or
kernel. It is what a program in ring 3 executes: the AMD64 kernel's own code
never does, since its system call entry (below) takes the GS base as the
user's.

**RISC-V (RV32) instruction builtins**, the same shape: `fence` (the full
`fence iorw, iorw`), `fence_i` (Zifencei), `sfence_vma` (no operand: every
translation), `sfence_vma_asid(asid)` (one address space's non-global
translations) and `sfence_vma_va(va)` (one page, every address space; #1841); and one CSR read `csrr_<csr>() -> usize` or write
`csrw_<csr>(v: usize)` per CSR, never a CSR chosen by an operand:
`csrr_sstatus`, `csrw_sstatus`, `csrr_sie`, `csrw_sie`, `csrr_sip`, `csrw_sip`,
`csrsi_sstatus_sie` and `csrci_sstatus_sie` (#2228: no argument; set and clear
`sstatus.SIE` and no other bit, as `msr_daifclr_irq` and `msr_daifset_irq` do for `DAIF.I`),
`read_tp` (#1675: `tp`, which names the hart), `csrr_stvec`, `csrw_stvec`, `csrr_sscratch`, `csrw_sscratch`, `csrr_sepc`,
`csrw_sepc`, `csrr_scause`, `csrr_stval`, `csrr_satp`, `csrw_satp`,
`csrr_time`, `csrr_timeh`, `csrw_stimecmp`, `csrw_stimecmph` (Sstc, #1671).
`csrw_satp`, `sfence_vma_asid` and `sfence_vma_va` are counted raw sites
like `msr_ttbr0_el1` and the `tlbi` operand forms. A RISC-V `wfi` is
not `interrupt_wait()` either (#85).

**AMD64 kernel instruction builtins** (GitHub issue #2697), the same shape.
They lower only on an AMD64 kernel target spelled `x86_64` (see "AMD64 kernel
targets"): a hosted program cannot execute them.

- Control registers: `read_cr0`, `read_cr2`, `read_cr4` and `write_cr0`,
  `write_cr3`, `write_cr4`.
- The interrupt flag: `cli_irq` and `sti_irq` (no argument); `sti_hlt`, the one
  instruction pair `sti; hlt`, so that no maskable interrupt is taken between
  them (an NMI is not held off there on every CPU);
  `cli_hlt`, the pair `cli; hlt`, for a CPU that stops; and `read_rflags`
  (`pushfq` and a pop). There is no `hlt` alone, so no source can halt after a
  separate `sti` (#2700). In the interrupt mask rules `read_rflags` is the save
  that `mrs_daif` is on AArch64. No row writes RFLAGS or CR8.
- `lgdt(address)` and `lidt(address)` (the address of the limit and base in
  memory) and `ltr(selector)`.
- One row per model-specific register, never one chosen by an operand:
  `rdmsr_<msr>() -> usize` and `wrmsr_<msr>(v: usize)` for `efer`,
  `fs_base`, `gs_base` and `kernel_gs_base`; `rdmsr_apic_base`; `wrmsr_star`,
  `wrmsr_lstar` and `wrmsr_sfmask`.
- `rdtsc() -> usize`, and `cpuid_eax`, `cpuid_ebx` and
  `cpuid_edx`, each `(leaf: usize, subleaf: usize) -> usize`: one register of
  the answer, from the low 32 bits of each operand.
- The serial port at COM1, one row per port and direction:
  `inb_com1_lsr() -> usize` and `outb_com1_data`, `outb_com1_ier`, `outb_com1_fcr`,
  `outb_com1_lcr`, `outb_com1_mcr` (each `(v: usize)`, the low byte).
- The PIT, against which a kernel measures its timers: `outb_pit_control`
  (port 0x43) and `outb_pit_channel2` (0x42), each `(v: usize)`; port 0x61,
  which gates channel 2 and reads its output: `inb_pit_port_b() -> usize`
  and `outb_pit_port_b(v: usize)`.

`write_cr0`, `write_cr3`, `write_cr4`, `lgdt`, `lidt` and the `wrmsr_` rows of
`efer` and the three segment bases are counted raw sites. There is no row for
`invlpg`, `stac`, `clac`, `xsave`, `xrstor`, `swapgs` or a port other than
COM1's and the PIT's. A row is there for an instruction that a source uses
(#2838); a new one has to meet the condition of DECISIONS.md (2026-12-28,
#2803).

Each instruction builtin lowers only on the targets its row in
`lib/instr_spec.ml` lists (AArch64, x86-64, AMD64 kernel, or `riscv32*`). Once a target
is configured, a call to a builtin with no lowering there is a type error
naming the row, for example `mrs_cntpct_el0 is an AArch64 instruction (mrs
$0, cntpct_el0) with no lowering for target 'riscv32-unknown-none-elf'`;
`riscv64` has no rows yet and rejects them all. The atomics below follow
the same rule for their own target set.

`mrs_daif` is what makes an interrupt-masking lock able to RESTORE the
mask rather than unconditionally enable it: `msr_daifset_irq` /
`msr_daifclr_irq` alone can only mask and unmask, which is wrong inside
an interrupt handler (where the hardware masked on entry) and wrong when
two such locks nest. Reading the mask first is the `local_irq_save` half
of the pair -- see `kernel/lib/pool_lock.tkb`, and note that the saved
value has to live in the caller's frame, which is why the guard holding
it is a linear struct rather than an erased view.

### Atomic Operations (GitHub issues #17 and #450)

Ten intrinsics, usable only inside `unsafe { ... }`:

```
atomic_load_acquire(addr: usize) -> usize
atomic_store_release(addr: usize, value: usize)
atomic_load_relaxed(addr: usize) -> usize
atomic_store_relaxed(addr: usize, value: usize)
atomic_swap_acquire(addr: usize, value: usize) -> usize
atomic_fetch_add_relaxed(addr: usize, value: usize) -> usize
atomic_compare_exchange_acquire(addr: usize, expected: usize,
                                desired: usize) -> bool
atomic_compare_exchange_acq_rel(addr: usize, expected: usize,
                                desired: usize) -> bool
atomic_compare_swap_acquire(addr: usize, expected: usize,
                            desired: usize) -> CasResult
atomic_compare_swap_acq_rel(addr: usize, expected: usize,
                            desired: usize) -> CasResult
```

Their target-independent contracts are:

| intrinsic | operation | ordering |
|---|---|---|
| `atomic_load_acquire` | load | acquire |
| `atomic_store_release` | store | release |
| `atomic_load_relaxed` | load | relaxed |
| `atomic_store_relaxed` | store | relaxed |
| `atomic_swap_acquire` | exchange | acquire |
| `atomic_fetch_add_relaxed` | fetch-add | relaxed |
| `atomic_compare_exchange_acquire` | compare-exchange | acquire on success, relaxed on failure |
| `atomic_compare_exchange_acq_rel` | compare-exchange | acquire and release on success, relaxed on failure |
| `atomic_compare_swap_acquire` | compare-swap | acquire on success, acquire on failure |
| `atomic_compare_swap_acq_rel` | compare-swap | acquire and release on success, acquire on failure |

**A compare-swap reports what it observed (GitHub issue #613).** Its
result is the compiler-declared

```
must_use variant CasResult { Swapped; Observed(usize); }
```

`Swapped` means the word held `expected` and now holds `desired`.
`Observed(v)` means the swap did not happen and `v` is the value that same
instruction read; since the compare-swap is strong, `v != expected`. A
caller that must explain a refusal classifies `v` instead of loading the
word again: a boolean compare-exchange followed by a load is two
observations, and a holder can change between them (GitHub issue #556).
The failure ordering is acquire so that `Observed(v)` orders the caller's
later accesses as the load it replaces did; on AArch64 this costs nothing,
since `casa`/`casal` and the `ldaxr` loop already read with acquire. The
result is `must_use` and a `match` on it must name both cases, so neither a
discarded result nor a forgotten refusal compiles. `v` is a past
observation, not a proof of the current value, and a refusal grants no
authority. The name `CasResult` is reserved: a source declaration of it is
a duplicate-name error. The spelling of the builtins and of the result is
provisional, pending the syntax review.

This table is one compiler contract, not a description inferred separately
from each target's instructions. The type checker, effect inference, builtin
inventory, and both AArch64 and x86-64 lowering branches consume the same
operation/ordering metadata. A backend with no implementation of a listed
combination rejects it instead of substituting a weaker ordering.

**The memory ordering is part of the name, not an argument.** This is the
same rule that keeps a register selector out of `mrs_*`/`msr_*`: an
ordering chosen by a runtime value cannot be read off the call site, and
the entire value of writing the ordering down is that a reviewer and the
emitted instruction agree about it.

**They require `unsafe` and contribute `requires_mmu` to the enclosing
function's inferred effects**, which no other intrinsic in the group above
does. A function declared `!{mmu_off}` therefore cannot reach a raw atomic,
directly or through a helper: before the AArch64 page tables establish Normal
memory, an exclusive access to the Device-typed address can fault. This is a
compile-time rule even on targets whose hardware happens to tolerate the
access, so native tests cannot hide a kernel-only violation.

An atomic's correctness is not a property of the operation; it is a
property of the ordering argument relating it to every other access, and
no check in this compiler can see that argument. Ordinary code is meant to
use the lock built out of these, or the publication record described
below -- not these directly. Reaching for one is exactly the
moment `unsafe` exists to mark.

The address is a plain `usize`, not a typed pointer, for the same reason:
this is the raw instruction, below the level where a type would mean
anything.

**Atomic cells (GitHub issue #637 stage 3).** A word shared without a lock
is declared as an `AtomicWord` (`struct no_copy AtomicWord { private value:
usize; }`, kernel/lib/atomic_word.tkb) and reached only through ten
built-in operations that take a reference to one:

```
atomic_word_load(cell: &AtomicWord) -> usize                  // acquire
atomic_word_store(cell: &AtomicWord, value: usize)            // release
atomic_word_load_relaxed(cell: &AtomicWord) -> usize          // relaxed
atomic_word_store_relaxed(cell: &AtomicWord, value: usize)    // relaxed
atomic_word_swap(cell: &AtomicWord, value: usize) -> usize    // acquire
atomic_word_fetch_add(cell: &AtomicWord, value: usize) -> usize   // relaxed
atomic_word_compare_exchange(cell: &AtomicWord, expected: usize,
                             desired: usize) -> bool          // acquire
atomic_word_compare_exchange_acq_rel(cell: &AtomicWord, expected: usize,
                             desired: usize) -> bool          // acq_rel
atomic_word_compare_swap(cell: &AtomicWord, expected: usize,
                         desired: usize) -> CasResult         // acquire
atomic_word_compare_swap_acq_rel(cell: &AtomicWord, expected: usize,
                         desired: usize) -> CasResult         // acq_rel
```

The orderings in the comments are the rule: a load that acquires sees every
write made before the store or read-modify-write that released the value it
read. [docs/MEMORY_MODEL.md](docs/MEMORY_MODEL.md) section 2 defines "ordered
before" in these terms. Programs may rely on the orderings, not on the
instruction a target uses for them.

On AArch64 and x86-64 there is one rule more (GitHub issue #2894): when a
context makes a release store and later an acquire load, of the same word or
of another one, every context sees the store before the load. So of two
contexts that each store one word and then load the other's, at least one sees
the other's store. The release store of a publication record (below) is such a
store. The relaxed operations give no such order, and riscv32 does not give
it: its lowering lets the load pass the store.

They need no `unsafe`: the field is private to its file, so every access to
the cell is one of these atomic instructions, and the operand is a `&AtomicWord`,
which leads to a live cell. A `*AtomicWord` is refused, since a raw pointer may
hold any address (GitHub issue #2137): `unsafe { p as &AtomicWord }` marks the
place where the cell is shown to be live. The operations on a region pool that
take the pool itself, `region_pool_lock` among them, take a `&RegionPool(T)` for
the same reason. They contribute
`requires_mmu`, as the intrinsics do, and each lowers to the intrinsic named
in its comment. The ordering argument between accesses is still the
user's; what the type removes is the raw address. The spinlock word inside
`Mutex` and `TaskMutex` is such a cell.

A cell may be used through a shared reference: `&p.word` is accepted as the
operand when `p` is a `&T`. The same holds for
a `no_copy` struct that has only cells in it, such as `Atomic(E)` or a lock. It
does not hold for the other fields of `T`, for `&mut`, or for a struct that has
a plain field beside the cell.

**Enum-valued cells (GitHub issue #1159).** `Atomic(E)`
(kernel/lib/atomic_enum.tkb: `generic struct Atomic(T: type) { private
code: AtomicWord; }`) is an `AtomicWord` holding an enum's code:

```
atomic_enum_store(cell: &Atomic(E), value: E)   // release store of value as usize
atomic_enum_load(cell: &Atomic(E)) -> E         // acquire load, read back as E
atomic_enum_store_relaxed(cell: &Atomic(E), value: E)   // the same, relaxed
atomic_enum_load_relaxed(cell: &Atomic(E)) -> E
```

- `E` must be an enum whose underlying type is `u8`; `Atomic(usize)` or an
  `Atomic` of a wider enum is a compile error. An integer word stays an
  `AtomicWord`.
- The word is private to atomic_enum.tkb and only the two stores
  write it, from an `E`, so the load's `(code as u8) as E` read-back in
  that file carries no runtime variant check. That one shape in that file
  is the only int-to-enum cast exempt from the check.
- Load and store only. The layout is `AtomicWord`'s, so a debugger reads
  the symbol as one word holding the code.

**Which instruction each one becomes is a backend decision, not a spelling
here.** The read-modify-write operations lower through LLVM, so the
selected `--cpu` picks the encoding. Measured on real objdump output:

| | `--cpu cortex-a53` (ARMv8.0, QEMU `virt`) | `--cpu cortex-a76` (ARMv8.2, RPi5) |
|---|---|---|
| `atomic_load_acquire` | `ldar` | `ldar` |
| `atomic_store_release` | `stlr` | `stlr` |
| `atomic_load_relaxed` | `ldr` | `ldr` |
| `atomic_store_relaxed` | `str` | `str` |
| `atomic_swap_acquire` | `ldaxr`/`stxr` retry loop | `swpa` |
| `atomic_fetch_add_relaxed` | `ldxr`/`add`/`stxr` retry loop | `ldadd` |
| `atomic_compare_exchange_acquire` | `ldaxr`/`stxr` retry loop | `casa` |
| `atomic_compare_exchange_acq_rel` | `ldaxr`/`stlxr` retry loop | `casal` |
| `atomic_compare_swap_acquire` | `ldaxr`/`stxr` retry loop | `casa` |
| `atomic_compare_swap_acq_rel` | `ldaxr`/`stlxr` retry loop | `casal` |

A relaxed load or store orders nothing. It is for a word that one CPU's
interrupt shares with the code it takes (GitHub issue #2182), and it is the
instruction of a plain access: what it adds is that the compiler neither
splits nor repeats it. Another CPU that reads such a word learns nothing about
other memory.

The acquire load and the release store are inline asm rather than LLVM atomics because the
OCaml bindings expose no ordering on `build_load`/`build_store` -- there is
no `set_ordering` and no `build_fence` in LLVM 19's bindings. Nothing is
lost by naming them: `ldar`/`stlr` are ARMv8.0 baseline and have no LSE
variant to miss. The RMW operations deliberately do NOT name their
instructions, because naming them would cost the a76 the single instructions
it has.

**x86-64 is supported as well**, so that a lock built on these can be
exercised from `linux_user/` at the Linux-native tier, where a test costs
seconds rather than a QEMU boot (`linux_user/atomic` is the first one).
x86-64 is TSO: an ordinary load is already an acquire, so there the load's
inline asm exists only to carry the memory clobber that stops the compiler
reordering across it. An ordinary store is already a release, but a later
load of another word may pass it, so the release store is `xchgq`, a locked
store (GitHub issue #2894; `kernel/models/litmus/StoreLoadAmd64.litmus`). The
relaxed store stays a `movq`. The read-modify-write pair needs no target
branch at all and becomes `xchgq` and `lock xaddq`. The AMD64 kernel uses the
same lowering.

**RV32 with the A extension** (`riscv32*` with `+a` in `--features`) is
the third target. The load is `lw` then `fence r, rw` and the store
`fence rw, w` then `sw` (the standard acquire/release mapping); the
read-modify-write operations become `amoswap.w.aq` and `amoadd.w`, and the
compare operations an `lr.w.aq`/`sc.w` (`sc.w.rl` for acq_rel) retry loop.
Without `+a` LLVM would call `__atomic_*` helpers, so codegen refuses
instead. Any other configured target (Cortex-M, `riscv64`) rejects the
atomics at type-check time.

LLVM 19's OCaml bindings omit `build_cmpxchg`, although the installed LLVM C
API provides `LLVMBuildAtomicCmpXchg`. A narrow project-local C stub exposes
that existing backend operation without patching or rebuilding LLVM. A
compare-exchange returns only the cmpxchg's success flag, which is all
`spin_trylock` needs (write HELD only when it observed FREE); a
compare-swap builds `CasResult` from both the flag and the old value of the
same cmpxchg. The backend therefore retains its CPU-specific selection shown above rather than
forcing a hand-written exclusives loop onto the RPi5.

Any other target rejects all of them at code generation, by name -- unlike
the intrinsics above, which reach the assembler and fail on the mnemonic.

### Built-in Region (GitHub issue #672, `--regions`)

Under `--regions` the compiler adds the built-in `region(T)[b, n]`: a
linear permission to touch `n` elements of type `T`, the first at static
position `b`. `b` is a name only the checker uses -- "where this region
starts" -- so that two regions can be known to be adjacent (`b + 3` follows
`b` with 3 elements). Programs do not write it except in a signature that
must say two regions are related. Counts are element counts; no byte size
appears in a program. The definitions are part of the compiler, one copy per
element type used; their fields are private to them, so a program cannot
make a region or read its address.

```
private region let mut arena: [Node; 64];

let RegionOf(Node)::Taken(nodes) = region_of(arena) else {   // region(Node)[b, 64]
    RegionOf(Node)::Gone => { return; }                       // claimed already
};
let (first, rest) = region_split_static(nodes, 3);   // [b, 3] and [b + 3, 61]
region_at(first, 2).key = 7;                         // index proved below 3
match region_split(rest, wanted) {                   // run-time split point
    RegionSplit(Node)::TooShort(whole) => { ... }    // comes back whole, no trap
    RegionSplit(Node)::Split(parts) => {
        let (taken, left) = parts;
        let back = region_merge(taken, left);        // [b + 3, 61] again
        region_release(region_merge(first, back));   // [b, 64]
    }
}
```

- `region let mut g: [T; N];` (optionally `private`, optionally
  `align(N)`, never initialized) declares g as a **region backing global**
  (GitHub issue #720). Only such a global may be passed to `region_of`,
  `region_of_unlocked`, `region_table_of` or `region_table_lock`, and its name has no other use
  in the whole program, in any file: no read, write, index, slice, `&`,
  cast or global initializer mentions it, and no local or parameter takes
  its name. The claimed region is then the only way to the storage, so it
  is exclusive: `bytes[0] = 9` after `region_of(bytes)` is refused.
  Requires `--regions`.
- `region_of(g)` is the one axiom: a backing global `g: [T; N]` becomes
  `region(T)[b, N]`, once; a second claim (another call, or the same one run
  again) gets `Gone`. The claim is one compare-exchange, so of two cores that
  claim together exactly one gets the region (GitHub issue #2419);
  `region_table_of` claims the same way. Like every atomic, it has the effect
  `requires_mmu`.
- `region_of_unlocked(g)` is the same claim with a plain load and store, for
  code that runs before the MMU is on. The author vouches that no other core
  or interrupt handler claims `g` at the same time, so the call needs
  `unsafe`.
- `region_split_static(r, k)` requires `k <= n` and `region_at(r, i)`
  requires `i < n`, shown at the call (see `where` below).
  `region_split(r, k)` is the run-time checked split.
- `region_merge(head, tail)` is accepted only when tail starts where head
  ends (static arithmetic, above).
- An element from `region_at` is derived from the borrow of the region and
  refused after the region is consumed. For a struct element it is a
  `&mut T`, so access through it is not raw access (GitHub issue #731); for
  a primitive element, which `&T` cannot name, it stays a derived `*T`.
- `region(T)`, `RegionSplit(T)` and `RegionOf(T)` name the instance for one
  element type (these predate generic variants, below). Names beginning
  `__region_` are reserved.

`region_bytes_typed__T(bytes)` reads a byte region as elements of `T`
(GitHub issue #744). It answers `RegionTyped(T)::Typed(region)` when the
bytes start at `T`'s alignment and hold a whole number of elements;
otherwise it answers `Misaligned(bytes)` and hands the bytes back
unchanged. The typed region has a new identity, and the byte region is
consumed. An element is indexed with `region_at` under a check of
`region_count`. Nobody stored these bytes as a `T`, so the call needs
`unsafe { ... }` when `T` claims more than its bytes (GitHub issue #2243;
the list is under "Unsafe Operations", with the cast rule of #772).
`region_slot_zero` is refused for a slot whose type does not admit zero,
by the rule of `zero_fill`.

A slot that `region_alloc` hands out is uninitialized (GitHub issue #2139):
it holds what its chunk, or its last occupant, left in it. This is so for a
pool and for a table, and whatever `T` claims. A field may be read once it is
written on every path to the read. The whole slot has to be written before it
is given back to the pool as a stored record (`region_give`, `region_hold`),
stored in memory, copied, or passed by pointer to a function. `region_free`
and `region_slot_abandon` take it as it is. What counts as written:

- `region_slot_zero(slot)`, or `zero_fill` of the record;
- an assignment to the field, to all fields of a nested struct, or to every
  element of an array by constant index;
- a loop that fills an array: `for i: usize in 0..<N { r.a[i] = e; }`, or the
  same loop as a `while` that starts at 0 and steps by one. Leaving it early,
  skipping an element or changing the counter elsewhere takes this away;
- a function that is given the slot and writes it on every return, and an
  argument for a `borrow uninit` parameter without an `ensures init` contract;
- `unsafe { assume_init(record) }`.

A function that takes the slot itself needs no annotation: the compiler works
out what it reads before it writes, and refuses a call that has not written
that. What the compiler cannot follow counts as not written: an element at any
other index, a write through a byte pointer, and a write to one of several
slots that share a name. Such a program calls `region_slot_zero` first. The
compiler never adds the zeroing itself. Padding is not followed here.

**Arrays of places** (GitHub issue #749, first phase) make every element
of a region a place of its own. `places_from(r, tags)` turns
`region(T)[b, n]` and an `n`-byte tag region into `places(T)[b, n]`,
every element Full. The content of element `k` is the one-element
sub-region `region(T)[b + k, 1]`, derived from the array, so only a
built-in tag is stored per element:

```takibi
fn touch(arr: borrow places(Node)[b, n], i: usize @ k) {
    if (i < places_count(arr)) {
        match place_borrow(arr[i]) {          // lent for the arm
            Place::Empty => {}                // already out
            Place::Full(e) => { region_at(e, 0).key = 7; }
        }
        match place_take(arr[i]) {            // out of the array
            Place::Empty => {}
            Place::Full(e) => {
                match place_put(arr[i], e) {  // back; Full(e) if occupied
                    Place::Empty => {}
                    Place::Full(back) => { region_release(back); }
                }
            }
        }
    }
}
```

- An element `arr[i]` is a place path; place_take, place_put and
  place_borrow apply to it. The borrowed array is the witness, so there is
  no guard argument; keep the array in a guarded place and lend it with
  place_borrow to serialize element access.
- A permission fits only the element it came from: its region identity
  carries the array's `b` and the index's static. Putting it into another
  element or another array is a static value mismatch.
- The index must be shown below the array's length, by a loop bound or a
  check against `places_count`, as for region_at. No trap. The index needs
  a stable static (`i: usize @ k`) for a take and a put to name the same
  element.
- In a place_borrow arm the array cannot be used; the element is restored
  when the arm ends. The arm could still reach the array by another parameter,
  so a call may not give one array, or a struct and an array in it, to two
  parameters when the callee lends an element of one of them with place_borrow,
  itself or in a function that it gives both to (GitHub issue #2251). A call
  through a function pointer or of an `extern fn` is judged as if it did.
- `places_keep(arr)` keeps an array for the rest of the program.
- `slots(P)[b, n]` (second phase) is an array whose elements are places
  holding a stored value of a named linear indexed struct `P`: element
  content `exists ... P[...]`, every static of `P` closed. It is made from
  bytes with `slots_from_bytes__P(bytes)` (`SlotsFrom(P)::Made(array)`,
  or `Misaligned(bytes)`), every element Empty, and takes the same
  `arr[i]` place operations and `places_count`. Each element is a cell
  holding a `Place`, exchanged with the place rules under a guard the
  built-in mints for that cell. Because the content's identities are its
  own, an element does not tie its value to its index; an array of
  extents, each holding its pages' `places(Page)`, is the intended use.
- Per-element witnesses (#751) are a later phase.
- A permission kept across lock sections loses the array's identity
  (storing it closes its statics), so it goes back by its address
  (GitHub issue #746): `places_put_back(arr, r)` takes any
  `region(T)[c, m]` and answers `PlaceBack(T)::Stored` when its `m`
  elements lie inside `arr` on element boundaries and are all Empty; it
  stores them Full. Otherwise it answers `Foreign(r)` with the region
  unchanged. A doubled hand-out stays impossible by type (the permission
  is linear); only "the right element" is checked at run time.
- `places_take_run(arr, i, m)` takes `m` adjacent elements at once as one
  region: `PlaceRun(T)::Taken(region(T)[b + k, m])` (`k` existential) when
  all are Full, else `Out` with nothing taken. `places_holds(arr, address)`
  and `places_full(arr, i)` only read. `places_from_bytes(r, tags)` is
  `places_from` for a count known only at run time: the tag bytes must
  number at least the elements (`PlacesFrom(T)::Made(array)`), or the
  region comes back (`TooFew(r)`). `region_into_bytes(r)` gives a
  region's elements as a byte region (`RegionBytes::Assumed`), the inverse
  of `region_bytes_typed`.
- A linear struct may hold such a permission with its identities closed:
  a field `exists c: addr. exists c__off: usize. region(T)[c, 1]`, each
  index a binder of the field, a struct parameter, or an integer. Each
  access opens it to fresh identities, so two accesses are never known to
  name the same region; the field follows the stored-owner rules (it must
  be moved out before the struct is gone).
- linux_user/place_array runs both phases.

**region_table** stores permissions: a pool over a claimed array.

```
private let mut pool_arena: [Node; 4];

let RegionTableOf(Node)::Taken(pool) = region_table_of(pool_arena) else { ... };
match region_alloc(pool) {                          // a Free slot, handed out
    RegionAlloc(Node)::Full => { ... }
    RegionAlloc(Node)::Allocated(slot) => {         // RegionSlot(Node)[b, k]
        region_slot_zero(slot);                     // it holds old bytes
        region_slot_at(slot).key = 42;
        let mut handle: RegionHandle(Node) = region_give(pool, slot);  // storable
        match region_take(pool, handle) {           // generation-checked
            RegionTake(Node)::Stale => { ... }      // freed since: refused
            RegionTake(Node)::Taken(again) => { region_free(pool, again); }
        }
    }
}
region_table_keep(pool);                            // no tear-down yet
```

A slot's permission names its table by `b`, so a slot of another table, a
slot given back twice, an element used after its slot was given back or
freed, do not compile. A stored handle to a freed slot is refused at run
time (`Stale`).

A slot's generation never wraps (GitHub issue #709). Each slot is handed
out in generations 0, 1, ... up to the largest `usize`; `region_free` of a
slot in that last generation still succeeds and gives up the region, but
retires the slot instead of freeing it. A retired slot is never handed out
again (`region_alloc` skips it, and a table whose slots are all retired
answers `Full`), so no generation of a slot is issued twice and every
handle to it stays `Stale`. The API is unchanged: exhaustion costs one
slot of capacity, not a new failure case, and on a 64-bit target the bound
is not reached in practice. `linux_user/region_table_retire` reaches it with
the test-only `--internal-region-table-last-generation`.

A table used from several cores is taken under its lock instead:

```
private let mut shared_arena: [Node; 4];

let pool = region_table_lock(shared_arena);    // spins until the lock is ours
match region_alloc(pool) {
    RegionAlloc(Node)::Full => { region_table_unlock(pool); }
    RegionAlloc(Node)::Allocated(slot) => {
        region_table_unlock(pool);             // the slot outlives the lock
        region_slot_zero(slot);
        region_slot_at(slot).key = 5;
        let again = region_table_lock(shared_arena);
        let mut handle: RegionHandle(Node) = region_give(again, slot);
        region_table_unlock(again);
    }
}
```

The table's identity is the array's address, the same on every lock, so a
slot taken under one lock is given back under a later one. A lock not
given back, a table used after its unlock, and a slot given to another
array's lock do not compile; an array is either claimed once or locked,
not both. Not yet: interrupt masking (the kernel's pool_lock), and nothing
stops one core from taking the same lock twice.

A region's position is two statics inside the compiler: its identity and
its offset. A program writes one term, `b` or `b + k`, and `b` is read as the
identity and `b__off + k` as the offset. Identities have sort `addr`, which
takes no arithmetic (an `addr`-sorted static in an arithmetic term is an
error), so two regions of different arrays are never made equal by solving
for a "distance" between their positions: the first version of the table
accepted another table's slot that way. The same rule holds for any indexed
type: give an identity its own `addr`-sorted static and keep arithmetic to
counts and offsets.

A linear wrapper may retain a region under the stored-owner field rule.
All three internal indices must be its declared parameters, including the
implicit offset name:

```
linear struct Pending[b: addr, b__off: usize, n: usize] {
    private memory: region(u8)[b, n];
}
fn retain(memory: region(u8)[b, n]) -> Pending[b, b__off, n] {
    let mut pending: Pending[b, b__off, n] = { memory };
    return pending;
}
fn restore(pending: Pending[b, b__off, n]) -> region(u8)[b, n] {
    return pending.memory;
}
```

This applies to nonzero-offset subregions too. Moving into the wrapper
consumes the source and expires its derived references. Extracting the field
consumes the wrapper, and the original identity, offset and count survive.
Private fields keep extraction inside the wrapper's file. This is the
existing linear field rule; what keeps the backing array itself out of
reach is its `region let mut` declaration (above).

**region_pool** is a table that grows: no fixed capacity. A pool is a
global (`private let mut connections: RegionPool(Node);`), taken with
`region_pool_lock(&connections)` and given back with `region_pool_unlock`.
`region_pool_grow(pool, chunk)` takes a byte region (`region(u8)`, from the
page allocator or a declared `[u8; N]`) as a new chunk, or gives it back as
`TooSmall` or `Misaligned` (below); `region_pool_shrink(pool)` gives a chunk whose slots are all
free back as a byte region. `region_alloc`, `region_give`, `region_take`
and `region_free` are overloaded for a pool; a handle names its chunk, slot
and generation. Pool allocation returns `RegionPoolAlloc(T)::Allocated(slot)`,
`Full` (no free slot), or `Exhausted` (no allocation stamps remain). Tables
continue to return `RegionAlloc(T)`. Callers must handle every outcome; growing
a chunk cannot remedy `Exhausted`.

A chunk holds the pool's own words and then the records, so it has a least
size and an alignment (GitHub issues #2444, #2540):

- The chunk must start at a multiple of `alignof(usize)`. A chunk cut out of
  a declared array is checked at compile time: the array needs `align(8)`
  (`align(4)` on a 32-bit target) or more, and the offset of the chunk must be
  a multiple of that. For any other chunk `region_pool_grow` checks the
  address and answers `RegionGrow(T)::Misaligned(chunk)`.
- The records start at a multiple of `alignof(T)`, whatever the chunk's own
  address is, so a `struct T align(64)` keeps its alignment in a pool. The
  bytes that this skips are lost to the chunk.
- The smallest chunk is `56 + max(alignof(T), 16) + sizeof(T)` bytes. A
  smaller one is a compile error where the size is a constant, and
  `TooSmall` at run time otherwise. The error names the record, its size and
  the chunk's size.
- The type of a region from the page allocator does not say its size. Such a
  call gives the size as a third argument,
  `region_pool_grow(pool, chunk, CHUNK_PAGES * PAGE_SIZE)`, and leaving it out
  is a compile error. A constant is checked as above; a value known only at
  run time is allowed. A chunk shorter than the third argument is `TooSmall`,
  so a wrong constant is not trusted.

A pool is `no_copy`: copying or replacing its whole value is a compile error,
so its lock, membership and generation counter cannot be duplicated or rewound
through ordinary value operations.

The pool body is three words (24 bytes on a 64-bit target, 12 on a 32-bit one):
lock, chunk-list head, and last-issued allocation generation. Successful
allocation issues a fresh stamp under the pool guard, from 1 through `2^46 - 1`
on a 64-bit target and `2^32 - 1` on a 32-bit one (GitHub issue #2421);
`Full` does not consume one. The counter survives shrinking every chunk and
regrowing at the same address, and never wraps. Exhaustion is permanent for
that pool's lifetime, including after shrink/grow. Existing live handles can
still be taken, pinned, retired and freed. This is a pool-wide allocation
budget, rather than a per-slot reuse budget.

Per slot the pool keeps 8 bytes. The first word has the state in bits 0-1 and
the pin count in bits 2-17. The generation is in bits 18-63 of a 64-bit word;
with 32-bit words it is the second word. Freeing clears the state word; the next
allocation supplies a fresh generation. Chunk layout, handle size and pin
size are unchanged. Freshness is maintained by the trusted builtin; indexed
linear ownership checks pool identity and consumes permissions, but does not
prove the counter implementation. Numeric handles are interpreted in the
pool selected by their caller; generations are scoped to that pool's lifetime.
A slot of another pool and a chunk used after it was given to a pool do not
compile.

`region_pool_lock_saving(&pool, saved)` takes the same lock carrying a
value the caller saved first -- the kernel's interrupt mask -- and
`region_pool_unlock_saved(guard)` releases it and hands the value back to be
restored; the built-in has no CPU-specific code. `region_bytes_assume(address,
bytes)` is the page allocator's boundary: it makes a byte region from an
address the caller asserts is its alone, is an `unsafe fn`, and is
the one way a byte region comes from an address.

**Pins** share a Live slot among several holders, for an object that
several cores reach by handle at once (a TCP connection, a process record):

```
let g = region_pool_lock(&connections);
let pinned = region_pin(g, handle);              // generation-checked
region_pool_unlock(g);                           // the pin outlives the lock
let RegionPinned(Node)::Pinned(p) = pinned else {
    RegionPinned(Node)::Stale => { return; }     // freed or retired since
};
region_pin_at(p).key = 1;                        // the object's own lock decides who may
match region_unpin(p) {                          // no pool lock needed
    RegionUnpin(Node)::Unpinned => {}
    RegionUnpin(Node)::Last(slot) => { ... }     // it was retired: free it
}
```

- `region_pin` counts a pin on a Live slot under the pool lock; the element
  pointer from `region_pin_at` dies with the pin. Several pins of one slot
  give the same element: exclusion between pinners is the object's own
  lock, not the pool's.
- `region_take` refuses a pinned slot (`Stale`), so a slot is never taken
  out from under its pinners.
- `region_retire(p)` frees through the pins: the slot takes no new pins
  (every stored handle becomes `Stale` at once) and whoever gives up the
  last pin -- the retirer (`Retired(slot)`) or a later `region_unpin`
  (`Last(slot)`) -- receives a linear `RegionReleaseSlot(T)[pool, slot]`,
  to free. This release-only permission is one address word, like `RegionSlot`.
  It cannot be published with `region_give` or used to access the element.
  Retirement changes state to Dying/Out without issuing or incrementing a
  generation, so it remains safe at the allocation limit. A slot is never
  freed while pinned.
- `region_free(guard, release_slot)` consumes the release-only permission.
  For an existential pool identity, `region_slot_adopt(guard, release_slot)`
  returns `RegionReleaseAdopt(T)::Adopted(slot)` or `Foreign(slot)`, preserving
  release-only ownership in both outcomes. Adoption cannot restore publication
  permission. `region_slot_abandon` also accepts it, retaining the memory.
- `region_unpin` and `region_retire` are a compare-exchange on the slot's
  word with acquire-release ordering (`atomic_compare_exchange_acq_rel`):
  the last holder sees every other holder's accesses. A slot at the pin limit
  (65535 pins) refuses a new pin as `Stale`.
- A kernel table that keeps an object's identity as two numbers names it
  with `region_handle_from(guard, address, generation)` (a wrong pair is
  only ever `Stale` at the pin), reads them back from a pin with
  `region_pin_address` and `region_pin_generation`, and, holding only an
  address, gets whatever occupies it now with `region_handle_current`.
  `region_pool_next(guard, after)` walks the Live slots (`Next(handle)` or
  `End`; start from `region_handle_from(guard, 0, 0)`).
  `region_pool_lock_is_held(&pool)` lets a debugger that has stopped every
  core avoid waiting on a lock an interrupted core holds.
  `region_pool_lock_contended_hint(&pool)` is an inline, unordered plain
  read of the same word, for contention counters only: a stale heuristic
  that must not decide ownership or guard an assertion.
  `region_pool_empty_chunks(guard)` counts the chunks `region_pool_shrink`
  could give back, for a pool that keeps one against allocation churn.
  `region_pool_space_stats(guard)` returns `(chunks, capacity, nonfree, bytes)`:
  total chunk count, slot capacity, non-Free slots (including Out and Dying),
  and allocated chunk bytes. It borrows the allocation guard and changes no
  state. Samples from different pools do not form one atomic snapshot; this
  is neither a peak count nor a count of user payload bytes.

A record kept for its owner's whole life is Held (GitHub issue #745):
`region_hold(guard, slot)` parks an Out slot's permission in the slot
itself and returns a `RegionHeld(T)`, a copyable reference (address and
generation) only the pool mints; the slot's state word is the place tag,
so holding costs no storage. A Held slot is not Live: `region_take` and
`region_pin` refuse it. `region_probe_held(guard, held)` answers
`RegionHeldProbe(T)::Held(view)` while the slot is Held under that
generation, else `Stale`; `region_held_record(view)` reads the record for
the view's life and `region_held_view_drop` ends it. The answer is a fact of
that hold of the lock (GitHub issue #2140): neither the view nor a reference
from it can be used after the guard is released, also when the lock is taken
again; the caller probes again. An owner that keeps the slot Held by other
means, such as a count that every `region_take_held` checks, is made by a
function that takes the view by `sink` and returns a type of its own, declared
`outlives_guard` ("Witnesses made under a guard").
`region_take_held(guard, held)` gives the permission back out as an Out
slot (`RegionTake(T)::Taken`), once: a second take is `Stale`.
`region_held_none__T()` is a reference no slot answers to;
`region_held_at(guard, address)` names the Held slot at an address;
`region_held_address`, `region_held_generation` and `region_held_equal`
read references; `region_pool_holds_slot(guard, address)` asks whether an
address is any slot of the pool; `region_pool_held_count(guard)` counts
Held slots. `region_pool_first_unproven(&pool)` and
`region_pool_next_unproven(&pool, after)` walk slot addresses with no lock
(0 at the end); they trust that the pool is never shrunk under a walker
(TRUSTED_BASE.md), and every slot they yield is validated again by
`region_probe_held`.

Nonblocking diagnostic inspection is a separate, explicitly unproven mint:
`region_pool_inspect_unproven__T(&pool, &controller, address, generation)`
returns `RegionInspectionProbe(T)[pool, scope]`, with `Busy`, `Stale`, and
`Inspected(inspection)` cases. The controller pointer's element type is a
compile-time generic; its static address supplies `scope`. `Busy` is checked
before traversing any chunk metadata. An unheld pool validates membership,
element alignment, Live or Held state, and generation before issuing the one-word
linear `RegionInspection(T)[pool, scope]`. It never acquires a lock or changes
the pin count. A stopped walk that has only an address names its occupant with
`region_pool_generation_unproven__T(&pool, address)` (0 for a slot that is
neither Live nor Held), read with no lock. The mint asserts that every mutator is quiescent for the whole
loan, including the calling CPU's interrupt paths; the lock test alone does
not establish this. It is not a concurrent substitute for `region_pin`.

`region_inspection_at(inspection)` borrows that permission and returns a
payload pointer tied to its `scope`; `region_inspection_drop` consumes it.
The pointer cannot be used after consumption. Region take, retire, free,
and chunk shrink invalidate live inspections and the pointers made from them.
An external quiescence controller must additionally declare its own context
change boundaries for each inspection type it permits. The maintained
kernel has five private mints borrowing the production full-machine stop;
a source gate holds that set and its resume/start annotations complete.
Physical CPU holding, IRQ masking and the mint's metadata interpretation
remain trusted. The ordinary `no_copy` rule still forbids copying an entire
noncopyable payload through this pointer.

Source `region_of`, `region_of_unlocked`, `region_table_of`, and
`region_table_lock` calls lower
once after generic expansion. User-written calls to the reserved generated
claim/lock names remain errors, including in programs with generic functions.

Overloads are chosen by the name of an indexed type, its static indices
being settled by unification afterwards, and an integer literal argument
does not decide between overloads when the other arguments do.

Not yet: regions declared from the linker map and the DTB, interrupt
masking for the locks, tear-down, a per-CPU front for pools (#674 follows).
The surface is provisional.

### `where` constraints (GitHub issue #672)

A function may state constraints on its static indices before its body:
`fn region_at(r: borrow region(T)[b, n], i: usize @ k) -> ... where k < n`.
`<` and `<=` are supported, separated by commas. Every call must discharge
the constraints; a false or unprovable constraint is a compile error, with
no runtime fallback. `where` is a keyword.

On 64-bit targets, a directly resolved Takibi call can also discharge an
affine `where` constraint with path facts about its actual arguments.
This path covers addition and subtraction over fitting integer literals
and immutable, non-address-taken `usize` scalar bindings. Arithmetic
that supplies a local value must already be proved free of machine wrap.
Unresolved or unproved obligations remain errors. Accepted affine call
proofs emit an obligation for the existing Z3 replay.

The name of a generic struct belongs to it alone: no function, constant, global
or type may share it. Its parameters differ from each other, its fields too, and
a value argument must fit the integer type of its parameter.

A function that takes a parameter of generic struct type with a bare name
in a value position (`fn pick(b: &B(N))`) is generic over that value
parameter `N`, and every expression use of `N` in its body reads as the
instance's constant. A binder in that function that reuses the name is
therefore a compile error (GitHub issue #1783, decision A): an ordinary
parameter, `let`/`let mut`, let-match, tuple destructuring, a `for`
counter, a slice `for` element or a match payload binding, at any nesting
depth. Rename the binding.

Const-generic values inferred from a parameter's generic struct type are
substituted in these constraints separately for each instantiation. For
example, `where k < N` on a function taking `Buffer(N)` becomes `k < 4`
for `Buffer(4)`; the runtime singleton index `k` remains a call obligation.
In functions with `where` clauses, the arithmetic flow checker also uses
clauses over immutable unsigned scalar singleton parameters to prove fixed
array indices, including inline record array fields. It checks machine
non-overflow before using an arithmetic expression as an integer term. Each
accepted index emits an arithmetic obligation for Z3; raw pointers do not
acquire an inferred extent. Proofs are specific to the function instantiation.
Concrete capacity relations need no redundant assertion. A remaining bounds
diagnostic describes the required range and path facts, and points to
`static_assert` for explicitly checking an intended compile-time capacity
invariant. Such an assertion is checked, not assumed, and does not establish
an unproved runtime input restriction; that restriction belongs in the input
type or `where` contract. General nonlinear terms remain unsupported.

Constants, normalized static expressions and constant refinement intervals
keep their existing fast paths. In the interval path a product of static
indices, such as `where x * y < 100`, is bounded from its factors'
intervals when every factor is known non-negative (GitHub issue #807); a
factor with no interval or a negative bound leaves it unprovable, and a
bound too large for the compiler's own arithmetic is treated as unknown,
never wrapped. A bounded order graph additionally uses:

- The enclosing function's declared `where` clauses as body assumptions.
- Direct `<`, `<=`, `>` and `>=` comparisons, including conjunctions, in
  `if` branches. A recognized negated comparison applies to the false
  branch and to the continuation after an always-returning true branch.
- Stable local value identities, bare slice bindings' `.len`, and the
  built-in `region_count(r)` for a bare Region binding. Immutable numeric
  aliases preserve equality with their initializer.
- Call substitution from singleton parameters (`usize @ k`) and built-in
  Region counts to the actual values/extents. A `<` path must contain at
  least one strict edge; a path of only `<=` edges does not prove `<`.

For example, `if (index < limit) { bounded(limit, index); }` discharges
`bounded(limit: usize @ n, index: usize @ k) where k < n`. A forwarding
function with the same precondition can call `bounded` directly. The same
graph proves correlated slice indices without requiring a Region.

Facts use resolved local binding identities; shadowed names are distinct.
A `for` counter is related to its upper-bound expression in this same graph,
including immutable local slice-length aliases. Mutable global descriptors
are excluded from runtime order evidence.
Reassignment, shadowing and a descriptor's address escape invalidate runtime
links. Writes to slice elements preserve the descriptor's length. Taking a
tracked binding's address anywhere in the function conservatively prevents
runtime order evidence for it, even before the address-taking statement.
Slice endpoint evidence has the same address-escape restriction. Facts introduced in a branch or loop do not
escape it, except the explicit early-return continuation above. Sequential
reassignment ends that continuation's facts before checking the assignment.

The graph does not evaluate runtime addition, subtraction or multiplication,
or treat machine arithmetic as unbounded arithmetic. Existing normalized
static terms such as a Region tail count `n-k` are opaque identities in the
graph; the existing checked Region split establishes what that count means.
Ordinary integer overflow behavior is unchanged. There is no external solver.

Bounds do not establish storage identity, lifetime, initialized contents or
protocol progress. Region/Place ownership and borrow rules still apply.
A nominal stored integer wrapper does not carry an inequality merely by
naming a capacity; general returned or stored predicate packages are not
implemented. Neither runtime refinement-bound syntax nor runtime physical
span minting is added by this rule.

### Publication Records (GitHub issue #299)

```
struct publish Event {
    seq: usize;      // the publication field
    cpu: usize;
    code: usize;
}
```

The second safe surface over the atomics above, beside the lock. A record
is published by writing its payload and then writing one designated field
LAST; it is read by loading that field, copying, and loading it again.

**The protocol is an ORDER, and an order is what a hand-written version
loses first.** Swapping two adjacent stores compiles, passes every
single-threaded test, and publishes records that were never finished. So
the order is not left to a comment here:

```
let w = publish_begin(&records[slot]);   // linear. clears, then hands over
w.cpu = cpu;
w.code = code;
publish_commit(w, sequence);             // consumes w, release-stores it
```

- **The first field is the publication field**, positionally, and it must
  be `usize`. It is also the field at offset 0, which is the address the
  atomic takes -- a separate marker would let those two drift apart and
  then need a check that they had not.
- **Payload fields are integers, `bool`, enums, and fixed-length arrays
  of those.** No pointers and no aggregates. The record is copied by value
  and decoded from its emitted layout by a debugger outside this program;
  a pointer names an address space that may not exist by the time anyone
  reads it, and an aggregate brings interior padding. An array of scalars
  has none, so it is copied and decoded exactly as that many scalar fields
  would be (GitHub issue #534).
- **An array field is written one element at a time, through the token:
  `w.bytes[i] = v`.** It is read the same way, `out.bytes[i]`. Everything
  else that would make a place to store through later is refused, on a
  record and on a token alike, because the place outlives the commit:
  taking the address of any payload field or element (`&r.f`,
  `&r.bytes[i]`), a range slice (`r.bytes[a..<b]`), and the array's decay
  to `*elem` by a cast, a call argument or an annotated `let`.
- **A record is never assigned as a whole** (GitHub issue #554).
  `slot = other;`, `ring[i] = other;`, `*p = other;`, and a store of an
  ordinary struct or field that holds a record by value are refused. Each
  would write the publication field with an ordinary store, which no token
  orders after the payload. A record is written through the token and read
  out with `publish_copy`. Taking `&slot` for those two, and reading a
  copied record's fields, are unaffected. The bulk forms store the field in
  the same way and are refused too (GitHub issue #2237): `slice_copy` into
  records, `zero_fill` of one, and a writable byte view (`p as []u8`). A
  readonly byte view (`p as []const u8`) writes nothing and is accepted. A
  cast of a record's pointer to another raw pointee needs `unsafe`.
- **A record named by `&place` is taken as a reference** (GitHub issue
  #731). `publish_begin(&records[i])` (a refined index or another checked
  place) returns a `&mut` token, and the payload stores through it are not
  raw access; `publish_copy(&src, &dst)` takes its source as `&T` and its
  destination as `&mut T` the same way. A record reached through a raw
  `*T` or `*align(N) T` value keeps a raw token: the raw origin is the trust, and it is
  counted where the token is used.
  `&p.record` through a raw `p` is such a reference, so it needs `unsafe`,
  around the argument or around the call (GitHub issue #2137).
- **`publish_begin` returns a LINEAR token.** A record left in flight is
  a compile error on every path that could leave it that way, not a slot
  that stays torn until something wraps over it.
- **`w.f = v` is the only way to write a payload field.** An ordinary
  `records[slot].cpu = 1` is rejected: no live token. This is what makes
  the write order checkable -- outside a begin/commit interval there is no
  value in scope to spell a payload store through.
- **`w.seq = v` is rejected outright.** `publish_begin` and
  `publish_commit` are the only two stores to the publication field, and
  those two stores are the commit protocol.
- **`publish_abandon(w)`** is the second consumer, for a path that decides
  not to publish. Without it, `if (...) { return; }` inside a write is
  inexpressible. It leaves the field at 0, which readers already skip.

**`publish_begin` clears the commit word first, then scrubs the payload.**
The order is load-bearing: until the field is zero a reader may still accept
the record, and what follows scribbles on it. The clear is a release, which
orders only the accesses before it, so a store barrier follows it (`dmb
ishst` on AArch64, `fence w, w` on riscv32; x86-64 keeps stores in order):
another core that sees a payload store also sees the zero, or a later
sequence, when it re-checks (GitHub issue #2048). The
payload is scrubbed at all because a field the writer does not set would
otherwise keep the PREVIOUS record's value and be published as this one's
-- `linux_user/publish` measured exactly that before the scrub existed.
So the type of every payload field must admit zero; `publish_begin` on a
record with a `{4..<8 as usize}` field, or an exhaustive enum without a 0
case, is refused (GitHub issue #2345).
The token proves the payload is written only between the clear and the
commit. **A commit also requires every scalar, `bool` and enum payload
field to have been assigned through the token on every path reaching it**
(GitHub issue #476), and the error names the fields that were not. An `if`
or `match` counts a field only if every arm that falls through assigns it,
and an arm that returns is not counted. A loop body may run no times, so
what it assigns does not count after it. `publish_abandon` requires
nothing. The check follows a token only under the name it was begun with, in
`let w = publish_begin(...)` or a later `w = publish_begin(...)`, also with
`unsafe { ... }` around the call. A commit of
a token that was renamed, or that came out of a call, a tuple, a variant, a
`match` or a generic parameter, is refused (GitHub issue #2159). An array
field is exempt, because it is written element by element
and usually in a loop. Its unwritten elements read as the scrub leaves them,
and a record carrying one says how much of it is meaningful in a scalar
field, which is required. That exemption is why the scrub stays: it is what
an array's unwritten tail reads as, and it keeps a slot from carrying a
previous record's bytes forward.

The reader:

```
let taken: usize = publish_copy(&records[slot], &out);
```

Acquire-load the commit word, read the payload into temporary values, then
order those reads before acquiring the commit word again. Compare the two
sequence values before writing the destination. Returns the sequence the copy is consistent at, or `0` for
"nothing valid here" -- already this protocol's unpublished value, since a
committed sequence is never 0. A zero result leaves the destination
unchanged, including its sequence field. A nonzero result writes the
staged payload fields and the matched sequence. For tracked uninitialized destinations, the checker grants
field-only initialization under `taken > 0`. A zero or ignored result
provides no initialization guarantee; padding is never certified by the
publication operation.

For an unusually large record, use
`publish_copy(&source, &destination, &scratch)` to choose the temporary
storage explicitly. All three operands must be direct addresses of records
of the same publication type, rooted in three distinct by-value storage
bindings. Field access through ordinary records and indexing fixed arrays
preserve the root. Instead, an operand may be a field of the struct that a
`&mut` binding refers to. It is separate from another field of the same
struct through the same binding, and from a variable that is only a record or
an array of records (GitHub issue #2182). Other references, raw pointers,
slices, returned places, and two fields or elements of one variable cannot
establish this separation. The destination has the same guarantees as in the two-argument
form. The scratch payload may be overwritten even when the copy returns
zero. If the first sequence load was nonzero, the operation clears the
scratch publication word before writing the payload, so a touched scratch
record remains unpublished. Its padding is untouched. The checker discards
tracked initialization facts for the scratch place and grants none in
return. Three separate roots prevent operand overlap; the caller must also
keep the scratch exclusively accessible during the operation. The explicit form keeps the payload
in that storage across the re-check, rather than holding its fields live
in the function.

**The re-check after the copy is the part being bought.** The copy is not
atomic; a writer that wrapped onto the slot while it ran leaves a mixture
of two records that each look complete, and the only evidence is the
commit word changing underneath. It is the step a hand-written reader
omits, and its absence is invisible in review because the code looks
finished without it.

**Stated limit.** A pre-initialized destination can still be read without
checking whether the copy succeeded; initialization is not freshness.
For such a destination nothing forces a branch on the returned sequence: `publish_copy` itself still answers a `usize`. A caller that
wants the branch forced can wrap it in a generic function returning a
`must_use generic variant` such as `Snapshot(T) { Unpublished; Copied(*T); }`
(see "Generic Variants"; linux_user/generic_variant does this for two
record types).

**These do not require `unsafe`**, unlike the atomics they are built from.
That is the point of having them: the ordering argument is made once, in
the compiler, instead of at every call site. What is NOT here, and
deliberately: a cross-CPU total order. Publication makes an individual
record readable; per-CPU rings stay independently written.

## Protocol Declarations (GitHub issue #720, first slice)

A `protocol` item declares a resource-transfer protocol once. The compiler
validates it into one representation and, with `--generate tla <dir>`, writes
`<dir>/<Name>.tla` and `<Name>.cfg` from it and exits. Otherwise the same
representation generates sealed permission types (below) in place of the
item; they use the built-in region, so a program with a protocol compiles
with `--regions`.

```takibi
protocol RegionTransfer[inst: usize] retains region(u8)[b, n] {
    state Ready access write;
    state Reserved[req] access write;
    state InFlight[req] device;
    state Unconfirmed[req] device;
    state Halted;
    init Ready;
    transition reserve(Ready) split -> Reserved[fresh req] | Refused(Ready);
    transition submit(Reserved[req]) requires prepared -> InFlight[req];
    observe completion(InFlight[req]) -> Matching[req] completes | Foreign;
    transition resume(InFlight[req], Matching[req]) -> Ready;
    transition expire(InFlight[req]) -> Unconfirmed[req];
    observe reset(Unconfirmed[req]) -> Confirmed[req] quiesces;
    transition halt(Unconfirmed[req], Confirmed[req]) -> Halted;
    transition restart(Halted) -> Ready;
    property disjoint;
    property prepared_before_read;
    model cells 2;
}
```

Every word inside the body is an ordinary identifier recognized only in that
position; `protocol` itself is the one contextual keyword.

- `state Name[params] attrs;` -- `access write` grants the CPU authority over
  the retained span, `device` makes the span device-accessible once entered
  from a non-device state (publication). Only a device protocol's `tx` state may
  have both (below, GitHub issue #2550).
- `state Name[params] attrs { f: T = k; ... }` (GitHub issue #1395) -- the
  state's owner also carries data fields: a scalar type each and an integer
  literal initial value that fits it (0 or 1 for `bool`). An edge into a state carries each field the input
  state declares with the same name and type and gives every other field its
  initial value (`P_init` initialises them all). So a ring's cursor travels
  with the owner across publish and completion, and exclusivity over it is
  the linear owner's, not a lock's. Fields are not part of the generated
  TLA+ model: it checks region authority only, and says nothing about the
  data.
- `init Name;` -- exactly one parameterless initial state, holding the whole
  region as CPU-available authority. A `device` state is refused here
  (GitHub issue #2194).
- `transition name(Input[args], Witness[args]) mods -> Alt | Label(Alt);` --
  consumes one input state and produces exactly one of the alternatives; the
  grammar has no way to drop or duplicate the retained region. A result
  argument must be bound by the input or written `fresh x`. `split` (only out
  of the initial state) moves a nonempty span into the owner; returning to the
  initial state merges it back. `requires prepared` (only from an `access
  write` state) requires every held cell to have been written.
- `observe name(Subject[args]) -> Outcome[args] mod | ...;` -- an external
  observation, the declared trusted boundary. An outcome's arguments must be
  bound by its subject. `completes` ends device access (only on a `device`
  subject), `quiesces` ends it for a stop/reset, and an unmarked outcome is
  not evidence about the span. A transition's witness must be an outcome
  observed on that transition's own input state, with the same arguments:
  each one must be the input's argument at the position that the observation
  names (GitHub issue #2329). The names may differ, so after `observe
  arrival(Fly[req, prev]) -> Done[req] completes`, a transition may take
  `(Fly[a, z], Done[a])` but not `(Fly[a, z], Done[z])`.
- An observation only borrows the owner, so it can be made twice and leave a
  spare witness. A `completes` or `quiesces` witness of a `device` state must
  therefore not fit a later request (GitHub issue #2185): if the edges can
  give the region to the device again and come back to that state with every
  identity that the witness names in its old place, the declaration is
  refused at the edge that gives it again. Write `fresh` for one of them. An
  edge between two `device` states that consumes such a witness counts as
  giving the region again.
- `transition name(Input[args], Witness[args], x: T, ...)` and `observe
  name(Subject[args], x: T, ...)` (GitHub issue #1159) -- after the subject
  (and a transition's optional witness) an action may take value arguments,
  each a scalar type. They are what one action needs from its caller -- the
  doorbell a publication rings, how long its event is awaited -- not state:
  the generated wrapper `P_name` takes them after its own parameters and
  passes them unchanged, in order, to the lowering, which must declare them
  last with the same types; no owner stores them and the next action does
  not see them, so they cost no owner copy. The generated TLA+ model ignores
  them. A name the wrapper binds (`s`, `w`, `i`, `k`, `value`, `snap`,
  `next`, a region or state index, a `__off` name) is rejected, as is a
  value argument on an observation with a `snapshot` outcome. Use them for
  a per-action value and a state field (#1395) for a value that must
  survive into later actions.
  A value argument may instead be a borrowed guard, `g: borrow G[&L]`
  (2026-11-08, #1159 (1a)), so the lowering reaches `guarded_by(L)` fields
  with `guarded_ref(g, ...)`. Being borrowed, the caller still holds it, so
  L is held for the whole action; `guarded_ref` checks that the guard's
  index is `&L`. A bare owned value argument is rejected. In the kernel,
  `xhci_ring_event`, `xhci_input_publish` and `xhci_input_used` take
  `borrow BlockDeviceGuard[&block_device_lock]` this way.
  A value argument may also consume a private linear token,
  `confirmation: sink ResetConfirmation[&device]`. The token must be a
  private linear struct with one static parameter, declared in the
  protocol's source file. This is a structural restriction: there is no
  semantic distinction between a guard and a reset token. A private linear
  guard with this shape is also accepted as a sink and consumed. The wrapper
  moves it unchanged to the lowering;
  ordinary linear checking rejects reuse by the caller; the sink lowering
  is the destruction boundary. The
  existing private constructor rules reject fabrication by another file,
  and the static device identity must match. This does not verify a token
  mint's hardware observation or tie a protocol region to that device:
  those remain the concrete mint and caller boundary's trusted obligations.
- `property disjoint;` checks that CPU and device authority never overlap,
  `property prepared_before_read;` that the device never reads an unwritten
  cell. At least one is required.
- `model cells N;` (1..3) is the finite bound of the generated model.

Generated permission types. The generated code belongs to the synthetic
file `<protocol Name>`, so file privacy makes it the only code that can
construct a state owner, read its region or mint a witness. For `protocol P
... retains region(T)[b, n]`:

- each `state S[p]` is `linear struct P_S[b: addr, b__off: usize, n: usize,
  p: usize] { private memory: region(T)[b, n]; }`. Every state retains the
  whole region; in a non-`access write` state nothing outside the generated
  code can reach it;
- a state with fields puts them, private, before `memory` (an owner literal
  reads them before the region moves out of the consumed input). Each field
  `f` gets `inline fn P_S_f(s: borrow P_S[...]) -> T`, callable anywhere,
  and `inline fn P_S_set_f(s: borrow mut P_S[...], value: T)`, a private
  function of the file that declares the protocol: only its lowerings and
  helpers change the data. A snapshot observation's `_release` on a state
  with fields takes `borrow mut`, and so does its lowering, so the consumer
  can advance its cursor;
- `P_init(memory: region(T)[b, n]) -> P_<init>[b, b__off, n]` and
  `P_release(P_<init>[...]) -> region(T)[b, n]` move the region in and out;
- each `access write` state gets `P_S_write(s: borrow P_S[...], i: usize @
  k, value: T) where k < n` and `P_S_read(s: borrow P_S[...], i: usize @ k)
  -> T where k < n`; no other state has any function reaching its region,
  and no pointer escapes. When the declared count names a constant
  (`retains region(u8)[b, RING_BYTES]`), every generated signature uses
  that literal count, so only owners of that length exist and indices are
  proved against it; with a static count `n`, a caller must prove `k < n`
  itself;
- each outcome with arguments `W[a]` is a private linear view `P_W[a]`;
  `P_W_spend(w: sink P_W[a])` discards one;
- `observe o(S[a]) -> ...` generates `variant P_o_Raw { W; ... }`, `variant
  P_o_Outcome[a: usize] { W(P_W[a]); ... }` and `P_o(s: borrow P_S[...]) ->
  P_o_Outcome[a]`, which calls the user's `fn o(s: borrow P_S[...]) ->
  P_o_Raw` and brands its answer with the state's own identity;
- `transition t(I[a], W[a]) -> R[a]` generates `P_t(s: P_I[...], w: P_W[a])
  -> P_R[...]`, which consumes the witness, calls the user's `fn t(s: borrow
  P_I[...])` and moves the region into the successor. With several results
  or a `fresh` identity it returns `variant P_t_Result[b, b__off, n, a]` (a
  `fresh` result is an existential payload) and the user's function returns
  `variant P_t_Choice { Label; ... }` to choose.

Every transition and observation needs its user function -- its lowering --
in the declaring file, taking exactly `borrow P_<input>[...]` with the
state's static arity, returning the type above and adding no `where`
constraint (the generic wrapper could not discharge it); a missing or
misshaped one is rejected. That function is the reviewed side-effect or trusted
observation boundary; it receives no access to the region. The region's
identity `b` is the protocol instance's identity: the declaration's own
static parameters take no part in the generated types yet. Access covers
the whole retained region in every writable state; the model's reserved
span and `requires prepared` are not tracked by the types.
`linux_user/protocol_ring` exercises the accepted shape.
Generated functions that no program function reaches, directly or through
other generated functions, are dropped after the declaration and its
lowerings are checked (GitHub issue #782): an unused accessor costs nothing
in the image and changes no verdict.

Generated code rule (GitHub issue #786). Every function the compiler derives
-- protocol code, region built-ins, and any future generator -- must be:
1. on demand: emitted only when referenced;
2. internal linkage, and `inline` (LLVM `alwaysinline`) when it is small
   (address arithmetic, an index check), so it does not survive as a
   function of its own in the image. The compiler marks each derived function
   whose body is at most three statements without a loop or a branch (GitHub
   issue #2593); a generator says `inline` itself for a longer one;
3. removable by the linker when still unreferenced: by default (without
   `--no-function-sections`) every defined function and data object is in a
   section of its own (`.text.takibi.<name>` with frame pointers, the
   default, `.text.<name>` under `--no-frame-pointers`; `.rodata.`/`.data.`/`.bss.<name>` by kind), and
   the kernel links with `--gc-sections`.
A generator that cannot meet all three is not accepted. Protocol code is
internal; its element accessors (`_read`, `_write`, `_store`, `_push`), device spans (`_span`,
`_span_at`), `_release`, witness `_spend` and snapshot `_value` are `inline`.
`--generate protocol-source <dir>` writes each protocol's generated source as
`<dir>/<Name>.tkb` and exits, so a diagnostic that points into `<protocol
Name>` can be read against it; only the declaration is validated.

Rejected: unknown or duplicate states, outcomes, actions or labels; arity
mismatches; unbound or shadowing identities; a name given twice among the
protocol's parameters and the region's base, or a state parameter that has the
base's name; witnesses no observation of the
input state produces; a witness with no arguments (it carries no request
identifier); a transition out of a `device` state to any non-device state
without a `completes` or `quiesces` witness; states unreachable from `init` (they would need an
outside constructor); unsupported attributes, modifiers, properties or bounds.
The model's verdict is bounded evidence about the declaration, never a
compiler assumption. `make modelcheck` generates the models of
`kernel/models/protocols/*.tkb`; the fixed declaration must pass and each
one-line fault control must violate `Safety`. Faults the static rules
above already reject are compiler tests instead of model controls.

### Device protocols (GitHub issue #720 option a)

A direction after the retained region makes a protocol a device protocol:
`retains region(T)[b, N] tx` (the CPU writes, the device reads), `txrx` (below) or `rx`
(the device writes, the CPU reads). The generated wrappers then do the
cache work, so that the cache operation and the state change are one step
that no other code can split:

- A publishing edge -- a transition from a non-`device` state into a
  `device` state -- cleans the whole region (`tx`), or cleans and
  invalidates it (`rx`, the existing `dma_prepare_rx` lowering), moves the
  region into the device state, and only then calls the transition's
  lowering. That lowering takes `borrow P_<target>[...]`, the device-state
  owner, instead of the input state; it is where the address reaches a
  descriptor or a doorbell. A publishing edge has exactly one result (it may
  take a `fresh` identity, packed into a one-case `P_t_Result` as for any
  fresh result) and is not a `split`.
- For `rx`, a finishing edge -- a transition from a `device` state to a
  non-`device` state, which already needs a `completes` or `quiesces`
  witness -- invalidates the whole region after its lowering and before the
  region moves into the CPU-access state. A `tx` finishing edge has no cache
  work.
- The emitted model of a device protocol (GitHub issue #778) carries the
  cache: cached, dirty and stale cells, CPU writes and reads, speculative
  fills and evictions, device reads of `tx` cells and device writes of `rx`
  cells, and each edge's generated cache step, taken from the same rule
  the wrappers are generated by. `Safety` adds `CacheCoherent`: the device
  never reads a dirty `tx` cell, never writes an `rx` cell with a dirty
  line, and the CPU never reads a stale copy. A protocol without a `split`
  holds every cell from its initial state on. `make modelcheck` checks
  `TxTransfer`, `RxTransfer`, `PacketBuffer`, `LiveTable` and `LiveRing` under
  `kernel/models/protocols/`, and as fault controls their models emitted
  with `--internal-tla-omit-cache publish`, `finish` or `store` (the clean of
  what the CPU writes in a `device access write` state), which leave that step
  out of the model only (the generator always emits it); a control that
  would leave nothing out is an error. A `snapshot` observation (GitHub
  issue #801) is one model step per held cell: the generated per-element
  invalidate, then the copy, which faults on a stale line; `refresh` is
  its control. The step says nothing about the order of the loads, so it is
  the same for `first` and `unordered`; the litmus pair
  `kernel/models/litmus/VirtioUsed` is the check of that order. The model has one cache, not one per core: the generated
  steps are by address and the per-core behaviour of each builtin is
  `kernel/models/DmaCacheVisibility.tla`'s.
- Each `device` state S gets `P_S_span(s: borrow P_S[...]) -> DmaDeviceSpan`
  (the whole region) and `P_S_span_at(s: borrow P_S[...], i: usize @ k) ->
  DmaDeviceSpan where k < N` (element i). The span is the existing
  `DmaDeviceSpan` of protected fixed DMA allocations: tied to the borrowed
  owner, it cannot be stored, passed to a retaining parameter, or used after
  the owner moves, and `unsafe { dma_span_address(span) }` remains the only
  address export. No device state has a plain write function: a `device access
  write` state (below) has publishing operations instead. Only an `access
  read` tx state (below) has a read function. A
  CPU-access state has a span only when it is declared `access write
  addressed`: for a structure that holds its own address (an xHCI Link TRB)
  or whose address programs the controller while the CPU still writes it
  (a dequeue pointer). `addressed` is accepted only on an `access write`
  state of a device protocol.

- An `rx` protocol may read a region the device still owns, one element
  at a time, through a snapshot observation (GitHub issue #720, decision
  E1): `observe poll(Live[req]) -> Entry snapshot first dw3 | Empty;` on a
  `device` state. Every snapshot outcome states its read order (GitHub issue
  #2493), and one that does not is an error. The device writes an element's
  data before the field that says the element is written, and the CPU may
  load the two in the other order.
  - `snapshot first f`: the generated `P_poll(s: borrow P_Live[...], i: usize
    @ k) where k < N` invalidates element i's cache lines, reads field `f`,
    and calls the lowering `fn poll(s: borrow P_Live[...], first: F) ->
    P_poll_Raw`, where F is the type of `f`. The lowering decides from that
    field alone; it cannot take the element. On `Entry` the wrapper executes a
    load barrier (`DSB SY` on AArch64, `fence ir, iorw` on riscv32), invalidates
    the lines again and copies the element. The second invalidate discards a
    line that the cache fetched before `f` was read. The copy holds `f` as the
    lowering saw it, so every other field is at least as new as `f`. `f` is a
    field of the element struct itself, an integer or an enum. One load must
    read it: a 64-bit field on a 32-bit target, a field of a packed struct and a
    private field are errors.
  - `snapshot unordered`: no order is needed, for example because the element
    is one word or because another observation already ended the device's
    writes to it. `P_poll` invalidates the lines, copies the element once and
    calls `fn poll(s: borrow P_Live[...], value: T) -> P_poll_Raw`.

  The compiler cannot see whether `f` is the field that the device writes last,
  nor whether `unordered` is true; compare both with the device's manual. On
  `Entry` the wrapper returns a linear `P_Entry[b, b__off]` holding
  the copy: `P_Entry_value(e)` reads it, and `P_Entry_release(s, e)`, which
  must name an owner of the same region, consumes it and calls the lowering
  `fn poll_release(s: borrow P_Live[...])` -- the consumer's acknowledgement
  to the device, for xHCI the dequeue pointer. Dropping an entry is a type
  error. A snapshot ends no device access, has no arguments, and is never a
  transition's witness. Invalidating the lines around one element is sound
  because the region owns whole lines and the CPU holds no write authority
  over it while it is in a device state, so no line holds CPU data to lose.

- A `txrx` region (GitHub issue #740) is one the device reads and writes
  in turn, such as a packet buffer received into and then sent back in
  place. Every publishing edge of a `txrx` protocol names its direction
  before `->`: `transition post_rx(Free) rx -> RxPosted[fresh req];` gets
  the `rx` cache work, `transition post_tx(Filled) tx -> TxPosted[fresh
  req];` the `tx` one. A device state takes the direction of the edges that
  publish into it, carried along device-to-device edges; its finishing
  edges and snapshot observations follow that direction (a snapshot only
  of an `rx` state). Rejected: a publishing edge of a `txrx` region without
  a direction, a direction on any other edge or in any other protocol, and
  a device state published both `tx` and `rx`.
  `linux_user/protocol_txrx` runs the packet shape.
- `state Live[req] device access write;` (GitHub issue #2550) is memory that
  the device reads while the CPU writes it: a descriptor table, a ring with a
  moving index, an array of pointers. It is accepted only where the device
  reads the region (a `tx` state), and never with `addressed`. The state has
  the spans of every device state, so its address comes from the owner. The
  CPU has no `_write` and no `_read` there, only operations that the compiler
  gives their order. There are two kinds.
  - A table, which is a state without the ring edge below. `P_S_store(s: borrow
    P_S[...], i: usize @ k, value: T) where k < N` stores one whole element,
    cleans its cache lines and executes the publication barriers, so the
    element is visible to the device when the call returns: before any index,
    doorbell or command that the CPU writes later.
  - A ring, whose device reads entries up to an index that the CPU moves. Its
    state has one edge that says so: `transition kick(Live[req]) first ring
    last idx -> Live[fresh again];`. The region is one element, a struct that
    is not packed. `ring` is its array of entries, with a power of two of them
    and at most 32768, and `idx` is a `u16`, the free-running count of entries
    (virtio's avail ring). `P_S_push(s: borrow mut P_S[...], value: E)` stores
    the entry at the count modulo the length and adds one to the count, which
    is a private field of the owner. It moves no index and cleans nothing. The
    edge `P_kick` cleans the region, so every pushed entry is visible, then
    stores the count into `idx`, then cleans again, and only then calls the
    lowering, which may ring a doorbell. `P_S_pushed(s)` reads the count. The
    publishing edge into the state writes zero to `idx` before its clean.

    So the driver never supplies an index, and there is no operation that
    moves one before its entries. Rejected: `first` without `last`; a kick
    whose input is not a `device access write` state or whose result is another
    state; a second pair of fields in one protocol; a `device access write`
    state of such a protocol without a kick; and an edge into the ring from a
    device state that does not count.

  The compiler cannot see, and the declaring file must state: that no more
  entries are pushed than the device has consumed plus the ring's length; that
  an element which is stored again is not in use by the device; that `idx` is
  the field the device reads first; and that a structure with an index is
  declared as a ring and not as a table. `linux_user/protocol_live` runs both
  kinds, and `kernel/models/litmus/VirtioAvail` is the check of the order
  between an entry and the index.
- `access read` grants element reads only (`P_S_read`, no `P_S_write`).
  It is never combined with `access write`, so a read-only state stays
  distinct from writable ones. On a `device` state it is accepted only when
  the device reads the region (a `tx` state): the CPU may then read what it
  posted, for example a retransmit queue holding a sent packet, because the
  publishing clean left every line equal to memory and nothing writes the
  region while it is posted (`kernel/models/DmaTxReadBorrow.tla`). An `rx`
  state with `access read` is rejected; a snapshot is the only read there.
- When the region's element is a struct with a `bytes: [u8; M]` field (a
  packet buffer), every `access write` or `access read` state also gets
  `P_S_bytes(s: borrow P_S[...], i: usize @ k) -> [u8; M..] @ b where k <
  N` (`[const u8; M..]` for `access read`): element i's bytes in place, for
  header overlays and parsing without a copy. The slice is derived from the
  owner's borrow and cannot be used once the owner moves to another state.

A device protocol must fix its count with a declared constant, retain a
region of `u8` or a named type, and declare at least one `device` state. It
is accepted only in a file named by `--device-semantics-file <path>`: its
`observe` lowerings assert completion and quiescence. The kernel's list is
`kernel/DEVICE_SEMANTICS_FILES`. On a cache-maintained target the region's
byte extent must be whole cache lines, and every region that reaches
`P_init` must start on a line: the compiler follows each region argument
from `P_init` back through direct calls to where its identity and element
offset are concrete (GitHub issue #779), also when the region travels inside
an owner struct, a variant or another protocol's owner (GitHub issue #2189),
and requires that identity to be
a region backing global declared `align(L)` for the line size L and the
offset, in bytes, to be a multiple of L. A region split from a larger one
at constant points is accepted when it starts on a line; one whose identity
or offset is not fixed at compile time -- a split at a run-time point, a
region converted from bytes (`region_bytes_typed`, `region_bytes_assume`),
an identity opened from a stored existential -- is refused at the call
that hands it on, and so is a function that hands a region on to `P_init`
used as a function value. The property is inferred, not written: a later
visible region kind such as `region line(T)[b, n]`, whose split rules keep
the kind, would carry the same property in signatures (GitHub issue
#1006, the syntax review). On a coherent target (x86-64) the cache work lowers to the
publish/consume barriers. A target with neither rejects device protocols.
The generated cache work calls `__protocol_dma_*` builtins, which only a
device protocol's generated code may call.

Not covered yet: the emitted TLA+ model has no cache variables, so it says
nothing about the cache work (`kernel/models/DmaCacheVisibility.tla` is the
model of that order).
`linux_user/protocol_tx` runs a `tx` protocol whose owner is kept in a
global `Place(exists b: addr. exists o: usize. TxRing_Ready[b, o, 4])` and
moved across functions.

## Function Pointers, extern fn, and Overloading

- `fn(T...) -> R`, `fn !{}(T...) -> R`, and
  `fn !{may_block}(T...) -> R` are first-class function pointer types (see
  "Blocking and Interrupt Effects" above). `unsafe fn(T...) -> R`, with or
  without a row, is the type of a function whose call needs `unsafe`.
- `extern fn name(params) -> ret;` declares an externally-defined
  (assembly-implemented) function, emitting an LLVM `declare`. `extern
  fn` is **not** overloadable -- its unmangled symbol name is an external
  ABI contract. A call needs `unsafe` (GitHub issue #2137): the compiler sees
  no body, so the caller shows that the function's condition holds. For the
  same reason the name is no function value, inside `unsafe` either. An extern
  that is safe for every argument gets one wrapper that says so, and the rest
  of the program calls that:

  ```takibi
  extern fn cpu_offset_asm() -> usize !{};
  // Safe for every caller: it reads one register.
  inline fn cpu_offset() -> usize {
      return unsafe { cpu_offset_asm() };
  }
  ```

  The wrapper says in its own effect row what the extern's row says. An extern
  without a row may mask interrupts, and so may a wrapper of it. An
  `extern fn` needs no word `unsafe`, and `unsafe extern fn` is a syntax error.
- A call of a function's name calls the function, whatever else has the
  name. It is a compile error while a function value of that name is in
  scope: a parameter, a local, a loop variable, a match payload or a global
  (GitHub issue #2400). Rename the binding. This holds for a generic, an
  overloaded, an `extern` and another file's `private` function too. A
  function value of that name may still be passed on, and a variable that is
  not a function may have the name.
- `fn name(params) -> ret;`, a function without a body, declares an
  interface that is implemented elsewhere in the program; see "Declarations
  Without a Body" below.
- A function that has the name of a C library function, such as `memcmp`,
  is not taken for it: a call runs the body, or the `extern` function, at
  every optimization level (GitHub issue #2343). LLVM calls a few names
  without a call in the program: `memcpy`, `memmove`, `memset` and names that
  start with `__`, such as `__udivdi3` for a 64-bit division on riscv32. A
  function, global or exception entry of such a name is a compile error. An
  `extern fn` or `extern symbol` keeps the name, and so does a function
  passed as `--external-entry`. LLVM's calls then run that function, so it
  must do what C or the compiler's library specifies; this is not checked.
- `extern symbol name;` declares a symbol defined elsewhere (hand-written
  assembly or the linker script) with no Takibi type at all -- there is
  nothing to read or write through it, only an address. Referencing the
  bare name evaluates to that address as a `usize` (GitHub issue #225).
- `embed_file("path")` (GitHub issue #230) reads a real file at compile
  time and becomes a `[u8; N]` array constant, `N` the file's actual byte
  size -- no `.incbin`-in-a-hand-written-`.S`-file plus `extern symbol
  start`/`end` pair plus runtime `end - start` subtraction needed to get
  the same data into `.tkb`. `path` resolves the same way `use "...";`
  resolves its own paths (relative to the directory `takibi` is invoked
  from). Restricted to exactly one position: the direct initializer of a
  top-level `let`/`let mut` (`let mut` for a writable/`.data`-like array,
  plain `let` for read-only/`.rodata`-like, matching how these two forms
  already differ for any other global) -- any other position (a local
  `let`, a function argument, nested inside another expression) is a
  compile error. An explicit array-size annotation on the global is still
  allowed and gets verified against the real file size like any other
  typed initializer (a mismatch is an ordinary type error); the
  restriction is about position, not annotation presence.
- `vector_table { N => target; ... }` declares the target architecture's
  hardware exception vector table (GitHub issue #227): each entry names an
  architectural vector slot `N` and the `fn` or `extern symbol` branched to
  for it. Every slot the target architecture defines must be listed exactly
  once (a compile error otherwise names the missing slot); a program may
  declare at most one `vector_table`. AArch64 is the only target with a
  contract today -- it defines exactly 16 slots, an architecture fact (the
  ARM Architecture Reference Manual's `VBAR_ELn` requires a 2KB-aligned
  table of 128-byte-spaced entries), not an LLVM one, so another target
  gets its own contract (or none, which makes `vector_table` a compile
  error) rather than inheriting AArch64's. A target used by more than one
  slot receives its slot number in `x0` immediately before the branch, so a
  shared handler (e.g. a fail-stop path reached from many unhandled slots)
  can identify which one fired; a target used by exactly one slot does not
  -- no register is touched before that target's own entry code runs,
  which matters for a slot whose handler resumes the interrupted context
  rather than parking forever (see HISTORY.md's issue #227 items 2 and 3
  for the real register-clobber bug this asymmetry exists to prevent).
- `exception_entry name { frame: FrameStruct; dispatch: fn_name; before:
  fn_name; }` (GitHub issue #227 item 1, prototype slice -- syntax not yet
  final) generates a complete save-frame / optional `before` call /
  `dispatch` call / restore-frame / `eret` sequence for one vector's entry
  point, in place of hand-written assembly. `frame` must name a `struct
  packed` whose fields are EXACTLY AArch64's exception-frame registers,
  one of each, no more, no less: `x0`..`x30`, `sp_el0`, `elr_el1`,
  `spsr_el1`, `tpidr_el0` (all `usize`), `q0`..`q31` (`[u8; 16]` each --
  this language has no 128-bit primitive type, and storing 16 raw bytes
  needs none), `fpsr`, `fpcr` (`usize`). The generated stack allocation is
  rounded up to preserve AArch64's 16-byte SP alignment. Field declaration
  order is free -- offsets are
  computed from whatever order the struct itself declares. Each key stands
  once, in any order. The declaration defines the symbol `name`, so no function
  with a body and no other `exception_entry` or `exception_restore` may have
  that name; an `extern fn` of the name is how a program calls it. `dispatch` is
  called with the frame's own stack address (as `usize`) after the save
  (and `before`, if given) and must return a `usize`, the frame address to
  resume from (unchanged from the hand-written convention it replaces).
  `before` is optional; both `dispatch` and `before` are checked against
  their real signature (`fn(usize) -> usize` / `fn()`), not just existence.
  A `dispatch` function with a body declares `!{interrupt}` or
  `!{exception}`, or `!{nmi}` for a non-maskable interrupt, so that what it
  reaches as a handler is checked (GitHub issue #2808). An `extern fn` as
  `dispatch` cannot declare a role: it and the functions that it goes on to
  are not asked for one.
  `exception_entry` only covers the uniform save -> dispatch -> restore ->
  `eret` shape when `dispatch` is present. A terminal exception with a
  hand-written body may use `tail: extern_symbol;` in place of `dispatch`.
  This form allocates and checks the frame, then branches to the named
  assembly body with the frame still allocated and all interrupted registers
  intact. The body saves the frame and does not return to the generated
  entry. `tail` requires all three stack-guard keys and cannot be combined
  with `before`, `after_switch`, or `dispatch_stack`. Exactly one of
  `dispatch` and `tail` is required.

  The optional `after_switch: fn_name;` hook runs after `dispatch` has selected
  the frame and SP has changed to that frame, with interrupts masked and the
  frame address as its `usize` argument. It is the architectural boundary for
  state which may be released only after the interrupted stack is no longer in
  use.

  One further optional key, `dispatch_stack: extern_symbol;`, runs
  `dispatch` on a stack of its own: the generated code switches SP to that
  symbol's address after the frame save and calls `dispatch` there, then
  takes SP from `dispatch`'s return value as usual. The FRAME is
  deliberately not moved -- it is the interrupted context, and `dispatch`
  may hand back a different one, so a frame on a stack the next exception
  reuses would be a context destroyed by that exception. What moves is the
  handler's own depth, which is what otherwise makes one stack hold the
  deepest ordinary path and the deepest interrupt path at once.
  `before`, if given, also runs on the new stack; the frame's address is
  carried across it in `x19`, which is already saved in the frame.
  `dispatch_stack` requires the three stack-guard keys below, because the
  generated code uses their stack discipline to recognise a NESTED entry
  (GitHub issue #920): when the frame was saved on the dispatch stack itself
  -- its address and the stack's last byte agree from bit
  `stack_guard_shift` up -- SP stays below the frame instead of returning to
  the stack's top, where the interrupted handler's own frames are. After
  `dispatch` returns, `DAIF.I` is masked before SP moves to the frame it
  returned.

  Three further optional keys -- `stack_guard_shift: CONST_NAME;`,
  `stack_guard_stack: extern_symbol;`, `stack_guard_handler: fn_name;` --
  add a kernel-stack overflow test at the top of the generated entry,
  immediately after the frame allocation and before anything is saved.
  They describe one mechanism and must all be given or all be omitted.

  The test assumes a stack discipline the language does not enforce and
  cannot check: every stack the target may take an exception on occupies
  the UPPER half of a `2 << stack_guard_shift`-aligned region twice its
  size. Under that discipline bit `stack_guard_shift` of an address is 1
  inside a stack and 0 below it, so one `tbz` decides membership with no
  per-stack base to load and no memory access -- which is the point, since
  the question being asked is whether the stack is usable at all. The
  frame allocation happens first so that an exactly-full stack fails
  rather than an empty one.

  `stack_guard_shift` names a `const` with a bare integer literal
  initializer (the value must be a bit position in a 64-bit address), not
  a literal written in place: the number is a property of the target's
  stacks, so it belongs with them. `stack_guard_stack` names an `extern
  symbol` giving the TOP of a stack the handler runs on -- a report about
  a stack cannot be written using that stack. `stack_guard_handler` names
  an `fn(usize)`, called with the offending stack pointer, with DAIF fully
  masked and SP already switched; it must never return, because the
  interrupted context is not recoverable (the register shuffle that makes
  a memory-free SP test possible consumes the interrupted `x0`).
- `exception_restore name { frame: FrameStruct; after_switch: fn_name; }`
  (same issue, same
  prototype-syntax caveat) generates just the restore-frame/`eret` half,
  for a standalone resume entry point reached via an ordinary call with
  the frame's own address already in the platform's first-argument
  register (AArch64: `x0`) -- not via a preceding save in the same
  sequence. `frame` is validated exactly like `exception_entry`'s. The
  generated symbol still needs an ordinary `extern fn name(frame_sp:
  usize) !{noreturn};` declaration alongside it for other `.tkb` code to
  call it normally -- this declaration only supplies the generated raw-asm
  BODY, the same relationship an `extern fn` normally has with a
  hand-written assembly body. `after_switch` is optional and has the same
  masked, post-SP-switch `fn(usize)` contract as on `exception_entry`.
- On `riscv32*` targets (GitHub issue #1671) `exception_entry` takes only
  `frame`, `dispatch`, `after_switch` and the stack-guard keys (below), and
  `exception_restore` takes
  `frame` and `after_switch`; every other key is a type error naming the
  target. The frame struct must be `struct
  packed` with exactly the `usize` fields `x1`..`x31` (x0 is hardwired
  zero), `sepc`, `sstatus`, `scause`, `stval`, `kernel_tp`, in any order; the
  allocation is rounded to 16 bytes. The entry saves every field, `x2` as
  the interrupted `sp`, clears `s0`, calls `dispatch` with the frame
  address in `a0`, clears `sstatus.SIE`, which `dispatch` may have set
  (#1844), moves `sp` to the returned frame, writes `sepc` and
  `sstatus` back, reloads the registers with `x2` last, and executes
  `sret`. The trap already cleared `sstatus.SIE`, and the saved `sstatus`
  carries SIE = 0, so the save and the restore run masked. The entry also
  clears `sstatus.SUM`, which a trap leaves as it was, so `dispatch` never
  runs with user pages open; the frame keeps the interrupted value and the
  restore writes it back (#2065). Every restore begins with an `sc.w` to the
  frame, which ends a load reservation of the interrupted context: `sret`
  need not end it (#2064). With
  `after_switch`, the entry calls the hook with the new `sp`, clears SIE
  once more and restores (#1841). `exception_restore` takes
  the frame address in `a0`, clears `sstatus.SIE` before moving `sp`, calls
  its `after_switch` in the same way, and runs the same restore. Both
  follow the RISC-V `sscratch` convention: it holds the kernel stack top while the hart runs in U and 0 while it runs
  in S. The entry swaps `sp` with `sscratch` and swaps back if the result
  is 0 (a trap from S); after the save it reads and zeroes `sscratch`, so
  the `x2` field is the interrupted user `sp` (from U) or the kernel `sp`
  above the frame (from S). The saved `sstatus.SPP` tells the two apart
  there, since a program may trap with `sp` = 0 (#2063). A restore whose saved `sstatus.SPP` is 0 (a
  return to U) first writes the address just above the frame into
  `sscratch`, so a frame resumed into U must sit at the top of its kernel
  stack. Boot code sets `sscratch` to 0 before the first trap. `tp` is the
  hart's kernel value (`read_tp()`) while it runs in S (#1675): the byte
  distance of this hart's stacks from hart 0's, as `TPIDR_EL1` holds it on
  AArch64 (#2511), from which a kernel also gets its hart id;
  a return to U first stores `tp` into the frame's `kernel_tp` word, before
  the return interval, and an entry from U reloads `tp` from the new
  frame's `kernel_tp`, which is the same word because both frames sit at
  the top of the kernel stack. Boot code sets `tp` before the first trap.
  The stack guard (#2511) has the three keys and the stack discipline
  described above: the handler runs on the stack whose top is
  `stack_guard_stack + tp`. The shift must be a bit position in a 32-bit
  address. Only a trap from
  S is tested, before anything is stored: a trap from U starts at the top of
  its kernel stack. The handler runs with `sstatus.SIE` clear.
- On AMD64 kernel targets (GitHub issue #2698; "AMD64 kernel targets" below)
  `exception_entry` takes only `frame`, `dispatch`, `after_switch` and the
  three system call keys `syscall_cpu`, `user_cs` and `user_ss` (below), and
  `exception_restore` takes `frame` and `after_switch`; every other key is a
  type error. There is no stack guard: the CPU pushes its own words before
  any test of `rsp` could run, so an overflow is met by a guard page and a
  double-fault stack of the TSS. The frame struct must be `struct packed`
  with exactly the `usize` fields `rax`, `rbx`, `rcx`, `rdx`, `rsi`, `rdi`,
  `rbp`, `r8`..`r15`, `vector`, `error_code`, `rip`, `cs`, `rflags`, `rsp`
  and `ss`, in any order; the frame is 176 bytes. No vector register is in
  it, since kernel code uses none, and no FS or GS base, which are not the
  entry's to change.
  - The CPU does not say which vector it delivered, so `exception_entry
    name` defines 256 stubs: **stub `n` is at `name + 16 * n`**, and the IDT
    gate of vector `n` points at it. `name` itself is not a function to
    call. A stub pushes `n`, after a zero for every vector but 8, 10, 11,
    12, 13, 14, 17, 21, 29 and 30, for which the CPU pushes an error code.
    One declaration serves the whole IDT; a program with several
    declarations may point each gate at any of them.
  - The entry first gives `rflags` the value 2, which clears `DF`, `AC` and
    `IF` whatever the interrupted code had; then it saves every field, runs
    `swapgs` if the low two bits of the saved `cs` are not zero, clears
    `rbp`, and calls `dispatch` with the frame address in `rdi` on a stack
    aligned to 16 bytes. After `dispatch` it runs `cli` before `rsp` moves
    to the returned frame. With `after_switch`, it calls the hook with the
    new `rsp` and runs `cli` again. Vector 2 does neither: its entry resumes
    the frame it saved (below).
  - **The GS base of a trap from ring 0** (GitHub issue #2761). Ring 0 has
    the program's GS base from `syscall`, or from a trap out of ring 3, to the
    entry's `swapgs`, and from the restore's `swapgs` to its `iretq`, where
    the saved `cs` says ring 0. Interrupts are masked there, so the vectors
    that can arrive are 1 (debug), 2 (NMI), 8 (double fault) and 18 (machine
    check), and 11, 12 and 13 (`#NP`, `#SS`, `#GP`), which the `iretq` itself
    can raise. The stubs of these seven go to entries of their own: from ring
    0 they read `IA32_GS_BASE`, and if bit 63 is clear they run `swapgs` and
    keep that in `rbx` across `dispatch` and the hook. Their return runs
    `swapgs` if the `cs` returned to is ring 3's or if the entry swapped for
    ring 0, so a return to ring 0 gives back the GS base that the trap found.
    This is the rule of Linux's paranoid entry without FSGSBASE. Every other
    vector, and
    every vector from ring 3, is judged by the saved `cs` and reads no MSR.
  - **Speculative `swapgs`** (GitHub issue #2820, CVE-2019-1125). The trap
    entries take or skip `swapgs` by a branch, which a CPU may predict wrong
    and follow with `%gs` accesses through the wrong base. The entry runs
    `lfence` where the paths join, so that nothing after them starts before
    the branch is settled. It does so on every CPU. Linux patches its
    `lfence` in only where it is needed -- where SMAP does not stop a
    speculative access to a user page (no SMAP, or a CPU with Meltdown) or
    FSGSBASE is on: on the path that skips `swapgs` for every CPU with
    Spectre v1, and on the path that takes it only for CPUs that also
    speculate through `swapgs` (not AMD) and run without page table
    isolation. The restore's `swapgs` is followed by `iretq`, which
    serializes; in the return of an NMI (below) the read of its mark and a
    branch stand between the two, and neither way from that branch reaches
    memory through GS before the `iretq` or the next run's own decision. The
    system call entry's `swapgs` has no condition. Where
    `lfence` serializes only with `DE_CFG` bit 1 (AMD), the program sets it.
  - The restore pushes `ss`, `rsp`, `rflags`, `cs` and `rip` below the frame,
    reloads the registers, runs `swapgs` if the low two bits of that `cs`
    are not zero (or as the second entry above says), and executes `iretq`. **The 40 bytes below a frame are
    therefore overwritten** (and, with `after_switch`, the stack of the
    hook): a frame that is resumed, one that `dispatch` returns or that
    `exception_restore` is given, sits on a kernel stack with that room
    below it, at a 16-byte aligned address, since a hook is called with
    `rsp` at the frame.
  - `exception_restore` takes the frame address in `rdi`, runs `cli` before
    `rsp` moves, calls its `after_switch` the same way, and runs the same
    restore, judged by the frame's `cs` alone.
  - What the program must hold, and the compiler does not check: the gates
    are interrupt gates; a gate that ring 3 may use by `int` is not one of a
    vector with an error code, since `int` pushes none; no external
    interrupt is delivered on such a vector.
  - What it must also hold for the GS base: the kernel's GS base is an address
    of the kernel half (bit 63 set) wherever a handler reaches memory through
    GS or ring 3 can run, and a program's never is -- `CR4.FSGSBASE` is clear
    and `arch_prctl` refuses such a base; vectors 1, 2, 8 and 18 have stacks
    of their own in the TSS (IST), since `rsp` may still be the program's;
    the `dispatch` of one of the seven, taken from ring 0, returns a frame of
    ring 3 or one whose context wants the GS base the trap found, and does not
    resume a ring 0 context by `exception_restore` that wants the other one;
    and no `int3` is put into an entry or a restore.
  - **A second trap on an IST stack** (GitHub issues #2819 and #2830). The
    CPU starts a trap of an IST vector at the top of its stack even while a
    handler is on it, over the first one's frame: a breakpoint inside a #DB
    handler or inside an NMI handler that interrupted one, a second machine
    check once `MCG_STATUS.MCIP` is clear, and a second NMI once any `iretq`
    has run. The CPU masks NMIs from the delivery of one to the next `iretq`,
    so after an exception inside the NMI handler a second NMI can arrive at
    any instruction of the rest of that handler and of its return. The stubs
    of vectors 1, 8 and 18 therefore go to a third entry, which refuses the
    second trap, and the stub of vector 2 to a fourth, which runs it after the
    first. Both are the second entry above with 16 bytes more on the stack,
    and both mark the stack in the word 72 bytes below its top while a handler
    is on it. A trap from ring 3 does not read the mark.
  - **The third entry** (vectors 1, 8, 18): from ring 0 it refuses a marked
    stack, it sets the mark before `dispatch`, and its return clears it. The
    refusal turns every breakpoint off (`DR7` = 0x400) and raises `#UD` with
    the second trap's vector in `rdi` and its `rip` in `rsi`; the handler of
    that `#UD` must not resume it. The saved `rip` is the `ud2` itself, so a
    frame resumed unchanged raises `#UD` again without end; one whose `rip`
    was moved past the `ud2` reaches a `cli; hlt` loop. The first
    handler's frame is lost: this is a stop with a report, not nested
    handling.
  - **The entry of the NMI** (vector 2, #2830). It has no nesting and loses no
    second NMI:
    - A second NMI from ring 0 that finds the mark writes 0x49535443 into it
      and returns at once by `iretq`. It runs no code of the program and
      changes no word below the mark.
    - The first one's return reads the mark after it has loaded every
      register. With the second value in it, it takes the frame up again and
      calls `dispatch` again, with the address of the frame it saved.
    - A second NMI that arrives from the instruction that reads the mark to
      the `iretq`, both included, takes the first one's place: the frame is
      still whole, so it calls `dispatch` with it and does not return to the
      interrupted return.
    - Several NMIs that arrive before the return reads the mark are one more
      run, as the CPU itself holds only one NMI pending.
    - The frame resumed is the one saved at the first NMI: **what `dispatch`
      returns for vector 2 is not used**, and `after_switch` is not run. An
      NMI switches no context. A later run of `dispatch` sees the frame as the
      earlier one left it.
    - A second run reads `IA32_GS_BASE` again, since the return may already
      have given the interrupted one back.
  - Not handled: a second trap before the entry has marked the stack or, for
    the third entry, after its return has cleared the mark. For the NMI, a
    second one before the first has copied the CPU's words into its frame: its
    delivery overwrites them. Either needs a breakpoint or a machine check on
    exactly those instructions. No breakpoint may stand on an instruction of
    these entries or of their returns: the handler of one that stands in the
    NMI's return lets a second NMI in while the mark is gone.
  - What the program must hold for the mark, and the compiler does not check:
    vectors 1, 2, 8 and 18 each have a stack of their own; their `dispatch`
    returns or never comes back at all -- if it leaves by `exception_restore`,
    the mark stays, and the next trap from ring 0 on that stack is refused, or
    for the NMI marks the stack and returns, its handler never run -- and the
    marked word of a new stack is neither 0x49535442 nor 0x49535443, as in a
    zeroed one. The `dispatch` of vector 2 may be run again with the same
    frame. An NMI handler that can fault on memory keeps `CR2` itself, and no
    entry turns breakpoints off while a handler runs (Linux does both).
  - **A ring 3 trap on an IST vector** (GitHub issue #2898). Its frame is at
    the top of that vector's IST stack too, and a ring 3 trap neither tests
    the mark nor moves the frame. What the program must hold, and the compiler
    does not check: the `dispatch` of vector 1, 8 or 18 taken from ring 3
    returns the frame it was given and keeps no address of it, since the next
    such trap, of any task, is saved over it. So no context is switched there.
    Linux moves these frames to the task's stack.
  - **The system call entry** (#2710). With `syscall_cpu: Slot; user_cs:
    CONST; user_ss: CONST;` -- all three or none -- the declaration defines
    no stubs: `name` is the one entry of the `syscall` instruction, the
    address for `IA32_LSTAR`. `Slot` is a `struct packed` of the two `usize`
    fields `kernel_rsp` and `user_rsp`, in either order, and no other;
    `user_cs` and `user_ss` are constants that are selectors of ring 3. The
    entry runs `swapgs`, stores the program's `rsp` at `%gs:user_rsp`, loads
    `rsp` from `%gs:kernel_rsp`, and pushes the seven words of a trap: `ss`
    and `cs` are the two constants, `rip` is `rcx`, `rflags` is `r11`, `rsp`
    is the program's, `vector` is 256 and `error_code` is `rax` as the
    program left it, the number that a restarted call needs. From there the
    code is that of the trap entry: `rflags` becomes 2, the frame is saved
    (`rcx` and `r11` as `syscall` left them) and `dispatch` is called. **The
    return is that of `exception_restore`, `iretq`, never `sysretq`**, so a
    frame of either entry is resumed by the same code, and every register and
    `rflags` come back from the frame. The result of the call is what
    `dispatch` puts in `rax`. The program's stack is neither read nor written.
  - What the program must hold for it, and the compiler does not check: the
    kernel's GS base points at the slot while the CPU is in ring 3 (in
    `IA32_KERNEL_GS_BASE`); `kernel_rsp` is the 16-byte aligned top of this
    thread's kernel stack, the same that the TSS names for a trap; `IA32_FMASK`
    clears `IF` (an interrupt before `rsp` moves would run on the program's
    stack), `TF`, `DF` and `AC`; `user_cs` and `user_ss` are the selectors
    that `IA32_STAR` and the GDT name; no user page is mapped at the top of
    the lower half, so that the `rip` of a `syscall` is canonical; and no code
    in ring 0 executes `syscall`. An NMI, debug or machine-check exception
    before the `swapgs` or before `rsp` moves is met by the rules above: its
    stack is from the TSS and its GS base is read.
- `inline fn name(params) -> ret { ... }` marks a Takibi-defined function
  as an explicit inlining request. In normal optimized builds the backend
  emits LLVM's `alwaysinline` function attribute and runs the corresponding
  `always-inline` pass. Takibi does not otherwise inline ordinary `fn`
  definitions implicitly. A `-g` build inlines only a wrapper of an extern
  function, that is, an `inline fn` whose whole body is one `unsafe` call of an
  extern with plain arguments: names, literals, `sizeof`, their fields and addresses
  (GitHub issue #2137). The assembly behind it may read its return address or
  its caller's frame, which must be the same caller in both builds. Every other
  function keeps its call there, for GDB stepping and local-variable
  visibility; use a non-`-g` build when checking object-code inlining behavior.
- `noinline fn name(params) -> ret { ... }` is `inline`'s opposite: it
  emits LLVM's `noinline` function attribute, an explicit, permanent
  guarantee that this function keeps its own call site and its own stack
  frame regardless of build flags or future optimization-level changes.
  Since ordinary `fn` definitions are already never inlined implicitly
  (see above), `noinline` has no effect on generated code *today* -- its
  purpose is to make that guarantee durable and self-documenting at the
  one call site that actually depends on it (typically a GDB breakpoint
  target: a small, single-call-site function the inliner would otherwise
  be free to fold away under a future, more aggressive default, silently
  breaking `return`'s ability to pop a distinct frame there). Prefer it
  over relying on incidental non-inlining whenever a function's identity
  as a real, addressable call frame is part of its contract, not just an
  implementation detail.
- **Function overloading**: multiple `fn` definitions sharing a name are
  collected into an overload set and compiled under mangled linkage names
  (`_TK_<name>__<type-codes>`); DWARF still records the original,
  unmangled source name for debuggers. Overload resolution uses **exact
  parameter types only**, except for the length of a slice (below) -- no
  implicit conversion or ranking, so an
  unconstrained integer literal argument to an overloaded call is a
  compile error (annotate it, or use `as T`). The type arguments of a
  generic variant are part of its type. A slice whose known minimum length
  is greater than a parameter asks for fits that parameter, whether its
  declared type, a test, a literal or a subslice gives the length; it is
  used if no overload has exactly the slice's type and only one fits.
  Two overloads that differ only in the range of an integer parameter, plain
  in one and refined in the other, or only in the minimum length of a slice
  parameter are a compile error at the later definition: a test of the
  argument would choose the function (GitHub issue #2301). A refined integer
  argument selects by its base type, so no call selects an overload by a
  refined integer parameter. Taking a bare function pointer to an overloaded
  name is rejected today (no expected-type-based selector yet).
- `uart_print`/`uart_println` (in `linux_user/common/print.tkb`) are the
  standard example of this: overloaded for `bool` and every
  signed/unsigned integer width including `isize`/`usize`. Narrow types
  share 32-bit conversion cores and wide types share 64-bit cores;
  signed minimum values are converted through unsigned subtraction to
  avoid overflow. The old non-overloaded helper names (`uart_print_int`,
  `uart_print_uint`, and their `println` variants) have been removed --
  use the overloaded entry points instead.

### Declarations Without a Body

A `fn` that ends in `;` instead of a body states an interface once, apart
from its implementations (GitHub issue #2209). The kernel's neutral code
declares the architecture operations that it calls, and the file of each
architecture implements them:

```takibi
fn mmu_pte_clear(leaf: usize, index: {0..<512 as usize})
        !{changes_witness_CowMappingLoan};

// Refused: it does not state the effect.
fn mmu_pte_clear(l3: usize, i: {0..<512 as usize}) { ... }
```

Every function of that name in the program, each overload and an `extern fn`
included, must state the same interface: the parameter types with their modes
(`borrow`, `sink`, `borrow uninit`, ...) and static indices, the result type,
the written effects in any order, `unsafe` before `fn`, and the `where`,
`borrows`, `requires` and `ensures` clauses. An `extern fn` may implement
either kind, since a call of it by its own name needs `unsafe` anyway. Any difference is an error, in either direction. An added
effect asks more of a caller and a dropped one tells it less, so a stronger
implementation means that the declaration must change.

Parameter names and static names may differ, a refined bound counts by its
value and not by the constant that spells it, and `inline`, `noinline`,
`private` and `#[test_only]` are not compared. The comparison is of what is
written: an effect that the compiler infers, such as `may_block`, is still
checked at each call against the implementation, and a clause must have the
same form, not only the same meaning.

A declaration takes no `private`, `inline` or attribute, gives every
parameter a type and is not generic. It is an error to declare a name twice,
or to declare one that nothing in the program implements. It makes no
function: calls resolve to the implementations, and it generates no code.
Which functions must be declared is not checked, nor is it that a body does
what its signature states.

## Refined Integer Types

`{lo..<hi as base}` is a value of type `base` statically known to lie in
`[lo, hi)`. `base` may be any of the nine primitive integer types (`i8`
`i16` `i32` `i64` `u8` `u16` `u32` `u64` `usize`), `isize`, or `u16be`/
`u32be` (see "Endian-Aware Integer Types" below). The bare `{lo..<hi}` form
(no explicit base) is rejected -- always spell out the base.

- **`lo` and `hi` must be integer literals or earlier `const` names** --
  ordinary global `let` names are deliberately not accepted here, even
  when their initializer is a literal. For example:
  ```
  const MAX_CONNS: usize = 4;
  fn f(idx: {0..<MAX_CONNS as usize}) { ... }
  ```
- Bounds are validated against the chosen base's own representable range
  at parse time (e.g. `{0..<300 as u8}` is a compile error; `i64`/`u64`
  impose no upper-bound check). A bound is stored as a native signed integer
  of the compiler, so it has to be in `-2^62..<2^62` for every base: a range
  such as `{0xF000000000000000..<0xF000000000000002 as u64}` cannot be
  written (GitHub issue #2439). Negative bounds are available through
  arithmetic such as `0 - 1`.
- A range is a claim about the value the machine has. A cast is evaluated
  at its operand's type and then at its target, at every step of a nested
  one. A range over a counter whose type is still open must fit the type
  that later code gives it. A cast to a refined `u16be` or `u32be` tests the
  number, not its bytes.
- An array has at most 4294967295 elements, and static arithmetic whose
  result does not fit the compiler's integers is an error.
- **Range propagation** through ordinary arithmetic preserves the
  operand's own base (not always `i32`): `{a..<b} + {c..<d} ->
  {a+c..<b+d-1}`; `{a..<b} + k -> {a+k..<b+k}` (`k` may be checked
  `+`/`-`/`*`/`/` arithmetic over literals and `const` names, symmetric);
  `{a..<b} - {c..<d} -> {a-d+1..<b-c}`; `{a..<b} - k -> {a-k..<b-k}`;
  `k - {c..<d} -> {k-d+1..<k-c+1}`; `{a..<b} * k -> {a*k..<(b-1)*k+1}`
  for a positive compile-time `k` of the same checked-arithmetic form;
  the same base check applies to every rule here and to a range carried
  through a cast: a propagated range that reaches past the base's
  representable values drops the range rather than describe a value the
  machine operation has wrapped or the cast has truncated. On an unsigned
  base that includes any negative lower bound, so an unsigned Sub that can
  go below zero keeps no range, and `max(a - b, 0)` on `usize` proves
  nothing (the subtraction wraps and the unsigned `max` returns the
  wrapped value; GitHub issue #935). Prove `a >= b` from the operands'
  own ranges, or compute in a signed type;
  `{a..<b} * {c..<d} -> {a*c..<(b-1)*(d-1)+1}` for two refined factors of
  the same base when both are non-negative (`a >= 0`, `c >= 0`) and the
  maximum `(b-1)*(d-1)` lies inside the base's representable range
  (`usize`/`isize` at the target's pointer width), so neither the
  machine multiplication nor the compiler's own bound arithmetic can
  wrap; a factor with a negative bound, an unrefined factor, or a product
  that may exceed the base keeps the plain base type with no range;
  `x & k -> {0..<k+1}` for a non-negative literal mask `k`, regardless of
  `x`'s own sign or range; `n % m -> {0..<m}` for a positive literal `m`,
  **only** when `n`'s own lower bound is already known non-negative
  (otherwise stays unrefined -- LLVM's `srem` can return a negative
  remainder for a negative dividend, so this guard is a soundness
  requirement, not just precision). Division and remainder reject a
  literal or `const` zero divisor at compile time. An unknown runtime
  divisor gets a zero trap guard. Signed division also guards the one
  overflowing operand pair, the signed minimum divided by `-1`.
  Signed remainder defines that pair's result as zero and lowers it without
  invoking LLVM's undefined `srem` case. The trap-site rejection therefore requires
  both a nonzero-divisor proof and, for signed division, proof that either
  the dividend excludes its minimum or the divisor excludes `-1`. A refined
  interval wholly above or below zero, a nonzero representable constant,
  positive `sizeof(T)`/`alignof(T)`, and facts
  established for an immutable local, or for a parameter the function never
  writes or takes the address of, by conditions such as
  `if (d != 0)` or an early-return zero guard provide the nonzero proof. Comparisons and
  early-return guards against bounded distinguished values also retain
  exclusions such as `d != -1`; for example, `d > 0` proves both obligations.
  Mutable locals and
  globals require an immutable snapshot because aliasing can invalidate a
  fact without a direct assignment to its source name.
- **`min(a, b)` / `max(a, b)`** (see "Expressions" above) provide
  compile-time-provable clamping against a literal, independent of the
  other operand's own range.
- **If-condition narrowing**: `if (v >= lo && v < hi)` (and the
  commutative/equality forms `lo <= v`, `v == k`) narrows `v`'s proven
  range to `{lo..<hi}` inside the branch (intersected with any
  already-proven range `v` carried in from outside). This applies to
  bare unrefined values too -- it's how an "unknown range" `i32` from
  MMIO/external input becomes usable as an array index or a `{lo..<hi}`
  -typed function argument. A bound may be an addition/subtraction
  expression over integer literals and previously declared `const` names,
  so the source can retain its natural form, e.g.
  `if (offset < IMAGE_LEN - BLOCK_SIZE + 1)`, without replacing the
  derived limit by a magic-number literal. Narrowing is invalidated
  ("killed") for the rest of the branch if the branch assigns to the
  narrowed variable -- the kill check is flow-insensitive within the
  branch (a write anywhere kills the whole branch body, not just after
  the write). A second binding of the same name in the branch (a `let`, a
  `for`/`for-in` counter, a `match` payload) is another variable: it has
  no part of the narrowed range, and the narrowed variable keeps its
  range, because nothing writes it.
- **No condition narrows a value that something else can write** (GitHub
  issue #1714). Two kinds of name get no fact from an `if`, an early-return
  guard, a `while` or the left operand of `&&`/`||`: a local or parameter
  whose address (`&v`) the function takes anywhere, before or after the
  condition or inside it, and a mutable global, which any call can write.
  This holds for ranges, nonzero divisors and slice minimum lengths. Copy
  the value to an immutable `let` first; facts about the copy stay true:

  ```takibi
  let p: *usize = &v;
  if (v < 8) { *p = 100; buf[v]; }              // error: v is not proven
  let at: usize = v;
  if (at < 8) { *p = 100; buf[at]; }            // at is in 0..<8
  ```
- An explicitly typed `for i: T in lo..<hi` likewise folds `+`, `-`, and
  `*` over literals and `const` names into the counter's refined range.
  This lets a loop use the same symbolic product as its backing array size
  without duplicating that product as a numeric literal.
- A **hi-only condition** (`if (v < hi)`, no explicit lower bound) also
  narrows when a sound lower bound is available without the condition:
  `v` of an unsigned base (`u8`/`u16`/`u32`/`u64`/`usize`) implicitly
  gets `lo = 0` (GitHub issue #99 -- an unsigned value is trivially
  non-negative, so a redundant explicit `v >= 0` conjunct is no longer
  required), and a `v` that already carries a proven range from outside
  the branch keeps its own existing lower bound as the intersection
  floor. A signed base (`i8`/`i16`/`i32`/`i64`/`isize`) with no incoming
  range and no explicit lower bound in the condition is NOT narrowed by
  a hi-only condition -- it could still be negative, so both sides must
  be written out by hand (`linux_user/refined/refined.tkb` and
  `linux_user/narrow/narrow.tkb` demonstrate this signed case
  deliberately, including a negative input that the two-sided check
  correctly rejects).
- **Early-return-guard narrowing**: `if (cond) { return ...; }` (or any
  branch that always returns, unconditionally, with no `else`) narrows
  the FALLTHROUGH code after the whole `if` -- not the branch body
  itself -- via `cond`'s own logical negation (De Morgan for `&&`/`||`,
  flipped comparisons for `<`/`>=`/`==`/`!=`). `v != k`, whether written
  directly or produced by negating `==`, narrows only when `k` is an end
  of the range `v` already has (an unsigned `v`'s floor is 0): it then
  moves that end by one (GitHub issue #1936), so the fallthrough of
  `if (v == 0 || v > 64) { return; }` gives an unsigned `v` the range
  `{1..<65}` and `1 << (v - 1)` is proved. Excluding an interior point is
  not representable as a single `{lo..<hi}` and narrows nothing, e.g.
  `if (v == 3) { return; }`. A guard written with `!=` narrows the
  fallthrough to the single point `{k..<k+1}` (its negation is `==`).
  `kernel/mm/asid.tkb`'s `asid_transferred_release` predates #1936 and
  writes its guard's `asid == 0` disjunct as the then-narrowable
  `asid < 1` (GitHub issue #296, 2026-08-15).
  Applies to any binding --
  immutable, mutable, or an ordinary function parameter -- EXCEPT one
  that some statement anywhere else in the same enclosing statement list
  (not just the branch itself) later writes to; that exclusion is what
  keeps this sound for a variable reassigned after the guard (`if
  (initialized != 0) { return Failed; } initialized = 1;` correctly
  keeps `initialized` unnarrowed, since it's reassigned right after).
  GitHub issue #295 introduced this narrowing for immutable bindings
  only; issue #296 (2026-08-15) extended it to mutable bindings and
  parameters via that same-enclosing-list write check (see HISTORY.md
  for both).
- **Same-base subslice rule**: `s[v + j ..< v + k]` for the *same*
  variable `v` and constant (or non-negative-lower-bounded) offsets `j`,
  `k` has a provable length `k - j` and a provable `lo <= hi`,
  regardless of `v`'s own range -- ordinary independent-interval
  reasoning cannot see this correlation, since it treats the two
  occurrences of `v` as unrelated.
- **Casting into a refined type** (`expr as {lo..<hi as base}`): if the
  source's own proven range already implies the target range (same or
  narrower bounds, any source base), this is a **free coercion** -- no
  runtime check, even across a base change (e.g. bridging a proven
  `{0..<8 as u8}` into `{0..<8 as usize}` for indexing). Otherwise a
  runtime range check is inserted (recorded as a trap site).
  This cast is the deliberate bridge from unproven/differently-based
  integers into a refined type -- see "Array/Slice Indexing" below for
  why it's routinely needed at index sites.
- **Bare-cast range inference** (`expr as base`, no explicit `{lo..<hi}`):
  behaves exactly like the explicit form above when the source's own
  proven range already fits `base`'s representable range -- the compiler
  infers `{lo..<hi as base}` on its own instead of requiring it to be
  restated by hand. This is local only (never crosses a function
  boundary): a parameter, return type, or global `let` declaration always
  needs an explicit `{lo..<hi as base}` annotation to be refined. A
  source range that does NOT fit `base` falls back to a plain unrefined
  `base`, exactly as an unproven source always has -- this inference
  never adds a runtime check and never removes one that was actually
  needed.
- **Proofs survive a weaker annotation, only for immutable bindings**:
  `let x: i32 = v;` where `v: {2..<5 as i32}` keeps `x`'s proven
  `{2..<5}` range (the annotation matches `v`'s own base exactly, and `x`
  can never change) -- so a later `arr[x]` can still elide its bounds
  check. `let mut x: i32 = v;` discards the proof and uses the bare
  declared type, since reassignment can genuinely bring an unproven
  value later.
- **`while (cond) { ... }` narrows from its own condition the same way
  `if` does (GitHub issues #313, #770), up to the first top-level body
  statement that may write or alias the narrowed variable.**
  `while (i < 4) { total = total + buf[i]; i = i + 1; }` proves `buf[i]`:
  the write comes after the use, and the back edge re-tests the
  condition. The fact is dropped for the WHOLE top-level statement that
  writes the name, including uses inside it before the write, and stays
  dropped for the rest of that iteration's body: `while (i < 4) { if (c)
  { i = i + 2; } buf[i]; }` keeps the check. To index inside a statement
  that later writes the name (an `if`/`else` whose one arm advances a
  list cursor), copy it into an immutable `let at: usize = i;` first;
  `kernel/lib/freelist.tkb`'s chain walk does this. The fact never
  reaches the code after the loop, and a `||` condition proves no bound.
  The runtime order facts of "Indexing" (`i < s.len` for a slice whose
  length is not a compile-time constant, GitHub issue #797) are carried
  under the same rule; a statement that rebinds the slice itself (`s =
  other;`) or takes the address of either name also drops them.

## Endian-Aware Integer Types

`u16be`/`u32be` (GitHub issue #186) are 16-/32-bit values stored in
big-endian (wire) byte order -- for a protocol header field where a raw
native load on a little-endian target would silently byte-swap the value
with no compiler-visible signal.

`struct packed be Name { field: u16; ... }` is pure parser sugar: every
eligible multi-byte integer field (`u16`/`u32`, bare or refined-over-them)
is auto-promoted to its `*be` type at parse time, so a whole header can be
declared endian-aware at once instead of field by field. `u8` and any
other field kind are left exactly as written (see
`promote_be_field_type` in `lib/parser.mly`). The type checker never sees
a difference between a `packed be` struct and the identical struct with
every field spelled `u16be`/`u32be` by hand.

- **Does not unify with its host-order counterpart.** Reading a `u16be`/
  `u32be` field, casting it, or combining it with another value is checked
  distinctly from ordinary host-order integers -- crossing between wire and
  host order always needs an explicit `as` cast, the same discipline
  `{lo..<hi as base}` already requires to cross representations. A field's
  own declared type may itself be refined, `{lo..<hi as u16be}`/
  `{lo..<hi as u32be}`, with the same field-read/write semantics as any
  other refined struct field (see "Structs" above).
- **The only legal cast is `u16be <-> u16` or `u32be <-> u32`** (in either
  direction, and for either side already refined; `u16be` and `u32be` never
  cast to/from each other or any other integer type): `x as u16`/
  `x as u16be` perform a real byte-swap (`llvm.bswap.i16`/`.i32` for the
  32-bit pair) at the point of the cast. A refined source's range survives
  the cast unchanged (`{20..<1501 as u16be} as u16` -> `{20..<1501 as
  u16}`, no runtime check), the same range-preservation bare casts already
  get for ordinary bases.
- **Operator matrix**: `==`, `!=`, `&`, `|`, `^`, and unary `~` are allowed
  directly on `u16be`/`u32be` operands (result stays the same wire-order
  type); every other operator (`+ - * / %`, `<< >>`, and `< > <= >=`) is a
  compile error requiring an `as u16`/`as u32` conversion first. Comparing
  or masking two byte-swapped bit patterns as raw integers does not
  preserve numeric ordering on a little-endian target, so ordering
  comparisons in particular are never allowed on wire-order values
  directly. `==`/`!=`/bitwise ops ARE sound directly on the raw bytes
  because byte-swapping is a fixed bit-position permutation: `swap(a) OP
  swap(b) == swap(a OP b)` for any bitwise (position-independent) `OP`, so
  a conventionally-written literal operand (e.g. `0x0806` for an
  Ethertype, which already matches its own big-endian wire encoding
  byte-for-byte), on either side and also composed of several
  (`0x4000 | 5`, `~0x2000`, GitHub issue #2351), is swapped at compile time to match the field's raw
  stored representation, and the comparison/mask result is correct once
  cast back `as u16`/`as u32` -- even for a mask that crosses a byte
  boundary (e.g. extracting IPv4's 13-bit fragment-offset subfield out of
  its combined 16-bit flags+offset field). The `x & k -> {0..<k+1}`
  range-proving optimization ordinary integers get (see "Refined
  Integer Types" above) is deliberately NOT applied to `u16be`/`u32be`: it
  would prove a bound on the raw bit pattern, which does not translate to a
  bound on the logical (post-swap) value language users actually reason
  about, since byte-swapping is not monotonic.
- See `linux_user/wire_endian/wire_endian.tkb` for a complete worked
  example (a packed struct with a plain and a refined `u16be` field plus a
  `u32be` field, overlaid on a raw wire buffer via a pointer cast,
  exercising the cast, equality, and bitwise-masking behavior above end to
  end for both widths).

## For Loops

`for i in lo..<hi { ... }` / `for i: T in lo..<hi { ... }` (`T` any of
the nine primitive integer bases, same set `{lo..<hi as base}` accepts).

- The counter's base follows the bounds' own type when they already
  agree (e.g. `for i in 0..<s.len` gives `i: usize`, matching `s.len`'s
  type) -- there is no hardcoded `i32` default.
- When *both* bounds are recognized compile-time constants (a literal,
  or a name resolving to an earlier `const`), the
  counter additionally carries the proven range `{lo..<hi}`.
- GitHub issue #312: when `hi` is not a compile-time constant but its own
  type is already a proven `{lo'..<hi' as base}` (e.g. a runtime
  parameter `limit: {0..<N as usize}`), the counter still carries the
  proven upper bound `hi'`, with the lower bound taken from `lo`'s own
  constant value when available, or `lo`'s own proven lower bound
  otherwise. `for i: usize in 0..<limit { arr[i] }` needs no `unsafe`
  wrapping as a result. Falls back to the unrefined base (no bullet
  above applies) only when neither side contributes a usable bound.
- `for i: T in ...` pins the counter's base explicitly. Required
  whenever nothing else in the loop determines a concrete type for `i`
  (e.g. the body only does `arr[i]`, which alone does not pin a type) --
  the compiler reports a clear "cannot determine a concrete type for
  for-loop counter" error asking for the annotation, rather than
  defaulting to `i32`. When both bounds are also compile-time constants,
  they are validated to fit the annotated base's representable range.
- The counter does not escape the loop body.

## Array/Slice Indexing Is usize-only; Pointer Indexing Is isize-only

`Index`, `AssignIndex`, and both bounds of an array/slice `SliceOf`
require the index/bound expression's type to be `usize` (or a
`{lo..<hi as usize}` refined value) -- not merely "some integer type". An
unresolved bare literal or for-loop counter used this way is pinned to
`usize` automatically. A refined value of a different base must cross
the boundary via `as usize`; a bare `ihl as usize` infers the tightest
`{lo..<hi as usize}` on its own from `ihl`'s already-proven range (see
"Bare-cast range inference" above), so it keeps the proof without
needing the range restated as `ihl as {0..<21 as usize}`.

Raw-pointer indexing (`p[i]`, `p[i] = v`, and `unsafe { p[lo..<hi] }`)
is intentionally separate and requires `isize` instead, matching signed
pointer-displacement semantics (mirrors Rust's own
`usize`-for-container-indexing / `isize`-for-pointer-offset split). It
carries no array-length guarantee and gets no runtime bounds check at
all, regardless of type.

## unsafe { ... }

`unsafe { expr }` gates constructs that assert something the compiler
cannot itself prove, and produces **no trap** -- it is a checkless
assertion the compiler is told to trust, distinct from a runtime check
(a check the compiler still doubts, which *does* generate a trap).
Currently gates these categories:

- Slice construction from a raw pointer, `unsafe { p[lo..<hi] }` -- the
  length assertion at a driver boundary.
- A slice/array-base subslice OR single-element index (load or store)
  whose bounds fail the interval/same-base proof (`unsafe { s[a..<b] }`
  or `unsafe { s[i] }`/`unsafe { s[i] = v }`, `s` a slice or a fixed
  array) -- skips the runtime check entirely, for the rare case that is
  correlated in a way plain interval reasoning cannot see (see
  HISTORY.md's P4c section for the two confirmed real-world subslice
  cases and why a more general relational domain wasn't built for them;
  the single-element-index form was added later, GitHub issue #249
  follow-up, as a narrow symmetric extension of the same escape hatch --
  `load_from_array`/`load_from_slice`/`store_to_array`/`store_to_slice`
  in `lib/llvm_gen.ml` each check `unsafe_depth` the same way
  `sub_of_slice` already did).
- Casting a calculated (not literal-derived) integer to a non-`io` raw
  pointer -- ordinary, affine, or linear -- requires `unsafe` (GitHub issue
  #218). A literal-derived address or a real object's address (`&x`) remains
  ordinary for a plain (non-kinded) pointer; aligned-pointer casts still
  additionally need their separate alignment proof. This makes every
  calculated-address minting boundary explicit while preserving ordinary
  literal-address constructors.
- **A null raw pointer cannot be written or tested in safe code (GitHub
  issue #659).** A literal zero cast to any raw pointer -- `0 as *T`,
  `0 as usize as *T`, a `const` whose value is zero, and `*io T` and aligned
  pointers alike, even inside `unsafe` -- is a compile error, and so is
  comparing a raw pointer with the literal 0 (`p == 0`, `0 != p`). The
  literal-address exemption above exists for MMIO base addresses, and none of
  those is zero; with no way to write a null there is nothing to test for.
  "Absent" is a closed variant whose case carries `&T`
  (`variant Found { Some(&Node); None; }`), or a sentinel object returned by
  reference, which is how the kernel already spells it. A null that arrives
  from a runtime integer cast is not a typing question: that cast needs
  `unsafe` above, and is a mint-site obligation.
- Making a reference or a slice of a place reached through a raw pointer
  (GitHub issue #2137): `&p.f`, `&p.items[i]` or `&(*p).f` where `&T` or
  `&mut T` is expected, `p.items as []T`, `p.items[a..<b]`, and the byte views
  `p as []const u8` and `&p.f as []const u8`, for `p: *T`. The result claims
  live storage that is lent by the rules, as `raw as &T` does. It needs no
  `unsafe` when the result is again a raw pointer, nor when the place is
  reached through a reference, a slice or a variable. In `unsafe { &p.f }` the
  expected type still decides which reference is made.
- A write through a raw pointer `*T` or `*align(N) T` (GitHub issue #2158):
  `*p = v`, `p.f = v`, `p[i] = v`, a part at any depth such as
  `p.rows[i].f = v`, the compound forms, `zero_fill(p)`, `field_put`,
  `place_take` and `place_put` on a field behind `p`, `publish_begin(p)`, the
  target of `publish_copy`, and a store or a commit through a publish token
  that is a raw pointer. The pointer does not show that the program may change
  the storage: it can come from a `&T` by a cast in `unsafe`, from a string
  literal, or from a number. No mark is needed for a place
  reached through a `&mut T`, a slice or a variable, for `zero_fill(&v)` of
  such a place, nor for `guarded_ref(g, p.f) = v`, where the guard is the
  evidence. An `AtomicWord` keeps its operations without a mark: it is the
  type for a word that changes while shared. Like any `unsafe`, the
  mark also covers an index inside it whose bounds are not proved, so keep
  such an index out of it.
- A read through a raw pointer `*T` or `*align(N) T` (GitHub issue #2137):
  `*p`, `p.f`, `p[i]`, a part at any depth such as `p.rows[i].f`, the length of
  a slice behind `p`, a `match` on such a place, and the source of
  `publish_copy`, in every position. The pointer does not show that it leads to
  live, initialized storage. The rule holds in inline functions, in each
  instance of a generic function and for a pointer with an identity
  (`*T @ i`). An address reads nothing and needs no mark: `&p.f` or an array
  field as a raw pointer. Neither does `guarded_ref(g, p.f)` or an
  operation of an `AtomicWord` behind `p`. The mark covers the place it names, so
  `(unsafe { *p }).f` is one read inside it. As for a write, an unproved index
  inside the mark loses its check. Take a `&T`, a value or a slice instead
  where the caller can give one:
  ```takibi
  fn count_of(p: &Pool) -> usize { return p.count; }        // no mark
  fn first_word(address: usize) -> u32 {
      // The caller maps the page at `address`.
      return unsafe { *(address as *u32) };
  }
  ```
- A read or a write of a register through a raw pointer, `*io T`, an `io` field
  or an `io struct` behind a `*T` (GitHub issue #2137). The pointer does not
  show that its number is the address of that register, and an access can
  change the device. A register behind an `IoHandle` needs no mark, and an
  `io` variable needs none when it is named and not reached by a pointer.
- Making an authority from nothing (GitHub issue #2137); see "Making an
  authority" below.
- A cast of a shared reference to a raw pointer, `r as *T` for `r: &T` (GitHub
  issue #2158): the pointer may be written through and the storage may not.
  Without the cast the step is an error in `unsafe` too. `&mut T` becomes a
  `*T` without a mark, and `&place` where a `*T` is expected follows the rules
  for the place.
- A literal written where a pointer is expected, without a cast, follows the
  rules of the literal with that cast: null, alignment, handles, private
  types and pointees that claim more than their bytes.
- A cast may not lay a type with a private handle inside, in a field or an
  element, over other bytes outside the file that declares the handle.
  `unsafe` does not allow it.
- Casting **any** value -- literal-derived or not -- to an affine/linear
  opaque handle pointer requires `unsafe`, with the one exception of a real
  object's address (`&x`) (GitHub issue #325, narrowing #218's own
  literal exemption above specifically for kinded targets). A literal
  sentinel (`0 as usize as *Token`) is exactly as unprovable to the
  compiler as a runtime-computed one -- "nothing legitimate ever needs to
  fabricate a handle from an arbitrary integer; every real handle already
  comes from that type's own constructor" -- so it gets the same
  no-literal-exemption treatment `*io` construction already has (see
  below), while ordinary (non-kinded) pointers keep the more permissive
  #218 rule just above.
- Casting an integer to `*align(N) T` without a proof that the value is a
  multiple of `N` requires `unsafe`, even when it is not a calculated-address
  cast. A suitably aligned literal remains safe.
- Constructing a `*io T` pointer from anything other than an
  already-`*io`-typed value (GitHub issue #316): both an explicit
  `x as *io T` cast and the direct-literal sugar (`let dr: *io u8 =
  0x09000000;`, "MMIO / Volatile" below) require `unsafe`. Unlike the
  affine/linear case just above, there is **no literal exemption** here
  -- a hardcoded MMIO address is exactly as unprovable to the compiler as
  a runtime-discovered one (a PCI BAR scan, a future dtb/ACPI table
  walk); the difference is human reviewability at the call site, which is
  what marking it `unsafe` is *for*, not a reason to exempt it from
  marking. Ordinary pointer arithmetic on an ALREADY `*io`-typed value
  (`io_ptr + 4`) stays unsafe-free, matching this language's general
  stance that `unsafe` does not extend to plain pointer arithmetic --
  only the moment a `*io` pointer is first minted from a non-`*io` source
  is gated. This is a narrower, deliberately separate decision from the
  #218 calculated-pointer rule: `*io` requires an explicit boundary even for a
  literal address.
- Casting a slice (`[]T` or `[T; N..]`) to `*U` where `U` is neither `u8`
  nor the slice's own element type `T` (GitHub issue #218 follow-up,
  slice/struct-overlay variant) -- see "Slices" below. `*u8` and
  same-element-type targets stay unconditionally free (pointer
  extraction, not a reinterpretation); any other target needs the
  slice's proven minimum length to cover `sizeof(U)`, computed via the
  same target-independent rules `sizeof(...)` itself uses, or `unsafe`.
- A raw cast that reinterprets memory as a pointee `U` whose type claims
  more than its bytes (GitHub issue #772): `*T as *U`, `bytes as *U`, or a
  literal address `as *U`, where `U` is, or contains through struct fields
  and arrays, a refined, singleton or `multiple(N)` integer, a `bool`, an
  exhaustive enum, a variant, a reference, a slice, a function pointer, a
  `SrcLoc`, an affine or linear value or handle, or a struct with private
  fields outside their file (GitHub issue #2987). Arbitrary bytes would
  make that claim false
  when read. Plain integers, wire-order integers, raw pointers, and
  non-exhaustive enums (`_;`) name every byte pattern and stay free;
  casting to the source's own pointee (with or without `io`) makes no new
  claim.
- The reverse direction (GitHub issue #794): a writable view of a source
  pointee that claims more than its bytes -- `*T as *U` or `slice as *U`
  for a different `U` (aligned pointers included), or `p as []u8` -- since
  raw byte writes through it could break the claim. Reading cannot break a
  value claim, but the independent no_copy/guarded_by storage boundary still
  rejects whole-container byte views in both access modes (see Slices).
- Reinterpreting a pointer or slice to a different raw pointee when the
  source contains no_copy or guarded_by storage, or a publish record. This erases the type-level
  protection used by the bulk-access gate and requires an explicit trust
  boundary, even when the source's value bits have no restricted pattern.
- The same cast in the other direction (GitHub issue #2391): a pointer,
  reference or slice cast to a raw pointer to a different type that contains
  such storage. Whoever else uses the bytes does not follow the record's
  rules. A literal address keeps the rule for literal addresses.

An integer, a `bool` or a pointer cannot be cast to a function pointer, a
variant, an array or a struct at all, inside `unsafe` either (GitHub issue
#2038). A function pointer comes from a function's name.

Pointer arithmetic alone needs no mark and will not.

`unsafe` is also not extended to an exhaustive enum's runtime variant check
(the latter is deliberately left checked: skipping it risks LLVM
`unreachable`-based undefined behavior, not merely a redundant check).

### Making an authority

A literal of a linear or affine type, `{ ... }` or `view V[..]`, makes a value
from nothing. When the type is an **authority**, a value whose holder may access
memory, the literal needs `unsafe` (GitHub issue #2137). Otherwise two guards of
one lock could be written down, and both holders would write its data.

No word on the declaration says that a type is an authority. The compiler
derives it from the program. A linear or affine type is one when

1. it is the guard of a lock: a function that declares `lock_guard_*` returns
   it, its declaration says `guards(S.lock)`, or `guarded_ref` takes one;
2. it opens storage by its declaration: the `cpu_authority`, `MachineStopped`,
   and the token of an `owned_by(T.f, S)` field; or it is `PreemptCountZero`,
   on which plain per-CPU fields rest;
3. a transition of a protocol takes it as evidence;
4. a function lends memory on it: the pointer, reference or slice that the
   function returns is tied to a parameter of the type;
5. an `unsafe { }` uses a field of it, as the address in a range that a copy
   trusts.

Any other linear or affine type says only that something has to be done, and
its literal stays free. So does the literal of a type that is an authority by
rule 4 only, when a field of it takes the authority that it hands on and no
function that lends on it has an `unsafe` of its own. A guard is no such case:
storing one authority does not make a guard of another lock true.

```takibi
fn my_lock_take(m: &TaskMutex @ id) -> MyGuard[id]
        !{acquires_lock_30_my, lock_guard_30_my} {
    task_mutex_acquire(m);
    // The lock was taken just above.
    let mut guard: MyGuard[id] = unsafe { { 1 } };
    return guard;
}
```

The mark stands around the literal alone, in a `let mut` with a type, in a
`return` or in the payload of a variant. A mark around a literal of a linear or affine
type is never reported as unnecessary, because the type may be an authority in
another program that uses the file.

`--facts DIR` writes `DIR/mints.tsv`: each authority with its reason, then each
literal of a linear or affine type, which is `unsafe`, `free` (no authority) or
`compiler` (in code that the compiler wrote, which no program text can enter).
After the literals stand the places of the program's text where a value of such
a type comes from outside the language, so no literal shows: `extern` (the
result of an extern function), `builtin` (`region_bytes_assume`,
`region_of_unlocked` or an `unproven` view of a pool, each of which takes the
caller's word), `cast` (a cast to a pointer to an opaque type) and `entry` (a
parameter of a function that assembly enters).

Two things are not derived. A value that merely stands beside an `unsafe` as a
witness, with no field of it used, gives no reason; and neither does an address
that reaches an `unsafe` through a function that takes the bare number.

### unsafe fn

`unsafe fn` declares a function whose safety depends on something that its
types do not say (GitHub issue #2137). A comment on the function states the
condition, and each caller shows it:

```takibi
// The caller shows that a page is mapped at `address`.
unsafe fn first_word(address: usize) -> u32 {
    return unsafe { *(address as *u32) };
}
fn boot_word() -> u32 {
    // The boot page is mapped for as long as the kernel runs.
    return unsafe { first_word(BOOT_PAGE) };
}
```

- `unsafe` stands directly before `fn`, after `private`, `inline` or
  `noinline`: `private inline unsafe fn f() { ... }`. A generic function and a
  declaration without a body take it too.
- A call outside `unsafe { }` is an error, in every form: a direct call, a call
  that resolves to an `unsafe fn` among overloads, a call in a generic
  function, a recursive one, and one in the body of another `unsafe fn`.
- The word asks something of the caller and allows nothing in the body. An
  operation there that needs `unsafe { }` still needs it.
- In a function type `unsafe` is part of the type. An `unsafe fn` cannot stand
  where a `fn(...)` is expected, since a call through that type would show
  nothing; pass a function that shows the condition instead. An ordinary
  function may stand where an `unsafe fn(...)` is expected, as in Rust. Behind
  a writable pointer or slice the two are different types in both directions.
  A call through a value of type `unsafe fn(...)` needs `unsafe { }`: the
  value's name says which condition holds.
- `--external-entry` and an entry of a `vector_table` may name an `unsafe fn`.
  The assembly that enters it upholds the condition.

A compiler built-in whose safety depends on something that its types do not
say counts as an
`unsafe fn`: [WORDS.md](WORDS.md) says for each built-in what its caller must
show. These are the writes of translation and trap registers (`msr_sctlr_el1`,
`msr_mair_el1`, `msr_tcr_el1`, `msr_ttbr0_el1`, `csrw_satp`, `csrw_stvec`,
`csrw_sscratch`, `csrw_sepc`, `csrw_sstatus`), the calls into other software
(`smc4`, `hvc4`, `svc5`, `syscall5`), cache work on a range (`dma_prepare_tx`,
`dma_prepare_rx`, `dma_finish_rx`), `dma_span_address`, `assume_init`, the
`atomic_*` operations on an address, `io_readv` and `io_writev`. So do the
region operations `region_bytes_assume`, `region_of_unlocked` and those whose
name says `unproven`. A built-in is not a function value.

### unsafe { stmt* } -- block form

GitHub issue #315: `unsafe { ... }` also accepts a statement list, not
only a single expression, gating the exact same constructs listed
above for every statement inside it (same `unsafe_depth` mechanism, just
widened around a `stmt list` instead of one `expr`). It does **not**
leak past its own closing brace -- a statement textually after the block
still needs its own `unsafe` -- and, like the plain `{ }` block, a `let`
declared inside does not escape it.

Reserve this for a short, already-justified run of statements that share
one trust rationale and have no unrelated logic between them -- in
practice, "construct one or two checked views from an unproven bound,
then immediately consume them" (e.g. `kernel/fs/ext2/ext2.tkb`'s
repeated `unsafe { let source = ...; let target = ...; slice_copy(target,
source); }` shape). Wrapping a whole function body or a loop body that
also touches unrelated, already-proven data is a misuse: it pulls safe
code into the audited region and dilutes `unsafe`'s value as a
grep-able, reviewable signal (see GitHub issue #315's own discussion --
an early draft of this feature wrapped an entire loop body and was
reverted for exactly this reason). The per-expression form remains the
default for an isolated unproven operation; reach for the block form
only when several sit back-to-back with nothing else between them.

### Unnecessary-unsafe error

The compiler tracks, per statement inside `unsafe { stmt* }` (recursively,
at every nesting depth) and per `unsafe { expr }`, whether anything
inside it actually elided a runtime check or asserted an otherwise-
illegal construct. If nothing did, compilation fails with an error suggesting
the statement be moved outside the scope -- the same "audit density should match real
trust decisions" concern the block form's own scoping guidance above is
about, now checked mechanically instead of only by review. Always on
(not gated by a flag): cheap, reuses data the codegen already computes,
and a real build must have zero such sites.

Two independent sources feed this determination. `llvm_gen.ml` tracks the
categories it itself decides at codegen time (single-element index
elision, subslice-with-unprovable-bounds elision, raw-pointer slice
construction). `type_inf.ml` separately tracks the pure type-checker-level
gates that have no codegen footprint to hook into (the calculated-integer,
affine/linear/aligned/`*io` pointer-cast categories) -- each `check_*_needs_unsafe`
function records its own "genuinely consumed unsafe" determination the
moment it decides `unsafe_depth > 0` satisfies its requirement, so any
future such gate gets correct lint coverage automatically, with no
codegen-side change needed (GitHub issue #328). A statement or expression
is only reported as unnecessary when **neither** source found a
justification for it.

## Raw authority file confinement

`--confine-raw-authority` rejects every type-checked raw pointer dereference,
raw-field reference mint, and local explicit `unsafe` assertion,
including dormant generic templates' explicit assertions, and every call
of `region_bytes_assume` (an address becoming a region),
outside a file declared with repeatable
`--raw-mint-file <path>`. The accessing or asserting file must be declared;
calling an accessor in a mint file does not grant its caller permission to
perform raw access. A reference, checked slice, array or value field access
requires no mint declaration. Local assertions are checked separately from
propagated unsafe effects, so a safe caller can invoke a named trusted mint.
Path spellings are normalized lexically, including absolute/relative paths,
`.` and `..`. Generic instance positions retain the original source boundary.
Compiler-generated region primitives have their own virtual trusted source.

Three flags name files that may use `unsafe` for one thing only. A file declared
with repeatable `--authority-mint-file <path>` may make an authority: one
literal whose parts are names, literals, variants and their fields. A file
declared with repeatable `--extern-call-file <path>` (GitHub issue
#2137) may use `unsafe` for one thing: a single call of an `extern fn` with
plain arguments, which are names, literals, `sizeof`, variants, their fields
and addresses. Anything else in that `unsafe`, an index, a cast, another call
or a second statement, is refused there, so listing a large file for its extern
calls grants it no raw access. A file declared with repeatable
`--unsafe-call-file <path>` may use it for a single call, with plain arguments,
of an `unsafe fn` of the program or of a built-in that counts as one.
`region_bytes_assume`, the raw atomics, and the cache and translation built-ins
stay in the mint files all the same. A file may be on several of these lists.
An entry that marks nothing of its kind, or that is a mint file too, is an
error. `--facts DIR` counts the extern calls per file in `DIR/externcalls.tsv`
and the calls of an `unsafe fn` in `DIR/unsafecalls.tsv`, apart from the raw
sites of `rawsites.tsv`. A built-in that `rawsites.tsv` counts by its name
counts once there, with the `unsafe` around its plain call.

This policy changes neither pointer representation nor runtime behavior. It
confines trust, rather than proving the physical claims within a declared mint
or arbitrary extern/assembly bodies. Reference minting by raw-pointer conversion
is also confined because it requires an explicit unsafe assertion. Taking
`&raw.field` with a reference result asserts raw storage validity without
loading a value; this mint is reported beside the `unsafe` that it needs, and
apart from raw dereference counts.
A mint-file
argument without the confinement flag is an error. Application mint declarations
are an explicit build policy, not inferred from the presence of unsafe code.

## Execution-model coverage

`--require-execution-model <path>` makes a missing execution model a
compile error (GitHub issue #988). The policy file lists `constant NAME`
lines and `exempt PATH  reason` lines (`#` starts a comment line). Every
compiled source file that declares a mutable top-level global -- `let mut`
or `private let mut`; `region` and `scratch` globals are not counted --
must contain, in any function body of that same file, a `static_assert`
whose condition (as parsed, so a comment or the message string never
counts) references one of the constants, or be exempted with a non-empty
reason. The error names the file's first mutable global. Every listed
constant must be declared in the program. The exempt list is a ratchet: an
entry whose file does not exist, or a compiled entry that declares no
mutable global, is an error; an existing file this compilation does not
read is skipped. A duplicate or empty-reason entry is an error. The rule
does not check that an assertion is correct.

## Lints and `#[expect]` (GitHub issue #1669)

A lint is a static rule the compiler applies to every program. A site the
rule rejects compiles only inside the span of an `expect` attribute naming
that lint, with a reason:

```takibi
#![expect(fd_number, reason = "applies to the whole file")]

#[expect(fd_number, reason = "applies to this function's body")]
fn f(fd: u64) -> bool { return fd == 0; }

fn g(fd: u64) -> u64 {
    #[expect(fd_number, reason = "applies to this statement")]
    if (fd != 0) { return 1; }
    return 0;
}
```

- `#[expect(...)]` precedes a statement (its span is the whole statement,
  nested blocks included), a function definition (the whole definition)
  or a global `let`. Before any other top-level item it is an error.
- `#![expect(...)]` stands before a file's first item and spans the file.
- The attribute name is `expect`, the second argument is spelled
  `reason = "..."`, and the reason must not be blank. The lint name must be
  one of the closed registry below; any other name is an error.
- An `expect` whose span contains no site its lint rejects is an error, so
  a reason cannot outlive the code it explained.
- The check runs on each file as parsed, before monomorphization; a
  generic function's body is checked once, as written. `unreleased_pool`
  needs the whole program, so the compiler checks it once every file is
  parsed; a test program that deliberately never releases may say so once
  with `#![expect(unreleased_pool, reason = "...")]`.

Lint registry:

| Lint | Rejects |
| --- | --- |
| `fd_number` | `==` or `!=` between a descriptor name -- `fd`, or a variable or field whose name ends in `_fd` -- and the literal 0, 1 or 2, in either order. The terminal is recognized by the object a descriptor names, so a dup of it behaves as it does (GitHub issues #902, #1222). |
| `unbounded_poll` | a `while` whose condition or body names `WORKLOAD_PROGRESS_SYSCALL` (an EL0 fixture asking the kernel for a verdict or a turn) and does not count: its body has no `n = n + 1` (or `n += 1`) with `n < BOUND` or `n >= BOUND` in its condition or body, `BOUND` an UPPER_CASE name. A lost report would stall the boot with no line naming the fixture (GitHub issue #844). |
| `silent_poll_end` | such a counted loop whose exhaustion names no failure: neither an `if (n >= BOUND)` in the body nor an `if` right after the loop calls something with a `bs"..."` argument in its then-block (GitHub issue #904). |
| `peer_window_clock` | `let mut w = peer_tick_window_policy(peer, ...)` whose statements up to `peer_tick_window_end(w)` load an atomic word (`atomic_word_load`, other than an `armed` stop flag) that is not the peer's own (`x[peer]`), outside a `for peer: usize in N..<KERNEL_MAX_CORES` loop. One core's ticks would bound a wait on every peer (GitHub issues #756, #899). The expect goes on the `let`. |
| `wall_clock_hold` | a `while` whose condition reads the wall clock (`counter_read`, `counter_read_ordered`, `read_cntpct`, `wall_hold_open`), or whose body leaves it (`return`, `break`) from an `if` whose condition reads it (#1877). A rendezvous between cores waits on a `PeerTickWindow`, bounded by the peer's own ticks; a deliberate hold or a device timeout states why (GitHub issues #756, #848, #859). |
| `fixed_core` | `==` or `!=` between a core identity and an integer literal, in either order. A core identity is a value whose type is a refinement whose upper bound is written as the constant `KERNEL_MAX_CORES` (`{0..<KERNEL_MAX_CORES as usize}`, what `cpu_id()` returns): a call returning that type, a parameter, `let` or struct field declared with it, an un-annotated `let` initialised from a core identity, or a cast to it. A bound that only equals the core count is not one. A variable is a core by its type alone; names do not count (GitHub issue #1682 retired D66's name list). Every core's role should be as equal as possible; a core that stays special says why, and kernel/CONCURRENCY.md "Core roles" is the inventory (GitHub issue #775). The lint runs over the whole program, after every file is parsed (GitHub issue #1682). |
| `peer_window_bound` | a `return` in `peer_tick_window_open` whose value lacks `kernel_tick_count_of(window.peer) - window.ticks_start.value < window.tick_budget.ticks`, the bound every `PeerTickWindow` wait relies on. |
| `unreleased_pool` | a global `let mut p: RegionPool(T);` that no function calling `region_free` or `region_retire` names, neither as `&p` nor through `T` in `RegionPoolGuard`, `RegionSlot`, `RegionPin`, `RegionPinned`, `RegionTake`, `RegionRetire` or `RegionReleaseSlot(T)`: every record it hands out is kept for the life of the kernel (GitHub issue #414). |

## Source Locations: `src_loc()` and `SrcLoc` (GitHub issue #1024)

`src_loc()` is a compiler builtin with no arguments. It evaluates to the
location of its own call site as a `SrcLoc`, an opaque 32-bit value:

```
fn fail_if(loc: SrcLoc, bad: bool) {
    if (bad) { report(loc as u32); }
}
fail_if(src_loc(), fd != 3);
```

- The location is explicit at the call site. A callee never receives its
  caller's location implicitly; a helper that reports one takes a `SrcLoc`
  parameter, and each caller passes `src_loc()`. (A shared helper's dynamic
  caller is a different question, #811.)
- The bits are the file's index << 20 | the line (lines 1..1048575, at
  most 4096 files); a site that does not fit is a compile error. Code
  generation emits an immediate: no string, no table in the image.
- The file index is the file's position in the compile's `use` closure.
  `--facts DIR` writes the table as `srcloc.tsv`, and
  `scripts/decode_srcloc.py TABLE VALUE` (or `--log CAPTURE`, for every
  `srcloc=0x...` in it) prints `file:line`. A SrcLoc is meaningful only
  against the table of the compile that made it.
- `SrcLoc` is opaque. Only `src_loc()` makes one: an integer literal or a
  cast to `SrcLoc` is rejected. `loc as u32` is the one way to read the
  bits; a cast to any other type, arithmetic, and comparison are rejected.
  A `SrcLoc` may be passed, returned, and stored in a struct field or a
  global; a global initializer's `src_loc()` is its own line (#1414).

## Trap sites

By default `takibi` rejects compilation if **any** runtime trap
check remains anywhere in the generated code (array bounds checks,
division/remainder zero checks, signed-division overflow checks, checked
refined casts, exhaustive-enum casts), listing every unproven site with its
source location. A bounds-check site also says, when it can, why no
range fact reached it: the top-level `while` body statement that dropped
the condition's fact on the index or slice (by writing it or
taking its address), or that the runtime order family is carried only
from an `if`/`while` condition joined by `&&` or an early-return guard.
This is part of the same error, not a separate diagnostic. Without the
flag, the same code compiles fine and gets a runtime check (`llvm.trap` on
violation) -- the intended
permissive mode for early driver bring-up, where a trap firing is a
*signal that type information is missing*, not a shameful bug.

The judgment is deliberately type-level, not post-optimizer: an
optimizer pass happening to fold a check away at some LLVM version does
not count as proof, so the guarantee stays deterministic across LLVM
versions. The trap-site rejection does **not** guarantee general memory safety
-- raw-pointer operations (`p[i]`, pointer arithmetic, `*p`) have no
bounds checks to begin with and are therefore invisible to it; that is
what the slice type and refined integer types exist to move code away
from.


`--allow-trap` accepts the remaining sites, for bring-up only. The other
strict defaults have opt-outs of the same kind (GitHub issue #1027):
`--no-frame-pointers`, `--no-function-sections` and
`--internal-allow-unused`. None appears in a kernel recipe
(`scripts/check_kernel_compile_flags.py`).
## AMD64 kernel targets

`--target` alone selects the code generation, as for the other targets. An
AMD64 triple (`x86_64-*` or `amd64-*`) whose text does not name `linux` is a
kernel target, for example `x86_64-unknown-none-elf` (GitHub issue #2669).
Its object differs from a hosted Linux one in three ways:

- No red zone: a function keeps nothing below `rsp`, so that an interrupt on
  the same stack overwrites nothing.
- No MMX, SSE, AVX or x87 register is used, whatever `--cpu` has. A
  `--features` request for one of them, or `-soft-float`, is an error. The
  interrupted code's vector state needs no save on kernel entry.
- The kernel code model, without position-independent code: the image is
  linked in the top 2 GiB of the address space, and a symbol is reached
  relative to `rip` or by a sign-extended 32-bit address, not through a GOT.

These are properties of the code that `takibi` generates. An assembly file
and an object of another compiler that are linked with it must be built the
same way. `exception_entry` and `exception_restore` have an AMD64 lowering
(above). Interrupt event wait has none yet, `vector_table` is AArch64 only,
the privileged instructions are the builtins of "AMD64 kernel
instruction builtins" above, and the instruction, barrier and atomic builtins
recognize only the spelling `x86_64`.

## Known Limitations (Language-Level)

This is the canonical, current-behavior list of language-level known
limitations (function overloading, the flat top-level namespace,
`isize`, and scoped refinement-type inference are documented in their
own dedicated sections above instead of repeated here). For
hardware/driver-specific known limitations (interrupt builtins,
platform lifecycle, DMA barriers, etc.), see `AGENTS.md`'s own "Known
Limitations / Deferred Design Decisions" section. For the design
investigations behind any of these, see `HISTORY.md`.

- **No real module system, but source-level file dependencies exist.**
  `use "path/to/file.tkb";` (a top-level item, GitHub issue #55) lets a
  `.tkb` file declare which other files it needs; the compiler resolves
  the transitive closure from the command-line entry file(s) itself, so
  a missing dependency is caught the first time the referencing file is
  compiled, not only when some unrelated Makefile target's hand-curated
  file list happens to expose the gap (Makefile variable lists still list
  every file for staleness tracking, and files with no single path valid
  across every build target still can't `use` each other, apart from the
  architecture directory below). One path segment is reserved (GitHub
  issue #1561): `@` stands for the architecture directory the compile
  selects with `--arch-dir <dir>`. With `--arch-dir kernel/arch/arm64`,
  `use "kernel/arch/@/kernel/timer.tkb";` resolves to
  `kernel/arch/arm64/kernel/timer.tkb` before the file is read, so the
  closure, depfile, source locations and fact files name only that real
  file. The path before `@` must be `--arch-dir`'s parent directory; a
  path naming `@` without `--arch-dir`, under another parent, or twice is
  a compile error naming the file that wrote it. A path without `@` is
  unchanged. Architecture-neutral kernel code names arch files only
  through `@` (`scripts/check_arch_neutral_uses.py`); so does a linux_user
  host test of an arch file, built with that arch's `--arch-dir` (#1971). What this is
  NOT: real separate compilation -- every file in the resolved closure is
  still concatenated into one flat AST and type-checked/codegen'd as a
  single whole-program unit; `use` only changes how the file list is
  computed, not the compilation model itself. See HISTORY.md's issue #55
  entries for the full design. Because the program is flat, a file can
  still name a top-level item declared outside its own transitive `use`
  closure, and it compiles whenever another file pulls the declarer in.
  That is not rejected yet (GitHub issue #1860, decision B, stage 1):
  `--facts useclosure.tsv` lists each such name, and
  `scripts/buildcheck_use_closure.py` holds the kernel's list to the
  shrink-only `scripts/use_closure_inventory.tsv`, so no new one can
  appear. The compile rejects them once the inventory is empty. The file
  that declares a function without a body ("Declarations Without a Body")
  declares its name for this list, so a call needs a `use` of that file and
  none of a file that implements it (#2799); the types in the declaration
  are that file's own references.
- **`offsetof` and `alignof` cannot appear in an array-size position.**
  `sizeof` can (see "Expressions" above, including the per-instantiation
  `sizeof(T)` form inside a generic). `offsetof` names a specific field
  of a specific struct and has no symbolic counterpart; `alignof` is
  excluded because an array size is answered at parse time by
  `lib/type_layout.ml`, before the codegen layout that knows a struct's
  effective alignment exists.
- **No general constant-expression arithmetic** between two named
  globals (`let X: i32 = A + B;`) -- see "Global Constant Folding" above
  for exactly what *is* supported.
- **No heap allocation.** Everything is static (BSS/data) or stack
  -allocated.
- General relational arithmetic, including invariant sums and products,
  is not supported. The bounded order-contract graph supports the direct
  comparisons described under "where constraints", without a solver or
  runtime refinement bounds. `while (u < s.len) { s[u]; u = u + 1; }` is
  trap-free (GitHub issue #797; for an immutable slice binding it is
  decided by the linear path facts, GitHub issue #1007), and so is an
  offset expression (GitHub issue #798): `if (s.len - off >= 2)
  { s[off + 1] }` is trap-free once `off <= s.len` is a fact too. A
  nonlinear index or a mutable slice binding keeps its check.
  `for x in s { ... }` sidesteps the question by never materializing an
  index variable, and is the preferred form (see "Slices" above).
- **`match` on a primitive integer type supports only literal and
  `|`-separated OR-pattern literal patterns** (see "Match on Primitive
  Types," GitHub issue #151/#156) -- no range patterns (`0..<10 =>
  {...}`), and byte-slice patterns cannot be mixed into an integer
  match. Exact `bs"..."` patterns are supported only when the
  discriminant is `[]u8`; see "Match on Byte Slices" above. Range
  patterns remain deferred until a concrete case needs them.
- **Indexing another Index expression's result directly is not
  supported** -- `a[i][j]` or `a[i].field` (as opposed to `a[i]` alone,
  or `s.field[i]` -- see just below) is a clear compile error ("not yet
  supported"), not silently accepted. `place_undecayed_type`
  (`lib/type_inf.ml`) would need an address-preserving codegen variant
  of `Index` that does not exist yet -- today's `Index` codegen always
  loads the final element value, discarding its address. GitHub issue
  #217 (2026-08-15, see HISTORY.md) closed the two gaps this bullet used
  to describe -- `Index`'s base was previously restricted to a bare
  identifier at the grammar level (`s.field[i]` was a hard `Syntax
  error`), and even the `let local = s.field; local[i]` workaround lost
  the field's checked array-ness (raw, unchecked `isize` pointer
  arithmetic instead of a real bounds check). `s.field[i]` now compiles
  directly with a real checked bounds check, for a FieldGet chain of any
  depth (`a.b.c[i]`); only Index-as-a-base remains unsupported.

## Logical Context Changes and Witnesses

`changes_witness_<Authority>` is a checker-only context-change annotation.
`<Authority>` must name an indexed linear view or struct. A Takibi or extern
function may carry it; resolved direct callers inherit its context-change
summary automatically.
The annotation describes replacement of one logical context, not destruction
of a particular allocation. Different generation or phase indices of that
authority kind therefore do not establish independence.

At a changing call, every live binding containing that witness kind must have
been consumed. Owned arguments are transferred before this check; a borrowed
argument retains the caller's witness and cannot cross the boundary. A `sink`
parameter remains usable in its body until explicitly consumed, so it cannot
silently survive a nested context change. Shadowed bindings, existential
variant payloads, and earlier argument temporaries are included. For example:

```takibi
private linear view Current[g: usize];
fn end(current: sink Current[g]) {}
fn replace() !{changes_witness_Current} { ... }
fn handoff(current: Current[g]) {
    end(current);
    replace();
}
```

A caller may pass its sole `Current` to `handoff`. It cannot keep another
`Current`, call `replace` through a wrapper while borrowing one, or evaluate
`take(current, replace_value())`: the first argument remains a live temporary
while the second is evaluated. Existing erased-view aggregate rules also
prevent hiding witnesses in runtime fields or tuples.

An authority-derived pointer or slice cannot be used after a changing call,
even when the authority itself is still there. This includes aliases,
address-preserving casts and arguments to a changing helper. For example, a
loan derived from a borrowed `WorldStopped[stop]` cannot be used
after a release marked `changes_witness_WorldStopped`. A scalar copied out before release can
survive it. Unlike `record_mutates_<Authority>`, this does not claim that
other authority kinds protect possibly reclaimed allocations: an independent
page-owner loan can survive resuming the world. Reclamation still requires
its own destructive record boundary.

Changing functions and their direct callers cannot be used as runtime function
values: a runtime function type does not carry this ownership boundary. Calls
to independent callbacks remain permitted. Unsafe manufactured function
pointers, extern implementations, truthful authority mints, completeness of context
change annotations, and remote context/reclamation protocols remain trusted.
This rule checks local ownership at declared boundaries; it does not infer
context replacement from arbitrary writes or prove cross-core exclusion.
It inserts no runtime operand, pin, branch, lock, or counter.

`preserves_witness_<Authority>` marks a function whose body may reach a
changing function but which returns in the same logical context, such as a
sleep that switches away and is switched back to the same task (GitHub issue
#1586). Its callers inherit no context-change summary from it, so a caller's
witness and the loans derived from it may stay live across the call. The
function's own body is checked as usual: it may not hold a live witness of
that kind across a change inside it. A function may not both change and
preserve one kind, the kind must have at least one changing function, and at
most one function in a program may preserve a given kind. That the function
really returns in the original context is trusted; the one function that
claims it must check it at run time.

```takibi
fn sleep() !{preserves_witness_Current} { replace(); }
fn probe(current: borrow Current[g]) { sleep(); }    // accepted
fn wrong(current: borrow Current[g]) { sleep(); forward(); }    // rejected
```

## Register Blocks and Device Handles (GitHub issue #637 stage 3, step A)

A device's registers are declared as an `io struct`, with each register's
offset written out, and reached only through an `IoHandle`:

```takibi
io struct Pl011Regs {
    dr: u32 at 0x00;
    fr: u32 at 0x18;
    imsc: u32 at 0x38;
}

let mut uart: IoHandle(Pl011Regs);

// The one mint, in a device-map file that read the address from an
// external description (the DTB, PCI enumeration, a platform constant):
let RegionBytes::Assumed(window) = region_bytes_assume(base, bytes) else {};
match io_handle_attach(&uart, window) {
    IoAttach::Attached => {}
    IoAttach::TooSmall => { ... }       // smaller than the block, or misaligned
}

// Everywhere else, interrupt handlers included -- no `unsafe`:
let full: bool = (uart.fr & (1 << 5)) != 0;
uart.imsc = 0;
```

- `name: type at OFFSET;` places a register; `at` is a word only in this
  position. Types are fixed-width integers and arrays of them, and the
  register words of the next item. A register that is not naturally
  aligned, or that overlaps the one before it, is refused; gaps are
  reserved bytes.
- A register may have the type of a struct declared before the block whose
  only field is one `private` `u32` (GitHub issue #2494). It is a 32-bit
  register, read and written as a whole by one volatile access, and its
  value is one that only the struct's own file can build: a number, or a
  struct of another name, is a type error. Nothing wider is accepted. The
  field must be exactly `u32` (no other integer, refinement, `io` type,
  pointer, array or struct), it must be private, and the struct has no
  second field, no `packed`, `be`, `align(N)`, `no_copy` or other modifier,
  no static parameters and no `guarded_by`. An array of such words is
  refused.

  ```takibi
  // dma_address.tkb; no other file can make a BusLow
  struct BusLow { private word: u32; }
  fn bus_low(span: borrow DmaDeviceSpan) -> BusLow { ... }

  // a driver
  io struct DeviceRegs { ring_low: BusLow at 0x18; }
  regs.ring_low = bus_low(span);
  regs.ring_low = 0x1000;            // refused: an integer is not a BusLow
  ```
- An `io struct` is never a value: a global, local, parameter, return or
  variant payload of that type is refused (a pointer, a reference, `sizeof` and `offsetof`
  are allowed). Every access to its fields is volatile.
- `IoHandle(T)` is a copyable handle whose address is private to the
  built-in. `io_handle_attach(&h, window)` consumes a byte region and
  stores its address when the region holds `sizeof(T)` bytes at `T`'s
  alignment. `h.reg` reads and `h.reg = v` writes a register with a
  volatile access; neither is a raw dereference.
- Using a register through a handle infers the effect `requires_devices`.
  A function declared `!{devices_unmapped}` (boot code that runs before the
  device map is built) cannot reach one, and neither can `!{mmu_off}` code.
  A handle that is still zero faults at address 0 at run time. `h.reg` reads
  the address in the handle, so a local handle must be initialized first, for
  a register store too (GitHub issue #2338).
- Trusted: the code that turns an external description into a window
  (`region_bytes_assume`) and the description itself.

The maintained kernel additionally enforces its boot policy with
`scripts/check_io_handle_boot_phase.py`: every attach function borrows
`BootPhase`, and direct global handle words cannot be copied, reassigned
or have their address escape that attach boundary. Repeated in-phase
attaches are allowed. Register projection is unchanged; no per-MMIO check
is added. This repository policy and the compiler's `handle` facts class
are described in `docs/GLOBAL_PROTECTION.md`; the general primitive above
keeps its existing language semantics.

## Record-only RegionPool access

For a plain named struct element, `region_slot_record`, `region_pin_record`
and `region_inspection_record` return an authority-indexed `&mut` reference.
The reference becomes unusable when its slot, pin or inspection authority is
consumed, or when the inspection context is invalidated. These record-only
operations share the trusted storage interpretation of the pointer accessors;
they add no allocation or runtime ownership representation. Primitive element
instances retain the existing pointer operations and have no record accessor.

### Inferred initialization-frame separation

The initialization checker may infer a requirement that a referenced input
and another referenced input or named global occupy disjoint storage when
this is needed to preserve an `init_links` certificate across a write. It
validates the body again with the candidate requirements fixed. This is an
erased compile-time condition, not a dynamic overlap test or an unsafe
assertion. Bounds and initialization remain separate obligations.

Direct callers must prove the condition from storage provenance or carry it
as their own inferred entry requirement. Fresh inline local objects and
distinct inline globals have independent storage; distinct inline fields of
one object can be disjoint. Different reference parameter names alone do not
prove disjointness. This initial domain conservatively rejects unknown
returned addresses, pointer-loaded aliases, indexed aliases and reference
rebinding. It does not infer general heap separation or infer exclusivity
merely from a lifetime index.

A function with remaining inferred requirements has internal LLVM linkage.
It cannot be named as an `--external-entry`, used as a runtime function value,
or used directly as a compiler-generated external entry hook: those
interfaces do not carry the requirement. Diagnostics identify the required
regions and suggest independent storage or a checked wrapper. A wrapper that
discharges every requirement remains eligible for external linkage. Unknown
external writes still invalidate certificates. Ordinary functions without
such requirements retain their existing linkage and callback behavior.

For a restricted source-derived pattern, a raw payload store may retain the
initialization of unrelated local metadata even when its address passed
through an integer array. The checker follows a declared static backing
array, checked relative extent/alignment, chunk-address stores, acquired
prefix growth, and matching table accessors. An owner-based access additionally
requires the same local pool, a validated empty constructor and allocation
body, and the returned owner's actual index field. A separately constructed
owner, matching record type, or pool identity alone does not establish this
coverage. This inference adds no runtime state or caller annotation.

Unknown writes and unsupported flows discard these facts. Reinitialization
invalidates old owner coverage. Known writes to unrelated named globals may
preserve fresh-local facts; writes to the backing provider's globals do not.
A covered payload store still invalidates aliases of its backing global.
This is initialization framing, not an exemption from `unsafe`, a general
heap/lifetime analysis, or a proof of allocation uniqueness or concurrency.
