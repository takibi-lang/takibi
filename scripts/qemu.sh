#!/usr/bin/env bash
# Every maintained runner starts QEMU through this, never qemu-system-aarch64
# directly (scripts/check_qemu_vcpu_lease.py enforces it). It refuses a guest
# whose `-smp` exceeds the vCPUs leased by its runner, so a runner that forgot
# to take the lease fails at once instead of oversubscribing the host
# (scripts/vcpu_lease.sh, GitHub issue #719). Without `-smp`, QEMU's
# virt machine has one vCPU.
set -euo pipefail

smp=1
prev=
for arg in "$@"; do
    if [ "$prev" = "-smp" ]; then
        smp="${arg%%,*}"
        smp="${smp#cpus=}"
    fi
    prev="$arg"
done

. "$(dirname "$0")/vcpu_lease.sh"
held="$(resource_lease_vcpu_held)"
if [ "$held" -lt "$smp" ]; then
    echo "error: QEMU with -smp $smp, but its runner leased $held vCPUs." >&2
    echo "       Take the lease before any timing starts:" \
         "resource_lease_vcpu_acquire in bash, scripts/vcpu_lease_run.sh otherwise." >&2
    exit 1
fi
# One lane chain per worktree (GitHub issue #1433, scripts/qemu_lane_owner.sh).
. "$(dirname "$0")/qemu_lane_owner.sh"
qemu_lane_owner_claim || exit 1
# The kernel's virtio drivers speak only the modern virtio-mmio transport
# (Version 2), and QEMU's virt machine defaults to the legacy one, so every
# guest gets the modern one here rather than from each runner (GitHub issue
# #740).
# GitHub issue #1553: TAKIBI_QEMU_ARCH=riscv32 starts the bare-metal riscv32
# programs' guest under the same lease and lane-owner rules, and
# TAKIBI_QEMU_ARCH=x86_64 an AMD64 guest (#2698), which has no virtio-mmio.
# GitHub issue #1946: without transparent huge pages, whose compaction inside
# a page fault stops a vCPU for hundreds of milliseconds of guest time.
no_thp="$(dirname "$0")/exec_without_thp.py"
case "${TAKIBI_QEMU_ARCH:-aarch64}" in
    aarch64) exec python3 "$no_thp" qemu-system-aarch64 -global virtio-mmio.force-legacy=false "$@" ;;
    riscv32) exec python3 "$no_thp" qemu-system-riscv32 -global virtio-mmio.force-legacy=false "$@" ;;
    x86_64) exec python3 "$no_thp" qemu-system-x86_64 "$@" ;;
    *) echo "error: TAKIBI_QEMU_ARCH=${TAKIBI_QEMU_ARCH} is not aarch64, riscv32 or x86_64" >&2
       exit 2 ;;
esac
