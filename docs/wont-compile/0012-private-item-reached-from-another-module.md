# 0012. A private item reached from another module

| Field | Value |
| --- | --- |
| Status | Enforced |
| Compared against | C `static`, Linux `EXPORT_SYMBOL_NS`, Rust `pub(crate)` and `pub(in path)` (2026-12-11) |
| Check | type error, module privacy (`lib/module_scope.ml`, `lib/type_inf.ml`) |
| Test case | `module: a private fn is refused outside the module` |
| Introduced | 2026-12-11, GitHub issue #1008 |
| Specified in | [`SPEC.md`](../../SPEC.md), "Modules" |

![A driver calls the page-table module's raw write directly, skipping the
checks of the public entry](assets/0012-private-item-reached-from-another-module.svg)

## The defect

A subsystem keeps a raw operation -- a page-table entry write, a
descriptor-ring poke, a register write with no barrier -- behind a public
entry that does the checks first. The raw operation has to be callable from
every file of the subsystem, so it cannot be private to one file. In C that
makes it a global symbol, and then a driver in another subsystem can call it
too, skip the checks, and pass every test that does not exercise the case
the checks were for.

A second shape is quieter. A declaration meant to be shared with exactly one
other subsystem names that subsystem, and the name is misspelled. If a
misspelled grant opened the declaration more widely, the mistake would hide
until somebody relied on it.

## What C and Rust do about it

**C: a file or the whole kernel.** `static` hides a symbol in one file;
anything else is visible to every object linked with it. Linux's
`EXPORT_SYMBOL_NS` narrows what a loadable module may import, when the
module is loaded, and does not apply to code built into the kernel image.

**Rust: crate and path visibility.** `pub(crate)` and `pub(in path)` keep an
item inside a crate or a module subtree, checked at compile time, and a
`pub(in path)` naming no ancestor module is an error.

Sources: [Linux symbol namespaces](https://docs.kernel.org/core-api/symbol-namespaces.html)
and [Rust visibility and privacy](https://doc.rust-lang.org/reference/visibility-and-privacy.html).

## What Takibi does

A module root lists its member files, and in a member `private` means visible
to every file of the module and to no other. `private(M)` also opens a `fn`,
`let` or `const` to the named module. A grant naming a module with no root in
the compile set opens nothing, so a misspelled grant fails safe: the use it
was meant to allow is refused as an access to a private item.

## Code that does not compile

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb" }
// file: arch/mm/pte.tkb
module arch;
private fn pte_write_raw(pte: u64) -> u64 { return pte; }
fn pte_map(pte: u64) -> u64 { return pte_write_raw(pte); }
// file: drivers/net.tkb
fn net_rx(pte: u64) -> u64 { return pte_write_raw(pte); }
```

```text
'pte_write_raw' is a private function declared in module 'arch' (declared in
'arch/mm/pte.tkb'); it may only be referenced from that same file or module
```

The grant names `nett`; no module has that name, so it opens nothing.

```takibi
// file: lend.tkb
private(nett) fn lent() -> u64 { return 1; }
// file: net/net.tkb
module net { "rx.tkb" }
// file: net/rx.tkb
module net;
fn rx() -> u64 { return lent(); }
```

```text
'lent' is a private function declared in 'lend.tkb'; it may only be
referenced from that same file or module
```

## Code that does compile

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb" }
// file: arch/mm/pte.tkb
module arch;
private fn pte_write_raw(pte: u64) -> u64 { return pte; }
fn pte_map(pte: u64) -> u64 { return pte_write_raw(pte); }
// file: drivers/net.tkb
fn net_rx(pte: u64) -> u64 { return pte_map(pte); }
```

```takibi
// file: lend.tkb
private(net) fn lent() -> u64 { return 1; }
// file: net/net.tkb
module net { "rx.tkb" }
// file: net/rx.tkb
module net;
fn rx() -> u64 { return lent(); }
```

## Where this runs

`kernel/arch/arm64/arch.tkb` roots the `arch` module, whose files keep the
AArch64 descriptor and syndrome helpers private to it (`TRUSTED_BASE.md`).

## Limits of this entry

The module spelling is provisional until the M2 syntax edition
(#1006/#1009). A grant to an unknown module is not itself reported; only a
use that needed it is refused. Adding a file to a root admits it to every
private of the module, so a root's list is reviewed like a trusted file.
