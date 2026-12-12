#!/usr/bin/env python3
"""Controls for the RPi5 Linux SWD readback compare (GitHub issue #1662).

OpenOCD's verify_image needs checksum_memory, which bcm2712's AArch64
target lacks, so the cold Linux path refused on its first board run. The
setup now dumps each region and compares it byte for byte. These cases run
the real Tcl procs in the host's OpenOCD (no adapter, no init) with
dump_image replaced by a copy from a "memory" file.

OpenOCD is a hardware-lane tool. On a host without it (a hosted CI runner
before #1679 added it to the apt list) the check reports a skip and passes;
the hardware lane still needs the real tool. The tool-absent case is itself
a control: the check reruns itself with openocd removed from PATH and
expects that skip, so a host that has openocd still exercises it (#1679:
land stayed green because the workstation has openocd, CI went red).
"""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
PROCS = ROOT / "scripts" / "rpi5_linux_readback.tcl"
SETUP = ROOT / "scripts" / "rpi5_linux_swd.cfg"

CASES = CaseCount()

# The fake dump_image copies `memory` from its start, like a region at the
# address, so a planted difference in `memory` is a differing board byte.
FAKE_DUMP = """
proc dump_image {out address size} {
    set m [open memory rb]
    set o [open $out wb]
    puts -nonewline $o [read $m $size]
    close $m
    close $o
}
"""


def verify(work: Path, memory: bytes) -> tuple[bool, str]:
    CASES.note()
    (work / "memory").write_bytes(memory)
    (work / "fake.tcl").write_text(FAKE_DUMP, encoding="ascii")
    script = ("if {[catch {readback_verify payload.bin 0x80000} m]} "
              "{echo \"RESULT REFUSED $m\"} else {echo \"RESULT OK\"}")
    result = subprocess.run(
        ["openocd", "-f", str(PROCS), "-f", "fake.tcl", "-c", script, "-c", "shutdown"],
        cwd=work, capture_output=True, text=True, timeout=20, check=False)
    lines = [line for line in (result.stdout + result.stderr).splitlines()
             if line.startswith("RESULT ")]
    if len(lines) != 1:
        sys.exit(f"FAIL rpi5-linux-readback: no verdict from openocd:\n{result.stderr}")
    if (work / "payload.bin.readback").exists() and lines[0] == "RESULT OK":
        sys.exit("FAIL rpi5-linux-readback: a matching readback left its copy behind")
    return lines[0] == "RESULT OK", lines[0]


SKIP_LINE = "SKIP rpi5-linux-readback: openocd is not installed"


def without_openocd_path() -> str:
    dirs = os.environ.get("PATH", "").split(os.pathsep)
    return os.pathsep.join(d for d in dirs
                           if d and not (Path(d) / "openocd").exists())


def absent_tool_control() -> None:
    CASES.note()
    env = dict(os.environ, PATH=without_openocd_path(), TAKIBI_READBACK_ABSENT="1")
    result = subprocess.run([sys.executable, str(Path(__file__).resolve())],
                            env=env, capture_output=True, text=True,
                            timeout=20, check=False)
    if result.returncode != 0 or SKIP_LINE not in result.stdout:
        sys.exit("FAIL rpi5-linux-readback: without openocd the check did not "
                 f"skip cleanly (exit {result.returncode}):\n"
                 f"{result.stdout}{result.stderr}")


def main() -> None:
    if shutil.which("openocd") is None:
        print(SKIP_LINE)
        return
    if os.environ.get("TAKIBI_READBACK_ABSENT") == "1":
        sys.exit("FAIL rpi5-linux-readback: openocd still on PATH in the absent case")
    absent_tool_control()
    text = SETUP.read_text(encoding="ascii")
    if "verify_image" in text:
        sys.exit("FAIL rpi5-linux-readback: rpi5_linux_swd.cfg still uses verify_image")
    if text.count("readback_verify ") != 3:
        sys.exit("FAIL rpi5-linux-readback: expected three readback_verify sites")
    payload = os.urandom(200_000)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        (work / "payload.bin").write_bytes(payload)
        ok, line = verify(work, payload + b"\xff" * 64)
        if not ok:
            sys.exit(f"FAIL rpi5-linux-readback: identical memory refused: {line}")
        planted = bytearray(payload)
        planted[131_072] ^= 0x01
        ok, line = verify(work, bytes(planted))
        if ok or "differs within bytes 131072.." not in line:
            sys.exit(f"FAIL rpi5-linux-readback: one-byte difference accepted: {line}")
        last = bytearray(payload)
        last[-1] ^= 0x80
        ok, line = verify(work, bytes(last))
        if ok:
            sys.exit(f"FAIL rpi5-linux-readback: last-byte difference accepted: {line}")
        ok, line = verify(work, payload[:-1])
        if ok or "bytes, expected 200000" not in line:
            sys.exit(f"FAIL rpi5-linux-readback: short readback accepted: {line}")
    report_pass("rpi5-linux-readback",
                "readback_verify accepts identical bytes and refuses a planted "
                "byte, a last-byte and a short readback, and skips without openocd", cases=CASES.ran)


if __name__ == "__main__":
    main()
