#!/usr/bin/env python3
"""Compile real kernel overlays to enforce handling of user-memory stores.

GitHub issue #725: a validated write range does not allocate a copy-on-write
page's private copy, so every store into it can still fail. The stores answer
the must_use UserWriteResult; ignoring one, binding it and never matching, or
reading it as a bool must each be a compile error. These controls append to
the maintained kernel/mm/user_memory.tkb, so they exercise the production
signatures rather than a copied fixture.

The received packet's case asks the driver for one outside the reviewed
completion paths.

Run after kernelbuild with the built compiler and the QEMU root source list.
The controls compile the source without linking or booting a kernel.
"""

from __future__ import annotations

import argparse
from pathlib import Path

from kernel_compile_flags import kernel_compile_flags
from overlay_jobs import run_overlay_cases
from pass_line import CaseCount, report_pass


def held_rx_cases(repo: Path):
    driver_path = Path("kernel/drivers/net/virtio_net.tkb")
    driver = (repo / driver_path).read_text(encoding="ascii")
    return [
        ("received packet from an unreviewed observer", driver_path,
         driver + """
private fn held_rx_unreviewed_observer(length: {0..<2147483648 as i64}, slot: u8,
        posted: sink VirtioPkt_RxPosted[pb, po, 1, request],
        witness: sink VirtioPkt_PktReceived[request]) -> NetRxHeld[pb, po] {
    return net_rx_complete(length, slot, posted, witness);
}
""", ("retained-dma-rx-mint", "held_rx_unreviewed_observer")),
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("sources", nargs="+")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    compiler = args.compiler.resolve()
    edited = Path("kernel/mm/user_memory.tkb")
    source = (repo / edited).read_text(encoding="ascii")
    cases = [
        ("handled store", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process]) -> bool {
    match user_write_join(user_zero_fill(current, range), user_write_u32(current, range, 0, 1)) {
        UserWriteResult::Fault => { return false; }
        UserWriteResult::Written => { return true; }
    }
}
""", None),
        ("ignored store", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process]) {
    user_zero_fill(current, range);
}
""", ("must-use result of 'user_zero_fill'",)),
        ("store bound and never matched", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process], source: borrow []u8) {
    let copied = copy_to_user_span(current, range, source, 0, 1);
}
""", ("must-use value 'copied' is never handled",)),
        ("store read as a bool", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process], source: []u8) -> bool {
    let sent: bool = copy_to_user(current, range, source);
    return sent;
}
""", ("cannot unify", "UserWriteResult", "bool")),
        ("store with another running generation", """
private fn user_write_control(current: borrow ProcessCurrent[other, ProcessState::Running],
        range: borrow UserWriteRange[process], source: []u8) -> UserWriteResult {
    return copy_to_user(current, range, source);
}
""", ("static value mismatch",)),
        ("scalar store with another running generation", """
private fn user_write_control(current: borrow ProcessCurrent[other, ProcessState::Running],
        range: borrow UserWriteRange[process]) -> UserWriteResult {
    return user_write_u32(current, range, 0, 1);
}
""", ("static value mismatch",)),
    ]
    cases = [(name, edited, source + appended, expect) for name, appended, expect in cases]

    def judge(case, result):
        name, _, _, expected = case
        output = result.stdout + result.stderr
        status_ok = result.returncode == 0 if expected is None else result.returncode != 0
        diagnostic_ok = expected is None or all(part in output for part in expected)
        if status_ok and diagnostic_ok:
            return None
        return f"FAIL user-write-result: {name}: status={result.returncode}; expected={expected}\n{output}"

    def run(cases, *policy):
        return run_overlay_cases(
            repo, "takibi-user-write-result-", cases,
            lambda case: (case[1], case[2]),
            lambda overlay: [str(compiler), *args.sources, *kernel_compile_flags(),
                             "--internal-allow-unused", *policy, "-o", str(overlay / "check.o")],
            judge)

    # Only the build's own caller table refuses the received packet's case.
    failures = run(cases) + run(held_rx_cases(repo), "--kernel-allowed-callers",
                                str(repo / "scripts/allowed_callers.tsv"))
    ran = CaseCount()
    for failure in failures:
        ran.note()
        if failure is not None:
            print(failure)
    if any(failures):
        return 1
    report_pass("user-write-result", f"{ran.ran} kernel controls cover store results, "
                "process identity and received packets", cases=ran.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
