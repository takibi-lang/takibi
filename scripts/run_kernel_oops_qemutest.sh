#!/usr/bin/env bash
# qemu-tick-window: progress its gdb stages resume through kernel_gdb_stage.py slices (#1876)
# Deterministic fail-stop regression: stop QEMU at reset, use GDB only to
# replace the first ordinary EL0 instruction with BRK #0, then verify both
# the UART oops record and retained structured CrashSnapshot while the kernel
# itself has parked the CPU. `child_exec` instead stops immediately after a
# real exec commit through a debugger-owned, default-false test switch, while
# `child_exec_prepare_failure` forces one named prepare result at its real
# call boundary through compiler-emitted variant-return metadata.
set -euo pipefail

# `set -e` aborts with no context, and a lane's setup prints nothing on
# success -- a CI failure once reported exit 74 and not one line saying
# which command produced it. Name the line, the command and the status.
trap 'takibi_status=$?; echo "[$(basename "$0")] aborted at line $LINENO with exit $takibi_status: $BASH_COMMAND" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ELF="${KERNEL_QEMU_OOPS_ELF:-$REPO_ROOT/kernel/build/qemu/kernel-debug.elf}"
# shellcheck source=scripts/kernel_elf_freshness.sh
. "$REPO_ROOT/scripts/kernel_elf_freshness.sh"
kernel_elf_refuse_stale "$ELF" || exit 1
DEBUG_METADATA="$REPO_ROOT/_build/kernel-debug-metadata.json"
ARTIFACT_DIR="${KERNEL_QEMU_OOPS_ARTIFACT_DIR:-${TAKIBI_LANE_ARTIFACT_ROOT:-$REPO_ROOT/_build}/kernel-oops-qemu}"
GDB_PORT="${KERNEL_QEMU_OOPS_GDB_PORT:-18697}"
SERIAL_PORT="${KERNEL_QEMU_OOPS_SERIAL_PORT:-18698}"
MODE="${KERNEL_QEMU_OOPS_MODE:-brk}"
CONTEXT_CONTROL="${KERNEL_QEMU_OOPS_CONTEXT_CONTROL:-none}"
# GitHub issue #1404: `frame` moves the saved frame's ELR by 4 at the
# evidence stop, standing in for #1403's IRQ that overwrote the live ELR,
# and requires the oops to flag the difference. Brk mode only.
ELR_CONTROL="${KERNEL_QEMU_OOPS_ELR_CONTROL:-none}"
case "$ELR_CONTROL" in
    none) ;;
    frame) [ "${KERNEL_QEMU_OOPS_MODE:-brk}" = brk ] || {
        echo "error: the ELR control requires brk mode" >&2; exit 1; } ;;
    *) echo "error: unknown ELR control: $ELR_CONTROL" >&2; exit 1 ;;
esac
case "$CONTEXT_CONTROL" in
    none|invalid_address|invalid_generation) ;;
    *) echo "error: unknown context control: $CONTEXT_CONTROL" >&2; exit 1 ;;
esac
if [ "$CONTEXT_CONTROL" != none ] && [ "$MODE" != child_exec_prepare_failure ]; then
    echo "error: context controls require child_exec_prepare_failure" >&2
    exit 1
fi
saved_uart='^oops: saved sp_el0='
saved_gdb='^takibi-oops: saved sp_el0='
if [ "$CONTEXT_CONTROL" != none ]; then
    saved_uart='^oops: saved-frame=unavailable$'
    saved_gdb='^takibi-oops: saved-frame=unavailable$'
fi
UART_LOG="$ARTIFACT_DIR/uart.log"
SNAPSHOT_LAYOUT="$REPO_ROOT/_build/kernel-crash-snapshot-layout.gdb"
mkdir -p "$ARTIFACT_DIR"
# The root filesystem is the virtio disk; the kernel carries no copy of the
# image to fall back to.
QEMU_EXT2_IMAGE="$ARTIFACT_DIR/ext2.img"
cp "$REPO_ROOT/kernel/build/user/ext2.img" "$QEMU_EXT2_IMAGE"
: >"$UART_LOG"
# Bind the capture to the immutable image this guest actually loads.
cp "$ELF" "$ARTIFACT_DIR/kernel.elf"
ELF="$ARTIFACT_DIR/kernel.elf"

# GitHub issue #407: see scripts/qemu_port_guard.py. Refuse to start if
# somebody already owns this lane's ports, and say that rather than
# reporting a kernel that was never asked anything.
. "$REPO_ROOT/scripts/qemu_session_ports.sh"
qemu_session_shift_ports GDB_PORT SERIAL_PORT
python3 "$REPO_ROOT/scripts/qemu_port_guard.py" "kernel/qemu oops" \
    "tcp:$GDB_PORT" "tcp:$SERIAL_PORT" || exit 1
if ! command -v gdb-multiarch >/dev/null 2>&1; then
    echo "error: gdb-multiarch is required for kernelcheck-oops-qemu" >&2
    exit 1
fi

# GitHub issue #1032: the guest runs at EL1 with PSTATE.PAN set, and
# QEMU's gdbstub translates a memory access with the CPU's current
# permissions, so a GDB write to a user page from an EL1 stop is refused
# like the kernel's own would be. Each write to a user page below clears
# PAN in CPSR (bit 22) around the one write and puts the saved value back
# before the guest runs again.
case "$MODE" in
    brk)
        fault_instruction=0xd4200000
        expected_ec=3c
        expected_detail=''
        ;;
    data_abort_write)
        # str x0, [x0]: x0 holds argc at this entry, so this is an ordinary
        # EL0 write to an unmapped low address and must take a data abort.
        fault_instruction=0xf9000000
        expected_ec=24
        expected_detail='^oops: data-abort dfsc=0x000000000000000[0-9a-f] access=write$'
        ;;
    child_exec)
        fault_instruction=''
        expected_ec=15
        expected_detail=''
        ;;
    child_exec_prepare_failure)
        fault_instruction=''
        expected_ec=15
        expected_detail=''
        ;;
    peer_fault)
        # A fault on the peer. Its entry instruction is replaced before
        # anything executes, so core 1 fail-stops during bring-up, and its
        # report must stop core 0 before the console runs (#619).
        #
        # This mode used to be the two-core report of GitHub issue #486: core
        # 0 went on to its own EL0 BRK and both records were listed in fault
        # order. That rested on the peer's world stop never being
        # acknowledged -- GICC_IAR carries the sending CPU, and the dispatcher
        # recognised only core 0's stop SGI (#632). With that fixed, the
        # peer's report stops core 0 for good, as a fail-stop should, and
        # core 0 never faults. A scenario where two cores fault before either
        # can stop the other is concurrent_fault below.
        fault_instruction=0xd4200000
        expected_ec=3c
        expected_detail=''
        ;;
    peer_fault_start_window|peer_fault_start_release)
        # GitHub issue #556: peer_fault with core 0 held inside its CPU start
        # reservation -- after PSCI CPU_ON, before cpu_start_finish gives the
        # world-stop claim back. A loaded host leaves core 0 there by chance;
        # GDB leaves it there on purpose, so the peer's crash stop meets the
        # start reservation every time. The verdict is peer_fault's: the
        # peer's report must still stop core 0.
        fault_instruction=0xd4200000
        expected_ec=3c
        expected_detail=''
        ;;
    concurrent_fault)
        # GitHub issue #634: two online cores fault before either can stop
        # the other -- the case the fault-order ticket, the report claim and
        # `abandoned=0` exist for, and the one peer_fault lost when #632 made
        # a peer's world stop work. Both faults are BRK #0: core 0's at its
        # first EL0 instruction, core 1's at EL1 in its idle loop. GDB holds
        # each inside the fail-stop path and releases them together.
        fault_instruction=0xd4200000
        expected_ec=3c
        expected_detail=''
        ;;
    el1_exec_writable|el1_exec_user)
        # GitHub issue #1032: EL1 jumps to a page it must not execute -- a
        # writable kernel page (the current kernel stack, below SP), or the
        # user's entry page (PXN). GDB writes BRK #0 there first and moves
        # the PC: an unprotected page runs the BRK (ec 0x3c), a protected
        # one takes an instruction abort at the current EL (ec 0x21) with
        # FAR and ELR at the target. No EL1 fault recovery: it fail-stops.
        fault_instruction=0xd4200000
        expected_ec=21
        expected_detail='^oops: access=instruction-fetch$'
        ;;
    el1_read_user)
        # GitHub issue #1032: EL1 reads a user page outside a user-access
        # window. GDB replaces the instruction at PID 1's first
        # el0_context_resume with ldrb w10, [x9] and points x9 at the user
        # entry (an EL0-readable text page of the active root). With
        # PSTATE.PAN set the load takes a permission data abort at the
        # current EL (ec 0x25) with FAR at the user address; without PAN
        # it succeeds and no such report appears.
        fault_instruction=0x3940012a
        expected_ec=25
        expected_detail='^oops: data-abort dfsc=0x000000000000000[c-f] access=read$'
        ;;
    el1_stack_guard)
        # GitHub issue #1032 point 5: EL1 writes the guard page at the
        # bottom of the boot stack's run -- what a frame 12 KiB past the
        # stack's bottom would touch. GDB replaces the instruction at PID
        # 1's first el0_context_resume with str x10, [x9] and points x9 at
        # boot_stack_run_bottom. With the guard unmapped the store takes a
        # translation data abort at the current EL (ec 0x25, DFSC level 3
        # 0x07) with FAR at the guard; without it the store lands silently
        # in the poison band and no such report appears.
        fault_instruction=0xf900012a
        expected_ec=25
        expected_detail='^oops: data-abort dfsc=0x0000000000000007 access=write$'
        ;;
    *)
        echo "error: unknown KERNEL_QEMU_OOPS_MODE: $MODE" >&2
        exit 1
        ;;
esac

. "$REPO_ROOT/scripts/vcpu_lease.sh"
. "$REPO_ROOT/scripts/gdb_bound.sh"
resource_lease_vcpu_acquire "$TAKIBI_QEMU_SMP"
"$REPO_ROOT/scripts/qemu.sh" -machine virt -cpu cortex-a76 -smp "$TAKIBI_QEMU_SMP" -m 1024 \
    -display none -monitor none \
    -drive "file=$QEMU_EXT2_IMAGE,if=none,format=raw,id=vd0" \
    -device virtio-blk-device,drive=vd0 \
    -serial "tcp:127.0.0.1:$SERIAL_PORT,server=on,wait=on" \
    -S -gdb "tcp::$GDB_PORT" -kernel "$ELF" >"$ARTIFACT_DIR/qemu.log" 2>&1 &
qemu_pid=$!
console_driver_pid=""
cleanup() {
    if [ -n "$console_driver_pid" ]; then
        kill "$console_driver_pid" 2>/dev/null || true
        wait "$console_driver_pid" 2>/dev/null || true
    fi
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
}
archive_on_failure() {
    local status="$1"
    if [ "$status" -ne 0 ]; then
        bash "$REPO_ROOT/scripts/archive_kernel_failure.sh" "$ARTIFACT_DIR" \
            "$REPO_ROOT/_build/kernel-oops-qemu-failures" \
            "exit status $status (mode $MODE)" || true
    fi
}
# GitHub issue #795: GDB's remote-protocol packets go to their own files
# (not the transcripts the checks grep), kept only with a failure capture;
# a passing run removes them.
GDB_REMOTE_LOGS=("$ARTIFACT_DIR/arm-gdb-remote.log" "$ARTIFACT_DIR/snapshot-gdb-remote.log")
cleanup_and_archive() {
    local status=$?
    cleanup
    if [ "$status" -eq 0 ]; then rm -f "${GDB_REMOTE_LOGS[@]}"; fi
    archive_on_failure "$status"
    return "$status"
}
# GitHub issue #1033: the guest wrote this disk; stop QEMU so nothing is
# mid-write, then judge it with the host's e2fsprogs. Called before
# every PASS this runner prints.
ext2_postcheck_after_stop() {
    cleanup
    python3 "$REPO_ROOT/scripts/ext2_postcheck.py" --label "kernel/qemu oops-$MODE" \
        --image "$QEMU_EXT2_IMAGE" --out "$ARTIFACT_DIR" --uart-log "$UART_LOG"
}
trap cleanup_and_archive EXIT
trap 'cleanup; exit 130' INT TERM HUP

# Every mode waits for a WHOLE BOOT, not just a crash console: the driver
# starts with QEMU, and its budget runs from then. The driver's own default
# (20 s) is sized for the console alone. Measured today at 7470ffef: the guest
# reaches its last ext2 line in about 8 s alone and 19-21 s while the other
# allcheck lanes boot beside it, so the default failed this lane in three
# allcheck runs of three here while it passed alone. peer_fault was raised to 90 s
# for the same reason earlier (1 in 3 failures); the other modes only
# differed in being a few seconds shorter.
# GitHub issue #1956: a fixed 90 s still failed child_exec in a land under
# load 37, while the guest was still writing: its last UART byte came 0.25 s
# before the deadline, about 8x slower than alone (ext2 exhaustion took
# 12.6 s, 1.5 s in the sibling modes). So the 90 s is a UART inactivity
# budget each output renews, under a ceiling of three (270 s, below the
# 300 s GDB bound below): a silent guest fails as soon as before, one still
# booting is not failed for being slow.
console_await=(--timeout 90 --renew-on-output)
# Core 1 faults during its own bring-up, before cores 2 and 3 are asked to
# start, so core 0 is the only core to stop whatever TAKIBI_QEMU_SMP is.
if [ "$MODE" = peer_fault ] || [ "$MODE" = peer_fault_start_window ] || [ "$MODE" = peer_fault_start_release ]; then
    # The peer fail-stops during bring-up and core 0 only reaches its own
    # fault after userspace starts.
    console_await+=(--await-line "oops: fail-stop seq=1 cpu=1")
elif [ "$MODE" = concurrent_fault ]; then
    # Core 0's fault is PID 1's first instruction. Both records before the
    # first question: the console's first prompt belongs to whichever core
    # claimed it, and asking for `oops` before the other has reported would
    # answer about half the machine and pass.
    console_await+=(--await-line "oops: fail-stop seq=1 cpu=0"
                    --await-line "oops: fail-stop seq=1 cpu=1")
fi
python3 "$REPO_ROOT/scripts/run_kernel_crash_console.py" \
    --port "$SERIAL_PORT" --log "$UART_LOG" \
    --await-timing-log "$ARTIFACT_DIR/await-timing.jsonl" "${console_await[@]}" &
console_driver_pid=$!

# Fault injection is the sole GDB role before the oops. It enables the
# debugger-owned boot-test trace switch before process setup, then stops at
# the boot hand-off and, after it, at core 0's first el0_context_resume: that
# is PID 1's first entry (GitHub issue #831: core 0's idle loop starts PID 1
# from its saved first frame, and no other core dispatches before it). x0 is
# that frame, PID 1's root is active, and the frame's ELR_EL1 word (offset
# 0x100) is the mapped EL0 entry, whose first user instruction is replaced.
# Disable each breakpoint before resuming: another process may enter the same
# routine first on a slower host, and treating that stop as the evidence
# entry makes the following frame write miss silently.
# Stop once more at the common
# evidence entry and alter the saved TPIDR_EL0 word to a deliberately distinct
# value.  This is a test-only proof that the report contains both the live
# registers and the saved exception context; the injected BRK and its vector
# path are otherwise the ordinary kernel path. In child_exec mode GDB enables
# the default-false lifecycle stop switch, detaches, and ordinary kernel flow
# reaches the same fail-stop entry after a real exec commit. GDB neither
# handles the exception nor formats its diagnostic.
armed=false
for _ in $(seq 1 50); do
    if [ "$MODE" = child_exec ]; then
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_execution_reset"
            -ex "continue"
            -ex "set *(char *)&kernel_process_trace_boot_enabled = 1"
            -ex "set *(char *)&kernel_process_trace_fail_after_exec = 1"
            -ex "disable 1"
            -ex "detach"
        )
    elif [ "$MODE" = child_exec_prepare_failure ]; then
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_execution_reset"
            -ex "continue"
            -ex "set *(char *)&kernel_process_trace_boot_enabled = 1"
            -ex "disable 1"
            -ex "source $REPO_ROOT/scripts/kernel_debug_metadata.gdb"
            -ex "takibi-debug-metadata $DEBUG_METADATA"
            -ex "break kernel_process_child_exec_prepare"
            -ex "continue"
            -ex "takibi-force-variant-return KernelChildExecPrepareResult CloneVmMissing"
        )
        if [ "$CONTEXT_CONTROL" != none ]; then
            gdb_commands+=(-ex "break *kernel_invariant_stop_with_frame_asm" -ex "continue")
            if [ "$CONTEXT_CONTROL" = invalid_address ]; then
                gdb_commands+=(-ex "set \$x0 = 1")
            else
                # QEMU thread 1 is CPU 0. DWARF carries the nested layout.
                gdb_commands+=(-ex "set execution_state[\$_thread - 1].current_handle.generation = 0")
            fi
        fi
        gdb_commands+=(-ex "detach")
    elif [ "$MODE" = peer_fault_start_window ] || [ "$MODE" = peer_fault_start_release ]; then
        # Thread 1 is core 0, thread 2 core 1 (QEMU numbers vCPUs from 1).
        # 1. At the -S stop, replace the peer's entry, as peer_fault does.
        # 2. Core 0 runs to cpu_start_finish: CPU_ON has been issued and the
        #    start reservation still holds kernel_world_stop's claim.
        # 3. With scheduler-locking on, core 1 alone runs into its BRK and
        #    its crash stop until it has been refused the claim once: it is
        #    at its second world_stop_claim (waiting on the reservation), or,
        #    if it does not wait, at the report claim its Busy answer leads
        #    to. Core 0 has not moved, so the refusal is certain.
        # 4. Core 0 alone finishes cpu_start_finish, giving the claim back
        #    while core 1 is still inside its crash stop.
        # 5. Detach releases both.
        if [ "$MODE" = peer_fault_start_release ]; then
            # Stop after the failed CAS, before its refusal is classified.
            # Core 0 releases the start reservation in that window; the
            # classification must use the value the CAS observed (#613),
            # never a later load (#556).
            # The failed path is the CAS's one clrex (GitHub issue #2910).
            # A line breakpoint does not work: the match arms fold into a
            # select with no line of their own, and GDB 15 moved the stop to
            # the caller, before the CAS, where the window was never met.
            claim_failed_at=$(llvm-objdump-20 -d --no-show-raw-insn \
                    --disassemble-symbols=world_stop_claim_as "$ELF" |
                awk '$2 == "clrex" { sub(":", "", $1); print $1 }')
            if [ "$(wc -w <<<"$claim_failed_at")" -ne 1 ]; then
                echo "FAIL kernel/qemu oops: world_stop_claim_as has not one clrex, the failed CAS's path" >&2
                exit 1
            fi
            claim_breaks=(-ex "break *0x$claim_failed_at thread 2")
        else
            claim_breaks=(-ex "break *world_stop_claim thread 2"
                          -ex "ignore \$bpnum 1"
                          -ex "break *crash_report_claim thread 2")
        fi
        # scheduler-locking-waiver: cores 2 and 3 are not started until
        # core 1's start finishes, so no third vCPU is online to be frozen.
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "set {int}kernel_secondary_main = $fault_instruction"
            -ex "break *cpu_start_finish thread 1"
            -ex "continue"
            -ex "delete"
            -ex "set scheduler-locking on"
            "${claim_breaks[@]}"
            -ex "thread 2"
            -ex "continue"
            -ex "python assert int(gdb.parse_and_eval('kernel_world_stop.claimed.value')) == 2"
            -ex "delete"
            -ex "thread 1"
            -ex "finish"
            -ex "python assert int(gdb.parse_and_eval('kernel_world_stop.claimed.value')) == 0"
            -ex "print kernel_world_stop.claimed"
            -ex "info threads"
            -ex "set scheduler-locking off"
            -ex "detach"
        )
    elif [ "$MODE" = el1_exec_writable ] || [ "$MODE" = el1_exec_user ]; then
        # At PID 1's first el0_context_resume the MMU is on and PID 1's root
        # is active, so both targets are mapped: $sp - 0x400 is unused live
        # stack (writable, so WXN and the identity's PXN make it
        # execute-never), and the frame's ELR word is the user entry (PXN).
        if [ "$MODE" = el1_exec_writable ]; then
            target_expr='($sp - 0x400)'
        else
            target_expr='(*(long *)($x0 + 0x100))'
        fi
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_boot_handoff"
            -ex "continue"
            -ex "disable 1"
            -ex "break *el0_context_resume thread 1"
            -ex "continue"
            -ex "disable 2"
            -ex "set \$takibi_target = $target_expr"
            -ex "set \$takibi_cpsr = \$cpsr"
            -ex "set \$cpsr = \$cpsr & ~0x400000"
            -ex "set {int}\$takibi_target = $fault_instruction"
            -ex "set \$cpsr = \$takibi_cpsr"
            -ex "printf \"takibi-exec-target=0x%016lx\\n\", \$takibi_target"
            -ex "set \$pc = \$takibi_target"
            -ex "detach"
        )
    elif [ "$MODE" = el1_read_user ]; then
        # The frame's ELR word is PID 1's user entry, mapped EL0-readable in
        # the root that is active here. The PC is el0_context_resume's
        # first instruction; GDB's write goes through the debug path, which
        # ignores the text page's read-only permission.
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_boot_handoff"
            -ex "continue"
            -ex "disable 1"
            -ex "break *el0_context_resume thread 1"
            -ex "continue"
            -ex "disable 2"
            -ex "set \$x9 = (*(long *)(\$x0 + 0x100))"
            -ex "set {int}\$pc = $fault_instruction"
            -ex "printf \"takibi-read-target=0x%016lx\\n\", \$x9"
            -ex "detach"
        )
    elif [ "$MODE" = el1_stack_guard ]; then
        # The boot stack's run is a static stack in every image; its lowest
        # page is the guard (mmu_init_kernel_identity_tables).
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_boot_handoff"
            -ex "continue"
            -ex "disable 1"
            -ex "break *el0_context_resume thread 1"
            -ex "continue"
            -ex "disable 2"
            -ex "set \$x9 = (long)&boot_stack_run_bottom"
            -ex "set {int}\$pc = $fault_instruction"
            -ex "printf \"takibi-guard-target=0x%016lx\\n\", \$x9"
            -ex "detach"
        )
    elif [ "$MODE" = concurrent_fault ]; then
        # QEMU's gdbstub numbers vCPUs from 1: thread 1 is core 0, thread 2
        # is core 1. With scheduler-locking on, `continue` resumes only the
        # selected vCPU and the other stays exactly where it stopped.
        #
        # 1. Core 0 stops at PID 1's first user instruction, which becomes
        #    BRK. Core 1 is online and idle: no other process exists yet.
        # 2. Every peer's idle loop calls kernel_log_peer_probe_step on every
        #    wake (#848); its first instruction becomes BRK, and only core 1
        #    runs now. The original word goes back before the detach, so
        #    cores 2 and 3, parked until then, do not fault as well.
        #    Core 1 alone runs, faults at EL1 and enters the fail-stop path.
        #    It is held once it has taken fault ticket 1 and the report
        #    claim. After exercising the staging controls, hold it just
        #    before printing its report. The ticket fixes the output order.
        # 3. Core 0 alone runs into its BRK, through the same path, and is
        #    held at its own report claim. Both are now past the fault entry
        #    with interrupts masked, so neither can acknowledge a world stop
        #    the other begins, and neither has begun one.
        # 4. Core 0 alone runs on until its claim loop asks for the word's
        #    address a second time: it has certainly seen the claim held.
        #    Without this the renders overlapped in 8 runs of 10 and not in
        #    the other 2, and `abandoned=0` said nothing on those two. Not
        #    `stepi`: QEMU single-steps an exclusive load by running a whole
        #    block at once, and here that block read the held word as free.
        # 5. Detach releases both at once.
        #
        # The all-stop at step 1 freezes every other core wherever it is,
        # and with scheduler-locking on, cores 2 and 3 never run again until
        # the detach. One frozen inside a spinlock (an idle-loop wake takes
        # scheduled_process_run_lock) left core 1's or core 0's stage
        # spinning on it for good (#795). So before anything is written,
        # every peer is run alone to the idle loop's `wfi`, where it holds
        # nothing; the BRKs go in only after, so no peer meets one on the way.
        #
        # Each stage is bounded on its own (#795): one that ends anywhere but
        # at a breakpoint prints where every vCPU is and fails the lane.
        STAGE_SECONDS=120
        peer_threads=$(seq -s ' ' 2 "$(qemu_online_core_count)")
        gdb_commands=(
            -ex "source $REPO_ROOT/scripts/kernel_gdb_stage.py"
            -ex "target remote :$GDB_PORT"
            -ex "break kernel_process_boot_handoff thread 1"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "break *el0_context_resume thread 1"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "set scheduler-locking on"
            -ex "takibi-park-threads kernel_idle_loop $peer_threads"
            -ex "set \$takibi_cpsr = \$cpsr"
            -ex "set \$cpsr = \$cpsr & ~0x400000"
            -ex "set {int}(*(long *)(\$x0 + 0x100)) = $fault_instruction"
            -ex "set \$cpsr = \$takibi_cpsr"
            -ex "set \$peer_probe_word = {int}kernel_log_peer_probe_step"
            -ex "set {int}kernel_log_peer_probe_step = $fault_instruction"
            -ex "break *crash_snapshot_capture thread 2"
            -ex "thread 2"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "break *crash_snapshot_render thread 2"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            # Claim the local cell on behalf of a suspended reader. This
            # attempted render must return without copying or releasing it.
            -ex "set \$reader_pc = \$pc"
            -ex "set \$reader_return = \$x30"
            -ex "set \$reader_cpu = \$x0"
            -ex "set \$local_reader = &crash_snapshot_reading_per_core[1]"
            -ex "set \$peer_reader = &crash_snapshot_reading_per_core[0]"
            -ex 'python assert int(gdb.parse_and_eval("$local_reader->scratch.claimed.value")) == int(gdb.parse_and_eval("$peer_reader->scratch.claimed.value")) == 0'
            -ex "set \$local_marker = \$local_reader->scratch.value.staging.valid"
            -ex "set \$peer_cpu = \$peer_reader->scratch.value.staging.cpu"
            -ex "set \$local_reader->scratch.claimed.value = 1"
            -ex "set \$local_reader->scratch.value.staging.valid = 0x1487"
            -ex "set \$reader_observed = crash_snapshot_reading_per_core[1].scratch.value.observed.valid"
            -ex "break *\$reader_return thread 2"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex 'python assert int(gdb.parse_and_eval("$local_reader->scratch.claimed.value == 1 && $local_reader->scratch.value.staging.valid == 0x1487 && crash_snapshot_reading_per_core[1].scratch.value.observed.valid == $reader_observed")); print("takibi-crash-stage: busy preserves local reader")'
            -ex "delete"
            # Replay the call with a peer claim. The real copy must update
            # the inspecting CPU's stage and leave the peer's sentinel alone.
            -ex "set \$local_reader->scratch.claimed.value = 0"
            -ex "set \$local_reader->scratch.value.staging.valid = \$local_marker"
            -ex "set \$peer_reader->scratch.claimed.value = 1"
            -ex "set \$peer_reader->scratch.value.staging.cpu = 0x1487"
            -ex "set \$pc = \$reader_pc"
            -ex "set \$x0 = \$reader_cpu"
            -ex "set \$x30 = \$reader_return"
            -ex "break *crash_snapshot_copy_published thread 2"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "break *\$x30 thread 2"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex 'python assert int(gdb.parse_and_eval("$local_reader->scratch.claimed.value == 1 && $local_reader->scratch.value.staging.cpu == 1 && $peer_reader->scratch.claimed.value == 1 && $peer_reader->scratch.value.staging.cpu == 0x1487")); print("takibi-crash-stage: distinct peer workspace")'
            -ex "set \$peer_reader->scratch.claimed.value = 0"
            -ex "set \$peer_reader->scratch.value.staging.cpu = \$peer_cpu"
            -ex "delete"
            -ex "break *crash_report_claim thread 1"
            -ex "thread 1"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "break *crash_report_claim_waits thread 1"
            -ex "takibi-bounded-continue $STAGE_SECONDS"
            -ex "delete"
            -ex "info threads"
            -ex "set {int}kernel_log_peer_probe_step = \$peer_probe_word"
            -ex "set scheduler-locking off"
            -ex "detach"
        )
    else
        gdb_commands=(
            -ex "target remote :$GDB_PORT"
        )
        if [ "$MODE" = peer_fault ]; then
            # Written at the initial -S stop, before any core has executed:
            # QEMU is halted at attach, so this is the one moment the peer's
            # entry can be replaced without racing its own bring-up. Nothing
            # else: core 0 is stopped by the peer's report before it reaches
            # userspace, so a breakpoint there would wait forever.
            gdb_commands+=(-ex "set {int}kernel_secondary_main = 0xd4200000"
                           -ex "detach")
        else
        gdb_commands+=(
            -ex "break kernel_process_execution_reset"
            -ex "continue"
            -ex "set *(char *)&kernel_process_trace_boot_enabled = 1"
            -ex "disable 1"
            -ex "break kernel_process_boot_handoff"
            -ex "continue"
            -ex "disable 2"
            -ex "break *el0_context_resume thread 1"
            -ex "continue"
            -ex "call (void) kernel_process_trace_report()"
            -ex "set \$takibi_cpsr = \$cpsr"
            -ex "set \$cpsr = \$cpsr & ~0x400000"
            -ex "set {int}(*(long *)(\$x0 + 0x100)) = $fault_instruction"
            -ex "set \$cpsr = \$takibi_cpsr"
            -ex "disable 3"
            -ex "break el1_exception_evidence_from_frame"
            -ex "continue"
            -ex "set {long}(\$x1 + 0x320) = 0xfeedfacefeedface"
        )
        if [ "$ELR_CONTROL" = frame ]; then
            gdb_commands+=(-ex "set {long}(\$x1 + 0x100) = {long}(\$x1 + 0x100) + 4")
        fi
        gdb_commands+=(-ex "detach")
        fi
    fi
    # Bounded: a breakpoint the kernel never reaches leaves gdb waiting in
    # `continue` for good during the concurrent_fault stages. The
    # bound is well past the console driver's, which has failed by then.
    gdb_status=0
    timeout 300 gdb-multiarch -q -batch "$ELF" \
        -ex "set remotelogfile ${GDB_REMOTE_LOGS[0]}" "${gdb_commands[@]}" \
        >"$ARTIFACT_DIR/arm-gdb.log" 2>&1 || gdb_status=$?
    if [ "$gdb_status" -eq 0 ]; then
        armed=true
        break
    fi
    if gdb_bound_expired "kernel/qemu oops" "$gdb_status" 300 \
            "$ARTIFACT_DIR/arm-gdb.log" "$UART_LOG" || [ "$gdb_status" -eq 3 ]; then
        echo "FAIL kernel/qemu oops: GDB never reached a staged breakpoint" >&2
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    sleep 0.1
done
if [ "$armed" != true ]; then
    echo "FAIL kernel/qemu oops: GDB could not arm fault injection" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
    exit 1
fi

for _ in $(seq 1 50); do
    if grep -q '^ddb: read-only crash console' "$UART_LOG"; then
        break
    fi
    sleep 0.1
done

console_status=0
wait "$console_driver_pid" || console_status=$?
console_driver_pid=""
if [ "$console_status" -ne 0 ]; then
    # GitHub issue #1337: a kernel that never reported anything has no crash
    # console to be silent. #1194's PAN defect read as a silent console while
    # el1_read_user's load had simply succeeded and boot went on to the shell.
    if [ "$console_status" -eq 3 ]; then
        echo "FAIL kernel/qemu oops: the injected fault did not fire (mode $MODE): GDB armed it and the UART has no fail-stop record" >&2
    else
        echo "FAIL kernel/qemu oops: read-only UART crash console did not respond" >&2
    fi
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# The peer's fault is its own verdict. It is taken at EL1 during bring-up
# (slot 0, before any process exists, so no trace), its report must have
# stopped core 0 (#619, possible since #632), and it must be the only one:
# core 0, stopped, cannot fault after it.
if [ "$MODE" = child_exec ] || [ "$MODE" = child_exec_prepare_failure ]; then
    expected_origin='^oops: origin=explicit caller_return_pc=0x[0-9a-f]+ architectural-registers=raw$'
else
    expected_origin='^oops: origin=exception$'
fi
if ! grep -Eq "$expected_origin" "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: incorrect exception/invariant provenance" >&2
    exit 1
fi
# GitHub issue #1404: live and saved ELR/SPSR differ only when the
# registers were overwritten after entry (#1403); an ordinary oops must not
# say so, and the frame control must.
if [ "$ELR_CONTROL" = frame ]; then
    if ! grep -Eq '^oops: registers-differ live elr=0x[0-9a-f]+ spsr=0x[0-9a-f]+ frame elr=0x[0-9a-f]+ spsr=0x[0-9a-f]+ ' "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: a frame ELR that differs from the live one was not flagged" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: a saved ELR that differs from the live register is flagged"
    exit 0
elif grep -Eq '^oops: registers-differ ' "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: the live ELR/SPSR were overwritten after entry (#1403 shape):" >&2
    grep -E '^oops: registers-differ ' "$UART_LOG" | sed 's/^/  /' >&2
    exit 1
fi

if [ "$MODE" = peer_fault ] || [ "$MODE" = peer_fault_start_window ] || [ "$MODE" = peer_fault_start_release ]; then
    if ! grep -Eq "^oops: fail-stop seq=1 cpu=1 slot=0 ec=0x00000000000000$expected_ec " "$UART_LOG" ||
            ! grep -Eq '^oops: world-stop complete mask=0x0*1$' "$UART_LOG" ||
            ! grep -Eq '^oops: cores reported=1 faults=1 contended=[0-9]+ abandoned=0$' "$UART_LOG" ||
            grep -Eq '^oops: fail-stop seq=[0-9]+ cpu=0 ' "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: the peer's fault did not stop core 0 and report alone" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: the peer's fail-stop stopped core 0 and reported alone"
    exit 0
fi

# GitHub issue #1032 point 5: the EL1 store to the boot stack's guard page
# is the verdict: an EL1 data abort whose DFSC is a level-3 translation
# fault and whose FAR is the guard.
if [ "$MODE" = el1_stack_guard ]; then
    target="$(sed -n 's/^takibi-guard-target=0x\([0-9a-f]*\)$/\1/p' "$ARTIFACT_DIR/arm-gdb.log" | head -1)"
    line="$(grep -aE "^oops: fail-stop seq=1 cpu=0 slot=[0-9]+ ec=0x0*$expected_ec " "$UART_LOG" | head -1 || true)"
    if [ -z "$target" ] || [ -z "$line" ] ||
            ! grep -q " far=0x$target " <<<"$line" ||
            ! grep -Eq "$expected_detail" "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: EL1 wrote the boot stack's guard page 0x${target:-unknown}, or did not report a translation data abort there" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: $MODE (EL1 store to the boot stack guard 0x$target took a translation data abort)"
    exit 0
fi

# GitHub issue #1032: the EL1 load from a user page outside a window is
# the verdict: an EL1 data abort whose DFSC is a permission fault and whose
# FAR is the user address.
if [ "$MODE" = el1_read_user ]; then
    target="$(sed -n 's/^takibi-read-target=0x\([0-9a-f]*\)$/\1/p' "$ARTIFACT_DIR/arm-gdb.log" | head -1)"
    line="$(grep -aE "^oops: fail-stop seq=1 cpu=0 slot=[0-9]+ ec=0x0*$expected_ec " "$UART_LOG" | head -1 || true)"
    if [ -z "$target" ] || [ -z "$line" ] ||
            ! grep -q " far=0x$target " <<<"$line" ||
            ! grep -Eq "$expected_detail" "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: EL1 read the user page 0x${target:-unknown} outside a user-access window, or did not report a permission data abort there" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: $MODE (EL1 load from user page 0x$target outside a window took a permission data abort)"
    exit 0
fi

# GitHub issue #1032: the EL1 fetch from a non-executable page is the
# verdict. ELR and FAR are the target, the ESR's IFSC is a permission
# fault (0b0011xx, any level), and the BRK written there never ran.
if [ "$MODE" = el1_exec_writable ] || [ "$MODE" = el1_exec_user ]; then
    target="$(sed -n 's/^takibi-exec-target=0x\([0-9a-f]*\)$/\1/p' "$ARTIFACT_DIR/arm-gdb.log" | head -1)"
    line="$(grep -aE "^oops: fail-stop seq=1 cpu=0 slot=[0-9]+ ec=0x0*$expected_ec " "$UART_LOG" | head -1 || true)"
    esr="$(printf '%s\n' "$line" | sed -n 's/.* esr=0x\([0-9a-f]*\) .*/\1/p')"
    if [ -z "$target" ] || [ -z "$line" ] || [ -z "$esr" ] ||
            [ $(( 0x$esr & 0x3c )) -ne $(( 0x0c )) ] ||
            ! grep -q " far=0x$target elr=0x$target\$" <<<"$line" ||
            ! grep -Eq "$expected_detail" "$UART_LOG" ||
            grep -Eq '^oops: fail-stop seq=[0-9]+ cpu=[0-9]+ slot=[0-9]+ ec=0x0*3c ' "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: EL1 executed, or did not report a permission fault at, the $MODE target 0x${target:-unknown}" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: EL1 instruction fetch from the $MODE target faulted (permission, esr=0x$esr)"
    exit 0
fi

# GitHub issue #486's two-core claim, restored by #634. Both cores reported,
# and the console lists them in machine-wide fault order: core 1 took ticket
# 1 before core 0 was let into its fault, so the console's listing (the
# last two records in the log) must read core 1 then core 0.
#
# Every line is anchored, and that is itself the assertion: two cores
# rendering to one UART at once shred each other's lines, so an anchored
# line is the evidence that the report claim ordered every write.
#
# The console's world stop is Partial and released whichever core won the
# console: the other is inside the fail-stop path with interrupts masked and
# cannot acknowledge. That is the documented answer for a second crashing
# core, and a Complete stop here would mean one core stopped the other
# before it could report -- the scenario this mode exists to exclude.
#
# `abandoned=0` keeps the report claim honest. It counts a core that gave up
# waiting and rendered into another's output anyway -- allowed, because a
# wedged core must not silence one that still has something to say, but
# never expected on a healthy run. If it fires, CRASH_REPORT_SPIN_TURNS
# stopped outlasting one report, which wants investigating, not raising.
# `contended` of at least one says the claim was actually asked the
# question: GDB left core 0 spinning on the claim core 1 held.
if [ "$MODE" = concurrent_fault ]; then
    if ! grep -Fxq "takibi-crash-stage: busy preserves local reader" "$ARTIFACT_DIR/arm-gdb.log" ||
       ! grep -Fxq "takibi-crash-stage: distinct peer workspace" "$ARTIFACT_DIR/arm-gdb.log"; then
        echo "FAIL kernel/qemu oops: local Busy or independent peer staging control missing" >&2
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    if ! grep -Eq "^oops: fail-stop seq=1 cpu=1 slot=0 ec=0x00000000000000$expected_ec " "$UART_LOG" ||
            ! grep -Eq "^oops: fail-stop seq=1 cpu=0 slot=8 ec=0x00000000000000$expected_ec " "$UART_LOG" ||
            ! grep -q '^oops: console owned by another core; parking$' "$UART_LOG" ||
            ! grep -Eq '^oops: world-stop partial mask=0x0+ released; other cores still run$' "$UART_LOG" ||
            grep -Eq '^oops: world-stop (complete|busy)' "$UART_LOG" ||
            ! grep -q '^ps: unavailable reason=machine-not-stopped$' "$UART_LOG" ||
            ! grep -q '^proc: unavailable reason=machine-not-stopped$' "$UART_LOG" ||
            grep -q '^ps: pid ppid state pages command$' "$UART_LOG" ||
            grep -q '^proc: pid=' "$UART_LOG" ||
            ! grep -Eq '^oops: cores reported=2 faults=2 contended=[1-9][0-9]* abandoned=0$' "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: two cores faulted together and the report does not show both" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
        exit 1
    fi
    order="$(grep '^oops: fail-stop seq=1 cpu=[01] ' "$UART_LOG" | tail -2 |
        sed 's/.*cpu=\([01]\) .*/\1/' | tr -d '\n')"
    if [ "$order" != "10" ]; then
        echo "FAIL kernel/qemu oops: the console listed the faults as '$order', not core-1-then-core-0" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        exit 1
    fi
    ext2_postcheck_after_stop
    echo "PASS kernel/qemu oops: two concurrent faults both reported, in fault order"
    exit 0
fi

if ! grep -Eq "^oops: fail-stop seq=[1-9][0-9]* cpu=[0-9]+ slot=8 ec=0x00000000000000$expected_ec " "$UART_LOG" ||
        ! grep -Eq "$saved_uart" "$UART_LOG" ||
        ! grep -Eq '^oops: trace count=([1-9]|1[0-6])$' "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: expected fail-stop UART report" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
if ! grep -q '^ddb: read-only crash console$' "$UART_LOG" ||
        ! grep -q '^trace count=' "$UART_LOG" ||
        ! grep -q '^ps: pid ppid state pages command$' "$UART_LOG" ||
        ! grep -Eq '^ps: 1 0 [RSZ] [0-9]+ ' "$UART_LOG" ||
        ! grep -Eq '^proc: pid=1 ppid=0 state=[RSZ] wait=[0-9]+ saved_sp=0x[0-9a-f]+ pages=[0-9]+ command=' "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: crash-console commands did not render" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
# GitHub issue #402: `asid=` is matched as "some assigned number", not as
# the literal 1 it used to be. A root's ASID is not its identity any more --
# the allocator recycles numbers by rolling the generation over, so root 0
# holds whatever number its last activation gave it. What still has to be
# true is that a running root has one at all, which a nonzero value says.
if [ "$MODE" != child_exec ] && [ "$MODE" != child_exec_prepare_failure ] &&
        { ! grep -Eq '^oops: trace seq=[1-9][0-9]* cpu=0 event=7 pid=1 gen=[1-9][0-9]* ' "$UART_LOG" ||
          ! grep -Eq '^oops: process pid=1 parent=0 state=2 wait=0 wait4_status_ptr=0x0+ root=[1-9][0-9]* asid=[1-9][0-9]* .* image=exec$' "$UART_LOG" ||
          ! grep -Eq '^oops: activity=[a-z-]+$' "$UART_LOG"; }; then
    echo "FAIL kernel/qemu oops: expected PID 1 process trace" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
if [ "$MODE" != child_exec ] && [ "$MODE" != child_exec_prepare_failure ] &&
        { ! grep -Eq '^process trace: count=([1-9]|1[0-6])$' "$UART_LOG" ||
          ! grep -Eq '^process trace: seq=[1-9][0-9]* cpu=0 event=7 pid=1 gen=[1-9][0-9]* ' "$UART_LOG"; }; then
    echo "FAIL kernel/qemu oops: on-demand process trace report was not callable before the crash" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
if [ "$MODE" != child_exec ] && [ "$MODE" != child_exec_prepare_failure ] &&
        ! grep -q ' tpidr_el0=0xfeedfacefeedface ' "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: saved TPIDR_EL0 was not retained" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# GitHub issue #1843: an oops with activity=syscall names the syscall. The
# child_exec modes fail-stop inside execve (221); data_abort_write's EL0
# fault reaches kernel_el0_fault_dispatch, which runs as the syscall
# activity with no number and must say so rather than print a stale one.
expected_syscall=
case "$MODE" in
    child_exec|child_exec_prepare_failure) expected_syscall='^oops: syscall nr=221$' ;;
    data_abort_write) expected_syscall='^oops: syscall nr=none$' ;;
esac
if [ -n "$expected_syscall" ] &&
        { ! grep -q '^oops: activity=syscall$' "$UART_LOG" ||
          ! grep -Eq "$expected_syscall" "$UART_LOG"; }; then
    echo "FAIL kernel/qemu oops: expected 'oops: activity=syscall' and a line matching '$expected_syscall'" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# GitHub issue #619: the core that runs the console stopped the other one
# first, so no running core can take the UART RX interrupt and eat the
# console's input. The console runs on the core that fail-stopped, which is
# not always core 0: since #610 an exec can run on a peer, so the
# child_exec modes fail-stop on whichever core ran it. The stopped cores are
# every other online one (#719: the guest has TAKIBI_QEMU_SMP of them).
faulted_cpu="$(grep -aoE '^oops: fail-stop seq=[0-9]+ cpu=[0-9]+ ' "$UART_LOG" |
    head -1 | sed 's/.*cpu=\([0-9]*\) /\1/')"
stopped_mask="$(qemu_online_mask_without "${faulted_cpu:-0}")"
if ! grep -Eq "^oops: world-stop complete mask=0x0*$stopped_mask\$" "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: the console ran without stopping the other core first" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# The child_exec modes' fork, prepare and commit may run on any core since
# #610 put exec on a peer; PID 1's own resume (event 7) is core 0's alone.
if [ "$MODE" = child_exec ] &&
        { ! grep -Eq '^oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=1 pid=[1-9][0-9]* ' "$UART_LOG" ||
          ! grep -Eq '^oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=2 pid=[1-9][0-9]* ' "$UART_LOG" ||
          ! grep -Eq '^oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=3 pid=[1-9][0-9]* ' "$UART_LOG" ||
          ! grep -q '^oops: exec prepare=debugger-after-commit$' "$UART_LOG"; }; then
    echo "FAIL kernel/qemu oops: child exec lifecycle trace was incomplete" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
if [ "$MODE" = child_exec_prepare_failure ] &&
        { ! grep -Eq '^oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=1 pid=[1-9][0-9]* ' "$UART_LOG" ||
          ! grep -q '^oops: exec prepare=clone-vm-missing$' "$UART_LOG" ||
          ! grep -q 'takibi-force-variant-return: KernelChildExecPrepareResult::CloneVmMissing via registers' "$ARTIFACT_DIR/arm-gdb.log"; }; then
    echo "FAIL kernel/qemu oops: forced child exec prepare failure was not named" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    sed 's/^/  /' "$ARTIFACT_DIR/arm-gdb.log" >&2 || true
    exit 1
fi
# GitHub issue #384: the report says WHO owns the pages it names, which is
# the lookup #373 spent a day doing by hand.  Both addresses are user VAs
# here, so this also proves the translation through the faulting process's
# own page table happened -- an untranslated VA would report "neither one
# of this allocator's pages nor mapped".
# Which of the two addresses resolves depends on the mode, and that is the
# point rather than an inconvenience: a fault injected at the first user
# instruction names a user text page in ELR, while a kernel-side fail-stop
# after an exec commit names one in FAR and has a kernel ELR.
# GitHub issue #270: child_exec mode used to require FAR to resolve too.
# That fail-stop is SVC-class -- it has no faulting address at all, so FAR
# is whatever the last real data abort left in the register, and whether
# that stale VA happens to be mapped in the exec'ing child's root is a fact
# about the process tree rather than about the report. It resolved while
# init.sh was PID 1 and does not under BusyBox init, having proved nothing
# either time. The default mode injects a real fault and still asserts the
# translation, which is where that coverage belongs; both owner lines are
# still required in every mode by the loop below.
case "$MODE" in
    child_exec|child_exec_prepare_failure) resolved= ;;
    *)          resolved=elr ;;
esac
if [ -n "$resolved" ] &&
        ! grep -Eq "^oops: $resolved page \(via root [0-9]+ -> 0x[0-9a-f]+\) is mapped into a process address space\$" \
        "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: expected the $resolved page's owner, resolved through the faulting root" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi
for line in far elr; do
    if ! grep -Eq "^oops: $line page " "$UART_LOG"; then
        echo "FAIL kernel/qemu oops: expected a $line-page owner line" >&2
        sed 's/^/  /' "$UART_LOG" >&2 || true
        exit 1
    fi
done

if [ -n "$expected_detail" ] && ! grep -Eq "$expected_detail" "$UART_LOG"; then
    echo "FAIL kernel/qemu oops: expected decoded data-abort write" >&2
    sed 's/^/  /' "$UART_LOG" >&2 || true
    exit 1
fi

# The CPU is confined to the read-only UART console, so the kernel-aware GDB
# command can still halt it and inspect the fixed CrashSnapshot. It reads the
# kernel's one stored object, not a
# duplicate ExceptionFrame or crash-record ABI in the test harness.
timeout "${GDB_BATCH_TIMEOUT:-600}" gdb-multiarch -q -batch "$ELF" \
    -ex "set remotelogfile ${GDB_REMOTE_LOGS[1]}" \
    -ex "target remote :$GDB_PORT" \
    -ex "interrupt" \
    -ex "source $SNAPSHOT_LAYOUT" \
    -ex "source $REPO_ROOT/scripts/kernel_crash_snapshot.gdb" \
    -ex "source $REPO_ROOT/scripts/kernel_debug_metadata.gdb" \
    -ex "takibi-debug-metadata $DEBUG_METADATA" \
    -ex "source $REPO_ROOT/scripts/kernel_state.gdb" \
    -ex "takibi-oops" \
    -ex "takibi-kernel" \
    -ex "takibi-constant ProcessTrace \$snapshot[\$takibi_crashsnapshot_trace / 8 + 2]" \
    -ex "takibi-enum ProcessSlotState \$snapshot[\$takibi_crashsnapshot_trace / 8 + 7]" \
    -ex "takibi-enum ProcessWaitReason \$snapshot[\$takibi_crashsnapshot_trace / 8 + 8]" \
    >"$ARTIFACT_DIR/snapshot-gdb.log" 2>&1 || true
expected_gdb_origin="${expected_origin/oops:/takibi-oops:}"
if ! grep -Eq "$expected_gdb_origin" "$ARTIFACT_DIR/snapshot-gdb.log"; then
    echo "FAIL kernel/qemu oops: retained provenance disagrees with UART" >&2
    exit 1
fi
if ! grep -Eq '^takibi-oops: seq=1 cpu=[0-9]+ slot=8 ' "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq "$saved_gdb" "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^takibi-oops: trace count=([1-9]|1[0-6])$' "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^ProcessTrace[A-Za-z]+ \([0-9]+\)$' "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^ProcessSlotState::[A-Za-z]+ \([0-9]+\)$' "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^ProcessWaitReason::[A-Za-z]+ \([0-9]+\)$' "$ARTIFACT_DIR/snapshot-gdb.log"; then
    echo "FAIL kernel/qemu oops: retained CrashSnapshot was not readable" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/snapshot-gdb.log" >&2 || true
    exit 1
fi
if ! grep -q '^takibi-kernel: ddb status=unpublished$' \
        "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^takibi-kernel: crash status=valid seq=1 cpu=[0-9]+ slot=8 ' \
        "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^takibi-kernel: crash process pid=[0-9]+ .* trace_count=([1-9]|1[0-6])$' \
        "$ARTIFACT_DIR/snapshot-gdb.log" ||
        ! grep -Eq '^takibi-kernel: crash-trace seq=[1-9][0-9]* cpu=[0-9]+ event=ProcessTrace[A-Za-z]+\([0-9]+\) ' \
        "$ARTIFACT_DIR/snapshot-gdb.log"; then
    echo "FAIL kernel/qemu oops: kernel-aware crash view was incomplete" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/snapshot-gdb.log" >&2 || true
    exit 1
fi
if [ "$MODE" != child_exec ] &&
        ! grep -Eq '^takibi-oops: trace seq=[1-9][0-9]* cpu=0 event=7 pid=1 gen=[1-9][0-9]* ' "$ARTIFACT_DIR/snapshot-gdb.log"; then
    echo "FAIL kernel/qemu oops: retained bootstrap trace was incomplete" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/snapshot-gdb.log" >&2 || true
    exit 1
fi
if [ "$MODE" = child_exec ] &&
        { ! grep -Eq '^takibi-oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=1 pid=[1-9][0-9]* ' "$ARTIFACT_DIR/snapshot-gdb.log" ||
          ! grep -Eq '^takibi-oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=2 pid=[1-9][0-9]* ' "$ARTIFACT_DIR/snapshot-gdb.log" ||
          ! grep -Eq '^takibi-oops: trace seq=[1-9][0-9]* cpu=[0-9]+ event=3 pid=[1-9][0-9]* ' "$ARTIFACT_DIR/snapshot-gdb.log"; }; then
    echo "FAIL kernel/qemu oops: retained child exec trace was incomplete" >&2
    sed 's/^/  /' "$ARTIFACT_DIR/snapshot-gdb.log" >&2 || true
    exit 1
fi

if [ "$MODE" = child_exec ] || [ "$MODE" = child_exec_prepare_failure ]; then
    python3 - "$ELF" "$UART_LOG" "$ARTIFACT_DIR" "$MODE" <<'PY_CAPTURE'
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
elf, uart, out = map(Path, sys.argv[1:4])
mode = sys.argv[4]
raw = uart.read_bytes()
text = raw.decode("ascii").replace("\r", "")
origin = re.search(r"^oops: origin=explicit caller_return_pc=(0x[0-9a-f]+) ", text, re.M)
header = re.search(r"^oops: fail-stop .* cpu=([0-9]+) ", text, re.M)
assert origin is not None and header is not None
raw_lines = "\n".join(line for line in text.splitlines()
                      if line.startswith(("oops: fail-stop", "oops: live")))
registers = dict(re.findall(r"\b(esr|far|elr|sp_el0|tpidr_el0|ttbr0)=(0x[0-9a-f]+)", raw_lines))
capture = {"schema": "takibi.kernel-stop/v1", "origin": "explicit",
           "caller_return_pc": origin.group(1), "cpu": int(header.group(1)),
           "elf_sha256": hashlib.sha256(elf.read_bytes()).hexdigest(),
           "uart_sha256": hashlib.sha256(raw).hexdigest(),
           "per_cpu_registers": [{"cpu": int(header.group(1)), "registers": registers}]}
source = out / "capture.json"
source.write_text(json.dumps(capture, indent=2) + "\n", encoding="ascii")
subprocess.run([sys.executable, "scripts/symbolize_invariant_stop.py", "--capture", str(source),
                "--elf", str(elf), "--out", str(out / "symbols")], check=True)
report = json.loads((out / "symbols/symbols.json").read_text())
# The stop each mode reaches (scripts/invariant_stop_sites.tsv): the forced
# CloneVmMissing prepare result stops in the return's match; the debugger
# switch after a committed exec stops in the success tail, which #1079 moved
# into kernel_syscall_child_exec_enter.
expected = {  # invariant-stop-expectations
            "child_exec": "kernel_syscall_child_exec_enter",
            "child_exec_prepare_failure": "kernel_syscall_child_exec_return"}[mode]
assert report["symbol"]["function"] == expected, report
PY_CAPTURE
fi

ext2_postcheck_after_stop
echo "PASS kernel/qemu oops: UART report and CrashSnapshot valid"
