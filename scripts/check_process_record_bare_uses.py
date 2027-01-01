#!/usr/bin/env python3
"""Keep ProcessRecord's trusted mints and destructive contracts explicit.

Bare record lookup is forbidden in the production source. The
compiler checks loans at marked deletion boundaries; this source check keeps
those markers and the private ownership mint from silently disappearing.

GitHub issue #2325: the parts of a ProcessRecord that one authority protects
are private to PARTS_PATH, and the compiler refuses their use elsewhere. This
keeps the fields private and lets only the listed accessors return a part. It
reads tracked source only and does not prove the mint or allocator protocol.

GitHub issue #2135: the family links and the times are also copied out one
field at a time, for a record that the caller has already. Those functions
return no part, so each one that is given a cell must ask for the run lock's
guard, or for the proof that no CPU runs.

GitHub issue #2620: a take that writes nothing into the record ties its result
to the run guard (`@ lock`), so its owner ends with that hold. The compiler
does not keep the tie on an owner that a function hands back, so every function
whose result carries an owner either spells the tie again or is one of the
listed places where the owner outlives the lock, and no new type or global may
carry one.
"""

import bisect
from collections import Counter
import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only, function_header, header_is_private, kernel_tree, per_file

PATH = pathlib.Path("kernel/kernel/process.tkb")
PARTS_PATH = pathlib.Path("kernel/kernel/process_signal_state.tkb")
GROUP_PATH = pathlib.Path("kernel/kernel/thread_group.tkb")
EXEC_PATH = pathlib.Path("kernel/kernel/process_exec_state.tkb")
FIXED_PATH = pathlib.Path("kernel/kernel/process_fixed_state.tkb")
BACKING_PATH = pathlib.Path("kernel/kernel/process_backing_state.tkb")
HANDLE_PATH = pathlib.Path("kernel/kernel/process_handle_state.tkb")
FAMILY_PATH = pathlib.Path("kernel/kernel/process_family_state.tkb")
TIME_PATH = pathlib.Path("kernel/kernel/process_time_state.tkb")
WAIT_PATH = pathlib.Path("kernel/kernel/process_wait_state.tkb")
SCHEDULE_PATH = pathlib.Path("kernel/kernel/process_schedule_state.tkb")
# struct -> its fields that must be private.
PART_FIELDS = {
    "ProcessRunCell": ("part",), "ProcessSignals": ("table", "actions"),
    # GitHub issue #2372: what the threads of a process have together.
    "ThreadGroup": ("members", "umask_from_default", "signals"),
    "ProcessSignalMasks": ("caught", "ignored"),
    "ProcessExecCell": ("part",), "ProcessIdentityCell": ("part",),
    "ProcessIdentityPart": ("executable_path", "executable_path_length"),
    # One value, a copy for each protector; no function returns a part of these.
    "ProcessBackingSharedCell": ("words",), "ProcessBackingOwnCell": ("words",),
    "ProcessHandleCell": ("words",),
    "ProcessFixedCell": ("pid", "start_time_ticks", "kernel_thread", "stack_run"),
    "ProcessFamilyCell": ("part",),
    "ProcessFamilyFlags": ("has_parent", "orphaned", "has_first_child"),
    "ProcessTimeCell": ("part",),
    "ProcessWaitCell": ("part",),
    "ProcessScheduleCell": ("part",),
    # The two stack pointers of the context switch, one atomic word each.
    "ProcessSavedFrame": ("sp",), "ProcessOrdinarySave": ("sp",),
    # Atomic cells that the running process writes with no lock.
    "ProcessWaitDecision": ("reason", "deadline_ticks", "deadline_result"),
}
# Only their own file may call them: a whole group would show its other
# fields, and the identity part is written through its file's functions.
PRIVATE_ACCESSORS = ("thread_group_locked", "thread_group_of_words", "thread_group_locked_view_record",
                     "thread_group_transfer_loan", "scheduled_process_identity_reserved",
                     # GitHub issue #2135: the record as `&mut`, for the
                     # writers of its state, which has no clause.
                     "scheduled_process_record_owned_mut",
                     "scheduled_process_state_record_found",
                     "scheduled_process_state_record_live_locked",
                     "scheduled_process_state_record_owned")
# The only functions that return a part, and the authority each one takes.
PART_ACCESSORS = {
    "scheduled_process_run_live_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "thread_group_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    # The two steps of thread_group_locked: the words of a live member, then
    # their group.
    "thread_group_of_words":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "thread_group_signals_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    # The two steps that give thread_group_locked its loan: the view exists
    # only there, made from the pool's guard and the run guard.
    "thread_group_locked_view_record": "source: borrow ThreadGroupLockedView[lock, pool]",
    "thread_group_transfer_loan":
        "source: borrow ThreadGroupLockedView[lock, pool], "
        "destination: borrow ProcessRunGuard[lock]",
    "scheduled_process_exec_live_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_exec_of_slot":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_exec_found":
        "found: sink ProcessRecordLockedView[&scheduled_process_run_lock, pool], "
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_identity_current":
        "running: borrow ProcessCurrent[process, phase]",
    "scheduled_process_identity_reserved":
        "owner: borrow ScheduledProcessOwner[process], "
        "reserved: borrow ProcessReserved[process, held]",
    # The fields that only a record's creator writes (process.tkb); its
    # callers are the rows of scripts/allowed_callers.tsv.
    "scheduled_process_fixed_creating":
        "owner: borrow ScheduledProcessOwner[process], "
        "reserved: borrow ProcessReserved[process, ProcessState::Constructing]",
    "scheduled_process_family_live_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_family_found":
        "found: sink ProcessRecordLockedView[&scheduled_process_run_lock, pool], "
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_time_live_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_schedule_found":
        "found: sink ProcessRecordLockedView[&scheduled_process_run_lock, pool], "
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    # The part of the record that a queue link names (process.tkb).
    "process_queue_schedule":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_wait_live_locked":
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
    "scheduled_process_wait_found":
        "found: sink ProcessRecordLockedView[&scheduled_process_run_lock, pool], "
        "guard: borrow ProcessRunGuard[&scheduled_process_run_lock]",
}
# The cells that are also read and written one field at a time.
CELL_PARAMETERS = re.compile(r":\s*borrow\s+&(?:mut\s+)?Process(?:Family|Time|Wait|Schedule)Cell\b")
CELL_AUTHORITIES = ("guard: borrow ProcessRunGuard[", "stopped: borrow MachineStopped[")
# Both begin with a literal and no \b, as FN_CANDIDATE_RE does and for its
# reason (GitHub issue #1573): the controls scan each text many times.
PART_RETURN_RE = re.compile(
    r"fn\s+(\w+)\s*\(([^{}]*?)\)\s*->\s*(?:&mut |&|\*)\s*(?:Process(?:Run|Exec|Identity|BackingShared|BackingOwn|Fixed|Handle|Family|Time|Wait|Schedule)(?:Part|Cell)"
    r"|ProcessSignals|ThreadGroup)\b")
FIELD_ACCESS_RE = re.compile(r"fn\s+(\w+)\s*\(([^{}]*?)\)\s*(?:->[^{}]*?)?\{")
# A bounded type, `{0..<N as usize}`, puts braces in a signature, which the two
# patterns above do not cross. A block of statements has a `;` and stays.
BOUNDED_TYPE_RE = re.compile(r"\{[^{};]*\.\.[^{};]*\}")
BUDGET = 0
RAW_CALLS = Counter()
OWNER_MINTS = Counter({name: 1 for name in (
    "scheduled_process_alloc_finish",
    # GitHub issue #831: the boot thread's record, owned while it is built.
    "scheduled_process_alloc_boot_thread",
    "scheduled_process_ready_take",
    "scheduled_process_constructing_take",
    "scheduled_process_exited_take",
    "scheduled_process_running_take",
    "scheduled_process_blocked_take",
)})
CONTRACTS = {
    "scheduled_process_transfer_owned_loan": "loan_transfer",
    "scheduled_process_transfer_locked_loan": "loan_transfer",
    "scheduled_process_transfer_current_loan": "loan_transfer",
    "scheduled_process_slot_remove": "record_mutates_ProcessRunGuard",
    "scheduled_process_reap_remove": "record_mutates_ScheduledProcessOwner",
    "scheduled_process_reap_teardown": "record_mutates_ScheduledProcessOwner",
}
PRIVATE = (
    "scheduled_process_owner_new", "process_running_new",
    # GitHub issues #2135, #2620: the mint of a reservation.
    "process_reserved_new",
    "scheduled_process_transfer_owned_loan",
    "scheduled_process_transfer_locked_loan",
    "scheduled_process_transfer_current_loan",
    "scheduled_process_locked_view_new",
    "scheduled_process_current_view_new",
)
# GitHub issue #2620: the variants whose payload is an owner, and the
# functions whose result is an owner that outlives the run lock: a record just
# allocated, the exited take (it wrote Reaping), and the starts (they wrote
# Running).
# What every owner type's name begins with: a file without it carries no owner.
OWNER_PREFIX = "ScheduledProcess"
OWNER_VARIANTS = frozenset(OWNER_PREFIX + name for name in (
    "AllocResult", "ReadyTakeResult", "ConstructingTakeResult",
    "ExitedTakeResult", "RunningTakeResult", "BlockedTakeResult",
    "ProbeRootResult"))
LASTING_OWNER_RESULTS = frozenset((
    "scheduled_process_owner_new",
    "scheduled_process_alloc_finish",
    "scheduled_process_alloc_unpublished",
    "scheduled_process_exited_take",
    "scheduled_process_start_observed",
    "scheduled_process_probe_start",
    "scheduled_process_probe_root_acquire",
))
OWNER_WORD_RE = re.compile(
    r"\b(?:" + OWNER_PREFIX + r"Owner\b|" + "|".join(sorted(OWNER_VARIANTS)) + r"\b)")
TYPE_BLOCK_RE = re.compile(r"\b(?:struct|variant)\s+(\w+)[^{;]*\{")
GLOBAL_RE = re.compile(r"^(?:private\s+)?let\s+(?:mut\s+)?(\w+)\s*:([^;=]*)", re.M)
EFFECTS_RE = re.compile(r"!\s*\{[^{}]*\}")
# GitHub issue #2135: a clause names the types of the authorities that protect
# a field; the field holds none of them.
GUARD_CLAUSE_RE = re.compile(r"guarded_by\s*\([^()]*\)")
TIE_RE = re.compile(r"@\s*&?\w+\s*(?:borrows\s*\([^()]*\))?\s*$")
FN_RE = function_header(suffix=r"\(")
CONTRACT_RE = function_header(suffix=r"\([\s\S]*?\)\s*(?:->[^{}]+)?!\{([^}]*)\}")
# GitHub issue #1573: unanchored literal prefixes, so re skips ahead with a
# fast substring search; a leading \b or ^ made each pattern try every
# offset of the 16k-line file for each of the controls' sixteen texts. The
# word boundary and the header are checked at each candidate instead.
FN_CANDIDATE_RE = re.compile(r"fn\s")
CALL_RE = re.compile(r"scheduled_process_(?:record_(at|of)|(owner_new))\s*\(")
WORD_RE = re.compile(r"\w")


def headers_of(text: str) -> list[re.Match]:
    """FN_RE's one-line matches, in order: what a line-by-line match finds."""
    headers = []
    seen = set()
    for candidate in FN_CANDIDATE_RE.finditer(text):
        line = text.rfind("\n", 0, candidate.start()) + 1
        if line in seen:
            continue
        seen.add(line)
        match = FN_RE.match(text, line)
        if match and "\n" not in match[0]:
            headers.append(match)
    return headers


def problems(text: str) -> list[str]:
    text = code_only(text)  # GitHub issue #818: block comments too
    headers = headers_of(text)
    starts = [m.start() for m in headers]
    private = {m[1] for m in headers if header_is_private(m)}
    spans: dict[str, tuple[int, int]] = {}
    for index, match in enumerate(headers):
        end = starts[index + 1] if index + 1 < len(headers) else len(text)
        spans[match[1]] = (match.start(), end)
    raw = Counter()
    owners = Counter()
    for match in CALL_RE.finditer(text):
        if match.start() and WORD_RE.match(text, match.start() - 1):
            continue  # no word boundary before the name
        index = bisect.bisect_right(starts, match.start()) - 1
        if index >= 0 and match.start() < headers[index].end():
            continue  # the header's own name, not a call
        enclosing = headers[index][1] if index >= 0 else "<file scope>"
        if match[1]:
            raw[(enclosing, match[1])] += 1
        else:
            owners[enclosing] += 1
    bodies = {name: text[start:end] for name, (start, end) in spans.items()
              if name in CONTRACTS}
    owners = +owners
    result = []
    if sum(raw.values()) != BUDGET or raw != RAW_CALLS:
        result.append("bare record lookup must remain absent")
    if owners != OWNER_MINTS:
        result.append("scheduled ownership mints differ from the seven "
                      "reviewed allocation/state-transfer bodies")
    if "\nprivate linear view ProcessCurrent[" not in "\n" + text:
        result.append("ProcessCurrent must remain a private view mint")
    if not re.search(r"\nlinear struct ProcessReserved\[[^{]*\{\s*private none:",
                     "\n" + text):
        result.append("ProcessReserved must keep its field private, so only "
                      "this file makes one")
    for name in PRIVATE:
        if name not in private:
            result.append(f"{name} must remain private to its mint module")
    for name, required in CONTRACTS.items():
        body = bodies.get(name, "")
        header = CONTRACT_RE.match(body)
        effects = [] if header is None else [word.strip() for word in header[2].split(",")]
        if required not in effects:
            result.append(f"{name} must declare {required} at its reviewed loan boundary")
    return result


@per_file
def owner_results(code: str) -> tuple:
    """(the types and globals of one file that carry an owner; its functions
    whose result carries one, each with whether that result spells a tie)."""
    code = EFFECTS_RE.sub("", BOUNDED_TYPE_RE.sub("Bounded", code))
    code = GUARD_CLAUSE_RE.sub("", code)
    types = []
    for match in TYPE_BLOCK_RE.finditer(code):
        depth = 1
        end = match.end()
        while end < len(code) and depth:
            depth += {"{": 1, "}": -1}.get(code[end], 0)
            end += 1
        if OWNER_WORD_RE.search(code, match.end(), end):
            types.append(match[1])
    types += [match[1] for match in GLOBAL_RE.finditer(code)
              if OWNER_WORD_RE.search(match[2])]
    functions = []
    for match in FN_CANDIDATE_RE.finditer(code):
        header = FN_RE.match(code, code.rfind("\n", 0, match.start()) + 1)
        if header is None:
            continue
        depth = 0
        position = header.end() - 1
        while position < len(code):
            depth += {"(": 1, ")": -1}.get(code[position], 0)
            position += 1
            if not depth:
                break
        opening = code.find("{", position)
        result = code[position:opening if opening >= 0 else len(code)].strip()
        if OWNER_WORD_RE.search(result):
            functions.append((header[1], TIE_RE.search(result) is not None))
    return tuple(types), tuple(functions)


def owner_problems(sources: dict) -> list[str]:
    result = []
    for path, code in sources.items():
        # Most of the tree: neither blanked nor scanned (#2771). Blanking a
        # comment adds no text, so the raw file answers this.
        if OWNER_PREFIX not in code:
            continue
        types, functions = owner_results(code_only_of_file(code))
        for name in types:
            if name not in OWNER_VARIANTS:
                result.append(f"{path}: {name} carries a ScheduledProcessOwner and is not reviewed")
        for name, tied in functions:
            if not tied and name not in LASTING_OWNER_RESULTS:
                result.append(f"{path}: {name} hands back an owner without `@ lock`, "
                              "so it lasts after the hold that took it")
    return result


def owner_sources() -> dict:
    return {str(path): path.read_text() for path in kernel_tree()}


# Between the files of parts_text: each is blanked of comments once, so a
# control that edits one file does not scan the others again.
FILE_BREAK = "\f"
code_only_of_file = per_file(code_only)


def parts_text() -> str:
    """Every file that could name a part: the state files and process.tkb."""
    return FILE_BREAK.join(path.read_text() for path in (PARTS_PATH, EXEC_PATH, FIXED_PATH, BACKING_PATH,
                                                   GROUP_PATH,
                                                   HANDLE_PATH, FAMILY_PATH,
                                                   TIME_PATH, WAIT_PATH, SCHEDULE_PATH, PATH))


@per_file
def signatures_of(code: str) -> tuple:
    """(the functions of one file that return a part, with their parameters;
    those that are given a cell and ask for no authority)."""
    code = BOUNDED_TYPE_RE.sub("Bounded", code)

    def whole_words(pattern):
        return (match for match in pattern.finditer(code)
                if match.start() == 0 or not WORD_RE.match(code, match.start() - 1))

    returns = tuple((match[1], " ".join(match[2].split()))
                    for match in whole_words(PART_RETURN_RE))
    bare = []
    for match in whole_words(FIELD_ACCESS_RE):
        parameters = " ".join(match[2].split())
        if CELL_PARAMETERS.search(parameters) and not parameters.startswith(CELL_AUTHORITIES):
            bare.append(match[1])
    return returns, tuple(bare)


@per_file
def privacy_of(code: str) -> tuple:
    """(name, whether private) for each function header of one file: a search
    of the joined text for each name costs more than this check may (#51)."""
    return tuple((match[1], header_is_private(match)) for match in headers_of(code))


def part_problems(text: str) -> list[str]:
    files = tuple(map(code_only_of_file, text.split(FILE_BREAK)))
    text = FILE_BREAK.join(files)
    result = []
    for name, fields in PART_FIELDS.items():
        match = re.search(r"struct\s+" + name + r"\s*\{([^}]*)\}", text)
        for field in fields:
            if match is None or not re.search(
                    r"\bprivate\s+" + field + r"\s*:", match[1]):
                result.append(f"{name}.{field} must stay private to its file")
    found = {name: parameters for code in files
             for name, parameters in signatures_of(code)[0]}
    for name in sorted(set(found) | set(PART_ACCESSORS)):
        if name not in PART_ACCESSORS:
            result.append(f"{name} returns a part of ProcessRecord and is not reviewed")
        elif not found.get(name, "").startswith(PART_ACCESSORS[name]):
            result.append(f"{name} must take `{PART_ACCESSORS[name]}`")
    for code in files:
        for name in signatures_of(code)[1]:
            result.append(f"{name} must take the guard of the run lock or MachineStopped")
    privacy: dict = {}
    for code in files:
        for name, private in privacy_of(code):
            privacy.setdefault(name, private)
    for name in PRIVATE_ACCESSORS:
        if not privacy.get(name):
            result.append(f"{name} must stay private to its file")
    return result


def main() -> int:
    source = PATH.read_text()
    failures = (problems(source) + part_problems(parts_text())
                + owner_problems(owner_sources()))
    if failures:
        for failure in failures:
            print("FAIL process-record-bare-uses: " + failure, file=sys.stderr)
        return 1
    report_pass("process-record-bare-uses",
                "no bare lookup, seven ownership mint bodies, private record parts, "
                "private constructors, owned loan transfer and destructive teardown/removal contracts, "
                "and no owner handed back past its hold unreviewed",
                lines=len(source.splitlines()), owner_mints=sum(OWNER_MINTS.values()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
