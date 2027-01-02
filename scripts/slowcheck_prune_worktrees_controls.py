#!/usr/bin/env python3
"""Controls for scripts/prune_worktrees.py (GitHub issue #1165), in a
temporary Git repository: a clean landed worktree is removed with its branch;
one with an unmerged commit, a dirty tracked file, or a live process whose cwd
is inside it is kept; naming worktrees limits what is considered. With --all,
an unlanded clean worktree goes and its branch stays; one with an untracked
file, a commit on no branch, recent work or a name in --keep stays. Recent
work is timed by the last reflog entry: rewriting the reflog files, as Git
maintenance does, changes no verdict (#3004)."""
import os
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from pass_line import report_pass

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prune_worktrees.py")
ENV = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
           GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")


def run(cwd, *cmd, env=ENV):
    return subprocess.run(cmd, cwd=cwd, env=env, check=True,
                          capture_output=True, text=True).stdout


def write(path, text, mode="w"):
    with open(path, mode) as f:
        f.write(text)


def main():
    failures = []
    checked = [0]

    def expect(cond, what):
        checked[0] += 1
        if not cond:
            failures.append(what)

    with tempfile.TemporaryDirectory() as tmp:
        origin = os.path.join(tmp, "origin.git")
        repo = os.path.join(tmp, "repo")
        run(tmp, "git", "init", "-q", "--bare", "-b", "main", origin)
        run(tmp, "git", "clone", "-q", origin, repo)
        write(os.path.join(repo, "f"), "0\n")
        run(repo, "git", "add", "f")
        run(repo, "git", "commit", "-qm", "init")
        run(repo, "git", "push", "-q", "origin", "HEAD:main")
        run(repo, "git", "fetch", "-q", "origin")
        wtroot = os.path.join(repo, ".claude", "worktrees")

        def add(name):
            p = os.path.join(wtroot, name)
            run(repo, "git", "worktree", "add", "-q", "--lock", "-b", name, p, "origin/main")
            return p

        landed = add("landed")
        write(os.path.join(landed, "f"), "landed\n", "a")
        run(landed, "git", "commit", "-qam", "landed")
        run(landed, "git", "push", "-q", "origin", "HEAD:main")
        write(os.path.join(landed, "untracked"), "x\n")  # build output does not keep it
        unmerged = add("unmerged")
        write(os.path.join(unmerged, "g"), "g\n")
        run(unmerged, "git", "add", "g")
        run(unmerged, "git", "commit", "-qm", "unmerged")
        dirty = add("dirty")
        write(os.path.join(dirty, "f"), "dirty\n", "a")
        busy = add("busy")
        other = add("other")
        run(repo, "git", "fetch", "-q", "origin")

        sleeper = subprocess.Popen(["sleep", "60"], cwd=busy)
        try:
            out = run(repo, sys.executable, SCRIPT, "--repo", repo,
                      "landed", "unmerged", "dirty", "busy", "nosuch")
        finally:
            sleeper.kill()
            sleeper.wait()
        print(out, end="")

        branches = run(repo, "git", "branch", "--format=%(refname:short)").split()
        expect("REMOVED landed, branch landed deleted" in out
               and not os.path.exists(landed) and "landed" not in branches,
               "clean landed worktree removed with its branch")
        for name, why in (("unmerged", "1 commit(s) not in origin/main"),
                          ("dirty", "tracked changes in the tree"),
                          ("busy", f"in use by pid {sleeper.pid}"),
                          ("nosuch", "not a worktree under")):
            expect(f"KEPT {name}: {why}" in out, f"{name} kept with its reason")
        for name in ("unmerged", "dirty", "busy"):
            expect(name in branches and os.path.isdir(os.path.join(wtroot, name)),
                   f"{name} worktree and branch still present")
        expect("other" not in out and os.path.isdir(other),
               "a worktree not named is not considered")

        out = run(repo, sys.executable, SCRIPT, "--repo", repo)
        print(out, end="")
        expect("REMOVED busy" in out and "REMOVED other" in out,
               "idle landed worktrees removed when no names are given")
        expect("KEPT unmerged" in out and "KEPT dirty" in out,
               "unmerged and dirty kept again")
        expect(os.path.isdir(repo), "main worktree never considered")

        notes = add("notes")
        write(os.path.join(notes, "draft"), "x\n")
        loose = add("loose")
        run(loose, "git", "checkout", "-q", "--detach")
        write(os.path.join(loose, "h"), "h\n")
        run(loose, "git", "add", "h")
        run(loose, "git", "commit", "-qm", "loose")
        held = add("held")
        out = run(repo, sys.executable, SCRIPT, "--repo", repo, "--all")
        print(out, end="")
        expect("KEPT unmerged: worked in" in out and os.path.isdir(unmerged),
               "--all keeps a tree that was just worked in")
        out = run(repo, sys.executable, SCRIPT, "--repo", repo, "--all",
                  "--idle-hours", "0", "--keep", "held")
        print(out, end="")
        branches = run(repo, "git", "branch", "--format=%(refname:short)").split()
        expect("REMOVED unmerged, branch unmerged kept: 1 commit(s)" in out
               and not os.path.exists(unmerged) and "unmerged" in branches,
               "--all removes an unlanded tree and keeps its branch")
        for name, why in (("dirty", "tracked changes in the tree"),
                          ("notes", "untracked file draft"),
                          ("loose", "HEAD is on no branch"),
                          ("held", "named in KEEP")):
            expect(f"KEPT {name}: {why}" in out
                   and os.path.isdir(os.path.join(wtroot, name)),
                   f"--all keeps {name}")

        # A reflog file's mtime says when Git last rewrote it, not when the
        # tree was used. "stale" was last used three days ago; "fresh" has a
        # new reflog entry and old file times.
        then = time.time() - 3 * 86400

        def add_at(name, when):
            p = os.path.join(wtroot, name)
            run(repo, "git", "worktree", "add", "-q", "-b", name, p, "origin/main",
                env=dict(ENV, GIT_COMMITTER_DATE=f"@{int(when)} +0000"))
            return p

        def reflog(p):
            return os.path.join(p, run(p, "git", "rev-parse", "--git-path",
                                       "logs/HEAD").strip())

        stale = add_at("stale", then)
        fresh = add_at("fresh", time.time())
        stale_log = reflog(stale)
        for m in (stale, stale_log, fresh, reflog(fresh)):
            os.utime(m, (then, then))
        run(repo, "git", "reflog", "expire", "--expire=never", "--all")
        expect(os.path.getmtime(stale_log) > then + 86400,
               "reflog expiry rewrites the reflog file")
        os.utime(reflog(fresh), (then, then))
        out = run(repo, sys.executable, SCRIPT, "--repo", repo, "--all",
                  "stale", "fresh")
        print(out, end="")
        expect("REMOVED stale" in out and not os.path.exists(stale),
               "--all removes an idle tree whose reflog file was just rewritten")
        expect("KEPT fresh: worked in 0.0 hours ago" in out and os.path.isdir(fresh),
               "--all keeps a tree whose last reflog entry is recent")

    for f in failures:
        print(f"FAIL prune-worktrees control: {f}", file=sys.stderr)
    if failures:
        return 1
    report_pass("prune-worktrees-controls",
                f"{checked[0]} expectations: landed removed; unmerged, dirty, busy kept; "
                "--all removes unlanded clean trees and keeps their branches, "
                "and times them by the last reflog entry",
                expectations=checked[0])
    return 0


if __name__ == "__main__":
    sys.exit(main())
