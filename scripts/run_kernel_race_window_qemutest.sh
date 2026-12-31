#!/usr/bin/env bash
# GitHub issue #615: one named race window, widened on purpose.
#
# scripts/build_qemu_race_window.py builds two QEMU kernels from a source
# overlay: the window "armed", with a spin at its opening, and "reverted",
# armed with the check the window exercises also removed. The ordinary QEMU
# suite runs on each:
#
#   armed     must pass every view -- the window is survivable with the check.
#   reverted  must fail, and the UART must show the reverted check's own
#             signature. A reverted run that fails for any other reason, or
#             passes, says the window is not being crossed.
#
# KERNEL_QEMU_RACE_WINDOW names the window. KERNEL_QEMU_RACE_WINDOW_SIGNATURE
# is an extended regex for the line the reverted kernel must print -- a
# fail-stop activity, or a starvation report for a check whose absence stalls
# rather than faults. The ports are passed
# through to scripts/run_kernel_qemutest.sh; the two runs are sequential.
set -euo pipefail

trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINDOW="${KERNEL_QEMU_RACE_WINDOW:?KERNEL_QEMU_RACE_WINDOW names the window}"
# skip: no reverted kernel here, because the build refuses the defect on every
# land; the weekly lane boots it (#2868).
REVERTED="${KERNEL_QEMU_RACE_WINDOW_REVERTED:-run}"
SIGNATURE="${KERNEL_QEMU_RACE_WINDOW_SIGNATURE:-}"
if [ "$REVERTED" != skip ] && [ -z "$SIGNATURE" ]; then
    echo "FAIL kernel/qemu race-window $WINDOW: KERNEL_QEMU_RACE_WINDOW_SIGNATURE names the reverted signature" >&2
    exit 1
fi
ARTIFACT_DIR="${KERNEL_QEMU_RACE_WINDOW_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-race-window-qemu}"
ROOT="$ARTIFACT_DIR/$WINDOW"
LABEL="kernel/qemu race-window $WINDOW"

# Keep the direct runner as the live chain root for its child launches.
export TAKIBI_LANE_ROOT_PID="${TAKIBI_LANE_ROOT_PID:-$$}"
. "$REPO_ROOT/scripts/qemu_lane_owner.sh"
qemu_lane_owner_claim || exit 1

# suite: the ordinary QEMU suite, whose UART capture carries the signature.
# churn: scripts/run_kernel_churn.py's workload through the QEMU shell, for a
# window only concurrent siblings reach (#633); its transcript carries it.
WORKLOAD="${KERNEL_QEMU_RACE_WINDOW_WORKLOAD:-suite}"
# GitHub issue #1802 (slice 5): a comma list of shared armed windows this
# lane's armed boot arms together (it must include WINDOW). The other
# windows' lanes then set KERNEL_QEMU_RACE_WINDOW_ARMED=combined.
ARMED_WITH="${KERNEL_QEMU_RACE_WINDOW_ARMED_WITH:-}"
if [ -n "$ARMED_WITH" ] && [[ ",$ARMED_WITH," != *",$WINDOW,"* ]]; then
    echo "FAIL kernel/qemu race-window $WINDOW: KERNEL_QEMU_RACE_WINDOW_ARMED_WITH=$ARMED_WITH omits the window itself" >&2
    exit 1
fi
CHURN_ROUNDS="${KERNEL_QEMU_RACE_WINDOW_CHURN_ROUNDS:-100}"

# GitHub issue #883: a passing lane may not leave a failure archive, except
# one it makes on purpose. The reverted kernel must fail, and its runner's
# archive (kernel-hwtest-qemu-failures, labelled qemu-race-N-reverted, #665)
# is that failure's evidence, so it is marked expected. The armed kernel is
# never marked: its archive means a real failure.
expected_archive() {
    if [ "$1" = reverted ]; then
        echo "race-window $WINDOW reverted kernel, meant to fail (#665)"
    else
        echo no
    fi
}

run_variant() {
    local variant="$1"
    local elf="$REPO_ROOT/kernel/build/qemu/kernel-race-$WINDOW-$variant.elf"
    # GitHub issue #1802: these two reverted controls are the ordinary test
    # kernel with one data word selected (kernel/kernel/reverted_control.tkb),
    # not overlay images of their own.
    case "$WINDOW-$variant" in
        830-core0-reverted|1194-no-pan-reverted)
            local base="$REPO_ROOT/kernel/build/qemu/kernel.elf"
            . "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
            kernel_elf_refuse_stale "$base" || return 1
            elf="$ROOT/kernel-$WINDOW-reverted.elf"
            python3 "$REPO_ROOT/scripts/patch_reverted_control.py" \
                "$base" "$elf" "$WINDOW" || return 1
            ;;
        2181-unlocked-reverted)
            # GitHub issue #2181: the shared armed kernel with window 2181
            # selected and the read without the lock put back, two words.
            local shared="$REPO_ROOT/kernel/build/qemu/kernel-race-shared-armed.elf"
            . "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
            kernel_elf_refuse_stale "$shared" || return 1
            elf="$ROOT/kernel-$WINDOW-reverted.elf"
            python3 "$REPO_ROOT/scripts/patch_reverted_control.py" \
                "$shared" "$ROOT/kernel-2181-armed.elf" race:2181 || return 1
            python3 "$REPO_ROOT/scripts/patch_reverted_control.py" \
                "$ROOT/kernel-2181-armed.elf" "$elf" "$WINDOW" || return 1
            ;;
        603-armed|609-armed|633-armed|678-armed|651-armed|1211-armed|1517-admitted-drain-armed|2181-armed)
            # GitHub issue #1802 (slice 4): one armed kernel for these
            # windows; this lane selects its own.
            local shared="$REPO_ROOT/kernel/build/qemu/kernel-race-shared-armed.elf"
            . "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
            kernel_elf_refuse_stale "$shared" || return 1
            elf="$ROOT/kernel-$WINDOW-armed.elf"
            # Slice 5: KERNEL_QEMU_RACE_WINDOW_ARMED_WITH arms several
            # windows in this one boot (a bitmask); each must report its
            # hold ran, checked below.
            python3 "$REPO_ROOT/scripts/patch_reverted_control.py" \
                "$shared" "$elf" "race:${ARMED_WITH:-$WINDOW}" || return 1
            ;;
    esac
    if [ "$WORKLOAD" = churn ]; then
        env KERNEL_QEMU_SHELL_ELF="$elf" \
            TAKIBI_ARCHIVE_EXPECTED="$(expected_archive "$variant")" \
            TAKIBI_CONSOLE_EXTRA_GDB="$REPO_ROOT/scripts/stall_probe.gdb" \
            KERNEL_QEMU_SHELL_SERIAL_PORT="${KERNEL_QEMU_SERIAL_PORT:-18668}" \
            TAKIBI_LANE_ARTIFACT_ROOT="$ROOT/$variant" \
            python3 "$REPO_ROOT/scripts/run_kernel_churn.py" --platform qemu \
                --rounds "$CHURN_ROUNDS" --stall-seconds 120 \
            >"$ROOT/$variant.log" 2>&1
        return
    fi
    # GitHub issue #665: the race-window kernels carry stall probes
    # (kernel/kernel/stall_probe.tkb); a failure capture prints them.
    # GitHub issue #1802: a reverted run stops at its signature line; the
    # rest of the suite adds nothing to its verdict. 678's control reads the
    # whole suite's counts below, so it runs to the end.
    local stop=""
    if [ "$variant" = reverted ] && [ "$WINDOW" != 678 ]; then
        stop="$SIGNATURE"
    fi
    env KERNEL_QEMU_ELF="$elf" \
        KERNEL_QEMU_STOP_AT_SIGNATURE="$stop" \
        TAKIBI_ARCHIVE_EXPECTED="$(expected_archive "$variant")" \
        TAKIBI_CONSOLE_EXTRA_GDB="$REPO_ROOT/scripts/stall_probe.gdb" \
        KERNEL_QEMU_LABEL="qemu-race-$WINDOW-$variant" \
        KERNEL_QEMU_HWTEST_ARTIFACT_DIR="$ROOT/$variant" \
        KERNEL_QEMU_EXT2_EQ=off \
        bash "$REPO_ROOT/scripts/run_kernel_qemutest.sh" \
        >"$ROOT/$variant.log" 2>&1
}

signature_file() {
    if [ "$WORKLOAD" = churn ]; then
        echo "$ROOT/reverted/kernel-churn-qemu/churn-transcript.log"
    else
        echo "$ROOT/reverted/uart.log"
    fi
}

# Declared here as well as in the runner this delegates to, so
# scripts/check_qemu_lane_ports.py sees this lane's ports and checks them
# against every other lane's. The runner shifts and guards them again itself.
SERIAL_PORT="${KERNEL_QEMU_SERIAL_PORT:-18668}"
QMP_PORT="${KERNEL_QEMU_QMP_PORT:-18669}"
NETDEV_LOCAL_PORT="${KERNEL_QEMU_NETDEV_LOCAL_PORT:-18670}"
NETDEV_REMOTE_PORT="${KERNEL_QEMU_NETDEV_REMOTE_PORT:-18675}"
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports SERIAL_PORT QMP_PORT NETDEV_LOCAL_PORT \
    NETDEV_REMOTE_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "$LABEL" \
    "tcp:$SERIAL_PORT" "tcp:$QMP_PORT" "udp:$NETDEV_LOCAL_PORT" \
    "udp:$NETDEV_REMOTE_PORT" || exit 1

mkdir -p "$ROOT"
# GitHub issue #877: every lane runner archives its capture on a failing
# exit through scripts/archive_kernel_failure.sh, rather than through a copy
# of it here. The label names the window, since an armed and a reverted
# kernel run back to back on the same ports (#665).
archive_on_failure() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        KERNEL_QEMU_LABEL="race-window $WINDOW" KERNEL_QEMU_ELF="kernel-race-$WINDOW-*.elf" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ROOT" \
            "$REPO_ROOT/_build/kernel-race-window-qemu-failures" "exit status $status" || true
    fi
    return "$status"
}
trap archive_on_failure EXIT
# A control-only window (#635) has no spin to survive: its armed kernel is the
# ordinary one, which the ordinary suite already runs.
if [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" = skip ]; then
    echo "$LABEL: armed run skipped, the ordinary suite is its armed run"
elif [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" = combined ]; then
    # GitHub issue #1802 (slice 5): armed together with the other windows
    # of KERNEL_QEMU_RACE_COMBINED in one boot, which must report this
    # window's hold ran.
    echo "$LABEL: armed run is the combined shared boot (kernelcheck-race-window-603-qemu)"
elif ! run_variant armed; then
    if [ "$WORKLOAD" = churn ]; then
        # GitHub issue #692: the churn's verdicts are phase deadlines and a
        # resync timeout -- time bounds, which QEMU under host load stretches
        # (#655). Recorded here and archived below; the churn is decided on
        # the RPi5. The reverted run's signature below still gates.
        echo "RECORDED $LABEL: the armed kernel's churn failed (QEMU timing verdict, gated on the RPi5; #692)"
        grep -E '^FAIL|^\[churn resync\]' "$ROOT/armed.log" | sed 's/^/  /' || true
        # Not a failing exit, so the EXIT trap above does not archive it.
        KERNEL_QEMU_LABEL="race-window $WINDOW armed (recorded)" \
            TAKIBI_ARCHIVE_EXPECTED="race-window $WINDOW armed churn recorded, not gating (#692)" \
            KERNEL_QEMU_ELF="kernel-race-$WINDOW-armed.elf" \
            bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ROOT" \
            "$REPO_ROOT/_build/kernel-race-window-qemu-failures" \
            "armed $WORKLOAD failed (recorded, not gating)" || true
    else
    echo "FAIL $LABEL: the armed kernel failed the $WORKLOAD with the check present" >&2
    grep -E '^FAIL|^\[churn resync\]' "$ROOT/armed.log" | sed 's/^/  /' >&2 || true
    # GitHub issue #655: an armed failure's evidence used to be overwritten
    # by the next run of this lane; the EXIT trap archives it (#877).
    exit 1
    fi
fi
# GitHub issue #1802 (slice 5): a combined armed boot must show every
# window it armed held: a window whose hold never ran was not exercised.
if [ -n "$ARMED_WITH" ] && [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" = run ] &&
        ! python3 "$REPO_ROOT/scripts/check_race_window_shared.py" --holds \
            "$ROOT/armed/uart.log" "$ARMED_WITH"; then
    echo "FAIL $LABEL: the combined armed boot did not report every window's hold ($ARMED_WITH)" >&2
    exit 1
fi
# GitHub issue #1481: the armed kernel must also have crossed the window --
# the peer held the connection, the reaping task saw it Busy, parked on the
# reserved continuation, was released and landed -- not merely passed.
if [ "$WINDOW" = 1481-selected-busy ] && [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" != skip ] &&
        ! grep -aEq '^race-window 1481: selected fatal reap busy=[1-9][0-9]* resumed=[1-9][0-9]* released=1 landed same task$' \
            "$ROOT/armed/uart.log"; then
    echo "FAIL $LABEL: the armed kernel did not report a Busy park, release and same-task landing" >&2
    grep -a '^race-window 1481' "$ROOT/armed/uart.log" | sed 's/^/  /' >&2 || true
    exit 1
fi
# GitHub issue #1481 (D1): the armed kernel must have refused once and
# found the fatal signal pending and the fd attached.
if { [ "$WINDOW" = 1481-selected-refused ] || [ "$WINDOW" = 1481-landed-refused ]; } &&
        [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" != skip ] &&
        ! grep -aEq '^race-window 1481: refused registration left signal 9 pending, fd attached=1$' \
            "$ROOT/armed/uart.log"; then
    echo "FAIL $LABEL: the armed kernel did not report a refused registration with SIGKILL pending and the fd attached" >&2
    grep -a '^race-window 1481' "$ROOT/armed/uart.log" | sed 's/^/  /' >&2 || true
    exit 1
fi
if [ "$REVERTED" = skip ]; then
    echo "PASS $LABEL: armed${ARMED_WITH:+ together with $ARMED_WITH}, the $WORKLOAD passed and every hold ran; the reverted kernel boots weekly (#2868)"
    exit 0
fi
# The verdict below reads the signature from this file. A run that fails
# before QEMU starts leaves an earlier run's capture there, whose signature
# would pass for this one's (seen while repeating #2502's control).
rm -f "$(signature_file)"
# GitHub issues #2502, #2512: a window whose two sides did not meet says so at
# the end of the boot; that is not the kernel surviving without its check.
window_missed() {
    grep -aEqs "^race-window ${WINDOW%%-unlocked}: armed hold never ran\$" \
        "$(signature_file)"
}
if run_variant reverted; then
    if [ "${KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE:-0}" = 1 ]; then
        if window_missed; then
            echo "FAIL $LABEL: the window was missed (its armed hold never ran), so the negative control was not exercised" >&2
            exit 1
        fi
        echo "FAIL $LABEL: the required negative control passed" >&2
        exit 1
    fi
    # GitHub issue #692: whether a widened window is crossed in time is a
    # timing verdict; under host load QEMU sometimes does not cross it (#685).
    # Recorded, not gating: the armed run above is the functional half.
    echo "RECORDED $LABEL: with the check reverted the $WORKLOAD passed, so the window was not crossed (QEMU timing verdict; #692)"
    exit 0
fi
if ! grep -aEq "$SIGNATURE" "$(signature_file)" && [ "$WORKLOAD" = churn ] &&
        grep -aq 'the shell did not answer an empty line before the phase' \
            "$ROOT/reverted.log" "$(signature_file)" 2>/dev/null; then
    # GitHub issue #692: the reverted churn stopped at the resync timeout
    # (#655) before it reached the window, so it says nothing about the
    # check either way. A QEMU timing verdict: recorded, not gating.
    echo "RECORDED $LABEL: the reverted churn stopped at its resync timeout before the window (QEMU timing verdict; #692)"
    exit 0
fi
# #692 also covers the reverted churn phase timeout. A message alone is not
# enough: the host classifier requires this phase's actual deadline evidence
# and refuses early EOF, missing evidence and functional faults. The exact
# negative-control signature/trace checks below are unchanged.
if [ "$WINDOW" = 633 ] && [ "$WORKLOAD" = churn ] &&
        ! grep -aEq "$SIGNATURE" "$(signature_file)" &&
        python3 "$REPO_ROOT/scripts/race_churn_timing.py" "$ROOT" "$CHURN_ROUNDS"; then
    exit 0
fi
if ! grep -aEq "$SIGNATURE" "$(signature_file)"; then
    echo "FAIL $LABEL: with the check reverted the $WORKLOAD failed, but no line matched $SIGNATURE" >&2
    if window_missed; then
        echo "  the window was missed (its armed hold never ran)" >&2
    fi
    # The boot report's core 1 Started result admits the freelist probe.
    # A later EL0 run on that core cannot recover the missing control.
    if [ "$WINDOW" = 678 ] && [ "$WORKLOAD" = suite ] &&
            [ -f "$ROOT/reverted/pool_contention.actual" ] &&
            [ ! -s "$ROOT/reverted/pool_contention.actual" ] &&
            [ -r "$ROOT/reverted/smp_bringup.actual" ] &&
            grep -aqx 'smp bringup: core1 failed' "$ROOT/reverted/smp_bringup.actual" &&
            ! grep -aEq '^smp bringup: core1 psci\+el1\+takibi\+own-timer ok$' "$ROOT/reverted/smp_bringup.actual"; then
        echo "RECORDED $LABEL: core 1 startup was not confirmed; no freelist phase was observed" >&2
    fi
    grep -aE '^(oops: (fail-stop|activity)|sched: STARVED|ddb: wait pid)' "$(signature_file)" | sed 's/^/  /' >&2 || true
    exit 1
fi
# A 678 failure must be the old phase re-entry, not another incomplete run.
if [ "$WINDOW" = 678 ]; then
    python3 - "$(signature_file)" <<'PYCONTROL'
import pathlib
import re
import sys
log = pathlib.Path(sys.argv[1]).read_text(errors="replace")
# GitHub issue #756: every online peer runs the probe; a restarted peer
# shows as more peer rounds than 4096 per peer.
counts = re.search(r"freelist contention counts: cores=(\d+) primary=(\d+) "
                   r"peers-least=(\d+) peers-sum=(\d+) duplicates=(\d+) empty=(\d+)", log)
if counts is None:
    raise SystemExit("FAIL race-window 678: no phase counts")
cores, primary, least, peers_sum, duplicates, empty = map(int, counts.groups())
if primary != 4096 or peers_sum <= 4096 * (cores - 1) or empty != 0:
    raise SystemExit("FAIL race-window 678: failure did not show extra peer rounds: "
                     + counts.group(0))
print("PASS race-window 678 control: " + counts.group(0))
PYCONTROL
fi
# GitHub issue #652: the hang capture's lifecycle trace (switched on by the
# churn runner from DDB) must hold what #633's diagnosis had to read from
# the code: a child's exit, its reap, and the pid wait4 returned for it.
if [ "$WINDOW" = 633 ]; then
    python3 - "$(signature_file)" <<'PYCONTROL'
import pathlib
import re
import sys
log = pathlib.Path(sys.argv[1]).read_text(errors="replace")
# The last `trace` view: the records after the last count line.
tail = log[log.rfind("ddb: trace count="):]
events = [(int(kind), int(pid), int(peer)) for kind, pid, peer in re.findall(
    r"^ddb: trace seq=\d+ cpu=\d+ event=(\d+) pid=(\d+) gen=\d+ peer=(\d+)",
    tail, re.M)]
exited = {pid for kind, pid, _ in events if kind == 8}
reaped = {pid for kind, pid, _ in events if kind == 9}
returned = {peer for kind, _, peer in events if kind == 13}
shown = exited & reaped & returned
if not shown:
    raise SystemExit("FAIL race-window 633 trace: no child with exit, reap and "
                     "wait4 return in the hang's lifecycle trace (#652): "
                     f"exited={sorted(exited)} reaped={sorted(reaped)} "
                     f"wait4={sorted(returned)}")
print(f"PASS race-window 633 trace: child {max(shown)} exit, reap and wait4 return shown")
PYCONTROL
fi
if [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" = skip ]; then
    echo "PASS $LABEL: with the check reverted, the $WORKLOAD failed showing $SIGNATURE"
elif [ "${KERNEL_QEMU_RACE_WINDOW_ARMED:-run}" = combined ]; then
    echo "PASS $LABEL: armed in the combined boot; with the check reverted, the $WORKLOAD failed showing $SIGNATURE"
elif [ -n "$ARMED_WITH" ]; then
    echo "PASS $LABEL: armed together with $ARMED_WITH, the $WORKLOAD passed and every hold ran; with the check reverted, it failed showing $SIGNATURE"
else
    echo "PASS $LABEL: armed, the $WORKLOAD passed; with the check reverted, it failed showing $SIGNATURE"
fi
