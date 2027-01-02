#!/usr/bin/env python3
"""No syscall registered as an ext2 reader waits for the ext2 mutation guard.

Usage: buildcheck_ext2_reader_self_wait.py <kernel>.facts/callgraph.tsv

GitHub issue #1015. A syscall that reaches ext2 is counted as a reader at
entry (syscall_ext2_reader_mark, GitHub issue #559) until
syscall_ext2_reader_take releases it. ext2_mutation_take waits until no
reader is counted. A registered syscall that then takes the guard waits for
itself, forever: #967 met this with openat O_CREAT and avoided it by not
registering that path. Nothing in the compiler stops the next mutating
syscall from repeating it, so this check reads the --facts callgraph.tsv table
(GitHub issue #987, scripts/call_graph_table.py) and refuses:

1. a caller of syscall_ext2_reader_mark other than the reviewed REGISTRARS, or a caller
   of syscall_ext2_reader_take other than RELEASERS -- either would move the
   registered window this check reasons about;
2. any path from the registered window to ext2_mutation_take. The window is
   every callee of the registrars and releasers, and the call chains below
   them. Reviewed edges that require prior release end that window. A callee named in
   MUTATING_ARMS is allowed, with the syscall numbers it serves: those are
   numbers syscall_ext2_read_mode does not register;
3. a MUTATING_ARMS entry that no longer reaches the guard (a claim about
   nothing).

What the table cannot say: which syscall NUMBER selects which arm of
REGISTRAR. The rule is function-level: a new mutation written as a helper
the dispatch calls is refused until it is named in MUTATING_ARMS with the
numbers it serves, which is the review point; an arm that takes the guard
inline in REGISTRAR is covered by the ext2_mutation_take entry and by the
comment on syscall_ext2_read_mode, not by this check.

Exit code only (0 = pass, 1 = fail).
"""

import sys

import call_graph_table
from pass_line import report_pass

SYSCALL_FILE = "kernel/kernel/syscall.tkb"
LOCK_FILE = "kernel/fs/ext2/mutation_lock.tkb"
TAKE = "ext2_mutation_take"
MKDIR_TAKE = "ext2_mkdir_mutation_take"
TAKES = {TAKE: LOCK_FILE, MKDIR_TAKE: SYSCALL_FILE, "ext2_mutation_try_take": LOCK_FILE}
MARK = "syscall_ext2_reader_mark"
RELEASE = "syscall_ext2_reader_take"
REGISTRAR = "kernel_syscall_dispatch_action"
POSITION = "syscall_with_position"
POSITION_SEEK = "syscall_lseek_position_answer"
POSITION_WRITE = "syscall_write_position"
INACTIVE_RETIREMENT = "syscall_finish_inode_retirement_without_current"
REGISTRARS = (REGISTRAR, POSITION, POSITION_SEEK)
RELEASERS = (
    "syscall_dispatch_finish", "kernel_syscall_child_exec_return",
    "kernel_syscall_dispatch_action", "syscall_finish_ext2_reader",
    "syscall_execve", "syscall_pipe_io", "syscall_socket_io", "syscall_accept",
    "syscall_connect", "syscall_fcntl_lock",
)

# The typed retirement cut is one caller-to-drain edge. These body digests
# protect the mint and its immediate caller while the witness is private to
# their shared source file. A change requires reviewing the release again.
CLOSE_CALLER = "syscall_finish_inode_retirement"
CLOSE_MINT = "syscall_close_release_ext2_reader"
CLOSE_DRAIN = "syscall_close_retirement_drain"
CLOSE_BODIES = {
    CLOSE_CALLER: "1b4d5859309e2d8c89a499962e9ead49",
    CLOSE_MINT: "dbf82a38042eb700d8fb933836d7cd35",
}


def close_release_edge(rows: dict[str, dict]) -> tuple[str, str] | None:
    for name, digest in CLOSE_BODIES.items():
        row = rows.get(name)
        if row is None or row["file"] != SYSCALL_FILE or row["body_hash"] != digest:
            return None
    drain = rows.get(CLOSE_DRAIN)
    if (drain is None or drain["file"] != SYSCALL_FILE
            or "released: borrow CloseExt2ReaderReleased[frame_process]" not in drain["params"]
            or "entry: borrow FrameRef[frame_process,ExceptionLevel::El0]" not in drain["params"]):
        return None
    return CLOSE_CALLER, CLOSE_DRAIN


# These two bodies release the reader directly. A call graph cannot prove
# statement order. Keep the reviewed release-to-call edges tied to the bodies
# and keep inspecting every other edge.
POSITION_RELEASE_BODIES = {
    # #51 (D7260): the sendfile arm also asks whether the output descriptor
    # has O_NONBLOCK, a lookup under the descriptor table's hold; reviewed, it
    # reaches no ext2 drain, and the release-to-write order is as before.
    (POSITION, POSITION_WRITE): "2df5397c8705e41fcc58dca76b234ae2",
    # #1626: the inactive retirement leaves its reader before one checked try.
    (INACTIVE_RETIREMENT, "kernel_ext2_reclaim_without_task"): "abf62468f5a668203aba893c6f91764b",
}


def position_release_edges(rows: dict[str, dict]) -> set[tuple[str, str]]:
    return {
        (caller, callee)
        for (caller, callee), digest in POSITION_RELEASE_BODIES.items()
        if (row := rows.get(caller)) is not None
        and row["file"] == SYSCALL_FILE
        and row["body_hash"] == digest
        and callee in names(row["callees"])
    }


# Callees of the registered window that do reach the guard, and the syscall
# numbers they serve. Each number must be one syscall_ext2_read_mode
# answers false for; that function's comment says why.
MUTATING_ARMS = {
    TAKE: "taken inline by REGISTRAR for no-frame mkdirat (34), unlinkat (35), "
          "renameat (38), truncate (45), ftruncate (46), and "
          "openat with O_CREAT or O_TRUNC (56, #967/#1016)",
    MKDIR_TAKE: "taken inline by REGISTRAR for ordinary mkdirat (34), unlinkat (35), "
                "renameat (38), truncate (45), ftruncate (46), and "
                "openat with O_CREAT or O_TRUNC (56, #967/#1016)",
    "syscall_make_name": "symlinkat (36) and linkat (37)",
    "syscall_chmod": "fchmod (52) and fchmodat (53)",
    "syscall_chown": "fchownat (54) and fchown (55)",
    "syscall_utimensat": "utimensat (88)",
    "syscall_attribute_write": "setxattr (5 to 7) and removexattr (14 to 16)",
    "syscall_truncate_parked": "truncate (45) to a retained inode",
    "syscall_copy_file_range": "copy_file_range (285), which is no reader (#2659)",
    "syscall_splice": "splice (76), which is no reader (#2659)",
    "kernel_syscall_private": "the test root's private calls (0x0100_0000.., "
                              "#1726, #1743): tag 31's deferred-reclaim fixture "
                                   "(#1626), whose try never waits",
    "syscall_ext2_rest_call": "write (64) and writev (66) on a held file "
                              "(#2612) without a frame, through "
                              "syscall_ext2_write_locked",
    "syscall_unheld_write_call": "write (64) and writev (66) by number where "
                                 "no file was held (#2612)",
}


def by_name(rows: list[dict]) -> dict[str, dict]:
    return {row["name"]: row for row in rows}


def names(entries: list[str]) -> list[str]:
    return [call_graph_table.callee_name(entry) for entry in entries]


def chain_to_take(rows: dict[str, dict], start: str,
                  release_edges: frozenset[tuple[str, str]] = frozenset()) -> list[str] | None:
    """A shortest call chain start -> ... -> TAKE, or None."""
    if start in TAKES:
        return [start]
    parent = {start: None}
    frontier = [start]
    while frontier:
        following = []
        for name in frontier:
            row = rows.get(name)
            if row is None:
                continue
            for entry in row["callees"]:
                callee = call_graph_table.callee_name(entry)
                if (name, callee) in release_edges and call_graph_table.callee_file(entry) == TAKES.get(callee, SYSCALL_FILE):
                    continue
                if callee in parent:
                    continue
                if callee in TAKES and call_graph_table.callee_file(entry) != TAKES[callee]:
                    continue
                parent[callee] = name
                if callee in TAKES:
                    chain = [callee]
                    while parent[chain[-1]] is not None:
                        chain.append(parent[chain[-1]])
                    return list(reversed(chain))
                following.append(callee)
        frontier = following
    return None


def self_wait_problems(table: list[dict]) -> tuple[list[str], int]:
    """Problems found, and how many window callees were checked."""
    rows = by_name(table)
    problems = []
    release_edge = close_release_edge(rows)
    position_edges = position_release_edges(rows)
    release_edges = frozenset(position_edges | ({release_edge} if release_edge else set()))
    releasers = RELEASERS + (POSITION, INACTIVE_RETIREMENT) + ((CLOSE_MINT,) if release_edge else ())
    if release_edge is None:
        problems.append("retirement drain needs the reviewed reader-release witness")
    if position_edges != POSITION_RELEASE_BODIES.keys():
        problems.append("position or inactive retirement reader release needs review")
    for name, file in (*TAKES.items(),
                       (MARK, SYSCALL_FILE),
                       (RELEASE, SYSCALL_FILE),
                       *((registrar, SYSCALL_FILE) for registrar in REGISTRARS),
                       *((releaser, SYSCALL_FILE) for releaser in releasers)):
        if name not in rows or rows[name]["file"] != file:
            problems.append(f"{name} is not defined in {file}; a rename would "
                            "leave this check reasoning about nothing")
    if problems:
        return problems, 0
    marks = sorted(set(names(rows[MARK]["callers"])))
    if marks != sorted(REGISTRARS):
        problems.append(
            f"{MARK} is called by {', '.join(marks) or 'nothing'}, not by "
            f"{', '.join(REGISTRARS)}. A new reader registration opens a window this "
            "check does not see: register in the one dispatch, or extend "
            "REGISTRAR in this script with the window it opens")
    releases = sorted(set(names(rows[RELEASE]["callers"])))
    if releases != sorted(releasers):
        problems.append(
            f"{RELEASE} is called by {', '.join(releases) or 'nothing'}, not by "
            f"{', '.join(sorted(releasers))}: the registration is now released "
            "somewhere this check does not include in the window; update RELEASERS")
    # MUTATING_ARMS are dispatch arms: allowed only as REGISTRAR's own
    # callees. A releaser runs for every registered syscall alike.
    window = [
        (owner, callee)
        for owner in sorted(set(REGISTRARS) | set(releasers))
        for callee in sorted(set(names(rows[owner]["callees"])))
    ]
    checked = 0
    for owner, callee in window:
        if callee in (REGISTRAR, "*") or (owner, callee) in release_edges:
            continue
        checked += 1
        chain = chain_to_take(rows, callee, release_edges)
        if chain is None:
            continue
        if owner == REGISTRAR and callee in MUTATING_ARMS:
            continue
        problems.append(
            f"{' -> '.join([owner] + chain)}: "
            f"{callee} runs while the syscall is counted as an ext2 reader "
            f"({MARK}) and reaches {chain[-1]}, which waits for every counted "
            "reader, itself included (GitHub issue #1015). Do not register "
            "the syscall in syscall_ext2_read_mode, or, if it is already "
            "unregistered, name it in MUTATING_ARMS with the numbers it serves")
    for arm in MUTATING_ARMS:
        if (REGISTRAR, arm) not in window or chain_to_take(rows, arm) is None:
            problems.append(
                f"MUTATING_ARMS names {arm}, which is no longer a window "
                f"callee that reaches {TAKE}: remove the entry")
    return problems, checked


def planted(table: list[dict], name: str, change) -> list[dict]:
    """A copy of the table with one row's callees changed; the row must exist."""
    if sum(row["name"] == name for row in table) != 1:
        raise SystemExit(f"FAIL ext2-reader-self-wait: the negative control's "
                         f"subject {name} is not in the table exactly once")
    copy = [dict(row) for row in table]
    target = next(row for row in copy if row["name"] == name)
    target["callees"] = change(list(target["callees"]))
    return copy


def take_entry(table: list[dict], name: str) -> str:
    row = next(row for row in table if row["name"] == name)
    return f"{name}@{row['file']}:{row['line']}"


def mark_entry(table: list[dict]) -> str:
    row = next(row for row in table if row["name"] == MARK)
    return f"{MARK}@{row['file']}:{row['line']}"


def with_caller(table: list[dict], callee: str, caller: str) -> list[dict]:
    """Record caller in callee's callers too, as the compiler would."""
    row = next(row for row in table if row["name"] == caller)
    for target in table:
        if target["name"] == callee:
            target["callers"] = target["callers"] + [f"{caller}@{row['file']}:{row['line']}"]
    return table


def controls_fail(table: list[dict]) -> list[str]:
    """Self-waits planted in the table that must be refused; the ones that are not."""
    failed = []
    take = take_entry(table, TAKE)
    for name in TAKES:
        entry = take_entry(table, name)
        registered = planted(table, "syscall_openat", lambda callees: callees + [entry])
        if not self_wait_problems(registered)[0]:
            failed.append(f"a registered reader handler reaching {name}")
        if not self_wait_problems([row for row in table if row["name"] != name])[0]:
            failed.append(f"missing acquisition root {name}")
    # The exec prepare, run after dispatch with the registration still held.
    if not self_wait_problems(planted(table, "kernel_syscall_child_exec_return",
                                      lambda callees: callees + [take]))[0]:
        failed.append("a releaser that takes the guard before releasing")
    # A second registration site.
    second = planted(table, "syscall_ext2_write_locked",
                     lambda callees: callees + [mark_entry(table)])
    if not self_wait_problems(with_caller(second, MARK, "syscall_ext2_write_locked"))[0]:
        failed.append("a second reader registration")
    for owner in sorted({caller for caller, _ in POSITION_RELEASE_BODIES}):
        unreviewed = [dict(row, body_hash="unreviewed") if row["name"] == owner
                      else row for row in table]
        if not self_wait_problems(unreviewed)[0]:
            failed.append(f"{owner} with an unreviewed release")
    early = planted(table, POSITION, lambda callees: callees + [take])
    if not self_wait_problems(early)[0]:
        failed.append("position dispatcher with an additional direct acquisition")
    seek_wait = planted(table, POSITION_SEEK, lambda callees: callees + [take])
    if not self_wait_problems(seek_wait)[0]:
        failed.append("seek reader window with a direct acquisition")
    if close_release_edge(by_name(table)):
        removed = [dict(row, params=[]) if row["name"] == CLOSE_DRAIN else row
                   for row in table]
        if not self_wait_problems(removed)[0]:
            failed.append("close drain without the release witness")
        changed_mint = [dict(row, body_hash="unreviewed") if row["name"] == CLOSE_MINT
                        else row for row in table]
        if not self_wait_problems(changed_mint)[0]:
            failed.append("close reader release with an unreviewed mint body")
        shortcut = planted(table, CLOSE_CALLER, lambda callees: callees + [take])
        if not self_wait_problems(shortcut)[0]:
            failed.append("close caller with an additional direct acquisition")
    return failed


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.splitlines()[2], file=sys.stderr)
        return 2
    try:
        table = call_graph_table.read(sys.argv[1])
    except (OSError, call_graph_table.TableError) as error:
        print(f"FAIL ext2-reader-self-wait: {error}")
        return 1
    problems, checked = self_wait_problems(table)
    for problem in problems:
        print(f"ERROR ext2-reader-self-wait: {problem}")
    if problems:
        print("FAIL ext2-reader-self-wait: a registered ext2 reader can wait for itself")
        return 1
    if not_refused := controls_fail(table):
        print("FAIL ext2-reader-self-wait: negative control(s) "
              f"{'; '.join(not_refused)} were accepted, so this check proves nothing")
        return 1
    report_pass(
        "ext2-reader-self-wait",
        f"{checked} callee(s) of the registered reader window in {sys.argv[1]} "
        f"checked, {len(MUTATING_ARMS)} unregistered mutating arm(s) named, and "
        "a planted reader self-wait is refused",
        window_callees=checked,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
