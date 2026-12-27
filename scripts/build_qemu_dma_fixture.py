#!/usr/bin/env python3
"""Generate a test-only virtio-blk MMIO overlay; never copy ownership logic."""
import os
from pathlib import Path
import shutil
import sys

from layout_text import AnchorCountError, layout_replace_once
from build_virtio_net_native_fixture import SHADOW_READERS, note_avail


def replace_once(path, before, after):
    text = path.read_text(encoding="ascii")
    try:
        edited = layout_replace_once(text, before, after)
    except AnchorCountError:
        raise SystemExit(f"DMA fixture anchor must occur once in {path}: {before!r}") from None
    path.write_text(edited, encoding="ascii")


def main():
    if len(sys.argv) not in (3, 4):
        raise SystemExit("usage: build_qemu_dma_fixture.py ROOT OVERLAY [CONTROL]")
    root, overlay = (Path(arg).resolve() for arg in sys.argv[1:3])
    control = sys.argv[3] if len(sys.argv) == 4 else None
    if control not in (None, "error", "reset", "failed", "disabled", "net-busy-clear"):
        raise SystemExit("unknown DMA control")
    kernel = overlay / "kernel"
    if kernel.exists():
        shutil.rmtree(kernel)
    changed = {"platform/qemu/init.tkb", "drivers/block/virtio_blk.tkb",
               "drivers/block/virtio_blk_dma.tkb", "drivers/net/virtio_net.tkb"}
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
    init = kernel / "platform/qemu/init.tkb"
    replace_once(init, "fn main() !{unsafe} {", "fn production_main() !{unsafe} {")
    init.write_text('use "kernel/tests/qemu/dma/virtio_blk_fixture.tkb";\n' +
                    init.read_text(encoding="ascii") +
                    '\n#[test_only]\nfn main() !{unsafe} { dma_fixture_run(); }\n',
                    encoding="ascii")
    driver = kernel / "drivers/block/virtio_blk.tkb"
    submit = ("    virtio_transport_notify(VirtioDevice::Block, virtio_queue_bell_number(\n"
              "        virtio_queue_submit(guard, virtio_queue_offer(queue, ready.head))));")
    replace_once(driver, submit, submit + "\n"
                 "    dma_fixture_notify();")
    # The mock device never completes in the timeout modes; keep the
    # production dead-device allowance (#1642) out of this fixture's runtime.
    replace_once(driver, "const VIRTIO_BLK_REQUEST_SECONDS: u64 = 20;",
                 "const VIRTIO_BLK_REQUEST_SECONDS: u64 = 1;")
    net = kernel / "drivers/net/virtio_net.tkb"
    net.write_text(note_avail(net.read_text(encoding="ascii")) + SHADOW_READERS,
                   encoding="ascii")
    mint = kernel / "drivers/block/virtio_blk_dma.tkb"
    replace_once(mint, "    virtio_transport_set_status(VirtioDevice::Block, 0);",
                 "    if (atomic_word_load(&dma_fixture_mode) != 2) {\n"
                 "        virtio_transport_set_status(VirtioDevice::Block, 0);\n"
                 "    }")

    # Each control changes an actual maintained branch, independently of the
    # mock device. The unmodified fixture must reject its resulting authority.
    if control == "error":
        replace_once(mint, "    virtio_blk_request_settle();\n"
                     "    virtio_blk_data_settle();\n"
                     "    return VirtioBlkReceiveUsed::Observed(written);",
                     "    virtio_blk_data_settle();\n"
                     "    return VirtioBlkReceiveUsed::Observed(written);")
    elif control == "reset":
        replace_once(mint, "    virtio_blk_request_settle();\n"
                     "    virtio_blk_data_settle();\n    return true;",
                     "    virtio_blk_request_settle();\n    return true;")
    elif control == "failed":
        replace_once(mint, "        virtio_blk_status_store(guard, status);\n        return false;",
                     "        virtio_blk_status_store(guard, status);\n        return true;")
    elif control == "net-busy-clear":
        replace_once(net,
                     "BlockDeviceTry::Busy => { return NetRxAcquire::None(ready); }",
                     "BlockDeviceTry::Busy => { atomic_word_store(&virtio_rx_irq_flag, 0); "
                     "return NetRxAcquire::None(ready); }")
    elif control == "disabled":
        replace_once(driver, "    if (virtio_blk_init(guard) == false) { return false; }",
                     "    if (virtio_blk_init(guard) == false) { return true; }")


if __name__ == "__main__":
    main()
