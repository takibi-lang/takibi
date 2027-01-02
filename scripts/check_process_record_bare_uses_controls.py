#!/usr/bin/env python3
"""Controls for ProcessRecord mint scope and destructive annotation retention."""

from control_patch import replace_once, replace_in_function
from check_process_record_bare_uses import (
    PATH, owner_problems, owner_sources, part_problems, parts_text, problems)
from pass_line import report_pass


def main() -> int:
    source = PATH.read_text()
    assert not problems(source), "the production source must pass"
    inline_lookup = replace_once(source, "fn scheduled_process_record_locked(", "inline fn scheduled_process_record_locked(")
    assert not problems(inline_lookup), "an inline accessor must retain its body identity"
    controls = {
        "public view mint": replace_once(source, "private linear view ProcessCurrent[", "linear view ProcessCurrent["),
        # GitHub issues #2135, #2620: only process.tkb makes a reservation.
        "public reservation field": replace_in_function(
            source, "linear struct ProcessReserved[", "private none:", "none:"),
        "public reservation mint": replace_once(
            source, "private inline fn process_reserved_new(", "inline fn process_reserved_new("),
        "owner lookup restores raw escape": replace_once(source, "let record = scheduled_process_transfer_owned_loan(source, owner);", "let record = scheduled_process_record_at(owner.pool_index);"),
        # GitHub issue #845: the owned transfer's own marker. The bare
        # marker repeats, and its first copy was the locked transfer's.
        "owned transfer marker": replace_once(
            source,
            "destination: borrow ScheduledProcessOwner[process])\n"
            "        -> &mut ProcessRecord @ process !{loan_transfer}",
            "destination: borrow ScheduledProcessOwner[process])\n"
            "        -> &mut ProcessRecord @ process"),
        "public owned transfer": replace_once(source, "private inline fn scheduled_process_transfer_owned_loan(", "inline fn scheduled_process_transfer_owned_loan("),
        "slot removal marker": replace_in_function(source, "private fn scheduled_process_slot_remove(", "record_mutates_ProcessRunGuard,", ""),
        "reap removal marker": replace_in_function(source, "fn scheduled_process_reap_remove(", "record_mutates_ScheduledProcessOwner", ""),
        "commented marker": replace_in_function(source, "fn scheduled_process_reap_remove(", "record_mutates_ScheduledProcessOwner", "// record_mutates_ScheduledProcessOwner\n"),
        "borrowed teardown marker": replace_in_function(source, "fn scheduled_process_reap_teardown(", "record_mutates_ScheduledProcessOwner", ""),
        "commented teardown marker": replace_in_function(source, "fn scheduled_process_reap_teardown(", "record_mutates_ScheduledProcessOwner", "// record_mutates_ScheduledProcessOwner\n"),
        "public locked wrapper mint": replace_once(source, "private inline fn scheduled_process_locked_view_new(", "inline fn scheduled_process_locked_view_new("),
        "additional raw caller": source +
            "\nfn unreviewed() { scheduled_process_record_at(0); }\n",
        "additional ownership mint": source +
            "\nfn unreviewed() { scheduled_process_owner_new(0, 0); }\n",
        "public owner mint": replace_once(source, "private fn scheduled_process_owner_new(", "fn scheduled_process_owner_new("),
        "public running wrapper mint": replace_once(source, "private inline fn scheduled_process_current_view_new(", "inline fn scheduled_process_current_view_new("),
        "public running mint": replace_once(source, "private inline fn process_running_new(", "inline fn process_running_new("),
    }
    for name, changed in controls.items():
        assert changed != source, f"control {name} did not change the input"
        assert problems(changed), f"control {name} was accepted"
    parts = parts_text()
    assert not part_problems(parts), "the production parts must pass"
    # GitHub issue #2325: a part that another file or a lock-free view reaches.
    part_controls = {
        "public run part": replace_once(parts, "private part: ProcessRunPart\n", "part: ProcessRunPart\n"),
        "public group signals": replace_once(parts, "private signals: ProcessSignals;", "signals: ProcessSignals;"),
        "public group accessor": replace_once(
            parts, "private fn thread_group_locked(", "fn thread_group_locked("),
        "group signals by any lock's guard": replace_in_function(
            parts, "fn thread_group_signals_locked(",
            "ProcessRunGuard[&scheduled_process_run_lock]", "ProcessRunGuard[lock]"),
        "public mask": replace_once(parts, "private caught: u64;", "caught: u64;"),
        "public masks": replace_once(parts, "private actions: ProcessSignalMasks;", "actions: ProcessSignalMasks;"),
        "public table": replace_once(parts, "private table: [", "table: ["),
        "commented private": replace_once(parts, "private table: [", "/* private table: */ table: ["),
        "any lock's guard": replace_in_function(
            parts, "fn scheduled_process_run_live_locked(",
            "ProcessRunGuard[&scheduled_process_run_lock]", "ProcessRunGuard[lock]"),
        "public exec part": replace_once(parts, "private part: ProcessExecPart\n", "part: ProcessExecPart\n"),
        "public identity part": replace_once(
            parts, "private part: ProcessIdentityPart\n", "part: ProcessIdentityPart\n"),
        "exec part by any lock's guard": replace_in_function(
            parts, "fn scheduled_process_exec_of_slot(",
            "ProcessRunGuard[&scheduled_process_run_lock]", "ProcessRunGuard[lock]"),
        "public owner accessor": replace_once(
            parts, "private inline fn scheduled_process_identity_reserved(",
            "inline fn scheduled_process_identity_reserved("),
        "public shared backing": replace_in_function(
            parts, "struct ProcessBackingSharedCell {", "private words:", "words:"),
        "public own backing": replace_in_function(
            parts, "struct ProcessBackingOwnCell {", "private words:", "words:"),
        "public handle": replace_in_function(
            parts, "struct ProcessHandleCell {", "private words:", "words:"),
        "public pid": replace_in_function(
            parts, "struct ProcessFixedCell {", "private pid:", "pid:"),
        "backing accessor": parts +
            "\nfn unreviewed(record: borrow &mut ProcessRecord)\n"
            "        -> &mut ProcessBackingOwnCell @ record { return &record.backing_own; }\n",
        "public family part": replace_once(
            parts, "private part: ProcessFamilyPart\n", "part: ProcessFamilyPart\n"),
        "public time part": replace_once(
            parts, "private part: ProcessTimePart\n", "part: ProcessTimePart\n"),
        "public wait part": replace_once(
            parts, "private part: ProcessWaitPart\n", "part: ProcessWaitPart\n"),
        "public wait reason": replace_once(
            parts, "private reason: Atomic(ProcessWaitReason);",
            "reason: Atomic(ProcessWaitReason);"),
        "wait field without the guard": replace_in_function(
            parts, "fn process_wait_status_ptr(",
            "guard: borrow ProcessRunGuard[&scheduled_process_run_lock],", ""),
        "public schedule part": replace_once(
            parts, "private part: ProcessSchedulePart\n", "part: ProcessSchedulePart\n"),
        "schedule value without the guard": replace_in_function(
            parts, "fn process_schedule_next(",
            "guard: borrow ProcessRunGuard[&scheduled_process_run_lock],", ""),
        "stack owner written without the guard": replace_in_function(
            parts, "fn process_schedule_set_stack_owner(",
            "guard: borrow ProcessRunGuard[&scheduled_process_run_lock],", ""),
        "public record writer": replace_once(
            parts, "private inline fn scheduled_process_state_record_owned(",
            "inline fn scheduled_process_state_record_owned("),
        "public saved frame word": replace_once(
            parts, "struct ProcessSavedFrame {\n    private sp: AtomicWord;",
            "struct ProcessSavedFrame {\n    sp: AtomicWord;"),
        "public ordinary save word": replace_once(
            parts, "struct ProcessOrdinarySave {\n    private sp: AtomicWord;",
            "struct ProcessOrdinarySave {\n    sp: AtomicWord;"),
        "public family flag": replace_once(
            parts, "private parent_state: Atomic(ProcessParentState);",
            "parent_state: Atomic(ProcessParentState);"),
        "family field without the guard": replace_in_function(
            parts, "fn process_family_parent(",
            "guard: borrow ProcessRunGuard[&scheduled_process_run_lock],", ""),
        "time field without the guard": replace_in_function(
            parts, "fn process_itimer_real_set_due(",
            "guard: borrow ProcessRunGuard[&scheduled_process_run_lock],", ""),
        "unreviewed family accessor": parts +
            "\nfn unreviewed(record: borrow &mut ProcessRecord)\n"
            "        -> &mut ProcessFamilyPart @ record { return &record.family.part; }\n",
        "unreviewed group accessor": parts +
            "\nfn unreviewed(group: borrow &mut ThreadGroup)\n"
            "        -> &mut ProcessSignals @ group { return &group.signals; }\n",
        "unreviewed accessor with a bounded parameter": parts +
            "\nfn unreviewed(record: borrow &mut ProcessRecord, i: {0..<2 as usize})\n"
            "        -> &mut ProcessSchedulePart @ record { return &record.schedule.part; }\n",
        "unreviewed accessor": parts +
            "\nfn unreviewed(record: borrow &mut ProcessRecord)\n"
            "        -> &mut ProcessRunPart @ record { return &record.run.part; }\n",
    }
    for name, changed in part_controls.items():
        assert changed != parts, f"control {name} did not change the input"
        assert part_problems(changed), f"control {name} was accepted"
    owners = owner_sources()
    assert not owner_problems(owners), "the production owners must pass"
    # GitHub issue #2620: an owner of a take that a function or a type would
    # keep past the hold.
    process = str(PATH)
    owner_controls = {
        "slot take without the tie": replace_in_function(
            source, "private fn scheduled_process_blocked_take_slot(",
            "ScheduledProcessBlockedTakeResult @ lock", "ScheduledProcessBlockedTakeResult"),
        "take without the tie": replace_in_function(
            source, "fn scheduled_process_running_take(",
            "ScheduledProcessRunningTakeResult @ lock", "ScheduledProcessRunningTakeResult"),
        "unreviewed hand back": source +
            "\nfn unreviewed(owner: sink ScheduledProcessOwner[process])\n"
            "        -> ScheduledProcessOwner[process] { return owner; }\n",
        "unreviewed carrier": source +
            "\nvariant Unreviewed { Kept(exists p: usize. ScheduledProcessOwner[p]); }\n",
        "unreviewed field beside a clause": source +
            "\nstruct Unreviewed { private kept: Place(exists p: usize. ScheduledProcessOwner[p])"
            " guarded_by(scheduled_process_run_lock); }\n",
        "unreviewed global": source +
            "\nprivate let mut unreviewed: Place(exists p: usize. ScheduledProcessOwner[p]);\n",
    }
    for name, changed in owner_controls.items():
        assert changed != source, f"control {name} did not change the input"
        assert owner_problems({**owners, process: changed}), f"control {name} was accepted"
    # The scan passes over a file that names no owner; the first one that such
    # a file keeps must still be seen.
    other = next(path for path, code in owners.items() if "ScheduledProcess" not in code)
    newcomer = owners[other] + (
        "\nvariant Unreviewed { Kept(exists p: usize. ScheduledProcessOwner[p]); }\n")
    assert owner_problems({**owners, other: newcomer}), "control owner in a new file was accepted"
    count = len(controls) + len(part_controls) + len(owner_controls) + 1
    report_pass("process-record-bare-uses controls",
                f"production passes and {count} marker/mint/part regressions fail",
                controls=count)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
