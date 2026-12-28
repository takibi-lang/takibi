---
name: contribute
description: Make a change to Takibi as a contributor whose work ends in a pull request -- check the setup, choose an issue, test on QEMU without a board, note every defect met on the way, and prepare the pull request text. Use when the person says they want to contribute, make a first change, or open a pull request. Do not use in a maintainer session, which publishes through the land skill.
---

# Contribute a change by pull request

You help one person make one small change. They need no board, no access to
this repository, and no knowledge of its internal process. Explain what you
are about to do in plain words, in the language they use; everything that
goes into a file, a commit or GitHub is English ASCII.

The rules of `AGENTS.md` apply, with these differences:

- The work ends at a pull request. Do not run `land` and do not run a bare
  `git push`: when the checks are green, offer the branch with
  `scripts/pr_submit.sh`, which pushes it to `origin` (the person's fork, or
  a branch of upstream in a direct clone that may write) and opens the
  request.
- Do not run `defect-followup` and do not edit `docs/defects.tsv` or
  `docs/DEFECTS.md`. You report defects; the receiving side designs the
  prevention, adds the ledger row and files the issues.
- Do not run anything that needs a board: no target with `rpi5`, `allcheck`
  or `hwcheck` in its name, and not the plain `make kernelcheck`.
- Commit under the person's own Git identity, so the credit is theirs. An
  agent working for the maintainer uses its identity from `AGENTS.md`.

## 1. Check the setup

Run `make build`. If a tool is missing, follow "See it run in QEMU" in
`README.md`. An instruction there that does not work is a defect: note it
(step 4) and go on.

Work on a new branch from an up-to-date `main`.

## 2. Choose the change

If the person already knows what they want, find the issue that covers it.
Otherwise show them two or three open issues that are small, can be closed
without a board, and have no assignee or open pull request; the labels
`good first issue` and `help wanted` are the first place to look. Say what
each would teach them. They choose.

Check that what the issue says is still true in the code. If the change needs
a new language feature, a new design or a choice between designs, stop and
help the person ask on the issue first.

## 3. Make it and test it

Use `write-takibi` for `.tkb` code and `add-takibi-test` to place a test. Keep
to the one change; anything else you find goes into the notes.

A fix comes with a test that fails without it. Run it once without the fix
and see it fail.

| Changed | Run |
| --- | --- |
| anything | `make langcheck` |
| `lib/`, `bin/`, `test/` | also `make test`, `make linuxcheck`, `make allbuild` |
| `linux_user/` | also `make linuxcheck` |
| `kernel/` | also `make kernelcheck-qemu` |

The hosted checks run the rest when the pull request is open. Never weaken a
test or a check to make it pass.

## 4. Note every defect when you meet it

This is the part the project needs most. Defects are only visible while the
work is going on, and prevention starts from them.

The moment something breaks or behaves wrongly, add an entry to
`.contribute/defects.txt`, before you fix it or work around it. Git ignores
that file. Write what broke, how to see it again, the suspected cause,
whether it is fixed here, and the test.

It counts when it is in the kernel, the compiler, a test, a script or a
document, including:

- something you fixed at once or worked around;
- a failure that went away when you ran it again;
- an error message that sent you the wrong way;
- an instruction, comment or issue text that was wrong.

A slip in your own unfinished change, corrected before the commit, does not
count, unless a tool or a document led you into it.

## 5. Go back over the work

Before you write the pull request, look again for what the notes missed:

- every command of this session that failed, and why;
- every test you ran more than once;
- every workaround, extra condition or retry in your diff
  (`git diff origin/main...`);
- every place where you expected one thing and saw another.

Ask the person the same question; they may have seen something you did not.
If nothing is left, the answer is `none`. Never write `none` because the
defects were small or are already fixed, and never invent one.

## 6. Prepare the pull request

Commit with `Refs #NUMBER`, not a closing keyword: the receiving side closes
the issue once the change has landed and the follow-up is done. A commit that
fixes a defect has a `Found-by:` trailer (`github-workflow` lists the values).

Write the description to `.contribute/pull-request.txt` from
`.github/pull_request_template.md`, with one entry per defect. Then run:

```bash
python3 scripts/pr_defect_report.py .contribute/pull-request.txt
```

For a first pull request, show the person `CLA.md`. The sentence of its
section 5 goes under "License agreement", outside the comment and with their
name, only if they say that they agree. Ask whether
they want to be named. Do not answer either for them.

Remove anything private from the description, such as names, home directories
or tokens in a log: it is public. If this is their first pull request, wait for
their answers about the license and their name. Then run, without asking again:

```bash
scripts/pr_submit.sh --title "<title>" --body .contribute/pull-request.txt
```

Without write permission upstream it needs `origin` to be their fork (`gh repo
fork --remote` makes it so). Running it again after more commits updates the request. Show them the URL and
what the request says.

If it answers that the branch is pushed but the request was not opened, for
example with "Resource not accessible by personal access token", they open the
URL it prints in a browser and paste the text of
`.contribute/pull-request.txt`. A wider token is not needed.

Tell them what happens next: the hosted checks run, the receiving side tests
the change on the board, may ask questions, and lands it as a commit that
keeps them as the author. The pull request is then closed rather than merged
by the button; that is normal here.
