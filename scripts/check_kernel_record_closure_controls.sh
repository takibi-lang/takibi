#!/usr/bin/env bash
# Controls for GitHub issue #1963: a kernel build output without an input
# record is rebuilt (mk/kernel_records.mk), and the closure check
# (scripts/buildcheck_kernel_elf_closure.py) refuses a kernel ELF whose use
# closure reaches an output with no record.
#
# Objects built before #1949's record_inputs had no record; make did not
# rebuild them (they were newer than their sources), so the freshness guard
# refused every link that reached them.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cases=0
claim() { cases=$((cases + 1)); }
fail() { echo "FAIL kernel-record-closure control: $*" >&2; exit 1; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
tree="$tmp_dir/tree"
mkdir -p "$tree/kernel/boot" "$tree/kernel/build/qemu/main.o.facts" "$tree/kernel/build/user"

# A tiny build that includes the real mk/kernel_records.mk: one assembled
# object with a recording recipe, newer than its source.
cat >"$tree/Makefile" <<'MK'
.PHONY: FORCE
FORCE:
include mk/kernel_records.mk
kernel/build/qemu/entry.o: kernel/boot/entry.S
	cp $< $@
	printf '%s\n' $^ >$@.inputs
MK
mkdir -p "$tree/mk"
cp "$repo_root/mk/kernel_records.mk" "$tree/mk/kernel_records.mk"
: >"$tree/kernel/boot/entry.S"; touch -d '2001-01-01' "$tree/kernel/boot/entry.S"
: >"$tree/kernel/build/qemu/entry.o"; touch -d '2002-01-01' "$tree/kernel/build/qemu/entry.o"

rebuilds() { grep -q 'cp kernel/boot/entry.S' <<<"$(make -s -n -C "$tree" kernel/build/qemu/entry.o 2>&1)"; }
# Planted object newer than its source, no record: rebuilt.
rebuilds && claim || fail "an object without an input record was not rebuilt"
# With a record it is up to date.
printf '%s\n' kernel/boot/entry.S >"$tree/kernel/build/qemu/entry.o.inputs"
rebuilds && fail "an object with its input record was rebuilt" || claim
# A Takibi object's compiler deps.d counts as its record.
rm "$tree/kernel/build/qemu/entry.o.inputs"
mkdir -p "$tree/kernel/build/qemu/entry.o.facts"
: >"$tree/kernel/build/qemu/entry.o.facts/deps.d"
rebuilds && fail "an object with a compiler deps.d was rebuilt" || claim
rm -r "$tree/kernel/build/qemu/entry.o.facts"
# A user-payload ELF under kernel/build/user is covered too.
: >"$tree/kernel/build/user/payload.elf"
grep -q '^kernel/build/user/payload.elf: FORCE' <<<"$(make -s -n -C "$tree" -p 2>/dev/null || true)" \
    && claim || fail "an unrecorded user payload ELF was not forced"

# The closure check: a complete closure passes, an unrecorded ELF or an
# unrecorded object reached from an ELF is refused and named.
check() { python3 "$repo_root/scripts/buildcheck_kernel_elf_closure.py" "$tree" "$@"; }
printf '%s\n' kernel/boot/entry.S >"$tree/kernel/build/qemu/entry.o.inputs"
: >"$tree/kernel/build/qemu/main.o"
printf 'kernel/build/qemu/main.o: kernel/boot/entry.S\n' >"$tree/kernel/build/qemu/main.o.facts/deps.d"
elf="$tree/kernel/build/qemu/kernel.elf"
: >"$elf"
printf '%s\n' kernel/build/qemu/entry.o kernel/build/qemu/main.o >"$elf.inputs"
check kernel/build/qemu/kernel.elf >/dev/null 2>&1 && claim || fail "a complete closure was refused"
# Completeness, not freshness: a source newer than the ELF is not this check's refusal.
touch "$tree/kernel/boot/entry.S"; touch -d '2000-01-01' "$elf"
check kernel/build/qemu/kernel.elf >/dev/null 2>&1 && claim || fail "a stale but complete closure was refused"
: >"$tree/kernel/build/qemu/planted.elf"
out="$(check kernel/build/qemu/kernel.elf kernel/build/qemu/planted.elf 2>&1)" \
    && fail "an ELF without an input record was accepted" || claim
grep -q "planted.elf" <<<"$out" && claim || fail "the refusal did not name the ELF: $out"
: >"$tree/kernel/build/qemu/opaque.o"
printf '%s\n' kernel/build/qemu/opaque.o >>"$elf.inputs"
out="$(check kernel/build/qemu/kernel.elf 2>&1)" \
    && fail "an ELF reaching an unrecorded object was accepted" || claim
grep -q "opaque.o" <<<"$out" && claim || fail "the refusal did not name the object: $out"

echo "PASS kernel-record-closure controls: $cases claims -- a kernel output without an input record is rebuilt, and an unrecorded kernel ELF or object in a kernel's closure is refused by name"
