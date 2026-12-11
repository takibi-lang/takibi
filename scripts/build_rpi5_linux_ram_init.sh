#!/usr/bin/env bash
# Pack the recovery tools, the pristine fixture and its hashes for the RPi5
# Linux handoff.
set -euo pipefail

if [ "$#" -ne 3 ]; then
    echo "usage: $0 EXT2_FIXTURE INITRAMFS.cpio LINUX_RELEASE" >&2
    exit 2
fi

fixture=$(realpath "$1")
output=$(realpath -m "$2")
script_dir=$(dirname "$(realpath "$0")")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
root=$work/root
mkdir -p "$root"/{bin,dev,proc,sys,usb}

extent=$(stat -c %s "$fixture")
if [ "$extent" -ne $((6 * 1024 * 1024)) ]; then
    echo "expected the 6 MiB raw Takibi ext2 fixture" >&2
    exit 1
fi
# `usb-root run` refuses any other kernel release.
printf '%s\n' "$3" >"$root/linux-release"
sha256sum "$fixture" | cut -d ' ' -f 1 >"$root/fixture.sha256"
# The pristine fixture itself: usb-root writes it to the USB prefix before
# and after a run, replacing a full-device backup (#1158, decision D51).
gzip -9 -n -c "$fixture" >"$root/fixture.img.gz"
for path in bin/sh bin/busybox bin/busybox.static bin/taskset bin/stress-ng \
            bin/hackbench bin/load.sh bin/load-job.sh etc/passwd etc/group; do
    debugfs -R "dump /$path $work/${path##*/}" "$fixture" >/dev/null
    [ -s "$work/${path##*/}" ]
    printf '%s  %s\n' "$(sha256sum "$work/${path##*/}" | cut -d ' ' -f 1)" \
        "$path" >>"$root/files.sha256"
done
# ext2 superblock: block count, log block size, magic and feature flags.
# Free counts and mount state can change during the Takibi run.
compat_low_byte=$(od -An -tu1 -j 1116 -N 1 "$fixture")
if (( compat_low_byte & 4 )); then
    echo "expected an ext2 fixture without a journal" >&2
    exit 1
fi
{
    od -An -tx1 -j 1028 -N 4 "$fixture"
    od -An -tx1 -j 1048 -N 4 "$fixture"
    od -An -tx1 -j 1080 -N 2 "$fixture"
    od -An -tx1 -j 1116 -N 12 "$fixture"
} | tr -d ' \n' >"$root/fixture.geometry"
install -m 755 "$work/busybox.static" "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
install -m 755 "$script_dir/rpi5_linux_ram_init.sh" "$root/init"
ln -s /init "$root/bin/usb-root"
# Match the fixed epoch used to build the ext2 fixture.
find "$root" -exec touch -h -d @1700000000 {} +
(cd "$root" && find . -print0 | sort -z |
    cpio --null -o -H newc -R 0:0 --reproducible --quiet) >"$work/initramfs.cpio"
install -m 644 "$work/initramfs.cpio" "$output"
