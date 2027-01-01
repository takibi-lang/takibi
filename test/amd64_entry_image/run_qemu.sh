#!/usr/bin/env bash
# Run the freestanding AMD64 entry image (GitHub issue #2698) under QEMU and
# judge what it prints: the traps and six system calls in order, the #DB and
# #GP of the windows around swapgs (#2761) among them, a second trap on each
# IST stack that is in use (#2819), a second NMI that runs after the first
# (#2830), the traps of the program of a process's user window (#2803), then
# PASS, and exit status 33 (isa-debug-exit of 0x10).
set -euo pipefail
image=$1
dir=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$dir/../.." && pwd)
log=${image%.elf}.log

. "$root/scripts/vcpu_lease.sh"
resource_lease_vcpu_acquire 1

status=0
TAKIBI_QEMU_ARCH=x86_64 timeout 60 "$root/scripts/qemu.sh" \
    -machine q35 -m 128 -display none -monitor none -serial stdio -no-reboot \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -kernel "$image" </dev/null >"$log" 2>&1 || status=$?

if [ "$status" -ne 33 ] \
    || ! diff -u "$dir/expected.txt" \
        <(tr -d '\r' <"$log" | grep -E '^(trap |amd64 entry:)'); then
    echo "FAIL amd64-entry-qemu: QEMU exit status $status, log $log" >&2
    exit 1
fi
echo "PASS amd64-entry-qemu"
