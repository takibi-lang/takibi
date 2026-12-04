# Publication-copy temporary storage review

The compiler uses the existing function-entry allocation helper for the
private scalar result of `publish_copy`. The zero reset remains at each
copy site, before the first acquire read; the success write and final load
remain in their existing blocks. The address reaches only those two stores
and one load, never a caller or the copied payload.

## Workload and evidence

Baseline: b95036dffe406fbeb1905e72a74db9ce46da6919. Rebuilt normal and debug
QEMU/RPi5 kernels use the same maintained sources and build options before
and after the correction. `PUBLISH_COPY_STORAGE_REVIEW.json` records the
compiler source hash, all eight before/after object and ELF hashes, section
sizes, changed symbol sizes and image boundaries. Full object instruction
comparison finds only `diagnostic_trace_copy_cpu` changed in each object.

| Artifact | Baseline text | Corrected text | Change |
|---|---:|---:|---:|
| QEMU normal ELF | 822760 | 822728 | -32 |
| QEMU debug ELF | 899316 | 899300 | -16 |
| RPi5 normal ELF | 4207492 | 4207460 | -32 |
| RPi5 debug ELF | 4292880 | 4292848 | -32 |

Data and BSS sizes, all data/BSS symbol sizes, and `usable_ram_start` are
unchanged in all four linked kernels. Code alignment accounts for the
linked deltas differing from the function's byte delta. There is no new
pool, retained allocation or allocator workload, so the existing occupancy
evidence remains applicable; this is an incremental compiler correction.

## Stack boundary

Actual normal `diagnostic_trace_copy_cpu` had a 112-byte initial frame and
an additional 16-byte SP decrement at each executed copy, released only at
function exit. Debug had a 192-byte initial frame and the same repeated
16-byte allocation. The existing eight-iteration loop therefore permits
240/320-byte paths respectively by source and machine inspection. Those
calculations are not a new general stack proof or an observed overflow.

Corrected normal objects reserve a fixed 112 bytes; corrected debug objects
reserve a fixed 192 bytes. Their loop bodies no longer change SP. The
existing frame checker accepts all four objects with its unchanged global
2048-byte ceiling and existing 3312/2640-byte exceptions. This correction
does not establish arbitrary backend-frame completeness, total call-chain,
recursion, interrupt or assembly-stack bounds.

## Regression and recurrence

An in-process AArch64 test uses the real `publish_copy` inside an eight-pass
loop and consumes both sequence and copied payload. It checks one entry
allocation, only the internal stores/load, and a zero reset outside entry.
The old lowering fails specifically on entry placement. The existing native
publication fixture also alternates committed and abandoned writes at one
loop copy site, checking fresh success values, zero failure results and the
retained snapshot through its expected stdout.

The other direct `build_alloca` sites allocate parameters, mutable lets,
mutable patterns and debug-only immutable bindings before generating the
function body. They already execute at entry and require no lifetime change.
The existing entry helper imposes bounded private storage in generated IR;
LLVM lowering remains trusted. A source type error or multicore model would
not repair this compiler insertion-point error. No new language rule,
annotation, model, lane or metadata mechanism is introduced.

Measure again when temporary lowering, kernel storage/allocation workload,
or the next completed kernel feature/layout stage changes this boundary.

## Explicit crash-reader staging

The maintained failure-preserving reader commits destination fields only
after a matching nonzero ordered recheck. The crash reader uses its
inspecting CPU's independent workspace, even when the source is a different
CPU's published mirror. Each workspace retains one 2072-byte temporary
record and one 8-byte atomic claim. The address-indexed linear claim is
borrowed from acquisition through copying and rendering, then released
against the same word. A same-CPU nested reader that fails to claim skips
the snapshot. The compiled caller policy and closed reader adapters tie
the claim location to the same CPU authority used for the scratch and
observed copies. This remains a trusted exception-context CPU residence
premise. Existing UART output ordering is independent of storage ownership.

The linked kernels use the same bounded boot workload as public
4db620758. The ELF accounting and static reader frames are:

| Quantity | QEMU baseline | QEMU staged | RPi5 baseline | RPi5 staged |
|---|---:|---:|---:|---:|
| Normal ELF text (B) | 932596 | 934476 | 4324924 | 4326812 |
| Normal ELF data (B) | 4664 | 4672 | 5640 | 5648 |
| Normal ELF BSS (B) | 1343488 | 1351680 | 1839104 | 1847296 |
| Normal copy frame (B) | 16 | 16 | 16 | 16 |
| Debug copy frame (B) | 32 | 48 | 32 | 48 |
| Normal own-report wrapper frame (B) | 16 | 48 | 16 | 48 |
| Debug own-report wrapper frame (B) | 32 | 48 | 32 | 48 |

The new symbol is 8320 bytes on each target. Section BSS grows by 8192
bytes because the linker absorbs the remaining 128 bytes in alignment.
The first usable RAM addresses remain 0x40230000 and 0x7e8000. The user
payload and raw and packed ext2 images are byte-identical. The separate
diagnostic trace reader's own 112-byte normal and 208-byte debug frames
are unchanged. The spill-only alternative measured 1968/1984 bytes for the
crash copy frame. Preallocation removes that pressure from the active stack;
these per-function measurements do not establish arbitrary entry headroom
for the entire debug or crash path.

The compiler regression checks the generated stage and destination updates
on both targets and rejects shared scratch roots. In a native diagnostic
control, the source marker changed immediately before the second load.
Both ordinary and explicit-staging copies returned zero and retained the
old destination sequence, scalar and array byte. The maintained native
fixture checks initial-zero and success, and shows that touched scratch
cannot be read using a previous publication marker. The two linked ARM
copy bodies have the payload-load barrier immediately before the second
acquire load. The existing concurrent QEMU oops mode uses the real renderer
to exercise a local Busy return, then copies successfully while the peer claim
and its staged sentinel remain intact. It restores the planted state and
still requires both ordinary fault reports in order.

Retain the independent workspaces while this diagnostic capacity is useful.
Revisit the accounting when CPU count, snapshot layout, exception stack
layout, or retained image requirements change.
