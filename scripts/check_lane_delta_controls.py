#!/usr/bin/env python3
"""Planted controls for lane_delta.py (GitHub issues #1569, #1576), without git."""

import re
from pathlib import Path

import lane_inputs
from check_lane_budget import MAKEFILE
from control_patch import replace_once
from lane_delta import ROOTS, drift, estimate, inventory_hashes, lanes
from pass_line import CaseCount, report_pass

NEW_LANE = """
kernelcheck-planted-qemu: kernelbuild-check
\t@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-planted-qemu

_kernelcheck-planted-qemu:
\t@bash scripts/run_planted_qemutest.sh
"""


def main() -> int:
    cases = CaseCount()
    text = MAKEFILE.read_text(encoding="ascii")
    base = lanes(text)
    cases.note()
    assert {"kernelcheck-qemu-main", "langcheck", "modelcheck",
            "buildcheck-backing-exists", "kernelcheck-rpi5"} <= set(base), \
        "run_lane, begin/end and concurrent lanes are all found"
    cases.note()
    assert "kernelcheck-qemu" not in base and "kernelcheck-qemu-perf" not in base, \
        "an aggregate is not a lane, and a lane outside allcheck is not counted"
    # #1668: ROOTS is a copy of allcheck's lane list; a lane added to
    # allcheck but not to ROOTS was projected as +0 CPU s.
    cases.note()
    found = re.search(r" (modelcheck) \|\| model_status=.*\n\t+\$\(MAKE\)[^\n]*?\" ([a-z ]+?) \|\| exit", text)
    assert found, "allcheck's lane list is readable"
    listed = {"allcheck-prebuild"} | set((found.group(1) + " " + found.group(2)).split())
    assert set(ROOTS) == listed, \
        f"lane_delta.ROOTS {sorted(ROOTS)} must equal allcheck's lanes {sorted(listed)}"
    green = {lane: 100.0 for lane in base}
    total = 100.0 * len(base)

    # A branch changing nothing projects the green total and lists nothing.
    cases.note()
    same = estimate(base, lanes(text), ["docs/README.md"], green, {}, limit=total)
    assert not same["rows"] and same["projected"] == total and not same["over"], \
        "an unchanged branch projects the green total"

    # A branch adding a known-cost lane projects green + its measured cost.
    grown_text = replace_once(text, "\tkernelcheck-profile-qemu\n",
                              "\tkernelcheck-profile-qemu kernelcheck-planted-qemu\n",
                              "KERNELCHECK_QEMU_LANES")
    grown_text += NEW_LANE
    head = lanes(grown_text)
    cases.note()
    grown = estimate(base, head, ["Makefile"], green, {"kernelcheck-planted-qemu": 250.0},
                     limit=total + 200.0)
    assert [r[:2] for r in grown["rows"]] == [("added", "kernelcheck-planted-qemu")] \
        and grown["projected"] == total + 250.0 and grown["over"], \
        "an added measured lane is projected and over the budget fails"
    cases.note()
    unmeasured = estimate(base, head, ["Makefile"], green, {}, limit=total)
    assert unmeasured["unknown"] == ["kernelcheck-planted-qemu"] \
        and unmeasured["projected"] == total and not unmeasured["over"], \
        "an added lane without a receipt is a named lower bound"
    cases.note()
    unlisted = lanes(text + NEW_LANE)
    assert "kernelcheck-planted-qemu" not in unlisted, \
        "a lane rule allcheck does not reach is not added"

    # Removing a lane subtracts its kept receipt.
    cases.note()
    shrunk = estimate(base, {k: v for k, v in base.items() if k != "kernelcheck-oops-qemu"},
                      ["Makefile"], green, {}, limit=total)
    assert [r[:2] for r in shrunk["rows"]] == [("removed", "kernelcheck-oops-qemu")] \
        and shrunk["projected"] == total - 100.0, "a removed lane is subtracted"

    # A changed recipe, or a changed script a recipe names, marks the lane.
    edited = dict(base)
    edited["kernelcheck-race-window-761-qemu"] += "extra window\n"
    cases.note()
    recipe = estimate(base, edited, ["Makefile"], green,
                      {"kernelcheck-race-window-761-qemu": 40.0}, limit=total)
    assert [r[:2] for r in recipe["rows"]] == [("changed", "kernelcheck-race-window-761-qemu")] \
        and recipe["projected"] == total - 60.0, "a changed lane takes its measured figure"
    cases.note()
    script = estimate(base, base, ["scripts/run_kernel_race_window_qemutest.sh"], green, {},
                      limit=total)
    assert "kernelcheck-race-window-761-qemu" in {r[1] for r in script["rows"]} \
        and script["projected"] == total, "a lane whose named script changed is flagged"
    cases.note()
    broad = estimate(base, base, ["kernel/kernel/process.tkb"], green, {}, limit=total)
    assert broad["broad"] == ["kernel/kernel/process.tkb"] and not broad["rows"], \
        "a source change outside every definition is named, not projected"

    # #1576: an inventoried lane changes when its inventory hash does.
    inv = lane_inputs.load(lane_inputs.INVENTORY)
    # #1555 D41: qemu_default keys a derived list of scripts. A listed
    # helper no recipe names directly stands for an indirectly run script.
    makefile_text = (lane_inputs.REPO / "Makefile").read_text(encoding="utf-8")
    helper = next(p for p in inv["qemu_default"]["scripts"]
                  if Path(p).name not in makefile_text)
    tree = {"Makefile": "m0", "scripts/run_lane.sh": "r0",
            "scripts/run_kernel_dma_qemutest.py": "d0",
            helper: "h0", "scripts/buildcheck_unlisted_helper.py": "u0",
            "kernel/kernel/process.tkb": "k0", "kernel/build/qemu/stale.o": "x0",
            "docs/README.md": "a0"}
    before = inventory_hashes(inv, tree)
    qemu_default = [lane for lane in inv["cacheable"] if lane not in inv["lanes"]]
    cases.note()
    assert set(before) == set(inv["cacheable"]) and "kernelcheck-dma-qemu" in before \
        and len({before[lane] for lane in qemu_default}) == 1, \
        "every cacheable lane is hashed, and a shared inventory hashes alike"

    def run(path: str, blob: str) -> dict:
        after = inventory_hashes(inv, {**tree, path: blob})
        return estimate(base, base, [path], green, {}, limit=total,
                        base_inv=before, head_inv=after)

    cases.note()
    indirect = run(helper, "h1")
    assert {r[1] for r in indirect["rows"]} == set(qemu_default) \
        and all(r[4].endswith("inventory") for r in indirect["rows"]), \
        "a script no recipe names marks every lane whose inventory covers it, only those"
    cases.note()
    kernel = run("kernel/kernel/process.tkb", "k1")
    assert {r[1] for r in kernel["rows"]} == set(inv["cacheable"]) \
        and kernel["broad"] == ["kernel/kernel/process.tkb"], \
        "a kernel source change marks every lane built from it; others stay warned"
    cases.note()
    assert not run("scripts/buildcheck_unlisted_helper.py", "u1")["rows"], \
        "a script no cacheable lane executes marks no inventoried lane (D41)"
    cases.note()
    assert not run("docs/README.md", "a1")["rows"] \
        and not run("kernel/build/qemu/stale.o", "x1")["rows"], \
        "a path outside every inventory, or a tracked build output, marks nothing"
    cases.note()
    recipe_only = dict(base)
    for lane in ("kernelcheck-qemu-main", "kernelcheck-debug-return-abi-qemu"):
        recipe_only[lane] += "extra\n"
    held = estimate(base, recipe_only, ["Makefile"], green, {}, limit=total,
                    base_inv=before, head_inv=before)
    assert {r[1] for r in held["rows"]} == {"kernelcheck-debug-return-abi-qemu"}, \
        "an inventoried lane follows its hash, not the recipe test; others keep it"

    # #1598: the lane that moved between the previous and the last green run
    # is named first, a lane present in only one is shown as absent, and with
    # no previous copy nothing is claimed.
    cases.note()
    assert drift({}, green) == [], "no previous green copy, no drift claimed"
    cases.note()
    grew = dict(green, modelcheck=green["modelcheck"] + 810.0, langcheck=green["langcheck"] - 5.0)
    lines = drift(green, grew, shown=2)
    assert len(lines) == 3 and "(+805)" in lines[0] \
        and "green drift modelcheck: 100 -> 910 CPU s (+810)" in lines[1] \
        and "green drift langcheck:" in lines[2], "the largest mover is named first"
    cases.note()
    gone = dict(green)
    del gone["langcheck"]
    assert "langcheck: 100 -> absent" in drift(green, gone, shown=1)[1], \
        "a lane missing from the last green run is named as absent"
    report_pass("lane-delta controls",
                f"{len(base)} allcheck lanes found; {cases.ran} planted shapes behave",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
