#!/usr/bin/env python3
"""Controls for `ir_interp_check.py --quick` (GitHub issue #2134): a program
over the limit fails with what to do about it, and an expensive one is left
out by name. Needs `make linuxbuild`."""

import subprocess
import sys
import unittest

import ir_interp_check as check

CHEAP = "linux_user/fibonacci/fibonacci_exe.o"


def quick(*args):
    return subprocess.run([sys.executable, "scripts/ir_interp_check.py", "--quick", *args],
                          capture_output=True, text=True)


class QuickControls(unittest.TestCase):
    def test_a_program_under_the_limit_passes(self):
        result = quick(CHEAP)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 programs end as the compiled ones do", result.stdout)

    def test_a_program_over_the_limit_fails_and_says_what_to_do(self):
        result = quick("--quick-limit", "20", CHEAP)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fibonacci runs more than 20 instructions", result.stdout)
        self.assertIn("add it to EXPENSIVE in scripts/ir_interp_check.py", result.stdout)

    def test_an_expensive_program_is_left_out_by_name(self):
        result = quick(CHEAP, "linux_user/lz4/lz4_exe.o")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 not run (lz4)", result.stdout)

    def test_no_program_is_expensive_and_refused(self):
        self.assertFalse(check.EXPENSIVE & (set(check.REFUSED) | check.NOT_RUN))


if __name__ == "__main__":
    unittest.main()
