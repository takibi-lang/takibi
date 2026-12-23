#!/usr/bin/env python3
"""Exercise the existing RPi5 interactive shell launcher and HTTP profile."""

import hashlib
import json
import os
from pathlib import Path
import pty
import select
import signal
import sys
import time
import urllib.request

from await_timing import AwaitTiming
from run_kernel_churn import Session, FailureMarker, has_prompt, terminate
from measure_kernel_shell_tcp import measure_bulk
from typed_marker import typed_marker
from httpd_listener_poll import ListenerPoll, PS_POLLS, PS_POLL_SECONDS
import rpi5_postmortem
from run_kernel_shell_console import BREAK_HINT

ROOT = Path(__file__).resolve().parent.parent
LISTENER = b"persistent server: listener ready port=8080"
SHELL = b"interactive shell: uart blocked"
PS_DONE = b"__RPI5_SHELL_HTTP_PS__"
# BusyBox rewrites the document-root argument to '.' after changing directory.
# Count its command prefix, as the QEMU shell smoke does, including workers.
HTTPD = b"/bin/httpd -f -p 8080 -h"
BODY_MARKER = b"<h1>Takibi Kernel</h1>"
BULK_DONE = b"__BULK_TCP_DONE__"
# Typed lines never contain the awaited marker (#857, scripts/typed_marker.py).
PS_LINE = b"ps; echo " + typed_marker(PS_DONE) + b"\n"
BULK_LINE = b"echo " + typed_marker(BULK_DONE) + b"\n"
# GitHub issue #1827: the fan check. Each poll turns the fan on (or off) and
# reads /proc/takibi/fan_rpm, which counts FAN_TACH for half a second. The
# fan may take tens of seconds to start after boot (maintainer, #1666) and
# coasts for some seconds after off, so each state is polled until it holds,
# FAN_POLLS times FAN_POLL_SECONDS apart. At most one tach edge in the window
# (60 rpm) is "stopped"; anything above it is "spinning".
FAN_DONE = b"__RPI5_FAN_RPM__"
# GitHub issue #2322: the temperature decides at boot and again after `auto`.
FAN_MODE_DONE = b"__RPI5_FAN_MODE__"
FAN_MODE_LINE = (b"cat /proc/takibi/fan; echo " + typed_marker(FAN_MODE_DONE) + b"\n")
FAN_AUTO_LINE = b"echo auto > /proc/takibi/fan; " + FAN_MODE_LINE
FAN_POLLS = 31
FAN_POLL_SECONDS = 2
FAN_STOPPED_RPM = 60
# GitHub issue #1920/#1926: bounded ps polling lives in httpd_listener_poll.
BOOT_SECONDS = 180
COMMAND_SECONDS = 20
EXIT_SECONDS = 15
# The console prints this once miniterm owns the UART, after the SWD load:
# from then on Ctrl-T b is the BREAK path (scripts/run_kernel_shell_console.py).
CONSOLE_UP = BREAK_HINT.encode("ascii")


def shell_ready(text):
    return LISTENER in text and SHELL in text and has_prompt(text)


def process_snapshot(text):
    marker = b"\n" + PS_DONE + b"\n"
    if marker not in text:
        return None
    snapshot, following = text.split(marker, 1)
    if not has_prompt(b"\n" + following):
        return None
    processes = [line for line in snapshot.splitlines() if HTTPD in line]
    return snapshot, len(processes)


def await_one_listener(session, directory, phase):
    """Fresh ps snapshots until only the listener remains (#1920)."""
    poll = ListenerPoll()
    while True:
        if poll.taken:
            time.sleep(PS_POLL_SECONDS)
        start = len(session.normalized())
        session.send(PS_LINE)
        snapshot, count = await_console(session, directory, phase, COMMAND_SECONDS,
                                        lambda text: process_snapshot(text[start:]), start)
        if poll.record(count):
            return snapshot


def fan_line(state):
    return (b"echo " + state + b" > /proc/takibi/fan; cat /proc/takibi/fan_rpm; echo " +
            typed_marker(FAN_DONE) + b"\n")


def fan_reading(text):
    """(rpm,) from the line before the fan poll's marker, or None before it."""
    marker = b"\n" + FAN_DONE + b"\n"
    if marker not in text:
        return None
    before = text.split(marker, 1)[0].rsplit(b"\n", 1)[-1].strip()
    if not before.isdigit():
        raise RuntimeError(f"/proc/takibi/fan_rpm read {before!r}, not a speed")
    return (int(before),)


def check_fan_mode(session, directory, note_phase, phase, line):
    """The node says the temperature decides: "auto on" or "auto off"."""
    note_phase(phase)
    print(f"[kernel/rpi5 shell smoke] {phase}", flush=True)
    marker = b"\n" + FAN_MODE_DONE + b"\n"
    start = len(session.normalized())
    session.send(line)
    await_console(session, directory, phase, COMMAND_SECONDS,
                  lambda text: marker in text[start:], start)
    said = session.normalized()[start:].split(marker, 1)[0].rsplit(b"\n", 1)[-1].strip()
    if said not in (b"auto on", b"auto off"):
        raise RuntimeError(f"{phase}: /proc/takibi/fan read {said!r}, not automatic")


def check_fan(session, directory, note_phase):
    """GitHub issue #1827: the tach shows the fan spinning after on, stopped after off."""
    readings = []
    for state, holds in ((b"on", lambda rpm: rpm > FAN_STOPPED_RPM),
                         (b"off", lambda rpm: rpm <= FAN_STOPPED_RPM)):
        phase = "fan-" + state.decode()
        note_phase(phase)
        print(f"[kernel/rpi5 shell smoke] {phase}", flush=True)
        for poll in range(FAN_POLLS):
            if poll:
                time.sleep(FAN_POLL_SECONDS)
            start = len(session.normalized())
            session.send(fan_line(state))
            (rpm,) = await_console(session, directory, phase, COMMAND_SECONDS,
                                   lambda text: fan_reading(text[start:]), start)
            readings.append(f"{phase} {rpm}")
            if holds(rpm):
                break
        else:
            (directory / "fan-rpm.log").write_text("\n".join(readings) + "\n")
            raise RuntimeError(f"fan {state.decode()}: rpm did not hold within "
                               f"{FAN_POLLS} polls: {readings[-3:]}")
    (directory / "fan-rpm.log").write_text("\n".join(readings) + "\n")


def fetch_index(url, directory, number):
    # The board is on a direct local link, independent of host proxy settings.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=15) as response:
        body = response.read(65537)
        (directory / f"http-{number}.body").write_bytes(body)
        (directory / f"http-{number}.headers").write_text(str(response.headers))
        if response.status != 200:
            raise RuntimeError(f"HTTP request {number} returned {response.status}")
        if response.headers.get_content_type() != "text/html":
            raise RuntimeError(f"HTTP request {number} did not return text/html")
        if len(body) > 65536 or BODY_MARKER not in body:
            raise RuntimeError(f"HTTP request {number} missed the bounded index body")


def await_console(session, directory, phase, seconds, predicate, watch_from=None):
    started = time.monotonic()
    timing = AwaitTiming(str(directory / f"await-{phase}.jsonl"), started,
                         seconds, [], [], label="kernel/rpi5 shell smoke",
                         origin=f"{phase} start", milestones=(phase,))
    try:
        answer = session.wait_for(predicate, seconds, watch_from=watch_from)
        if isinstance(answer, FailureMarker):
            raise RuntimeError(f"kernel failure marker {answer.marker!r}")
        if answer is None:
            raise RuntimeError(f"console did not complete {phase} within {seconds}s")
        timing.record(phase, True, time.monotonic())
        return answer
    finally:
        timing.finish(time.monotonic())


def run(session, directory, url, note_phase=lambda _phase: None, *, elf_sha256=None):
    phase = "shell-and-listener"
    note_phase(phase)
    print(f"[kernel/rpi5 shell smoke] {phase}", flush=True)
    await_console(session, directory, phase, BOOT_SECONDS, shell_ready)
    for number in (1, 2):
        phase = f"http-{number}"
        note_phase(phase)
        print(f"[kernel/rpi5 shell smoke] {phase}", flush=True)
        fetch_index(url, directory, number)
        phase = f"processes-after-http-{number}"
        note_phase(phase)
        print(f"[kernel/rpi5 shell smoke] {phase}", flush=True)
        snapshot = await_one_listener(session, directory, phase)
        (directory / f"ps-{number}.log").write_bytes(snapshot)
    check_fan_mode(session, directory, note_phase, "fan-boot-mode", FAN_MODE_LINE)
    check_fan(session, directory, note_phase)
    check_fan_mode(session, directory, note_phase, "fan-auto", FAN_AUTO_LINE)
    if os.environ.get("KERNEL_RPI5_SHELL_BULK_TCP") == "1":
        note_phase("bulk-tcp")
        measure_bulk(url, directory, ROOT, expected_elf_digest=elf_sha256)
        note_phase("prompt-after-bulk-tcp")
        start = len(session.normalized())
        session.send(BULK_LINE)
        await_console(session, directory, "prompt-after-bulk-tcp", COMMAND_SECONDS,
                      lambda text: b"\n" + BULK_DONE + b"\n" in text[start:] and
                      has_prompt(text[start:]), start)
    return "console-exit"


def postmortem(session, directory, elf, reason):
    """GitHub issue #872: #869's SWD snapshot and DDB walk through miniterm."""
    if CONSOLE_UP not in session.transcript:
        return None

    def read():
        readable, _, _ = select.select([session.terminal], [], [], 0.25)
        if not readable:
            return b""
        try:
            data = os.read(session.terminal, 4096)
        except OSError:
            return b""
        session.transcript.extend(data)
        return data

    return rpi5_postmortem.collect(elf, directory, reason,
                                   send_break=lambda: session.send(b"\x14b"),
                                   write=session.send, read=read)


def main():
    default_directory = Path(os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT", ROOT / "_build")) / "kernel-shell-smoke-rpi5"
    directory = Path(os.environ.get("KERNEL_RPI5_SHELL_SMOKE_ARTIFACT_DIR", default_directory)).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    # The shell launcher truncates its own UART capture. Remove only this
    # driver's previous results so a failed attempt cannot retain old verdicts.
    for pattern in ("http-*", "bulk-*", "ps-*.log", "fan-rpm.log", "await-*.jsonl", "result.json",
                    "uart-transcript.log", "network-peer.log", "terminal.log",
                    "ddb-postmortem.log", "swd-snapshot.log"):
        for path in directory.glob(pattern):
            path.unlink()
    elf = ROOT / "kernel/build/rpi5/kernel-shell.elf"
    digest = hashlib.sha256(elf.read_bytes()).hexdigest()
    subnet = os.environ.get("ETH_TEST_SUBNET", "192.168.20")
    url = f"http://{subnet}.2:8080/"
    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(ROOT)
        os.environ.pop("KERNEL_SHELL_TRANSCRIPT", None)
        os.environ["KERNEL_RPI5_SHELL_ARTIFACT_DIR"] = str(directory)
        os.environ["KERNEL_RPI5_SHELL_NETWORK_PEER"] = "1"
        os.execvp("bash", ["bash", "scripts/run_kernel_shell_rpi5.sh"])
    session = Session(pid, terminal)
    started = time.monotonic()
    result = {"status": "FAIL", "phase": "shell-and-listener", "url": url,
              "elf": str(elf), "elf_sha256": digest}

    def stop(signum, _frame):
        raise RuntimeError(f"stopped by signal {signum}")

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        # Save the current phase even when a callback raises or a wait expires.
        def note_phase(phase):
            result["phase"] = phase
        run(session, directory, url, note_phase, elf_sha256=digest)
        result["phase"] = "console-exit"
        session.send(b"\x1d")
        deadline = time.monotonic() + EXIT_SECONDS
        while time.monotonic() < deadline:
            exited, status = os.waitpid(pid, os.WNOHANG)
            if exited:
                if status != 0:
                    raise RuntimeError(f"shell launcher exited with wait status {status}")
                result["status"] = "PASS"
                print("PASS kernel/rpi5 shell smoke: two HTTP responses and one listener after each; "
                      "fan automatic at boot and after auto, spinning after on, stopped after off", flush=True)
                return 0
            time.sleep(0.1)
        raise RuntimeError("Ctrl-] did not exit the shell launcher within 15s")
    except (OSError, RuntimeError) as error:
        result["error"] = str(error)
        result["postmortem"] = postmortem(session, directory, elf, str(error))
        if result["postmortem"]:
            print(f"[kernel/rpi5 shell smoke] {result['postmortem']}", file=sys.stderr)
        print(f"FAIL kernel/rpi5 shell smoke at {result['phase']}: {error}; artifacts: {directory}", file=sys.stderr)
        return 1
    finally:
        terminate(pid)
        os.close(terminal)
        (directory / "terminal.log").write_bytes(session.transcript)
        result["elapsed_seconds"] = time.monotonic() - started
        (directory / "result.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    sys.exit(main())
