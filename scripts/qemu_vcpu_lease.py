"""The vCPU budget for Python QEMU runners (GitHub issue #719).

Call lease() at the top of main(), before any timing starts. Without a lease
it re-executes this process through scripts/vcpu_lease_run.sh, which waits for
the vCPUs and then runs the same command line again holding them. With one it
returns the guest's vCPU count. Start QEMU as QEMU, never qemu-system-aarch64.

A runner that compiles its guests calls build_then_lease() instead: what
stands before lease() runs twice, and what stands after it holds the vCPUs.
"""

import json
import os
from pathlib import Path
import subprocess
import sys

SCRIPTS = Path(__file__).resolve().parent
QEMU = str(SCRIPTS / "qemu.sh")


def _bash(expr: str) -> str:
    return subprocess.run(
        ["bash", "-c", f'. "{SCRIPTS}/vcpu_lease.sh"; {expr}'],
        check=True, capture_output=True, text=True).stdout.strip()


def shell_vcpus() -> int:
    """What scripts/run_kernel_shell_qemu.sh (make kernelsh-qemu) leases."""
    configured = os.environ.get("KERNEL_QEMU_SHELL_SMP")
    return int(configured) if configured else int(_bash('echo "$TAKIBI_QEMU_SMP"'))


def lease(vcpus: int | None = None) -> int:
    """Hold VCPUS (default: the TAKIBI_QEMU_SMP setting) and return it."""
    if vcpus is None:
        vcpus = int(_bash('echo "$TAKIBI_QEMU_SMP"'))
    if int(_bash("resource_lease_vcpu_held")) >= vcpus:
        return vcpus
    sys.stdout.flush()
    sys.stderr.flush()
    os.execvp("bash", ["bash", str(SCRIPTS / "vcpu_lease_run.sh"), str(vcpus),
                       sys.executable, *sys.argv])


BUILT = "TAKIBI_LEASE_BUILT"


def build_then_lease(build, manifest, vcpus: int | None = None):
    """What build() returns (JSON, so lists and not tuples), with VCPUS held.
    build() runs once, before the lease (GitHub issue #2486): its answer
    crosses the re-execution in the file MANIFEST."""
    if os.environ.pop(BUILT, None) == manifest:
        lease(vcpus)
        with open(manifest) as f:
            return json.load(f)
    built = build()
    with open(manifest, "w") as f:
        json.dump(built, f)
    os.environ[BUILT] = manifest
    lease(vcpus)  # returns only when a caller holds the vCPUs already
    del os.environ[BUILT]
    return built
