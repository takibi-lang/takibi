#!/usr/bin/env python3
"""Planted controls for check_qemu_lane_ports.py: gdbstubs (GitHub issue #2011)
and lanes that start the shell runner on one port (GitHub issue #2230)."""
import contextlib
import io
import pathlib
import shutil
import tempfile

import check_qemu_lane_ports as check
from control_patch import replace_once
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


# A tree with every way a lane reaches the shell runner: a wrapper that adds an
# offset, a make variable, and a wrapper with defaults of its own.
MAKEFILE = """RUNNER ?= scripts/run_kernel_shell_qemu.sh
PARTS := one two
KERNELCHECK_QEMU_LANES := a-qemu b-qemu c-qemu d-qemu
a-qemu: build
\t@$(MAKE) --no-print-directory _a-qemu
_a-qemu:
\t@python3 scripts/smoke.py
b-qemu: build
\t@$(MAKE) _b-qemu
_b-qemu:
\t@# a-qemu keeps the defaults.
\t@env KERNEL_QEMU_SHELL_SERIAL_PORT=18565 KERNEL_QEMU_SHELL_HTTP_PORT=18566 \\
\t\tKERNEL_QEMU_SHELL_NETDEV_QEMU_PORT=18567 \\
\t\tKERNEL_QEMU_SHELL_NETDEV_PEER_PORT=18568 bash $(RUNNER)
\t@env KERNEL_QEMU_SHELL_SKIP_NETWORK=1 KERNEL_QEMU_SHELL_SERIAL_PORT=18565 bash $(RUNNER)
c-qemu: build
\t@bash scripts/wrapper.sh
d-qemu: build $(addprefix _d-,$(PARTS))
\t@true
_d-one:
\t@true
_d-two:
\t@true
build:
\t@true
"""
WRAPPER = "".join(
    f'export KERNEL_QEMU_SHELL_{name}_PORT="${{KERNEL_QEMU_SHELL_{name}_PORT:-{port}}}"\n'
    for name, port in (("SERIAL", 18561), ("HTTP", 18562),
                       ("NETDEV_QEMU", 18563), ("NETDEV_PEER", 18564))
) + "bash scripts/run_kernel_shell_qemu.sh\n"
SMOKE = """KERNEL_QEMU_SHELL_HTTP_PORT_SPAN = 4
os.environ["KERNEL_QEMU_SHELL_HTTP_PORT"] = str(base + offset)
os.execvp("bash", ["bash", "scripts/run_kernel_shell_qemu.sh"])
"""
# (what is planted, file, old text, new text, what the check must say)
SHELL_CASES = (
    ("the inherited defaults", "Makefile",
     "KERNEL_QEMU_SHELL_SERIAL_PORT=18565 KERNEL_QEMU_SHELL_HTTP_PORT=18566", "",
     "tcp:17773 is used by 2 lanes"),
    ("one inherited default", "Makefile",
     "KERNEL_QEMU_SHELL_NETDEV_QEMU_PORT=18567", "", "udp:18081 is used by 2 lanes"),
    ("a wrapper's last listener", "Makefile",
     "HTTP_PORT=18566", "HTTP_PORT=18083", "tcp:18083 is used by 2 lanes"),
    ("a wrapper's own default", "scripts/wrapper.sh",
     ":-18561", ":-18565", "tcp:18565 is used by 2 lanes"),
    ("a wrapper's caller", "Makefile", "@bash scripts/wrapper.sh",
     "@KERNEL_QEMU_SHELL_SERIAL_PORT=17773 bash scripts/wrapper.sh",
     "tcp:17773 is used by 2 lanes"),
    ("the network left on", "Makefile", "KERNEL_QEMU_SHELL_SKIP_NETWORK=1", "",
     "tcp:18080 is used by 2 lanes"),
    ("a generated prerequisite", "Makefile", "_d-two:\n\t@true",
     "_d-two:\n\t@bash $(RUNNER)", "tcp:17773 is used by 2 lanes"),
    ("a port in a make variable", "Makefile", "HTTP_PORT=18566", "HTTP_PORT=$(PORT)",
     "which is not a number"),
    ("two ports on one line", "Makefile", "SKIP_NETWORK=1",
     "SKIP_NETWORK=1 KERNEL_QEMU_SHELL_SERIAL_PORT=18569", "to different ports"),
    ("an offset of no stated size", "scripts/smoke.py", "_SPAN = 4", "_SPAN = COUNT",
     "saying how many ports"),
)


def shell_result(root, makefile):
    """What the shell-runner half of the check says about the tree at ROOT."""
    check.REPO_ROOT = root
    try:
        return "\n".join(check.shell_problems(check.shell_lane_claims(makefile), {}, makefile))
    except check.Unreadable as problem:
        return str(problem)


def shell_controls(cases, runner):
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "scripts").mkdir()
        files = {"Makefile": MAKEFILE, "scripts/wrapper.sh": WRAPPER,
                 "scripts/smoke.py": SMOKE, check.SHELL_RUNNER: runner}
        for name, text in files.items():
            (root / name).write_text(text)
        cases.note()
        found = shell_result(root, MAKEFILE)
        assert not found, f"the unchanged tree is refused: {found}"
        for what, name, old, new, message in SHELL_CASES:
            cases.note()
            planted = replace_once(files[name], old, new, what)
            (root / name).write_text(planted)
            found = shell_result(root, planted if name == "Makefile" else MAKEFILE)
            assert message in found, f"{what}: {found or 'accepted'}"
            (root / name).write_text(files[name])
        # A port that another recipe line declares, for a runner of its own.
        cases.note()
        claimed = {("tcp", 18565): ("@bash scripts/other.sh", "other.sh [PORT]")}
        found = check.shell_problems(check.shell_lane_claims(MAKEFILE), claimed, MAKEFILE)
        assert len(found) == 1 and "tcp:18565 is claimed twice" in found[0], found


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
    root_of_repo = check.REPO_ROOT
    shell_controls(cases, (root_of_repo / check.SHELL_RUNNER).read_text())
    check.REPO_ROOT = root_of_repo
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
        # GitHub issue #2230: the Makefile as it was, and two targets with one line.
        makefile = (root / "Makefile").read_text()
        for name in ("SERIAL_PORT=18565 KERNEL_QEMU_SHELL_HTTP_PORT=18566",
                     "NETDEV_QEMU_PORT=18567", "NETDEV_PEER_PORT=18568"):
            makefile = replace_once(makefile, "KERNEL_QEMU_SHELL_" + name, "")
        smoke = "_kernelcheck-stack-overflow-qemu:\n"
        line = next(line for line in makefile.splitlines()
                    if "run_kernel_stack_overflow_qemutest.sh" in line and line[0] == "\t")
        makefile = replace_once(makefile, smoke, smoke + line + "\n")
        original = (root / "Makefile").read_text()
        (root / "Makefile").write_text(makefile)
        repeat = root / "scripts/repeat_planted.sh"
        repeat.write_text("repeat_kernel_lane.sh --port-base 18683 5 true\n")
        cases.note()
        status, output = run_main()
        for wanted in ("tcp:17773 is used by 2 lanes", "tcp:18080 is used by 2 lanes",
                       "udp:18081 is used by 2 lanes", "tcp:18677 is claimed twice",
                       "--port-base 18683 is below"):
            assert status == 1 and wanted in output, (wanted, output)
        repeat.unlink()
        (root / "Makefile").write_text(original)
        cases.note()
        planted.write_text(REFUSED[0])
        status, output = run_main()
        assert status == 1 and f"{planted.name}: `-gdb tcp::$GDB_PORT` opens" in output, output
    report_pass("qemu-lane-ports controls", f"{cases.ran} planted gdbstubs and port claims behave",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
