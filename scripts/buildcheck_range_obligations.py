#!/usr/bin/env python3
"""Re-check every refinement range the compiler derived, with z3.

GitHub issue #952. `takibi --facts DIR` writes one SMT-LIB
file per distinct derived range (lib/range_obligation.ml; the format is in
docs/RANGE_OBLIGATIONS.md). Each file asserts that some input inside its
known range makes the machine operation, at its own bit width, land outside
the derived range. So:

  unsat           the range is proved
  sat             the checker's interval arithmetic is wrong; the
                  counterexample (z3's model) is printed with the sites
  unknown/timeout fails too: an obligation nobody proved is not proved

Usage:
  buildcheck_range_obligations.py DIR          check a compiler's output
  buildcheck_range_obligations.py --compare-solvers DIR [DIR ...]
                                               replay exact files with pinned
                                               z3 and cvc5, without caching
  buildcheck_range_obligations.py --compare-control
                                               test replay verdict handling
                                               without fetching solvers
  buildcheck_range_obligations.py --control TAKIBI
                                               failing control: compile a
                                               Sub with #935's rule planted
                                               and a max with #961's range
                                               (#984), and require a
                                               counterexample for each
  buildcheck_range_obligations.py --control-compiles TAKIBI
                                               only compile the failing
                                               control, without z3: langcheck
                                               runs this, so a compiler change
                                               that stops the control compiling
                                               fails before modelcheck

z3 is the version pinned in scripts/fetch_model_tools.sh (TAKIBI_Z3 names
another binary). Verdicts are cached by obligation digest and z3 version
under the model-tools directory, so an unchanged obligation is not solved
twice; only `unsat` is cached. GitHub issue #985: the cache key and the
in-run sharing use the obligation's canonical form (atoms renamed), and the
obligations run in a few long-lived z3 processes, `(reset)` between them; any
verdict but `unsat` is re-solved alone for the report.
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parents[1]
FETCH = ROOT / "scripts" / "fetch_model_tools.sh"
HEADER = "; takibi-range-obligation v2"
# GitHub issue #954: initialization coverage claims (lib/init_pred.ml) share
# the directory, naming and cache. Their cold z3 time has a budget, reported
# as a share like the #923 compile allocation budget.
INIT_HEADER = "; takibi-init-obligation v1"
# 5.0 s, 5.5 s since #1957 slice 2b, 10 s since 2026-12-26 (maintainer):
# docs/VERIFICATION_DESIGN.md, "Budget". Past INIT_NOTE_SECONDS a NOTE names
# the kernel and its share, so growth is seen before a land is refused (#1999).
INIT_BUDGET_SECONDS = 10.0
INIT_NOTE_SECONDS = 5.0
INIT_STATS = {"count": 0, "seconds": 0.0}
# GitHub issue #798: the index obligations' share of the same budget, on
# its own report line (DECISIONS.md 2026-10-25).
INDEX_RULE = "\n; rule: index\n"
INDEX_STATS = {"count": 0, "seconds": 0.0}
# GitHub issue #1564: the layout-value obligations (size-value and
# offset-value: constant layout arithmetic, not init coverage) share the
# init header but have their own cold-time budget line, so the init budget
# keeps measuring init obligations alone. Measured on 2026-12-09: 0.55 s
# cold on RPi5 (89 forms) and 0.32 s on QEMU (68), at a load average near
# 19; the limit keeps about 2x headroom (docs/VERIFICATION_DESIGN.md).
# GitHub issue #1580 adds align-value (alignof) to the same line.
LAYOUT_RULES = ("\n; rule: size-value\n", "\n; rule: offset-value\n",
                "\n; rule: align-value\n")
LAYOUT_BUDGET_SECONDS = 1.0
LAYOUT_STATS = {"count": 0, "seconds": 0.0}


def budget_stats(body: str) -> list[dict]:
    """The budget counters an obligation's cold time is charged to."""
    if not body.startswith(INIT_HEADER):
        return []
    if any(rule in body for rule in LAYOUT_RULES):
        return [LAYOUT_STATS]
    return [INIT_STATS] + ([INDEX_STATS] if INDEX_RULE in body else [])
TIMEOUT_SECONDS = 20


def z3_version_pinned() -> str:
    match = re.search(r"^Z3_VERSION=(\S+)$", FETCH.read_text(), re.MULTILINE)
    if match is None:
        sys.exit("buildcheck_range_obligations: Z3_VERSION not found in "
                 "scripts/fetch_model_tools.sh")
    return match.group(1)


def tools_root(*args: str) -> pathlib.Path:
    out = subprocess.run(["bash", str(FETCH), *args], check=True, text=True,
                         stdout=subprocess.PIPE)
    return pathlib.Path(out.stdout.strip().splitlines()[-1])


def find_z3() -> tuple[str, pathlib.Path | None]:
    """The z3 binary, and the cache directory (None: no cache)."""
    override = os.environ.get("TAKIBI_Z3")
    if override:
        return override, None
    version = z3_version_pinned()
    root = tools_root()
    z3 = root / f"z3-{version}" / "bin" / "z3"
    cache = root / f"range-obligation-cache-z3-{version}"
    cache.mkdir(exist_ok=True)
    return str(z3), cache


def split(text: str) -> tuple[list[str], str]:
    """Site lines, and the text whose MD5 is the obligation's identity."""
    sites, body = [], []
    for line in text.splitlines(keepends=True):
        if line.startswith("; site: "):
            sites.append(line[len("; site: "):].strip())
        else:
            body.append(line)
    return sites, "".join(body)


def read_obligation(path: pathlib.Path) -> tuple[list[str], str, str]:
    return parse_obligation(path, path.read_text())


def parse_obligation(path: pathlib.Path, text: str) -> tuple[list[str], str, str]:
    sites, body = split(text)
    if not text.startswith((HEADER, INIT_HEADER)):
        raise ValueError(f"{path.name}: not a v1 range or init obligation")
    digest = hashlib.md5(body.encode()).hexdigest()
    if digest != path.stem:
        raise ValueError(f"{path.name}: content digest is {digest}")
    return sites, body, text


def obligation_forms(body: str) -> list:
    """Read the unquoted S-expression subset emitted by Takibi."""
    stack: list[list] = [[]]
    for token in re.findall(r";[^\n]*|[()]|[^\s();]+", body):
        if token.startswith(";"):
            continue
        if token == "(":
            stack.append([])
        elif token == ")":
            if len(stack) == 1:
                raise ValueError("unexpected closing parenthesis")
            form = stack.pop()
            stack[-1].append(form)
        else:
            if not re.fullmatch(r"[A-Za-z0-9_#<>=+*-]+", token):
                raise ValueError(f"unsupported SMT token {token!r}")
            stack[-1].append(token)
    if len(stack) != 1:
        raise ValueError("unclosed parenthesis")
    return stack[0]


def smt_numeral(term: object) -> bool:
    return isinstance(term, str) and bool(re.fullmatch(r"[0-9]+", term))


def lia_coefficient(term: object) -> bool:
    return smt_numeral(term) or (
        isinstance(term, list) and len(term) == 2 and term[0] == "-"
        and smt_numeral(term[1]))


def validate_term(term: object, logic: str) -> None:
    common = {"and", "or", "not", "=", "ite"}
    bv = {"bvadd", "bvsub", "bvmul", "bvand", "bvudiv", "bvsdiv",
          "bvurem", "bvsrem", "bvslt", "bvsle", "bvsgt", "bvult", "bvugt"}
    lia = {"+", "-", "*", "<", "<=", ">=", ">", "mod"}
    operators = common | (bv if logic == "QF_BV" else lia)
    pending = [term]
    while pending:
        part = pending.pop()
        if isinstance(part, str):
            continue
        if not part:
            raise ValueError("empty term")
        head, *arguments = part
        if isinstance(head, list):
            if (logic != "QF_BV" or len(arguments) != 1 or
                    len(head) < 2 or head[0] != "_" or
                    (head[1], len(head)) not in
                    (("extract", 4), ("zero_extend", 3), ("sign_extend", 3)) or
                    not all(smt_numeral(index) for index in head[2:])):
                raise ValueError("unsupported indexed operator")
        elif head not in operators:
            raise ValueError(f"unsupported {logic} operator {head!r}")
        elif head == "*" and sum(not lia_coefficient(arg) for arg in arguments) > 1:
            raise ValueError("nonlinear multiplication in QF_LIA")
        elif head == "mod" and (len(arguments) != 2 or
                                not smt_numeral(arguments[1]) or
                                int(arguments[1]) == 0):
            raise ValueError("QF_LIA mod requires a positive literal divisor")
        pending.extend(arguments)


def validate_fragment(body: str) -> None:
    forms = obligation_forms(body)
    if not forms or forms[0] not in (["set-logic", "QF_BV"], ["set-logic", "QF_LIA"]):
        raise ValueError("expected set-logic QF_BV or QF_LIA")
    if len(forms) < 3 or forms[-1] != ["check-sat"]:
        raise ValueError("expected declarations and assertions before one check-sat")
    logic = forms[0][1]
    for form in forms[1:-1]:
        match form:
            case ["assert", term]:
                validate_term(term, logic)
                continue
            case ["declare-const", str(), sort] | ["declare-fun", str(), [], sort]:
                pass
            case ["define-fun", str(), [], sort, value]:
                validate_term(value, logic)
            case _:
                raise ValueError("unsupported command or non-nullary function")
        if sort == "Bool" or (logic == "QF_LIA" and sort == "Int"):
            continue
        if (logic == "QF_BV" and isinstance(sort, list) and len(sort) == 3
                and sort[:2] == ["_", "BitVec"] and smt_numeral(sort[2])
                and int(sort[2]) > 0):
            continue
        raise ValueError(f"unsupported {logic} sort {sort!r}")


def replay_verdict(command: list[str], text: str) -> str:
    try:
        result = subprocess.run(
            command, input=text, capture_output=True, encoding="utf-8",
            timeout=TIMEOUT_SECONDS + 10)
    except subprocess.TimeoutExpired:
        return "timeout"
    except OSError as error:
        return f"error: {error}"
    answer = result.stdout.strip()
    if result.returncode == 0 and answer in {"sat", "unsat", "unknown"} and not result.stderr:
        return answer
    return f"error (exit {result.returncode}): {(result.stderr or result.stdout).strip()}"


def read_corpus(directory: pathlib.Path) -> dict[pathlib.Path, bytes]:
    files = sorted(path for path in directory.iterdir() if path.name.endswith(".smt2"))
    return {path: path.read_bytes() for path in files}


def corpus_manifest(files: dict[pathlib.Path, bytes]) -> dict[str, str]:
    return {path.name: hashlib.sha256(blob).hexdigest() for path, blob in files.items()}


def replay_corpus(files: dict[pathlib.Path, bytes], z3: list[str], cvc5: list[str]) -> int:
    failures = 0
    for path, blob in files.items():
        try:
            sites, body, text = parse_obligation(path, blob.decode("utf-8"))
        except ValueError as error:
            print(f"FAIL solver-replay: {path}: {error}")
            failures += 1
            continue
        where = ", ".join(sites) or "no source site"
        try:
            validate_fragment(body)
        except ValueError as error:
            print(f"FAIL solver-replay: {path} ({where}): {error}")
            failures += 1
            continue
        z3_answer = replay_verdict(z3, text)
        cvc5_answer = replay_verdict(cvc5, text)
        if z3_answer != "unsat" or cvc5_answer != "unsat":
            print(f"FAIL solver-replay: {path} ({where}): "
                  f"z3={z3_answer}; cvc5={cvc5_answer}")
            failures += 1
    return int(failures != 0)


def compare_corpora(directories: list[pathlib.Path], z3: list[str], cvc5: list[str]) -> int:
    snapshots = []
    for directory in directories:
        try:
            files = read_corpus(directory)
            if not files:
                raise ValueError("no obligations")
        except (OSError, ValueError) as error:
            print(f"FAIL solver-replay: {directory}: {error}")
            return 1
        snapshots.append((directory, files, corpus_manifest(files)))

    failures = sum(replay_corpus(files, z3, cvc5) for _, files, _ in snapshots)
    for directory, _, expected in snapshots:
        try:
            actual = corpus_manifest(read_corpus(directory))
        except OSError as error:
            print(f"FAIL solver-replay: {directory}: corpus unavailable after replay: {error}")
            failures += 1
            continue
        if actual != expected:
            added = sorted(actual.keys() - expected.keys())
            removed = sorted(expected.keys() - actual.keys())
            changed = sorted(name for name in actual.keys() & expected.keys()
                             if actual[name] != expected[name])
            print(f"FAIL solver-replay: {directory}: corpus changed during replay "
                  f"(added={added}, removed={removed}, changed={changed})")
            failures += 1
    if failures:
        return 1

    for directory, _, manifest in snapshots:
        receipt = {"directory": str(directory), "sha256": manifest}
        print("solver-replay manifest: " + json.dumps(receipt, sort_keys=True))
        report_pass("solver-replay",
                    f"z3 and cvc5 both return unsat for every exact file in {directory}",
                    obligations=len(manifest))
    return 0


def compare_solvers(directories: list[str]) -> int:
    root = tools_root("--cvc5")
    cvc5_pin = re.search(r"^CVC5_VERSION=(\S+)$", FETCH.read_text(), re.MULTILINE)
    if cvc5_pin is None:
        sys.exit("buildcheck_range_obligations: CVC5_VERSION not found in "
                 "scripts/fetch_model_tools.sh")
    z3 = [str(root / f"z3-{z3_version_pinned()}" / "bin" / "z3"),
          f"-T:{TIMEOUT_SECONDS}", "-in"]
    cvc5 = [str(root / f"cvc5-{cvc5_pin.group(1)}" / "bin" / "cvc5"),
            "--lang=smt2", f"--tlimit-per={TIMEOUT_SECONDS * 1000}"]
    return compare_corpora([pathlib.Path(directory) for directory in directories], z3, cvc5)


def compare_control() -> int:
    from contextlib import redirect_stdout
    from io import StringIO
    from unittest.mock import patch

    with tempfile.TemporaryDirectory() as tmp:
        directory = pathlib.Path(tmp)
        body = f"{HEADER}\n(set-logic QF_BV)\n(assert false)\n(check-sat)\n"
        path = directory / f"{hashlib.md5(body.encode()).hexdigest()}.smt2"
        path.write_text(body.replace(HEADER + "\n", HEADER + "\n; site: control.tkb:7:4\n", 1))
        unsat = subprocess.CompletedProcess([], 0, "unsat\n", "")
        for result, expected, diagnostic in [
            (unsat, 0, "both return unsat"),
            (subprocess.CompletedProcess([], 0, "sat\n", ""), 1, "cvc5=sat"),
            (subprocess.CompletedProcess([], 0, "unknown\n", ""), 1, "cvc5=unknown"),
            (subprocess.TimeoutExpired([], 1), 1, "cvc5=timeout"),
            (subprocess.CompletedProcess([], 2, "unsat\n", ""), 1, "cvc5=error (exit 2)"),
        ]:
            output = StringIO()
            with patch("subprocess.run", side_effect=[unsat, result]), redirect_stdout(output):
                status = compare_corpora([directory], ["z3"], ["cvc5"])
            report = output.getvalue()
            if expected == 0:
                receipt = {"directory": str(directory), "sha256": {
                    path.name: hashlib.sha256(path.read_bytes()).hexdigest(),
                }}
                diagnostic = "solver-replay manifest: " + json.dumps(receipt, sort_keys=True)
            if status != expected or diagnostic not in report or (
                    expected and "control.tkb:7:4" not in report):
                print(f"FAIL solver-replay control: status={status}, report={report}")
                return 1
        original = path.read_text()

        def replace_after_validation(*args, **kwargs):
            path.write_text("(set-logic ALL)\n(assert true)\n(check-sat)\n")
            return unsat

        output = StringIO()
        with patch("subprocess.run", side_effect=replace_after_validation) as run, redirect_stdout(output):
            status = compare_corpora([directory], ["z3", "-in"], ["cvc5", "--lang=smt2"])
        inputs = [(call.args[0], call.kwargs.get("input")) for call in run.call_args_list]
        if status != 1 or "corpus changed during replay" not in output.getvalue() or inputs != [
            (["z3", "-in"], original), (["cvc5", "--lang=smt2"], original)
        ] or path.read_text() == original or "solver-replay manifest:" in output.getvalue():
            print(f"FAIL solver-replay control: validated input was not replayed twice: {output.getvalue()}")
            return 1

        path.write_text(original)
        sibling = directory / "new-obligation.smt2"

        def change_membership(action):
            def change(*args, **kwargs):
                action()
                return unsat
            return change

        for action, diagnostic in [(sibling.touch, "added=['new-obligation.smt2']"),
                                   (path.unlink, f"removed={[path.name]}")]:
            output = StringIO()
            with patch("subprocess.run", side_effect=change_membership(action)), redirect_stdout(output):
                status = compare_corpora([directory], ["z3"], ["cvc5"])
            report = output.getvalue()
            if status != 1 or diagnostic not in report or "solver-replay manifest:" in report:
                print(f"FAIL solver-replay membership control: status={status}, report={report}")
                return 1
            sibling.unlink(missing_ok=True)

        planted = [
            ("ALL", "(assert false)", "expected set-logic"),
            ("QF_NIA", "(assert false)", "expected set-logic"),
            ("QF_BV", "(assert (forall ((x Bool)) x))", "operator 'forall'"),
            ("QF_LIA", "(assert (exists ((x Int)) (= x 0)))", "operator 'exists'"),
            ("QF_LIA", "(declare-fun f (Int) Int)", "non-nullary function"),
            ("QF_LIA", "(define-fun f ((x Int)) Int x)", "non-nullary function"),
            ("QF_LIA", "(assert (= (* 2 x y) 0))", "nonlinear multiplication"),
            ("QF_LIA", "(assert (= (* 0 (* x y)) 0))", "nonlinear multiplication"),
            ("QF_LIA", "(assert (= (mod x y) 0))", "positive literal divisor"),
            ("QF_LIA", "(assert (= (mod x 0) 0))", "positive literal divisor"),
        ]
        for logic, assertion, diagnostic in planted:
            body = f"{HEADER}\n(set-logic {logic})\n{assertion}\n(check-sat)\n"
            path = directory / f"{hashlib.md5(body.encode()).hexdigest()}.smt2"
            path.write_text(body.replace(HEADER + "\n", HEADER + "\n; site: control.tkb:7:4\n", 1))
            output = StringIO()
            with patch("subprocess.run", side_effect=AssertionError("solver invoked")), redirect_stdout(output):
                status = compare_corpora([directory], ["z3"], ["cvc5"])
            report = output.getvalue()
            if status != 1 or diagnostic not in report or "control.tkb:7:4" not in report:
                print(f"FAIL solver-replay fragment control: status={status}, report={report}")
                return 1
            path.unlink()
    report_pass("solver-replay controls",
                "both solvers receive the validated snapshot, solver failures are reported, "
                "corpus changes are refused, and out-of-fragment inputs are rejected before replay",
                cases=8 + len(planted))
    return 0


def solve(z3: str, text: str, extra: str = "") -> str:
    return solve_timed(z3, text, extra)[0]


def solve_timed(z3: str, text: str, extra: str = "") -> tuple[str, float]:
    start = time.monotonic()
    try:
        out = subprocess.run(
            [z3, f"-T:{TIMEOUT_SECONDS}", "-in"], input=text + extra,
            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=TIMEOUT_SECONDS + 10)
    except subprocess.TimeoutExpired:
        return "timeout", time.monotonic() - start
    return out.stdout, time.monotonic() - start


ATOM = re.compile(r"\bx_[A-Za-z0-9_]+\b")


def canonical(body: str) -> str:
    """GitHub issue #985: the obligation up to renaming of its atoms.

    Comments (rule, claim) go; the header's kind stays; every init atom
    (`x_...`) is renamed by its first occurrence. Two obligations with one
    canonical text are the same formula, so they share one z3 verdict, in the
    cache and within one run. The renaming is a bijection on names that no
    fixed name (`k`, `a`, `b`, `r`) shares, so it keeps satisfiability.
    """
    kind = body.splitlines()[0] if body else ""
    names: dict[str, str] = {}
    lines = [kind]
    for line in body.splitlines():
        if line.startswith(";"):
            continue
        lines.append(ATOM.sub(
            lambda m: names.setdefault(m.group(0), f"x_c{len(names)}"), line))
    return "\n".join(lines) + "\n"


def batch_solve(z3: str, bodies: list[str]) -> list[tuple[str, float]]:
    """GitHub issue #985: solve several obligations in one z3 process.

    Each is followed by `(reset)`, which returns z3 to its start state, so
    every obligation is checked exactly as by a fresh process; only process
    start-up is shared. Each verdict is timed from the write of its query to
    its answer line. A verdict that is not `unsat`, or a dead process, is
    left to the caller, which re-solves that obligation alone (the
    authoritative verdict and the counterexample come from that run).
    """
    results: list[tuple[str, float]] = []
    try:
        proc = subprocess.Popen(
            [z3, f"-t:{TIMEOUT_SECONDS * 1000}", "-in"], text=True,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
    except OSError:
        return [("no output", 0.0)] * len(bodies)
    assert proc.stdin is not None and proc.stdout is not None
    start = time.monotonic()
    try:
        for index, body in enumerate(bodies):
            # The marker delimits this obligation's output, so an error line
            # can never shift a later obligation's verdict onto this one.
            marker = f"takibi-obligation-end-{index}"
            proc.stdin.write(body + f'(echo "{marker}")\n(reset)\n')
            proc.stdin.flush()
            # A query z3 never answers (an unbalanced parenthesis swallows the
            # marker) must not hang the build: kill the process, which ends
            # the batch with "no output" for the rest.
            watchdog = threading.Timer(TIMEOUT_SECONDS + 10, proc.kill)
            watchdog.start()
            lines: list[str] = []
            while True:
                line = proc.stdout.readline()
                if not line or line.strip() == marker:
                    break
                lines.append(line.strip())
            watchdog.cancel()
            now = time.monotonic()
            verdict = lines[0] if len(lines) == 1 else "no output"
            if not line:
                verdict = "no output"
            results.append((verdict, now - start))
            start = now
            if not line:
                break
    except (BrokenPipeError, OSError):
        pass
    finally:
        try:
            proc.stdin.close()
        except OSError:
            pass
        proc.kill()
        proc.wait()
    results += [("no output", 0.0)] * (len(bodies) - len(results))
    return results


Members = list[tuple[pathlib.Path, list[str], str]]


def cached_seconds(entry: pathlib.Path, is_init: bool) -> float | None:
    """The cold time of a cached `unsat`; None when it must be solved.

    A range obligation's entry is empty: its time has no budget. An init
    entry without a readable time is no evidence for the budget."""
    try:
        text = entry.read_text()
        return float(text) if is_init else 0.0
    except (OSError, ValueError):
        return None


def write_cache(entry: pathlib.Path, text: str) -> None:
    """Replace a cache entry in one step: several worktrees read and write
    the same directory, and half a number would read as a shorter time."""
    with tempfile.NamedTemporaryFile("w", dir=entry.parent, prefix=".new-",
                                     delete=False) as new:
        new.write(text)
    os.replace(new.name, entry)


def needs_new_times() -> bool:
    """Whether the cold times found so far call for a second measurement."""
    return (INIT_STATS["seconds"] > INIT_NOTE_SECONDS
            or LAYOUT_STATS["seconds"] > LAYOUT_BUDGET_SECONDS)


def check_dir(directory: pathlib.Path, z3: str,
              cache: pathlib.Path | None) -> list[str]:
    """Check every obligation; return the failure reports."""
    files = sorted(directory.glob("*.smt2"))
    if not files:
        return [f"no obligations in {directory}"]
    failures: list[str] = []
    # Canonical digest -> the obligations of that form (GitHub issue #985).
    groups: dict[str, Members] = {}
    for path in files:
        try:
            sites, body, _ = read_obligation(path)
        except ValueError as error:
            failures.append(str(error))
            continue
        for stats in budget_stats(body):
            stats["count"] += 1
        key = hashlib.md5(
            ("canonical-v1\n" + canonical(body)).encode()).hexdigest()
        groups.setdefault(key, []).append((path, sites, body))
    todo: list[tuple[str, Members]] = []
    for key, members in groups.items():
        body = members[0][2]
        cold = None if cache is None else cached_seconds(
            cache / key, body.startswith(INIT_HEADER))
        if cold is None:
            todo.append((key, members))
            continue
        for stats in budget_stats(body):
            stats["seconds"] += cold
    failures += solve_groups(todo, z3, cache)
    # GitHub issues #1182, #1186, #1319: a time taken on a busy host stays in
    # the cache and is added up with others like it. Before such a sum is
    # judged or reported, every budgeted obligation is solved once more, and
    # only the new times count. This starts at the NOTE's threshold, not at
    # the budget, so the NOTE never rests on old times either.
    if not failures and needs_new_times():
        for stats in (INIT_STATS, INDEX_STATS, LAYOUT_STATS):
            stats["seconds"] = 0.0
        failures += solve_groups(
            [(key, members) for key, members in groups.items()
             if members[0][2].startswith(INIT_HEADER)], z3, cache)
    return failures


def solve_groups(todo: list[tuple[str, Members]], z3: str,
                 cache: pathlib.Path | None) -> list[str]:
    """Solve obligations without reading the cache: charge their cold times,
    record each `unsat`, and return a report for everything else."""
    failures: list[str] = []
    # Init obligations run first, in one process of their own, so their
    # budgeted time is not inflated by the range obligations' parallel load.
    init_todo = [t for t in todo if t[1][0][2].startswith(INIT_HEADER)]
    range_todo = [t for t in todo if not t[1][0][2].startswith(INIT_HEADER)]

    def run_chunk(chunk):
        return chunk, batch_solve(z3, [m[0][2] for _, m in chunk])

    solved = list(zip(*run_chunk(init_todo))) if init_todo else []
    workers = max(1, min(8, os.cpu_count() or 1, len(range_todo)))
    chunks = [c for c in (range_todo[i::workers] for i in range(workers)) if c]
    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        solved += [pair for chunk, verdicts in pool.map(run_chunk, chunks)
                   for pair in zip(chunk, verdicts)]

    retry: Members = []
    for (key, members), (verdict, seconds) in solved:
        for stats in budget_stats(members[0][2]):
            stats["seconds"] += seconds
        if verdict == "unsat":
            if cache is not None:
                write_cache(cache / key, f"{seconds:.4f}"
                            if members[0][2].startswith(INIT_HEADER) else "")
            continue
        if cache is not None:
            # A second measurement can meet an entry of an earlier run.
            (cache / key).unlink(missing_ok=True)
        retry += members

    def one(item):
        return item, solve_timed(z3, item[2])

    with concurrent.futures.ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
        for (path, sites, body), (out, seconds) in pool.map(one, retry):
            is_init = body.startswith(INIT_HEADER)
            verdict = out.strip().splitlines()[0] if out.strip() else "no output"
            if verdict == "unsat":
                # The batch did not answer it (a dead process); this run did.
                for stats in budget_stats(body):
                    stats["seconds"] += seconds
                continue
            claim = next((l for l in body.splitlines()
                          if l.startswith("; claim:")), "")
            rule = next((l for l in body.splitlines()
                         if l.startswith("; rule:")), "")
            report = [f"{path.name}: {verdict}  ({rule[2:]}, {claim[2:]})"]
            report += [f"  at {s}" for s in sites]
            if verdict == "sat" and rule == "; rule: index":
                # Index goals describe source atoms directly; unlike a
                # coverage query they do not declare a witness named k.
                model = solve(z3, body, "(get-model)\n")
                report.append("  counterexample (index expression and path-fact atoms):")
                report += ["    " + l for l in model.strip().splitlines()[1:]]
            elif verdict == "sat" and is_init:
                model = solve(z3, body, "(get-model)\n(get-value (k))\n")
                report.append("  counterexample (k: an element not covered):")
                report += ["    " + l for l in model.strip().splitlines()[1:]]
            elif verdict == "sat":
                model = solve(z3, body, "(get-model)\n(get-value (r))\n")
                report.append("  counterexample (a, b: inputs; r: result):")
                report += ["    " + l for l in model.strip().splitlines()[1:]]
            else:
                report.append("  " + out.strip().replace("\n", "\n  "))
            failures.append("\n".join(report))
    return failures


CONTROL_SOURCE = """\
fn wrap(a: {0..<100 as usize}, b: {20..<61 as usize}) -> usize {
    let d = a - b;
    return 0;
}

fn widest(x: u64, y: u64) -> u64 {
    let m = max(x & 3, y);
    return m;
}

fn fold956(x: u64) -> u64 {
    let m = x & (0xFFFFFFFFFFFFFFFF / 64);
    return m;
}

fn leaf961(x: u64) -> u64 {
    let m = max(x & 3, 0xFFFFFFFFFFFFFFFF);
    return m;
}

fn tail983(dst: borrow uninit [u8; 8..], n: usize) ensures init(dst[n..<8]) {
    if (n > 8) { return; }
    zero_fill(dst[n..<8]);
}

fn whole983(o: borrow uninit [u8; 8..]) ensures init(o[0..<8]) {
    tail983(o, 0xFFFFFFFFFFFFFFFF);
}

fn sub990(o: borrow uninit [u8; 8..], m: usize) ensures init(o[0..<8]) {
    tail983(o, m - 1);
    zero_fill(o[0..<8]);
}

// The historical contract check omitted padding. The solver must still
// require it from the whole-byte predicate, independently of that verdict.
struct Padding1511 { a: u8; b: usize; }
fn padding1511(p: borrow uninit &mut Padding1511) ensures init(p) {
    p.a = 1;
    p.b = 2;
}

fn planted798(s: borrow []const u8, i: usize) -> u8 {
    return s[i];
}

// GitHub issue #986 slice 2: a header one byte longer than the slice
// (planted: the overlay accepts n = sizeof - 1), and a merge whose tail
// offset is off by one (planted: the static arithmetic drops constants).
struct packed Hdr986 { a: u32; b: u32; }

fn overlay986(s: borrow [u8; 7..]) -> u32 {
    let h = s as &Hdr986;
    return h.a;
}

private region let mut arena986: [u8; 4];

fn merge986() {
    let RegionOf(u8)::Taken(r) = region_of(arena986) else {
        RegionOf(u8)::Gone => { return; }
    };
    let (h, t) = region_split_static(r, 1);
    let (t1, t2) = region_split_static(t, 1);
    region_release(t1);
    region_release(region_merge(h, t2));
}

// GitHub issue #1233: const_type_size planted one byte short. The byte
// cast accepts a 7-byte slice for an 8-byte struct.
struct packed Skew1233Under { a: u32; b: u32; }

fn cast1233(s: borrow [u8; 7..]) -> bool {
    let p: *Skew1233Under = s as *Skew1233Under;
    return p == p;
}

// GitHub issue #1546: a common-mode offset error. The planted lowering
// widens Skew1546Both's first field by one byte and the planted frontend
// offset agrees, so #1545's frontend/LLVM comparison passes; z3's recount
// from the declaration must still refute offsetof(Skew1546Both, c) = 7.
struct packed Skew1546Both { a: u32; b: u16; c: u8; }

fn both1546() -> usize {
    return offsetof(Skew1546Both, c);
}

// The same widening on a pointer-width layout: no frontend offset exists,
// so the emitted DataLayout offset (10 on aarch64) is the decision z3
// checks against the declaration's 1 + 8.
struct packed Skew1546Wide { a: u8; p: usize; c: u8; }

fn wide1546() -> usize {
    return offsetof(Skew1546Wide, c);
}

// GitHub issue #1564: a common-mode pointer-width error, the riscv32
// port's class seen from a 64-bit host. The planted lowering and
// type_layout's mirror make usize 32-bit in these two structs; no frontend
// figure exists for either layout, so the emitted DataLayout values are
// the decisions, and z3's per-target recount from the declaration
// (8-byte usize, unpacked alignment) must refute all three.
struct Skew1564 { a: u8; p: usize; c: u8; }
struct packed Skew1564Packed { a: u8; p: usize; }

fn width1564() -> usize {
    return sizeof(Skew1564) + offsetof(Skew1564, c) + sizeof(Skew1564Packed);
}

struct ArithmeticArray { data: [usize; 5]; }
fn arithmetic_array_control(a: &mut ArithmeticArray, chunk: usize @ k) where k < 3 {
    for offset: usize in 0..<2 {
        let slot: usize = chunk * 2 + offset;
        a.data[slot] = 1;
    }
}

fn main() -> i32 {
    return wrap(10, 50) as i32;
}
"""


STATIC_SIZE_CONTROL = """\
struct packed Skew1233Over { a: u32; b: u32; }

fn size1233() {
    static_assert(sizeof(Skew1233Over) == 8);
}
"""


# GitHub issue #1546: offsetof planted one byte long (6 answered 7). The
# compiler refuses the frontend/backend disagreement; z3 must refute the
# offset-value obligation from the declaration's own field sizes.
STATIC_OFFSET_CONTROL = """\
struct packed Skew1546 { a: u32; b: u16; c: u8; }

fn offset1546() {
    static_assert(offsetof(Skew1546, c) == 6);
}
"""


# GitHub issue #1574: the shapes #1564 left unclaimed, compiled for
# riscv32 with a common-mode layout error planted in code generation and
# type_layout's mirror: Skew1574Aligned loses its align(16), Skew1574Enum's
# u16 is lowered as u32, and Skew1574Fn's function pointer is lowered
# 64-bit. No frontend figure exists for any of them, so each emitted value
# below is a decision z3's recount from the declaration must refute.
RISCV32_LAYOUT_CONTROL = """\
struct Skew1574Aligned align(16) { a: u32; }
struct Skew1574Holder { a: u8; s: Skew1574Aligned; }
enum Skew1574Enum: u16 { A; B; }
struct Skew1574EnumHolder { e: Skew1574Enum; c: u8; }
struct Skew1574Fn { g: fn(u8) -> u8; c: u8; }

fn shapes1574() -> usize {
    return sizeof(Skew1574Aligned) + offsetof(Skew1574Holder, s)
        + sizeof(Skew1574Enum) + offsetof(Skew1574EnumHolder, c)
        + sizeof(Skew1574Fn) + offsetof(Skew1574Fn, c);
}
"""
RISCV32_LAYOUT_CONTROL += """\
// GitHub issue #1580: Skew1580Variant's tag, Skew1580Loc's SrcLoc and
// Skew1580Slice's slice length are lowered 64-bit (and mirrored).
variant Skew1580Variant { A(u8); B; }
struct Skew1580Loc { l: SrcLoc; c: u8; }
struct Skew1580Slice { s: [u8; 4..]; c: u8; }

// The generic instance Skew1580Gen(u8) and the built-in Place(u16) get
// the same 64-bit tag.
generic variant Skew1580Gen(T: type) { None; Some(T); }
struct Skew1580PlaceHolder { p: Place(u16); c: u8; }

fn gen1580() -> Skew1580Gen(u8) {
    return Skew1580Gen::None;
}

fn shapes1580() -> usize {
    return sizeof(Skew1580Gen(u8)) + alignof(Skew1580Gen(u8))
        + sizeof(Place(u16)) + offsetof(Skew1580PlaceHolder, c)
        + sizeof(Skew1580Variant) + alignof(Skew1580Variant)
        + sizeof(Skew1580Loc) + offsetof(Skew1580Loc, c) + alignof(Skew1580Loc)
        + offsetof(Skew1580Slice, c) + alignof(Skew1580Slice);
}
"""
RISCV32_LAYOUT_CLAIMS = ("sizeof(Skew1580Gen$u8) = 16",
                         "alignof(Skew1580Gen$u8) = 8",
                         "sizeof(Place$u16) = 16",
                         "offsetof(Skew1580PlaceHolder, c) = 16",
                         "sizeof(Skew1580Variant) = 16",
                         "alignof(Skew1580Variant) = 8",
                         "sizeof(Skew1580Loc) = 16",
                         "offsetof(Skew1580Loc, c) = 8",
                         "alignof(Skew1580Loc) = 8",
                         "offsetof(Skew1580Slice, c) = 16",
                         "alignof(Skew1580Slice) = 8",
                         "sizeof(Skew1574Aligned) = 4",
                         "offsetof(Skew1574Holder, s) = 4",
                         "sizeof(Skew1574Enum) = 4",
                         "offsetof(Skew1574EnumHolder, c) = 4",
                         "sizeof(Skew1574Fn) = 16",
                         "offsetof(Skew1574Fn, c) = 8")


def compile_control_input(takibi: str, tmp_path: pathlib.Path,
                          source: str, target: str | None = None
                          ) -> subprocess.CompletedProcess[str]:
    src = tmp_path / "control.tkb"
    src.write_text(source)
    target_args = ["--target", target] if target else []
    return subprocess.run(
        [takibi, str(src), "-o", str(tmp_path / "control.o"), *target_args,
         "--internal-range-obligation-fault-control", "--regions",
         "--internal-allow-unused", "--facts", str(tmp_path / "facts")],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def compile_control(takibi: str, tmp_path: pathlib.Path) -> bool:
    """Write fault obligations, separating the one rejected compilation.

    The other planted cases must still compile. The static assertion's
    frontend obligation is written at compiler exit even on rejection.
    """
    run = compile_control_input(takibi, tmp_path, CONTROL_SOURCE)
    if run.returncode != 0:
        print(run.stdout)
        print("FAIL range-obligation control: the control did not compile")
        return False
    over_dir = tmp_path / "oversize"
    over_dir.mkdir()
    over = compile_control_input(takibi, over_dir, STATIC_SIZE_CONTROL)
    if over.returncode != 1 or not re.fullmatch(
            r"Error: sizeof frontend/backend disagreement at "
            + re.escape(str(over_dir / "control.tkb"))
            + r":\d+:\d+: inferred 9, static_assert evaluated layout 8",
            over.stdout.strip()) or (over_dir / "control.o").exists():
        print(over.stdout)
        print("FAIL range-obligation control: static_assert did not refuse the planted size")
        return False
    if not list((over_dir / "facts" / "rangeobl").glob("*.smt2")):
        print("FAIL range-obligation control: the rejected assertion wrote no obligations")
        return False
    off_dir = tmp_path / "offset"
    off_dir.mkdir()
    off = compile_control_input(takibi, off_dir, STATIC_OFFSET_CONTROL)
    if off.returncode != 1 or not re.fullmatch(
            r"Error: offsetof frontend/backend disagreement at "
            + re.escape(str(off_dir / "control.tkb"))
            + r":\d+:\d+: inferred 7, static_assert evaluated layout 6",
            off.stdout.strip()) or (off_dir / "control.o").exists():
        print(off.stdout)
        print("FAIL range-obligation control: static_assert did not refuse the planted offset")
        return False
    if not list((off_dir / "facts" / "rangeobl").glob("*.smt2")):
        print("FAIL range-obligation control: the rejected offset wrote no obligations")
        return False
    rv_dir = tmp_path / "riscv32"
    rv_dir.mkdir()
    rv = compile_control_input(takibi, rv_dir, RISCV32_LAYOUT_CONTROL,
                               "riscv32-unknown-none-elf")
    if rv.returncode != 0:
        print(rv.stdout)
        print("FAIL range-obligation control: #1574's riscv32 layout control "
              "did not compile")
        return False
    omissions = rv_dir / "facts" / "rangeobl" / "size-omissions.tsv"
    if omissions.exists() and "Skew15" in omissions.read_text():
        print(omissions.read_text())
        print("FAIL range-obligation control: a #1574 shape is an omission row")
        return False
    return True


def control_compiles(takibi: str) -> int:
    with tempfile.TemporaryDirectory(prefix="takibi-range-obl-") as tmp:
        tmp_path = pathlib.Path(tmp)
        if not compile_control(takibi, tmp_path):
            return 1
        count = len(list((tmp_path / "facts" / "rangeobl").glob("*.smt2")))
    if count == 0:
        print("FAIL range-obligation control: the control wrote no obligations")
        return 1
    report_pass("range-obligation-control-compiles",
                "the main Z3 control compiled and the planted static size "
                "and offset were refused; all emitted obligations",
                obligations=count)
    return 0


def control(takibi: str) -> int:
    """#935's rule planted: unsigned Sub keeps lo < 0. Must be sat."""
    z3, _ = find_z3()
    # GitHub issue #985: one batch must keep one verdict per obligation, in
    # order, even past a sat answer and a malformed query.
    unsat_q = "(declare-const k Int)\n(assert (< k k))\n(check-sat)\n"
    sat_q = "(declare-const k Int)\n(assert (= k 7))\n(check-sat)\n"
    broken_q = "(assert (< undeclared 0))\n(check-sat)\n"
    got = [v for v, _ in batch_solve(z3, [unsat_q, sat_q, broken_q, unsat_q])]
    if got[0] != "unsat" or got[1] != "sat" or got[2] == "unsat" \
            or got[3] != "unsat":
        print(f"FAIL range-obligation control: batch verdicts {got}")
        return 1
    with tempfile.TemporaryDirectory(prefix="takibi-range-obl-") as tmp:
        tmp_path = pathlib.Path(tmp)
        out_dir = tmp_path / "facts" / "rangeobl"
        if not compile_control(takibi, tmp_path):
            return 1
        # GitHub issue #954: a planted init coverage claim, [0, 8) shown
        # by [0, 7) only, in lib/init_pred.ml's format. z3 must name k = 7.
        planted_init = (INIT_HEADER + "\n; rule: init\n"
                        "; claim: init(planted[0..<8])\n"
                        "(set-logic QF_LIA)\n(declare-const k Int)\n"
                        "(assert (and (<= 0 k) (< k 8)))\n"
                        "(assert (not (or false (and (<= 0 k) (< k 7)))))\n"
                        "(check-sat)\n")
        digest = hashlib.md5(planted_init.encode()).hexdigest()
        (out_dir / f"{digest}.smt2").write_text(planted_init)
        # GitHub issue #975: a planted claim that needs a path fact it does
        # not have: [0, 20) by [0, s) with x >= 16 and s = min(x, 28). z3
        # must name an uncovered k in [16, 20).
        planted_fact = (INIT_HEADER + "\n; rule: init\n"
                        "; claim: init(planted_fact[0..<20])\n"
                        "(set-logic QF_LIA)\n"
                        "(declare-const x_s Int)\n(declare-const x_x Int)\n"
                        "(assert (and (<= 0 x_s) (< x_s 18446744073709551616)))\n"
                        "(assert (and (<= 0 x_x) (< x_x 18446744073709551616)))\n"
                        "(assert (>= (+ x_x (- 16)) 0))\n"
                        "(assert (= x_s (ite (<= x_x 28) x_x 28)))\n"
                        "(declare-const k Int)\n"
                        "(assert (and (<= 0 k) (< k 20)))\n"
                        "(assert (not (or false (and (<= 0 k) (< k x_s)))))\n"
                        "(check-sat)\n")
        digest = hashlib.md5(planted_fact.encode()).hexdigest()
        (out_dir / f"{digest}.smt2").write_text(planted_fact)
        failures = check_dir(out_dir, z3, None)
        over_failures = check_dir(tmp_path / "oversize" / "facts" / "rangeobl", z3, None)
        offset_failures = check_dir(tmp_path / "offset" / "facts" / "rangeobl", z3, None)
        riscv32_failures = check_dir(tmp_path / "riscv32" / "facts" / "rangeobl", z3, None)
    init_planted = [f for f in failures
                    if ": sat " in f and "rule: init" in f
                    and "(k 7)" in f.replace("\n", " ")]
    if len(init_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: the planted init coverage "
              "claim was not reported with k = 7")
        return 1
    fact_planted = [f for f in failures
                    if ": sat " in f and "planted_fact" in f
                    and re.search(r"\(k (16|17|18|19)\)", f.replace("\n", " "))]
    if len(fact_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: the planted path-fact claim "
              "(#975) was not reported with k in [16, 20)")
        return 1
    # GitHub issue #984: #961's min/max placeholder, planted: max(x & 3, y)
    # on u64 claimed {0..<10^9}. z3 must give a counterexample.
    mm_planted = [f for f in failures
                  if ": sat " in f and "rule: max" in f
                  and "claim: {0..<1000000000 as u64}" in f
                  and "counterexample" in f]
    if len(mm_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #961's planted min/max range "
              "(#984) was not reported with a counterexample")
        return 1
    # GitHub issue #986 slice 2: both planted decisions must be refuted.
    overlay_planted = [f for f in failures
                       if ": sat " in f and "rule: overlay" in f and "<= 7" in f]
    region_planted = [f for f in failures
                      if ": sat " in f and "rule: region" in f]
    if len(overlay_planted) != 1 or len(region_planted) < 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #986 slice 2's planted overlay "
              "length or region static identity was not refuted")
        return 1
    # GitHub issue #1233: independently refute both wrong size claims.
    size_planted = [f for f in failures
                    if ": sat " in f and "rule: size-cast" in f
                    and "sizeof(Skew1233Under) <= 7" in f]
    if len(size_planted) != 1 or len(over_failures) != 1 or not all(
            part in over_failures[0] for part in
            (": sat ", "rule: size-value", "sizeof(Skew1233Over) = 9")):
        print("\n".join(failures + over_failures))
        print("FAIL range-obligation control: #1233's planted short and long "
              "type sizes were not both refuted")
        return 1
    # GitHub issue #1546: the long offset must be refuted by z3's recount.
    if len(offset_failures) != 1 or not all(
            part in offset_failures[0] for part in
            (": sat ", "rule: offset-value", "offsetof(Skew1546, c) = 7")):
        print("\n".join(offset_failures))
        print("FAIL range-obligation control: #1546's planted offset was not "
              "refuted by the offset-value obligation")
        return 1
    both_planted = [f for f in failures
                    if ": sat " in f and "rule: offset-value" in f
                    and ("offsetof(Skew1546Both, c) = 7" in f
                         or "offsetof(Skew1546Wide, c) = 10" in f)]
    if len(both_planted) != 2:
        print("\n".join(failures))
        print("FAIL range-obligation control: #1546's common-mode offsets "
              "(lowered type widened too) were not refuted")
        return 1
    width_claims = ("sizeof(Skew1564) = 12", "offsetof(Skew1564, c) = 8",
                    "sizeof(Skew1564Packed) = 5")
    width_planted = [f for f in failures
                     if ": sat " in f
                     and ("rule: size-value" in f or "rule: offset-value" in f)
                     and any(claim in f for claim in width_claims)]
    if len(width_planted) != 3:
        print("\n".join(failures))
        print("FAIL range-obligation control: #1564's common-mode pointer-width "
              "sizes and offset (usize lowered 32-bit) were not refuted")
        return 1
    # GitHub issue #1574: on riscv32, each planted align(N), enum and
    # function-pointer layout is refuted, and nothing else there fails.
    for claim in RISCV32_LAYOUT_CLAIMS:
        hits = [f for f in riscv32_failures
                if ": sat " in f and f"claim: {claim})" in f
                and any(f"rule: {r}" in f for r in
                        ("size-value", "offset-value", "align-value"))]
        if len(hits) != 1:
            print("\n".join(riscv32_failures))
            print(f"FAIL range-obligation control: the planted riscv32 "
                  f"layout {claim} was not refuted")
            return 1
    if len(riscv32_failures) != len(RISCV32_LAYOUT_CLAIMS):
        print("\n".join(riscv32_failures))
        print("FAIL range-obligation control: #1574's riscv32 control has "
              "failures besides its planted layouts")
        return 1
    failures = [f for f in failures
                if f not in init_planted and f not in fact_planted
                and f not in mm_planted and f not in overlay_planted
                and f not in region_planted and f not in size_planted
                and f not in both_planted and f not in width_planted]
    planted = [f for f in failures
               if ": sat " in f and "rule: sub" in f and "claim: {-60..<80 as usize}" in f
               and "counterexample" in f]
    if len(planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #935's planted rule was not "
              "reported with a counterexample")
        return 1
    print(planted[0])
    # GitHub issue #960: #956's native fold, planted: the mask
    # 0xFFFFFFFFFFFFFFFF / 64 read as 0 claims {0..<1}. The obligation spells
    # the mask's expression, so z3 folds it at u64 and refutes the claim.
    fold_planted = [f for f in failures
                    if ": sat " in f and "rule: band" in f
                    and "claim: {0..<1 as u64}" in f and "counterexample" in f]
    if len(fold_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #956's planted native fold "
              "(#960) was not reported with a counterexample")
        return 1
    # #961's native leaf, planted: max(x & 3, 0xFFFFFFFFFFFFFFFF) on u64
    # with the literal read as -1 claims {0..<4}; z3 reads the literal's
    # pattern at u64.
    leaf_planted = [f for f in failures
                    if ": sat " in f and "rule: max" in f
                    and "claim: {0..<4 as u64}" in f and "counterexample" in f]
    if len(leaf_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #961's planted native leaf "
              "(#960) was not reported with a counterexample")
        return 1
    # #983's native init leaf, planted: 0xFFFFFFFFFFFFFFFF passed as a
    # contract offset read as -1. z3 must report the reading k = -1 against
    # the literal's usize value.
    init_leaf_planted = [f for f in failures
                         if ": sat " in f and "rule: leaf" in f
                         and "0xffffffffffffffff" in f
                         and "(k (- 1))" in f.replace("\n", " ")]
    if len(init_leaf_planted) != 1:
        print("\n".join(failures))
        print("FAIL range-obligation control: #983's planted native init "
              "leaf (#960) was not reported with k = -1")
        return 1
    # GitHub issue #990: a wrong no-wrap judgement, planted: every `a - b`
    # judged not to wrap, so `m - 1` with no fact on m becomes a term (m = 0 wraps). The
    # no-wrap obligation must report the wrapped value k = -1.
    nowrap_planted = [f for f in failures
                      if ": sat " in f and "rule: nowrap-sub" in f
                      and "(k (- 1))" in f.replace("\n", " ")]
    if not nowrap_planted:
        print("\n".join(failures))
        print("FAIL range-obligation control: #990's planted no-wrap "
              "judgement was not reported with k = -1")
        return 1
    # GitHub issue #798: a planted index proof, `s[i]` with no fact on i.
    # The index obligation must be sat.
    index_planted = [f for f in failures
                     if ": sat " in f and "rule: index" in f
                     and "i < s.len" in f]
    if not index_planted:
        print("\n".join(failures))
        print("FAIL range-obligation control: #798's planted index proof "
              "was not reported sat")
        return 1
    array_planted = [f for f in failures
                     if ": sat " in f and "rule: index" in f
                     and "slot < 5" in f]
    if not array_planted or any("unknown constant" in f for f in index_planted + array_planted):
        print("\n".join(failures))
        print("FAIL range-obligation control: the fixed-array arithmetic "
              "proof must report a counterexample without an undefined witness")
        return 1
    padding_planted = [f for f in failures
                       if ": sat " in f and "rule: init-leaves" in f
                       and "padding1511" in f]
    if not padding_planted:
        print("\n".join(failures))
        print("FAIL range-obligation control: the unwritten padding "
              "certified by a whole-record contract was not reported sat")
        return 1
    if not budget_control():
        return 1
    report_pass("range-obligation-control",
                "the layout-value budget line is enforced (#1564); z3 refutes "
                "#1574's six planted riscv32 align(N), enum and function-"
                "pointer layouts and #1580's eleven variant, generic and "
                "Place instance, SrcLoc, slice and alignof layouts and reports #935's planted unsigned-Sub range, #961's "
                "planted min/max range (#984), the three planted native "
                "constant readings of #956, #961 and #983 (#960), a planted "
                "no-wrap judgement (#990), a planted index proof (#798), a planted "
                "init coverage claim (#954) and a planted path-fact claim "
                "(#975), and the unwritten-padding contract (#1511) with counterexamples",
                obligations=len(failures) + len(init_planted)
                + len(fact_planted) + len(mm_planted))
    return 0


def budget_enforced() -> bool:
    """`make allcheck`, which every land runs, sets this. The budgets are
    seconds on the landing host, so any other build only reports them: a
    slower machine must still be able to build a correct kernel."""
    return os.environ.get("TAKIBI_PROOF_BUDGET", "report") == "enforce"


def over_budget(directory: pathlib.Path, quiet: bool = False) -> bool:
    """Print a line and return True when a cold-time budget is spent."""
    spent = False
    for name, what, stats, limit in (
            ("init-obligation-budget", "init", INIT_STATS, INIT_BUDGET_SECONDS),
            ("layout-obligation-budget", "layout-value", LAYOUT_STATS,
             LAYOUT_BUDGET_SECONDS)):
        if stats["seconds"] > limit:
            if quiet:
                return True
            word = "FAIL" if budget_enforced() else "NOTE"
            print(f"{word} {name}: {directory}: {stats['count']} {what} "
                  f"obligation(s) took {stats['seconds']:.2f} s of cold z3 "
                  f"time, measured twice, over the {limit:.1f} s budget "
                  f"({100.0 * stats['seconds'] / limit:.0f}%; "
                  f"docs/VERIFICATION_DESIGN.md)")
            spent = True
    return spent


def budget_control() -> bool:
    """GitHub issue #1564: layout-value time is charged to its own line,
    not the init budget, and that line is enforced."""
    saved = {id(s): dict(s) for s in (INIT_STATS, INDEX_STATS, LAYOUT_STATS)}
    try:
        layout = INIT_HEADER + "\n; rule: size-value\n; claim: sizeof(T) = 8\n"
        offset = INIT_HEADER + "\n; rule: offset-value\n; claim: offsetof(T, f) = 4\n"
        init = INIT_HEADER + "\n; rule: init\n"
        index = INIT_HEADER + "\n; rule: index\n"
        # Counters are compared by identity: equal zeroed dicts would
        # make a misrouted rule look right.
        def charged(body):
            return [id(stats) for stats in budget_stats(body)]
        if (charged(layout) != [id(LAYOUT_STATS)]
                or charged(offset) != [id(LAYOUT_STATS)]
                or charged(init) != [id(INIT_STATS)]
                or charged(index) != [id(INIT_STATS), id(INDEX_STATS)]
                or charged(HEADER + "\n; rule: add\n") != []):
            print("FAIL range-obligation control: layout-value obligations "
                  "are not charged to their own budget line (#1564)")
            return False
        for stats in (INIT_STATS, INDEX_STATS, LAYOUT_STATS):
            stats.update(count=0, seconds=0.0)
        LAYOUT_STATS.update(count=1, seconds=LAYOUT_BUDGET_SECONDS + 0.01)
        if not over_budget(pathlib.Path("control"), quiet=True):
            print("FAIL range-obligation control: a spent layout-value "
                  "budget was not refused (#1564)")
            return False
        return True
    finally:
        for stats in (INIT_STATS, INDEX_STATS, LAYOUT_STATS):
            stats.clear()
            stats.update(saved[id(stats)])


def main(argv: list[str]) -> int:
    if argv[1:2] == ["--compare-solvers"]:
        if len(argv) == 2:
            print(__doc__)
            return 2
        return compare_solvers(argv[2:])
    if argv[1:] == ["--compare-control"]:
        return compare_control()
    if len(argv) == 3 and argv[1] == "--control":
        return control(argv[2])
    if len(argv) == 3 and argv[1] == "--control-compiles":
        return control_compiles(argv[2])
    if len(argv) != 2:
        print(__doc__)
        return 2
    directory = pathlib.Path(argv[1])
    z3, cache = find_z3()
    failures = check_dir(directory, z3, cache)
    if failures:
        print("\n".join(failures))
        print(f"FAIL range-obligations: {len(failures)} derived range(s) not "
              f"proved by z3 in {directory}")
        return 1
    if over_budget(directory) and budget_enforced():
        return 1
    share = 100.0 * INIT_STATS["seconds"] / INIT_BUDGET_SECONDS
    if INIT_NOTE_SECONDS < INIT_STATS["seconds"] <= INIT_BUDGET_SECONDS:
        print(f"NOTE init-obligation-budget: {directory}: "
              f"{INIT_STATS['seconds']:.2f} s of cold z3 time, measured "
              f"twice, is {share:.0f}% of the {INIT_BUDGET_SECONDS:.1f} s "
              f"budget; look at the growth before it stops a land "
              f"(docs/VERIFICATION_DESIGN.md)")
    report_pass("range-obligations",
                f"z3 proves every derived refinement range in {directory}",
                obligations=len(list(directory.glob('*.smt2'))))
    if INIT_STATS["count"] and INIT_STATS["seconds"] <= INIT_BUDGET_SECONDS:
        report_pass("init-obligation-budget",
                    f"{INIT_STATS['seconds']:.2f} s cold z3 time, "
                    f"{share:.0f}% of the {INIT_BUDGET_SECONDS:.1f} s budget",
                    obligations=INIT_STATS["count"])
    if INDEX_STATS["count"]:
        index_share = 100.0 * INDEX_STATS["seconds"] / INIT_BUDGET_SECONDS
        report_pass("index-obligation-budget",
                    f"{INDEX_STATS['seconds']:.2f} s of the init budget's "
                    f"cold z3 time ({index_share:.0f}% of "
                    f"{INIT_BUDGET_SECONDS:.1f} s), slice indexes proved "
                    f"from path facts (#798)",
                    obligations=INDEX_STATS["count"])
    if LAYOUT_STATS["count"] and LAYOUT_STATS["seconds"] <= LAYOUT_BUDGET_SECONDS:
        report_pass("layout-obligation-budget",
                    f"{LAYOUT_STATS['seconds']:.2f} s cold z3 time, "
                    f"{100.0 * LAYOUT_STATS['seconds'] / LAYOUT_BUDGET_SECONDS:.0f}% "
                    f"of the {LAYOUT_BUDGET_SECONDS:.1f} s budget "
                    f"(size-value, offset-value and align-value, #1564)",
                    obligations=LAYOUT_STATS["count"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
