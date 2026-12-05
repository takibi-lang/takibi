#!/usr/bin/env python3
"""Controls for scripts/hooks/found-by-policy.sh's issue-closing policy.

Both agents' PreToolUse hooks and .githooks/commit-msg call that one policy,
so these controls cover every path a closing commit can take.
"""

import re
import subprocess
import tempfile
from pathlib import Path

from pass_line import report_pass


ROOT = Path(__file__).resolve().parent.parent
POLICY = ROOT / "scripts/hooks/found-by-policy.sh"


def message_result(message: str) -> subprocess.CompletedProcess[bytes]:
    with tempfile.NamedTemporaryFile("w", suffix=".msg") as handle:
        handle.write(message)
        handle.flush()
        return subprocess.run(
            ["bash", str(POLICY), "--commit-message-file", handle.name],
            capture_output=True, check=False)


def command_result(command: str) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(["bash", str(POLICY), "--command", command],
                          capture_output=True, check=False)


def main() -> int:
    controls = []
    head = "fix the thing\n\nCloses #1.\n\nFound-by: test\n"
    cases = [
        ("no, closing", head + "Protocol: no\n", 0),
        ("yes with property", head + "Protocol: yes -- a taken value survives\n", 0),
        ("missing", head, 10),
        ("yes without property", head + "Protocol: yes\n", 10),
        ("unknown value", head + "Protocol: maybe\n", 10),
        ("not a line of its own", head + "see Protocol: no\n", 10),
        ("positive missing Found-by", "tidy\n\nFixes #603\n\nProtocol: no\n", 10),
        ("non-closing commit", "tidy\n\nFound-by: review\n", 0),
        ("reference without trailers", "tidy\n\nRefs #603\n", 0),
        ("issue still open", "tidy\n\n#603 remains open\n", 0),
    ]
    for name, message, want in cases:
        got = message_result(message).returncode
        assert got == want, f"message {name}: {got} != {want}"
        controls.append(name)
    commands = [
        ("command Refs", 'git commit -m "Refs #603"', 0),
        ("command still open", 'git commit -m "#603 remains open"', 0),
        ("command missing Found-by", 'git commit -m "tidy\n\nFixes #603\n\nProtocol: no"', 10),
        ("command no", "git commit -m 'x\n\nCloses #1.\n\nFound-by: test\nProtocol: no'", 0),
        ("command missing", "git commit -m 'x\n\nCloses #1.\n\nFound-by: test'", 10),
        ("command bare yes", "git commit -m 'x\n\nCloses #1.\n\nFound-by: test\nProtocol: yes'", 10),
        # #1385: a command far longer than a pipe buffer. With `printf |
        # grep -Eq` under pipefail, grep matched the commit at the start and
        # exited, printf died of SIGPIPE, and the closing commit read as
        # non-closing (0). Here that happens every time, not only under load.
        ("command missing, long",
         "git commit -m 'x\n\nCloses #1.\n\nFound-by: test' # " + "x" * 120000, 10),
    ]
    for name, command, want in commands:
        got = command_result(command).returncode
        assert got == want, f"{name}: {got} != {want}"
        controls.append(name)
    # The incident also had both valid trailers, which previously let it pass.
    trailer = "\n\nFound-by: review\nProtocol: no"
    diagnostic = b"Negated GitHub issue-closing directive"
    for phrase in ("this does not close #603.", "we will not fix #603.",
                   "This is NOT RESOLVED #603.", "never closes #603",
                   "don't close #603", "cannot resolve #603"):
        message = "Keep tracker state\n\n" + phrase + trailer
        for name, result in (("message", message_result(message)),
                             ("command", command_result(f'git commit -m "{message}"'))):
            assert result.returncode == 10 and diagnostic in result.stdout, (
                name, phrase, result.returncode, result.stdout, result.stderr)
            assert b"Refs #NUMBER" in result.stdout, result.stdout
            controls.append(f"{name} refuses {phrase}")
    # Under `set -o pipefail`, `printf | grep -q` fails when grep exits on
    # its first match before printf has written: SIGPIPE turns a match into
    # a miss, and cicheck once saw a closing commit pass as non-closing.
    for hook in sorted((ROOT / "scripts/hooks").glob("*.sh")):
        for number, line in enumerate(hook.read_text().splitlines(), 1):
            assert not re.search(r"\|\s*(LC_ALL=C\s+)?grep\s+(-[A-Za-z]*q|--quiet)", line), (
                f"{hook.name}:{number}: pipe into grep -q; use a here-string")
    controls.append("no pipe into grep -q")
    report_pass("found-by-policy",
                "negated closing directives are refused; deliberate closures need Found-by and Protocol trailers",
                controls=len(controls))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
