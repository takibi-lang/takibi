#!/usr/bin/env python3
"""Controls for scripts/qemu_vcpu_schedstat.py (GitHub issue #1946).

A stand-in process names two threads the way QEMU's debug-threads=on does:
"CPU 0/TCG" spins and "CPU 1/TCG" sleeps. The sampler must name both, give
the spinner run time and show the sleeper in state S with none, and exit 0
by itself when the process goes away. The kernel QEMU lane must start the
sampler on its QEMU with debug-threads=on, or the archive would lack it.
"""

import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pass_line import report_pass  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
SAMPLER = REPO / "scripts" / "qemu_vcpu_schedstat.py"
LANE = REPO / "scripts" / "run_kernel_qemutest.sh"

STAND_IN = r"""
import threading, time, os
def named(name, body):
    def run():
        with open(f"/proc/self/task/{threading.get_native_id()}/comm", "w") as f:
            f.write(name)
        body()
    threading.Thread(target=run, daemon=True).start()
end = time.monotonic() + 0.6
def spin():
    while time.monotonic() < end:
        pass
named("CPU 0/TCG", spin)
named("CPU 1/TCG", lambda: time.sleep(5))
time.sleep(0.7)
"""


def fail(message: str) -> int:
    print(f"FAIL qemu-vcpu-schedstat: {message}")
    return 1


def main() -> int:
    lane = LANE.read_text()
    if "-name debug-threads=on" not in lane:
        return fail("run_kernel_qemutest.sh does not name QEMU's vCPU threads")
    if not re.search(r'nice -n 19 python3 "\$REPO_ROOT/scripts/qemu_vcpu_schedstat\.py" "\$QEMU_PID" \\\n\s*"\$ARTIFACT_DIR/', lane):
        return fail("run_kernel_qemutest.sh does not sample QEMU, at nice 19, into the artifact dir")

    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp) / "vcpu-schedstat.log"
        child = subprocess.Popen([sys.executable, "-c", STAND_IN])
        time.sleep(0.1)
        sampler = subprocess.run(
            [sys.executable, str(SAMPLER), str(child.pid), str(log),
             "--interval", "0.05"], timeout=10, check=False)
        child.wait()
        if sampler.returncode != 0:
            return fail(f"sampler exited {sampler.returncode}")
        text = log.read_text()
        rows = [line for line in text.splitlines() if line.startswith("t=")]
        if len(rows) < 4:
            return fail(f"only {len(rows)} samples:\n{text}")
        spun = sum(int(m) for m in re.findall(r"CPU0/TCG#\d+:.:run=(\d+)us", "\n".join(rows[1:])))
        if spun < 100_000:
            return fail(f"spinning CPU0/TCG gained {spun} us:\n{text}")
        if not re.search(r"CPU1/TCG#\d+:S:run=0us", "\n".join(rows[2:])):
            return fail(f"sleeping CPU1/TCG never sampled idle in S:\n{text}")
        # GitHub issue #1946: kernel time and faults, and the host's stalls.
        if not all(re.search(r"CPU1/TCG#\d+:.:run=\d+us:wait=\d+us:sw=\d+"
                             r":sys=\d+:flt=\d+(?: .*)? compact=\d+ reclaim=\d+ ", row)
                   for row in rows):
            return fail(f"a sample lacks sys, flt, compact or reclaim:\n{text}")
        if "pid gone" not in text and "# samples=" not in text:
            return fail(f"sampler did not record its end:\n{text}")
    report_pass("qemu-vcpu-schedstat",
                f"{len(rows)} samples name both stand-in vCPU threads, the "
                "spinner gained run time, the sleeper sat in S, and the "
                "sampler ended by itself with the process",
                samples=len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
