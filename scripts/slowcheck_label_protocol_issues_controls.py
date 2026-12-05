#!/usr/bin/env python3
"""Exercise the protocol labeler on temporary Git history and a fake gh."""

import os
from pathlib import Path
import subprocess
import tempfile

from pass_line import CaseCount, report_pass


SCRIPT = Path(__file__).resolve().with_name("label_protocol_issues.sh")


def main():
    cases = CaseCount()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        fake_bin = root / "bin"
        fake_bin.mkdir()
        gh = fake_bin / "gh"
        gh.write_text("""#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$LABEL_TEST_CALLS"
if [[ "${LABEL_TEST_FAIL:-}" == "$3" ]]; then
    printf '%s\n' 'planted gh failure' >&2
    exit 41
fi
""")
        gh.chmod(0o700)
        calls = root / "calls"
        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}",
                   GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.invalid",
                   GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.invalid",
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                   LABEL_TEST_CALLS=str(calls))

        def git(*args):
            subprocess.run(("git", "-c", "core.hooksPath=/dev/null", *args),
                           cwd=root, env=env, capture_output=True, check=True)

        def commit(message, protocol):
            git("commit", "--quiet", "--allow-empty", "-m", message,
                "-m", f"Protocol: {protocol}")

        def run(revisions, fail=""):
            calls.write_text("")
            process = subprocess.run(("bash", str(SCRIPT), revisions), cwd=root,
                                     env=dict(env, LABEL_TEST_FAIL=fail),
                                     capture_output=True, text=True)
            return process, calls.read_text().splitlines()

        git("init", "--quiet", "--template=")
        commit("Baseline", "no")
        git("tag", "start")
        # The last matching commit in Git log is non-closing. The old
        # pipeline accidentally returned the last search status.
        commit("Refs #99", "yes -- non-closing")
        git("tag", "non-closing")
        commit("Fixes #2; resolves #17", "yes -- scope")
        commit("cLoSeS #17 and (fixed #2)", "yes -- duplicate")
        commit("Fixes #42", "no")
        git("tag", "non-protocol")
        commit("prefix #97", "yes -- not a closing keyword")

        labeled = ["issue edit 2 --add-label protocol", "issue edit 17 --add-label protocol"]
        result, observed = run("start..HEAD")
        assert result.returncode == 0, result
        assert observed == labeled, observed
        assert result.stdout.splitlines() == ["labeled #2", "labeled #17"], result
        cases.note()

        result, observed = run("start..non-closing")
        assert result.returncode == 0 and not observed and not result.stdout, result
        cases.note()

        result, observed = run("non-protocol^..non-protocol")
        assert result.returncode == 0 and not observed and not result.stdout, result
        cases.note()

        result, observed = run("non-protocol..HEAD")
        assert result.returncode == 0 and not observed and not result.stdout, result
        cases.note()

        result, observed = run("not-a-revision..HEAD")
        assert result.returncode == 128 and "not-a-revision" in result.stderr, result
        assert not observed and not result.stdout
        cases.note()

        result, observed = run("start..HEAD", fail="2")
        assert result.returncode == 41 and "planted gh failure" in result.stderr, result
        assert observed == labeled[:1] and not result.stdout
        cases.note()

    assert cases.ran == 6
    report_pass("label-protocol-issues-controls",
                "mixed histories label each closing issue once; non-closing "
                "ranges add no labels and Git and gh failures stay visible",
                cases=cases.ran)


if __name__ == "__main__":
    main()
