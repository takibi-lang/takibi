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
# kernel/build is build OUTPUT, not source, and is never searched (GitHub
# issue #1590): the riscv32 bare-metal controls write planted .S files
# there, and treating them as sources refused every QEMU lane after them
# even straight after `make kernelbuild-check`. The optional third argument
# names the tree to search; only the controls pass it.
#
# Another arch's tree is not a source either (GitHub issue #1841): every lane
# runs an arm64 kernel, and a riscv-only edit under kernel/arch/riscv refused
# every QEMU lane even straight after `make kernelbuild-check`, because make
# rightly rebuilt nothing. The optional fourth argument names the kernel's
# arch; every kernel/arch/<other> is pruned, and for a non-riscv kernel
# so is every kernel/tests/riscv32_* (GitHub issue #1942).
#
# Another platform's tree is not a source either (GitHub issue #1827): an
# RPi5-only edit under kernel/platform/rpi5 refused kernelcheck-qemu-main
# straight after `make kernelbuild-check`, the same shape as #1841. The
# optional fifth argument names the kernel's platform; by default it is
# rpi5 for a kernel under kernel/build/rpi5/ and qemu otherwise, and every
# kernel/platform/<other> is pruned.
kernel_elf_refuse_stale() {
    local elf="$1"
    local label="${2:-$(basename "$elf")}"
    local repo_root="${3:-}"
    local arch="${4:-arm64}"
    local platform="${5:-}"
    if [ -z "$platform" ]; then
        case "$elf" in
            */kernel/build/rpi5/*) platform=rpi5 ;;
            *) platform=qemu ;;
        esac
    fi
    if [ -z "$repo_root" ]; then
        repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    fi
    if [ ! -f "$elf" ]; then
        echo "error: $label does not exist. Build it with" \
             "\`make kernelbuild-check\`." >&2
        return 1
    fi
    # The riscv32 test programs (kernel/tests/riscv32_*) are not an arm64
    # kernel's sources either (GitHub issue #1942: a console_test.tkb edit
    # refused kernelcheck-qemu-main straight after kernelbuild-check).
    local riscv_tests_prune="-false"
    [ "$arch" = riscv ] || riscv_tests_prune="-prune"
    local newer
    newer="$(find "$repo_root/kernel" "$repo_root/lib" \
        -path "$repo_root/kernel/build" -prune -o \
        \( -path "$repo_root/kernel/arch/*" ! -path "$repo_root/kernel/arch/*/*" \
           ! -path "$repo_root/kernel/arch/$arch" -prune \) -o \
        \( -path "$repo_root/kernel/platform/*" ! -path "$repo_root/kernel/platform/*/*" \
           ! -path "$repo_root/kernel/platform/$platform" -prune \) -o \
        \( -path "$repo_root/kernel/tests/riscv32_*" ! -path "$repo_root/kernel/tests/riscv32_*/*" \
           $riscv_tests_prune \) -o \
        \( -name '*.tkb' -o -name '*.S' -o -name '*.ld' \) \
        -newer "$elf" -print -quit 2>/dev/null)"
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
