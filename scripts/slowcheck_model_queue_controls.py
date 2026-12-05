#!/usr/bin/env python3
"""Exercise the real model runner's shared queue and trace verdicts offline.

Fake trace commands stand in for TLC; the production shell queue and verdict
blocks execute unchanged. No solver, kernel, network or external wait is used.
"""

import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from model_memory_queue import admit, memory_sample
from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parents[1]


def memory_controls(root, count):
    meminfo = root / "meminfo"
    meminfo.write_text("Cached: 8 kB\nMemAvailable: 60 kB\nMemTotal: 100 kB\n")
    assert memory_sample(meminfo) == (100, 60)
    for malformed in ("MemTotal: 100 kB", "MemTotal: 100 kB\nMemAvailable: 101 kB",
                      "MemTotal: 100 kB\nMemAvailable: 60 Bytes"):
        meminfo.write_text(malformed)
        try:
            memory_sample(meminfo)
        except ValueError:
            count.note()
        else:
            raise AssertionError(f"accepted invalid memory signal: {malformed}")

    def run(samples, expected_starts, expected_error="", finish_at=2, peak=2):
        class Child:
            def __init__(self):
                self.done = step + finish_at

            def poll(self):
                return 0 if step >= self.done else None

        def sample():
            current = samples[min(step, len(samples) - 1)]
            if current is None:
                raise OSError("missing synthetic meminfo")
            return 100, current

        def launch(job):
            started.append((job, step))
            child = Child()
            children.append(child)
            return child

        def pause(seconds):
            nonlocal step
            step += seconds
            assert step <= 20, "memory admission did not terminate"

        step = 0
        started, children = [], []
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = admit(["a", "b", "c"], 2, 70, 10, 3, sample, launch,
                           lambda: step, pause)
        assert status == bool(expected_error), (status, out.getvalue(), err.getvalue())
        assert expected_error in err.getvalue()
        assert started == expected_starts, started
        assert all(child.poll() == 0 for child in children), "returned before a live child finished"
        assert f"peak jobs={peak}" in out.getvalue(), out.getvalue()
        count.note()

    # Exactly one job may start at 40 even if repeated reads have not yet
    # reflected its launch. While it is live, even 49 does not fit a second.
    # High headroom restores parallel capacity, still at the two-job ceiling.
    run([40, 49, 60], [("a", 0), ("b", 2), ("c", 3)], finish_at=3)
    run([60], [("a", 0), ("b", 0), ("c", 2)])
    run([60, None], [("a", 0), ("b", 0)], "memory signal unavailable")
    run([None], [], "memory signal unavailable", peak=0)
    run([39], [], "no model job fits", peak=0, finish_at=20)


def main() -> int:
    source = (ROOT / "scripts/run_model_checks.sh").read_text()
    queue = source.split("# Trace controls share", 1)[1].split(
        "# Each job is one line:", 1)[0]
    run = source.split("# Run. A job", 1)[1].split("failures=0", 1)[0]
    # The first line in each selected block is the remainder of its comment.
    queue = queue.split("\n", 1)[1]
    run = run.split("\n", 1)[1]
    judge = "failures=0" + source.split("failures=0", 1)[1].split(
        "for model in ", 1)[0]
    count = CaseCount()
    cases = [
        ("pass", "", True),
        ("serial", "", True),
        ("memory", "", True),
        ("memory-missing", "", False),
        ("nonzero", "", False),
        ("counterexample", "", False),
        ("no-pass", "", False),
        ("pass", 'rm "$TRACE_CONTROLS_LOG"', False),
        ("pass", 'rm "$TRACE_CONTROLS_LOG.exit"', False),
        ("pass", 'printf "12\\n" >"$RING_TRACE_CONTROLS_LOG.exit"', False),
        ("missing-command", "", False),
    ]
    with tempfile.TemporaryDirectory(prefix="takibi-model-queue-") as tmp:
        root = Path(tmp)
        (root / "scripts").mkdir()
        (root / "out").mkdir()
        memory_controls(root, count)
        # Follow the production shell's actual opt-in branch and receipt
        # subprocess with a stable high-headroom sample and fake model jobs.
        (root / "scripts" / "model_memory_queue.py").write_text(
            f"import sys\nsys.path.insert(0, {str(ROOT / 'scripts')!r})\n"
            "import os\nimport model_memory_queue as queue\n"
            "samples = 0\n"
            "def sample():\n"
            "    global samples\n    samples += 1\n"
            "    if os.environ['CONTROL_MODE'] == 'memory-missing' and samples > 2:\n"
            "        raise OSError('missing synthetic meminfo')\n"
            "    return 100 * 1024 * 1024, 90 * 1024 * 1024\n"
            "queue.memory_sample = sample\n"
            "sys.exit(queue.main())\n")

        fake = r'''import os, sys, fcntl
from pathlib import Path
def event(kind):
    with open(os.environ["OUT"] + "/events", "a") as out:
        fcntl.flock(out, fcntl.LOCK_EX)
        out.write(kind + " " + str(os.getpid()) + "\n")
event("start")
# Bounded CPU work permits overlap without a timing-dependent verdict.
for _ in range(10000):
    pass
event("end")
if Path(sys.argv[0]).name == "negative.py":
    sys.exit(12)
assert os.environ["MODELCHECK_JOBS"] == "1"
mode = os.environ["CONTROL_MODE"]
if mode == "nonzero":
    print("PASS fake before failure")
    sys.exit(7)
if mode == "counterexample":
    print("FAIL planted counterexample")
    sys.exit(1)
if mode == "no-pass":
    sys.exit(0)
print("PASS fake control")
'''
        for name in ("protocol_trace_tlc_controls.py",
                     "log_ring_trace_tlc_controls.py", "negative.py"):
            (root / "scripts" / name).write_text(fake)
        for index, (mode, sabotage, expected) in enumerate(cases):
            # Poison outputs first. A missing command must overwrite the old
            # PASS and record its actual nonzero exit, never reuse success.
            for name in ("protocol-trace-controls", "log-ring-trace-controls"):
                (root / "out" / f"{name}.log").write_text("PASS stale\n")
                (root / "out" / f"{name}.log.exit").write_text("0\n")
            negative_exit = root / "out" / "negative.log.exit"
            negative_exit.write_text("0\n")
            (root / "out" / "events").write_text("")
            env = dict(os.environ, REPO_ROOT=str(root), OUT=str(root / "out"),
                       MODELS=str(root), JOBS="1" if mode == "serial" else "2",
                       CONTROL_MODE=mode,
                       MODELCHECK_MEMORY_ADMISSION="1" if mode.startswith("memory") else "0",
                       MODELCHECK_MEMORY_TARGET="70", MODELCHECK_MEMORY_RESERVE_MIB="6144",
                       MODELCHECK_MEMORY_IDLE_SECONDS="60")
            # An ordinary faulty variant exits nonzero intentionally; the
            # queue must finish and preserve its exit independently.
            prefix = 'QUEUE="$OUT/jobs.list"\n: >"$QUEUE"\n'
            extra = 'echo "$OUT/negative.log python3 $REPO_ROOT/scripts/negative.py" >>"$QUEUE"\n'
            if mode == "missing-command":
                extra += 'rm "$REPO_ROOT/scripts/protocol_trace_tlc_controls.py"\n'
            script = ("set -euo pipefail\n" + prefix + queue + extra + run
                      + sabotage + "\n" + judge + '\n[ "$failures" -eq 0 ]\n')
            result = subprocess.run(["bash", "-c", script], env=env,
                                    text=True, capture_output=True, timeout=6)
            assert (result.returncode == 0) == expected, (
                index, result.returncode, result.stdout, result.stderr)
            if mode == "memory":
                assert "modelcheck memory: peak sampled use=10.0%" in result.stdout
            if mode == "memory-missing":
                assert "Linux memory signal unavailable" in result.stderr
                assert not negative_exit.exists(), "retained stale receipt for unstarted job"
                for name in ("protocol-trace-controls", "log-ring-trace-controls"):
                    assert (root / "out" / f"{name}.log.exit").read_text() == "0\n"
                count.note()
                continue
            if not expected:
                assert "FAIL modelcheck: the trace TLC controls" in result.stdout, (
                    index, result.stdout, result.stderr)
            assert (root / "out" / "negative.log.exit").read_text() == "12\n"
            queued = (root / "out" / "jobs.list").read_text().splitlines()
            assert len(queued) == 3
            assert "protocol_trace_tlc_controls.py" in queued[0]
            assert "log_ring_trace_tlc_controls.py" in queued[1]
            assert "negative.log" in queued[2]
            active = set()
            started = set()
            for row in (root / "out" / "events").read_text().splitlines():
                event, pid = row.split()
                if event == "start":
                    active.add(pid)
                    started.add(pid)
                else:
                    active.remove(pid)
                assert len(active) <= int(env["JOBS"])
            assert not active
            assert len(started) == (2 if mode == "missing-command" else 3)
            count.note()
    report_pass("model queue controls",
                "shared trace queue preserves negative-model exits and rejects "
                "failed, missing or stale control results; memory admission holds, resumes and drains",
                scenarios=count.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
