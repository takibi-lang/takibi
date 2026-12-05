#!/usr/bin/env bash
# Observe one recorded process after its original runtime handle is unavailable.
# The observer can tell when that identity exits, not recover its exit status.
set -euo pipefail
. "$(dirname -- "$0")/qemu_lane_owner.sh"

usage() {
    printf '%s\n' 'usage: wait_land.sh --identity PID | PID IDENTITY LOG' >&2
    exit 2
}

boot_id="$(< /proc/sys/kernel/random/boot_id)"

if [[ $# == 2 && $1 == --identity ]]; then
    [[ $2 =~ ^[1-9][0-9]*$ ]] || usage
    start="$(qemu_lane_owner_starttime "$2")"
    printf '%s:%s\n' "$boot_id" "$start"
    exit 0
fi

[[ $# == 3 && $1 =~ ^[1-9][0-9]*$ && $2 =~ ^[0-9a-f-]+:[0-9]+$ ]] || usage
pid=$1
identity=$2
log=$3
if [[ ! -f $log ]]; then
    printf 'wait_land: missing log: %s\n' "$log" >&2
    exit 2
fi

same_live_process() {
    local current state
    current="$(qemu_lane_owner_starttime "$pid")" || return 1
    [[ $boot_id:$current == "$identity" ]] || return 1
    state="$(awk '/^State:/ {print $2; exit}' "/proc/$pid/status" 2>/dev/null)" || return 1
    [[ -n $state && $state != Z && $state != X ]]
}

if same_live_process; then
    printf 'wait_land: watching pid %s identity %s\n' "$pid" "$identity"
    while same_live_process; do
        sleep 1
    done
fi
printf 'wait_land: pid %s identity %s is no longer live; exit status unknown\n' "$pid" "$identity"
tail -n 20 -- "$log"
