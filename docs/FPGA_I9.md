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
| `make fpga-i9-term` | picocom at 115200 on the DAPLink serial port | yes (UART) | no |
| `make fpga-hw-ci [CHECKS="a b"]` | takibi-hardware's `make ci` set and the extra checks its `docs/WORKFLOW.md` names, pass/fail per check | no | no |
| `make hardware-formal-rv32 [JOBS=n]` | riscv-formal (pinned by commit in the checkout's `formal/riscv-formal.lock`) on the RVFI records of the RV32I multi-cycle core (37 RV32I insn checks, reg, pc_fwd, pc_bwd, causal, unique, and a planted SUB-as-ADD bug that insn_sub must fail; #1690) and of the pipelined core (RV32I and RV32M insn checks with ALTOPS M results and the same consistency checks, and a planted missing rs2 bypass that reg must fail; #1915); slow tier #1919 | no | no |

`fpga-i9-kernel-*` and `fpga-i9-hdmi-fb` refuse unless `FPGA_I9_FLASH_KERNEL=1`: they overwrite the
board's flash kernel slot (whatever Linux image `soc-i9-flash` put there).
The bitstream at flash offset 0 is never written. The maintainer approved
this path (D44 on #1631, below); the variable keeps the flash write a
deliberate step.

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
