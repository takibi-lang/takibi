#!/usr/bin/env python3
"""Execution controls for the generated-program runner and its reduction oracle."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import fuzz_compiler as fuzz


class ExecutionControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="takibi-fuzz-controls-")
        self.directory = Path(self.temp.name)
        self.compiler = fuzz.ROOT / "_build/default/bin/main.exe"
        self.source = "// Native oracle control.\nfn fuzz_entry(x: i32) -> i32 { return x; }\n"

    def tearDown(self):
        self.temp.cleanup()

    def evaluate(self, source=None, harness=None, timeout=5):
        return fuzz.evaluate(self.compiler, source or self.source,
                             harness or fuzz.driver([(0, 0), (1, 1)]),
                             self.directory / "case", timeout)

    def test_accepted_program_runs(self):
        self.assertEqual(self.evaluate()[0], "accepted")

    def test_wrong_result_is_not_a_rejection(self):
        status, detail = self.evaluate(harness=fuzz.driver([(1, 2)]))
        self.assertEqual(status, "runtime-failure")
        self.assertIn("result mismatch:", detail)

    def test_signal_is_not_success(self):
        status, detail = self.evaluate(harness="#include <signal.h>\nint main(void) { raise(SIGSEGV); }\n")
        self.assertEqual(status, "runtime-failure")
        self.assertIn("exit=-", detail)

    def test_execution_is_bounded(self):
        status, detail = self.evaluate(harness="int main(void) { for (;;) {} }\n")
        self.assertEqual(status, "timeout")
        executable = self.directory / "case/case.exe"
        self.assertTrue(executable.exists(), "control must reach native execution")
        self.assertEqual(detail, f"command timed out: ['{executable}']")

    def test_compile_timeout_cannot_satisfy_execution_control(self):
        with patch.object(self, "evaluate", return_value=("timeout", "command timed out: ['compiler']")):
            with self.assertRaises(AssertionError):
                self.test_execution_is_bounded()

    def test_rejection_is_logged(self):
        import random
        source, pairs = fuzz.generate(random.Random(646), "inclusive")
        status, detail = self.evaluate(source, fuzz.driver(pairs))
        self.assertEqual(status, "rejected")
        self.assertIn("refined int range mismatch", detail)
        self.assertTrue((self.directory / "case/compile.log").exists())

    def test_syntax_error_is_a_generator_failure(self):
        self.assertEqual(self.evaluate("invalid syntax;")[0], "generator-failure")

    def test_violation_fails_although_the_result_is_right(self):
        # The write ends the borrow that is used after it (B1). The compiler
        # does not refuse that for a raw pointer; the interpreter reports it.
        source = """extern fn fuzz_observe(value: i32, lo: i32, hi: i32);
fn fuzz_entry(x: i32) -> i32 !{unsafe} {
    let mut a: [i32; 2] = {1, 2};
    let p: *i32 = &a[0];
    a[0] = 5;
    return unsafe { *p };
}
"""
        pairs = [(0, 5), (1, 5)]
        status, detail = fuzz.evaluate(self.compiler, source, fuzz.driver(pairs),
                                       self.directory / "case", 5, pairs)
        self.assertEqual(status, "model-violation", detail)
        self.assertIn("exclusive borrow of 'a", detail)

    def test_violation_through_a_slice_is_rejected(self):
        # The same through a slice is a compile error (GitHub issue #2510).
        source = """fn fuzz_entry(x: i32) -> i32 {
    let mut a: [i32; 2] = {1, 2};
    let s = a as []i32;
    a[0] = 5;
    return s[1];
}
"""
        status, detail = self.evaluate(source, fuzz.driver([(0, 2)]))
        self.assertEqual(status, "rejected", detail)
        self.assertIn("exclusive borrow of 'a'", detail)

    def test_interpreter_checks_the_result(self):
        source = "fn fuzz_entry(x: i32) -> i32 { return x; }\n"
        status, _ = fuzz.interpret(self.compiler, source, [(1, 2)], self.directory, 5)
        self.assertEqual(status, "interpreter-failure")

    def test_reduction_preserves_diagnosis(self):
        source = '''// Reduction must not turn a range violation into a wrong result.
extern fn fuzz_observe(value: i32, lo: i32, hi: i32);
fn fuzz_entry(x: i32) -> i32 {
    if (x >= 0 && x <= 2) { fuzz_observe(x, 0, 2); return x; }
    return -1;
}
'''
        harness = fuzz.driver([(-1, -1), (0, 0), (2, 2)])
        status, detail = self.evaluate(source, harness)
        self.assertEqual(status, "runtime-failure")
        self.assertIn("refinement violated:", detail)
        reduced = fuzz.minimize(self.compiler, source, harness,
                                self.directory / "reduction", 5, detail)
        status, detail = self.evaluate(reduced, harness)
        self.assertEqual(status, "runtime-failure")
        self.assertIn("refinement violated:", detail)
        self.assertLess(len(reduced), len(source))

    def test_one_timeout_is_retried(self):
        # GitHub issue #1432: under host load the seeded control's first
        # compile timed out at 5 s and the control reported a missed defect.
        results = iter([("timeout", "command timed out: ['compiler']"), ("accepted", "")])
        with patch.object(fuzz, "evaluate", side_effect=lambda *a: next(results)):
            summary = fuzz.campaign(self.compiler, 646, 1, self.directory / "retry", 60, 5)
        self.assertNotIn("failure", summary)
        self.assertEqual(summary.get("timeout_retries"), 1)

    def test_two_timeouts_fail(self):
        with patch.object(fuzz, "evaluate",
                          return_value=("timeout", "command timed out: ['compiler']")):
            summary = fuzz.campaign(self.compiler, 646, 1, self.directory / "hang", 60, 5)
        self.assertEqual(summary["failure"]["status"], "timeout")

    def test_corpus_reads_the_ocaml_strings(self):
        text = r'''
          (* "fn comment() {}" and an apostrophe's text *)
          let a = "fn a() { let c = '\\n'; \
                   return; }" and q = '"' in
          let b = {|fn b() { print("x"); }|} in
          fail "fn is not { a program"; Printf.sprintf "fn %s() {}";
          ("use \"m\"; fn d() {}")'''
        self.assertEqual(fuzz.corpus(text), ["fn a() { let c = '\\n'; return; }",
                                             'fn b() { print("x"); }'])

    def test_mutation_changes_one_place(self):
        import random
        source = "fn f(x: i32) -> i32 { return x + 1; } // x"
        made = {fuzz.mutate(random.Random(n), source) for n in range(1000)}
        self.assertNotIn(source, made)
        self.assertIn("fn f(x: u8) -> i32 { return x + 1; } // x", made)
        self.assertIn("fn f(x: i32) -> i32 { return x - 1; } // x", made)
        self.assertIn("fn f(x: i32) -> i32 { return f + 1; } // x", made)
        self.assertIsNone(fuzz.mutate(random.Random(1), "// x"))

    def test_another_program_does_not_change_the_choice(self):
        # One turn takes each program once, so a new one adds one case.
        programs = [f"fn f{n}() -> i32 {{ return {n}; }}" for n in range(50)]
        before = list(fuzz.mutations(programs, 646, 50))
        after = list(fuzz.mutations(programs + ["fn g(x: u8) {}"], 646, 51))
        self.assertEqual(len([case for case in after if case not in before]), 1)

    def test_judge(self):
        located = 'File "a.tkb", line 3, character 1: wrong\n'
        self.assertEqual(fuzz.judge(1, located), "refused")
        self.assertEqual(fuzz.judge(1, "Error: a.tkb:3: static assertion failed\n"), "refused")
        self.assertEqual(fuzz.judge(0, ""), "accepted")
        for code, output in ((2, located), (-11, ""), (1, "Error: no line\n"),
                             (1, 'File "", line 0, character 1: x\n'),
                             (1, 'File "<compiler: x>", line 1, character 1: x\n'),
                             (1, located + "BUG: x\n"), (0, "LLVM ERROR: x\n"),
                             (2, 'Fatal error: exception Failure("x")\n')):
            self.assertNotIn(fuzz.judge(code, output), ("accepted", "refused"), output)

    def mutated(self, body, **more):
        compiler = self.directory / "fake"
        compiler.write_text("#!/bin/sh\n" + body + "\n")
        compiler.chmod(0o755)
        return fuzz.mutated_campaign(compiler, 646, 3, self.directory / "mutated", 60, 5, **more)

    def test_mutated_campaign_needs_code_generation(self):
        refuse = "echo 'File \"a.tkb\", line 1, character 1: no' >&2; exit 1"
        with self.assertRaisesRegex(RuntimeError, "no mutated program reached code generation"):
            self.mutated(refuse)

    def test_mutated_campaign_reports_and_reduces(self):
        crash = "echo 'Fatal error: exception Not_found' >&2; exit 2"
        with self.assertRaisesRegex(RuntimeError, "Fatal error: exception Not_found"):
            self.mutated(crash)
        case = self.directory / "mutated/00000"
        self.assertLess(len((case / "minimized.tkb").read_text()),
                        len((case / "case.tkb").read_text()))

    def test_known_failure(self):
        # The fake compiler accepts a program with `fine` in it.
        crash = ("grep -q fine \"$1\" && { while [ $# -gt 1 ]; do shift; done; : > \"$1\"; exit 0; }\n"
                 "echo 'Fatal error: exception Not_found' >&2; exit 2")
        entry = (1, "exception Not_found", (), "fn f() {}")
        with self.assertRaisesRegex(RuntimeError, "no mutated program reached"):
            self.mutated(crash, known=(entry,))
        slow = fuzz.KNOWN_FAILURES[0]
        self.assertRegex("timeout\nfn f() { let a: [u8; 65536]; }", slow[1])
        self.assertNotRegex("timeout\nfn f() { let a: [u8; 8]; }", slow[1])
        with self.assertRaisesRegex(RuntimeError, "known failure #1 is stale"):
            self.mutated(crash, known=(entry[:3] + ("fn fine() {}",),))

    def test_zero_execution_cannot_pass(self):
        compiler = self.directory / "reject-all"
        compiler.write_text("#!/bin/sh\necho 'Error: rejects every input' >&2\nexit 1\n")
        compiler.chmod(0o755)
        result = subprocess.run([sys.executable, str(fuzz.ROOT / "scripts/fuzz_compiler.py"),
                                 "--compiler", str(compiler), "--cases", str(len(fuzz.FAMILIES)),
                                 "--output", str(self.directory / "empty")],
                                capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no accepted program was executed", result.stdout)


if __name__ == "__main__":
    unittest.main()
