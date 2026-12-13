#!/bin/sh
# One job of /bin/load.sh's xargs phase (GitHub issue #742). Job 0 writes
# the reference digests; every other job writes its own and compares them,
# then removes them. No pipe: the xargs phase loads exec and the file
# system, and leaves pipes to the phases that load them (GitHub issue #1042).
# LOAD_ROOT is load.sh's path prefix (empty on Takibi).
# A failing step names itself and its job, so a board transcript shows
# which one failed (GitHub issue #1704: Linux exited 123 with no output).
root=${LOAD_ROOT:-}
busybox sha256sum "$root/bin/busybox.static" "$root/bin/taskset" \
    >"$root/load/$1.sum" || { echo "load-job: job $1 sha256sum failed status=$?"; exit 1; }
[ "$1" = 0 ] && exit 0
# On a mismatch print both digest files: the board's usb-root restore erases
# /load, so the transcript is the only record of what differed (#1704).
busybox cmp -s "$root/load/0.sum" "$root/load/$1.sum" ||
    { echo "load-job: job $1 cmp failed status=$?"
      echo "load-job: job 0 digests:"; busybox cat "$root/load/0.sum"
      echo "load-job: job $1 digests:"; busybox cat "$root/load/$1.sum"
      exit 1; }
busybox rm "$root/load/$1.sum" || { echo "load-job: job $1 rm failed status=$?"; exit 1; }
