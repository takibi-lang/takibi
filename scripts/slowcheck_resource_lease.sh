#!/usr/bin/env bash
# Regression controls for cross-container board and aggregate-suite leases.
#
# Every case uses a fictitious board and a command that touches nothing, so
# this runs anywhere and never drives real hardware.
set -euo pipefail
# The planted vCPU waits below (lane-a, lane-b, ...) are not the run's own:
# without this they land in the enclosing allcheck's lease-wait summary (#914).
unset TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE
# GitHub issue #1145: run inside a land, the outer land.sh exports this, and
# every simulated worker below would skip the land wait (land 905dab71 red).
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL
unset TAKIBI_LAND_ALLCHECK
unset TAKIBI_RESOURCE_LEASE_HELD

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="$repo_root/scripts/resource_lease.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -r "$tmp_dir"' EXIT
registry="$tmp_dir/registry"
mkdir -p "$registry"
holder="$registry/leases/testboard.holder"

# GitHub issue #526: a control asserts the number of claims it made. A PASS
# that names zero of them is a run that checked nothing, which is the same
# silence scripts/pass_line.py refuses on the Python side.
cases=0
claim() { cases=$((cases + 1)); }

fail() {
    echo "FAIL resource-lease: $1" >&2
    exit 1
}

lease() {
    # lease SESSION SCRIPT -- run SCRIPT with the helper sourced.
    #
    # Every variable the lease reads is removed first, so a case sets only what
    # it means to. This runs inside a container that exports TAKIBI_SESSION,
    # and could run inside a runner that already holds a lease.
    local session="$1"
    shift
    env -u TAKIBI_RESOURCE_LEASE_HELD -u TAKIBI_RESOURCE_LEASE_TIMEOUT \
        TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION="$session" \
        bash -c ". '$helper'; $*"
}

field() {
    env TAKIBI_SESSION_REGISTRY="$registry" bash -c \
        ". '$helper'; resource_lease_field '$holder' '$1'"
}

# Remove the second ticket after the scanner has expanded the glob. The
# third ticket is genuinely locked; the first must still be cleaned up.
check_ticket_scan() {
    local queue="$tmp_dir/ticket-scan"
    mkdir -p "$queue"
    : >"$queue/1.ticket"
    : >"$queue/2.ticket"
    : >"$queue/3.ticket"
    (
        . "$repo_root/scripts/vcpu_lease.sh"
        exec {held}<"$queue/3.ticket"
        command flock -n "$held" || exit 1
        flock() {
            if [ -e "$queue/1.ticket" ]; then
                rm -f "$queue/2.ticket" || return 1
            fi
            command flock "$@"
        }
        resource_lease_vcpu_queue_head "$queue"
        echo "later stderr remains visible" >&2
    ) >"$queue/stdout" 2>"$queue/stderr" || fail "ticket scan setup failed"
    [ "$(cat "$queue/stdout")" = "$queue/3.ticket" ] &&
        [ ! -e "$queue/1.ticket" ] && [ ! -e "$queue/2.ticket" ] &&
        [ -e "$queue/3.ticket" ] &&
        claim || fail "ticket scan did not clean stale, skip vanished and select live"
    [ "$(cat "$queue/stderr")" = "later stderr remains visible" ] &&
        claim || fail "ticket scan stderr was unexpected: $(cat "$queue/stderr")"
}

check_ticket_scan
if [ "${1:-}" = --ticket-scan-only ]; then
    echo "PASS resource-lease ticket scan: $cases claims"
    exit 0
fi

# Acquiring records who holds the board, for what, and since when.
lease agent-a 'resource_lease_acquire testboard "make kernelcheck-rpi5"' \
    && claim || fail "a free board could not be acquired"
[ "$(field session)" = agent-a ] && claim || fail "the holder's session was not recorded"
[ "$(field target)" = "make kernelcheck-rpi5" ] \
    && claim || fail "the holder's target was not recorded"
[ "$(field runs)" = 1 ] && claim || fail "the first run was not counted"

# A second session waits rather than driving the same board, and says who has
# it. The wait is bounded so a stuck holder cannot hang a lane forever.
# `exec` so the process that holds the lease is the one this test kills, which
# is the ordinary case: a runner holds its own lease.
env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-a \
    bash -c ". '$helper'; resource_lease_acquire testboard slow && : >'$tmp_dir/first.held'; exec sleep 30" &
first=$!
# Ask only once the first holds the board: a fixed sleep let a loaded host
# hand it to the second instead (GitHub issue #928, the shape of #785).
for _ in $(seq 1 300); do
    [ -e "$tmp_dir/first.held" ] && break
    sleep 0.1
done
[ -e "$tmp_dir/first.held" ] || fail "the first session did not take testboard within 30 s"
if env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-b \
        TAKIBI_RESOURCE_LEASE_TIMEOUT=1 \
        bash -c ". '$helper'; resource_lease_acquire testboard second" \
        >"$tmp_dir/wait.log" 2>&1; then
    fail "a held board was handed to a second session"
fi
grep -F "waiting for testboard" "$tmp_dir/wait.log" >/dev/null \
    && claim || fail "waiting did not name the board"
grep -F "agent-a running slow" "$tmp_dir/wait.log" >/dev/null \
    && claim || fail "waiting did not name the holder"

# GitHub issue #1944: a waiter that is granted the board says so. Without a
# `[lease] got` line, scripts/lease_wait.py saw the wait as still pending and
# the load and churn drivers reset every deadline for the rest of the run.
env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-w \
    TAKIBI_RESOURCE_LEASE_TIMEOUT=60 \
    bash -c ". '$helper'; resource_lease_acquire testboard granted" \
    >"$tmp_dir/granted.log" 2>&1 &
granted=$!
for _ in $(seq 1 300); do
    grep -qF "waiting for testboard" "$tmp_dir/granted.log" && break
    sleep 0.1
done

# The holder is a process, not a flag: killing it releases the board at once,
# which is what makes an interrupted run and a stopped agent safe.
kill -KILL "$first" 2>/dev/null || true
wait "$first" 2>/dev/null || true
wait "$granted" || fail "a waiter was not granted the released board"
python3 -c "import sys; sys.path.insert(0, '$repo_root/scripts')
from lease_wait import lease_pending
sys.exit(1 if lease_pending(open('$tmp_dir/granted.log', 'rb').read()) else 0)" \
    && claim || fail "a granted board wait still reads as pending: $(cat "$tmp_dir/granted.log")"
timeout 5 env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-c \
    bash -c ". '$helper'; resource_lease_acquire testboard third" >/dev/null \
    && claim || fail "a killed holder left the board locked"

# An outer runner's lease is reused, and only when its descriptor really is
# this board's lock; the marker alone must not borrow one.
lease agent-a 'resource_lease_acquire testboard outer
    bash -c ". '"'$helper'"'; resource_lease_acquire testboard inner"' \
    && claim || fail "a nested acquire did not reuse the outer lease"
if env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-a \
        TAKIBI_RESOURCE_LEASE_HELD=testboard \
        bash -c ". '$helper'; resource_lease_acquire testboard forged" \
        >"$tmp_dir/forged.log" 2>&1; then
    fail "an environment marker borrowed a lease nobody held"
fi
grep -F "without its lock" "$tmp_dir/forged.log" >/dev/null \
    && claim || fail "the forged-marker message does not say what was wrong"

# A board that stops answering is counted and reported, and a run that answers
# clears it. This is deliberately a report and not a refusal: a debugging
# session legitimately produces many red hardware runs, and refusing on a count
# would stop exactly that work.
for _attempt in 1 2; do
    lease agent-a 'resource_lease_acquire testboard run >/dev/null
        resource_lease_board_failed'
done
[ "$(field board_failures)" = 2 ] && claim || fail "board failures were not counted"
lease agent-a 'resource_lease_acquire testboard run' >"$tmp_dir/hint.log" 2>&1 \
    && claim || fail "a board with failures behind it was refused"
grep -F "may need a power cycle" "$tmp_dir/hint.log" >/dev/null \
    && claim || fail "repeated board failures were not reported"
lease agent-a 'resource_lease_acquire testboard run >/dev/null
    resource_lease_board_ok' 2>/dev/null
[ "$(field board_failures)" = 0 ] && claim || fail "a board that answered did not clear"

# A child that outlives its runner keeps the lease, because something may still
# be driving the board. The board then reads as held while its recorded holder
# is gone, which is how a leftover process is noticed rather than silently
# handing the board to the next session.
lease agent-a "resource_lease_acquire testboard orphaned >/dev/null
    sleep 30 &
    echo \$! >'$tmp_dir/orphan.pid'
    exit 0" 2>/dev/null
orphan="$(cat "$tmp_dir/orphan.pid" 2>/dev/null || true)"
[ -n "$orphan" ] && kill -0 "$orphan" 2>/dev/null \
    && claim || fail "the orphan control did not leave a process behind"
if timeout 2 env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-d \
        TAKIBI_RESOURCE_LEASE_TIMEOUT=1 \
        bash -c ". '$helper'; resource_lease_acquire testboard next" \
        >/dev/null 2>&1; then
    kill -KILL "$orphan" 2>/dev/null || true
    fail "a board still held by a leftover process was handed on"
fi
# Asked from the session whose runner died: a recorded pid means nothing to any
# other container, so only its own session can recognise a leftover.
orphan_status="$(env -u TAKIBI_RESOURCE_LEASE_HELD \
    TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-a bash -c \
    ". '$helper'; resource_lease_status")"
kill -KILL "$orphan" 2>/dev/null || true
case "$orphan_status" in
    *"outliving its runner"*) ;;
    *) fail "status did not report the leftover holder: $orphan_status" ;;
esac

# A holder recorded by another container is reported without any claim about
# its pid, which names nothing in this pid namespace.
foreign="$(env -u TAKIBI_RESOURCE_LEASE_HELD \
    TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=someone-else bash -c \
    ". '$helper'; resource_lease_holder_line '$holder'")"
case "$foreign" in
    *"no longer running"*) fail "another container's pid was judged for liveness" ;;
    *agent-a*) ;;
    *) fail "a foreign holder was not reported: $foreign" ;;
esac

# Unlike a board child, an aggregate child must not retain the suite lease
# after its runner dies. It may keep doing harmless build work, but another
# clone must not wait for an aggregate that no longer exists.
# GitHub issue #1396: a suite is refused in a worker worktree, before it
# takes the lease, and runs in any other checkout.
refused_log="$tmp_dir/worker-suite.log"
if env -u TAKIBI_RESOURCE_LEASE_HELD TAKIBI_SESSION_REGISTRY="$registry" \
    TAKIBI_SESSION=agent-worker TAKIBI_SUITE_ROOT=/repo/.claude/worktrees/agent-x \
    bash -c ". '$helper'; resource_lease_run_suite cicheck-qemu true" 2>"$refused_log"; then
    fail "a suite ran in a worker worktree"
fi
grep -F "refused in a worker worktree" "$refused_log" >/dev/null \
    && claim || fail "the worker-worktree refusal did not say why"
env -u TAKIBI_RESOURCE_LEASE_HELD TAKIBI_SESSION_REGISTRY="$registry" \
    TAKIBI_SESSION=agent-main TAKIBI_SUITE_ROOT=/repo \
    bash -c ". '$helper'; resource_lease_run_suite cicheck-qemu true" \
    && claim || fail "a suite was refused outside a worker worktree"

env -u TAKIBI_RESOURCE_LEASE_HELD \
    TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-suite TAKIBI_SUITE_ROOT=/repo \
    bash -c ". '$helper'; resource_lease_run_suite allcheck \
        bash -c 'echo \$\$ >\"$tmp_dir/suite-child.pid\"; exec sleep 30'" &
suite_runner=$!
# Bounded only on the child starting (GitHub issue #928): 0.5 s was too short
# for a loaded host.
for _attempt in $(seq 1 300); do
    [ -s "$tmp_dir/suite-child.pid" ] && break
    sleep 0.1
done
suite_child="$(cat "$tmp_dir/suite-child.pid" 2>/dev/null || true)"
[ -n "$suite_child" ] && kill -0 "$suite_child" 2>/dev/null \
    && claim || fail "the suite child did not start"
kill -KILL "$suite_runner" 2>/dev/null || true
wait "$suite_runner" 2>/dev/null || true
kill -0 "$suite_child" 2>/dev/null \
    && claim || fail "the suite child did not outlive its runner"
timeout 2 env TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-next \
    bash -c ". '$helper'; resource_lease_acquire suite next" >/dev/null \
    || {
        kill -KILL "$suite_child" 2>/dev/null || true
        fail "an orphaned suite child retained the lease"
    }
kill -KILL "$suite_child" 2>/dev/null || true

# The holder of a lease started with `... &` is either $! itself or its child:
# bash 5.3 execs the last command of a background subshell, bash 5.2 did not
# (GitHub issue #3009). Kill the children first, then the process.
kill_holder() {
    pkill -KILL -P "$1" 2>/dev/null || true
    kill -KILL "$1" 2>/dev/null || true
}

# GitHub issue #719: QEMU guests lease vCPUs from a host-wide budget. With a
# budget of 4 and 3 held, a guest of 2 waits rather than oversubscribing,
# while a guest of 1 still fits.
vcpu() {
    # vcpu SESSION TIMEOUT SCRIPT -- run SCRIPT with a budget of 4 vCPUs.
    local session="$1" wait="$2"
    shift 2
    env -u TAKIBI_RESOURCE_LEASE_HELD TAKIBI_QEMU_VCPU_BUDGET=4 \
        TAKIBI_RESOURCE_LEASE_TIMEOUT="$wait" \
        TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION="$session" \
        bash -c ". '$repo_root/scripts/vcpu_lease.sh'; $*"
}
# lane-a marks the moment it holds its 3, and lane-b asks only after that:
# on a loaded host a fixed sleep let lane-b ask first and win (GitHub issue
# #785). The bound applies to lane-a getting started, not to the control.
vcpu lane-a 5 "resource_lease_vcpu_acquire 3 lane-a && : > '$tmp_dir/lane-a.held'; exec sleep 30" 2>/dev/null &
vcpu_a=$!
for _ in $(seq 1 300); do
    [ -e "$tmp_dir/lane-a.held" ] && break
    sleep 0.1
done
[ -e "$tmp_dir/lane-a.held" ] || fail "lane-a did not acquire 3 of 4 vCPUs within 30 s"
if vcpu lane-b 1 'resource_lease_vcpu_acquire 2 lane-b' >"$tmp_dir/vcpu-wait.log" 2>&1; then
    kill_holder "$vcpu_a"
    fail "a guest of 2 vCPUs started while 3 of a budget of 4 were held"
fi
grep -F "waiting for 1 more of 2 vCPUs (budget 4): lane-a lane-a x3" \
    "$tmp_dir/vcpu-wait.log" >/dev/null \
    && claim || fail "the vCPU wait did not say who holds the budget: $(cat "$tmp_dir/vcpu-wait.log")"
vcpu lane-c 1 'resource_lease_vcpu_acquire 1 lane-c' \
    && claim || fail "a guest of 1 vCPU did not fit beside 3 of 4"

# Two waiters that each need 3 must not deadlock on partial holds: the
# allocator lets one gather all of its slots before the other takes any.
vcpu lane-d 10 'resource_lease_vcpu_acquire 3 lane-d; exec sleep 1' 2>/dev/null &
vcpu_d=$!
sleep 0.3
vcpu lane-e 10 'resource_lease_vcpu_acquire 3 lane-e' 2>/dev/null &
vcpu_e=$!
sleep 0.3
kill_holder "$vcpu_a"
wait "$vcpu_a" 2>/dev/null || true
wait "$vcpu_d" && wait "$vcpu_e" \
    && claim || fail "two waiters for 3 of 4 vCPUs did not both run in turn"

# GitHub issue #927: the slots go to the longer lane first, not to whoever
# asked first. lane-h holds the whole budget; a lane missing from the order
# asks before a listed one, and the listed one must still be granted first.
# Both lanes belong to one run, as allcheck's do: the run's origin stamp
# comes before the rank in the order.
order="lane-long"
mkdir -p "$tmp_dir/timing"
date +%s.%N >"$tmp_dir/timing/run.origin"
vcpu lane-h 5 "resource_lease_vcpu_acquire 4 lane-h && : > '$tmp_dir/lane-h.held'; exec sleep 30" 2>/dev/null &
vcpu_h=$!
for _ in $(seq 1 300); do
    [ -e "$tmp_dir/lane-h.held" ] && break
    sleep 0.1
done
[ -e "$tmp_dir/lane-h.held" ] || fail "lane-h did not acquire 4 of 4 vCPUs within 30 s"
TAKIBI_LANE_TIMING_DIR="$tmp_dir/timing" TAKIBI_VCPU_LANE_ORDER="$order" TAKIBI_AWAIT_TIMING_LANE=lane-short \
    vcpu lane-short 20 "resource_lease_vcpu_acquire 4 lane-short && echo short >>'$tmp_dir/grant-order'" 2>/dev/null &
vcpu_short=$!
for _ in $(seq 1 300); do
    ls "$registry"/leases/vcpu/queue/*.ticket >/dev/null 2>&1 && break
    sleep 0.1
done
TAKIBI_LANE_TIMING_DIR="$tmp_dir/timing" TAKIBI_VCPU_LANE_ORDER="$order" TAKIBI_AWAIT_TIMING_LANE=lane-long \
    vcpu lane-long 20 "resource_lease_vcpu_acquire 4 lane-long && echo long >>'$tmp_dir/grant-order'; sleep 1" 2>/dev/null &
vcpu_long=$!
# Release the holder only once both waiters hold tickets: a fixed sleep let a
# loaded host free the slots before lane-long queued (#927's control, #929).
for _ in $(seq 1 300); do
    [ "$(ls "$registry"/leases/vcpu/queue/*.ticket 2>/dev/null | wc -l)" -ge 2 ] && break
    sleep 0.1
done
[ "$(ls "$registry"/leases/vcpu/queue/*.ticket 2>/dev/null | wc -l)" -ge 2 ] \
    || fail "lane-long did not queue behind lane-short within 30 s"
kill_holder "$vcpu_h"
wait "$vcpu_h" 2>/dev/null || true
wait "$vcpu_long"; wait "$vcpu_short"
[ "$(tr '\n' ' ' <"$tmp_dir/grant-order" 2>/dev/null)" = "long short " ] \
    && claim || fail "the vCPU grant order was '$(tr '\n' ' ' <"$tmp_dir/grant-order" 2>/dev/null)', not the listed lane first"
# A renamed lane would drop silently to the back of the order.
for lane in $(env -u TAKIBI_VCPU_LANE_ORDER bash -c ". '$repo_root/scripts/vcpu_lease.sh'; echo \$TAKIBI_VCPU_LANE_ORDER"); do
    grep -q "^$lane:" "$repo_root/Makefile" \
        || fail "TAKIBI_VCPU_LANE_ORDER names $lane, which the Makefile does not define"
done
claim

# GitHub issue #1907: a runner killed while still queued (#1899: an outer
# `timeout` around its lease) records its wait as never granted, and its own
# TERM trap still runs; the land then reads that red lane as lease-starved.
mkdir -p "$tmp_dir/killed"
vcpu lane-k 10 "resource_lease_vcpu_acquire 4 lane-k && : > '$tmp_dir/lane-k.held'; exec sleep 30" 2>/dev/null &
vcpu_k=$!
for _ in $(seq 1 300); do
    [ -e "$tmp_dir/lane-k.held" ] && break
    sleep 0.1
done
[ -e "$tmp_dir/lane-k.held" ] || fail "lane-k did not acquire 4 of 4 vCPUs within 30 s"
killed_status=0
timeout --foreground --preserve-status 2 env -u TAKIBI_RESOURCE_LEASE_HELD TAKIBI_QEMU_VCPU_BUDGET=4 \
    TAKIBI_RESOURCE_LEASE_TIMEOUT=20 TAKIBI_LANE_TIMING_DIR="$tmp_dir/killed" \
    TAKIBI_AWAIT_TIMING_LANE=lane-killed \
    TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=lane-killed \
    bash -c ". '$repo_root/scripts/vcpu_lease.sh'; trap 'exit 130' TERM;
             resource_lease_vcpu_acquire 2 lane-killed; echo granted" \
    >"$tmp_dir/killed.log" 2>&1 || killed_status=$?
kill_holder "$vcpu_k"
wait "$vcpu_k" 2>/dev/null || true
[ "$killed_status" -eq 130 ] \
    && claim || fail "a runner killed while queued did not run its own TERM trap (exit $killed_status): $(cat "$tmp_dir/killed.log")"
grep -F '"lane":"lane-killed","vcpus":2' "$tmp_dir/killed/vcpu-lease.waits" 2>/dev/null \
    | grep -F '"granted":null' >/dev/null \
    && claim || fail "a runner killed while queued left no never-granted wait: $(cat "$tmp_dir/killed/vcpu-lease.waits" 2>/dev/null)"
printf '{"lane":"lane-killed","start":1,"finish":2,"elapsed":1,"status":2}\n' >"$tmp_dir/killed/lane-killed.jsonl"
python3 "$repo_root/scripts/summarize_lane_timing.py" --lease-starved "$tmp_dir/killed" >/dev/null \
    && claim || fail "a red lane killed while queued for vCPUs was not read as lease-starved"
printf '{"lane":"lane-red","start":1,"finish":2,"elapsed":1,"status":2}\n' >"$tmp_dir/killed/lane-red.jsonl"
if python3 "$repo_root/scripts/summarize_lane_timing.py" --lease-starved "$tmp_dir/killed" >/dev/null; then
    fail "a red lane that never waited for vCPUs was excused as lease-starved"
fi
claim

# GitHub issue #1145: while a land's allcheck holds land.lock, another
# session's QEMU runner waits before asking for vCPUs and says why; the
# land's own runners (TAKIBI_LAND_ALLCHECK) do not wait; and the waiter
# goes on once the land ends.
vcpu land 5 "resource_lease_land_hold abc123 && : > '$tmp_dir/land.held'; exec sleep 30" 2>/dev/null &
land_pid=$!
for _ in $(seq 1 300); do
    [ -e "$tmp_dir/land.held" ] && break
    sleep 0.1
done
[ -e "$tmp_dir/land.held" ] || fail "the land did not take land.lock within 30 s"
if vcpu worker 1 'resource_lease_vcpu_acquire 1 lane-w' >"$tmp_dir/land-wait.log" 2>&1; then
    kill_holder "$land_pid"
    fail "a worker's QEMU runner took vCPUs while a land's allcheck ran"
fi
grep -F "waiting for a land's allcheck to finish before starting QEMU: land running land allcheck abc123" \
    "$tmp_dir/land-wait.log" >/dev/null \
    && claim || fail "the land wait did not say who holds it: $(cat "$tmp_dir/land-wait.log")"
vcpu land 1 'TAKIBI_LAND_ALLCHECK=1 resource_lease_vcpu_acquire 1 lane-l' \
    && claim || fail "the land's own runner waited for its own land"
# Exercise the real Make recipes against the private land registry. Replace
# the check runner and recursive Make with inert recorders.
fixture="$tmp_dir/host-checks"
worker="$fixture/.claude/worktrees/worker"
mkdir -p "$fixture/scripts" "$(dirname "$worker")"
git init -q "$fixture"
git -C "$fixture" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit --allow-empty -qm "Create host lease fixture"
git -C "$fixture" worktree add -q --detach "$worker"
cp "$repo_root/Makefile" "$fixture/"
# The Makefile includes mk/kernel_records.mk (#1963).
cp -R "$repo_root/mk" "$fixture/"
cp "$helper" "$repo_root/scripts/vcpu_lease.sh" \
    "$repo_root/scripts/run_kernel_build_locked.sh" "$fixture/scripts/"
# allbuild compares the three compiled signatures after the fake recursive
# Make. Check the call and its lock without building any of those inputs.
cat >"$fixture/scripts/buildcheck_ext2_host_signatures.py" <<'PY_FIXTURE'
import os
import sys

assert os.environ.get("TAKIBI_KERNEL_BUILD_LOCK_HELD") == "1"
assert sys.argv[1:] == [
    "_build/ext2-host.facts/callgraph.tsv",
    "kernel/build/qemu/main.o.facts/callgraph.tsv",
    "kernel/build/rpi5/main.o.facts/callgraph.tsv",
]
PY_FIXTURE
ln -s "$fixture/Makefile" "$fixture/scripts" "$fixture/mk" "$worker/"
printf '#!/bin/sh\nexec /bin/sh "$@"\n' >"$fixture/scripts/lane_cpu_shell.sh"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$HOST_CHECK_MARKER"\n' >"$fixture/record"
chmod +x "$fixture/scripts/lane_cpu_shell.sh" "$fixture/record"
# GitHub issue #1879: slowcheck stamps its receipt before its land wait, so
# the timing stub is not work; only run_check_lane.sh marks a start.
printf '#!/bin/sh\nexit 0\n' >"$fixture/scripts/lane_timing.sh"
chmod +x "$fixture/scripts/lane_timing.sh"
ln -s "$fixture/record" "$fixture/scripts/run_check_lane.sh"
host_check() {
    env -u MAKEFLAGS -u MAKELEVEL -u MFLAGS \
        TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_RESOURCE_LEASE_TIMEOUT=1 \
        HOST_CHECK_MARKER="$tmp_dir/host-check.ran" \
        make -j1 -C "$1" MAKE="$fixture/record" "$2" >"$tmp_dir/host-check.log" 2>&1
}
for target in slowcheck allbuild; do
    if host_check "$worker" "$target" || [ -e "$tmp_dir/host-check.ran" ]; then
        fail "worker $target started work while land.lock was held"
    fi
    grep -F "before starting $target: land running land allcheck abc123" \
        "$tmp_dir/host-check.log" >/dev/null \
        || fail "worker $target did not wait for the planted land: $(cat "$tmp_dir/host-check.log")"
    host_check "$fixture" "$target" && [ -e "$tmp_dir/host-check.ran" ] \
        || fail "standalone $target did not finish with land.lock held: $(cat "$tmp_dir/host-check.log")"
    rm "$tmp_dir/host-check.ran"
    TAKIBI_LAND_ALLCHECK=1 host_check "$worker" "$target" && [ -e "$tmp_dir/host-check.ran" ] \
        || fail "the land's own $target waited for its own lock"
    rm "$tmp_dir/host-check.ran"
    claim
done
# GitHub issue #1635: land priority covers the whole land and the model
# checks. land.sh takes land.lock before its first make, and modelcheck's
# recipe waits on it before its JVMs start. Lexical: running either here
# would build the tree.
first_make=$(grep -n '^ *make \|^ *if ! make ' "$repo_root/scripts/land.sh" | head -n 1 | cut -d: -f1)
land_hold=$(grep -n '^ *if ! resource_lease_land_hold' "$repo_root/scripts/land.sh" | head -n 1 | cut -d: -f1)
[ -n "$land_hold" ] && [ -n "$first_make" ] && [ "$land_hold" -lt "$first_make" ] \
    && claim || fail "land.sh runs make (line ${first_make:-none}) before it holds land.lock (line ${land_hold:-none})"
# The FPGA synthesis, board and Verilator targets (#1631) take the same wait.
for heavy in 'modelcheck: build' fpga-i9-prog: fpga-i9-kernel-prog: \
        fpga-i9-kernel-smoke: fpga-i9-mcu-smoke: fpga-i9-hdmi-dvi: fpga-i9-hdmi-fb: \
        fpga-hw-ci: hardware-linux-sim:; do
    # GitHub issue #1891: a timed lane stamps its receipt first, so the wait
    # may be the recipe's second line (check_lane_timing_waits.py).
    grep -qF '$(WORKER_LAND_WAIT)' <<<"$(awk -v t="$heavy" 'index($0, t) == 1 { getline; print; getline; print; exit }' "$repo_root/Makefile")" \
        || fail "the ${heavy%%:*} recipe does not begin with the land wait"
done
claim
vcpu worker 10 "resource_lease_vcpu_acquire 1 lane-w && : > '$tmp_dir/worker.ran'" 2>/dev/null &
worker_pid=$!
sleep 0.5
[ ! -e "$tmp_dir/worker.ran" ] || fail "the worker did not wait for the land"
kill_holder "$land_pid"
wait "$land_pid" 2>/dev/null || true
wait "$worker_pid" && [ -e "$tmp_dir/worker.ran" ] \
    && claim || fail "the worker did not start once the land ended"

for target in slowcheck allbuild; do
    host_check "$worker" "$target" && [ -e "$tmp_dir/host-check.ran" ] \
        || fail "worker $target did not start once the land ended"
    rm "$tmp_dir/host-check.ran"
    claim
done

# The QEMU shim refuses a guest larger than its runner's lease, including a
# runner whose Python subprocess closed the inherited descriptors.
mkdir -p "$tmp_dir/bin"
printf '#!/bin/sh\necho fake-qemu-started\ngrep THP_enabled /proc/self/status\n' >"$tmp_dir/bin/qemu-system-aarch64"
chmod +x "$tmp_dir/bin/qemu-system-aarch64"
shim="$repo_root/scripts/qemu.sh"
if PATH="$tmp_dir/bin:$PATH" vcpu lane-f 1 "'$shim' -smp 2" >/dev/null 2>&1; then
    fail "the QEMU shim started a guest without a vCPU lease"
fi
claim
PATH="$tmp_dir/bin:$PATH" vcpu lane-g 1 "resource_lease_vcpu_acquire 2 lane-g; \
    python3 -c 'import subprocess, sys; subprocess.run([sys.argv[1], \"-smp\", \"2\"], check=True)' '$shim'" \
    | grep -x fake-qemu-started >/dev/null \
    && claim || fail "the QEMU shim refused a guest its Python runner had leased"
# GitHub issue #1946: and the guest runs without transparent huge pages.
PATH="$tmp_dir/bin:$PATH" vcpu lane-g 1 "resource_lease_vcpu_acquire 1 lane-g; '$shim'" \
    | grep -E '^THP_enabled:[[:space:]]+0$' >/dev/null \
    && claim || fail "the QEMU shim started a guest with transparent huge pages on"

# allcheck's recipe sources resource_lease.sh with /bin/sh, so one bash-only
# construct in it stops allcheck before it starts. That happened when the vCPU
# budget was first added to this file; it now lives in vcpu_lease.sh.
if command -v dash >/dev/null; then
    dash -n "$helper" && claim || fail "resource_lease.sh no longer parses under dash"
fi

# GitHub issue #1683: after land.lock, a land waits out make runs already
# going in other checkouts up to TAKIBI_LAND_OVERLAP_WAIT_SECONDS, then
# proceeds and names the overlap (never a refusal), and does not wait for a
# checkout whose make is itself queued on land.lock.
overlap() {
    # overlap LISTER BOUND -- the wait's output; fails the control if it fails.
    vcpu land 5 "RESOURCE_LEASE_POLL_SECONDS=0 TAKIBI_LAND_OVERLAP_WAIT_SECONDS=$2 RESOURCE_LEASE_OTHERS_CMD=\"$1\" resource_lease_aggregates_wait" 2>&1 \
        || fail "the overlap wait failed instead of proceeding (lister: $1)"
}
out=$(overlap : 0)
[ -z "$out" ] && claim || fail "a land with no other checkout running make printed: $out"
out=$(overlap 'echo /w/one' 0)
case "$out" in
    *"[lease] overlap: proceeding after 0s beside make in other checkouts: /w/one"*) claim ;;
    *) fail "a land beside a running make did not proceed naming it: $out" ;;
esac
# The bound is a wait, not a poll count: one that finishes in time clears it.
rm -f "$tmp_dir/overlap.runs"
out=$(overlap "if [ -e '$tmp_dir/overlap.runs' ]; then :; else : > '$tmp_dir/overlap.runs'; echo /w/brief; fi" 5)
case "$out" in
    *"waiting for make in other checkouts"*/w/brief*"[lease] other checkouts finished"*) claim ;;
    *) fail "a land did not wait out a make that finished in time: $out" ;;
esac
mkdir -p "$registry/leases/land-waiting"
sleep 30 &
queued=$!
printf '/w/queued\n' > "$registry/leases/land-waiting/$queued"
out=$(overlap 'echo /w/queued' 0)
[ -z "$out" ] && claim || fail "a land waited for a checkout queued on land.lock: $out"
kill "$queued" 2>/dev/null || true
wait "$queued" 2>/dev/null || true
out=$(overlap 'echo /w/queued' 0)
case "$out" in
    *overlap*/w/queued*) claim ;;
    *) fail "a dead queued marker still excused its checkout: $out" ;;
esac
aggregates_line=$(grep -n '^resource_lease_aggregates_wait 2>&1 | tee -a "$log"$' "$repo_root/scripts/land.sh" | head -n 1 | cut -d: -f1)
[ -n "$aggregates_line" ] && [ "$land_hold" -lt "$aggregates_line" ] && [ "$aggregates_line" -lt "$first_make" ] \
    && claim || fail "land.sh does not wait for other checkouts, into its log, between land.lock and its first make"

# Status is readable by a person deciding whether to wait.
status="$(env -u TAKIBI_RESOURCE_LEASE_HELD \
    TAKIBI_SESSION_REGISTRY="$registry" TAKIBI_SESSION=agent-a bash -c \
    ". '$helper'; resource_lease_status")"
case "$status" in
    *testboard*) ;;
    *) fail "status does not mention the board" ;;
esac

echo "PASS resource-lease: $cases claims -- boards are exclusive across clones, released by a" \
     "dying holder, kept by one that outlives its runner, reused when nested;" \
     "suite children do not inherit; board failures remain reported;" \
     "QEMU guests wait for vCPUs within the host budget; QEMU and heavy worker checks wait for a land's allcheck;" \
     "a land waits out make in other checkouts, then proceeds naming them (#1683)"
