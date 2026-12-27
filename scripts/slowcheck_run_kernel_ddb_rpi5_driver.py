#!/usr/bin/env python3
"""Controls for the RPi5 DDB driver, over a pty standing in for the board.

The driver's job after `ddb: continuing` is to get one command into a shell
that has just been resumed and see its echo come back. That command used to be
written once, with no recovery if it was dropped, and the give-up said
`RPi5 workload did not resume` either way (GitHub issue #515).

The retry that replaced it can only be exercised by SILENCE, which is the one
thing a passing hardware run never produces -- ten consecutive lane runs on
2026-09-05 all answered the first command, so the board cannot tell anyone
whether the retry works. Worse, the retry is easy to disable by accident: the
first draft of it sat below an `if not chunk: continue` in the read loop, so
it could only fire while the shell was already talking, which is exactly when
it is not needed.

So the board is replaced by a pty and the shell is scripted. One case answers
the first command, one ignores the first and answers the second, and one never
answers at all and is required to fail with the attempt count in the message.

The peer-console fixture also deliberately holds CPU 1 output until DDB
continue. A shell on that CPU cannot acknowledge the wake byte over UART
before BREAK. The quiet control retains the input event and succeeds only
through BREAK, inspection, release and resume. Missing, wrong-byte
and out-of-order wake records must still fail; since #830 a wake on
another core's ring is accepted.
"""

import os
import json
import pty
import re
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
DRIVER = ROOT / "scripts" / "run_kernel_ddb_rpi5_driver.py"

PROMPT = b"ddb> "
BANNER_HEAD = b"\nddb: interrupt-safe UART debugger\n"
BANNER_TAIL = (b"ddb: world-stop complete mask=0x000000000000000e\n"
               b"ddb: break seq=1 cpu=0 elr=0x00000000400103a0 "
               b"sp_el0=0x000000007ffffdf0\n")
# Synthetic witness for the physical held-console BREAK and its release.
PEER_PENDING = b"ddb: console lock probe phase=2 release=2 entry-held=no\n"
WAKE_EVENT = b"id=0x0000000000000201"
PEER_EMPTY = b"ddb: console lock probe phase=0 release=0 entry-held=no\n"
PEER_RECORD = b""
HOLD_MARKER = b"console lock probe: held for UART BREAK\n"

# The exact lines the driver asserts on, taken from a real capture so a
# change to either side shows up here rather than only on the board.
REPLIES = {
    b"xkfault": (b"\nddb: xk address=0x0000000800000000 count=1\n"
                 b"ddb: xk fault address=0x0000000800000000\n"),
    b"events": (b"\nddb: events cpu=0 count=2 damaged=0 overwritten=0\n"
                b"ddb: event seq=1 cpu=0 id=0x0000000000000201 "
                b"a=0x000000000000000a b=0x0000000000000025 "
                b"c=0x0000000000000023 d=0x0000000000000004\n"
                b"ddb: event seq=2 cpu=0 id=0x0000000000000101 "
                b"a=0x0000000000000500 b=0x0000000000000000 "
                b"c=0x0000000000000000 d=0x0000000000000000\n"),
    b"bt": (b"\nddb: bt source=cpu cpu=0 pid=37 "
            b"stack=0x00000000005bc000..0x00000000005c0000\n"
            b"ddb: bt frame=0 pc=0x00000000400103a0 boundary=user\n"
            b"ddb: bt stop=user-boundary fp=0x000000007ffffa40\n"),
    # GitHub issue #529. A board mid-boot has nothing waiting on anything,
    # which is the answer the driver has to accept as well as a stall: it
    # asserts the header and the summary, not that an edge was found.
    # GitHub issue #505: what a stopped peer's root renders as.
    b"bt cpu 1": (b"\nddb: bt source=stopped cpu=1 pid=37 "
                  b"stack=0x00000000005bc000..0x00000000005c0000\n"
                  b"ddb: bt complete frames=2\n"),
    # GitHub issue #830: the core that entered (here 0) answers from itself.
    b"bt cpu 0": (b"\nddb: bt source=cpu cpu=0 pid=37 "
                  b"stack=0x00000000005bc000..0x00000000005c0000\n"
                  b"ddb: bt complete frames=2\n"),
    b"wait": (b"\nddb: wait current=37 state=running reason=none awaited=0\n"
              b"ddb: wait pid=1 state=blocked waits-for event=signal\n"
              b"ddb: wait edges=1 blocked=1 unknown=0 truncated=0\n"),
}
# Quiet entries preserve the read-only postmortem before the fault exercise.
# These extra commands are observed operations, not additional verdicts.
for command in (b"oops", b"intr", b"sched", b"current", b"ps", b"stacks"):
    REPLIES[command] = b"\ncontrol reply " + command + b"\n"


# What the board actually produces: the command's output on its own line,
# then the next prompt. The `ddb: continuing` line supplies the newline in
# front of it.
RESUME_ECHO = b"ddb-resume-ok\r\n/ # "


def retry_seconds() -> float:
    """Read the driver's own retry interval, so this does not go stale."""
    text = DRIVER.read_text(encoding="ascii")
    match = re.search(r"^RESUME_RETRY_SECONDS = ([0-9.]+)$", text, re.M)
    if match is None:
        raise SystemExit("the driver no longer declares RESUME_RETRY_SECONDS")
    return float(match.group(1))


def scripted_board(master: int, proc, answer_on_attempt: int, budget: float,
                   answer_wake: bool = True, restore_console: bool = True,
                   hold_peer: bool = True, deliver_peer: bool = True,
                   answer_break: bool = True):
    """Play the kernel side; return how many resume commands were seen.

    The opening newline produces the retained input event. With
    `answer_wake=False`, its response is held until DDB continue. The banner
    still appears when BREAK is sent unless `answer_break=False` represents
    a board that cannot enter the debugger at all.

    `restore_console=False` plays the kernel this driver's newest assertion
    exists for (GitHub issue #531): one that continues normally and leaves the
    console spinning. Everything else about that boot is correct, which is why
    it needs a control -- a lane that cannot fail on it is a lane that could
    not have seen the defect.

    `hold_peer=False` omits the console hold observation, and
    `deliver_peer=False` one that held it but lost it across `continue`
    (GitHub issue #534).

    The BREAK itself is not observable from the master end of a pty, so the
    debugger banner follows the acknowledgement by a short delay instead --
    the same ordering a real board produces.
    """
    banner = (BANNER_HEAD + (PEER_PENDING if hold_peer and deliver_peer else PEER_EMPTY) +
              BANNER_TAIL)
    pending = b""
    resume_seen = 0
    continued = False
    acked = False
    announce_at = None
    announced = False
    deadline = time.monotonic() + budget
    # fixed-deadline: fake board peer in a host control, no guest (#1966)
    while proc.poll() is None and time.monotonic() < deadline:
        readable, _, _ = select.select([master], [], [], 0.05)
        if announce_at is not None and not announced \
                and time.monotonic() >= announce_at:
            os.write(master, HOLD_MARKER + (banner + PROMPT if answer_break else b""))
            announced = True
        if not readable:
            continue
        try:
            pending += os.read(master, 4096)
        except OSError:
            break
        if not acked:
            acked = True
            if not answer_wake:
                text = DRIVER.read_text(encoding="ascii")
                wait = re.search(r"^WAKE_RESPONSE_SECONDS = ([0-9.]+)$", text, re.M)
                if wait is None:
                    raise RuntimeError("missing wake response bound")
                announce_at = time.monotonic() + float(wait[1]) + 0.2
                pending = b""
                continue
            # What a shell answers an empty command line with.
            os.write(master, b"\r\n")
            announce_at = time.monotonic() + 0.2
            pending = b""
            continue
        while b"\n" in pending:
            line, _, pending = pending.partition(b"\n")
            command = line.strip()
            if command in REPLIES:
                os.write(master, REPLIES[command] + PROMPT)
            elif command == b"continue":
                # The real kernel prints the restored console state after the
                # loop it leaves, so it lands after `continuing`.
                resumed_line = (b"ddb: console tx=queued\n"
                                if restore_console else b"")
                if hold_peer and deliver_peer:
                    resumed_line += PEER_RECORD
                os.write(master, b"\nddb: continuing\n" + resumed_line)
                continued = True
            elif command == b"echo ddb-re''sume-ok" and continued:
                resume_seen += 1
                # answer_on_attempt == 0 means never answer.
                if answer_on_attempt and resume_seen >= answer_on_attempt:
                    os.write(master, RESUME_ECHO)
    return resume_seen


# GitHub issue #526: a control asserts the number of scenarios it ran.
CASES = CaseCount()


def run_case(label, answer_on_attempt, timeout, expect_ok, needles,
             answer_wake=True, restore_console=True, hold_peer=True,
             deliver_peer=True, answer_break=True):
    CASES.note()
    master, slave = pty.openpty()
    try:
        port = os.ttyname(slave)
        with tempfile.TemporaryDirectory() as raw:
            log = Path(raw) / "uart.log"
            env = dict(os.environ)
            env.pop("TAKIBI_AWAIT_TIMING_DIR", None)
            proc = subprocess.Popen(
                [sys.executable, str(DRIVER), "--port", port,
                 "--log", str(log), "--timeout", str(timeout)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
            attempts = scripted_board(master, proc, answer_on_attempt,
                                      timeout + 10, answer_wake,
                                      restore_console, hold_peer,
                                      deliver_peer, answer_break)
            stdout, stderr = proc.communicate(timeout=30)
            timing = [json.loads(line) for line in
                      Path(str(log) + ".await-timing.jsonl").read_text().splitlines()]
            assert len(timing) == 4, timing
            assert all(row["timeout_seconds"] == timeout and
                       row["budget_origin"] == "DDB session start" for row in timing)
            if expect_ok:
                echoed = next(row for row in timing
                              if row["await"] == "resume-echoed")
                assert echoed["status"] == "arrived", (
                    f"{label}: exit {proc.returncode}, attempts {attempts}, "
                    f"timing {timing}\n{stdout}{stderr}")
    finally:
        os.close(master)
        os.close(slave)

    output = stdout + stderr
    if (proc.returncode == 0) != expect_ok:
        print(f"FAIL ddb-rpi5-driver control: {label} exited "
              f"{proc.returncode}, expected {'0' if expect_ok else 'nonzero'}"
              f"\n{output}")
        return None
    for needle in needles:
        if needle not in output:
            print(f"FAIL ddb-rpi5-driver control: {label} did not report "
                  f"{needle!r}\n{output}")
            return None
    return attempts


def main() -> int:
    retry = retry_seconds()

    # The board's own shape: the shell answers the first command.
    attempts = run_case(
        "a shell that answers at once", 1, 6.0, True,
        ["PASS kernel/rpi5 ddb:", "resume-attempts=1", "resume-echoed="])
    if attempts is None:
        return 1
    if attempts != 1:
        print(f"FAIL ddb-rpi5-driver control: a prompt answer took "
              f"{attempts} commands")
        return 1

    # The case the board cannot produce: the first command is dropped and
    # nothing else happens on the wire. The retry has to fire during that
    # silence, which is what the read loop must not skip.
    budget = retry * 3 + 6.0
    attempts = run_case(
        "a dropped first command", 2, budget, True,
        ["PASS kernel/rpi5 ddb:", "resume-echoed="])
    if attempts is None:
        return 1
    if attempts < 2:
        print("FAIL ddb-rpi5-driver control: the resume command was not "
              f"retried during silence ({attempts} sent). A retry that only "
              "fires while the shell is talking is not a retry.")
        return 1

    # A workload that really did not resume: the give-up must say how many
    # commands went out, so it is a verdict rather than one word.
    silent_budget = retry * 2 + 3.0
    attempts = run_case(
        "a workload that never answers", 0, silent_budget, False,
        ["resume command(s) went out and no echo came back",
         "resume-echoed=never", "timeline:"])
    if attempts is None:
        return 1
    if attempts < 2:
        print(f"FAIL ddb-rpi5-driver control: only {attempts} resume "
              f"command(s) went out in {silent_budget:.1f}s")
        return 1

    # A working shell whose output is held until continue: the old driver
    # failed this case before inspecting the event that proves input arrived.
    if run_case("a wake response held until DDB continue", 1, 12.0, True,
                ["PASS kernel/rpi5 ddb:", "wake-acked=never",
                 "resume-echoed="], answer_wake=False) is None:
        return 1

    if run_case("a board that never answers BREAK", 1, 6.0, False,
                ["did not answer the UART BREAK", "wake-acked=never"],
                answer_wake=False, answer_break=False) is None:
        return 1

    # A quiet board is acceptable only with the actual newline event before
    # BREAK in CPU 0's ring. UART output or a generic event-ID hit is not proof.
    intact_events = REPLIES[b"events"]
    corruptions = (
        ("missing wake event", intact_events.replace(WAKE_EVENT,
                                                    b"id=0x0000000000000202")),
        ("wrong wake byte", intact_events.replace(b"a=0x000000000000000a",
                                                  b"a=0x000000000000000b")),
        ("wake after BREAK", intact_events.replace(b"seq=1 cpu=0",
                                                   b"seq=3 cpu=0")),
        # A wake retained on another CPU's ring is accepted since #830 (the
        # UART interrupt goes to every online core; rings do not order each
        # other), so it is no longer a corruption here.
    )
    for label, events in corruptions:
        REPLIES[b"events"] = events
        outcome = run_case(label, 1, 12.0, False,
                           ["did not retain a newline UART-wake event before BREAK"],
                           answer_wake=False)
        REPLIES[b"events"] = intact_events
        if outcome is None:
            return 1

    # A kernel that resumes correctly in every other respect and leaves the
    # console spinning (GitHub issue #531). This is the whole reason that
    # assertion exists: the loss is invisible on this lane, which ends at the
    # shell rather than at the boot's own `console: tx spin` measurement, so
    # without a failure here the fix would be as unobservable as the defect.
    if run_case("a resume that leaves the console spinning", 1, 6.0, False,
                ["did not restore the console transmit queue"],
                restore_console=False) is None:
        return 1

    if run_case("a break with no held console guard", 1, 6.0, False,
                ["BREAK was not observed during a held console guard"],
                hold_peer=False) is None:
        return 1
    if run_case("a console guard not released", 1, 6.0, False,
                ["BREAK was not observed during a held console guard"],
                deliver_peer=False) is None:
        return 1

    # A board that answers `wait` with something the derivation could not have
    # produced (GitHub issue #529). The driver asserts the shape of the header
    # and of the summary, so a rendering that stops naming its states, or
    # stops summarising at all, has to fail here -- otherwise it would pass
    # quietly on a lane whose real snapshot happens to have nothing waiting.
    intact_wait = REPLIES[b"wait"]
    summary = b"ddb: wait edges=0 blocked=0 unknown=0 truncated=0\n"
    REPLIES[b"wait"] = b"\nddb: wait current=37\n" + summary
    outcome = run_case("a wait header the derivation could not produce", 1,
                       6.0, False, ["did not render the wait header"])
    if outcome is not None:
        REPLIES[b"wait"] = (b"\nddb: wait current=37 state=running "
                            b"reason=none awaited=0\n")
        outcome = run_case("a wait listing with no summary", 1, 6.0, False,
                           ["did not render the wait summary"])
    if outcome is not None:
        # GitHub issue #881: init still in its post-reap sleep at the BREAK.
        REPLIES[b"wait"] = intact_wait.replace(b"event=signal",
                                               b"event=deadline")
        outcome = run_case("PID 1 held in its post-reap sleep", 1, 6.0,
                           False, ["PID 1 outside its signal wait"])
    REPLIES[b"wait"] = intact_wait
    if outcome is None:
        return 1

    # Termios makes ash's prompt selectable and echoes the input command.
    # Only its output, with either prompt, proves execution after continue.
    global RESUME_ECHO
    original_resume = RESUME_ECHO
    RESUME_ECHO = b" # ddb-resume-ok\r\n # "
    outcome = run_case("termios fancy prompt after resume", 1, 6.0, True,
                       ["PASS kernel/rpi5 ddb:", "resume-echoed="])
    RESUME_ECHO = original_resume
    if outcome is None:
        return 1

    report_pass(
        "ddb-rpi5-driver controls",
        "a wake response held until continue passes only with a newline "
        "event before BREAK (in order within one ring); missing, wrong-byte and "
        "late wake events and an unanswered BREAK fail; an immediate resume takes one "
        "command, a dropped first command is retried during silence, a "
        "workload that never answers fails with the attempt count, a "
        "resume that leaves the console spinning fails, a break with no "
        "held console guard or one without its release witness fails, and "
        "a wait view missing its header or its summary, or with PID 1 "
        "outside its signal wait, fails",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
