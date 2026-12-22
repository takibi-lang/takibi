#!/usr/bin/env python3
"""Planted gdbstub controls for check_qemu_lane_ports.py (GitHub issue #2011)."""
import contextlib
import io
import pathlib
import shutil
import tempfile

import check_qemu_lane_ports as check
from pass_line import CaseCount, report_pass

QEMU = '"$REPO_ROOT/scripts/qemu.sh" -machine virt \\\n    '
GUARD = 'python3 "$REPO_ROOT/scripts/qemu_port_guard.py" lane "tcp:$GDB_PORT" || exit 1\n'
REFUSED = (
    QEMU + '-S -gdb "tcp::$GDB_PORT" &\n',
    QEMU + "-gdb tcp:127.0.0.1:18941 &\n",
    QEMU + '--gdb \\\n    "tcp::$GDB_PORT" &\n',
    "# " + GUARD + QEMU + '-gdb "tcp::$GDB_PORT" &\n',
    GUARD + QEMU + '-gdb "tcp::$OTHER_PORT" &\n',
    GUARD.replace("tcp:", "udp:") + QEMU + '-gdb "tcp::$GDB_PORT" &\n',
    GUARD + QEMU + "-S -s &\n",
    'qemu_args=(-S -s)\n',
    'qemu_args+=(\n    -S\n    -s\n)\n',
    QEMU + '-gdb "$DEVICE" &\n',
    QEMU + "-chardev socket,id=g,host=127.0.0.1,port=18941,server=on -gdb chardev:g &\n",
    'echo "gdbserver tcp::18941" | monitor\n',
    'argv = [QEMU, "-S", "-gdb", f"tcp::{port}"]\n',
    'argv = [QEMU, "-gdb",\n        "tcp::18941"]\n',
    'argv = [QEMU, "-S", "-s"]\n',
    'qmp(s, "human-monitor-command", {"command-line": "gdbserver"})\n',
    'qmp(s, "human-monitor-command", {"command-line": f"gdbserver tcp::{port}"})\n',
)
ALLOWED = (
    GUARD + QEMU + '-S -gdb "tcp::$GDB_PORT" &\n',
    GUARD + QEMU + '-gdb "tcp:127.0.0.1:${GDB_PORT}" &\n',
    QEMU + '-gdb "unix:$SOCKET,server=on,wait=off" -S &\n',
    'argv = [QEMU, "-chardev", "socket,id=g,path=%s,server=on" % s, "-gdb", "chardev:g"]\n',
    'qmp(s, "human-monitor-command", {"command-line": f"gdbserver unix:{path}"})\n',
    'qmp(s, "human-monitor-command", {"command-line": "gdbserver none"})\n',
    '# opens -gdb tcp::1234\ncmp -s "$a" "$b"; ' + QEMU + '-S & [ -s "$log" ]\n',
    'subprocess.run(["make", "-s", "all"])\n',
)


def run_main():
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        return check.main(), output.getvalue()


def main() -> int:
    cases = CaseCount()
    for text in REFUSED:
        cases.note()
        assert check.gdbstub_problems("planted", text)[1], f"accepted: {text}"
    for text in ALLOWED:
        cases.note()
        found = check.gdbstub_problems("planted", text)[1]
        assert not found, f"refused: {text}{found}"
    # The whole check, over a copy of the runners with and without one planted.
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "scripts").mkdir()
        shutil.copy(check.REPO_ROOT / "Makefile", root)
        for path in (check.REPO_ROOT / "scripts").glob("*.[sp][hy]"):
            shutil.copy(path, root / "scripts")
        check.REPO_ROOT = root
        cases.note()
        status, output = run_main()
        assert status == 0, output
        cases.note()
        planted = root / "scripts/run_kernel_planted_qemutest.sh"
        planted.write_text(REFUSED[0])
        status, output = run_main()
        assert status == 1 and f"{planted.name}: `-gdb tcp::$GDB_PORT` opens" in output, output
    report_pass("qemu-lane-ports controls", f"{cases.ran} planted gdbstubs behave",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
