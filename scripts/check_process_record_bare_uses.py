#!/usr/bin/env python3
"""Keep ProcessRecord's trusted mints and destructive contracts explicit.

Bare record lookup is forbidden in the production source. The
compiler checks loans at marked deletion boundaries; this source check keeps
those markers and the private ownership mint from silently disappearing. It
reads tracked source only and does not prove the mint or allocator protocol.
"""

import bisect
from collections import Counter
import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only, function_header, header_is_private

PATH = pathlib.Path("kernel/kernel/process.tkb")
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
    "kernel_process_clone_begin",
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
    "scheduled_process_transfer_owned_loan",
    "scheduled_process_transfer_locked_loan",
    "scheduled_process_transfer_current_loan",
    "scheduled_process_locked_view_new",
    "scheduled_process_current_view_new",
)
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
        result.append("scheduled ownership mints differ from the eight "
                      "reviewed allocation/state-transfer bodies")
    if "\nprivate linear view ProcessCurrent[" not in "\n" + text:
        result.append("ProcessCurrent must remain a private view mint")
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


def main() -> int:
    source = PATH.read_text()
    failures = problems(source)
    if failures:
        for failure in failures:
            print("FAIL process-record-bare-uses: " + failure, file=sys.stderr)
        return 1
    report_pass("process-record-bare-uses",
                "no bare lookup, eight ownership mint bodies, "
                "private constructors, owned loan transfer and destructive teardown/removal contracts",
                lines=len(source.splitlines()), owner_mints=sum(OWNER_MINTS.values()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
