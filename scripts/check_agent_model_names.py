#!/usr/bin/env python3
"""No agent file names a model or an effort level (maintainer, 2026-12-28).

Every subagent inherits both from the session that starts it, so the person
chooses them in one place, with any provider. This refuses, in the tracked
skills, agent definitions, agent settings and instruction files, a model or
effort setting and the name of a model family.

It cannot see a setting outside the repository (user settings, environment
variables), nor a model family that the list below does not have.
"""

import pathlib
import re
import subprocess
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
PATHS = [".agents", ".claude", ".codex", ".opencode", "AGENTS.md",
         "*/AGENTS.md", "CLAUDE.md", "*/CLAUDE.md"]
SETTING = re.compile(
    r'^\s*"?(model|effort|effortLevel|model_reasoning_effort)"?\s*[:=]', re.I)
NAME = re.compile(
    r"\b(opus|sonnet|haiku|fable|deepseek|qwen|mistral|llama|kimi)\b"
    r"|\b(gpt|gemini|glm)-?[0-9]", re.I)


def refused(line: str) -> bool:
    return bool(SETTING.search(line) or NAME.search(line))


def controls() -> list[str]:
    bad = ["model: x", "effort: low", '  "model": "x",', 'model = "x"',
           "workers run on Opus", "use gpt-5 here", "DeepSeek"]
    good = ["the memory model", "a model check finds it", "Claude Code, Codex",
            "Models: no file names one.", "a best effort", "OpenCode"]
    return ([f"control not refused: {line!r}" for line in bad if not refused(line)]
            + [f"control refused: {line!r}" for line in good if refused(line)])


def main() -> int:
    failures = controls()
    files = subprocess.run(["git", "ls-files", "-z", "--", *PATHS], cwd=ROOT,
                           capture_output=True, text=True, check=True).stdout
    names = [name for name in files.split("\0") if name]
    if not names:
        failures.append("no agent file found: the check reads nothing")
    for name in names:
        text = (ROOT / name).read_text(encoding="utf-8")
        failures += [f"{name}:{number}: names a model or an effort level"
                     for number, line in enumerate(text.splitlines(), 1)
                     if refused(line)]
    for failure in failures:
        print(f"FAIL agent-model-names: {failure}")
    if not failures:
        report_pass("agent-model-names",
                    f"{len(names)} agent files name no model and no effort level",
                    agent_files=len(names))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
