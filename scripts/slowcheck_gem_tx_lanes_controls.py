#!/usr/bin/env python3
"""Controls for the GEM TX lane selection (GitHub issue #2938).

Runs the gemtxcheck recipe itself with $(MAKE) replaced by a recorder: a
change to a listed path runs both board lanes; another change runs neither
and writes their skip receipts. Also holds the wiring that no land
exercises: allcheck's kernelcheck runs gemtxcheck and the weekly full set
runs both lanes.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from gem_tx_lanes import PATHS, selected
from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
LANES = ["kernelcheck-gem-tx-rpi5", "kernelcheck-gem-tx-irq-rpi5"]


def fail(message):
    print("FAIL gem-tx-lanes control: %s" % message, file=sys.stderr)
    sys.exit(1)


def recipe_run(scratch, name, path):
    """(lanes handed to make, skip receipts) of one gemtxcheck run."""
    work = scratch / name
    work.mkdir()
    log = work / "ran"
    stub = work / "make"
    stub.write_text('#!/bin/sh\nfor a in "$@"; do case "$a" in -*) ;; '
                    '*) echo "$a" >> "%s" ;; esac; done\n' % log)
    stub.chmod(0o755)
    env = {k: v for k, v in os.environ.items()
           if k not in ("MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEFILES")}
    env["TAKIBI_LANE_TIMING_DIR"] = str(work / "timing")
    result = subprocess.run(
        ["make", "-s", "-C", str(ROOT), "gemtxcheck", "MAKE=%s" % stub,
         "GEM_TX_SELECT_ARGS=--paths %s" % path],
        env=env, capture_output=True, text=True)
    if result.returncode != 0:
        fail("%s: gemtxcheck exit %d: %s" % (name, result.returncode,
                                             result.stderr.strip()))
    ran = log.read_text().split() if log.exists() else []
    receipts = [json.loads(line)
                for f in sorted((work / "timing").glob("*.jsonl"))
                for line in f.read_text().splitlines()]
    return ran, sorted((r["lane"], r.get("cpu")) for r in receipts)


def main():
    cases = CaseCount()
    for entry in PATHS:
        path = entry + "x.tkb" if entry.endswith("/") else entry
        cases.note()
        if selected(["docs/a.md", path]) != path:
            fail("%s does not select the lanes" % path)
        cases.note()
        if not (ROOT / entry).exists():
            fail("listed path %s does not exist" % entry)
    for path in ("kernel/network.tkb", "kernel/drivers/usb_xhci.tkb",
                 "kernel/tests/rpi5/gem_tx.tkb",
                 "scripts/run_kernel_gem_tx_rpi5.sh.bak",
                 "scripts/run_kernel_hwtest_rpi5.sh"):
        cases.note()
        if selected([path]) is not None:
            fail("%s selects the lanes" % path)
    with tempfile.TemporaryDirectory(prefix="takibi-gem-tx-lanes-") as tmp:
        cases.note()
        got = recipe_run(Path(tmp), "listed", "kernel/net/tcp.tkb")
        if got != (LANES, []):
            fail("a listed path ran %r" % (got,))
        cases.note()
        got = recipe_run(Path(tmp), "other", "docs/BUILD_CHECKS.md")
        if got != ([], sorted((lane, 0) for lane in LANES)):
            fail("another path ran %r" % (got,))
    makefile = (ROOT / "Makefile").read_text(encoding="ascii")
    cases.note()
    if not re.search(r"^KERNELCHECK_LANES :=.* gemtxcheck$", makefile, re.M):
        fail("KERNELCHECK_LANES does not run gemtxcheck")
    weekly = re.search(r"^FULLCHECK_LANES := (.*)$", makefile, re.M)
    for lane in LANES:
        cases.note()
        if weekly is None or lane not in weekly.group(1).split():
            fail("FULLCHECK_LANES does not run %s" % lane)
    report_pass("gem-tx-lanes-controls",
                "a change to a listed path runs both GEM TX lanes, another "
                "change skips them with receipts, and allcheck and the weekly "
                "set are wired", cases=cases.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
