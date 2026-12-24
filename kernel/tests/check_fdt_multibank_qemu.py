#!/usr/bin/env python3
"""Exercise adjacent and discontiguous QEMU NUMA DTBs through the allocator."""

from __future__ import annotations

import os
import selectors
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from await_timing import AwaitTiming  # noqa: E402
from buildcheck_kernel_memory_map import fdt_expected_pages_for  # noqa: E402
from qemu_vcpu_lease import QEMU, lease  # noqa: E402

# Each boot's wait for its line is a no-progress budget (GitHub issue #1365):
# it ends only after OBSERVE_TIMEOUT_SECONDS with no output at all, so a guest
# that is still printing under host load is late, not stopped. A cap bounds a
# guest that prints forever without the line. GitHub issue #666 records the
# arrival against the quiet budget, measured from QEMU launch (or release
# after the DTB is patched), without changing the verdict.
OBSERVE_TIMEOUT_SECONDS = 10.0
OBSERVE_CAP_SECONDS = 180.0
# Why the last observe_process ended, for the failure line: "arrived",
# "quiet" (no output for the budget), "cap" or "exited".
last_end = "arrived"


def wait_note() -> str:
    """The failure line's account of a wait that ended without its line."""
    return {
        "quiet": f"no output for {OBSERVE_TIMEOUT_SECONDS:g} s",
        "cap": f"still printing at the {OBSERVE_CAP_SECONDS:g} s cap",
        "exited": "QEMU's output ended",
    }.get(last_end, last_end)
LABEL = "kernel/qemu fdt-multibank"


# Hand-written inventory of each boot; the page count is rendered from the
# linked image the lane boots, because it is what is left after every
# statically laid-out kernel region and moves whenever the image does. The
# count is still asserted exactly, and the line terminator keeps a count with
# an extra digit from matching: the kernel computes its count from the DTB at
# run time, and this one comes from the linker symbol and the RAM layout.
MEMORY_LINES = {
    "MULTIBANK_EXPECTED":
        b"memory: source=dtb base_bytes=1073741824 detected_mib=1024 "
        b"regions=1 reservations=0",
    "LOW_MEMORY_EXPECTED":
        b"memory: source=dtb base_bytes=1073741824 detected_mib=128 "
        b"regions=1 reservations=0",
    "DISCONTIGUOUS_MEMORY_EXPECTED":
        b"memory: source=dtb base_bytes=1073741824 detected_mib=768 "
        b"regions=2 reservations=0",
}
MISSING_EXPECTED = b"memory: boot DTB has no usable /memory; halting"
DISCONTIGUOUS_PROBE_EXPECTED = (
    b"memory: physical hole excluded and both extent boundaries round-trip")
# GitHub issue #1227/#1245: with a /chosen seed the ISN key comes from it and
# security_floor stays empty; without one, both say the key is degraded.
SEED_KEY_LINE = b"tcp isn: key from the boot DTB's /chosen seed"
SEED_LIST_LINE = b"security floor: /proc lists none"
NO_SEED_WARNINGS = (b"WARNING security floor: degraded tcp-isn-key",
                    b"WARNING security floor: degraded random-key")
NO_SEED_LIST_LINE = b"security floor: /proc lists tcp-isn-key and random-key degraded"


def rendered_memory_lines(kernel: Path) -> dict[str, bytes]:
    pages = fdt_expected_pages_for(kernel)
    return {name: b"%s allocator_pages=%d\n" % (line, pages[name])
            for name, line in MEMORY_LINES.items()}


def make_discontiguous(blob: bytes) -> bytes:
    """Shrink QEMU's first NUMA node, leaving a 256 MiB DT-only hole."""
    if len(blob) < 40:
        raise ValueError("short FDT header")
    (magic, total, struct_offset, strings_offset, _, _, _, _,
     strings_size, struct_size) = struct.unpack_from(">10I", blob)
    if magic != 0xD00DFEED or total > len(blob):
        raise ValueError("invalid FDT header")
    struct_end = struct_offset + struct_size
    strings_end = strings_offset + strings_size
    if struct_end > total or strings_end > total:
        raise ValueError("invalid FDT bounds")

    patched = bytearray(blob)
    cursor = struct_offset
    nodes: list[str] = []
    changed = 0
    while cursor < struct_end:
        token = struct.unpack_from(">I", blob, cursor)[0]
        cursor += 4
        if token == 1:
            end = blob.find(b"\0", cursor, struct_end)
            if end < 0:
                raise ValueError("unterminated FDT node name")
            nodes.append(blob[cursor:end].decode("ascii"))
            cursor = (end + 4) & ~3
        elif token == 2:
            if not nodes:
                raise ValueError("unbalanced FDT node")
            nodes.pop()
        elif token == 3:
            if cursor + 8 > struct_end:
                raise ValueError("short FDT property")
            length, name_offset = struct.unpack_from(">II", blob, cursor)
            cursor += 8
            name_start = strings_offset + name_offset
            name_end = blob.find(b"\0", name_start, strings_end)
            if name_end < 0 or cursor + length > struct_end:
                raise ValueError("invalid FDT property")
            name = blob[name_start:name_end]
            if nodes and nodes[-1] == "memory@40000000" and name == b"reg":
                if length != 16 or blob[cursor:cursor + 16] != bytes.fromhex(
                        "00000000400000000000000020000000"):
                    raise ValueError("unexpected first NUMA memory reg")
                struct.pack_into(">I", patched, cursor + 12, 0x10000000)
                changed += 1
            cursor = (cursor + length + 3) & ~3
        elif token == 4:
            continue
        elif token == 9:
            break
        else:
            raise ValueError(f"unknown FDT token {token}")
    if changed != 1:
        raise ValueError(f"expected one first NUMA reg, changed {changed}")
    return bytes(patched)


def observe_process(process: subprocess.Popen[bytes], expected: bytes,
                    timing_path: str | None = None, name: str = "memory line",
                    clock=time.monotonic) -> tuple[bool, bytearray]:
    global last_end
    assert process.stdout is not None
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    started = clock()
    cap = started + OBSERVE_CAP_SECONDS
    quiet_until = started + OBSERVE_TIMEOUT_SECONDS
    timing = AwaitTiming(timing_path, started, OBSERVE_TIMEOUT_SECONDS, (), (),
                         label=LABEL, origin="QEMU start of this boot",
                         milestones=(name,))
    transcript = bytearray()
    found = False
    last_end = "cap"
    try:
        while True:
            now = clock()
            if now >= cap:
                last_end = "cap"
                break
            if now >= quiet_until:
                last_end = "quiet"
                break
            events = selector.select(max(0.0, min(quiet_until, cap) - now))
            if not events:
                last_end = "quiet"
                break
            chunk = process.stdout.read1(4096)
            if not chunk:
                last_end = "exited"
                break
            transcript.extend(chunk)
            # Progress: any output restarts the quiet budget.
            quiet_until = clock() + OBSERVE_TIMEOUT_SECONDS
            if expected in transcript:
                timing.record(name, True, clock())
                found = True
                last_end = "arrived"
                break
    finally:
        timing.finish(clock())
        selector.close()
        process.terminate()
        try:
            process.wait(timeout=2.0)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    return found, transcript


def observe(command: list[str], expected: bytes, timing_path: str,
            name: str) -> tuple[bool, bytearray]:
    process = subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return observe_process(process, expected, timing_path, name)


def observe_patched_dtb(command: list[str], dtb: Path, expected: bytes,
                        timing_path: str, name: str
                        ) -> tuple[bool, bytearray]:
    # QEMU's raw-ELF boot places its generated DTB at physical address zero;
    # `-dtb` does not replace that blob for this boot path. Pause at reset and
    # overwrite those bytes through the existing gdbstub before the first
    # instruction, so x0=0 retains the real boot contract.
    # The DTB's directory is private to this boot, so no other run can attach.
    gdb_socket = dtb.with_name("gdb.sock")
    process = subprocess.Popen(
        command + ["-S", "-gdb", f"unix:{gdb_socket},server=on,wait=off"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    debugger = None
    for _ in range(10):
        debugger = subprocess.run([
            "gdb-multiarch", "--batch", "--quiet",
            "-ex", "set confirm off",
            "-ex", f"target remote {gdb_socket}",
            "-ex", f"restore {dtb} binary 0",
            "-ex", "detach",
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=5.0)
        if debugger.returncode == 0:
            break
        time.sleep(0.05)
    assert debugger is not None
    if debugger.returncode != 0:
        process.terminate()
        process.wait(timeout=2.0)
        return False, bytearray(debugger.stdout)
    return observe_process(process, expected, timing_path, name)


def main() -> int:
    smp = lease()
    repo = Path(__file__).resolve().parents[2]
    kernel = repo / "kernel/build/qemu/kernel.elf"
    if not kernel.is_file():
        print(f"error: missing QEMU kernel: {kernel}", file=sys.stderr)
        return 1
    artifacts = Path(os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT",
                                    str(repo / "_build"))) / "kernel-fdt-multibank-qemu"
    artifacts.mkdir(parents=True, exist_ok=True)

    lines = rendered_memory_lines(kernel)

    def timing(boot: str) -> str:
        return str(artifacts / f"await-{boot}.jsonl")

    command = [
        QEMU,
        "-machine", "virt",
        "-cpu", "cortex-a76",
        "-smp", str(smp),
        "-m", "1G",
        "-object", "memory-backend-ram,id=ram0,size=512M",
        "-object", "memory-backend-ram,id=ram1,size=512M",
        "-numa", "node,nodeid=0,memdev=ram0",
        "-numa", "node,nodeid=1,memdev=ram1",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-kernel", str(kernel),
    ]
    found, transcript = observe(command, lines["MULTIBANK_EXPECTED"],
                               timing("multibank"), "multi-bank memory line")
    if not found:
        sys.stderr.buffer.write(transcript)
        print("FAIL kernel/qemu FDT multi-bank: expected memory line absent: "
              f"{lines['MULTIBANK_EXPECTED']!r} ({wait_note()})", file=sys.stderr)
        return 1
    print("PASS kernel/qemu FDT multi-bank: two adjacent NUMA nodes normalized to one 1024 MiB region")

    with tempfile.TemporaryDirectory(prefix="takibi-fdt-hole-") as directory:
        dtb = Path(directory) / "virt.dtb"
        generated = subprocess.run([
            QEMU,
            "-machine", f"virt,dumpdtb={dtb}",
            "-cpu", "cortex-a76",
            "-smp", str(smp),
            "-m", "1G",
            "-object", "memory-backend-ram,id=ram0,size=512M",
            "-object", "memory-backend-ram,id=ram1,size=512M",
            "-numa", "node,nodeid=0,memdev=ram0",
            "-numa", "node,nodeid=1,memdev=ram1",
            "-display", "none",
            "-monitor", "none",
            "-serial", "none",
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if generated.returncode != 0:
            sys.stderr.buffer.write(generated.stdout)
            print("FAIL kernel/qemu FDT physical-hole generation",
                  file=sys.stderr)
            return 1
        try:
            dtb.write_bytes(make_discontiguous(dtb.read_bytes()))
        except ValueError as error:
            print(f"FAIL kernel/qemu FDT physical-hole patch: {error}",
                  file=sys.stderr)
            return 1
        discontiguous_command = [
            QEMU,
            "-machine", "virt",
            "-cpu", "cortex-a76",
            "-smp", str(smp),
            "-m", "1G",
            "-object", "memory-backend-ram,id=ram0,size=512M",
            "-object", "memory-backend-ram,id=ram1,size=512M",
            "-numa", "node,nodeid=0,memdev=ram0",
            "-numa", "node,nodeid=1,memdev=ram1",
            "-display", "none",
            "-monitor", "none",
            "-serial", "stdio",
            "-kernel", str(kernel),
        ]
        found, transcript = observe_patched_dtb(
            discontiguous_command, dtb, DISCONTIGUOUS_PROBE_EXPECTED,
            timing("physical-hole"), "physical-hole allocator probe")
        if not found or lines["DISCONTIGUOUS_MEMORY_EXPECTED"] not in transcript:
            sys.stderr.buffer.write(transcript)
            print("FAIL kernel/qemu FDT physical-hole allocator probe; expected: "
                  f"{lines['DISCONTIGUOUS_MEMORY_EXPECTED']!r} ({wait_note()})", file=sys.stderr)
            return 1
    print("PASS kernel/qemu FDT physical hole: two extents, excluded hole, and boundary round-trips")

    low_memory_command = [
        QEMU,
        "-machine", "virt",
        "-cpu", "cortex-a76",
        "-smp", str(smp),
        "-m", "128M",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-kernel", str(kernel),
    ]
    found, transcript = observe(low_memory_command, lines["LOW_MEMORY_EXPECTED"],
                               timing("low-memory"), "low-memory sizing line")
    if not found:
        sys.stderr.buffer.write(transcript)
        print("FAIL kernel/qemu FDT allocator sizing: expected memory line absent: "
              f"{lines['LOW_MEMORY_EXPECTED']!r} ({wait_note()})", file=sys.stderr)
        return 1
    print("PASS kernel/qemu FDT allocator sizing: 128 MiB DTB supplies the rendered page count")

    with tempfile.TemporaryDirectory(prefix="takibi-fdt-") as directory:
        dtb = Path(directory) / "virt.dtb"
        generated = subprocess.run([
            QEMU,
            "-machine", f"virt,dumpdtb={dtb}",
            "-cpu", "cortex-a76",
            "-smp", str(smp),
            "-m", "1G",
            "-display", "none",
            "-monitor", "none",
            "-serial", "none",
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if generated.returncode != 0:
            sys.stderr.buffer.write(generated.stdout)
            print("FAIL kernel/qemu FDT negative control: DTB generation failed",
                  file=sys.stderr)
            return 1
        blob = dtb.read_bytes()
        if blob.count(b"memory\0") != 1:
            print("FAIL kernel/qemu FDT negative control: unexpected QEMU DTB shape",
                  file=sys.stderr)
            return 1

        dtb.write_bytes(blob.replace(b"memory\0", b"xemory\0"))
        invalid_command = [
            QEMU,
            "-machine", "virt",
            "-cpu", "cortex-a76",
            "-smp", str(smp),
            "-m", "1G",
            "-display", "none",
            "-monitor", "none",
            "-serial", "stdio",
            "-kernel", str(kernel),
        ]
        found, transcript = observe_patched_dtb(
            invalid_command, dtb, MISSING_EXPECTED,
            timing("missing-memory"), "missing-memory halt")
        if not found:
            sys.stderr.buffer.write(transcript)
            print("FAIL kernel/qemu FDT negative control: kernel did not reject the "
                  f"modified tree ({wait_note()})", file=sys.stderr)
            return 1
    print("PASS kernel/qemu FDT negative control: patched tree reached the kernel and missing memory halted")

    found, transcript = observe(low_memory_command, SEED_LIST_LINE,
                                timing("seed"), "security list, seeded")
    if not found:
        sys.stderr.buffer.write(transcript)
        print("FAIL kernel/qemu ISN key: the seeded boot's security list line "
              f"did not arrive ({wait_note()}); the seed was not judged",
              file=sys.stderr)
        return 1
    if SEED_KEY_LINE not in transcript:
        sys.stderr.buffer.write(transcript)
        print("FAIL kernel/qemu ISN key: QEMU's /chosen seed not used",
              file=sys.stderr)
        return 1
    print("PASS kernel/qemu ISN key: from the /chosen seed, nothing degraded")

    with tempfile.TemporaryDirectory(prefix="takibi-fdt-seed-") as directory:
        dtb = Path(directory) / "virt.dtb"
        generated = subprocess.run([
            QEMU,
            "-machine", f"virt,dumpdtb={dtb}",
            "-cpu", "cortex-a76",
            "-smp", str(smp),
            "-m", "128M",
            "-display", "none",
            "-monitor", "none",
            "-serial", "none",
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        blob = dtb.read_bytes() if generated.returncode == 0 else b""
        if blob.count(b"rng-seed\0") != 1:
            sys.stderr.buffer.write(generated.stdout)
            print("FAIL kernel/qemu ISN key: QEMU's DTB has no one rng-seed",
                  file=sys.stderr)
            return 1
        dtb.write_bytes(blob.replace(b"rng-seed\0", b"xng-seed\0")
                        .replace(b"kaslr-seed\0", b"xaslr-seed\0"))
        found, transcript = observe_patched_dtb(
            low_memory_command, dtb, NO_SEED_LIST_LINE,
            timing("no-seed"), "security list, no seed")
        if not found:
            sys.stderr.buffer.write(transcript)
            print("FAIL kernel/qemu ISN key: the unseeded boot's security list "
                  f"line did not arrive ({wait_note()})", file=sys.stderr)
            return 1
        if any(line not in transcript for line in NO_SEED_WARNINGS) or SEED_KEY_LINE in transcript:
            sys.stderr.buffer.write(transcript)
            print("FAIL kernel/qemu ISN key: no degraded path without a seed",
                  file=sys.stderr)
            return 1
    print("PASS kernel/qemu ISN key: no seed warns and /proc lists tcp-isn-key and random-key")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
