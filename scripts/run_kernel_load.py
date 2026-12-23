#!/usr/bin/env python3
# qemu-tick-window: parallel it measures throughput under real parallel load (#1876)
"""Run the stage-1 multicore load once on QEMU or the RPi5 and record it.

GitHub issue #742 stage 1: load the kernel the way real programs do, with
programs Linux distributions ship -- BusyBox `xargs -P`, stress-ng's fork,
pipe and exec stressors, hackbench -- and no threads. /bin/load.sh runs
them; this runner boots the interactive shell under a pty, as
run_kernel_churn.py does, types `load.sh SECONDS JOBS LOOPS PHASE...`, and
reads one result per phase. Both platforms boot the same interactive
shell rootfs, which holds stress-ng and hackbench beside BusyBox.

It is a FINDER, not a check, and it is in no aggregate. A clean run proves
nothing about a rare window and is never the evidence a defect is fixed;
anything it finds gets a deterministic lane before its issue closes.

One sample fails on the first of:
- the verdict line never arriving (a hang: DDB's views are then captured),
- a phase ending with a nonzero status (a program failed),
- a kernel oops, a starved-CPU report, or a DDB prompt nobody asked for.

Times are RECORDED, never judged: under QEMU they measure the host
(AGENTS.md, "QEMU's role"); the RPi5 decides time verdicts. The report --
per phase, the host-measured span between its begin and end lines, plus
stress-ng's bogo-ops rates and hackbench's `Time:` -- is printed and kept in
<artifact root>/kernel-load-<platform>/load-report.txt beside the
transcript. With --record (the make targets pass it) the sample is also
appended to docs/LOAD_SERIES.md as one table per program, Takibi beside Linux
on the same machine (#1158): a reference column, never a verdict.
"""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time

import lz4_image
import run_kernel_churn as churn
from buildcheck_asid_boot_config import section_records, symbol_records
from lease_wait import timed_out_waiting
from qemu_vcpu_lease import lease, shell_vcpus
from typed_marker import typed_marker


REPO_ROOT = churn.REPO_ROOT
# /bin/load.sh's phases, in the order it runs those asked for, and its last
# line. The prefixes are fixed
# strings so scripts/check_kernel_log_expectations.py can hold them to the
# script that prints them.
PHASES = ("xargs", "fork", "exec", "pipe", "hackbench")
BEGIN_PREFIX = b"load: begin "
END_PREFIX = b"load: end "
VERDICT_PREFIX = b"load: phases="
VERDICT = re.compile(rb"\n" + re.escape(VERDICT_PREFIX) +
                     rb"([0-9]+) failed=([0-9]+)\n")
END = re.compile(rb"\n" + re.escape(END_PREFIX) + rb"([a-z]+) status=([0-9]+)\n")
# DDB's `unimpl`: the syscall numbers some process reached that the kernel
# answered with ENOSYS (GitHub issue #640). The load's inventory of missing
# ABI is read from here, not guessed from a program's error text.
UNIMPL_COUNT = re.compile(rb"\nddb: unimpl count=([0-9]+)\n")
UNIMPL = re.compile(rb"\nddb: unimpl nr=([0-9]+) first-pid=([0-9]+)(?=\n)")
# stress-ng --metrics-brief: `stress-ng: metrc: [pid] NAME OPS REAL USR SYS
# OPS/S(REAL) OPS/S(USR+SYS)`.
METRIC = re.compile(rb"stress-ng: metrc: \[[0-9]+\] +([a-z-]+) +([0-9]+) +"
                    rb"([0-9.]+) +([0-9.]+) +([0-9.]+) +([0-9.]+) +([0-9.]+)")
SKIPPED = re.compile(rb"stress-ng: [a-z]+: +\[[0-9]+\] +skipped: +[1-9]|skipping the stressor")
EXEC_FAILURE = re.compile(rb"stress-ng: fail: +\[[0-9]+\] +(exec: [^\n]+)")
HACKBENCH_TIME = re.compile(rb"\nTime: ([0-9.]+)\n")
EXIT_TIMEOUT_SECONDS = 15


def ddb_read_unimpl(session):
    """Break into DDB, read `unimpl`, continue. The numbers, or None."""
    start = len(session.normalized())
    session.send(b"\x14b")
    if session.wait_for(lambda n: n.count(b"ddb> ", start) > 0, 20,
                        await_name="DDB prompt for unimpl") is None:
        return None
    session.send(b"unimpl\n")
    found = session.wait_for(
        lambda n: UNIMPL_COUNT.search(n, start) and n.count(b"ddb> ", start) > 1,
        20, await_name="DDB unimpl reading")
    text = session.normalized()
    session.send(b"continue\n")
    session.wait_for(lambda n: churn.DDB_CONTINUED in n[start:], 20,
                     await_name="DDB continue after unimpl")
    if not found:
        return None
    return [(int(m.group(1)), int(m.group(2)))
            for m in UNIMPL.finditer(text, start)]


# GitHub issue #1666 (maintainer decision D55): an RPi5 benchmark runs with
# the fan full on and records the temperature when it starts and ends. The
# probe is typed into the same shell before and after load.sh; its end
# marker is computed by ash ($((1+1))), so the echoed command line cannot
# satisfy the wait. No pipe and no command substitution, as in load.sh.
# GitHub issue #1851: /proc/takibi/fan_rpm (#1827) is read between the two,
# so a benchmark row shows the fan actually turned, not only that it was
# switched on.
FAN_ON_COMMAND = "echo on > /proc/takibi/fan"
# GitHub issue #2322: `on` wins over the temperature until `auto` is written,
# so the runner gives the fan back once the end conditions are read.
FAN_AUTO_COMMAND = ("echo auto > /proc/takibi/fan; cat /proc/takibi/fan; "
                    "echo " + typed_marker("load-fan-42"))
FAN_AUTO_END = b"\nload-fan-42\n"
CONDITION_PROBE = ("cat /proc/takibi/fan /proc/takibi/fan_rpm /proc/takibi/thermal; "
                   "echo load-probe-$((40+2))")
CONDITION_END = b"\nload-probe-42\n"
CONDITION_SECONDS = 30


def probe_conditions(session, fan_on):
    """(fan state, rpm or None, millidegrees or None) read through the shell, or None."""
    if churn.shell_resync(session) is False:
        return None
    start = len(session.normalized())
    command = (FAN_ON_COMMAND + "; " if fan_on else "") + CONDITION_PROBE
    session.send(command.encode("ascii") + b"\n")
    answer = session.wait_for(lambda n: CONDITION_END in n[start:] or None,
                              CONDITION_SECONDS, watch_from=start,
                              await_name="fan and thermal probe")
    if answer is not True:
        # GitHub issue #1948: no answer at all (the #1943 silence after
        # readiness) leaves the board stopped in DDB with its views recorded.
        churn.ddb_walk_hang(session)
        return None
    text = session.normalized()[start:]
    body = text[:text.index(CONDITION_END)].decode("ascii", "replace")
    lines = [line.strip() for line in body.split("\n") if line.strip()]
    return parse_conditions(lines)


def return_fan_to_auto(session):
    """Whether the kernel says the temperature decides again."""
    if churn.shell_resync(session) is False:
        return False
    start = len(session.normalized())
    session.send(FAN_AUTO_COMMAND.encode("ascii") + b"\n")
    if session.wait_for(lambda n: FAN_AUTO_END in n[start:] or None, CONDITION_SECONDS,
                        watch_from=start, await_name="fan back to automatic") is not True:
        return False
    text = session.normalized()[start:]
    lines = text[:text.index(FAN_AUTO_END)].split(b"\n")
    return lines[-1].strip() in (b"auto on", b"auto off")


# GitHub issue #2322: the clock the firmware runs the cores at, and whether it
# throttled them since the reset (bits 16-19 stay set). A probe of its own,
# so a kernel from before the node still runs the load.
CLOCK_PROBE = "cat /proc/takibi/clock; echo " + typed_marker("load-clock-42")
CLOCK_END = b"\nload-clock-42\n"
CLOCK_LINE = re.compile(r"set_hz=(\d+) measured_hz=(\d+) max_hz=(\d+) "
                        r"millidegrees=(\d+) throttled=(0x[0-9a-f]+)")


def probe_clock(session):
    """What parse_clock reads through the shell, or None."""
    if churn.shell_resync(session) is False:
        return None
    start = len(session.normalized())
    session.send(CLOCK_PROBE.encode("ascii") + b"\n")
    if session.wait_for(lambda n: CLOCK_END in n[start:] or None, CONDITION_SECONDS,
                        watch_from=start, await_name="clock probe") is not True:
        churn.ddb_walk_hang(session)
        return None
    text = session.normalized()[start:]
    return parse_clock(text[:text.index(CLOCK_END)].decode("ascii", "replace"))


def parse_clock(text):
    """The clock line just before the probe's end marker.

    {"measured_hz", "throttled"}, {"failed": reason} from a node whose
    firmware request failed, or None: no such node, or "none"."""
    lines = [line.strip() for line in text.split("\n") if line.strip()]
    if lines and lines[-1].startswith("failed: "):
        return {"failed": lines[-1].removeprefix("failed: ")}
    match = CLOCK_LINE.fullmatch(lines[-1]) if lines else None
    if match is None:
        return None
    return {"measured_hz": int(match.group(2)), "throttled": int(match.group(5), 16)}


def clock_text(conditions):
    """The clock part of conditions_text; empty for a kernel without the node."""
    if "start_clock" not in conditions and "end_clock" not in conditions:
        return ""
    def one(clock):
        if clock is None:
            return "unknown"
        if "failed" in clock:
            return f"unreadable ({clock['failed']})"
        return f"{clock['measured_hz'] / 1e9:.2f} GHz throttled={clock['throttled']:#x}"
    return (f", clock start {one(conditions.get('start_clock'))}, "
            f"end {one(conditions.get('end_clock'))}")


def clock_problem(conditions):
    """Why the load's figures belong to no one clock, or None.

    Without a request the firmware lowers the cores from 2.4 to 1.5 GHz a
    minute after a reset, inside a load (#2322)."""
    start, end = conditions.get("start_clock"), conditions.get("end_clock")
    if start is None:
        return None
    if end is None:
        return "the clock was not readable after the load (#2322)"
    for when, clock in (("before", start), ("after", end)):
        if "failed" in clock:
            return f"the clock was not readable {when} the load: {clock['failed']} (#2322)"
    if abs(end["measured_hz"] - start["measured_hz"]) > start["measured_hz"] // 100:
        return (f"the CPU clock changed during the load: {start['measured_hz']} Hz, "
                f"then {end['measured_hz']} Hz (#2322)")
    if end["throttled"]:
        return (f"the firmware reports throttling or undervoltage since the reset: "
                f"{end['throttled']:#x} (#2322)")
    return None


def parse_conditions(lines):
    """The fan, fan_rpm and thermal lines just before the probe's end marker.

    (fan, rpm or None, millidegrees or None), or None when the three lines
    are not there. fan_rpm reads "none" without a tachometer (#1827)."""
    if len(lines) < 3 or lines[-3] not in ("on", "off", "none"):
        return None
    rpm_text, temperature = lines[-2], lines[-1]
    if re.fullmatch(r"[0-9]+", rpm_text):
        rpm = int(rpm_text)
    elif rpm_text == "none":
        rpm = None
    else:
        return None
    if re.fullmatch(r"-?[0-9]+", temperature):
        return lines[-3], rpm, int(temperature)
    if temperature in ("none", "invalid"):
        return lines[-3], rpm, None
    return None


def conditions_text(conditions):
    """One line for reports and series sections; unrecorded when absent."""
    if not conditions:
        return "fan and temperature unrecorded"
    def degrees(value):
        return "unknown" if value is None else f"{value / 1000:.1f} C"
    fan = f"fan {conditions.get('fan', 'unrecorded')}"
    if "start_rpm" in conditions or "end_rpm" in conditions:
        def speed(value):
            return "unknown" if value is None else f"{value} rpm"
        fan += (f" ({speed(conditions.get('start_rpm'))} at start, "
                f"{speed(conditions.get('end_rpm'))} at end)")
    return (f"{fan}, temperature start "
            f"{degrees(conditions.get('start_millidegrees'))}, end "
            f"{degrees(conditions.get('end_millidegrees'))}" + clock_text(conditions))


def run_load(session, seconds, jobs, loops, phases, stall_seconds):
    """Type one load.sh and follow it. (failure or None, per-phase record)."""
    if churn.shell_resync(session) is False:
        return "the shell did not answer an empty line before the load", {}
    start = len(session.normalized())
    command = (f"load.sh {seconds} {jobs} {loops} " +
               " ".join(phases)).encode("ascii")
    session.send(command + b"\n")
    record = {}
    begun = {}
    seen_begin = 0
    seen_end = 0
    while True:
        def progress(text):
            # One read can bring a phase's end and the verdict together, so
            # the phase lines are taken first, one at a time.
            if text.count(BEGIN_PREFIX, start) > seen_begin:
                return "begin"
            if text.count(END_PREFIX, start) > seen_end:
                return "end"
            if VERDICT.search(text, start):
                return "verdict"
            if churn.has_returned_prompt(text[start:], command):
                return "prompt"
            return None
        answer = session.wait_for(progress, stall_seconds, watch_from=start,
                                  await_name="load phase line or verdict")
        now = time.monotonic()
        text = session.normalized()
        if isinstance(answer, churn.FailureMarker):
            session.wait_for(lambda n: False, 15)
            return (f"the kernel printed {answer.marker.decode().strip()!r}",
                    record)
        if answer is None:
            churn.ddb_walk_hang(session)
            running = [name for name in begun if name not in record]
            return (f"no load line for {stall_seconds} s (phase "
                    f"{running[-1] if running else 'none'} running): the load "
                    "hung; DDB's views are in the transcript", record)
        if answer == "begin":
            seen_begin += 1
            begun[phases[min(seen_begin, len(phases)) - 1]] = now
            continue
        if answer == "end":
            seen_end += 1
            ends = list(END.finditer(text, start))
            if len(ends) < seen_end:
                # The line has not fully arrived; read it on the next pass.
                seen_end -= 1
                session.wait_for(lambda n: False, 0.25)
                continue
            name = ends[seen_end - 1].group(1).decode("ascii")
            status = int(ends[seen_end - 1].group(2))
            record[name] = {"status": status,
                            "host_seconds": now - begun.get(name, now)}
            continue
        if answer == "prompt":
            return ("the shell prompt returned without a verdict: "
                    + churn.last_lines(text[start:]), record)
        verdict = VERDICT.search(text, start)
        parse_metrics(text, start, record)
        ran, failed = int(verdict.group(1)), int(verdict.group(2))
        skipped = [name for name, entry in record.items() if entry.get("skipped")]
        if skipped and not failed:
            return ("phases that exited 0 but skipped their stressor: "
                    f"{' '.join(skipped)}", record)
        if ran != len(phases) or failed != 0:
            bad = [name for name, entry in record.items() if entry["status"]]
            return (f"verdict phases={ran} failed={failed} "
                    f"(failing: {' '.join(bad) or 'unknown'})", record)
        if "exec" in phases:
            problem = exec_workload_problem(record)
            if problem:
                return problem, record
        return None, record


def mark_stress_outcomes(text, start, record):
    """Read the stressor summary and child failures within the phase."""
    for name, entry in record.items():
        begin = text.find(BEGIN_PREFIX + name.encode("ascii"), start)
        end = text.find(END_PREFIX + name.encode("ascii"), start)
        if begin >= 0 and end > begin:
            if SKIPPED.search(text, begin, end):
                entry["skipped"] = True
            if name == "exec":
                failure = EXEC_FAILURE.search(text, begin, end)
                if failure:
                    entry["child_failure"] = failure.group(1).decode("ascii", "replace")


def exec_workload_problem(record):
    entry = record.get("exec", {})
    if entry.get("child_failure"):
        return entry["child_failure"]
    if entry.get("status") != 0 or entry.get("skipped") or not entry.get("bogo_ops"):
        return "exec did not report a successful nonempty stress run"
    return None


def parse_metrics(text, start, record):
    """Fold stress-ng's and hackbench's own numbers into record."""
    mark_stress_outcomes(text, start, record)
    for metric in METRIC.finditer(text, start):
        name = metric.group(1).decode("ascii")
        if name in record:
            record[name]["bogo_ops"] = int(metric.group(2))
            record[name]["ops_per_real_second"] = float(metric.group(6))
            record[name]["ops_per_cpu_second"] = float(metric.group(7))
    hackbench = HACKBENCH_TIME.search(text, start)
    if hackbench and "hackbench" in record:
        record["hackbench"]["reported_seconds"] = float(hackbench.group(1))


LINUX_KERNEL = re.compile(rb"\nload: linux-kernel ([^\n]+)\n")


def read_reference_text(text):
    """Per-phase numbers from a Linux run's output, with no wall clock."""
    record = {}
    for ended in END.finditer(text):
        record[ended.group(1).decode("ascii")] = {"status": int(ended.group(2))}
    parse_metrics(text, 0, record)
    kernel = LINUX_KERNEL.search(text)
    if kernel:
        record["__kernel__"] = kernel.group(1).decode("ascii", "replace")
    return record


def run_reference_qemu(args, artifact_dir, stall_seconds, image):
    """The Linux column on QEMU: the same rootfs under a mainline arm64 kernel.

    #1158: same program, same build, same arguments, on the same machine.
    The guest is the virt machine run_kernel_shell_qemu.sh starts, and its
    initramfs is unpacked from the image the Takibi side boots
    (scripts/build_load_linux_reference.sh). The caller's vCPU lease covers
    it. A dict per phase, or a string saying why there is none.
    """
    reference_dir = os.path.join(os.path.dirname(image), "load-linux")
    try:
        subprocess.run(["bash", os.path.join(REPO_ROOT, "scripts/build_load_linux_reference.sh"),
                        image, reference_dir], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    except subprocess.CalledProcessError as error:
        return "build failed: " + " ".join(error.stderr.decode("ascii", "replace").split())[-200:]
    command_line = ("console=ttyAMA0 quiet loglevel=1 rdinit=/init -- "
                    f"{args.seconds} {args.jobs} {args.loops} " + " ".join(args.phases))
    process = subprocess.Popen(
        [os.path.join(REPO_ROOT, "scripts/qemu.sh"), "-machine", "virt",
         "-cpu", "cortex-a76", "-smp", str(shell_vcpus()),
         "-m", "1024", "-display", "none", "-monitor", "none", "-serial", "stdio",
         "-kernel", os.path.join(reference_dir, "Image"),
         "-initrd", os.path.join(reference_dir, "initramfs.cpio"),
         "-append", command_line],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = b"\n"
    seen = 0
    begun = {}
    spans = {}
    last = time.monotonic()
    stalled = False
    while True:
        readable, _, _ = select.select([process.stdout], [], [], 5)
        now = time.monotonic()
        if readable:
            data = os.read(process.stdout.fileno(), 65536)
            if not data:
                break
            text += data.replace(b"\r", b"")
            last = now
        elif now - last > stall_seconds:
            stalled = True
            process.kill()
            break
        complete = text.rfind(b"\n") + 1
        for line in text[seen:complete].splitlines():
            if line.startswith(BEGIN_PREFIX):
                begun[line[len(BEGIN_PREFIX):].strip().decode("ascii")] = now
            elif line.startswith(END_PREFIX):
                name = line[len(END_PREFIX):].split()[0].decode("ascii")
                spans[name] = now - begun.get(name, now)
        seen = complete
    process.wait()
    with open(os.path.join(artifact_dir, "reference-transcript.log"), "wb") as handle:
        handle.write(text)
    problem = workload_invocation_problem(args, text, "Linux")
    stall_problem = f"no output for {stall_seconds} s; killed" if stalled else None
    if problem:
        return f"{stall_problem}; {problem}" if stall_problem else problem
    record = read_reference_text(text)
    for name, seconds in spans.items():
        if name in record:
            record[name]["host_seconds"] = seconds
    if stall_problem:
        record["__problem__"] = stall_problem
    return record


REFERENCE_MARKER = re.compile(rb"load: (?:begin [a-z]+|end [a-z]+ status=[0-9]+)")
TIMED_REFERENCE_MARKER = re.compile(rb"\s*([0-9]+\.[0-9]+)\s+(load: .*)")


def reference_phase_times(transcript, timing):
    """Join a host-clock log to exactly the phase markers in the transcript."""
    expected = [line for line in transcript.splitlines()
                if REFERENCE_MARKER.fullmatch(line)]
    observed = []
    for line in timing.splitlines():
        match = TIMED_REFERENCE_MARKER.fullmatch(line)
        if match and REFERENCE_MARKER.fullmatch(match[2]):
            observed.append((float(match[1]), match[2]))
    if not expected or [line for _, line in observed] != expected:
        raise ValueError("phase markers do not match the Linux transcript")

    durations = {}
    for i in range(0, len(observed), 2):
        start, begin = observed[i]
        if i + 1 >= len(observed):
            raise ValueError("unpaired Linux phase marker")
        stop, end = observed[i + 1]
        _, verb, name = begin.split(maxsplit=2)
        if (verb != b"begin" or not end.startswith(b"load: end " + name + b" ") or
                name in durations or stop < start or (i and start < observed[i - 1][0])):
            raise ValueError("invalid order of Linux phase markers")
        durations[name] = stop - start
    return {name.decode("ascii"): seconds for name, seconds in durations.items()}


def workload_invocation_problem(args, transcript, side):
    """Require one observed invocation and its ordered phases."""
    expected = (f"load: args seconds={args.seconds} jobs={args.jobs} "
                f"loops={args.loops} phases={' '.join(args.phases)}")
    lines = transcript.splitlines()
    observed = [line for line in lines if line.startswith(b"load: args ")]
    if len(observed) != 1:
        return (f"{side} transcript must contain one workload argument line; "
                f"capture one fresh run whose log includes {expected!r}")
    if observed[0] != expected.encode("ascii"):
        actual = observed[0].decode("ascii", "backslashreplace")
        return f"{side} workload arguments differ: expected {expected}; got {actual!r}"
    markers = [line for line in lines if REFERENCE_MARKER.fullmatch(line)]
    phases = [tuple(line.split()[1:3]) for line in markers]
    expected_phases = [(marker, phase.encode("ascii"))
                       for phase in args.phases for marker in (b"begin", b"end")]
    if not markers or phases != expected_phases:
        return f"{side} workload phases differ from the expected execution order: " + " ".join(args.phases)
    if lines.index(observed[0]) > lines.index(markers[0]):
        return f"{side} workload argument line must precede the first phase"
    return None


def import_reference(args):
    """Read one argument-matched Linux transcript and its optional timing."""
    try:
        with open(args.linux_transcript, "rb") as handle:
            transcript = b"\n" + handle.read().replace(b"\r", b"")
    except OSError as error:
        return f"cannot read Linux transcript: {error}"
    problem = workload_invocation_problem(args, transcript, "Linux")
    if problem:
        return problem
    record = read_reference_text(transcript)
    if args.platform == "rpi5":
        start = transcript.index(b"\nload: args ")
        preflight = transcript[:start]
        # The documented session runs usb-root inspect (and possibly
        # restore) before usb-root run in the same boot; each prints its
        # own device identity line first. Judge only the run's own output,
        # after the last identity line (#1158, D68).
        identities = list(re.finditer(rb"^usb-root: /dev/sd[a-z]+ ", preflight, re.M))
        if identities:
            preflight = preflight[identities[-1].start():]
        receipts = list(re.finditer(
            rb"^usb-root: disk prefix sha256=[0-9a-f]{64} "
            rb"pristine-fixture-sha256=([0-9a-f]{64})$", preflight, re.M))
        # usb-root run first writes the pristine fixture it carries and
        # reads it back (#1158, decision D51: no full-device backup).
        verified = list(re.finditer(
            rb"^usb-root: written pristine fixture sha256=([0-9a-f]{64})$",
            preflight, re.M))
        if (len(receipts) != 1 or len(verified) != 1 or
                verified[0].start() >= receipts[0].start() or
                verified[0][1] != receipts[0][1]):
            return ("expected one verified usb-root run preflight with a pristine "
                    "fixture SHA-256; supply the complete Linux UART transcript")
        record["__fixture_sha256__"] = receipts[0][1].decode("ascii")
        # GitHub issue #1666: usb-root prints thermal_zone0 when the workload
        # starts and ends. Linux runs the fan uncontrolled at full speed here
        # (pwm-fan is not bound in the RAM init boot, #1664).
        temperatures = re.findall(rb"^usb-root: thermal (start|end) millidegrees=(-?[0-9]+)$",
                                  transcript, re.M)
        found = {which.decode(): int(value) for which, value in temperatures}
        record["__conditions__"] = {
            "fan": "full (pwm-fan unbound, #1664)",
            "start_millidegrees": found.get("start"),
            "end_millidegrees": found.get("end")} if found else None
    if args.linux_timing_log:
        try:
            with open(args.linux_timing_log, "rb") as handle:
                durations = reference_phase_times(transcript, handle.read())
            for name, seconds in durations.items():
                record[name]["host_seconds"] = seconds
        except (OSError, ValueError) as error:
            record["__problem__"] = f"Linux timing unavailable: {error}"
    return record


# The benchmark files of the fixture, the same list (and order) the RPi5
# Linux RAM init archive hashes into files.sha256
# (scripts/build_rpi5_linux_ram_init.sh). The whole ext2 changes with every
# build, so a weekly record matches the once-stored Linux reference by these
# files, not by the image (#1955, #1158).
BENCHMARK_FILES = ("bin/sh", "bin/busybox", "bin/busybox.static", "bin/taskset",
                   "bin/stress-ng", "bin/hackbench", "bin/load.sh", "bin/load-job.sh",
                   "etc/passwd", "etc/group")


def fixture_files(image):
    """{path: SHA-256} of BENCHMARK_FILES in an ext2 image (bytes), via debugfs."""
    if image[1080:1082] != b"\x53\xef":
        raise ValueError("the fixture is not an ext2 image")
    out = {}
    with tempfile.TemporaryDirectory(prefix="takibi-fixture-files-") as scratch:
        path = os.path.join(scratch, "fixture.img")
        with open(path, "wb") as handle:
            handle.write(image)
        for name in BENCHMARK_FILES:
            dumped = os.path.join(scratch, "file")
            if os.path.exists(dumped):
                os.unlink(dumped)
            subprocess.run(["debugfs", "-R", f"dump /{name} {dumped}", path],
                           check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=30)
            if not os.path.exists(dumped) or os.path.getsize(dumped) == 0:
                raise ValueError(f"fixture has no /{name}")
            with open(dumped, "rb") as handle:
                out[name] = hashlib.sha256(handle.read()).hexdigest()
    return out


def parse_files_sha256(text):
    """files.sha256 of the RPi5 Linux RAM init archive -> {path: SHA-256}."""
    out = {}
    for line in text.splitlines():
        digest, _, name = line.partition("  ")
        if len(digest) != 64 or not name:
            raise ValueError(f"not a sha256sum line: {line!r}")
        out[name] = digest
    if tuple(out) != BENCHMARK_FILES:
        raise ValueError("files.sha256 does not list BENCHMARK_FILES in order")
    return out


def rpi5_fixture_digest(elf):
    """Hash the decoded file-backed provision image in the launched ELF."""
    return hashlib.sha256(rpi5_fixture_image(elf)).hexdigest()


def rpi5_fixture_image(elf):
    """The decoded file-backed provision image in the launched ELF."""
    data = elf.read_bytes()
    if data[:7] != b"\x7fELF\x02\x01\x01" or int.from_bytes(data[18:20], "little") != 183:
        raise ValueError("expected an AArch64 little-endian ELF64 image")
    symbol_name = "usb_provision_container"

    def readelf(argument):
        return subprocess.check_output(
            ["llvm-readelf-20", argument, "--wide", str(elf)],
            text=True, stderr=subprocess.STDOUT)

    symbols = symbol_records(readelf("--symbols"), (symbol_name,))
    if len(symbols) != 1 or symbols[0]["kind"] != "OBJECT":
        raise ValueError(f"expected exactly one {symbol_name} object")
    symbol = symbols[0]
    section = section_records(readelf("--sections")).get(symbol["section"])
    if section is None or section[0] != "PROGBITS":
        raise ValueError(f"{symbol_name} must be file-backed")
    _, address, offset, size = section
    relative = symbol["address"] - address
    start = offset + relative
    length = symbol["size"]
    if relative < 0 or length < 16 or relative + length > size or start + length > len(data):
        raise ValueError(f"{symbol_name} lies outside its file-backed section")
    container = data[start:start + length]
    extent = 6 * 1024 * 1024
    if int.from_bytes(container[12:16], "little") != extent // (
            lz4_image.BLOCK_SIZE * lz4_image.CHUNK_BLOCKS):
        raise ValueError("expected the 6 MiB embedded ext2 fixture")
    return lz4_image.unpack(container)


def matched_reference(args, reference, takibi_capture, fixture_digest=None):
    """Withhold a reference when Takibi's actual run cannot match."""
    if not isinstance(reference, dict):
        return reference
    problem = workload_invocation_problem(args, takibi_capture, "Takibi")
    if problem:
        return problem
    if args.platform == "rpi5":
        if fixture_digest is None:
            return "Takibi embedded fixture SHA-256 is unavailable from the launched ELF"
        if fixture_digest != reference["__fixture_sha256__"]:
            return ("Takibi embedded fixture SHA-256 differs from Linux's verified "
                    "pristine fixture SHA-256; prepare Linux from the launched Takibi fixture")
    return reference


def reference_for(args, artifact_dir, stall_seconds, image):
    """Run the automatic Linux reference where available."""
    if args.platform == "qemu":
        return run_reference_qemu(args, artifact_dir, stall_seconds, image)
    return ("the board has not run this load under Raspberry Pi OS; pass its "
            "output with --linux-transcript")


def phase_parts(entry):
    parts = [f"status={entry['status']}"]
    if entry.get("skipped"):
        parts.append("SKIPPED")
    if "host_seconds" in entry:
        parts.append(f"host-seconds={entry['host_seconds']:.2f}")
    if "bogo_ops" in entry:
        parts += [f"bogo-ops={entry['bogo_ops']}",
                  f"ops/s-real={entry['ops_per_real_second']:.2f}",
                  f"ops/s-cpu={entry['ops_per_cpu_second']:.2f}"]
    if "reported_seconds" in entry:
        parts.append(f"reported-seconds={entry['reported_seconds']:.3f}")
    return parts


SERIES_NAME = "docs/LOAD_SERIES.md"
SERIES_PROGRAMS = {
    "xargs": "BusyBox xargs -P 4",
    "fork": "stress-ng --fork 4",
    "exec": "stress-ng --exec 4",
    "pipe": "stress-ng --pipe 4",
    "hackbench": "hackbench -P -p -g 4",
}
SERIES_ROWS = (
    ("status", "status", "{}"),
    ("wall s (host clock)", "host_seconds", "{:.2f}"),
    ("bogo-ops", "bogo_ops", "{}"),
    ("ops/s real", "ops_per_real_second", "{:.2f}"),
    ("ops/s usr+sys", "ops_per_cpu_second", "{:.2f}"),
    ("reported s", "reported_seconds", "{:.3f}"),
)


def git_head():
    return subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=REPO_ROOT,
                          capture_output=True, text=True).stdout.strip()


def kernel_revision(args):
    if args.kernel_revision:
        return args.kernel_revision
    # An ELF from elsewhere is not this checkout's; the production roots
    # make builds in kernel/build here (#1799) are.
    override = os.environ.get("KERNEL_QEMU_SHELL_ELF" if args.platform == "qemu"
                              else "KERNEL_RPI5_SHELL_ELF")
    if override and not Path(os.path.realpath(override)).is_relative_to(
            Path(os.path.realpath(REPO_ROOT)) / "kernel" / "build"):
        return "unrecorded (ELF override)"
    return git_head() or "unrecorded"


def series_cell(entry, key, form):
    if entry is None:
        return "not run"
    if key == "status" and entry.get("skipped"):
        return f"{entry['status']} (skipped)"
    return form.format(entry[key]) if key in entry else "-"


def series_section(date, platform, head, args, record, reference, failure,
                   kernel_identity=None, fixture_digest=None, conditions=None):
    """One sample as one table per program, Takibi beside Linux (#1158)."""
    linux = reference if isinstance(reference, dict) else {}
    lines = [f"## {date} {platform}", "",
             f"Takibi commit {head}; sample {'FAILED: ' + failure if failure else 'clean'}.",
             "Linux: " + (linux.get("__kernel__", "kernel not printed") if linux
                          else f"no column ({reference})") + ".",
             f"Arguments: seconds={args.seconds} jobs={args.jobs} loops={args.loops}."]
    if "__problem__" in linux:
        lines.append(linux["__problem__"] + ".")
    if kernel_identity is not None:
        lines.append(f"Takibi ELF: {kernel_identity}.")
    if platform == "rpi5":
        lines.append(f"Takibi conditions: {conditions_text(conditions)}.")
        if linux:
            lines.append(f"Linux conditions: {conditions_text(linux.get('__conditions__'))}.")
    if fixture_digest is not None:
        lines.append(f"Takibi launch fixture SHA-256: {fixture_digest}.")
    lines.append("")
    for name in PHASES:
        lines += [f"### {SERIES_PROGRAMS[name]}", ""]
        lines += ["| | Takibi | Linux |", "| --- | ---: | ---: |"]
        for title, key, form in SERIES_ROWS:
            lines.append(f"| {title} | {series_cell(record.get(name), key, form)} "
                         f"| {series_cell(linux.get(name), key, form)} |")
        lines.append("")
    return "\n".join(lines) + "\n"


def kernel_elf_identity(boot_dir):
    """Describe the stable ELF handed to the platform launcher."""
    try:
        with open(os.path.join(boot_dir, "source"), encoding="utf-8") as handle:
            source = handle.read().removesuffix("\n")
        with open(os.path.join(boot_dir, "kernel.elf"), "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        return None
    return f"{os.path.relpath(source, REPO_ROOT)} sha256:{digest}"


def kernel_elf_source(boot_dir):
    """The repository ELF the launcher was handed, or None."""
    try:
        with open(os.path.join(boot_dir, "source"), encoding="utf-8") as handle:
            return handle.read().removesuffix("\n")
    except OSError:
        return None


# Boot lines that describe the measured peripherals (USB storage, network
# link), kept so a weekly record can show board drift (#1158). Anchored to
# the kernel's own peripheral message prefixes, so test lines that merely
# mention a link or storage ("ext2 create: ... unlink ok") are not captured.
ENVIRONMENT_LINE = re.compile(
    rb"^(?:usb msc: |usb ext2: |usb xhci: |rp1 usb\d*: |rp1 gem: link |rootfs: )"
    rb"[^\n]*$", re.MULTILINE)


def environment_lines(transcript_path, limit=12):
    """The first distinct peripheral lines of the boot transcript."""
    try:
        with open(transcript_path, "rb") as handle:
            text = handle.read().replace(b"\r", b"")
    except (OSError, TypeError):
        return []
    lines = []
    for match in ENVIRONMENT_LINE.finditer(text):
        line = match.group(0).decode("ascii", "replace").strip()[:160]
        if line and line not in lines and not line.startswith("load:"):
            lines.append(line)
        if len(lines) >= limit:
            break
    return lines


def write_sample_json(path, args, record, reference, failure, kernel_identity,
                      kernel_elf_path, revision, fixture_digest, unimpl, transcript_path=None,
                      conditions=None, fixture_files=None):
    """One sample, machine-readable, for scripts/perf_weekly.py (#1158)."""
    if isinstance(reference, dict):
        linux = {"kernel": reference.get("__kernel__"),
                 "problem": reference.get("__problem__"),
                 "conditions": reference.get("__conditions__"),
                 "phases": {name: entry for name, entry in reference.items()
                            if not name.startswith("__")}}
    else:
        linux = {"none": reference}
    sample = {"platform": args.platform, "phases": list(args.phases),
              "seconds": args.seconds, "jobs": args.jobs, "loops": args.loops,
              "failure": failure, "record": record, "linux": linux,
              "kernel_identity": kernel_identity,
              "kernel_elf": kernel_elf_path, "revision": revision,
              "fixture_sha256": fixture_digest,
              "fixture_files": fixture_files,
              "conditions": conditions,
              "unimpl": None if unimpl is None else [list(pair) for pair in unimpl],
              "environment_lines": environment_lines(transcript_path)}
    with open(path, "w", encoding="ascii") as handle:
        json.dump(sample, handle, sort_keys=True)
        handle.write("\n")


def report_lines(label, args, record, unimpl, reference, kernel_identity, revision,
                 fixture_digest=None, conditions=None):
    if args.platform == "qemu":
        smp = shell_vcpus()
        verdict = "times RECORDED, not judged"
    else:
        smp = "4 (board)"
        verdict = "board times; compare rates over samples, not one"
    lines = [f"{label} phases={','.join(args.phases)} "
             f"seconds={args.seconds} jobs={args.jobs} "
             f"loops={args.loops} smp={smp} ({verdict})"]
    lines.append(f"{label} kernel={kernel_identity}")
    lines.append(f"{label} kernel revision={revision}")
    if fixture_digest is not None:
        lines.append(f"{label} launch fixture sha256={fixture_digest}")
    if args.platform == "rpi5":
        lines.append(f"{label} conditions: {conditions_text(conditions)}")
    if isinstance(reference, str):
        lines.append(f"{label} linux reference: none ({reference})")
    elif reference is not None:
        lines.append(f"{label} linux reference: "
                     f"{reference.get('__kernel__', 'kernel not printed')} on this "
                     "machine -- a reference, never a verdict"
                     + (f"; {reference['__problem__']}"
                        if "__problem__" in reference else ""))
    for name in PHASES:
        column = ""
        if isinstance(reference, dict):
            ref = reference.get(name)
            column = (" | linux: " + " ".join(phase_parts(ref)) if ref
                      else " | linux: not reached")
        if name not in args.phases:
            continue
        entry = record.get(name)
        if entry is None:
            lines.append(f"{label} {name}: not reached{column}")
            continue
        lines.append(f"{label} {name}: " + " ".join(phase_parts(entry)) +
                     column)
    if unimpl is None:
        lines.append(f"{label} unimplemented syscalls: DDB gave no reading")
    else:
        lines.append(f"{label} unimplemented syscalls reached: " + (
            " ".join(f"nr={number}(first-pid={pid})" for number, pid in unimpl)
            or "none"))
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", choices=("qemu", "rpi5"), required=True)
    parser.add_argument("--seconds", type=int, default=10,
                        help="each stress-ng stressor's run")
    parser.add_argument("--jobs", type=int, default=64,
                        help="BusyBox xargs -P jobs")
    parser.add_argument("--loops", type=int, default=200,
                        help="hackbench loops")
    parser.add_argument("--phases", default="",
                        help="comma-separated phases, from: " +
                             ",".join(PHASES) + "; default: those the "
                             "platform can run today")
    parser.add_argument("--no-reference", action="store_true",
                        help="skip the Linux reference column")
    parser.add_argument("--linux-transcript", default="",
                        help="the same load.sh's output under Linux on this "
                             "machine, for the column a runner cannot produce "
                             "itself (the RPi5 under Raspberry Pi OS)")
    parser.add_argument("--linux-timing-log", default="",
                        help="host monotonic timestamps for the Linux transcript's phase markers")
    parser.add_argument("--kernel-revision", default="",
                        help="source commit of a separately built kernel ELF")
    parser.add_argument("--record", action="store_true",
                        help="append this sample's tables to " + SERIES_NAME)
    parser.add_argument("--json", default="",
                        help="also write this sample as one JSON object to "
                             "this path (scripts/perf_weekly.py, #1158)")
    parser.add_argument("--stall-seconds", type=int, default=0,
                        help="seconds without a load line that count as a "
                             "hang; 0 means 600, or three stressor runs plus "
                             "300 if longer (64 xargs jobs took 82 s on QEMU)")
    args = parser.parse_args()
    if args.kernel_revision and not re.fullmatch(r"[0-9a-fA-F]{7,64}", args.kernel_revision):
        parser.error("--kernel-revision must be a hexadecimal commit ID")
    if args.linux_timing_log and not args.linux_transcript:
        parser.error("--linux-timing-log requires --linux-transcript")
    args.phases = ([name for name in args.phases.split(",") if name] or
                   list(PHASES))
    if any(name not in PHASES for name in args.phases):
        parser.error("phases must come from " + ",".join(PHASES))
    if min(args.seconds, args.jobs, args.loops) <= 0 or args.stall_seconds < 0:
        parser.error("seconds, jobs and loops must be positive")
    stall_seconds = args.stall_seconds or max(600, 3 * args.seconds + 300)
    reference = None
    if args.linux_transcript and not args.no_reference:
        reference = import_reference(args)
        if isinstance(reference, str):
            parser.error(f"Linux reference: {reference}")
    # GitHub issue #719: hold the shell runner's vCPUs before any deadline
    # starts; the runner below finds them on its ancestor.
    if args.platform == "qemu":
        lease(shell_vcpus())
    churn.RESYNC_SECONDS = churn.RESYNC_SECONDS_BY_PLATFORM[args.platform]

    root = os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT",
                          os.path.join(REPO_ROOT, "_build"))
    artifact_dir = os.path.join(root, f"kernel-load-{args.platform}")
    os.makedirs(artifact_dir, exist_ok=True)
    transcript_path = os.path.join(artifact_dir, "load-transcript.log")
    report_path = os.path.join(artifact_dir, "load-report.txt")
    label = f"[kernel/{args.platform} load]"

    boot_dir = tempfile.TemporaryDirectory(prefix="takibi-load-boot-")
    image = None
    fixture_digest = None
    if args.platform == "qemu":
        source_image = os.environ.get("KERNEL_SHELL_EXT2_IMAGE",
                                      os.path.join(REPO_ROOT, "kernel/build/user/ext2-shell.img"))
        image = os.path.join(boot_dir.name, "ext2-shell.img")
        try:
            shutil.copyfile(source_image, image)
            fixture_digest = hashlib.sha256(Path(image).read_bytes()).hexdigest()
        except OSError as error:
            parser.exit(1, f"{label}: cannot snapshot the load fixture: {error}\n")
    revision = kernel_revision(args)
    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(REPO_ROOT)
        os.environ.pop("KERNEL_SHELL_TRANSCRIPT", None)
        os.environ["TAKIBI_LOAD_BOOT_DIR"] = boot_dir.name
        if args.platform == "qemu":
            os.environ["KERNEL_QEMU_SHELL_ARTIFACT_DIR"] = artifact_dir
            os.environ["KERNEL_SHELL_EXT2_IMAGE"] = image
            os.environ["KERNEL_QEMU_SHELL_SKIP_NETWORK"] = "1"
            os.execvp("bash", ["bash", "scripts/run_kernel_shell_qemu.sh"])
        # As run_kernel_churn.py: the board's shell runner, without the
        # host network peer, which needs sudo and this load does not use.
        os.environ["KERNEL_RPI5_SHELL_ARTIFACT_DIR"] = artifact_dir
        os.environ["KERNEL_RPI5_SHELL_NETWORK_PEER"] = "0"
        os.execvp("make", ["make", "-j1", "kernelsh-rpi5"])

    session = churn.Session(pid, terminal, await_log=transcript_path,
                            label=f"kernel/{args.platform} load")

    def stop(signum, frame):
        raise SystemExit(f"stopped by signal {signum}")
    signal.signal(signal.SIGTERM, stop)
    failure = None
    record = {}
    unimpl = None
    ready = None
    workload_capture = b""
    conditions = None
    capture_invocation = not args.no_reference and (
        reference is not None or args.platform == "qemu")
    try:
        ready = session.wait_for(
            lambda n: any(marker in n for marker in churn.READY_MARKERS),
            churn.BOOT_TIMEOUT_SECONDS[args.platform],
            await_name="shell readiness", renew_on_output=True)
        if ready is None:
            failure = (timed_out_waiting(session.transcript) or
                       "the shell never became ready" + session.last_wait_note)
        if failure is None:
            workload_start = len(session.normalized()) if capture_invocation else None
            if args.platform == "rpi5":
                probed = probe_conditions(session, fan_on=True)
                if probed is None or probed[0] != "on":
                    failure = ("the fan did not report on before the load: "
                               f"{probed!r} (#1666)")
                else:
                    conditions = {"fan": probed[0], "start_rpm": probed[1],
                                  "start_millidegrees": probed[2]}
                    clock = probe_clock(session)
                    if clock is not None:
                        conditions["start_clock"] = clock
        if failure is None:
            failure, record = run_load(session, args.seconds, args.jobs,
                                       args.loops, args.phases, stall_seconds)
            if args.platform == "rpi5" and failure is None:
                probed = probe_conditions(session, fan_on=False)
                if probed is not None:
                    conditions["fan_end"] = probed[0]
                    conditions["end_rpm"] = probed[1]
                    conditions["end_millidegrees"] = probed[2]
                    if "start_clock" in conditions:
                        conditions["end_clock"] = probe_clock(session)
                    failure = clock_problem(conditions)
            # Not after a hang or an oops, where no shell answers. The figures
            # stand either way, so a fan left on is said and fails nothing.
            if (conditions is not None and (failure is None or failure.startswith("verdict"))
                    and not return_fan_to_auto(session)):
                print("[kernel load] the fan was not given back to the temperature; "
                      "it runs until the next boot", flush=True)
            if workload_start is not None:
                workload_capture = session.normalized()[workload_start:]
        # The inventory is read after a failed phase too: a missing syscall
        # is the likeliest reason a program failed. Not after a hang or an
        # oops, where DDB has already been entered or cannot answer.
        if ready is not None and (failure is None or failure.startswith(
                ("verdict", "the shell prompt"))):
            unimpl = ddb_read_unimpl(session)
        try:
            session.send(b"\x1d")
        except OSError:
            pass
        deadline = time.monotonic() + EXIT_TIMEOUT_SECONDS
        # fixed-deadline: miniterm exit wait after the verdict, not a boot read (#1966)
        while time.monotonic() < deadline:
            readable, _, _ = select.select([terminal], [], [], 0.25)
            if readable:
                try:
                    data = os.read(terminal, 4096)
                except OSError:
                    data = b""
                session.transcript.extend(data)
            exited, _ = os.waitpid(pid, os.WNOHANG)
            if exited:
                pid = 0
                break
    finally:
        if pid:
            churn.terminate(pid)
        os.close(terminal)
        with open(transcript_path, "wb") as handle:
            handle.write(bytes(session.transcript))

    kernel_identity = kernel_elf_identity(boot_dir.name)
    kernel_elf_path = kernel_elf_source(boot_dir.name)
    if kernel_identity is None:
        kernel_identity = "unavailable"
        if failure is None:
            failure = "missing launched kernel ELF identity"

    # The reference runs after the guest is down, so the two never share
    # the host's CPUs.
    if reference is None and not args.no_reference:
        reference = reference_for(args, artifact_dir, stall_seconds, image)
    # The launched fixture's identity, whether or not Linux is compared: a
    # weekly record matches the stored reference by it (#1955).
    files = None
    fixture_problem = None
    try:
        if args.platform == "rpi5":
            fixture_image = rpi5_fixture_image(Path(boot_dir.name) / "kernel.elf")
            fixture_digest = hashlib.sha256(fixture_image).hexdigest()
        else:
            fixture_image = Path(image).read_bytes()
        files = fixture_files(fixture_image)
    except (OSError, ValueError, struct.error, subprocess.SubprocessError) as error:
        fixture_problem = f"cannot verify the launched Takibi embedded fixture: {error}"
    if isinstance(reference, dict):
        if args.platform == "rpi5" and fixture_digest is None:
            reference = fixture_problem
        reference = matched_reference(args, reference, workload_capture, fixture_digest)
        # An explicit supplied comparison is a request to match. The
        # automatic QEMU column may be unavailable without failing Takibi.
        if failure is None and args.linux_transcript and isinstance(reference, str):
            failure = reference
    if failure is None and "exec" in args.phases and isinstance(reference, dict):
        problem = exec_workload_problem(reference)
        if problem:
            failure = f"Linux reference: {problem}"
    boot_dir.cleanup()
    lines = report_lines(label, args, record, unimpl, reference, kernel_identity, revision,
                         fixture_digest, conditions)
    if args.record:
        section = series_section(
            datetime.date.today().isoformat(), args.platform, revision, args,
            record, reference, failure, kernel_identity, fixture_digest, conditions)
        with open(os.path.join(REPO_ROOT, SERIES_NAME), "a", encoding="ascii") as handle:
            handle.write(section)
        lines.append(f"{label} recorded in {SERIES_NAME}")
    if args.json:
        write_sample_json(args.json, args, record, reference, failure,
                          kernel_identity, kernel_elf_path, revision,
                          fixture_digest, unimpl, transcript_path, conditions,
                          fixture_files=files)
    with open(report_path, "w", encoding="ascii") as handle:
        handle.write("\n".join(lines) + "\n")
    for line in lines:
        print(line)
    shown = os.path.relpath(transcript_path, REPO_ROOT)
    if failure is not None:
        print(f"FAIL {label}: {failure}; transcript in {shown}",
              file=sys.stderr)
        return 1
    print(f"PASS {label}: {len(args.phases)} phases, every program exited 0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
