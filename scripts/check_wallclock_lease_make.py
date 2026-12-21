#!/usr/bin/env python3
"""No wall-clock timeout around a make whose recipe queues for a lease.

GitHub issue #1967: slowcheck_kernel_net_readiness.py ran
`make _kernelcheck-production-qemu` under `subprocess.run(timeout=60)`. That
recipe waits for vCPUs (vcpu_lease_run) before any guest runs, so the 60 s
counted the queue behind other lanes as boot time: five worker slowchecks
failed behind other lanes and passed alone. GitHub issue #1977 surveyed the
other controls (none had the shape) and adds this rule so a new one cannot
appear: a lease-taking make is bounded by guest time through
scripts/lease_guest_budget.py's supervised(), never by a wall clock.

A make target is lease-taking when its recipe, or a Makefile variable its
recipe expands, names vcpu_lease_run, a resource_lease_ function (not the
status reports), WORKER_LAND_WAIT, or a tracked runner that takes a lease
itself (a shell script calling resource_lease_acquire or
resource_lease_vcpu_acquire, a Python one importing qemu_vcpu_lease), or when it depends on or sub-makes such a target. Refused:

- Python: a subprocess call whose argv starts with "make", names a
  lease-taking target, and passes timeout=;
- shell (scripts/*.sh) and Makefile recipe lines: `timeout ... make <target>`
  (or `$(MAKE)`) naming a lease-taking target.

A dry run (`make -n`, `-pnq`, `--dry-run`, `--just-print`) takes no lease
and is allowed. The rule is lexical: a target built from a variable, or a
make spawned through another program, is not seen.
"""

import ast
import pathlib
import re
import subprocess
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parents[1]
LEASE_WORD = re.compile(r"\bvcpu_lease_run\b|\bresource_lease_(?!(?:vcpu_)?status\b)[a-z_]+"
                        r"|\bWORKER_LAND_WAIT\b")
# A runner script that takes a lease itself (the vCPU budget or a board).
RUNNER_SH = re.compile(r"^[^#\n]*\bresource_lease_(?:vcpu_)?acquire\b", re.M)
RUNNER_PY = re.compile(r"^\s*(?:import|from)\s+qemu_vcpu_lease\b", re.M)
LIBRARIES = {"qemu.sh", "vcpu_lease.sh", "vcpu_lease_run.sh", "resource_lease.sh",
             "slowcheck_resource_lease.sh", "qemu_vcpu_lease.py"}
RULE = re.compile(r"^([A-Za-z0-9_.%/-][^:=#]*?)\s*:(?!=)\s*([^=;#]*)")
ASSIGN = re.compile(r"^(?:export\s+|override\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*[:+?!]?=\s*(.*)")
VAR_REF = re.compile(r"\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]")
SUBMAKE = re.compile(r"\$[({]MAKE[)}]|\bmake\b")
SH_TIMED_MAKE = re.compile(r"\btimeout\b[^\n;|&]*?(?:\$[({]MAKE[)}]|\bmake\b)([^\n;|&]*)")
SPAWNERS = {"run", "Popen", "call", "check_call", "check_output"}


def runner_names(files):
    """Tracked scripts that take a lease themselves; a recipe naming one leases."""
    names = set()
    for name in files:
        path = ROOT / name
        if path.name in LIBRARIES or path.name.startswith(("check_", "slowcheck_")):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if RUNNER_SH.search(text) if name.endswith(".sh") else RUNNER_PY.search(text):
            names.add(path.name)
    return names


def lease_targets(makefile_text, runners=()):
    """Targets of MAKEFILE_TEXT whose recipe can wait for a lease, directly, by
    a variable, through a RUNNERS script, a prerequisite or a sub-make."""
    lease_word = re.compile(LEASE_WORD.pattern + "".join(
        "|" + re.escape(r) + r"\b" for r in sorted(runners)))
    variables, rules, current = {}, {}, None
    for line in makefile_text.replace("\\\n", " ").splitlines():
        if line.startswith("\t"):
            if current:
                for name in current:
                    rules[name][1].append(line)
            continue
        assign = ASSIGN.match(line)
        if assign:
            variables.setdefault(assign.group(1), []).append(assign.group(2))
            current = None
            continue
        rule = RULE.match(line)
        if rule and not line.startswith((".PHONY", "#")):
            current = rule.group(1).split()
            prereqs = rule.group(2).split()
            for name in current:
                rules.setdefault(name, ([], []))[0].extend(prereqs)
        elif line.strip() and not line.startswith("#"):
            current = None
    leasing_vars = {name for name, values in variables.items()
                    if any(lease_word.search(v) for v in values)}
    changed = True
    while changed:
        changed = False
        for name, values in variables.items():
            if name not in leasing_vars and any(
                    set(VAR_REF.findall(v)) & leasing_vars for v in values):
                leasing_vars.add(name)
                changed = True
    leasing = set()
    changed = True
    while changed:
        changed = False
        for name, (prereqs, recipe) in rules.items():
            if name in leasing:
                continue
            text = "\n".join(recipe)
            words = set(re.findall(r"[A-Za-z0-9_.%/-]+", text))
            submade = any(SUBMAKE.search(line) and words & leasing for line in recipe)
            if lease_word.search(text) or set(VAR_REF.findall(text)) & leasing_vars \
                    or set(prereqs) & leasing or submade:
                leasing.add(name)
                changed = True
    return leasing


def dry(words):
    return any(w in ("--dry-run", "--just-print", "--recon") or
               (re.fullmatch(r"-[A-Za-z]+", w) and "n" in w[1:]) for w in words)


def python_problems(name, text, targets):
    found = []
    for node in ast.walk(ast.parse(text)):
        if not (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr in SPAWNERS and node.args
                and isinstance(node.args[0], (ast.List, ast.Tuple)) and node.args[0].elts):
            continue
        words = [e.value for e in node.args[0].elts
                 if isinstance(e, ast.Constant) and isinstance(e.value, str)]
        if not words or words[0] != "make" or not isinstance(node.args[0].elts[0], ast.Constant):
            continue
        hit = sorted(set(words[1:]) & targets)
        if hit and not dry(words) and any(k.arg == "timeout" for k in node.keywords):
            found.append(f"{name}:{node.lineno}: a wall-clock timeout= around `make "
                         f"{' '.join(hit)}`, which queues for a lease; bound it by guest "
                         f"time with lease_guest_budget.supervised() (#1977)")
    return found


def shell_problems(name, text, targets):
    found = []
    for number, line in enumerate(text.replace("\\\n", " ").splitlines(), 1):
        code = line.split("#", 1)[0] if not name.endswith("Makefile") else line
        for match in SH_TIMED_MAKE.finditer(code):
            words = re.findall(r"[-A-Za-z0-9_.%/]+", match.group(1))
            hit = sorted(set(words) & targets)
            if hit and not dry(words):
                found.append(f"{name}:{number}: `timeout ... make {' '.join(hit)}` bounds "
                             f"a lease queue by wall clock; bound it by guest time "
                             f"(lease_guest_budget.supervised(), #1977)")
    return found


def controls():
    makefile = ("Q = bash scripts/vcpu_lease_run.sh 4\n"
                "_boot:\n\t$(Q) run.sh\n"
                "outer: _boot\n\t@true\n"
                "sub:\n\t$(MAKE) _boot\n"
                "plain:\n\techo hi\n"
                "status:\n\tresource_lease_status\n"
                "R = bash scripts/run_x_qemutest.sh\n"
                "guest:\n\t$(R)\n")
    targets = lease_targets(makefile, {"run_x_qemutest.sh"})
    if targets != {"_boot", "outer", "sub", "guest"}:
        return f"lease targets of the planted Makefile were {sorted(targets)}"
    # The exact pre-#1967 shape of slowcheck_kernel_net_readiness.py.
    old = ('import subprocess\n'
           'done = subprocess.run(["make", "--no-print-directory", "-s", "_boot",\n'
           '                       "X=2"], cwd=".", capture_output=True, timeout=60)\n')
    cases = [
        (python_problems, old, 1),
        (python_problems, old.replace(", timeout=60", ""), 0),
        (python_problems, old.replace('"-s"', '"-n"'), 0),
        (python_problems, old.replace('"_boot"', '"plain"'), 0),
        (python_problems, 'supervised(["make", "_boot"], marks, guest_budget=60)\n', 0),
        (shell_problems, 'out=$(timeout 60 make -s outer)\n', 1),
        (shell_problems, 'timeout 60 make -n outer\n', 0),
        (shell_problems, 'timeout 60 make plain; make outer\n', 0),
        (shell_problems, '\ttimeout 9 $(MAKE) sub\n', 1),
    ]
    for check, text, want in cases:
        got = len(check("x.py" if check is python_problems else "x.sh", text, targets))
        if got != want:
            return f"{check.__name__} gave {got} findings for {text!r}, expected {want}"
    return None


def main():
    broken = controls()
    if broken:
        print(f"FAIL wallclock-lease-make: the check's own controls no longer behave: {broken}")
        return 1
    files = subprocess.run(["git", "ls-files", "scripts/*.py", "scripts/*.sh", "kernel/tests/*.py"],
                           cwd=ROOT, check=True, capture_output=True, text=True).stdout.split()
    targets = lease_targets((ROOT / "Makefile").read_text(encoding="utf-8"), runner_names(files))
    if not {"_kernelcheck-production-qemu", "kernelcheck-qemu-main", "kernelsh-qemu"} <= targets:
        print("FAIL wallclock-lease-make: _kernelcheck-production-qemu is no longer found "
              "lease-taking; the Makefile scan has drifted (#1977)")
        return 1
    found = shell_problems("Makefile", (ROOT / "Makefile").read_text(encoding="utf-8"), targets)
    for name in files:
        if name.endswith("check_wallclock_lease_make.py"):
            continue
        text = (ROOT / name).read_text(encoding="utf-8", errors="replace")
        found += (python_problems if name.endswith(".py") else shell_problems)(name, text, targets)
    if found:
        print("FAIL wallclock-lease-make:")
        for line in found:
            print(f"  {line}")
        return 1
    report_pass("wallclock-lease-make",
                f"no control bounds one of the {len(targets)} lease-taking make targets "
                f"by a wall-clock timeout",
                targets=len(targets), files=len(files) + 1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
