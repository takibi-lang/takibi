#!/usr/bin/env python3
"""Hold docs/perf/ to its format, and land's notice to its rule (#1158).

Every line of docs/perf/*.jsonl must be a record docs/perf/README.md
describes (scripts/perf_records.py `record_problems`). Controls, in-process
over planted records: a record scripts/perf_weekly.py builds from planted
samples is valid; planted defects are each refused; the 'measurement due'
notice appears with no record and at seven days, and not at six; and
scripts/land.sh calls it only after its push line, never failing the land;
and the boot environment lines keep peripheral messages, not test lines
that merely mention a link or storage.
"""

import datetime
import os
import pathlib
import sys
import types

from pass_line import report_pass
import perf_records as pr
import perf_weekly as pw
import run_kernel_load as rkl

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
# It reads land.sh, so it is a land-machinery control (#1389): clear the
# land's variables for the whole run.
os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)
NOW = datetime.datetime(2026, 12, 9, 12, 0, 0, tzinfo=datetime.timezone.utc)


FILES = {name: "e" * 64 for name in rkl.BENCHMARK_FILES}


def planted_record(refs=()):
    args = types.SimpleNamespace(platform="rpi5", seconds=10, jobs=64, loops=200,
                                 repetitions=2, linux_reference_id="")
    sample = {"failure": None, "kernel_identity": "x sha256:" + "a" * 64,
              "kernel_elf": None, "fixture_sha256": "b" * 64, "unimpl": [],
              "fixture_files": dict(FILES), "linux": {"none": "no transcript"},
              "record": {"fork": {"status": 0, "host_seconds": 10.5, "bogo_ops": 17,
                                  "ops_per_real_second": 1.7, "ops_per_cpu_second": 0.0}}}
    other = {**sample, "record": {"fork": {**sample["record"]["fork"], "host_seconds": 11.5}}}
    return pw.build_record(args, "c" * 40, True, [sample, other], NOW, refs)


def swapped_elf_status():
    """#1799: a record whose booted ELF is not the requested one fails."""
    args = types.SimpleNamespace(platform="rpi5", seconds=10, jobs=64, loops=200,
                                 repetitions=1, linux_reference_id="")
    sample = {"failure": None, "kernel_identity": "x sha256:" + "a" * 64,
              "kernel_elf": str(REPO_ROOT / "kernel/build/rpi5/kernel-shell.elf"),
              "fixture_sha256": "b" * 64, "unimpl": [], "linux": {"none": "-"},
              "record": {"fork": {"status": 0, "host_seconds": 1.0}}}
    saved = os.environ.get("KERNEL_RPI5_SHELL_ELF")
    statuses = []
    try:
        for requested in ("kernel/build/rpi5/kernel-production-shell.elf",
                          "kernel/build/rpi5/kernel-shell.elf"):
            os.environ["KERNEL_RPI5_SHELL_ELF"] = str(REPO_ROOT / requested)
            statuses.append(pw.build_record(args, "c" * 40, True, [sample], NOW)["status"])
    finally:
        if saved is None:
            os.environ.pop("KERNEL_RPI5_SHELL_ELF", None)
        else:
            os.environ["KERNEL_RPI5_SHELL_ELF"] = saved
    return statuses


def problems():
    out = []
    if swapped_elf_status() != ["failed", "ok"]:
        out.append(f"a booted ELF other than the requested one is not a failure: "
                   f"{swapped_elf_status()}")
    rows, found = pr.read_records(REPO_ROOT / pr.PERF_DIR)
    out += found
    row = planted_record()
    if pr.record_problems(row):
        out.append(f"a built record is refused: {pr.record_problems(row)}")
    if row["programs"]["fork"]["host_seconds"] != {"median": 11.0, "min": 10.5, "max": 11.5}:
        out.append(f"spread read wrongly: {row['programs']['fork']}")
    if row["linux"]["status"] != "pending manual step":
        out.append("an RPi5 record with no stored Linux reference is not pending manual step")
    if not any(entry["program"] == "hackbench" for entry in row["waiting"]):
        out.append("a program that did not run is not listed as waiting")
    defects = {
        "short commit": {**row, "commit": "c" * 12},
        "bad date": {**row, "date": "2026-12-09"},
        "failed without failure": {**row, "status": "failed"},
        "inverted spread": {**row, "programs": {"fork": {
            "runs": 1, "host_seconds": {"median": 1, "min": 2, "max": 3}}}},
        "unknown linux status": {**row, "linux": {"status": "maybe"}},
        "missing kernel": {k: v for k, v in row.items() if k != "kernel"},
    }
    for name, bad in defects.items():
        if not pr.record_problems(bad):
            out.append(f"planted defect accepted: {name}")
    if pr.due_notice([], NOW) is None:
        out.append("no record does not make a measurement due")
    elif "make fullcheck" not in pr.due_notice([], NOW):
        out.append("the due notice does not name the weekly full set, make fullcheck (#1637)")
    for days, due in ((6, False), (7, True), (30, True)):
        dated = {**row, "date": (NOW - datetime.timedelta(days=days)).strftime(
            "%Y-%m-%dT%H:%M:%SZ")}
        if (pr.due_notice([dated], NOW) is not None) != due:
            out.append(f"a record {days} days old gives due={not due}")
    land = (REPO_ROOT / "scripts/land.sh").read_text(encoding="ascii")
    call = "python3 scripts/perf_records.py due || true"
    pushed = land.find('echo "land: pushed $tested"')
    if call not in land or pushed < 0 or land.find(call) < pushed:
        out.append("scripts/land.sh does not print the perf notice after its push, "
                   "failure-tolerant")
    light = (REPO_ROOT / "scripts/land_light_paths").read_text(encoding="ascii")
    if pr.PERF_DIR + "/" not in light.splitlines():
        out.append("docs/perf/ is not in scripts/land_light_paths")
    refs, found = pr.read_references(REPO_ROOT / pr.PERF_DIR)
    out += found
    stored = {ref["id"] for ref in refs}
    for weekly in rows:
        named = weekly["linux"].get("reference_id")
        if named is not None and named not in stored:
            out.append(f"{weekly['date']}: names Linux reference {named}, not stored")
    # Linux is stored once and referenced by id (maintainer, 2026-12-09).
    ref = planted_reference()
    if pr.reference_problems(ref):
        out.append(f"a built Linux reference is refused: {pr.reference_problems(ref)}")
    if pr.reference_problems({**ref, "id": ""}) == []:
        out.append("a Linux reference without an id is accepted")
    referenced = planted_record([ref])
    linux = referenced["linux"]
    if (linux.get("status"), linux.get("reference_id")) != ("referenced", "linux-a"):
        out.append(f"a stored reference is not named by id: {linux}")
    if linux.get("environment_matches") is not True or linux.get("fixture_matches") is not True:
        out.append(f"a matching environment and fixture are not recognised: {linux}")
    # #1955: the image digest changes with every build; the benchmark
    # files decide the match, and a reference without them never matches.
    drifted = planted_record([{**ref, "fixture_sha256": "d" * 64}])["linux"]
    if drifted.get("fixture_matches") is not True:
        out.append(f"an image digest that drifted with equal benchmark files is a mismatch: {drifted}")
    changed = planted_record([{**ref, "fixture_files": {**FILES, "bin/stress-ng": "f" * 64}}])
    if changed["linux"].get("fixture_matches") is not False:
        out.append("a changed benchmark file still matches the reference")
    if planted_record([{k: v for k, v in ref.items() if k != "fixture_files"}])[
            "linux"].get("fixture_matches") is not False:
        out.append("a reference without fixture_files matches")
    if not pr.link_problems([{**referenced, "linux": {**linux, "fixture_matches": False}}], [ref]):
        out.append("a stored linux section that disagrees with its reference is accepted")
    out += pr.link_problems(rows, refs)
    if pr.reference_problems({**ref, "fixture_files": {"bin/sh": "x"}}) == []:
        out.append("a reference with a malformed fixture_files is accepted")
    script = (REPO_ROOT / "scripts/build_rpi5_linux_ram_init.sh").read_text(encoding="ascii")
    listed = script.split("for path in ", 1)[1].split("; do", 1)[0].replace("\\", " ").split()
    if tuple(listed) != rkl.BENCHMARK_FILES:
        out.append(f"run_kernel_load.BENCHMARK_FILES differs from the RAM init list: {listed}")
    table = pr.compare_section(referenced, ref)
    if "| bogo-ops | 17 | 4987 |" not in table or "benchmark files match: True" not in table:
        out.append("the compare table does not set the record beside its reference")
    other_args = planted_record([{**ref, "arguments": {"seconds": 5, "jobs": 64, "loops": 200}}])
    if other_args["linux"]["status"] != "pending manual step":
        out.append("a reference for other arguments was named")
    if pr.record_problems({**referenced, "linux": {"status": "referenced"}}) == []:
        out.append("a referenced linux without an id is accepted")
    if pr.record_problems({**row, "board": {}}) == []:
        out.append("a record without the board environment fields is accepted")
    out.extend(environment_line_problems())
    out.extend(image_problems(row))
    # The controls above: built record, spread, linux state, waiting,
    # each planted defect, the no-record notice, three ages, land, light
    # list, the eight stored-reference controls, the eight #1955 fixture
    # and compare controls, and the two
    # environment-line controls.
    return out, len(rows), 4 + len(defects) + 1 + 3 + 2 + 8 + 8 + 2 + IMAGE_CONTROLS


ENVIRONMENT_KEPT = ["rootfs: ext2 on usb", "usb msc: ready sector=512",
                    "rp1 usb0: source=dtb base_bytes=0x1f00200000",
                    "rp1 gem: link ready mac=02:00:20:00:00:02"]
ENVIRONMENT_DROPPED = ["ext2 create: create+lookup+unlink ok",
                       "resources: page free list linked both ways, matching occupancy",
                       "shared object pool: 24 concurrent objects, each its own storage ok",
                       "tcp retx: chain link was not empty", "load: usb fork"]


def environment_line_problems():
    """Peripheral boot lines are kept; test lines naming link/storage are not."""
    import tempfile
    out = []
    with tempfile.NamedTemporaryFile("wb", suffix=".log") as handle:
        handle.write("\r\n".join(ENVIRONMENT_DROPPED + ENVIRONMENT_KEPT).encode() + b"\n")
        handle.flush()
        kept = rkl.environment_lines(handle.name)
    if kept != ENVIRONMENT_KEPT:
        out.append(f"boot environment lines are not exactly the peripheral lines: {kept}")
    if set(kept) & set(ENVIRONMENT_DROPPED):
        out.append(f"an unrelated boot line was captured: {kept}")
    return out


IMAGE_CONTROLS = 6


def image_problems(row):
    """#1799: each record names its image, production or test, in one series."""
    import perf_plot
    out = []
    kinds = {"kernel/build/rpi5/kernel-production-shell.elf": "production",
             "kernel/build/qemu/kernel-production.elf": "production",
             "kernel/build/rpi5/kernel-shell.elf": "test"}
    for elf, image in kinds.items():
        built = {**row, "kernel": {**row["kernel"], "elf": elf, "image": pr.image_of_elf(elf)}}
        if built["kernel"]["image"] != image or pr.record_problems(built):
            out.append(f"a {image} record from {elf} is wrong or refused: {built['kernel']}")
    old = {**row, "kernel": {k: v for k, v in row["kernel"].items() if k != "image"}}
    old["kernel"]["elf"] = "kernel/build/rpi5/kernel-shell.elf"
    if pr.record_problems(old) or pr.record_image(old) != "test":
        out.append("a record from before the image field is not read as test")
    for bad in ({"image": "debug"},
                {"image": "test", "elf": "kernel/build/rpi5/kernel-production-shell.elf"}):
        if not pr.record_problems({**row, "kernel": {**row["kernel"], **bad}}):
            out.append(f"a wrong kernel.image is accepted: {bad}")
    new = {**old, "kernel": {**old["kernel"], "image": "production",
                             "elf": "kernel/build/rpi5/kernel-production-shell.elf"}}
    breaks = perf_plot.image_breaks([old, old, new])
    if breaks != [(2, "image: production")] or len(perf_plot.segments(
            [(0, 1), (1, 2), (2, 3)], breaks)) != 2:
        out.append(f"the plot does not break the series where the image changes: {breaks}")
    return out


def planted_reference():
    args = types.SimpleNamespace(platform="rpi5", seconds=10, jobs=64, loops=200,
                                 reference_id="linux-a", linux_kernel="",
                                 board="Raspberry Pi 5", firmware="fw 0162538",
                                 usb_storage="unrecorded",
                                 network=pw.RPI5_NETWORK_DEFAULT)
    imported = {"__kernel__": "6.18.60-v8-16k+", "__fixture_sha256__": "b" * 64,
                "fork": {"status": 0, "bogo_ops": 4987, "ops_per_real_second": 498.6,
                         "ops_per_cpu_second": 126.1, "host_seconds": 10.2}}
    return pw.build_reference(args, imported, NOW, dict(FILES))


def main():
    found, count, controls = problems()
    if found:
        for problem in found:
            print(f"FAIL perf-records: {problem}", file=sys.stderr)
        return 1
    # docs/perf/ is empty until the first weekly measurement, so the
    # record count may be zero; the controls are what must have run.
    report_pass("perf-records", f"{count} docs/perf record(s) valid; format, due "
                "notice and land placement controls hold", controls=controls)
    return 0


if __name__ == "__main__":
    sys.exit(main())
