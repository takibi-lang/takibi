#!/usr/bin/env bash
# Refuse to run a lane against a kernel older than its own sources.
#
# Found the hard way on 2026-09-10. `make kernelbuild` builds the ordinary and
# RPi5 kernels; the oops, DDB and alloc-rollback lanes run
# `kernel-debug.elf`, which only `kernelbuild-check` produces. Running one of
# those lane scripts DIRECTLY -- which is what a person does while debugging
# one -- therefore tests whatever debug kernel was last built.
#
# It cost four runs and a wrong conclusion: the change under test was absent
# from the binary, so a peer's atomics looked incoherent and the design was
# blamed for the build. Nothing said anything; every lane was green about a
# kernel nobody had asked for.
#
# `make` gets this right through the dependency graph. This is for the person
# who bypassed make, and it says which target to run rather than only that
# something is wrong.
#
# The source set is the kernel's use closure, not a directory tree (GitHub
# issue #1949): scripts/kernel_elf_sources.py walks the link rule's recorded
# inputs (<elf>.inputs, Makefile's record_inputs) and every Takibi object's
# compiler deps.d. Searching kernel/ and lib/ with per-arch and per-platform
# pruning (#1590, #1841, #1827, #1942) let a riscv-only file refuse arm64 lanes
# (D2838) and hid the kernel/platform/rpi5 files the QEMU kernel imports.
# The optional third argument names the repo root; only the controls pass it.
kernel_elf_refuse_stale() {
    local elf="$1"
    local label="${2:-$(basename "$elf")}"
    local repo_root="${3:-}"
    if [ -z "$repo_root" ]; then
        repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    fi
    if [ ! -f "$elf" ]; then
        echo "error: $label does not exist. Build it with" \
             "\`make kernelbuild-check\`." >&2
        return 1
    fi
    local newer status=0
    newer="$(python3 "$(dirname "${BASH_SOURCE[0]}")/kernel_elf_sources.py" \
        "$repo_root" "$elf")" || status=$?
    if [ "$status" -eq 2 ]; then
        echo "error: $label has no recorded link inputs ($elf.inputs), so" \
             "its sources are unknown; it was built before GitHub issue" \
             "#1949 or by a rule without record_inputs. Build it with" \
             "\`make kernelbuild-check\`." >&2
        return 1
    elif [ "$status" -eq 3 ]; then
        echo "error: $label links ${newer#$repo_root/}, which has no recorded" \
             "inputs and no deps.d, so its sources are unknown (GitHub issue" \
             "#1949). Build it with \`make kernelbuild-check\`." >&2
        return 1
    elif [ "$status" -ne 0 ]; then
        echo "error: could not compute the sources of $label." >&2
        return 1
    fi
    if [ -n "$newer" ]; then
        echo "error: $label is older than ${newer#$repo_root/}, so this lane" \
             "would test a kernel that does not contain the change under" \
             "test. Build it with \`make kernelbuild-check\` -- \`make" \
             "kernelbuild\` does not produce the debug kernels these lanes" \
             "run." >&2
        return 1
    fi
    return 0
}

# The load runner owns a private directory for this boot. Copy before launch
# so both the loader and the report refer to a stable file after a rebuild.
kernel_elf_snapshot_for_load() {
    local elf="$1" directory="$2"
    cp -- "$elf" "$directory/kernel.elf" || return
    printf '%s\n' "$elf" > "$directory/source" || return
    printf '%s\n' "$directory/kernel.elf"
}
