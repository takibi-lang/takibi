#!/usr/bin/env bash
# The Linux side of #1158's RPi5 column, reproducible from make (maintainer
# decision D51, 2026-12-11): the Raspberry Pi firmware kernel image and the
# RAM init archive that carries the pristine fixture (scripts/
# build_rpi5_linux_ram_init.sh). Linux is entered from RAM over SWD
# (docs/RPI5_LINUX_LOAD.md), so the SD card stays the Takibi stub card and
# the USB prefix is rewritten from the archive; nothing else is written.
#
# The image is fetched from the pinned firmware commit and checked against
# both its compressed and decompressed SHA-256. The download lives outside
# the repository, in TAKIBI_LOAD_LINUX_CACHE (default
# ~/.takibi-sessions/cache/load-linux).
#
# Usage: scripts/build_rpi5_linux_reference.sh EXT2_FIXTURE OUTDIR
# Writes OUTDIR/Image, OUTDIR/initramfs.cpio, OUTDIR/kernel-version and
# OUTDIR/SHA256SUMS (with the fixture's hash).
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "usage: $0 EXT2_FIXTURE OUTDIR" >&2
    exit 2
fi
fixture=$(realpath "$1")
out=$2
script_dir=$(dirname "$(realpath "$0")")
cache=${TAKIBI_LOAD_LINUX_CACHE:-$HOME/.takibi-sessions/cache/load-linux}

firmware=016253866bbd6c77fcb2a744a97d81e79ad4884f
gz=kernel_2712-$firmware.img
url=https://raw.githubusercontent.com/raspberrypi/firmware/$firmware/boot/kernel_2712.img
sha=c64ff8202aa679edcd77e83479af356f95590c0788bc94712b17c1da0ed734f7
image_sha=8ac089922b736ac3a076d13b85f93a677d5b8df5f8d0a225509e929de1fa8af1
release=6.18.60-v8-16k+

mkdir -p "$cache" "$out"
if [ ! -f "$cache/$gz" ]; then
    echo "[rpi5-linux] fetching $url" >&2
    curl -sSfL -o "$cache/$gz.tmp" "$url"
    mv "$cache/$gz.tmp" "$cache/$gz"
fi
if ! echo "$sha  $cache/$gz" | sha256sum -c --quiet -; then
    echo "[rpi5-linux] $gz does not match its pinned SHA-256" >&2
    exit 1
fi
gzip -dc "$cache/$gz" >"$out/Image.tmp"
if ! echo "$image_sha  $out/Image.tmp" | sha256sum -c --quiet -; then
    echo "[rpi5-linux] decompressed Image does not match its pinned SHA-256" >&2
    exit 1
fi
mv "$out/Image.tmp" "$out/Image"
echo "Linux $release (Raspberry Pi firmware $firmware)" >"$out/kernel-version"

bash "$script_dir/build_rpi5_linux_ram_init.sh" "$fixture" "$out/initramfs.cpio" "$release"
(
    cd "$out"
    sha256sum Image initramfs.cpio
    printf '%s  ext2-fixture\n' "$(sha256sum "$fixture" | cut -d ' ' -f 1)"
) >"$out/SHA256SUMS"
cat "$out/SHA256SUMS"
