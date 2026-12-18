#!/usr/bin/env python3
"""Controls for lane_cache_prebuild.py (GitHub issue #1861).

Synthetic `make -p` databases: a cacheable lane whose recipe runs
`$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(IMG)` for a keyed artifact the prebuild
does not build is refused and named (the #1861 shape); the same image reached
through a prerequisite is refused too; adding it to the prebuild passes; an
output outside the keyed directories and a lane off the allowlist pass; a
target-specific variable line is not a rule.

Exit code only (0 = pass, 1 = fail).
"""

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

INV = {"cacheable": ["lane-a"], "qemu_default": {"artifacts": ["kernel/build/user/"]}}
HEAD = """# Variables
IMG := kernel/build/user/fix.img
LOCK := bash lock.sh

# Files
"""


def db(lane_rule, prebuild_prereqs="kernel/build/user/base.img", extra=""):
    return HEAD + f"""allcheck-prebuild: build
\t@$(LOCK) $(MAKE) _pre

_pre: {prebuild_prereqs}

{lane_rule}

kernel/build/user/fix.img: kernel/build/user/base.img
\tcp a b
{extra}"""


LANE = "lane-a: build\n\t@$(LOCK) $(MAKE) $(IMG) && true\n\t@bash run_lane.sh $@ $(MAKE) _lane-a"
FAILURES = []
CHECKED = []


def expect(name, condition):
    CHECKED.append(name)
    if not condition:
        FAILURES.append(name)


found, _ = C.problems(db(LANE), INV)
expect("lane-time image refused", len(found) == 1 and "kernel/build/user/fix.img" in found[0])
found, _ = C.problems(db("lane-a: _build-img\n\n_build-img:\n\t$(MAKE) $(IMG)"), INV)
expect("image through a prerequisite refused", len(found) == 1)
found, lanes = C.problems(db(LANE, "kernel/build/user/base.img kernel/build/user/fix.img"), INV)
expect("prebuilt image passes", found == [] and lanes == 1)
found, _ = C.problems(db("lane-a:\n\t$(MAKE) _build/scratch.o"), INV)
expect("unkeyed output passes", found == [])
found, _ = C.problems(db(LANE), {**INV, "cacheable": []})
expect("lane off the allowlist passes", found == [])
found, _ = C.problems(db(LANE, extra="lane-a: IMG := kernel/build/user/other.img\n"), INV)
expect("target-specific variable is not a rule", len(found) == 1 and "fix.img" in found[0])
found, _ = C.problems(db("lane-b:\n"), INV)
expect("missing lane rule refused", len(found) == 1 and "no Make rule" in found[0])
for name in FAILURES:
    print(f"FAIL lane-cache-prebuild-controls: {name}")
if FAILURES:
    sys.exit(1)
report_pass("lane-cache-prebuild-controls",
            "a lane-time keyed image is refused directly and through a prerequisite; "
            "a prebuilt, unkeyed or off-allowlist one passes", controls=len(CHECKED))
