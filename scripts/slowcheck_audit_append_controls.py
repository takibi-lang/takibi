#!/usr/bin/env python3
"""Check audit creation, preservation, refusals, and concurrent appends."""

from pathlib import Path
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass


def command(audit, section):
    helper = Path(__file__).with_name("audit_append.py")
    return [sys.executable, str(helper), str(audit), str(section)]


def main():
    cases = CaseCount()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        audit = root / "audit.md"
        section = root / "section.md"

        original = b"already reviewed\r\n\x00\xff\n"
        section.write_bytes(original)
        subprocess.run(command(audit, section), check=True, timeout=10)
        assert audit.read_bytes() == original
        cases.note()

        addition = "\u8ffd\u52a0\n".encode()
        section.write_bytes(addition)
        subprocess.run(command(audit, section), check=True, timeout=10)
        prefix = original + addition
        assert audit.read_bytes() == prefix
        cases.note()

        alias = root / "alias.md"
        alias.hardlink_to(audit)
        section.write_bytes(b"")
        for invalid, diagnostic in (
            (alias, b"section is the audit itself"),
            (section, b"empty section"),
            (root / "absent.md", b"No such file"),
        ):
            result = subprocess.run(command(audit, invalid), capture_output=True, timeout=10)
            assert result.returncode != 0 and diagnostic in result.stderr, result
            assert audit.read_bytes() == prefix
            cases.note()

        sections = [bytes([marker]) * (256 * 1024) for marker in b"ABCDEFGH"]
        children = []
        for index, data in enumerate(sections):
            path = root / f"part-{index}.md"
            path.write_bytes(data)
            children.append(subprocess.Popen(command(audit, path)))
        for child in children:
            assert child.wait(timeout=10) == 0
        result = audit.read_bytes()
        assert result.startswith(prefix)
        length = len(sections[0])
        tail = result[len(prefix):]
        assert sorted(tail[i:i + length] for i in range(0, len(tail), length)) == sections
        cases.note()

        # #1577: a section headed for another issue is refused before the
        # lock; a matching heading, or a missing number, is appended.
        numbered = root / "2026-12-09_1569-worker-audit.md"
        numbered.write_bytes(b"kept\n")
        foreign = root / "1577-foreign.md"
        foreign.write_bytes(b"\n## #1570 audit (issue-1570, abc123)\nbody\n")
        result = subprocess.run(command(numbered, foreign), capture_output=True, timeout=10)
        assert result.returncode != 0 and b"names #1570" in result.stderr \
            and b"audit of #1569" in result.stderr, result
        assert numbered.read_bytes() == b"kept\n"
        assert not numbered.with_name(numbered.name + ".lock").exists()
        cases.note()

        own = root / "1577-own.md"
        own.write_bytes(b"# #1569 audit (follows #1570)\nbody\n")
        result = subprocess.run(command(numbered, own), capture_output=True, timeout=10)
        assert result.returncode == 0 and result.stderr == b"", result
        assert numbered.read_bytes() == b"kept\n" + own.read_bytes()
        cases.note()

        bare = root / "1577-bare.md"
        bare.write_bytes(b"## addendum without a number\n")
        result = subprocess.run(command(numbered, bare), capture_output=True, timeout=10)
        assert result.returncode == 0 and b"issue check skipped" in result.stderr, result
        assert numbered.read_bytes().endswith(bare.read_bytes())
        cases.note()

    assert cases.ran == 9
    report_pass("audit-append-controls",
                "new and existing audits keep exact bytes, invalid inputs leave "
                "the audit untouched, eight concurrent sections stay intact, and a "
                "section headed for another issue is refused",
                cases=cases.ran)


if __name__ == "__main__":
    main()
