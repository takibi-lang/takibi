#!/usr/bin/env bash
# Which route scripts/land.sh takes for a range (GitHub issue #1687).
#
#   light  every changed path is in scripts/land_light_paths: make langcheck
#   lock   hardware.lock changed and every other path is in land_light_paths
#          or scripts/land_lock_paths: langcheck plus every lane that reads
#          hardware.lock (land_route_lock_lanes)
#   full   anything else, an empty range, or a missing list: the allcheck
#
# land.sh sources this file. As a command it only decides (a dry run that
# needs no main branch and runs no make):
#   land_route.sh [BASE [HEAD]]   decide for git diff BASE HEAD
#                                 (defaults origin/main and HEAD)
#   land_route.sh --paths P...    decide for the given paths
#   land_route.sh --lanes         print the lock route's make targets
#   land_route.sh --controls      planted ranges with a known route
#                                 (scripts/check_land_route_controls.sh)
# It prints `route: <light|lock|full>`; the reason for a full route goes to
# stderr.

land_route_root=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")

# land_route_listed PATH LIST: PATH matches an entry of LIST.
land_route_listed() {
    local path="$1" list="$2" entry
    [ -f "$list" ] || return 1
    while IFS= read -r entry; do
        case "$entry" in ''|'#'*) continue ;; esac
        case "$entry" in
            */) case "$path" in "$entry"*) return 0 ;; esac ;;
            *) [ "$path" = "$entry" ] && return 0 ;;
        esac
    done < "$list"
    return 1
}

# land_route_decide: changed paths on stdin, one per line; prints the route.
land_route_decide() {
    local light_list="${LAND_LIGHT_LIST:-$land_route_root/scripts/land_light_paths}"
    local lock_list="${LAND_LOCK_LIST:-$land_route_root/scripts/land_lock_paths}"
    local path any=0 lock=0 light=1
    if [ ! -f "$light_list" ]; then
        echo "land: $light_list is missing; full check" >&2
        echo full
        return 0
    fi
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        any=1
        if [ "$path" = hardware.lock ] && [ -f "$lock_list" ]; then
            lock=1
            light=0
        elif land_route_listed "$path" "$light_list"; then
            :
        elif land_route_listed "$path" "$lock_list"; then
            light=0
        else
            echo "land: $path is in neither $(basename "$light_list") nor $(basename "$lock_list"); full check" >&2
            echo full
            return 0
        fi
    done
    if [ "$any" -eq 0 ]; then
        echo "land: the range changes no file; full check" >&2
        echo full
    elif [ "$light" -eq 1 ]; then
        echo light
    elif [ "$lock" -eq 1 ]; then
        echo lock
    else
        echo "land: record paths without hardware.lock; full check" >&2
        echo full
    fi
}

# The lock route's lanes after langcheck (which already runs
# hardware-lock-check and fb-contract-compile): fb-contract-check and the
# full RISC-V tier's lanes (scripts/riscv_tier.py), so a lane added to that
# tier is taken here too. The FPGA lanes are left out: land never drives the
# board (docs/RISCV_TIERS.md); the weekly full tier runs them.
land_route_lock_lanes() {
    local lanes
    lanes=$(python3 "$land_route_root/scripts/riscv_tier.py" --lanes full) || return 1
    echo fb-contract-check
    printf '%s\n' "$lanes" | grep -v '^fpga-'
}

# land_route_lane_needs_quiet LANE: whether worker load must stay off the
# host while the lock route runs LANE (GitHub issue #2006, #1145). Every lane
# does unless it is named here, and a lane is named only when no host clock
# can change its verdict. hardware-linux-sim (about 38 of the route's 56
# minutes, one thread) is bounded in simulated cycles; soc_i9's sim reads the
# host clock only to print a rate. The others have wall-clock bounds:
# langcheck 10 s a member, the QEMU lanes 3-10 s a boot, the riscv32-*-soc
# lanes 300 s a run.
land_route_lane_needs_quiet() {
    case "$1" in
        hardware-linux-sim) return 1 ;;
    esac
    return 0
}

land_route_controls() {
    local failed=0 n=0 got
    expect() {
        local name="$1" want="$2"
        shift 2
        got=$(printf '%s\n' "$@" | land_route_decide 2>/dev/null)
        n=$((n + 1))
        if [ "$got" != "$want" ]; then
            echo "FAIL land-route control '$name': route $got, expected $want" >&2
            failed=1
        fi
    }
    expect "lock only" lock hardware.lock
    expect "lock and defect ledger" lock hardware.lock docs/defects.tsv docs/DEFECTS.md
    expect "lock and light docs" lock hardware.lock DECISIONS.md .agents/skills/land/SKILL.md
    expect "lock and a kernel file" full hardware.lock kernel/new_file.tkb
    expect "lock and a script" full hardware.lock scripts/land_route.sh
    expect "lock and an unlisted doc" full hardware.lock docs/KNOWN_INTERMITTENTS.md
    expect "ledger without lock" full docs/defects.tsv
    expect "light only" light README.md .github/workflows/x.yml
    expect "empty range" full
    got=$(printf '%s\n' hardware.lock | LAND_LOCK_LIST=/nonexistent land_route_decide 2>/dev/null)
    n=$((n + 1))
    if [ "$got" != full ]; then
        echo "FAIL land-route control 'missing lock list': route $got, expected full" >&2
        failed=1
    fi
    got=$(printf '%s\n' README.md | LAND_LIGHT_LIST=/nonexistent land_route_decide 2>/dev/null)
    n=$((n + 1))
    if [ "$got" != full ]; then
        echo "FAIL land-route control 'missing light list': route $got, expected full" >&2
        failed=1
    fi
    got=$(land_route_lock_lanes) || failed=1
    if ! grep -qx riscv32-bare-soc <<< "$got" || ! grep -qx fb-contract-check <<< "$got"; then
        echo "FAIL land-route control 'lock lanes': riscv32-bare-soc or fb-contract-check missing" >&2
        failed=1
    fi
    if grep -q '^fpga-' <<< "$got"; then
        echo "FAIL land-route control 'lock lanes': an FPGA lane is listed" >&2
        failed=1
    fi
    # The caller prints the PASS line with this count.
    [ "$failed" -eq 0 ] && echo "$n"
    return "$failed"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -uo pipefail
    cd "$land_route_root" || exit 2
    case "${1:-}" in
        --controls) n=$(land_route_controls) || exit 1
            echo "PASS land-route: $n planted ranges routed as expected, lock lanes listed"; exit 0 ;;
        --lanes) land_route_lock_lanes; exit $? ;;
        --paths) shift; route=$(printf '%s\n' "$@" | land_route_decide) ;;
        *) route=$(git diff --no-renames --name-only "${1:-origin/main}" "${2:-HEAD}" | land_route_decide) ;;
    esac
    echo "route: $route"
fi
