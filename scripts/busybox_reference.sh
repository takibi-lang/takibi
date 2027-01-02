#!/usr/bin/env bash
# Run the maintained pinned BusyBox ash on Linux: the AArch64 binary under
# QEMU userspace emulation, or with --x86-64 the x86_64 binary natively.
# An on-demand reference for fixtures, outside all build and test lanes.
set -euo pipefail

reference_arch=aarch64
if [[ "${1:-}" == --x86-64 ]]; then
    reference_arch=x86_64
    shift
fi
if [[ "$#" -ne 1 ]]; then
    echo "usage: busybox_reference.sh [--x86-64] SCRIPT" >&2
    exit 2
fi
if [[ ! -f "$1" || ! -r "$1" ]]; then
    echo "error: SCRIPT must be a readable regular file: $1" >&2
    exit 2
fi
reference_script="$1"
if [[ "$reference_script" != /* ]]; then
    reference_script="$PWD/$reference_script"
fi
reference_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
reference_command=()
if [[ "$reference_arch" == x86_64 ]]; then
    reference_target=kernel/build/user/x86_64/busybox-static
    if [[ "$(uname -m)" != x86_64 ]]; then
        echo "error: --x86-64 runs the binary natively and needs an x86_64 host" >&2
        exit 2
    fi
else
    reference_target=kernel/build/user/busybox-static
    if command -v qemu-aarch64 >/dev/null 2>&1; then
        reference_command=(qemu-aarch64)
    elif command -v qemu-aarch64-static >/dev/null 2>&1; then
        reference_command=(qemu-aarch64-static)
    else
        echo "error: install qemu-user (or qemu-user-static) to run this reference" >&2
        exit 127
    fi
fi
reference_busybox="$reference_root/$reference_target"
if [[ ! -x "$reference_busybox" ]]; then
    echo "error: build the pinned binary with make $reference_target" >&2
    exit 2
fi
reference_command+=("$reference_busybox")

reference_status=0
# No core file in the caller's directory (#1386).
ulimit -c 0
"${reference_command[@]}" ash "$reference_script" || reference_status=$?
printf 'busybox reference: exit status %s\n' "$reference_status" >&2
exit "$reference_status"
