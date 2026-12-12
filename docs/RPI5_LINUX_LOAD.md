# Cold RPi5 Linux boot for the matched USB load

Linux is delivered into RAM over SWD. Its RAM init contains the fixture's
static BusyBox and recovery shell. The measured programs, root and writable
`/load` are on the same whole-device raw ext2 USB medium that Takibi uses.
Only procfs, sysfs and devtmpfs are mounted separately for the Linux run.

## Prepare on the host

Both environments are reproducible from make, and no full-device backup is
taken (maintainer decision D51, 2026-12-11, #1158). A damaged medium is
restored by re-running make and the steps below.

- `make linux-reference-rpi5` builds the ext2-shell fixture, fetches the
  pinned Linux `Image` and builds the RAM archive into
  `kernel/build/user/rpi5-linux/` (`Image`, `initramfs.cpio`, `SHA256SUMS`).
  The archive is byte-reproducible. It holds BusyBox, the fixture's geometry
  and benchmark file hashes, and the gzip-compressed pristine fixture.
- `make linux-reference-qemu` builds the QEMU virt reference
  (`kernel/build/user/load-linux/`). `make load-qemu` boots it on four vCPUs
  beside Takibi.
- `make rpi5-jtag-stub` builds the resident stub. `make rpi5-sdcard
  SDCARD_BOOT=/mounted/boot` installs it on the SD card. This is the card's
  only Takibi part, and Linux never writes it.

The `Image` comes from Raspberry Pi firmware
`016253866bbd6c77fcb2a744a97d81e79ad4884f` (companion source
`0b41724521c9adf5399409d02aece6c1df0a4432`). The vendor
`kernel_2712.img` is gzip. Its compressed SHA-256 is
`c64ff8202aa679edcd77e83479af356f95590c0788bc94712b17c1da0ed734f7`. The
decompressed `Image` is
`8ac089922b736ac3a076d13b85f93a677d5b8df5f8d0a225509e929de1fa8af1`. The
build script checks both. Its effective memory extent
is 30,277,632 bytes, including space beyond the on-disk bytes. The vendor
base DTB describes a static memory bank and cannot stand in for a live DTB.

The USB medium needs no preparation of its own. The Takibi shell kernel
writes the first 6 MiB on every boot. `usb-root run` and `usb-root restore`
write the same pristine fixture from the RAM archive. Nothing beyond the
6 MiB prefix is written, so the prefix is the whole recovery.

`make usb-root-qemu-check` (#1657) runs that archive's `usb-root` without a
board. It uses QEMU usb-storage on xHCI. The pinned RPi5 `Image` has no
generic PCI host, so the mainline QEMU reference kernel boots instead. It
loads `usb-storage` from the matching pinned Ubuntu modules package (about
250 MB, cached beside the kernel). An appended cpio adds only that module,
the test's PID 1 and `/linux-release`. `usb-root run` checks the kernel
release against `/linux-release`. The check runs a wrong-serial restore,
which must write nothing, and inspects a corrupted prefix. It then runs
restore, inspects again, corrupts the prefix from the guest, and runs one
short `xargs` phase. The prefix must end at the pristine digest, and the
bytes beyond 6 MiB must not change. The archive's own `/init` PID 1 branch,
SWD entry and the real USB stick stay for the board.

## Cold observation

1. Start `scripts/rpi5_linux_swd.sh session` and keep its lease shell open
   until recovery. Keep other board runners out of this interval. Run the
   following commands from that shell. Serial logging can be started from
   the same shell before Linux entry.
2. Record the resident SD boot files read-only. Record the stub, `config.txt`,
   its includes and overlays, bootloader/firmware identity and applicable
   boot configuration. Compare the SD stub hash against the host-built
   `jtag_stub.img`. Leave the SD contents unchanged. With the SD installed
   and the Debug Probe connected, physically remove and restore RPi5 power.
   PSCI reset may replay a resident payload.
3. Run `scripts/rpi5_linux_swd.sh observe NEW_CAPTURE`. This halts cores
   briefly to read, then resumes their original contexts. Expect CPU0 at
   `0x800e0` or `0x800e4`, the matching stub bytes, EL2h, masked DAIF, and
   MMU and caches disabled. It archives the full firmware-fixed DTB from
   `0x100000` and the EL3 peer PCs and surrounding instructions. A previous
   Takibi or Linux state or a differing stub is refused before RAM staging.
4. Review the captured code against the resident firmware. EL3 alone does
   not establish a PSCI OFF state. Establish the firmware path leaving all
   three peers in the PSCI holding pen with OFF bookkeeping, and document
   nonsecure EL2, timer setup, coherent CPUs, system register initialization
   and DMA quiescence. Include the cold SD boot device and RP1/PCIe devices
   in the DMA review. The resident firmware identity and its correspondence
   to source are operator evidence. A SWD PC and the reference TF-A source
   alone cannot prove these conditions.
5. Check the live RAM banks, DTB reservations and firmware live areas,
   including secure state and mailbox, stacks, and original firmware data.
   Record any additional occupied ranges in a JSON array of
   `["name", start, length]` using integer byte addresses and lengths.
   Select Image base, DTB, cpio and publisher addresses only after this
   review. The whole 2 MiB DTB mapping block must be ordinary RAM. Confirm
   that the captured DTB's `serial0` alias names RP1 uart0 (see "Console")
   and retain the original DTB.

The review JSON binds this evidence to
`observation_sha256` (the hash of `capture.sha256`) and
`reservations_sha256` (the hash of the additional occupied ranges file).
Use string evidence references for `cold_power_cycle`,
`resident_firmware`, `psci_off_and_hold`, `entry_state_and_coherency`,
`dma_quiescence` and `memory_and_serial`. Record any additional firmware
ranges that must remain reserved through Linux boot in
`linux_retained_ranges` using the same array format. The planner checks
those ranges, and the low TF-A extent, against the firmware DTB reservations.
The review describes observations and source evidence. The loader can check
the binding and live state readbacks but cannot independently establish
firmware software bookkeeping or device state.

## Launch and verify

After the cold review, run from the same lease shell:

```sh
scripts/rpi5_linux_swd.sh launch CAPTURE REVIEW_JSON NEW_STAGE \
    --capture-sha256 DTB_SHA256 --live-reservations LIVE_RANGES_JSON \
    --image RAW_IMAGE --initrd INITRAMFS_CPIO --serial-alias serial0 \
    --image-base BASE --dtb-address DTB --initrd-address INITRD \
    --helper-address PUBLISHER
```

The planner rejects ranges outside a live RAM bank or intersecting live
reservations or other payloads. It changes only the Linux boot arguments,
selected console and initrd bounds in a copy of the captured DTB. The loader
rechecks the resident stub, captured DTB and the original firmware peer
states. It uses only cache-off CPU0 for writes, verifies the staged bytes,
and publishes the Image, DTB and cpio to the point of coherency before
entering Linux with x0 set to the DTB and x1-x3 cleared. Peers resume in their
original firmware state before Linux starts.

Every check of a resident or staged region (the stub, the captured DTB and
each payload) dumps the region over SWD and compares it byte for byte with
the file in `scripts/rpi5_linux_readback.tcl`. OpenOCD's `verify_image`
cannot be used: it needs `checksum_memory`, which the bcm2712 AArch64
target does not implement (#1662). The readback roughly doubles the SWD
traffic of a payload. The launch uses the Makefile's validated
`RPI5_SWD_SPEED` of 30000 kHz unless the environment sets another (#1665);
at 30000 kHz the 2026-12-11 launch with full readback of about 33 MB took
about 6 minutes. At 1000 kHz, for a slower probe or cable, a 30 MB Image
costs about as long again as its load; raise `RPI5_LINUX_SWD_TIMEOUT` (1800 s by
default) if the combined load and readback approach it.

### Console

Linux's console is the UART Takibi uses: RP1 uart0 (CPU `0x1f00030000`,
RP1 bus `0xc0_40030000`, DT alias `serial0`, Linux `ttyAMA0`). On this
board that is the UART the Debug Probe's cable reaches
(`kernel/platform/rpi5/uart.tkb`, #161). BCM2712's on-die uart10
(`serial10`, `0x10_7d001000`, `ttyAMA10`) is not wired to the probe: a
Linux routed there booted fully and printed nothing, once on the stock SD
boot (#161) and again on the first SWD launch (#1664). The planner
therefore refuses every `--serial-alias` but `serial0` (its default) and
checks that `serial0` names an enabled PL011 at RP1 uart0's address. It
sets `stdout-path = "serial0:115200n8"` and `bootargs = "console=ttyAMA0,115200
rdinit=/init"`. The pinned Image is built with `CONFIG_CMDLINE_FROM_BOOTLOADER`
and without `CONFIG_CMDLINE_FORCE` (its `configs.ko` from the same firmware
commit), so these DTB bootargs replace its built-in command line.

There is no `earlycon`: RP1 uart0 sits behind the PCIe link, which only
the Linux PCIe and RP1 drivers bring up, so nothing can print before RP1
probes. Expect the first Linux output a few seconds after entry, beginning
with the console's registration rather than the early boot banner (the
printk buffer is replayed once the console registers). Silence until then
is normal; silence well beyond it is a failure to investigate.
`scripts/check_rpi5_linux_console_controls.py` holds these refusals.

First verify the serial boot, expected `6.18.60-v8-16k+` identity, PSCI and
online CPUs `0-3`. Collect the live RP1 PCIe, xHCI and USB storage topology,
including the active storage transport. Compare the expected USB VID:PID,
serial and capacity against the Linux device before running:

```sh
usb-root inspect BLOCK VID:PID SERIAL SECTORS
```

`BLOCK` is the independently identified whole-disk name, without
`/dev/`. `SECTORS` uses Linux's 512-byte units. The helper checks the device,
raw ext2 geometry and the feature flags of the journal-free fixture before
mounting read-only and verifying the expected file hashes. It records the USB
prefix hash beside the pristine fixture hash because Takibi can change
filesystem metadata or workload files. Capture the transcript and exit
status. `inspect` writes nothing.

## Run and recover

In the same Linux boot, after `inspect`, run:

```sh
usb-root run BLOCK VID:PID SERIAL SECTORS SECONDS JOBS LOOPS PHASE...
```

The helper checks the same identity. Then it writes the pristine fixture to
the 6 MiB prefix and drops caches. It reads the prefix back and prints
`usb-root: written pristine fixture sha256=...`. That digest must equal the
pristine digest of the following preflight line, or the reporter refuses
the transcript. The helper then repeats the read-only check before allowing a
writable mount. It creates the missing mount-point
and workload directories and sets `/tmp` and `/load` to mode 1777. The
workload runs through the USB `/bin/sh` and USB `/bin/load.sh` with
`LOAD_ROOT` empty. Capture the workload's per-phase markers and final failed
count. Record host monotonic timestamps for the begin/end markers separately
from loading, full-media hashing and preparation. The hashes warm some disk
data, so record the cache conditions beside the sample. Record CPU
availability, governor, frequencies, temperature, kernel build, firmware,
DTB, cpio, filesystem and transport, plus the exact program arguments.
Use the interactive UART console while holding the board lease. The console
can be opened in a second terminal while the lease shell stays active.
Use fresh paths for both logs and leave the console open through unmount.

```sh
KERNEL_SHELL_PLATFORM=rpi5 KERNEL_SHELL_LAUNCH_NS="$(date +%s%N)" \
KERNEL_SHELL_TRANSCRIPT=/path/to/linux.log \
KERNEL_SHELL_LOAD_TIMING=/path/to/linux-timing.log \
python3 scripts/run_kernel_shell_console.py "$(scripts/rpi5_uart_dev.sh)" 115200
```

Keep the USB preflight and workload in the same Linux transcript. The
reporter checks the pristine fixture SHA-256 from the verified preflight
against the decoded image embedded in the saved Takibi launch ELF. Use
the exact shell fixture when preparing the RAM init archive so these
hashes agree. The check uses only host artifacts and the existing UART
log, with no additional reads on the board.

`usb-root` lowers the console log level to 1 before it touches the disk,
so kernel messages such as EXT4 mount lines cannot split its receipt lines
(they did on 2026-12-12; `dmesg` keeps them). The reporter judges only the
run's own receipts, after the run's device identity line, so the earlier
`inspect` and any `restore` in the same transcript are fine (#1158, D68).

The Linux transcript names its release before the workload begins.
Pass the transcript as `LOAD_LINUX_TRANSCRIPT` and its host timing log
as `LOAD_LINUX_TIMING_LOG` to `make hwcheck-load-rpi5`. The timing log
uses decimal monotonic seconds followed by the unchanged UART line, such
as `123.456 load: begin fork`. The importer checks the complete sequence of
phase markers and status codes against the transcript before using the
times. It also requires exactly one `load: args` line emitted by the shared
workload and checks seconds, jobs, loops and phase order against the
Takibi invocation before starting the run. The resulting Takibi capture
must confirm the same arguments and phase order before the Linux column is
reported. Use a fresh single capture if a transcript lacks this line. For an intentional unpaired run,
omit both Linux log variables. The argument check does not identify binaries.
The report and series section identify the Takibi shell ELF by SHA-256.

The helper syncs and unmounts before exiting. It then writes the pristine
fixture back and prints `usb-root: restored pristine fixture sha256=...`.
Verify both lines in the serial log before removing power. If Linux hangs or
unmount fails, preserve the logs. Then recover with any one of these:
`usb-root restore BLOCK VID:PID SERIAL SECTORS` from a fresh Linux boot, the
next Takibi shell boot, which provisions the same prefix, or a host `dd` of
`kernel/build/user/ext2-shell.img` to the identified whole disk. Return to
the resident SD stub with a physical power cycle. Keep the lease until the
cold stub is confirmed. If the SD card is in doubt, run `make rpi5-sdcard`.
The normal Takibi loader and warm-reset command are for the existing Takibi
path.
