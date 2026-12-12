#!/usr/bin/env python3
"""Planted controls for host_load.py (GitHub issue #1598), without /proc.

Each lane receipt carries the host's load and concurrent runs so that
contention noise can be told apart from growth. The snapshot counts from a
planted process table, and the receipt writer must still call it.
"""
import pathlib
import tempfile

from host_load import other_checkouts, snapshot
from pass_line import CaseCount, report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent


def main() -> int:
    cases = CaseCount()
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp)
        mine, other, third = base / "mine", base / "w1", base / "w2"
        for top in (mine, other, third):
            (top / "sub").mkdir(parents=True)
            (top / ".git").write_text("gitdir: elsewhere\n")
        table = [("make", str(mine / "sub")), ("make", str(other)),
                 ("make", str(other / "sub")), ("make", str(third)),
                 ("make", "/"), ("make", None), ("bash", str(third)),
                 ("qemu-system-aar", str(other)), ("qemu-system-aar", None),
                 ("java", str(mine)), ("javac", None)]
        got = snapshot(mine, table=table, loadavg="12.5 8.25 3.0 4/900 77\n")
        cases.note()
        assert got["loadavg"] == [12.5, 8.25, 3.0], "the three load figures are read"
        cases.note()
        assert got["qemu"] == 2 and got["java"] == 1, "guests and JVMs are counted by name"
        cases.note()
        assert got["other_checkouts"] == 2, \
            "two other checkouts run make; this one and non-checkouts do not count"
        cases.note()
        assert "loadavg" not in snapshot(mine, table=[], loadavg="garbled"), \
            "an unreadable load is left out, not invented"
        # GitHub issue #1683: the list land.sh waits on and a failed lane's
        # MANIFEST prints names the same checkouts the count counts.
        cases.note()
        assert other_checkouts(mine, table) == sorted([str(other), str(third)]), \
            "the other checkouts running make are named, sorted, once each"
    # A failed QEMU lane's MANIFEST names them (#1683).
    cases.note()
    archiver = (ROOT / "scripts/archive_kernel_failure.sh").read_text()
    assert "host_load.py\" --others" in archiver and "concurrent make:" in archiver, \
        "archive_kernel_failure.sh records the concurrent make checkouts"
    # The receipt writer must call the snapshot, or the receipts lose it.
    cases.note()
    writer = (ROOT / "scripts/lane_timing.sh").read_text()
    assert writer.count("host_load.py") >= 2 and '"host\\":$host' in writer, \
        "lane_timing.sh records the snapshot in each receipt and at the run origin"
    report_pass("host-load controls", f"{cases.ran} planted shapes behave",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
