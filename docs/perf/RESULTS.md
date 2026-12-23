# Performance

This page holds the newest measurement of Takibi beside Linux and is updated
as the weekly runs come in. Takibi is much slower than Linux today: the work
so far went into correctness, and no optimization pass has been done.

## 2026-12-23, Raspberry Pi 5

The same unmodified static programs run on the same board under both kernels,
on four cores. Takibi is commit `df747021c`, median of five runs, each from a
fresh boot. Linux is 6.18 of Raspberry Pi OS, one run, measured 2026-12-20.
Every program finished with status 0.

| Program | What it does | Takibi | Takibi's clock | Linux | Linux is faster by |
| --- | --- | ---: | ---: | ---: | ---: |
| `stress-ng --fork 4` | create processes | 171 /s | 2.4 GHz | 8,868 /s | 52x |
| `stress-ng --exec 4` | start programs | 19.2 /s | about 1.5 GHz | 2,423 /s | 126x |
| `stress-ng --pipe 4` | send 4 KiB messages through a pipe | 13,036 /s | 1.5 GHz | 2,894,777 /s | 222x |
| `hackbench -P -p -g 4` | many processes exchanging messages | 24.9 s | 1.5 GHz | 0.081 s | 307x |
| BusyBox `xargs -P 4` | a small parallel shell job | 14.9 s | 2.4 GHz | 0.16 s | about 90x |

The clock changed during each run. The board's firmware starts the cores at
2.4 GHz and lowers them to 1.5 GHz about a minute after a reset, unless the
kernel asks for a clock. Takibi did not ask, so the first programs ran at the
higher clock and the later ones at the lower. The clock Linux ran at was not
recorded.

The same kernel with the clock held, two runs each:

| Program | at 2.4 GHz | at 1.5 GHz |
| --- | ---: | ---: |
| fork | 170.6, 170.5 /s | 118.3, 118.2 /s |
| exec | 20.4, 19.1 /s | 17.9, 18.5 /s |
| pipe | 18,892, 18,688 /s | 12,705, 13,279 /s |
| hackbench | 16.4, 15.8 s | 25.8, 24.9 s |
| xargs | 13.8, 14.3 s | 15.8, 15.1 s |

## Where the time goes

Found by profiling the same kernel:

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
  ([#2321](https://github.com/takibi-lang/takibi/issues/2321));
- after the first minute the cores run at 1.5 GHz, below the board's 2.4 GHz
  ([#2322](https://github.com/takibi-lang/takibi/issues/2322)).

Part of the pipe gap is not explained yet.

## Data and method

[`rpi5.jsonl`](rpi5.jsonl) holds every weekly record and
[`linux-reference.jsonl`](linux-reference.jsonl) the Linux run.
[`README.md`](README.md) says how a run is made and when Linux is measured
again. [`../LOAD_SERIES.md`](../LOAD_SERIES.md) is the full dated series.
