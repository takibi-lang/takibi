"""Force real EL0 exec argv exhaustion and retry on both QEMU CPUs.

Run by the maintained affinity GDB runner in exec-enomem mode. Select the
caller by its register-only marker and exception-frame address, then refuse
only its ExecArgs allocation using compiler-owned variant return metadata.
Also refuse sparse L3 metadata admission after a real Held slot. Compare the
stopped VM's metadata and physical reservation before and after the refusal.
No kernel injection switch, allocator write or MMIO read is needed.
"""

import json
import os
from pathlib import Path
import re
import socket
import sys
import threading
import time

import gdb

sys.path.insert(0, str(Path(__file__).resolve().parent))
from await_timing import AwaitTiming  # noqa: E402
from gdb_progress import (DONE, QUIET, all_threads,  # noqa: E402
                          continue_by_ticks)
from progress_timeout import ProgressTimeout  # noqa: E402
from typed_marker import typed_marker  # noqa: E402

LABEL = "kernel/qemu exec-enomem"
UART_LOG = Path(os.environ["AFFINITY_GDB_UART_LOG"])
VERDICT = Path(os.environ["AFFINITY_GDB_VERDICT"])
BOOT_TIMEOUT = float(os.environ.get("AFFINITY_GDB_BOOT_TIMEOUT", "120"))
DEADLINE = time.monotonic() + float(os.environ.get("GDB_BATCH_TIMEOUT", "600")) - 10
SCRIPT_DIR = Path(__file__).resolve().parent
METADATA = SCRIPT_DIR.parent / "_build/kernel-debug-metadata.json"
ENOMEM = 0xFFFFFFFFFFFFFFF4
# GitHub issue #867: each step is reached within the ticks every vCPU takes
# (scripts/gdb_progress.py), about a minute of guest time at 64 Hz, the
# guest-time equivalent of the former 60 s; the batch ceiling caps host time.
STEP_TICKS = 64 * 60
output = bytearray()
output_lock = threading.Lock()


def reader(serial):
    serial.settimeout(0.2)
    with UART_LOG.open("wb") as log:
        while True:
            try:
                chunk = serial.recv(4096)
            except socket.timeout:
                continue
            except OSError:
                return
            if not chunk:
                return
            log.write(chunk)
            log.flush()
            with output_lock:
                output.extend(chunk.replace(b"\r", b""))
                text = bytes(output)
            for variable, marker in (
                ("AFFINITY_GDB_INIT_LISTENER", b"linux socket: listener ready port=8080\n"),
                ("AFFINITY_GDB_NETWORK_READY", b"virtio net: link ready "),
            ):
                if marker in text:
                    Path(os.environ[variable]).touch()


def text():
    with output_lock:
        return bytes(output)


def await_uart(predicate, phase):
    started = time.monotonic()
    ceiling = max(0, DEADLINE - started)
    timer = ProgressTimeout(BOOT_TIMEOUT, ceiling, started)
    timing = AwaitTiming(str(UART_LOG) + f".await-{phase}.jsonl", started,
                         ceiling, (), (), label=LABEL,
                         origin=f"remaining GDB batch ceiling (UART inactivity {BOOT_TIMEOUT:g}s)",
                         milestones=(phase,))
    previous_size = 0
    try:
        while not timer.expired(time.monotonic()):
            data = text()
            if len(data) > previous_size:
                timer.observe(time.monotonic())
                previous_size = len(data)
            if b"oops: " in data or b"exec-enomem: FAIL" in data:
                raise RuntimeError(f"{phase}: guest failure; UART tail {data[-300:]!r}")
            if predicate(data):
                timing.record(phase, True, time.monotonic())
                return
            time.sleep(0.05)
        raise RuntimeError(f"{phase}: no required UART evidence; tail {text()[-300:]!r}")
    finally:
        timing.finish(time.monotonic())


def register(name):
    return int(gdb.parse_and_eval("$" + name)) & 0xFFFFFFFFFFFFFFFF


def reach(breakpoint, phase, hits=1):
    budget = max(0, DEADLINE - time.monotonic())
    if budget <= 0:
        raise RuntimeError(f"{phase}: GDB batch ceiling reached")
    threads = all_threads()
    # gdb-stage-span: after the shell prompt and a host-sent /bin/exenom command; one exec step each (#1858)
    outcome, ticks = continue_by_ticks(lambda: breakpoint.hit_count >= hits,
                                       threads, STEP_TICKS,
                                       cap_seconds=budget)
    if outcome == DONE:
        return
    if outcome == QUIET:
        raise RuntimeError(f"{phase}: breakpoint was not reached within {ticks} "
                           f"ticks on every vCPU, pc={register('pc'):#x}")
    raise RuntimeError(f"{phase}: inconclusive, the guest stalled (a slice in "
                       "which some vCPU took no scheduler tick, or the host-time "
                       f"cap) before the breakpoint, pc={register('pc'):#x}")


def run():
    port = int(os.environ["AFFINITY_GDB_SERIAL_PORT"])
    serial = None
    until = min(DEADLINE, time.monotonic() + 30)
    while time.monotonic() < until:
        try:
            serial = socket.create_connection(("127.0.0.1", port), 1)
            break
        except OSError:
            time.sleep(0.05)
    if serial is None:
        raise RuntimeError("UART connection was not available")
    threading.Thread(target=reader, args=(serial,), daemon=True).start()
    await_uart(lambda data: b"interactive shell: uart blocked\n" in data, "first-shell")
    metadata = json.loads(METADATA.read_text())
    owner = next(item for item in metadata["enums"] if item["name"] == "PageOwnerTag")
    owner_tag = next(case["value"] for case in owner["cases"] if case["name"] == "ExecArgs")
    gdb.execute("set pagination off")
    gdb.execute("set confirm off")
    gdb.execute(f"source {SCRIPT_DIR / 'kernel_debug_metadata.gdb'}")
    gdb.execute(f"takibi-debug-metadata {METADATA}")
    for cpu in (0, 1):
        queries = text().count(b"\x1b[6n")
        gdb.execute(f"target remote 127.0.0.1:{os.environ['AFFINITY_GDB_GDB_PORT']}")
        marker = gdb.Breakpoint("*kernel_syscall_dispatch")
        marker.condition = f"$x1 == 172 && $x2 == 0x700 && $x3 == {cpu}"
        # The complete command fits the PL011's 16-byte FIFO while stopped.
        serial.sendall(f"/bin/exenom{cpu}\n".encode("ascii"))
        reach(marker, f"cpu-{cpu}-marker")
        if gdb.selected_thread().global_num != cpu + 1:
            raise RuntimeError(f"cpu {cpu}: marker ran on the wrong vCPU")
        frame = register("x7")
        marker.delete()
        execute = gdb.Breakpoint("*kernel_syscall_dispatch")
        execute.condition = f"$x1 == 221 && $x7 == {frame} && $_thread == {cpu + 1}"
        reach(execute, f"cpu-{cpu}-execve")
        execute.delete()
        allocated = gdb.Breakpoint("page_alloc_contiguous")
        allocated.thread = cpu + 1
        allocated.condition = f"(int)owner == {owner_tag}"
        reach(allocated, f"cpu-{cpu}-argv-allocation")
        allocated.delete()
        gdb.execute("takibi-force-variant-return PageRunAllocResult OutOfMemory")
        returned = gdb.Breakpoint("*kernel_syscall_resume_return")
        returned.condition = f"$x0 == {frame} && $_thread == {cpu + 1}"
        reach(returned, f"cpu-{cpu}-caller-return")
        returned.delete()
        if register("x1") != ENOMEM:
            raise RuntimeError(f"cpu {cpu}: execve did not return ENOMEM, value={register('x1'):#x}")
        print(f"exec-enomem: cpu={cpu} caller-return=ENOMEM", flush=True)
        gdb.execute("detach")
        kept = f"exec-enomem: cpu {cpu} returned ENOMEM and this image kept running\n".encode()
        replaced = f"exec-enomem: cpu {cpu} retry replaced the image\n".encode()
        await_uart(lambda data: kept in data and replaced in data and
                   data.count(b"\x1b[6n") > queries, f"cpu-{cpu}-preserved-and-retried")
    reserve_refused(serial)
    metadata_refused(serial)
    header_unreadable(serial)
    loader_unreadable(serial)
    read_error_after_commit(serial)
    serial.close()


def exec_after_marker(serial, phase):
    """Start /bin/exenom0 on CPU 0 and stop at its execve's dispatch."""
    gdb.execute(f"target remote 127.0.0.1:{os.environ['AFFINITY_GDB_GDB_PORT']}")
    marker = gdb.Breakpoint("*kernel_syscall_dispatch")
    marker.condition = "$x1 == 172 && $x2 == 0x700 && $x3 == 0"
    serial.sendall(b"/bin/exenom0\n")
    reach(marker, f"{phase}-marker")
    if gdb.selected_thread().global_num != 1:
        raise RuntimeError(f"{phase}: marker ran on the wrong vCPU")
    frame = register("x7")
    marker.delete()
    execute = gdb.Breakpoint("*kernel_syscall_dispatch")
    execute.condition = f"$x1 == 221 && $x7 == {frame} && $_thread == 1"
    reach(execute, f"{phase}-execve")
    execute.delete()
    return frame


def reserve_refused(serial):
    """GitHub issue #1079: the new image's page reservation, refused before
    the teardown, is ENOMEM to a caller that keeps running."""
    kept = b"exec-enomem: cpu 0 returned ENOMEM and this image kept running\n"
    replaced = b"exec-enomem: cpu 0 retry replaced the image\n"
    before = (text().count(kept), text().count(replaced))
    exec_after_marker(serial, "reserve")
    reserve = gdb.Breakpoint("page_reserve")
    reserve.thread = 1
    reach(reserve, "reserve-call")
    reserve.delete()
    gdb.execute("takibi-force-variant-return PageReserveResult Refused")
    print("exec-enomem: page reservation refused before the teardown", flush=True)
    gdb.execute("detach")
    await_uart(lambda data: data.count(kept) > before[0] and
               data.count(replaced) > before[1], "reserve-preserved-and-retried")


def l3_pool_snapshot():
    """Read the checked QEMU RAM extent of each stopped, unlocked pool chunk."""
    inferior = gdb.selected_inferior()
    threads = inferior.threads()
    if not threads or any(not thread.is_stopped() for thread in threads):
        raise RuntimeError("metadata: expected all vCPUs stopped")
    pool = gdb.parse_and_eval("address_space_leaf_table_pool")
    if int(pool["lock"]) != 0:
        raise RuntimeError("metadata: L3 pool lock still held")
    stride = gdb.lookup_type("struct AddressSpaceLeafTableRecord").sizeof
    capacity = (4096 - 48) // (stride + 8)
    chunks = set()
    slots = {}
    chunk = int(pool["first"])
    while chunk:
        if (chunk % 4096 or not 0x40000000 <= chunk <= 0x7FFFF000 or
                chunk in chunks or len(chunks) >= 256):
            raise RuntimeError("metadata: invalid QEMU L3 chunk chain")
        chunks.add(chunk)
        header_bytes = 24 + capacity * 8
        # This is one private RAM chunk in the stopped, unlocked L3 pool.
        data = bytes(inferior.read_memory(chunk, header_bytes))  # gdb-memory-read: bounded RAM header
        chunk_next, count, size = (int.from_bytes(data[i:i + 8], "little")
                                   for i in (0, 8, 16))
        if count != capacity or size != 4096:
            raise RuntimeError("metadata: unexpected L3 chunk layout")
        base = (chunk + header_bytes + 15) & ~15
        for i in range(count):
            offset = 24 + i * 8
            slots[base + i * stride] = int.from_bytes(data[offset:offset + 8], "little")
        chunk = chunk_next
    return chunks, slots


def metadata_credits():
    pool = gdb.parse_and_eval("boot_page_pool_cell")["value"]
    return (int(pool["reserved_total"]), int(pool["reserved_by_cpu"][0]),
            bool(pool["reserve_active"][0]))


def metadata_refused(serial):
    kept = b"exec-enomem: cpu 0 returned ENOMEM and this image kept running\n"
    replaced = b"exec-enomem: cpu 0 retry replaced the image\n"
    before = (text().count(kept), text().count(replaced))
    frame = exec_after_marker(serial, "metadata")
    preflight = gdb.Breakpoint("*kernel_process_child_exec_reserved")
    preflight.thread = 1
    reach(preflight, "metadata-preflight")
    preflight.delete()
    baseline = l3_pool_snapshot()
    credits = metadata_credits()
    if credits[1:] != (0, False):
        raise RuntimeError("metadata: CPU 0 already held a reservation")

    # These are calls in the selected syscall, running on its private stack.
    stack = register("sp") & ~0x7FFF
    hold = gdb.Breakpoint("*address_space_leaf_table_exec_hold_slot")
    hold.thread = 1
    slot_type = gdb.lookup_type("struct AddressSpaceLeafTableExecSlots")

    def head():
        address = register("x0")
        if register("sp") & ~0x7FFF != stack or address & ~0x7FFF != stack:
            raise RuntimeError("metadata: reservation left the selected process stack")
        holder = gdb.Value(address).cast(slot_type.pointer()).dereference()
        return address, int(holder["head_address"]), int(holder["head_generation"])

    reach(hold, "metadata-first-hold")
    initial, slot, generation = head()
    if slot != 0 or generation != 0:
        raise RuntimeError("metadata: first hold did not start empty")
    reach(hold, "metadata-second-hold", hits=2)
    address, slot, generation = head()
    hold.delete()
    if address != initial:
        raise RuntimeError("metadata: the hold changed reservation object")
    _, held = l3_pool_snapshot()
    # RegionPool Held uses the reserved low 18 bits and a fresh generation.
    if generation == 0 or held.get(slot) != ((generation << 18) | 0x3FFFE):
        raise RuntimeError("metadata: first slot was not genuinely Held")
    charged = metadata_credits()
    if not charged[2] or charged[1] == 0 or charged[0] - credits[0] != charged[1]:
        raise RuntimeError("metadata: missing physical exec credits")
    print("exec-enomem: first sparse slot Held with physical credits", flush=True)

    gdb.execute("takibi-force-variant-return AddressSpaceLeafTableHoldSlot Refused")
    refused = gdb.Breakpoint("*kernel_syscall_child_exec_refused")
    refused.thread = 1
    reach(refused, "metadata-caller-return")
    refused.delete()
    if register("x0") != frame or register("sp") & ~0x7FFF != stack:
        raise RuntimeError("metadata: refusal did not return to the selected exec frame")
    if l3_pool_snapshot() != baseline or metadata_credits() != credits:
        raise RuntimeError("metadata: Held records, chunks or credits did not return")
    print("exec-enomem: metadata refusal returned the sparse pool and physical credits", flush=True)
    gdb.execute("detach")
    await_uart(lambda data: data.count(kept) > before[0] and
               data.count(replaced) > before[1], "metadata-preserved-and-retried")


def stop_in(symbol, stage):
    """The next call of SYMBOL by the thread that execs."""
    stop = gdb.Breakpoint(symbol)
    stop.thread = gdb.selected_thread().global_num
    reach(stop, stage)
    stop.delete()


def header_unreadable(serial):
    """GitHub issue #2263: execve has read and accepted the header, the prepare
    reads it again, and that read (or the inode's) fails. EIO to a caller that
    keeps running; it used to stop the kernel."""
    kept = b"exec-enomem: returned EIO and this image kept running\n"
    replaced = b"exec-enomem: cpu 0 retry replaced the image\n"
    for case in ("inode", "header"):
        before = (text().count(kept), text().count(replaced))
        exec_after_marker(serial, f"unreadable-{case}")
        stop_in("kernel_exec_resolve_ext2_inode_at", f"{case}-prepare")
        if case == "inode":
            stop_in("ext2_regular_file_length", f"{case}-second-read")
            gdb.execute("takibi-force-variant-return Ext2RegularFileLength Unreadable")
        else:
            stop_in("ext2_read_file_chunk", f"{case}-second-read")
            gdb.execute("takibi-force-variant-return Ext2ReadResult Invalid")
        print(f"exec-enomem: {case} read refused in the prepare", flush=True)
        gdb.execute("detach")
        await_uart(lambda data: data.count(kept) > before[0] and
                   data.count(replaced) > before[1], f"{case}-preserved-and-retried")


def loader_unreadable(serial):
    """The same for the loader of a dynamic program: its name's lookup and its
    header in the prepare, and its inode and header at syscall time (#1837).
    ash reports a failed exec as status 126; the next exec runs."""
    for case in ("prepare-name", "prepare-header", "execve-inode", "execve-header"):
        refused, ran = text().count(b"eio=126\n"), len(re.findall(rb"ran=\d+\n", text()))
        gdb.execute(f"target remote 127.0.0.1:{os.environ['AFFINITY_GDB_GDB_PORT']}")
        prepare = case.startswith("prepare")
        caller = gdb.Breakpoint("kernel_exec_resolve_musl_pair") if prepare \
            else gdb.Breakpoint("syscall_exec_loader_check")
        serial.sendall(b"/bin/httpd -m x\n")
        reach(caller, f"loader-{case}-caller")
        caller.delete()
        if case == "prepare-name":
            stop_in("ext2_lookup_path", f"loader-{case}")
            gdb.execute("takibi-force-variant-return Ext2LookupResult Invalid")
        elif case == "execve-inode":
            stop_in("ext2_regular_file_length", f"loader-{case}")
            gdb.execute("takibi-force-variant-return Ext2RegularFileLength Unreadable")
        else:
            stop_in("ext2_read_file_chunk", f"loader-{case}")
            gdb.execute("takibi-force-variant-return Ext2ReadResult Invalid")
        print(f"exec-enomem: loader {case} refused", flush=True)
        gdb.execute("detach")
        serial.sendall(b"echo " + typed_marker(b"eio=") + b"$?\n")
        await_uart(lambda data: data.count(b"eio=126\n") > refused,
                   f"loader-{case}-refused")
        serial.sendall(b"/bin/httpd -m x\n")
        serial.sendall(b"echo " + typed_marker(b"ran=") + b"$?\n")
        await_uart(lambda data: len(re.findall(rb"ran=\d+\n", data)) > ran,
                   f"loader-{case}-retry")
        if re.findall(rb"ran=(\d+)\n", text())[-1] in (b"126", b"139"):
            raise RuntimeError(f"loader {case}: the exec after the refused one did not run")


def read_error_after_commit(serial):
    """GitHub issue #1079: an image read error after the point of no return
    ends the process by SIGSEGV; the kernel and the shell run on."""
    kept = b"exec-enomem: cpu 0 returned ENOMEM and this image kept running\n"
    before = text().count(kept)
    exec_after_marker(serial, "read-error")
    mapped = gdb.Breakpoint("process_image_map_ext2_in_root")
    mapped.thread = 1
    reach(mapped, "read-error-map")
    mapped.delete()
    read = gdb.Breakpoint("ext2_read_file_chunk")
    read.thread = 1
    reach(read, "read-error-image-read")
    read.delete()
    gdb.execute("takibi-force-variant-return Ext2ReadResult Invalid")
    print("exec-enomem: image read refused after the teardown", flush=True)
    gdb.execute("detach")
    # The terminal holds the line until ash has reaped the child.
    serial.sendall(b"echo " + typed_marker(b"lost=") + b"$?\n")
    await_uart(lambda data: b"lost=139\n" in data, "read-error-sigsegv")
    if text().count(kept) != before:
        raise RuntimeError("read error: the caller ran on after its point of no return")


try:
    run()
    message = ("both CPUs returned ENOMEM, preserved their EL0 image and placement, then completed an unforced exec; "
               "refused page and partial L3 metadata reservations were ENOMEM before the teardown, with sparse records, chunks and credits restored; "
               "a failed second read of the program's inode or header, or a failed read of the loader in execve or its prepare, was EIO and the next exec ran; "
               "an image read error after it ended the caller by SIGSEGV (status 139) and the shell ran on")
    passed = True
except Exception as error:
    message = str(error)
    passed = False
finally:
    for breakpoint in gdb.breakpoints() or ():
        breakpoint.delete()
    try:
        gdb.execute("detach")
    except gdb.error:
        pass
line = f"{'PASS' if passed else 'FAIL'} {LABEL}: {message}"
print(line, flush=True)
VERDICT.write_text(line + "\n", encoding="ascii")
