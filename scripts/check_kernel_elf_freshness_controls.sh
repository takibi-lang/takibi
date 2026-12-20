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

# A kernel newer than every source is accepted. `find -newer` compares against
# the real tree, so the fixture only has to be newer than all of it.
fresh="$tmp_dir/fresh.elf"
: >"$fresh"
kernel_elf_refuse_stale "$fresh" "fresh kernel" 2>/dev/null \
    && claim || fail "a kernel newer than every source was refused"

# A kernel older than the sources is refused, and the message names the target
# that builds it -- the whole point, since `make kernelbuild` does not.
stale="$tmp_dir/stale.elf"
: >"$stale"
touch -d '2000-01-01' "$stale"
message="$(kernel_elf_refuse_stale "$stale" "stale kernel" 2>&1 || true)"
kernel_elf_refuse_stale "$stale" "stale kernel" 2>/dev/null \
    && fail "a kernel older than the sources was accepted" || claim
grep -q "kernelbuild-check" <<<"$message" \
    && claim || fail "the refusal did not name the target that builds it: $message"
grep -q "stale kernel" <<<"$message" \
    && claim || fail "the refusal did not name the kernel: $message"

# A kernel that does not exist at all is refused rather than treated as fresh:
# `find -newer` against a missing file matches nothing, which would otherwise
# read exactly like an up-to-date build.
kernel_elf_refuse_stale "$tmp_dir/absent.elf" "absent kernel" 2>/dev/null \
    && fail "a kernel that does not exist was accepted" || claim

# GitHub issue #1590: generated output under kernel/build is not a source.
# A fabricated tree: an old source, a kernel built after it, then a newer
# generated .S under kernel/build. The kernel must still count as fresh;
# touching a real source afterwards must still make it stale.
tree="$tmp_dir/tree"
mkdir -p "$tree/kernel/mm" "$tree/kernel/build/riscv32_bare/hang" "$tree/lib"
: >"$tree/kernel/mm/source.tkb"
touch -d '2001-01-01' "$tree/kernel/mm/source.tkb"
built="$tmp_dir/built.elf"
: >"$built"
touch -d '2002-01-01' "$built"
: >"$tree/kernel/build/riscv32_bare/hang/planted_start.S"
kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
    && claim || fail "a generated .S under kernel/build made the kernel stale"
: >"$tree/kernel/mm/source.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$tree" 2>/dev/null \
    && fail "a source newer than the kernel was accepted beside kernel/build" || claim

# GitHub issue #1841: another arch's source is not this kernel's source.
# A newer kernel/arch/riscv source leaves an arm64 kernel fresh; a newer
# kernel/arch/arm64 source still makes it stale.
arch_tree="$tmp_dir/arch_tree"
mkdir -p "$arch_tree/kernel/arch/arm64/mm" "$arch_tree/kernel/arch/riscv/mm" "$arch_tree/lib"
: >"$arch_tree/kernel/arch/arm64/mm/mmu.tkb"
touch -d '2001-01-01' "$arch_tree/kernel/arch/arm64/mm/mmu.tkb"
: >"$arch_tree/kernel/arch/riscv/mm/mmu.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$arch_tree" arm64 2>/dev/null \
    && claim || fail "a newer riscv source made an arm64 kernel stale"
kernel_elf_refuse_stale "$built" "built kernel" "$arch_tree" riscv 2>/dev/null \
    && fail "a newer riscv source was accepted for a riscv kernel" || claim
: >"$arch_tree/kernel/arch/arm64/mm/mmu.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$arch_tree" arm64 2>/dev/null \
    && fail "a newer arm64 source was accepted for an arm64 kernel" || claim

# GitHub issue #1942: a riscv32 test program is not an arm64 kernel's source.
tests_tree="$tmp_dir/tests_tree"
mkdir -p "$tests_tree/kernel/tests/riscv32_bare" "$tests_tree/kernel/tests/qemu" "$tests_tree/lib"
: >"$tests_tree/kernel/tests/qemu/probe.tkb"
touch -d '2001-01-01' "$tests_tree/kernel/tests/qemu/probe.tkb"
: >"$tests_tree/kernel/tests/riscv32_bare/console_test.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$tests_tree" arm64 2>/dev/null \
    && claim || fail "a newer riscv32 test program made an arm64 kernel stale"
kernel_elf_refuse_stale "$built" "built kernel" "$tests_tree" riscv 2>/dev/null \
    && fail "a newer riscv32 test program was accepted for a riscv kernel" || claim
: >"$tests_tree/kernel/tests/qemu/probe.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$tests_tree" arm64 2>/dev/null \
    && fail "a newer arm64 test source was accepted for an arm64 kernel" || claim

# GitHub issue #1827: another platform's source is not this kernel's source.
plat_tree="$tmp_dir/plat_tree"
mkdir -p "$plat_tree/kernel/platform/qemu" "$plat_tree/kernel/platform/rpi5" "$plat_tree/lib"
: >"$plat_tree/kernel/platform/qemu/init.tkb"
touch -d '2001-01-01' "$plat_tree/kernel/platform/qemu/init.tkb"
: >"$plat_tree/kernel/platform/rpi5/fan.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$plat_tree" arm64 qemu 2>/dev/null \
    && claim || fail "a newer rpi5 source made a qemu kernel stale"
kernel_elf_refuse_stale "$built" "built kernel" "$plat_tree" arm64 rpi5 2>/dev/null \
    && fail "a newer rpi5 source was accepted for an rpi5 kernel" || claim
: >"$plat_tree/kernel/platform/qemu/init.tkb"
kernel_elf_refuse_stale "$built" "built kernel" "$plat_tree" arm64 qemu 2>/dev/null \
    && fail "a newer qemu source was accepted for a qemu kernel" || claim

echo "PASS kernel-elf-freshness controls: $cases claims -- a fresh kernel is accepted, a stale one is refused with the target that builds it named, a missing one is refused rather than read as up to date, and generated output under kernel/build, another arch's or platform's tree and (for arm64) the riscv32 test programs are not sources"
