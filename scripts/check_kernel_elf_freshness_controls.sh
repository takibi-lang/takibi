#!/usr/bin/env bash
# Controls for the stale-kernel guard (GitHub issue #526's sibling problem:
# a lane that is green about a binary nobody asked for).
#
# The guard exists because a person debugging a lane runs its script directly
# and bypasses make's dependency graph. So the control runs the guard
# directly too, against a fabricated tree, rather than through a lane.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/kernel_elf_freshness.sh
. "$repo_root/scripts/kernel_elf_freshness.sh"

cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL kernel-elf-freshness control: $*" >&2; exit 1; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# A kernel that does not exist at all is refused rather than treated as fresh:
# `find -newer` against a missing file matches nothing, which would otherwise
# read exactly like an up-to-date build.
kernel_elf_refuse_stale "$tmp_dir/absent.elf" "absent kernel" 2>/dev/null \
    && fail "a kernel that does not exist was accepted" || claim

# GitHub issue #1949 (D2838, #1841, #1827, #1590): the source set is the
# kernel's use closure -- the link rule's recorded inputs (<elf>.inputs) and
# each Takibi object's compiler deps.d (<object>.facts/deps.d), recursively --
# not a directory tree. A fabricated build: an arm64 kernel linked from one
# Takibi object and one assembled object, beside a riscv tree, an rpi5 tree
# the kernel does not use, an rpi5 file it does use, and generated output.
tree="$tmp_dir/tree"
mkdir -p "$tree/kernel/arch/arm64/mm" "$tree/kernel/arch/arm64/boot" \
    "$tree/kernel/arch/riscv/mm" "$tree/kernel/platform/qemu" \
    "$tree/kernel/platform/rpi5" "$tree/kernel/build/qemu/main.o.facts" \
    "$tree/kernel/build/riscv32_bare/hang" "$tree/lib"
for f in kernel/arch/arm64/mm/mmu.tkb kernel/arch/arm64/boot/entry.S \
         kernel/arch/arm64/boot/link.ld kernel/platform/qemu/init.tkb \
         kernel/platform/rpi5/shared_desc.tkb kernel/platform/rpi5/fan.tkb \
         kernel/arch/riscv/mm/mmu.tkb kernel/build/qemu/main.o \
         kernel/build/qemu/entry.o; do
    : >"$tree/$f"; touch -d '2001-01-01' "$tree/$f"
done
printf '%s\n' kernel/arch/arm64/boot/entry.S >"$tree/kernel/build/qemu/entry.o.inputs"
printf 'kernel/build/qemu/main.o: kernel/arch/arm64/mm/mmu.tkb kernel/platform/qemu/init.tkb \\\n kernel/platform/rpi5/shared_desc.tkb\nkernel/arch/arm64/mm/mmu.tkb:\n' \
    >"$tree/kernel/build/qemu/main.o.facts/deps.d"
built="$tree/kernel/build/qemu/kernel.elf"
: >"$built"; touch -d '2002-01-01' "$built"
printf '%s\n' kernel/build/qemu/entry.o kernel/build/qemu/main.o \
    kernel/arch/arm64/boot/link.ld >"$built.inputs"
fresh_after() { # <path> <what>: touching <path> must leave the kernel fresh
    : >"$tree/$1"
    kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
        && claim || fail "$2 made the kernel stale"
}
stale_after() { # <path> <what>: touching <path> must make the kernel stale
    : >"$tree/$1"
    local out
    out="$(kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>&1)" \
        && fail "$2 was accepted" || claim
    grep -q "$1" <<<"$out" && claim || fail "the refusal did not name $1: $out"
    grep -q "kernelbuild-check" <<<"$out" && claim || fail "the refusal did not name the target that builds it: $out"
    grep -q "built kernel" <<<"$out" && claim || fail "the refusal did not name the kernel: $out"
    touch -d '2001-01-01' "$tree/$1"
}
# An embedded user payload: main.o's recorded inputs name the image, whose
# inputs name the payload ELF, whose inputs name its object, whose deps.d
# names the payload source -- the closure follows every hop.
mkdir -p "$tree/kernel/build/user/payload.o.facts" "$tree/kernel/user"
for f in kernel/build/user/ext2.img kernel/build/user/payload.elf \
         kernel/build/user/payload.o kernel/user/payload.tkb; do
    : >"$tree/$f"; touch -d '2001-01-01' "$tree/$f"
done
printf '%s\n' kernel/build/user/ext2.img >"$tree/kernel/build/qemu/main.o.inputs"
printf '%s\n' kernel/build/user/payload.elf >"$tree/kernel/build/user/ext2.img.inputs"
printf '%s\n' kernel/build/user/payload.o >"$tree/kernel/build/user/payload.elf.inputs"
printf 'kernel/build/user/payload.o: kernel/user/payload.tkb\n' \
    >"$tree/kernel/build/user/payload.o.facts/deps.d"
kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
    && claim || fail "a kernel newer than its whole closure was refused"
fresh_after kernel/build/riscv32_bare/hang/planted_start.S "a generated .S under kernel/build (#1590)"
fresh_after kernel/arch/riscv/mm/mmu.tkb "a riscv-only edit (#1841, D2838)"
fresh_after kernel/platform/rpi5/fan.tkb "an rpi5 file the kernel does not import (#1827)"
mkdir -p "$tree/kernel/tests/riscv32_bare"
fresh_after kernel/tests/riscv32_bare/console_test.tkb "a riscv32 test program (#1942)"
stale_after kernel/platform/rpi5/shared_desc.tkb "an rpi5 file the kernel imports"
stale_after kernel/arch/arm64/mm/mmu.tkb "an arm64 dependency edit"
stale_after kernel/arch/arm64/boot/entry.S "an edit to an assembled input"
stale_after kernel/arch/arm64/boot/link.ld "a linker-script edit"
stale_after kernel/build/qemu/main.o "an object rebuilt but not relinked"
stale_after kernel/user/payload.tkb "an embedded user payload source edit"

# GitHub issue #1949 land: a lane-patched copy records the kernel it was
# copied from, so it is checked through that kernel's closure.
patched="$tree/patched.elf"
: >"$patched"; touch -d '2003-01-01' "$patched"
printf '%s\n' "$built" >"$patched.inputs"
kernel_elf_refuse_stale "$patched" "patched kernel" "$tree" 2>/dev/null \
    && claim || fail "a fresh patched copy was refused"
: >"$tree/kernel/arch/arm64/mm/mmu.tkb"
kernel_elf_refuse_stale "$patched" "patched kernel" "$tree" 2>/dev/null \
    && fail "a patched copy of a stale kernel was accepted" || claim
touch -d '2001-01-01' "$tree/kernel/arch/arm64/mm/mmu.tkb"
# A reached object with neither recorded inputs nor deps.d fails closed.
: >"$tree/kernel/build/qemu/opaque.o"; touch -d '2001-01-01' "$tree/kernel/build/qemu/opaque.o"
cp "$built.inputs" "$tmp_dir/saved.inputs"
printf '%s\n' kernel/build/qemu/opaque.o >>"$built.inputs"
out="$(kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>&1)" \
    && fail "an object with unknown inputs was accepted" || claim
grep -q "opaque.o" <<<"$out" && claim || fail "the unknown-inputs refusal did not name the object: $out"
cp "$tmp_dir/saved.inputs" "$built.inputs"

# make deletes intermediate objects: a missing object whose records remain
# is judged through them; one without records is stale.
mv "$tree/kernel/build/qemu/entry.o" "$tmp_dir/entry.o.saved"
kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
    && claim || fail "a deleted intermediate object with its records was refused"
mv "$tree/kernel/build/qemu/entry.o.inputs" "$tmp_dir/entry.inputs.saved"
kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
    && fail "a missing object with no records was accepted" || claim
mv "$tmp_dir/entry.inputs.saved" "$tree/kernel/build/qemu/entry.o.inputs"
mv "$tmp_dir/entry.o.saved" "$tree/kernel/build/qemu/entry.o"

# A kernel without recorded inputs (built before #1949) is refused rather
# than read as fresh: no closure means nothing to compare.
rm "$built.inputs"
out="$(kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>&1)" \
    && fail "a kernel with no recorded inputs was accepted" || claim
grep -q "kernelbuild-check" <<<"$out" && claim || fail "no-inputs refusal named no target: $out"

echo "PASS kernel-elf-freshness controls: $cases claims -- a fresh kernel is accepted, a stale one is refused with the target that builds it named, a missing one is refused rather than read as up to date, and the source set is the kernel's use closure (recorded inputs and compiler deps.d), so another arch's tree, an unused platform file and generated output are not sources while an imported file of any tree is"
