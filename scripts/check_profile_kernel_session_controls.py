#!/usr/bin/env python3
"""Controls for the kernel profile folder (GitHub issue #497).

The capture needs a booted kernel; what can be controlled offline is how a
dump becomes folded stacks: samples are parsed and ordered by time, a dump
whose declared count disagrees or whose end line is missing is refused, a
late (masked) sample weighs 1 + skid // period, return addresses are
symbolized at address - 4 and the stack is root-first, EL0 samples are kept
apart from EL1, and the summary's masked weight is what the skids say. The Speedscope export
(#502) keeps one profile per CPU, roots each stack at its level and pid,
names a stopped chain's reason, and marks EL0 samples leaf-only.
"""

import sys
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass

sys.path.insert(0, str(Path(__file__).resolve().parent))
import profile_kernel_session as tool  # noqa: E402

CASES = CaseCount()


def expect(label, ok):
    CASES.note()
    if not ok:
        print(f"FAIL profile-session controls: {label}")
    return ok


class FakeSymbols:
    def __init__(self):
        self.starts = [0x1000, 0x2000, 0x3000]
        self.names = ["leaf_fn", "middle_fn", "root_fn"]

    def name(self, address):
        return tool.Symbols.name(self, address)


DUMP = """noise
profile-session: begin period=1000 depth=16 mode=2 started=1 stopped=2 cntfrq=54000000
profile-session: sample cpu=1 t=20 pid=7 el=1 skid=2500 stop=0 pcs=1010,2008,3004
profile-session: sample cpu=0 t=10 pid=7 el=1 skid=10 stop=0 pcs=1010,2008,3004
profile-session: sample cpu=0 t=30 pid=9 el=0 skid=0 stop=3 pcs=400100
profile-session: core cpu=0 stored=2 lost=0 capacity=24
profile-session: core cpu=1 stored=1 lost=1 capacity=24
profile-session: end samples=3 lost=1
"""


def refused(text):
    try:
        tool.parse_console(text)
    except ValueError:
        return True
    return False


def check_writer_timeout():
    class FakeSession:
        def __init__(self, replies):
            self.transcript = bytearray(b"\n__PROFILE_DONE__\nddb> ")
            self.replies = iter(replies)
            self.sent = []
            self.waits = []
            self.now = 0

        def normalized(self):
            return bytes(self.transcript)

        def send(self, data):
            self.sent.append(data)
            if data == b"\x14b" and self.break_unavailable:
                raise OSError("PTY closed")

        def wait_for(self, done, seconds):
            self.waits.append(seconds)
            assert not done(self.normalized()), "matched an old command marker or prompt"
            delay, data = next(self.replies)
            if delay >= seconds:
                self.now += seconds
                return None
            self.now += delay
            self.transcript.extend(data)
            return done(self.normalized()) or None

    full_commands = (b"\x14b", b"intr\n", b"sched\n", b"ps\n", b"wait\n",
                     b"bt cpu 0\n", b"bt cpu 1\n", b"bt cpu 2\n", b"bt cpu 3\n",
                     b"stacks\n")
    earlier_replies = [(120, b""), (1, b"\nddb> ")] + [
        (2, b"earlier reply\nddb> ")] * 8
    cases = (
        ("success", [(1, b"\n__PROFILE_DONE__\n")], (), b""),
        ("no prompt", [(120, b""), (20, b"")], (b"\x14b",), b"no DDB prompt"),
        ("PTY closed", [(120, b"")], (b"\x14b",), b"PTY closed"),
        ("partial walk", [(120, b""), (3, b"\nddb> "),
                          (2, b"intr reply\nddb> "), (20, b"")],
         (b"\x14b", b"intr\n", b"sched\n"), b"intr reply"),
        ("full walk", earlier_replies + [(1, b"stacks reply\nddb> ")],
         full_commands, b"stacks reply"),
        ("stacks budget exhausted", earlier_replies + [(3, b"")],
         full_commands, b"incomplete DDB walk at stacks\n\nddb> earlier reply"),
    )
    passed = True
    saved_clock = tool.time.monotonic
    try:
        for label, replies, commands, evidence in cases:
            with tempfile.TemporaryDirectory() as raw:
                output = Path(raw) / "postmortem.log"
                session = FakeSession(replies)
                session.break_unavailable = label == "PTY closed"
                tool.time.monotonic = lambda: session.now
                failure = ""
                try:
                    tool.shell_command(session, "writers", timeout_postmortem=output)
                except RuntimeError as error:
                    failure = str(error)
                passed &= expect(f"writer postmortem {label}: verdict and commands",
                                 failure == ("shell command did not finish: writers"
                                             if commands else "") and
                                 tuple(session.sent[1:]) == commands)
                passed &= expect(f"writer postmortem {label}: bounded separate evidence",
                                 session.waits[0] == 120 and session.now <= 140
                                 and (evidence in output.read_bytes()
                                      and b"__PROFILE_DONE__" not in output.read_bytes()
                                      if evidence else not output.exists()))
    finally:
        tool.time.monotonic = saved_clock
    return passed


def main():
    ok = True
    period, samples, end = tool.parse_console(DUMP)
    ok &= expect("period and count", period == 1000 and len(samples) == 3)
    ok &= expect("ordered by timestamp", [s["t"] for s in samples] == [0x10, 0x20, 0x30])
    ok &= expect("lost carried", end["lost"] == 1)
    ok &= expect("missing end refused", refused(DUMP.split("profile-session: end")[0]))
    ok &= expect("count mismatch refused",
                 refused(DUMP.replace("end samples=3", "end samples=4")))
    ok &= expect("no begin refused", refused("profile-session: end samples=0 lost=0\n"))
    ok &= expect("late sample weight", tool.weight_of(samples[1], period) == 3)
    stacks, summary = tool.fold(samples, period, FakeSymbols())
    ok &= expect("EL1 stack root first, return address at -4",
                 stacks.get("[el1];root_fn;middle_fn;leaf_fn") == 2)
    ok &= expect("late weight under a [masked] leaf",
                 stacks.get("[el1];root_fn;middle_fn;leaf_fn;[masked]") == 2)
    ok &= expect("EL0 kept apart", stacks.get("[el0 pid=9]") == 1)
    ok &= expect("masked weight", summary["masked_weight"] == 2)
    ok &= expect("weights add up",
                 summary["weight"] == 5 and summary["el1_weight"] == 4 and
                 summary["el0_weight"] == 1)
    ok &= expect("inclusive counts each function once per sample",
                 summary["inclusive"]["middle_fn"] == 4)
    doc = tool.speedscope(samples, period, FakeSymbols())
    names = [f["name"] for f in doc["shared"]["frames"]]
    by_cpu = {p["name"]: p for p in doc["profiles"]}
    ok &= expect("speedscope: one sampled profile per cpu",
                 sorted(by_cpu) == ["cpu0", "cpu1"] and
                 all(p["type"] == "sampled" for p in doc["profiles"]))
    cpu0 = by_cpu["cpu0"]
    first = [names[i] for i in cpu0["samples"][0]]
    ok &= expect("speedscope: root is level and pid, then the chain root first",
                 first == ["[el1 pid=7]", "root_fn", "middle_fn", "leaf_fn"])
    el0 = [names[i] for i in cpu0["samples"][-1]]
    ok &= expect("speedscope: EL0 says leaf only",
                 el0[0] == "[el0 pid=9]" and tool.EL0_LEAF_ONLY in el0[1] and len(el0) == 2)
    cpu1 = by_cpu["cpu1"]
    ok &= expect("speedscope: masked weight under [masked], weights add up",
                 [names[i] for i in cpu1["samples"][1]][-1] == "[masked]" and
                 cpu1["weights"] == [1, 2] and cpu1["endValue"] == 3 and
                 sum(cpu0["weights"]) == cpu0["endValue"] == 2)
    stopped = [dict(samples[0], stop=1)]
    sdoc = tool.speedscope(stopped, period, FakeSymbols())
    snames = [f["name"] for f in sdoc["shared"]["frames"]]
    ok &= expect("speedscope: a stopped chain names its stop below the root",
                 [snames[i] for i in sdoc["profiles"][0]["samples"][0]][:2] ==
                 ["[el1 pid=7]", "[stack stopped: depth]"])
    bulk = tool.bulk_report(summary, [{"bytes": 100, "seconds": 0.5},
                                      {"bytes": 50, "seconds": 0.25}], "qemu")
    ok &= expect("bulk report: shares from the fold weights",
                 bulk["el1_share"] == 0.8 and bulk["el0_share"] == 0.2 and
                 bulk["masked_share"] == 0.4 and bulk["bytes"] == 150)
    ok &= expect("bulk report: QEMU timing is marked not evidence",
                 bulk["timing_is_evidence"] is False and "virtual time" in bulk["note"])
    ok &= expect("bulk report: RPi5 timing carries no such note",
                 tool.bulk_report(summary, [], "rpi5")["timing_is_evidence"] is True and
                 "note" not in tool.bulk_report(summary, [], "rpi5"))
    proc = ("cpu0 stored 2 lost 0 irqsoff_ticks 0 from 0x0 0x0 0x0 to 0x0 0x0 0x0\n"
            "cpu1 stored 1 lost 1 irqsoff_ticks 77 from 0x2008 0x3004 0x0 "
            "to 0x1010 0x0 0x0\n")
    irqsoff = tool.irqsoff_records(DUMP + proc)
    # GitHub issue #2212: the verdict on the period limits.
    limits = "".join(f"period-limit {number} {answer}\n" for number, answer in (
        (tool.PERIOD_MIN - 1, "refused"), (tool.PERIOD_MAX + 1, "refused"),
        (1000, "refused"), (tool.PERIOD_MAX, "accepted"), (tool.PERIOD_MIN, "accepted")))
    finished = f"{limits}{tool.PERIOD_BUSY}\n{tool.PERIOD_STOPPED}\n"
    ok &= expect("period limits: the right answers pass",
                 not tool.period_limit_problems(finished))
    ok &= expect("period limits: a short period accepted is refused",
                 bool(tool.period_limit_problems(
                     finished.replace("1000 refused", "1000 accepted"))))
    ok &= expect("period limits: a session that never ends is refused",
                 bool(tool.period_limit_problems(limits)))
    ok &= expect("period limits: the typed command is not an answer",
                 bool(tool.period_limit_problems(tool.period_limit_command())))
    ok &= expect("irqsoff fields parsed per cpu",
                 irqsoff[1]["ticks"] == 77 and irqsoff[0]["ticks"] == 0 and
                 irqsoff[1]["from"] == [0x2008, 0x3004, 0])
    ok &= expect("irqsoff sites at -4, stopping at the first 0",
                 tool.irqsoff_sites(irqsoff[1]["from"], FakeSymbols()) ==
                 ["middle_fn", "root_fn"])
    ok &= expect("irqsoff check passes a symbolized span",
                 not any("irqsoff" in problem for problem in tool.check_console(
                     DUMP + proc, [], "", FakeSymbols(), True)))
    ok &= expect("irqsoff check refuses no measured span",
                 any("irqsoff" in problem for problem in tool.check_console(
                     DUMP + proc.replace("ticks 77", "ticks 0"), [], "",
                     FakeSymbols(), True)))
    ok &= expect("irqsoff check refuses an unsymbolized site",
                 any("symbolize" in problem for problem in tool.check_console(
                     DUMP + proc.replace("to 0x1010", "to 0x0"), [], "",
                     FakeSymbols(), True)))
    # GitHub issue #1320: the verdict on two writers racing for a start.
    def answers(*lines):
        return "".join(f"two-writer round=1 {line}\n" for line in lines)
    won = answers("cpu=1 started", "cpu=2 refused mode=starting")
    ok &= expect("two-writer: one winner passes",
                 not tool.two_writer_problems(won, 1))
    ok &= expect("two-writer: a refusal inside the build is counted",
                 tool.two_writer_overlaps(won) == 1)
    ok &= expect("two-writer: a refusal after the build is not",
                 tool.two_writer_overlaps(answers(
                     "cpu=1 started", "cpu=2 refused mode=sampling")) == 0)
    ok &= expect("two-writer: two winners refused",
                 bool(tool.two_writer_problems(answers(
                     "cpu=1 started", "cpu=2 started"), 1)))
    ok &= expect("two-writer: no winner refused",
                 bool(tool.two_writer_problems(answers(
                     "cpu=1 refused mode=idle", "cpu=2 refused mode=idle"), 1)))
    ok &= expect("two-writer: a missing writer refused",
                 bool(tool.two_writer_problems(answers("cpu=1 started"), 1)))
    ok &= expect("two-writer: a missing round refused",
                 bool(tool.two_writer_problems(won, 2)))
    ok &= expect("two-writer: the typed command is not an answer",
                 not tool.TWO_WRITER_RE.search(tool.two_writer_command(2)))
    # GitHub issue #1339: two writers racing for a stop, and the verdict on the
    # non-atomic control kernel.
    def stops(*lines):
        return "".join(f"two-stopper round=1 {line}\n" for line in lines)
    one_stop = stops("cpu=1 stopped", "cpu=2 refused")
    two_stops = stops("cpu=1 stopped", "cpu=2 stopped")
    two_starts = answers("cpu=1 started", "cpu=2 started")
    ok &= expect("two-stopper: one winner passes",
                 not tool.two_stopper_problems(one_stop, 1))
    ok &= expect("two-stopper: two winners refused",
                 bool(tool.two_stopper_problems(two_stops, 1)))
    ok &= expect("two-stopper: no winner refused",
                 bool(tool.two_stopper_problems(
                     stops("cpu=1 refused", "cpu=2 refused"), 1)))
    ok &= expect("two-stopper: a missing writer refused",
                 bool(tool.two_stopper_problems(stops("cpu=1 stopped"), 1)))
    ok &= expect("two-stopper: the typed command is not an answer",
                 not tool.TWO_STOPPER_RE.search(tool.two_stopper_command(2)))
    ok &= expect("control: two winners of each pass",
                 not tool.double_winner_problems(two_stops + two_starts))
    ok &= expect("control: one winner of a stop refused",
                 bool(tool.double_winner_problems(one_stop + two_starts)))
    ok &= expect("control: one winner of a start refused",
                 bool(tool.double_winner_problems(two_stops + won)))
    ok &= expect("control: an empty console refused",
                 bool(tool.double_winner_problems("")))
    ok &= check_writer_timeout()
    if not ok:
        return 1
    report_pass(
        "profile-session controls",
        "a dump parses in time order, a truncated or miscounted dump is "
        "refused, a late sample weighs 1 + skid // period with the excess "
        "under a [masked] leaf, EL1 stacks fold "
        "root-first with return addresses at -4, EL0 stays apart, and the "
        "masked weight is what the skids say; irqsoff lines parse per cpu, "
        "symbolize at -4 up to the first 0, and a check refuses a missing "
        "span or an unsymbolized site; two writers racing for a start or a stop "
        "must leave exactly one winner per round, and the non-atomic control "
        "must show two of each; a writer timeout keeps its verdict after "
        "one bounded DDB capture, and a completed command requests no BREAK",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
