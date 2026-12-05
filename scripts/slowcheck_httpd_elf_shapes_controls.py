#!/usr/bin/env python3
"""Exercise the HTTPd shape check with real, never-executed ELF files."""

from pathlib import Path
import subprocess
import sys
import tempfile

from make_interp_probe_elf import build, ET_EXEC
from pass_line import CaseCount, report_pass


def main():
    cases = CaseCount()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        asm = root / "expectations.s"
        expected = root / "expectations.o"
        fields = {"ENTRY": 64, "LOADS": 1, "EXTENT": 4096}
        declarations = [".section .rodata"]
        for role in ("BUSYBOX", "MUSL"):
            for field, value in fields.items():
                name = f"HTTPD_{role}_{field}"
                declarations += [f".globl {name}", f".type {name}, %object",
                                 f"{name}: .quad {value}", f".size {name}, 8"]
        asm.write_text("\n".join(declarations) + "\n")
        subprocess.run(["llvm-mc-19", "--triple=aarch64-none-elf", "--filetype=obj",
                        str(asm), "-o", str(expected)], check=True)
        busybox, matching, stale, unloadable, invalid = (
            root / name for name in ("busybox", "matching", "stale", "unloadable", "invalid")
        )
        busybox.write_bytes(build(b""))
        matching.write_bytes(build(b""))
        stale.write_bytes(build(b"", span=8192))
        unloadable.write_bytes(build(b"", elf_type=ET_EXEC))
        invalid.write_bytes(b"not an ELF")
        checker = Path(__file__).with_name("buildcheck_httpd_elf_shapes.py")
        for artifact, diagnostic in (
            (matching, None),
            (stale, "expected entry=0x40, loads=1, extent=0x1000; "
                    "actual entry=0x40, loads=1, extent=0x2000"),
            (unloadable, "expected an ET_DYN fixture ELF"),
            (invalid, "cannot read ELF"),
        ):
            result = subprocess.run(
                [sys.executable, str(checker), str(expected), str(busybox), str(artifact)],
                capture_output=True, text=True,
            )
            cases.note()
            if diagnostic is None:
                if result.returncode != 0 or "PASS httpd-elf-shapes:" not in result.stdout:
                    sys.exit(f"FAIL httpd-elf-shapes-controls: matching ELF: {result.stderr}")
            elif result.returncode == 0 or diagnostic not in result.stderr:
                sys.exit(f"FAIL httpd-elf-shapes-controls: expected refusal for {artifact.name}: "
                         f"{result.returncode}, {result.stderr!r}")
    report_pass("httpd-elf-shapes-controls",
                "matching ELFs pass; stale and unreadable ELF fail separately",
                cases=cases.ran)


if __name__ == "__main__":
    main()
