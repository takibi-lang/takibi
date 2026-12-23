#!/usr/bin/env bash
# Publish finished work: rebase onto origin/main, run a clean `make allcheck`
# on the rebased HEAD, and fast-forward push exactly that commit when it is
# green. This is the only route by which an agent pushes (AGENTS.md, "Git and
# GitHub safety boundary"; .agents/skills/land/SKILL.md). A direct `git push`
# stays denied in the agents' permission settings; this script exists so the
# rule "the pushed commit is the tested commit" is enforced by code rather
# than remembered.
#
# A push that changes only paths listed in scripts/land_light_paths runs
# `make langcheck` instead of the clean allcheck (see that file for why the
# list names what may skip rather than what must be checked). A push that
# changes hardware.lock plus only those paths or scripts/land_lock_paths runs
# langcheck and the lanes that read hardware.lock (#1687). Run
# scripts/land_route.sh for the route without landing.
#
# Ready branches land through the queue (GitHub issue #1852): `python3
# scripts/land_queue.py add <branch>` queues one, and `scripts/land.sh
# --queue` lands the whole queue as one stack under one allcheck, bisecting a
# red stack so its green prefix still lands (see scripts/land_queue.py). A
# plain run (one branch fast-forwarded into main) refuses while another
# queued entry is not in HEAD, unless TAKIBI_LAND_SINGLE_REASON names why;
# the override is logged.
#
# Exit status:
#   0  pushed (or nothing to push)
#   1  a quick gate, clean or allcheck failed; the lane and log path are printed
#   2  precondition failed: dirty tree, wrong branch, or missing space review
#   3  origin/main moved during the check; run again from the start
#   4  the rebase stopped on a conflict that scripts/checkpoint_rebase.py
#      does not resolve (it resolves docs/SPACE_CHECKPOINT.json, and a
#      kernel/models/README.md conflict in Reviewed stamps only); resolve
#      it, then run again
#   5  ABORTED-infra: allcheck was red, and every failed lane was still
#      queued for vCPUs (its lease wait was never granted: GitHub issue
#      #1907); nothing is pushed, and the land queue blames no branch
#
# The allcheck output is kept under .git/takibi-land/, one log per attempt
# (allcheck-<sha>-<n>.log, each with "land: phase" timestamp lines: GitHub
# issue #1857), so a symptom can be
# matched against docs/KNOWN_INTERMITTENTS.md after the run, and so are the
# failing lanes' captures (failures/), each bounded to the newest few. A
# failed allcheck also keeps every lane capture it wrote under
# .git/takibi-land/<sha>-<n>/, one directory per attempt like the log
# (GitHub issues #875, #1865).

set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2

# GitHub issue #1857: per-phase timestamps, so a land's wall time can be
# attributed (precheck, clean, allcheck, push) without guessing. The phases
# before the log exists are stamped here and written once it is opened.
land_started=$(date +%s)
land_stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
land_started_at=$(land_stamp)

queue_mode=
case "${1:-}" in
    '') ;;
    --queue) queue_mode=1 ;;
    *) echo "usage: scripts/land.sh [--queue]" >&2; exit 2 ;;
esac

branch=$(git symbolic-ref --quiet --short HEAD) || {
    echo "land: detached HEAD; check out main first" >&2
    exit 2
}
if [ "$branch" != "main" ]; then
    echo "land: on branch '$branch', not main" >&2
    exit 2
fi
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "land: uncommitted changes to tracked files; commit them first (never stashed here)" >&2
    exit 2
fi
# GitHub issue #1771: the gates build the working tree, so an untracked file
# a tracked one names (a forgotten `git add`) would pass every gate and be
# missing from the pushed commit. Ignored build outputs are not listed.
untracked=$(git ls-files --others --exclude-standard)
if [ -n "$untracked" ]; then
    printf '%s\n' "$untracked" | sed 's/^/land: untracked file: /' >&2
    echo "land: untracked files the gates would build with; add or ignore them (never cleaned here)" >&2
    exit 2
fi

# GitHub issue #1852: the queue run rebases the queued heads into one stack
# and runs this script, plainly, on each stack top it tests.
if [ -n "$queue_mode" ]; then
    exec python3 scripts/land_queue.py land
fi
# A single-branch land is refused while other ready entries wait in the
# queue (they would each pay their own allcheck); a logged reason overrides.
pre_rebase=$(git rev-parse HEAD)
if ! queue_guard=$(python3 scripts/land_queue.py guard --head "$pre_rebase"); then
    exit 2
fi

# A rebase writes commits, and git refuses to when no identity is configured
# (a fresh container has none). Every commit being replayed keeps its own
# author; the committer is taken from HEAD's author, for this one command
# only -- never written to any git config (AGENTS.md, "Git and GitHub safety
# boundary"). An agent identity set in the environment wins.
#
# The rebase goes through scripts/checkpoint_rebase.py (#832): a stop whose
# only unmerged path is docs/SPACE_CHECKPOINT.json takes origin/main's side,
# and the branch's own review is re-recorded for the rebased head in a new
# commit. A kernel/models/README.md conflict in Reviewed stamps only is
# merged and restamped in its own commit first (#833). Those commits are what
# space_checkpoint and the full check below test.
# A conflict in any other path stops here exactly as a plain rebase would.
echo "land: syncing with origin/main"
if ! git fetch --quiet origin main; then
    echo "land: fetch failed" >&2
    exit 4
fi
GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-$(git log -1 --format=%an)}" \
GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-$(git log -1 --format=%ae)}" \
    python3 scripts/checkpoint_rebase.py --onto origin/main
status=$?
if [ "$status" -eq 2 ]; then
    echo "land: current space checkpoint required; see docs/SPACE_REVIEW.md" >&2
    exit 2
elif [ "$status" -ne 0 ]; then
    echo "land: the rebase stopped; resolve it, then run land again" >&2
    exit 4
fi

rebased_at=$(land_stamp)
rebased_seconds=$(( $(date +%s) - land_started ))

tested=$(git rev-parse HEAD)
if [ "$tested" = "$(git rev-parse origin/main)" ]; then
    echo "land: nothing to push; HEAD is origin/main ($tested)"
    exit 0
fi

# GitHub issue #2449: GitHub shows a pull request as merged only when its
# approved head is an ancestor of main. HEAD cannot move between here and the
# push (checked below), so this verdict is about the pushed commit.
if ! python3 scripts/pull_merge.py check origin/main "$tested"; then
    echo "land: a pull request's commits were rewritten; nothing was pushed" >&2
    exit 2
fi

# Review space at a completed unit, before taking hardware time. A source
# fingerprint prevents an earlier assessment from silently covering new code.
if ! python3 scripts/space_checkpoint.py --base origin/main --head "$tested"; then
    echo "land: current space checkpoint required; see docs/SPACE_REVIEW.md" >&2
    exit 2
fi

# GitHub issue #1708: a range that closes an issue must also retire that
# issue's known-intermittent row. The open-issue gate cannot see this until
# the push has closed the issue, so the next land would fail instead.
if ! python3 scripts/find_stale_issue_workarounds.py --closing-range origin/main "$tested"; then
    echo "land: retire or re-attribute the closed issue's row in docs/KNOWN_INTERMITTENTS.md" >&2
    exit 2
fi

# Retire source trust counts with a reviewed ledger entry before either route.
if ! python3 scripts/check_trust_ledger.py --require-attributed-falls; then
    echo "land: current trust ledger required; see TRUSTED_BASE.md" >&2
    exit 1
fi

log_dir=".git/takibi-land"
mkdir -p "$log_dir"
# GitHub issue #1857: one log per attempt. A re-land of the same commit (a
# rerun after a red, or a queue bisection probing a prefix again) used to
# truncate the earlier run's log, so its failure and its timing were lost.
# The first attempt is allcheck-<sha>-1.log, the next -2, and so on.
attempt=1
while [ -e "$log_dir/allcheck-$tested-$attempt.log" ]; do
    attempt=$((attempt + 1))
done
log="$log_dir/allcheck-$tested-$attempt.log"

# GitHub issue #1555: a weekly full land re-runs every reused lane, the
# backstop for an inventory that missed an input.
last_full=$(cat "$log_dir/last-full-land" 2>/dev/null || echo 0)
case "$last_full" in ''|*[!0-9]*) last_full=0 ;; esac
if [ "${TAKIBI_LAND_FULL:-}" != 1 ] && [ $(( $(date +%s) - last_full )) -ge $(( 7 * 86400 )) ]; then
    echo "land: NOTICE a full land is due (none in 7 days): run TAKIBI_LAND_FULL=1 scripts/land.sh"
fi

# `make clean` below removes _build, and with it every failing lane's archived
# capture (scripts/archive_kernel_failure.sh writes them there). An
# intermittent failure's raw transcript is exactly what a diagnosis needs, and
# the next land run used to destroy it (GitHub issue #657 lost one this way).
# Move them out first, and keep only the newest few of each kind: this
# directory sits in .git, where nothing else prunes it, so an unbounded copy
# per run would fill the disk unnoticed.
keep_failure_archives=5
keep_allcheck_logs=30
failure_root="$log_dir/failures"
for archive_dir in _build/*-failures; do
    [ -d "$archive_dir" ] || continue
    mkdir -p "$failure_root"
    mv "$archive_dir" "$failure_root/$(basename "$archive_dir")-$(date -u +%Y%m%dT%H%M%SZ)-$$"
done
prune_newest() {
    # prune_newest KEEP PATH... : delete all but the newest KEEP entries.
    local keep="$1"
    shift
    [ "$#" -gt 0 ] || return 0
    ls -1dt -- "$@" 2>/dev/null | tail -n +"$((keep + 1))" | while IFS= read -r stale; do
        rm -rf -- "$stale"
    done
}
if [ -d "$failure_root" ]; then
    prune_newest "$keep_failure_archives" "$failure_root"/*
fi
prune_newest "$keep_allcheck_logs" "$log_dir"/allcheck-*.log

# GitHub issue #875: a failed allcheck's lane captures, kept where no rerun
# writes. Only some runners archive their own failure
# (scripts/archive_kernel_failure.sh), and a lane rerun to reproduce the
# failure overwrote the failing uart.log and net-peer.log of those that do
# not before anyone read them (#873's first samples, #854, #876). `make
# clean` ran just before allcheck, so every _build/kernel-* directory is this
# run's: copy them all rather than guess which lane failed -- the passing
# captures beside the failing one are the comparison a diagnosis wants.
# Disk images are copies of the built image and are left out; the newest few
# commits' copies are kept.
keep_land_captures=5
keep_failed_captures() {
    # GitHub issue #1865: per attempt, as the log is (#1857). A shared
    # <sha>/ directory merged a re-land's captures into the earlier
    # attempt's, so neither run's transcript could be read on its own.
    local dest="$log_dir/$tested-$attempt"
    local kept=0
    local capture
    for capture in _build/kernel-*; do
        [ -d "$capture" ] || continue
        mkdir -p "$dest"
        if rsync -a --exclude='*.img' "$capture" "$dest/"; then
            kept=$((kept + 1))
        fi
    done
    # GitHub issue #1956: in the log too. Only stderr said where they went,
    # so a reader of the allcheck log alone took the captures for deleted
    # with the clean tree (they were here all along).
    echo "land: kept $kept lane capture(s) of the failed check in $dest" | tee -a "$log" >&2
    # GitHub issue #1997: beside each, the path its runner printed ("archived
    # full capture to:"). That is the path a reader finds first, and it is
    # gone once _build is cleaned.
    local archive capture_dir
    for archive in "$dest"/*-failures/*/MANIFEST; do
        [ -f "$archive" ] || continue
        capture_dir=$(dirname "$archive")
        echo "land: failure archive $capture_dir (was $PWD/_build/${capture_dir#"$dest"/}): $(head -n 1 "$archive")" | tee -a "$log" >&2
    done
    # The bare <sha> form is what land.sh wrote before #1865.
    prune_newest "$keep_land_captures" "$log_dir"/????????????????????????????????????????-* \
        "$log_dir"/????????????????????????????????????????
}

# The route (scripts/land_route.sh, GitHub issue #1687). light: every changed
# path is in scripts/land_light_paths, and langcheck alone runs, since its
# checks read the listed documents too. lock: hardware.lock changed and every
# other path is in land_light_paths or scripts/land_lock_paths; langcheck and
# every lane that reads hardware.lock run. Anything else, an empty diff (a
# merge that changes no file) or a missing list takes the full route.
# `scripts/land_route.sh` alone prints the same decision without landing.
. scripts/land_route.sh
route=$(git diff --no-renames --name-only origin/main "$tested" | land_route_decide)

: > "$log"
land_phase() {
    # land_phase NAME: "land: phase NAME at <UTC> (+<s>s)", seconds since
    # land.sh started, in this attempt's log and on stdout (#1857).
    printf 'land: phase %s at %s (+%ss)\n' "$1" "$(land_stamp)" "$(( $(date +%s) - land_started ))" | tee -a "$log"
}
trap 'land_phase "exit $?"' EXIT
# The route is the receipt's first line, and routes.tsv keeps one row per
# land, so the weekly full land (D43) and the next full land are known to
# cover what a light or lock land skipped.
echo "land: route $route for $tested" | tee -a "$log"
[ -z "$queue_guard" ] || printf '%s\n' "$queue_guard" | tee -a "$log"
printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tested" "$route" >> "$log_dir/routes.tsv"
echo "land: attempt $attempt for $tested" | tee -a "$log"
echo "land: phase start at $land_started_at (+0s)" | tee -a "$log"
echo "land: phase rebased at $rebased_at (+${rebased_seconds}s)" | tee -a "$log"
# GitHub issue #1145, #1635 (maintainer decision D42 (2), 2026-12-10): from
# here until land.sh exits, land.lock is held, so new vCPU leases, model
# checks and other heavy lanes started by other sessions wait with a one-line
# message; leases already held run on, and the land's own lanes
# (TAKIBI_LAND_ALLCHECK) do not wait. The lock is a flock on a descriptor of
# this shell and its children, so a land that fails or is killed leaves no
# state behind. The coordinator no longer asks workers to hold heavy runs.
. scripts/vcpu_lease.sh
if ! resource_lease_land_hold "$tested"; then
    echo "land: FAIL taking the land lock on $tested" >&2
    exit 1
fi
# GitHub issue #1683: a run already going in another checkout when the lock
# was taken runs on. Wait it out up to TAKIBI_LAND_OVERLAP_WAIT_SECONDS, then
# proceed; the overlap, if any, is named in this log. Never a refusal.
land_phase lease-wait
resource_lease_aggregates_wait 2>&1 | tee -a "$log"
if [ "$route" = light ]; then
    echo "land: every changed path is in scripts/land_light_paths; make langcheck only on $tested (log: $log)"
    land_phase "light langcheck"
    make langcheck 2>&1 | tee -a "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -ne 0 ]; then
        echo "land: FAIL light langcheck on $tested; log: $log" >&2
        exit 1
    fi
elif [ "$route" = lock ]; then
    # GitHub issue #1687: the kernel QEMU and board lanes never read
    # hardware.lock. langcheck runs hardware-lock-check and
    # fb-contract-compile; the lanes below are the rest that read it.
    if ! lock_lanes=$(land_route_lock_lanes); then
        echo "land: FAIL listing the lock route's lanes on $tested" >&2
        exit 1
    fi
    echo "land: hardware.lock and record paths only; langcheck and the lanes that read hardware.lock on $tested (log: $log)"
    for lane in langcheck $lock_lanes; do
        land_phase "lock $lane"
        echo "land: lock route $lane on $tested (log: $log)" | tee -a "$log"
        # GitHub issue #2006: a lane no host clock can fail lets waiting
        # workers start; land.lock stays held. Not in a pipeline: the lock
        # belongs to this shell.
        if land_route_lane_needs_quiet "$lane"; then
            if ! resource_lease_land_quiet_keep >> "$log"; then
                echo "land: FAIL keeping the host quiet for $lane on $tested; log: $log" >&2
                exit 1
            fi
        else
            resource_lease_land_quiet_release "$lane" >> "$log" 2>&1
        fi
        make "$lane" 2>&1 | tee -a "$log"
        status=${PIPESTATUS[0]}
        if [ "$status" -ne 0 ]; then
            echo "land: FAIL lock route $lane on $tested; log: $log" >&2
            exit 1
        fi
    done
else
    # GitHub issue #1569 (maintainer decision D17 (A), 2026-12-09): before
    # any lane runs, estimate the branch's allcheck lane CPU delta from the
    # kept green receipts and project the total against
    # check_lane_budget.py's limit. A WARNING only: it never stops a land.
    # Refusing here would stop every land while the kept receipts are over
    # the budget, and a solo estimate is not an allcheck receipt. Only the
    # coordinator's land changes the budget (D21).
    land_phase lane-delta
    echo "land: lane CPU estimate for $tested against the kept green receipts (warning only; log: $log)"
    python3 scripts/lane_delta.py --base origin/main --head "$tested" 2>&1 | tee -a "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 1 ]; then
        echo "land: WARNING the projected allcheck lane CPU is over the budget; the land continues" | tee -a "$log"
    elif [ "$status" -ne 0 ]; then
        echo "land: WARNING lane-delta could not estimate (exit $status); the land continues" | tee -a "$log"
    fi

    # Fail on the cheap static gates before a clean destroys build products
    # or starts any long aggregate/hardware lane. The full clean allcheck
    # below still tests exactly this rebased commit before publication, and
    # runs langcheck, test and linuxcheck itself. GitHub issue #1852: test
    # and linuxcheck were prechecked too, and ran twice per land (~6-8 min
    # with the builds they need); none of 22 lands measured failed there.
    for lane in langcheck; do
        land_phase "precheck $lane"
        echo "land: precheck $lane on $tested (log: $log)"
        make "$lane" 2>&1 | tee -a "$log"
        status=${PIPESTATUS[0]}
        if [ "$status" -ne 0 ]; then
            echo "land: FAIL precheck $lane on $tested; log: $log" >&2
            exit 1
        fi
    done

    land_phase clean
    echo "land: make clean && make allcheck on $tested (log: $log)"
    if ! make clean >> "$log" 2>&1; then
        echo "land: FAIL clean on $tested; log: $log" >&2
        exit 1
    fi
    # GitHub issue #1555: allowlisted QEMU lanes whose declared inputs are
    # unchanged reuse their last green verdict (scripts/lane_cache.py);
    # TAKIBI_LAND_FULL=1 runs every lane. Board lanes always run.
    cache_dir="$log_dir/lane-cache-run"
    rm -rf "$cache_dir"
    mkdir -p "$cache_dir"
    : > "$cache_dir/reused"
    export TAKIBI_LANE_CACHE_TESTED="$tested" TAKIBI_LANE_CACHE_DIR="$PWD/$cache_dir"
    if [ "${TAKIBI_LAND_FULL:-}" = 1 ]; then
        echo "land: TAKIBI_LAND_FULL=1: every lane runs, no verdict is reused" | tee -a "$log"
    fi
    land_phase allcheck
    # A stale receipt must not judge this run (#1907); allcheck makes it anew.
    rm -rf _build/lane-timing
    make allcheck 2>&1 | tee -a "$log"
    status=${PIPESTATUS[0]}
    reused_lanes=$(python3 scripts/lane_cache.py report | tr '\n' ' ')
    echo "land: lanes reused, not run: ${reused_lanes:-none}" | tee -a "$log"
    if [ "$status" -ne 0 ]; then
        echo "land: FAIL allcheck on $tested; log: $log" >&2
        keep_failed_captures
        # GitHub issue #1907: a red whose every failed lane never got its
        # vCPUs says nothing about the commit. Still red, still not pushed.
        # Both the status and the verdict line: a helper that did not run
        # (or a stub) must never excuse a red.
        starved=$(python3 scripts/summarize_lane_timing.py --lease-starved _build/lane-timing 2>/dev/null) \
            || starved=""
        if [[ "$starved" == lease-starved:* ]]; then
            echo "$starved" | tee -a "$log"
            echo "land: ABORTED-infra on $tested: every failed lane was still queued for vCPUs; run land again" | tee -a "$log" >&2
            exit 5
        fi
        exit 1
    fi
    # GitHub issue #1598 (maintainer decision D39): the lane CPU budget
    # judges this run's own receipts, here, before anything records it: a
    # refused run commits no cached verdict, keeps no green copy and is not
    # pushed. A run that reused lanes takes their kept green figures.
    land_phase budget
    judge=(--judge _build/lane-timing)
    if ! python3 scripts/lane_cache.py full-run; then
        judge+=("$(git rev-parse --path-format=absolute --git-common-dir)/takibi-land/lane-timing-green")
    fi
    python3 scripts/check_lane_budget.py "${judge[@]}" 2>&1 | tee -a "$log"
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        echo "land: FAIL this allcheck is over the lane CPU budget on $tested; log: $log" >&2
        exit 1
    fi
    # Only a green allcheck records, and only the lanes it ran.
    python3 scripts/lane_cache.py commit | tee -a "$log"
    if [ "${TAKIBI_LAND_FULL:-}" = 1 ]; then
        date +%s > "$log_dir/last-full-land"
    fi
    # GitHub issue #1123: the lane-budget precheck measures only a green
    # allcheck's receipts. A red run's (a hung lane, and lanes queued behind
    # it) stay in _build/lane-timing for diagnosis, and `make clean` would
    # remove a copy kept under _build, so the copy lives in the git dir.
    # GitHub issue #1555: a run that reused verdicts has no receipts for
    # those lanes, so its sum would lower the budget baseline. Only a run in
    # which every lane ran replaces the kept receipts.
    if python3 scripts/lane_cache.py full-run; then
        if ! python3 scripts/check_lane_budget.py --keep-green _build/lane-timing; then
            echo "land: FAIL keeping the green lane receipts on $tested" >&2
            exit 1
        fi
    else
        echo "land: lanes were reused; the lane budget keeps the last full run's receipts" | tee -a "$log"
    fi
    # GitHub issue #1287: one line of this run's figures. Never stops a land.
    python3 scripts/land_figures.py record "$tested" "$log" || true
fi

# The check built from the working tree, not from the commit: a tracked file
# edited while it ran means the green result was for a tree nobody will
# push (2026-10-04, an edit made for the next change during a land).
# Untracked files are not refused here: the precondition refused any before
# the gates (#1771), so one that appeared during them is a build leak, which
# scripts/untracked_leaks.py reports, not a source the commit forgot.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "land: tracked files changed during the check; refusing to push a commit the check did not build" >&2
    exit 2
fi
if [ "$(git rev-parse HEAD)" != "$tested" ]; then
    echo "land: HEAD moved during the check; refusing to push an untested commit" >&2
    exit 2
fi
land_phase push
git fetch --quiet origin main
if ! git merge-base --is-ancestor origin/main "$tested"; then
    echo "land: origin/main moved during the check; run land again from the start" >&2
    exit 3
fi
if ! git push origin "$tested:refs/heads/main"; then
    echo "land: push rejected; run land again from the start" >&2
    exit 3
fi
echo "land: pushed $tested"
python3 scripts/land_queue.py landed --head "$pre_rebase" || true
# GitHub issue #1158 (maintainer, 2026-12-09): only a notice when the newest
# docs/perf/ record is seven or more days old. The measurement is a separate
# job (make perf-weekly); nothing here measures or can fail the land.
python3 scripts/perf_records.py due || true
# GitHub issue #1637: the weekly full set (make fullcheck, D43) stamps
# <git common dir>/takibi-land/fullcheck-pass when green. Only a notice, as
# above: it is a separate job, never inside land.
fullcheck_stamp="$(git rev-parse --git-common-dir)/takibi-land/fullcheck-pass"
if [ ! -f "$fullcheck_stamp" ]; then
    echo "land: fullcheck due: no green weekly full set recorded; run 'make fullcheck' as a separate job when no land is queued (#1637)"
elif [ -n "$(find "$fullcheck_stamp" -mtime +6 2>/dev/null)" ]; then
    echo "land: fullcheck due: the last green weekly full set is $(cut -d' ' -f2 "$fullcheck_stamp"); run 'make fullcheck' as a separate job when no land is queued (#1637)"
fi
