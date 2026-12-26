#!/usr/bin/env python3
"""The scripts/ files a cacheable QEMU lane executes (GitHub issue #1555, D41).

The lane key (scripts/lane_inputs.py) hashes a checked-in list of scripts,
not every file under scripts/, so a land that edits only a build check or
a control can reuse the QEMU verdicts. This module derives that list from
the Makefile statically, without tracing (D4 point 2), and
scripts/check_lane_scripts.py fails when the checked-in list misses any
derived file.

The derivation over-approximates. For each lane it collects the recipe
text of the lane target. It skips the lane's own prerequisites, because
make builds them before run_lane.sh decides on reuse, so they run either
way. It then follows, to a fixed point:

  - every Makefile target named as a word in collected text (a sub-make
    such as `$(MAKE) _lane`), with its recipe and its prerequisites;
  - every `$(VAR)` / `${VAR}` reference, through the variable's definition;
  - every repository path `scripts/...` or `kernel/tests/...` in the text;
  - inside each such file: every word that is the name of a file under
    scripts/ (`qemu.sh`, `lane_cpu.sh`), and every Python `import x` /
    `from x import` whose module is scripts/x.py.

Only the scripts/ files are returned; kernel/tests/ is keyed whole.

Commands:
  print       print the derived list for the cacheable lanes, one per line
  print LANE  the same for one lane, each with the reference that needs it
  update      rewrite qemu_default's "scripts" in scripts/lane_inputs.json
"""

import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

RULE = re.compile(r"^([^\s:#=][^:=]*?)\s*::?(?!=)\s*(.*)$")
VAR_DEF = re.compile(r"^(?:export\s+|override\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:[:?+!]|::)?=\s?(.*)$")
VAR_REF = re.compile(r"\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]")
PATH_REF = re.compile(r"(?:scripts|kernel/tests)/[A-Za-z0-9_./-]+")
WORD = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
IMPORT = re.compile(r"^\s*(?:from\s+([A-Za-z_]\w*)\s+import|import\s+([A-Za-z_][\w, ]*))", re.M)
# Read by a lane but not scanned: the key's own definition lists every keyed
# script, and following it would make every lane need all of them; the trust
# ledger names land.sh as a text that it reads, and starts no lane.
NOT_SCANNED = {"scripts/lane_inputs.json", "scripts/check_trust_ledger.py"}
# A make invocation in a script: `make`/`$MAKE`/`$(MAKE)` in command position
# of a shell line, or "make" as the first element of a Python argv list.
MAKE_LINE = re.compile(r"^(?:.*(?:^|[;&|(]|\bthen|\bdo|\belse)[ \t]*(?:env[ \t]+(?:\S+=\S*[ \t]+)*)?(?:make|\"?\$\{?MAKE\}?\"?|\$\(MAKE\))[ \t].*|.*\[[ \t]*[\"\']make[\"\'][ \t]*,.*)$", re.M)
COMMENT_LINE = re.compile(r"^[ \t]*#.*$", re.M)
DOCSTRING = re.compile(r"(\A\s*|:[ \t]*\n)[ \t]*[rRuU]?(\"\"\"|\'\'\')(?:.|\n)*?\2")
TEXT_SUFFIXES = {".py", ".sh", ".json", ".tsv", ".txt", ".gdb", ".exp", ".awk", ".sed", ".mk", ""}


def parse_makefile(text):
    """Return (rules, variables): target -> (prereqs, recipe), name -> text."""
    lines = text.replace("\\\n", " ").split("\n")
    rules, variables = {}, {}
    current = []
    for line in lines:
        if line.startswith("\t"):
            for target in current:
                rules[target][1].append(line[1:])
            continue
        current = []
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        var = VAR_DEF.match(line)
        if var and ":" not in line.split("=", 1)[0].rstrip(":+?!"):
            variables[var.group(1)] = variables.get(var.group(1), "") + " " + var.group(2)
            continue
        rule = RULE.match(line)
        if rule and not line.startswith("."):
            prereqs = rule.group(2).split(";", 1)
            for target in rule.group(1).split():
                entry = rules.setdefault(target, ([], []))
                entry[0].extend(prereqs[0].split())
                if len(prereqs) > 1:
                    entry[1].append(prereqs[1])
                current.append(target)
    return rules, variables


def script_files(repo=REPO):
    """Every file under scripts/ by basename (and module name for .py)."""
    names, modules = {}, {}
    root = repo / "scripts"
    for path in root.rglob("*"):
        if not path.is_file() or "__pycache__" in path.parts:
            continue
        rel = str(path.relative_to(repo))
        names.setdefault(path.name, set()).add(rel)
        if path.suffix == ".py" and path.parent == root:
            modules[path.stem] = rel
    return names, modules


class Deriver:
    """Derives lanes' script lists, sharing parses and file reads across lanes."""

    def __init__(self, makefile_text, repo=REPO, files=None):
        self.repo = repo
        self.rules, self.variables = parse_makefile(makefile_text)
        self.names, self.modules = files if files is not None else script_files(repo)
        self.bodies = {}
        self.scans = {}

    def body(self, rel):
        """The file's text without the prose that never runs, or None."""
        if rel not in self.bodies:
            path = self.repo / rel
            body = None
            if path.is_file() and path.suffix in TEXT_SUFFIXES:
                try:
                    body = path.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    body = None
            if body is not None:
                # Whole-line comments and docstrings never run: prose naming
                # land.sh must not pull the land machinery into every lane.
                body = COMMENT_LINE.sub("", body)
                if path.suffix == ".py":
                    body = DOCSTRING.sub(r"\1", body)
            self.bodies[rel] = body
        return self.bodies[rel]

    def scan(self, text, from_makefile, is_python):
        """(variables, targets, paths) TEXT names; cached, as lanes share files."""
        cache_key = (text, from_makefile, is_python)
        if cache_key not in self.scans:
            make_text = text if from_makefile else "\n".join(MAKE_LINE.findall(text))
            variables = [n for n in VAR_REF.findall(make_text) if n in self.variables]
            make_words = set(WORD.findall(make_text))
            targets = [w for w in make_words if w in self.rules]
            paths = [ref.rstrip(".") for ref in PATH_REF.findall(text)]
            for word in set(WORD.findall(text)):
                paths.extend(self.names.get(word, ()))
            if is_python and not from_makefile:
                for frm, imp in IMPORT.findall(text):
                    for module in ([frm] if frm else [m.strip().split(" ")[0] for m in imp.split(",")]):
                        if module in self.modules:
                            paths.append(self.modules[module])
            self.scans[cache_key] = (variables, targets, paths)
        return self.scans[cache_key]

    def derive(self, lane):
        """Return {scripts/ file: why it is needed} for LANE."""
        # (text, from_makefile, origin): targets and variables are followed
        # in Makefile text, and in a script only on lines that run make.
        texts = [(line, True, f"recipe of {lane}") for line in self.rules.get(lane, ([], []))[1]]
        seen_targets, seen_vars, seen_paths = {lane}, set(), set()
        result = {}
        while texts:
            text, from_makefile, origin = texts.pop()
            variables, targets, paths = self.scan(text, from_makefile, origin.endswith(".py"))
            for name in variables:
                if name not in seen_vars:
                    seen_vars.add(name)
                    texts.append((self.variables[name], True, f"$({name}) via {origin}"))
            for word in targets:
                if word not in seen_targets:
                    seen_targets.add(word)
                    prereqs, recipe = self.rules[word]
                    why = f"target {word} via {origin}"
                    texts.extend((line, True, why) for line in recipe)
                    texts.append((" ".join(prereqs), True, why))
            refs = dict.fromkeys(paths, origin)
            for rel, via in refs.items():
                if rel in seen_paths:
                    continue
                seen_paths.add(rel)
                if not (self.repo / rel).is_file():
                    continue
                if rel.startswith("scripts/"):
                    result[rel] = via
                body = None if rel in NOT_SCANNED else self.body(rel)
                if body is not None:
                    texts.append((body, rel.endswith(".mk"), rel))
        return result


def derive(lane, makefile_text, repo=REPO, files=None):
    return set(Deriver(makefile_text, repo, files).derive(lane))


def required_default(inv, deriver):
    """The qemu_default "scripts" list: derived files no shared pattern covers."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import lane_inputs  # noqa: E402  (imported late: lane_inputs is the key module)
    need = {}
    for lane in inv.get("cacheable", []):
        if lane in inv.get("lanes", {}):
            continue
        for rel, why in deriver.derive(lane).items():
            if not lane_inputs._matches(rel, inv.get("shared", [])):
                need.setdefault(rel, f"{lane}: {why}")
    return need


def main(argv):
    path = REPO / "scripts" / "lane_inputs.json"
    inv = json.loads(path.read_text(encoding="utf-8"))
    deriver = Deriver((REPO / "Makefile").read_text(encoding="utf-8"))
    if argv == ["print"]:
        for rel in sorted(required_default(inv, deriver)):
            print(rel)
        return 0
    if len(argv) == 2 and argv[0] == "print":
        for rel, why in sorted(deriver.derive(argv[1]).items()):
            print(f"{rel}  <- {why}")
        return 0
    if argv == ["update"]:
        inv["qemu_default"]["scripts"] = sorted(required_default(inv, deriver))
        path.write_text(json.dumps(inv, indent=1) + "\n", encoding="utf-8")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
