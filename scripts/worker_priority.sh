#!/bin/sh
# Lower a worker's make below a land's (GitHub issue #1852). The Makefile
# runs this once per top-level make (MAKELEVEL 0) that is not under
# scripts/land.sh (TAKIBI_LAND_PRIORITY unset); its parent is that make,
# and every child make forks inherits what is set here.
#
# Nice 9, not 19: the heavy recipes add NICE_HEAVY's 10 (#854) and so run
# at 19, while the worker's QEMU guests stay at 9, above its own compiles,
# as #854 requires; both are far below the land's 0 (nice 9 weighs about
# 1/7 of nice 0 under CFS, nice 19 about 1/70).
#
# Measured 2026-12-18 on this host (one CPU, a fixed 1.4 s job at nice 0
# beside four busy loops): 3.25 s with the loops at nice 0, 1.66 s at nice
# 19. The kernel's autogroup is enabled but inert here: the container's
# tasks sit in a non-root cgroup, where CFS ignores autogroups, so plain
# nice orders processes across sessions (setting the autogroup's nice
# changed nothing: 3.41 s).
#
# ionice -c3 (idle) is set as well; it takes effect only under an I/O
# scheduler that honours classes (BFQ). This host's disks run
# mq-deadline, where it is a no-op.
#
# Never fails the build: without renice or ionice the default stays.
pid="${1:-$PPID}"
renice -n "${TAKIBI_WORKER_NICE:-9}" -p "$pid" >/dev/null 2>&1
command -v ionice >/dev/null 2>&1 && ionice -c3 -p "$pid" 2>/dev/null
exit 0
