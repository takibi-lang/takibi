#!/usr/bin/env python3
"""Drive the terminal read-only UART crash console over QEMU's TCP serial."""

import argparse
import socket
import sys
import time

from await_timing import AwaitTiming

# GitHub issue #1337: the exit status of a run that ended with no fail-stop
# record on the UART. Nothing crashed, as far as the kernel said, so there was
# no console to be silent; the lane reports that apart from a console that
# failed to answer.
NO_FAIL_STOP_STATUS = 3


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--timeout", type=float, default=20.0)
    # GitHub issue #1956: a whole boot under host load. With this flag
    # --timeout is a UART inactivity budget that output renews, bounded by
    # a ceiling of three budgets (as run_kernel_ddb_driver.py does): a guest
    # still talking is not failed at a fixed wall-clock mark, and a silent
    # one is failed no later than before.
    parser.add_argument("--renew-on-output", action="store_true")
    parser.add_argument("--await-timing-log",
                        help="JSONL arrival times against the common driver-start timeout")
    # GitHub issue #486: hold the first command until every named line has
    # arrived. The two-core mode's whole claim is that BOTH cores reported,
    # and the console's first prompt belongs to whichever faulted first --
    # asking it for `oops` then would answer about half the machine and pass.
    parser.add_argument("--await-line", action="append", default=[],
                        metavar="TEXT")
    args = parser.parse_args()
    awaited = [text.encode("ascii") for text in args.await_line]

    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    started = time.monotonic()
    deadline = started + args.timeout
    commands = [b"oops\n", b"trace\n", b"ps\n", b"proc 1\n"]
    if args.renew_on_output:
        ceiling = started + 3 * args.timeout
        timing = AwaitTiming(args.await_timing_log, started, 3 * args.timeout, awaited, commands,
                             origin=f"capture ceiling (UART inactivity limit {args.timeout:g}s)")
    else:
        ceiling = deadline
        timing = AwaitTiming(args.await_timing_log, started, args.timeout, awaited, commands)
    try:
        return drive(args, awaited, commands, deadline, timing, ceiling)
    finally:
        timing.finish(time.monotonic())


def drive(args, awaited, commands, deadline, timing, ceiling):
    connection = None
    while time.monotonic() < deadline:
        try:
            connection = socket.create_connection(("127.0.0.1", args.port), 0.5)
            timing.record("UART connection", True, time.monotonic())
            break
        except OSError:
            time.sleep(0.05)
    if connection is None:
        raise SystemExit("crash-console UART did not accept a connection")

    received = bytearray()
    prompts = 0
    # GitHub issue #1956: when the guest last spoke. A lane that ends with
    # no fail-stop must say whether the guest was still talking at the
    # deadline (slow under host load) or had been silent for most of it
    # (stopped): the UART text alone cannot tell the two apart.
    last_output = None
    with connection, open(args.log, "wb") as log:
        connection.settimeout(0.25)
        while time.monotonic() < deadline:
            try:
                chunk = connection.recv(4096)
            except socket.timeout:
                continue
            if not chunk:
                break
            arrived_at = time.monotonic()
            last_output = arrived_at
            deadline = max(deadline, min(arrived_at + args.timeout, ceiling))
            log.write(chunk)
            log.flush()
            received.extend(chunk)
            # The console owner writes its prompt while another core is
            # still rendering, so an awaited line can arrive with `ddb> `
            # inside a word of it. Remove the prompt before asking, exactly
            # as the lane's own assertions do.
            plain = bytes(received).replace(b"ddb> ", b"")
            for i, text in enumerate(awaited):
                if text in plain:
                    timing.record(f"await-line {i + 1}", True, arrived_at)
            found = received.count(b"ddb> ")
            for name in timing.prompt_names[:found]:
                timing.record(name, True, arrived_at)
            if awaited and any(text not in plain for text in awaited):
                continue
            while prompts < found:
                if prompts < len(commands):
                    connection.sendall(commands[prompts])
                prompts += 1
            if prompts >= len(commands) + 1:
                return 0
    plain = bytes(received).replace(b"ddb> ", b"")
    missing = [text.decode("ascii") for text in awaited if text not in plain]
    if missing:
        diagnosis = ("crash-console UART never saw "
                     + ", ".join(repr(m) for m in missing)
                     + "; the console was never asked anything, so nothing "
                       "here says whether it works")
    else:
        diagnosis = "crash-console UART did not complete all commands"
    diagnosis += silence_note(last_output, timing.started, time.monotonic())
    if b"oops: fail-stop " not in plain:
        print(diagnosis, file=sys.stderr)
        raise SystemExit(NO_FAIL_STOP_STATUS)
    raise SystemExit(diagnosis)


def silence_note(last_output, started, ended):
    if last_output is None:
        return "; the guest wrote nothing on the UART"
    return (f"; last UART output at {last_output - started:.1f}s, "
            f"then silent for {ended - last_output:.1f}s to the end at "
            f"{ended - started:.1f}s")


if __name__ == "__main__":
    raise SystemExit(main())
