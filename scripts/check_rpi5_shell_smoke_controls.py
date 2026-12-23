#!/usr/bin/env python3
"""Exercise the RPi5 shell smoke's real HTTP and fresh-ps verdict flow."""

from email.message import Message
import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
from unittest.mock import patch

from pass_line import CaseCount, report_pass
import run_kernel_shell_rpi5_smoketest as driver

CASES = CaseCount()


class Response:
    def __init__(self, status=200, content_type="text/html", body=None):
        self.status = status
        self.headers = Message()
        self.headers["Content-Type"] = content_type
        self.body = driver.BODY_MARKER if body is None else body

    def read(self, length):
        return self.body[:length]

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        pass


class Session:
    def __init__(self, ready=True, workers=1, echoed_only=False, silent=False, root=b".", bulk_echoed_only=False,
                 fan_on=(b"0", b"2400"), fan_off=(b"1800", b"60"),
                 boot_mode=b"auto off", auto_mode=b"auto on"):
        self.text = ((driver.LISTENER + b"\n" + driver.SHELL + b"\n # ")
                     if ready else driver.SHELL + b"\n # ")
        # Successive ps answers (httpd lines per snapshot); the last one repeats.
        # GitHub issue #1920: a per-connection worker may still be exiting at
        # the first snapshot after a response.
        self.workers = list(workers) if isinstance(workers, tuple) else [workers]
        self.echoed_only, self.silent = echoed_only, silent
        self.root = root
        self.bulk_echoed_only = bulk_echoed_only
        # Successive /proc/takibi/fan_rpm answers; the last one repeats.
        self.fan = {b"on": list(fan_on), b"off": list(fan_off)}
        # What /proc/takibi/fan says at boot, and after `auto`.
        self.modes = {driver.FAN_MODE_LINE: boot_mode, driver.FAN_AUTO_LINE: auto_mode}
        self.sent = []

    def normalized(self):
        return self.text

    def send(self, command):
        self.sent.append(command)
        if self.silent:
            return
        self.text += command
        for state, answers in self.fan.items():
            if command == driver.fan_line(state):
                answer = answers.pop(0) if len(answers) > 1 else answers[0]
                self.text += b"\n" + answer + b"\n__RPI5_FAN_RPM__\n # "
                return
        if command in self.modes:
            self.text += b"\n" + self.modes[command] + b"\n__RPI5_FAN_MODE__\n # "
            return
        if command == driver.BULK_LINE:
            if not self.bulk_echoed_only:
                self.text += b"\n__BULK_TCP_DONE__\n # "
            return
        if not self.echoed_only:
            # Independent transcript shape from the physical shell run. Do
            # not construct the fixture from the matcher it is meant to test.
            self.text += b"\n" + (b"    2 0         0:00 /bin/httpd -f -p 8080 -h "
                                  + self.root + b"\n") * (
                                      self.workers.pop(0) if len(self.workers) > 1 else self.workers[0])
            self.text += driver.PS_DONE + b"\n # "

    def wait_for(self, predicate, _seconds, watch_from=None):
        return predicate(self.text) or None


def case(*, response=None, expected=None, bulk=False, bulk_error=False, **options):
    CASES.note()
    session, phases, calls = Session(**options), [], []

    class Opener:
        def open(self, url, timeout):
            calls.append((url, timeout))
            return response or Response()

    with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {}, clear=True):
        directory = Path(temporary)
        if bulk:
            os.environ["KERNEL_RPI5_SHELL_BULK_TCP"] = "1"
        with patch.object(driver.urllib.request, "build_opener", return_value=Opener()), \
             patch.object(driver, "measure_bulk", side_effect=RuntimeError("bulk failed") if bulk_error else None) as measurement, \
             patch.object(driver.time, "sleep") as sleep, \
             contextlib.redirect_stdout(io.StringIO()):
            try:
                driver.run(session, directory, "http://board/", phases.append, elf_sha256="fixture-elf")
            except RuntimeError as error:
                assert expected is not None and expected in str(error), (expected, error)
            else:
                assert expected is None, expected
                assert calls == [("http://board/", 15)] * 2
                fan_polls = len([c for c in session.sent if b"/proc/takibi/fan_rpm" in c])
                ps_polls = len([c for c in session.sent if c == driver.PS_LINE])
                assert len(session.sent) == (1 if bulk else 0) + ps_polls + fan_polls + 2
                assert sleep.call_count == (fan_polls - 2) + (ps_polls - 2)
                assert (directory / "fan-rpm.log").exists()
                assert phases == ["shell-and-listener", "http-1", "processes-after-http-1",
                                  "http-2", "processes-after-http-2", "fan-boot-mode",
                                  "fan-on", "fan-off", "fan-auto"] + (
                                      ["bulk-tcp", "prompt-after-bulk-tcp"] if bulk else [])
                assert all((directory / f"http-{number}.body").exists() for number in (1, 2))
                assert all((directory / f"ps-{number}.log").exists() for number in (1, 2))
            if bulk:
                measurement.assert_called_once_with("http://board/", directory, driver.ROOT,
                                                    expected_elf_digest="fixture-elf")
            else:
                measurement.assert_not_called()
        timing = [json.loads(line) for path in directory.glob("await-*.jsonl")
                  for line in path.read_text().splitlines()]
        assert timing and all(row["timeout_seconds"] in (180, 20) for row in timing)
        if expected and (not options.get("ready", True) or options.get("silent")
                         or options.get("echoed_only") or options.get("bulk_echoed_only")):
            assert any(row["await"] == phases[-1] and row["status"] == "not-arrived"
                       for row in timing)
        if not options.get("ready", True):
            assert not calls and not session.sent


def main():
    case()
    case(root=b"/")
    case(ready=False, expected="shell-and-listener")
    case(silent=True, expected="processes-after-http-1")
    case(echoed_only=True, expected="processes-after-http-1")
    case(workers=0, expected="ps showed 0")
    case(workers=2, expected="ps showed 2")
    # GitHub issue #1920: the worker of the request just answered may still be
    # exiting at the first snapshot; it must be gone within the poll bound.
    case(workers=(2, 1))
    case(workers=(2,) * (driver.PS_POLLS - 1) + (1,))
    case(workers=(2,) * driver.PS_POLLS + (1,), expected="ps showed 2")
    case(workers=(2, 0), expected="ps showed 0")
    case(response=Response(status=404), expected="returned 404")
    case(response=Response(content_type="application/octet-stream"), expected="text/html")
    case(response=Response(body=b"wrong index"), expected="bounded index body")
    case(response=Response(body=driver.BODY_MARKER + b"x" * 65536), expected="bounded index body")
    case(fan_on=(b"2400",), fan_off=(b"0",))
    case(fan_on=(b"0",), expected="fan on: rpm did not hold")
    case(fan_on=(b"60",), expected="fan on: rpm did not hold")
    case(fan_off=(b"2400",), expected="fan off: rpm did not hold")
    case(fan_on=(b"none",), expected="not a speed")
    case(boot_mode=b"auto on")
    case(boot_mode=b"off", expected="fan-boot-mode: /proc/takibi/fan read b'off'")
    case(auto_mode=b"off", expected="fan-auto: /proc/takibi/fan read b'off'")
    case(bulk=True)
    case(bulk=True, bulk_echoed_only=True, expected="prompt-after-bulk-tcp")
    case(bulk=True, bulk_error=True, expected="bulk failed")
    report_pass("rpi5 shell smoke controls",
                "two HTTP responses and fresh process snapshots pass; missing readiness, "
                "echoes, silence, workers, invalid HTTP responses, a fan that ignores on or off, "
                "an absent tach and a fan the temperature does not decide fail", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
