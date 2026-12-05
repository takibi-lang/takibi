# Cold RPi5 Linux boot for the matched USB load

Linux is delivered into RAM over SWD. Its RAM init contains the fixture's
static BusyBox and recovery shell. The measured programs, root and writable
`/load` are on the same whole-device raw ext2 USB medium that Takibi uses.
Only procfs, sysfs and devtmpfs are mounted separately for the Linux run.

## Prepare on the host

Build the existing resident stub with `make rpi5-jtag-stub`. Build the RAM
archive with `scripts/build_rpi5_linux_ram_init.sh EXT2_FIXTURE initramfs.cpio`,
using the exact 6 MiB fixture from the paired Takibi run. Keep the raw fixture,
the cpio, and their SHA-256 hashes. The archive includes the fixture prefix
and benchmark file hashes, plus BusyBox itself.

Use the raw `Image` from Raspberry Pi firmware
`016253866bbd6c77fcb2a744a97d81e79ad4884f` (companion source
`0b41724521c9adf5399409d02aece6c1df0a4432`). The vendor
`kernel_2712.img` is gzip. Its compressed SHA-256 is
`c64ff8202aa679edcd77e83479af356f95590c0788bc94712b17c1da0ed734f7`.
The loader checks the decompressed image hash. Its effective memory extent
is 30,277,632 bytes, including space beyond the on-disk bytes. The vendor
base DTB describes a static memory bank and cannot stand in for a live DTB.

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
   the live PL011 alias for the Debug Probe and retain the original DTB.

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
    --image RAW_IMAGE --initrd INITRAMFS_CPIO --serial-alias DEBUG_PL011_ALIAS \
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
status. Stop here for the first boot. Recover by physically power-cycling
into the SD stub and observing it again while still holding the board lease.

## Back up, compare, and recover

Identify and back up the entire unmounted USB drive offline before preparing
the filesystem. Record capacity, physical identity, backup byte count and
hash. Keep the backup off the drive, and compare its hash against an
independent full-device read. Use the reviewed device identity for restore,
never a remembered disk name. No partition or partition table is needed.

On a subsequent verified cold Linux run, use:

```sh
usb-root run BLOCK VID:PID SERIAL SECTORS BACKUP_SHA256 SECONDS JOBS LOOPS PHASE...
```

The helper repeats the read-only check and compares the full-device backup
hash before allowing a writable mount. It creates the missing mount-point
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

The helper syncs and unmounts before exiting. Verify the unmount in the
serial log before removing power. If Linux hangs or unmount fails, preserve
the logs and verify the drive offline after power-off. Restore from the
verified full-device backup only to the identified unmounted drive, then
read back and verify its exact byte count and hash. Return to the resident
SD stub with a physical power cycle. Keep the lease until the restored cold
stub is confirmed. The normal Takibi loader and warm-reset command are for
the existing Takibi path.
