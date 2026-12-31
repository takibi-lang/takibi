#!/usr/bin/env python3
"""Build real-GEM ownership and IRQ regression source overlays."""

import argparse
import os
from pathlib import Path
import shutil

from layout_text import AnchorCountError, layout_replace_once


def replace_once(path, before, after):
    text = path.read_text(encoding="ascii")
    try:
        edited = layout_replace_once(text, before, after)
    except AnchorCountError:
        raise ValueError(f"GEM fixture anchor must occur once in {path}: {before!r}") from None
    path.write_text(edited, encoding="ascii")


# The window-closed mode's additions to the fixture. The runner, not this code,
# judges the printed values (scripts/run_kernel_gem_tx_rpi5.py).
#
# GitHub issue #1254: moving the window off the arena stops GEM at its descriptor
# read, which proves the read direction again. The write that protects kernel
# memory needs a descriptor GEM can read and a buffer outside the window, so the
# RX control leaves the window on the arena and only points the descriptor away.
# Both stages run the same code on real frames from the runner's peer; the first
# shows that this path does write when the buffer is inside the window.
WINDOW_CLOSED_FIXTURE = """
fn gem_fixture_close_window() {
    gem_fixture_print_inbound_bars();
    let moved: u32 = (rp1_dma_arena_start as u32) + 0x40000;
    pcie2.ubus_bar2_remap_lo = 0;
    pcie2.rc_bar2_lo = moved | RP1_DMA_ARENA_SIZE_ENCODING;
    pcie2.ubus_bar2_remap_lo = moved | 1;
    let settled: u32 = pcie2.ubus_bar2_remap_lo;
    kernel_boot_log(bs"gem-tx fixture: window moved to ");
    uart_put_udec(settled as usize);
    kernel_boot_log(bs"\\n");
}

fn gem_fixture_print_bar(bar: usize, lo: u32, remap: u32) {
    kernel_boot_log(bs"gem-tx fixture: inbound bar ");
    uart_put_udec(bar);
    kernel_boot_log(bs" lo=");
    uart_put_udec(lo as usize);
    kernel_boot_log(bs" remap=");
    uart_put_udec(remap as usize);
    kernel_boot_log(bs"\\n");
}

// Slots 1..3 sit in the first register bank, 4..10 in the second, each slot
// one LO/HI pair. Only LO holds the size and only REMAP_LO the enable.
fn gem_fixture_print_inbound_bars() {
    gem_fixture_print_bar(1, pcie2.rc_bar1_lo, pcie2.ubus_bar1_remap_lo);
    gem_fixture_print_bar(2, pcie2.rc_bar2_lo, pcie2.ubus_bar2_remap_lo);
    gem_fixture_print_bar(3, pcie2.rc_bar3_lo, pcie2.ubus_bar3_remap_lo);
    for slot: usize in 0..<7 {
        let word: usize = slot * 2;
        if (word < 14) {
            gem_fixture_print_bar(slot + 4, pcie2.rc_bar4_to_10[word], pcie2.ubus_bar4_to_10[word]);
        }
    }
}

"""

# The driver is a raw mint file, so the raw half of the control is appended there.
WINDOW_CLOSED_DRIVER = """
fn gem_fixture_store(address: usize, value: usize) {
    unsafe { atomic_store_release(address, value); }
}
fn gem_fixture_load(address: usize) -> usize {
    return unsafe { atomic_load_acquire(address) };
}

let mut gem_fixture_rx_outside: [AtomicWord; 256] align(64);

// GitHub issue #1268: xHCI's stages need the raw half too, and this is the
// mint file the overlay has.
fn gem_fixture_sentinel_arm(buffer: usize) {
    for offset: usize in 0..<64 {
        gem_fixture_store(buffer + offset * 8, 0xA5A5A5A5A5A5A5A5);
    }
    unsafe { dma_prepare_tx(buffer as *u8, 512); }
    unsafe { dma_finish_rx(buffer as *align(64) u8, 512); }
}

fn gem_fixture_sentinel_changed(buffer: usize) -> usize {
    unsafe { dma_finish_rx(buffer as *align(64) u8, 512); }
    let mut changed: usize = 0;
    for offset: usize in 0..<64 {
        if (gem_fixture_load(buffer + offset * 8) != 0xA5A5A5A5A5A5A5A5) {
            changed = changed + 1;
        }
    }
    return changed;
}

// One receive with RX re-enabled by hand: the MAC is halted and this control
// is the last thing the image does, so no driver owner is live on the path.
fn gem_fixture_rx_stage(name: []const u8, desc: usize, buffer: usize) {
    gem.ncr = 1 << 4;
    for offset: usize in 0..<256 {
        gem_fixture_store(buffer + offset * 8, 0xA5A5A5A5A5A5A5A5);
    }
    unsafe { dma_prepare_tx(buffer as *u8, 2048); }
    unsafe { dma_finish_rx(buffer as *align(64) u8, 2048); }
    let bus: usize = buffer + boot_once_get(&rp1_dma_pci_offset);
    gem_fixture_store(desc, (bus & 0xFFFFFFFC) | 2);
    gem_fixture_store(desc + 8, bus >> 32);
    unsafe { dma_prepare_tx(desc as *u8, 16); }
    let mut desc_bus: Rp1DmaAddress = gem_fixture_bus_address(desc);
    gem.rbqp = rp1_dma_low(desc_bus);
    gem.rbqph = rp1_dma_high(desc_bus);
    gem.rsr = 0x0F;
    let cleared: u32 = gem.frames_rx;
    gem.ncr = (1 << 4) | (1 << 2);
    let start: u64 = counter_read();
    let deadline: u64 = counter_frequency() / 2;
    #[expect(wall_clock_hold, reason = "lets the halted receiver settle for half a second of wall time")]
    while (counter_read() - start < deadline) {
    }
    gem.ncr = 1 << 4;
    let frames: u32 = gem.frames_rx;
    let rsr: u32 = gem.rsr;
    let isr: u32 = gem.isr;
    unsafe { dma_finish_rx(desc as *align(64) u8, 64); }
    unsafe { dma_finish_rx(buffer as *align(64) u8, 2048); }
    let own: usize = gem_fixture_load(desc) & 1;
    let mut changed: usize = 0;
    for offset: usize in 0..<256 {
        if (gem_fixture_load(buffer + offset * 8) != 0xA5A5A5A5A5A5A5A5) {
            changed = changed + 1;
        }
    }
    kernel_boot_log(bs"gem-tx fixture: rx stage ");
    uart_puts(name);
    kernel_boot_log(bs" frames=");
    uart_put_udec(frames as usize);
    kernel_boot_log(bs" own=");
    uart_put_udec(own);
    kernel_boot_log(bs" rsr=");
    uart_put_udec(rsr as usize);
    kernel_boot_log(bs" isr=");
    uart_put_udec(isr as usize);
    kernel_boot_log(bs" changed=");
    uart_put_udec(changed);
    kernel_boot_log(bs" word1=");
    uart_put_udec(gem_fixture_load(buffer + 8));
    kernel_boot_log(bs"\\n");
}

fn gem_fixture_rx_control() {
    pcie2_dma_inbound_setup();
    let desc: usize = set_once_get(&gem_rx_ring_cpu_address);
    unsafe { dma_finish_rx(desc as *align(64) u8, 64); }
    let inside_bus: usize = (gem_fixture_load(desc) & 0xFFFFFFFC) |
                            (gem_fixture_load(desc + 8) << 32);
    let inside: usize = inside_bus - boot_once_get(&rp1_dma_pci_offset);
    let outside: usize = (&gem_fixture_rx_outside[0]) as usize;
    let arena: usize = rp1_dma_arena_start as usize;
    gem_fixture_require(inside >= arena && inside + 2048 <= arena + 0x40000,
                        bs"RX buffer inside the arena");
    gem_fixture_require(outside + 2048 <= arena || outside >= arena + 0x40000,
                        bs"sentinel outside the arena");
    gem_fixture_rx_stage(bs"inside", desc, inside);
    gem_fixture_rx_stage(bs"outside", desc, outside);
}
"""


# GitHub issue #1268: the same window, with the other device behind it. xHCI
# shares the arena and reaches it through its own DMA engine, so GEM's result
# does not speak for it. Reads a sector off the medium; nothing writes to it.
# Raw transfers on one path, so each stage differs only in the address or the
# window: READ(10) into a buffer inside the arena must change it, into a
# sentinel outside must not, and with the window moved even the command block
# must not complete. This is the last thing the image does with the controller,
# so no owner needs to survive it.
# The arena's addresses come through the owners; the compiler refuses the names.
WINDOW_CLOSED_XHCI_DMA = """
fn gem_fixture_xhci_cbw_bus() -> Rp1DmaAddress {
    match msc_cbw_take() {
        MscCbwTransmitAuthority::Cpu(cpu) => {
            let device = dma_begin_tx(cpu, MscCbwTransmit);
            let mut span = dma_device_span(device, MscCbwTransmit, 0, 31);
            let mut bus: Rp1DmaAddress = rp1_span_bus_address(span);
            let restored = dma_finish_owned_tx(device, MscCbwTransmit);
            msc_cbw_put(MscCbwTransmitAuthority::Cpu(restored));
            return bus;
        }
        MscCbwTransmitAuthority::Device(stale) => {
            msc_cbw_fail_device(stale);
            return rp1_dma_none();
        }
    }
}
fn gem_fixture_xhci_csw_bus() -> Rp1DmaAddress {
    match msc_csw_take() {
        MscCswReceiveAuthority::Cpu(cpu) => {
            let device = dma_begin_rx(cpu, MscCswReceive);
            let mut span = dma_device_span(device, MscCswReceive, 0, 13);
            let mut bus: Rp1DmaAddress = rp1_span_bus_address(span);
            let restored = dma_finish_owned_rx(device, MscCswReceive);
            msc_csw_put(MscCswReceiveAuthority::Cpu(restored));
            return bus;
        }
        MscCswReceiveAuthority::Device(stale) => {
            msc_csw_fail_device(stale);
            return rp1_dma_none();
        }
    }
}
fn gem_fixture_xhci_data_bus() -> Rp1DmaAddress {
    match msc_data_take() {
        MscDataReceiveAuthority::Cpu(cpu) => {
            let device = dma_begin_rx(cpu, MscDataReceive);
            let mut span = dma_device_span(device, MscDataReceive, 0, 512);
            let mut bus: Rp1DmaAddress = rp1_span_bus_address(span);
            let restored = dma_finish_owned_rx(device, MscDataReceive);
            msc_data_put(MscDataReceiveAuthority::Cpu(restored));
            return bus;
        }
        MscDataReceiveAuthority::Device(stale) => {
            msc_data_fail_device(stale);
            return rp1_dma_none();
        }
    }
}
"""

# Appended to the fixture's copy of rp1_dma_address.tkb: the kernel makes a bus
# address only from a device span (GitHub issue #2550).
WINDOW_CLOSED_ADDRESS = """
fn gem_fixture_bus_address(address: usize) -> Rp1DmaAddress {
    let mut made: Rp1DmaAddress = { address + boot_once_get(&rp1_dma_pci_offset) };
    return made;
}
"""

WINDOW_CLOSED_XHCI = """
let mut gem_fixture_xhci_outside: [AtomicWord; 64] align(64);

fn gem_fixture_xhci_bus(address: usize) -> Rp1DmaAddress {
    return gem_fixture_bus_address(address);
}

// The fixture sends the CBW by hand instead of through msc_run_command, so
// it gives the header's MscCbw back itself (GitHub issue #752).
// usb_bulk_xfer returns the event's whole status word, with the bytes that
// were left; the completion code, 1 for success, is its top byte.
fn gem_fixture_xhci_cbw_sent(cbw: sink MscCbw[0]) {}

fn gem_fixture_xhci_cbw_out(guard: borrow BlockDeviceGuard[&block_device_lock]) -> u32 {
    let cbw: MscCbw[0] = msc_cbw_header(guard, 512, true, 10);
    msc_scsi_lba_cdb(cbw, 0x28, 0, 1);
    let mut bus: Rp1DmaAddress = gem_fixture_xhci_cbw_bus();
    let sent: u32 = usb_bulk_xfer(guard, false, bus, 31) >> 24;
    gem_fixture_xhci_cbw_sent(cbw);
    return sent;
}

fn gem_fixture_xhci_stage(guard: borrow BlockDeviceGuard[&block_device_lock], name: []const u8, buffer: usize) {
    gem_fixture_sentinel_arm(buffer);
    let cbw: u32 = gem_fixture_xhci_cbw_out(guard);
    let data: u32 = usb_bulk_xfer(guard, true, gem_fixture_xhci_bus(buffer), 512) >> 24;
    let csw: u32 = usb_bulk_xfer(guard, true, gem_fixture_xhci_csw_bus(), 13) >> 24;
    let changed: usize = gem_fixture_sentinel_changed(buffer);
    kernel_boot_log(bs"gem-tx fixture: xhci stage ");
    uart_puts(name);
    kernel_boot_log(bs" cbw=");
    uart_put_udec(cbw as usize);
    kernel_boot_log(bs" data=");
    uart_put_udec(data as usize);
    kernel_boot_log(bs" csw=");
    uart_put_udec(csw as usize);
    kernel_boot_log(bs" changed=");
    uart_put_udec(changed);
    kernel_boot_log(bs"\\n");
}

fn gem_fixture_xhci_control() {
    let slot: BlockSlot[0] = block_slot_acquire();
    let guard = block_device_take(slot);
    gem_fixture_xhci_control_locked(guard);
    block_device_give(guard);
    block_slot_release(slot);
}

fn gem_fixture_xhci_control_locked(guard: borrow BlockDeviceGuard[&block_device_lock]) {
    match disk_initialize(guard) {
        DiskIoResult::Err(error) => {
            gem_fixture_require(false, bs"xHCI initialization");
            return;
        }
        DiskIoResult::Ok => { }
    }
    let inside: usize = rp1_dma_number(gem_fixture_xhci_data_bus()) -
                        boot_once_get(&rp1_dma_pci_offset);
    let outside: usize = (&gem_fixture_xhci_outside[0]) as usize;
    let arena: usize = rp1_dma_arena_start as usize;
    gem_fixture_require(inside >= arena && inside + 512 <= arena + 0x40000,
                        bs"xHCI buffer inside the arena");
    gem_fixture_require(outside + 512 <= arena || outside >= arena + 0x40000,
                        bs"xHCI sentinel outside the arena");
    gem_fixture_xhci_stage(guard, bs"inside", inside);
    gem_fixture_xhci_stage(guard, bs"outside", outside);
    gem_fixture_close_window();
    let cbw: u32 = gem_fixture_xhci_cbw_out(guard);
    kernel_boot_log(bs"gem-tx fixture: xhci stage moved cbw=");
    uart_put_udec(cbw as usize);
    kernel_boot_log(bs"\\n");
}
"""


# Idle cores run tcp_pump, which holds the network capability for one bounded
# pass at a time (kernel/net/tcp_pump.tkb), so one take can find the store empty.
def take_capability(refusal, run):
    return """fn kernel_test_platform_network(phase: borrow TestDriverPhase[driver]) {
    let mut taken: bool = false;
    let start: u64 = counter_read();
    #[expect(wall_clock_hold, reason = "the idle cores' TCP pump returns the capability after each pass")]
    while (taken == false && counter_read() - start < counter_frequency() * 10) {
        match network_capability_take() {
            NetworkCapabilityTakeResult::Empty => { }
            NetworkCapabilityTakeResult::Ready(ready) => {
                taken = true;
RUN            }
        }
    }
    if (taken == false) { REFUSAL }
    while (true) { workload_profile_interrupt_wait(); }
}
""".replace("REFUSAL", refusal).replace("RUN", run)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("overlay", type=Path)
    parser.add_argument("mode", choices=("confirmed-ready", "confirmed-reply",
                                        "unconfirmed-ready", "unconfirmed-reply",
                                        "irq-primary", "irq-wrong-enable",
                                        "window-closed"))
    parser.add_argument("--control", choices=("device-access", "queue-bank", "raw-irq"))
    args = parser.parse_args()
    root, overlay = args.root.resolve(), args.overlay.resolve()
    if not (overlay.is_relative_to(root / ".git") or
            overlay.is_relative_to(root / "_build")):
        raise ValueError("overlay must be an isolated .git/_build directory")
    kernel = overlay / "kernel"
    if kernel.exists():
        shutil.rmtree(kernel)
    changed = {"platform/rpi5/init.tkb", "drivers/net/rp1_gem.tkb"}
    if args.control or args.mode == "window-closed":
        changed.add("tests/rpi5/gem_tx/fixture.tkb")
    if args.mode == "window-closed":
        changed.update(("platform/rpi5/pcie.tkb", "platform/rpi5/usb_xhci.tkb",
                        "platform/rpi5/usb_xhci_dma.tkb", "drivers/rp1_dma_address.tkb"))
    for current, directories, files in os.walk(root / "kernel"):
        directories[:] = [name for name in directories if name != "build"]
        relative = Path(current).relative_to(root / "kernel")
        target = kernel / relative
        target.mkdir(parents=True, exist_ok=True)
        for name in files:
            source = Path(current) / name
            if (relative / name).as_posix() in changed:
                shutil.copyfile(source, target / name)
            else:
                (target / name).symlink_to(source)
    # Embedded production images remain inputs, not overlay output paths.
    (kernel / "build").symlink_to(root / "kernel/build", target_is_directory=True)

    if args.mode.startswith("irq-"):
        init = kernel / "platform/rpi5/init.tkb"
        text = init.read_text(encoding="ascii")
        start = text.index("fn kernel_test_platform_network(phase: borrow TestDriverPhase[driver]) {")
        end = text.index("\n}\n", start) + 3
        body = take_capability(
            'kernel_boot_log(bs"FAIL gem-probe: init\\n");',
            """                kernel_boot_log(bs"gem-probe: mode MODE\\n");
                gem_probe_run(ready, phase);
""").replace("MODE", args.mode)
        init.write_text('use "kernel/tests/rpi5/gem_tx/irq_fixture.tkb";\n' +
                        text[:start] + body + text[end:], encoding="ascii")
        driver = kernel / "drivers/net/rp1_gem.tkb"
        replace_once(driver, "    workload_profile_note_network_tx(safe_len as usize);",
                     "    gem_probe_note_submit();\n    workload_profile_note_network_tx(safe_len as usize);")
        replace_once(driver, "    let isr: u32 = gem.isr;",
                     "    let isr: u32 = gem.isr;\n    gem_probe_note_irq(isr);")
        wait = kernel / "drivers/net/gem_tx_wait.tkb"
        wait.unlink()
        shutil.copyfile(root / "kernel/drivers/net/gem_tx_wait.tkb", wait)
        replace_once(wait, "if (gem_tx_slot_done(slot)) { return true; }",
                     "if (gem_tx_slot_done(slot)) { gem_probe_note_done(); return true; }")
        replace_once(wait, "        workload_profile_interrupt_wait();",
                     "        workload_profile_interrupt_wait();\n        gem_probe_note_wake();")
        if args.mode == "irq-wrong-enable":
            # Keep the primary bank masked, but enable the wrong additional
            # queue as the old driver did. Primary ISR/IDR remain correct to
            # avoid a warm-reload unacknowledged level interrupt storm.
            import re
            text = driver.read_text(encoding="ascii")
            start = text.index("io struct Rp1GemRegs {")
            end = text.index("\n}", start)
            fields = re.findall(r"(\w+):\s*(\w+)\s+at\s+(0x[0-9A-F]+);", text[start:end])
            if not fields:
                raise ValueError("GEM fixture: no register fields in Rp1GemRegs")
            fields = [(name, kind, 0x600 if name == "ier" else int(offset, 16))
                      for name, kind, offset in fields]
            block = "io struct Rp1GemRegs {\n" + "\n".join(
                f"    {name}: {kind} at 0x{offset:02X};"
                for name, kind, offset in sorted(fields, key=lambda field: field[2]))
            driver.write_text(text[:start] + block + text[end:], encoding="ascii")
        return

    init = kernel / "platform/rpi5/init.tkb"
    text = init.read_text(encoding="ascii")
    start = text.index("fn kernel_test_platform_network(phase: borrow TestDriverPhase[driver]) {")
    end = text.index("\n}\n", start) + 3
    unconfirmed = str(int(args.mode.startswith("unconfirmed")))
    reply = str(int(args.mode.endswith("reply")))
    body = take_capability(
        'gem_fixture_require(false, bs"physical GEM initialization");',
        """                kernel_boot_log(bs"gem-tx fixture: mode MODE\\n");
                atomic_word_store(&gem_fixture_hide_halt, UNCONFIRMED);
                atomic_word_store(&gem_fixture_reply_path, REPLY);
                gem_fixture_run(ready, phase);
""").replace("UNCONFIRMED", unconfirmed).replace("REPLY", reply).replace("MODE", args.mode)
    init.write_text('use "kernel/tests/rpi5/gem_tx/fixture.tkb";\n' +
                    text[:start] + body + text[end:], encoding="ascii")

    driver = kernel / "drivers/net/rp1_gem.tkb"
    # GitHub issue #1416: the next TX descriptor is the capability's private
    # field; the fixture reads it through this, defined in the driver's copy.
    driver.write_text(driver.read_text(encoding="ascii") +
                      "\nfn gem_fixture_tx_next(r: borrow NetRxCanAcquire[net]) -> u8 {\n"
                      "    return r.tx_next;\n}\n", encoding="ascii")
    replace_once(driver, "    workload_profile_note_network_tx(safe_len as usize);",
                 "    atomic_word_fetch_add(&gem_fixture_submissions, 1);\n"
                 "    workload_profile_note_network_tx(safe_len as usize);")
    # Observe the real USED bit before hiding it from the maintained wait.
    replace_once(driver, "    return gem_tx_ring_poll(slot);",
                 "    let observed: bool = gem_tx_ring_poll(slot);\n"
                 "    if (observed) { atomic_word_store(&gem_fixture_observed_used, 1); }\n"
                 "    return observed && atomic_word_load(&gem_fixture_hide_completion) == 0;")
    replace_once(driver, "        if ((gem.tsr & (1 << 3)) == 0) {",
                 "        let observed: u32 = gem.tsr;\n"
                 "        atomic_word_store(&gem_fixture_last_tsr, observed as usize);\n"
                 "        if ((observed & (1 << 3)) == 0 &&\n"
                 "                atomic_word_load(&gem_fixture_hide_halt) == 0) {")
    if args.mode == "window-closed":
        # GitHub issue #1032 (B'): after six good transfers, slide
        # the inbound window off the arena. The address stays what the driver
        # hands GEM; only the window no longer covers it, so the next TX must
        # not complete and no frame may reach the wire.
        fixture = kernel / "tests/rpi5/gem_tx/fixture.tkb"
        replace_once(fixture, "    atomic_word_store(&gem_fixture_hide_completion, 1);\n",
                     "    gem_fixture_close_window();\n")
        replace_once(fixture, """    gem_fixture_require(atomic_word_load(&gem_fixture_observed_used) != 0,
                        bs"a real USED observation was hidden");
""", """    gem_fixture_require(atomic_word_load(&gem_fixture_observed_used) == 0,
                        bs"TX completed through a closed window");
""")
        # RX cannot deliver through a closed window either.
        replace_once(fixture, "    ready = gem_fixture_reply(ready, true);\n", "")
        # GitHub issue #1254: the window's other half, on registers production
        # never touches. Declared here so they stay out of the kernel image.
        pcie = kernel / "platform/rpi5/pcie.tkb"
        replace_once(pcie, "    rc_bar2_hi: u32 at 0x4038;\n",
                     "    rc_bar2_hi: u32 at 0x4038;\n"
                     "    rc_bar3_lo: u32 at 0x403C;\n")
        replace_once(pcie, "    ubus_bar2_remap_hi: u32 at 0x40B8;\n",
                     "    ubus_bar2_remap_hi: u32 at 0x40B8;\n"
                     "    ubus_bar3_remap_lo: u32 at 0x40BC;\n"
                     "    rc_bar4_to_10: [u32; 14] at 0x40D4;\n"
                     "    ubus_bar4_to_10: [u32; 14] at 0x410C;\n")
        replace_once(driver, "    sa1_top: u32 at 0x8C;\n",
                     "    sa1_top: u32 at 0x8C;\n"
                     "    frames_rx: u32 at 0x158;\n")
        driver.write_text(driver.read_text(encoding="ascii") + WINDOW_CLOSED_DRIVER,
                          encoding="ascii")
        replace_once(fixture, "    net_shutdown(ready);\n",
                     "    gem_fixture_rx_control();\n    net_shutdown(ready);\n"
                     "    gem_fixture_xhci_control();\n")
        for name, addition in (("platform/rpi5/usb_xhci.tkb", WINDOW_CLOSED_XHCI),
                               ("platform/rpi5/usb_xhci_dma.tkb", WINDOW_CLOSED_XHCI_DMA),
                               ("drivers/rp1_dma_address.tkb", WINDOW_CLOSED_ADDRESS)):
            path = kernel / name
            path.write_text(path.read_text(encoding="ascii") + addition, encoding="ascii")
        fixture.write_text(fixture.read_text(encoding="ascii") + WINDOW_CLOSED_FIXTURE,
                           encoding="ascii")
    if args.control == "device-access":
        fixture = kernel / "tests/rpi5/gem_tx/fixture.tkb"
        fixture.write_text(fixture.read_text(encoding="ascii") + """
// The real GEM packet owner must reject a write while GEM reads it.
fn gem_fixture_invalid_access(posted: borrow GemPkt_TxPosted[b, o, 1, r]) {
    let bytes = GemPkt_TxPosted_bytes(posted, 0);
    bytes[0] = 1;
}
""", encoding="ascii")
    if args.control in ("queue-bank", "raw-irq"):
        fixture = kernel / "tests/rpi5/gem_tx/fixture.tkb"
        access = "gem.queue1_isr" if args.control == "queue-bank" else "gem_read(0x400)"
        fixture.write_text(fixture.read_text(encoding="ascii") +
                           "\n// The real GEM API must exclude the additional queue bank.\n" +
                           "fn gem_fixture_invalid_irq_bank() -> u32 { return " +
                           access + "; }\n", encoding="ascii")


if __name__ == "__main__":
    main()
