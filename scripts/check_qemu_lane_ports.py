#!/usr/bin/env python3
"""Refuse a build in which two QEMU lanes claim the same protocol:port.

GitHub issue #414's lane took 18683-18686 because only one of the two places
a lane's ports are written down was checked. `make kernelcheck` runs every
kernelcheck-*-qemu lane concurrently, and kernelcheck-qemu-debug's ports are
not in any script -- they are `env KERNEL_QEMU_SERIAL_PORT=18683 ...` in the
Makefile recipe, overriding the shared runner's defaults. The collision
surfaced as that lane's host-side network peer timing out with no UART
output, i.e. as a failure that named the kernel for something the kernel was
never asked about.

scripts/qemu_port_guard.py (issue #407) already catches a busy port at
RUNTIME, and could not catch this: it is told one lane's claims and compares
them against what is bound right now, so two lanes whose claims overlap only
partially -- tcp:18684 here, udp:18684 there -- pass it individually and
still ruin each other's run. This checks the claims against each other,
before anything runs.

What it reads, per lane:

  * the `qemu_port_guard.py` invocation in each scripts/run_kernel_*.sh,
    which is where a lane declares its protocol:port pairs by construction;
  * the `VAR="${ENV_NAME:-DEFAULT}"` line each of those variables comes from;
  * every Makefile recipe that runs the script, for `ENV_NAME=NNNNN`
    overrides -- one recipe line is one lane INSTANCE, so the same runner
    invoked three times with three different port sets is three lanes.

Every caller of the interactive shell runner inherits that runner's default
ports unless it sets its own, and most callers reach it through a wrapper or a
make variable, so no recipe line names it. GitHub issue #2230: the production
boot and the shell smoke test were two such callers in one `make -j`. So for
each lane `make kernelcheck` runs, this follows the recipe down to the runner
(scripts/lane_scripts.py's references) with the ports set on the way, and
refuses two lanes that end on one port. A port it cannot read is refused too.

A lane that does not call the port guard declares nothing here. For a gdbstub
that silence is refused: GDB attaches to whatever answers, so on a shared port
it can drive, and kill, another worktree's guest (D2901). Every place a script
opens a QEMU gdbstub (`-gdb`, `-s`, the monitor's `gdbserver`) must name a unix
socket, or a TCP port variable that the same script passes to the guard. A
device this cannot read, such as `-gdb "$DEVICE"`, is refused too. OpenOCD's
`gdb_port` is not a QEMU stub: the board lease serializes it.
"""

import pathlib
import re
import sys

from check_lane_budget import qemu_leaf_lanes
from lane_scripts import NOT_SCANNED, Deriver
from pass_line import report_pass
from source_scan import per_file

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT_GLOB = "run_kernel_*.sh"

GUARD_CALL = re.compile(
    r"qemu_port_guard\.py\"?\s+(?P<args>(?:\\\s*\n|[^\n])*?)\s*(?:\|\|\s*exit|\n)",
    re.MULTILINE,
)
GUARD_ARG = re.compile(r"\"(?P<proto>tcp|udp):\$(?P<var>[A-Z_]+)\"")
VAR_DEFAULT = re.compile(
    r"^(?P<var>[A-Z_]+)=\"\$\{(?P<env>[A-Z0-9_]+):-(?P<default>\d+)\}\"", re.MULTILINE
)
ENV_OVERRIDE = re.compile(r"(?P<env>[A-Z0-9_]+)=(?P<port>\d+)")

# GitHub issue #2011: where a script opens a gdbstub, in shell or in a Python
# argv list, and the device it names (empty when there is none to read).
STUB = re.compile(
    r"""(?<![\w-])(?P<how>--?gdb|gdbserver)(?![\w-])["',\s]*(?:f["'])?(?P<device>[^\s"',)\]]*)"""
)
# `-s` is QEMU's shorthand for `-gdb tcp::1234`. Other tools have a `-s`, so it
# counts after a word naming QEMU in one command or array, or as a quoted word.
STUB_SHORT = re.compile(
    r"""(?i:qemu)(?:[^|;&\n]*|\w*\+?=\([^)]*)(?<![\w-])-s(?![\w-])|(?<!"make", )["']--?s["']"""
)
TCP_DEVICE = re.compile(r"tcp:[^:]*:\$\{?(?P<var>[A-Z_]+)\}?")

SHELL_RUNNER = "scripts/run_kernel_shell_qemu.sh"
SHELL_PORT = re.compile(r"KERNEL_QEMU_SHELL_\w*PORT")
SKIP_NETWORK = "KERNEL_QEMU_SHELL_SKIP_NETWORK"
# The runner builds its guard arguments in an array; `+=` adds the ones it
# leaves out under SKIP_NETWORK.
SHELL_GUARD = re.compile(r"guard_ports(?P<more>\+?)=\((?P<args>[^)]*)\)")
# NAME=VALUE in shell or make text, and os.environ["NAME"] = VALUE in Python.
ENV_SET = re.compile(r"""\b(?P<env>KERNEL_QEMU_\w+)=(?P<value>"[^"]*"|[^\s;)]*)""")
ENV_SET_PY = re.compile(
    r"""os\.environ\[["'](?P<env>KERNEL_QEMU_\w+)["']\]\s*=(?!=)\s*(?P<value>.*)""")
ADDPREFIX = re.compile(r"\$\(addprefix (?P<prefix>[^,$]*),\$\((?P<name>\w+)\)\)")
INHERIT = re.compile(r"\$?\$\{(?P<env>\w+):-(?P<default>\d+)\}")

SESSION_PORTS = REPO_ROOT / "scripts" / "qemu_session_ports.sh"


def session_port_constants():
    """The block geometry, read from the one file that defines it."""
    text = SESSION_PORTS.read_text(encoding="utf-8")
    wanted = (
        "QEMU_SESSION_PORT_STRIDE",
        "QEMU_SESSION_PORT_BLOCKS",
        "QEMU_SESSION_EPHEMERAL_FLOOR",
        "QEMU_SESSION_REPEAT_BASE",
        "QEMU_SESSION_REPEAT_STEP",
        "QEMU_SESSION_REPEAT_MAX_SAMPLES",
    )
    found = {}
    for name in wanted:
        match = re.search(rf"^{name}=(\d+)$", text, re.MULTILINE)
        if match is None:
            print(f"ERROR\t{SESSION_PORTS.name}: no {name}=N line to read")
            return None
        found[name] = int(match.group(1))
    return found


def check_block_geometry(ports):
    """A session's whole port set must fit in one block, and the highest block
    must stay below the ephemeral range. Both hold today by a wide margin; a
    lane added outside the window is what this is here to catch."""
    constants = session_port_constants()
    if constants is None:
        return False
    stride = constants["QEMU_SESSION_PORT_STRIDE"]
    blocks = constants["QEMU_SESSION_PORT_BLOCKS"]
    floor = constants["QEMU_SESSION_EPHEMERAL_FLOOR"]

    low, high = min(ports), max(ports)
    span = high - low
    ok = True
    if span >= stride:
        print(
            f"ERROR\tlane ports span {span + 1} ({low}..{high}) but one session "
            f"block is {stride} wide, so two sessions would overlap. Move the "
            f"outlying lane or raise QEMU_SESSION_PORT_STRIDE in "
            f"{SESSION_PORTS.name} (and lower the block count to match)."
        )
        ok = False
    top = high + stride * (blocks - 1)
    if top >= floor:
        print(
            f"ERROR\tthe highest session block reaches {top}, at or above the "
            f"ephemeral floor {floor}. Lower QEMU_SESSION_PORT_BLOCKS in "
            f"{SESSION_PORTS.name} or move the lanes down."
        )
        ok = False

    # The repeated-lane window shares the block, so it has to start above every
    # declared lane and end before the next session's block begins.
    repeat_base = constants["QEMU_SESSION_REPEAT_BASE"]
    repeat_top = (
        repeat_base
        + constants["QEMU_SESSION_REPEAT_STEP"]
        * constants["QEMU_SESSION_REPEAT_MAX_SAMPLES"]
        - 1
    )
    block_top = low + stride - 1
    if repeat_base <= high:
        print(
            f"ERROR\tthe repeat window starts at {repeat_base}, at or below the "
            f"highest lane port {high}, so a repeated sample can take a lane's "
            f"own port. Raise QEMU_SESSION_REPEAT_BASE in {SESSION_PORTS.name}."
        )
        ok = False
    if repeat_top > block_top:
        print(
            f"ERROR\tthe repeat window ends at {repeat_top}, past this block's "
            f"last port {block_top}, so a long repeat run reaches into the next "
            f"session's block. Lower QEMU_SESSION_REPEAT_MAX_SAMPLES or raise "
            f"QEMU_SESSION_PORT_STRIDE in {SESSION_PORTS.name}."
        )
        ok = False
    return ok


def lane_claims(script: pathlib.Path):
    """[(proto, env_name, default_port)] this script declares to the guard."""
    text = script.read_text(encoding="utf-8")
    defaults = {
        m.group("var"): (m.group("env"), int(m.group("default")))
        for m in VAR_DEFAULT.finditer(text)
    }
    claims = []
    for call in GUARD_CALL.finditer(text):
        for arg in GUARD_ARG.finditer(call.group("args")):
            var = arg.group("var")
            if var not in defaults:
                print(
                    f"ERROR\t{script.name}: {arg.group('proto')}:${var} is passed to "
                    "the port guard but has no VAR=\"${ENV:-DEFAULT}\" line to read a "
                    "default from"
                )
                return None
            env, default = defaults[var]
            claims.append((arg.group("proto"), env, default))
    return claims


@per_file
def gdbstub_problems(name: str, text: str):
    """(stubs opened, (problem, ...)) for one script's text."""
    code = re.sub(r"^\s*#.*\n", "", text, flags=re.MULTILINE).replace("\\\n", " ")
    guarded = {
        arg.group("var")
        for call in GUARD_CALL.finditer(code)
        for arg in GUARD_ARG.finditer(call.group("args"))
        if arg.group("proto") == "tcp"
    }
    stubs, problems = 0, []
    for stub in STUB.finditer(code):
        device = stub.group("device")
        if device == "none":
            continue
        stubs += 1
        tcp = TCP_DEVICE.fullmatch(device)
        if device.startswith("unix:") or (tcp and tcp.group("var") in guarded):
            continue
        if device.startswith("chardev:"):
            spec = rf"""socket,(?=[^"'\s]*\bid={re.escape(device[8:])}\b)[^"'\s]*\bpath="""
            if re.search(spec, code):
                continue
        problems.append(f"{name}: `{stub.group('how')} {device}`")
    for _short in STUB_SHORT.finditer(code):
        stubs += 1
        problems.append(f"{name}: `-s` (tcp::1234, one port for every worktree)")
    return stubs, tuple(problems)


def check_gdbstubs():
    """The number of gdbstubs opened, or None when one is refused."""
    # The checks under scripts/ start no guest and quote refused text; a build
    # running beside this one writes and removes scripts under kernel/build.
    scripts = [
        path
        for tree, pattern in (("scripts", "*"), ("kernel", "**/*"))
        for suffix in (".sh", ".py")
        for path in sorted((REPO_ROOT / tree).glob(pattern + suffix))
        if not (
            re.match(r"(?:slow|build)?check_", path.name)
            if tree == "scripts"
            else path.is_relative_to(REPO_ROOT / "kernel" / "build")
        )
    ]
    stubs, problems = 0, []
    for path in scripts:
        opened, found = gdbstub_problems(
            str(path.relative_to(REPO_ROOT)), path.read_text(encoding="utf-8")
        )
        stubs += opened
        problems += found
    for problem in problems:
        print(
            f"ERROR\t{problem} opens a gdbstub that is neither a unix socket "
            "nor a port this script passes to qemu_port_guard.py. Use "
            '-gdb "unix:$SOCKET,server=on,wait=off" with a socket private to the run'
        )
    return None if problems else stubs


def makefile_instances(script_name: str):
    """[(label, {env: port})] -- one entry per Makefile recipe running it."""
    makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
    instances = []
    for line in makefile.splitlines():
        if script_name not in line:
            continue
        stripped = line.strip()
        if not stripped.startswith("@") and not stripped.startswith("bash"):
            continue
        overrides = {
            m.group("env"): int(m.group("port")) for m in ENV_OVERRIDE.finditer(line)
        }
        instances.append((stripped, overrides))
    return instances


def recipe_lines(makefile, lane):
    """LANE's own recipe lines and its `_LANE` recipe's, as makefile_instances
    labels them."""
    return {
        line.strip()
        for target in (lane, f"_{lane}")
        for recipe in re.findall(
            rf"^{re.escape(target)}:.*\n((?:\t.*\n)*)", makefile, re.MULTILINE)
        for line in recipe.splitlines()
    }


class Unreadable(Exception):
    """A port of the shell runner that this check cannot follow."""


def shell_runner_claims():
    """[(proto, env_name, default_port, needs_network)] of the shell runner."""
    text = (REPO_ROOT / SHELL_RUNNER).read_text(encoding="utf-8")
    defaults = {
        m.group("var"): (m.group("env"), int(m.group("default")))
        for m in VAR_DEFAULT.finditer(text)
    }
    claims = [
        (arg.group("proto"), *defaults[arg.group("var")], bool(guard.group("more")))
        for guard in SHELL_GUARD.finditer(text)
        for arg in GUARD_ARG.finditer(guard.group("args"))
    ]
    if len(claims) != text.count("_PORT:-"):
        raise Unreadable(f"{SHELL_RUNNER} declares {text.count('_PORT:-')} default "
                         f"ports and {len(claims)} guard_ports entries were read")
    return claims


def settings(text, where, python, env):
    """ENV after TEXT's assignments. A value is a number, or (first, count)
    for a wrapper that adds an offset to the port it was given."""
    after = dict(env)
    here = {}
    for found in (ENV_SET_PY if python else ENV_SET).finditer(text):
        name, value = found.group("env"), found.group("value").strip("\"'")
        inherit = INHERIT.fullmatch(value)
        if value.isdigit():
            new = int(value)
        elif inherit:
            new = env.get(inherit.group("env"), int(inherit.group("default")))
        elif python and SHELL_PORT.fullmatch(name):
            span = re.search(rf"^{name}_SPAN = (\d+)$", text, re.MULTILINE)
            if span is None:
                raise Unreadable(f"{where} computes {name} without a "
                                 f"`{name}_SPAN = N` line saying how many ports it takes")
            new = (env.get(name), int(span.group(1)))
        elif SHELL_PORT.fullmatch(name) or name == SKIP_NETWORK:
            raise Unreadable(f"{where} sets {name}={value}, which is not a number")
        else:
            continue
        if here.setdefault(name, new) != new:
            raise Unreadable(f"{where} sets {name} twice, to different ports")
        after[name] = new
    return after


class ShellCalls:
    """The environments a lane starts the shell runner in, inherited defaults
    included. A node is ("target" | "variable" | "file", name)."""

    def __init__(self, makefile):
        self.deriver = Deriver(makefile, REPO_ROOT)
        self.children_of = {}
        self.reaching = {}

    def texts(self, node):
        """[(text, is_makefile_text, is_python)] that NODE runs."""
        kind, name = node
        if kind == "target":
            prereqs, recipe = self.deriver.rules[name]
            prereqs = [ADDPREFIX.sub(self.prefixed, " ".join(prereqs))]
            # A recipe comment runs nothing, and may well name another lane.
            return [(line, True, False) for line in (*recipe, " ".join(prereqs))
                    if not line.lstrip("@- \t").startswith("#")]
        if kind == "variable":
            return [(self.deriver.variables[name], True, False)]
        body = None if name in NOT_SCANNED else self.deriver.body(name)
        return [] if body is None else [(body, False, name.endswith(".py"))]

    def prefixed(self, call):
        """The words of $(addprefix PREFIX,$(NAME))."""
        words = self.deriver.variables.get(call.group("name"), "").split()
        return " ".join(call.group("prefix") + word for word in words)

    def named(self, text, makefile, python):
        """The nodes TEXT names, cached: lanes share almost all of them."""
        key = (text, makefile, python)
        if key not in self.children_of:
            variables, targets, paths = self.deriver.scan(*key)
            self.children_of[key] = sorted(
                {("variable", name) for name in variables}
                | {("target", name) for name in targets}
                | {("file", rel) for rel in paths if (REPO_ROOT / rel).is_file()})
        return self.children_of[key]

    def reaches(self, start):
        """Whether START leads to the runner."""
        if start not in self.reaching:
            seen, todo = {start}, [start]
            while todo and ("file", SHELL_RUNNER) not in seen:
                for text in self.texts(todo.pop()):
                    new = set(self.named(*text)) - seen
                    seen |= new
                    todo += new
            self.reaching[start] = ("file", SHELL_RUNNER) in seen
            if not self.reaching[start]:
                self.reaching.update(dict.fromkeys(seen, False))
        return self.reaching[start]

    def environments(self, node, env=None, path=()):
        """[(environment, the path that led to the runner)] below NODE."""
        path = (*path, node)
        if node == ("file", SHELL_RUNNER):
            return [(env or {}, path)]
        found = []
        for text, makefile, python in self.texts(node):
            nexts = [n for n in self.named(text, makefile, python)
                     if n not in path and self.reaches(n)]
            if nexts:
                after = settings(text, node[1], python, env or {})
                for following in nexts:
                    found += self.environments(following, after, path)
        return found


def shell_lane_claims(makefile):
    """{(proto, port): {lane: how it got there}} over the lanes that
    `make kernelcheck` runs at once and that start the shell runner. Two steps
    of one lane may share a port: they run one after the other."""
    claims = shell_runner_claims()
    calls = ShellCalls(makefile)
    claimed = {}
    for lane in qemu_leaf_lanes(makefile):
        for env, path in calls.environments(("target", lane)):
            for proto, name, default, network in claims:
                if network and env.get(SKIP_NETWORK) == 1:
                    continue
                port, count = env.get(name, default), 1
                if isinstance(port, tuple):
                    port, count = port[0] or default, port[1]
                how = f"[{name}{'' if name in env else ' default'}] " + " > ".join(
                    name for _kind, name in path[1:])
                for number in range(port, port + count):
                    claimed.setdefault((proto, number), {}).setdefault(lane, how)
    return claimed


def shell_problems(shell, claimed, makefile):
    """The ports in SHELL (shell_lane_claims) that something else takes too."""
    problems = []
    for (proto, port), owners in sorted(shell.items()):
        users = "".join(f"\n  {lane}\n    {how}" for lane, how in owners.items())
        if len(owners) > 1:
            problems.append(
                f"{proto}:{port} is used by {len(owners)} lanes that start the shell "
                f"runner; set KERNEL_QEMU_SHELL_*_PORT for one of them:{users}")
        # A lane may start the shell runner on a port its own recipe declares (the
        # race-window runner's churn workload does); no other line may declare it.
        label, where = claimed.get((proto, port), (None, None))
        if label and not all(label in recipe_lines(makefile, lane) for lane in owners):
            problems.append(f"{proto}:{port} is claimed twice:\n  {where}\n"
                            f"    in {label[:110]}{users}")
    return problems


def repeat_base_problems():
    """A fixed --port-base that repeat_kernel_lane.sh refuses on every run."""
    constants = session_port_constants() or {}
    base = constants.get("QEMU_SESSION_REPEAT_BASE", 0)
    return [
        f"{path.name}: --port-base {found.group(1)} is below the repeat window's "
        f"{base}, so repeat_kernel_lane.sh always refuses it; leave the option out"
        for path in sorted((REPO_ROOT / "scripts").glob("repeat_*.sh"))
        for found in re.finditer(r"--port-base (\d+)", path.read_text(encoding="utf-8"))
        if int(found.group(1)) < base
    ]


def main() -> int:
    stubs = check_gdbstubs()
    if stubs is None:
        print("FAIL qemu-lane-ports: a gdbstub is open to another worktree's GDB")
        return 1
    claimed = {}
    failed = False
    lanes = 0
    for script in sorted((REPO_ROOT / "scripts").glob(SCRIPT_GLOB)):
        claims = lane_claims(script)
        if claims is None:
            return 1
        if not claims:
            continue
        instances = makefile_instances(script.name) or [(f"{script.name} (defaults)", {})]
        for label, overrides in instances:
            lanes += 1
            for proto, env, default in claims:
                port = overrides.get(env, default)
                key = (proto, port)
                where = f"{script.name} [{env}]"
                if key in claimed:
                    print(
                        f"ERROR\t{proto}:{port} is claimed twice:\n"
                        f"  {claimed[key][1]}\n    in {claimed[key][0][:110]}\n"
                        f"  {where}\n    in {label[:110]}"
                    )
                    failed = True
                    continue
                claimed[key] = (label, where)
    try:
        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        shell = shell_lane_claims(makefile)
    except Unreadable as problem:
        print(f"ERROR\t{problem}")
        print("FAIL qemu-lane-ports: a port of the shell runner cannot be read")
        return 1
    shell_lanes = {lane for owners in shell.values() for lane in owners}
    if len(shell_lanes) < 2:
        print("FAIL qemu-lane-ports: fewer than two lanes were found starting "
              f"{SHELL_RUNNER}; the scan has drifted")
        return 1
    for problem in shell_problems(shell, claimed, makefile) + repeat_base_problems():
        print(f"ERROR\t{problem}")
        failed = True
    if failed:
        print(
            "FAIL qemu-lane-ports: two lanes that `make kernelcheck` runs "
            "concurrently claim the same port, or a repeat runner's base is refused"
        )
        return 1
    if not claimed:
        print("FAIL qemu-lane-ports: no lane declared a port")
        return 1
    if not check_block_geometry([port for _proto, port in {*claimed, *shell}]):
        print(
            "FAIL qemu-lane-ports: the lane ports do not fit the per-session "
            "block geometry"
        )
        return 1
    constants = session_port_constants()
    report_pass(
        "qemu-lane-ports",
        f"{lanes} lane instances, {len(claimed)} protocol:port claims, "
        f"{len(shell_lanes)} lanes that can start the shell runner, no "
        f"duplicates, {constants['QEMU_SESSION_PORT_BLOCKS']} session "
        f"blocks fit, {stubs} gdbstubs guarded or private",
        lanes=lanes,
        port_claims=len(claimed),
        shell_lanes=len(shell_lanes),
        gdbstubs=stubs,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
