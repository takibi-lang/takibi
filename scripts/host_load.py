#!/usr/bin/env python3
"""Host load beside a lane receipt (GitHub issue #1598).

A lane's CPU seconds are inflated by contention (JVM GC threads spin, QEMU
guests are descheduled), and a receipt alone cannot tell that noise from
growth: the green land of f8646c028, run beside three workers, spent 1183
CPU s more than the quiet d9e897ff2 with no lane doing more work. Each
receipt therefore carries a snapshot of the host it ran on:

  loadavg          /proc/loadavg's 1, 5 and 15 minute figures
  cpus             online CPUs (os.cpu_count)
  qemu             running qemu-system-* processes, this run's included
  java             running java processes (TLC, Apalache), this run's included
  other_checkouts  distinct checkouts other than this one with a `make`
                   running in them: the concurrent worker runs

    host_load.py [ROOT]     print the snapshot as one JSON object
    host_load.py --others [ROOT]
                            print each other checkout with a `make`
                            running, one per line (GitHub issue #1683:
                            land.sh waits for them, and a failed QEMU
                            lane's MANIFEST names them)

ROOT is this checkout's top directory (default: this script's parent's
parent). The snapshot is evidence only; no gate reads it. It never fails:
a field it cannot read is left out, and an empty object is printed at worst.
"""
from __future__ import annotations

import json
import os
import pathlib
import sys


def process_table(proc: pathlib.Path = pathlib.Path("/proc")):
    """(comm, cwd or None) for each readable process."""
    for entry in proc.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            comm = (entry / "comm").read_text().strip()
        except OSError:
            continue
        try:
            cwd = os.readlink(entry / "cwd")
        except OSError:
            cwd = None
        yield comm, cwd


def checkout_of(path: str) -> str | None:
    """The nearest directory at or above path holding a .git entry."""
    here = pathlib.Path(path)
    for candidate in (here, *here.parents):
        if (candidate / ".git").exists():
            return str(candidate)
    return None


def snapshot(root: pathlib.Path, table=None, loadavg: str | None = None) -> dict:
    result: dict = {}
    try:
        text = loadavg if loadavg is not None else pathlib.Path("/proc/loadavg").read_text()
        result["loadavg"] = [float(x) for x in text.split()[:3]]
    except (OSError, ValueError):
        pass
    result["cpus"] = os.cpu_count() or 0
    try:
        rows = list(table if table is not None else process_table())
    except OSError:
        return result
    result["qemu"] = sum(1 for comm, _ in rows if comm.startswith("qemu-system"))
    result["java"] = sum(1 for comm, _ in rows if comm == "java")
    result["other_checkouts"] = len(other_checkouts(root, rows))
    return result


def other_checkouts(root: pathlib.Path, table=None) -> list[str]:
    """Sorted checkouts other than root with a `make` running in them."""
    rows = table if table is not None else process_table()
    mine = str(root.resolve())
    others = set()
    for comm, cwd in rows:
        if comm == "make" and cwd:
            top = checkout_of(cwd)
            if top is not None and top != mine:
                others.add(top)
    return sorted(others)


def main(argv: list[str]) -> int:
    others = argv[:1] == ["--others"]
    if others:
        argv = argv[1:]
    root = pathlib.Path(argv[0]) if argv else pathlib.Path(__file__).resolve().parent.parent
    if others:
        try:
            for top in other_checkouts(root):
                print(top)
        except OSError:
            pass
        return 0
    try:
        print(json.dumps(snapshot(root), separators=(",", ":")))
    except Exception:  # evidence only: a receipt must never be lost to it
        print("{}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
