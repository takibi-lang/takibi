# Programs that will not compile

A catalog of kernel defect classes that Takibi rejects at compile time. Each
entry is one defect, shown as one picture, one explanation, and source that a
reader can paste into the compiler to watch it fail.

It exists for three audiences at once. Someone writing kernel code in Takibi,
human or generative, can find out what the language already refuses and why.
Someone preparing a talk can lift a figure and a rejected program without
rereading `test/test_takibi.ml`. And someone deciding whether any of this is
real can run the sample and see the error.

The catalog is indexed by accident, not by language feature. An entry is
titled after what goes wrong on the board -- a blocking call in an interrupt
handler -- rather than after the mechanism that prevents it. `SPEC.md` remains
authoritative for syntax and semantics, and an entry here that starts
explaining the type system instead of the failure has drifted into being a
second specification.

## Entries

| # | Defect | Status |
| --- | --- | --- |
| [0001](0001-blocking-call-in-an-interrupt-handler.md) | A blocking call inside an interrupt handler | Enforced |
| [0002](0002-handle-that-may-name-a-destroyed-object.md) | A handle that may name a destroyed object | Enforced |
| [0003](0003-exception-frame-missing-a-register.md) | An exception frame that does not match the entry sequence | Enforced |
| [0004](0004-unproven-index-leaves-a-trap.md) | An unproven index that leaves a trap in the kernel | Enforced |
| [0005](0005-wire-endian-field-read-as-a-host-integer.md) | A wire-endian field used as a host integer | Enforced |
| [0006](0006-blocking-call-while-preemption-is-disabled.md) | A blocking call while preemption is disabled | Enforced |
| [0007](0007-cpu-local-index-used-after-preemption-is-enabled.md) | A CPU-local index used after preemption is enabled again | Enforced |
| [0008](0008-delivery-into-a-preempted-kernel-context.md) | A delivery written into a preempted kernel context | Enforced |
| [0009](0009-interrupt-only-function-called-with-irqs-open.md) | An interrupt-only function called with IRQs open | Enforced |
| [0010](0010-boot-configuration-written-after-boot.md) | Boot configuration written after boot | Enforced |
| [0011](0011-process-witness-kept-across-a-context-change.md) | A process witness kept across a context change | Enforced |
| [0012](0012-private-item-reached-from-another-module.md) | A private item reached from another module | Enforced |
| [0013](0013-file-whose-module-membership-disagrees.md) | A file whose module membership disagrees with its root | Enforced |

## Conventions

**Numbering.** `NNNN-slug.md`, zero-padded to four digits, assigned in order
and never reused. A number is a permanent handle: it appears in talks and in
commit messages, so a withdrawn entry keeps its number and says so rather than
vanishing and leaving a citation pointing at nothing.

**Status.** `Enforced` when the compiler rejects the program today.
`Partial` when the check covers the common shape and the entry names what
escapes it. `Withdrawn` when the check was removed, with the reason.
`Superseded by NNNN` when a later entry replaces it. A status that is not
`Enforced` is not a failure of the catalog; an entry that claims `Enforced`
while the compiler accepts the program is.

**Test case.** Every entry names the Alcotest case that pins its behavior, by
the exact case name in `test/test_takibi.ml`. This is what makes the catalog
auditable rather than decorative: a compiler regression turns a test red
instead of quietly turning a documented guarantee into fiction.

**Compared against.** Every entry names the systems or tools inspected and
the last external-comparison date, as `Tool A, System B (YYYY-MM-DD)`.
The date records an actual review, not the date the article was edited.
Recheck the named sources when their behavior changes or the comparison is
reused. The check requires names and a valid date no later than today in UTC;
it does not verify external claims or the completeness of the comparison.
An old date tells the reader that the comparison may need a new review.

`make langcheck` enforces all of it, in two members that are each insufficient
alone. `scripts/check_wont_compile_catalog.py` reads tracked files: it refuses
an entry whose named test case is not in the suite, whose status is invented,
whose figure has no source, or whose row in the table above disagrees with the
entry itself. `scripts/buildcheck_wont_compile_samples.py` runs every program
printed below through the compiler the build just produced, and refuses one
shown as rejected that compiles, one whose diagnostic has changed, and one
shown as accepted that does not. The first would pass a catalog whose every
sample had stopped being rejected; the second would pass a catalog naming no
test at all.

A diagnostic may be wrapped across lines for reading. The comparison collapses
whitespace and nothing else, so the words, their order, and the arrows of a
call path all still have to be there.

**Compile with.** An optional row naming compiler flags, when the defect only
exists under one. Samples compile with the compiler's strict defaults (trap
sites rejected) plus `--internal-allow-unused`, since a sample is a fragment
with no entry point; no current entry needs a row. The value is backticked and
holds flags only: a sentence there would be handed to the compiler as arguments.

**Several files.** A sample whose first line is `// file: PATH` is split at
each such line into files at those relative paths, compiled together from
the directory that holds them. A module (#1008) spans files, so its
refusals need this; a path that would leave that directory is refused.

**Figures.** `assets/NNNN-slug.dot` is the source, `assets/NNNN-slug.svg` is
generated by `make -C docs/wont-compile`. Number and slug match the entry so
an orphan on either side is visible.

A figure shows the accident, not the compiler. What goes wrong on the hardware
stays true across compiler changes; a drawing of an inference algorithm goes
stale and nothing catches it. For the same reason figures carry no diagnostic
strings: those belong in the entry text, next to the test case that pins them.

Two mechanical rules keep figures legible for actual readers. The `.dot` sets
`bgcolor`, because a transparent figure with dark text disappears into
GitHub's dark theme. And the Makefile rewrites the emitted `font-family` into a
fallback stack, because Graphviz bakes in text positions computed with its own
metrics and a substituted font overflows the boxes. Avoid `<foreignObject>`:
GitHub sanitizes it and browsers disagree about it.

## What is not checked

That an entry is *true*. The checks establish that it is consistent with the
suite and with the compiler -- not that the defect it describes is the one the
prose explains, that the figure draws the right accident, or that the entry is
the clearest example of its class. Those are judgements, and this is
deliberately only the mechanical floor under them.

The part that is furthest from any check is each entry's comparison with C and
Rust, which is also the part most worth reading. Nothing here can evaluate a
sentence about `slotmap`, `might_sleep` or another kernel, and three such
sentences were wrong at once on 2026-09-18 (`HISTORY.md`). Exhaustive
prior-art search cannot be guaranteed -- a paper that misses related work is
rejected, and no check can do better than a reviewer -- so what these three
rules aim at is not completeness but making an incomplete survey visible.

**Name what you compared against.** Write "among Asterinas, gVisor, starnix
and the Linuxulator" rather than "the bare-metal ones". A claim scoped to a
named set is either true of that set or plainly wrong, and a reader can see
how far you looked. A universal claim hides the survey's extent from the
reader and from you.

**Write the sentence that would falsify the claim, and search for that.** The
false claim here was "no Linux-compatible kernel on bare metal is written in a
safe language", and the search that finds Asterinas in one query is its
negation, not a survey of the field. Looking for supporting evidence returns
supporting evidence.

**Have the comparison read by something that did not write it.** The three
wrong sentences were caught by handing the slides to a different model two
days before the talk. That worked; it was also luck, because nothing arranged
it. Arrange it.
