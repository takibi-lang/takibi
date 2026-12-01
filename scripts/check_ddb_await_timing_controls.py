#!/usr/bin/env python3
"""Deterministic arrival-budget controls for the real QEMU DDB driver."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

import run_kernel_ddb_driver

from check_oops_await_timing_controls import Clock, Socket, ReadTimeout
from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
CASES = CaseCount()


class DdbSocket(Socket):
    def sendall(self, command):
        self.sent.append((command, self.clock.now - 1000.0))
        if self.reply_delay is None:
            return
        reply = ((b"ddb: continuing\r\n" + b"init: ash bootstrap\r\n") if command == b"continue\n"
                 else b"reply\nddb> ")
        self.events.append((self.clock.now + self.reply_delay, command + reply))
        self.events.sort()


def run(*, at=2.0, source='software', stalled=False, unanswered=False,
        connect_failure=False, unavailable=False, progress=(), peer=None):
    CASES.note()
    spec = importlib.util.spec_from_file_location('ddb_driver', ROOT / 'scripts/run_kernel_ddb_driver.py')
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    clock = Clock()
    events = [] if stalled or connect_failure else [(at, b'ddb'), (at + 0.25, b'> ')]
    events.extend((second, b'boot progress\n') for second in progress)
    events.sort()
    serial = DdbSocket(clock, events,
                       None if unanswered else 0.0)

    def connect(address, timeout):
        if connect_failure:
            clock.sleep(timeout)
            raise OSError('refused')
        return serial

    def break_in(*args):
        serial.events.append((clock.now + 0.25, b'ddb> '))
        return ''

    driver.time = clock
    driver.socket = SimpleNamespace(create_connection=connect, timeout=ReadTimeout)
    driver.sample_cpu_registers = lambda *args: ('sample', 'sample')
    driver.send_serial_break = break_in
    output = io.StringIO()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        path = root / 'await.jsonl' if not unavailable else root / 'absent/await.jsonl'
        arguments = ['ddb', '--serial-port', '1', '--qmp-port', '2', '--kernel-address', '4000',
                     '--log', str(root / 'uart.log'), '--timeout', '10', '--break-source', source,
                     '--network-ready-file', str(root / 'net'), '--foreground-listener-file', str(root / 'fg'),
                     '--init-listener-file', str(root / 'init'), '--await-timing-log', str(path)]
        if peer is not None:
            (root / 'net-peer.log').write_text(peer)
            arguments += ['--peer-log', str(root / 'net-peer.log')]
        saved = sys.argv
        try:
            sys.argv = arguments
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                try:
                    status = driver.main()
                except SystemExit as error:
                    status = str(error)
        finally:
            sys.argv = saved
        rows = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        post = Path(str(path) + '.postmortem')
        post_rows = [json.loads(line) for line in post.read_text().splitlines()] if post.exists() else []
    return status, rows, post_rows, serial.sent, clock.now - 1000.0, output.getvalue()


def require(condition, message):
    if not condition:
        raise SystemExit('FAIL ddb await timing controls: ' + message)


def check_hung_core_arm():
    for initial, fault, expected in (
            (0, None, ["mode=1", "write", "read", "mode=0", "detach"]),
            (1, None, ["write", "read", "detach"]),
            (0, "enable", ["mode=1", "mode=0"]),
            (0, "write", ["mode=1", "write", "mode=0"]),
            (0, "read", ["mode=1", "write", "read", "mode=0"]),
            (0, "restore", ["mode=1", "write", "read", "mode=0"])):
        CASES.note()
        mode = initial
        events = []

        def execute(command, to_string=False):
            nonlocal mode
            if command == "maintenance packet qqemu.PhyMemMode":
                return f'received: "{mode}"'
            if command.startswith("maintenance packet Qqemu.PhyMemMode:"):
                requested = int(command[-1])
                events.append(f"mode={requested}")
                if fault != ("enable" if requested else "restore"):
                    mode = requested
                return 'received: "OK"'
            require(command == "set {unsigned long}&uart_irq_hang_request = $takibi_hang_request" and mode == 1,
                    "the arm wrote an unexpected value or used virtual mode")
            events.append("write")
            if fault == "write":
                raise RuntimeError("Cannot access memory")

        def read(expression):
            if expression == "$takibi_hang_request":
                return 2
            require(expression == "*(unsigned long *)&uart_irq_hang_request" and mode == 1,
                    "the arm did not read the same word in physical mode")
            events.append("read")
            return 0 if fault == "read" else 2

        stub = SimpleNamespace(Breakpoint=object, GdbError=RuntimeError,
                               execute=execute, parse_and_eval=read)

        def fake_gdb(command, **kwargs):
            require(command[-2] == "-x" and "-ex" not in command and kwargs["timeout"] == 60,
                    "the arm lost its fail-fast command file or timeout")
            script = Path(command[-1]).read_text()
            require(script.startswith("target remote 127.0.0.1:1234\n"
                                      "set $takibi_hang_request = 2\n")
                    and script.endswith("\nend\ndetach\n"),
                    "the connection, check and detach must use one command file")
            body = script.split("\npython\n", 1)[1].rsplit("\nend\n", 1)[0]
            with patch.dict(sys.modules, {"gdb": stub}):
                for module in ("gdb_progress", "gdb_tick_count"):
                    sys.modules.pop(module, None)
                saved_path = sys.path[:]
                try:
                    exec(body, {})
                except RuntimeError as error:
                    return SimpleNamespace(returncode=1, stdout="", stderr=str(error))
                finally:
                    sys.path[:] = saved_path
            events.append("detach")
            return SimpleNamespace(returncode=0, stdout="detached", stderr="")

        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / "uart.log"
            args = SimpleNamespace(log=str(log), elf="kernel.elf", gdb_port=1234)
            with patch.object(run_kernel_ddb_driver.subprocess, "run", fake_gdb):
                try:
                    run_kernel_ddb_driver.arm_hung_core(args)
                except SystemExit as error:
                    require(fault is not None and "could not arm" in str(error),
                            "unexpected arming failure verdict")
                else:
                    require(fault is None, "arming continued past a debugger failure")
            reason = {"enable": "did not enable", "write": "Cannot access memory",
                      "read": "readback mismatch", "restore": "did not restore",
                      None: "detached"}[fault]
            require(reason in Path(str(log) + ".hang-gdb.log").read_text(),
                    "the arming log lost the debugger verdict")
        require(events == expected, f"wrong arming order for {fault}: {events}")


def main():
    check_hung_core_arm()
    CASES.note()
    runner = (ROOT / 'scripts/run_kernel_ddb_qemutest.sh').read_text()
    require('--await-timing-log "$ARTIFACT_DIR/await-timing.jsonl"' in runner,
            'live runner lost its artifact')
    # GitHub issue #876: the live runner hands the driver the peer's log.
    require('--peer-log "$PEER_LOG"' in runner,
            'live runner no longer names net-peer.log to the stall message')
    require(all(setting in runner for setting in (
        'CEILING_SECS="$((TIMEOUT_SECS * 3))"',
        'KERNEL_QEMU_TIMEOUT="$TIMEOUT_SECS" KERNEL_QEMU_CEILING="$CEILING_SECS"',
        'KERNEL_PEER_EXIT_TIMEOUT="$CEILING_SECS"',
        'seq 1 "$((CEILING_SECS * 10))"')),
        'a runner helper still stops before the progressing capture ceiling')
    for at, margin, progress in ((2.0, False, ()), (20.0, True, (5, 10, 15))):
        status, rows, post, sent, elapsed, output = run(at=at, progress=progress)
        require(status == 0 and not post, 'measurement changed a passing software BREAK')
        require(len(rows) == len(sent) + 3 and all(row['status'] == 'arrived' for row in rows),
                'a normal capture lost awaits or expected a prompt after continue')
        require(all(row['timeout_seconds'] == 30.0 and row['budget_origin'] ==
                    'capture ceiling (UART inactivity limit 10s)' for row in rows),
                'capture observations lost the ceiling and inactivity budget')
        prompt = next(row for row in rows if row['await'] == 'console prompt 1')
        require(prompt['elapsed_seconds'] == at + 0.25, 'split prompt arrival was recorded early')
        require(('await margin:' in output) == margin, 'tight timeout was not recorded')
        require(sent[-1][0] == b'continue\n', 'continue was not the final command')
    status, rows, post, sent, elapsed, output = run(unanswered=True)
    require(isinstance(status, str) and 'sequence did not complete' in status
            and any(row['status'] == 'not-arrived' for row in rows) and 12 <= elapsed <= 12.5,
            'missing replies did not exhaust the renewed inactivity budget')
    status, rows, post, sent, elapsed, output = run(stalled=True, progress=range(1, 40))
    require(isinstance(status, str) and 'sequence did not complete' in status
            and 30 <= elapsed <= 30.25,
            'continuous output without the required prompt escaped the capture ceiling')
    status, rows, post, sent, elapsed, output = run(connect_failure=True)
    require(isinstance(status, str) and 'did not accept a connection' in status
            and all(row['status'] == 'not-arrived' for row in rows), 'connection failure lost unfinished awaits')
    for unanswered in (False, True):
        status, rows, post, sent, elapsed, output = run(source='uart', stalled=True, unanswered=unanswered)
        require(isinstance(status, str) and 'scripted BREAK never fired' in status, 'postmortem changed the verdict')
        require(post and all(row['budget_origin'] == 'postmortem start' and row['timeout_seconds'] == 2.5
                             for row in post), 'postmortem reused the normal timeout')
        require(all(row['observed_seconds'] <= 7.5 for row in rows), 'normal observations continued into postmortem')
        require(elapsed <= 10.25, 'postmortem extended its existing deadline')
        require(all(row['status'] == 'arrived' for row in post) if not unanswered else
                any(row['status'] == 'not-arrived' for row in post), 'postmortem prompt observations were lost')
    status, rows, post, sent, elapsed, output = run(source='uart', stalled=True, progress=(5, 10, 15))
    require(isinstance(status, str) and 'scripted BREAK never fired' in status
            and all(22.5 <= row['observed_seconds'] <= 22.75 for row in rows
                    if row['status'] == 'not-arrived') and elapsed <= 25.25,
            'progressing UART boot was failed before its inactivity budget ran out')
    status, rows, post, sent, elapsed, output = run(source='uart', stalled=True,
                                                  unanswered=True, progress=range(1, 40))
    require(isinstance(status, str) and 'scripted BREAK never fired' in status
            and post and elapsed <= 30.25,
            'postmortem output renewed its own budget or escaped the outer ceiling')
    # GitHub issue #876: a stall names the host peer's fixture verdict, and
    # says so when the peer never reached the fixture.
    status, rows, post, sent, elapsed, output = run(
        source='uart', stalled=True,
        peer='  ARP ok\n  init.sh fixture: handshake A got no SYN-ACK; gave up\n'
             '  init.sh connected I/O fixture: FAIL\n')
    require(isinstance(status, str) and 'Net peer: init.sh fixture: handshake A got no '
            'SYN-ACK; gave up; init.sh connected I/O fixture: FAIL' in status
            and 'net peer at the stall: init.sh' in output,
            'a stall did not quote the peer fixture verdict')
    status, rows, post, sent, elapsed, output = run(source='uart', stalled=True,
                                                  peer='  ARP ok\n')
    require(isinstance(status, str) and "no init.sh fixture line yet (last peer line: 'ARP ok')"
            in status, 'a stall before the fixture did not say the peer had not reached it')
    status, rows, post, sent, elapsed, output = run(unavailable=True)
    require(status == 0 and 'timing unavailable' in output, 'artifact failure replaced the capture verdict')
    report_pass('ddb await timing controls', 'UART progress renews capture within its ceiling; silence and continuous output remain bounded, postmortem output cannot renew its separate budget, and hung-core arming verifies and restores physical memory mode', cases=CASES.ran)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
