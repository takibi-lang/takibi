#!/usr/bin/env bash
# Exclusive use of one shared resource, across every container working on this
# repository. Sourced by a runner, which then calls resource_lease_acquire with
# the resource's name: `rpi5`, `suite`, `fpga-i9` (the Colorlight i9 board,
# #1631) and `hardware-checkout` (the shared pinned takibi-hardware build,
# scripts/fpga_i9.sh hw-ci). Another kind, the
# host's vCPUs, is counted rather than exclusive; see scripts/vcpu_lease.sh.
#
# The runners' existing locks do not cover this. The maintained kernel lane
# locks its artifact directory, which lives inside the clone, so two clones
# passed it and drove one board at the same time; only a person deciding who
# went next prevented it.
#
# `suite` is the machine, not a device. Measured on a 24-core host: twelve
# concurrent QEMU lanes all passed in 29s against a 90s budget, while three
# concurrent aggregates -- each adding a compiler build and the unit suite on
# top of eight lanes -- starved the host enough that the guest stopped making
# progress mid-boot, always at the same line. So the lane is not the unit that
# needs limiting and the aggregate is: `make allcheck` takes this lease,
# individual lanes take nothing, and parallel work on separate lanes keeps
# running at full speed.
#
# Only allcheck, because holding a lease across a set of targets needs a
# process that outlives them, and allcheck already had one: its recipe is a
# shell that then runs a sub-make. Giving `kernelcheck` the same treatment
# meant adding a sub-make of its own, which made a SECOND independent make
# invocation run `dune build` -- the race the top of the Makefile says must
# never be reintroduced. It deadlocked on the first real run. `make
# kernelcheck` alone is therefore unleased, which the measurement supports:
# what saturates is the aggregate, with its compiler build and unit suite on
# top of the lanes.
#
# The lease is one flock in the registry every container mounts at the same
# path, so it excludes across containers. Board runners deliberately pass the
# open file description to children. The suite wrapper closes it in the child
# command instead, so only the recipe shell holds that lease and killing the
# recipe releases it even if a build child survives.
#
# A child that inherits the descriptor holds the lease too. For a board that
# is deliberate: if a runner is killed while its openocd or its serial reader
# survives, something is still driving it, and handing it to another session
# then would be worse than making that session wait. `resource_lease_run_suite`
# is deliberately different: its child closes descriptor 7 before exec, while
# this shell waits and retains the lease. A leftover build therefore cannot
# reserve a suite that is no longer running.
#
# For the boards the grain is one runner, deliberately, rather than an
# aggregate target; `suite` is the exception, and is on the aggregate because
# that is what saturates the machine. A lane resets the board and loads its
# own image before it tests anything, so another session's lane in between
# changes nothing for the next one. Short holds are what keeps a long
# measurement from monopolising the board: twenty samples of one lane become
# twenty short holds other sessions can interleave with, rather than one hour
# nobody else can use.
#
# There is no priority and no queue: everyone waits their turn, including the
# person. Inside a container a person and an agent share one TAKIBI_SESSION,
# so the lease could not tell them apart without a flag somebody has to
# remember. When a person needs the board now, stopping the agent sessions
# releases every lease they hold.
#
# Availability is not declared anywhere. The boards are physically
# disconnected when they are not in use, and each runner already refuses with
# a message naming the missing device.

RESOURCE_LEASE_TIMEOUT_SECONDS="${TAKIBI_RESOURCE_LEASE_TIMEOUT:-2700}"
# How long to wait for a land (GitHub issue #2006). A land holds land.lock
# far longer than a runner holds a board: the 31 kept land logs of
# 2026-12-22 ran up to 3508 s (a hardware.lock land; a full one 3482 s), so
# the 2700 s above turned worker lanes red that only had to wait. Twice the
# longest seen, still a bound. An explicit TAKIBI_RESOURCE_LEASE_TIMEOUT
# covers this wait too unless TAKIBI_LAND_WAIT_TIMEOUT is set.
RESOURCE_LEASE_LAND_TIMEOUT_SECONDS="${TAKIBI_LAND_WAIT_TIMEOUT:-${TAKIBI_RESOURCE_LEASE_TIMEOUT:-7200}}"
RESOURCE_LEASE_FD=7
# Reported, never enforced. A board that stops answering SWD needs a power
# cycle, which no software here can perform, and a run whose TEST fails is not
# that. Refusing on a count would stop exactly the debugging session that
# legitimately produces many red hardware runs, so this counts and says so,
# and a rule can follow once the numbers exist.
RESOURCE_LEASE_STUCK_HINT=2

resource_lease_dir() {
    printf '%s\n' "${TAKIBI_SESSION_REGISTRY:-$HOME/.takibi-sessions}/leases"
}

resource_lease_field() {
    # resource_lease_field FILE KEY -- empty when absent.
    [ -f "$1" ] || return 0
    awk -F= -v key="$2" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$1"
}

resource_lease_write() {
    # resource_lease_write FILE KEY=VALUE... -- replaced whole, never appended,
    # so a reader sees one complete record or the previous one.
    local file="$1" tmp
    shift
    tmp="$file.tmp.$$"
    printf '%s\n' "$@" >"$tmp"
    mv "$tmp" "$file"
}

# A recorded pid means something only to the session that recorded it: each
# container has its own pid namespace, so another container's pid either names
# nothing here or names an unrelated local process. Ask about liveness only
# for a holder from this session, and otherwise report what was recorded
# without claiming anything about it. Whether the board is actually held is a
# question for the lock, which is namespace-independent.
resource_lease_holder_line() {
    local file="$1" session target pid started
    session="$(resource_lease_field "$file" session)"
    target="$(resource_lease_field "$file" target)"
    pid="$(resource_lease_field "$file" pid)"
    started="$(resource_lease_field "$file" started)"
    if [ -z "$session" ]; then
        printf 'no holder recorded\n'
        return 0
    fi
    if [ "$session" = "${TAKIBI_SESSION:-}" ] && [ -n "$pid" ] \
            && ! kill -0 "$pid" 2>/dev/null; then
        printf '%s running %s since %s (pid %s, no longer running)\n' \
            "$session" "${target:-unknown}" "${started:-unknown}" "$pid"
        return 0
    fi
    printf '%s running %s since %s (pid %s)\n' \
        "$session" "${target:-unknown}" "${started:-unknown}" "$pid"
}

resource_lease_acquire() {
    local resource="$1" target="${2:-${MAKECMDGOALS:-$0}}"
    local dir lock holder runs failures today previous_day

    dir="$(resource_lease_dir)"
    lock="$dir/$resource.lock"
    holder="$dir/$resource.holder"

    # An outer runner may already own this resource. Trust the marker only
    # when the descriptor it names is really this resource's lock, so exporting
    # variable cannot borrow a lease nobody holds.
    if [ "${TAKIBI_RESOURCE_LEASE_HELD:-}" = "$resource" ]; then
        local inherited expected
        inherited="$(readlink -f "/proc/$$/fd/$RESOURCE_LEASE_FD" 2>/dev/null || true)"
        expected="$(readlink -f "$lock" 2>/dev/null || true)"
        if [ -n "$inherited" ] && [ "$inherited" = "$expected" ]; then
            return 0
        fi
        echo "error: TAKIBI_RESOURCE_LEASE_HELD claims $resource without its lock" >&2
        return 1
    fi

    mkdir -p "$dir"
    resource_lease_suite_land_wait "$resource" "$target" || return 1
    eval "exec $RESOURCE_LEASE_FD>\"\$lock\""
    if ! flock -n "$RESOURCE_LEASE_FD"; then
        echo "[lease] waiting for $resource: $(resource_lease_holder_line "$holder")" >&2
        if ! flock -w "$RESOURCE_LEASE_TIMEOUT_SECONDS" "$RESOURCE_LEASE_FD"; then
            echo "FAIL resource-lease: $resource was still held after" \
                 "${RESOURCE_LEASE_TIMEOUT_SECONDS}s by" \
                 "$(resource_lease_holder_line "$holder")" >&2
            return 1
        fi
        # GitHub issue #1944: scripts/lease_wait.py reads a wait as pending
        # until a later `[lease] got` line; without it every driver deadline
        # kept restarting after a board wait.
        echo "[lease] got $resource" >&2
    fi

    today="$(date +%Y-%m-%d)"
    previous_day="$(resource_lease_field "$holder" day)"
    runs="$(resource_lease_field "$holder" runs)"
    failures="$(resource_lease_field "$holder" board_failures)"
    case "$runs" in ''|*[!0-9]*) runs=0;; esac
    case "$failures" in ''|*[!0-9]*) failures=0;; esac
    if [ "$previous_day" != "$today" ]; then
        runs=0
    fi

    if [ "$failures" -ge "$RESOURCE_LEASE_STUCK_HINT" ]; then
        echo "[lease] $resource has failed to reset or load $failures times in a" \
             "row. It may need a power cycle; this run is not being refused." >&2
    fi

    resource_lease_write "$holder" \
        "resource=$resource" \
        "session=${TAKIBI_SESSION:-unknown}" \
        "target=$target" \
        "pid=$$" \
        "started=$(date +%H:%M:%S)" \
        "day=$today" \
        "runs=$((runs + 1))" \
        "board_failures=$failures"

    export TAKIBI_RESOURCE_LEASE_HELD="$resource"
    resource_lease_suite_yield_watch "$resource" "$target"
}

# GitHub issue #1852: a worker process must not hold the suite lease while a
# land waits for it. A worker's repro (scripts/run_qemu_lanes_under_load.sh,
# 2026-12-18) held it 2.4 h and the land's allcheck timed out after 2700 s.
# A worker is a process in a worktree under .claude/worktrees/ outside a land
# (TAKIBI_LAND_ALLCHECK unset); TAKIBI_SUITE_ROOT overrides the root for the
# controls. Before taking the lease it waits while land.lock is held; while
# it holds the lease, a watcher checks land.lock every
# RESOURCE_LEASE_YIELD_POLL_SECONDS (10) and, once a land holds it, ends the
# holder (TERM to the holding shell's process group when it leads one, else
# to the shell), which releases the lease. The worker's run fails with a
# line that says it yielded; rerun it after the land.
resource_lease_is_worker_suite() {
    local root
    [ "$1" = suite ] || return 1
    [ -z "${TAKIBI_LAND_ALLCHECK:-}" ] || return 1
    root="${TAKIBI_SUITE_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
    case "$root" in */.claude/worktrees/*) return 0 ;; esac
    return 1
}

resource_lease_land_busy() {
    local fd
    exec {fd}>"$(resource_lease_dir)/land.lock"
    if flock -n -s "$fd"; then exec {fd}>&-; return 1; fi
    exec {fd}>&-
    return 0
}

resource_lease_suite_land_wait() {
    resource_lease_is_worker_suite "$1" || return 0
    local fd
    exec {fd}>"$(resource_lease_dir)/land.lock"
    if ! flock -n -s "$fd"; then
        # The whole land, also while it releases the host (#2006,
        # vcpu_lease.sh): the yield below ends a holder at the next quiet phase.
        echo "[lease] waiting for a land to finish before taking the suite lease for $2:" \
             "$(resource_lease_holder_line "$(resource_lease_dir)/land.holder")" >&2
        flock -s -w "$RESOURCE_LEASE_LAND_TIMEOUT_SECONDS" "$fd" || {
            exec {fd}>&-
            echo "FAIL resource-lease: a land still ran after ${RESOURCE_LEASE_LAND_TIMEOUT_SECONDS}s:" \
                 "$(resource_lease_holder_line "$(resource_lease_dir)/land.holder")" >&2
            return 1
        }
        echo "[lease] got past the land for the suite lease for $2" >&2
    fi
    exec {fd}>&-
}

resource_lease_suite_yield_watch() {
    resource_lease_is_worker_suite "$1" || return 0
    local holder=$BASHPID target="$2" poll="${RESOURCE_LEASE_YIELD_POLL_SECONDS:-10}"
    (
        eval "exec $RESOURCE_LEASE_FD>&-"
        while kill -0 "$holder" 2>/dev/null; do
            if resource_lease_land_busy; then
                echo "FAIL resource-lease: $target yielded the suite lease to a land (#1852); rerun it after the land" >&2
                if [ "$(ps -o pgid= -p "$holder" | tr -d ' ')" = "$holder" ]; then
                    kill -TERM -- "-$holder" 2>/dev/null
                else
                    kill -TERM "$holder" 2>/dev/null
                fi
                exit 0
            fi
            sleep "$poll"
        done
    ) &
    disown $! 2>/dev/null || true
}

# Run one aggregate while this shell alone retains the suite lease. Bash has
# no redirect form that opens a descriptor close-on-exec, so close the known
# lease descriptor in the child and remove the inherited marker explicitly.
# Board runners must keep using resource_lease_acquire directly: their
# descendants are part of the physical-device ownership boundary.
resource_lease_run_suite() {
    local target="$1" root
    shift
    # GitHub issue #1396: a suite (allcheck, cicheck*) belongs to the
    # coordinator's land. A territory worker that ran cicheck-qemu in its
    # worktree held the suite lease for 54 minutes, and a land went red
    # waiting for it. A worktree under .claude/worktrees/ is a worker's;
    # TAKIBI_ALLOW_WORKER_SUITE=1 is for this script's own controls.
    root="${TAKIBI_SUITE_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
    case "$root" in
        */.claude/worktrees/*)
            if [ "${TAKIBI_ALLOW_WORKER_SUITE:-0}" != 1 ]; then
                echo "FAIL $target: refused in a worker worktree ($root); suites run" \
                     "only in the coordinator's land (#1396). Run the lanes you need" \
                     "by name instead." >&2
                return 1
            fi
            ;;
    esac
    resource_lease_acquire suite "$target" || return 1
    env -u TAKIBI_RESOURCE_LEASE_HELD "$@" 7>&-
}

# Record whether the BOARD answered, as distinct from whether the tests passed.
# Only a reset or load failure means the board itself stopped responding.
resource_lease_board_failed() {
    local holder failures
    holder="$(resource_lease_dir)/${TAKIBI_RESOURCE_LEASE_HELD:-none}.holder"
    [ -f "$holder" ] || return 0
    failures="$(resource_lease_field "$holder" board_failures)"
    case "$failures" in ''|*[!0-9]*) failures=0;; esac
    resource_lease_write "$holder" \
        "resource=$(resource_lease_field "$holder" resource)" \
        "session=$(resource_lease_field "$holder" session)" \
        "target=$(resource_lease_field "$holder" target)" \
        "pid=$(resource_lease_field "$holder" pid)" \
        "started=$(resource_lease_field "$holder" started)" \
        "day=$(resource_lease_field "$holder" day)" \
        "runs=$(resource_lease_field "$holder" runs)" \
        "board_failures=$((failures + 1))"
}

resource_lease_board_ok() {
    local holder
    holder="$(resource_lease_dir)/${TAKIBI_RESOURCE_LEASE_HELD:-none}.holder"
    [ -f "$holder" ] || return 0
    [ "$(resource_lease_field "$holder" board_failures)" = 0 ] && return 0
    resource_lease_write "$holder" \
        "resource=$(resource_lease_field "$holder" resource)" \
        "session=$(resource_lease_field "$holder" session)" \
        "target=$(resource_lease_field "$holder" target)" \
        "pid=$(resource_lease_field "$holder" pid)" \
        "started=$(resource_lease_field "$holder" started)" \
        "day=$(resource_lease_field "$holder" day)" \
        "runs=$(resource_lease_field "$holder" runs)" \
        "board_failures=0"
}

# Who has which board, for a person who wants to know before waiting.
resource_lease_status() {
    local dir holder resource lock state recorded
    dir="$(resource_lease_dir)"
    if [ ! -d "$dir" ]; then
        echo "no lease registry at $dir"
        return 0
    fi
    shopt -s nullglob
    for holder in "$dir"/*.holder; do
        resource="$(basename "$holder" .holder)"
        lock="$dir/$resource.lock"
        recorded="$(resource_lease_holder_line "$holder")"
        # The lock is the authority on whether it is taken, because it
        # is the one fact that crosses containers. The record only says who
        # took it last.
        if (exec 6>"$lock" && flock -n 6) 2>/dev/null; then
            state="free"
        elif [ "$(resource_lease_field "$holder" session)" = "${TAKIBI_SESSION:-}" ] \
                && ! kill -0 "$(resource_lease_field "$holder" pid)" 2>/dev/null; then
            state="HELD by a process outliving its runner -- look for a leftover"
        else
            state="held"
        fi
        printf '%-8s %s: %s\n' "$resource" "$state" "$recorded"
        printf '%-8s   runs today: %s, consecutive board failures: %s\n' "" \
            "$(resource_lease_field "$holder" runs)" \
            "$(resource_lease_field "$holder" board_failures)"
    done
    shopt -u nullglob
}
