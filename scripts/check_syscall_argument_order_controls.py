#!/usr/bin/env python3
"""Controls for check_syscall_argument_order.py (#1904)."""

from control_patch import replace_once
from check_syscall_argument_order import (SYSCALL_TKB, TABLE, UNBOUND_ARMS,
                                          problems, sources_on_disk)
from pass_line import report_pass

SETSOCKOPT_ARM = """\
    if (number == 208) {
        let fd: usize = x0;
        let level: usize = x1;
        let optname: usize = x2;
        let optval: usize = x%d;
        let optlen: usize = x%d;
"""


def main() -> int:
    sources = sources_on_disk()
    assert not problems(sources), problems(sources)
    kernel = sources[SYSCALL_TKB]
    controls = {
        # #1893 itself: optname read as optval and optval as optlen.
        # getsockopt binds the same names, so the anchor is all of setsockopt's.
        'setsockopt x2/x3 shape of #1893': {SYSCALL_TKB: replace_once(
            kernel, SETSOCKOPT_ARM % (3, 4), SETSOCKOPT_ARM % (2, 3))},
        'a bound arm reads a raw register': {SYSCALL_TKB: replace_once(
            kernel, "syscall_setsockopt(current_authority, fd, level, optname, optval, optlen)",
            "syscall_setsockopt(current_authority, fd, level, optname, optval, x4)")},
        'a binding with a non-Linux name': {SYSCALL_TKB: replace_once(
            kernel, "let how: usize = x1;", "let mode: usize = x1;").replace(
            "how > 2", "mode > 2")},
        'a handler reads a slot under another name': {SYSCALL_TKB: replace_once(
            kernel, "let outp: usize = call.arg2;", "let outp: usize = call.arg3;")},
        'Linux table shifted for setsockopt': {TABLE: replace_once(
            sources[TABLE], "sys_setsockopt\tfd,level,optname,optval,optlen",
            "sys_setsockopt\tfd,level,optval,optlen,optname")},
    }
    for name, change in controls.items():
        for path, text in change.items():
            assert text != sources[path], name
        assert problems({**sources, **change}), name
    # The ratchet: an unlisted raw arm and a stale row are refused.
    listed = dict(UNBOUND_ARMS)
    del listed["uname"]
    assert problems(sources, listed), 'unlisted raw arm'
    assert problems(sources, {**UNBOUND_ARMS, "setsockopt": "stale"}), 'stale row'
    report_pass("syscall-argument-order-controls",
                "#1893's setsockopt shape, a raw read in a bound arm, a non-Linux "
                "binding name, a handler's wrong slot, a shifted table row and the "
                "ratchet are refused",
                controls=len(controls) + 2)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
