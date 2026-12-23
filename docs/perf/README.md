# Weekly performance records

The kernel's time and space on the RPi5, tracked across the repository's
history once a week (GitHub issue #1158; maintainer decisions of
2026-12-09). Each `<platform>.jsonl` file here holds one JSON object per
line, one line per measurement run, appended by `make perf-weekly`
(`scripts/perf_weekly.py`). `scripts/check_perf_records.py` validates every
line in `make langcheck`.

## When a measurement runs

- After a successful push, `scripts/land.sh` runs
  `scripts/perf_records.py due`. When the newest record here is seven or
  more days old, or there is none, it prints a `measurement due` notice.
  It never measures and never fails a land.
- The coordinator then runs `make perf-weekly` as a separate job on the
  published commit while no land is queued. The RPi5 is shared with
  allcheck, and the runner takes the board lease as `hwcheck-load-rpi5`
  does.
- A failed measurement is still appended with `"status": "failed"`, and
  the target exits 1. A failed record also resets the seven-day interval.
- `docs/perf/` is in `scripts/land_light_paths`. A commit that only appends
  a record therefore lands after `make langcheck` alone. The record names
  the commit it measured, so the record commit needs no measurement.

- The clock is not constant in the RPi5 records up to `df747021c`
  (2026-12-23, #2322). The firmware lowers the cores from 2.4 to 1.5 GHz about
  a minute after a reset and those kernels did not ask for a clock, so a
  phase's clock depends on how long after the reset it began. In the record
  of `df747021c`, xargs and fork ran at 2.4 GHz, pipe and hackbench at
  1.5 GHz, and exec began near the drop. Two records compare safely only for
  phases that ran at the same clock.
- Kernels from #2322 on ask for 2.4 GHz at boot. The runner prints the clock
  at both ends of each repetition and fails one whose clock moved, was
  throttled or could not be read. It switches the fan on before the load and
  gives it back to the temperature afterwards.

- `RESULTS.md` is the page the top-level README links to. Whoever commits a
  weekly record also updates its table, date and causes.

## What runs

The #742 stage-1 load (`scripts/run_kernel_load.py`) runs: BusyBox
`xargs -P`, stress-ng's fork, exec and pipe stressors (static musl), and
`hackbench`. It runs `PERF_REPETITIONS` times (default 5) with
`LOAD_SECONDS`, `LOAD_JOBS` and `LOAD_LOOPS`, each repetition a fresh boot.
Programs that stage 1 cannot run are listed under `waiting` with the issue
they wait for.
`PERF_PLATFORM=qemu` writes `qemu.jsonl` from four vCPUs. Its times measure
the host and are a reference only. Its Linux column comes from the
automatic QEMU reference.

## The Linux reference

The same-board Linux reference is measured once and stored. It is not
re-run each week (maintainer, 2026-12-09). Each stored reference is one line
of `linux-reference.jsonl`, keyed by the Linux kernel version, board,
firmware, USB storage and network setup. Weekly RPi5 records name it by
`reference_id`.

Measuring Linux needs a manual step. The maintainer power-cycles the board
and boots Linux over SWD by [the cold procedure](../RPI5_LINUX_LOAD.md).
Nothing automates that boot. Its transcript (and optional host timing log)
is then stored with:

```sh
python3 scripts/perf_weekly.py --record-linux-reference \
  --linux-transcript T --linux-timing-log L --reference-id ID \
  --firmware F --usb-storage U --network N [--linux-kernel V] \
  --linux-ram-init kernel/build/user/rpi5-linux/initramfs.cpio
```

`--linux-ram-init` (required on the RPi5) is the RAM init archive the run
booted; its `files.sha256` becomes the reference's `fixture_files`.

### Matching a record to the reference (#1955)

The embedded ext2 image changes with every build, so its SHA-256 can never
equal one stored once per environment. A record matches by the benchmark
files instead: `run_kernel_load.py` hashes `BENCHMARK_FILES` (the list
`scripts/build_rpi5_linux_ram_init.sh` hashes) out of the launched fixture
on every run, the record keeps them as `board.fixture_files`, and
`linux.fixture_matches` is true when they equal the reference's
`fixture_files`. `scripts/check_perf_records.py` recomputes every stored
`linux` section from its reference. `python3 scripts/perf_records.py
compare` prints the newest linked record beside its reference as a
`docs/LOAD_SERIES.md` section.

The production record of 2026-12-20 (commit 3766fbba9) was measured before
the reference landed and was linked afterwards: its `fixture_sha256` and
`fixture_files` were taken from the byte-identical ELF
(sha256 1139786f...), and the reference's `fixture_files` from the archive
it booted (initramfs.cpio sha256 311eb943...).

The transcript must pass the checks that `run_kernel_load.py` applies to a
supplied Linux transcript: workload arguments, phase order, and the
verified USB preflight with its pristine fixture SHA-256.
Until a reference is stored, a weekly RPi5 record states
`"linux": {"status": "pending manual step"}`.

Re-measure Linux, as a new reference with a new id, only when:

1. the maintainer updates the reference Linux version;
2. the RPi5 firmware or a measured peripheral changes: the USB storage, or
   the network path or peer. The SD card holds only the boot stub and is
   not part of the measurement;
3. Takibi's figures move in a way kernel changes do not explain. The
   coordinator proposes this re-measurement.

Every weekly record carries the board environment (`usb_storage`,
`network`, and the boot transcript's USB/link lines). It also states whether
they and the launched fixture match the referenced Linux environment, so
drift can be suspected from the data. `PERF_USB_STORAGE` and `PERF_NETWORK`
describe the setup. Takibi does not print the stick's identity or health,
so these fields are `unrecorded` unless they are given.

## Record format (schema 1)

| Field | Meaning |
| --- | --- |
| `schema` | `1`. |
| `date` | UTC start of the run, `YYYY-MM-DDTHH:MM:SSZ`. |
| `commit` | Full hash of the measured HEAD. The runner refuses to write here when tracked files outside `docs/perf/` differ from it. |
| `platform` | `rpi5` or `qemu`; it matches the file name. |
| `status`, `failure` | `ok` with `null`, or `failed` with the reasons from every failed repetition. |
| `arguments` | `seconds`, `jobs`, `loops`, `repetitions`. |
| `kernel` | `elf` (repository path), `image` (`production` or `test`, below), `sha256` of the launched ELF (`null` if repetitions differ), `space` with `text`, `rodata`, `data`, `bss`, `file_bytes` in bytes. |
| `board` | `tree_clean`, `host_loadavg`, `usb_storage`, `network`, `boot_environment_lines`, the RPi5's `serial_dev` and `swd_speed` or the QEMU `vcpus`, the launched fixture's `fixture_sha256` list, and its benchmark files' `fixture_files`. |
| `programs` | Per phase (`xargs`, `fork`, `exec`, `pipe`, `hackbench`): `runs` (clean repetitions), `statuses`, and `{median,min,max}` of each of `host_seconds`, `bogo_ops`, `ops_per_real_second`, `ops_per_cpu_second` and `reported_seconds` over the clean repetitions. |
| `waiting` | `{program, waits_for}` for each program not measured. |
| `linux` | `status` is one of: `referenced` (RPi5; `reference_id`, `environment_matches`, `fixture_matches`); `recorded` (QEMU's automatic per-run column; `kernel`, `samples`, `programs` as above); `pending manual step` (`procedure`); or `unavailable` (`reason`). |
| `repetitions` | Per repetition, its `failure` and the unimplemented syscalls DDB reported (`unimpl`). |

A stored Linux reference in `linux-reference.jsonl` has `schema`,
`kind: "linux-reference"`, a unique `id`, `date`, `platform`,
`linux_kernel`, `board`, `firmware`, `usb_storage`, `network`,
`fixture_sha256`, optional `fixture_files`, `arguments` (`seconds`, `jobs`, `loops`), `programs` (one
sample, so median = min = max) and `source`. A weekly record without
`--linux-reference-id` names the newest reference with the same platform
and arguments.

`host_seconds` is the host clock between a phase's begin and end lines. The
stress-ng rates and hackbench's `Time:` are the programs' own numbers.

## Which kernel is measured

From GitHub issue #1799 on, the load boots the production roots, not the
test kernels: `kernel/build/qemu/kernel-production.elf` on QEMU and
`kernel/build/rpi5/kernel-production-shell.elf` (the production root with
the shell image patched in) on the RPi5. Each record says which in
`kernel.image`. Records from before the switch have no such field; they
measured the test kernels (`kernel.elf`, `kernel-shell.elf`), and
`scripts/perf_records.py` derives `test` from their `kernel.elf`. The
series stays in one file per platform. The switch drops the space figures
by roughly the self-test driver and fixtures, so `perf_plot.py` breaks
each line where the image changes and marks the first record of each
image.

The RPi5 record of 2026-12-20 (commit 1f47a6102) still says `test`, and
is right to: until the #1799 fix a Makefile variable named
`KERNEL_RPI5_SHELL_ELF` replaced the production override in the
`make kernelsh-rpi5` sub-make, so the board booted `kernel-shell.elf`.
`perf_weekly.py` now records a failure when the booted ELF differs from
the requested one.

## Plots

Plots are generated on demand and are not committed:

```sh
python3 scripts/perf_plot.py --out /tmp/perf-rpi5.svg --milestone <commit>=M1
```

It draws small multiples of the medians and section sizes, as percent change
against the first record. It refuses an output path inside the repository.
