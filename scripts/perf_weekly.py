#!/usr/bin/env python3
"""Run the weekly time/space measurement and append one record (#1158).

Maintainer, 2026-12-09: track the kernel's time and space on the RPi5 across
the repository's history, weekly, outside land and allcheck, while the board
is otherwise idle. `make perf-weekly` runs this: the #742 stage-1 load
(scripts/run_kernel_load.py, through the board's existing lease and runner)
REPETITIONS times, then appends ONE JSON object -- per program the median,
min and max over the clean repetitions, the launched kernel ELF's SHA-256
and section sizes, the UTC date, the measured commit and the board state --
to docs/perf/<platform>.jsonl. docs/perf/README.md describes the format;
scripts/perf_records.py validates it.

A failed measurement is recorded as failed, with what ran, and this script
exits 1; it never touches a land.

The same-board Linux reference is measured ONCE per environment (Linux
kernel, board, firmware, USB storage, network) and stored in
docs/perf/linux-reference.jsonl (maintainer, 2026-12-09); weekly RPi5
records name it by id and never re-run Linux. `--record-linux-reference`
stores one from a transcript of the manual cold Linux boot
(docs/RPI5_LINUX_LOAD.md). Without a stored reference a weekly RPi5 record
says `pending manual step`. On QEMU, run_kernel_load.py still captures its
own automatic Linux column in each repetition.
"""

import argparse
import datetime
import json
import os
import pathlib
import statistics
import subprocess
import sys
import tempfile
import types

import perf_records as pr

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
# Programs #742 names that stage 1 cannot run, and what they wait for. The
# load's own phases that did not run are added from each sample.
WAITING = (
    {"program": "sysbench (threads, memory)",
     "waits_for": "#742 stages 2-3: CLONE_VM/CLONE_THREAD, futex, TLS"},
    {"program": "LTP subset",
     "waits_for": "#742 stages 2-3: the thread-stage syscalls"},
)
# The RPi5 load runs with KERNEL_RPI5_SHELL_NETWORK_PEER=0 (run_kernel_load.py).
RPI5_NETWORK_DEFAULT = "not used by the load (no network peer)"


def git(*args):
    return subprocess.run(["git", *args], cwd=REPO_ROOT, capture_output=True,
                          text=True).stdout.strip()


def spread(values):
    return {"median": statistics.median(values), "min": min(values),
            "max": max(values)}


def aggregate(samples):
    """Per program over the samples that ran it: statuses and spreads."""
    programs = {}
    for name in pr.PROGRAMS:
        entries = [sample[name] for sample in samples if name in sample]
        if not entries:
            continue
        clean = [entry for entry in entries
                 if entry.get("status") == 0 and not entry.get("skipped")]
        program = {"runs": len(clean),
                   "statuses": [entry.get("status") for entry in entries]}
        for metric in pr.METRICS:
            values = [entry[metric] for entry in clean if metric in entry]
            if values:
                program[metric] = spread(values)
        programs[name] = program
    return programs


def environment(platform):
    """The board-side environment fields every record carries."""
    if platform == "rpi5":
        return {"usb_storage": os.environ.get("PERF_USB_STORAGE") or "unrecorded",
                "network": os.environ.get("PERF_NETWORK") or RPI5_NETWORK_DEFAULT}
    return {"usb_storage": "none (virtio ext2 image)",
            "network": "none (the load skips the network)"}


def pick_reference(refs, args, board):
    """The stored reference a weekly RPi5 record names, or None."""
    if args.linux_reference_id:
        return next((ref for ref in refs if ref["id"] == args.linux_reference_id), None)
    candidates = [ref for ref in refs if ref["platform"] == args.platform
                  and ref["arguments"] == {"seconds": args.seconds, "jobs": args.jobs,
                                           "loops": args.loops}]
    return max(candidates, key=lambda ref: ref["date"], default=None)


def linux_section(args, samples, refs, board):
    if args.platform == "rpi5":
        ref = pick_reference(refs, args, board)
        if ref is None:
            return {"status": "pending manual step",
                    "procedure": "docs/RPI5_LINUX_LOAD.md (maintainer cold power "
                                 "cycle and SWD Linux boot), stored with "
                                 "scripts/perf_weekly.py --record-linux-reference"}
        return pr.reference_link(ref, board)
    phases = [sample["linux"]["phases"] for sample in samples
              if "phases" in sample.get("linux", {})]
    if phases:
        kernels = sorted({sample["linux"].get("kernel") or "not printed"
                          for sample in samples if "phases" in sample["linux"]})
        return {"status": "recorded", "kernel": ", ".join(kernels),
                "samples": len(phases), "programs": aggregate(phases)}
    reasons = sorted({str(sample.get("linux", {}).get("none")) for sample in samples})
    return {"status": "unavailable", "reason": "; ".join(reasons) or "no sample"}


def build_record(args, commit, tree_clean, samples, date, refs=()):
    failures = [sample["failure"] for sample in samples if sample.get("failure")]
    hashes = sorted({sample.get("kernel_identity", "").rpartition("sha256:")[2]
                     for sample in samples} - {""})
    if len(hashes) > 1:
        failures.append("the repetitions launched different kernel ELFs")
    elf = next((sample.get("kernel_elf") for sample in samples
                if sample.get("kernel_elf")), None)
    space = pr.elf_space(elf) if elf else None
    # The ELF make asked for must be the one the board booted (#1799: a
    # Makefile variable once swapped the RPi5 override for the test kernel).
    requested = os.environ.get("KERNEL_QEMU_SHELL_ELF" if args.platform == "qemu"
                               else "KERNEL_RPI5_SHELL_ELF")
    if requested and elf and os.path.realpath(elf) != os.path.realpath(requested):
        failures.append(f"booted {os.path.relpath(elf, REPO_ROOT)}, not the requested "
                        f"{os.path.relpath(requested, REPO_ROOT)}")
    phases_run = {name for sample in samples for name in sample.get("record", {})}
    waiting = list(WAITING)
    for name in pr.PROGRAMS:
        if name not in phases_run:
            waiting.append({"program": name,
                            "waits_for": "did not run in this measurement; see "
                                         "the repetitions' failures"})
    if not samples:
        failures.append("no repetition produced a sample")
    failure = "; ".join(dict.fromkeys(failures)) or None
    board = {"tree_clean": tree_clean,
             "host_loadavg": [round(v, 2) for v in os.getloadavg()]}
    board.update(environment(args.platform))
    if args.platform == "rpi5":
        board.update({"serial_dev": os.environ.get("RPI5_SERIAL_DEV", ""),
                      "swd_speed": os.environ.get("RPI5_SWD_SPEED", "")})
    else:
        board["vcpus"] = os.environ.get("KERNEL_QEMU_SHELL_SMP", "")
    fixtures = sorted({sample.get("fixture_sha256") for sample in samples} - {None})
    if fixtures:
        board["fixture_sha256"] = fixtures
    files = [sample.get("fixture_files") for sample in samples]
    if files and files[0] and all(entry == files[0] for entry in files):
        board["fixture_files"] = files[0]
    seen = []
    for sample in samples:
        for line in sample.get("environment_lines") or []:
            if line not in seen:
                seen.append(line)
    board["boot_environment_lines"] = seen[:12]
    return {
        "schema": pr.SCHEMA,
        "date": date.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "commit": commit,
        "platform": args.platform,
        "status": "failed" if failure else "ok",
        "failure": failure,
        "arguments": {"seconds": args.seconds, "jobs": args.jobs,
                      "loops": args.loops, "repetitions": args.repetitions},
        "kernel": {"elf": (os.path.relpath(elf, REPO_ROOT) if elf else None),
                   "image": pr.image_of_elf(elf),
                   "sha256": hashes[0] if len(hashes) == 1 else None,
                   "space": space},
        "board": board,
        "programs": aggregate([sample.get("record", {}) for sample in samples]),
        "waiting": waiting,
        "linux": linux_section(args, samples, refs, board),
        "repetitions": [{"failure": sample.get("failure"),
                         "unimpl": sample.get("unimpl")} for sample in samples],
    }


def build_reference(args, imported, date, fixture_files=None):
    """A stored Linux reference from an imported transcript (one sample)."""
    programs = aggregate([{name: entry for name, entry in imported.items()
                           if not name.startswith("__")}])
    kernel = args.linux_kernel or imported.get("__kernel__") or ""
    return {
        "schema": pr.SCHEMA, "kind": "linux-reference",
        "id": args.reference_id, "date": date.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "platform": args.platform, "linux_kernel": kernel,
        "board": args.board, "firmware": args.firmware,
        "usb_storage": args.usb_storage, "network": args.network,
        "fixture_sha256": imported.get("__fixture_sha256__"),
        "fixture_files": fixture_files,
        "arguments": {"seconds": args.seconds, "jobs": args.jobs, "loops": args.loops},
        "programs": programs,
        "source": "manual cold Linux boot, docs/RPI5_LINUX_LOAD.md"
                  + ("; timing: " + imported["__problem__"] if "__problem__" in imported
                     else ""),
    }


def ram_init_member(archive, name):
    """One member of the RPi5 Linux RAM init archive (a newc cpio), as text."""
    with open(archive, "rb") as handle:
        return subprocess.run(["cpio", "-i", "--quiet", "--to-stdout", name],
                              stdin=handle, check=True, capture_output=True
                              ).stdout.decode("ascii")


def record_reference(args, parser, date):
    import run_kernel_load
    missing = [flag for flag, value in (
        ("--linux-transcript", args.linux_transcript), ("--reference-id", args.reference_id),
        ("--firmware", args.firmware), ("--usb-storage", args.usb_storage),
        ("--network", args.network),
        ("--linux-ram-init", args.linux_ram_init or args.platform != "rpi5")) if not value]
    if missing:
        parser.error("--record-linux-reference needs " + " ".join(missing))
    load_args = types.SimpleNamespace(
        platform=args.platform, linux_transcript=args.linux_transcript,
        linux_timing_log=args.linux_timing_log, seconds=args.seconds,
        jobs=args.jobs, loops=args.loops, phases=list(run_kernel_load.PHASES))
    imported = run_kernel_load.import_reference(load_args)
    if isinstance(imported, str):
        parser.exit(1, f"perf-weekly: Linux reference refused: {imported}\n")
    files = None
    if args.linux_ram_init:
        try:
            files = run_kernel_load.parse_files_sha256(ram_init_member(
                args.linux_ram_init, "files.sha256"))
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            parser.exit(1, f"perf-weekly: cannot read files.sha256 from "
                           f"{args.linux_ram_init}: {error}\n")
    row = build_reference(args, imported, date, files)
    directory = REPO_ROOT / pr.PERF_DIR
    refs, _ = pr.read_references(directory)
    problems = pr.reference_problems(row)
    if any(ref["id"] == row["id"] for ref in refs):
        problems.append(f"id {row['id']} is already stored")
    if not row["linux_kernel"]:
        problems.append("no Linux kernel version (pass --linux-kernel)")
    if problems:
        parser.exit(1, "perf-weekly: reference not stored: " + "; ".join(problems) + "\n")
    directory.mkdir(parents=True, exist_ok=True)
    with open(directory / pr.REFERENCE_FILE, "a", encoding="ascii") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")
    print(f"perf-weekly: Linux reference {row['id']} stored in "
          f"{pr.PERF_DIR}/{pr.REFERENCE_FILE}")
    return 0


def run_one(args, index, scratch):
    out = pathlib.Path(scratch) / f"sample-{index}.json"
    command = [sys.executable, str(REPO_ROOT / "scripts/run_kernel_load.py"),
               "--platform", args.platform, "--seconds", str(args.seconds),
               "--jobs", str(args.jobs), "--loops", str(args.loops),
               "--json", str(out)]
    print(f"perf-weekly: repetition {index + 1}/{args.repetitions}", flush=True)
    status = subprocess.run(command, cwd=REPO_ROOT).returncode
    try:
        sample = json.loads(out.read_text(encoding="ascii"))
    except (OSError, ValueError):
        sample = {"failure": f"run_kernel_load.py exited {status} without a sample",
                  "record": {}, "linux": {"none": "no sample"}}
    if status and not sample.get("failure"):
        sample["failure"] = f"run_kernel_load.py exited {status}"
    return sample


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", choices=pr.PLATFORMS, default="rpi5")
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--seconds", type=int, default=10)
    parser.add_argument("--jobs", type=int, default=64)
    parser.add_argument("--loops", type=int, default=200)
    parser.add_argument("--linux-reference-id", default="",
                        help="stored reference to name; default: the newest "
                             "with the same platform and arguments")
    parser.add_argument("--out", default="",
                        help="JSON Lines file to append to; default "
                             "docs/perf/<platform>.jsonl")
    group = parser.add_argument_group("storing a Linux reference (no Takibi run)")
    group.add_argument("--record-linux-reference", action="store_true")
    group.add_argument("--linux-transcript", default="")
    group.add_argument("--linux-timing-log", default="")
    group.add_argument("--linux-ram-init", default="",
                       help="the RPi5 RAM init archive (initramfs.cpio) the run booted; "
                            "its files.sha256 identifies the benchmark files (#1955)")
    group.add_argument("--reference-id", default="")
    group.add_argument("--linux-kernel", default="",
                       help="default: the transcript's `load: linux-kernel` line")
    group.add_argument("--board", default="Raspberry Pi 5")
    group.add_argument("--firmware", default="")
    group.add_argument("--usb-storage", default="")
    group.add_argument("--network", default="")
    args = parser.parse_args()
    if args.repetitions <= 0:
        parser.error("repetitions must be positive")
    date = datetime.datetime.now(datetime.timezone.utc)
    if args.record_linux_reference:
        return record_reference(args, parser, date)
    out = pathlib.Path(args.out or REPO_ROOT / pr.PERF_DIR / f"{args.platform}.jsonl")
    commit = git("rev-parse", "HEAD")
    # The record names the commit; edits outside docs/perf/ would make it a lie.
    dirty = [line for line in git("status", "--porcelain", "--untracked-files=no").splitlines()
             if not line[3:].startswith(pr.PERF_DIR + "/")]
    if dirty and out.resolve().is_relative_to(REPO_ROOT / pr.PERF_DIR):
        parser.error("tracked files differ from HEAD; the record would name "
                     "a commit that was not measured")
    refs, _ = pr.read_references(REPO_ROOT / pr.PERF_DIR)
    if args.linux_reference_id and not any(r["id"] == args.linux_reference_id for r in refs):
        parser.error(f"no stored Linux reference {args.linux_reference_id}")
    with tempfile.TemporaryDirectory(prefix="takibi-perf-") as scratch:
        samples = [run_one(args, index, scratch) for index in range(args.repetitions)]
    row = build_record(args, commit, not dirty, samples, date, refs)
    problems = pr.record_problems(row)
    if problems:
        print("perf-weekly: internal error, record invalid: " + "; ".join(problems),
              file=sys.stderr)
        return 2
    out.parent.mkdir(parents=True, exist_ok=True)
    with open(out, "a", encoding="ascii") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")
    linux = row["linux"]
    print(f"perf-weekly: {row['status']} record for {commit[:12]} appended to {out}"
          f"; linux reference: {linux['status']}"
          + (f" {linux['reference_id']}" if "reference_id" in linux else ""))
    if linux.get("environment_matches") is False or linux.get("fixture_matches") is False:
        print("perf-weekly: the board environment or fixture differs from the "
              "stored Linux reference; tell the maintainer (re-measure rule)")
    if row["failure"]:
        print(f"perf-weekly: FAILED (recorded): {row['failure']}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
