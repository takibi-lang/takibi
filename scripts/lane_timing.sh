#!/usr/bin/env bash
# One timing receipt per check lane, written where a later run can compare it.
#
# The allcheck latency work took the wall time from 93.6s to 51.5s, and
# finding the critical path took several ad hoc timing runs plus manual
# correlation of interleaved parallel output. Nothing kept a receipt, so a
# regression could stay green while making every routine run slower -- which
# the 30-second HTTP readiness circular wait did for a while (GitHub issue
# #471).
#
# Records are append-only JSONL under $TAKIBI_LANE_TIMING_DIR, one file per
# lane so concurrent lanes never interleave a partial line into a shared file.
# Times are epoch seconds with millisecond resolution: lanes run in separate
# processes, so they need a shared clock to be placed on one timeline, and
# elapsed is computed from the same pair rather than from a second source.
#
# Usage:
#   lane_timing.sh now                      print an epoch timestamp
#   lane_timing.sh record LANE START STATUS [CPU]
#                                           append a finished lane's record;
#                                           CPU is the lane's user+sys CPU
#                                           seconds (scripts/lane_cpu.sh)
#   lane_timing.sh begin LANE               write a start stamp for a lane
#                                           whose recipe cannot be wrapped
#   lane_timing.sh end LANE STATUS          close the stamp begin wrote; the
#                                           CPU is the sum of LANE.cpu, which
#                                           scripts/lane_cpu_shell.sh appends
#                                           one line to per recipe line
#   lane_timing.sh origin [EPOCH]           stamp when the run began (now by
#                                           default), so the summary can say
#                                           how long passed before the first
#                                           lane started (GitHub issue #820)
#
# `begin`/`end` exist for the three aggregate lanes -- langcheck, test,
# linuxcheck -- whose recipes are many lines and which must NOT be turned into
# one recursive make each: that was tried and four independent makes raced on
# dune's build-directory lock (see the allcheck comment in the Makefile). A
# lane that dies between begin and end leaves its stamp behind, and the
# summary reports it as incomplete rather than dropping it, which is the
# honest answer for a lane that did not finish.
set -u

TIMING_DIR="${TAKIBI_LANE_TIMING_DIR:-}"

now() {
    # %N is GNU-specific and this repository's runners are Linux. Cut in the
    # shell: uutils date 0.10.0 (Ubuntu 26.04) prints %3N of 007123456 ns as
    # 712 (GitHub issue #2910).
    local t
    t="$(date +%s.%N)"
    printf '%s\n' "${t%??????}"
}

sanitize() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_'
}

# Silently do nothing when no directory is configured, so a lane run by hand
# outside allcheck costs nothing and needs no flag.
enabled() {
    [ -n "$TIMING_DIR" ]
}

case "${1:-}" in
    now)
        now
        ;;
    record)
        [ "$#" -eq 4 ] || [ "$#" -eq 5 ] ||
            { echo "usage: lane_timing.sh record LANE START STATUS [CPU]" >&2; exit 2; }
        enabled || exit 0
        mkdir -p "$TIMING_DIR" || exit 0
        lane="$2"; start="$3"; status="$4"; cpu=""
        # GitHub issue #1198: a receipt with no CPU is refused by the lane
        # budget, so only a well-formed figure is written.
        if [ "$#" -eq 5 ]; then
            case "$5" in
                ''|*[!0-9.]*) echo "lane_timing: CPU '$5' is not a number" >&2 ;;
                *) cpu=",\"cpu\":$5" ;;
            esac
        fi
        finish="$(now)"
        elapsed="$(awk -v a="$finish" -v b="$start" 'BEGIN { printf "%.3f", a - b }')"
        # GitHub issue #1598: the host's load and concurrent runs at the
        # finish, so contention noise can be told apart from growth.
        # Evidence only; a receipt is written without it if it fails.
        host="$(python3 "$(dirname "$0")/host_load.py" 2>/dev/null)" || host=""
        case "$host" in
            '{'*'}') host=",\"host\":$host" ;;
            *) host="" ;;
        esac
        wait=""
        case "${TAKIBI_LANE_LAND_WAIT:-}" in
            ''|*[!0-9.]*) ;;
            *) wait=",\"land_wait\":$TAKIBI_LANE_LAND_WAIT" ;;
        esac
        printf '{"lane":"%s","start":%s,"finish":%s,"elapsed":%s,"status":%s%s%s%s}\n' \
            "$lane" "$start" "$finish" "$elapsed" "$status" "$cpu" "$wait" "$host" \
            >>"$TIMING_DIR/$(sanitize "$lane").jsonl"
        ;;
    begin)
        [ "$#" -eq 2 ] || { echo "usage: lane_timing.sh begin LANE" >&2; exit 2; }
        # #1392: name inherited ignored/blocked signals (silent when none).
        python3 "$(dirname "$0")/signal_env.py" "$2" || true
        enabled || exit 0
        mkdir -p "$TIMING_DIR" || exit 0
        now >"$TIMING_DIR/$(sanitize "$2").start"
        ;;
    end)
        [ "$#" -eq 3 ] || { echo "usage: lane_timing.sh end LANE STATUS" >&2; exit 2; }
        enabled || exit 0
        stamp="$TIMING_DIR/$(sanitize "$2").start"
        [ -f "$stamp" ] || exit 0
        cpu_file="$TIMING_DIR/$(sanitize "$2").cpu"
        # GitHub issue #1879: land.lock waits this run recorded (vcpu_lease.sh
        # land-lock.waits, same lane, started inside the run) go into the
        # receipt as land_wait, apart from elapsed and CPU.
        export TAKIBI_LANE_LAND_WAIT
        TAKIBI_LANE_LAND_WAIT="$(python3 - "$TIMING_DIR/land-lock.waits" "$2" "$(cat "$stamp")" <<'PY' 2>/dev/null
import json, sys
path, lane, start = sys.argv[1], sys.argv[2], float(sys.argv[3])
total = 0.0
try:
    lines = open(path, errors='replace').read().splitlines()
except OSError:
    lines = []
for line in lines:
    try:
        r = json.loads(line)
    except ValueError:
        continue
    s, e = r.get('wait_start'), r.get('ended')
    if r.get('lane') == lane and isinstance(s, (int, float)) and isinstance(e, (int, float)) and s >= start:
        total += e - s
print(f"{total:.3f}")
PY
)" || TAKIBI_LANE_LAND_WAIT=""
        if [ -f "$cpu_file" ] && ! grep -qv '^[0-9.]*$' "$cpu_file"; then
            "$0" record "$2" "$(cat "$stamp")" "$3" \
                "$(awk '{ s += $1 } END { printf "%.3f", s }' "$cpu_file")"
        else
            "$0" record "$2" "$(cat "$stamp")" "$3"
        fi
        rm -f "$stamp" "$cpu_file"
        ;;
    origin)
        # Not a `.start` stamp: the summary would report it as an unfinished
        # lane. Kept by its first writer, so a later `origin` does not move it.
        [ "$#" -le 2 ] || { echo "usage: lane_timing.sh origin [EPOCH]" >&2; exit 2; }
        enabled || exit 0
        mkdir -p "$TIMING_DIR" || exit 0
        [ -f "$TIMING_DIR/run.origin" ] || {
            printf '%s\n' "${2:-$(now)}" >"$TIMING_DIR/run.origin"
            # #1598: the host as the run began (each receipt carries it at
            # its lane's finish). Evidence only.
            python3 "$(dirname "$0")/host_load.py" >"$TIMING_DIR/run.host" 2>/dev/null || true
        }
        ;;
    *)
        echo "usage: lane_timing.sh now|record|begin|end|origin ..." >&2
        exit 2
        ;;
esac
