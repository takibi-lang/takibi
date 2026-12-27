# Colorlight i9 FPGA board (GitHub issue #1631)

Part of #1628 (HDMI slides on Colorlight). Everything here runs against the
takibi-hardware commit pinned in `hardware.lock` (checked out by
`scripts/fetch_hardware.sh` under `TAKIBI_HARDWARE_HOME`;
`TAKIBI_HARDWARE_DIR=<clone>` for paired changes). The hardware toolchain's
environment is used only in subshells. None of these targets is in an
aggregate (`allcheck`, `kernelcheck`, `cicheck*`).

## Targets

| Target | What it does | Board | Persistent |
|---|---|---|---|
| `make fpga-i9-prog` | build the SoC (`designs/soc_i9`, build output in `_build/fpga-i9/<commit>/soc`, not in the shared checkout) and load it into FPGA SRAM | yes | no |
| `make fpga-i9-mcu-smoke` | build the i9 MCU (Dhrystone in BRAM), load it into SRAM, require `dhrystone: DMIPS/MHz=` on the UART within 90 s: the board, cable and UART work | yes | no |
| `make fpga-i9-kernel-prog` | build `kernel/tests/riscv32_bare/soc_i9.tkb` (as `riscv32-bare-soc` does), write it into the SPI flash's kernel slot (offset 0x210000), then load the SoC into SRAM | yes | flash kernel slot |
| `make fpga-i9-kernel-smoke` | `fpga-i9-kernel-prog`, then require `takibi riscv32 hello` on the UART within 60 s | yes | flash kernel slot |
| `make fpga-i9-hdmi-dvi [HDMI_MODE=640x480\|1080p30]` | build takibi-hardware's `designs/dvi_i9` colour bars (#47/#48; no `HDMI_MODE` means its Makefile's default), then its `hdmi-check`: load into SRAM, capture the HDMI output with the attached UVC dongle, check the eight bars | yes (+ capture dongle) | no |
| `make fpga-i9-hdmi-fb` | build the `soc-fb` harness kernel (`kernel/tests/riscv32_kernel_soc/soc_i9_fb.tkb`) and write it into the flash kernel slot, build `soc_i9 FB=1`, then its `hdmi-check`: load into SRAM, let the kernel draw, capture, check the colour bands | yes (+ capture dongle) | flash kernel slot (left holding the harness) |
| `make fpga-i9-hdmi-slides [SLIDES=file.tks]` | build the slide viewer (`kernel/tests/riscv32_kernel_soc/soc_i9_slides.tkb`) with the three test slides or the given file, write it into the flash kernel slot, load `soc_i9 FB=1`, type keys on the UART and compare a capture of every slide (see "Slides") | yes (+ capture dongle) | flash kernel slot (left holding the slides) |
| `make fpga-i9-hdmi-core-slides [SLIDES=file.tks]` | the same check of a user program: the linked kernel (`kernel/tests/riscv32_core/soc_i9_slides.tkb`) starts the viewer (`program/viewer.tkb`), which draws through a mapping of `/dev/fb0` and reads its keys from the terminal (#1628). A slide takes about 1.8 s from the key to the line for the drawn slide (2026-12-24) | yes (+ capture dongle) | flash kernel slot (left holding the slides) |
| `make fpga-i9-hdmi-linux-slides [SLIDES=file.tks]` | the same check of the same viewer on Linux (#2588): takibi-hardware's pinned Linux with the viewer as `/init`, which draws through a mapping of `/dev/mem` (see "Slides on Linux") | yes (+ capture dongle) | flash kernel slot (left holding Linux and the slides) |
| `make fpga-i9-term` | picocom at 115200 on the DAPLink serial port | yes (UART) | no |
| `make fpga-hw-ci [CHECKS="a b"]` | takibi-hardware's `make ci` set and the extra checks its `docs/WORKFLOW.md` names, pass/fail per check | no | no |
| `make hardware-formal-rv32 [JOBS=n]` | riscv-formal (pinned by commit in the checkout's `formal/riscv-formal.lock`) on the RVFI records of the RV32I multi-cycle core (37 RV32I insn checks, reg, pc_fwd, pc_bwd, causal, unique, and a planted SUB-as-ADD bug that insn_sub must fail; #1690) and of the pipelined core (RV32I and RV32M insn checks with ALTOPS M results and the same consistency checks, and a planted missing rs2 bypass that reg must fail; #1915); slow tier #1919 | no | no |

`fpga-i9-kernel-*`, `fpga-i9-hdmi-fb`, `fpga-i9-hdmi-slides`, `fpga-i9-hdmi-core-slides` and `fpga-i9-hdmi-linux-slides` refuse unless `FPGA_I9_FLASH_KERNEL=1`: they overwrite the
board's flash kernel slot (whatever Linux image `soc-i9-flash` put there).
The bitstream at flash offset 0 is never written. The maintainer approved
this path (D44 on #1631, below); the variable keeps the flash write a
deliberate step.

## Slides (#1628)

`python3 scripts/slides.py convert OUT.tks a.png b.png ...` makes a slide
file from PNG pictures of 640x480 with at most 16 colours each; `--reduce`
lets it choose 16 when there are more. `--size` and `--depth` make other
shapes, but the viewer refuses a file whose width, height or depth is not the
framebuffer's. The image, slides included, must fit the kernel slot
(6225920 bytes) and be copied to the 8 MiB of RAM; a slide takes 153664 bytes.
The two targets of Takibi's kernel have the slides in RAM once. With `fpga-i9-hdmi-core-slides` they
are the file `/slides.tks` of an ext2 image in the kernel's image, which the
viewer reads 16 KiB at a time (#1563). 32 slides fit there: with 33 the linker
refuses the image, because it leaves less than 1 MiB of RAM for pages. The image
with 32 (6088656 bytes) was linked and not run (2026-12-24). On QEMU 10 fit,
because its loader puts a device tree at 6 MiB; 11 do not.

On the UART (`make fpga-i9-term`): `n` next, `p` previous, `f` first. The
slides stay in the flash, but the bitstream is in SRAM: after a power cycle,
`make fpga-i9-prog` alone does not bring them back, because it loads the SoC
without the framebuffer. Run the slides target again.

The capture check averages blocks of 4x4 pixels, because the dongle shares
colour between neighbouring pixels and stretches the levels;
`scripts/slides_capture_check.py` states the tolerance and what it cannot see.
The same frame must fail against every other slide, a moved picture and one
with red and blue exchanged.

### Slides on Linux (#2588)

    python3 scripts/slides.py convert my.tks a.png b.png
    FPGA_I9_FLASH_KERNEL=1 make fpga-i9-hdmi-linux-slides SLIDES=my.tks
    make fpga-i9-term

The viewer is the program that Takibi's kernel runs, from the same
source: `kernel/tests/riscv32_core/program/viewer.tkb`, static, without a C
library. It opens `/dev/fb0` first and, when there is none, maps the
framebuffer's registers and pixels through `/dev/mem`
(`program/screen.tkb`), at the places that
`kernel/drivers/video/fb_contract.tkb` gives. There is no Linux driver for
the framebuffer (maintainer, 2026-12-12, on #1628). The keys and the printed
lines are the same; before the first slide it says
`slides: the screen is mapped through /dev/mem`, and the board check requires
that line, so that no other kernel's image passes for this one.

On 2026-12-26 both targets ran on the Colorlight i9 with the images of
e9d92e8d7 and the three test slides, and passed. The HDMI captures of each
slide are the same bytes on Linux and on Takibi.

`scripts/run_riscv32_linux_slides.py` builds the image with the pinned
checkout's `sw/linux/build-kernel.sh`: Linux 6.18.59, the checkout's
configuration and the options in `kernel/tests/riscv32_linux/kernel.config`,
and an initramfs that has the viewer as `/init`, the slide file and two device
files, nothing else. There is no shell: when the viewer ends, Linux panics.
Only warnings and worse are printed after the first boot lines.

With the three test slides the image has 2129972 bytes of the slot's 6225920.
In RAM the slides are unpacked once; the build refuses a slide file for which
the 8 MiB are too small. On the model 31 of the test slides ran and 32 ran out
of memory; of slides that do not pack at all (random pixels) 14 ran and 16 did
not (2026-12-26).

Linux gets its device tree from the flash at 0x200000, which these targets
do not write: `make -C designs/soc_i9 flash` in takibi-hardware puts it there.
Takibi's kernel reads the same one.

`make riscv32-linux-slides` checks the image without the board, on
takibi-hardware's instruction-level model of the SoC with a framebuffer added.
It compares the pixels, the palette and the output enable that the device holds
with the slide file. It does not show the scan-out, the caches or any timing.
Takibi's slides image then boots on the same model (#2591), and the lane counts
the instructions from a key to the next prompt. On 2026-12-26 a slide took
4.4 to 4.9 million on Takibi and 0.8 million on Linux; more than half of
Takibi's are in `read`, which returns a file 1 KiB at a time.

On the board (Colorlight i9, 2026-12-26, both kernels from e9d92e8d7, one run
each), from the key to the line for the finished slide:

| Kernel | Board | Model's estimate |
|---|---|---|
| Takibi | 595 ms | 620 ms |
| Linux 6.18.59 | 107 ms | 108 ms |

Before the repairs of #2591 Takibi took 753 to 803 ms: the script of that run
read the serial port in steps of 50 ms.

The cheaper record checks of #2593 came after that run. The model counts 21 %
fewer instructions for a slide on Takibi, 3.9 million for the dearest; that gain
has not been measured on the board.

### Showing the slides through a laptop

For a screen that does not take 640x480: board, HDMI capture dongle, laptop,
and the laptop's own HDMI output. The dongle is an ordinary USB camera (UVC),
so any player that opens V4L2 devices shows it full screen, for example
ffmpeg's:

    v4l2-ctl -d /dev/video0 \
        --set-ctrl=brightness=0,contrast=128,saturation=128
    ffplay -f v4l2 -input_format yuyv422 -video_size 640x480 \
        -fflags nobuffer -flags low_delay \
        -vf "scale=in_range=full:in_color_matrix=bt709:out_range=full,format=gbrp" \
        -fs /dev/video0

The first command and the `-vf` line are for the colours. This dongle's own
defaults (brightness -11, contrast 148, saturation 180) are not neutral, and
it sends full-range BT.709 while it announces limited-range BT.601. Captured
from the board on 2026-12-23, the 16 colours of test slide 3 were up to 84 of
255 off without both, 41 with the settings alone, 51 with the filter alone and
4 with both. The filter was measured with ffmpeg; ffplay was only seen to
accept it, without a screen. The settings last until they are set again or,
probably, the dongle is unplugged; the lanes' checks expect the defaults, so
put them back (`brightness=-11,contrast=148,saturation=180`). Another dongle
needs its own look: `v4l2-ctl --list-ctrls` shows what it has.

`v4l2-ctl --list-devices` names the device if `/dev/video0` is the laptop's
own camera. The player keeps the 4:3 shape, so a 16:9 screen has a black bar
on each side. `fpga-i9-hdmi-slides` prints two delays. On 2026-12-23, in three
runs, a key took 257, 258 and 264 ms to the kernel's line for the drawn slide,
and a frame with the new slide came out of the dongle 11, 10 and 22 ms after
that line. That script still had the steps of 50 ms.
The laptop's player and display come on top. This path with a laptop has not
been tried yet.

## How the kernel image reaches the SoC

The pinned SoC's boot ROM (`sw/linux/boot/boot.S`, in BRAM) copies a RISC-V
Image from the SPI flash window at `FLASH_KERNEL_OFFSET` (0x210000) to RAM
and enters it in S-mode with a0 = hart id and a1 = the DTB's flash address.
The Verilator simulation (`riscv32-bare-soc`, #1553) already feeds the
Takibi image through that slot, so the board path that needs no hardware
change is the same slot in the real flash. That is the chosen path (D44,
maintainer, 2026-12-10, recorded on #1631): write only the kernel slot,
overwriting the Linux image there is accepted, never write offset 0, and
only under the `fpga-i9` lease. Alternatives, both needing a
paired takibi-hardware change: a UART loader in the boot ROM (no flash
wear, about 9 s per 100 KiB at 115200 baud), or the image in BRAM
initial values (the SoC has one 2 KiB DP16KD for its ROM; a kernel does not
fit without a larger ROM).

## Leases

`fpga-i9` is a host-wide board lease (`scripts/resource_lease.sh`, the same
mechanism and registry as `rpi5`): every `fpga-i9-*` target takes it before
it touches the board, so two sessions never program or read the board at
once. `make lease-status` shows its holder. `fpga-hw-ci` takes
`hardware-checkout` instead: its checks build inside the shared pinned
checkout.

## Publishing a takibi-hardware commit (#1654)

`scripts/hardware_publish.sh <clone> [<rev>]` is the only way agents move
takibi-hardware's main (maintainer decision 2026-12-10; the permission
settings allow this script, never a bare push). It refuses a clone with
uncommitted or untracked changes, a clone with no remote at `hardware.lock`'s
URL, and a rev (default the clone's HEAD) that does not fast-forward that
remote's main. Then, after #1635's land wait and under the
`hardware-checkout` lease, it runs takibi-hardware's own `make ci` in a fresh
clone of exactly the rev under `TAKIBI_HARDWARE_HOME/publish/<rev>/`
(default `~/.takibi-hardware`; it refuses a location inside any dune project,
since takibi-hardware's dune otherwise walks up to the outer project and
`make ci` fails, as on the first real run under takibi's `_build`),
refuses on red, checks the fast-forward again, pushes the rev to main
without force, and commits the `hardware.lock` bump on the current branch.
The bump lands through the normal land. `--no-push` stops after a green
`make ci`, pushing and committing nothing. Its refusals are controlled
against local bare repositories by `scripts/slowcheck_hardware_publish_controls.sh`.

Between `make ci` and the push it runs the tier checks of #1689
(docs/RISCV_TIERS.md, "RTL publish tiers"), and after the push it runs
`fpga-i9-kernel-smoke` or records the rev as owed. A core change needs
`--issue N` and a review marker on that takibi-hardware issue.

## Bitstream guard (#1556)

Each build writes `top.bit.stamp` with the hardware commit and the
bitstream's sha256. A load refuses a bitstream whose stamp names another
commit than `hardware.lock` (or `TAKIBI_HARDWARE_DIR`'s HEAD, with
`-dirty` for local changes) or whose hash differs.
The hdmi-* lanes check the stamp too (#1838): takibi-hardware's
`hdmi-check` runs `openFPGALoader` itself, so `fpga_i9.sh` checks the
stamp before calling it and passes `-o <bitstream>` so that make loads
the checked file without rebuilding it. `make hardware-lock-check`
(langcheck) runs `scripts/check_fpga_i9_stamp.sh`, whose controls show a
mismatched stamp is refused.

## Manual steps

- The i9 sits on its ext board; the ext board's DAPLink (USB 0d28:0204) is
  both the programmer (CMSIS-DAP) and the UART
  (`/dev-host/serial/by-id/usb-ARM_DAPLink*-if01`, override with
  `FPGA_I9_TTY`). The Raspberry Pi Debug Probe (2e8a:000c) belongs to the
  RPi5 and is never used here.
- When a load fails or the UART stays silent after a good load, the board
  may need a power cycle: stop and tell the maintainer.

## Check tiers

`fpga-i9-kernel-smoke` is the FPGA board run of both tiers in
`docs/RISCV_TIERS.md`; `fpga-hw-ci` (with `hardware-linux-sim`) belongs to
the full tier (RTL change, weekly). `make riscv-tier` runs a tier;
`docs/RISCV_TIERS.md` also gives the FPGA-to-Verilator repro procedure. The takibi-hardware board loads
(`i9-prog`, `jtag-test`) are covered by the smokes here, and its
`soc-i9-sim` by `make hardware-linux-sim`.
