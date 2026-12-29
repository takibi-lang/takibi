# Test-only kernel text (GitHub issue #1801)

The test kernel (`kernel.elf`) links in-kernel probes, fixtures and evidence
readers that the production image (`kernel-production.elf`) leaves out.
`scripts/buildcheck_test_production_delta.py` measures that difference as the
sized text symbols (nm type `t`/`T`) defined in the test image and absent
from the production image. `kernelbuild` runs it for each platform against
the ceilings in `scripts/test_production_delta.tsv`.

- A measurement above a ceiling fails. Either move the test to an EL0 program
  on the test disk (#1801 class (a)), or raise the ceiling in the same commit
  with a reason naming the issue whose in-kernel probe needs it (class (b)).
- A measurement more than 16 symbols or 4096 bytes below a ceiling fails too,
  asking for the ceiling to be lowered, so freed room is not spent silently.
- `--report` (printed on any failure) lists the test-only bytes per source
  file, attributed through `main.o.facts/callgraph.tsv`. Monomorphized
  `_TK_` instances are listed as `(unmapped)`.

`scripts/check_test_production_delta_controls.py` plants the failing shapes.

## Baseline (a0e3e6ad9, S0)

| Platform | Test-only symbols | Test-only text bytes | `.text` test / production |
|---|---|---|---|
| qemu | 928 | 168728 | 733560 / 552264 |
| rpi5 | 927 | 168036 | 780888 / 598440 |

Section sizes include unsized and alignment bytes, so the `.text` difference
(about 182 KB) is larger than the sized-symbol sum.

## RPi5 test root inventory

The RPi5 test root is `kernel/platform/rpi5/init.tkb`. It links the same
shared test machinery as QEMU (`kernel/init/test_driver.tkb`,
`kernel/init/ext2_fixture.tkb`, `kernel/init/contention_probes.tkb` and the
`*_evidence` files they reach), so the per-file owners match QEMU's within a
few hundred bytes, and the #1801 classes of the QEMU plan (G1-G8) apply
unchanged. The RPi5-specific parts are small:

| Part | Test-only bytes | Class | Reason |
|---|---|---|---|
| `kernel/platform/rpi5/init.tkb` `kernel_test_platform_network`: GEM ARP, ICMP and TCP echo/reconnect against the host peers, NIC IRQ pinning and rotation evidence | 316 | (a) for the echo paths, (b) for the IRQ pinning and rotation evidence | The same split as QEMU's G4. The echo paths need the host peer the RPi5 lanes already provide; the NIC IRQ evidence reads GIC routing |
| `kernel/drivers/net/rp1_gem.tkb`, `kernel/platform/rpi5/usb_xhci.tkb` test-only helpers | 56 + 56 | (b) | Driver internals the probes read |

The RPi5 ext2 disk is not on a block device: both RPi5 images embed the same
LZ4-compressed image (`ext2.tkz`, about 3.3 MB of `.rodata` in each). It is
therefore not part of the test-only difference, and an RPi5 counterpart of
#1801 S1 (production booting the test disk) needs no new image, only the
production root's init to run the fixture runner. No RPi5 lane change is in
S0.

## The production fixture disk (S1)

`kernel/build/user/ext2-fixtures.img` is the shell image with
`kernel/tests/ext2/inittab.fixtures`: BusyBox init runs
`kernel/tests/ext2/fixtures.sh` as its sysinit step, to completion, before
the shell starts. `kernelcheck-dma-qemu`'s production boot boots
`kernel-production.elf` on it after the shell-disk boot and stops at the ash
prompt; `scripts/production_fixtures_verdict.py` then requires every fixture
the runner names to report ok and the end line's count to match. The first
fixture, `ext2-roundtrip`, creates, reads back and unlinks a file. Fixtures
moved out of the kernel (S2-S4) are added to this runner. A planted
`/etc/fixture-fail` on the disk makes the runner report a failure, which is
how the lane's red path was shown.

## Both kernels run the runner (S2, D1 (i))

Every test disk carries `/bin/fixtures.sh`. The test kernel's `/etc/init.sh`
runs it before its closing phases and stops on a nonzero exit; its lines are
the `fixtures` view (`kernel/tests/common/views/fixtures.*`), so QEMU and
RPi5 test kernels compare them byte for byte, and the end-of-run leak and
fallback accounting covers the fixtures as well. The production image runs
the same file from the fixture disk (S1).

## S3: ext2 create probes moved; EL0 complements (decisions on #1801)

The in-kernel `ext2 create` and `ext2 nested` round trips moved to the runner
as `ext2-create-root` and `ext2-create-in-directory` (option (iii) for G2a):
they now go through the production syscall path, and statfs(2) free counts
before and after stand in for the kernel's own count reads. The
`ext2_mutation` filter still selects `create:` and `nested:`, so a stray
in-kernel line fails the view. Two `#[test_only]` helpers lost their last
caller and were deleted (`ext2_create_file_in`, `ext2_unlink_file_in`).
`ext2-enospc` writes until ENOSPC and checks every block comes back.

Full-disk refusal, the indirect write and exhaustion stay in the kernel
(class (b)): they read bitmaps and counts between the steps of one kernel
mutation, which EL0 cannot see. G1a, G1b and G4 stay in the kernel too
(option (ii)); `process-fanout` is the EL0-visible half of the fan-out probe
(three siblings, the middle collected first by pid, each status its own).
`/lib/syscall-fixture` (kernel/arch/arm64/kernel/syscall_fixture.tkb) is the
EL0-visible half of the fd-growth and syscall-subset probes: descriptors grow
to a lowered RLIMIT_NOFILE and then EMFILE (`fd-emfile`), and the EFAULT,
EINVAL and ENOMEM results an EL0 caller sees (`syscall-efault`,
`syscall-einval`, `syscall-enomem`). `process-orphan` reaps a parent whose
child is exiting (#2181), and `exec-at` runs programs under a directory
descriptor (#2007). `process-orphan` also checks that `getppid` names the
forking parent and answers 1 for an orphan whose parent was reaped (#2260);
the shell runner checks `sh -c 'echo $PPID'` and BusyBox `timeout` stopping a
longer command with status 143 (`shell-ppid`, `timeout`). `/lib/syscall-unlisted`, a second program of that file
that only the production fixture disk has, checks that vhangup, timer_create
and clone3 answer `ENOSYS` and make no process (`syscall-unlisted`, #1725).
The socket echo has no EL0 complement:
the production fixture boot runs without the QEMU network peer.
The ceilings were lowered to the S3 measurement after the rebase onto
2c78da076 (qemu 928 symbols, 168248 bytes; rpi5 927, 167524).

## Closing #1801

S4 (G4 echo paths to EL0) was dropped by decision (a) on #1801: the
production fixture boot runs without the QEMU network peer, so G4 stays in
the kernel as class (b). Every S3 EL0 fixture was shown to go red on both
kernels under a local mutation of the kernel check it covers (rule 3 of the
plan; diffs and transcripts on #1801). The proofs found `process-fanout`
blind as a shell fixture -- BusyBox ash reaps with wait4(-1) and maps
statuses itself -- so it now lives in `/lib/syscall-fixture`, which calls
wait4 by pid, once with all children already zombies and once while they
may still run. What stays in the test root is class (b), held by the
ceilings above.
