#!/usr/bin/env python3
"""Controls of scripts/run_kernel_load.py's reading of a load transcript.

GitHub issue #1178: stress-ng exits 0 when it skips a stressor, so a skipped
phase read as a pass. #1158: one table per program, Takibi beside Linux, and a
Linux column read from a transcript carries no wall time.
"""

import argparse
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import shutil
import struct
import sys
import tempfile
from unittest.mock import patch

import lz4_image
from pass_line import report_pass
import run_kernel_load
from run_kernel_load import (kernel_elf_identity, read_reference_text,
                             report_lines, series_section, PHASES)

# A str: the log-expectation check reads bytes literals as lines to wait for.
SKIPPING = ("\nload: linux-kernel 6.12.0\nload: begin exec\n"
            "stress-ng: info:  [12] skipped: 4: exec (4)\n"
            "load: end exec status=0\n"
            "load: begin fork\n"
            "stress-ng: info:  [13] skipped: 0\n"
            "stress-ng: metrc: [13] fork 100 10.00 1.00 2.00 10.00 33.33\n"
            "load: end fork status=0\n").encode("ascii")


AUTO_ARGS = "load: args seconds=1 jobs=2 loops=3 phases=fork pipe\n"
AUTO_FORK = "load: begin fork\nload: end fork status=0\n"
AUTO_PIPE = "load: begin pipe\nload: end pipe status=0\n"
AUTO_MATCH = AUTO_ARGS + AUTO_FORK + AUTO_PIPE


def check_automatic_comparison():
    captures = (
        (AUTO_MATCH, None),
        (AUTO_FORK + AUTO_PIPE, "one workload argument line"),
        (AUTO_MATCH.replace("jobs=2", "jobs=9"), "arguments differ"),
        (AUTO_ARGS + AUTO_PIPE + AUTO_FORK, "expected execution order"),
    )
    args = argparse.Namespace(seconds=1, jobs=2, loops=3, phases=["fork", "pipe"])

    # Drive the actual Linux auto-capture parser through mocked reads.
    with tempfile.TemporaryDirectory() as tmp:
        fixture = str(Path(tmp) / "fixture.img")
        for transcript, diagnostic in captures:
            with (patch.object(run_kernel_load.subprocess, "run"),
                  patch.object(run_kernel_load.subprocess, "Popen"),
                  patch.object(run_kernel_load.select, "select", return_value=([0], [], [])),
                  patch.object(run_kernel_load.os, "read",
                               side_effect=[transcript.encode("ascii"), b""]),
                  patch.object(run_kernel_load, "shell_vcpus", return_value=3)):
                reference = run_kernel_load.run_reference_qemu(args, tmp, 1, fixture)
            if diagnostic:
                if not isinstance(reference, str) or diagnostic not in reference:
                    sys.exit(f"FAIL automatic Linux invocation: accepted {transcript!r}: {reference!r}")
            elif not isinstance(reference, dict) or not all(phase in reference for phase in args.phases):
                sys.exit(f"FAIL automatic Linux invocation: rejected matching capture: {reference!r}")

    # Enter the real runner main against a scripted Takibi session. Return
    # the same inert record the matching Linux transcript produced above.
    reference = read_reference_text(AUTO_MATCH.encode("ascii"))
    cases = [(transcript, reference, False, diagnostic) for transcript, diagnostic in captures]
    cases.extend((
        (AUTO_MATCH, "optional Linux reference unavailable", False, "optional Linux reference unavailable"),
        ("", reference, True, None),
    ))
    with tempfile.TemporaryDirectory() as tmp:
        fixture = Path(tmp) / "fixture.img"
        fixture.write_bytes(b"inert fixture")
        cmd = ["run_kernel_load.py", "--platform", "qemu",
               "--seconds", "1", "--jobs", "2", "--loops", "3", "--phases", "fork,pipe"]
        for transcript, linux, unpaired, diagnostic in cases:
            cli = cmd + (["--no-reference"] if unpaired else [])
            # A stale argument/phase line before the automatic workload
            # must be excluded, even when the current workload is absent.
            session = FakeLoadSession(AUTO_MATCH)

            def load(guest, *_configuration):
                guest.transcript.extend(transcript.encode("ascii"))
                return None, reference

            terminal = os.open(os.devnull, os.O_RDONLY)
            output = io.StringIO()
            with (patch.object(sys, "argv", cli),
                  patch.dict(os.environ, {"KERNEL_SHELL_EXT2_IMAGE": str(fixture),
                                          "TAKIBI_LANE_ARTIFACT_ROOT": tmp}),
                  patch.object(run_kernel_load, "lease"),
                  patch.object(run_kernel_load, "shell_vcpus", return_value=3),
                  patch.object(run_kernel_load, "kernel_revision", return_value="abcdef1"),
                  patch.object(run_kernel_load, "kernel_elf_identity", return_value="fixture identity"),
                  patch.object(run_kernel_load.pty, "fork", return_value=(100, terminal)),
                  patch.object(run_kernel_load.churn, "Session", return_value=session),
                  patch.object(run_kernel_load, "run_load", side_effect=load),
                  patch.object(run_kernel_load, "ddb_read_unimpl", return_value=[]),
                  patch.object(run_kernel_load.signal, "signal"),
                  patch.object(run_kernel_load.select, "select", return_value=([], [], [])),
                  patch.object(run_kernel_load.os, "waitpid", return_value=(100, 0)),
                  patch.object(run_kernel_load, "reference_for", return_value=linux) as load_linux,
                  redirect_stdout(output)):
                status = run_kernel_load.main()
            report = output.getvalue()
            paired = not unpaired and diagnostic is None
            if status != 0 or (" | linux: status=0" in report) != paired:
                sys.exit(f"FAIL automatic Takibi invocation: wrong result for {transcript!r}: {report}")
            if diagnostic and ("linux reference: none" not in report or diagnostic not in report):
                sys.exit(f"FAIL automatic Takibi invocation: missing unavailable reason: {report}")
            if unpaired:
                load_linux.assert_not_called()
            else:
                load_linux.assert_called_once()


FIXTURES = Path(__file__).resolve().parent / "fixtures"


class FixtureUartSession:
    """Answers the typed fan probe with a recorded RPi5 UART log (#1851)."""
    def __init__(self, fixture, expected_command):
        self.transcript = bytearray(b"/ # ")
        self.fixture = (FIXTURES / fixture).read_bytes()
        self.expected = expected_command
        self.sent = []

    def normalized(self):
        return bytes(self.transcript)

    def wait_for(self, predicate, *_arguments, **_options):
        return True if predicate(self.normalized()) else None

    def send(self, data):
        self.sent.append(data)
        if data == self.expected:
            # The log starts with the prompt already in the transcript.
            self.transcript += self.fixture[len(b"/ # "):]


def check_fan_probe_fixtures():
    """probe_conditions reads fan, fan_rpm and thermal from real-shaped logs."""
    on_command = (run_kernel_load.FAN_ON_COMMAND + "; " +
                  run_kernel_load.CONDITION_PROBE + "\n").encode("ascii")
    end_command = (run_kernel_load.CONDITION_PROBE + "\n").encode("ascii")
    cases = (("run_kernel_load_fan_probe_on.txt", True, on_command, ("on", 2460, 41250)),
             ("run_kernel_load_fan_probe_end.txt", False, end_command, ("on", 2412, 60000)),
             ("run_kernel_load_fan_probe_no_rpm_node.txt", True, on_command, None))
    for fixture, fan_on, command, expected in cases:
        session = FixtureUartSession(fixture, command)
        with patch.object(run_kernel_load.churn, "shell_resync", return_value=True):
            got = run_kernel_load.probe_conditions(session, fan_on=fan_on)
        if session.sent != [command] or got != expected:
            sys.exit(f"FAIL run-kernel-load-controls: {fixture} read as {got!r}, "
                     f"not {expected!r} (#1851)")


def check_fan_return():
    """GitHub issue #2322: only the kernel's own word that the temperature
    decides again counts; the typed command and a manual state do not."""
    command = run_kernel_load.FAN_AUTO_COMMAND.encode("ascii") + b"\n"
    for answer, expected in ((b"auto on", True), (b"auto off", True), (b"on", False),
                             (b"off", False), (b"none", False), (None, False)):
        session = FixtureUartSession("run_kernel_load_fan_probe_on.txt", command)
        session.fixture = b"/ # " + command + (
            b"" if answer is None else answer + run_kernel_load.FAN_AUTO_END + b" # ")
        with patch.object(run_kernel_load.churn, "shell_resync", return_value=True):
            got = run_kernel_load.return_fan_to_auto(session)
        if got is not expected:
            sys.exit(f"FAIL run-kernel-load-controls: fan answer {answer!r} read as "
                     f"{got!r} (#2322)")


def check_silent_probe_walks_ddb():
    """GitHub issue #1948: an unanswered fan/thermal probe (the #1943 silence)
    walks DDB's views once; an answered probe never does."""
    on_command = (run_kernel_load.FAN_ON_COMMAND + "; " +
                  run_kernel_load.CONDITION_PROBE + "\n").encode("ascii")
    for fixture, command, walks in (
            ("run_kernel_load_fan_probe_on.txt", b"never sent", 1),
            ("run_kernel_load_fan_probe_on.txt", on_command, 0),
            ("run_kernel_load_fan_probe_no_rpm_node.txt", on_command, 0)):
        session = FixtureUartSession(fixture, command)
        with (patch.object(run_kernel_load.churn, "shell_resync", return_value=True),
              patch.object(run_kernel_load.churn, "ddb_walk_hang") as walk):
            run_kernel_load.probe_conditions(session, fan_on=True)
        if walk.call_count != walks:
            sys.exit(f"FAIL run-kernel-load-controls: {fixture} probe walked DDB "
                     f"{walk.call_count} times, not {walks} (#1948)")


class FakeLoadSession:
    def __init__(self, startup):
        self.transcript = bytearray(startup.encode("ascii"))

    def normalized(self):
        return bytes(self.transcript)

    def wait_for(self, *_arguments, **_options):
        return True

    def send(self, _data):
        pass


def main():
    check_automatic_comparison()
    exec_failed = ("\nload: begin exec\n"
                   "stress-ng: fail:  [10] exec: child open on /dev/zero failed\n"
                   "stress-ng: metrc: [7] exec 9 1.15 0.06 1.25 7.81 6.86\n"
                   "load: end exec status=0\n").encode("ascii")
    for transcript, rejected in ((exec_failed, True),
                                 (exec_failed.replace(exec_failed.splitlines()[2], b""), False),
                                 (exec_failed.replace(b"exec 9", b"exec 0").replace(
                                     exec_failed.splitlines()[2], b""), True)):
        problem = run_kernel_load.exec_workload_problem(read_reference_text(transcript))
        if bool(problem) != rejected:
            sys.exit("FAIL run-kernel-load-controls: exec verdict missed child failure or empty work")
    record = read_reference_text(SKIPPING)
    if not record["exec"].get("skipped"):
        sys.exit("FAIL run-kernel-load-controls: a skipped stressor read as run")
    if record["fork"].get("skipped"):
        sys.exit("FAIL run-kernel-load-controls: 'skipped: 0' read as a skip")
    if record["fork"].get("bogo_ops") != 100 or record["__kernel__"] != "6.12.0":
        sys.exit(f"FAIL run-kernel-load-controls: transcript misread: {record}")
    args = argparse.Namespace(seconds=1, jobs=2, loops=3, phases=["fork"], kernel_revision="")
    takibi = {"fork": {"status": 0, "host_seconds": 1.5}}
    text = series_section("2026-10-31", "qemu", "abc", args, takibi, record, None)
    for needed in ("## 2026-10-31 qemu", "| | Takibi | Linux |", "| status | 0 | 0 |",
                   "| wall s (host clock) | 1.50 | - |", "0 (skipped)", "6.12.0"):
        if needed not in text:
            sys.exit(f"FAIL run-kernel-load-controls: {needed!r} not in the table")
    if text.count("### ") != len(PHASES) or not text.isascii():
        sys.exit("FAIL run-kernel-load-controls: not one ASCII table per program")
    none = series_section("2026-10-31", "rpi5", "abc", args, takibi, "no run yet", "hung")
    if "no column (no run yet)" not in none or "FAILED: hung" not in none:
        sys.exit("FAIL run-kernel-load-controls: a missing column or failure went unsaid")
    args_line = "load: args seconds=1 jobs=2 loops=3 phases=fork\n"
    board_text = ("\nload: linux-kernel 6.18.60-v8-16k+\n" + args_line +
                  "load: begin fork\nload: end fork status=0\n")
    extent = 6 * 1024 * 1024
    raw_digest = hashlib.sha256(bytes(extent)).hexdigest()
    disk_digest = "a" * 64
    receipt = (f"usb-root: disk prefix sha256={disk_digest} "
               f"pristine-fixture-sha256={raw_digest}\n")
    verified = f"usb-root: written pristine fixture sha256={raw_digest}\n"
    stale = f"usb-root: written pristine fixture sha256={disk_digest}\n"
    with tempfile.TemporaryDirectory() as tmp:
        transcript = Path(tmp) / "linux.log"
        timing = Path(tmp) / "timing.log"
        transcript.write_text(verified + receipt + board_text, encoding="ascii")
        timing.write_text("10.25 load: begin fork\r\n12.75 load: end fork status=0\r\n", encoding="ascii")
        imported = argparse.Namespace(linux_transcript=transcript, linux_timing_log=timing,
                                      seconds=1, jobs=2, loops=3, phases=["fork"], platform="rpi5")
        board = run_kernel_load.import_reference(imported)
        if board["fork"]["host_seconds"] != 2.5:
            sys.exit("FAIL run-kernel-load-controls: lost Linux host timing")
        actual = board_text.encode("ascii")
        if run_kernel_load.matched_reference(imported, board, actual, raw_digest) is not board:
            sys.exit("FAIL run-kernel-load-controls: rejected a matched Takibi capture")
        for digest, problem in ((None, "unavailable"), (disk_digest, "differs")):
            result = run_kernel_load.matched_reference(imported, board, actual, digest)
            if not isinstance(result, str) or problem not in result:
                sys.exit("FAIL run-kernel-load-controls: paired an unknown or different fixture")
        for preflight in ("", receipt, receipt + verified, verified + receipt * 2,
                          verified * 2 + receipt, stale + receipt):
            transcript.write_text(preflight + board_text, encoding="ascii")
            result = run_kernel_load.import_reference(imported)
            if not isinstance(result, str) or "verified usb-root" not in result:
                sys.exit("FAIL run-kernel-load-controls: accepted missing or ambiguous fixture evidence")
        # inspect, restore, inspect, then run in one boot, as on 2026-12-12.
        ident = "usb-root: /dev/sda 0781:5597 serial=x sectors=1 topology=/sys\n"
        session = (ident + receipt.replace(disk_digest, "b" * 64) + ident + verified +
                   ident + receipt + ident + verified + receipt)
        transcript.write_text(session + board_text, encoding="ascii")
        if not isinstance(run_kernel_load.import_reference(imported), dict):
            sys.exit("FAIL run-kernel-load-controls: refused a run preceded by inspect and restore")
        for run_part in (ident + receipt, ident + verified + receipt * 2, ident + stale + receipt):
            transcript.write_text(ident + verified + receipt + run_part + board_text,
                                  encoding="ascii")
            result = run_kernel_load.import_reference(imported)
            if not isinstance(result, str) or "verified usb-root" not in result:
                sys.exit("FAIL run-kernel-load-controls: an earlier command's receipt stood in for the run's")
        transcript.write_text(board_text, encoding="ascii")
        imported.platform = "qemu"
        if not isinstance(run_kernel_load.import_reference(imported), dict):
            sys.exit("FAIL run-kernel-load-controls: QEMU import required board evidence")
        imported.platform = "rpi5"
        transcript.write_text(verified + receipt + board_text, encoding="ascii")
        for captured in ("", board_text.replace(args_line, ""),
                         board_text.replace("jobs=2", "jobs=9"),
                         board_text.replace("begin fork", "begin pipe")):
            bad = run_kernel_load.matched_reference(imported, board, captured.encode("ascii"))
            if not isinstance(bad, str) or not bad.startswith("Takibi "):
                sys.exit("FAIL run-kernel-load-controls: paired a stale or differing Takibi capture")
        if run_kernel_load.matched_reference(imported, None, b"") is not None:
            sys.exit("FAIL run-kernel-load-controls: an unpaired run needs no argument capture")
        for invalid in ("10.00 load: begin pipe\n12.75 load: end fork status=0\n",
                        "13.00 load: begin fork\n12.75 load: end fork status=0\n",
                        "10.25 load: begin fork\n12.75 load: end fork status=1\n"):
            timing.write_text(invalid, encoding="ascii")
            incomplete = run_kernel_load.import_reference(imported)
            if ("host_seconds" in incomplete["fork"] or
                    "Linux timing unavailable" not in incomplete.get("__problem__", "")):
                sys.exit("FAIL run-kernel-load-controls: accepted invalid Linux host timing")
        for captured, expected_problem in (
                (board_text.replace(args_line, ""), "one workload argument line"),
                (board_text.replace(args_line, args_line * 2), "one workload argument line"),
                (board_text.replace("seconds=1", "seconds=2"), "arguments differ"),
                (board_text.replace("jobs=2", "jobs=3"), "arguments differ"),
                (board_text.replace("loops=3", "loops=4"), "arguments differ"),
                (board_text.replace("phases=fork", "phases=pipe"), "arguments differ"),
                (board_text.replace("begin fork", "begin pipe"), "expected execution order"),
                (board_text.replace("end fork status=0", ""), "expected execution order"),
                (board_text.replace(args_line, "") + args_line, "precede the first phase")):
            transcript.write_text(captured, encoding="ascii")
            result = run_kernel_load.import_reference(imported)
            if not isinstance(result, str) or expected_problem not in result:
                sys.exit(f"FAIL run-kernel-load-controls: accepted unpaired Linux input: {result}")
        transcript.write_text(board_text.replace(args_line, ""), encoding="ascii")
        cli = ["run_kernel_load.py", "--platform", "rpi5", "--phases", "fork",
               "--seconds", "1", "--jobs", "2", "--loops", "3",
               "--linux-transcript", str(transcript)]
        diagnostic = io.StringIO()
        with (patch.object(sys, "argv", cli), redirect_stderr(diagnostic),
              patch.object(run_kernel_load.pty, "fork") as boot):
            try:
                run_kernel_load.main()
            except SystemExit as error:
                if error.code != 2 or "one workload argument line" not in diagnostic.getvalue():
                    sys.exit("FAIL run-kernel-load-controls: missing preflight diagnostic")
            else:
                sys.exit("FAIL run-kernel-load-controls: invalid reference did not stop the runner")
            boot.assert_not_called()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        rel = "kernel/build/rpi5/kernel-shell.elf"
        shell = root / rel
        shell.parent.mkdir(parents=True)
        shell.write_bytes(b"shell ELF")
        boot = root / "boot"
        boot.mkdir()
        if kernel_elf_identity(boot) is not None:
            sys.exit("FAIL run-kernel-load-controls: an unlaunched ELF has an identity")
        shutil.copyfile(shell, boot / "kernel.elf")
        (boot / "source").write_text(f"{shell}\n", encoding="utf-8")
        shell.write_bytes(b"rebuilt shell ELF")
        elf = boot / "fixture.elf"
        header = bytearray(64)
        header[:7] = b"\x7fELF\x02\x01\x01"
        header[18:20] = (183).to_bytes(2, "little")
        chunks = extent // (lz4_image.BLOCK_SIZE * lz4_image.CHUNK_BLOCKS)
        container = (struct.pack("<4sIII", b"TKZ1", lz4_image.BLOCK_SIZE,
                                 lz4_image.CHUNK_BLOCKS, chunks) + bytes(12 * chunks))
        elf.write_bytes(header + container)
        symbol = f"1: 0000000000001000 {len(container)} OBJECT GLOBAL DEFAULT 2 usb_provision_container"
        section = f"[ 2] .rodata PROGBITS 00001000 000040 {len(container):x} 00 A 0 0 8"
        with patch.object(run_kernel_load.subprocess, "check_output",
                          side_effect=[symbol, section]):
            if run_kernel_load.rpi5_fixture_digest(elf) != raw_digest:
                sys.exit("FAIL run-kernel-load-controls: wrong decoded embedded fixture")
        for readelf in ([""], [symbol, section.replace("PROGBITS", "NOBITS")]):
            with patch.object(run_kernel_load.subprocess, "check_output", side_effect=readelf):
                try:
                    run_kernel_load.rpi5_fixture_digest(elf)
                except ValueError:
                    pass
                else:
                    sys.exit("FAIL run-kernel-load-controls: accepted missing embedded fixture")
        with patch.object(run_kernel_load, "REPO_ROOT", tmp):
            identity = kernel_elf_identity(boot)
    digest = hashlib.sha256(b"shell ELF").hexdigest()
    if identity != f"{rel} sha256:{digest}":
        sys.exit(f"FAIL run-kernel-load-controls: wrong launched ELF: {identity}")
    args.platform = "qemu"
    with (patch.dict(run_kernel_load.os.environ, {"KERNEL_QEMU_SHELL_ELF": "/external.elf"}),
          patch.object(run_kernel_load, "git_head", return_value="abcdef1")):
        if run_kernel_load.kernel_revision(args) != "unrecorded (ELF override)":
            sys.exit("FAIL run-kernel-load-controls: override attributed to runner checkout")
    # #1799: the load boots the production roots this checkout builds; their
    # override is this checkout's revision, on both platforms.
    for platform, variable, elf in (
            ("qemu", "KERNEL_QEMU_SHELL_ELF", "kernel/build/qemu/kernel-production.elf"),
            ("rpi5", "KERNEL_RPI5_SHELL_ELF", "kernel/build/rpi5/kernel-production-shell.elf")):
        args.platform = platform
        with (patch.dict(run_kernel_load.os.environ,
                         {variable: os.path.join(run_kernel_load.REPO_ROOT, elf)}),
              patch.object(run_kernel_load, "git_head", return_value="abcdef1")):
            if run_kernel_load.kernel_revision(args) != "abcdef1":
                sys.exit(f"FAIL run-kernel-load-controls: {platform} production ELF not "
                         "attributed to this checkout")
    args.platform = "qemu"
    with (patch.dict(run_kernel_load.os.environ, {"KERNEL_QEMU_SHELL_ELF": "/external.elf"}),
          patch.object(run_kernel_load, "git_head", return_value="abcdef1")):
        args.kernel_revision = "0123456"
        if run_kernel_load.kernel_revision(args) != "0123456":
            sys.exit("FAIL run-kernel-load-controls: explicit revision ignored")
        args.kernel_revision = ""
    with (tempfile.TemporaryDirectory() as tmp,
          patch.object(run_kernel_load.subprocess, "run") as build,
          patch.object(run_kernel_load.subprocess, "Popen") as launch,
          patch.object(run_kernel_load.select, "select", return_value=([0], [], [])),
          patch.object(run_kernel_load.os, "read", return_value=b""),
          patch.object(run_kernel_load, "shell_vcpus", return_value=3)):
        fixture = str(Path(tmp) / "fixture.img")
        run_kernel_load.run_reference_qemu(args, tmp, 1, fixture)
        command = launch.call_args.args[0]
        append = command[command.index("-append") + 1]
        if (command[command.index("-smp") + 1] != "3" or
                append.split(" -- ", 1)[1] != "1 2 3 fork" or
                build.call_args.args[0][2] != fixture):
            sys.exit("FAIL run-kernel-load-controls: mismatched Linux guest arguments")
    with patch.object(run_kernel_load, "shell_vcpus", return_value=4):
        qemu_report = report_lines("guest", args, takibi, [], None, identity, "abcdef1", raw_digest)
    if "smp=4 " not in qemu_report[0] or f"guest launch fixture sha256={raw_digest}" not in qemu_report:
        sys.exit("FAIL run-kernel-load-controls: missing QEMU guest CPU count")
    args.platform = "rpi5"
    text_report = "\n".join(report_lines("board", args, takibi, [], board, identity, "abcdef1"))
    board_series = series_section("2026-10-31", "rpi5", "abc", args,
                                  takibi, board, None, identity)
    if "| wall s (host clock) | 1.50 | 2.50 |" not in board_series:
        sys.exit("FAIL run-kernel-load-controls: missing Linux duration in recorded table")
    bad_series = series_section("2026-10-31", "rpi5", "abc", args,
                                 takibi, incomplete, None, identity)
    if "Linux timing unavailable" not in bad_series:
        sys.exit("FAIL run-kernel-load-controls: omitted invalid timing receipt")
    for output in (text_report, board_series):
        if identity not in output or "6.18.60-v8-16k+" not in output:
            sys.exit("FAIL run-kernel-load-controls: missing board kernel identity")
    # GitHub issue #1666: the fan and thermal probe reads its last two lines,
    # and an rpi5 sample says its conditions, even when nothing was recorded.
    # GitHub issue #1851: fan_rpm sits between them, a speed or "none".
    parse = run_kernel_load.parse_conditions
    if (parse(["cat ...", "on", "2460", "52350"]) != ("on", 2460, 52350) or
            parse(["off", "0", "-1200"]) != ("off", 0, -1200) or
            parse(["none", "none", "none"]) != ("none", None, None) or
            parse(["on", "2400", "invalid"]) != ("on", 2400, None) or
            parse(["on", "52350"]) is not None or
            parse(["on", "sh: cat: EIO", "52350"]) is not None or
            parse(["on", "-5", "52350"]) is not None or
            parse(["on", "2400", "52.3"]) is not None):
        sys.exit("FAIL run-kernel-load-controls: fan and thermal probe misread")
    check_fan_probe_fixtures()
    check_silent_probe_walks_ddb()
    measured = {"fan": "on", "start_millidegrees": 41250, "end_millidegrees": 60000}
    controlled = series_section("2026-10-31", "rpi5", "abc", args, takibi, board, None,
                                identity, None, measured)
    if ("Takibi conditions: fan on, temperature start 41.2 C, end 60.0 C." not in controlled
            or "Linux conditions: fan and temperature unrecorded." not in controlled
            or "Takibi conditions: fan and temperature unrecorded." not in board_series):
        sys.exit("FAIL run-kernel-load-controls: rpi5 run conditions went unsaid")
    turning = dict(measured, start_rpm=2460, end_rpm=None)
    if (run_kernel_load.conditions_text(turning) !=
            "fan on (2460 rpm at start, unknown at end), temperature start 41.2 C, end 60.0 C"):
        sys.exit("FAIL run-kernel-load-controls: the fan speed went unsaid (#1851)")
    # A resync may take its start at any byte of a prompt still arriving.
    notice = run_kernel_load.churn.LAUNCH_NOTICE + b"\r\n"
    for cut in range(notice.index(b"]") + 1, len(notice) + 1):
        session = run_kernel_load.churn.Session(0, 0)
        session.transcript += b"\r\n # " + notice[:cut]
        start = len(session.normalized())
        session.transcript += notice[cut:] + b"\r\n # "
        if not run_kernel_load.churn.has_prompt(session.normalized()[start:]):
            sys.exit(f"FAIL run-kernel-load-controls: the prompt after byte {cut} of "
                     "an arriving host notice was missed (#2322)")
    prompt = b"\r\n # " + run_kernel_load.churn.CURSOR_QUERY
    for cut in range(len(prompt) + 1):
        session = run_kernel_load.churn.Session(0, 0)
        session.transcript += b"done" + prompt[:cut]
        start = len(session.normalized())
        session.transcript += prompt[cut:] + prompt
        if not run_kernel_load.churn.has_prompt(session.normalized()[start:]):
            sys.exit(f"FAIL run-kernel-load-controls: the prompt after byte {cut} of "
                     "an arriving one was missed (#2322)")
    # The same for the kernel's own line about the fan.
    notice = run_kernel_load.churn.FAN_PREFIX + b"on at 60350 millidegrees, change 1\r\n"
    for cut in range(len(notice) + 1):
        session = run_kernel_load.churn.Session(0, 0)
        session.transcript += b"\r\n # " + notice[:cut]
        start = len(session.normalized())
        session.transcript += notice[cut:] + b"\r\n # "
        seen = session.normalized()
        if not run_kernel_load.churn.has_prompt(seen[start:]) or b"fan" in seen:
            sys.exit(f"FAIL run-kernel-load-controls: the prompt after byte {cut} of "
                     "an arriving fan line was missed (#2322)")
    check_fan_return()
    clock_line = ("set_hz=2400000000 measured_hz=2400023808 max_hz=2400000000 "
                  "millidegrees=47172 throttled=0x50000")
    clock = run_kernel_load.parse_clock("cat ...\n" + clock_line + "\n")
    if (clock != {"measured_hz": 2400023808, "throttled": 0x50000} or
            run_kernel_load.parse_clock("none") is not None or
            run_kernel_load.parse_clock("failed: timeout") != {"failed": "timeout"} or
            run_kernel_load.parse_clock("") is not None):
        sys.exit("FAIL run-kernel-load-controls: clock line misread (#2322)")
    fast, slow = ({"measured_hz": hz, "throttled": 0} for hz in (2400023808, 1500012800))
    lost = {"failed": "unavailable"}
    for start, end, bad in ((fast, dict(fast, measured_hz=2400037120), False),
                            (fast, slow, True), (fast, None, True), (fast, clock, True),
                            (lost, lost, True), (fast, lost, True)):
        told = run_kernel_load.clock_problem(dict(measured, start_clock=start, end_clock=end))
        if bool(told) != bad:
            sys.exit(f"FAIL run-kernel-load-controls: clock {start} then {end} read as "
                     f"{told!r} (#2322)")
    if run_kernel_load.clock_problem(measured) is not None:
        sys.exit("FAIL run-kernel-load-controls: a kernel without the clock node failed (#2322)")
    clocked = dict(measured, start_clock=clock, end_clock=None)
    if not run_kernel_load.conditions_text(clocked).endswith(
            ", end 60.0 C, clock start 2.40 GHz throttled=0x50000, end unknown"):
        sys.exit("FAIL run-kernel-load-controls: the clock went unsaid (#2322)")
    if "conditions" in text:
        sys.exit("FAIL run-kernel-load-controls: a QEMU table claims run conditions")
    report_pass("run-kernel-load-controls", "skips, Linux transcripts and series tables read as meant",
                tables=text.count("### "))


if __name__ == "__main__":
    main()
