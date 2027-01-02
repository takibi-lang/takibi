#!/usr/bin/env bash
# Check every TLA+ model under kernel/models/ (GitHub issue #601): `make
# modelcheck`, a lane of allcheck and cicheck.
#
# For each model, the fixed variant must pass and every unfixed variant must
# FAIL for its stated reason -- a model that stopped finding the defect it
# was written for would otherwise go quietly green. Each model is checked
# three ways:
#
#   1. TLC over the whole state space: safety invariants and liveness.
#   2. Apalache's type checker (Snowcat): the type annotations are
#      consistent. Every `apalache-mc check` below runs it as its first pass,
#      so it is judged from those logs; a separate `apalache-mc typecheck`
#      job per model repeated that pass in its own JVM (#1648).
#   3. A shallow `apalache-mc check` of every variant: Apalache can really run
#      the spec and agrees about the defect, which a typecheck alone does not
#      show. Liveness is TLC's alone.
#   4. Coverage (GitHub issue #802): a variant TLC explored completely must
#      have taken every action of its spec, or allow-listed the dead one in
#      kernel/models/coverage_allow.txt with a reason
#      (scripts/model_coverage.py). Apalache's runs are not judged for it.
#
# The tools come from scripts/fetch_model_tools.sh, which downloads them
# once, outside the repository.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="$(bash "$REPO_ROOT/scripts/fetch_model_tools.sh")"
TLA_JAR="$TOOLS/tla2tools-1.7.4/tla2tools.jar"
APALACHE="$TOOLS/apalache-0.62.2/bin/apalache-mc"
OUT="$REPO_ROOT/_build/models"
MODELS="$REPO_ROOT/kernel/models"
mkdir -p "$OUT"
# Models generated from Takibi protocol declarations (GitHub issue #720):
# `takibi --generate tla` writes them here, never into the source tree.
GEN="$OUT/generated"
mkdir -p "$GEN"
# A declaration removed from the tree must not leave its old model behind.
find "$GEN" -maxdepth 1 -type f -delete
TAKIBI="${TAKIBI:-$REPO_ROOT/_build/default/bin/main.exe}"
# The directory the next check_model call's .tla/.cfg files live in.
MDIR="$MODELS"

# Every TLC run, typecheck and Apalache run is independent, so they run at
# once, MODELCHECK_JOBS at a time (default: every core), and are judged when
# all have finished. This is deliberately not TAKIBI_JOBS: that one is 1 on
# CI to keep QEMU lanes from starving each other's guest vCPUs, which says
# nothing about these JVMs -- and on CI no other lane runs beside this one.
JOBS="${MODELCHECK_JOBS:-$(nproc)}"
# GitHub issue #1598: apalache-mc reads JVM_ARGS. The same JVM pin as
# scripts/run_tlc.sh; setting JVM_ARGS drops apalache-mc's default heap, so
# it is given here.
export JVM_ARGS="-Xmx4096m -XX:ActiveProcessorCount=1 -XX:ParallelGCThreads=1 -XX:ConcGCThreads=1"
QUEUE="$OUT/jobs.list"
: >"$QUEUE"
EXPECT="$OUT/expect.list"
: >"$EXPECT"

# Trace controls share the same job budget as the ordinary model jobs.
# Queue them first: at JOBS=1 they run before the longer model checks.
# Each group runs one TLC at a time rather than starting another JOBS pool.
TRACE_CONTROLS_LOG="$OUT/protocol-trace-controls.log"
RING_TRACE_CONTROLS_LOG="$OUT/log-ring-trace-controls.log"
echo "$TRACE_CONTROLS_LOG env MODELCHECK_JOBS=1 python3 $REPO_ROOT/scripts/protocol_trace_tlc_controls.py" >>"$QUEUE"
echo "$RING_TRACE_CONTROLS_LOG env MODELCHECK_JOBS=1 python3 $REPO_ROOT/scripts/log_ring_trace_tlc_controls.py" >>"$QUEUE"

# Each job is one line: a log path, then the command that writes it. Every
# Apalache run gets its own --out-dir, since concurrent runs sharing one
# would write into each other's.
queue_tlc() {  # model variant
    echo "$OUT/$1-$2.tlc.log bash $REPO_ROOT/scripts/run_tlc.sh -XX:+UseParallelGC -cp $TLA_JAR tlc2.TLC -workers 1 -coverage 1 -config $MDIR/$1_$2.cfg -metadir $OUT/$1-$2.states $MDIR/$1.tla" >>"$QUEUE"
}
queue_apalache() {  # model variant cinit invariant length
    echo "$OUT/$1-$2.apalache.log $APALACHE check --out-dir=$OUT/apalache/$1-$2 --cinit=$3 --init=Init --next=Next --inv=$4 --length=$5 $MDIR/$1.tla" >>"$QUEUE"
}

# check_model <model> <apalache invariant> <apalache length> <variant>...
# Each variant is "<cfg suffix>:<CInit operator>:<TLC expectation>:<Apalache
# expectation>[:<length>]". The optional length overrides the model's for
# that variant alone: a violation that takes more steps needs the longer
# bound, and giving it to every variant makes Apalache's shallow checks the
# slowest thing in allcheck -- StackOwnership at 8 took 77 s a variant and
# slowed every QEMU lane beside it past the network peer's budget.
# A TLC expectation is "pass", "deadlock", "temporal" (a liveness property
# violated; TLC does not name it, so such a variant's .cfg lists exactly the
# one PROPERTY it must lose), or the name of the invariant that must be
# reported violated. An Apalache expectation is "ok"
# or "violated". Apalache reports a deadlock only when every run of some
# length is stuck, so a deadlock that one branch reaches is TLC's to find;
# such a variant expects "ok" from Apalache, which then shows only that it
# runs.
check_model() {
    local model="$1" invariant="$2" length="$3"
    shift 3
    local variant cfg cinit tlc_expect apa_expect bound
    for variant in "$@"; do
        IFS=: read -r cfg cinit tlc_expect apa_expect bound <<<"$variant"
        bound="${bound:-$length}"
        queue_tlc "$model" "$cfg"
        queue_apalache "$model" "$cfg" "$cinit" "$invariant" "$bound"
        echo "$model $cfg $tlc_expect $apa_expect $invariant $bound" >>"$EXPECT"
    done
}

check_model Wait4Block Safety 4 \
    fixed:CInitFixed:pass:ok \
    unfixed:CInitUnfixed:NoLostWakeup:violated \
    sigunfixed:CInitSigUnfixed:NoSleepWithSignal:violated \
    irqunfixed:CInitIrqUnfixed:temporal:ok \
    svcunfixed:CInitSvcUnfixed:SignalWakeEndsWait:violated:8 \
    pidunfixed:CInitPidUnfixed:WakeAnswersTarget:violated:8 \
    preemptible:CInitPreemptible:pass:ok

# Apalache's "ok" runs only show that each variant runs; TLC judges them.
# At 4 steps instead of 6 each costs about half (fixed 51 -> 28 CPU s,
# #1648). leaveunchecked's violation is at 3 steps, wakestartunchecked's 8.
check_model StackOwnership CoreInvariants 4 \
    fixed:CInitFixed:pass:ok \
    other:CInitOther:pass:ok \
    exitwaits:CInitExitWaits:deadlock:ok \
    leaveunchecked:CInitLeaveUnchecked:RunningMatchesCores:violated \
    preemptreleases:CInitPreemptReleases:StackSafety:ok \
    wakestartunchecked:CInitWakeStartUnchecked:StartsOnFreeStack:violated:8 \
    tickidlekeeps:CInitTickIdleKeeps:IdleWaitsUnraised:ok \
    irqentrykeeps:CInitIrqEntryKeeps:IrqEntersUnraised:ok

# GitHub issue #613: the multi-writer log ring, option B with records of up
# to two slots; kernel/printk/log.tkb implements it (slice 4). The bound
# (writers, slots, K = 2, sequences below 6) is stated in LogRing.tla and the
# README. Shallow for Apalache: the fixed run at length 6 took 8 minutes;
# TLC covers the whole state space. The aba (13 steps), contnoseq (20),
# silentrefuse (10) and trustreserved (9: since #1585 the claim CAS leaves
# the span to Write, so only a two-slot record with a Reserved continuation
# tears) violations are TLC's to find; Apalache's short run of
# those shows only that they run. fixed2 is exactprev's own bound with the
# corrected claim rule.
check_model LogRing Safety 7 \
    fixed:CInitFixed:pass:ok:3 \
    fixed4:CInitFixed4:pass:ok:3 \
    fixed2:CInitFixed2:pass:ok:3 \
    aba:CInitAba:NoTornRead:ok:3 \
    trustreserved:CInitTrustReserved:NoTornRead:ok:3 \
    noprev:CInitNoPrev:NoDoubleOwner:violated \
    contnoseq:CInitContNoSeq:NoTornRead:ok:3 \
    silentrefuse:CInitSilentRefuse:NoSilentLoss:ok:3 \
    exactprev:CInitExactPrev:NoNeedlessRefusal:violated \
    narrowseq:CInitNarrowSeq:pass:ok:3 \
    noheadcheck:CInitNoHeadCheck:NoTornRead:ok:3

# GitHub issue #1585 (D35-1): the log ring's head as two words, lo by CAS
# and hi stored by the advance that wraps lo; the reader's hi, lo, hi load
# with its backwards check. noback and nohi each drop one of the checks.
# TLC explores every variant completely; Apalache's bound is the shortest
# that still finds each violation (noback at 9 steps, nohi at 6). At 12 the
# fixed run alone took 240-333 CPU s for nothing TLC does not cover (#1648).
check_model LogRingHead Safety 9 \
    fixed:CInitFixed:pass:ok \
    noback:CInitNoBack:ViewOk:violated \
    nohi:CInitNoHi:ViewOk:violated:6

# GitHub issue #1841 slice 6b (option C): the RV32 AtomicU64Cell sequence
# lock with two writers. nocas lets two writers overlap; norecheck accepts
# a pair read across a store. Apalache's bound is the shortest that finds
# each violation (TLC traces of 7 and 6 steps).
check_model AtomicU64Cell Safety 7 \
    fixed:CInitFixed:pass:ok \
    nocas:CInitNoCas:ViewOk:violated \
    norecheck:CInitNoRecheck:ViewOk:violated:6

# GitHub issue #2421: a RegionPool slot whose generation has a word of its own
# (32-bit words), on weak memory. anyorder passes with no order between the two
# words but the lock's. The pinunlocked and wrap violations are 11 steps deep
# and nozero's 6, TLC's to find; Apalache's short run of those shows only that
# they run (nozero at 6 took 63 s).
check_model PoolGeneration Safety 4 \
    fixed:CInitFixed:pass:ok \
    anyorder:CInitAnyOrder:pass:ok \
    pinunlocked:CInitPinUnlocked:NoStalePin:ok \
    noorder:CInitNoOrder:NoStalePin:violated \
    nozero:CInitNoZero:RightAllocation:ok \
    wrap:CInitWrap:RightAllocation:ok

# GitHub issue #1841 slice 21: why a riscv32 hart is sent an SSWI, and the
# quiescent stop its handler defers to the unmask. Each control breaks one
# of the three orders and leaves a reason nobody looks at again.
check_model SswiReason Safety 8 \
    fixed:CInitFixed:pass:ok \
    lateclear:CInitLateClear:NoneLost:violated \
    lookfirst:CInitLookFirst:NoneLost:violated \
    ringfirst:CInitRingFirst:NoneLost:violated

# GitHub issue #85: interrupt_wait/interrupt_notify on riscv32, with a store
# buffer per hart. Each control lacks one part of the sequence. The noclear
# and nopublish violations are 20 steps deep, TLC's to find; Apalache's short
# run of those shows only that they run. GitHub issue #2700: the AMD64 form,
# which halts by `sti; hlt`; hltsplit makes them two steps. Its violation is
# 12 steps deep and took Apalache 102 s, so TLC finds it.
check_model EventWait Safety 6 \
    fixed:CInitFixed:pass:ok \
    nofence:CInitNoFence:NoLostWake:violated:10 \
    notrap:CInitNoTrap:NoLostWake:violated:9 \
    latemask:CInitLateMask:NoLostWake:violated:11 \
    noclear:CInitNoClear:NoLostWake:ok:4 \
    nopublish:CInitNoPublish:NoLostWake:ok:4 \
    setsie:CInitSetSie:SieKept:violated:10 \
    hltfixed:CInitHltFixed:pass:ok:4 \
    hltsplit:CInitHltSplit:NoLostWake:ok:4

# GitHub issue #2321: a wake sends an idle core that waits an interrupt. Each
# control lacks one part, and a core then waits beside a Ready process.
check_model IdleKick Safety 9 \
    fixed:CInitFixed:pass:ok \
    nokick:CInitNoKick:NoSleepBeside:violated \
    nolook:CInitNoLook:NoSleepBeside:violated \
    nomask:CInitNoMask:NoSleepBeside:violated \
    nochain:CInitNoChain:NoSleepBeside:violated \
    keepsall:CInitKeepsAll:NoSleepBeside:violated

# GitHub issue #829: per-CPU tick-wake lists. Liveness is TLC's; the
# core0only variant loses PeerSleeperWakes, which Apalache does not check,
# so its shallow run shows only that it runs.
check_model TickWake ListsMatchBlocked 6 \
    fixed:CInitFixed:pass:ok \
    core0only:CInitCore0Only:temporal:ok \
    nounlink:CInitNoUnlink:ListsMatchBlocked:violated

# GitHub issues #1371 and #1957: a listener, its backlog and accept queue.
# forget is the kernel before #876, busydrop the receive paths before #1957;
# busydroplive explores all of its space before it loses PeerAnswered.
check_model TcpAccept Safety 10 \
    fixed:CInitFixed:pass:ok:5 \
    live:CInitLive:pass:ok:3 \
    forget:CInitForget:NoForgottenPeer:violated \
    busydrop:CInitBusyDrop:DeliveredAckCompletes:violated \
    busydroplive:CInitBusyDropLive:temporal:ok:3 \
    uncounted:CInitUncounted:CountExact:violated \
    completedonly:CInitCompletedOnly:BacklogHolds:violated \
    earlypoll:CInitEarlyPoll:PollMeansQueued:violated \
    leak:CInitLeak:NoLeak:violated

# GitHub issue #1957: segments for a TCP connection that somebody holds. The
# violations take 13 steps and more, so they are TLC's to find.
check_model TcpBacklog Safety 4 \
    fixed:CInitFixed:pass:ok \
    norecheck:CInitNoRecheck:NothingStranded:ok \
    nosecondlook:CInitNoSecondLook:NothingStranded:ok \
    clearlate:CInitClearLate:NothingStranded:ok \
    noturncheck:CInitNoTurnCheck:NothingPutOff:ok \
    overtake:CInitOvertake:InOrder:ok

# GitHub issue #1957: when the TCP pump must run by itself. The control leaves
# the old time in place while the pump looks for the next one.
check_model TcpDue Safety 8 \
    fixed:CInitFixed:pass:ok \
    keepold:CInitKeepOld:NothingForgotten:violated:13

# GitHub issue #1957: a TCP connection from SYN to the last ACK, both ends.
check_model TcpConn Safety 4 \
    fixed:CInitFixed:pass:ok \
    live:CInitLive:pass:ok \
    noprobe:CInitNoProbe:deadlock:ok \
    finonce:CInitFinOnce:deadlock:ok \
    nowindow:CInitNoWindow:NoOverrun:violated:7 \
    gapfin:CInitGapFin:EofComplete:ok \
    ackspent:CInitAckSpent:temporal:ok \
    oldwindow:CInitOldWindow:NoOverrun:ok

# GitHub issue #1042: a pipe's wait and wake across two CPUs. Each unfixed
# variant sleeps beside what it waits for.
check_model PipeWait NoLostWakeup 10 \
    fixed:CInitFixed:pass:ok \
    unlocked:CInitUnlocked:NoLostWakeup:violated \
    norecheck:CInitNoRecheck:NoLostWakeup:violated \
    flaglost:CInitFlagLost:NoLostWakeup:violated \
    poll:CInitPoll:pass:ok \
    pollnorecheck:CInitPollNoRecheck:NoLostWakeup:violated

# GitHub issue #1481: ext2 lock release racing Blocked publication.
check_model Ext2KeyedWait NoLostWakeup 8 \
    fixed:CInitFixed:pass:ok \
    noearly:CInitNoEarly:NoLostWakeup:violated

# A scratch slot's release uses a wake hint, and later owners may overlap an
# outstanding notification. Keep both publication controls.
check_model SlotPoolWait NoLostWakeup 11 \
    fixed:CInitFixed:pass:ok:4 \
    noearly:CInitNoEarly:NoLostWakeup:violated \
    nohint:CInitNoHint:NoLostWakeup:violated

# GitHub issue #638 R2 (D8, D22): the adaptive TaskMutex spins only while
# its owner runs, else registers, publishes the hint and parks. nohint loses
# the wakeup; blindspin spins for a preempted owner on one CPU forever.
# flag* put the wake hint in the lock word (choice E1 (a)): flagnobit never
# sets the WAITERS bit and flagstore releases with a plain store that drops
# it. fallback spins when the park finds no ordinary stack (choice E2 (a)).
# nested (#1586) gives the holder a second lock whose release wakes the
# waiter under the shared owner tag; enteronwake takes that wake as the lock.
check_model TaskMutexAdaptive Safety 10 \
    fixed:CInitFixed:pass:ok \
    fixed2:CInitFixed2:pass:ok \
    nohint:CInitNoHint:NoLostWakeup:violated \
    blindspin:CInitBlindSpin:temporal:ok \
    flag:CInitFlag:pass:ok \
    flag2:CInitFlag2:pass:ok \
    fallback:CInitFallback:pass:ok \
    flagfallback:CInitFlagFallback:pass:ok \
    flagnobit:CInitFlagNoBit:NoLostWakeup:violated \
    flagstore:CInitFlagStore:NoLostWakeup:violated \
    nested:CInitNested:pass:ok \
    nested2:CInitNested2:pass:ok \
    enteronwake:CInitEnterOnWake:MutualExclusion:violated

# GitHub issue #1481: a position-guarded reader waits out ext2 mutation.
check_model Ext2ReaderAdmission Safety 6 \
    fixed:CInitFixed:pass:ok \
    norecheck:CInitNoRecheck:NoCancelledSleeper:violated \
    noarm:CInitNoArm:NoCancelledSleeper:violated

# GitHub issue #1647: a refused poll-mode ext2 reader on the CPU its drain
# writer is pinned to. spin is the WaitInterrupt answer that starves it.
check_model Ext2PollReader Safety 6 \
    fixed:CInitFixed:pass:ok \
    spin:CInitSpin:temporal:ok \
    preemptible:CInitPreemptible:pass:ok \
    spinpreemptible:CInitSpinPreemptible:pass:ok

# GitHub issue #1626: inode retirement with no task tries the ext2 mutation
# once and otherwise defers its batch to the retry queue; the idle pass
# reclaims it. noidlepass, with nothing to drain the queue, loses Reclaimed.
check_model Ext2DeferredReclaim Safety 8 \
    fixed:CInitFixed:pass:ok \
    noidlepass:CInitNoIdlePass:temporal:ok

# GitHub issue #667: a canonical-to-raw settings change racing a UART
# reader's Blocked publication.
check_model TerminalSettingsWake Safety 5 \
    fixed:CInitFixed:pass:ok \
    norecheck:CInitNoRecheck:NoLostWakeup:violated \
    unlocked:CInitUnlocked:NoLostWakeup:violated

# GitHub issue #1957 option (B) slice 1: the wait-queue primitive's
# register -> recheck -> sleep -> wake order. norecheck sleeps straight after
# registering, so a wake that ran before the entry existed is lost (TLC
# trace of 4 steps). Slice 2b: nosigrecheck publishes Blocked without
# asking for a pending signal, so a raise that found the poller Running is
# slept beside (NoSleepWithSignal).
check_model WaitQueue Safety 5 \
    fixed:CInitFixed:pass:ok \
    norecheck:CInitNoRecheck:NoLostWakeup:violated \
    nosigrecheck:CInitNoSigRecheck:NoSleepWithSignal:violated

# GitHub issue #2381: a wait on an epoll instance. lookfirst reads a record
# before the instance has its entry there, norecheck sleeps straight after
# registering, nonotify adds an item that is ready without a wake. The shortest
# loses its wake after 10 steps, which are TLC's to find.
check_model EpollWait Safety 5 \
    fixed:CInitFixed:pass:ok \
    lookfirst:CInitLookFirst:NoLostWakeup:ok \
    norecheck:CInitNoRecheck:NoLostWakeup:ok \
    nonotify:CInitNoNotify:NoLostWakeup:ok

# GitHub issue #1000: signal delivery decided in one place. Each unfixed
# variant is the kernel before one of the fixes that place holds together.
check_model SignalDelivery Safety 6 \
    fixed:CInitFixed:pass:ok \
    nowake:CInitNoWake:NoSleepWithSignal:violated \
    noirqdeliver:CInitNoIrqDeliver:NoMissedReturn:violated \
    noirqterm:CInitNoIrqTerm:NoMissedReturn:violated \
    restarttwice:CInitRestartTwice:RestartOnce:violated

# GitHub issue #993: scratch pools with more holders than cores. Each order
# but the kernel's deadlocks; a masked retry keeps the core its holder needs.
check_model SlotPool NoDeadlock 4 \
    fixed:CInitFixed:pass:ok \
    slotfirst:CInitSlotFirst:NoDeadlock:violated:16 \
    allslotfirst:CInitAllSlotFirst:NoDeadlock:violated:16 \
    innerouter:CInitInnerOuter:NoDeadlock:violated:16 \
    masked:CInitMasked:deadlock:ok \
    sleep:CInitSleep:pass:ok \
    sleeplockonly:CInitSleepLockOnly:deadlock:ok

# Three process roles and one parent root, with a completed reap on both
# clone outcomes. The weakened variant must reach actual root retirement.
check_model CloneParentWalk WalkRootLive 8 \
    fixed:CInitFixed:pass:ok \
    earlyleave:CInitEarlyLeave:WalkRootLive:violated

check_model RecordLifetime RecordInvariants 6 \
    fixed:CInitFixed:pass:ok \
    unfixed:CInitUnfixed:ReadsOnlyLiveRecords:violated \
    readerunlocked:CInitReaderUnlocked:ReadsOnlyLiveRecords:violated \
    execunlocked:CInitExecUnlocked:NoTornRead:violated \
    takeshared:CInitTakeShared:TeardownOnce:violated \
    takesharedfree:CInitTakeShared:FreesOnlyItsOwn:violated

check_model ParentLink Safety 6 \
    fixed:CInitFixed:pass:ok \
    split:CInitSplit:ChildNeverRoot:violated

check_model OrphanReap Safety 6 \
    fixed:CInitFixed:pass:ok \
    separatehold:CInitSeparateHold:NoStranded:violated \
    leaveblind:CInitLeaveBlind:NoStranded:violated

check_model ConsoleTx Safety 10 \
    fixed:CInitFixed:pass:ok \
    ring:CInitRing:ProgramOrder:violated \
    norecheck:CInitNoRecheck:NoLostWakeup:violated \
    nested:CInitNested:deadlock:ok \
    nopollwake:CInitNoPollWake:NoLostWakeup:violated \
    preemptible:CInitPreemptible:pass:ok \
    flowfixed:CInitFlowFixed:pass:ok:4 \
    flowstopdisabled:CInitFlowStopDisabled:pass:ok:4 \
    flowstartdisabled:CInitFlowStartDisabled:pass:ok:4 \
    flowbothdisabled:CInitFlowBothDisabled:pass:ok:4 \
    flownokick:CInitFlowNoKick:FlowNoStranded:violated:4 \
    flownofence:CInitFlowNoFence:FlowNoOvertake:violated:6 \
    flownocompact:CInitFlowNoCompact:FlowFenceExact:violated:6 \
    flowlatehint:CInitFlowLateHint:FlowHintCoversPending:violated:3 \
    flownorearm:CInitFlowNoRearm:FlowNoStranded:violated:8 \
    flowbadowner:CInitFlowBadOwner:FlowTerminalQuiet:violated:8 \
    flowpauseoff:CInitFlowPauseOff:FlowNoStranded:violated:6 \
    flowhintonly:CInitFlowHintOnly:temporal:ok:4

check_model CrashTraceSnapshot Coherent 13 \
    fixed:CInitFixed:pass:ok \
    no_commit:CInitNoCommit:Coherent:violated \
    no_generation:CInitNoGeneration:Coherent:violated

check_model ConsoleRoom Safety 8 \
    fixed:CInitFixed:pass:ok \
    nofence:CInitNoFence:NoFullStore:violated \
    noserial:CInitNoSerial:NoFullStore:violated \
    norefusalguard:CInitNoRefusalGuard:NoFullStore:violated \
    old:CInitOld:NoFullStore:violated

check_model ConsoleOwner Safety 8 \
    fixed:CInitFixed:pass:ok \
    blind:CInitBlind:TerminalStays:violated \
    nosticky:CInitNoSticky:TerminalStays:violated

# GitHub issue #925: the UART serve try-lock under 1-of-N delivery. Quiesces
# is TLC's; the edge variant also loses NoStranded, which Apalache checks.
check_model UartServe Safety 8 \
    fixed:CInitFixed:pass:ok \
    gated:CInitGated:pass:ok \
    edge:CInitEdge:NoStranded:violated

check_model FixedDmaOwnership Safety 5 \
    fixed:CInitFixed:pass:ok \
    unfixed:CInitUnfixed:Safety:violated \
    gemfixed:CInitGemFixed:pass:ok \
    gemtimeout:CInitGemTimeout:Safety:violated \
    gemfailedhalt:CInitGemFailedHalt:Safety:violated \
    gemreuse:CInitGemReuse:Safety:violated:8

check_model SharedRegionTransfer Safety 5 \
    fixed:CInitFixed:pass:ok \
    early:CInitEarly:Safety:violated:3 \
    foreign:CInitForeign:Safety:violated:5 \
    timeout:CInitTimeout:Safety:violated:4 \
    failedreset:CInitFailedReset:Safety:violated:6

check_model DmaCacheVisibility Safety 8 \
    fixed:CInitFixed:pass:ok \
    noprepare:CInitNoPrepare:DeviceDataKept:violated:5 \
    nofinish:CInitNoFinish:ReadsCurrent:violated:9 \
    earlyinvalidate:CInitEarlyInvalidate:ReadsCurrent:violated:10 \
    lateread:CInitLateRead:ReadsCurrent:violated:9 \
    localinvalidate:CInitLocalInvalidate:DeviceDataKept:violated:7 \
    unpublished:CInitUnpublished:DeviceDataKept:violated:5

check_model DmaTxReadBorrow Safety 7 \
    fixed:CInitFixed:pass:ok \
    writewhileposted:CInitWriteWhilePosted:DeviceReadsPosted:violated \
    noclean:CInitNoClean:DeviceReadsPosted:violated:4

check_model WorldStop NoUnstoppedRead 8 \
    fixed:CInitFixed:pass:ok \
    subset:CInitSubset:NoUnstoppedRead:violated \
    ungatedstart:CInitUngatedStart:NoUnstoppedRead:violated:10

# GitHub issues #2458 and #2373: ASIDs across a rollover with no core stopped,
# and one address space on two cores. Apalache checks Safety on every variant.
# nokeep breaks its OneNumber at 4 steps, and OwnNumbers, which TLC names,
# only at 8. Safety falls deeper than this length for livekeep
# (OwnTranslations, 8 steps) and twoholds (OneNumber, 5; the OwnTranslations
# that TLC names, 11).
check_model AsidRollover Safety 4 \
    fixed:CInitFixed:pass:ok \
    ends:CInitEnds:pass:ok \
    nokeep:CInitNoKeep:OwnNumbers:violated \
    livekeep:CInitLiveKeep:OwnTranslations:ok \
    atprepare:CInitAtPrepare:NoStop:violated \
    twoholds:CInitTwoHolds:OwnTranslations:ok \
    newnumber:CInitNewNumber:OneNumber:violated:6 \
    readbefore:CInitReadBefore:OneNumber:violated:6

# GitHub issue #2612: a call that asks an open file two questions while
# another thread closes and replaces its number. The longest control is at 4
# steps.
check_model FdCall Safety 6 \
    fixed:CInitFixed:pass:ok \
    perlookup:CInitPerLookup:OneFile:violated \
    pinlater:CInitPinLater:OneFile:violated \
    nohold:CInitNoHold:OneFile:violated \
    killkeeps:CInitKillKeeps:NoLeak:violated

# GitHub issue #2372: two threads touch, write, unmap and map one page. The
# bounds are the lengths of TLC's traces.
check_model SharedAddressSpace Safety 6 \
    fixed:CInitFixed:pass:ok \
    nolock:CInitNoLock:LastWriteOk:violated:8 \
    norecheck:CInitNoRecheck:MappedOk:violated:10 \
    freefirst:CInitFreeFirst:TlbOk:violated:7

# GitHub issue #2738: a TLB flush that other CPUs serve in an interrupt, as
# AMD64's, under cli masking: one place of the issue per control. The masked
# waits deadlock, which is TLC's to find. earlyfree's violation is 4 steps
# deep; the others run at 3 (5 took 17 to 53 s a variant).
check_model TlbShootdown Safety 3 \
    fixed:CInitFixed:pass:ok \
    localreap:CInitLocalReap:pass:ok \
    maskedfault:CInitMaskedFault:deadlock:ok \
    maskeddeliver:CInitMaskedDeliver:deadlock:ok \
    maskedgrow:CInitMaskedGrow:deadlock:ok \
    flushlocked:CInitFlushLocked:deadlock:ok \
    maskedreleaser:CInitMaskedReleaser:deadlock:ok \
    maskedreap:CInitMaskedReap:deadlock:ok \
    lockhandler:CInitLockHandler:deadlock:ok \
    loadedroot:CInitLoadedRoot:RootOk:violated \
    earlyfree:CInitEarlyFrame:TlbOk:violated:4 \
    earlystack:CInitEarlyStack:StackOk:violated

# GitHub issue #2738: a reaped process's kernel stack is listed where
# interrupts are masked and flushed where they are open. The stack's address
# is used again, so an early give back is a reuse under a stale TLB. The
# early variants are 5 and 7 steps deep; nodrain's liveness violation and the
# deadlocks are TLC's to find.
check_model StackRetire Safety 3 \
    fixed:CInitFixed:pass:ok \
    earlyreuse:CInitEarlyReuse:ReuseOk:violated:8 \
    earlyfree:CInitEarlyReuse:NoStale:violated:8 \
    maskeddrain:CInitMaskedDrain:deadlock:ok \
    drainlocked:CInitDrainLocked:deadlock:ok \
    maskedmapper:CInitMaskedMapper:deadlock:ok \
    nodrain:CInitNoDrain:temporal:ok

# GitHub issues #2373 and #2374: how the threads of a process end, and futex
# waits. The bounds are the lengths of TLC's traces.
check_model ThreadGroupExit Safety 6 \
    fixed:CInitFixed:pass:ok \
    noask:CInitNoAsk:MarkedOk:violated:8 \
    early:CInitEarly:Alone:violated:7 \
    norecheck:CInitNoRecheck:WakeOk:violated:10 \
    lost:CInitLost:LeftOk:violated:6
check_model Futex Safety 6 \
    fixed:CInitFixed:pass:ok \
    readfirst:CInitReadFirst:NoLostWake:violated:7 \
    noask:CInitNoAsk:NoLostWake:violated:6 \
    timeout:CInitTimeout:Counted:violated:10

# GitHub issue #641: the Busy/Partial retry, any initiator. Liveness is
# TLC's; Apalache's shallow run checks Safety, which only failstop breaks.
check_model WorldStopRetry Safety 4 \
    fixed:CInitFixed:pass:ok \
    failstop:CInitFailStop:Safety:violated \
    core0ack:CInitCore0Ack:temporal:ok \
    maskedbackoff:CInitMaskedBackoff:temporal:ok \
    holdlock:CInitHoldLock:temporal:ok \
    stuck:CInitStuck:temporal:ok \
    shortbudget:CInitShortBudget:temporal:ok \
    debugstop:CInitDebugStop:pass:ok \
    debuglocks:CInitDebugLocks:temporal:ok

# GitHub issue #720: RegionTransfer.tkb is the protocol declaration form of
# SharedRegionTransfer above. Its generated model must reproduce the fixed
# verdict and the early-publication control the faulty one. The foreign,
# timeout and failed-reset faults no longer compile (Protocol_decl's static
# rules; test/test_takibi.ml, "protocol-declarations").
for decl in "$MODELS"/protocols/*.tkb; do
    "$TAKIBI" "$decl" --generate tla "$GEN" || {
        echo "FAIL modelcheck: takibi --generate tla rejected $decl"
        exit 1
    }
done
# GitHub issue #778: a device protocol's model carries the cache. The
# generator always emits the cache step, so each fault control is the same
# declaration's model with one kind of step left out by the generator.
# GitHub issue #801: RxTransfer:refresh leaves out a snapshot observation's
# per-element invalidate.
# GitHub issue #2550: LiveTable:store and LiveRing:store leave out the clean of
# what the CPU writes while the device reads.
for control in TxTransfer:publish RxTransfer:publish RxTransfer:finish \
        RxTransfer:refresh LiveTable:store LiveRing:store; do
    "$TAKIBI" "$MODELS/protocols/${control%%:*}.tkb" --generate tla "$GEN" \
        --internal-tla-omit-cache "${control##*:}" || {
        echo "FAIL modelcheck: takibi --internal-tla-omit-cache rejected $control"
        exit 1
    }
done
for tla in "$GEN"/*.tla; do
    name="$(basename "$tla" .tla)"
    cp "$GEN/$name.cfg" "$GEN/${name}_generated.cfg"
done
MDIR="$GEN"
check_model RegionTransfer Safety 6 generated:CInit:pass:ok
check_model RegionTransferEarly Safety 6 generated:CInit:Safety:violated
check_model TxTransfer Safety 8 generated:CInit:pass:ok
check_model TxTransfer_omitpublish Safety 8 generated:CInit:Safety:violated
check_model RxTransfer Safety 8 generated:CInit:pass:ok
check_model RxTransfer_omitpublish Safety 8 generated:CInit:Safety:violated
check_model RxTransfer_omitfinish Safety 8 generated:CInit:Safety:violated
check_model RxTransfer_omitrefresh Safety 8 generated:CInit:Safety:violated
check_model PacketBuffer Safety 8 generated:CInit:pass:ok
check_model LiveTable Safety 8 generated:CInit:pass:ok
check_model LiveTable_omitstore Safety 8 generated:CInit:Safety:violated
check_model LiveRing Safety 8 generated:CInit:pass:ok
check_model LiveRing_omitstore Safety 8 generated:CInit:Safety:violated
MDIR="$MODELS"

# Run. A job's own exit status is not the verdict -- an unfixed variant is
# SUPPOSED to fail -- so every job is allowed to fail here and judged below.
job_receipt='
    log="$0"
    rm -f "$log.exit" || exit 1
    status=0
    "$@" >"$log" 2>&1 || status=$?
    printf "%s\n" "$status" >"$log.exit"
'
if [ "${MODELCHECK_MEMORY_ADMISSION:-0}" = 1 ]; then
    (cd "$MODELS" && python3 "$REPO_ROOT/scripts/model_memory_queue.py" "$QUEUE" "$JOBS" "$job_receipt" \
        --target "${MODELCHECK_MEMORY_TARGET:-70}" \
        --reserve-mib "${MODELCHECK_MEMORY_RESERVE_MIB:-6144}" \
        --idle-seconds "${MODELCHECK_MEMORY_IDLE_SECONDS:-60}")
else
    (cd "$MODELS" && xargs -P "$JOBS" -L 1 sh -c "$job_receipt" <"$QUEUE")
fi

failures=0
fail() { echo "FAIL modelcheck: $*"; failures=$((failures + 1)); }

# Unlike expected faulty model variants, a control group must exit zero.
# A stale PASS line or one printed before a later failure is not a verdict.
for log in "$TRACE_CONTROLS_LOG" "$RING_TRACE_CONTROLS_LOG"; do
    if [ -f "$log.exit" ] && [ "$(cat "$log.exit")" = 0 ] &&
            grep -q '^PASS' "$log"; then
        grep '^PASS' "$log"
    else
        [ ! -f "$log" ] || cat "$log"
        fail "the trace TLC controls (see $log and $log.exit)"
    fi
done

# Types: every Apalache check of a model must have passed Snowcat ("Your
# types are purrfect!") and gone on to its next pass.
for model in $(cut -d' ' -f1 "$EXPECT" | uniq); do
    for cfg in $(awk -v m="$model" '$1 == m { print $2 }' "$EXPECT"); do
        log="$OUT/$model-$cfg.apalache.log"
        grep -q "Your types are purrfect!" "$log" && grep -q "^PASS #2: " "$log" ||
            fail "$model $cfg: Apalache's type checker did not pass (see $log)"
    done
done

declare -A variants shortest longest
coverage_runs=()
while read -r model cfg tlc_expect apa_expect invariant length; do
    variants[$model]=$(( ${variants[$model]:-0} + 1 ))
    if [ -z "${shortest[$model]:-}" ] || [ "$length" -lt "${shortest[$model]}" ]; then
        shortest[$model]=$length
    fi
    if [ -z "${longest[$model]:-}" ] || [ "$length" -gt "${longest[$model]}" ]; then
        longest[$model]=$length
    fi
    log="$OUT/$model-$cfg.tlc.log"
    case "$tlc_expect" in
        pass) if grep -q "Model checking completed. No error has been found." "$log"; then
                  coverage_runs+=("$model:$cfg:$log")
              else
                  fail "$model $cfg: TLC found an error (see $log)"
              fi ;;
        deadlock) grep -q "Error: Deadlock reached." "$log" ||
                  fail "$model $cfg: TLC did not report the deadlock (see $log)" ;;
        temporal) grep -q "Error: Temporal properties were violated." "$log" &&
                  [ "$(grep -c '^PROPERTY' "$MODELS/${model}_$cfg.cfg")" = 1 ] ||
                  fail "$model $cfg: TLC did not report its one liveness property violated (see $log)" ;;
        *) grep -q "Invariant $tlc_expect is violated." "$log" ||
               fail "$model $cfg: TLC did not report $tlc_expect (see $log)" ;;
    esac
    log="$OUT/$model-$cfg.apalache.log"
    case "$apa_expect" in
        ok) grep -q "EXITCODE: OK" "$log" ||
                fail "$model $cfg: Apalache found an error (see $log)" ;;
        violated) grep -q "EXITCODE: ERROR (12)" "$log" ||
                fail "$model $cfg: Apalache did not report $invariant (see $log)" ;;
    esac
done <"$EXPECT"

# GitHub issue #802: a run that explored the whole state space must have
# taken every action of its spec, or have allow-listed the dead one with a
# reason; a model that passes because part of it never runs is a failure.
python3 "$REPO_ROOT/scripts/model_coverage.py" "$MODELS/coverage_allow.txt" \
    "${coverage_runs[@]}" || fail "an action of a passing TLC run is never taken (above)"
# The control: StackOwnership's two-process fixed run really leaves
# CloneReschedule untaken, so without the allow-list the same check must
# refuse it. A coverage check that stopped seeing dead actions fails here.
control_log="$OUT/coverage-control.log"
if python3 "$REPO_ROOT/scripts/model_coverage.py" /dev/null \
        "StackOwnership:fixed:$OUT/StackOwnership-fixed.tlc.log" >"$control_log" 2>&1 ||
        ! grep -q "action CloneReschedule (line [0-9]*) is never taken" "$control_log"; then
    fail "the coverage check accepted StackOwnership fixed's dead CloneReschedule without an allow-list entry (see $control_log)"
fi

[ "$failures" -eq 0 ] || exit 1
for model in $(cut -d' ' -f1 "$EXPECT" | uniq); do
    bounds=${shortest[$model]}
    [ "${longest[$model]}" = "$bounds" ] || bounds="$bounds-${longest[$model]}"
    echo "PASS modelcheck: $model -- ${variants[$model]} variant(s) each gave TLC's and Apalache's (length $bounds) expected verdict, types check"
done
