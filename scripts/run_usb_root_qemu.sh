#!/usr/bin/env bash
# qemu-tick-window: host-ceiling verdict from UART lines or breakpoints under a host ceiling, no guest-tick count (#1876)
# GitHub issue #1657: exercise the RPi5 Linux reference's `usb-root`
# inspect / restore / run against an emulated USB disk before the maintainer's
# measurement day (#1158, decision D51), with no board and no power cycle.
#
# The guest boots the exact RPi5 RAM init archive that make
# linux-reference-rpi5 builds. The pinned RPi5 firmware kernel has
# usb-storage built in but no generic PCI host, so it sees no USB controller
# on QEMU virt; the mainline kernel of make linux-reference-qemu drives
# QEMU's xHCI and loads usb-storage from the matching, SHA-256-pinned Ubuntu
# modules package. A second cpio, appended after the archive, adds only that
# module, this test's PID 1 (rdinit) and /linux-release naming the mainline
# release, which `usb-root run` checks in place of the RPi5 one. The
# usb-root script itself and the pristine fixture are the archive's bytes.
#
# The disk starts with the fixture corrupted at 3 MiB and a known pattern
# beyond 8 MiB. Controls, in order:
#   restore naming the wrong USB serial fails and writes nothing,
#   inspect reports the corrupted prefix digest,
#   restore writes and reads back the pristine digest,
#   inspect then reports the pristine digest and the files verify,
#   the guest corrupts the prefix again, and run rewrites it, runs all five
#   load phases briefly (each must pass: the 2026-12-12 board run met exec
#   ENOSPC and a hackbench crash, #1158 D68), and restores it,
#   the reporter imports the whole session (inspect and restore before the
#   run) as a Linux transcript; the console keeps the default loglevel, so
#   usb-root itself must keep kernel messages out of its receipt lines,
# and after power-off the host finds the pristine prefix and the tail
# unchanged.
#
# Usage: scripts/run_usb_root_qemu.sh RPI5_LINUX_DIR LOAD_LINUX_DIR
# Run it holding four vCPUs (scripts/vcpu_lease_run.sh), as make
# usb-root-qemu-check does.
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "usage: $0 RPI5_LINUX_DIR LOAD_LINUX_DIR" >&2
    exit 2
fi
rpi5=$(realpath "$1")
mainline=$(realpath "$2")
script_dir=$(dirname "$(realpath "$0")")
cache=${TAKIBI_LOAD_LINUX_CACHE:-$HOME/.takibi-sessions/cache/load-linux}

release=6.12.0-061200-generic
deb=linux-modules-${release}_6.12.0-061200.202411220723_arm64.deb
url=https://kernel.ubuntu.com/mainline/v6.12/arm64/$deb
sha=1dfd453bae8a7e8dec96d4bd9733c62ba6d247d89b52936d83a143d8aa37f84b
# QEMU's usb-storage device identity.
usb_id=46f4:0001
serial=TAKIBI1657
sectors=32768

fail() {
    echo "FAIL usb-root-qemu: $*" >&2
    exit 1
}

mkdir -p "$cache"
if [ ! -f "$cache/$deb" ]; then
    echo "[usb-root-qemu] fetching $url" >&2
    curl -sSfL -o "$cache/$deb.tmp" "$url"
    mv "$cache/$deb.tmp" "$cache/$deb"
fi
echo "$sha  $cache/$deb" | sha256sum -c --quiet - ||
    fail "$deb does not match its pinned SHA-256"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fixture=$work/fixture.img
# The pristine fixture as the archive carries it.
(cd "$work" && cpio -i --quiet fixture.img.gz fixture.sha256 <"$rpi5/initramfs.cpio")
gzip -dc "$work/fixture.img.gz" >"$fixture"
pristine=$(sha256sum "$fixture" | cut -d ' ' -f 1)
[ "$pristine" = "$(cat "$work/fixture.sha256")" ] || fail "archive fixture differs from its hash"

overlay=$work/overlay
mkdir -p "$overlay"
dpkg-deb --fsys-tarfile "$cache/$deb" |
    tar -x -O "./lib/modules/$release/kernel/drivers/usb/storage/usb-storage.ko.zst" \
        >"$overlay/usb-storage.ko.zst"
printf '%s\n' "$release" >"$overlay/linux-release"
cat >"$overlay/usb-root-qemu" <<EOF
#!/bin/sh
export PATH=/bin
busybox mount -t devtmpfs devtmpfs /dev
busybox mount -t proc proc /proc
busybox mount -t sysfs sysfs /sys
busybox insmod /usb-storage.ko.zst || echo "usb-root-qemu: insmod failed"
tries=0
while [ ! -b /dev/sda ] && [ "\$tries" -lt 100 ]; do
    busybox sleep 0.2
    tries=\$((tries + 1))
done
step() {
    name=\$1
    shift
    echo "usb-root-qemu: begin \$name"
    "\$@"
    echo "usb-root-qemu: end \$name exit=\$?"
}
step wrong-serial usb-root restore sda $usb_id WRONG$serial $sectors
step inspect-corrupt usb-root inspect sda $usb_id $serial $sectors
step restore usb-root restore sda $usb_id $serial $sectors
step inspect-pristine usb-root inspect sda $usb_id $serial $sectors
busybox dd if=/dev/zero of=/dev/sda bs=4096 seek=768 count=1 conv=notrunc,fsync 2>/dev/null
busybox sync
echo 3 >/proc/sys/vm/drop_caches
step run usb-root run sda $usb_id $serial $sectors 1 4 1 xargs fork exec pipe hackbench
echo "usb-root-qemu: done"
busybox poweroff -f
EOF
chmod 755 "$overlay/usb-root-qemu"
find "$overlay" -exec touch -h -d @1700000000 {} +
(cd "$overlay" && find . -print0 | sort -z |
    cpio --null -o -H newc -R 0:0 --reproducible --quiet) >"$work/overlay.cpio"
cat "$rpi5/initramfs.cpio" "$work/overlay.cpio" >"$work/initramfs.cpio"

disk=$work/disk.img
cp "$fixture" "$disk"
head -c 4096 /dev/zero | tr '\0' '\245' |
    dd of="$disk" bs=4096 seek=768 conv=notrunc status=none
corrupt=$(head -c 8388608 "$disk" | sha256sum | cut -d ' ' -f 1)
[ "$corrupt" != "$pristine" ] || fail "corruption did not change the prefix"
head -c $((sectors * 512 - 8388608)) /dev/zero | tr '\0' '\132' >>"$disk"
tail_digest=$(tail -c +8388609 "$disk" | sha256sum | cut -d ' ' -f 1)

log=$work/serial.log
timeout 600 "$script_dir/qemu.sh" -machine virt -cpu cortex-a76 -smp 4 -m 1024 \
    -display none -monitor none -serial stdio -no-reboot \
    -kernel "$mainline/Image" -initrd "$work/initramfs.cpio" \
    -append "console=ttyAMA0 rdinit=/usb-root-qemu" \
    -device qemu-xhci \
    -drive if=none,id=usbdisk,file="$disk",format=raw \
    -device usb-storage,drive=usbdisk,serial=$serial \
    </dev/null >"$log" 2>&1 || { cat "$log" >&2; fail "QEMU failed or timed out"; }
tr -d '\r' <"$log" >"$log.txt"
cat "$log.txt"

section() {
    sed -n "/^usb-root-qemu: begin $1\$/,/^usb-root-qemu: end $1 exit=/p" "$log.txt"
}
expect() {
    grep -xF -- "$2" <<<"$(section "$1")" >/dev/null || fail "$1: expected line: $2"
}
reject() {
    ! grep -F -- "$2" <<<"$(section "$1")" >/dev/null || fail "$1: unexpected line: $2"
}
grep -qx 'usb-root-qemu: done' "$log.txt" || fail "guest did not finish"

expect wrong-serial "usb-root: USB serial mismatch"
expect wrong-serial "usb-root-qemu: end wrong-serial exit=1"
reject wrong-serial "pristine fixture sha256="
expect inspect-corrupt "usb-root: disk prefix sha256=$corrupt pristine-fixture-sha256=$pristine"
reject inspect-corrupt "pristine fixture sha256="
expect inspect-corrupt "usb-root-qemu: end inspect-corrupt exit=1"
expect restore "usb-root: written pristine fixture sha256=$pristine"
expect restore "usb-root-qemu: end restore exit=0"
expect inspect-pristine "usb-root: disk prefix sha256=$pristine pristine-fixture-sha256=$pristine"
expect inspect-pristine "usb-root-qemu: end inspect-pristine exit=0"
expect run "usb-root: written pristine fixture sha256=$pristine"
expect run "usb-root: disk prefix sha256=$pristine pristine-fixture-sha256=$pristine"
expect run "load: linux-kernel $release"
expect run "load: phases=5 failed=0"
expect run "usb-root: restored pristine fixture sha256=$pristine"
expect run "usb-root: exit=0"
expect run "usb-root-qemu: end run exit=0"

python3 -I - "$script_dir" "$log.txt" <<'PY' || fail "the reporter refused the session transcript"
import argparse, sys
sys.path.insert(0, sys.argv[1])
import run_kernel_load
result = run_kernel_load.import_reference(argparse.Namespace(
    linux_transcript=sys.argv[2], linux_timing_log=None, seconds=1, jobs=4,
    loops=1, phases=["xargs", "fork", "exec", "pipe", "hackbench"], platform="rpi5"))
if isinstance(result, str):
    sys.exit(result)
PY

final=$(head -c 8388608 "$disk" | sha256sum | cut -d ' ' -f 1)
[ "$final" = "$pristine" ] || fail "disk prefix after run is $final, not pristine $pristine"
[ "$(tail -c +8388609 "$disk" | sha256sum | cut -d ' ' -f 1)" = "$tail_digest" ] ||
    fail "usb-root wrote beyond the 8 MiB prefix"
# The restored prefix is byte-equal to the fixture; judge it anyway, as every
# lane with a writable disk does (#1033).
head -c 8388608 "$disk" >"$work/prefix.img"
python3 "$script_dir/ext2_postcheck.py" --label usb-root-qemu \
    --image "$work/prefix.img" --out "$work/postcheck" --uart-log "$log.txt" ||
    fail "ext2 postcheck of the restored prefix"
echo "PASS usb-root-qemu: corrupted prefix $corrupt restored to pristine $pristine; tail beyond 8 MiB unchanged"
