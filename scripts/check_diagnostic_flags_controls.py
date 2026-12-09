#!/usr/bin/env python3
"""Controls for check_diagnostic_flags.py (GitHub issue #1572).

A planted diagnostic naming a flag the CLI table lacks -- the #1553 shape,
"+a in --features" before --features existed -- is refused; the same flag
inside a comment, or once the table defines it, is accepted.
"""

import contextlib
import io
import pathlib
import sys
import tempfile

sys.dont_write_bytecode = True
import check_diagnostic_flags as check  # noqa: E402
from pass_line import report_pass  # noqa: E402

TABLE = "| Flag | Argument | Meaning |\n| --- | --- | --- |\n| `--target` | `<t>` | x |\n"


def run(root: pathlib.Path) -> int:
    check.ROOT = root
    with contextlib.redirect_stderr(io.StringIO()), \
            contextlib.redirect_stdout(io.StringIO()):
        return check.main()


def main() -> int:
    cases = 0
    with tempfile.TemporaryDirectory(prefix="takibi-diagnostic-flags-") as tmp:
        root = pathlib.Path(tmp)
        (root / "lib").mkdir()
        (root / "bin").mkdir()
        (root / "CLI.md").write_text(TABLE)
        gen = root / "lib/llvm_gen.ml"

        gen.write_text('let e = failwith "riscv32 atomics need +a in --features"\n')
        assert run(root) == 1, "an unknown --features in a diagnostic was accepted"
        cases += 1
        gen.write_text('let e = {|riscv32 atomics need +a in --features|}\n')
        assert run(root) == 1, "an unknown flag in a quoted string was accepted"
        cases += 1
        gen.write_text('(* "pass --features" (* nested *) *)\n'
                       'let c = \'"\'\nlet e = failwith "see --target"\n')
        assert run(root) == 0, "a commented flag or a known flag was refused"
        cases += 1
        gen.write_text('let e = failwith "riscv32 atomics need +a in --features"\n')
        (root / "CLI.md").write_text(TABLE + "| `--features` | `<f>` | y |\n")
        assert run(root) == 0, "a flag the table defines was refused"
        cases += 1
        (root / "CLI.md").write_text(TABLE + "| `--gc-sections` | - | z |\n")
        gen.write_text('let e = "x"\n')
        assert run(root) == 1, "a FOREIGN entry that became a compiler flag was accepted"
        cases += 1
    report_pass("diagnostic-flags controls",
                f"{cases} planted cases decided as expected", cases=cases)
    return 0


if __name__ == "__main__":
    sys.exit(main())
