#!/usr/bin/env python3
"""GitHub issue #1861: the live Makefile's cacheable lanes build no keyed
artifact that allcheck-prebuild does not (scripts/lane_cache_prebuild.py).
It reads `make -pnq`'s database, so it runs in slowcheck, not the fast gate.

Exit code only (0 = pass, 1 = fail).
"""

import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lane_cache_prebuild as C  # noqa: E402
from pass_line import report_pass  # noqa: E402

os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)


def main():
    repo = Path(__file__).resolve().parent.parent
    inv = json.loads((repo / "scripts" / "lane_inputs.json").read_text(encoding="utf-8"))
    found, lanes = C.problems(C.database(repo), inv)
    for line in found:
        print(f"FAIL lane-cache-prebuild: {line}")
    if found:
        return 1
    report_pass("lane-cache-prebuild",
                f"every keyed build output of {lanes} cacheable lanes is built by "
                f"{C.PREBUILD}, before the lane-cache key is taken", lanes=lanes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
