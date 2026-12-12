#!/usr/bin/env python3
"""GitHub issue #845: negative controls patch text only through replace_once.

str.replace(old, new, 1) patches the FIRST occurrence; when the anchor is
not unique a control can silently plant its defect somewhere else and
still pass (#843). Every scripts/*controls*.py, and the other scripts that
plant defects in tracked sources, must call control_patch.replace_once
instead, which refuses an anchor that does not occur exactly once.

Files that mutate a generated capture whose first record is the intended
target are listed in EXEMPT with the reason.
"""

import ast
import functools
from pathlib import Path
import sys

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
EXTRA = ()
CAPTURE = ("mutates a generated capture or log, where the first record is "
           "the intended target by construction")
EXEMPT = {
    "check_pool_space_controls.py": CAPTURE,
    "check_pool_retention_controls.py": CAPTURE,
    "check_pool_replay_controls.py": CAPTURE,
    "check_service_space_controls.py": CAPTURE,
    "slowcheck_profile_kernel_samples_controls.py": CAPTURE,
    "slowcheck_profile_kernel_workload_controls.py": CAPTURE,
}


@functools.lru_cache(maxsize=None)
def parsed(source: str):
    """One parse per source: three rules walk the same controls."""
    return ast.parse(source)


@functools.lru_cache(maxsize=None)
def nodes(source: str) -> tuple:
    """Every node of the source, walked once and shared by the rules."""
    return tuple(ast.walk(parsed(source)))


def first_occurrence_calls(source: str) -> list[int]:
    lines = []
    for node in nodes(source):
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr == "replace" and len(node.args) == 3
                and isinstance(node.args[2], ast.Constant)
                and node.args[2].value == 1):
            lines.append(node.lineno)
    return sorted(lines)


def _has_len_call(node) -> bool:
    return any(isinstance(n, ast.Call) and isinstance(n.func, ast.Name)
               and n.func.id == "len" for n in ast.walk(node))


def splice_calls(source: str) -> list[int]:
    """GitHub issue #904: `text[:at] + new + text[at + len(old):]`, a patch
    at a position found by index/find, retargets as silently as
    str.replace(..., 1) when an earlier copy appears."""
    lines = []
    for node in nodes(source):
        if not (isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add)):
            continue
        subs = [n for n in ast.walk(node) if isinstance(n, ast.Subscript)
                and isinstance(n.slice, ast.Slice)]
        head = any(s.slice.lower is None and s.slice.upper is not None for s in subs)
        tail = any(s.slice.lower is not None and s.slice.upper is None
                   and _has_len_call(s.slice.lower) for s in subs)
        if head and tail:
            lines.append(node.lineno)
    return sorted(set(lines))


# GitHub issue #1695 (D2649): a control ran a gate (ci_time_budget.project)
# and dropped the status it returned, so the gate could never fail its lane.
# A function that returns a literal nonzero status is a gate; a control that
# calls one as a bare statement throws its verdict away. A call that expects
# the gate to exit instead (try ... except SystemExit) is not dropping it.
def _own_returns(function) -> list:
    found, stack = [], list(function.body)
    while stack:
        node = stack.pop()
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)):
            continue
        if isinstance(node, ast.Return) and node.value is not None:
            found.append(node.value)
        stack.extend(ast.iter_child_nodes(node))
    return found


def _is_failure(value) -> bool:
    """`return 1`, `return 2`, or a conditional with 1 on either side."""
    if isinstance(value, ast.Constant):
        return type(value.value) is int and value.value in (1, 2)
    return isinstance(value, ast.IfExp) and (_is_failure(value.body)
                                             or _is_failure(value.orelse))


def gate_lookup(modules: dict[str, str]):
    """is_gate(module, function): the function is top level in `modules`
    (or else scripts/<module>.py) and returns a literal failure status.
    Lazy and cached: only the callees of bare calls are ever examined."""
    @functools.lru_cache(maxsize=None)
    def is_gate(module: str, function: str) -> bool:
        source = modules.get(module + ".py")
        path = ROOT / "scripts" / (module + ".py")
        if source is None and path.is_file():
            source = path.read_text(encoding="utf-8")
        if source is None:
            return False
        return any(isinstance(node, ast.FunctionDef) and node.name == function
                   and any(map(_is_failure, _own_returns(node)))
                   for node in parsed(source).body)
    return is_gate


def dropped_status_calls(name: str, source: str, is_gate) -> list[int]:
    tree = parsed(source)
    module = name.removesuffix(".py")
    bound = {node.name: module for node in tree.body if isinstance(node, ast.FunctionDef)}
    calls, guards = [], []
    for node in nodes(source):
        if isinstance(node, ast.ImportFrom) and node.module:
            for alias in node.names:
                bound[alias.asname or alias.name] = node.module
        elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
            calls.append(node)
        elif isinstance(node, ast.Try) and any(
                handler.type is not None and "SystemExit" in ast.unparse(handler.type)
                for handler in node.handlers):
            guards.append(node)
    guarded = {id(inner) for node in guards for stmt in node.body
               for inner in ast.walk(stmt)}
    lines = []
    for node in calls:
        if id(node) in guarded:
            continue
        function = node.value.func
        if isinstance(function, ast.Name) and function.id in bound:
            key = (bound[function.id], function.id)
        elif isinstance(function, ast.Attribute) and isinstance(function.value, ast.Name):
            key = (function.value.id, function.attr)
        else:
            continue
        if is_gate(*key):
            lines.append(node.lineno)
    return lines


def problems(files: dict[str, str], is_gate=lambda module, function: False) -> list[str]:
    found = []
    for name, source in sorted(files.items()):
        if name in EXEMPT or name == "control_patch.py":
            continue
        for line in first_occurrence_calls(source):
            found.append(f"scripts/{name}:{line}: str.replace(..., 1) in a control; "
                         "use control_patch.replace_once (GitHub issue #845)")
        for line in splice_calls(source):
            found.append(f"scripts/{name}:{line}: a splice at a found position in a "
                         "control; use control_patch.replace_once or "
                         "replace_in_function (GitHub issue #904)")
        for line in dropped_status_calls(name, source, is_gate):
            found.append(f"scripts/{name}:{line}: a gate's returned status is "
                         "dropped; check it, or the gate can never fail (#1695)")
    return found


def members() -> dict[str, str]:
    files = {}
    for path in sorted((ROOT / "scripts").glob("*.py")):
        if "controls" in path.name or path.name in EXTRA:
            files[path.name] = path.read_text(encoding="utf-8")
    return files


def main() -> int:
    files = members()
    for name in EXEMPT:
        if name not in files:
            print(f"FAIL control-replace-once: exempt file scripts/{name} no longer exists")
            return 1
    # Negative control: a planted first-occurrence patch is caught.
    planted = {"planted_controls.py": "text = 'a'\ntext = text.replace('a', 'b', 1)\n"}
    if not problems(planted):
        print("FAIL control-replace-once: planted str.replace(..., 1) passed")
        return 1
    # #904: a splice at a found position is caught too.
    spliced = {"spliced_controls.py":
               "at = text.index(old)\ntext = text[:at] + new + text[at + len(old):]\n"}
    if not problems(spliced):
        print("FAIL control-replace-once: planted splice passed")
        return 1
    # Positive control: the helper call is accepted.
    clean = {"clean_controls.py":
             "from control_patch import replace_once\nreplace_once('a', 'a', 'b')\n"}
    if problems(clean):
        print("FAIL control-replace-once: replace_once was refused")
        return 1
    # The helper refuses a repeated anchor and a missing one.
    from control_patch import ControlAnchorError, replace_once
    for text in ("xx", ""):
        try:
            replace_once(text, "x", "y")
        except ControlAnchorError:
            continue
        print(f"FAIL control-replace-once: replace_once accepted {text!r}")
        return 1
    # #1695: a dropped gate status is caught, a checked or exit-expecting
    # call is not.
    gate = {"gate.py": "def project(argv):\n    return 1 if argv else 0\n"}
    is_gate = gate_lookup(gate)
    for source, want in (
            ("from gate import project\nproject([])\n", True),
            ("import gate\ngate.project([])\n", True),
            ("from gate import project\nif project([]) != 0:\n    raise SystemExit(1)\n", False),
            ("from gate import project\ntry:\n    project([])\nexcept SystemExit:\n    pass\n", False)):
        if bool(problems({"planted_controls.py": source}, is_gate)) != want:
            print(f"FAIL control-replace-once: dropped-status control {source!r} "
                  f"was {'passed' if want else 'refused'}")
            return 1
    found = problems(files, gate_lookup(files))
    if found:
        for line in found:
            print(f"FAIL control-replace-once: {line}")
        return 1
    report_pass("control-replace-once",
                f"{len(files) - len(EXEMPT)} control scripts patch through replace_once; "
                f"{len(EXEMPT)} exempt with a reason; no gate status is dropped; 9 self-controls",
                scripts=len(files))
    return 0


if __name__ == "__main__":
    sys.exit(main())
