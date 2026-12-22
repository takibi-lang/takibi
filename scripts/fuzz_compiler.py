#!/usr/bin/env python3
"""Seeded native soundness probes, with an independent C execution oracle.

Each accepted program also runs in the reference interpreter of the common IR
(docs/IR_INTERPRETER.md), which must agree and report no violation.

Generated sources and rejection logs stay below the requested output directory.
This is bounded testing, not a proof of compiler soundness.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import random
import re
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
FAMILIES = ("refined", "arithmetic", "array", "slice", "loop", "variant", "inclusive",
            "ownership", "borrow")
# Families whose every program the checker rejects.
REJECTED_FAMILIES = {"inclusive"}


OWNER = """linear struct Tok[n: usize] { slot: usize @ n; }
fn make(slot: usize @ n) -> Tok[n] { let mut t: Tok[n] = { slot }; return t; }
fn look(t: borrow Tok[n]) -> i32 { return t.slot as i32; }
fn done(t: sink Tok[n]) -> i32 { return t.slot as i32; }
"""


def ownership(rng: random.Random) -> tuple[str, int]:
    """Statements that make, lend, move and consume owners, and what they add
    to `sum`. One program in three uses an owner after it was consumed, which
    the checker must reject: natively it gives the expected result."""
    lines, held, total, names = [], [], 0, 0
    spent = None
    for _ in range(rng.randint(3, 10)):
        action = rng.choice(("make", "look", "move", "done", "branch"))
        if action == "make" or not held:
            slot = rng.randint(1, 9)
            lines.append(f"let t{names} = make({slot});")
            held.append((f"t{names}", slot))
            names += 1
            continue
        index = rng.randrange(len(held))
        name, slot = held[index]
        if action == "look":
            lines.append(f"sum = sum + look({name});")
            total += slot
        elif action == "move":
            lines.append(f"let t{names} = {name};")
            held[index] = (f"t{names}", slot)
            names += 1
        elif action == "done":
            lines.append(f"sum = sum + done({name});")
            total += slot
            spent = held.pop(index)
        else:
            lines.append(f"if (x > 3) {{ sum = sum + done({name}); }} "
                         f"else {{ sum = sum + look({name}); sum = sum + done({name}); "
                         f"sum = sum - {slot}; }}")
            total += slot
            spent = held.pop(index)
    if spent and rng.randrange(3) == 0:
        lines.append(f"sum = sum + look({spent[0]});")
        total += spent[1]
    for name, slot in held:
        lines.append(f"sum = sum + done({name});")
        total += slot
    return "\n".join(lines), total


def borrow(rng: random.Random) -> tuple[str, int]:
    """Statements that lend parts of `a` and `v` as the memory model allows.
    A program that breaks a borrow rule is not generated: the checker accepts
    many of them until GitHub issue #2135."""
    a = [rng.randint(1, 50) for _ in range(8)]
    v = [0, 0]
    lines = [f"let mut a: [i32; 8] = {{{', '.join(map(str, a))}}};",
             "let mut v: Pair = { 0, 0 };"]
    total = 0
    for step in range(rng.randint(3, 8)):
        action = rng.choice(("halves", "shared", "exclusive", "argument"))
        k, n = rng.randint(1, 7), rng.randint(1, 30)
        if action == "halves":
            i, j = rng.randrange(k), rng.randrange(8 - k)
            lines.append(f"let l{step} = a[0..<{k}]; let h{step} = a[{k}..<8]; "
                         f"l{step}[{i}] = {n}; h{step}[{j}] = {n} + 1; "
                         f"sum = sum + l{step}[{i}];")
            a[i], a[k + j] = n, n + 1
            total += n
        elif action == "shared":
            lines.append(f"let r{step}: &Pair = &v; let q{step}: &Pair = &v; "
                         f"sum = sum + first(r{step}) + q{step}.b; v.b = {n};")
            total += v[0] + v[1]
            v[1] = n
        elif action == "exclusive":
            lines.append(f"let m{step}: &mut Pair = &v; add(m{step}, {n}); "
                         f"m{step}.b = {n}; sum = sum + v.a;")
            v = [v[0] + n, n]
            total += v[0]
        else:
            lines.append("add(&v, v.b); add(&v, first(&v));")
            v[0] = 2 * (v[0] + v[1])
    lines.append("for e in a as []const i32 { sum = sum + e; }")
    return "\n".join(lines), total + sum(a)


PAIR = """struct Pair { a: i32; b: i32; }
fn first(p: &Pair) -> i32 { return p.a; }
fn add(p: &mut Pair, n: i32) { p.a = p.a + n; }
"""


def generate(rng: random.Random, family: str) -> tuple[str, list[tuple[int, int]]]:
    """Return source and mathematical input/output pairs; no checker feedback."""
    size = rng.randint(2, 12)
    bias = rng.randint(1, 20)
    values = [bias + i * 3 for i in range(size)]
    prefix = (
        "// Generated compiler soundness probe.\n"
        "extern fn fuzz_observe(value: i32, lo: i32, hi: i32);\n"
        f"fn checked(x: {{0..<{size} as i32}}) -> i32 {{\n"
        f"    fuzz_observe(x, 0, {size});\n"
        "    return x;\n}\n"
    )
    inputs = sorted(set([-2, -1, 0, 1, size - 1, size, size + 1]
                        + [rng.randint(-3, size + 3) for _ in range(5)]))
    if family in ("refined", "inclusive"):
        # Inclusive guards intentionally probe rejection at the upper boundary.
        op = "<=" if family == "inclusive" else "<"
        body = f"if (x >= 0 && x {op} {size}) {{ return checked(x); }}"
        expected = [(x, x if 0 <= x < size + (op == "<=") else -1)
                    for x in inputs]
    elif family == "arithmetic":
        # Compute intervals mathematically, independently of Takibi's inference.
        lo, hi = 0, size
        expression = "x"
        operations = []
        arithmetic = []
        for step in range(rng.randint(1, 5)):
            op = rng.choice(("+", "-", "*"))
            amount = rng.randint(1, 4)
            arithmetic.append((op, amount))
            if op == "+":
                lo, hi = lo + amount, hi + amount
            elif op == "-":
                lo, hi = lo - amount, hi - amount
            else:
                lo, hi = lo * amount, (hi - 1) * amount + 1
            name = f"y{step}"
            lower = str(lo) if lo >= 0 else f"(0 - {-lo})"
            upper = str(hi) if hi >= 0 else f"(0 - {-hi})"
            operations.append(f"let {name}: {{{lower}..<{upper} as i32}} = {expression} {op} {amount};")
            operations.append(f"fuzz_observe({name}, {lo}, {hi});")
            expression = name
        body = (f"if (x >= 0 && x < {size}) {{\n" + "\n".join(operations)
                + f"\nreturn {expression};\n}}")
        def calculate(x: int) -> int:
            if not 0 <= x < size:
                return -1
            for op, n in arithmetic:
                x = x + n if op == "+" else x - n if op == "-" else x * n
            return x
        expected = [(x, calculate(x)) for x in inputs]
    elif family in ("array", "slice"):
        elements = ", ".join(str(v) for v in values)
        body = f"let mut a: [i32; {size}] = {{{elements}}};\n"
        place = "a"
        if family == "slice":
            body += "let s: []i32 = a as []i32;\n"
            place = "s"
        body += (f"if (x >= 0 && x < {size}) {{\n"
                 "    checked(x);\n"
                 f"    return {place}[x as usize];\n}}")
        expected = [(x, values[x] if 0 <= x < size else -1) for x in inputs]
    elif family == "loop":
        body = (f"let mut a: [i32; {size}];\n"
                f"for i: usize in 0..<{size} {{\n"
                f"    fuzz_observe(i as i32, 0, {size});\n"
                f"    a[i] = {bias} + (i as i32);\n}}\n"
                f"if (x >= 0 && x < {size}) {{ return a[x as usize]; }}")
        expected = [(x, bias + x if 0 <= x < size else -1) for x in inputs]
    elif family in ("ownership", "borrow"):
        statements, total = (ownership if family == "ownership" else borrow)(rng)
        prefix += OWNER if family == "ownership" else PAIR
        body = f"let mut sum: i32 = x;\n{statements}\nreturn sum;"
        return (prefix + "fn fuzz_entry(x: i32) -> i32 {\n" + body + "\n}\n",
                [(x, x + total) for x in inputs])
    else:
        prefix += ("variant Choice { Value(i32); Missing; }\n"
                   "fn choose(x: i32) -> Choice {\n"
                   f"    if (x >= 0 && x < {size}) {{ return Choice::Value(checked(x)); }}\n"
                   "    return Choice::Missing;\n}\n")
        body = ("    let v: Choice = choose(x);\n"
                "    match v {\n"
                f"        Choice::Value(n) => {{ return n + {bias}; }}\n"
                "        Choice::Missing => { return -1; }\n"
                "    }")
        expected = [(x, x + bias if 0 <= x < size else -1) for x in inputs]
    return prefix + "fn fuzz_entry(x: i32) -> i32 {\n" + body + "\nreturn -1;\n}\n", expected


def driver(pairs: list[tuple[int, int]]) -> str:
    rows = ",\n".join(f"{{{x}, {y}}}" for x, y in pairs)
    return '''/* Independent oracle: compiled by the host C compiler. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
extern int32_t fuzz_entry(int32_t);
void fuzz_observe(int32_t value, int32_t lo, int32_t hi) {
    if (value < lo || value >= hi) {
        fprintf(stderr, "refinement violated: %d outside [%d,%d)\\n", value, lo, hi);
        exit(90);
    }
}
int main(void) {
    const int32_t cases[][2] = {''' + rows + '''};
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        int32_t actual = fuzz_entry(cases[i][0]);
        if (actual != cases[i][1]) {
            fprintf(stderr, "result mismatch: input=%d expected=%d actual=%d\\n",
                    cases[i][0], cases[i][1], actual);
            return 91;
        }
    }
    return 0;
}
'''


def interpreted(source: str, pairs: list[tuple[int, int]]) -> str:
    """The same program with the oracle's work written in Takibi: the
    interpreter runs no C."""
    observe = "extern fn fuzz_observe(value: i32, lo: i32, hi: i32);\n"
    calls = "\n".join(f"    if (fuzz_entry({x}) != {y}) {{ linux_exit(91); }}"
                      for x, y in pairs)
    return (source.replace(observe, """fn fuzz_observe(value: i32, lo: i32, hi: i32) !{unsafe} {
    if (value < lo || value >= hi) { linux_exit(90); }
}
""") + "extern fn linux_exit(code: i32) -> void;\n"
        + f"fn main() !{{unsafe}} {{\n{calls}\n}}\n")


def interpret(compiler: Path, source: str, pairs: list[tuple[int, int]],
              directory: Path, timeout: float) -> tuple[str, str]:
    program = directory / "interpreted.tkb"
    program.write_text(interpreted(source, pairs))
    result = command([str(compiler), str(program), "--internal-allow-unused",
                      "--external-entry", "main", "--internal-ir-run", "main",
                      "-o", str(directory / "unused.o")], timeout)
    output = result.stdout + result.stderr
    (directory / "interpret.log").write_text(output)
    if result.returncode == 0:
        return "accepted", output
    if result.returncode == 124:
        return "model-violation", output
    return "interpreter-failure", output or f"interpreter: exit={result.returncode}\n"


def command(args: list[str], timeout: float) -> subprocess.CompletedProcess:
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout)


def evaluate(compiler: Path, source: str, harness: str, directory: Path,
             timeout: float, pairs: list[tuple[int, int]] | None = None) -> tuple[str, str]:
    """With [pairs], a program that runs correctly is also interpreted."""
    directory.mkdir(parents=True, exist_ok=True)
    tkb, c, obj, exe = [directory / name for name in ("case.tkb", "oracle.c", "case.o", "case.exe")]
    tkb.write_text(source)
    c.write_text(harness)
    try:
        result = command([str(compiler), str(tkb), "--internal-allow-unused",
                          "-o", str(obj)], timeout)
        output = result.stdout + result.stderr
        (directory / "compile.log").write_text(output)
        if result.returncode:
            # Compiler crashes and internal failures are not normal rejections.
            if result.returncode < 0 or any(word in output for word in
                                           ("BUG", "Fatal error", "LLVM ERROR")):
                return "compiler-failure", output
            if "Syntax error" in output:
                return "generator-failure", output
            if ("Error:" not in output and "error:" not in output
                    and not re.search(r'File ".*", line \d+, character \d+:', output)):
                return "compiler-failure", output
            return "rejected", output
        result = command(["cc", "-std=c11", "-O0", "-no-pie", str(c), str(obj),
                          "-o", str(exe)], timeout)
        if result.returncode:
            return "link-failure", result.stdout + result.stderr
        result = command([str(exe)], timeout)
        output = result.stdout + result.stderr
        if result.returncode and not output:
            output = f"execution failed: exit={result.returncode}\n"
        (directory / "run.log").write_text(output)
        if result.returncode:
            return "runtime-failure", output
        if pairs is None:
            return "accepted", output
        return interpret(compiler, source, pairs, directory, timeout)
    except subprocess.TimeoutExpired as exc:
        return "timeout", f"command timed out: {exc.cmd}"


def minimize(compiler: Path, source: str, harness: str, directory: Path,
             timeout: float, failure_detail: str, budget: int = 64,
             failure: str = "runtime-failure",
             pairs: list[tuple[int, int]] | None = None) -> str:
    """Bounded line deletion; retain only accepted programs with the same failure.

    Syntax/type errors and link failures cannot justify a reduction. The C
    harness is retained verbatim, so the input and oracle do not move.
    """
    lines = source.splitlines(keepends=True)
    diagnosis = failure_detail.split(":", 1)[0]
    attempts = 0
    width = max(1, len(lines) // 2)
    while width and attempts < budget:
        changed = False
        for start in range(0, len(lines), width):
            candidate = lines[:start] + lines[start + width:]
            attempts += 1
            status, detail = evaluate(compiler, "".join(candidate), harness,
                                      directory, timeout, pairs)
            if status == failure and detail.split(":", 1)[0] == diagnosis:
                lines = candidate
                changed = True
                break
            if attempts >= budget:
                break
        if not changed:
            width //= 2
    result = "".join(lines)
    (directory.parent / "minimized.tkb").write_text(result)
    return result


# GitHub issue #1432: a command timeout under host load is not a finding. A
# timed-out case is run once more with this many times the timeout; only a
# second timeout fails the campaign, so a real hang still does.
TIMEOUT_RETRY_FACTOR = 4


def campaign(compiler: Path, seed: int, cases: int, output: Path,
             seconds: float, timeout: float, *, reduce: bool = True,
             families: tuple[str, ...] = FAMILIES) -> dict:
    rng = random.Random(seed)
    summary = {"seed": seed, "accepted": 0, "rejected": 0, "families": {},
               "executed_families": {}}
    deadline = time.monotonic() + seconds
    for index in range(cases):
        if time.monotonic() >= deadline:
            raise RuntimeError(f"campaign exceeded {seconds}s before completing {cases} cases")
        family = families[index % len(families)]
        source, pairs = generate(rng, family)
        directory = output / f"{index:05d}-{family}"
        harness = driver(pairs)
        status, detail = evaluate(compiler, source, harness, directory, timeout, pairs)
        if status == "timeout":
            summary["timeout_retries"] = summary.get("timeout_retries", 0) + 1
            status, detail = evaluate(compiler, source, harness, directory,
                                      timeout * TIMEOUT_RETRY_FACTOR, pairs)
        summary["families"][family] = summary["families"].get(family, 0) + 1
        if status not in ("accepted", "rejected"):
            summary["failure"] = {"case": index, "family": family, "status": status,
                                  "detail": detail, "directory": str(directory)}
            if reduce and status in ("runtime-failure", "model-violation"):
                # The oracle's own results need no reduction to stay the same:
                # what is kept is the class of the failure.
                minimize(compiler, source, harness, directory / "reduction", timeout, detail,
                         failure=status, pairs=pairs)
            break
        summary[status] += 1
        if status == "accepted":
            summary["executed_families"][family] = summary["executed_families"].get(family, 0) + 1
    output.mkdir(parents=True, exist_ok=True)
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    return summary


MUTANT = ROOT / "_build/compiler-fuzz-mutant"
MUTANT_COMMIT = "fuzz-mutant-commit"


def head_commit() -> str:
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT,
                          capture_output=True, text=True, check=True).stdout.strip()


def build_mutant(scratch: Path) -> None:
    """Build an isolated compiler with two rules broken: the <= upper bound is
    off by one, and a consumed owner may be used again.

    Untimed on purpose: a build's duration follows the machine's load, not
    a hang, and a wall-clock limit here failed a land under a parallel build
    (#641). `make compiler-fuzz` runs this step before the timed campaign.
    The scratch workspace keeps its own _build between runs, so dune
    rebuilds only what HEAD changed since the last mutant."""
    commit = head_commit()
    scratch.mkdir(parents=True, exist_ok=True)
    for entry in scratch.iterdir():
        if entry.name == "_build":
            continue
        if entry.is_dir() and not entry.is_symlink():
            subprocess.run(["rm", "-rf", str(entry)], check=True)
        else:
            entry.unlink()
    archive = subprocess.run(["git", "archive", "HEAD"], cwd=ROOT,
                             capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", str(scratch)], input=archive.stdout, check=True)
    for file, pattern, old, new in (
        ("lib/type_inf.ml", "| Ast.Le -> update n None           (Some d)       acc",
         "(Some d)", "(Some (d - 1))"),
        ("lib/llvm_gen.ml", "| Le -> update n None           (Some d)       acc",
         "(Some d)", "(Some (d - 1))"),
        ("lib/type_inf.ml", "if is_tracked_path p && ResourceFlow.may_be_consumed p moved then",
         "if is", "if false && is"),
    ):
        path = scratch / file
        text = path.read_text()
        if text.count(pattern) != 1:
            raise RuntimeError(f"seeded rule no longer unique: {file}")
        path.write_text(text.replace(pattern, pattern.replace(old, new)))
    result = subprocess.run(["dune", "build", "-j", "1", "bin/main.exe"], cwd=scratch,
                            # The Makefile exports DUNE_ROOT for worktrees;
                            # the scratch copy is its own workspace.
                            env={**os.environ, "DUNE_ROOT": str(scratch)},
                            capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError("scratch compiler build failed:\n" + result.stderr)
    (scratch / MUTANT_COMMIT).write_text(commit + "\n")
    print(f"compiler-fuzz: mutant compiler built for {commit} in {scratch}")


def seeded_control(compiler: Path, seed: int, output: Path, timeout: float,
                   scratch: Path = MUTANT) -> None:
    """Run the campaign against the prebuilt mutant from build_mutant."""
    commit = head_commit()
    stamp = scratch / MUTANT_COMMIT
    if not stamp.exists() or stamp.read_text().strip() != commit:
        raise RuntimeError(f"no mutant compiler for HEAD {commit} in {scratch}; "
                           "run scripts/fuzz_compiler.py --build-mutant first")
    result = campaign(scratch / "_build/default/bin/main.exe", seed, 14,
                      output / "mutant", 60, timeout, families=FAMILIES[:7])
    failure = result.get("failure", {})
    if failure.get("status") == "timeout":
        raise RuntimeError("seeded control: case " + str(failure.get("case")) + " timed out twice "
                           f"(at {timeout}s and {timeout * TIMEOUT_RETRY_FACTOR}s): "
                           + failure.get("detail", ""))
    if (failure.get("status") != "runtime-failure"
            or "refinement violated:" not in failure.get("detail", "")):
        raise RuntimeError("seeded control did not find the injected interval defect")
    minimized = Path(failure["directory"]) / "minimized.tkb"
    harness = (Path(failure["directory"]) / "oracle.c").read_text()
    status, detail = evaluate(scratch / "_build/default/bin/main.exe",
                              minimized.read_text(), harness,
                              output / "mutant-replay", timeout)
    if status != "runtime-failure" or "refinement violated:" not in detail:
        raise RuntimeError("minimized counterexample did not reproduce the seeded defect")
    status, detail = evaluate(compiler, minimized.read_text(), harness,
                              output / "original-replay", timeout)
    if status != "rejected" or "refined int range mismatch" not in detail:
        raise RuntimeError("original compiler did not reject the minimized seeded defect")
    (output / "control.json").write_text(json.dumps({
        "source_commit": commit, "seed": seed, "case_budget": 14,
        "failure_case": failure["case"], "minimized": str(minimized),
        "mutant_replay": "refinement violated", "original_replay": "rejected",
    }, indent=2) + "\n")
    ownership_control(compiler, seed, output, timeout, scratch)
    print(f"PASS compiler-fuzz control: injected <= defect found at case {failure['case']}; minimized source retained")


def ownership_control(compiler: Path, seed: int, output: Path, timeout: float,
                      scratch: Path) -> None:
    """A checker that lets a consumed owner be used again: the program's
    results stay right, so only the interpreter can report it."""
    mutant = scratch / "_build/default/bin/main.exe"
    result = campaign(mutant, seed, 14, output / "mutant-ownership", 60, timeout,
                      reduce=False, families=("ownership",))
    failure = result.get("failure", {})
    if (failure.get("status") != "model-violation"
            or "after it was moved out" not in failure.get("detail", "")):
        raise RuntimeError("the interpreter did not find the injected ownership defect: "
                           + json.dumps(failure))
    directory = Path(failure["directory"])
    status, detail = evaluate(compiler, (directory / "case.tkb").read_text(),
                              (directory / "oracle.c").read_text(),
                              output / "ownership-replay", timeout)
    if status != "rejected" or "was already consumed" not in detail:
        raise RuntimeError("original compiler did not reject the injected ownership defect")
    print("PASS compiler-fuzz control: injected ownership defect found by the "
          f"interpreter at case {failure['case']}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", type=Path, default=ROOT / "_build/default/bin/main.exe")
    parser.add_argument("--seed", type=int, default=646)
    parser.add_argument("--cases", type=int, default=42)
    parser.add_argument("--seconds", type=float, default=60)
    parser.add_argument("--command-timeout", type=float, default=5)
    parser.add_argument("--output", type=Path, help="exact artifact directory (default: a fresh run directory)")
    parser.add_argument("--control", action="store_true")
    parser.add_argument("--build-mutant", action="store_true",
                        help="only build the seeded-defect compiler the control uses, untimed")
    args = parser.parse_args()
    if args.build_mutant:
        try:
            build_mutant(MUTANT)
            return 0
        except (RuntimeError, subprocess.SubprocessError, OSError) as exc:
            print(f"FAIL compiler-fuzz: {exc}")
            return 1
    if args.cases < len(FAMILIES) or args.seconds <= 0 or args.command_timeout <= 0:
        parser.error(f"require at least {len(FAMILIES)} cases and positive time bounds")
    try:
        if args.output is None:
            base = ROOT / "_build/compiler-fuzz"
            base.mkdir(parents=True, exist_ok=True)
            args.output = Path(tempfile.mkdtemp(prefix=f"seed-{args.seed}-", dir=base))
        print(f"compiler-fuzz: seed={args.seed}, cases={args.cases}, artifacts={args.output}", flush=True)
        result = campaign(args.compiler.resolve(), args.seed, args.cases,
                          args.output, args.seconds, args.command_timeout)
        if "failure" in result:
            print("FAIL compiler-fuzz: " + json.dumps(result["failure"]))
            return 1
        if not result["accepted"]:
            raise RuntimeError("no accepted program was executed")
        missing = set(FAMILIES) - REJECTED_FAMILIES - result["executed_families"].keys()
        if missing:
            raise RuntimeError(f"no executed program for families: {sorted(missing)}")
        if args.control:
            seeded_control(args.compiler.resolve(), args.seed, args.output, args.command_timeout)
        print(f"PASS compiler-fuzz: seed={args.seed}, {result['accepted']} accepted, executed and interpreted, "
              f"{result['rejected']} rejected; {len(result['families'])} families; logs={args.output}")
        return 0
    except (RuntimeError, subprocess.SubprocessError, OSError) as exc:
        print(f"FAIL compiler-fuzz: {exc}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
