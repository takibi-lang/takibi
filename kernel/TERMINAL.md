# Terminals

The maintained platforms expose one local PL011 terminal. Every terminal fd
alias uses the same termios settings and receive line discipline. UART IRQs
run on CPU 0; a reader, a writer or a termios ioctl runs on whichever CPU
called it. The locks below are the only thing that orders them, and the RX
handler takes the same process-run lock, so no part of this depends on which
CPU takes the UART interrupt.

## Linux ABI and supported settings

`TCGETS` copies the 36-byte Linux arm64 kernel termios structure: four 32-bit
flag words, one line-discipline byte, and nineteen control bytes. It does not
copy libc's larger userspace structure. `TCSETS` applies immediately;
`TCSETSW` waits for terminal output and the UART FIFO
to drain; `TCSETSF` additionally discards pending input. Invalid settings
return `EINVAL` before waiting, leave the old settings intact, and work the
same way through fd aliases. Bad user ranges return `EFAULT`.

The initial settings describe the existing raw UART: no input or output
conversion, no canonical buffering, and no kernel echo. Control bytes start
with the usual INTR, QUIT, ERASE, KILL, EOF, START, STOP, SUSP, REPRINT,
WERASE and LNEXT values; VMIN is one and VTIME is zero.

| Flags | Supported behavior |
|---|---|
| ICRNL | Convert received CR to LF, except literal-next input |
| BRKINT | Accepted without effect: a BREAK enters the kernel debugger and never reaches a reader |
| IXON | STOP pauses terminal writes and echo; START resumes them |
| IXOFF | Send STOP at 3072 buffered input bytes, START at 1024 or fewer |
| OPOST, ONLCR | Convert written LF to CR/LF when both are set; count whole input bytes in a short write |
| ICANON | Commit input at LF, EOL, EOF, or EOL2 with IEXTEN; support ERASE and KILL; never erase a committed line |
| ECHO | Echo accepted input through the bounded terminal echo queue |
| ECHOE | Erase the displayed columns, including tabs and caret notation |
| ECHOK, ECHOKE | Echo a kill newline, or erase the killed line with ECHOE, ECHOK and ECHOKE |
| ECHONL | Echo canonical newlines even when ECHO is off |
| ECHOCTL | Show echoed control characters as caret notation, except TAB and LF |
| IEXTEN | Support word erasure at an alphanumeric/underscore boundary, REPRINT and LNEXT in canonical mode |
| ISIG | Generate SIGINT, SIGQUIT and SIGTSTP from INTR, QUIT and SUSP; flush pending terminal input and output and resume IXON-paused output |

The UART is fixed at 115200 baud, eight data bits, no parity and one stop
bit, with CREAD and CLOCAL. Different baud, framing, receive or hardware-flow
settings are rejected. HUPCL is accepted: this local console never asserts
DTR or RTS, so those modem lines are already deasserted at close. It does not
hang up the kernel console or change the UART configuration.

Control bytes can be changed or disabled with zero. Nonzero line disciplines,
VTIME, VSWTC, VDISCARD and reserved control bytes, VMIN other than one, and
other flag bits are rejected. These settings include every attribute that
BusyBox init's `set_sane_term` requests. Unsupported ioctl requests return
`ENOTTY`, valid nonterminal fds return `ENOTTY`, and missing fds return `EBADF`.
The window size is 24 rows and 80 columns until `TIOCSWINSZ` sets another; the
foreground group then gets SIGWINCH.
`FIONREAD` stores the number of bytes a read can take: every queued byte of a
noncanonical terminal, and only the bytes of committed lines of a canonical
one, where the EOF that ended a line is not counted. Controlling-terminal and
job-control ioctls are rejected.

## Reads and signals

A noncanonical read returns one available byte, preserving the existing
VMIN=1, VTIME=0 path. A canonical read returns up to its requested length
from one committed line. EOF commits preceding bytes without copying a NUL;
an EOF at the start of a line makes that read return zero. A quoted LF is
ordinary data until a later delimiter commits it. The ring reserves a slot
for a delimiter so an overlong unfinished line cannot fill it forever.

The last terminal reader's session is the UART foreground group. The process
model currently uses one group per session; it does not implement setpgid or
controlling terminals. INTR and QUIT use the existing default-termination
resource-release path and end the process by that signal (wait4 status word
in Linux's WTERMSIG form; a shell shows it as $? 128+signal). Signal masks and
synchronous waits apply to generated signals. PID 1 is excluded from terminal
signal delivery. Custom SIGINT/SIGQUIT handlers and core dumps are outside
the maintained signal implementation, as described in `SYSCALLS.md`.

Each group is orphaned while there is only one group per session: no member
has a parent in the same session and a different group. Therefore an unmasked
SIGTSTP with its default disposition is ignored. A blocked SIGTSTP remains
pending and can be consumed by `rt_sigtimedwait`.

## Pseudo terminals

`/dev/ptmx` makes one (#2655, `kernel/kernel/pty.tkb`): the descriptor is its
master, `TIOCGPTN` says N, and `/dev/pts/N` opens the slave once `TIOCSPTLCK`
has unlocked it. There are 256 numbers, then `ENOSPC`. What the master writes
goes through the line discipline above, and what the slave writes through its
output flags. The settings start as Linux's (`ICRNL IXON OPOST ONLCR ISIG ICANON
ECHO ECHOE ECHOK ECHOCTL ECHOKE IEXTEN`, 38400 baud).

- **Settings.** Every flag is kept as it is set. Beyond the table above ISTRIP,
  IUCLC, IGNCR, INLCR, IXANY, IUTF8, OLCUC, OCRNL, ONOCR, ONLRET, XTABS, NOFLSH
  and VMIN work as on Linux. The others have no effect, and VTIME is `EINVAL`.
- **ioctl.** `TCGETS`, `TCSETS`, `TCSETSW`, `TCSETSF`, `TIOCGWINSZ`,
  `TIOCSWINSZ`, `FIONREAD`, `TIOCOUTQ`, `TCSBRK`, `TCSBRKP`, `TCFLSH`,
  `TIOCNOTTY` on both sides; `TCXONC` and `TIOCSCTTY` on the slave; `TIOCGPTN`,
  `TIOCSPTLCK` and `TIOCGPTLCK` on the master. Any other is `ENOTTY`.
- **Session.** A session leader takes a slave as its controlling terminal with
  `TIOCSCTTY`, or by opening it without `O_NOCTTY`. INTR, QUIT and SUSP, a new
  window size, `TIOCNOTTY` and the end of the master signal the session, which
  is its one process group. The end of the leader signals nobody.
- **Ends.** Without an open slave the master reads what is left, then `EIO`, and
  polls `POLLHUP`; an open slave ends that. Without the master the slave reads
  the end of the file, and its writes and ioctls are `EIO`.

The slave's output waits when 64 KiB are not read, or after STOP. A master's
write waits when whole lines fill the 4 KiB of input; a line that alone is
longer loses its end. `/bin/pty-probe` checks all of this, on Linux as well.

## Synchronization and capacity

The process-run lock orders settings, line editing, input consumption,
foreground membership and the transition to a blocked reader. The same lock
orders whole output-chunk admission against settings changes and drain
queries. Changing canonical mode wakes retrying Linux readers when queued
input becomes readable. The internal scalar UART waiter still receives a
real byte directly from the interrupt.

TX paths acquire a single atomic pause word without taking the process-run
lock. RX, readers and termios changes publish/coalesce the desired
input-throttle request under the console guard, without waiting for FIFO or
queue space. Existing TX IRQ service and bounded drains send it after older
queued bytes; a signal flush preserves that position among the surviving
bytes. A peer's output pause does not block our independent START/STOP
response. Zero configured control bytes acknowledge state without emitting
NUL. No periodic poll or ordinary worker is required. Kernel diagnostics
and debugger flushes remain available while terminal output is paused.

The 4096-operation echo queue, the transmit queue and the column and
wire-state words are covered by one console lock (`kernel/printk/console_lock.tkb`,
innermost: run, then console), which masks IRQs for every access. Terminal
writers on every CPU append to one queue and drain the FIFO under this lock.
Each bounded chunk is admitted in lock order; successive writes by one process
preserve their order across CPU migration. A large write may admit multiple
chunks, so concurrent writers may interleave at chunk boundaries. Whole CR/LF
pairs are admitted together. TX interrupt mask updates remain under the same
guard, preventing a peer's enable from racing core 0's disable. A complete
kernel log line from any CPU reserves queue capacity and appends under one
guard too, including its optional boundary newline.
The room recheck before blocking and the column, pending-output and writer
counter queries take that same lock. Calls already inside a section pass its
guard to the locked helpers. Per-CPU line staging and emergency output
bypass the lock; the retained log ring is lock-free (kernel/models/LogRing.tla).
One operation represents a byte, a caret pair, an entire erasure, or CR/LF.
This fits a full canonical line and its kill without spinning inside the RX
interrupt while output is stopped. An operation beyond capacity is rejected
and counted; the boot reports `terminal echo: operations=4096 dropped=N`.
Ordinary user output waits behind pending echo. Signal flushes
preserve tagged kernel diagnostic bytes while discarding terminal output;
already-transmitted FIFO bytes cannot be recalled.

`linux_user/uart_rx_ring` tests the production ring, settings rejection,
control-byte policy, throttle hysteresis, compact erasure expansion and queue
exhaustion. It compiles the production ONLCR encoder and checks source/wire
counts and whole CR/LF admission at room and staging-buffer boundaries. `/bin/termios` and its host UART scenario exercise the actual EL0
ioctls, echo bytes, editing, EOF, flow control and masked signals on CPUs 0 and
1. The usual QEMU and RPi5 UART driver runs it before the bounded ash command
fixture, while the launching shell waits in the foreground. Respawning
background init actions use `/dev/null` for standard I/O so they cannot reset
the interactive UART or change the probe's settings. The peer-console writer
starts once with UART output; it does not respawn. The existing raw peer-terminal reader still
runs after network integration.

## Console lock measurements

The bounded boot workload reports acquisition count, actual first-attempt
contention, acquisition and hold ticks (totals and sampled maxima), CPU mask,
and timer frequency. Both platforms check counter consistency and participation
by CPUs 0 and 1. Physical timing evidence comes from RPi5; QEMU durations are
observations only. Startup contention probes and the late artificial DDB hold
are excluded. `CONCURRENCY.md`, "Console lock measurements", defines the exact
measurement boundaries. Sampled maxima are not worst-case bounds.
