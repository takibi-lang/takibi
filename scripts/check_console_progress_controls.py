#!/usr/bin/env python3
"""Run console driver waits under deterministic UART clocks."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
CASES = CaseCount()


class Clock:
    def __init__(self, events):
        self.now = 0.0
        self.events = sorted(events, key=lambda event: event[0])

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now = round(self.now + seconds, 8)
        while self.events and self.events[0][0] <= self.now:
            _, action = self.events.pop(0)
            action()


def reap_parse_cases():
    """#856: workload lines split the echoed reap command in the 2026-10-20
    land log; the parser must read only echo's own marker lines."""
    path = ROOT / "scripts/run_kernel_shell_qemu_smoketest.py"
    spec = importlib.util.spec_from_file_location("pty_reap_control", path)
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    count = driver.httpd_reap_count
    line = driver.HTTPD_REAP_LINE.rstrip(b"\n")
    assert driver.HTTPD_REAP_BEGIN not in line and driver.HTTPD_REAP_END not in line
    assert driver.COMMAND_RESULT not in driver.COMMAND_LINE
    begin = b"\n" + driver.HTTPD_REAP_BEGIN + b"\n"
    end = driver.HTTPD_REAP_END + b"\n"
    ps_one = (b"PID   USER     TIME  COMMAND\n    1 0         0:00 init\n"
              b"   12 0         0:00 /bin/httpd -f -p 8080 -h /www\n")
    zombie = ps_one + b"   31 0         0:00 /bin/httpd -f -p 8080 -h /www\n"
    # The land log's shape: a workload line split the echoed command, and
    # the old marker's tail landed alone on a line before ps ever ran.
    split = len(line) // 2
    interleaved = (b" # " + line[:split] +
                   b"inned httpd closed and shut down a connected socket\n" +
                   line[split:] + b"\n")
    for cut in range(len(line) + 1):
        CASES.note()
        echoed = b" # " + line[:cut] + b"\nworkload: pinned httpd read and wrote a connected socket on the secondary cpu\n" + line[cut:] + b"\n"
        assert count(echoed) is None, cut
    CASES.note()
    assert count(interleaved) is None
    CASES.note()
    assert count(interleaved + begin[1:] + ps_one) is None
    CASES.note()
    assert count(interleaved + begin[1:] + ps_one + end) == 1
    CASES.note()
    assert count(interleaved + begin[1:] + zombie + end) == 2
    CASES.note()
    assert count(interleaved + begin[1:] + b"workload: pinned httpd closed and shut down a connected socket on the secondary cpu\n" + zombie + end) == 2
    CASES.note()
    assert count(interleaved + begin[1:] + end) == 0
    CASES.note()
    # An httpd line outside the window (an earlier ps) is not counted.
    assert count(zombie + interleaved + begin[1:] + ps_one + end) == 1


def driver_poll_bound():
    sys.path.insert(0, str(ROOT / "scripts"))
    import httpd_listener_poll
    return httpd_listener_poll.PS_POLLS


def synced_file_cases():
    """#2376: what the shell lane says of a disk image, from planted debugfs
    answers: the whole file passes; a short, a wrong and a missing one do not."""
    path = ROOT / "scripts/run_kernel_shell_qemu_smoketest.py"
    spec = importlib.util.spec_from_file_location("pty_synced_control", path)
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    source = bytes(range(256)) * (driver.SYNCED_BYTES // 256 + 1)
    whole = source[:driver.SYNCED_BYTES]
    for copy, status, wanted in ((whole, 0, None), (whole[:1024], 0, "has 1024 bytes"),
                                 (b"", 0, "has 0 bytes"),
                                 (whole[:-1] + b"?", 0, "on the disk image after fsync"),
                                 (whole, 1, "debugfs could not read")):
        CASES.note()

        def run(command, **_options):
            wants_copy = driver.SYNCED_PATH in command[2]
            return SimpleNamespace(returncode=status if wants_copy else 0, stderr=b"",
                                   stdout=copy if wants_copy else source)

        with patch.object(driver, "subprocess", SimpleNamespace(run=run)):
            problem = driver.synced_file_problem("image")
        assert (problem is None) if wanted is None else (wanted in problem), problem


def pty_case(events, want_pass, ceiling=28.0, exit_delay=0.0, reap_counts=(1,), expected=None,
             reap_sent=None, ticks=None, answer_after=0.1, answer_with=None, synced=None):
    """ticks: host time -> each core's tick
    count (#2004), None when the monitor cannot be read. answer_after and
    answer_with are the command's delay and output, synced what the disk image
    has wrong (#2376)."""
    CASES.note()
    path = ROOT / "scripts/run_kernel_shell_qemu_smoketest.py"
    spec = importlib.util.spec_from_file_location("pty_progress_control", path)
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    queue, sent, closed = [], [], []
    clock = Clock([(at, lambda data=data: queue.append(data)) for at, data in events])
    done = False
    done_at = None
    reap_counts = list(reap_counts)
    reap_sent = [] if reap_sent is None else reap_sent

    def write(_fd, data):
        nonlocal done, done_at
        sent.append(data)
        if data == b"\x1d":
            done = True
            done_at = clock.now
            return len(data)
        if data == b"\x14b" or data == b"oops\n":
            answer = b"ddb> "
        elif data == b"continue\n":
            answer = b"ddb: continuing\n"
        elif data == driver.HTTPD_REAP_LINE:
            # GitHub issue #1926: successive ps answers; the last repeats.
            reap_sent.append(clock.now)
            workers = reap_counts.pop(0) if len(reap_counts) > 1 else reap_counts[0]
            answer = (b"\n" + driver.HTTPD_REAP_BEGIN + b"\n" +
                      b"1 /bin/httpd -f -p 8080 -h /\n" * workers +
                      driver.HTTPD_REAP_END + b"\n # ")
        elif data == driver.COMMAND_LINE:
            answer = answer_with or driver.COMMAND_OUTPUT
            clock.events.append((clock.now + answer_after, lambda: queue.append(answer)))
            clock.events.sort(key=lambda event: event[0])
            return len(data)
        else:
            answer = b"\nsystem stop: halt (all cores parked)\n"
        clock.events.append((clock.now + 0.1, lambda: queue.append(answer)))
        clock.events.sort(key=lambda event: event[0])
        return len(data)

    def select(_r, _w, _x, seconds):
        clock.sleep(seconds)
        return ([42] if queue else [], [], [])

    def fail(_pid, _transcript, message):
        raise RuntimeError(message)

    driver.time = clock
    driver.os = SimpleNamespace(environ={}, path=os.path, write=write,
                                makedirs=os.makedirs, unlink=os.unlink,
                                read=lambda *_: queue.pop(0),
                                waitpid=lambda *_: (123, 0) if done and
                                clock.now >= done_at + exit_delay else (0, 0),
                                WNOHANG=1, close=closed.append)
    driver.pty = SimpleNamespace(fork=lambda: (123, 42))
    driver.select = SimpleNamespace(select=select)
    driver.fail = fail
    driver.shell_vcpus = lambda: 4
    driver.tick_reader = lambda *_: lambda: ticks(clock.now) if ticks else None
    driver.START_TIMEOUT_SECONDS = 8.0
    driver.START_CEILING_SECONDS = ceiling
    driver.verify_http = lambda *_: None
    driver.synced_file_problem = lambda _image: synced
    driver.verify_uart_transcript = lambda *_: None
    driver.drain_terminal = lambda *_: None
    driver.shutil = SimpleNamespace(copyfile=lambda *_: None)
    status, output = True, io.StringIO()
    with patch.dict(os.environ, {}, clear=True), tempfile.TemporaryDirectory() as directory:
        driver.ARTIFACT_DIR = directory
        exit_path = Path(directory) / 'await-halt-exit.jsonl'
        exit_path.write_text('stale exit timing\n')
        try:
            with contextlib.redirect_stdout(output):
                driver.run_one("halt", 0)
        except RuntimeError as error:
            status = False
            if expected is not None:
                assert expected in str(error), error
                assert not want_pass
                return clock.now
            assert ('timed out waiting for ash command response' in str(error)
                    or 'timed out waiting for Ctrl-] cleanup' in str(error)), error
        rows = [json.loads(line) for line in
                (Path(directory) / 'await-halt.jsonl').read_text().splitlines()]
        assert len(rows) == 3 and all(row['timeout_seconds'] == (ceiling or driver.START_TIMEOUT_SECONDS) for row in rows)
        assert all(row['budget_origin'] == 'startup ceiling (UART inactivity limit 8s)' for row in rows)
        if done:
            assert all(row['status'] == 'arrived' for row in rows)
            exit_rows = [json.loads(line) for line in exit_path.read_text().splitlines()]
            assert len(exit_rows) == 1
            assert exit_rows[0]['timeout_seconds'] == driver.EXIT_TIMEOUT_SECONDS
            assert exit_rows[0]['budget_origin'] == 'Ctrl-] cleanup start'
            assert (exit_rows[0]['status'] == 'arrived') == want_pass
            if want_pass:
                assert exit_rows[0]['elapsed_seconds'] == exit_delay
        else:
            assert not exit_path.exists()
            assert any(row['status'] == 'not-arrived' for row in rows)
    assert status == want_pass, (status, clock.now, sent, output.getvalue())
    assert closed == [42], closed
    if want_pass:
        assert clock.now > 8.0 and b"continue\n" in sent and done, sent
        assert "PASS (halt, all cores parked)" in output.getvalue()
    assert expected is None, expected
    return clock.now


def ticking_cases(pty_case, ready):
    """GitHub issue #2004: a silence past the limit is refused by the ticks the
    guest took in it, not by the host's clock alone."""
    boot = [(4.0, b"boot\n"), (7.0, ready)]
    rate = lambda *cores: lambda now: [1 + int(64 * share * now) for share in cores]
    slow = rate(0.5, 0.5, 0.5, 0.5)
    # Half the ticks arrive: 10 s of silence is less than 8 s of guest time.
    assert pty_case(boot, True, ceiling=0.0, ticks=slow, answer_after=10.0) > 17
    # The same silence with every tick delivered is the guest's own.
    late = dict(ceiling=0.0, answer_after=1000.0, expected="at the command's output, UART silent for")
    asked = pty_case(boot, True, ceiling=0.0)  # About when the command was typed.
    for ticks, low, high in (
            (rate(1, 1, 1, 1), 8.0, 10.0),            # idle, its input lost
            (lambda now: [70, 70, 70, 70], 8.0, 8.5),  # stopped
            (lambda now: [1 + int(64 * now), 1 + int(64 * now), 9, 1 + int(64 * now)], 8.0, 8.5),
            (lambda now: [0, 0, 0, 0], 8.0, 8.5),      # before its first tick
            (None, 8.0, 8.5),                          # the monitor does not answer
            (rate(0.1, 0.1, 0.1, 0.1), 24.0, 24.5),    # hardly run: the last resort
            (rate(1, 1, 0, 1), 8.0, 10.0)):            # a core that never came up
        silent = pty_case(boot, False, ticks=ticks, **late) - asked
        assert low - 0.75 <= silent <= high + 0.75, (silent, low, high)
    # A kernel workload line inside the command's output does not hide it.
    spec = importlib.util.spec_from_file_location(
        "pty_answer_control", ROOT / "scripts/run_kernel_shell_qemu_smoketest.py")
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    line = b"workload: pinned httpd closed and shut down a connected socket on the secondary cpu\n"
    cut = driver.COMMAND_OUTPUT.index(b"thermal") + 3
    split = driver.COMMAND_OUTPUT[:cut] + line + driver.COMMAND_OUTPUT[cut:]
    assert pty_case(boot, True, ceiling=0.0, answer_with=split) > 7
    missing = driver.COMMAND_OUTPUT.replace(b"\nthermal", b"")
    pty_case(boot, False, ceiling=0.0, answer_with=missing, expected="at the command's output")
    # The interactive runner leaves the host-side record in what it archives.
    runner = (ROOT / "scripts/run_kernel_shell_qemu.sh").read_text()
    assert "-name debug-threads=on" in runner
    assert ('nice -n 19 python3 "$REPO_ROOT/scripts/qemu_vcpu_schedstat.py" "$QEMU_PID" \\\n'
            '    "$ARTIFACT_DIR/vcpu-schedstat.log"') in runner


def rollover_case(events, diagnostic):
    """The rollover driver's own footer and boot wait, with the guest's ticks,
    memory and staged bring-up holds replaced."""
    CASES.note()
    path = ROOT / "scripts/kernel_rollover_gdb_check.py"
    source = path.read_text()
    clock = Clock([])

    class Breakpoint:
        def __init__(self, *_, **__):
            pass

        def delete(self):
            pass

    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        env = {
            "AFFINITY_GDB_SERIAL_PORT": "1", "AFFINITY_GDB_GDB_PORT": "2",
            "AFFINITY_GDB_UART_LOG": str(root / "uart"),
            "AFFINITY_GDB_VERDICT": str(root / "verdict"),
            "AFFINITY_GDB_INIT_LISTENER": str(root / "init"),
            "AFFINITY_GDB_NETWORK_READY": str(root / "net"),
        }
        namespace = {"__file__": str(path), "__name__": "rollover_control"}
        footer = source.rindex("\ntry:\n    main()")

        def ticks(reached, *_):
            # One call covers 7 s of guest time, so a silent one is a stall.
            for _ in range(7):
                clock.sleep(1.0)
                if reached():
                    return "done", 0
            return "quiet", 0

        with patch.dict(os.environ, env, clear=True), patch.dict(
                sys.modules, {"gdb": SimpleNamespace(execute=lambda *_, **__: "",
                                                    Breakpoint=Breakpoint)}):
            exec(compile(source[:footer], str(path), "exec"), namespace)
            namespace.update(
                time=clock, BOOT_TIMEOUT=8.0, BATCH_CEILING=28.0,
                hold_core0_in_waits=lambda: None, continue_by_ticks=ticks,
                attach_from_reset=lambda _: None,
                asid_word=lambda *_: 0, read_word=lambda *_: 0,
                connect=lambda *_: None, run_threads=lambda _: None,
                threading=SimpleNamespace(
                    Thread=lambda **_: SimpleNamespace(start=lambda: None)))
            namespace["RollingCommit"].rolls = {"every caller": 1}
            clock.events = sorted(
                ((at, lambda data=data: namespace["observe_chunk"](data))
                 for at, data in events), key=lambda event: event[0])
            with contextlib.redirect_stdout(io.StringIO()):
                exec(compile(source[footer:], str(path), "exec"), namespace)
        text = (root / "verdict").read_text()
        assert diagnostic in text, text
        return clock.now


def starve_case(events, diagnostic, *, driver="kernel_starve_gdb_check"):
    CASES.note()
    path = ROOT / f"scripts/{driver}.py"
    source = path.read_text()
    clock = Clock([])
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        env = {
            "AFFINITY_GDB_SERIAL_PORT": "1", "AFFINITY_GDB_GDB_PORT": "2",
            "AFFINITY_GDB_UART_LOG": str(root / "uart"),
            "AFFINITY_GDB_VERDICT": str(root / "verdict"),
            "AFFINITY_GDB_INIT_LISTENER": str(root / "init"),
            "AFFINITY_GDB_NETWORK_READY": str(root / "net"),
        }
        namespace = {"__file__": str(path), "__name__": "starve_control"}
        with patch.dict(os.environ, env, clear=True), patch.dict(
                sys.modules, {"gdb": SimpleNamespace(execute=lambda *_: None,
                                                    Breakpoint=object)}):
            # GDB executes the footer immediately; load its definitions here,
            # then run the actual main with controlled adapters instead.
            exec(compile(source[:source.rindex("\ntry:\n    main()")],
                         str(path), "exec"), namespace)
        namespace["time"] = clock
        namespace["BOOT_TIMEOUT"] = 8.0
        namespace["BATCH_CEILING"] = 28.0
        # The staged holds need a guest; the boot wait after them is what runs here.
        sent = []
        namespace["connect"] = lambda *_: SimpleNamespace(sendall=sent.append)
        namespace["attach_from_reset"] = lambda _: None
        namespace["run_to_main"] = lambda: None
        namespace["threading"] = SimpleNamespace(
            Thread=lambda **_: SimpleNamespace(start=lambda: None))
        for at, data in events:
            clock.events.append((at, lambda data=data:
                                 namespace["observe_chunk"](data)))
        clock.events.sort(key=lambda event: event[0])
        output = io.StringIO()
        with patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(output):
            namespace["main"]()
        text = (root / "verdict").read_text()
        assert diagnostic in text and diagnostic in output.getvalue(), text
        rows = [json.loads(line) for line in
                (root / "uart.await-starve.jsonl").read_text().splitlines()]
        assert all(row["timeout_seconds"] == 28.0 for row in rows), rows
        assert len(rows) == 4, rows
        if text.startswith("PASS "):
            assert clock.now > 8.0, clock.now
            assert sent == [b"exit\n", b"irqtest\n"], sent
            assert all(row["status"] == "arrived" for row in rows), rows
        return clock.now


def uart_wake_case(events, expected, *, boot=True, started=0.0,
                   driver="kernel_uart_wake_check"):
    CASES.note()
    path = ROOT / f"scripts/{driver}.py"
    source = path.read_text()
    clock = Clock([])
    clock.now = started
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        env = {"UART_WAKE_SERIAL_PORT": "1", "UART_WAKE_GDB_PORT": "2",
               "UART_WAKE_UART_LOG": str(root / "uart"),
               "UART_WAKE_VERDICT": str(root / "verdict"),
               "UART_WAKE_INIT_LISTENER": str(root / "init"),
               "UART_WAKE_NETWORK_READY": str(root / "net")}
        if driver != "kernel_uart_wake_check":
            env = {key.replace("UART_WAKE", "AFFINITY_GDB"): value
                   for key, value in env.items()}
        namespace = {"__file__": str(path), "__name__": "uart_wake_control"}
        with patch.dict(os.environ, env, clear=True), patch.dict(
                sys.modules, {"gdb": SimpleNamespace(Breakpoint=object)}):
            exec(compile(source[:source.rindex("\ntry:\n    run()")],
                         str(path), "exec"), namespace)
            namespace["time"] = clock
            namespace["BATCH_DEADLINE"] = 28.0
            namespace["output"].extend(b"old boot output\n")
            clock.events = [(at, lambda data=data:
                             namespace["output"].extend(data)) for at, data in events]
            phase = "fixture"
            if driver == "kernel_uart_wake_check":
                result = namespace["seen"](lambda text: b"ready" in text, 8.0,
                                           boot_phase=phase if boot else None,
                                           response_phase=None if boot else phase)
            elif driver == "kernel_affinity_gdb_check":
                result = namespace["seen"](lambda text: b"ready" in text, 8.0,
                                           phase=phase, boot=boot)
            else:
                phase = "first-shell"
                result = namespace["seen"](b"ready", 8.0)
        assert result is expected, (result, clock.now)
        row = json.loads((root / f"uart.await-{phase}.jsonl").read_text())
        assert row["status"] == ("arrived" if expected else "not-arrived"), row
        assert row["timeout_seconds"] == (28.0 - started if boot else 8.0), row
        return clock.now


class FakeBreakpoint:
    """A breakpoint the stalled guest never reaches."""
    def __init__(self, *_args, **_kwargs):
        self.hit_count = 0
        self.condition = None
        self.enabled = True

    def delete(self):
        pass


def stalled_stage_case(driver, outcome):
    """#874 (from #878's audit): a stage that ends STALLED (the guest was not
    given the ticks) is inconclusive, and only a QUIET one is a finding
    (scripts/gdb_progress.py). Runs the driver's first gdb stage with a
    guest that never reaches its breakpoint and returns the verdict."""
    CASES.note()
    path = ROOT / f"scripts/{driver}.py"
    source = path.read_text()
    prefix = "UART_WAKE" if driver == "kernel_uart_wake_check" else "AFFINITY_GDB"
    fake_gdb = SimpleNamespace(
        Breakpoint=FakeBreakpoint,
        execute=lambda *_args, **_kwargs: "",
        parse_and_eval=lambda *_args: 0,
        parameter=lambda *_args: False)
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        env = {f"{prefix}_SERIAL_PORT": "1", f"{prefix}_GDB_PORT": "2",
               f"{prefix}_UART_LOG": str(root / "uart"),
               f"{prefix}_VERDICT": str(root / "verdict"),
               f"{prefix}_INIT_LISTENER": str(root / "init"),
               f"{prefix}_NETWORK_READY": str(root / "net")}
        namespace = {"__file__": str(path), "__name__": "stalled_control"}
        progress = SimpleNamespace(DONE="done", QUIET="quiet", STALLED="stalled",
                                   Counter=FakeBreakpoint,
                                   continue_by_ticks=None, resume_slice=None,
                                   all_threads=lambda: ())
        with patch.dict(os.environ, env, clear=True), patch.dict(
                sys.modules, {"gdb": fake_gdb, "gdb_progress": progress}), \
                contextlib.redirect_stdout(io.StringIO()):
            exec(compile(source[:source.rindex("\ntry:\n    run()")],
                         str(path), "exec"), namespace)
            namespace["seen"] = lambda *_args, **_kwargs: True
            namespace["time"] = SimpleNamespace(sleep=lambda _s: None,
                                                monotonic=lambda: 0.0)
            namespace["uart_tail"] = lambda: ""
            if driver == "kernel_uart_wake_check":
                namespace["step"] = lambda *_args: (outcome, 7)
                namespace["run_peer"](SimpleNamespace(sendall=lambda _d: None))
            else:
                namespace["run_until"] = lambda *_args, **_kwargs: (outcome, 7)
                namespace["connect"] = lambda _deadline: SimpleNamespace(
                    sendall=lambda _d: None)
                namespace["threading"] = SimpleNamespace(
                    Thread=lambda **_kwargs: SimpleNamespace(start=lambda: None),
                    Lock=threading_lock)
                namespace["run"]()
        return (root / "verdict").read_text()


def threading_lock():
    import threading
    return threading.Lock()


def stalled_stage_cases():
    for driver, finding in (
            ("kernel_uart_wake_check", "needs something else runnable"),
            ("kernel_affinity_reap_check", "never reached the kill(2)")):
        stalled = stalled_stage_case(driver, "stalled")
        assert stalled.startswith("FAIL ") and "inconclusive" in stalled, stalled
        quiet = stalled_stage_case(driver, "quiet")
        assert quiet.startswith("FAIL ") and finding in quiet, quiet
        assert "inconclusive" not in quiet, quiet


def churn_wait_case(events, expected, *, broken=False, optional=False):
    CASES.note()
    import run_kernel_churn as driver
    queue = []
    clock = Clock([(at, lambda data=data: queue.append(data)) for at, data in events])

    def select(*_):
        if broken:
            raise OSError("terminal unavailable")
        clock.sleep(0.25)
        return ([7] if queue else [], [], [])

    with tempfile.TemporaryDirectory() as raw:
        root = Path(raw)
        session = driver.Session(42, 7, await_log=str(root / "transcript"))
        captured = io.StringIO()
        with patch.dict(os.environ, {}, clear=True), \
                patch.object(driver, "time", clock), \
                patch.object(driver.select, "select", select), \
                patch.object(driver.os, "read", lambda *_: queue.pop(0)), \
                contextlib.redirect_stdout(captured):
            try:
                result = session.wait_for(lambda text: b"ready" in text, 8.0,
                                          watch_from=0,
                                          await_name=None if optional else "fixture response")
            except OSError as error:
                result = str(error)
        if expected == "failure":
            assert isinstance(result, driver.FailureMarker), result
        else:
            assert result == expected, (result, expected)
        path = root / "transcript.await-0001.jsonl"
        if optional:
            assert not path.exists()
        else:
            row = json.loads(path.read_text())
            assert row["status"] == ("arrived" if result is True else "not-arrived"), row
            assert row["timeout_seconds"] == 8.0 and row["budget_origin"] == "console wait start", row
            assert row["observed_seconds"] == clock.now, row
            assert ("await margin" in captured.getvalue()) == (result is True and clock.now > 4.0)
        return clock.now


def main():
    assert churn_wait_case([(4.0, b"ready\n")], True) == 4.0
    assert churn_wait_case([(6.0, b"ready\n")], True) == 6.0
    assert churn_wait_case([], None) == 8.0
    assert churn_wait_case([(1.0, b"")], None) == 1.0
    assert churn_wait_case([(2.0, b"oops: activity=start-on-owned-stack\nready\n")],
                           "failure") == 2.0
    churn_wait_case([], "terminal unavailable", broken=True)
    assert churn_wait_case([], None, optional=True) == 8.0
    advancing = [(4.0, b"boot\n"), (10.0, b"boot\n"), (16.0, b"boot\n"),
                 (20.0, b"ready\n")]
    assert uart_wake_case(advancing, True) == 20.0
    assert uart_wake_case([], False) == 8.0
    assert uart_wake_case([(4.0, b"boot\n")], False) == 12.0
    assert uart_wake_case([(at, b"boot\n") for at in range(4, 40, 4)], False) == 28.0
    assert uart_wake_case([(24.0, b"boot\n"), (29.0, b"ready\n")],
                          False, started=20.0) == 28.0
    assert uart_wake_case(advancing, False, boot=False) == 8.0
    assert uart_wake_case([(6.0, b"ready\n")], True, boot=False) == 6.0
    for driver in ("kernel_affinity_gdb_check", "kernel_affinity_reap_check"):
        assert uart_wake_case(advancing, True, driver=driver) == 20.0
        assert uart_wake_case([], False, driver=driver) == 8.0
        assert uart_wake_case([(4.0, b"boot\n")], False, driver=driver) == 12.0
        assert uart_wake_case([(at, b"boot\n") for at in range(4, 40, 4)],
                              False, driver=driver) == 28.0
        assert uart_wake_case([(24.0, b"boot\n"), (29.0, b"ready\n")],
                              False, started=20.0, driver=driver) == 28.0
    assert uart_wake_case(advancing, False, boot=False,
                          driver="kernel_affinity_gdb_check") == 8.0
    shell = b"interactive shell: uart blocked\n"
    core1 = b"smp bringup: core1 psci+el1+takibi+own-timer ok\n"
    # The rollover lane waits as long as the boot writes, up to its ceiling.
    assert rollover_case([(4.0, core1), (10.0, b"boot\n"), (16.0, b"boot\n"),
                          (20.0, shell)], "PASS ") == 20.0
    assert rollover_case([(4.0, core1)], "the boot stalled") == 14.0
    assert rollover_case([(at, core1) for at in range(4, 40, 4)],
                         "the boot stalled") == 28.0
    # GitHub issue #1946: a boot that never reports core 1 started does not pass.
    assert rollover_case([(4.0, b"boot\n"), (10.0, shell)],
                         "core 0 did not report core 1") == 10.0
    # And one that reports it failed is refused by name.
    assert rollover_case([(4.0, b"smp bringup: core1 failed\n"), (10.0, shell)],
                         "`smp bringup: core1 failed`") == 10.0
    assert rollover_case([(4.0, b"oops: activity=start-on-owned-stack\n")],
                         "stopped the kernel") == 7.0
    ready = (b"open in a host browser" + bytes((58, 32))
             + b"http://127.0.0.1:1/\n"
             + b"persistent server: listener ready port=8080\n"
             + b"persistent shell: uart blocked\n"
             + b"interactive shell: uart blocked\n" + b" # ")
    assert pty_case([(4.0, b"boot\n"), (10.0, b"boot\n"), (16.0, ready)], True) < 28.0
    reap_parse_cases()
    synced_file_cases()
    stalled_stage_cases()
    progress = [(4.0, b"boot\n"), (10.0, b"boot\n"), (16.0, ready)]
    assert pty_case(progress, True, exit_delay=5.0) > 20
    assert pty_case(progress, False, exit_delay=20.0) > 30
    pty_case(progress, False, synced="no such file", expected="no such file")
    # GitHub issue #1926: the httpd reap check takes fresh ps snapshots, one
    # PS_POLL_SECONDS apart, until only the listener remains (as #1920 did on
    # the RPi5); a worker that never exits or a missing listener still fails.
    polls = driver_poll_bound()
    sent = []
    assert pty_case(progress, True, reap_counts=(2, 1), reap_sent=sent) < 28.0
    assert len(sent) == 2 and sent[1] - sent[0] >= 1.0, sent
    sent = []
    pty_case(progress, True, reap_counts=(2,) * (polls - 1) + (1,), reap_sent=sent)
    assert len(sent) == polls, sent
    sent = []
    pty_case(progress, False, reap_counts=(2,) * polls + (1,), reap_sent=sent,
             expected=f"ps showed 2 HTTPd processes; expected one listener (after {polls} of {polls}")
    assert len(sent) == polls, sent
    pty_case(progress, False, reap_counts=(0,), expected="ps showed 0")
    pty_case(progress, False, reap_counts=(2, 0), expected="ps showed 0")
    assert pty_case([], False) == 8.0
    assert pty_case([(4.0, b"boot\n")], False) == 12.0
    assert pty_case([(at, b"boot\n") for at in range(4, 40, 4)], False) == 28.0
    ticking_cases(pty_case, ready)
    # GitHub issue #1554: with no time ceiling (0) the same slow boot, still
    # emitting every 4 s, reaches its shell past the planted 28 s ceiling above.
    slow = [(at, b"boot\n") for at in range(4, 40, 4)] + [(44.0, ready)]
    assert pty_case(slow, True, ceiling=0.0) > 40
    shell = b"interactive shell: uart blocked\n"
    payload = b"concurrency: parent progressed while child uart-blocked\n"
    beginning = [(4.0, b"boot\n"), (10.0, shell), (16.0, payload)]
    verdict = (b"workload: busy pair STARVED: a wait passed its bound\n"
               b"workload: busy pair waits a: max_excess=62\n"
               b"workload: busy pair done\n")
    assert starve_case(beginning + [(20.0, verdict)], "PASS ") == 20.0
    assert starve_case([], "the boot never reached") == 8.0
    assert starve_case(beginning, "the busy pair never reported") == 24.0
    assert starve_case([(at, b"boot\n") for at in range(4, 40, 4)],
                       "the boot never reached") == 28.0
    assert starve_case(beginning + [(20.0, b"workload: busy pair waits bounded:\n")],
                       "still called its waits bounded") == 20.0
    assert starve_case(beginning + [(20.0, verdict.replace(b"62", b"2"))],
                       "the verdict failed for another reason") == 20.0
    report_pass("console progress controls",
                "PTY and GDB waits accept advancing UART; silence and ceilings "
                "fail; fixed responses, marker order and injected verdicts are preserved; "
                "the httpd reap count reads only echo's marker lines, not a split "
                "command echo, and a second httpd still counts (#856); a STALLED "
                "uart-wake or affinity-reap stage reads as inconclusive, a QUIET "
                "one as a finding (#874)",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
