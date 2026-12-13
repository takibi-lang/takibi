#!/bin/sh
# Keep PID 1 in RAM while inspecting or running the exact USB benchmark root.
set -eu
export PATH=/bin

if [ "$0" = /init ]; then
    busybox mount -t devtmpfs devtmpfs /dev
    exec </dev/console >/dev/console 2>&1
    busybox mount -t proc proc /proc
    busybox mount -t sysfs sysfs /sys
    echo "rpi5-linux-ram: kernel=$(busybox uname -r) online=$(busybox cat /sys/devices/system/cpu/online)"
    # The fixture BusyBox has setsid -c, and the Linux DTB selects a PL011.
    # Open the underlying tty so the shell can acquire a controlling terminal.
    serial_console=
    for tty in $(busybox cat /sys/class/tty/console/active); do
        case "$tty" in
            ttyAMA*) serial_console=/dev/$tty ;;
        esac
    done
    if [ -n "$serial_console" ] && [ -c "$serial_console" ]; then
        echo "rpi5-linux-ram: use usb-root inspect before preparation"
        while :; do
            if ! busybox setsid -c /bin/sh -i <"$serial_console" >"$serial_console" 2>&1; then
                busybox sleep 1
            fi
        done
    fi
    echo "rpi5-linux-ram: no active PL011 tty for recovery"
    while :; do
        busybox sleep 1
    done
fi

fail() {
    echo "usb-root: $*" >&2
    exit 1
}

[ "$#" -ge 5 ] ||
    fail "usage: usb-root inspect|restore|run BLOCK VID:PID SERIAL SECTORS [SECONDS JOBS LOOPS PHASE...]"
action=$1
block=$2
usb_id=$3
serial=$4
sectors=$5
shift 5
case "$action" in
    inspect|restore) [ "$#" -eq 0 ] || fail "unexpected $action arguments" ;;
    run) [ "$#" -ge 4 ] || fail "run needs workload arguments" ;;
    *) fail "unknown action: $action" ;;
esac

case "$block" in
    sd*) ;;
    *) fail "expected the identified whole USB SCSI disk name" ;;
esac
case "$block" in
    *[!a-z]*) fail "expected a disk name without a partition or path" ;;
esac
node=/dev/$block
sys=/sys/class/block/$block
[ -b "$node" ] && [ -d "$sys" ] && [ ! -e "$sys/partition" ] ||
    fail "missing whole block device $node"
[ "$(busybox cat "$sys/size")" = "$sectors" ] || fail "capacity mismatch"
[ "$sectors" -ge 12288 ] || fail "disk is smaller than the fixture"
device_path=$(busybox readlink -f "$sys")
usb=$device_path
while [ "$usb" != /sys ] && [ "$usb" != / ]; do
    [ ! -r "$usb/idVendor" ] || break
    usb=${usb%/*}
done
[ -r "$usb/idVendor" ] && [ -r "$usb/idProduct" ] && [ -r "$usb/serial" ] ||
    fail "no USB device ancestor with a serial"
[ -n "$serial" ] && [ "$(busybox cat "$usb/serial")" = "$serial" ] ||
    fail "USB serial mismatch"
actual_id="$(busybox cat "$usb/idVendor"):$(busybox cat "$usb/idProduct")"
[ "$actual_id" = "$usb_id" ] || fail "USB VID:PID mismatch"
printf 'usb-root: %s %s serial=%s sectors=%s topology=%s\n' \
    "$node" "$actual_id" "$serial" "$sectors" "$device_path"
for entry in "$usb"/*/driver; do
    [ ! -L "$entry" ] || busybox readlink -f "$entry"
done

if [ "$action" = run ]; then
    linux_release=$(busybox uname -r)
    # The pinned release, written by scripts/build_rpi5_linux_reference.sh;
    # #1657's QEMU check overlays its own to exercise the same path.
    [ "$linux_release" = "$(busybox cat /linux-release)" ] &&
        [ "$(busybox cat /sys/devices/system/cpu/online)" = 0-3 ] ||
        fail "benchmark needs the pinned Linux kernel and four online CPUs"
fi

# Keep kernel messages (EXT4 mount lines) off the console from here on: on
# the 2026-12-12 RPi5 run they split usb-root's receipt lines mid-line and
# the reporter refused the transcript (#1158, D68). dmesg keeps them.
echo 1 >/proc/sys/kernel/printk
busybox mkdir /usb-root.lock || fail "USB root session already active"
root_mounted=false
root_writable=false
proc_mounted=false
sys_mounted=false
dev_mounted=false
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    if "$root_writable"; then busybox sync || status=1; fi
    unmounted=true
    if "$dev_mounted"; then busybox umount /usb/dev || unmounted=false; fi
    if "$sys_mounted"; then busybox umount /usb/sys || unmounted=false; fi
    if "$proc_mounted"; then busybox umount /usb/proc || unmounted=false; fi
    if "$root_mounted"; then busybox umount /usb || unmounted=false; fi
    if "$unmounted" && [ "$action" = run ] && "$root_writable"; then
        # Recover: the run wrote only inside the 6 MiB ext2 filesystem, so
        # writing the pristine fixture back restores what Takibi provisions.
        write_pristine restored || status=1
    fi
    busybox rm -f /usb-root.lock/fixture-prefix /usb-root.lock/fixture-pristine
    if "$unmounted"; then busybox rmdir /usb-root.lock; else status=1; fi
    echo "usb-root: exit=$status"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Use the open node throughout and keep the device attached until cleanup.
exec 3<"$node"
device=/proc/self/fd/3
expected=$(busybox cat /fixture.sha256)

# Maintainer decision D51 (#1158): no full-device backup. The RAM init
# carries the pristine fixture, so the identified disk's 6 MiB prefix is
# written from it before a run and again after it, as Takibi's shell kernel
# provisions the same prefix on every boot. Nothing beyond it is written.
write_pristine() {
    pristine=/usb-root.lock/fixture-pristine
    busybox zcat /fixture.img.gz >"$pristine" || return 1
    [ "$(busybox sha256sum "$pristine" | busybox cut -d ' ' -f 1)" = "$expected" ] ||
        { echo "usb-root: embedded fixture differs from its hash" >&2; return 1; }
    busybox dd if="$pristine" of="$device" bs=1048576 count=6 conv=notrunc,fsync || return 1
    busybox sync
    echo 3 >/proc/sys/vm/drop_caches
    busybox dd if="$device" of="$pristine" bs=1048576 count=6 || return 1
    written=$(busybox sha256sum "$pristine" | busybox cut -d ' ' -f 1)
    busybox rm -f "$pristine"
    [ "$written" = "$expected" ] ||
        { echo "usb-root: read-back prefix differs from the pristine fixture" >&2; return 1; }
    echo "usb-root: $1 pristine fixture sha256=$written"
}
if [ "$action" != inspect ]; then
    write_pristine written || fail "could not write the pristine fixture"
fi
[ "$action" != restore ] || exit 0
# Hash only a complete read; shell pipelines would hide dd failures.
prefix=/usb-root.lock/fixture-prefix
busybox dd if="$device" of="$prefix" bs=1048576 count=6
[ "$(busybox stat -c %s "$prefix")" -eq 6291456 ] || fail "short fixture read"
actual=$(busybox sha256sum "$prefix")
geometry=$(
    busybox od -An -tx1 -j 1028 -N 4 "$prefix"
    busybox od -An -tx1 -j 1048 -N 4 "$prefix"
    busybox od -An -tx1 -j 1080 -N 2 "$prefix"
    busybox od -An -tx1 -j 1116 -N 12 "$prefix"
)
geometry=$(printf '%s' "$geometry" | busybox tr -d ' \n')
[ "$geometry" = "$(busybox cat /fixture.geometry)" ] || fail "raw ext2 geometry or feature mismatch"
busybox rm "$prefix"
[ "$action" = inspect ] || [ "${actual%% *}" = "$expected" ] ||
    fail "disk prefix differs from the pristine fixture just written"
echo "usb-root: disk prefix sha256=${actual%% *} pristine-fixture-sha256=$expected"

# The fixture's known feature flags exclude journal replay. Linux's ext4
# driver, when registered as ext2, rejects the journal-specific noload option.
busybox mount -t ext2 -o ro,nodev,nosuid,noexec "$device" /usb
root_mounted=true
(cd /usb && busybox sha256sum -c /files.sha256)
[ "$action" = run ] || exit 0

# Start from the byte-verified fixture, and reject symlinks at mount points.
for dir in proc sys dev tmp load; do
    [ ! -L "/usb/$dir" ] || fail "unexpected symlink /$dir"
done
busybox umount /usb
root_mounted=false
busybox mount -t ext2 -o rw,nodev,nosuid "$device" /usb
root_mounted=true
root_writable=true
busybox mkdir -p /usb/proc /usb/sys /usb/dev /usb/tmp /usb/load
busybox chmod 1777 /usb/tmp /usb/load
busybox mount -t proc proc /usb/proc
proc_mounted=true
busybox mount -t sysfs sysfs /usb/sys
sys_mounted=true
busybox mount -t devtmpfs devtmpfs /usb/dev
dev_mounted=true
# Keep Linux's virtual devices usable within chroot; the root's nodev flag
# does not apply to the separately mounted devtmpfs.
echo "load: linux-kernel $linux_release"
# GitHub issue #1666: the temperature when the workload starts and ends,
# beside Takibi's /proc/takibi/thermal readings.
echo "usb-root: thermal start millidegrees=$(busybox cat /sys/class/thermal/thermal_zone0/temp)"
load_status=0
busybox env -i PATH=/bin HOME=/ TERM=vt100 LOAD_ROOT= \
    busybox chroot /usb /bin/sh /bin/load.sh "$@" </dev/null || load_status=$?
echo "usb-root: thermal end millidegrees=$(busybox cat /sys/class/thermal/thermal_zone0/temp)"
(exit "$load_status")
