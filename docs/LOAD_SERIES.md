# Multicore load beside Linux

A dated series, appended by `make load-qemu` and `make hwcheck-load-rpi5`
(`scripts/run_kernel_load.py --record`): one table per program, the same
program, build and arguments under Takibi and under Linux on the same machine
(#1158). The Linux column is a reference, never a verdict, and the load is a
finder, never the evidence a defect is fixed. Time verdicts are the RPi5's; QEMU
times are recorded only, and measure the host. Wall time comes from the host
clock between a phase's begin and end lines. A Linux transcript from the
board supplies the programs' own numbers. Its matching host timing log
adds wall time. For a separately built QEMU ELF, pass its source commit
with `--kernel-revision`. With an ELF override and no source commit, the
report gives the ELF digest and marks the revision as unrecorded.
A Linux transcript, whether supplied or captured automatically on QEMU, can
contribute a column when both captures confirm the workload arguments and
executed phase order of the Takibi command. An unavailable automatic
comparison leaves the Takibi verdict intact. A supplied RPi5 transcript also needs the verified Linux USB
preflight from the same run. Its pristine fixture SHA-256 must match the
decoded ext2 image embedded in the exact Takibi ELF handed to the launcher.
QEMU reports the SHA-256 of the image snapshotted before guest boot; the
automatic Linux reference uses that same snapshot.
Earlier recorded samples retain their original evidence.
From GitHub issue #1799 on, both targets boot the production roots
(`kernel/build/qemu/kernel-production.elf`, and on the RPi5
`kernel/build/rpi5/kernel-production-shell.elf`, the production root with the
shell image patched in); each sample's `Takibi ELF` line names which. Earlier
samples booted the test kernels (`kernel.elf`, `kernel-shell.elf`).
The [cold RPi5 Linux procedure](RPI5_LINUX_LOAD.md) covers the separate
SWD delivery and matched raw USB root, including capture of host timestamps.

## 2026-10-31 qemu

Takibi commit 519bb93b; sample clean.
Linux: 6.12.0-061200-generic.
Arguments: seconds=10 jobs=64 loops=200.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 63.70 | 1.67 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 13.56 | 10.17 |
| bogo-ops | 17 | 4987 |
| ops/s real | 1.73 | 498.57 |
| ops/s usr+sys | 0.00 | 126.12 |
| reported s | - | - |

### stress-ng --exec 4

Takibi waits for #1190: stress-ng's exec stressor skips with "can't determine stress-ng executable name" -- readlinkat (nr 78) of /proc/self/exe is unimplemented.

| | Takibi | Linux |
| --- | ---: | ---: |
| status | not run | 0 |
| wall s (host clock) | not run | 10.13 |
| bogo-ops | not run | 2489 |
| ops/s real | not run | 248.27 |
| ops/s usr+sys | not run | 63.70 |
| reported s | not run | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 13.69 | 10.12 |
| bogo-ops | 5535 | 343658 |
| ops/s real | 600.18 | 34326.80 |
| ops/s usr+sys | 0.00 | 8576.49 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 197.09 | 6.96 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 185.936 | 6.756 |

## 2026-11-01 qemu

Takibi commit 222ed27d; sample clean.
Linux: 6.12.0-061200-generic.
Arguments: seconds=10 jobs=64 loops=200.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 53.81 | 1.86 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 12.51 | 10.20 |
| bogo-ops | 49 | 3817 |
| ops/s real | 4.94 | 381.20 |
| ops/s usr+sys | 7.26 | 97.13 |
| reported s | - | - |

### stress-ng --exec 4

Takibi waits for #1190: stress-ng's exec stressor skips with "can't determine stress-ng executable name" -- readlinkat (nr 78) of /proc/self/exe is unimplemented.

| | Takibi | Linux |
| --- | ---: | ---: |
| status | not run | 0 |
| wall s (host clock) | not run | 10.39 |
| bogo-ops | not run | 1321 |
| ops/s real | not run | 131.79 |
| ops/s usr+sys | not run | 34.49 |
| reported s | not run | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 11.92 | 10.15 |
| bogo-ops | 11805 | 309368 |
| ops/s real | 1233.80 | 30900.65 |
| ops/s usr+sys | 349.13 | 7720.28 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 197.74 | 6.98 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 188.920 | 6.770 |

## 2026-11-29 qemu

Takibi commit cf893a7dd; sample clean.
Linux: 6.12.0-061200-generic.
Arguments: seconds=1 jobs=4 loops=10 with xargs, fork, pipe and hackbench.
Both guests used four vCPUs and the same workload files from ext2-shell
SHA-256 284e6c20921341b04bbdae5f92630f2a5addd028d550647f6579f304098d3309.
Linux Image SHA-256 5ddc071a8bbc11e993cdb1d12ee006bf0a71cac34c10f582f7b36c905fcbceb7.
One short QEMU run per guest. Times vary with host scheduling.
Takibi ELF: sha256:c853e19598f7b2ad2fe745d8b06b844b4ca97f09fde148ddb34a7ab1a8ece17d.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 4.70 | 0.21 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 3.34 | 1.17 |
| bogo-ops | 3 | 488 |
| ops/s real | 3.78 | 486.36 |
| ops/s usr+sys | 6.40 | 122.66 |
| reported s | - | - |

### stress-ng --exec 4

Takibi waits for #1190: stress-ng's exec stressor skips with "can't determine stress-ng executable name" -- readlinkat (nr 78) of /proc/self/exe is unimplemented.

| | Takibi | Linux |
| --- | ---: | ---: |
| status | not run | not run |
| wall s (host clock) | not run | not run |
| bogo-ops | not run | not run |
| ops/s real | not run | not run |
| ops/s usr+sys | not run | not run |
| reported s | not run | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 3.84 | 1.13 |
| bogo-ops | 916 | 32524 |
| ops/s real | 947.99 | 32131.40 |
| ops/s usr+sys | 450.95 | 7991.43 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 16.62 | 0.60 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 9.619 | 0.402 |

## 2026-11-29 qemu functional smoke

Takibi commit 3156d414c, Linux 6.12.0-061200-generic. Both guests
used four vCPUs and the same ext2 fixture. Arguments were one second,
four jobs and ten loops. This short run checks that each workload
completes, including a nonempty verified exec run, before the matched
physical RPi5 measurement.

| Program | Takibi status | Linux status |
| --- | ---: | ---: |
| BusyBox xargs | 0 | 0 |
| stress-ng fork | 0 | 0 |
| stress-ng exec | 0 | 0 |
| stress-ng pipe | 0 | 0 |
| hackbench | 0 | 0 |

The exec stressor reported 4 completed operations on Takibi and 76 on
Linux. These are workload completion observations from a single short
QEMU run. The measured RPi5 comparison uses the final milestone kernel.

## 2026-12-05 qemu

Takibi commit 80173d68b3ebed5733da9c901efc96ae3c2ce47c; sample clean.
Linux: 6.12.0-061200-generic, Ubuntu arm64 package version
`6.12.0-061200.202411220723` from Canonical's build source commit
`3a93e9467c074ea84ad2da05f832d3097785daa8`. The upstream v6.12 tag
points to commit `adc218676eef25575469234709c2d87185ca223a`.
[Canonical arm64 build log](https://kernel.ubuntu.com/mainline/v6.12/arm64/log).
[Upstream v6.12 tag](https://kernel.googlesource.com/pub/scm/linux/kernel/git/torvalds/linux/+/refs/tags/v6.12).

Both guests ran sequentially on the same QEMU 8.2.2 virt configuration
with four vCPUs. Both used workload files from the same ext2-shell
snapshot. Each transcript records seconds=1 jobs=4 loops=10 and the
phase order xargs, fork, exec, pipe, hackbench.

- Takibi ELF SHA-256: be4bb0f1293013f1713505e418f4e23a0d4caa1452f55441fefd86a438d08371.
- ext2-shell snapshot SHA-256: 097de4fe535227b9ae3c15750283f43ce72a47c56dd2206a2bb477fe6dd6b62d.
- Linux arm64 generic package SHA-256: a57ec147f75009d75c121edcb54e02b4ce897380f1afd36ef55ba8bceb88dada.
  [Canonical arm64 checksums](https://kernel.ubuntu.com/mainline/v6.12/arm64/CHECKSUMS).
- Linux Image SHA-256: 5ddc071a8bbc11e993cdb1d12ee006bf0a71cac34c10f582f7b36c905fcbceb7.
- Capture manifest SHA-256: 4b8785bd172d678ecaa288406fcf8d0355e6583123bcf09fb2d6138be1025779.

This historical run records virtual-machine observations. The matched
physical RPi5 comparison uses the final milestone kernel.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 4.65 | 0.26 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 3.82 | 1.19 |
| bogo-ops | 4 | 409 |
| ops/s real | 3.34 | 407.83 |
| ops/s usr+sys | 5.45 | 102.78 |
| reported s | - | - |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 4.51 | 1.26 |
| bogo-ops | 5 | 212 |
| ops/s real | 3.33 | 205.59 |
| ops/s usr+sys | 1.40 | 52.80 |
| reported s | - | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 3.20 | 1.16 |
| bogo-ops | 324 | 30269 |
| ops/s real | 414.04 | 29752.00 |
| ops/s usr+sys | 213.77 | 7394.34 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 23.03 | 0.71 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 13.050 | 0.488 |
## 2026-12-12 rpi5

Takibi commit ca43cabcf; sample clean.
Linux: no column (the board has not run this load under Raspberry Pi OS; pass its output with --linux-transcript).
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-shell.elf sha256:c866bae7884dbb84f982c42ea3e848fd5e4ee1ba3ce7d9f9612e96fda21541c3.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 14.81 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | - | not run |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.47 | not run |
| bogo-ops | 1184 | not run |
| ops/s real | 118.40 | not run |
| ops/s usr+sys | 664.70 | not run |
| reported s | - | not run |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.67 | not run |
| bogo-ops | 184 | not run |
| ops/s real | 18.19 | not run |
| ops/s usr+sys | 9.77 | not run |
| reported s | - | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.35 | not run |
| bogo-ops | 125119 | not run |
| ops/s real | 12516.03 | not run |
| ops/s usr+sys | 3162.57 | not run |
| reported s | - | not run |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 21.50 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | 21.067 | not run |

## 2026-12-13 rpi5

Takibi commit 3f45b37ef; sample clean.
Linux: 6.18.60-v8-16k+.
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-shell.elf sha256:f17b952541f90f693907739dea96f77de626bc2921984acaae59f769d243ae15.
Takibi launch fixture SHA-256: 20c4608e17525b7bf378e1a3ca73c1b60c0685611eb86e42114a46e6b2c6b7c6.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 123 |
| wall s (host clock) | 14.24 | 0.10 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.49 | 10.40 |
| bogo-ops | 1186 | 75103 |
| ops/s real | 118.40 | 7510.03 |
| ops/s usr+sys | 696.37 | 1976.36 |
| reported s | - | - |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.70 | 10.02 |
| bogo-ops | 188 | 25425 |
| ops/s real | 18.62 | 2542.09 |
| ops/s usr+sys | 8.52 | 678.82 |
| reported s | - | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.34 | 9.68 |
| bogo-ops | 126792 | 26073626 |
| ops/s real | 12693.33 | 2607348.25 |
| ops/s usr+sys | 3221.39 | 651932.57 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 21.89 | 0.05 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 21.454 | 0.078 |

## 2026-12-13 rpi5

Takibi commit f8f5254b1; sample clean.
Linux: 6.18.60-v8-16k+.
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-shell.elf sha256:d10cc344a53f265122de4e60fe3b06486358195b9c608e556201a9b8d5210c71.
Takibi launch fixture SHA-256: 0cd910b8912b18f83bff09f0e7aef2e879a2bfd137f5d1b30726a02f196e9ad8.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 123 |
| wall s (host clock) | 14.19 | 0.17 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.48 | 10.09 |
| bogo-ops | 1189 | 94595 |
| ops/s real | 118.73 | 9459.55 |
| ops/s usr+sys | 667.51 | 2467.98 |
| reported s | - | - |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.80 | 10.01 |
| bogo-ops | 188 | 26362 |
| ops/s real | 18.29 | 2635.98 |
| ops/s usr+sys | 8.73 | 702.88 |
| reported s | - | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 10.34 | 10.00 |
| bogo-ops | 120149 | 26421763 |
| ops/s real | 12018.98 | 2642152.39 |
| ops/s usr+sys | 3047.77 | 660636.05 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | 0 |
| wall s (host clock) | 23.15 | 0.05 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 22.708 | 0.075 |

## 2026-12-20 rpi5

Takibi commit b32476d4e; sample clean.
Linux: no column (the board has not run this load under Raspberry Pi OS; pass its output with --linux-transcript).
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-shell.elf sha256:aca7c225c15ba1613db13479d7d24126d1520017dff844b84f1810bd333e2030.
Takibi conditions: fan on (0 rpm at start, 0 rpm at end), temperature start 49.6 C, end 37.5 C.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 14.21 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | - | not run |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.47 | not run |
| bogo-ops | 1381 | not run |
| ops/s real | 138.10 | not run |
| ops/s usr+sys | 220.96 | not run |
| reported s | - | not run |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.86 | not run |
| bogo-ops | 195 | not run |
| ops/s real | 18.87 | not run |
| ops/s usr+sys | 10.51 | not run |
| reported s | - | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.34 | not run |
| bogo-ops | 118854 | not run |
| ops/s real | 11890.12 | not run |
| ops/s usr+sys | 3013.73 | not run |
| reported s | - | not run |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 25.59 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | 25.126 | not run |

## 2026-12-20 rpi5

Takibi commit f3cc79768; sample clean.
Linux: no column (the board has not run this load under Raspberry Pi OS; pass its output with --linux-transcript).
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-production-shell.elf sha256:424616950d5c4c0cb2d16cbe1810d20142da1e7ea246e79d1a4aa5ad22ab2c58.
Takibi conditions: fan on (3180 rpm at start, 8280 rpm at end), temperature start 33.1 C, end 30.9 C.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 14.47 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | - | not run |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.43 | not run |
| bogo-ops | 1998 | not run |
| ops/s real | 199.79 | not run |
| ops/s usr+sys | 539.54 | not run |
| reported s | - | not run |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.80 | not run |
| bogo-ops | 188 | not run |
| ops/s real | 18.39 | not run |
| ops/s usr+sys | 10.54 | not run |
| reported s | - | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.34 | not run |
| bogo-ops | 129804 | not run |
| ops/s real | 12983.73 | not run |
| ops/s usr+sys | 3294.00 | not run |
| reported s | - | not run |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 25.49 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | 25.009 | not run |

## 2026-12-20 rpi5

Takibi commit f3cc79768; sample clean.
Linux: no column (the board has not run this load under Raspberry Pi OS; pass its output with --linux-transcript).
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-production-shell.elf sha256:424616950d5c4c0cb2d16cbe1810d20142da1e7ea246e79d1a4aa5ad22ab2c58.
Takibi conditions: fan on (3120 rpm at start, 8400 rpm at end), temperature start 45.2 C, end 34.8 C.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 13.80 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | - | not run |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.42 | not run |
| bogo-ops | 1997 | not run |
| ops/s real | 199.72 | not run |
| ops/s usr+sys | 509.20 | not run |
| reported s | - | not run |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.73 | not run |
| bogo-ops | 199 | not run |
| ops/s real | 19.66 | not run |
| ops/s usr+sys | 8.35 | not run |
| reported s | - | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.34 | not run |
| bogo-ops | 129705 | not run |
| ops/s real | 12982.92 | not run |
| ops/s usr+sys | 3288.87 | not run |
| reported s | - | not run |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 25.41 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | 24.927 | not run |

## 2026-12-20 rpi5

Takibi commit f3cc79768; sample clean.
Linux: no column (the board has not run this load under Raspberry Pi OS; pass its output with --linux-transcript).
Arguments: seconds=10 jobs=64 loops=200.
Takibi ELF: kernel/build/rpi5/kernel-production-shell.elf sha256:424616950d5c4c0cb2d16cbe1810d20142da1e7ea246e79d1a4aa5ad22ab2c58.
Takibi conditions: fan on (3240 rpm at start, 8280 rpm at end), temperature start 32.0 C, end 30.4 C.

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 13.94 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | - | not run |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.42 | not run |
| bogo-ops | 1998 | not run |
| ops/s real | 199.91 | not run |
| ops/s usr+sys | 541.83 | not run |
| reported s | - | not run |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.77 | not run |
| bogo-ops | 204 | not run |
| ops/s real | 20.05 | not run |
| ops/s usr+sys | 10.14 | not run |
| reported s | - | not run |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 10.34 | not run |
| bogo-ops | 130060 | not run |
| ops/s real | 13011.86 | not run |
| ops/s usr+sys | 3296.57 | not run |
| reported s | - | not run |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| status | 0 | not run |
| wall s (host clock) | 25.64 | not run |
| bogo-ops | - | not run |
| ops/s real | - | not run |
| ops/s usr+sys | - | not run |
| reported s | 25.157 | not run |



## 2026-12-20 rpi5 weekly record beside stored Linux

Takibi commit 3766fbba98e9df54cd67ee0d2224e5983c6a4acf; record docs/perf/rpi5.jsonl of 2026-12-20T10:50:44Z, status ok, median of 5 repetitions (min-max in brackets).
Takibi ELF: kernel/build/rpi5/kernel-production-shell.elf sha256:1139786fce783f15d8326fcdcbdfcd218c523bec2246ecfd2c270bbc28fe523d.
Linux: stored reference rpi5-linux-2026-12-20 (2026-12-20T10:06:49Z), 6.18.60-v8-16k+, bootloader 000d3ca289ae790a2e46225eb11b319c67642b1a; Image fw 016253866bbd; one sample.
Environment matches: True (usb_storage usb-stick-1, network not used by the load (no network peer)); benchmark files match: True.
Arguments: seconds=10 jobs=64 loops=200.
Waiting: sysbench (threads, memory) (#742 stages 2-3: CLONE_VM/CLONE_THREAD, futex, TLS); LTP subset (#742 stages 2-3: the thread-stage syscalls).

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 14.07 [13.69-14.81] | 0.16 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.42 [9.57-10.55] | 10.08 |
| bogo-ops | 1999 [1998-2000] | 88679 |
| ops/s real | 200.00 [199.87-200.15] | 8867.82 |
| ops/s usr+sys | 517.70 [477.37-542.37] | 2298.55 |
| reported s | - | - |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.80 [10.64-11.43] | 10.01 |
| bogo-ops | 202 [196-206] | 24237 |
| ops/s real | 19.83 [19.14-19.99] | 2423.45 |
| ops/s usr+sys | 10.32 [9.55-11.26] | 646.90 |
| reported s | - | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.34 [10.33-10.35] | 10.00 |
| bogo-ops | 129374 [123555-130642] | 28947532 |
| ops/s real | 12946.96 [12353.54-13077.71] | 2894777.35 |
| ops/s usr+sys | 3270.12 [3150.41-3321.85] | 723747.14 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 26.07 [25.28-26.13] | 0.05 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 25.573 [24.799-25.640] | 0.081 |

## 2026-12-23 rpi5 weekly record beside stored Linux

Takibi commit df747021cc9895054ba3a561bddba0367c0e2b5a; record docs/perf/rpi5.jsonl of 2026-12-23T02:20:18Z, status ok, median of 5 repetitions (min-max in brackets).
Takibi ELF: kernel/build/rpi5/kernel-production-shell.elf sha256:a28bdf29fae9cd63fa6b7f55ae7b05c3307248f4784ef9c80e57a6a9fba2ecce.
Linux: stored reference rpi5-linux-2026-12-20 (2026-12-20T10:06:49Z), 6.18.60-v8-16k+, bootloader 000d3ca289ae790a2e46225eb11b319c67642b1a; Image fw 016253866bbd; one sample.
Environment matches: True (usb_storage usb-stick-1, network not used by the load (no network peer)); benchmark files match: True.
Arguments: seconds=10 jobs=64 loops=200.
Waiting: sysbench (threads, memory) (#742 stages 2-3: CLONE_VM/CLONE_THREAD, futex, TLS); LTP subset (#742 stages 2-3: the thread-stage syscalls).

### BusyBox xargs -P 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 14.90 [13.04-15.30] | 0.16 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | - | - |

### stress-ng --fork 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.43 [10.41-11.07] | 10.08 |
| bogo-ops | 1705 [1705-1707] | 88679 |
| ops/s real | 170.61 [170.29-170.86] | 8867.82 |
| ops/s usr+sys | 627.49 [583.53-708.57] | 2298.55 |
| reported s | - | - |

### stress-ng --exec 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.74 [10.71-10.79] | 10.01 |
| bogo-ops | 197 [186-202] | 24237 |
| ops/s real | 19.23 [18.35-19.87] | 2423.45 |
| ops/s usr+sys | 10.21 [8.52-12.65] | 646.90 |
| reported s | - | - |

### stress-ng --pipe 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 10.34 [10.33-10.34] | 10.00 |
| bogo-ops | 130201 [127247-132425] | 28947532 |
| ops/s real | 13035.90 [12732.22-13245.72] | 2894777.35 |
| ops/s usr+sys | 3310.63 [3258.83-3363.17] | 723747.14 |
| reported s | - | - |

### hackbench -P -p -g 4

| | Takibi | Linux |
| --- | ---: | ---: |
| clean runs | 5 | 1 |
| wall s (host clock) | 25.50 [24.58-26.00] | 0.05 |
| bogo-ops | - | - |
| ops/s real | - | - |
| ops/s usr+sys | - | - |
| reported s | 24.895 [23.995-25.342] | 0.081 |

### Against 2026-12-20, and what the time goes to

The setup is the one of 2026-12-20, confirmed by the maintainer; the stick's
name in the record was corrected on that confirmation, not measured again.

| Program | 2026-12-20 | 2026-12-23 | Linux / Takibi |
| --- | ---: | ---: | ---: |
| xargs, s | 14.07 [13.69-14.81] | 14.90 [13.04-15.30] | about 90x |
| fork, ops/s | 200.00 [199.87-200.15] | 170.61 [170.29-170.86] | 52x |
| exec, ops/s | 19.83 [19.14-19.99] | 19.23 [18.35-19.87] | 126x |
| pipe, ops/s | 12946.96 [12353.54-13077.71] | 13035.90 [12732.22-13245.72] | 222x |
| hackbench, s | 25.57 [24.80-25.64] | 24.89 [24.00-25.34] | 307x |

Fork became 15% slower; pipe, exec and hackbench stayed inside the earlier
spread; the xargs ranges overlap. Linux is one sample, and its xargs time
(0.16 s) comes from UART line times, good to some tens of milliseconds.

Separate runs on the same kernel, not part of the record:

- CPU clock (corrected, #2322): it changed during each run. The firmware
  starts the cores at 2.4 GHz and lowers them to 1.5 GHz 52 to 62 s after the
  boot stub is confirmed. Set against runs with the clock held, xargs and fork
  ran at 2.4 GHz, exec near the change, pipe and hackbench at 1.5 GHz. The
  1.50 GHz first written here came from cycle-counter samples taken after the
  change. The clock Linux ran at was not recorded.
- The same kernel with the clock held from outside, two runs each:

  | Program | 2.4 GHz | 1.5 GHz |
  | --- | ---: | ---: |
  | xargs, s | 13.75, 14.28 | 15.76, 15.12 |
  | fork, ops/s | 170.6, 170.5 | 118.3, 118.2 |
  | exec, ops/s | 20.36, 19.12 | 17.94, 18.48 |
  | pipe, ops/s | 18892, 18688 | 12705, 13279 |
  | hackbench, s | 16.39, 15.81 | 25.80, 24.94 |

- The slower fork is real and does not come from the clock: 293fe65bf runs
  fork 14% slower than its parent at 2.4 GHz (170.4, 170.3 against 198.9,
  198.5 ops/s) and at 1.5 GHz (117.7, 117.7 against 136.2, 136.1).
- Since #2322 the kernel asks the firmware for 2.4 GHz at boot and the clock
  stays there. Median [range] of five runs each, main f4bf6949e without and
  with the change, taken in turn on one board with the fan on:

  | Program | without | with |
  | --- | ---: | ---: |
  | xargs, s | 14.30 [13.91-14.60] | 14.00 [13.51-14.48] |
  | fork, ops/s | 170.73 [170.55-170.78] | 172.40 [172.38-172.51] |
  | exec, ops/s | 19.20 [18.37-20.19] | 19.97 [19.09-20.21] |
  | pipe, ops/s | 12942 [12715-13071] | 19976 [19602-20289] |
  | hackbench, s | 24.96 [24.94-25.36] | 15.68 [15.47-15.77] |

  Only the programs that used to run after the change of clock gain: pipe 54%
  more, hackbench 37% less time. The runner now records the clock at both ends
  and fails a load whose clock moved, was throttled or could not be read.
- With the fan never switched on, four spinning cores at 2.4 GHz took the
  board from 49 to 72 C in 200 s, still rising. The kernel therefore starts
  the fan at 60 C and stops it at 50 C. The load runner still switches it on
  for the whole load, so its records keep one condition.
- Pipe, messages per second: 13093 with 4 workers and 4096 bytes, 13082 with
  2100 bytes, 32122 with 512 bytes, 18240 with 1 worker and 4096 bytes. The
  copy has no visible cost. CPU per message is 302 us with 4 workers and
  68 us with 1, so about three quarters of it is the workers slowing each
  other down. A pipe holds one 4096-byte message; eight messages of 512 bytes
  per fill move 2.5 times as many.
- Fork: the cores were busy all the time. 81% of the samples are in pinning
  and unpinning address-space records, done again for each page-table entry.
- Exec: the cores were busy about 45% of the time. 66% of the busy samples
  are execve reading the program through ext2 and the block layer; 36% are
  waiting for the one block device.
- Wake on an idle machine: 256 one-page messages between two pinned cores
  take 4.01 and 3.98 s, 64 per second, one timer tick each; on one core they
  take 0.04 s. An idle core sees a wake only at its next interrupt.
- CPU time per process is counted at the 64 Hz tick. For fork it reported 2.7
  of 40 CPU seconds where the profile shows about 40: do not use the
  usr+sys rate of fork.
