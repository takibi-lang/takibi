#!/usr/bin/env python3
"""Observe an inert background job, including a wrong start identity."""

from pathlib import Path
import select
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass


HELPER = Path(__file__).resolve().with_name("wait_land.sh")


def command(*args):
    return ("bash", str(HELPER), *map(str, args))


def main():
    cases = CaseCount()
    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp) / "job.log"
        with log.open("w") as output:
            child = subprocess.Popen(
                (sys.executable, "-c",
                 "import sys; print('checking', flush=True); sys.stdin.readline(); "
                 "print('terminal log', flush=True); sys.exit(7)"),
                stdin=subprocess.PIPE, stdout=output)
        watcher = None
        try:
            identity = subprocess.check_output(
                command("--identity", child.pid), text=True, timeout=10).strip()
            boot, start = identity.split(":")
            assert boot and start.isdecimal(), identity
            wrong = subprocess.run(command(child.pid, f"{boot}:{int(start) + 1}", log),
                                   capture_output=True, text=True, timeout=10)
            assert wrong.returncode == 0 and "exit status unknown" in wrong.stdout, wrong
            assert "watching" not in wrong.stdout and child.poll() is None, wrong
            cases.note()

            wrong_boot = subprocess.run(
                command(child.pid, f"00000000-0000-0000-0000-000000000000:{start}", log),
                capture_output=True, text=True, timeout=10)
            assert wrong_boot.returncode == 0 and "exit status unknown" in wrong_boot.stdout, wrong_boot
            assert "watching" not in wrong_boot.stdout and child.poll() is None, wrong_boot
            cases.note()

            watcher = subprocess.Popen(command(child.pid, identity, log),
                                       stdout=subprocess.PIPE, text=True)
            assert select.select([watcher.stdout], [], [], 10)[0], "no watcher readiness"
            assert "watching" in watcher.stdout.readline()
            assert watcher.poll() is None and child.poll() is None
            cases.note()

            # Leave the exited child unreaped until the observer returns.
            child.stdin.close()
            text, _ = watcher.communicate(timeout=10)
            assert child.wait(timeout=10) == 7
            assert watcher.returncode == 0, text
            assert "exit status unknown" in text and "terminal log" in text, text
            cases.note()

            ended = subprocess.run(command(child.pid, identity, log),
                                    capture_output=True, text=True, timeout=10)
            assert ended.returncode == 0 and "watching" not in ended.stdout, ended
            assert "exit status unknown" in ended.stdout and "terminal log" in ended.stdout, ended
            cases.note()
        finally:
            for process in (child, watcher):
                if process is not None and process.poll() is None:
                    process.kill()
                    process.wait()

    assert cases.ran == 5
    report_pass("wait-land-controls",
                "an exact live identity waits, a different boot or start or exited "
                "process returns, and the log tail preserves unknown exit status",
                cases=cases.ran)


if __name__ == "__main__":
    main()
