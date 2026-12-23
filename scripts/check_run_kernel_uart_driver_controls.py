#!/usr/bin/env python3
"""Regression controls for the UART driver's diagnosis and ash transcript.

A capture that hits its deadline has two very different causes, and until
GitHub issue #509 the driver reported only what a downstream check was still
waiting for. That reads as a protocol fault: three clones running the suite at
once produced "init-managed HTTPd lifecycle stalled", and the truth was that a
starved host had stopped the guest dead. The note these controls cover is what
tells the two apart.
"""

import importlib.util
import pathlib
import sys

from pass_line import CaseCount, report_pass

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DRIVER = REPO_ROOT / "scripts" / "run_kernel_uart_driver.py"

# Two real boot lines, kept as separate literals: scripts/
# check_kernel_log_expectations.py reads a host-side string that looks like a
# kernel line and checks the kernel can emit it, and one literal holding two
# lines is not a line anything emits.
BOOT = (b"takibi kernel: EL1\r\n"
        b"linux socket: listener ready port=8080\r\n")


def load_driver():
    spec = importlib.util.spec_from_file_location("uart_driver", DRIVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# GitHub issue #526: a control asserts the number of scenarios it ran.
CASES = CaseCount()


def main() -> int:
    driver = load_driver()
    failures = []

    def silence_note(*arguments):
        """One scenario: ask the driver to explain one captured silence."""
        CASES.note()
        return driver.silence_note(*arguments)

    stopped = silence_note(67.3, 90.0, BOOT)
    if "stopped rather than ran late" not in stopped:
        failures.append("a guest that went quiet was not reported as stopped")
    if "67.3s" not in stopped:
        failures.append("the silence was not quantified")
    if "listener ready port=8080" not in stopped:
        failures.append("the last line the guest managed was not named")

    slow = silence_note(0.2, 90.0, BOOT)
    if "still sending" not in slow:
        failures.append("a guest still talking was not distinguished from one "
                        "that stopped")
    if "stopped rather than ran late" in slow:
        failures.append("a slow guest was reported as stopped")

    # The boundary is a stated constant, so check it rather than a literal.
    if "still sending" not in silence_note(
            driver.SILENCE_SECONDS - 0.01, 90.0, BOOT):
        failures.append("just under the threshold was treated as stopped")
    if "stopped rather" not in silence_note(
            driver.SILENCE_SECONDS, 90.0, BOOT):
        failures.append("the threshold itself was treated as slow")

    # A guest that never said anything still has to produce a usable line.
    if "(nothing at all)" not in silence_note(90.0, 90.0, b""):
        failures.append("a capture with no output at all named no last line")

    # The main QEMU and RPi5 lanes keep two CPU-bound processes alive after
    # their measurement. Their final profile report can hold the IRQ-masking
    # process lock while emitting much more than the UART RX FIFO can retain.
    # Sending the interactive command before that boundary loses its newline,
    # leaving ash blocked on the remainder forever.
    workload_marker = "workload: busy pair done"
    before_workload = b"persistent shell: uart blocked\n"
    after_workload = (before_workload +
                      b"workload: busy pair done\n")
    if driver.workload_ready(before_workload, workload_marker):
        failures.append("the interactive workload gate opened before its marker")
    if not driver.workload_ready(after_workload, workload_marker):
        failures.append("the interactive workload gate stayed closed after its marker")
    if not driver.workload_ready(before_workload, None):
        failures.append("an ungated lane was made to wait for a workload marker")

    # The last console record is followed by two kernel reports. A capture
    # from a red aggregate had '/' before those reports and 'bin/peer-settings'
    # after them: no byte was lost, but the command was sent before quiet.
    last_record = b"peer user console: record=17/17"
    report = b"workload: peer console accepted all 1071 bytes through the shared queue after ordered writes on both CPUs\n"
    final_report = b"syscall: no unimplemented number reached\n"
    # GitHub issue #900: and init's reap of /bin/core-read, which arrives on
    # its own schedule, whole.
    reaped = b'exit: init child pid=135 image="/bin/core-read" code=0 withheld=0\n'
    for output, expected in ((last_record, False),
                             (last_record + report, False),
                             (last_record + report + final_report[:-1], False),
                             (last_record + report + final_report, False),
                             (reaped + last_record + report + final_report, True),
                             (last_record + report + final_report + reaped, True),
                             (last_record + report + final_report + reaped[:-1], False),
                             (final_report + reaped, False)):
        CASES.note()
        if driver.peer_command_ready(output, last_record.decode()) != expected:
            failures.append("peer command gate ignored a split final report or its stop marker")

    # GitHub issue #665: an unimplemented-syscall report means the gate above
    # never opens; the driver must fail at once, naming the line, not wait
    # for silence. A split line or a lane without peer fixtures must not.
    unimplemented = b"syscall: unimplemented nr=124 first-pid=86\n"
    for output, settings, tty, expected in (
            (last_record + report + unimplemented, True, True, True),
            (last_record + report + unimplemented, False, True, True),
            (last_record + report + unimplemented[:-1], True, True, False),
            (last_record + report + unimplemented, False, False, False),
            (last_record + report + final_report, True, True, False)):
        CASES.note()
        failure = driver.peer_fixture_failure(output, settings, tty)
        if (failure is not None) != expected or (
                failure is not None and "nr=124" not in failure):
            failures.append("an unimplemented-syscall report did not fail the peer gate at once")

    # Interactive capture has three independent gates: host-side HTTP work,
    # the workload marker that starts it, and the caller's final stop marker.
    # The last one used to be ignored in this mode, so a new recurrence view
    # could be truncated even though the runner explicitly named its line.
    # Physical/aggregate capture: the probe's report arrived before ash's
    # new prompt. Sending here interleaved '/bin/peer' with that prompt.
    setup = "PS1='/ # '"
    previous_prompt = b" # \x1b[6n/bin/peer-settings\n"
    completion = (b"workload: settings change woke the blocked peer reader, which read "
                  b"its queued bytes in order\n")
    for suffix, expected in ((b"", False), (b" # ", False),
                             (b" # \x1b[6", False), (b" # \x1b[6n", True),
                             (b"/ # \x1b[6n", True)):
        CASES.note()
        if driver.peer_settings_shell_ready(previous_prompt + completion + suffix, setup) != expected:
            failures.append("settings completion admitted a stale or unfinished shell input boundary")
    CASES.note()
    if driver.peer_settings_shell_ready(previous_prompt + b" # \x1b[6n", setup):
        failures.append("the next peer command skipped the settings verdict")
    CASES.note()
    if driver.peer_settings_shell_ready(previous_prompt + completion[:-1] + b" # \x1b[6n", setup):
        failures.append("the next peer command skipped the settings report newline")

    stop_marker = ("workload: peer exit stack released before init collected "
                   "on core 0")
    before_stop = after_workload + b"httpd-background-ok\n"
    CASES.note()
    if driver.interactive_capture_complete(
            before_stop, True, True, True, stop_marker):
        failures.append("interactive capture ended before its stop marker")
    CASES.note()
    if not driver.interactive_capture_complete(
            before_stop + stop_marker.encode("ascii") + b"\n",
            True, True, True, stop_marker):
        failures.append("interactive capture ignored its completed stop marker")
    CASES.note()
    if driver.interactive_capture_complete(
            before_stop + stop_marker.encode("ascii") + b"\n",
            True, False, True, stop_marker):
        failures.append("interactive capture skipped unfinished host-side work")

    # Terminal wrapping may split an echoed command, but only an exact
    # reconstruction can be removed. Preserve every unmatched byte.
    command = 'long_name=abcdef; echo "$long_name"'
    setup = "PS1='/ # '"
    for output, expected in (
        (b"interactive shell: uart blocked\n", False),
        (b"/ # ", False),
        (b"/ # \x1b[6", False),
        (b"/ # \x1b[6n", True),
        (b"/ # \x1b[6necho first\r\nfirst\r\n/ # ", False),
        (b"/ # \x1b[6necho first\r\nfirst\r\n/ # \x1b[6n", True),
        (b"/ # \x1b[6n" + setup.encode("ascii") + b"\r\n", True),
    ):
        CASES.note()
        if driver.shell_prompt_ready(output, setup) != expected:
            failures.append(f"shell input readiness changed {output!r}")
    cases = (
        (["/ # " + command[:14], command[14:], "abcdef"], ["abcdef"]),
        ([command[:14], "wrong", "abcdef"], [command[:14], "wrong", "abcdef"]),
        ([command[:14]], [command[:14]]),
        (["/ # " + command, "unexpected"], ["unexpected"]),
        (["   18 0         0:00 ps"], ["    <pid> 0         0:00 ps"]),
        (["   13 0         0:00 ps"], ["    <pid> 0         0:00 ps"]),
        (["    0 0         0:00 ps"], ["    0 0         0:00 ps"]),
        (["   18 1         0:00 ps"], ["   18 1         0:00 ps"]),
        (["    1 0         0:00 init"], ["    1 0         0:00 init"]),
        (["    8 0         0:01 /bin/sh -i"], ["    8 0         0:00 /bin/sh -i"]),
        (["   18 0         1:23 ps"], ["    <pid> 0         0:00 ps"]),
        (["    8 1         0:01 /bin/sh -i"], ["    8 1         0:01 /bin/sh -i"]),
        (["clock 0         0:01 x"], ["clock 0         0:01 x"]),
    )
    for transcript, expected in cases:
        CASES.note()
        if driver.ash_command_results(transcript, [command], setup) != expected:
            failures.append(f"ash normalization changed {transcript!r}")

    CASES.note()
    if driver.ash_command_results(
            ["/ # ls /bin", "ps", "/ # ps", "process rows"],
            ["ls /bin", "ps"], setup) != ["ps", "process rows"]:
        failures.append("a listed filename that equals a later command was removed")

    # GitHub issue #2322: the fan's own report may come between any two lines,
    # also inside a wrapped echo. Text that only resembles it is a result.
    for line, kept in (
            ("fan: automatic, off at 49600 millidegrees, change 2", False),
            ("fan: automatic, on at 60050 millidegrees, change 1", False),
            ("fan: automatic, off at -500 millidegrees, change 4", False),
            ("fan: automatic, no temperature reading, so the fan is on", False),
            ("fan: automatic, off at", True),
            ("fan: automatic, off at 49600 millidegrees, change 2 x", True),
            ("fan: broken", True)):
        CASES.note()
        rest = [line] if kept else []
        if driver.ash_command_results(
                ["one-ok", line, "/ # echo wrap", *([] if kept else [line]),
                 "ped", "two-ok"], ["echo wrapped"], setup) != [
                     "one-ok", *rest, "two-ok"]:
            failures.append(f"the fan report rule misjudged {line!r}")

    # A requested command may never have reached its send prerequisites.
    # Keep that failure separate from corruption of a command actually sent.
    for typed in (b"/bin/peer-settings", b"/bin/peer-tty"):
        line = typed.decode("ascii")
        for sent, text, expected in (
            (False, "", "was not sent"),
            (False, "/ # " + line, "was not sent"),
            (True, line, None),
            (True, "/ # " + line, None),
            (True, " # " + line, None),
            (True, "", "issue #657"),
            (True, line[:-1], "issue #657"),
            (True, line[:5] + "\nforeign output\n" + line[5:], "issue #657"),
        ):
            CASES.note()
            try:
                driver.validate_peer_command_echo(
                    text, typed, sent, "send prerequisites: listener missing", "")
            except RuntimeError as error:
                message = str(error)
                if expected is None or expected not in message:
                    failures.append(f"{line}: unexpected echo verdict {message}")
                if not sent and "issue #657" in message:
                    failures.append(f"{line}: an unsent command was called corrupted")
            else:
                if expected is not None:
                    failures.append(f"{line}: accepted an incomplete requested phase")

    for failure in failures:
        print(f"ERROR\tuart-driver-silence: {failure}")
    if failures:
        print("FAIL uart-driver-silence: a timed-out capture does not explain "
              "itself")
        return 1
    report_pass(
        "uart-driver-silence",
        "a timed-out capture says whether the guest stopped or merely "
        "ran late and names its last line; an interactive command waits "
        "for its workload, stop and fresh post-settings prompt boundaries; "
        "unsent requested probes fail separately from sent echo corruption; exact wrapped echoes "
        "and dynamic ps PIDs normalize while wrong and incomplete output stays",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
