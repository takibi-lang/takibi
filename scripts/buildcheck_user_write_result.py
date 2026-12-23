#!/usr/bin/env python3
"""Compile real kernel overlays to enforce handling of user-memory stores.

GitHub issue #725: a validated write range does not allocate a copy-on-write
page's private copy, so every store into it can still fail. The stores answer
the must_use UserWriteResult; ignoring one, binding it and never matching, or
reading it as a bool must each be a compile error. These controls append to
the maintained kernel/mm/user_memory.tkb, so they exercise the production
signatures rather than a copied fixture.

The retained RX cases edit the driver's certified projection or the live
TCP copyout. They also reject a source prefix justified by a different owner
or one used after its RX loan has been returned.

Run after kernelbuild with the built compiler and the QEMU root source list.
The controls compile the source without linking or booting a kernel.
"""

from __future__ import annotations

import argparse
from pathlib import Path

from kernel_compile_flags import kernel_compile_flags
from overlay_jobs import run_overlay_cases
from pass_line import CaseCount, report_pass


def retained_rx_cases(repo: Path):
    rx_path = Path("kernel/drivers/net/virtio_net_tx_dma.tkb")
    rx = (repo / rx_path).read_text(encoding="ascii")
    driver_path = Path("kernel/drivers/net/virtio_net.tkb")
    driver = (repo / driver_path).read_text(encoding="ascii")

    def edit(source, old, new):
        if source.count(old) != 1:
            raise ValueError(f"retained RX control anchor is not unique: {old!r}")
        return source.replace(old, new)

    call = "net_rx_retained_copy_span(current, reading, range, payload_start + offset, count)"
    loan = ("inline fn net_rx_copy_to_user(\n"
            "        current: borrow ProcessCurrent[process, ProcessState::Running],\n"
            "        reading: borrow NetRxReading[pb, po],")
    unchecked_view = "return bytes[VIRTIO_NET_HDR_LEN..<VIRTIO_NET_HDR_LEN + length]"
    bad_prefix = ("required initialized by 'net_rx_retained_copy_span'", "may be uninitialized here")
    return [
        ("retained RX copy past the owner's extent", driver_path,
         edit(driver, call, call.replace(", count)", ", count + 1)")), bad_prefix),
        ("retained RX copy with another owner's length", driver_path,
         driver + """
private fn retained_rx_wrong_owner(
        current: borrow ProcessCurrent[process, ProcessState::Running],
        a: borrow NetRxReading[ab, ao], b: borrow NetRxReading[bb, bo],
        range: borrow UserWriteRange[process]) -> UserWriteResult !{unsafe} {
    let bytes = net_rx_read_bytes(a);
    return net_rx_retained_copy_span(current, b, range, 0, bytes.len);
}
""", ("required initialized by 'net_rx_retained_copy_span'", "is not shown initialized")),
        ("retained RX use after returning the loan", driver_path,
         edit(edit(driver, loan, loan.replace("borrow NetRxReading", "sink NetRxReading")),
              "    if (payload_start <=",
              "    net_rx_finish_read(reading);\n    if (payload_start <="),
         ("cannot show the requires clause of 'net_rx_retained_copy_span'", "its place or bounds")),
        ("retained RX without an RX completion", rx_path,
         rx + """
private fn retained_rx_forged(len: {0..<1515 as u16}, slot: u8,
        pkt: sink VirtioPkt_Filled[pb, po, 1]) -> NetRxRetained[pb, po] {
    let mut forged: NetRxRetained[pb, po] = { len, slot, pkt };
    return forged;
}
""", ("initialized readonly result needs a clipped projection of the exact sealed DMA RX owner",)),
        ("retained RX extent from an unreviewed observer", driver_path,
         driver + """
private fn retained_rx_unreviewed_observer(length: {0..<2147483648 as i64}, slot: u8,
        posted: sink VirtioPkt_RxPosted[pb, po, 1, request],
        witness: sink VirtioPkt_PktReceived[request]) -> NetRxRetained[pb, po] {
    return net_rx_complete(length, slot, posted, witness);
}
""", ("retained-dma-rx-mint", "retained_rx_unreviewed_observer")),
        ("retained RX projection with shifted origin", rx_path,
         edit(rx, unchecked_view, "return bytes[13..<13 + length]"),
         ("initialized readonly result needs a clipped projection of the exact sealed DMA RX owner",)),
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
        range: borrow UserWriteRange[process]) -> bool !{unsafe} {
    match user_write_join(user_zero_fill(current, range), user_write_u32(current, range, 0, 1)) {
        UserWriteResult::Fault => { return false; }
        UserWriteResult::Written => { return true; }
    }
}
""", None),
        ("ignored store", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process]) !{unsafe} {
    user_zero_fill(current, range);
}
""", ("must-use result of 'user_zero_fill'",)),
        ("store bound and never matched", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process], source: borrow []u8) !{unsafe} {
    let copied = copy_to_user_span(current, range, source, 0, 1);
}
""", ("must-use value 'copied' is never handled",)),
        ("store read as a bool", """
private fn user_write_control(current: borrow ProcessCurrent[process, ProcessState::Running],
        range: borrow UserWriteRange[process], source: []u8) -> bool !{unsafe} {
    let sent: bool = copy_to_user(current, range, source);
    return sent;
}
""", ("cannot unify", "UserWriteResult", "bool")),
        ("store with another running generation", """
private fn user_write_control(current: borrow ProcessCurrent[other, ProcessState::Running],
        range: borrow UserWriteRange[process], source: []u8) -> UserWriteResult !{unsafe} {
    return copy_to_user(current, range, source);
}
""", ("static value mismatch",)),
        ("scalar store with another running generation", """
private fn user_write_control(current: borrow ProcessCurrent[other, ProcessState::Running],
        range: borrow UserWriteRange[process]) -> UserWriteResult !{unsafe} {
    return user_write_u32(current, range, 0, 1);
}
""", ("static value mismatch",)),
    ]
    cases = [(name, edited, source + appended, expect) for name, appended, expect in cases]
    cases.extend(retained_rx_cases(repo))

    def judge(case, result):
        name, _, _, expected = case
        output = result.stdout + result.stderr
        status_ok = result.returncode == 0 if expected is None else result.returncode != 0
        diagnostic_ok = expected is None or all(part in output for part in expected)
        if status_ok and diagnostic_ok:
            return None
        return f"FAIL user-write-result: {name}: status={result.returncode}; expected={expected}\n{output}"

    failures = run_overlay_cases(
        repo, "takibi-user-write-result-", cases,
        lambda case: (case[1], case[2]),
        lambda overlay: [str(compiler), *args.sources, *kernel_compile_flags(), "--internal-allow-unused",
                         "-o", str(overlay / "check.o")],
        judge)
    ran = CaseCount()
    for failure in failures:
        ran.note()
        if failure is not None:
            print(failure)
    if any(failures):
        return 1
    report_pass("user-write-result", f"{ran.ran} kernel controls cover store results, "
                "process identity and retained RX initialization", cases=ran.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
