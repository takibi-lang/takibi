#!/usr/bin/env python3
"""Validate raw dmesg records and optionally enforce the boot performance bound."""

import argparse
import re
from pathlib import Path


LINE = re.compile(rb"^\[(\d{6})\.(\d{6})\] (.*)$")
# The console's own account of what it spent waiting on the wire, emitted once
# at the end of the boot suite (GitHub issue #454).
CONSOLE_SPIN = re.compile(
    rb"console: tx spin ticks=(\d+) bytes=(\d+) spun=(\d+) tickfreq=(\d+)")


def fail(message: str) -> None:
    raise SystemExit(f"FAIL kernel/dmesg: {message}")


CPU_PREFIX = re.compile(rb"^cpu([0-9]) ")
# GitHub issue #1298: how close the snapshot came to evicting the first marker.
# The ring's size comes from the kernel, so the figure cannot outlive it. The
# margin is an upper bound: records are counted from the replay, and a slot a
# writer gave up is not in it.
LOG_SOURCE = Path(__file__).resolve().parent.parent / "kernel/printk/log.tkb"
SLOT_COUNT = re.compile(r"const KERNEL_LOG_SLOT_COUNT: usize = (\d+);")
SLOT_BYTES = re.compile(r"const KERNEL_LOG_SLOT_BYTES: usize = (\d+);")
OVERWRITTEN = re.compile(rb"kernel log: overwritten records=(\d+)")


def ring_geometry() -> tuple[int, int]:
    source = LOG_SOURCE.read_text(encoding="utf-8")
    count = SLOT_COUNT.search(source)
    size = SLOT_BYTES.search(source)
    if not count or not size:
        fail(f"cannot read the log ring's geometry from {LOG_SOURCE}")
    return int(count.group(1)), int(size.group(1))


def ring_slots_used(records: list[tuple[int, bytes]], slot_bytes: int) -> int:
    used = 0
    for _, text in records:
        stored = CPU_PREFIX.sub(b"", text)
        # The kernel stores the newline too, so a text of slot_bytes
        # characters takes two slots.
        used += (len(stored) + 1 + slot_bytes - 1) // slot_bytes
    return used


# GitHub issues #281/#208: the block layer's boot total. Held here for the
# same reason the console spin figure is -- it is a per-boot number, so no
# view can compare it, and a counter with no reader is the shape issue #410
# was filed about.
# GitHub issue #208: reads= counts what reached a device, and cache_hits= is
# what the block cache answered instead. Both are required, for the same
# reason the total is: a field this is the only reader of, dropped from the
# kernel's line, would retire the measurement with every lane green.
VIRTIO_WAIT = re.compile(
    rb"virtio-blk wait: completions=(\d+) total_ticks=(\d+) max_ticks=(\d+) "
    rb"timeouts=(\d+)")
# GitHub issue #1440: the USB mass-storage and network transmit request paths
# print their requests and timeouts like virtio-blk (#1435), so a timeout is
# named instead of showing up as a later symptom.
USB_MSC_WAIT = re.compile(rb"usb-msc wait: commands=(\d+) timeouts=(\d+)")
NET_TX_WAIT = re.compile(rb"net tx wait: submissions=(\d+) timeouts=(\d+)")
BLOCK_IO = re.compile(
    rb"block io: reads=(\d+) writes=(\d+) block_bytes=(\d+) "
    rb"cache_hits=(\d+) runs=(\d+) run_hits=(\d+) single_reads=(\d+)")

# GitHub issue #544: how often a userspace write to the UART waited for room
# in the transmit queue instead of spinning in the kernel, and how many of
# those waits slept. Required on both platforms, and the waits are required
# to be non-zero on the board, whose 115200-baud wire
# is slow enough that the shell's `cat /large.txt` must have waited. QEMU's
# PL011 drains as fast as it is written, so zero is a legitimate answer there.
UART_TX = re.compile(
    rb"uart tx: queue=(\d+) low_water=(\d+) writers_waited=(\d+) "
    rb"writers_slept=(\d+)")

# GitHub issue #541: the interactive ash session, on the host's clock. The
# UART driver writes every line it receives with the seconds since it
# connected, so the session's two edges are there even though the kernel's
# retained ring has overwritten its own record of the first by the time the
# final dmesg replays it, and never held the second (an `echo` in init.sh).
TIMED = re.compile(rb"^\s*(\d+\.\d+)\s(.*)$")
SESSION_START = b"interactive shell: uart blocked"
SESSION_END = b"busybox interactive shell exit: 0"


def ash_session_us(timing_log: Path) -> int:
    start = None
    end = None
    for line in timing_log.read_bytes().replace(b"\r", b"").splitlines():
        match = TIMED.match(line)
        if not match:
            continue
        text = match.group(2).strip()
        while text.startswith(b"/ # "):
            text = text[4:]
        seconds = float(match.group(1))
        if start is None and text == SESSION_START:
            start = seconds
        elif start is not None and end is None and text == SESSION_END:
            end = seconds
    if start is None or end is None or end < start:
        fail("the interactive ash session's edges -- `interactive shell: "
             "uart blocked` and then `busybox interactive shell exit: 0` -- "
             "were not both found in the host timing log, so the boot "
             "figure cannot be separated from the ash script's length. "
             "Refused rather than left unsubtracted: the bound below was "
             "calibrated on the separated figure")
    return round((end - start) * 1_000_000)


def largest_gaps(timing_log: Path, count: int = 5) -> str:
    """The longest silences in the host timing log, for a bound failure.

    GitHub issue #545's first USB boot failed the bound, and the question
    after INVESTIGATE was where the time went. That answer was a script typed
    by hand over this same log: nearly every exec took about 3 s. Printing it
    with the failure makes that question free.
    """
    rows = []
    for line in timing_log.read_bytes().replace(b"\r", b"").splitlines():
        match = TIMED.match(line)
        if match:
            rows.append((float(match.group(1)),
                         match.group(2).strip().decode("ascii", "replace")[:60]))
    gaps = sorted(((later[0] - earlier[0], later[1])
                   for earlier, later in zip(rows, rows[1:])), reverse=True)
    return "; ".join(f"{gap:.1f} s before {text!r}"
                     for gap, text in gaps[:count])


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("uart_log", type=Path)
    parser.add_argument("--platform", choices=("qemu", "rpi5"), default="qemu")
    parser.add_argument("--timing-profile", choices=("local", "hosted"),
                        default="local")
    parser.add_argument("--boot-duration-mode", choices=("report", "enforce"),
                        default="enforce",
                        help="report boot duration or enforce its performance bound")
    # The UART driver's per-line host timestamps. Required rather than
    # optional: without it the ash session would silently count as boot time
    # again, against a bound calibrated without it.
    parser.add_argument("--timing-log", type=Path, required=True)
    args = parser.parse_args()
    if args.platform != "qemu" and args.timing_profile != "local":
        parser.error("the hosted timing profile is only valid for QEMU")
    data = args.uart_log.read_bytes().replace(b"\r", b"")
    records: list[tuple[int, bytes]] = []
    for line in data.splitlines():
        match = LINE.match(line)
        if match:
            timestamp = int(match.group(1)) * 1_000_000 + int(match.group(2))
            records.append((timestamp, match.group(3)))
    if not records:
        fail("BusyBox dmesg emitted no timestamped records")
    # GitHub issue #465: monotonic PER CPU, and the qualifier is the whole
    # ordering rule rather than a relaxation to make a test pass.
    #
    # The ring's order is arrival at core 0, because core 0 is its only
    # writer -- that is what makes a separate sequence number unnecessary. A
    # record's timestamp is when its OWN core emitted the line, which for a
    # peer is before core 0 drained it. So a peer record can and does carry a
    # tick earlier than the record printed before it, and requiring one global
    # ordering would be requiring the peer's timestamp to be a lie.
    #
    # What must still hold is that no core's own records go backwards. A
    # `cpuN ` prefix names the writer; its absence means core 0.
    latest: dict[bytes, int] = {}
    for timestamp, text in records:
        writer = b"0"
        cpu = CPU_PREFIX.match(text)
        if cpu:
            writer = cpu.group(1)
        if timestamp < latest.get(writer, 0):
            fail(f"record timestamps are not monotonic on cpu{writer.decode()}")
        latest[writer] = timestamp

    by_text = {text: timestamp for timestamp, text in records}
    first = b"takibi kernel: EL1"
    # This is the last deterministic service-readiness record before the
    # finite sysinit script takes its dmesg snapshot. The init-managed HTTP
    # service starts only after that script exits and therefore cannot appear
    # in the snapshot whose timestamps this validator reads.
    boot_done = b"linux socket: listener ready port=8080"
    #
    # Performance calibration, outside the interactive ash session:
    # QEMU main/debug measured 15.5/15.0 s on 2026-09-11; the local
    # bound is 22 s. RPi5 measured 18.0 s and retains its 25 s bound.
    # Ordinary QEMU integration reports these measurements but does not
    # enforce the performance bound. The same kernel measured 22.9/22.1 s
    # under aggregate fan-out and 11.0/10.8 s in a two-lane recheck on
    # 2026-09-28. Wall time alone cannot distinguish added kernel work
    # from host scheduling delays. kernelperf-qemu enforces the unchanged
    # bound separately; run it on a quiet host and investigate a failure.
    # A report-only run still requires all markers, valid per-CPU ordering,
    # the ash session's edges, the network interval and resource counters.
    assembled_prefix = b"memory: source=dtb base_bytes="
    # The echo exchange's floor is the peer's: it waits three times 1 s for a
    # silence (scripts/kernel_net_test.py, expect_silence). There were four
    # until a SYN to a port of nobody got its reset (#1957).
    if args.platform == "qemu":
        listener = b"virtio net: link ready mac=02:00:20:00:00:02"
        resumed = b"virtio net: tcp handshake echo close reconnect ok"
        minimum_delay = 2_500_000
        maximum_delay = 4_500_000
        maximum_boot = 22_000_000
        if args.timing_profile == "hosted":
            # CI run 34160800357, same 8924f4a6 kernel as the local 17.5s
            # boot: main 22.621s, debug 25.869s, both completed every network
            # exchange. Link-to-echo was 4.12s in both, versus 4.11s locally;
            # the extra time was outside that protocol wait. The local 22s
            # calibration is not portable to the hosted runner. Keep it for
            # local checks; 35s gives this runner 9.1s over its observed debug
            # boot and still rejects a +10.7s recurrence of issue #411.
            # This is an initial hosted calibration, not a measured tail
            # distribution. Every run reports its profile and duration.
            maximum_boot = 35_000_000
    else:
        listener = b"rp1 gem: link ready mac=02:00:20:00:00:02"
        resumed = b"rp1 gem: tcp handshake echo close reconnect ok"
        minimum_delay = 4_000_000
        maximum_delay = 8_000_000
        # GitHub issue #545: this was 41 s for a day, after the board's root
        # moved to the USB stick (94f1c36) and every exec read BusyBox from
        # it one sector at a time (33.6 s outside a 38.8 s session). The
        # block layer's read-ahead brought the board back to 18.3 s outside
        # a 3.6 s session, the figure the 25 s above was calibrated on.
        maximum_boot = 25_000_000
    slot_count, slot_bytes = ring_geometry()
    ring_margin = slot_count - ring_slots_used(records, slot_bytes)
    if first not in by_text:
        overwritten = OVERWRITTEN.search(data)
        if overwritten:
            fail(f"first kernel marker is absent: the log ring overwrote "
                 f"{int(overwritten.group(1))} records before /bin/dmesg read "
                 f"its {slot_count} slots. The boot log has grown past the "
                 "ring, so look at what kernel/tests/ext2/init.sh logs before "
                 "its snapshot")
        fail("first kernel marker is absent")
    assembled = [item for item in records if item[1].startswith(assembled_prefix)]
    if len(assembled) != 1 or b" detected_mib=" not in assembled[0][1]:
        fail("fragment-assembled memory line is not one complete record")
    if listener not in by_text or resumed not in by_text:
        fail("bounded network retransmission markers are absent")
    if boot_done not in by_text:
        fail("the boot-duration milestone is absent, so this check would "
             "have passed having bounded nothing; the reasoning is in this "
             "file.")
    # GitHub issue #1964: the boot reached its milestone at the record's
    # FIRST occurrence. by_text keeps the last, and a fixture that listens
    # again later (#1953's re-listen) moved the milestone by its own gap.
    boot_us = next(timestamp for timestamp, text in records if text == boot_done)
    session_us = ash_session_us(args.timing_log)
    bounded_us = boot_us - session_us
    if args.boot_duration_mode == "enforce" and bounded_us > maximum_boot:
        fail(
            f"{args.platform} ({args.timing_profile}) reached its last boot milestone in "
            f"{bounded_us / 1_000_000:.1f} s outside the "
            f"{session_us / 1_000_000:.1f} s interactive ash session "
            f"({boot_us / 1_000_000:.1f} s in all), over the "
            f"{maximum_boot / 1_000_000:.0f} s bound. INVESTIGATE, do not "
            "raise the bound: the number this guards against is complexity "
            "added to a path that runs per page or per record, which does "
            "not announce itself any other way. The largest gaps in the host "
            f"timing log: {largest_gaps(args.timing_log)}."
        )
    elapsed = by_text[resumed] - by_text[listener]
    if elapsed < minimum_delay or elapsed > maximum_delay:
        fail(
            f"{args.platform} network interval is {elapsed} us, expected "
            f"{minimum_delay / 1_000_000:.1f}-{maximum_delay / 1_000_000:.1f} s"
        )
    # GitHub issue #454: what the console costs its callers, printed beside
    # the boot duration it is a share of. Reported rather than bounded: this
    # is the number the issue was missing, and a bound on it would be a bound
    # on how much the kernel logs, which is not the thing under control.
    # Printed on every run for the reason the SWD and TCP figures are --
    # growth then shows in a diff between two runs rather than in a memory.
    # Absence is a failure, not "nothing to report". This validator is the
    # ONLY reader of that line: no view compares it, because it carries
    # per-boot numbers. So a kernel that stops printing it, or prints it in a
    # shape this pattern no longer matches, would silently retire issue
    # #454's whole measurement while every lane stayed green -- the defect
    # scripts/check_documented_counts.py exists for, one level up. Every
    # capture that gets this far reached the final resource milestone, and
    # the line is printed before that on both platforms.
    console = CONSOLE_SPIN.search(data)
    if not console:
        fail("the boot reached its last milestone without printing "
             "`console: tx spin ticks=... bytes=... spun=... tickfreq=...`. "
             "That is issue #454's measurement and this is its only reader, "
             "so a missing line means the kernel's shape changed, not that "
             "the console cost nothing")
    spin = ""
    if console:
        ticks, sent, spun, frequency = (
            int(console.group(index)) for index in (1, 2, 3, 4))
        if frequency > 0 and sent > 0:
            seconds = ticks / frequency
            per = f"{seconds / spun * 1e6:.1f} us each" if spun else "none spun"
            spin = (f", console tx spin={seconds * 1000:.0f} ms over {sent} "
                    f"bytes ({spun} spun, {per})")
    block = BLOCK_IO.search(data)
    if not block:
        fail("the boot reached its last milestone without printing "
             "`block io: reads=... writes=... block_bytes=... cache_hits=... "
             "runs=... run_hits=... single_reads=...`. "
             "That is the "
             "measurement issues #281 and #208 are ordered against and this "
             "is its only reader, so a missing line means the kernel's shape "
             "changed rather than that the boot read no blocks")
    reads, writes, block_bytes, hits, runs, run_hits, single_reads = (
        int(block.group(i)) for i in (1, 2, 3, 4, 5, 6, 7))
    if reads == 0 or block_bytes == 0:
        fail(f"the boot reports {reads} block reads of {block_bytes} bytes, "
             "which cannot be right for a boot that mounts a filesystem and "
             "runs BusyBox from it -- the counter is not being reached")
    # 2026-10-04: one virtio request per block. A driver that went back to a
    # request per 512-byte sector doubled the boot's synchronous waits, and a
    # loaded host turned their sum into a minute of UART silence that read as
    # a hang. The equality is exact (each block read or write is one
    # completion), so the reversion shows here, on an idle host, as a factor
    # of two rather than as a stall under load.
    if args.platform == "qemu":
        wait = VIRTIO_WAIT.search(data)
        if not wait:
            fail("the boot reached its last milestone without printing "
                 "`virtio-blk wait: completions=... total_ticks=... "
                 "max_ticks=... timeouts=...`")
        completions = int(wait.group(1))
        timeouts = int(wait.group(4))
        # GitHub issue #1435: a request that timed out was counted as a read
        # or write but not as a completion, so name it rather than report a
        # bare sum mismatch that reads as a counter race.
        if timeouts != 0 and completions + timeouts == reads + writes:
            fail(f"{timeouts} virtio-blk requests timed out "
                 f"(completions={completions} for {reads} block reads and "
                 f"{writes} block writes); the boot's I/O did not all "
                 f"complete, see the ddb virtio-blk timeout snapshot")
        if completions + timeouts != reads + writes:
            fail(f"virtio-blk completed {completions} requests "
                 f"(timeouts={timeouts}) for {reads} block reads and {writes} block writes; one "
                 f"request per block makes them equal, and twice the sum is "
                 f"a request per sector again")
    usb_wait = USB_MSC_WAIT.search(data)
    if not usb_wait:
        fail("the boot reached its last milestone without printing "
             "`usb-msc wait: commands=... timeouts=...`")
    net_wait = NET_TX_WAIT.search(data)
    if not net_wait:
        fail("the boot reached its last milestone without printing "
             "`net tx wait: submissions=... timeouts=...`")
    if args.platform == "rpi5":
        usb_commands, usb_timeouts = int(usb_wait.group(1)), int(usb_wait.group(2))
        if usb_timeouts != 0:
            fail(f"{usb_timeouts} usb-msc commands timed out (of {usb_commands}); "
                 f"each one halted and reset the xHCI controller, so the "
                 f"boot's later disk errors follow from it")
        net_sent, net_timeouts = int(net_wait.group(1)), int(net_wait.group(2))
        if net_timeouts != 0:
            fail(f"{net_timeouts} gem tx requests timed out (of {net_sent}); "
                 f"the first halted GEM and every later frame was dropped")
    uart_tx = UART_TX.search(data)
    if not uart_tx:
        fail("the boot reached its last milestone without printing "
             "`uart tx: queue=... low_water=... writers_waited=... "
             "writers_slept=...`. That is "
             "issue #544's evidence that a UART write sleeps rather than "
             "spins, and this is its only reader")
    tx_queue, tx_low, tx_waited, tx_slept = (
        int(uart_tx.group(i)) for i in (1, 2, 3, 4))
    # The waits, not the sleeps: a waiting writer sleeps only when another
    # process happens to be ready, and the same kernel slept once on one
    # board run and not at all on the next (2026-09-11).
    if args.platform == "rpi5" and tx_waited == 0:
        fail("no userspace write waited for room in the UART transmit queue. "
             "On the board the shell's `cat /large.txt` outruns a 115200-baud "
             "wire, so a zero means writes are spinning in the kernel again, "
             "or the command that exercised it has gone from the ash script")
    block_io = (f", block io={reads} reads/{writes} writes of {block_bytes} B "
                f"({reads * block_bytes // 1024} KiB read, {hits} cache hits, "
                f"{runs} read-ahead runs answering {run_hits}, "
                f"{single_reads} single-block reads)")

    print(
        f"PASS kernel/{args.platform} dmesg: {len(records)} monotonic records, "
        f"log ring margin at most {ring_margin} of {slot_count} slots, "
        f"assembled lines, delay={elapsed} us, boot={boot_us / 1_000_000:.1f} s, "
        f"ash-session={session_us / 1_000_000:.1f} s, "
        f"bounded={bounded_us / 1_000_000:.1f} s"
        f"{spin}{block_io}, uart tx waits={tx_waited} sleeps={tx_slept} "
        f"(queue {tx_queue}, low water {tx_low}), "
        f"timing-profile={args.timing_profile}, "
        f"boot-bound={maximum_boot / 1_000_000:.0f} s, "
        f"boot-duration-mode={args.boot_duration_mode}"
    )


if __name__ == "__main__":
    main()
