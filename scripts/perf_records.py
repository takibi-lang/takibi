#!/usr/bin/env python3
"""The weekly performance series in docs/perf/ (GitHub issue #1158).

One JSON object per line in docs/perf/<platform>.jsonl, appended by
scripts/perf_weekly.py (`make perf-weekly`); the format is described in
docs/perf/README.md and held by `validate` below, which
scripts/check_perf_records.py runs in the fast gate.

`due` is what scripts/land.sh calls after a successful push (maintainer,
2026-12-09): when the newest record in docs/perf/ is DUE_DAYS or more days
old, or there is none, it prints one 'measurement due' notice. It never
measures, never fails, and always exits 0: a measurement is a separate job
the coordinator runs when no land is queued, and it never blocks a land.
"""

import datetime
import json
import pathlib
import struct
import sys

SCHEMA = 1
DUE_DAYS = 7
PERF_DIR = "docs/perf"
PLATFORMS = ("qemu", "rpi5")
# The stage-1 programs, as scripts/run_kernel_load.py names its phases.
PROGRAMS = ("xargs", "fork", "exec", "pipe", "hackbench")
# Per-phase numbers run_kernel_load.py reads; each becomes {median,min,max}.
METRICS = ("host_seconds", "bogo_ops", "ops_per_real_second",
           "ops_per_cpu_second", "reported_seconds")
SPACE_KEYS = ("text", "rodata", "data", "bss", "file_bytes")
# Which root the measured ELF was (#1799): the production roots from that
# issue on, the test kernels before. Records before the field derive it
# from kernel.elf.
IMAGES = ("production", "test")  # or null when no ELF was launched
# Linux on the RPi5 is measured once per environment and stored in
# REFERENCE_FILE; weekly records name it by id (maintainer, 2026-12-09).
# referenced: names a stored reference; recorded: QEMU's automatic per-run
# column; pending manual step: no stored reference for this environment yet.
LINUX_STATES = ("referenced", "recorded", "pending manual step", "unavailable")
REFERENCE_FILE = "linux-reference.jsonl"
# Board-environment fields every weekly record carries, so drift can be
# suspected from the data; a stored reference is keyed by them too.
BOARD_FIELDS = ("usb_storage", "network")
REFERENCE_REQUIRED = {
    "schema": int, "kind": str, "id": str, "date": str, "platform": str,
    "linux_kernel": str, "board": str, "firmware": str, "usb_storage": str,
    "network": str, "fixture_sha256": (str, type(None)), "arguments": dict,
    "programs": dict, "source": str,
}
# Optional in a reference (references before #1955 lack it): {path: SHA-256}
# of the fixture's benchmark files, run_kernel_load.BENCHMARK_FILES.
REQUIRED = {
    "schema": int, "date": str, "commit": str, "platform": str,
    "status": str, "failure": (str, type(None)), "arguments": dict,
    "kernel": dict, "board": dict, "programs": dict, "waiting": list,
    "linux": dict, "repetitions": list,
}


def parse_date(text):
    """A record's UTC date, `YYYY-MM-DDTHH:MM:SSZ`."""
    return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(
        tzinfo=datetime.timezone.utc)


def elf_space(path):
    """Section bytes of a little-endian ELF64 by kind, or None.

    text: allocated executable; rodata: allocated, neither writable nor
    executable, with file bytes; data: allocated writable with file bytes;
    bss: allocated with no file bytes. The same reading as
    scripts/land_figures.py's text and bss, split further.
    """
    try:
        data = pathlib.Path(path).read_bytes()
        if data[:6] != b"\x7fELF\x02\x01":
            return None
        shoff = struct.unpack_from("<Q", data, 0x28)[0]
        entsize, count = struct.unpack_from("<HH", data, 0x3a)
        space = dict.fromkeys(SPACE_KEYS, 0)
        space["file_bytes"] = len(data)
        for index in range(count):
            at = shoff + index * entsize
            kind = struct.unpack_from("<I", data, at + 4)[0]
            flags = struct.unpack_from("<Q", data, at + 8)[0]
            size = struct.unpack_from("<Q", data, at + 32)[0]
            if not flags & 2:
                continue
            if kind == 8:
                space["bss"] += size
            elif flags & 4:
                space["text"] += size
            elif flags & 1:
                space["data"] += size
            else:
                space["rodata"] += size
        return space
    except (OSError, struct.error):
        return None


def image_of_elf(path):
    """production or test from the measured ELF's name, or None."""
    if not path:
        return None
    return "production" if pathlib.PurePath(path).name.startswith(
        "kernel-production") else "test"


def record_image(row):
    """A record's measured image: its kernel.image, else from kernel.elf."""
    kernel = row.get("kernel") or {}
    return kernel.get("image") or image_of_elf(kernel.get("elf"))


def _spread_problem(where, value):
    if not isinstance(value, dict) or set(value) != {"median", "min", "max"}:
        return f"{where}: expected {{median,min,max}}"
    if not all(isinstance(value[k], (int, float)) for k in value):
        return f"{where}: non-numeric spread"
    if not value["min"] <= value["median"] <= value["max"]:
        return f"{where}: min <= median <= max does not hold"
    return None


def record_problems(row, where="record"):
    """Every way row departs from docs/perf/README.md's format."""
    if not isinstance(row, dict):
        return [f"{where}: not a JSON object"]
    out = []
    for key, kind in REQUIRED.items():
        if key not in row:
            out.append(f"{where}: missing {key}")
        elif not isinstance(row[key], kind) or (kind is int and isinstance(row[key], bool)):
            out.append(f"{where}: {key} has the wrong type")
    if out:
        return out
    if row["schema"] != SCHEMA:
        out.append(f"{where}: schema {row['schema']} is not {SCHEMA}")
    try:
        parse_date(row["date"])
    except ValueError:
        out.append(f"{where}: date {row['date']!r} is not YYYY-MM-DDTHH:MM:SSZ")
    if len(row["commit"]) != 40 or any(c not in "0123456789abcdef" for c in row["commit"]):
        out.append(f"{where}: commit is not a full lowercase hash")
    if row["platform"] not in PLATFORMS:
        out.append(f"{where}: unknown platform {row['platform']!r}")
    if row["status"] not in ("ok", "failed"):
        out.append(f"{where}: status must be ok or failed")
    elif (row["status"] == "failed") != (row["failure"] is not None):
        out.append(f"{where}: a failed status needs a failure, an ok one none")
    out += programs_problems(row["programs"], where)
    problem = files_problem(row["board"].get("fixture_files"), f"{where}: board")
    if problem:
        out.append(problem)
    for field in BOARD_FIELDS:
        if not isinstance(row["board"].get(field), str):
            out.append(f"{where}: board.{field} must be a string")
    if (row["linux"].get("status") == "referenced"
            and not isinstance(row["linux"].get("reference_id"), str)):
        out.append(f"{where}: a referenced linux needs reference_id")
    for entry in row["waiting"]:
        if not (isinstance(entry, dict) and isinstance(entry.get("program"), str)
                and isinstance(entry.get("waits_for"), str)):
            out.append(f"{where}: waiting entries need program and waits_for")
    kernel = row["kernel"]
    sha = kernel.get("sha256")
    if not (sha is None or (isinstance(sha, str) and len(sha) == 64)):
        out.append(f"{where}: kernel.sha256 must be a SHA-256 or null")
    if "image" in kernel and kernel["image"] not in IMAGES + (None,):
        out.append(f"{where}: kernel.image must be one of {IMAGES}")
    elif ("image" in kernel and kernel.get("elf")
          and kernel["image"] != image_of_elf(kernel["elf"])):
        out.append(f"{where}: kernel.image {kernel['image']} disagrees with kernel.elf")
    space = kernel.get("space")
    if space is not None and (not isinstance(space, dict) or set(space) != set(SPACE_KEYS)
                              or not all(isinstance(v, int) for v in space.values())):
        out.append(f"{where}: kernel.space must hold integer {','.join(SPACE_KEYS)}")
    if row["linux"].get("status") not in LINUX_STATES:
        out.append(f"{where}: linux.status must be one of {LINUX_STATES}")
    for index, rep in enumerate(row["repetitions"]):
        if not (isinstance(rep, dict) and "failure" in rep):
            out.append(f"{where}: repetitions[{index}] needs a failure field")
    if (row["arguments"].get("repetitions") != len(row["repetitions"])):
        out.append(f"{where}: arguments.repetitions differs from the repetitions kept")
    return out


def programs_problems(programs, where):
    """Per-program {runs, statuses, metric spreads}, weekly or reference."""
    out = []
    for name, program in programs.items():
        at = f"{where}: programs.{name}"
        if name not in PROGRAMS:
            out.append(f"{at}: unknown program")
            continue
        if not isinstance(program, dict) or not isinstance(program.get("runs"), int):
            out.append(f"{at}: needs an integer runs")
            continue
        for metric, value in program.items():
            if metric in ("runs", "statuses"):
                continue
            if metric not in METRICS:
                out.append(f"{at}: unknown metric {metric}")
                continue
            problem = _spread_problem(f"{at}.{metric}", value)
            if problem:
                out.append(problem)
    return out


def reference_problems(row, where="reference"):
    """Every way a stored Linux reference departs from the README."""
    if not isinstance(row, dict):
        return [f"{where}: not a JSON object"]
    out = [f"{where}: missing or mistyped {key}"
           for key, kind in REFERENCE_REQUIRED.items()
           if not isinstance(row.get(key), kind) or isinstance(row.get(key), bool)]
    if out:
        return out
    if row["schema"] != SCHEMA or row["kind"] != "linux-reference":
        out.append(f"{where}: needs schema {SCHEMA} and kind linux-reference")
    try:
        parse_date(row["date"])
    except ValueError:
        out.append(f"{where}: date is not YYYY-MM-DDTHH:MM:SSZ")
    if row["platform"] not in PLATFORMS:
        out.append(f"{where}: unknown platform {row['platform']!r}")
    if not row["id"] or not all(c.isalnum() or c in "-_." for c in row["id"]):
        out.append(f"{where}: id must be a nonempty [A-Za-z0-9._-] string")
    problem = files_problem(row.get("fixture_files"), where)
    if problem:
        out.append(problem)
    return out + programs_problems(row["programs"], where)


def files_problem(files, where):
    """None, or why a fixture_files value is not {path: SHA-256}."""
    if files is None:
        return None
    if (not isinstance(files, dict) or not files
            or not all(isinstance(k, str) and isinstance(v, str) and len(v) == 64
                       for k, v in files.items())):
        return f"{where}: fixture_files must map paths to SHA-256 digests"
    return None


def reference_link(ref, board):
    """A weekly record's linux section naming a stored reference (#1955).

    The whole ext2 changes with every build, so the fixture matches when the
    benchmark files do, not the image digest."""
    files = ref.get("fixture_files")
    return {"status": "referenced", "reference_id": ref["id"],
            "environment_matches": all(ref[key] == board.get(key) for key in BOARD_FIELDS),
            "fixture_matches": bool(files) and board.get("fixture_files") == files}


def link_problems(rows, refs):
    """Records whose referenced linux section disagrees with its reference."""
    by_id = {ref["id"]: ref for ref in refs}
    out = []
    for row in rows:
        where = f"{row.get('platform')} record {row.get('date')}"
        linux = row.get("linux", {})
        if linux.get("status") != "referenced":
            continue
        ref = by_id.get(linux.get("reference_id"))
        if ref is None:
            out.append(f"{where}: names unknown reference {linux.get('reference_id')!r}")
        elif linux != reference_link(ref, row["board"]):
            out.append(f"{where}: linux section disagrees with reference {ref['id']}")
    return out


def read_references(directory):
    """(stored Linux references, problems) from REFERENCE_FILE."""
    path = pathlib.Path(directory) / REFERENCE_FILE
    refs, problems = [], []
    if not path.exists():
        return refs, problems
    for number, line in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
        where = f"{REFERENCE_FILE}:{number}"
        try:
            row = json.loads(line)
        except ValueError as error:
            problems.append(f"{where}: not JSON ({error})")
            continue
        found = reference_problems(row, where)
        if not found and any(ref["id"] == row["id"] for ref in refs):
            found.append(f"{where}: duplicate id {row['id']}")
        problems += found
        if not found:
            refs.append(row)
    return refs, problems


def read_records(directory):
    """(weekly rows, problems) over directory/<platform>.jsonl."""
    rows, problems = [], []
    for path in sorted(pathlib.Path(directory).glob("*.jsonl")):
        if path.name == REFERENCE_FILE:
            continue
        expected = path.stem
        for number, line in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
            where = f"{path.name}:{number}"
            try:
                row = json.loads(line)
            except ValueError as error:
                problems.append(f"{where}: not JSON ({error})")
                continue
            found = record_problems(row, where)
            if not found and row["platform"] != expected:
                found.append(f"{where}: platform {row['platform']} in {path.name}")
            problems += found
            if not found:
                rows.append(row)
    return rows, problems


# GitHub issue #1556: the weekly RISC-V full set rides on the same notice.
# GitHub issue #1637: the weekly full set is one entry, `make fullcheck`,
# which runs perf-weekly, the RISC-V full tier (#1556) and the production
# boot together.
WEEKLY = ("run `make fullcheck FPGA_I9_FLASH_KERNEL=1` (the weekly full set: "
          "perf-weekly, the RISC-V full tier, the production boot) as a "
          "separate job when no land is queued (#1158, #1637)")


def due_notice(rows, now):
    """The notice land prints, or None when the newest record is fresh."""
    dates = [parse_date(row["date"]) for row in rows]
    if not dates:
        return (f"land: perf measurement due: {PERF_DIR}/ has no record yet; "
                + WEEKLY)
    newest = max(dates)
    age = (now - newest).days
    if age < DUE_DAYS:
        return None
    return (f"land: perf measurement due: the newest {PERF_DIR}/ record is "
            f"{age} days old ({newest.strftime('%Y-%m-%d')}); " + WEEKLY)


COMPARE_ROWS = (("wall s (host clock)", "host_seconds", "{:.2f}"),
                ("bogo-ops", "bogo_ops", "{:.0f}"),
                ("ops/s real", "ops_per_real_second", "{:.2f}"),
                ("ops/s usr+sys", "ops_per_cpu_second", "{:.2f}"),
                ("reported s", "reported_seconds", "{:.3f}"))


def compare_section(row, ref):
    """docs/LOAD_SERIES.md section: a weekly record's medians beside the
    stored Linux reference it names (#1158, #1955). Linux is a reference,
    never a verdict."""
    from run_kernel_load import SERIES_PROGRAMS
    linux = row["linux"]
    lines = [f"## {row['date'][:10]} {row['platform']} weekly record beside stored Linux", "",
             f"Takibi commit {row['commit']}; record {PERF_DIR}/{row['platform']}.jsonl "
             f"of {row['date']}, status {row['status']}, median of "
             f"{row['arguments']['repetitions']} repetitions (min-max in brackets).",
             f"Takibi ELF: {row['kernel'].get('elf')} sha256:{row['kernel'].get('sha256')}.",
             f"Linux: stored reference {ref['id']} ({ref['date']}), {ref['linux_kernel']}, "
             f"{ref['firmware']}; one sample.",
             f"Environment matches: {linux.get('environment_matches')} "
             f"(usb_storage {ref['usb_storage']}, network {ref['network']}); benchmark "
             f"files match: {linux.get('fixture_matches')}.",
             "Arguments: " + " ".join(f"{k}={ref['arguments'][k]}"
                                      for k in ("seconds", "jobs", "loops")) + ".",
             "Waiting: " + ("; ".join(f"{w['program']} ({w['waits_for']})" for w in row["waiting"])
                            or "none") + ".", ""]
    for name in PROGRAMS:
        mine, theirs = row["programs"].get(name, {}), ref["programs"].get(name, {})
        lines += [f"### {SERIES_PROGRAMS[name]}", "", "| | Takibi | Linux |",
                  "| --- | ---: | ---: |",
                  f"| clean runs | {mine.get('runs', 0)} | {theirs.get('runs', 0)} |"]
        for label, metric, form in COMPARE_ROWS:
            cells = []
            for side, spread in ((mine, True), (theirs, False)):
                value = side.get(metric)
                if not value:
                    cells.append("-")
                elif spread and value["min"] != value["max"]:
                    cells.append(f"{form.format(value['median'])} "
                                 f"[{form.format(value['min'])}-{form.format(value['max'])}]")
                else:
                    cells.append(form.format(value["median"]))
            lines.append(f"| {label} | {cells[0]} | {cells[1]} |")
        lines.append("")
    return "\n".join(lines) + "\n"


def main(argv):
    if len(argv) == 2 and argv[1] == "compare":
        directory = pathlib.Path(__file__).resolve().parent.parent / PERF_DIR
        rows, problems = read_records(directory)
        refs, more = read_references(directory)
        by_id = {ref["id"]: ref for ref in refs}
        linked = [row for row in rows if row["linux"].get("reference_id") in by_id]
        if problems or more or not linked:
            print("perf-records: no valid record names a stored reference", file=sys.stderr)
            return 1
        row = max(linked, key=lambda r: r["date"])
        print(compare_section(row, by_id[row["linux"]["reference_id"]]), end="")
        return 0
    if len(argv) == 2 and argv[1] == "due":
        try:
            rows, _ = read_records(pathlib.Path(__file__).resolve().parent.parent / PERF_DIR)
            notice = due_notice(rows, datetime.datetime.now(datetime.timezone.utc))
            if notice:
                print(notice)
        except Exception as error:  # never stops a land
            print(f"land: perf due check skipped: {error}")
        return 0
    print(f"usage: {argv[0]} due | compare", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
