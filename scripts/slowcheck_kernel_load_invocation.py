#!/usr/bin/env python3
"""Run the shared load script with host stubs to check invocation metadata."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile

from pass_line import report_pass


def main():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        binaries = root / "bin"
        binaries.mkdir()
        programs = {
            "busybox": '#!/bin/sh\ncase "$1" in mkdir) shift; exec /bin/mkdir "$@";; id) echo 123;; *) exit 1;; esac\n',
            "stress-ng": "#!/bin/sh\nexit 0\n",
        }
        for name, text in programs.items():
            stub = binaries / name
            stub.write_text(text, encoding="ascii")
            stub.chmod(0o755)
        script = Path(__file__).resolve().parent.parent / "kernel/tests/ext2/load.sh"
        run = subprocess.run(["/bin/sh", str(script), "3", "4", "5", "pipe", "fork"],
                             env={**os.environ, "LOAD_ROOT": tmp,
                                  "PATH": f"{binaries}:{os.defpath}"},
                             capture_output=True, check=False, text=True, encoding="ascii")
        expected = ("load: args seconds=3 jobs=4 loops=5 phases=pipe fork",
                    "load: begin pipe", "load: end pipe status=0",
                    "load: begin fork", "load: end fork status=0",
                    "load: phases=2 failed=0")
        lines = run.stdout.splitlines()
        if run.returncode != 0 or tuple(lines) != expected:
            sys.exit(f"FAIL kernel-load-invocation: workload invocation log: {run}")
        observed_phases = sum(line.startswith("load: begin ") for line in lines)

    report_pass("kernel-load-invocation", "the shared shell records actual arguments and phase order",
                phases=observed_phases)


if __name__ == "__main__":
    main()
