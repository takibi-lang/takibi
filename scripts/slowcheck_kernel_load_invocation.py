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

    booted = production_elf_problems()
    report_pass("kernel-load-invocation", "the shared shell records actual arguments and phase order; "
                "load-qemu, hwcheck-load-rpi5 and perf-weekly boot the production roots (#1799)",
                phases=observed_phases, targets=booted)


# GitHub issue #1799: the load and the weekly record boot the production
# roots on both platforms, and the RPi5 runner boots what it is handed.
PRODUCTION_ELFS = {"qemu": "KERNEL_QEMU_SHELL_ELF=", "rpi5": "KERNEL_RPI5_SHELL_ELF="}
PRODUCTION_PATHS = {"qemu": "/kernel/build/qemu/kernel-production.elf",
                    "rpi5": "/kernel/build/rpi5/kernel-production-shell.elf"}


def production_elf_problems():
    root = Path(__file__).resolve().parent.parent
    checked = 0
    for target in ("_load-qemu", "_hwcheck-load-rpi5", "_perf-weekly"):
        dry = subprocess.run(["make", "-n", "--no-print-directory", target], cwd=root,
                             capture_output=True, text=True, timeout=60, check=False)
        for platform, variable in PRODUCTION_ELFS.items():
            expected = f"{variable}{root}{PRODUCTION_PATHS[platform]}"
            if dry.returncode != 0 or expected not in dry.stdout.split():
                sys.exit(f"FAIL kernel-load-invocation: {target} does not boot the "
                         f"{platform} production root ({expected}): {dry.stdout}{dry.stderr}")
        checked += 1
    dry = subprocess.run(["make", "-n", "--no-print-directory", "_kernelbuild-rpi5"], cwd=root,
                         capture_output=True, text=True, timeout=120, check=False)
    if "kernel-production-shell.elf" not in dry.stdout:
        sys.exit("FAIL kernel-load-invocation: kernelbuild-rpi5 does not build "
                 "kernel-production-shell.elf")
    # The RPi5 runner's own ELF lines, run as written: the default is the
    # test shell kernel (kernelsh-rpi5), the override is what it loads.
    runner = (root / "scripts/run_kernel_shell_rpi5.sh").read_text(encoding="ascii")
    lines = [line for line in runner.splitlines()
             if line.startswith(("REPO_ROOT=", "ELF="))]
    probe = "\n".join(lines) + '\nprintf %s "$ELF"\n'
    for planted, expected in (("", f"{root}/kernel/build/rpi5/kernel-shell.elf"),
                              ("/planted.elf", "/planted.elf")):
        env = {k: v for k, v in os.environ.items() if k != "KERNEL_RPI5_SHELL_ELF"}
        if planted:
            env["KERNEL_RPI5_SHELL_ELF"] = planted
        shown = subprocess.run(["bash", "-c", probe.replace(
            '${BASH_SOURCE[0]}', str(root / "scripts/run_kernel_shell_rpi5.sh"))],
            env=env, capture_output=True, text=True, check=False).stdout
        if shown != expected:
            sys.exit(f"FAIL kernel-load-invocation: run_kernel_shell_rpi5.sh with "
                     f"KERNEL_RPI5_SHELL_ELF={planted!r} loads {shown!r}, not {expected!r}")
    # run_kernel_load.py reaches the RPi5 runner through a sub-make
    # (make kernelsh-rpi5), so the override must survive this Makefile:
    # a Makefile variable of the same name replaces the inherited value in
    # every recipe's environment. On 2026-12-20 that made perf-weekly and
    # hwcheck-load-rpi5 boot the test kernel-shell.elf (#1799).
    for variable in ("KERNEL_RPI5_SHELL_ELF", "KERNEL_QEMU_SHELL_ELF"):
        probe_target = "probe-1799-env"
        seen = subprocess.run(
            ["make", "-s", "--no-print-directory",
             f"--eval={probe_target}: ; @printf %s \"$${variable}\"", probe_target],
            cwd=root, env={**os.environ, variable: "/planted-1799.elf"},
            capture_output=True, text=True, timeout=60, check=False)
        if seen.returncode != 0 or seen.stdout != "/planted-1799.elf":
            sys.exit(f"FAIL kernel-load-invocation: {variable}=/planted-1799.elf "
                     f"reaches a sub-make recipe as {seen.stdout!r}: the Makefile "
                     f"defines a variable of that name {seen.stderr}")
    return checked + 3


if __name__ == "__main__":
    main()
