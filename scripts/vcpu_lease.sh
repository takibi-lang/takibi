#!/usr/bin/env bash
# The host-wide QEMU vCPU budget. Bash only, and kept out of resource_lease.sh
# because that file is also sourced by /bin/sh: allcheck's recipe sources it,
# and one bash-only construct anywhere in it stops the dash parse of the whole
# file before allcheck starts.
. "$(dirname "${BASH_SOURCE[0]}")/resource_lease.sh"

# -- vCPU budget (GitHub issue #719) ------------------------------------------
# A QEMU guest is as many host threads as its `-smp`, and #509 measured that
# host starvation, not the lane count, is what stalls a guest mid-boot. So
# each runner leases as many vCPUs as the guest it starts, from a budget of
# host cores (TAKIBI_QEMU_VCPU_BUDGET overrides it), before it starts any
# timing. A lane that would exceed the budget waits rather than starting.
#
# One slot is one flock file, so the budget holds across every container that
# mounts the registry, exactly as the leases above do. A runner takes all of
# its slots under one allocation lock: two runners that each took part of what
# they need could otherwise wait on each other forever. The holder of the
# allocation lock waits only on slots held by runners that already have all
# of theirs, and those finish without it.
#
# The slots are inherited descriptors of the runner, so a QEMU the runner
# starts from bash holds them too and a leftover guest keeps its vCPUs until
# it really exits. Python's subprocess closes them in the child, which is why
# scripts/qemu.sh looks for the lease on its ancestors rather than on itself.
#
# TAKIBI_QEMU_SMP is the one setting every runner's `-smp` comes from.
TAKIBI_QEMU_SMP="${TAKIBI_QEMU_SMP:-4}"
export TAKIBI_QEMU_SMP

# The cores a guest of TAKIBI_QEMU_SMP vCPUs brings online: the kernel admits
# at most KERNEL_MAX_CORES (4, kernel/lib/execution_model.tkb). Runners derive
# their expectations from these instead of spelling out a core count.
qemu_online_core_count() {
    local n="$TAKIBI_QEMU_SMP"
    if [ "$n" -gt 4 ]; then n=4; fi
    printf '%s\n' "$n"
}

# "0,1,...,n-1"
qemu_online_cpus_csv() {
    local n i out=""
    n="$(qemu_online_core_count)"
    for ((i = 0; i < n; i++)); do out="${out:+$out,}$i"; done
    printf '%s\n' "$out"
}

# The mask, in hex without 0x, of every online core except core $1: what the
# kernel's `oops: world-stop complete mask=0x...` line names.
qemu_online_mask_without() {
    local n
    n="$(qemu_online_core_count)"
    printf '%x\n' $(( ((1 << n) - 1) & ~(1 << $1) ))
}

resource_lease_vcpu_dir() {
    printf '%s/vcpu\n' "$(resource_lease_dir)"
}

resource_lease_vcpu_budget() {
    printf '%s\n' "${TAKIBI_QEMU_VCPU_BUDGET:-$(nproc)}"
}

# GitHub issue #1852: the worker cap. Outside a land (TAKIBI_LAND_ALLCHECK
# unset) a runner takes slots only from the first CAP of the budget, so all
# worker guests on the host together hold at most CAP vCPUs, and the slots
# above CAP are always free when a land starts: a worker kernelcheck already
# running when land.lock is taken can overlap the land's lanes by at most
# CAP vCPUs instead of the whole budget. The default is half the budget
# (12 of 24 on this host; the measurement is on #1852);
# TAKIBI_QEMU_WORKER_VCPU_CAP overrides it, and it is never below the
# largest guest (4 vCPUs), so every worker lane can still run.
resource_lease_vcpu_worker_cap() {
    local budget cap
    budget="$(resource_lease_vcpu_budget)"
    cap="${TAKIBI_QEMU_WORKER_VCPU_CAP:-$((budget / 2))}"
    case "$cap" in ''|*[!0-9]*) cap=$((budget / 2)) ;; esac
    [ "$cap" -lt 4 ] && cap=4
    [ "$cap" -gt "$budget" ] && cap="$budget"
    printf '%s\n' "$cap"
}

# How many vCPU slots PID holds, by its open descriptors.
resource_lease_vcpu_held_by() {
    local pid="$1" dir fd target n=0
    dir="$(readlink -f "$(resource_lease_vcpu_dir)" 2>/dev/null)" || { echo 0; return 0; }
    for fd in /proc/"$pid"/fd/*; do
        target="$(readlink "$fd" 2>/dev/null)" || continue
        case "$target" in "$dir"/slot.*.lock) n=$((n + 1));; esac
    done
    echo "$n"
}

# How many slots this process or its nearest holding ancestor has. Pids are
# only asked about inside this pid namespace, along this process's own parent
# chain, so the caveat about other containers' pids above does not apply.
resource_lease_vcpu_held() {
    local pid="${1:-$$}" n
    while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
        n="$(resource_lease_vcpu_held_by "$pid")"
        if [ "$n" -gt 0 ]; then
            echo "$n"
            return 0
        fi
        pid="$(awk '{ print $4 }' "/proc/$pid/stat" 2>/dev/null)" || break
    done
    echo 0
}

resource_lease_vcpu_holders() {
    local dir file
    dir="$(resource_lease_vcpu_dir)"
    shopt -s nullglob
    for file in "$dir"/slot.*.holder; do
        if ! (exec 6>"${file%.holder}.lock" && flock -n 6) 2>/dev/null; then
            printf '%s %s\n' "$(resource_lease_field "$file" session)" \
                "$(resource_lease_field "$file" target)"
        fi
    done | sort | uniq -c | awk '{ n = $1; $1 = ""; printf "%s%s x%d", sep, substr($0, 2), n; sep = ", " }'
    shopt -u nullglob
}

# GitHub issue #914: the race-window lanes spent their extra allcheck time
# waiting here before boot, and nothing recorded how long. When the run has a
# lane-timing directory, every acquire that has to take slots appends one
# JSON line -- lane, vCPUs, when the wait began and when the slots were
# granted (null when it timed out) -- to vcpu-lease.waits there. The suffix is
# not .jsonl on purpose: scripts/summarize_lane_timing.py reads every .jsonl
# as a finished lane, and reports these separately.
resource_lease_vcpu_record_wait() {
    local want="$1" target="$2" began="$3" granted="$4" lane
    [ -n "${TAKIBI_LANE_TIMING_DIR:-}" ] || return 0
    mkdir -p "$TAKIBI_LANE_TIMING_DIR" 2>/dev/null || return 0
    lane="${TAKIBI_AWAIT_TIMING_LANE:-$target}"
    lane="$(printf '%s' "$lane" | tr -d '"\\')"
    printf '{"lane":"%s","vcpus":%s,"wait_start":%s,"granted":%s}\n' \
        "$lane" "$want" "$began" "$granted" \
        >>"$TAKIBI_LANE_TIMING_DIR/vcpu-lease.waits" 2>/dev/null || true
}

# GitHub issue #1907: a runner killed while it waited (an outer `timeout`
# around the lease, #1899) left no record, so its lane's failure read as a
# product failure and the land queue's bisect dropped an innocent branch.
# While a runner waits it now traps INT, TERM and HUP, records the wait as
# never granted, restores the traps it found and re-raises the signal. Every
# end of the wait goes through resource_lease_vcpu_wait_end, which drops the
# ticket, restores those traps and records the wait.
RESOURCE_LEASE_VCPU_WAIT=()
RESOURCE_LEASE_VCPU_SAVED_TRAPS=""
resource_lease_vcpu_wait_begin() {
    RESOURCE_LEASE_VCPU_WAIT=("$@")
    RESOURCE_LEASE_VCPU_SAVED_TRAPS="$(trap -p INT TERM HUP)"
    local sig
    for sig in INT TERM HUP; do
        # shellcheck disable=SC2064
        trap "resource_lease_vcpu_wait_killed $sig" "$sig"
    done
}

resource_lease_vcpu_wait_untrap() {
    trap - INT TERM HUP
    [ -z "$RESOURCE_LEASE_VCPU_SAVED_TRAPS" ] || eval "$RESOURCE_LEASE_VCPU_SAVED_TRAPS"
    RESOURCE_LEASE_VCPU_SAVED_TRAPS=""
}

# resource_lease_vcpu_wait_end GRANTED -- GRANTED is a time or null.
resource_lease_vcpu_wait_end() {
    resource_lease_vcpu_ticket_drop
    resource_lease_vcpu_wait_untrap
    resource_lease_vcpu_record_wait "${RESOURCE_LEASE_VCPU_WAIT[@]}" "$1"
}

resource_lease_vcpu_wait_killed() {
    echo "[lease] killed by SIG$1 while still queued for vCPUs; recorded as never granted" >&2
    resource_lease_vcpu_wait_end null
    kill -s "$1" "$BASHPID"
}

# -- Grant order (GitHub issue #927) -----------------------------------------
# Without an order, the slots went to whichever waiter flock woke first. One
# allcheck then waited about 4350 s in total for vCPUs, and the longest lane
# (probe-ticks, three guests in a row) queued again behind every fresh lane
# before each of its guests, so it finished last and alone. A waiter now
# takes a ticket and only the first live ticket may go for the slots. The
# order is: the earlier run first (so a second allcheck on the host cannot
# overtake the first), then the lane's rank in TAKIBI_VCPU_LANE_ORDER, a
# longest-lane-first list, then the earlier wait. Longest-first is the
# classic list-scheduling rule for a span: the long lanes start at once and
# the short ones fill the gaps around them. A lane missing from the list
# ranks after every listed one, so a new lane is never wrong, only unordered.
#
# The order is by each lane's time holding vCPUs -- its duration less its
# lease wait, both printed by scripts/summarize_lane_timing.py -- measured on
# the QEMU lanes 2026-10-23. A stale order costs span, never a verdict.
# GitHub issue #1678: re-derived from the 2026-12 green receipts after the
# 761 and probe-ticks lanes gave guests to stack-overflow, ddb and profile
# (their new holds estimated from the moved guests). The stale order had
# put 761, then the longest lane, 14th: it ran alone for the last 602 s.
TAKIBI_VCPU_LANE_ORDER="${TAKIBI_VCPU_LANE_ORDER:-kernelcheck-probe-ticks-qemu
kernelcheck-race-window-761-qemu kernelcheck-profile-qemu
kernelcheck-race-window-635-qemu kernelcheck-race-window-830-qemu
kernelcheck-ddb-qemu kernelcheck-qemu-main kernelcheck-race-window-603-qemu
kernelcheck-race-window-609-qemu kernelcheck-stack-overflow-qemu
kernelcheck-race-window-678-qemu
kernelcheck-race-window-633-qemu kernelcheck-uart-wake-qemu
kernelcheck-alloc-rollback-qemu kernelcheck-qemu-debug-main
kernelcheck-oops-qemu kernelcheck-affinity-gdb-qemu
kernelcheck-qemu-fdt-multibank kernelcheck-gdb-helpers-qemu
kernelcheck-dma-qemu kernelcheck-console-gdb-qemu kernelcheck-churn-gdb-qemu
kernelcheck-invariant-qemu kernelcheck-debug-return-abi-qemu}"

# resource_lease_now -- seconds since the epoch with milliseconds. Cut from
# %N in the shell: uutils date 0.10.0 (Ubuntu 26.04) prints %3N of 007123456
# ns as 712 (GitHub issue #2910).
resource_lease_now() {
    local t
    t="$(date +%s.%N)"
    printf '%s\n' "${t%??????}"
}

# The ticket's name sorts into grant order.
resource_lease_vcpu_ticket_key() {
    local began="$1" lane="${TAKIBI_AWAIT_TIMING_LANE:-}" origin="" rank=999 i=0 name
    if [ -n "${TAKIBI_LANE_TIMING_DIR:-}" ] && [ -f "$TAKIBI_LANE_TIMING_DIR/run.origin" ]; then
        origin="$(head -n 1 "$TAKIBI_LANE_TIMING_DIR/run.origin" 2>/dev/null)"
    fi
    case "$origin" in ''|*[!0-9.]*) origin="$began";; esac
    if [ -n "$lane" ]; then
        for name in $TAKIBI_VCPU_LANE_ORDER; do
            if [ "$name" = "$lane" ]; then rank="$i"; break; fi
            i=$((i + 1))
        done
    fi
    # GitHub issue #1852: a land's runner sorts before every worker's, so a
    # worker waiting at the head for its capped slots never holds the land's
    # lanes back from the slots above the cap.
    local class=1
    [ -n "${TAKIBI_LAND_ALLCHECK:-}" ] && class=0
    printf '%s-%010d-%03d-%s-%s\n' "$class" "${origin%.*}" "$rank" "$began" "$$"
}

RESOURCE_LEASE_VCPU_TICKET_FD=""
RESOURCE_LEASE_VCPU_TICKET=""

resource_lease_vcpu_ticket_drop() {
    [ -n "$RESOURCE_LEASE_VCPU_TICKET" ] && rm -f "$RESOURCE_LEASE_VCPU_TICKET"
    [ -n "$RESOURCE_LEASE_VCPU_TICKET_FD" ] && exec {RESOURCE_LEASE_VCPU_TICKET_FD}>&-
    RESOURCE_LEASE_VCPU_TICKET_FD=""
    RESOURCE_LEASE_VCPU_TICKET=""
}

# The first ticket whose owner still holds its lock. A ticket nobody holds
# was left by a runner that died, and is removed. The owner locks its ticket
# under a temporary name and renames it into place, so no live ticket is ever
# seen unlocked.
resource_lease_vcpu_queue_head() {
    local queue="$1" file probe
    shopt -s nullglob
    for file in "$queue"/*.ticket; do
        [ "$file" = "$RESOURCE_LEASE_VCPU_TICKET" ] && { printf '%s\n' "$file"; break; }
        # The owner can drop the ticket after the glob has found it.
        { exec {probe}<"$file"; } 2>/dev/null || continue
        if flock -n "$probe"; then
            rm -f "$file"
            exec {probe}<&-
            continue
        fi
        exec {probe}<&-
        printf '%s\n' "$file"
        break
    done
    shopt -u nullglob
}

# resource_lease_vcpu_ticket_take DIR TARGET -- queue this runner; the
# caller drops the ticket once it has its slots or gives up.
resource_lease_vcpu_ticket_take() {
    local dir="$1" target="$2" queue key tmp
    queue="$dir/queue"
    mkdir -p "$queue"
    key="$(resource_lease_vcpu_ticket_key "$(resource_lease_now)")"
    tmp="$queue/.$key.tmp"
    exec {RESOURCE_LEASE_VCPU_TICKET_FD}>"$tmp"
    flock -n "$RESOURCE_LEASE_VCPU_TICKET_FD"
    printf 'target=%s\nsession=%s\n' "$target" "${TAKIBI_SESSION:-unknown}" >"$tmp"
    RESOURCE_LEASE_VCPU_TICKET="$queue/$key.ticket"
    mv "$tmp" "$RESOURCE_LEASE_VCPU_TICKET"
}

# resource_lease_vcpu_queue_wait DIR DEADLINE -- return once this runner's
# ticket is the first live one; nonzero at the deadline.
resource_lease_vcpu_queue_wait() {
    local queue="$1/queue" deadline="$2" announced=0
    while [ "$(resource_lease_vcpu_queue_head "$queue")" != "$RESOURCE_LEASE_VCPU_TICKET" ]; do
        if [ "$announced" -eq 0 ]; then
            echo "[lease] queued for vCPUs behind earlier or longer lanes" >&2
            announced=1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "FAIL resource-lease: still queued for vCPUs after ${RESOURCE_LEASE_TIMEOUT_SECONDS}s" >&2
            return 1
        fi
        sleep 0.5
    done
    # GitHub issue #1981: scripts/lease_wait.py reads the queued line as a
    # wait until something follows it; say when the turn came.
    [ "$announced" -eq 0 ] || echo "[lease] reached the head of the vCPU queue" >&2
}

# -- A land's allcheck goes first (GitHub issue #1145) -------------------------
# Worker sessions run QEMU lanes in their worktrees, and those guests share
# the host with the land's allcheck: land allchecks rose from 3841 to 4477
# busy lane-seconds with no lane change, and two lands went red on an 80 s
# silence watchdog at host load 40-80 (#1021, #1080). The vCPU budget does
# not cover this: it counts guests, not the load their timing suffers. So
# scripts/land.sh holds land.lock exclusively from its first check until it
# exits (#1635: its prechecks too) and exports TAKIBI_LAND_ALLCHECK to them; every other QEMU runner waits for the
# lock (shared, released at once) before it asks for vCPUs, and says so. A
# lane already running when the land starts runs on. Heavy non-QEMU
# worker targets (slowcheck, allbuild, modelcheck's JVMs, fpga-*, Verilator) use
# the same admission wait before starting their work. One lock-route phase
# releases the host early (#2006, below). The lock is a flock,
# so a land that fails or is killed leaves nothing that blocks a worker.
resource_lease_land_lock() {
    printf '%s/land.lock\n' "$(resource_lease_dir)"
}

# resource_lease_land_hold TESTED -- hold land.lock in this shell for the
# rest of its life (land.sh, around its allcheck).
RESOURCE_LEASE_LAND_FD=""
resource_lease_land_hold() {
    local dir
    dir="$(resource_lease_dir)"
    mkdir -p "$dir"
    exec {RESOURCE_LEASE_LAND_FD}>"$(resource_lease_land_lock)"
    if ! flock -n "$RESOURCE_LEASE_LAND_FD"; then
        echo "[lease] waiting for another land: $(resource_lease_holder_line "$dir/land.holder")" >&2
        flock -w "$RESOURCE_LEASE_LAND_TIMEOUT_SECONDS" "$RESOURCE_LEASE_LAND_FD" || {
            echo "FAIL resource-lease: another land still held land.lock after" \
                 "${RESOURCE_LEASE_LAND_TIMEOUT_SECONDS}s" >&2
            return 1
        }
    fi
    resource_lease_write "$dir/land.holder" \
        "resource=land" \
        "session=${TAKIBI_SESSION:-unknown}" \
        "target=land allcheck ${1:-}" \
        "pid=$$" \
        "started=$(date +%H:%M:%S)"
    export TAKIBI_LAND_ALLCHECK=1
}

# GitHub issue #2006: a land phase whose verdict does not depend on host
# timing (land_route.sh, land_route_lane_needs_quiet) lets workers go on.
# land.lock itself stays held, so no second land can start; the land also
# holds land-release.lock exclusively while such a phase runs. A waiter that
# finds land.lock held and land-release.lock free waits, so a land that says
# nothing, or an older land.sh, still keeps the host quiet. Only the land's
# shell opens the release descriptor, after land.lock's, so every process
# that inherits the release also holds land.lock: a killed land cannot leave
# a release behind for the next one.
RESOURCE_LEASE_LAND_RELEASE_FD=""
resource_lease_land_release_lock() {
    printf '%s/land-release.lock\n' "$(resource_lease_dir)"
}

# resource_lease_land_quiet_release PHASE -- let waiting workers start. A
# release that cannot be taken leaves the host quiet, which is only slower.
resource_lease_land_quiet_release() {
    [ -n "$RESOURCE_LEASE_LAND_FD" ] || { echo "error: no land.lock held to release the host from" >&2; return 1; }
    [ -z "$RESOURCE_LEASE_LAND_RELEASE_FD" ] || return 0
    exec {RESOURCE_LEASE_LAND_RELEASE_FD}>"$(resource_lease_land_release_lock)"
    # A waiter's probe holds the lock shared for an instant.
    if ! flock -w 10 "$RESOURCE_LEASE_LAND_RELEASE_FD"; then
        exec {RESOURCE_LEASE_LAND_RELEASE_FD}>&-
        RESOURCE_LEASE_LAND_RELEASE_FD=""
        echo "[lease] could not release the host for $1; workers keep waiting" >&2
        return 0
    fi
    echo "[lease] $1 needs no quiet host: waiting workers may start"
}

# resource_lease_land_quiet_keep -- new worker runs wait again. An explicit
# unlock, not only a close: a child of the released phase that is still alive
# shares the descriptor and would keep the release.
resource_lease_land_quiet_keep() {
    [ -n "$RESOURCE_LEASE_LAND_RELEASE_FD" ] || return 0
    flock -u "$RESOURCE_LEASE_LAND_RELEASE_FD" || return 1
    exec {RESOURCE_LEASE_LAND_RELEASE_FD}>&-
    RESOURCE_LEASE_LAND_RELEASE_FD=""
    echo "[lease] the host is kept quiet again: new worker runs wait"
}

# Whether the land that holds land.lock has released the host.
resource_lease_land_released() {
    local fd
    exec {fd}>"$(resource_lease_land_release_lock)"
    if flock -n -s "$fd"; then exec {fd}>&-; return 1; fi
    exec {fd}>&-
    return 0
}

# GitHub issue #1683: land.lock stops new heavy runs, but one already running
# in another checkout ran on beside the land's allcheck (a worker's slowcheck
# on 2026-12-12; another allcheck in #1651), and the QEMU lanes stalled under
# that load. After taking land.lock, land.sh calls this: it returns once no
# other checkout has a `make` running, printing which ones it waits for. It
# never refuses the land: after TAKIBI_LAND_OVERLAP_WAIT_SECONDS (default
# 600) it proceeds and prints the overlap, which land.sh keeps in its log,
# and each failed lane's MANIFEST names the concurrent make checkouts again
# (scripts/archive_kernel_failure.sh). RESOURCE_LEASE_OTHERS_CMD replaces the
# lister for the controls (scripts/slowcheck_resource_lease.sh).
RESOURCE_LEASE_POLL_SECONDS="${RESOURCE_LEASE_POLL_SECONDS:-10}"
RESOURCE_LEASE_LAND_POLL_SECONDS="${RESOURCE_LEASE_LAND_POLL_SECONDS:-10}"
resource_lease_others() {
    local listed top marker waiting
    if [ -n "${RESOURCE_LEASE_OTHERS_CMD:-}" ]; then
        listed="$(eval "$RESOURCE_LEASE_OTHERS_CMD")"
    else
        listed="$(python3 "$(dirname "${BASH_SOURCE[0]}")/host_load.py" --others)"
    fi
    # A checkout whose make is itself queued on land.lock (a live marker
    # from resource_lease_land_wait) is not running beside the land:
    # waiting for it would wait for ourselves.
    for top in $listed; do
        waiting=""
        for marker in "$(resource_lease_dir)"/land-waiting/*; do
            [ -f "$marker" ] || continue
            if kill -0 "${marker##*/}" 2>/dev/null; then
                [ "$(cat "$marker")" = "$top" ] && waiting=1
            else
                rm -f "$marker"
            fi
        done
        [ -n "$waiting" ] || printf '%s\n' "$top"
    done
}

resource_lease_aggregates_wait() {
    local others deadline said="" bound="${TAKIBI_LAND_OVERLAP_WAIT_SECONDS:-600}"
    deadline=$((SECONDS + bound))
    while others="$(resource_lease_others)"; [ -n "$others" ]; do
        if [ "$others" != "$said" ]; then
            echo "[lease] waiting for make in other checkouts to finish before the land's allcheck:" \
                 $others
            said="$others"
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "[lease] overlap: proceeding after ${bound}s beside make in other checkouts:" \
                 $others
            return 0
        fi
        sleep "$RESOURCE_LEASE_POLL_SECONDS"
    done
    [ -n "$said" ] && echo "[lease] other checkouts finished"
    return 0
}

# Return once no land's allcheck runs; nonzero after the lease timeout.
# GitHub issue #1854: a wait for a land is a receipt beside the vCPU waits,
# so a worker's lane timing separates waiting from running.
resource_lease_land_record_wait() {
    local target="$1" began="$2" ended="$3"
    [ -n "${TAKIBI_LANE_TIMING_DIR:-}" ] || return 0
    mkdir -p "$TAKIBI_LANE_TIMING_DIR" 2>/dev/null || return 0
    target="$(printf '%s' "${TAKIBI_AWAIT_TIMING_LANE:-$target}" | tr -d '"\\')"
    printf '{"lane":"%s","wait_start":%s,"ended":%s}\n' "$target" "$began" "$ended" \
        >>"$TAKIBI_LANE_TIMING_DIR/land-lock.waits" 2>/dev/null || true
}

# resource_lease_land_wait [TARGET [load]] -- wait for the land to end. With
# `load`, the caller waits only because of the load it adds, and also goes on
# once the land releases the host (#2006). A caller that shares anything else
# with the land (the pinned takibi-hardware checkout, the FPGA board) must
# not say `load`.
resource_lease_land_wait() {
    local fd lock target="${1:-QEMU}" kind="${2:-whole}"
    [ -n "${TAKIBI_LAND_ALLCHECK:-}" ] && return 0
    lock="$(resource_lease_land_lock)"
    mkdir -p "$(dirname "$lock")"
    exec {fd}>"$lock"
    if flock -n -s "$fd"; then
        exec {fd}>&-
        return 0
    fi
    local holder
    holder="$(resource_lease_dir)/land.holder"
    if [ "$kind" = load ] && resource_lease_land_released; then
        exec {fd}>&-
        echo "[lease] starting $target beside a land that released the host:" \
             "$(resource_lease_holder_line "$holder")" >&2
        return 0
    fi
    local began marker deadline left outcome=""
    began="$(resource_lease_now)"
    echo "[lease] waiting for a land's allcheck to finish before starting $target:" \
         "$(resource_lease_holder_line "$holder")" >&2
    # GitHub issue #1683: name this checkout as queued, not running, for
    # the land's resource_lease_aggregates_wait.
    marker="$(resource_lease_dir)/land-waiting/$$"
    mkdir -p "${marker%/*}"
    git rev-parse --show-toplevel 2>/dev/null >"$marker" || pwd >"$marker"
    deadline=$((SECONDS + RESOURCE_LEASE_LAND_TIMEOUT_SECONDS))
    while [ -z "$outcome" ]; do
        left=$((deadline - SECONDS))
        if [ "$left" -le 0 ]; then
            outcome=expired
        else
            # Only a `load` waiter has a release to look for between slices.
            if [ "$kind" = load ] && [ "$left" -gt "$RESOURCE_LEASE_LAND_POLL_SECONDS" ]; then
                left="$RESOURCE_LEASE_LAND_POLL_SECONDS"
            fi
            if flock -s -w "$left" "$fd"; then
                outcome=finished
            elif [ "$kind" = load ] && resource_lease_land_released; then
                outcome=released
            fi
        fi
    done
    rm -f "$marker"
    exec {fd}>&-
    if [ "$outcome" = expired ]; then
        echo "FAIL resource-lease: a land's allcheck still ran after" \
             "${RESOURCE_LEASE_LAND_TIMEOUT_SECONDS}s: $(resource_lease_holder_line "$holder")" >&2
        resource_lease_land_record_wait "$target" "$began" null
        return 1
    fi
    resource_lease_land_record_wait "$target" "$began" "$(resource_lease_now)"
    if [ "$outcome" = released ]; then
        echo "[lease] the land released the host; starting $target" >&2
    else
        echo "[lease] the land's allcheck finished" >&2
    fi
}

# Match the worker worktree convention used by resource_lease_run_suite.
# The targets named here wait for the land only because of the load they add;
# any other one (hardware-*, fpga-*, fb-contract-check, a new target) also
# shares the pinned takibi-hardware checkout or a board with the lock route's
# simulator and waits for the whole land (#2006).
resource_lease_worker_land_wait() {
    local root kind=whole
    case "$1" in slowcheck|allbuild|modelcheck) kind=load ;; esac
    root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    case "$root" in
        */.claude/worktrees/*) resource_lease_land_wait "$1" "$kind" ;;
    esac
}

# resource_lease_vcpu_acquire N [TARGET] -- hold N slots in this shell.
resource_lease_vcpu_acquire() {
    local want="$1" target="${2:-$0}"
    local have budget dir alloc fd need i deadline announced=0 began
    local -a held

    case "$want" in ''|*[!0-9]*|0) echo "error: vCPU lease needs a positive count, got '$want'" >&2; return 1;; esac
    have="$(resource_lease_vcpu_held)"
    [ "$have" -ge "$want" ] && return 0
    resource_lease_land_wait QEMU load || return 1
    budget="$(resource_lease_vcpu_budget)"
    if [ -z "${TAKIBI_LAND_ALLCHECK:-}" ]; then
        budget="$(resource_lease_vcpu_worker_cap)"
    fi
    if [ "$want" -gt "$budget" ]; then
        echo "error: a guest of $want vCPUs can never fit the budget of $budget" >&2
        return 1
    fi

    began="$(resource_lease_now)"
    dir="$(resource_lease_vcpu_dir)"
    mkdir -p "$dir"
    resource_lease_vcpu_ticket_take "$dir" "$target"
    resource_lease_vcpu_wait_begin "$want" "$target" "$began"
    deadline=$((SECONDS + RESOURCE_LEASE_TIMEOUT_SECONDS))
    while :; do
        resource_lease_vcpu_queue_wait "$dir" "$deadline" || {
            resource_lease_vcpu_wait_end null
            return 1
        }
        exec {alloc}>"$dir/alloc.lock"
        if ! flock -n "$alloc"; then
            echo "[lease] waiting for the vCPU allocator (another runner is waiting for slots)" >&2
            announced=1
            if ! flock -w "$RESOURCE_LEASE_TIMEOUT_SECONDS" "$alloc"; then
                echo "FAIL resource-lease: the vCPU allocator was still held after ${RESOURCE_LEASE_TIMEOUT_SECONDS}s" >&2
                exec {alloc}>&-
                resource_lease_vcpu_wait_end null
                return 1
            fi
        fi

        need="$want"
        held=()
        while :; do
            for ((i = 0; i < budget && need > 0; i++)); do
                exec {fd}>"$dir/slot.$i.lock"
                if flock -n "$fd"; then
                    resource_lease_write "$dir/slot.$i.holder" \
                        "session=${TAKIBI_SESSION:-unknown}" \
                        "target=$target" \
                        "pid=$$" \
                        "started=$(date +%H:%M:%S)"
                    held+=("$fd")
                    need=$((need - 1))
                else
                    exec {fd}>&-
                fi
            done
            [ "$need" -eq 0 ] && break 2
            if [ "$announced" -eq 0 ]; then
                echo "[lease] waiting for $need more of $want vCPUs (budget $budget):" \
                     "$(resource_lease_vcpu_holders)" >&2
                announced=1
            fi
            if [ "$SECONDS" -ge "$deadline" ]; then
                echo "FAIL resource-lease: $want vCPUs were not free after" \
                     "${RESOURCE_LEASE_TIMEOUT_SECONDS}s: $(resource_lease_vcpu_holders)" >&2
                for fd in "${held[@]}"; do exec {fd}>&-; done
                exec {alloc}>&-
                resource_lease_vcpu_wait_end null
                return 1
            fi
            sleep 0.5
            # A longer lane queued behind this one while it waited (#927):
            # give back the partial hold and the allocator, and queue again.
            if [ "$(resource_lease_vcpu_queue_head "$dir/queue")" != "$RESOURCE_LEASE_VCPU_TICKET" ]; then
                for fd in "${held[@]}"; do exec {fd}>&-; done
                exec {alloc}>&-
                continue 2
            fi
        done
    done
    exec {alloc}>&-
    resource_lease_vcpu_wait_end "$(resource_lease_now)"
    [ "$announced" -eq 0 ] || echo "[lease] got $want vCPUs" >&2
}

resource_lease_vcpu_status() {
    local dir budget file busy=0
    dir="$(resource_lease_vcpu_dir)"
    budget="$(resource_lease_vcpu_budget)"
    shopt -s nullglob
    for file in "$dir"/slot.*.lock; do
        (exec 6>"$file" && flock -n 6) 2>/dev/null || busy=$((busy + 1))
    done
    shopt -u nullglob
    printf '%-8s %d of %d held%s\n' vcpu "$busy" "$budget" \
        "$([ "$busy" -eq 0 ] || printf ': %s' "$(resource_lease_vcpu_holders)")"
}
