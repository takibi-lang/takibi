# 0013. A file whose module membership disagrees with its root

| Field | Value |
| --- | --- |
| Status | Enforced |
| Compared against | C `static`, Rust `mod` declarations (2026-12-11) |
| Check | type error, module membership (`lib/module_scope.ml`) |
| Test case | `module: a member its root does not list is refused` |
| Introduced | 2026-12-11, GitHub issue #1008 |
| Specified in | [`SPEC.md`](../../SPEC.md), "Modules" |

![A file claims a module its root does not list, and is refused before it
sees the module's private items](assets/0013-file-whose-module-membership-disagrees.svg)

## The defect

A privacy boundary that spans files needs one answer to the question
"which files are inside". If a file can put itself inside by saying so, the
boundary is whatever the last author wrote at the top of a new file: a
driver declares itself part of the page-table code and calls its raw
writes. If the list and the files can disagree silently the other way -- a
listed file that does not claim the module, or a file two lists claim --
the reviewer reading the list is reviewing a different set of files from
the one the compiler admits.

## What C and Rust do about it

**C: no unit larger than a file.** `static` is the only compile-time
boundary; anything wider is a naming convention or a header nobody is
forced to include.

**Rust: the parent decides.** A module's files are those its parent names
with `mod`; a file cannot claim membership itself, and a file no `mod`
names is not compiled at all, without a diagnostic.

Sources: [Rust modules](https://doc.rust-lang.org/reference/items/modules.html).

## What Takibi does

Membership is checked in both directions. The root lists its members, each
member declares `module NAME;`, and the compiler refuses a member the root
does not list, a listed file that does not declare the module, and a file
that two roots list.

## Code that does not compile

A file declares itself a member; the root does not list it.

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb" }
// file: arch/mm/pte.tkb
module arch;
private fn pte_write_raw(pte: u64) -> u64 { return pte; }
// file: arch/mm/driver.tkb
module arch;
fn driver() -> u64 { return pte_write_raw(1); }
```

```text
'arch/mm/driver.tkb' declares module 'arch' but its root 'arch/arch.tkb'
does not list it
```

The root lists a file that does not declare the module.

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb" }
// file: arch/mm/pte.tkb
fn pte_map(pte: u64) -> u64 { return pte; }
```

```text
module 'arch' lists 'arch/mm/pte.tkb', which does not declare `module arch;`
```

Two roots list the same file. The compiler prints the file's absolute path
before this text.

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb" }
// file: arch/mm/pte.tkb
module arch;
fn pte_map(pte: u64) -> u64 { return pte; }
// file: net/net.tkb
module net { "../arch/mm/pte.tkb" }
```

```text
is listed by two module roots, 'arch' and 'net'
```

## Code that does compile

```takibi
// file: arch/arch.tkb
module arch { "mm/pte.tkb", "mm/driver.tkb" }
// file: arch/mm/pte.tkb
module arch;
private fn pte_write_raw(pte: u64) -> u64 { return pte; }
// file: arch/mm/driver.tkb
module arch;
fn driver() -> u64 { return pte_write_raw(1); }
```

Adding the file to the module is an edit to the root, where a reviewer of
the module sees it.

## Where this runs

Every module root in the kernel, such as `kernel/arch/arm64/arch.tkb`, is
checked against its members on every build.

## Limits of this entry

A listed file that does not exist is refused, but a listed file is checked
for its declaration only when it is in the compile set. The module spelling
is provisional until the M2 syntax edition (#1006/#1009).
