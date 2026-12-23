# Performance

This page holds the newest measurement of Takibi beside Linux and is updated
as the weekly runs come in. Takibi is much slower than Linux today: the work
so far went into correctness, and no optimization pass has been done.

## 2026-12-23, Raspberry Pi 5

The same unmodified static programs run on the same board under both kernels,
on four cores. Takibi is commit `f4bf6949e` with the clock change of
[#2322](https://github.com/takibi-lang/takibi/issues/2322), median of five
runs, each from a fresh boot. Linux is 6.18 of Raspberry Pi OS, one run,
measured 2026-12-20. Every program finished with status 0.

| Program | What it does | Takibi | Linux | Linux is faster by |
| --- | --- | ---: | ---: | ---: |
| `stress-ng --fork 4` | create processes | 172 /s | 8,868 /s | 51x |
| `stress-ng --exec 4` | start programs | 20.0 /s | 2,423 /s | 121x |
| `stress-ng --pipe 4` | send 4 KiB messages through a pipe | 19,976 /s | 2,894,777 /s | 145x |
| `hackbench -P -p -g 4` | many processes exchanging messages | 15.7 s | 0.081 s | 194x |
| BusyBox `xargs -P 4` | a small parallel shell job | 14.0 s | 0.16 s | about 90x |

The cores ran at 2.4 GHz, read from the firmware before and after each run,
with no throttling. The fan was switched on for the runs. The clock Linux ran
at was not recorded.

Before this change the firmware lowered the cores to 1.5 GHz about a minute
after a reset, so the later programs ran slower. The same commit without the
change, also five runs in turn with the others: fork 171 /s, exec 19.2 /s,
pipe 12,942 /s, hackbench 25.0 s, xargs 14.3 s.

These are separate runs, not a weekly record. The newest weekly record is that
of `df747021c`, made before the change; the next one replaces this table.

## Where the time goes

Found by profiling `df747021c`:

- fork finds and pins the address-space record again for every page-table
  entry; 81% of the samples are there
  ([#2318](https://github.com/takibi-lang/takibi/issues/2318));
- busy pipes slow each other down through shared locks and cache lines
  ([#2319](https://github.com/takibi-lang/takibi/issues/2319)), and a pipe
  holds only one page
  ([#2320](https://github.com/takibi-lang/takibi/issues/2320));
- exec reads the whole program from the USB drive every time, since there is
  no page cache ([#1406](https://github.com/takibi-lang/takibi/issues/1406));
- an idle core notices new work only at its next timer tick
  ([#2321](https://github.com/takibi-lang/takibi/issues/2321)).

Part of the pipe gap is not explained yet.

## Data and method

[`rpi5.jsonl`](rpi5.jsonl) holds every weekly record and
[`linux-reference.jsonl`](linux-reference.jsonl) the Linux run.
[`README.md`](README.md) says how a run is made and when Linux is measured
again. [`../LOAD_SERIES.md`](../LOAD_SERIES.md) is the full dated series.
