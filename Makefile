# -- Configuration ------------------------------------------------------------
# Parallel by default, overridable per-invocation: `make -j1 kernelcheck`
# forces serial execution back, e.g. when a build error needs to be read one
# recipe at a time. `-Oline` keeps completed recipe lines atomic at the
# terminal; interactive recipes must reconnect themselves to /dev/tty because
# their long-lived output is otherwise captured until the recipe exits.
# `-Otarget` remains unsuitable here: it hides all progress until a long
# recipe finishes.
## TAKIBI_JOBS: how many things run at once. Defaults to every core, which is
## right on a development host; override it where the cores are fewer than the
## work wants.
##
## What makes this a knob rather than a constant: every QEMU lane runs
## `-smp 2`, so N concurrent lanes ask for 2N guest vCPUs. GitHub issue #509
## measured that concurrency alone is not the trigger -- twelve concurrent
## lanes on a 24-core host all passed -- but CPU STARVATION is, and a starved
## guest stops mid-boot, always at `linux socket: listener ready port=8080`,
## and is then reported as an interactive-HTTPd lifecycle stall. Keeping
## 2 * jobs at or under the core count avoids that condition rather than
## discovering it. QEMU lanes are additionally capped by the host-wide vCPU
## budget in scripts/vcpu_lease.sh, so TAKIBI_JOBS now sizes builds.
TAKIBI_JOBS ?= $(shell nproc)
ifeq ($(MAKELEVEL),0)
MAKEFLAGS += -j$(TAKIBI_JOBS)
endif
MAKEFLAGS += -Oline --no-print-directory

# GitHub issue #1433: the QEMU lanes of one top-level make are one chain and
# may run at once; a guest of another chain in this worktree is refused
# (scripts/qemu_lane_owner.sh). The top-level make names the chain by its
# own PID (the $(shell)'s parent), and every sub-make inherits it.
ifndef TAKIBI_LANE_ROOT_PID
TAKIBI_LANE_ROOT_PID := $(shell echo $$PPID)
endif
export TAKIBI_LANE_ROOT_PID

# GitHub issue #1223: a recipe that fails deletes the target it was writing.
# Several object recipes run checks after the compile (the ext2 mutation
# guard, the unused-coverage and raw-deref ratchets); without this a failed
# check left the object behind, and the next make found it up to date and
# skipped the check. scripts/slowcheck_make_delete_on_error.py is the control.
.DELETE_ON_ERROR:

# GitHub issue #1854: a top-level make outside an aggregate keeps the same
# per-lane receipts an allcheck does (scripts/lane_timing.sh: wall time and
# CPU per lane, vCPU-lease and land-lock waits), appended per worktree under
# _build/worker-lane-timing, so a worker's gate rounds can be measured.
# allcheck and cicheck* export their own run directory over this one.
# scripts/summarize_worker_lanes.py reads it.
WORKER_LANE_TIMING_DIR := $(CURDIR)/_build/worker-lane-timing
ifeq ($(MAKELEVEL),0)
ifeq ($(TAKIBI_LANE_TIMING_DIR),)
export TAKIBI_LANE_TIMING_DIR := $(WORKER_LANE_TIMING_DIR)
# Step 2 of #1854: the same worker make may reuse an overlay buildcheck's
# PASS recorded for byte-identical inputs (scripts/overlay_pass_cache.py).
# allcheck and cicheck* export TAKIBI_PASS_CACHE=0, so a land never reuses.
export TAKIBI_PASS_CACHE := 1
endif
endif

# Invoke the built binary directly rather than "dune exec takibi --": dune
# exec re-checks/re-locks the workspace on every call, which serializes
# concurrent invocations under `make -j`. Every .o rule below depends on
# $(TAKIBI) itself (a REAL prerequisite, not order-only -- see its own
# rule further down for why), so the binary is always fresh before any
# of these run, AND a genuine compiler change correctly invalidates every
# kernel object that was already built with an older compiler.
TAKIBI  := _build/default/bin/main.exe
# GitHub issue #854 (maintainer decision 2026-10-22, option B): a land's own
# unleased CPU work -- compiles, dune, model checks, slowcheck -- oversubscribed
# the host and starved the QEMU guests' lock-step boot probes past their
# no-progress budgets. Every such recipe runs under this, so the QEMU lanes,
# left at normal priority, win the CPU when both want it.
# scripts/check_nice_heavy.py holds every heavy recipe to it.
NICE_HEAVY := nice -n 10
LLVM_MC      := llvm-mc-20
LLD          := ld.lld-20
LLVM_OBJCOPY := llvm-objcopy-20

# -- This file covers kernel/ + the compiler only ------------------------------
# All new implementation and maintenance work happens under `kernel/` (see
# AGENTS.md's "Maintenance Scope: kernel/ Only"), so its targets stay in this
# top-level Makefile where they are the obvious, hard-to-miss default.

# -- Targets ------------------------------------------------------------------
.PHONY: _kernelcheck-qemu-main _kernelcheck-qemu-fdt-multibank _kernelcheck-qemu-ash _kernelcheck-shell-qemu _kernelcheck-qemu-debug-main _kernelcheck-qemu-debug-repeat _kernelcheck-qemu-debug-ash _kernelcheck-oops-qemu _kernelcheck-ddb-qemu _kernelcheck-stack-overflow-qemu _kernelcheck-alloc-rollback-qemu _kernelcheck-uart-wake-qemu _kernelcheck-affinity-gdb-qemu _kernelcheck-race-window-qemu _kernelcheck-race-window-635-qemu _kernelcheck-rpi5_kernelcheck-ddb-rpi5-software build test coverage kernelbuild kernelcheck kernelbuild-rpi5 kernelbuild-qemu kernelbuild-qemu-debug kernelcheck-rpi5 kernelcheck-ddb-rpi5-software kernelcheck-qemu kernelcheck-qemu-main kernelcheck-qemu-fdt-multibank kernelcheck-qemu-ash kernelcheck-shell-qemu kernelcheck-qemu-debug kernelcheck-qemu-debug-main kernelcheck-qemu-debug-repeat kernelcheck-qemu-debug-ash kernelcheck-oops-qemu kernelcheck-ddb-qemu kernelcheck-alloc-rollback-qemu kernelcheck-uart-wake-qemu kernelcheck-affinity-gdb-qemu kernelcheck-race-window-qemu kernelcheck-race-window-635-qemu kernelcheck-repeatkernelsh-qemu kernelsh-rpi5 lease-status profile-kernel-workload-chart langcheck slowcheck linuxbuild linuxcheck clean FORCE

.DEFAULT_GOAL := build

## Per-clone Git settings (scripts/setup_clone.sh) are applied on every make
## invocation, at parse time so no target can skip them. CI runners set CI and
## neither need nor keep them. `make setup` runs the same script explicitly.
ifeq ($(CI),)
$(shell ./scripts/setup_clone.sh)
endif

.PHONY: setup
setup:
	./scripts/setup_clone.sh

## build: build only the OCaml compiler (dune)
build: $(TAKIBI)

# $(TAKIBI) is the actual compiler binary dune produces. FORCE has no
# recipe and is always considered out of date, so this rule's recipe
# (dune build) runs on every `make` invocation that reaches it -- but
# dune's own incremental/content-addressed build only updates main.exe's
# mtime when the compiled output genuinely changes (confirmed
# empirically: repeated no-op builds, and even a comment-only source
# edit, leave the mtime untouched; a real code change updates it). Every
# kernel object rule below lists $(TAKIBI) as a REAL (not order-only)
# prerequisite, so a genuine compiler change correctly makes every kernel
# object look stale and get recompiled, with no separate `make clean` step
# required (see AGENTS.md's "History: order-only `| build`" entry).
# This must stay the ONLY rule in the repo that invokes `dune build`, so a
# second, independent invocation racing this one under `make -j` can't
# reintroduce the "Unexpected contents of build directory global lock
# file" corruption already hit once before (`test: build` below reaches
# `dune build` exclusively through this one target too).
.PHONY: FORCE
FORCE:

# GitHub issue #673: two `dune build` invocations started together from
# separate make processes (lanes run side by side) left one waiting on Dune's
# own build lock for good. Every dune invocation here takes this lock first,
# so they run one at a time instead.
DUNE_INVOCATION_LOCK := _build/.takibi-dune-invocation.lock
export DUNE_INVOCATION_LOCK

# A worker's worktree lives under .claude/worktrees/ of the main checkout, and
# dune takes the outermost dune-project as its root, so without this a
# worktree's `make` would build the main checkout instead (issues #753, #760).
# `override :=`, not `?=`: a DUNE_ROOT inherited from the environment -- a
# shell or make that ran in the main checkout first -- would otherwise point
# this tree's build at the other tree's _build. scripts/check_dune_root.py
# holds this line and every other dune call to pinning the root.
override DUNE_ROOT := $(CURDIR)
export DUNE_ROOT

ifneq ($(TAKIBI_KERNEL_BUILD_LOCK_HELD)$(TAKIBI_LINUX_BUILD_LOCK_HELD),)
# The public locked targets depend on `build` before entering their recursive
# Make. The inner graph must reuse that completed compiler: invoking Dune from
# a second Make process would recreate the cross-invocation Dune lock race the
# top of this file deliberately prevents.
$(TAKIBI):
else
$(TAKIBI): FORCE
	@mkdir -p _build
	@# dune touches _build/.lock at its workspace root on every run; a lock
	@# no newer than this stamp means this dune built another tree (#760).
	$(NICE_HEAVY) flock $(DUNE_INVOCATION_LOCK) sh -c 'touch _build/.takibi-dune-start; dune build || exit $$?; \
		test _build/.lock -nt _build/.takibi-dune-start || { echo "FAIL dune-root: dune did not touch $(CURDIR)/_build/.lock; it built another workspace root (#760)" >&2; exit 1; }'
endif

## test: run the ordered unit tests, then one reproducible shuffled pass
# Depends on `build` (not just order-only) so "dune test" never runs
# concurrently with "dune build": dune's build-directory lock file is not
# safe against two concurrent dune invocations racing to create it
# (observed: "Unexpected contents of build directory global lock file").
# ALCOTEST_COMPACT=1 collapses each passing test to a single '.' instead of
# a full "[OK] suite N description..." line -- with 1100+ tests, the
# uncompacted form buried real failures in thousands of lines of routine
# pass output.
#
# Routed through scripts/list_dune_test_failures.sh, not a bare `dune
# test`, because Alcotest's own terminal reporter prints only the FIRST
# failing case's detail box when several fail in one run -- discovered
# investigating issue #325 (33 real failures, one ever visible), and
# rediscovered the hard way again in the #344 session despite this script
# already existing, which is why `make test` calls it automatically now
# instead of leaving that up to whoever remembers. The script re-derives
# every failure's detail by grepping dune's own per-test `.output` log
# files (`--force`'d fresh on every run so a stale log is never mistaken
# for a current one) and still exits 0/1 like a bare `dune test` would, so
# nothing downstream that depends on `test`'s exit code changes. The second
# invocation uses issue #331's original reproducer seed: it interleaves all
# Alcotest groups deterministically, prints the seed, and keeps each case's
# original group/name in its shuffled display name. The ordered pass remains
# first so its stable native Alcotest paths remain available for diagnosis.
test: build
	@bash scripts/lane_timing.sh begin test
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" $(NICE_HEAVY) env ALCOTEST_COMPACT=1 bash scripts/list_dune_test_failures.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" $(NICE_HEAVY) env ALCOTEST_COMPACT=1 SHUFFLE_TESTS=877156326 bash scripts/list_dune_test_failures.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" $(NICE_HEAVY) bash -c '$(RISCV32_FIXTURES_CHECK)'
	@bash scripts/lane_timing.sh end test 0

## coverage: instrument the OCaml compiler library, run its Alcotest suite,
## and produce both a terminal summary and browsable HTML. bisect_ppx_ng is
## the OCaml-5.4-compatible fork; the original bisect_ppx 2.8.3 package is
## constrained to ppxlib < 0.36 and cannot resolve in this toolchain.
coverage:
	@mkdir -p _build/coverage
	@find _build/coverage -type f -name '*.coverage' -delete
	@BISECT_FILE="$(CURDIR)/_build/coverage/bisect" ALCOTEST_COMPACT=1 \
		$(NICE_HEAVY) dune runtest --force --instrument-with bisect_ppx_ng
	@bisect-ppx-report summary --coverage-path _build/coverage --per-file --expect lib/
	@bisect-ppx-report html --coverage-path _build/coverage --expect lib/ \
		--tree --title 'Takibi compiler coverage' -o _build/coverage/html
	@echo "HTML report: $(CURDIR)/_build/coverage/html/index.html"

## langcheck: verify that all source files contain only ASCII characters.
## Repo-wide (kernel/, linux_user/, the compiler itself).
.PHONY: unused-function-control
unused-function-control: build
	@$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) test/fixtures/unused_function_positive.tkb \
		--external-entry main -o /tmp/takibi-unused-positive.o
	@status=0; output=`$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) test/fixtures/unused_function_negative.tkb \
		--external-entry main -o /tmp/takibi-unused-negative.o 2>&1` || status=$$?; \
	if [ $$status -eq 0 ]; then echo "FAIL unused-function-control: negative build succeeded" >&2; exit 1; fi; \
	case "$$output" in *"unused function 'stale_helper': no reachable caller or declared entry point"*) ;; \
	*) echo "FAIL unused-function-control: expected diagnostic not found" >&2; echo "$$output" >&2; exit 1;; esac; \
	echo "PASS unused-function-control: positive build succeeded and negative build failed for stale_helper"

## --forbid-unsafe lives in bin/main.ml, outside what Alcotest's in-process
## inference reaches, so it is checked here: the fixture builds without the
## flag and is refused with it, naming the function.
.PHONY: forbid-unsafe-control
forbid-unsafe-control: build
	@$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) test/fixtures/forbid_unsafe_negative.tkb \
		--internal-allow-unused -o /tmp/takibi-forbid-unsafe-positive.o
	@status=0; output=`$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) test/fixtures/forbid_unsafe_negative.tkb \
		--forbid-unsafe --internal-allow-unused \
		-o /tmp/takibi-forbid-unsafe-negative.o 2>&1` || status=$$?; \
	if [ $$status -eq 0 ]; then echo "FAIL forbid-unsafe-control: negative build succeeded" >&2; exit 1; fi; \
	case "$$output" in *"--forbid-unsafe: function 'raw_byte' reaches unsafe code"*) ;; \
	*) echo "FAIL forbid-unsafe-control: expected diagnostic not found" >&2; echo "$$output" >&2; exit 1;; esac; \
	echo "PASS forbid-unsafe-control: the build without the flag succeeded and --forbid-unsafe refused raw_byte"

## GitHub issue #488: the pool's payload accessor must keep returning a
## pointer TIED to the liveness proof. Untying it removes compile errors
## rather than adding them, so the kernel building is not evidence that the
## tie survives -- this is.
.PHONY: pool-liveness-control
POOL_CONTROL_SRCS = $(LINUX_USER_DIR)/common_linux/uart.tkb \
	$(LINUX_USER_DIR)/common_linux/print.tkb \
	$(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb \
	kernel/lib/spinlock.tkb kernel/lib/mutex.tkb \
	$(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
pool-liveness-control: build
	@$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) $(POOL_CONTROL_SRCS) test/fixtures/pool_liveness_positive.tkb \
		--internal-allow-unused -o /tmp/takibi-pool-positive.o
	@status=0; output=`$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) $(POOL_CONTROL_SRCS) \
		test/fixtures/pool_liveness_negative.tkb \
		--internal-allow-unused -o /tmp/takibi-pool-negative.o 2>&1` || status=$$?; \
	if [ $$status -eq 0 ]; then echo "FAIL pool-liveness-control: a payload pointer escaped its proof and the build succeeded" >&2; exit 1; fi; \
	case "$$output" in *"authority-derived pointer 'payload' cannot be returned"*) ;; \
	*) echo "FAIL pool-liveness-control: expected diagnostic not found" >&2; echo "$$output" >&2; exit 1;; esac; \
	echo "PASS pool-liveness-control: the payload pointer cannot outlive its liveness proof"

## The defect catalog in docs/wont-compile/ transcribes a program and the
## diagnostic it draws. Both are copies, and a regression that stopped
## rejecting one of them would leave every entry rendering exactly as before
## -- the catalog is what the project shows someone who does not yet believe
## the claim, so a stale one is expensive. check_wont_compile_catalog.py
## covers what can be read from tracked files; this runs the samples.
.PHONY: wont-compile-control
wont-compile-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_wont_compile_samples.py $(TAKIBI)

.PHONY: asid-boot-config-control
asid-boot-config-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_asid_boot_config.py api $(TAKIBI)

# GitHub issue #2209: an arch operation states what neutral code declares.
.PHONY: arch-interface-control
arch-interface-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_arch_interface.py $(TAKIBI)

.PHONY: regions-flag-control
regions-flag-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_regions_flag.py $(TAKIBI)

.PHONY: effect-matrix-control
effect-matrix-control: build
	@tmp=`mktemp`; trap 'rm -f "$$tmp"' EXIT; \
	$(NICE_HEAVY) $(TAKIBI) --generate effects > "$$tmp"; \
	if ! cmp -s EFFECTS.md "$$tmp"; then \
		echo "FAIL effect-matrix-control: EFFECTS.md is stale; regenerate with $(TAKIBI) --generate effects" >&2; \
		diff -u EFFECTS.md "$$tmp" >&2 || true; exit 1; \
	fi; \
	echo "PASS effect-matrix-control: EFFECTS.md matches compiler effect rules"

# GitHub issues #1003 and #1027 step 1: WORDS.md (every compiler-owned word)
# and CLI.md (every compiler flag) are generated and tracked, so adding a
# keyword, builtin or flag is a visible diff, as adding an effect row is a
# diff of EFFECTS.md.
.PHONY: language-words-control
language-words-control: build
	@tmp=`mktemp`; trap 'rm -f "$$tmp"' EXIT; \
	$(NICE_HEAVY) $(TAKIBI) --generate words > "$$tmp"; \
	if ! cmp -s WORDS.md "$$tmp"; then \
		echo "FAIL language-words-control: WORDS.md is stale; regenerate with $(TAKIBI) --generate words > WORDS.md" >&2; \
		diff -u WORDS.md "$$tmp" >&2 || true; exit 1; \
	fi; \
	echo "PASS language-words-control: WORDS.md matches lib/language_words.ml"

.PHONY: declaration-rules-control
declaration-rules-control: build
	@tmp=`mktemp`; trap 'rm -f "$$tmp"' EXIT; \
	$(NICE_HEAVY) $(TAKIBI) --generate declarations > "$$tmp"; \
	if ! cmp -s DECLARATIONS.md "$$tmp"; then \
		echo "FAIL declaration-rules-control: DECLARATIONS.md is stale; regenerate with $(TAKIBI) --generate declarations > DECLARATIONS.md" >&2; \
		diff -u DECLARATIONS.md "$$tmp" >&2 || true; exit 1; \
	fi; \
	echo "PASS declaration-rules-control: DECLARATIONS.md matches lib/declaration_rules.ml"

.PHONY: cli-flags-control
cli-flags-control: build
	@tmp=`mktemp`; trap 'rm -f "$$tmp"' EXIT; \
	$(NICE_HEAVY) $(TAKIBI) --generate cli > "$$tmp"; \
	if ! cmp -s CLI.md "$$tmp"; then \
		echo "FAIL cli-flags-control: CLI.md is stale; regenerate with $(TAKIBI) --generate cli > CLI.md" >&2; \
		diff -u CLI.md "$$tmp" >&2 || true; exit 1; \
	fi; \
	echo "PASS cli-flags-control: CLI.md matches the flag table in bin/main.ml"

# GitHub issue #2450: the catch-all arms and dropped types in the matches of
# lib/, read from the .cmt files that `build` writes. Under one second.
.PHONY: compiler-matches-check
compiler-matches-check: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_compiler_matches.py

# GitHub issue #526: the fast gate's membership rule, expressed as a number.
# The slowest legitimate member measured about 0.8s standalone
# (check_process_running_mints_controls.py, 2026-10-17, after #808 moved the
# members that wait on child processes to slowcheck_*); this sits far above it
# so only a gross violation is caught, which is the deliberate limit. It is
# not an estimate to be raised when something gets slower -- a member that
# cannot finish inside it has changed category and belongs in `slowcheck`.
CHECK_TIMEOUT_SECONDS    := 10
# GitHub issue #823: each member's own CPU time (user + system), which unlike
# wall time does not grow with host load. Slowest legitimate member about
# 0.9 s (2026-10-19); the #823 offender used 2.7 s. Same membership rule.
CHECK_CPU_BUDGET_MS      := 2000
# #823 reopened: CPU time inflated about 3x under allcheck load, so a member
# over CHECK_CPU_BUDGET_MS fails only when it is also over this many
# scripts/cpu_reference.py runs (about 115 ms each quiet, so about 2.1 s)
# measured right after it under the same load.
CHECK_CPU_BUDGET_REFS    := 18

# GitHub issue #1655: a readable listing of docs/defects.tsv, on demand and
# never committed. Filters: DEFECTS_ARGS='--since D --class C --found-by F
# --issue N --reviewed-only'.
DEFECTS_ARGS ?=
.PHONY: defects-md
defects-md:
	python3 scripts/check_defect_ledger.py --list _build/defects.md $(DEFECTS_ARGS)

# GitHub issue #526: the fast gate. Its members are discovered by glob --
# every scripts/check_* -- so adding one is adding a file, and the seventh
# author no longer copies the sixth's hand-written line. Each runs under
# CHECK_TIMEOUT_SECONDS, which is what makes "the fast gate is for checks
# that read tracked files" a mechanism instead of a sentence: a member that
# waits is killed and this lane goes red.
langcheck: diagnostic-event-ids-check asid-boot-config-control unused-function-control forbid-unsafe-control effect-matrix-control language-words-control declaration-rules-control cli-flags-control arch-interface-control ir-coverage-control pool-liveness-control wont-compile-control regions-flag-control range-obligation-compile-control compiler-matches-check riscv32-compile-check amd64-compile-check hardware-lock-check fb-contract-compile riscv32-kernel-soc-fb-compile riscv32-roots-compile amd64-entry-image
	@bash scripts/lane_timing.sh begin langcheck
	@bash scripts/run_check_lane.sh check $(CHECK_TIMEOUT_SECONDS) $(CHECK_CPU_BUDGET_MS) $(CHECK_CPU_BUDGET_REFS)
# Preserve the source scan in this checkout, including its Git metadata.
# Exclude only the nested worker checkouts along with the build directories.
# Grep exit 1 means no match. A read or traversal error fails the gate.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash -c ' \
		echo "Checking for non-ASCII characters in source files..."; \
		scan_ascii() { \
		    if LC_ALL=C grep -HnPI "[^\x00-\x7F]" -- "$$@"; then \
		        echo "ERROR: non-ASCII characters found (see above)"; return 1; \
		    else \
		        status=$$?; \
		        if [ "$$status" -ne 1 ]; then \
		            echo "ERROR: could not read source files for ASCII check" >&2; return "$$status"; \
		        fi; \
		    fi; \
		}; \
		export -f scan_ascii; \
		find . -type d \( -name _build -o -name _opam -o -path ./.claude/worktrees \) -prune -o \
		    -type f \( -name "*.ml" -o -name "*.mll" -o -name "*.mly" \
		        -o -name "*.tkb" -o -name "*.S" -o -name "*.md" \
		        -o -name "*.sh" -o -name "*.ld" -o -name "*.py" \
		        -o -name "*.yml" -o -name "*.yaml" \) \
		    -exec bash -c "scan_ascii \"\$$@\"" scan-ascii {} + || exit 1; \
		scan_ascii Makefile || exit 1; \
		echo "OK: all files are ASCII-clean" \
	'
	@bash scripts/lane_timing.sh end langcheck 0

# The slow lane: the members that must wait, and the reason the fast gate can
# be fast. Kept out of langcheck deliberately -- a control that drives a pty,
# a lease or a socket has no business gating a compile -- and run by every
# aggregate below, so nothing is lost by moving it here.
.PHONY: slowcheck
WORKER_LAND_WAIT = bash -c '. scripts/vcpu_lease.sh; resource_lease_worker_land_wait "$$1"' land-wait $@
# GitHub issue #1879: the land wait runs after `begin`, so the receipt's
# land_wait field (lane_timing.sh end) and the worker summary charge it to
# this run; the budget sums CPU, which a blocked flock does not add to.
slowcheck:
	@bash scripts/lane_timing.sh begin slowcheck
	@$(WORKER_LAND_WAIT)
	@$(NICE_HEAVY) bash scripts/run_check_lane.sh slowcheck
	@bash scripts/lane_timing.sh end slowcheck 0

## prune-worktrees: remove finished worker worktrees under .claude/worktrees
## whose branch is fully in origin/main, whose tree has no tracked changes,
## and that no process uses (GitHub issue #1165). Coordinator-run only, after
## a worker reports done and its work landed; WORKTREES="a b" limits it.
## ALL=1, to free disk space, also removes clean worktrees whose work has not
## landed and keeps their branches; IDLE=<hours> (default 2) and KEEP="a b"
## keep trees back.
.PHONY: prune-worktrees
prune-worktrees:
	@python3 scripts/prune_worktrees.py $(if $(ALL),--all) $(if $(IDLE),--idle-hours $(IDLE)) $(if $(KEEP),--keep "$(KEEP)") $(WORKTREES)

# -- linux_user/ (host-native Linux/AMD64 environment-independent tests) -----
# See AGENTS.md's "Where Should a New Test Go?": this directory holds
# compiled-AND-EXECUTED integration tests whose pass/fail does not depend on
# real hardware timing, interrupts, cache behavior, or concurrency -- if it
# would, the test belongs under kernel/ hardware testing instead, however
# inconvenient that is, not here for convenience. Compiled for this host's
# own x86_64 architecture and run natively, no QEMU or real hardware needed,
# so these stay part of the always-on `kernel/` + compiler surface (see the
# section comment above "-- This file covers kernel/ + the compiler only").
LINUX_AMD64_TARGET      := x86_64-pc-linux-gnu
LINUX_USER_DIR           := linux_user
LINUX_UNUSED_CHECK       := --external-entry main
# GitHub issue #540: a function nothing reads is a build error. Assembly
# reaches KERNEL_ASM_ENTRIES by name, which the compiler cannot see;
# scripts/buildcheck_kernel_asm_entries.py keeps that list equal to the set the
# kernel .S files name. GDB calls KERNEL_DEBUGGER_ENTRIES by name: the oops
# lane's trace report, and kernel/MEMORY_MAP.md's page-owner lookup.
#
# Every kernel file a target compiles is checked on that target, except the
# files named below, and scripts/buildcheck_kernel_unused_coverage.py fails
# the build when a compiled file is in neither kind of list. The files QEMU
# links only so the program resolves -- rpi5/pcie.tkb, the USB drivers and
# the block cache -- and the address mint drivers/dma_address.tkb, whose
# firmware functions only RPi5 calls, are checked on RPi5, as is
# drivers/rp1_dma_address.tkb, which QEMU does not compile. The page
# allocator's QEMU-only discontiguous probe and virtio block capacity keep
# page.tkb and virtio_blk.tkb on QEMU's list.
#
# KERNEL_UNUSED_EXEMPT, with the reason each is not checked:
# - arch/arm64/kernel/el0_{getcpu,read,clock,affinity,termios}.tkb: syscall contracts compiled and
#   reached by the standalone EL0 fixtures, not the production kernel closure;
# - boot/fdt.tkb: each platform uses its own DTB lookups, and linux_user/fdt
#   drives the whole parser;
# - drivers/block/memory.tkb: each platform picks one of its two block
#   devices;
# - lib/lz4.tkb: a general codec; the kernel decodes only, and
#   linux_user/lz4 drives the encoder (#1218);
# - lib/wait_queue.tkb: the #1957 wait-queue primitive, with no kernel
#   caller until a wake source adopts it; linux_user/wait_queue drives it;
# - drivers/pci/, lib/device_mmio.tkb and arch/amd64/: the #2701 PCI, MSI and
#   I/O APIC code. The AMD64 boot image calls part of the PCI files and none of
#   the I/O APIC or interrupt line ones; linux_user/pci and linux_user/ioapic
#   drive the whole;
# - arch/amd64/kernel/irq_line.tkb: the #2763 line operations, driven by
#   linux_user/virtio_pci;
# - drivers/virtio_pci_transport.tkb: the #2673 virtio-pci transport, with no
#   kernel caller until the x86 boot (#2671); linux_user/virtio_pci drives it,
#   and drivers/virtio_pci_capability.tkb under it, with the block and network
#   drivers;
# - lib/freelist.tkb: generic API the slotmap generics call, driven whole by
#   linux_user;
# - lib/task_mutex.tkb: linux_user/spinlock drives init and is_held, which
#   the kernel's static instances never need;
# - platform/rpi5/usb_xhci.tkb: keeps the FatFs-shaped disk_* API its
#   comments describe.
# The invariant-stop fixture has its own --check-unused-file invocation.
# KERNEL_UNUSED_NO_FUNCTIONS holds files the flag rejects outright, because
# they define no Takibi function (_extern.tkb files are skipped by name). The
# same script refuses a listed file that defines one (#2810).
KERNEL_ASM_ENTRIES := main kernel_secondary_main \
	el1_exception_evidence_from_frame kernel_invariant_evidence kernel_mmu_init \
	kernel_mmu_init_secondary kernel_idle_exit_reenter \
	kernel_idle_yield_reenter kernel_idle_block_reenter \
	kernel_idle_tick_reenter kernel_idle_boot_reenter \
	kernel_syscall_init_exit \
	kernel_syscall_block_return \
	kernel_syscall_clone_child_return kernel_syscall_clone_parent_return \
	kernel_syscall_dispatch kernel_syscall_resume_return \
	kernel_process_handle_el0_data_abort kernel_el0_fault_dispatch
KERNEL_DEBUGGER_ENTRIES := kernel_process_trace_report page_owner_description
# GitHub issue #786: every kernel link removes the sections nothing reaches
# (the compiler emits one section per function and data object under
# the default one section per function). The roots are the entry symbol, the KEEP() sections
# of the linker scripts (.text.boot, .text.vectors), and what those reach
# through relocations -- which covers KERNEL_ASM_ENTRIES, since assembly
# names them in relocated instructions. The debugger entries are called by
# name from GDB and nothing in the image refers to them, so they are rooted
# here. The production images also keep the list of removed sections next
# to the ELF (<elf>.gc-sections), the reviewable inventory of what was
# compiled but is unreachable.
KERNEL_LDFLAGS := --gc-sections $(addprefix --undefined=,$(KERNEL_DEBUGGER_ENTRIES))
KERNEL_GC_LIST = --print-gc-sections > $@.gc-sections
# The DMA and GEM fixtures have their own --check-unused-file invocations and are
# absent from both production closures. The production roots (GitHub issue
# #1630) are compiled only into the production images, which run no unused
# check: production files keep functions only the test root calls.
# kernel/lib/private_syscall.tkb (#1726) holds constants only, which the
# unused check does not read. kernel/mm/device_window.tkb (#1563): no arm64
# platform has a device window; kernel/drivers/video/fbdev.tkb, on riscv32,
# makes the one there is. kernel/arch/amd64/mm/phys_map.tkb (GitHub issue
# #2803) has the two conversions every architecture has, and the AMD64 boot
# image makes the direct map and reads nothing through it. The boot image takes a
# few functions of kernel/arch/amd64/mm/table.tkb, mm/user_root.tkb and
# kernel/syscall.tkb to publish the kernel's top table and run under a process
# root (GitHub issue #2803); test/amd64_entry_image and
# linux_user/amd64_tables drive the rest, until kernel/mm is linked. The same
# holds for mm/user_pte.tkb, which table.tkb names for its leaf type (#2828).
KERNEL_UNUSED_EXEMPT := \
	kernel/mm/device_window.tkb \
	kernel/lib/private_syscall.tkb \
	kernel/init/production.tkb \
	kernel/init/production_workload.tkb \
	kernel/platform/qemu/production.tkb \
	kernel/platform/rpi5/production.tkb \
	kernel/arch/arm64/kernel/el0_termios.tkb \
	kernel/arch/arm64/kernel/el0_clock.tkb \
	kernel/arch/arm64/kernel/el0_affinity.tkb \
	kernel/arch/arm64/kernel/el0_getcpu.tkb \
	kernel/arch/arm64/kernel/el0_read.tkb \
	kernel/lib/lz4.tkb \
	kernel/lib/wait_queue.tkb \
	kernel/lib/device_mmio.tkb \
	kernel/drivers/pci/pci.tkb \
	kernel/drivers/pci/pci_message.tkb \
	kernel/drivers/pci/pci_msi.tkb \
	kernel/drivers/virtio_pci_transport.tkb \
	kernel/arch/amd64/kernel/virtio_bus.tkb \
	kernel/arch/amd64/kernel/ioapic.tkb \
	kernel/arch/amd64/kernel/ioapic_registers.tkb \
	kernel/arch/amd64/kernel/irq_line.tkb \
	kernel/arch/amd64/kernel/irq_line_id.tkb \
	kernel/arch/amd64/kernel/msi_message.tkb \
	kernel/arch/amd64/mm/phys_map.tkb \
	kernel/arch/amd64/mm/table.tkb \
	kernel/arch/amd64/mm/user_root.tkb \
	kernel/arch/amd64/mm/user_pte.tkb \
	kernel/arch/amd64/kernel/syscall.tkb \
	kernel/tests/rpi5/gem_tx/fixture.tkb \
	kernel/tests/rpi5/gem_tx/irq_fixture.tkb \
	kernel/tests/qemu/invariant_stop/fixture.tkb \
	kernel/tests/qemu/dma/virtio_blk_fixture.tkb \
	kernel/boot/fdt.tkb \
	kernel/drivers/block/memory.tkb \
	kernel/drivers/block/device_lock.tkb \
	kernel/drivers/block/block_slot.tkb \
	kernel/lib/freelist.tkb \
	kernel/lib/task_mutex.tkb \
	kernel/platform/rpi5/usb_xhci.tkb
KERNEL_UNUSED_NO_FUNCTIONS := \
	kernel/arch/arm64/kernel/atomic_u64.tkb \
	kernel/lib/linux_stat.tkb \
	kernel/arch/arm64/kernel/block_store_size.tkb \
	kernel/arch/arm64/kernel/virtio_bus.tkb \
	kernel/drivers/virtio_device.tkb \
	kernel/drivers/dma_fixed.tkb \
	kernel/kernel/profile.tkb \
	kernel/arch/arm64/arch.tkb \
	kernel/tests/ext2/httpd_elf_shapes.tkb \
	kernel/lib/diagnostic_event_ids.tkb \
	kernel/lib/irq_line_interface.tkb \
	kernel/arch/arm64/kernel/exception_frame.tkb \
	kernel/arch/arm64/kernel/vector_table.tkb \
	kernel/arch/arm64/kernel/debug_uart.tkb \
	kernel/arch/arm64/kernel/console.tkb \
	kernel/mm/user_fault_kind.tkb \
	kernel/lib/phys_addr.tkb \
	kernel/mm/user_protection.tkb \
	kernel/platform/pc/mmu_layout.tkb \
	kernel/drivers/video/framebuffer_answer.tkb \
	kernel/arch/arm64/kernel/framebuffer.tkb
KERNEL_UNUSED_CHECKED := \
	kernel/kernel/stack_symbols.tkb \
	kernel/lib/atomic_word.tkb \
	kernel/lib/execution_model.tkb \
	kernel/net/netconfig.tkb \
	kernel/drivers/video/framebuffer_absent.tkb \
	kernel/arch/arm64/kernel/root_medium.tkb \
	kernel/arch/arm64/boot/cpu.tkb \
	kernel/lib/boot_facts.tkb \
	kernel/platform/fdt_boot.tkb \
	kernel/platform/psci.tkb \
	kernel/arch/arm64/kernel/user_abi_current.tkb \
	kernel/arch/arm64/kernel/syscall_number.tkb \
	kernel/arch/arm64/kernel/syscall_entry.tkb \
	kernel/arch/arm64/kernel/signal_frame.tkb \
	kernel/lib/user_abi.tkb \
	kernel/lib/user_abi_layout.tkb \
	kernel/lib/syscall_call.tkb \
	kernel/arch/arm64/kernel/user_stat.tkb \
	kernel/lib/atomic_u64_word.tkb \
	kernel/arch/arm64/kernel/arch_frame.tkb \
	kernel/arch/arm64/kernel/frame_record.tkb \
	kernel/arch/arm64/kernel/barrier.tkb \
	kernel/arch/arm64/kernel/kernel_mode.tkb \
	kernel/arch/arm64/kernel/cache_geometry.tkb \
	kernel/arch/arm64/kernel/exception_evidence.tkb \
	kernel/arch/arm64/kernel/el1_resume_probe.tkb \
	kernel/arch/arm64/kernel/frame_ref.tkb \
	kernel/arch/arm64/kernel/gicv2.tkb \
	kernel/arch/arm64/kernel/irq_finish.tkb \
	kernel/drivers/serial/platform_uart_common.tkb \
	kernel/arch/arm64/kernel/secondary.tkb \
	kernel/arch/arm64/kernel/idle_wait.tkb \
	kernel/kernel/idle.tkb \
	kernel/kernel/tick.tkb \
	kernel/arch/arm64/kernel/timer.tkb \
	kernel/mm/asid.tkb \
	kernel/mm/asid_boot_config.tkb \
	kernel/arch/arm64/mm/user_pte.tkb \
	kernel/arch/arm64/mm/user_sigreturn.tkb \
	kernel/arch/arm64/mm/user_fault.tkb \
	kernel/arch/arm64/mm/stack_slot.tkb \
	kernel/arch/arm64/mm/phys_map.tkb \
	kernel/arch/arm64/mm/mmu.tkb \
	kernel/drivers/virtio_ring.tkb \
	kernel/drivers/virtio_used.tkb \
	kernel/drivers/virtio_queue.tkb \
	kernel/drivers/serial/pl011.tkb \
	kernel/drivers/serial/pl011_rx.tkb \
	kernel/drivers/serial/uart_rx_ring.tkb \
	kernel/drivers/serial/terminal.tkb \
	kernel/drivers/serial/terminal_echo.tkb \
	kernel/drivers/serial/terminal_echo_ring.tkb \
	kernel/drivers/serial/terminal_io.tkb \
	kernel/drivers/serial/terminal_state.tkb \
	kernel/fs/elf32.tkb \
	kernel/fs/elf64.tkb \
	kernel/fs/elf_plan.tkb \
	kernel/fs/ext2/ext2.tkb \
	kernel/fs/ext2/file_map.tkb \
	kernel/fs/ext2/mutation_lock.tkb \
	kernel/fs/ext2/ext2_syscall.tkb \
	kernel/fs/procfs.tkb \
	kernel/init/boot_memory.tkb \
	kernel/init/boot_prologue.tkb \
	kernel/init/contention_probes.tkb \
	kernel/init/exec.tkb \
	kernel/init/init_process.tkb \
	kernel/init/ext2_fixture.tkb \
	kernel/init/pool_space.tkb \
	kernel/init/secondary_boot.tkb \
	kernel/init/test_driver.tkb \
	kernel/kernel/asid_contention_evidence.tkb \
	kernel/kernel/ext2_mutation_contention_evidence.tkb \
	kernel/kernel/cpu_authority.tkb \
	kernel/kernel/user_count_zero.tkb \
	kernel/kernel/spin_lock_class.tkb \
	kernel/kernel/stack_arena.tkb \
	kernel/kernel/ext2_file_position.tkb \
	kernel/kernel/file_lock.tkb \
	kernel/kernel/ext2_inode_cache.tkb \
	kernel/kernel/fd_table.tkb \
	kernel/kernel/fd_refcount_contention_evidence.tkb \
	kernel/kernel/fan_policy_evidence.tkb \
	kernel/kernel/fd_table_evidence.tkb \
	kernel/kernel/process_evidence.tkb \
	kernel/kernel/tcp_evidence.tkb \
	kernel/kernel/syscall_subset_evidence.tkb \
	kernel/kernel/task_mutex_spin_evidence.tkb \
	kernel/kernel/task_mutex_trace_evidence.tkb \
	kernel/kernel/ext2_deferred_reclaim_evidence.tkb \
	kernel/kernel/fd_call_evidence.tkb \
	kernel/kernel/test_control_evidence.tkb \
	kernel/kernel/ddb_breakpoint_test.tkb \
	kernel/kernel/ddb_output.tkb \
	kernel/kernel/irq_counts.tkb \
	kernel/kernel/irq_count_fixture.tkb \
	kernel/kernel/reverted_control.tkb \
	kernel/kernel/nic_irq_affinity.tkb \
	kernel/kernel/uart_irq_affinity.tkb \
	kernel/kernel/log_storm_evidence.tkb \
	kernel/kernel/freelist_contention_evidence.tkb \
	kernel/kernel/console_contention_evidence.tkb \
	kernel/kernel/init_once_contention_evidence.tkb \
	kernel/kernel/occupancy_drain_evidence.tkb \
	kernel/kernel/page_contention_evidence.tkb \
	kernel/kernel/pid_contention_evidence.tkb \
	kernel/kernel/epoll.tkb \
	kernel/kernel/epoll_watch.tkb \
	kernel/kernel/pipe.tkb \
	kernel/kernel/pty.tkb \
	kernel/kernel/pool_lock_wait.tkb \
	kernel/lib/slot_pool_wait.tkb \
	kernel/lib/wall_clock.tkb \
	kernel/kernel/pool_contention_evidence.tkb \
	kernel/kernel/pool_walk_contention_evidence.tkb \
	kernel/kernel/process.tkb \
	kernel/kernel/process_run_guard.tkb \
	kernel/kernel/process_signal_state.tkb \
	kernel/kernel/process_exec_state.tkb \
	kernel/kernel/process_fixed_state.tkb \
	kernel/kernel/process_backing_state.tkb \
	kernel/kernel/process_handle_state.tkb \
	kernel/kernel/process_family_state.tkb \
	kernel/kernel/process_time_state.tkb \
	kernel/kernel/process_wait_state.tkb \
	kernel/kernel/process_schedule_state.tkb \
	kernel/kernel/thread_group.tkb \
	kernel/kernel/futex.tkb \
	kernel/kernel/futex_wait.tkb \
	kernel/kernel/process_test_evidence.tkb \
	kernel/kernel/process_wait.tkb \
	kernel/kernel/task_mutex_wait.tkb \
	kernel/kernel/stack_poison.tkb \
	kernel/kernel/stall_probe.tkb \
	kernel/kernel/test_driver_phase.tkb \
	kernel/kernel/profile_samples.tkb \
	kernel/kernel/profile_session.tkb \
	kernel/kernel/profile_timeline.tkb \
	kernel/kernel/protocol_trace.tkb \
	kernel/kernel/el1_preempt_scenario.tkb \
	kernel/kernel/schedule_contention_evidence.tkb \
	kernel/kernel/signal_contention_evidence.tkb \
	kernel/lib/signal_probe_gate.tkb \
	kernel/kernel/syscall.tkb \
	kernel/kernel/security_floor.tkb \
	kernel/kernel/syscall_test_evidence.tkb \
	kernel/kernel/syscall_test_lifecycle.tkb \
	kernel/kernel/syscall_unimplemented.tkb \
	kernel/kernel/wait_status.tkb \
	kernel/kernel/online_cores.tkb \
	kernel/kernel/tcp_connection_contention_evidence.tkb \
	kernel/kernel/tcp_fixture_claim_contention_evidence.tkb \
	kernel/kernel/workload_evidence.tkb \
	kernel/kernel/workload_profile.tkb \
	kernel/lib/peer_tick_window.tkb \
	kernel/lib/tick_wheel.tkb \
	kernel/lib/peer_round.tkb \
	kernel/lib/byte_slice.tkb \
	kernel/lib/diagnostic_ring.tkb \
	kernel/lib/boot_once.tkb \
	kernel/lib/atomic_enum.tkb \
	kernel/lib/set_once.tkb \
	kernel/lib/claim_cell.tkb \
	kernel/lib/init_once.tkb \
	kernel/lib/locked_cell.tkb \
	kernel/lib/mutex.tkb \
	kernel/lib/occupancy.tkb \
	kernel/lib/checked_u64.tkb \
	kernel/lib/pool_lock.tkb \
	kernel/lib/spinlock.tkb \
	kernel/mm/address_space.tkb \
	kernel/mm/boot_root_storage.tkb \
	kernel/mm/process_image.tkb \
	kernel/mm/exec_args.tkb \
	kernel/mm/byte_ring.tkb \
	kernel/mm/vma.tkb \
	kernel/mm/memory_map.tkb \
	kernel/mm/user_access.tkb \
	kernel/mm/user_memory.tkb \
	kernel/net/arp.tkb \
	kernel/net/checksum.tkb \
	kernel/net/icmp.tkb \
	kernel/net/socket_capability.tkb \
	kernel/net/tcp.tkb \
	kernel/net/tcp_pump.tkb \
	kernel/net/tcp_isn.tkb \
	kernel/lib/siphash.tkb \
	kernel/lib/chacha20.tkb \
	kernel/kernel/random.tkb \
	kernel/net/wire.tkb \
	kernel/printk/console_lock.tkb \
	kernel/printk/log.tkb \
	kernel/printk/log_ring_trace.tkb \
	kernel/printk/number.tkb
KERNEL_UNUSED_CHECKED_QEMU := \
	kernel/platform/qemu/usb_disk_absent.tkb \
	kernel/platform/qemu/fan_absent.tkb \
	kernel/drivers/block/virtio_blk.tkb \
	kernel/drivers/virtio_transport.tkb \
	kernel/drivers/virtio_net_line.tkb \
	kernel/arch/arm64/kernel/irq_line.tkb \
	kernel/arch/arm64/kernel/irq_line_id.tkb \
	kernel/drivers/block/virtio_blk_dma.tkb \
	kernel/drivers/net/virtio_net.tkb \
	kernel/drivers/net/virtio_net_tx_wait.tkb \
	kernel/drivers/net/virtio_net_tx_dma.tkb \
	kernel/mm/page.tkb \
	kernel/platform/qemu/boot.tkb \
	kernel/platform/qemu/init.tkb \
	kernel/platform/qemu/intc.tkb \
	kernel/platform/qemu/irq_source.tkb \
	kernel/platform/qemu/mmu_layout.tkb \
	kernel/platform/qemu/timer_irq.tkb \
	kernel/platform/qemu/device_map.tkb \
	kernel/platform/qemu/uart.tkb
KERNEL_UNUSED_CHECKED_RPI5 := \
	kernel/drivers/net/gem_tx_wait.tkb \
	kernel/drivers/block/block_cache.tkb \
	kernel/drivers/block/block_store.tkb \
	kernel/drivers/net/rp1_gem.tkb \
	kernel/drivers/net/rp1_gem_desc.tkb \
	kernel/drivers/usb/config_descriptor.tkb \
	kernel/drivers/usb/init_report.tkb \
	kernel/drivers/usb/xhci_event_match.tkb \
	kernel/drivers/usb/xhci_regs.tkb \
	kernel/drivers/usb/xhci_trb.tkb \
	kernel/platform/rpi5/boot.tkb \
	kernel/platform/rpi5/gic_dtb.tkb \
	kernel/platform/rpi5/init.tkb \
	kernel/platform/rpi5/intc.tkb \
	kernel/platform/rpi5/irq_source.tkb \
	kernel/platform/rpi5/mip_dtb.tkb \
	kernel/platform/rpi5/mmu_layout.tkb \
	kernel/platform/rpi5/pcie.tkb \
	kernel/platform/rpi5/pcie_address_map_dtb.tkb \
	kernel/platform/rpi5/pcie_dtb.tkb \
	kernel/platform/rpi5/pcie_support_dtb.tkb \
	kernel/platform/rpi5/psci_dtb.tkb \
	kernel/platform/rpi5/rp1_dtb.tkb \
	kernel/platform/rpi5/rp1_gem_dtb.tkb \
	kernel/platform/rpi5/system_timer_dtb.tkb \
	kernel/kernel/fan_policy.tkb \
	kernel/lib/boot_mark.tkb \
	kernel/platform/rpi5/fan.tkb \
	kernel/platform/rpi5/cpu_clock.tkb \
	kernel/platform/rpi5/firmware_property_dma.tkb \
	kernel/platform/rpi5/timer_irq.tkb \
	kernel/platform/rpi5/device_map.tkb \
	kernel/platform/rpi5/uart.tkb \
	kernel/platform/rpi5/usb_provision.tkb \
	kernel/lib/lz4_image.tkb \
	kernel/platform/rpi5/usb_xhci_dtb.tkb \
	kernel/platform/rpi5/usb_xhci_dma.tkb \
	kernel/platform/rpi5/xhci_irq_affinity.tkb \
	kernel/platform/rpi5/usb_xhci_rings.tkb \
	kernel/platform/rpi5/usb_xhci_bus.tkb \
	kernel/drivers/dma_address.tkb \
	kernel/drivers/rp1_dma_address.tkb
# GitHub issue #2673: what dma_address.tkb, checked on RPi5, gives only to the
# virtio-pci transport, which no kernel target compiles before the x86 boot
# (#2671). Delete these entries with that caller.
KERNEL_PCI_DMA_ENTRIES := --external-entry virtio_dma_low_bits \
	--external-entry virtio_dma_high_bits
KERNEL_UNUSED_CHECK      := \
	$(foreach entry,$(KERNEL_ASM_ENTRIES) $(KERNEL_DEBUGGER_ENTRIES),--external-entry $(entry)) \
	$(foreach file,$(KERNEL_UNUSED_CHECKED),--check-unused-file $(file))
KERNEL_UNUSED_CHECK_QEMU := $(KERNEL_UNUSED_CHECK) \
	$(foreach file,$(KERNEL_UNUSED_CHECKED_QEMU),--check-unused-file $(file))
KERNEL_UNUSED_CHECK_RPI5 := $(KERNEL_UNUSED_CHECK) $(KERNEL_PCI_DMA_ENTRIES) \
	$(foreach file,$(KERNEL_UNUSED_CHECKED_RPI5),--check-unused-file $(file))
LINUX_USER_BUILD_DIR     := $(LINUX_USER_DIR)/build
COMMON_LINUX_DIR         := $(LINUX_USER_DIR)/common_linux
COMMON_LINUX_STARTUP_S   := $(COMMON_LINUX_DIR)/startup.S
COMMON_LINUX_STARTUP_O   := $(LINUX_USER_BUILD_DIR)/startup.o
COMMON_LINUX_SYSCALL_S   := $(COMMON_LINUX_DIR)/syscall.S
COMMON_LINUX_SYSCALL_O   := $(LINUX_USER_BUILD_DIR)/syscall.o
COMMON_LINUX_UART        := $(COMMON_LINUX_DIR)/uart.tkb
COMMON_LINUX_PRINT       := $(COMMON_LINUX_DIR)/print.tkb
# One test per directory, name == directory name. Each is pure logic (type
# system, algorithms, checked arithmetic, ELF parsing, single-core allocator
# bookkeeping) with no MMIO/interrupt/concurrency dependency; a test that
# needs real interrupt control belongs in kernel/ testing per the litmus
# test below, however cleanly it compiles here. Each fixture is its own
# directory/binary/`.expected` rather than a batch split on UART markers: a
# native process starts in a few milliseconds, so batching buys nothing.
# This split-not-batched shape is the template to follow when adding new
# linux_user/ tests for a new algorithm or data structure.
LINUX_USER_EXAMPLES      := linux_hello start checked_usize elf64_validate elf32_validate u64_div user_abi syscall_rv32 syscall_x86_64 bump percpu page_pool \
                             freelist_pool freelist_generic slotmap refcount_slotmap growable_pool \
                             intrusive_pool intrusive_pool_portable pool_container branded_cell page_run tcp_pool_shape \
                             hello print_int print_hex print_ptr mem array struct struct_refined \
                             nonexhaustive refined narrow enum align packed byte_view struct_align const_global \
                             sizeof_offsetof int64 bitops indexed_view tcp_conn_view \
                             affine_escape_via_index align_ptr_proof linear_obligation tuple_pair region_proto region_inspection pool_space_replay \
                             field_lease match_int_lit record_loans io_span \
                             callstack ringbuf crc8 djb2 siphash chacha20 checked_u64 riscv_user_pte riscv_fdt slice range_words slice_from_field index_base_order logical_eval foreach for for_max loop fizzbuzz fibonacci \
                             bubblesort lz4 inet_checksum ip_parse tcp_parse wire_endian ref_type byte_slice atomic spinlock locked_cell diagnostic_ring boot_once set_once claim_cell guarded_ref publish fdt number usb_config usb_init_report xhci_event_match xhci_regs uart_rx_ring pl011_rx block_cache block_store gem_tx_wait virtio_net_tx virtio_net_reply generic_variant runtime_bounds pin_placement place_array protocol_ring protocol_tx protocol_txrx protocol_snapshot protocol_live region_held region_table_retire header_overlay cache_geometry wait_status signal_probe_gate plain_variant variant_abi struct_array_arg aggregate_align struct_array_result preempt_region src_loc borrow_match_ref wait_queue tick_wheel slide_deck amd64_exception_frame acpi pci ioapic virtio_pci amd64_tables uefi amd64_signal_frame
# GitHub issue #1035: linux_user/ext2_host is a driver program, not a
# stdout-against-.expected test: scripts/ext2_host.py runs it (image on fd 3,
# operations on stdin). It is built with the others, outside the loop below.
# GitHub issue #2739: user_abi_linux prints the kernel's user ABI layouts, and
# scripts/buildcheck_user_abi_linux.py compares them with Linux's headers.
# USER_ABI_ARM64_INCLUDE: another copy of arm64's uapi headers than the
# installed one, which is the script's default.
LINUX_USER_DRIVERS       := ext2_host user_abi_linux
LINUX_USER_BINS          := $(foreach e,$(LINUX_USER_EXAMPLES) $(LINUX_USER_DRIVERS),$(LINUX_USER_DIR)/$(e)/$(e).exe)
LINUX_USER_OBJS          := $(foreach e,$(LINUX_USER_EXAMPLES) $(LINUX_USER_DRIVERS),$(LINUX_USER_DIR)/$(e)/$(e)_exe.o)

# Keep each %_exe.o after linking instead of GNU Make's default behavior of
# auto-deleting pattern-rule intermediates (.tkb -> _exe.o -> .exe is a
# chained implicit rule, so _exe.o counts as an intermediate unless listed
# here). Kept objects still rebuild correctly when a .tkb changes -- the
# %_exe.o pattern rule's own prerequisite on the .tkb file is unaffected by
# .SECONDARY, which only stops the auto-delete-after-use step. `make clean`
# already sweeps every linux_user/**/*.o (see the clean target below), so
# nothing else needs to change to actually remove these when wanted.
.SECONDARY: $(LINUX_USER_OBJS)

# The .tkb files that a program uses are not listed here: they come from the
# compiler's deps.d (LINUX_USER_DEPFILES below, #2508). By hand stands only
# what must be made before the first compile: a generated .tkb file, or a
# fixture that the program embeds.
# GitHub issue #1563: elf64_validate and elf32_validate test the kernel's ELF
# rules, once in each class.
$(LINUX_USER_DIR)/elf64_validate/elf64_validate_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/arm64
$(LINUX_USER_DIR)/elf32_validate/elf32_validate_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/riscv
$(LINUX_USER_DIR)/gem_tx_wait/gem_tx_wait_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/net/gem_tx_wait.tkb
$(LINUX_USER_DIR)/cache_geometry/cache_geometry_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/arm64
# GitHub issue #2709: the x86-64 translation against the tracked copy of
# Linux's numbers, which the program embeds.
$(LINUX_USER_DIR)/syscall_x86_64/syscall_x86_64_exe.o: kernel/LINUX_SYSCALL_NUMBERS.tsv
_build/virtio-net-native/driver.tkb: kernel/drivers/net/virtio_net.tkb scripts/build_virtio_net_native_fixture.py
	python3 scripts/build_virtio_net_native_fixture.py $< $@
$(LINUX_USER_DIR)/virtio_net_tx/virtio_net_tx_exe.o $(LINUX_USER_DIR)/virtio_net_reply/virtio_net_reply_exe.o: _build/virtio-net-native/driver.tkb
$(LINUX_USER_DIR)/virtio_net_tx/virtio_net_tx_exe.o $(LINUX_USER_DIR)/virtio_net_reply/virtio_net_reply_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/arm64
$(LINUX_USER_DIR)/virtio_net_tx/virtio_net_tx_exe.o $(LINUX_USER_DIR)/virtio_net_reply/virtio_net_reply_exe.o: LINUX_USER_EXTRA_SRCS := _build/virtio-net-native/driver.tkb $(LINUX_USER_DIR)/virtio_net_tx/support.tkb
$(LINUX_USER_DIR)/virtio_net_tx/virtio_net_tx_exe.o $(LINUX_USER_DIR)/virtio_net_reply/virtio_net_reply_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file kernel/drivers/net/virtio_net_tx_dma.tkb --device-semantics-file kernel/drivers/virtio_used.tkb --device-semantics-file kernel/drivers/virtio_queue.tkb --dma-rx-allowed-callers $(LINUX_USER_DIR)/virtio_net_tx/rx_allowed_callers.tsv
# GitHub issue #1218: the kernel's LZ4 codec against the host encoder's bytes.
LINUX_USER_LZ4_FIXTURE := $(LINUX_USER_BUILD_DIR)/lz4/image.tkz
$(LINUX_USER_LZ4_FIXTURE): scripts/lz4_image.py
	python3 scripts/lz4_image.py fixture $(LINUX_USER_BUILD_DIR)/lz4
$(LINUX_USER_DIR)/lz4/lz4_exe.o: $(LINUX_USER_LZ4_FIXTURE)
# GitHub issue #1628: the slide-file reader against the converter's own file.
LINUX_USER_SLIDES_FIXTURE := $(LINUX_USER_BUILD_DIR)/slides/deck.tks
$(LINUX_USER_SLIDES_FIXTURE): scripts/slides.py
	python3 scripts/slides.py test-deck $@
$(LINUX_USER_DIR)/slide_deck/slide_deck_exe.o: $(LINUX_USER_SLIDES_FIXTURE)
$(LINUX_USER_DIR)/wait_status/wait_status_exe.o: LINUX_USER_EXTRA_SRCS := kernel/kernel/wait_status.tkb
$(LINUX_USER_DIR)/signal_probe_gate/signal_probe_gate_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/signal_probe_gate.tkb
$(LINUX_USER_DIR)/tick_wheel/tick_wheel_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/tick_wheel.tkb
$(LINUX_USER_DIR)/wait_queue/wait_queue_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/wait_queue.tkb
# GitHub issue #470: the kernel's device-tree reader, run against a blob
# shaped like the board's own. The blob is generated because it stands in
# for another project's GPL binary; scripts/make_fdt_fixture.py carries the
# values it was read from.
$(LINUX_USER_BUILD_DIR)/fdt_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@

$(LINUX_USER_BUILD_DIR)/fdt_invalid_reservation_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-reservation

$(LINUX_USER_BUILD_DIR)/fdt_invalid_memory_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-memory

$(LINUX_USER_BUILD_DIR)/fdt_invalid_tree_reservation_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-tree-reservation

$(LINUX_USER_BUILD_DIR)/fdt_invalid_device_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-device

$(LINUX_USER_BUILD_DIR)/fdt_invalid_interrupt_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-interrupt

$(LINUX_USER_BUILD_DIR)/fdt_missing_interrupt_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --missing-interrupt

$(LINUX_USER_BUILD_DIR)/fdt_invalid_gic_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-gic

$(LINUX_USER_BUILD_DIR)/fdt_invalid_pcie_ranges_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-pcie-ranges

$(LINUX_USER_BUILD_DIR)/fdt_invalid_pcie_dma_ranges_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-pcie-dma-ranges

$(LINUX_USER_BUILD_DIR)/fdt_invalid_virtio_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --invalid-virtio

$(LINUX_USER_BUILD_DIR)/fdt_seed_rng_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --seed-rng

$(LINUX_USER_BUILD_DIR)/fdt_seed_kaslr_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --seed-kaslr

$(LINUX_USER_BUILD_DIR)/fdt_seed_zero_rng_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --seed-zero-rng

$(LINUX_USER_BUILD_DIR)/fdt_seed_short_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --seed-short

$(LINUX_USER_BUILD_DIR)/fdt_seed_nested_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --seed-nested

$(LINUX_USER_BUILD_DIR)/fdt_riscv_plic_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --riscv-plic

$(LINUX_USER_BUILD_DIR)/fdt_psci_smc_fixture.dtb: scripts/make_fdt_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_fdt_fixture.py $@ --psci-smc

# GitHub issue #470: linux_user/number checks the kernel's own number
# formatters directly. It needs no LINUX_USER_EXTRA_SRCS -- since the #470
# follow-up, linux_user/common/print.tkb `use`s kernel/printk/number.tkb and
# delegates its unsigned decimals to it, so EVERY test here links the
# kernel's formatter and this one just points at it deliberately.

$(LINUX_USER_DIR)/fdt/fdt_exe.o: $(LINUX_USER_BUILD_DIR)/fdt_seed_rng_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_seed_kaslr_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_seed_zero_rng_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_seed_short_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_seed_nested_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_memory_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_reservation_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_tree_reservation_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_device_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_interrupt_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_missing_interrupt_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_gic_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_pcie_ranges_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_pcie_dma_ranges_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_virtio_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_psci_smc_fixture.dtb
$(LINUX_USER_DIR)/fdt/fdt_exe.o: LINUX_USER_EXTRA_SRCS := kernel/boot/fdt.tkb

# GitHub issue #2672: the kernel's ACPI table reader, run against tables the
# generator writes; the test damages them itself.
$(LINUX_USER_BUILD_DIR)/acpi_fixture.bin: scripts/make_acpi_fixture.py | $(LINUX_USER_BUILD_DIR)
	python3 scripts/make_acpi_fixture.py $@

$(LINUX_USER_DIR)/acpi/acpi_exe.o: $(LINUX_USER_BUILD_DIR)/acpi_fixture.bin

# GitHub issue #2671: the AMD64 page tables, GDT, TSS, IDT and control
# register values, built and read back; a host test of arch files.
$(LINUX_USER_DIR)/amd64_tables/amd64_tables_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/amd64

# GitHub issue #2701: the AMD64 I/O APIC driver, run against fake
# controllers; a host test of an arch file, built with that arch dir.
$(LINUX_USER_DIR)/ioapic/ioapic_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/amd64
# GitHub issue #2787: the driver's lock, with the stand-ins that
# linux_user/locked_cell takes for it.
$(LINUX_USER_DIR)/ioapic/ioapic_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/spinlock.tkb kernel/lib/mutex.tkb kernel/lib/task_mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
# GitHub issue #2701: the PCI test also runs where the AMD64 kernel maps
# device registers and configuration space.
$(LINUX_USER_DIR)/pci/pci_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/amd64
# GitHub issue #2673: device_mmio.tkb asks for narrow accesses too, which
# these two programs never make.
$(LINUX_USER_DIR)/pci/pci_exe.o $(LINUX_USER_DIR)/ioapic/ioapic_exe.o: LINUX_USER_EXTRA_FLAGS := $(foreach f,read8 read16 write8 write16,--external-entry platform_device_$(f))
# GitHub issue #2673: the block and network drivers over the virtio-pci
# transport.
$(LINUX_USER_DIR)/virtio_pci/virtio_pci_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/amd64
# The network driver is the copy of the MMIO fixtures, with its one allowed
# caller of a retained receive.
$(LINUX_USER_DIR)/virtio_pci/virtio_pci_exe.o: _build/virtio-net-native/driver.tkb
$(LINUX_USER_DIR)/virtio_pci/virtio_pci_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file kernel/drivers/virtio_used.tkb --device-semantics-file kernel/drivers/virtio_queue.tkb --device-semantics-file kernel/drivers/net/virtio_net_tx_dma.tkb --dma-rx-allowed-callers $(LINUX_USER_DIR)/virtio_net_tx/rx_allowed_callers.tsv --external-entry mutex_irq_save --external-entry mutex_irq_restore

# GitHub issues #1671, #1959: the riscv DTB readers (timebase, harts, PLIC S
# context). A host test of an arch file builds with that arch dir and `use`s
# the file through kernel/arch/@ (#1971, check_arch_neutral_uses.py).
$(LINUX_USER_DIR)/riscv_fdt/riscv_fdt_exe.o: $(LINUX_USER_BUILD_DIR)/fdt_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_invalid_device_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_missing_interrupt_fixture.dtb $(LINUX_USER_BUILD_DIR)/fdt_riscv_plic_fixture.dtb
$(LINUX_USER_DIR)/riscv_fdt/riscv_fdt_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/riscv

# GitHub issue #1560: the checked u64 arithmetic of tick deadlines.
$(LINUX_USER_DIR)/checked_u64/checked_u64_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/checked_u64.tkb

# GitHub issue #1841 slice 3: the riscv32 Sv32 user PTE encodings and fault
# decoding (no riscv instruction in either file), with the riscv arch dir;
# the test `use`s both through kernel/arch/@ (#1971).
$(LINUX_USER_DIR)/riscv_user_pte/riscv_user_pte_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/riscv

# GitHub issue #1227: SipHash-2-4 against the reference vector.
$(LINUX_USER_DIR)/siphash/siphash_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/siphash.tkb

# GitHub issue #338: the kernel's own USB configuration-descriptor parser,
# compiled and run natively. The same source kernel/platform/rpi5/usb_xhci.tkb
# links, not a copy -- a second parser here would agree with this test while
# drifting from what the board runs.
$(LINUX_USER_DIR)/usb_config/usb_config_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/usb/config_descriptor.tkb

# GitHub issue #339: the kernel's own USB bring-up stage report and its retry
# rule, compiled and run natively. Same source usb_xhci.tkb links -- the
# stage names and "keep the first failing status" are byte work, and the
# board is the wrong place to find out that one of them is wrong.
$(LINUX_USER_DIR)/usb_init_report/usb_init_report_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/usb/init_report.tkb

# GitHub issue #720: the kernel's xHCI event correlation (TRB Pointer, slot
# and endpoint), compiled and run natively from the file usb_xhci.tkb links.
$(LINUX_USER_DIR)/xhci_event_match/xhci_event_match_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/usb/xhci_event_match.tkb
# GitHub issues #804/#806: the xHCI register blocks' placement check, run
# natively from the file the RPi5 device map links.
$(LINUX_USER_DIR)/xhci_regs/xhci_regs_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file $(LINUX_USER_DIR)/xhci_regs/xhci_regs.tkb
$(LINUX_USER_DIR)/xhci_regs/xhci_regs_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/usb/xhci_regs.tkb

# GitHub issue #543: the kernel's own UART receive ring, driven past full.
# Filling a 4096-byte ring over a real UART on every boot would cost the
# boot what this costs nothing, and the capacity and drop rule are byte work.
$(LINUX_USER_DIR)/uart_rx_ring/uart_rx_ring_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/serial/uart_rx_ring.tkb $(LINUX_USER_DIR)/uart_rx_ring/terminal_policy.tkb

# GitHub issue #868: the PL011 RX drain against a scripted FIFO. QEMU's
# PL011 fixes its trigger level at one byte, so no QEMU lane can strand a
# burst below the board's 1/8 trigger the way one-word-per-interrupt did.
# The same fixture also exercises the actual guarded registration boundary.
# It enters its hosted interrupt root directly, rather than through the
# ordinary runtime.main -> app_main call; the startup still calls main.
$(LINUX_USER_DIR)/pl011_rx/pl011_rx_exe.o: COMMON_LINUX_PRINT := $(LINUX_USER_DIR)/common/print.tkb
$(LINUX_USER_DIR)/pl011_rx/pl011_rx_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/serial/pl011_rx.tkb

# GitHub issue #208: the kernel's own block read cache, with two simulated
# cores. Whether a write on one core retires the other's copies is exactly
# what a single-core boot cannot show. execution_model.tkb comes along
# because the cache's per-core slots are sized by its KERNEL_MAX_CORES.
$(LINUX_USER_DIR)/block_cache/block_cache_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/execution_model.tkb kernel/drivers/block/block_cache.tkb

# GitHub issue #2369: the store of whole disk blocks, with arm64's size.
$(LINUX_USER_DIR)/block_store/block_store_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/arm64
$(LINUX_USER_DIR)/block_store/block_store_exe.o: LINUX_USER_EXTRA_SRCS := kernel/drivers/block/block_store.tkb

# GitHub issue #1035: the kernel's ext2 driver, block layer and the
# syscalls' ext2 halves, compiled as the kernel compiles them, over a RAM
# disk. host_support.tkb stands in for the platform (cpu_id, the absent
# virtio backend, the workload profile); host_stubs.S for the two assembly
# helpers of cpu_stop_extern.tkb.
EXT2_HOST_DIR := $(LINUX_USER_DIR)/ext2_host
EXT2_HOST_OBJECT := $(EXT2_HOST_DIR)/ext2_host_exe.o
EXT2_HOST_CALLGRAPH := _build/ext2-host.facts/callgraph.tsv
EXT2_HOST_EXTRA_SRCS := kernel/lib/execution_model.tkb $(EXT2_HOST_DIR)/host_support.tkb $(EXT2_HOST_DIR)/ram_disk.tkb
# The host object and its signature evidence are one build. Its depfile is
# kept as the source-coverage record of an up-to-date build (#1976). A missing
# callgraph rebuilds just this host object, including during an upgrade
# from a checkout that built it before signature evidence was enabled.
$(EXT2_HOST_OBJECT) $(EXT2_HOST_CALLGRAPH) &: $(EXT2_HOST_DIR)/ext2_host.tkb $(TAKIBI) | $(LINUX_USER_BUILD_DIR)
	@set -eu; tmp=$$(mktemp -d "_build/ext2-host.XXXXXX"); \
		trap 'rm -rf -- "$$tmp"' EXIT; \
		$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) $(COMMON_LINUX_UART) $(COMMON_LINUX_PRINT) $(EXT2_HOST_EXTRA_SRCS) $< \
			-o "$$tmp/ext2_host.o" --regions --facts "$$tmp/facts" --require-ir $(LINUX_UNUSED_CHECK) --check-unused-file $<; \
		mkdir -p "$(dir $(EXT2_HOST_CALLGRAPH))"; \
		mv "$$tmp/ext2_host.o" "$(EXT2_HOST_OBJECT)"; \
		mv "$$tmp/facts/callgraph.tsv" "$(EXT2_HOST_CALLGRAPH)"; \
		mkdir -p "$(EXT2_HOST_OBJECT).facts"; \
		mv "$$tmp/facts/ir-coverage.tsv" "$(EXT2_HOST_OBJECT).facts/ir-coverage.tsv"; \
		sed "s|^$$tmp/ext2_host.o:|$(EXT2_HOST_OBJECT):|" "$$tmp/facts/deps.d" > "$(EXT2_HOST_OBJECT).facts/deps.d"
$(LINUX_USER_BUILD_DIR)/ext2_host_stubs.o: $(EXT2_HOST_DIR)/host_stubs.S | $(LINUX_USER_BUILD_DIR)
	$(LLVM_MC) --triple=$(LINUX_AMD64_TARGET) --filetype=obj $< -o $@
	$(record_inputs)
$(EXT2_HOST_DIR)/ext2_host.exe: $(LINUX_USER_BUILD_DIR)/ext2_host_stubs.o | $(EXT2_HOST_CALLGRAPH)

# GitHub issue #2698: the AMD64 exception_entry and exception_restore. The
# program is compiled for an AMD64 kernel target, because a hosted target has
# no lowering; harness.S pushes the CPU's words and stands in for cli, swapgs
# and an iretq to ring 0.
$(LINUX_USER_DIR)/amd64_exception_frame/amd64_exception_frame_exe.o: LINUX_USER_EXTRA_FLAGS := --target x86_64-unknown-none-elf
$(LINUX_USER_BUILD_DIR)/amd64_exception_frame_harness.o: $(LINUX_USER_DIR)/amd64_exception_frame/harness.S | $(LINUX_USER_BUILD_DIR)
	$(LLVM_MC) --triple=$(LINUX_AMD64_TARGET) --filetype=obj $< -o $@
	$(record_inputs)
$(LINUX_USER_DIR)/amd64_exception_frame/amd64_exception_frame.exe: $(LINUX_USER_BUILD_DIR)/amd64_exception_frame_harness.o

# GitHub issue #2711: the AMD64 signal frame against the host's own kernel;
# harness.S takes a signal and calls rt_sigreturn with known registers.
$(LINUX_USER_DIR)/amd64_signal_frame/amd64_signal_frame_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/amd64
$(LINUX_USER_BUILD_DIR)/amd64_signal_frame_harness.o: $(LINUX_USER_DIR)/amd64_signal_frame/harness.S | $(LINUX_USER_BUILD_DIR)
	$(LLVM_MC) --triple=$(LINUX_AMD64_TARGET) --filetype=obj $< -o $@
	$(record_inputs)
$(LINUX_USER_DIR)/amd64_signal_frame/amd64_signal_frame.exe: $(LINUX_USER_BUILD_DIR)/amd64_signal_frame_harness.o

# GitHub issue #445: the kernel's own spinlock, compiled and run natively.
# The same source the kernel links, not a copy -- see the freelist/slotmap
# note below for why that distinction is the point.
$(LINUX_USER_DIR)/spinlock/spinlock_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/spinlock.tkb kernel/lib/task_mutex.tkb kernel/drivers/block/device_lock.tkb

# GitHub issue #452: kernel/lib/locked_cell.tkb, the container whose value
# cannot be named without its guard. It needs the same stand-ins the pool
# prototypes take -- spinlock for the exchange, pool_lock_check for the
# mutex_irq_save/_restore pair a hosted build has no interrupts to mask.
# GitHub issue #2182: kernel/lib/claim_cell.tkb, run natively.
$(LINUX_USER_DIR)/claim_cell/claim_cell_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
# GitHub issue #1159 rule 3: kernel/lib/set_once.tkb, run natively.
$(LINUX_USER_DIR)/set_once/set_once_exe.o: LINUX_USER_EXTRA_FLAGS := --regions

$(LINUX_USER_DIR)/locked_cell/locked_cell_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/spinlock.tkb kernel/lib/mutex.tkb kernel/lib/task_mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb

# GitHub issue #217 (2026-08-15) closed the array-field-decay gap this
# comment used to describe for the four targets below: FreelistCore(N)'s
# next_free, SlotMap(N)'s occupant_generation, and RefcountSlotMap(N,
# MAX_REFS)'s generation/refcount all now index directly through their
# owning struct pointer (core.next_free[i], not a decayed *usize) and go
# through the SAME checked/elidable bounds-check codegen a local array
# already got. 17 of 18 call sites across the three files are statically
# proven with zero residual trap; the one that genuinely cannot be (issue
# #216's cross-function owner-index provenance gap in
# freelist_core_remove) is now an explicit, grep-visible `unsafe { ... }`
# marker instead of silently-unchecked pointer arithmetic the checker had
# stopped looking at. See HISTORY.md's 2026-08-15 entries (the migration
# itself, and the adjacent one reversing part of issue #179's unsafe-
# effect propagation, which this migration is what surfaced). `data` (the
# payload storage) stayed a caller-owned slice throughout -- it was never
# affected by the array-field decay gap in the first place.
#
# All four of freelist_pool/freelist_generic/slotmap/refcount_slotmap
# `use` kernel/lib/'s own production files directly (not a re-prototyped
# linux_user/-local copy, which freelist_pool/freelist_generic originally
# were -- issue #207's design-prototyping stage, per AGENTS.md's
# linux_user/ charter), so these are genuine real regression coverage of
# what kernel/ actually ships. See HISTORY.md's 2026-08-07 issue #207/
# #242 entry for why that copy-vs-use distinction mattered here (two real
# double frees were only found via a multi-hour real-hardware boot-log
# bisection with no fast test catching them first).
# GitHub issue #344's prototype reuses growable_pool's own fake page
# provider rather than copying it, so that both pools draw from the same
# 9-page supply -- which is what makes intrusive_pool.tkb's side-by-side
# static-footprint comparison (it `use`s growable_pool_lib.tkb too, purely
# to take sizeof of a GrowablePool holding the same object count) a
# like-for-like one.
# linux_user/intrusive_pool/intrusive_pool_lib.tkb names no provider (issue #364), so the
# is supplied here and must precede it.
$(LINUX_USER_DIR)/growable_pool/growable_pool_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb
$(LINUX_USER_DIR)/growable_pool/growable_pool_exe.o: COMMON_LINUX_UART := $(LINUX_USER_DIR)/growable_pool/report_uart.tkb
$(LINUX_USER_DIR)/intrusive_pool/intrusive_pool_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
$(LINUX_USER_DIR)/pool_container/pool_container_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
$(LINUX_USER_DIR)/branded_cell/branded_cell_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
$(LINUX_USER_DIR)/tcp_pool_shape/tcp_pool_shape_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
$(LINUX_USER_DIR)/intrusive_pool_portable/intrusive_pool_portable_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb
$(LINUX_USER_BUILD_DIR):
	mkdir -p $@

$(COMMON_LINUX_STARTUP_O): $(COMMON_LINUX_STARTUP_S) | $(LINUX_USER_BUILD_DIR)
	$(LLVM_MC) --triple=$(LINUX_AMD64_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(COMMON_LINUX_SYSCALL_O): $(COMMON_LINUX_SYSCALL_S) | $(LINUX_USER_BUILD_DIR)
	$(LLVM_MC) --triple=$(LINUX_AMD64_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

# $(LINUX_USER_DIR)/%_exe.o <- $(LINUX_USER_DIR)/%.tkb (% matches "name/name").
# Every linux_user test only ever needs the same minimal uart+print HAL --
# there is no MMIO/interrupt surface here to vary by test.  That HAL is linked into every test
# unconditionally (below), so a test must never define its own copy of a
# printer: twelve of them had each pasted in the same uart_print_bool body,
# which is exactly the shape that let GitHub issue #470's decimal formatter
# stay wrong on one platform.  Need a new formatter?  Add it to
# linux_user/common/print.tkb, where one edit reaches every caller.
# GitHub issue #364: LINUX_USER_EXTRA_SRCS lets a test name sources that
# must be compiled BEFORE its own, which is how a provider-agnostic
# library binds to a stand-in here and to the real thing in a kernel
# build. The ordering is the whole point -- constants resolve as the
# parser walks the list left to right -- so these go ahead of `$<`.
LINUX_USER_EXTRA_SRCS :=
$(LINUX_USER_DIR)/record_loans/record_loans_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/record_loans/authority.tkb $(LINUX_USER_DIR)/record_loans/current_phase.tkb
# A per-test compiler flag, such as the built-in region's --regions (#672).
LINUX_USER_EXTRA_FLAGS :=
# Their static bytes are region backing (#2138).
LINUX_USER_REGION_BACKED := freelist_generic record_loans struct_align elf64_validate
$(foreach p,$(LINUX_USER_REGION_BACKED),$(LINUX_USER_DIR)/$(p)/$(p)_exe.o): LINUX_USER_EXTRA_FLAGS := --regions
$(LINUX_USER_DIR)/runtime_bounds/runtime_bounds_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --check-unused-file $(LINUX_USER_DIR)/runtime_bounds/contracts.tkb
$(LINUX_USER_DIR)/runtime_bounds/runtime_bounds_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/runtime_bounds/contracts.tkb
# Slices in global storage have no minimum length, so their places are checked at run time (#1719).
$(LINUX_USER_DIR)/index_base_order/index_base_order_exe.o: LINUX_USER_EXTRA_FLAGS := --allow-trap --regions
$(LINUX_USER_DIR)/region_proto/region_proto_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
$(LINUX_USER_DIR)/place_array/place_array_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
$(LINUX_USER_DIR)/region_inspection/region_inspection_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
$(LINUX_USER_DIR)/region_held/region_held_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
# GitHub issue #709: the last-generation boundary, reached by test-only injection.
$(LINUX_USER_DIR)/region_table_retire/region_table_retire_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --internal-region-table-last-generation 2
# --confine-raw-authority: a u8 protocol's generated element access is the
# compiler's, not a raw site of the declaring program (#720 slice 3a). The
# uart is the one file with raw sites; listing more is a stale entry (#739).
$(LINUX_USER_DIR)/protocol_ring/protocol_ring_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --confine-raw-authority --raw-mint-file $(COMMON_LINUX_UART)
# A device protocol is accepted only in a device-semantics file (#720).
$(LINUX_USER_DIR)/protocol_tx/protocol_tx_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file $(LINUX_USER_DIR)/protocol_tx/protocol_tx.tkb
$(LINUX_USER_DIR)/protocol_txrx/protocol_txrx_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file $(LINUX_USER_DIR)/protocol_txrx/protocol_txrx.tkb
$(LINUX_USER_DIR)/protocol_snapshot/protocol_snapshot_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file $(LINUX_USER_DIR)/protocol_snapshot/protocol_snapshot.tkb
$(LINUX_USER_DIR)/protocol_live/protocol_live_exe.o: LINUX_USER_EXTRA_FLAGS := --regions --device-semantics-file $(LINUX_USER_DIR)/protocol_live/protocol_live.tkb
_build/pool_space_replay_regions.tkb: scripts/generate_pool_space_replay.py kernel/benchmarks/pool_space/workload.tsv $(LINUX_USER_DIR)/pool_space_replay/region_replay.tkb.in
	python3 scripts/generate_pool_space_replay.py $@
$(LINUX_USER_DIR)/pool_space_replay/pool_space_replay_exe.o: _build/pool_space_replay_regions.tkb
$(LINUX_USER_DIR)/pool_space_replay/pool_space_replay_exe.o: LINUX_USER_EXTRA_FLAGS := --regions
$(LINUX_USER_DIR)/pool_space_replay/pool_space_replay_exe.o: LINUX_USER_EXTRA_SRCS := $(LINUX_USER_DIR)/growable_pool/fake_page_provider.tkb kernel/lib/spinlock.tkb kernel/lib/mutex.tkb $(LINUX_USER_DIR)/intrusive_pool/pool_lock_check.tkb

$(LINUX_USER_DIR)/%_exe.o: $(LINUX_USER_DIR)/%.tkb $(TAKIBI)
	$(NICE_HEAVY) $(TAKIBI) $(COMMON_LINUX_UART) $(COMMON_LINUX_PRINT) $(LINUX_USER_EXTRA_SRCS) $< -o $@ $(ARCH_DIR_FLAGS) $(LINUX_USER_EXTRA_FLAGS) $(LINUX_UNUSED_CHECK) --check-unused-file $< --facts $@.facts --require-ir
	$(record_inputs)

# GitHub issue #2508: the other prerequisites of these objects are what the
# compiler read, as for the kernel objects. An object without its deps.d has
# no known prerequisites and is compiled again.
LINUX_USER_DEPFILES := $(addsuffix .facts/deps.d,$(LINUX_USER_OBJS))
LINUX_USER_UNRECORDED := $(foreach o,$(wildcard $(LINUX_USER_OBJS)),$(if $(wildcard $(o).facts/deps.d),,$(o)))
ifneq ($(strip $(LINUX_USER_UNRECORDED)),)
$(LINUX_USER_UNRECORDED): FORCE
endif
-include $(LINUX_USER_DEPFILES)

$(LINUX_USER_DIR)/%.exe: $(LINUX_USER_DIR)/%_exe.o $(COMMON_LINUX_STARTUP_O) $(COMMON_LINUX_SYSCALL_O)
	$(LLD) -static -nostdlib -e _start $^ -o $@
	$(record_inputs)

## linuxbuild: build linux_user/'s host-native Linux/AMD64 tests (no libc, _start -> app_main)
# GitHub issue #788: two Make processes (allbuild's sub-make and a top-level
# linuxcheck) both compiled linux_user/.../*_exe.o, and one linked while the
# other rewrote the object. The outputs are built only under the linux_user
# build lock, as kernel/build is under the kernel one; check_lane_linux_prereqs.py
# keeps every public target going through this one.
LINUX_BUILD_LOCK          := $(CURDIR)/_build/linux-build.lock
LINUX_BUILD_LOCK_RUN      := $(NICE_HEAVY) bash scripts/run_linux_build_locked.sh "$(LINUX_BUILD_LOCK)"
.PHONY: _linuxbuild
_linuxbuild: $(LINUX_USER_BINS)
	@# GitHub issue #1860 stage 2: each program's names from outside its use
	@# closure, against its own shrink-only inventory. ext2_host has its own
	@# rule (it writes the host call graph); it is not covered yet.
	python3 scripts/buildcheck_use_closure.py --inventory scripts/use_closure_inventory_linux_user.tsv $(addsuffix .facts/useclosure.tsv,$(filter-out $(LINUX_USER_DIR)/ext2_host/ext2_host_exe.o,$(LINUX_USER_BINS:.exe=_exe.o)))
	@# GitHub issue #2508: a change of a used file compiles its programs again.
	@python3 scripts/buildcheck_linux_user_deps.py $(LINUX_USER_OBJS)
	@# GitHub issue #2739: the kernel's user ABI numbers against the installed headers.
	@python3 scripts/buildcheck_user_abi_linux.py $(addprefix --arm64-include ,$(USER_ABI_ARM64_INCLUDE)) $(LINUX_USER_DIR)/user_abi_linux/user_abi_linux.exe
	@# GitHub issue #2133: every function of each program lowers to the common IR.
	python3 scripts/buildcheck_ir_coverage.py $(EXT2_HOST_OBJECT).facts:$(EXT2_HOST_CALLGRAPH) $(addsuffix .facts,$(filter-out $(EXT2_HOST_OBJECT),$(LINUX_USER_BINS:.exe=_exe.o)))
linuxbuild: build
	@$(LINUX_BUILD_LOCK_RUN) $(MAKE) _linuxbuild

## compiler-fuzz: bounded generated native programs, mutated programs of the test suite, and seeded defects.
## Each run keeps its sources, rejection diagnostics and minimized failures.
.PHONY: compiler-fuzz compiler-fuzz-long
compiler-fuzz: $(TAKIBI)
	@$(NICE_HEAVY) python3 scripts/test_compiler_fuzz.py
	@$(NICE_HEAVY) python3 scripts/fuzz_compiler.py --build-mutant
	@$(NICE_HEAVY) timeout 300s python3 scripts/fuzz_compiler.py --cases 54 --seconds 60 --control

## compiler-fuzz-long: more generated programs, without rebuilding the control.
FUZZ_CASES ?= 4000
FUZZ_SECONDS ?= 600
FUZZ_MUTATED ?= 10000
FUZZ_SEED ?= 646
compiler-fuzz-long: $(TAKIBI)
	@$(NICE_HEAVY) python3 scripts/fuzz_compiler.py --cases $(FUZZ_CASES) --seconds $(FUZZ_SECONDS) --mutated $(FUZZ_MUTATED) --mutated-seconds $(FUZZ_SECONDS) --seed $(FUZZ_SEED)

## linuxcheck: run linux_user/'s tests natively and diff stdout against each .expected
linuxcheck: linuxbuild compiler-fuzz
	@bash scripts/lane_timing.sh begin linuxcheck
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash -c ' \
		fail=0; \
		for e in $(LINUX_USER_EXAMPLES); do \
		    got=$$($(LINUX_USER_DIR)/$$e/$$e.exe); \
		    exp=$$(cat $(LINUX_USER_DIR)/$$e/$$e.expected); \
		    if [ "$$got" = "$$exp" ]; then \
		        echo "PASS  $$e (linux amd64)"; \
		    else \
		        echo "FAIL  $$e (linux amd64)"; \
		        echo "  expected: $$exp"; \
		        echo "  got:      $$got"; \
		        fail=1; \
		    fi; \
		done; \
		exit $$fail \
	'
	@# GitHub issue #2134: the same programs in the reference interpreter of
	@# the common IR, without the few that are long.
	@$(NICE_HEAVY) python3 scripts/test_ir_interp_check.py
	@$(NICE_HEAVY) python3 scripts/ir_interp_check.py --quick $(LINUX_USER_BINS:.exe=_exe.o)
	@# GitHub issue #1388: wait_status again with the signals it uses
	@# ignored, as under nohup; the probe resets them, so the host oracle
	@# answers the same whatever the caller inherited.
	@got=$$(trap "" HUP USR1 TERM; $(LINUX_USER_DIR)/wait_status/wait_status.exe); \
	 exp=$$(cat $(LINUX_USER_DIR)/wait_status/wait_status.expected); \
	 if [ "$$got" = "$$exp" ]; then echo "PASS  wait_status with inherited SIG_IGN (linux amd64)"; \
	 else echo "FAIL  wait_status with inherited SIG_IGN (linux amd64)"; echo "  got: $$got"; exit 1; fi
	@# GitHub issue #1034: the ext2 equivalence rows' syscall half. Host
	@# Linux runs the generated script (pinned BusyBox, qemu-aarch64 user
	@# mode); the committed log the QEMU lane compares with must be exactly
	@# what it prints, so a hand edit fails here.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory kernel/build/user/busybox-static
	@python3 scripts/ext2_eq.py self-test
	@python3 scripts/ext2_eq.py check-expected kernel/tests/ext2_eq/ops.eq \
		kernel/build/user/busybox-static kernel/tests/ext2_eq/host.expected
	@# GitHub issue #1035: ext2 tier C, the kernel's ext2 driver as a host
	@# process (linux_user/ext2_host) against host Linux: the ops.eq rows,
	@# a seeded campaign, every write of one sequence rejected, seeded
	@# hostile images, a filesystem of four block groups, and the planted
	@# rollback bug. About 50 s; the long
	@# runs are `make ext2-host-long`.
	@python3 scripts/ext2_host.py self-test
	@# GitHub issue #1218: the host LZ4 encoder and its decoder.
	@python3 scripts/lz4_image.py self-test
	@# GitHub issue #1628: the slide converter, and the comparison of a
	@# captured HDMI frame with a slide.
	@python3 scripts/slides.py self-test
	@python3 scripts/slides_capture_check.py self-test
	@python3 scripts/ext2_host.py eq kernel/tests/ext2_eq/ops.eq
	@python3 scripts/ext2_host.py campaign
	@python3 scripts/ext2_host.py replay 0 20 >/dev/null
	@python3 scripts/ext2_host.py faults
	@python3 scripts/ext2_host.py nearfull
	@python3 scripts/ext2_host.py fullgroup
	@python3 scripts/ext2_host.py holes
	@python3 scripts/ext2_host.py readcost
	@python3 scripts/ext2_host.py groups
	@python3 scripts/ext2_host.py times
	@python3 scripts/ext2_host.py hostile
	@python3 scripts/ext2_host.py control
	@# GitHub issue #2495: static programs at fixed addresses, loaded by the
	@# host's own kernel (kernel/SYSCALLS.md, execve).
	@python3 scripts/elf_fixed_linux.py
	@# GitHub issue #1138: user_payload's sigaltstack probe under host Linux
	@# (qemu-aarch64 user mode) prints the line the QEMU lane's linux_file
	@# view expects from the kernel, so each answer it checks is Linux's.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_SIGALTSTACK_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_SIGALTSTACK_LINUX_ELF)); \
	 exp=$$(grep '^userspace sigaltstack: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  sigaltstack probe (host Linux)"; \
	 else echo "FAIL  sigaltstack probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #1147: the shared-mapping, umask, getrusage and statfs
	@# probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_SHARED_MAPPING_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_SHARED_MAPPING_LINUX_ELF)); \
	 exp=$$(grep '^userspace shared mmap: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  shared mapping probe (host Linux)"; \
	 else echo "FAIL  shared mapping probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #1151: the mmap region probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_MMAP_REGION_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_MMAP_REGION_LINUX_ELF)); \
	 exp=$$(grep '^userspace mmap region: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  mmap region probe (host Linux)"; \
	 else echo "FAIL  mmap region probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2371: the file mapping probe, the same way. It makes and
	@# unlinks a file in its working directory, so it has one of its own.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_FILE_MMAP_LINUX_ELF)
	@mkdir -p $(KERNEL_BUILD_DIR)/file_mmap_probe.d
	@got=$$(cd $(KERNEL_BUILD_DIR)/file_mmap_probe.d && bash $(CURDIR)/scripts/qemu_user.sh $(CURDIR)/$(KERNEL_FILE_MMAP_LINUX_ELF)); \
	 exp=$$(grep '^userspace file mmap: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  file mapping probe (host Linux)"; \
	 else echo "FAIL  file mapping probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2370: the mprotect, hint and MAP_FIXED probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_MAPS_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_MAPS_LINUX_ELF)); \
	 exp=$$(grep '^userspace maps: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  maps probe (host Linux)"; \
	 else echo "FAIL  maps probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2373: the thread and futex probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_THREAD_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_THREAD_LINUX_ELF)); \
	 exp=$$(grep '^userspace threads: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  thread probe (host Linux)"; \
	 else echo "FAIL  thread probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2375: the tkill, prctl and membarrier probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_THREAD_SIGNAL_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_THREAD_SIGNAL_LINUX_ELF)); \
	 exp=$$(grep '^userspace thread signals: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  thread signal probe (host Linux)"; \
	 else echo "FAIL  thread signal probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #1166: the realtime/monotonic clock probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_CLOCK_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_CLOCK_LINUX_ELF)); \
	 exp=$$(grep '^userspace clocks: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  clock probe (host Linux)"; \
	 else echo "FAIL  clock probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #1172: the ITIMER_REAL probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_ITIMER_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_ITIMER_LINUX_ELF)); \
	 exp=$$(grep '^userspace itimer: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  itimer probe (host Linux)"; \
	 else echo "FAIL  itimer probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #1176: the credentials probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_CREDENTIALS_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_CREDENTIALS_LINUX_ELF)); \
	 exp=$$(grep '^userspace credentials: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  credentials probe (host Linux)"; \
	 else echo "FAIL  credentials probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2368: the getrandom probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_GETRANDOM_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_GETRANDOM_LINUX_ELF)); \
	 exp=$$(grep '^userspace getrandom: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  getrandom probe (host Linux)"; \
	 else echo "FAIL  getrandom probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2094: the path slash probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_PATH_SLASH_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_PATH_SLASH_LINUX_ELF)); \
	 exp=$$(grep '^userspace path slashes: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  path slash probe (host Linux)"; \
	 else echo "FAIL  path slash probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2376: the positioned I/O probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_POSITIONED_IO_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_POSITIONED_IO_LINUX_ELF)); \
	 exp=$$(grep '^userspace positioned I/O: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  positioned I/O probe (host Linux)"; \
	 else echo "FAIL  positioned I/O probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2377: the record lock probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_FILE_LOCK_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_FILE_LOCK_LINUX_ELF)); \
	 exp=$$(grep '^userspace record locks: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  record lock probe (host Linux)"; \
	 else echo "FAIL  record lock probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2433: the file attribute probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_FILE_ATTRIBUTE_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_FILE_ATTRIBUTE_LINUX_ELF)); \
	 exp=$$(grep '^userspace file attributes: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  file attribute probe (host Linux)"; \
	 else echo "FAIL  file attribute probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #2706: the descriptor flag probe, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_DESCRIPTOR_FLAGS_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_DESCRIPTOR_FLAGS_LINUX_ELF)); \
	 exp=$$(grep '^userspace descriptor flags: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  descriptor flag probe (host Linux)"; \
	 else echo "FAIL  descriptor flag probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# GitHub issue #999: the signal conformance rows, the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_SIGNAL_CONFORMANCE_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_SIGNAL_CONFORMANCE_LINUX_ELF)); \
	 exp=$$(grep '^userspace signal conformance: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  signal conformance probe (host Linux)"; \
	 else echo "FAIL  signal conformance probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# The SIGCHLD siginfo rows (#885, #894), the same way.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_SIGCHLD_SIGINFO_LINUX_ELF)
	@got=$$(bash scripts/qemu_user.sh $(KERNEL_SIGCHLD_SIGINFO_LINUX_ELF)); \
	 exp=$$(grep '^userspace SIGCHLD siginfo: ' kernel/tests/common/views/linux_file.expected); \
	 if [ -n "$$exp" ] && [ "$$got" = "$$exp" ]; then echo "PASS  SIGCHLD siginfo probe (host Linux)"; \
	 else echo "FAIL  SIGCHLD siginfo probe (host Linux)"; echo "  expected: $$exp"; echo "  got:      $$got"; exit 1; fi
	@# The expected-fail rows (#946, #911): host Linux must answer otherwise
	@# than the kernel's line in the view.
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_SIGNAL_XFAIL_LINUX_ELF)
	@bash scripts/qemu_user.sh $(KERNEL_SIGNAL_XFAIL_LINUX_ELF) >$(KERNEL_SIGNAL_XFAIL_LINUX_ELF).host
	@python3 scripts/signal_xfail_rows.py $(KERNEL_SIGNAL_XFAIL_LINUX_ELF).host \
		kernel/tests/common/views/linux_file.expected
	@bash scripts/lane_timing.sh end linuxcheck 0

# GitHub issue #1035: the long ext2 tier C runs, outside every lane:
# 200 seeds x 300 operations, the fault run over four sequences of 60, and
# 2000 hostile images.
.PHONY: ext2-host-long
ext2-host-long: linuxbuild
	python3 scripts/ext2_host.py campaign --seeds 200 --ops 300 --every 100
	python3 scripts/ext2_host.py faults --seeds 4 --ops 60
	python3 scripts/ext2_host.py hostile --images 2000
	python3 scripts/ext2_host.py groups --seeds 40 --ops 300 --fault-ops 60

# -- Raspberry Pi 5 (BCM2712) -------------------------------------------------
RPI5_TARGET := aarch64-none-elf
RPI5_CPU    := cortex-a76

# -- Standalone kernel tree (GitHub issue #177) -------------------------------
KERNEL_DIR              := kernel
KERNEL_FDT_TKB          := $(KERNEL_DIR)/boot/fdt.tkb
KERNEL_FDT_BOOT_TKB     := $(KERNEL_DIR)/platform/fdt_boot.tkb
# The AMD64 boot image's compile. Named here, before the rules that depend
# on it: a rule header expands where it is read (#2790).
KERNEL_AMD64_BUILD_DIR := $(KERNEL_DIR)/build/amd64
KERNEL_AMD64_BOOT_O := $(KERNEL_AMD64_BUILD_DIR)/main.o
KERNEL_BUILD_DIR        := $(KERNEL_DIR)/build/rpi5
KERNEL_RPI5_ENTRY_S     := $(KERNEL_DIR)/arch/arm64/boot/entry.S
KERNEL_RPI5_ENTRY_O     := $(KERNEL_BUILD_DIR)/entry.o
KERNEL_RPI5_BOOT_EXTERN := $(KERNEL_DIR)/arch/arm64/boot/boot_extern.tkb
KERNEL_RPI5_MMU_TKB     := $(KERNEL_DIR)/arch/arm64/mm/mmu.tkb
KERNEL_RPI5_ASID_TKB    := $(KERNEL_DIR)/mm/asid.tkb
KERNEL_RPI5_USER_ENTRY_S := $(KERNEL_DIR)/arch/arm64/kernel/user_entry.S
KERNEL_RPI5_USER_ENTRY_O := $(KERNEL_BUILD_DIR)/user_entry.o
KERNEL_RPI5_USER_EXTERN  := $(KERNEL_DIR)/arch/arm64/kernel/user_entry_extern.tkb
KERNEL_RPI5_EXC_CONTEXT := $(KERNEL_DIR)/arch/arm64/kernel/exception_context.inc
# Generated (GitHub issue #286, gitignored) -- offset constants only,
# `.include`d by the hand-written file above. Emitted by $(TAKIBI)'s own
# frame-offsets.inc fact (takibi --facts; see the file rule below), not a
# separate script.
KERNEL_EXC_CONTEXT_OFFSETS := $(KERNEL_DIR)/arch/arm64/kernel/exception_context_offsets.inc
KERNEL_CRASH_SNAPSHOT_LAYOUT := _build/kernel-crash-snapshot-layout.gdb
KERNEL_CONSOLE_LAYOUT := _build/kernel-console-layout.gdb
KERNEL_DEBUG_METADATA := _build/kernel-debug-metadata.json
KERNEL_RPI5_DEBUG_METADATA := _build/kernel-debug-metadata-rpi5.json
KERNEL_RPI5_FPSIMD_S     := $(KERNEL_DIR)/arch/arm64/kernel/fpsimd_probe.S
KERNEL_RPI5_FPSIMD_O     := $(KERNEL_BUILD_DIR)/fpsimd_probe.o
KERNEL_RPI5_FPSIMD_EXTERN := $(KERNEL_DIR)/arch/arm64/kernel/fpsimd_probe_extern.tkb
# GitHub issue #500: the PMUv3 cycle-counter sampling shim. Assembly for the
# same reason fpsimd_probe.S is not .tkb -- see its own header.
KERNEL_PMU_S             := $(KERNEL_DIR)/arch/arm64/kernel/pmu.S
KERNEL_CALLER_FRAME_S    := $(KERNEL_DIR)/arch/arm64/kernel/caller_frame.S
KERNEL_RPI5_PMU_O        := $(KERNEL_BUILD_DIR)/pmu.o
KERNEL_RPI5_CALLER_FRAME_O := $(KERNEL_BUILD_DIR)/caller_frame.o
KERNEL_PMU_EXTERN        := $(KERNEL_DIR)/arch/arm64/kernel/pmu_extern.tkb
# GitHub issue #759: the one-instruction CTR_EL0 read for the boot-time
# cache-geometry check; assembly for the same reason as pmu.S.
KERNEL_CACHE_GEOMETRY_S  := $(KERNEL_DIR)/arch/arm64/kernel/cache_geometry.S
KERNEL_RPI5_CACHE_GEOMETRY_O := $(KERNEL_BUILD_DIR)/cache_geometry.o
KERNEL_CACHE_GEOMETRY_EXTERN := $(KERNEL_DIR)/arch/arm64/kernel/cache_geometry_extern.tkb
KERNEL_USER_BUILD_DIR    := $(KERNEL_DIR)/build/user
# Name the cached APKs after their upstream revisions so an existing build
# fetches and verifies both new pins before refreshing the extracted ELFs.
KERNEL_BUSYBOX_URL       := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/busybox-static-1.37.0-r35.apk
KERNEL_BUSYBOX_SHA256    := dccb891593802ade9f50584c5f88f1e7f3899e34bb13b4c5d9c56ee37441b0f8
KERNEL_BUSYBOX_APK       := $(KERNEL_USER_BUILD_DIR)/$(notdir $(KERNEL_BUSYBOX_URL))
KERNEL_BUSYBOX_STATIC    := $(KERNEL_USER_BUILD_DIR)/busybox-static
KERNEL_BUSYBOX_EXTRAS_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/busybox-extras-1.37.0-r35.apk
KERNEL_BUSYBOX_EXTRAS_SHA256 := 99d6001b9d06c06eff8acdecdc3b9b54c1c278f828423c073f50303ca589b9e8
KERNEL_BUSYBOX_EXTRAS_APK := $(KERNEL_USER_BUILD_DIR)/$(notdir $(KERNEL_BUSYBOX_EXTRAS_URL))
KERNEL_BUSYBOX_EXTRAS     := $(KERNEL_USER_BUILD_DIR)/busybox-extras
# Name the cached loader APK after its revision, as for the BusyBox pair.
KERNEL_MUSL_URL          := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/musl-1.2.6-r3.apk
KERNEL_MUSL_SHA256       := 2e17864102278d9049c3a56f1bceed9e8cf287065617e579325123443daed8a5
KERNEL_MUSL_APK          := $(KERNEL_USER_BUILD_DIR)/$(notdir $(KERNEL_MUSL_URL))
KERNEL_MUSL_LOADER       := $(KERNEL_USER_BUILD_DIR)/ld-musl-aarch64.so.1
# util-linux taskset: pins the resident HTTPd to a peer from inittab
# (GitHub issue #581). A stock dynamic musl binary, so the same loader as
# busybox-extras serves it; no custom user ELF is needed for affinity.
KERNEL_UTIL_LINUX_MISC_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/util-linux-misc-2.42.3-r1.apk
KERNEL_UTIL_LINUX_MISC_SHA256 := b04d1b39317348f03872bcafb5f5662d0e3f957b44469bef70a688c8a54a7e71
KERNEL_UTIL_LINUX_MISC_APK := $(KERNEL_USER_BUILD_DIR)/$(notdir $(KERNEL_UTIL_LINUX_MISC_URL))
KERNEL_TASKSET            := $(KERNEL_USER_BUILD_DIR)/taskset
KERNEL_EXT2_FIXTURE_DIR  := $(KERNEL_DIR)/tests/ext2
# GitHub issue #2676: the x86_64 builds of the BusyBox, BusyBox Extras and musl
# packages above, for the AMD64 root and for the native host baseline. The
# file names equal the aarch64 ones, so they are kept in their own directory.
KERNEL_X86_64_USER_BUILD_DIR := $(KERNEL_USER_BUILD_DIR)/x86_64
KERNEL_X86_64_BUSYBOX_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/busybox-static-1.37.0-r35.apk
KERNEL_X86_64_BUSYBOX_SHA256 := c20eb385b7b283b15141ffbe78c9bbe8684a6fda9c4a28f0c0a9052e1c46d8da
KERNEL_X86_64_BUSYBOX_APK := $(KERNEL_X86_64_USER_BUILD_DIR)/$(notdir $(KERNEL_X86_64_BUSYBOX_URL))
KERNEL_X86_64_BUSYBOX_STATIC := $(KERNEL_X86_64_USER_BUILD_DIR)/busybox-static
KERNEL_X86_64_BUSYBOX_EXTRAS_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/busybox-extras-1.37.0-r35.apk
KERNEL_X86_64_BUSYBOX_EXTRAS_SHA256 := 3f2c6ed379e58ea4399b8de0551bc316eb0f29c89b3c6012d65b30e2cbd81638
KERNEL_X86_64_BUSYBOX_EXTRAS_APK := $(KERNEL_X86_64_USER_BUILD_DIR)/$(notdir $(KERNEL_X86_64_BUSYBOX_EXTRAS_URL))
KERNEL_X86_64_BUSYBOX_EXTRAS := $(KERNEL_X86_64_USER_BUILD_DIR)/busybox-extras
KERNEL_X86_64_MUSL_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r3.apk
KERNEL_X86_64_MUSL_SHA256 := e142255d0fa397f14318996bc10378093dcc069dc3dd1b6818c8f28a789c21da
KERNEL_X86_64_MUSL_APK := $(KERNEL_X86_64_USER_BUILD_DIR)/$(notdir $(KERNEL_X86_64_MUSL_URL))
KERNEL_X86_64_MUSL_LOADER := $(KERNEL_X86_64_USER_BUILD_DIR)/ld-musl-x86_64.so.1
KERNEL_X86_64_EXT2_IMAGE := $(KERNEL_X86_64_USER_BUILD_DIR)/ext2.img
# The names in /bin that are hard links to busybox.static.
KERNEL_X86_64_BUSYBOX_LINKS := busybox sh cat uname od echo ls ps dmesg mkdir rmdir rm mv cal nproc sleep
KERNEL_EXT2_IMAGE        := $(KERNEL_USER_BUILD_DIR)/ext2.img
KERNEL_LZ4_TKB           := kernel/lib/lz4.tkb kernel/lib/lz4_image.tkb
KERNEL_SHELL_EXT2_IMAGE  := $(KERNEL_USER_BUILD_DIR)/ext2-shell.img
# GitHub issue #1218: the RPi5 kernel embeds these compressed images, not
# the raw ones (scripts/lz4_image.py; kernel/lib/lz4_image.tkb expands them).
KERNEL_EXT2_TKZ          := $(KERNEL_USER_BUILD_DIR)/ext2.tkz
KERNEL_SHELL_EXT2_TKZ    := $(KERNEL_USER_BUILD_DIR)/ext2-shell.tkz
# GitHub issue #742 stage 1: stress-ng and hackbench, musl static PIEs from
# scripts/build_load_programs.sh (downloads kept in TAKIBI_LOAD_CACHE,
# outside the repository), live in the fixture rootfs itself, so QEMU and the
# board boot the same load programs. The shell image adds /bin/load.sh.
KERNEL_LOAD_PROGRAMS     := $(KERNEL_USER_BUILD_DIR)/load-programs
KERNEL_RPI5_LINK_LD     := $(KERNEL_DIR)/arch/arm64/boot/link.ld
KERNEL_INIT_TEST_DRIVER_TKB := $(KERNEL_DIR)/init/test_driver.tkb
KERNEL_RPI5_MAIN_TKB    := $(KERNEL_DIR)/platform/rpi5/init.tkb
KERNEL_FREELIST_TKB     := $(KERNEL_DIR)/lib/freelist.tkb
KERNEL_SLOTMAP_TKB      := $(KERNEL_DIR)/lib/slotmap.tkb
KERNEL_REFCOUNT_SLOTMAP_TKB := $(KERNEL_DIR)/lib/refcount_slotmap.tkb
KERNEL_PAGE_TKB         := $(KERNEL_DIR)/mm/page.tkb
KERNEL_ADDRESS_SPACE_TKB := $(KERNEL_DIR)/mm/address_space.tkb
KERNEL_USER_MEMORY_TKB  := $(KERNEL_DIR)/mm/user_memory.tkb $(KERNEL_DIR)/mm/user_access.tkb $(KERNEL_DIR)/arch/arm64/kernel/user_access_extern.tkb
KERNEL_PROCESS_IMAGE_TKB := $(KERNEL_DIR)/mm/process_image.tkb
KERNEL_PROCESS_TKB      := $(KERNEL_DIR)/kernel/process.tkb
KERNEL_FD_TABLE_TKB     := $(KERNEL_DIR)/kernel/fd_table.tkb
KERNEL_SYSCALL_TKB      := $(KERNEL_DIR)/kernel/syscall.tkb
KERNEL_ELF64_TKB        := $(KERNEL_DIR)/fs/elf_plan.tkb $(KERNEL_DIR)/fs/elf64.tkb $(KERNEL_DIR)/fs/elf32.tkb
KERNEL_MEMORY_BLOCK_TKB := $(KERNEL_DIR)/drivers/block/memory.tkb
KERNEL_EXT2_TKB         := $(KERNEL_DIR)/fs/ext2/ext2.tkb
KERNEL_EXT2_MUTATION_LOCK_TKB := $(KERNEL_DIR)/fs/ext2/mutation_lock.tkb
KERNEL_EXT2_MUTATION_PROBE_TKB := $(KERNEL_DIR)/kernel/ext2_mutation_contention_evidence.tkb
KERNEL_LOG_TKB          := $(KERNEL_DIR)/printk/log.tkb
KERNEL_RPI5_PCIE_TKB    := $(KERNEL_DIR)/platform/rpi5/pcie.tkb
KERNEL_RPI5_UART_TKB    := $(KERNEL_DIR)/platform/rpi5/uart.tkb
KERNEL_RPI5_INTC_TKB    := $(KERNEL_DIR)/platform/rpi5/intc.tkb
KERNEL_RPI5_TIMER_IRQ_TKB := $(KERNEL_DIR)/platform/rpi5/timer_irq.tkb
KERNEL_RPI5_USB_XHCI_TKB := $(KERNEL_DIR)/platform/rpi5/usb_xhci.tkb
# QEMU has no USB disk: memory.tkb's disk_* calls resolve to answers that
# keep that backend never ready, and the xHCI driver stays out of the image.
KERNEL_QEMU_USB_ABSENT_TKB := $(KERNEL_DIR)/platform/qemu/usb_disk_absent.tkb
KERNEL_RPI5_MMU_LAYOUT_TKB := $(KERNEL_DIR)/platform/rpi5/mmu_layout.tkb
KERNEL_RPI5_GEM_TKB     := $(KERNEL_DIR)/drivers/net/rp1_gem.tkb
KERNEL_NETCONFIG_TKB    := $(KERNEL_DIR)/net/netconfig.tkb
KERNEL_ARP_TKB          := $(KERNEL_DIR)/net/arp.tkb
KERNEL_CHECKSUM_TKB     := $(KERNEL_DIR)/net/checksum.tkb
KERNEL_ICMP_TKB         := $(KERNEL_DIR)/net/icmp.tkb
KERNEL_WIRE_TKB         := $(KERNEL_DIR)/net/wire.tkb
KERNEL_TCP_TKB          := $(KERNEL_DIR)/net/tcp.tkb
KERNEL_SOCKET_CAP_TKB   := $(KERNEL_DIR)/net/socket_capability.tkb
KERNEL_RPI5_TIMER_TKB   := $(KERNEL_DIR)/arch/arm64/kernel/timer.tkb
KERNEL_RPI5_EXC_EVIDENCE_TKB := $(KERNEL_DIR)/arch/arm64/kernel/exception_evidence.tkb
KERNEL_RPI5_VECTOR_TABLE_TKB := $(KERNEL_DIR)/arch/arm64/kernel/vector_table.tkb
KERNEL_RPI5_EXC_FRAME_TKB := $(KERNEL_DIR)/arch/arm64/kernel/exception_frame.tkb
KERNEL_RPI5_USER_PAYLOAD_TKB := $(KERNEL_DIR)/arch/arm64/kernel/user_payload.tkb
KERNEL_RPI5_USER_PAYLOAD_ASM_S := $(KERNEL_DIR)/arch/arm64/kernel/user_payload_asm.S
KERNEL_RPI5_USER_PAYLOAD_TKB_O := $(KERNEL_BUILD_DIR)/user_payload_tkb.o
KERNEL_USER_PAYLOAD_READV_S := $(KERNEL_DIR)/arch/arm64/kernel/user_payload_readv_fixture.S
KERNEL_USER_PAYLOAD_READV_O := $(KERNEL_BUILD_DIR)/user_payload_readv_fixture.o
KERNEL_RPI5_USER_PAYLOAD_ASM_O := $(KERNEL_BUILD_DIR)/user_payload_asm.o
KERNEL_RPI5_USER_PAYLOAD_ELF := $(KERNEL_BUILD_DIR)/user_payload.elf
# The copy in the fixture image has no symbols: the image is one full block
# group, so its free blocks (scripts/check_ext2_image_free_blocks.py) are few.
KERNEL_USER_PAYLOAD_STRIPPED_ELF := $(KERNEL_BUILD_DIR)/user_payload.stripped.elf
# GitHub issue #1138: user_payload's sigaltstack probe alone, for host Linux.
KERNEL_SIGALTSTACK_LINUX_ELF := $(KERNEL_BUILD_DIR)/sigaltstack_probe.elf
# GitHub issue #1147: its shared-mapping probe alone, for host Linux.
KERNEL_SHARED_MAPPING_LINUX_ELF := $(KERNEL_BUILD_DIR)/shared_mapping_probe.elf
# GitHub issue #1151: its mmap region probe alone, for host Linux.
KERNEL_MMAP_REGION_LINUX_ELF := $(KERNEL_BUILD_DIR)/mmap_region_probe.elf
KERNEL_FILE_MMAP_LINUX_ELF := $(KERNEL_BUILD_DIR)/file_mmap_probe.elf
KERNEL_MAPS_LINUX_ELF := $(KERNEL_BUILD_DIR)/maps_probe.elf
KERNEL_THREAD_LINUX_ELF := $(KERNEL_BUILD_DIR)/thread_probe.elf
KERNEL_THREAD_SIGNAL_LINUX_ELF := $(KERNEL_BUILD_DIR)/thread_signal_probe.elf
# GitHub issue #1166: its clock probe alone, for host Linux.
KERNEL_CLOCK_LINUX_ELF := $(KERNEL_BUILD_DIR)/clock_probe.elf
# GitHub issue #1172: its itimer probe alone, for host Linux.
KERNEL_ITIMER_LINUX_ELF := $(KERNEL_BUILD_DIR)/itimer_probe.elf
# GitHub issue #1176: its credentials probe alone, for host Linux.
KERNEL_CREDENTIALS_LINUX_ELF := $(KERNEL_BUILD_DIR)/credentials_probe.elf
# GitHub issue #2368: its getrandom probe alone, for host Linux.
KERNEL_GETRANDOM_LINUX_ELF := $(KERNEL_BUILD_DIR)/getrandom_probe.elf
# GitHub issue #2094: its path slash probe alone, for host Linux.
KERNEL_PATH_SLASH_LINUX_ELF := $(KERNEL_BUILD_DIR)/path_slash_probe.elf
# GitHub issue #2376: its positioned I/O probe alone, for host Linux.
KERNEL_POSITIONED_IO_LINUX_ELF := $(KERNEL_BUILD_DIR)/positioned_io_probe.elf
# GitHub issue #2377: its record lock probe alone, for host Linux.
KERNEL_FILE_LOCK_LINUX_ELF := $(KERNEL_BUILD_DIR)/file_lock_probe.elf
# GitHub issue #2433: its file attribute probe alone, for host Linux.
KERNEL_FILE_ATTRIBUTE_LINUX_ELF := $(KERNEL_BUILD_DIR)/file_attribute_probe.elf
# GitHub issue #2706: its descriptor flag probe alone, for host Linux.
KERNEL_DESCRIPTOR_FLAGS_LINUX_ELF := $(KERNEL_BUILD_DIR)/descriptor_flags_probe.elf
# GitHub issue #999: its signal conformance probe alone, for host Linux.
KERNEL_SIGNAL_CONFORMANCE_LINUX_ELF := $(KERNEL_BUILD_DIR)/signal_conformance_probe.elf
# GitHub issue #999: its SIGCHLD siginfo probe and expected-fail rows alone.
KERNEL_SIGCHLD_SIGINFO_LINUX_ELF := $(KERNEL_BUILD_DIR)/sigchld_siginfo_probe.elf
KERNEL_SIGNAL_XFAIL_LINUX_ELF := $(KERNEL_BUILD_DIR)/signal_xfail_probe.elf
KERNEL_BUSY_LOOP_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/busy_loop.tkb
KERNEL_BUSY_LOOP_O       := $(KERNEL_BUILD_DIR)/busy_loop.o
KERNEL_BUSY_LOOP_A_ELF   := $(KERNEL_BUILD_DIR)/busy_a.elf
KERNEL_BUSY_LOOP_B_ELF   := $(KERNEL_BUILD_DIR)/busy_b.elf
KERNEL_BUSY_LOOP_PLACEMENT_REPORT_ELF := $(KERNEL_BUILD_DIR)/busy_placement_report.elf
KERNEL_BUSY_LOOP_PLACEMENT_GUARD_ELF := $(KERNEL_BUILD_DIR)/busy_placement_guard.elf
KERNEL_BUSY_LOOP_PEER_SPIN_ELF := $(KERNEL_BUILD_DIR)/busy_peer_spin.elf
KERNEL_BUSY_LOOP_PEER_NET_WAKE_ELF := $(KERNEL_BUILD_DIR)/busy_peer_net_wake.elf
KERNEL_PEER_READ_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/peer_read.tkb
KERNEL_PEER_READ_O       := $(KERNEL_BUILD_DIR)/peer_read.o
KERNEL_PEER_SETTINGS_TKB := $(KERNEL_DIR)/arch/arm64/kernel/peer_settings.tkb
KERNEL_PEER_SETTINGS_O   := $(KERNEL_BUILD_DIR)/peer_settings.o
KERNEL_PEER_READ_ELF     := $(KERNEL_BUILD_DIR)/peer_read.elf
KERNEL_CORE_READ_ELF     := $(KERNEL_BUILD_DIR)/core_read.elf
KERNEL_PEER_CONSOLE_ELF  := $(KERNEL_BUILD_DIR)/peer_console.elf
KERNEL_PEER_TTY_ELF      := $(KERNEL_BUILD_DIR)/peer_tty.elf
KERNEL_PEER_SETTINGS_ELF := $(KERNEL_BUILD_DIR)/peer_settings.elf
KERNEL_CLOEXEC_TKB       := $(KERNEL_DIR)/arch/arm64/kernel/cloexec_probe.tkb
KERNEL_CLOEXEC_O         := $(KERNEL_BUILD_DIR)/cloexec_probe.o
KERNEL_CLOEXEC_ELF       := $(KERNEL_BUILD_DIR)/cloexec.elf
KERNEL_CLOEXEC_CHECK_ELF := $(KERNEL_BUILD_DIR)/cloexec_check.elf
KERNEL_PPOLL_PROBE_TKB   := $(KERNEL_DIR)/arch/arm64/kernel/ppoll_probe.tkb
KERNEL_PPOLL_PROBE_O     := $(KERNEL_BUILD_DIR)/ppoll_probe.o
KERNEL_PPOLL_PROBE_ELF   := $(KERNEL_BUILD_DIR)/ppoll_probe.elf
# GitHub issue #1042: pipe2 from EL0, and its O_CLOEXEC check after execve.
KERNEL_PIPE_PROBE_TKB    := $(KERNEL_DIR)/arch/arm64/kernel/pipe_probe.tkb
KERNEL_PIPE_PROBE_O      := $(KERNEL_BUILD_DIR)/pipe_probe.o
KERNEL_PIPE_PROBE_ELF    := $(KERNEL_BUILD_DIR)/pipe_probe.elf
# GitHub issue #2170: names, ports and options of sockets from EL0. Linked
# without symbols, as pipe_probe and ppoll_probe: the image is short of blocks.
KERNEL_SOCKET_PROBE_TKB  := $(KERNEL_DIR)/arch/arm64/kernel/socket_probe.tkb
KERNEL_SOCKET_PROBE_O    := $(KERNEL_BUILD_DIR)/socket_probe.o
KERNEL_SOCKET_PROBE_ELF  := $(KERNEL_BUILD_DIR)/socket_probe.elf
KERNEL_PTY_PROBE_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/pty_probe.tkb
KERNEL_PTY_PROBE_O       := $(KERNEL_BUILD_DIR)/pty_probe.o
KERNEL_PTY_PROBE_ELF     := $(KERNEL_BUILD_DIR)/pty_probe.elf
# GitHub issue #1801 S3: the EL0 syscall-result fixture, /lib/syscall-fixture.
KERNEL_SYSCALL_FIXTURE_TKB := $(KERNEL_DIR)/arch/arm64/kernel/syscall_fixture.tkb
KERNEL_SYSCALL_FIXTURE_O   := $(KERNEL_BUILD_DIR)/syscall_fixture.o
KERNEL_SYSCALL_FIXTURE_ELF := $(KERNEL_BUILD_DIR)/syscall_fixture.elf
KERNEL_SYSCALL_UNLISTED_ELF := $(KERNEL_BUILD_DIR)/syscall_unlisted.elf
KERNEL_PIPE_CLOEXEC_CHECK_ELF := $(KERNEL_BUILD_DIR)/pipe_cloexec_check.elf
KERNEL_AFFINITY_TKB      := $(KERNEL_DIR)/arch/arm64/kernel/affinity_probe.tkb
KERNEL_AFFINITY_O        := $(KERNEL_BUILD_DIR)/affinity_probe.o
KERNEL_AFFINITY_ELF      := $(KERNEL_BUILD_DIR)/affinity.elf
KERNEL_SPREAD_TKB        := $(KERNEL_DIR)/arch/arm64/kernel/spread_probe.tkb
KERNEL_SPREAD_O          := $(KERNEL_BUILD_DIR)/spread_probe.o
KERNEL_SPREAD_ELF        := $(KERNEL_BUILD_DIR)/spread.elf
KERNEL_MOVECOST_TKB      := $(KERNEL_DIR)/arch/arm64/kernel/movecost_probe.tkb
KERNEL_MOVECOST_O        := $(KERNEL_BUILD_DIR)/movecost_probe.o
KERNEL_MOVECOST_ELF      := $(KERNEL_BUILD_DIR)/movecost.elf
KERNEL_PEER_MUTATE_TKB   := $(KERNEL_DIR)/arch/arm64/kernel/peer_mutate_probe.tkb
KERNEL_PEER_MUTATE_O     := $(KERNEL_BUILD_DIR)/peer_mutate_probe.o
KERNEL_PEER_MUTATE_ELF   := $(KERNEL_BUILD_DIR)/peer_mutate.elf
KERNEL_PROTOCOL_TRACE_TKB := $(KERNEL_DIR)/arch/arm64/kernel/protocol_trace_probe.tkb
KERNEL_PROTOCOL_TRACE_O   := $(KERNEL_BUILD_DIR)/protocol_trace_probe.o
KERNEL_PROTOCOL_TRACE_ELF := $(KERNEL_BUILD_DIR)/protocol_trace.elf
KERNEL_PEER_EXEC_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/peer_exec_probe.tkb
KERNEL_PEER_EXEC_O       := $(KERNEL_BUILD_DIR)/peer_exec_probe.o
KERNEL_PEER_EXEC_ELF     := $(KERNEL_BUILD_DIR)/peer_exec.elf
KERNEL_PEER_EXEC_IMAGE_ELF := $(KERNEL_BUILD_DIR)/peer_exec_image.elf
KERNEL_PEER_FORK_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/peer_fork_probe.tkb
KERNEL_PEER_FORK_O       := $(KERNEL_BUILD_DIR)/peer_fork_probe.o
KERNEL_PEER_FORK_ELF     := $(KERNEL_BUILD_DIR)/peer_fork.elf
KERNEL_PEER_SLEEP_TKB    := $(KERNEL_DIR)/arch/arm64/kernel/peer_sleep_probe.tkb
KERNEL_PEER_SLEEP_O      := $(KERNEL_BUILD_DIR)/peer_sleep_probe.o
KERNEL_PEER_SLEEP_ELF    := $(KERNEL_BUILD_DIR)/peer_sleep.elf
KERNEL_HANG_CORE_TKB     := $(KERNEL_DIR)/arch/arm64/kernel/hang_core_probe.tkb
KERNEL_HANG_CORE_O       := $(KERNEL_BUILD_DIR)/hang_core_probe.o
KERNEL_HANG_CORE_ELF     := $(KERNEL_BUILD_DIR)/hang_core.elf
KERNEL_SIGNAL_BOUNDARY_TKB := $(KERNEL_DIR)/arch/arm64/kernel/signal_boundary_probe.tkb
KERNEL_SIGNAL_BOUNDARY_O := $(KERNEL_BUILD_DIR)/signal_boundary_probe.o
KERNEL_SIGNAL_BOUNDARY_ASM_O := $(KERNEL_BUILD_DIR)/signal_boundary_asm.o
KERNEL_SIGNAL_BOUNDARY_ELF := $(KERNEL_BUILD_DIR)/signal_boundary.elf
# GitHub issue #948: the terminal-read rows and their board stand-in.
KERNEL_SIGNAL_TERMINAL_ELF := $(KERNEL_BUILD_DIR)/signal_terminal.elf
KERNEL_SIGNAL_TERMINAL_SKIP_ELF := $(KERNEL_BUILD_DIR)/signal_terminal_skip.elf
KERNEL_NESTED_EXEC_TKB   := $(KERNEL_DIR)/arch/arm64/kernel/nested_exec_probe.tkb
KERNEL_NESTED_EXEC_O     := $(KERNEL_BUILD_DIR)/nested_exec_probe.o
KERNEL_NESTED_EXEC_ELF   := $(KERNEL_BUILD_DIR)/nested_exec.elf
KERNEL_NESTED_WRONG_IMAGE_ELF := $(KERNEL_BUILD_DIR)/nested_wrong_image.elf
# GitHub issue #2495: one program linked at an address of each user window and
# at the usual one of GNU ld, which is refused.
KERNEL_FIXED_ADDRESS_O   := $(KERNEL_BUILD_DIR)/fixed_address_probe.o
KERNEL_FIXED_1G_ELF      := $(KERNEL_BUILD_DIR)/fixed_1g.elf
KERNEL_FIXED_2G_ELF      := $(KERNEL_BUILD_DIR)/fixed_2g.elf
KERNEL_FIXED_USUAL_ELF   := $(KERNEL_BUILD_DIR)/fixed_usual.elf
KERNEL_FIXED_ADDRESS_ELFS := $(KERNEL_FIXED_1G_ELF) $(KERNEL_FIXED_2G_ELF) $(KERNEL_FIXED_USUAL_ELF)
KERNEL_EXEC_ENOMEM_TKB   := $(KERNEL_DIR)/arch/arm64/kernel/exec_enomem_probe.tkb
KERNEL_EXEC_ENOMEM_O     := $(KERNEL_BUILD_DIR)/exec_enomem_probe.o
KERNEL_EXEC_ENOMEM_ELFS  := $(KERNEL_BUILD_DIR)/exec_enomem_cpu0.elf $(KERNEL_BUILD_DIR)/exec_enomem_cpu1.elf
KERNEL_TERMINAL_TKB      := $(KERNEL_DIR)/arch/arm64/kernel/terminal_probe.tkb
KERNEL_TERMINAL_O        := $(KERNEL_BUILD_DIR)/terminal_probe.o
KERNEL_TERMINAL_ELF      := $(KERNEL_BUILD_DIR)/termios.elf
KERNEL_SESSION_TKB       := $(KERNEL_DIR)/arch/arm64/kernel/session_probe.tkb
KERNEL_SESSION_O         := $(KERNEL_BUILD_DIR)/session_probe.o
KERNEL_SESSION_ELF       := $(KERNEL_BUILD_DIR)/session.elf
KERNEL_SESSION_CHECK_ELF := $(KERNEL_BUILD_DIR)/session_check.elf
KERNEL_NESTED_FIXTURES   := $(wildcard $(KERNEL_EXT2_FIXTURE_DIR)/nested/*)
KERNEL_RPI5_MAIN_O      := $(KERNEL_BUILD_DIR)/main.o
KERNEL_RPI5_MAIN_DEBUG_O := $(KERNEL_BUILD_DIR)/main.debug.o

$(KERNEL_RPI5_MAIN_O): $(KERNEL_FD_TABLE_TKB)
KERNEL_RPI5_ELF         := $(KERNEL_BUILD_DIR)/kernel.elf
# Not KERNEL_RPI5_SHELL_ELF: that name is run_kernel_shell_rpi5.sh's override,
# and a Makefile variable of the same name would replace the value a
# sub-make inherits (#1799: perf-weekly booted the test kernel).
KERNEL_RPI5_TEST_SHELL_ELF := $(KERNEL_BUILD_DIR)/kernel-shell.elf
KERNEL_RPI5_PRODUCTION_ELF := $(KERNEL_BUILD_DIR)/kernel-production.elf
KERNEL_RPI5_PRODUCTION_SHELL_ELF := $(KERNEL_BUILD_DIR)/kernel-production-shell.elf
KERNEL_RPI5_DEBUG_ELF   := $(KERNEL_BUILD_DIR)/kernel-debug.elf

# GitHub issue #1949: every link, assemble, kernel-object, image and image
# patch recipe records its inputs ($^) in $@.inputs, so
# scripts/kernel_elf_freshness.sh takes a kernel's source set from its use
# closure (these files, recursively, plus each Takibi object's
# facts/deps.d) instead of pruned directory trees.
# Only kernel/ targets record: linux_user binaries have no freshness guard.
# $(wildcard): $^ also holds a stale deps.d entry for a source since moved
# or deleted (make satisfies it through the deps.d's empty rule); it is not
# an input of this build.
record_inputs = $(if $(filter kernel/%,$@),printf '%s\n' $(wildcard $^) >$@.inputs,:)
# GitHub issue #1963: an output with no record (built before it existed) is
# rebuilt rather than refused at lane time.
include mk/kernel_records.mk

$(KERNEL_BUILD_DIR):
	mkdir -p $@

$(KERNEL_USER_BUILD_DIR):
	mkdir -p $@

# GitHub issues #1355, #1533: scripts/fetch_pinned.sh is the one way a rule
# downloads a package. It tries the cache, this project's release and the URL,
# and accepts only the pinned sha256. scripts/check_pinned_downloads.py
# refuses another download here, a *_URL with no *_SHA256 and a package that
# the release does not hold.
# Hosted jobs fetch their fixtures before toolchain setup to catch retired
# pins early. The later Linux and rootfs checks reuse the verified APKs.
.PHONY: kernel-fixture-static-apk kernel-fixture-apks
kernel-fixture-static-apk: $(KERNEL_BUSYBOX_APK)

kernel-fixture-apks: kernel-fixture-static-apk $(KERNEL_BUSYBOX_EXTRAS_APK) \
	$(KERNEL_MUSL_APK) $(KERNEL_UTIL_LINUX_MISC_APK) cpython-canary-packages \
	$(KERNEL_X86_64_BUSYBOX_APK) $(KERNEL_X86_64_BUSYBOX_EXTRAS_APK) \
	$(KERNEL_X86_64_MUSL_APK)

$(KERNEL_BUSYBOX_APK): | $(KERNEL_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_BUSYBOX_URL) $(KERNEL_BUSYBOX_SHA256) $@

$(KERNEL_BUSYBOX_STATIC): $(KERNEL_BUSYBOX_APK)
	tar -xOzf $< bin/busybox.static > $@
	chmod +x $@

$(KERNEL_BUSYBOX_EXTRAS_APK): | $(KERNEL_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_BUSYBOX_EXTRAS_URL) $(KERNEL_BUSYBOX_EXTRAS_SHA256) $@

$(KERNEL_BUSYBOX_EXTRAS): $(KERNEL_BUSYBOX_EXTRAS_APK)
	tar -xOzf $< bin/busybox-extras > $@
	chmod +x $@

$(KERNEL_UTIL_LINUX_MISC_APK): | $(KERNEL_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_UTIL_LINUX_MISC_URL) $(KERNEL_UTIL_LINUX_MISC_SHA256) $@

$(KERNEL_TASKSET): $(KERNEL_UTIL_LINUX_MISC_APK)
	tar -xOzf $< usr/bin/taskset > $@
	chmod +x $@

$(KERNEL_MUSL_APK): | $(KERNEL_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_MUSL_URL) $(KERNEL_MUSL_SHA256) $@

$(KERNEL_MUSL_LOADER): $(KERNEL_MUSL_APK)
	tar -xOzf $< lib/ld-musl-aarch64.so.1 > $@
	chmod +x $@

KERNEL_HTTPD_ELF_SHAPES_O := $(KERNEL_USER_BUILD_DIR)/httpd_elf_shapes.o
$(KERNEL_HTTPD_ELF_SHAPES_O): $(KERNEL_EXT2_FIXTURE_DIR)/httpd_elf_shapes.tkb $(TAKIBI) Makefile | $(KERNEL_USER_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $< $(KERNEL_RPI5_COMPILE_FLAGS) -o $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@
	$(record_inputs)

# Every ext2 image is built reproducibly (#890): libext2fs takes every
# timestamp it writes (inode times, superblock mtime/wtime/lastcheck) from
# E2FSPROGS_FAKE_TIME, exported to the whole recipe so no debugfs call
# falls back to the clock; mke2fs gets a fixed UUID and hash seed; files
# are added in recipe order. kernel-image-repro-check builds the images
# twice and fails on any byte difference.
KERNEL_EXT2_FAKE_TIME := 1700000000
# GitHub issue #1034: the ext2 equivalence script, generated from ops.eq.
KERNEL_EXT2_EQ_OPS := $(KERNEL_DIR)/tests/ext2_eq/ops.eq
KERNEL_EXT2_EQ_SH := $(KERNEL_USER_BUILD_DIR)/ext2-eq.sh
$(KERNEL_EXT2_EQ_SH): $(KERNEL_EXT2_EQ_OPS) scripts/ext2_eq.py | $(KERNEL_USER_BUILD_DIR)
	python3 scripts/ext2_eq.py gen-sh $< $@
KERNEL_EXT2_IMAGES := $(KERNEL_EXT2_IMAGE) $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_X86_64_EXT2_IMAGE)
# This make's own process id (a $(shell) child's parent), in every temporary a
# recipe writes beside its target. Two make levels building one stale target
# must not share a temporary: one recipe's mv or truncate ran under the other's
# e2cp and failed e2fsck (GitHub issue #1343). Each mv then installs a complete
# file. scripts/check_lane_kernel_prereqs.py refuses a temporary without it.
MAKE_PID := $(shell echo $$PPID)
$(KERNEL_EXT2_IMAGES): export E2FSPROGS_FAKE_TIME := $(KERNEL_EXT2_FAKE_TIME)

$(KERNEL_EXT2_IMAGE): Makefile $(KERNEL_EXT2_FIXTURE_DIR)/hello.txt $(KERNEL_EXT2_FIXTURE_DIR)/mutable.txt $(KERNEL_EXT2_FIXTURE_DIR)/index.html $(KERNEL_EXT2_FIXTURE_DIR)/about.html $(KERNEL_EXT2_FIXTURE_DIR)/icon.png $(KERNEL_EXT2_FIXTURE_DIR)/init.sh $(KERNEL_EXT2_FIXTURE_DIR)/fixtures.sh $(KERNEL_EXT2_FIXTURE_DIR)/httpd.sh $(KERNEL_EXT2_FIXTURE_DIR)/churn.sh $(KERNEL_EXT2_FIXTURE_DIR)/script-shebang.sh $(KERNEL_EXT2_FIXTURE_DIR)/script-interpreter-argument.sh $(KERNEL_EXT2_FIXTURE_DIR)/not-a-program $(KERNEL_EXT2_FIXTURE_DIR)/bad-interpreter.sh $(KERNEL_EXT2_FIXTURE_DIR)/crlf.sh $(KERNEL_EXT2_FIXTURE_DIR)/no-newline.sh $(KERNEL_EXT2_FIXTURE_DIR)/long-shebang.sh $(KERNEL_EXT2_FIXTURE_DIR)/inittab $(KERNEL_EXT2_FIXTURE_DIR)/large.txt $(KERNEL_EXT2_EQ_SH) $(KERNEL_USER_PAYLOAD_STRIPPED_ELF) $(KERNEL_BUSY_LOOP_A_ELF) $(KERNEL_BUSY_LOOP_B_ELF) $(KERNEL_BUSY_LOOP_PLACEMENT_REPORT_ELF) $(KERNEL_BUSY_LOOP_PLACEMENT_GUARD_ELF) $(KERNEL_BUSY_LOOP_PEER_SPIN_ELF) $(KERNEL_BUSY_LOOP_PEER_NET_WAKE_ELF) $(KERNEL_PEER_READ_ELF) $(KERNEL_CORE_READ_ELF) $(KERNEL_PEER_CONSOLE_ELF) $(KERNEL_PEER_TTY_ELF) $(KERNEL_PEER_SETTINGS_ELF) $(KERNEL_CLOEXEC_ELF) $(KERNEL_CLOEXEC_CHECK_ELF) $(KERNEL_PPOLL_PROBE_ELF) $(KERNEL_PIPE_PROBE_ELF) $(KERNEL_SOCKET_PROBE_ELF) $(KERNEL_PTY_PROBE_ELF) $(KERNEL_PIPE_CLOEXEC_CHECK_ELF) $(KERNEL_SYSCALL_FIXTURE_ELF) $(KERNEL_AFFINITY_ELF) $(KERNEL_SPREAD_ELF) $(KERNEL_MOVECOST_ELF) $(KERNEL_PEER_MUTATE_ELF) $(KERNEL_PROTOCOL_TRACE_ELF) $(KERNEL_PEER_EXEC_ELF) $(KERNEL_PEER_EXEC_IMAGE_ELF) $(KERNEL_PEER_FORK_ELF) $(KERNEL_PEER_SLEEP_ELF) $(KERNEL_SIGNAL_BOUNDARY_ELF) $(KERNEL_SIGNAL_TERMINAL_ELF) $(KERNEL_SIGNAL_TERMINAL_SKIP_ELF) $(KERNEL_NESTED_EXEC_ELF) $(KERNEL_NESTED_WRONG_IMAGE_ELF) $(KERNEL_FIXED_ADDRESS_ELFS) $(KERNEL_EXEC_ENOMEM_ELFS) $(KERNEL_SESSION_ELF) $(KERNEL_SESSION_CHECK_ELF) $(KERNEL_TERMINAL_ELF) $(KERNEL_NESTED_FIXTURES) $(KERNEL_BUSYBOX_STATIC) $(KERNEL_HTTPD_ELF_SHAPES_O) scripts/buildcheck_httpd_elf_shapes.py $(KERNEL_BUSYBOX_EXTRAS) $(KERNEL_MUSL_LOADER) $(KERNEL_TASKSET) $(KERNEL_LOAD_PROGRAMS)/stress-ng $(KERNEL_LOAD_PROGRAMS)/hackbench scripts/make_interp_probe_elf.py scripts/make_wide_span_elf.py | $(KERNEL_USER_BUILD_DIR)
	$(record_inputs)
	python3 scripts/buildcheck_httpd_elf_shapes.py $(KERNEL_HTTPD_ELF_SHAPES_O) $(KERNEL_BUSYBOX_EXTRAS) $(KERNEL_MUSL_LOADER)
	rm -f $@.$(MAKE_PID).tmp
	truncate -s 8388608 $@.$(MAKE_PID).tmp
	E2FSPROGS_FAKE_TIME=1700000000 mke2fs -q -t ext2 -b 1024 -I 128 -N 1024 -O none -F -U 00000000-0000-0000-0000-000000000177 -E hash_seed=00000000-0000-0000-0000-000000000890 $@.$(MAKE_PID).tmp 8192
	debugfs -w -R 'mkdir /etc' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /bin' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /lib' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /dev' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/hello.txt $@.$(MAKE_PID).tmp:/hello.txt
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/mutable.txt $@.$(MAKE_PID).tmp:/mutable.txt
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/index.html $@.$(MAKE_PID).tmp:/index.html
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/about.html $@.$(MAKE_PID).tmp:/about.html
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/icon.png $@.$(MAKE_PID).tmp:/icon.png
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/init.sh $@.$(MAKE_PID).tmp:/etc/init.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/httpd.sh $@.$(MAKE_PID).tmp:/bin/httpd.sh
	# GitHub issue #1801 (D1 (i)): the EL0 fixture runner, run by init.sh on
	# the test kernel and by the fixture disk's sysinit on the production one.
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/fixtures.sh $@.$(MAKE_PID).tmp:/bin/fixtures.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/churn.sh $@.$(MAKE_PID).tmp:/bin/churn.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/script-shebang.sh $@.$(MAKE_PID).tmp:/etc/script-shebang.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/script-interpreter-argument.sh $@.$(MAKE_PID).tmp:/bin/script-interpreter-argument.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/not-a-program $@.$(MAKE_PID).tmp:/etc/not-a-program
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/bad-interpreter.sh $@.$(MAKE_PID).tmp:/etc/bad-interpreter.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/crlf.sh $@.$(MAKE_PID).tmp:/etc/crlf.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/no-newline.sh $@.$(MAKE_PID).tmp:/etc/no-newline.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/long-shebang.sh $@.$(MAKE_PID).tmp:/etc/long-shebang.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/inittab $@.$(MAKE_PID).tmp:/etc/inittab
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/large.txt $@.$(MAKE_PID).tmp:/large.txt
	# GitHub issue #1034: the tier-B equivalence script the ash fixture runs.
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_EQ_SH) $@.$(MAKE_PID).tmp:/lib/ext2-eq.sh
	dd if=/dev/zero bs=98304 count=1 status=none | tr '\0' Z >$@.$(MAKE_PID).peer_read.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).peer_read.tmp $@.$(MAKE_PID).tmp:/peer-read.bin
	rm -f $@.$(MAKE_PID).peer_read.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSYBOX_STATIC) $@.$(MAKE_PID).tmp:/bin/busybox.static
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSYBOX_EXTRAS) $@.$(MAKE_PID).tmp:/bin/busybox-extras
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_MUSL_LOADER) $@.$(MAKE_PID).tmp:/lib/ld-musl-aarch64.so.1
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_TASKSET) $@.$(MAKE_PID).tmp:/bin/taskset
	@# #1723: ash.stdin patches byte 152 (PT_INTERP p_filesz) of a copy.
	python3 -c 'import struct,sys; b=open(sys.argv[1],"rb").read(); assert b[152:160]==struct.pack("<Q",26) and struct.unpack_from("<I",b,152-0x20)[0]==3, "taskset PT_INTERP p_filesz moved from byte 152"' $(KERNEL_TASKSET)
	python3 scripts/make_interp_probe_elf.py /lib/ld-none-aarch64.so.1 $@.$(MAKE_PID).interp_absent.tmp
	python3 scripts/make_interp_probe_elf.py /bin/busybox.static $@.$(MAKE_PID).interp_other.tmp
	python3 scripts/make_interp_probe_elf.py --span 0x10001000 /bin/busybox.static $@.$(MAKE_PID).wide_span.tmp
	python3 scripts/make_wide_span_elf.py 0x300000 $@.$(MAKE_PID).wide_run.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).interp_absent.tmp $@.$(MAKE_PID).tmp:/etc/interp-absent
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).interp_other.tmp $@.$(MAKE_PID).tmp:/etc/interp-other
	rm -f $@.$(MAKE_PID).interp_absent.tmp $@.$(MAKE_PID).interp_other.tmp
	dd if=/dev/zero bs=13311 count=1 status=none | tr '\0' Z >$@.$(MAKE_PID).read_indirect.tmp
	printf '\n' >>$@.$(MAKE_PID).read_indirect.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).read_indirect.tmp $@.$(MAKE_PID).tmp:/read_indirect.txt
	rm -f $@.$(MAKE_PID).read_indirect.tmp
	printf 'removable\n' >$@.$(MAKE_PID).removable.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).removable.tmp $@.$(MAKE_PID).tmp:/etc/gone
	rm -f $@.$(MAKE_PID).removable.tmp
	printf 'mva\n' >$@.$(MAKE_PID).mva.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).mva.tmp $@.$(MAKE_PID).tmp:/etc/mva
	printf 'mvb\n' >$@.$(MAKE_PID).mvb.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).mvb.tmp $@.$(MAKE_PID).tmp:/etc/mvb
	rm -f $@.$(MAKE_PID).mva.tmp $@.$(MAKE_PID).mvb.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_USER_PAYLOAD_STRIPPED_ELF) $@.$(MAKE_PID).tmp:/bin/user_payload
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_A_ELF) $@.$(MAKE_PID).tmp:/bin/busy-a
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_B_ELF) $@.$(MAKE_PID).tmp:/bin/busy-b
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_PLACEMENT_REPORT_ELF) $@.$(MAKE_PID).tmp:/etc/placement-report
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_PLACEMENT_GUARD_ELF) $@.$(MAKE_PID).tmp:/etc/placement-guard
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_PEER_SPIN_ELF) $@.$(MAKE_PID).tmp:/bin/peer-spin
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUSY_LOOP_PEER_NET_WAKE_ELF) $@.$(MAKE_PID).tmp:/bin/peer-net-wake
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_READ_ELF) $@.$(MAKE_PID).tmp:/bin/peer-read
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_CORE_READ_ELF) $@.$(MAKE_PID).tmp:/bin/core-read
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_CONSOLE_ELF) $@.$(MAKE_PID).tmp:/bin/peer-console
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_TTY_ELF) $@.$(MAKE_PID).tmp:/bin/peer-tty
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_SETTINGS_ELF) $@.$(MAKE_PID).tmp:/bin/peer-settings
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_CLOEXEC_ELF) $@.$(MAKE_PID).tmp:/bin/cloexec
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_CLOEXEC_CHECK_ELF) $@.$(MAKE_PID).tmp:/bin/cloexec-check
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PPOLL_PROBE_ELF) $@.$(MAKE_PID).tmp:/bin/ppoll-probe
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PIPE_PROBE_ELF) $@.$(MAKE_PID).tmp:/bin/pipe-probe
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SOCKET_PROBE_ELF) $@.$(MAKE_PID).tmp:/bin/socket-probe
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PTY_PROBE_ELF) $@.$(MAKE_PID).tmp:/bin/pty-probe
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SYSCALL_FIXTURE_ELF) $@.$(MAKE_PID).tmp:/lib/syscall-fixture
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PIPE_CLOEXEC_CHECK_ELF) $@.$(MAKE_PID).tmp:/bin/pipe-cloexec-check
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_AFFINITY_ELF) $@.$(MAKE_PID).tmp:/bin/affinity
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SPREAD_ELF) $@.$(MAKE_PID).tmp:/bin/spread
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_MOVECOST_ELF) $@.$(MAKE_PID).tmp:/bin/movecost
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_MUTATE_ELF) $@.$(MAKE_PID).tmp:/bin/peer-mutate
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PROTOCOL_TRACE_ELF) $@.$(MAKE_PID).tmp:/bin/protocol-trace
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_EXEC_ELF) $@.$(MAKE_PID).tmp:/bin/peer-exec
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_EXEC_IMAGE_ELF) $@.$(MAKE_PID).tmp:/bin/peer-exec-image
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_FORK_ELF) $@.$(MAKE_PID).tmp:/bin/peer-fork
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_PEER_SLEEP_ELF) $@.$(MAKE_PID).tmp:/bin/peer-sleep
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SIGNAL_BOUNDARY_ELF) $@.$(MAKE_PID).tmp:/bin/signal-boundary
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SIGNAL_TERMINAL_ELF) $@.$(MAKE_PID).tmp:/bin/signal-terminal
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SIGNAL_TERMINAL_SKIP_ELF) $@.$(MAKE_PID).tmp:/bin/signal-terminal-skip
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_TERMINAL_ELF) $@.$(MAKE_PID).tmp:/bin/termios
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SESSION_ELF) $@.$(MAKE_PID).tmp:/bin/session
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_SESSION_CHECK_ELF) $@.$(MAKE_PID).tmp:/bin/session-check
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_NESTED_EXEC_ELF) $@.$(MAKE_PID).tmp:/bin/nested-exec
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUILD_DIR)/exec_enomem_cpu0.elf $@.$(MAKE_PID).tmp:/bin/exenom0
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_BUILD_DIR)/exec_enomem_cpu1.elf $@.$(MAKE_PID).tmp:/bin/exenom1
	E2FSPROGS_FAKE_TIME=1700000000 e2mkdir $@.$(MAKE_PID).tmp:/nested
	@set -e; for fixture in $(KERNEL_NESTED_FIXTURES); do \
	    E2FSPROGS_FAKE_TIME=1700000000 e2cp $$fixture $@.$(MAKE_PID).tmp:/nested/$$(basename $$fixture); \
	done
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_FIXED_USUAL_ELF) $@.$(MAKE_PID).tmp:/nested/et-exec
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_FIXED_1G_ELF) $@.$(MAKE_PID).tmp:/nested/fixed-1g
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_FIXED_2G_ELF) $@.$(MAKE_PID).tmp:/nested/fixed-2g
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).wide_span.tmp $@.$(MAKE_PID).tmp:/nested/wide-span
	# #1065: an image named like a BusyBox applet, which the nested probe
	# passes as argv[0] while execve's pathname is /bin/sh.
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_NESTED_WRONG_IMAGE_ELF) $@.$(MAKE_PID).tmp:/nested/sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).wide_run.tmp $@.$(MAKE_PID).tmp:/nested/wide-run
	rm -f $@.$(MAKE_PID).wide_span.tmp $@.$(MAKE_PID).wide_run.tmp
	@set -e; for fixture in $(KERNEL_NESTED_FIXTURES); do \
	    debugfs -w -R "set_inode_field /nested/$$(basename $$fixture) mode 0100755" $@.$(MAKE_PID).tmp >/dev/null 2>&1; \
	done
	debugfs -w -R 'set_inode_field /nested/noexec mode 0100644' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/termios mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/session mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/session-check mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/nested-exec mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/exenom0 mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/exenom1 mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busybox.static mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busybox-extras mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /lib/ld-musl-aarch64.so.1 mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/taskset mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_LOAD_PROGRAMS)/stress-ng $@.$(MAKE_PID).tmp:/bin/stress-ng
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_LOAD_PROGRAMS)/hackbench $@.$(MAKE_PID).tmp:/bin/hackbench
	debugfs -w -R 'set_inode_field /bin/stress-ng mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/hackbench mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	# The 8 MiB extent is one full block group (#1998). /pad holds what the content does not need, because the boot
	# fixture fills every free block before its ENOSPC checks: it refuses more
	# than 540, and each one costs boot time. /pad is the room for new
	# programs: shrink it by the blocks that one takes. Its 2077 data blocks
	# need 10 pointer blocks.
	head -c 2126848 /dev/zero >$@.$(MAKE_PID).pad.tmp
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $@.$(MAKE_PID).pad.tmp $@.$(MAKE_PID).tmp:/pad
	rm -f $@.$(MAKE_PID).pad.tmp
	# Execute-only file for the maintained access/faccessat R_OK and W_OK checks.
	debugfs -w -R 'set_inode_field /etc/interp-absent mode 0100111' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/interp-other mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/et-exec mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/fixed-1g mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/fixed-2g mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/wide-span mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /nested/wide-run mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/init.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/httpd.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/fixtures.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/churn.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/script-shebang.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/script-interpreter-argument.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/not-a-program mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/bad-interpreter.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/crlf.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/no-newline.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/long-shebang.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/user_payload mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busy-a mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busy-b mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/placement-report mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /etc/placement-guard mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-spin mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-net-wake mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-read mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/core-read mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-console mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-tty mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-settings mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/cloexec mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/cloexec-check mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/ppoll-probe mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/pipe-probe mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/socket-probe mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/pty-probe mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /lib/syscall-fixture mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/pipe-cloexec-check mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/affinity mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/spread mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/movecost mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-mutate mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/protocol-trace mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-exec mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-exec-image mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-fork mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/peer-sleep mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/signal-boundary mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/signal-terminal mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/signal-terminal-skip mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /latest hello.txt' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	# GitHub issue #2627: symlink fixtures for path lookup, readlinkat and lstat.
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/symlink-file ../hello.txt' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/symlink-dir ../bin' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/symlink-root ..' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/abslink /hello.txt' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/dangling missing' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/loop-a loop-b' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 debugfs -w -R 'symlink /lib/loop-b loop-a' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	# /bin outgrew its one block with /bin/pipe-probe (GitHub issue #1042), and
	# debugfs's link does not grow a directory. Grown here, after every file
	# is in place, so no earlier allocation moves.
	debugfs -w -R 'expand /bin' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/busybox' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/sh' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/cat' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/uname' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/od' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/echo' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/ls' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/ps' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/dmesg' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/mkdir' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/rmdir' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/rm' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/mv' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/cal' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/nproc' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox.static /bin/sleep' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox-extras /bin/httpd' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /many' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'expand /many' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	for index in $$(seq -w 0 19); do \
		debugfs -w -R "link /bin/busybox.static /many/entry-$$index" $@.$(MAKE_PID).tmp >/dev/null 2>&1; \
	done
	debugfs -w -R 'set_inode_field /bin/busybox.static links_count 37' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busybox-extras links_count 2' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /hello.txt /etc/hlink' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /hello.txt links_count 2' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2fsck -fn $@.$(MAKE_PID).tmp >/dev/null
	python3 scripts/ext2_fixed_times.py $@.$(MAKE_PID).tmp $(KERNEL_EXT2_FAKE_TIME)
	python3 scripts/check_ext2_image_free_blocks.py $@.$(MAKE_PID).tmp
	python3 scripts/slowcheck_ext2_image_no_dev_null.py $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@

$(KERNEL_SHELL_EXT2_IMAGE): $(KERNEL_EXT2_IMAGE) \
	$(KERNEL_EXT2_FIXTURE_DIR)/inittab.shell $(KERNEL_EXT2_FIXTURE_DIR)/restart.sh \
	$(KERNEL_EXT2_FIXTURE_DIR)/load.sh $(KERNEL_EXT2_FIXTURE_DIR)/load-job.sh \
	$(KERNEL_EXT2_FIXTURE_DIR)/passwd $(KERNEL_EXT2_FIXTURE_DIR)/group \
	$(KERNEL_HANG_CORE_ELF)
	cp $(KERNEL_EXT2_IMAGE) $@.$(MAKE_PID).tmp
	$(record_inputs)
	debugfs -w -R 'rm /etc/inittab' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 \
		e2cp $(KERNEL_EXT2_FIXTURE_DIR)/inittab.shell $@.$(MAKE_PID).tmp:/etc/inittab
	E2FSPROGS_FAKE_TIME=1700000000 \
		e2cp $(KERNEL_EXT2_FIXTURE_DIR)/restart.sh $@.$(MAKE_PID).tmp:/etc/restart.sh
	debugfs -w -R 'set_inode_field /etc/restart.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/load.sh $@.$(MAKE_PID).tmp:/bin/load.sh
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/load-job.sh $@.$(MAKE_PID).tmp:/bin/load-job.sh
	debugfs -w -R 'set_inode_field /bin/load.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/load-job.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	# GitHub issue #1176: load.sh runs stress-ng as `load` through su.
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/passwd $@.$(MAKE_PID).tmp:/etc/passwd
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_EXT2_FIXTURE_DIR)/group $@.$(MAKE_PID).tmp:/etc/group
	# GitHub issue #980: in /lib, which no ash listing shows.
	E2FSPROGS_FAKE_TIME=1700000000 e2cp $(KERNEL_HANG_CORE_ELF) $@.$(MAKE_PID).tmp:/lib/hang-core
	debugfs -w -R 'set_inode_field /lib/hang-core mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	# GitHub issue #1158 (D68): load.sh runs stress-ng as the non-root
	# `load` user, and mke2fs's default 5% root reserve (409 blocks) exceeds
	# the image's free blocks, so Linux refused every unprivileged write
	# (exec ENOSPC). Takibi has no uid model and ignored the reserve.
	tune2fs -r 0 $@.$(MAKE_PID).tmp >/dev/null
	python3 scripts/ext2_fixed_times.py $@.$(MAKE_PID).tmp $(KERNEL_EXT2_FAKE_TIME)
	e2fsck -fn $@.$(MAKE_PID).tmp >/dev/null
	mv $@.$(MAKE_PID).tmp $@

$(KERNEL_X86_64_USER_BUILD_DIR):
	mkdir -p $@

$(KERNEL_X86_64_BUSYBOX_APK): | $(KERNEL_X86_64_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_X86_64_BUSYBOX_URL) $(KERNEL_X86_64_BUSYBOX_SHA256) $@

$(KERNEL_X86_64_BUSYBOX_STATIC): $(KERNEL_X86_64_BUSYBOX_APK)
	tar -xOzf $< bin/busybox.static > $@
	chmod 0755 $@

$(KERNEL_X86_64_BUSYBOX_EXTRAS_APK): | $(KERNEL_X86_64_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_X86_64_BUSYBOX_EXTRAS_URL) $(KERNEL_X86_64_BUSYBOX_EXTRAS_SHA256) $@

$(KERNEL_X86_64_BUSYBOX_EXTRAS): $(KERNEL_X86_64_BUSYBOX_EXTRAS_APK)
	tar -xOzf $< bin/busybox-extras > $@
	chmod 0755 $@

$(KERNEL_X86_64_MUSL_APK): | $(KERNEL_X86_64_USER_BUILD_DIR)
	scripts/fetch_pinned.sh $(KERNEL_X86_64_MUSL_URL) $(KERNEL_X86_64_MUSL_SHA256) $@

$(KERNEL_X86_64_MUSL_LOADER): $(KERNEL_X86_64_MUSL_APK)
	tar -xOzf $< lib/ld-musl-x86_64.so.1 > $@
	chmod 0755 $@

# GitHub issue #2676: the AMD64 root for an interactive boot (inittab.shell):
# only the pinned programs and /etc. No kernel reads it yet.
$(KERNEL_X86_64_EXT2_IMAGE): Makefile \
	$(KERNEL_X86_64_BUSYBOX_STATIC) $(KERNEL_X86_64_BUSYBOX_EXTRAS) \
	$(KERNEL_X86_64_MUSL_LOADER) $(KERNEL_EXT2_FIXTURE_DIR)/inittab.shell \
	$(KERNEL_EXT2_FIXTURE_DIR)/restart.sh $(KERNEL_EXT2_FIXTURE_DIR)/passwd \
	$(KERNEL_EXT2_FIXTURE_DIR)/group $(KERNEL_EXT2_FIXTURE_DIR)/hello.txt \
	$(KERNEL_EXT2_FIXTURE_DIR)/index.html \
	| $(KERNEL_X86_64_USER_BUILD_DIR)
	rm -f $@.$(MAKE_PID).tmp
	truncate -s 4194304 $@.$(MAKE_PID).tmp
	mke2fs -q -t ext2 -b 1024 -I 128 -N 128 -O none -F -U 00000000-0000-0000-0000-000000000177 -E hash_seed=00000000-0000-0000-0000-000000000890 $@.$(MAKE_PID).tmp 4096
	debugfs -w -R 'mkdir /etc' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /bin' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /lib' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'mkdir /dev' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2cp $(KERNEL_X86_64_BUSYBOX_STATIC) $@.$(MAKE_PID).tmp:/bin/busybox.static
	debugfs -w -R 'set_inode_field /bin/busybox.static mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2cp $(KERNEL_X86_64_BUSYBOX_EXTRAS) $@.$(MAKE_PID).tmp:/bin/busybox-extras
	debugfs -w -R 'set_inode_field /bin/busybox-extras mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2cp $(KERNEL_X86_64_MUSL_LOADER) $@.$(MAKE_PID).tmp:/lib/ld-musl-x86_64.so.1
	debugfs -w -R 'set_inode_field /lib/ld-musl-x86_64.so.1 mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/inittab.shell $@.$(MAKE_PID).tmp:/etc/inittab
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/restart.sh $@.$(MAKE_PID).tmp:/etc/restart.sh
	debugfs -w -R 'set_inode_field /etc/restart.sh mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/passwd $@.$(MAKE_PID).tmp:/etc/passwd
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/group $@.$(MAKE_PID).tmp:/etc/group
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/hello.txt $@.$(MAKE_PID).tmp:/hello.txt
	e2cp $(KERNEL_EXT2_FIXTURE_DIR)/index.html $@.$(MAKE_PID).tmp:/index.html
	@set -e; for name in $(KERNEL_X86_64_BUSYBOX_LINKS); do \
	    debugfs -w -R "link /bin/busybox.static /bin/$$name" $@.$(MAKE_PID).tmp >/dev/null 2>&1; \
	done
	debugfs -w -R 'set_inode_field /bin/busybox.static links_count '$$(($(words $(KERNEL_X86_64_BUSYBOX_LINKS)) + 1)) $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'link /bin/busybox-extras /bin/httpd' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	debugfs -w -R 'set_inode_field /bin/busybox-extras links_count 2' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	python3 scripts/ext2_fixed_times.py $@.$(MAKE_PID).tmp $(KERNEL_EXT2_FAKE_TIME)
	e2fsck -fn $@.$(MAKE_PID).tmp >/dev/null
	mv $@.$(MAKE_PID).tmp $@

# GitHub issue #1801 (S1): the production fixture disk. The shell image with
# an inittab whose sysinit step runs the EL0 fixture runner (/bin/fixtures.sh,
# on every test disk since S2) to completion
# before the shell starts. kernelcheck-dma-qemu's production boot boots
# kernel-production.elf on it; scripts/production_fixtures_verdict.py reads
# the runner's lines from the transcript.
KERNEL_FIXTURES_EXT2_IMAGE := $(KERNEL_USER_BUILD_DIR)/ext2-fixtures.img
$(KERNEL_FIXTURES_EXT2_IMAGE): $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_SYSCALL_UNLISTED_ELF) \
	$(KERNEL_EXT2_FIXTURE_DIR)/inittab.fixtures
	cp $(KERNEL_SHELL_EXT2_IMAGE) $@.$(MAKE_PID).tmp
	debugfs -w -R 'rm /etc/inittab' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	E2FSPROGS_FAKE_TIME=1700000000 \
		e2cp $(KERNEL_EXT2_FIXTURE_DIR)/inittab.fixtures $@.$(MAKE_PID).tmp:/etc/inittab
	E2FSPROGS_FAKE_TIME=1700000000 \
		e2cp $(KERNEL_SYSCALL_UNLISTED_ELF) $@.$(MAKE_PID).tmp:/lib/syscall-unlisted
	debugfs -w -R 'set_inode_field /lib/syscall-unlisted mode 0100755' $@.$(MAKE_PID).tmp >/dev/null 2>&1
	python3 scripts/ext2_fixed_times.py $@.$(MAKE_PID).tmp $(KERNEL_EXT2_FAKE_TIME)
	e2fsck -fn $@.$(MAKE_PID).tmp >/dev/null
	mv $@.$(MAKE_PID).tmp $@

$(KERNEL_LOAD_PROGRAMS)/stress-ng $(KERNEL_LOAD_PROGRAMS)/hackbench &: scripts/build_load_programs.sh
	bash scripts/build_load_programs.sh $(KERNEL_LOAD_PROGRAMS)

$(KERNEL_RPI5_ENTRY_O): $(KERNEL_RPI5_ENTRY_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_USER_ENTRY_O): $(KERNEL_RPI5_USER_ENTRY_S) $(KERNEL_RPI5_EXC_CONTEXT) $(KERNEL_EXC_CONTEXT_OFFSETS) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_FPSIMD_O): $(KERNEL_RPI5_FPSIMD_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_PMU_O): $(KERNEL_PMU_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_CALLER_FRAME_O): $(KERNEL_CALLER_FRAME_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_CACHE_GEOMETRY_O): $(KERNEL_CACHE_GEOMETRY_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

# Every standalone EL0 Takibi object emits an audit and passes the same
# per-file raw-dereference ratchet as the kernel objects. Entry points are
# the only per-payload compilation option.
KERNEL_RAW_DEREF_DEPS := Makefile scripts/measure_trusted_base.py scripts/raw_deref_budget.tsv

define KERNEL_EL0_COMPILE
	$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) $< --target $(RPI5_TARGET) --cpu $(RPI5_CPU) --no-frame-pointers $(if $(2),,--no-function-sections) $(foreach entry,$(1),--external-entry $(entry)) --require-ir --facts $@.facts -o $@
	$(record_inputs)
	python3 scripts/measure_trusted_base.py --check-raw-deref el0 $@.facts/rawderef.tsv $@.facts/deps.d
endef

# GitHub issue #241: the EL0 syscall-ABI test payload, compiled/linked
# standalone (never linked into kernel.elf itself) as a real static-PIE ELF
# and placed in the ext2 fixture image (KERNEL_EXT2_IMAGE below), loaded
# through the kernel's general-purpose ELF loader like busybox-static-pie
# rather than a custom flat-binary/embed_file mechanism. -pie
# --no-dynamic-linker (no linker script) is sufficient: this payload has no
# writable globals (enforced by buildcheck_user_payload_no_rw_globals.py below),
# so the resulting ET_DYN ELF has zero dynamic relocations -- verified
# empirically before this rule existed (see HISTORY.md's #241 entry).
$(KERNEL_RPI5_USER_PAYLOAD_TKB_O): $(KERNEL_RPI5_USER_PAYLOAD_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,initial_user_payload sigaltstack_probe_alone shared_mapping_probe_alone mmap_region_probe_alone file_mmap_probe_alone maps_probe_alone thread_probe_alone thread_probe_run thread_signal_probe_alone realtime_clock_probe_alone itimer_probe_alone credentials_probe_alone getrandom_probe_alone path_slash_probe_alone positioned_io_probe_alone file_lock_probe_alone file_attribute_probe_alone descriptor_flags_probe_alone signal_conformance_probe_alone sigchld_siginfo_probe_alone signal_xfail_probe_alone)

-include $(KERNEL_RPI5_USER_PAYLOAD_TKB_O).facts/deps.d

$(KERNEL_RPI5_USER_PAYLOAD_ASM_O): $(KERNEL_RPI5_USER_PAYLOAD_ASM_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

# Deliberately invalid descriptors belong only to user_payload ABI fixtures.
$(KERNEL_USER_PAYLOAD_READV_O): $(KERNEL_USER_PAYLOAD_READV_S) | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_RPI5_USER_PAYLOAD_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e initial_user_payload $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

# Linked from the objects, not stripped from the ELF above: the reproducible
# image check rebuilds and restores an image's ELFs and their objects only.
# The ELF with symbols is still built, for a failure's evidence.
$(KERNEL_USER_PAYLOAD_STRIPPED_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) | $(KERNEL_RPI5_USER_PAYLOAD_ELF)
	$(LLD) -pie --no-dynamic-linker --strip-all -e initial_user_payload $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)

$(KERNEL_SIGALTSTACK_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e sigaltstack_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SHARED_MAPPING_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e shared_mapping_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_MMAP_REGION_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e mmap_region_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_FILE_MMAP_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e file_mmap_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_MAPS_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e maps_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_THREAD_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e thread_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_THREAD_SIGNAL_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e thread_signal_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_CLOCK_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e realtime_clock_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_ITIMER_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e itimer_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
$(KERNEL_CREDENTIALS_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e credentials_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_GETRANDOM_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e getrandom_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_PATH_SLASH_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e path_slash_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_POSITIONED_IO_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e positioned_io_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_FILE_LOCK_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e file_lock_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_FILE_ATTRIBUTE_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e file_attribute_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_DESCRIPTOR_FLAGS_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e descriptor_flags_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_SIGNAL_CONFORMANCE_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e signal_conformance_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_SIGCHLD_SIGINFO_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e sigchld_siginfo_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@
$(KERNEL_SIGNAL_XFAIL_LINUX_ELF): $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O)
	$(LLD) -pie --no-dynamic-linker -e signal_xfail_probe_alone $(KERNEL_RPI5_USER_PAYLOAD_TKB_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O) $(KERNEL_USER_PAYLOAD_READV_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

# GitHub issue #448: the CPU-bound pair /etc/inittab starts. One source and
# one object, linked twice with different ELF entry points, so /bin/busy-a
# and /bin/busy-b are separate images that need no argv parsing to know
# which of the two inittab entries they are. Same static-PIE shape and same
# no-writable-globals rule as the payload above.
$(KERNEL_BUSY_LOOP_O): $(KERNEL_BUSY_LOOP_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,busy_loop_a busy_loop_b busy_loop_placement_report busy_loop_placement_guard busy_loop_peer_spin busy_loop_peer_net_wake)

-include $(KERNEL_BUSY_LOOP_O).facts/deps.d

$(KERNEL_BUSY_LOOP_A_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_a $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_BUSY_LOOP_B_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_b $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_BUSY_LOOP_PLACEMENT_REPORT_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_placement_report $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_BUSY_LOOP_PLACEMENT_GUARD_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_placement_guard $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_BUSY_LOOP_PEER_SPIN_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_peer_spin $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_BUSY_LOOP_PEER_NET_WAKE_ELF): $(KERNEL_BUSY_LOOP_O)
	$(LLD) -pie --no-dynamic-linker -e busy_loop_peer_net_wake $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_READ_O): $(KERNEL_PEER_READ_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_read core_read peer_console peer_tty)

-include $(KERNEL_PEER_READ_O).facts/deps.d

# No symbols in this ELF and the ones below from the same object: the fixture
# image holds them, and its free blocks have a floor.
$(KERNEL_PEER_READ_ELF): $(KERNEL_PEER_READ_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e peer_read $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_CORE_READ_ELF): $(KERNEL_PEER_READ_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e core_read $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_CONSOLE_ELF): $(KERNEL_PEER_READ_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e peer_console $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_TTY_ELF): $(KERNEL_PEER_READ_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e peer_tty $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_SETTINGS_O): $(KERNEL_PEER_SETTINGS_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_settings)

-include $(KERNEL_PEER_SETTINGS_O).facts/deps.d

$(KERNEL_PEER_SETTINGS_ELF): $(KERNEL_PEER_SETTINGS_O)
	$(LLD) -pie --no-dynamic-linker -e peer_settings $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_CLOEXEC_O): $(KERNEL_CLOEXEC_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,cloexec_probe cloexec_check)

-include $(KERNEL_CLOEXEC_O).facts/deps.d

$(KERNEL_CLOEXEC_ELF): $(KERNEL_CLOEXEC_O)
	$(LLD) -pie --no-dynamic-linker -e cloexec_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_CLOEXEC_CHECK_ELF): $(KERNEL_CLOEXEC_O)
	$(LLD) -pie --no-dynamic-linker -e cloexec_check $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PPOLL_PROBE_O): $(KERNEL_PPOLL_PROBE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,ppoll_probe)

-include $(KERNEL_PPOLL_PROBE_O).facts/deps.d

$(KERNEL_PPOLL_PROBE_ELF): $(KERNEL_PPOLL_PROBE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e ppoll_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PIPE_PROBE_O): $(KERNEL_PIPE_PROBE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,pipe_probe pipe_cloexec_check)

-include $(KERNEL_PIPE_PROBE_O).facts/deps.d

# No symbols in this ELF and the ones below from the same object: the fixture
# image holds them, and its free blocks have a floor.
$(KERNEL_PIPE_PROBE_ELF): $(KERNEL_PIPE_PROBE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e pipe_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SOCKET_PROBE_O): $(KERNEL_SOCKET_PROBE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,socket_probe)

-include $(KERNEL_SOCKET_PROBE_O).facts/deps.d

$(KERNEL_SOCKET_PROBE_ELF): $(KERNEL_SOCKET_PROBE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e socket_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PTY_PROBE_O): $(KERNEL_PTY_PROBE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,pty_probe)

-include $(KERNEL_PTY_PROBE_O).facts/deps.d

$(KERNEL_PTY_PROBE_ELF): $(KERNEL_PTY_PROBE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e pty_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PIPE_CLOEXEC_CHECK_ELF): $(KERNEL_PIPE_PROBE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e pipe_cloexec_check $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SYSCALL_FIXTURE_O): $(KERNEL_SYSCALL_FIXTURE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,syscall_fixture syscall_unlisted)

-include $(KERNEL_SYSCALL_FIXTURE_O).facts/deps.d

$(KERNEL_SYSCALL_FIXTURE_ELF): $(KERNEL_SYSCALL_FIXTURE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e syscall_fixture $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

# GitHub issue #1725: the numbers that must answer ENOSYS, for the production
# fixture disk alone.
$(KERNEL_SYSCALL_UNLISTED_ELF): $(KERNEL_SYSCALL_FIXTURE_O)
	$(LLD) -pie --no-dynamic-linker -e syscall_unlisted $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_AFFINITY_O): $(KERNEL_AFFINITY_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,affinity_probe)

-include $(KERNEL_AFFINITY_O).facts/deps.d

$(KERNEL_AFFINITY_ELF): $(KERNEL_AFFINITY_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e affinity_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SPREAD_O): $(KERNEL_SPREAD_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,spread_probe)

-include $(KERNEL_SPREAD_O).facts/deps.d

$(KERNEL_SPREAD_ELF): $(KERNEL_SPREAD_O)
	$(LLD) -pie --no-dynamic-linker -e spread_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_MOVECOST_O): $(KERNEL_MOVECOST_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,movecost_probe)

-include $(KERNEL_MOVECOST_O).facts/deps.d

$(KERNEL_MOVECOST_ELF): $(KERNEL_MOVECOST_O)
	$(LLD) -pie --no-dynamic-linker -e movecost_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_MUTATE_O): $(KERNEL_PEER_MUTATE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_mutate)

-include $(KERNEL_PEER_MUTATE_O).facts/deps.d

$(KERNEL_PEER_MUTATE_ELF): $(KERNEL_PEER_MUTATE_O)
	$(LLD) -pie --no-dynamic-linker -e peer_mutate $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PROTOCOL_TRACE_O): $(KERNEL_PROTOCOL_TRACE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,protocol_trace_probe)

-include $(KERNEL_PROTOCOL_TRACE_O).facts/deps.d

# No symbols: the fixture image holds this ELF, and its free blocks have a
# floor (GitHub issue #658).
$(KERNEL_PROTOCOL_TRACE_ELF): $(KERNEL_PROTOCOL_TRACE_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e protocol_trace_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_EXEC_O): $(KERNEL_PEER_EXEC_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_exec peer_exec_image)

-include $(KERNEL_PEER_EXEC_O).facts/deps.d

$(KERNEL_PEER_EXEC_ELF): $(KERNEL_PEER_EXEC_O)
	$(LLD) -pie --no-dynamic-linker -e peer_exec $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_EXEC_IMAGE_ELF): $(KERNEL_PEER_EXEC_O)
	$(LLD) -pie --no-dynamic-linker -e peer_exec_image $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_TERMINAL_O): $(KERNEL_TERMINAL_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,terminal_probe)

-include $(KERNEL_TERMINAL_O).facts/deps.d

$(KERNEL_TERMINAL_ELF): $(KERNEL_TERMINAL_O) $(KERNEL_RPI5_USER_PAYLOAD_ASM_O)
	$(LLD) -pie --no-dynamic-linker --strip-all -e terminal_probe $^ -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SESSION_O): $(KERNEL_SESSION_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,session_probe session_check)

-include $(KERNEL_SESSION_O).facts/deps.d

$(KERNEL_SESSION_ELF): $(KERNEL_SESSION_O)
	$(LLD) -pie --no-dynamic-linker -e session_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SESSION_CHECK_ELF): $(KERNEL_SESSION_O)
	$(LLD) -pie --no-dynamic-linker -e session_check $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_NESTED_EXEC_O): $(KERNEL_NESTED_EXEC_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,nested_exec_probe nested_exec_wrong_image)

-include $(KERNEL_NESTED_EXEC_O).facts/deps.d

$(KERNEL_NESTED_EXEC_ELF): $(KERNEL_NESTED_EXEC_O)
	$(LLD) -pie --no-dynamic-linker -e nested_exec_probe $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_NESTED_WRONG_IMAGE_ELF): $(KERNEL_NESTED_EXEC_O)
	$(LLD) -pie --no-dynamic-linker -e nested_exec_wrong_image $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_FIXED_ADDRESS_O): $(KERNEL_DIR)/arch/arm64/kernel/fixed_address_probe.S | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) -triple=$(RPI5_TARGET) -filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_FIXED_1G_ELF): FIXED_BASE := 0x40010000
$(KERNEL_FIXED_2G_ELF): FIXED_BASE := 0x80010000
$(KERNEL_FIXED_USUAL_ELF): FIXED_BASE := 0x400000
$(KERNEL_FIXED_ADDRESS_ELFS): $(KERNEL_FIXED_ADDRESS_O)
	$(LLD) -static -s -z max-page-size=4096 --image-base=$(FIXED_BASE) $< -o $@
	$(record_inputs)

$(KERNEL_EXEC_ENOMEM_O): $(KERNEL_EXEC_ENOMEM_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,exec_enomem_cpu0 exec_enomem_cpu1)

-include $(KERNEL_EXEC_ENOMEM_O).facts/deps.d

$(KERNEL_BUILD_DIR)/exec_enomem_cpu%.elf: $(KERNEL_EXEC_ENOMEM_O)
	$(LLD) -pie --no-dynamic-linker -e exec_enomem_cpu$* $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SIGNAL_BOUNDARY_O): $(KERNEL_SIGNAL_BOUNDARY_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,signal_boundary_probe signal_terminal_probe signal_terminal_skip,sections)

-include $(KERNEL_SIGNAL_BOUNDARY_O).facts/deps.d

$(KERNEL_SIGNAL_BOUNDARY_ASM_O): $(KERNEL_DIR)/arch/arm64/kernel/signal_boundary_asm.S | $(KERNEL_BUILD_DIR)
	$(LLVM_MC) -triple=$(RPI5_TARGET) -filetype=obj $< -o $@
	$(record_inputs)

# No symbols, as the user payload: the fixture image holds all three. One
# section per function, so that each keeps only what its entry reaches: the
# image has a free-block floor (scripts/check_ext2_image_free_blocks.py).
$(KERNEL_SIGNAL_BOUNDARY_ELF): $(KERNEL_SIGNAL_BOUNDARY_O) $(KERNEL_SIGNAL_BOUNDARY_ASM_O)
	$(LLD) -pie --no-dynamic-linker --strip-all --gc-sections -e signal_boundary_probe $^ -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SIGNAL_TERMINAL_ELF): $(KERNEL_SIGNAL_BOUNDARY_O) $(KERNEL_SIGNAL_BOUNDARY_ASM_O)
	$(LLD) -pie --no-dynamic-linker --strip-all --gc-sections -e signal_terminal_probe $^ -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_SIGNAL_TERMINAL_SKIP_ELF): $(KERNEL_SIGNAL_BOUNDARY_O) $(KERNEL_SIGNAL_BOUNDARY_ASM_O)
	$(LLD) -pie --no-dynamic-linker --strip-all --gc-sections -e signal_terminal_skip $^ -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_FORK_O): $(KERNEL_PEER_FORK_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_fork)

-include $(KERNEL_PEER_FORK_O).facts/deps.d

$(KERNEL_PEER_SLEEP_O): $(KERNEL_PEER_SLEEP_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,peer_sleep)

-include $(KERNEL_PEER_SLEEP_O).facts/deps.d

$(KERNEL_PEER_FORK_ELF): $(KERNEL_PEER_FORK_O)
	$(LLD) -pie --no-dynamic-linker -e peer_fork $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

$(KERNEL_PEER_SLEEP_ELF): $(KERNEL_PEER_SLEEP_O)
	$(LLD) -pie --no-dynamic-linker -e peer_sleep $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

# GitHub issue #980: the hung-core reboot probe, on the shell image only.
$(KERNEL_HANG_CORE_O): $(KERNEL_HANG_CORE_TKB) $(TAKIBI) $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(call KERNEL_EL0_COMPILE,hang_core)

-include $(KERNEL_HANG_CORE_O).facts/deps.d

$(KERNEL_HANG_CORE_ELF): $(KERNEL_HANG_CORE_O)
	$(LLD) -pie --no-dynamic-linker -e hang_core $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_user_payload_no_rw_globals.py $@

KERNEL_VIRTIO_BLK_TKB     := $(KERNEL_DIR)/drivers/block/virtio_blk.tkb

$(KERNEL_RPI5_MAIN_O): $(KERNEL_RPI5_MAIN_TKB) $(KERNEL_INIT_TEST_DRIVER_TKB) $(KERNEL_FREELIST_TKB) $(KERNEL_SLOTMAP_TKB) $(KERNEL_REFCOUNT_SLOTMAP_TKB) $(KERNEL_PAGE_TKB) $(KERNEL_ADDRESS_SPACE_TKB) $(KERNEL_USER_MEMORY_TKB) $(KERNEL_PROCESS_IMAGE_TKB) $(KERNEL_PROCESS_TKB) $(KERNEL_SYSCALL_TKB) $(KERNEL_ELF64_TKB) $(KERNEL_MEMORY_BLOCK_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_EXT2_TKB) $(KERNEL_EXT2_MUTATION_LOCK_TKB) $(KERNEL_EXT2_MUTATION_PROBE_TKB) $(KERNEL_LOG_TKB) $(KERNEL_RPI5_MMU_TKB) $(KERNEL_RPI5_ASID_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_USER_EXTERN) $(KERNEL_RPI5_BOOT_EXTERN) $(KERNEL_RPI5_FPSIMD_EXTERN) $(KERNEL_PMU_EXTERN) $(KERNEL_CACHE_GEOMETRY_EXTERN) $(KERNEL_EXT2_TKZ) $(KERNEL_LZ4_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_USB_XHCI_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_NETCONFIG_TKB) $(KERNEL_ARP_TKB) $(KERNEL_CHECKSUM_TKB) $(KERNEL_ICMP_TKB) $(KERNEL_WIRE_TKB) $(KERNEL_TCP_TKB) $(KERNEL_SOCKET_CAP_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_FDT_TKB) \
    $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_INTC_TKB) $(KERNEL_RPI5_TIMER_IRQ_TKB) $(KERNEL_RPI5_TIMER_TKB) $(KERNEL_RPI5_EXC_EVIDENCE_TKB) $(KERNEL_RPI5_VECTOR_TABLE_TKB) $(KERNEL_RPI5_EXC_FRAME_TKB) $(TAKIBI) Makefile scripts/buildcheck_frame_size.py scripts/buildcheck_stack_depth.py scripts/allowed_callers.tsv scripts/call_graph_table.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_FDT_TKB) $< $(KERNEL_RPI5_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_UNUSED_CHECK_RPI5) $(DIAGNOSTIC_EVENT_IDS_POLICY) --kernel-allowed-callers scripts/allowed_callers.tsv --check-ext2-release-log --facts $@.facts --require-ir -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_unused_coverage.py rpi5 $@.facts/deps.d
	python3 scripts/buildcheck_ext2_mutation_guard.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_ext2_reader_self_wait.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_world_stop_rank.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_frame_size.py $@
	python3 scripts/buildcheck_stack_depth.py $@
	$(NICE_HEAVY) python3 scripts/buildcheck_range_obligations.py $@.facts/rangeobl
	python3 scripts/buildcheck_compile_alloc_budget.py rpi5 $@.facts/allocwords
	python3 scripts/measure_trusted_base.py --check-raw-deref rpi5 $@.facts/rawderef.tsv $@.facts/deps.d

# GitHub issue #306: same depfile fix as $(KERNEL_QEMU_MAIN_O)'s own, for
# this target's own hand-written prerequisite list above.
-include $(KERNEL_RPI5_MAIN_O).facts/deps.d

$(KERNEL_RPI5_ELF): $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_MAIN_O) $(KERNEL_RPI5_LINK_LD) $(KERNEL_DIR)/arch/arm64/boot/link_qemu.ld scripts/buildcheck_asid_boot_config.py scripts/check_asid_boot_config.py scripts/struct_layout_gdb.py scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_RPI5_LINK_LD) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_MAIN_O) -o $@ $(KERNEL_GC_LIST)
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py --pan-leaves-only $@
	python3 scripts/buildcheck_rp1_dma_arena.py $@
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 2 --ext2-reader-drop --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_RPI5_MAIN_O) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16
	python3 scripts/buildcheck_asid_boot_config.py image $@ $(KERNEL_RPI5_MAIN_O).facts/structs.tsv
	python3 scripts/buildcheck_kernel_same_operand_csel.py $@ 10
	python3 scripts/buildcheck_kernel_byte_copy.py $@ 0

# Both containers come from one run and are padded to one length, so the
# shell kernel below is the main kernel with its container replaced in
# place. The run decodes each with its own decoder and compares it with
# the image (GitHub issue #1218).
$(KERNEL_EXT2_TKZ): $(KERNEL_EXT2_IMAGE) $(KERNEL_SHELL_EXT2_IMAGE) scripts/lz4_image.py
	python3 scripts/lz4_image.py pack-pair $(KERNEL_EXT2_IMAGE) $(KERNEL_SHELL_EXT2_IMAGE) \
		$(KERNEL_EXT2_TKZ).$(MAKE_PID).tmp $(KERNEL_SHELL_EXT2_TKZ).$(MAKE_PID).tmp
	$(record_inputs)
	mv $(KERNEL_SHELL_EXT2_TKZ).$(MAKE_PID).tmp $(KERNEL_SHELL_EXT2_TKZ)
	mv $(KERNEL_EXT2_TKZ).$(MAKE_PID).tmp $(KERNEL_EXT2_TKZ)
$(KERNEL_SHELL_EXT2_TKZ): $(KERNEL_EXT2_TKZ)

$(KERNEL_RPI5_TEST_SHELL_ELF): $(KERNEL_RPI5_ELF) $(KERNEL_EXT2_TKZ) \
	$(KERNEL_SHELL_EXT2_TKZ) scripts/patch_embedded_image.py
	python3 scripts/patch_embedded_image.py $(KERNEL_RPI5_ELF) \
		$(KERNEL_EXT2_TKZ) $(KERNEL_SHELL_EXT2_TKZ) $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 2 --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_RPI5_MAIN_O) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16

# GitHub issue #1799: the production root with the shell image patched in,
# exactly as kernel-shell.elf is made from kernel.elf. hwcheck-load-rpi5 and
# perf-weekly boot it (run_kernel_shell_rpi5.sh's KERNEL_RPI5_SHELL_ELF).
$(KERNEL_RPI5_PRODUCTION_SHELL_ELF): $(KERNEL_RPI5_PRODUCTION_ELF) $(KERNEL_EXT2_TKZ) \
	$(KERNEL_SHELL_EXT2_TKZ) scripts/patch_embedded_image.py
	python3 scripts/patch_embedded_image.py $(KERNEL_RPI5_PRODUCTION_ELF) \
		$(KERNEL_EXT2_TKZ) $(KERNEL_SHELL_EXT2_TKZ) $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 2 --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_RPI5_PRODUCTION_O) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16

# External RPi5 inspection uses the same code and load addresses as the
# ordinary image, with DWARF added only to the host ELF. Depending on main.o
# gives this second compile its complete depfile-backed source boundary.
$(KERNEL_RPI5_MAIN_DEBUG_O): $(KERNEL_RPI5_MAIN_O) scripts/buildcheck_frame_size.py scripts/buildcheck_stack_depth.py scripts/call_graph_table.py $(KERNEL_RAW_DEREF_DEPS)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_FDT_TKB) $(KERNEL_RPI5_MAIN_TKB) $(KERNEL_RPI5_COMPILE_FLAGS) $(KERNEL_UNUSED_CHECK_RPI5) $(DIAGNOSTIC_EVENT_IDS_POLICY) -g --facts $@.facts -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_unused_coverage.py rpi5 $@.facts/deps.d
	python3 scripts/buildcheck_frame_size.py $@
	python3 scripts/buildcheck_stack_depth.py $@
	python3 scripts/measure_trusted_base.py --check-raw-deref rpi5 $@.facts/rawderef.tsv $@.facts/deps.d

-include $(KERNEL_RPI5_MAIN_DEBUG_O).facts/deps.d

$(KERNEL_RPI5_DEBUG_ELF): $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_MAIN_DEBUG_O) $(KERNEL_RPI5_LINK_LD) $(KERNEL_DIR)/arch/arm64/boot/link_qemu.ld scripts/buildcheck_asid_boot_config.py scripts/check_asid_boot_config.py scripts/struct_layout_gdb.py scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_RPI5_LINK_LD) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_MAIN_DEBUG_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 2 --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_RPI5_MAIN_DEBUG_O) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16
	python3 scripts/buildcheck_asid_boot_config.py image $@ $(KERNEL_RPI5_MAIN_DEBUG_O).facts/structs.tsv

$(KERNEL_RPI5_DEBUG_METADATA): $(KERNEL_RPI5_MAIN_O)
	@mkdir -p $(dir $@)
	cp $(KERNEL_RPI5_MAIN_O).facts/debug-metadata.json $@

# -- QEMU/AArch64 (GitHub issue #237) -----------------------------------------
# Reuses the same aarch64-none-elf triple as RPi5 (no --cpu passed to
# LLVM_MC for either target's assembly -- see KERNEL_RPI5_ENTRY_O's own
# rule above), but a lower --cpu for the .tkb compile: the QEMU kernel keeps
# ARMv8.0 code generation (ldaxr/stxr, no LSE) so that path stays exercised,
# while every QEMU lane emulates -cpu cortex-a76 (ARMv8.2, the RPi5 core) so
# FEAT_PAN and the other v8.1/v8.2 features exist under test (#1032).
QEMU_TARGET := aarch64-none-elf
QEMU_CPU    := cortex-a53

KERNEL_QEMU_BUILD_DIR    := $(KERNEL_DIR)/build/qemu
KERNEL_QEMU_ENTRY_O      := $(KERNEL_QEMU_BUILD_DIR)/entry.o
KERNEL_QEMU_USER_ENTRY_O := $(KERNEL_QEMU_BUILD_DIR)/user_entry.o
KERNEL_QEMU_FPSIMD_O     := $(KERNEL_QEMU_BUILD_DIR)/fpsimd_probe.o
KERNEL_QEMU_PMU_O        := $(KERNEL_QEMU_BUILD_DIR)/pmu.o
KERNEL_QEMU_CALLER_FRAME_O := $(KERNEL_QEMU_BUILD_DIR)/caller_frame.o
KERNEL_QEMU_CACHE_GEOMETRY_O := $(KERNEL_QEMU_BUILD_DIR)/cache_geometry.o
KERNEL_QEMU_MAIN_TKB     := $(KERNEL_DIR)/platform/qemu/init.tkb
KERNEL_QEMU_MAIN_O       := $(KERNEL_QEMU_BUILD_DIR)/main.o
KERNEL_QEMU_NET_WAKE_CONTROL_DIR := _build/qemu-net-wake-control-overlay
KERNEL_QEMU_NET_WAKE_CONTROL_O := $(KERNEL_QEMU_BUILD_DIR)/net-wake-control-main.o
KERNEL_QEMU_NET_WAKE_CONTROL_ELF := $(KERNEL_QEMU_BUILD_DIR)/kernel-net-wake-control.elf
# GitHub issue #615: one widened race window per overlay, armed and with the
# check it exercises reverted. scripts/build_qemu_race_window.py names them.
KERNEL_QEMU_RACE_WINDOWS :=
# Controls only: a reverted kernel, and no armed one (the ordinary kernel is it).
KERNEL_QEMU_RACE_CONTROLS := 633 678 1211 635 705 705-missed-arrival 651-no-peer 651-resume-old 761-unbounded 905-late-wake 1339-load-store 1194-el0-spsr 1626-no-idle-reclaim
# GitHub issue #2868: reverted kernels whose defect the build refuses on
# every land (scripts/buildcheck_reverted_controls.py; 609 by
# scripts/check_stack_proof_states.py). A land neither builds nor boots them;
# the weekly full set does (kernelcheck-reverted-boots-qemu).
KERNEL_QEMU_RACE_WEEKLY := 603 609 651 638-no-consult
# Armed on a land, with no reverted kernel in the list above it. None now.
KERNEL_QEMU_RACE_ARMED_ONLY :=
# GitHub issue #1802 (slice 4): armed in one shared kernel, not one each.
KERNEL_QEMU_RACE_SHARED_ARMED := 603 609 633 678 651 1211 1517-admitted-drain 2181
# GitHub issue #1802 (slice 5): these shared windows are armed together in
# one boot, kernelcheck-race-window-603-qemu's armed run, which must report
# every one's hold ran; their own lanes run only their reverted controls.
# The reverted kernels of 603, 609 and 651 are built weekly
# (KERNEL_QEMU_RACE_WEEKLY).
# 633's armed run is the churn and 1517's the probe-refusals runner, so
# they stay separate.
KERNEL_QEMU_RACE_COMBINED := 603,609,678,651,1211,2181
# GitHub issue #1685: windows no lane boots, compiled only. With the three
# lists above this names every window scripts/build_qemu_race_window.py
# defines (scripts/check_race_window_builds.py), and race-window-objects
# compiles each one armed and reverted -- the 46 objects #1669 compiled by
# hand to find a reverted overlay an attribute change had broken -- with no
# link and no QEMU.
KERNEL_QEMU_RACE_COMPILE_ONLY := 638-zero-pid
KERNEL_QEMU_RACE_ALL := $(sort $(KERNEL_QEMU_RACE_WINDOWS) $(KERNEL_QEMU_RACE_CONTROLS) $(KERNEL_QEMU_RACE_ARMED_ONLY) $(KERNEL_QEMU_RACE_COMPILE_ONLY) $(KERNEL_QEMU_RACE_SHARED_ARMED))
KERNEL_QEMU_RACE_OBJECTS := $(foreach w,$(filter-out $(KERNEL_QEMU_RACE_SHARED_ARMED),$(KERNEL_QEMU_RACE_ALL)),$(KERNEL_QEMU_BUILD_DIR)/race-$(w)-armed-main.o) $(foreach w,$(filter-out $(KERNEL_QEMU_RACE_ARMED_ONLY) 1517-admitted-drain 2181 $(KERNEL_QEMU_RACE_WEEKLY),$(KERNEL_QEMU_RACE_ALL)),$(KERNEL_QEMU_BUILD_DIR)/race-$(w)-reverted-main.o) $(KERNEL_QEMU_BUILD_DIR)/race-shared-armed-main.o
KERNEL_QEMU_RACE_WINDOW_ELFS := $(foreach w,$(KERNEL_QEMU_RACE_WINDOWS),$(KERNEL_QEMU_BUILD_DIR)/kernel-race-$(w)-armed.elf $(KERNEL_QEMU_BUILD_DIR)/kernel-race-$(w)-reverted.elf) $(foreach w,$(KERNEL_QEMU_RACE_CONTROLS),$(KERNEL_QEMU_BUILD_DIR)/kernel-race-$(w)-reverted.elf) $(foreach w,$(KERNEL_QEMU_RACE_ARMED_ONLY),$(KERNEL_QEMU_BUILD_DIR)/kernel-race-$(w)-armed.elf) $(KERNEL_QEMU_BUILD_DIR)/kernel-race-shared-armed.elf
KERNEL_QEMU_RACE_WEEKLY_ELFS := $(foreach w,$(KERNEL_QEMU_RACE_WEEKLY),$(KERNEL_QEMU_BUILD_DIR)/kernel-race-$(w)-reverted.elf)
KERNEL_QEMU_LINK_LD      := $(KERNEL_DIR)/arch/arm64/boot/link_qemu.ld
KERNEL_QEMU_ELF          := $(KERNEL_QEMU_BUILD_DIR)/kernel.elf
KERNEL_QEMU_UART_TKB     := $(KERNEL_DIR)/platform/qemu/uart.tkb
KERNEL_QEMU_INTC_TKB     := $(KERNEL_DIR)/platform/qemu/intc.tkb
KERNEL_QEMU_TIMER_IRQ_TKB := $(KERNEL_DIR)/platform/qemu/timer_irq.tkb
KERNEL_QEMU_MMU_LAYOUT_TKB := $(KERNEL_DIR)/platform/qemu/mmu_layout.tkb
KERNEL_QEMU_VIRTIO_NET_TKB := $(KERNEL_DIR)/drivers/net/virtio_net.tkb
# GitHub issue #561: where every lane writes its capture. One name, so a
# caller that must keep several runs apart -- scripts/repeat_kernel_lane.sh,
# which takes an arbitrary command and cannot know which lanes it will reach
# -- redirects all of them at once instead of naming each lane's own
# variable. `?=` is what makes an environment value win: make already holds
# one when the caller exported it, and defines this default only when nobody
# did. A lane's own KERNEL_*_ARTIFACT_DIR still overrides it, which is how
# the variant instances below get their separate directories.
TAKIBI_LANE_ARTIFACT_ROOT ?= $(CURDIR)/_build

# A shared relay lock for concurrent kernel integration runners. It is only
# held while printing one complete line, never while a test itself runs.
KERNEL_CHECK_OUTPUT_LOCK  := $(CURDIR)/_build/kernelcheck-output.lock
KERNEL_BUILD_LOCK         := $(CURDIR)/_build/kernel-build.lock
KERNEL_BUILD_LOCK_RUN     := $(NICE_HEAVY) bash scripts/run_kernel_build_locked.sh "$(KERNEL_BUILD_LOCK)"

$(KERNEL_QEMU_BUILD_DIR):
	mkdir -p $@

KERNEL_QEMU_ENTRY_S := $(KERNEL_DIR)/arch/arm64/boot/entry_qemu.S

$(KERNEL_QEMU_ENTRY_O): $(KERNEL_QEMU_ENTRY_S) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_QEMU_USER_ENTRY_O): $(KERNEL_RPI5_USER_ENTRY_S) $(KERNEL_RPI5_EXC_CONTEXT) $(KERNEL_EXC_CONTEXT_OFFSETS) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_QEMU_FPSIMD_O): $(KERNEL_RPI5_FPSIMD_S) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_QEMU_PMU_O): $(KERNEL_PMU_S) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_QEMU_CALLER_FRAME_O): $(KERNEL_CALLER_FRAME_S) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_QEMU_CACHE_GEOMETRY_O): $(KERNEL_CACHE_GEOMETRY_S) | $(KERNEL_QEMU_BUILD_DIR)
	$(LLVM_MC) --triple=$(QEMU_TARGET) --filetype=obj $< -o $@
	$(record_inputs)

# GitHub issue #237: kernel/kernel/syscall.tkb's own `use` graph
# unconditionally reaches kernel/fs/ext2/ext2.tkb -> kernel/drivers/block/
# memory.tkb (needs disk_read/disk_write) and kernel/net/{socket_capability,
# arp,icmp}.tkb -> kernel/drivers/net/rp1_gem.tkb (RPi5's real Ethernet
# driver) -- there is no QEMU storage/network driver yet (that is separate,
# planned follow-up work, see kernel/README.md), so RPi5's own pcie.tkb/
# rp1_gem.tkb are linked here too, purely so the whole-program link
# resolves; the USB disk calls resolve to kernel/platform/qemu/
# usb_disk_absent.tkb instead of the xHCI driver (#720 slice 3a).
# kernel/platform/qemu/init.tkb never calls net_init(), so the RP1/RPi5
# MMIO addresses are never touched -- this is unreachable code, not a
# functional dependency on RPi5 hardware.
# kernel/platform/rpi5/uart.tkb/intc.tkb/timer_irq.tkb/
# mmu_layout.tkb are deliberately NOT included here: each defines a
# platform_* name kernel/platform/qemu/'s own files already define, and a
# duplicate top-level definition is a compile error by design.
$(KERNEL_QEMU_MAIN_O): $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_INIT_TEST_DRIVER_TKB) $(KERNEL_FREELIST_TKB) $(KERNEL_SLOTMAP_TKB) $(KERNEL_REFCOUNT_SLOTMAP_TKB) $(KERNEL_PAGE_TKB) $(KERNEL_ADDRESS_SPACE_TKB) $(KERNEL_USER_MEMORY_TKB) $(KERNEL_PROCESS_IMAGE_TKB) $(KERNEL_PROCESS_TKB) $(KERNEL_SYSCALL_TKB) $(KERNEL_ELF64_TKB) $(KERNEL_MEMORY_BLOCK_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_EXT2_TKB) $(KERNEL_EXT2_MUTATION_LOCK_TKB) $(KERNEL_EXT2_MUTATION_PROBE_TKB) $(KERNEL_LOG_TKB) $(KERNEL_RPI5_MMU_TKB) $(KERNEL_RPI5_ASID_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_RPI5_USER_EXTERN) $(KERNEL_RPI5_BOOT_EXTERN) $(KERNEL_RPI5_FPSIMD_EXTERN) $(KERNEL_PMU_EXTERN) $(KERNEL_CACHE_GEOMETRY_EXTERN) $(KERNEL_EXT2_IMAGE) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_NETCONFIG_TKB) $(KERNEL_ARP_TKB) $(KERNEL_CHECKSUM_TKB) $(KERNEL_ICMP_TKB) $(KERNEL_WIRE_TKB) $(KERNEL_TCP_TKB) $(KERNEL_SOCKET_CAP_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_FDT_TKB) \
    $(KERNEL_QEMU_UART_TKB) $(KERNEL_QEMU_INTC_TKB) $(KERNEL_QEMU_TIMER_IRQ_TKB) $(KERNEL_RPI5_TIMER_TKB) $(KERNEL_RPI5_EXC_EVIDENCE_TKB) $(KERNEL_RPI5_VECTOR_TABLE_TKB) $(KERNEL_RPI5_EXC_FRAME_TKB) $(TAKIBI) Makefile scripts/buildcheck_frame_size.py scripts/buildcheck_stack_depth.py scripts/allowed_callers.tsv scripts/call_graph_table.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_QEMU_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $< $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_UNUSED_CHECK_QEMU) $(DIAGNOSTIC_EVENT_IDS_POLICY) --kernel-allowed-callers scripts/allowed_callers.tsv --check-ext2-release-log --facts $@.facts --require-ir -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_unused_coverage.py qemu $@.facts/deps.d
	python3 scripts/buildcheck_ext2_mutation_guard.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_ext2_reader_self_wait.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_world_stop_rank.py $@.facts/callgraph.tsv
	python3 scripts/buildcheck_frame_size.py $@
	python3 scripts/buildcheck_stack_depth.py $@
	$(NICE_HEAVY) python3 scripts/buildcheck_range_obligations.py $@.facts/rangeobl
	python3 scripts/buildcheck_compile_alloc_budget.py qemu $@.facts/allocwords
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d

# Issue #587 negative control: the same QEMU source closure, with only the
# NetRx scan moved before its process-run lock in the generated overlay.
$(KERNEL_QEMU_NET_WAKE_CONTROL_O): $(KERNEL_QEMU_MAIN_O) $(KERNEL_PROCESS_TKB) $(KERNEL_QEMU_TIMER_IRQ_TKB) $(KERNEL_DIR)/kernel/tick.tkb scripts/build_qemu_net_wake_control.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_QEMU_BUILD_DIR)
	python3 scripts/build_qemu_net_wake_control.py . $(KERNEL_QEMU_NET_WAKE_CONTROL_DIR)
	cd $(KERNEL_QEMU_NET_WAKE_CONTROL_DIR) && $(NICE_HEAVY) $(abspath $(TAKIBI)) kernel/platform/qemu/uart.tkb kernel/platform/rpi5/pcie.tkb kernel/platform/qemu/usb_disk_absent.tkb kernel/platform/qemu/mmu_layout.tkb kernel/boot/fdt.tkb kernel/platform/fdt_boot.tkb kernel/drivers/net/virtio_net.tkb kernel/drivers/block/virtio_blk.tkb kernel/platform/qemu/init.tkb $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_UNUSED_CHECK_QEMU) --facts $(abspath $@).facts -o $(abspath $@)
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d

# GitHub issue #1802 (slice 4): one armed overlay for the windows in
# scripts/build_qemu_race_window.py's SHARED_ARMED; a lane selects its window
# in a copy of the ELF (scripts/patch_reverted_control.py).
KERNEL_QEMU_RACE_SHARED_ELF := $(KERNEL_QEMU_BUILD_DIR)/kernel-race-shared-armed.elf
$(KERNEL_QEMU_BUILD_DIR)/race-shared-armed-main.o: $(KERNEL_QEMU_MAIN_O) scripts/build_qemu_race_window.py | $(KERNEL_QEMU_BUILD_DIR)
	python3 scripts/build_qemu_race_window.py . _build/qemu-race-window-shared-armed --shared
	$(record_inputs)
	cd _build/qemu-race-window-shared-armed && $(NICE_HEAVY) $(abspath $(TAKIBI)) kernel/platform/qemu/uart.tkb kernel/platform/rpi5/pcie.tkb kernel/platform/qemu/usb_disk_absent.tkb kernel/platform/qemu/mmu_layout.tkb kernel/boot/fdt.tkb kernel/platform/fdt_boot.tkb kernel/drivers/net/virtio_net.tkb kernel/drivers/block/virtio_blk.tkb kernel/platform/qemu/init.tkb $(KERNEL_QEMU_COMPILE_FLAGS) --internal-allow-unused -o $(abspath $@)

$(KERNEL_QEMU_BUILD_DIR)/race-%-armed-main.o: $(KERNEL_QEMU_MAIN_O) scripts/build_qemu_race_window.py | $(KERNEL_QEMU_BUILD_DIR)
	python3 scripts/build_qemu_race_window.py . _build/qemu-race-window-$*-armed $*
	$(record_inputs)
	cd _build/qemu-race-window-$*-armed && $(NICE_HEAVY) $(abspath $(TAKIBI)) kernel/platform/qemu/uart.tkb kernel/platform/rpi5/pcie.tkb kernel/platform/qemu/usb_disk_absent.tkb kernel/platform/qemu/mmu_layout.tkb kernel/boot/fdt.tkb kernel/platform/fdt_boot.tkb kernel/drivers/net/virtio_net.tkb kernel/drivers/block/virtio_blk.tkb kernel/platform/qemu/init.tkb $(KERNEL_QEMU_COMPILE_FLAGS) --internal-allow-unused -o $(abspath $@)

$(KERNEL_QEMU_BUILD_DIR)/race-%-reverted-main.o: $(KERNEL_QEMU_MAIN_O) scripts/build_qemu_race_window.py | $(KERNEL_QEMU_BUILD_DIR)
	python3 scripts/build_qemu_race_window.py . _build/qemu-race-window-$*-reverted $* --revert
	$(record_inputs)
	cd _build/qemu-race-window-$*-reverted && $(NICE_HEAVY) $(abspath $(TAKIBI)) kernel/platform/qemu/uart.tkb kernel/platform/rpi5/pcie.tkb kernel/platform/qemu/usb_disk_absent.tkb kernel/platform/qemu/mmu_layout.tkb kernel/boot/fdt.tkb kernel/platform/fdt_boot.tkb kernel/drivers/net/virtio_net.tkb kernel/drivers/block/virtio_blk.tkb kernel/platform/qemu/init.tkb $(KERNEL_QEMU_COMPILE_FLAGS) --internal-allow-unused -o $(abspath $@)

$(KERNEL_QEMU_BUILD_DIR)/kernel-race-%.elf: $(KERNEL_QEMU_BUILD_DIR)/race-%-main.o $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_LINK_LD) scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py --pan-leaves-only $@
	python3 scripts/buildcheck_gdb_helper_names.py $@ --only stall_probe.gdb

$(KERNEL_QEMU_NET_WAKE_CONTROL_ELF): $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_NET_WAKE_CONTROL_O) $(KERNEL_QEMU_LINK_LD) $(KERNEL_RPI5_LINK_LD) scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_NET_WAKE_CONTROL_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py --pan-leaves-only $@

# GitHub issue #306: the hand-written prerequisite list on $(KERNEL_QEMU_MAIN_O)
# above is a second, independently-maintained copy of exactly what the
# compiler's own `use` resolution (issue #55/#95 Part A) already computes
# correctly on every invocation -- it drifted once already (issue #305's
# kernel/kernel/fd_table.tkb was reachable only transitively and missing
# from that list, so Make silently kept a stale kernel.elf). --facts
# above writes the real, complete closure to $(KERNEL_QEMU_MAIN_O).facts/deps.d in
# gcc -MMD/-MF's Makefile-fragment format; -include-ing it here makes
# Make's own staleness check as accurate as the compiler's. `-include`
# (not `include`) so a missing .d file on a clean checkout is silently
# skipped rather than a hard error, matching this convention's standard
# clean-build bootstrap behavior.
-include $(KERNEL_QEMU_MAIN_O).facts/deps.d

$(KERNEL_QEMU_ELF): $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_MAIN_O) $(KERNEL_QEMU_LINK_LD) $(KERNEL_RPI5_LINK_LD) scripts/buildcheck_asid_boot_config.py scripts/check_asid_boot_config.py scripts/struct_layout_gdb.py scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_MAIN_O) -o $@ $(KERNEL_GC_LIST)
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 1 --ext2-reader-drop --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_QEMU_MAIN_O) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16
	python3 scripts/buildcheck_asid_boot_config.py image $@ $(KERNEL_QEMU_MAIN_O).facts/structs.tsv
	python3 scripts/buildcheck_kernel_same_operand_csel.py $@ 6
	python3 scripts/buildcheck_kernel_byte_copy.py $@ 0

KERNEL_QEMU_MAIN_DEBUG_O := $(KERNEL_QEMU_BUILD_DIR)/main.debug.o

.PHONY: _kernelbuild-qemu
# GitHub issue #1210: the debug objects too, so a frame that only the -g
# build pushes past its budget (#1087, ext2_update_regular_file) fails here
# rather than first inside a kernelcheck lane.
_kernelbuild-qemu: kernel-lib-check kernel-verify-exception-frame $(KERNEL_QEMU_ELF) $(KERNEL_DEBUG_METADATA) $(KERNEL_CONSOLE_LAYOUT) $(KERNEL_QEMU_MAIN_DEBUG_O)
	python3 scripts/check_fallback_counters.py $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv

kernelbuild-qemu: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-qemu

# Compiler-owned names for integer diagnostic ABI fields plus target-aware
# closed-variant layout and return ABI. This is a host sidecar only: it is not
# linked into the kernel and therefore adds no production runtime data or
# instructions. These and the debugger layouts below are copies of main.o's
# own fact files (takibi --facts, GitHub issue #1027 step 2), so they have
# exactly main.o's source staleness boundary and cost no second compile.
# Console offsets come from LLVM, including the wrapper around atomic words.
$(KERNEL_CONSOLE_LAYOUT): $(KERNEL_QEMU_MAIN_O) scripts/struct_layout_gdb.py
	@mkdir -p $(dir $@)
	python3 scripts/struct_layout_gdb.py $(KERNEL_QEMU_MAIN_O).facts/structs.tsv KernelLogCoreState AtomicWord KernelLogTxState TerminalEchoState TerminalStateStore TerminalStateRecord UartRxState > $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@

# Churn debugger layouts are host-only and track the compiled source.
_build/kernel-churn-layout.gdb: $(KERNEL_QEMU_MAIN_O) scripts/struct_layout_gdb.py
	@mkdir -p $(dir $@)
	python3 scripts/struct_layout_gdb.py $(KERNEL_QEMU_MAIN_O).facts/structs.tsv AsidState 'LockedCell$$AsidState' Mutex WorldStop AtomicWord > $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@

$(KERNEL_DEBUG_METADATA): $(KERNEL_QEMU_MAIN_O)
	@mkdir -p $(dir $@)
	cp $(KERNEL_QEMU_MAIN_O).facts/debug-metadata.json $@

# Debug variant: identical inputs to $(KERNEL_QEMU_MAIN_O)/$(KERNEL_QEMU_ELF)
# above, just with -g added, so GDB would get real DWARF type info --
# struct fields, enum variant names, bool -- instead of only raw addresses.
# A separate object/ELF rather than always building kernel.elf with -g keeps
# the ordinary kernelcheck-qemu lane on its compact non-debug artifact while
# kernelcheck-qemu-debug exercises the same QEMU integration coverage with
# DWARF enabled. Distinct TCP/UDP ports and artifact directories let both
# lanes run concurrently under the default parallel make configuration.
KERNEL_QEMU_DEBUG_ELF    := $(KERNEL_QEMU_BUILD_DIR)/kernel-debug.elf

$(KERNEL_QEMU_MAIN_DEBUG_O): $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_INIT_TEST_DRIVER_TKB) $(KERNEL_FREELIST_TKB) $(KERNEL_SLOTMAP_TKB) $(KERNEL_REFCOUNT_SLOTMAP_TKB) $(KERNEL_PAGE_TKB) $(KERNEL_ADDRESS_SPACE_TKB) $(KERNEL_USER_MEMORY_TKB) $(KERNEL_PROCESS_IMAGE_TKB) $(KERNEL_PROCESS_TKB) $(KERNEL_SYSCALL_TKB) $(KERNEL_ELF64_TKB) $(KERNEL_MEMORY_BLOCK_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_EXT2_TKB) $(KERNEL_EXT2_MUTATION_LOCK_TKB) $(KERNEL_EXT2_MUTATION_PROBE_TKB) $(KERNEL_LOG_TKB) $(KERNEL_RPI5_MMU_TKB) $(KERNEL_RPI5_ASID_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_RPI5_USER_EXTERN) $(KERNEL_RPI5_BOOT_EXTERN) $(KERNEL_RPI5_FPSIMD_EXTERN) $(KERNEL_PMU_EXTERN) $(KERNEL_CACHE_GEOMETRY_EXTERN) $(KERNEL_EXT2_IMAGE) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_NETCONFIG_TKB) $(KERNEL_ARP_TKB) $(KERNEL_CHECKSUM_TKB) $(KERNEL_ICMP_TKB) $(KERNEL_WIRE_TKB) $(KERNEL_TCP_TKB) $(KERNEL_SOCKET_CAP_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_FDT_TKB) \
    $(KERNEL_QEMU_UART_TKB) $(KERNEL_QEMU_INTC_TKB) $(KERNEL_QEMU_TIMER_IRQ_TKB) $(KERNEL_RPI5_TIMER_TKB) $(KERNEL_RPI5_EXC_EVIDENCE_TKB) $(KERNEL_RPI5_VECTOR_TABLE_TKB) $(KERNEL_RPI5_EXC_FRAME_TKB) $(TAKIBI) Makefile scripts/buildcheck_frame_size.py scripts/buildcheck_stack_depth.py scripts/call_graph_table.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_QEMU_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $< $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_UNUSED_CHECK_QEMU) $(DIAGNOSTIC_EVENT_IDS_POLICY) -g --facts $@.facts -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_unused_coverage.py qemu $@.facts/deps.d
	python3 scripts/buildcheck_frame_size.py $@
	python3 scripts/buildcheck_stack_depth.py $@
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d

# GitHub issue #306: same depfile fix as $(KERNEL_QEMU_MAIN_O)'s own, for
# this target's own hand-written prerequisite list above.
-include $(KERNEL_QEMU_MAIN_DEBUG_O).facts/deps.d

$(KERNEL_QEMU_DEBUG_ELF): $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_MAIN_DEBUG_O) $(KERNEL_QEMU_LINK_LD) $(KERNEL_RPI5_LINK_LD) scripts/buildcheck_asid_boot_config.py scripts/check_asid_boot_config.py scripts/struct_layout_gdb.py scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_MAIN_DEBUG_O) -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 1 --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_QEMU_MAIN_DEBUG_O) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O)
	python3 scripts/buildcheck_elf_symbol_alignment.py $@ boot_page_pool_cell 16
	python3 scripts/buildcheck_asid_boot_config.py image $@ $(KERNEL_QEMU_MAIN_DEBUG_O).facts/structs.tsv

# GitHub issue #766: every field, type, global and function the GDB helpers
# name must still exist in the debug kernel (its DWARF and symbol table);
# --controls renames one name of each kind in a copy of the helpers and
# requires the check to fail. Any helper or script edit reruns it.
KERNEL_GDB_HELPER_NAMES_STAMP := _build/gdb-helper-names.stamp
$(KERNEL_GDB_HELPER_NAMES_STAMP): $(KERNEL_QEMU_DEBUG_ELF) $(KERNEL_DEBUG_METADATA) $(wildcard scripts/*.gdb) $(wildcard scripts/*.py) $(wildcard scripts/*.sh)
	python3 scripts/buildcheck_gdb_helper_names.py $(KERNEL_QEMU_DEBUG_ELF) --metadata $(KERNEL_DEBUG_METADATA)
	python3 scripts/buildcheck_gdb_helper_names.py $(KERNEL_QEMU_DEBUG_ELF) --metadata $(KERNEL_DEBUG_METADATA) --controls
	python3 scripts/buildcheck_gdb_park_target.py $(KERNEL_QEMU_DEBUG_ELF)
	touch $@

.PHONY: _kernelbuild-qemu-debug
_kernelbuild-qemu-debug: kernel-lib-check kernel-verify-exception-frame $(KERNEL_QEMU_DEBUG_ELF) $(KERNEL_DEBUG_METADATA) $(KERNEL_CONSOLE_LAYOUT) $(KERNEL_GDB_HELPER_NAMES_STAMP)

kernelbuild-qemu-debug: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-qemu-debug

# Pure source-text check (issues #207/#242, see HISTORY.md's 2026-08-07
# entry) -- no build product needed, so it runs independent of and before
# the actual compile below rather than being tied to a .o/.elf rule.
DIAGNOSTIC_EVENT_IDS_TKB := kernel/lib/diagnostic_event_ids.tkb
DIAGNOSTIC_EVENT_IDS_POLICY := --check-diagnostic-event-ids $(DIAGNOSTIC_EVENT_IDS_TKB)

.PHONY: diagnostic-event-ids-check
diagnostic-event-ids-check: _build/diagnostic-event-ids.o

# A constants-only host compile keeps the source gate independent of either
# platform build. The kernel recipes repeat the check at their target width.
_build/diagnostic-event-ids.o: $(DIAGNOSTIC_EVENT_IDS_TKB) $(TAKIBI) Makefile
	$(NICE_HEAVY) $(TAKIBI) $(ARCH_DIR_FLAGS) $(DIAGNOSTIC_EVENT_IDS_TKB) $(DIAGNOSTIC_EVENT_IDS_POLICY) -o $@

.PHONY: kernel-lib-check
kernel-lib-check: diagnostic-event-ids-check
	python3 scripts/check_pinned_downloads.py
	python3 scripts/check_workflow_shell.py
	python3 scripts/check_el0_fault_evidence_registers.py
	python3 scripts/check_kernel_lib_limitations_header.py $(KERNEL_DIR)/lib $(KERNEL_DIR)/kernel $(KERNEL_DIR)/net
	python3 scripts/check_flag_guarded_fields.py $(KERNEL_DIR)
	python3 scripts/check_lock_rank_wrappers.py
	python3 scripts/check_guest_syscalls_dispatched.py
	python3 scripts/check_poll_linux_xfail.py
	python3 scripts/check_syscall_argument_order.py
	python3 scripts/check_liveness_proof_escapes.py
	python3 scripts/check_process_running_mints.py
	python3 scripts/check_process_record_bare_uses.py
	python3 scripts/check_invariant_lines_unviewed.py
	python3 scripts/check_fallback_counters.py
	python3 scripts/check_probe_entry_gates.py
	python3 scripts/check_mpidr_reads.py
	python3 scripts/check_irq_eoi.py
	python3 scripts/check_handle_boundary.py

# Generate AArch64 exception-frame offset constants from the struct
# definition (GitHub issue #286). This is a REAL file-based Make rule (not
# .PHONY) so parallel builds and `user_entry.o`'s own prerequisite on this
# file both see a correct dependency graph -- a stale or missing generated
# file is regenerated before anything tries to assemble against it, and a
# rebuild is skipped entirely when the struct hasn't changed.
#
# 2026-08-13 follow-up: this used to shell out to scripts/gen_exception_frame.py,
# a Python script that independently re-parsed exception_frame.tkb's struct
# syntax (via regex) and reimplemented the same packed-layout algorithm
# lib/llvm_gen.ml's exception_frame_offsets already computes for exception_
# entry/exception_restore codegen. That duplication caused a real bug (a
# q0-specific alignment step this Python reimplementation added but the
# compiler's own algorithm never had -- see HISTORY.md's 2026-08-13 entry).
# The compiler's frame-offsets.inc fact (takibi --facts; it was the
# --facts frame-offsets.inc flag until GitHub issue #1027 step 2)
# dumps the SAME computation exception_entry/exception_restore already use
# internally, as GAS `.equ` constants, so there is exactly one
# implementation of "how to lay out this struct" left, not two kept in
# sync by hand. This still only ever writes offset constants, never
# hand-written assembly macro bodies (those remain the ordinary,
# git-tracked exception_context.inc) -- so there is still no placeholder/
# fallback path that could silently emit broken assembly. It is a copy of
# QEMU main.o's fact, so main.o's depfile is its staleness boundary.
$(KERNEL_EXC_CONTEXT_OFFSETS): $(KERNEL_QEMU_MAIN_O)
	cp $(KERNEL_QEMU_MAIN_O).facts/frame-offsets.inc $@

# GitHub issue #306, hit again live while adding CrashSnapshot fields
# (issue #294): a hand-written prerequisite list that missed
# kernel/arch/arm64/kernel/exception_evidence.tkb -- the file CrashSnapshot
# is actually DEFINED in -- left a stale layout .gdb file in place, and
# kernelcheck-oops-qemu's GDB readback failed against the new binary's
# real (shifted) field offsets. Deriving it from main.o's own facts keeps
# main.o's depfile as the one boundary.
$(KERNEL_CRASH_SNAPSHOT_LAYOUT): $(KERNEL_QEMU_MAIN_O) scripts/struct_layout_gdb.py
	@mkdir -p $(dir $@)
	python3 scripts/struct_layout_gdb.py $(KERNEL_QEMU_MAIN_O).facts/structs.tsv CrashSnapshot > $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@

## Verify that exception-frame offsets are consistent and the hand-written
## SAVE/RESTORE macros contain real assembly, not placeholder/empty bodies.
.PHONY: kernel-verify-exception-frame
kernel-verify-exception-frame: $(KERNEL_EXC_CONTEXT_OFFSETS)
	@python3 scripts/verify_exception_frame.py

.PHONY: _kernelbuild-rpi5
_kernelbuild-rpi5: kernel-lib-check kernel-verify-exception-frame \
	$(KERNEL_RPI5_ELF) $(KERNEL_RPI5_TEST_SHELL_ELF) $(KERNEL_RPI5_PRODUCTION_SHELL_ELF) \
	$(KERNEL_RPI5_MAIN_DEBUG_O)
	python3 scripts/check_fallback_counters.py $(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv

kernelbuild-rpi5: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-rpi5

# GitHub issue #889: the RPi5 runners' GDB commands, and the helpers they
# source, against the RPi5 debug kernel they drive.
# allcheck runs this stamp with no wiring of its own (GitHub issue #891):
# kernelcheck -> kernelbuild-check -> _kernelbuild-images ->
# _kernelbuild-rpi5-debug, whose prerequisites include it.
KERNEL_RPI5_GDB_HELPER_NAMES_STAMP := _build/gdb-helper-names-rpi5.stamp
$(KERNEL_RPI5_GDB_HELPER_NAMES_STAMP): $(KERNEL_RPI5_DEBUG_ELF) $(KERNEL_RPI5_DEBUG_METADATA) $(wildcard scripts/*.gdb) $(wildcard scripts/*.py) $(wildcard scripts/*.sh)
	python3 scripts/buildcheck_gdb_helper_names.py $(KERNEL_RPI5_DEBUG_ELF) --metadata $(KERNEL_RPI5_DEBUG_METADATA) --rpi5
	python3 scripts/buildcheck_gdb_helper_names.py $(KERNEL_RPI5_DEBUG_ELF) --metadata $(KERNEL_RPI5_DEBUG_METADATA) --rpi5 --controls
	touch $@

.PHONY: _kernelbuild-rpi5-debug kernelbuild-rpi5-debug
_kernelbuild-rpi5-debug: kernel-lib-check kernel-verify-exception-frame \
	$(KERNEL_RPI5_DEBUG_ELF) $(KERNEL_RPI5_DEBUG_METADATA) \
	$(KERNEL_RPI5_GDB_HELPER_NAMES_STAMP)

kernelbuild-rpi5-debug: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-rpi5-debug

## kernel/MEMORY_MAP.md's checkable rows against both linked kernels.  Here
## rather than in a check lane because it needs both ELFs and nothing else,
## and because a memory map that is only verified when someone runs the
## slow suite is a memory map that is wrong when someone trusts it.
.PHONY: kernel-memory-map-check
kernel-memory-map-check: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernel-memory-map-check

.PHONY: _kernel-memory-map-check
_kernel-memory-map-check: _kernelbuild-rpi5 _kernelbuild-qemu
	python3 scripts/buildcheck_kernel_memory_map.py

## kernel/models/README.md's action rows against both kernels' call-graph
## tables (GitHub issue #987, option A): a mapped function may be defined in
## either kernel, so the check needs both main.o tables and runs once here.
## `make model-map-restamp` rewrites the Reviewed stamps from the same
## tables (scripts/checkpoint_rebase.py runs it after a stamp-only conflict).
MODEL_MAP_TABLES = $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv $(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv
MODEL_MAP_STAMP  = $(KERNEL_DIR)/build/model_function_map.ok
$(MODEL_MAP_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) $(KERNEL_DIR)/models/README.md $(KERNEL_DIR)/models/function_map_digests.tsv $(wildcard $(KERNEL_DIR)/models/*.tla) scripts/buildcheck_model_function_map.py scripts/call_graph_table.py
	python3 scripts/buildcheck_model_function_map.py $(MODEL_MAP_TABLES)
	@touch $@

## kernel/models/README.md's state tables against what each function of both
## kernels writes and how it holds the lock around it (GitHub issue #2141,
## docs/MODEL_STATE_CHECK.md), from the compiler's skeleton facts.
MODEL_STATE_FACTS = $(KERNEL_QEMU_MAIN_O).facts/skeleton.tsv $(KERNEL_RPI5_MAIN_O).facts/skeleton.tsv
MODEL_STATE_STAMP = $(KERNEL_DIR)/build/model_state.ok
$(MODEL_STATE_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) $(KERNEL_DIR)/models/README.md $(wildcard $(KERNEL_DIR)/models/*.tla) scripts/buildcheck_model_state.py scripts/buildcheck_model_function_map.py scripts/pass_line.py
	python3 scripts/buildcheck_model_state.py $(MODEL_STATE_FACTS)
	@touch $@

## GitHub issue #1586: every lock guard type held across the in-place sleep
## is on the reviewed list in the script, from both kernels' facts.
SLEEP_HELD_GUARDS_STAMP = $(KERNEL_DIR)/build/sleep_held_guards.ok
$(SLEEP_HELD_GUARDS_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) scripts/buildcheck_sleep_held_guards.py scripts/call_graph_table.py
	python3 scripts/buildcheck_sleep_held_guards.py $(KERNEL_QEMU_MAIN_O).facts $(KERNEL_RPI5_MAIN_O).facts
	@touch $@

## GitHub issue #2737: the places that wait for another CPU where interrupts
## may be masked, from both kernels' facts, against the reviewed list.
IRQ_WAIT_STAMP = $(KERNEL_DIR)/build/irq_wait.ok
$(IRQ_WAIT_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) scripts/buildcheck_irq_wait.py scripts/irq_wait_sites.tsv
	python3 scripts/buildcheck_irq_wait.py $(KERNEL_QEMU_MAIN_O).facts $(KERNEL_RPI5_MAIN_O).facts
	@touch $@

## The facts of every riscv32 root for the check below (GitHub issue #2418):
## the takibi step alone, about a second each and ten for each root of the
## core, whenever any kernel source changes. The compiles also hold each root
## to scripts/allowed_callers.tsv (#2489). The directories are this rule's own,
## so the riscv32 lanes running beside it cannot swap a table under the check.
RISCV32_FACTS_DIR       = $(KERNEL_DIR)/build/riscv32_facts
RISCV32_FACTS_PLATFORMS = soc soc-fb soc-slides
RISCV32_FACTS_CORE      = kernel slides-qemu slides soc-program
RISCV32_FACTS_BARE      = qemu soc soc-fb
RISCV32_GLOBAL_TABLES   = $(patsubst %,$(RISCV32_FACTS_DIR)/%/boot.o.facts/globals.tsv,qemu $(RISCV32_FACTS_PLATFORMS)) \
	$(patsubst %,$(RISCV32_FACTS_DIR)/core/%/core.o.facts/globals.tsv,$(RISCV32_FACTS_CORE)) \
	$(foreach p,$(RISCV32_FACTS_BARE),$(RISCV32_FACTS_DIR)/bare/$p/$p.o.facts/globals.tsv)
RISCV32_FACTS_STAMP     = $(RISCV32_FACTS_DIR)/facts.ok
$(RISCV32_FACTS_STAMP): $(TAKIBI) $(wildcard scripts/run_riscv32_*_qemutest.py) scripts/buildcheck_riscv32_compile.py scripts/allowed_callers.tsv $(wildcard kernel/tests/riscv32_core/program/*.S) $(shell find kernel -path kernel/build -prune -o -name '*.tkb' -print)
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only $(TAKIBI) $(RISCV32_FACTS_DIR)/qemu
	@for p in $(RISCV32_FACTS_PLATFORMS); do \
	  $(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only --platform $$p $(TAKIBI) $(RISCV32_FACTS_DIR)/$$p || exit $$?; \
	done
	@for p in $(RISCV32_FACTS_BARE); do \
	  $(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py $$p --compile-only $(TAKIBI) $(RISCV32_FACTS_DIR)/bare/$$p || exit $$?; \
	done
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py --compile-only $(TAKIBI) $(RISCV32_FACTS_DIR)/core
	@touch $@

## What the compiler does not judge about the kernels' globals, from their
## globals.tsv facts (GitHub issues #1012, #2138, docs/GLOBAL_PROTECTION.md):
## which one may exist only inside `unsafe`, and that one's boundary. The AMD64
## boot image is one of the tables (#2785); the control takes a class from one
## of its globals.
GLOBAL_PROTECTION_TABLES = $(KERNEL_QEMU_MAIN_O).facts/globals.tsv $(KERNEL_RPI5_MAIN_O).facts/globals.tsv $(KERNEL_AMD64_BOOT_O).facts/globals.tsv $(RISCV32_GLOBAL_TABLES)
GLOBAL_PROTECTION_STAMP  = $(KERNEL_DIR)/build/global_protection.ok
$(GLOBAL_PROTECTION_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) $(KERNEL_AMD64_BOOT_O) $(RISCV32_FACTS_STAMP) $(wildcard kernel/arch/riscv/*/*.S kernel/tests/riscv32_core/*.S) $(KERNEL_QEMU_ELF) $(KERNEL_RPI5_ELF) scripts/check_asid_boot_config.py scripts/struct_layout_gdb.py scripts/buildcheck_global_protection.py scripts/buildcheck_unread_globals.py scripts/debugger_set_globals.tsv scripts/check_exception_cpu_snapshots.py scripts/allowed_callers.tsv scripts/kernel_caller_facts.py
	python3 scripts/buildcheck_global_protection.py --control-amd64 $(GLOBAL_PROTECTION_TABLES)
	python3 scripts/buildcheck_global_protection.py $(GLOBAL_PROTECTION_TABLES)
	python3 scripts/buildcheck_unread_globals.py $(GLOBAL_PROTECTION_TABLES)
	@touch $@

.PHONY: _model-map-restamp model-map-restamp
_model-map-restamp: $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O)
	python3 scripts/buildcheck_model_function_map.py --restamp $(MODEL_MAP_TABLES)

model-map-restamp: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _model-map-restamp

## GitHub issue #1860 (decision B, stage 1): every name a kernel file uses
## from outside its transitive `use` closure, from both kernels' and the AMD64
## boot image's useclosure.tsv facts (#2785), against the shrink-only
## scripts/use_closure_inventory.tsv.
## Stage 2 adds the EL0 test payloads (their own `use` closures).
USE_CLOSURE_OBJS = $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) \
	$(KERNEL_RPI5_USER_PAYLOAD_TKB_O) \
	$(KERNEL_BUSY_LOOP_O) \
	$(KERNEL_PEER_READ_O) \
	$(KERNEL_PEER_SETTINGS_O) \
	$(KERNEL_CLOEXEC_O) \
	$(KERNEL_PPOLL_PROBE_O) \
	$(KERNEL_PIPE_PROBE_O) \
	$(KERNEL_SOCKET_PROBE_O) \
	$(KERNEL_PTY_PROBE_O) \
	$(KERNEL_SYSCALL_FIXTURE_O) \
	$(KERNEL_AFFINITY_O) \
	$(KERNEL_SPREAD_O) \
	$(KERNEL_MOVECOST_O) \
	$(KERNEL_PEER_MUTATE_O) \
	$(KERNEL_PROTOCOL_TRACE_O) \
	$(KERNEL_PEER_EXEC_O) \
	$(KERNEL_PEER_FORK_O) \
	$(KERNEL_PEER_SLEEP_O) \
	$(KERNEL_HANG_CORE_O) \
	$(KERNEL_SIGNAL_BOUNDARY_O) \
	$(KERNEL_NESTED_EXEC_O) \
	$(KERNEL_EXEC_ENOMEM_O) \
	$(KERNEL_TERMINAL_O) \
	$(KERNEL_SESSION_O)
USE_CLOSURE_STAMP = $(KERNEL_DIR)/build/use_closure.ok
USE_CLOSURE_TABLES = $(addsuffix .facts/useclosure.tsv,$(USE_CLOSURE_OBJS) $(KERNEL_AMD64_BOOT_O))
$(USE_CLOSURE_STAMP): $(USE_CLOSURE_OBJS) $(KERNEL_AMD64_BOOT_O) scripts/buildcheck_use_closure.py scripts/use_closure_inventory.tsv
	python3 scripts/buildcheck_use_closure.py --control
	python3 scripts/buildcheck_use_closure.py --control-amd64 $(USE_CLOSURE_TABLES)
	python3 scripts/buildcheck_use_closure.py $(USE_CLOSURE_TABLES)
	@touch $@

## GitHub issue #2133: every function of both kernels, of their production
## images, of the EL0 programs and of the AMD64 boot image lowers to the common IR. The compiles refuse one that does not
## (--require-ir); this refuses a table that is missing, stale or incomplete.
## The production images are checked where they are compiled.
IR_COVERAGE_STAMP = $(KERNEL_DIR)/build/ir_coverage.ok
$(IR_COVERAGE_STAMP): $(USE_CLOSURE_OBJS) $(KERNEL_AMD64_BOOT_O) scripts/buildcheck_ir_coverage.py
	python3 scripts/buildcheck_ir_coverage.py $(addsuffix .facts,$(USE_CLOSURE_OBJS) $(KERNEL_AMD64_BOOT_O))
	@touch $@

## ir-interp-check: every linux_user program in the reference interpreter of the
## common IR, compared with the compiled program (#2134,
## docs/IR_INTERPRETER.md). `make linuxcheck` leaves out the expensive ones
## (--quick); `make fullcheck` runs all of them, some for minutes.
.PHONY: ir-interp-check
ir-interp-check: linuxbuild
	@$(NICE_HEAVY) python3 scripts/ir_interp_check.py --long $(LINUX_USER_BINS:.exe=_exe.o)

.PHONY: ir-coverage-control
ir-coverage-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_ir_coverage.py --control $(TAKIBI)

FRAME_API_STAMP = $(KERNEL_DIR)/build/frame_api.ok
$(FRAME_API_STAMP): $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O) $(KERNEL_AMD64_BOOT_O) $(KERNEL_DIR)/RAW_MINT_FILES scripts/buildcheck_frame_api.py
	python3 scripts/buildcheck_frame_api.py $(KERNEL_QEMU_MAIN_O).facts/source-signatures.tsv $(KERNEL_RPI5_MAIN_O).facts/source-signatures.tsv $(KERNEL_AMD64_BOOT_O).facts/source-signatures.tsv
	@touch $@

.PHONY: _kernelbuild
_kernelbuild: _kernelbuild-rpi5 _kernelbuild-qemu _kernelbuild-dma-qemu _kernelbuild-invariant-qemu _amd64-boot-image amd64-entry-image _kernel-memory-map-check $(MODEL_MAP_STAMP) $(MODEL_STATE_STAMP) $(SLEEP_HELD_GUARDS_STAMP) $(IRQ_WAIT_STAMP) $(GLOBAL_PROTECTION_STAMP) $(FRAME_API_STAMP) $(USE_CLOSURE_STAMP) $(IR_COVERAGE_STAMP)
	python3 scripts/buildcheck_kernel_asm_entries.py $(KERNEL_QEMU_MAIN_O).facts/source-signatures.tsv $(KERNEL_RPI5_MAIN_O).facts/source-signatures.tsv $(KERNEL_AMD64_BOOT_O).facts/source-signatures.tsv
	python3 scripts/check_probe_visit_latch.py $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv $(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv
	python3 scripts/buildcheck_copyout_caller_inventory.py $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv $(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv
	python3 scripts/buildcheck_nmi_entry.py $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv $(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv

# The AMD64 entry image is named here because langcheck names it too: in one
# make run of both (allbuild), the image is then one target of that run, and the
# locked sub-make finds it built instead of compiling it at the same time.
kernelbuild: build amd64-entry-image
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild

# Every integration lane reads one or more shared kernel/build artifacts.
# Build their union once under the cross-invocation lock, then release it
# before the long QEMU/RPi5 runs. This preserves the ordinary lane fan-out
# while preventing another Make process from interleaving object writes.
## worker-gates: a worker's gate set (langcheck linuxcheck test
## allcheck-prebuild slowcheck kernelcheck-qemu-main) minus the lanes the
## changed path classes cannot affect (GitHub issue #1854 step 3,
## scripts/worker_lane_select.py). Prints each skipped lane and why, and
## records the selection for `python3 scripts/worker_lane_select.py misses`.
## A kernel/, Makefile, compiler or any unclassified change runs every lane.
## Lanes run one after another, as separate makes. allcheck, cicheck and a
## land never select.
.PHONY: worker-gates
worker-gates:
	@lanes=$$(python3 scripts/worker_lane_select.py select) || exit 1; \
	for lane in $$lanes; do $(MAKE) $$lane || { echo "FAIL worker-gates: $$lane" >&2; exit 1; }; done; \
	echo "PASS worker-gates: $$lanes"

.PHONY: _kernelbuild-check kernelbuild-check
#
# The images alone are a target of their own so CI can build them on every
# core before its one-lane-at-a-time QEMU run (kernelbuild-images, #816
# follow-up): at -j1 they took 17 of a QEMU part's minutes. The buildchecks
# stay in _kernelbuild-check's recipe, so they still run once per lane run.
.PHONY: _kernelbuild-images kernelbuild-images
_kernelbuild-images: _kernelbuild _kernelbuild-qemu-debug _kernelbuild-rpi5-debug \
	$(KERNEL_QEMU_RACE_WINDOW_ELFS) \
	$(KERNEL_QEMU_RACE_OBJECTS) \
	_kernel-debug-layout-check \
	$(KERNEL_CRASH_SNAPSHOT_LAYOUT)

kernelbuild-images: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-images

# The buildchecks run at the same time (GitHub issue #820): serially
# they were about 12 minutes of every QEMU CI part, and CI's -j1 would not
# overlap them as Make prerequisites. They compile into their own temporary
# directories, and running them from this one recipe keeps them under the
# kernel build lock. Each leaves a lane-timing record of its own.
KERNELBUILD_CHECK_ARGS = $(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_QEMU_MAIN_TKB)
_kernelbuild-check: _kernelbuild-images
	TAKIBI_KERNEL_COMPILE_FLAGS='$(KERNEL_QEMU_COMPILE_FLAGS)' bash scripts/run_concurrent_checks.sh \
		buildcheck-backing-exists 'python3 scripts/overlay_pass_cache.py buildcheck-backing-exists -- python3 scripts/buildcheck_backing_exists.py $(KERNELBUILD_CHECK_ARGS)' \
		buildcheck-process-current-phase 'python3 scripts/overlay_pass_cache.py buildcheck-process-current-phase -- python3 scripts/buildcheck_process_current_phase.py $(KERNELBUILD_CHECK_ARGS)' \
		buildcheck-user-write-result 'python3 scripts/overlay_pass_cache.py buildcheck-user-write-result -- python3 scripts/buildcheck_user_write_result.py $(KERNELBUILD_CHECK_ARGS)' \
		buildcheck-exception-cpu-access 'python3 scripts/overlay_pass_cache.py buildcheck-exception-cpu-access -- python3 scripts/buildcheck_exception_cpu_access.py $(KERNELBUILD_CHECK_ARGS)' \
		buildcheck-reverted-controls 'python3 scripts/overlay_pass_cache.py buildcheck-reverted-controls -- python3 scripts/buildcheck_reverted_controls.py $(KERNELBUILD_CHECK_ARGS)' \
		riscv32-compile-check '$(RISCV32_COMPILE_CHECK)'
	MAKE='$(MAKE)' bash scripts/buildcheck_ext2_reproducible.sh $(KERNEL_USER_BUILD_DIR) $(KERNEL_EXT2_FAKE_TIME)
	MAKE='$(MAKE)' bash scripts/buildcheck_kernel_reproducible.sh $(KERNEL_QEMU_MAIN_TKB)=$(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_TKB)=$(KERNEL_RPI5_MAIN_O)
	python3 scripts/buildcheck_kernel_elf_closure.py .
	@# GitHub issue #2409: a worker's gate shows raw-site growth before a land.
	python3 scripts/check_trust_ledger.py --check-raw-sites $(KERNEL_DIR)/build

kernelbuild-check: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-check

## race-window-objects: compile every race-window overlay, armed and
## reverted, without linking or booting QEMU (GitHub issue #1685). The cheap
## pre-land check after a change that may break an overlay's anchor;
## kernelbuild-check builds the same objects.
.PHONY: race-window-objects _race-window-objects
_race-window-objects: $(KERNEL_QEMU_RACE_OBJECTS)
	@echo "PASS race-window-objects: $(words $(KERNEL_QEMU_RACE_OBJECTS)) overlay objects compiled ($(words $(KERNEL_QEMU_RACE_ALL)) windows, armed and reverted)"

race-window-objects: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _race-window-objects

.PHONY: kernel-debug-layout-check _kernel-debug-layout-check
kernel-debug-layout-check: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernel-debug-layout-check

_kernel-debug-layout-check: _kernelbuild _kernelbuild-qemu-debug
	python3 scripts/buildcheck_kernel_memory_map.py --debug

## trustedbasecheck: repeatable inventory of the maintained kernel's checked
## source coverage and explicit trusted boundaries. Reads build-produced
## depfiles, so it depends on kernelbuild rather than guessing from the tree.
## Counts are split by trust class (production, kernel-test, el0-test;
## scripts/trust_class.py, #1621).
.PHONY: trustedbasecheck
trustedbasecheck: kernelbuild
	python3 scripts/measure_trusted_base.py
	python3 scripts/check_trust_ledger.py --report --build-dir kernel/build

## RPI5_SERIAL_DEV: empty by default, resolved at runtime by
## scripts/rpi5_uart_dev.sh (which picks the ttyACM device out by its
## /dev/serial/by-id label). Override only if the auto-detected device is
## wrong.
RPI5_SERIAL_DEV ?=
# The connected Debug Probe/board has been validated at 30 MHz SWD; use
# RPI5_SWD_SPEED=1000 when a different probe/cable needs the conservative
# speed.
RPI5_SWD_SPEED ?= 30000

# A compile is not an integration pass. This deliberately fails until the
# first observable RPi5 EL1 milestone connects its real-hardware harness.
kernelcheck-rpi5: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-rpi5

_kernelcheck-rpi5:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" bash scripts/run_kernel_hwtest_rpi5.sh

## Focused physical-board check for the deliberate software BRK. Unlike the
## ordinary RPi5 lane's external UART BREAK, this stops at a deterministic EL1
## checkpoint and must walk compiler-generated frames to the boot-assembly
## boundary before resuming the same shell.
##
## Deliberately NOT part of kernelcheck-rpi5, and so not part of allcheck. The
## walk's shape is target-independent and kernelcheck-ddb-qemu now asks every
## question about it (scripts/ddb_software_brk_checks.py is the same file both
## lanes call). What is left here needs silicon -- the BRK debug exception on
## a real Cortex-A76, the Debug Probe UART, an SWD-loaded checkpoint -- and
## costs a second reset and reload of the one board every session shares, so
## it runs at a milestone rather than inside every aggregate.
kernelcheck-ddb-rpi5-software: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-ddb-rpi5-software

_kernelcheck-ddb-rpi5-software:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" bash scripts/run_kernel_ddb_rpi5_softwaretest.sh

## PROFILE_ARTIFACTS: space-separated saved busy-pair JSON artifacts.
## PROFILE_CHART: output SVG path for their revision comparison.
PROFILE_ARTIFACTS ?=
PROFILE_CHART ?= _build/kernel-workload-comparison.svg
.PHONY: profile-kernel-workload-chart
profile-kernel-workload-chart:
	@test -n "$(PROFILE_ARTIFACTS)" || { echo "error: set PROFILE_ARTIFACTS to one or more saved JSON artifacts" >&2; exit 1; }
	python3 scripts/profile_kernel_workload.py chart --output "$(PROFILE_CHART)" $(PROFILE_ARTIFACTS)

## Each long full-system boot already validates the complete ash transcript.
## Keep the ash-only targets below for focused debugging, but do not run their
## duplicate boots from the aggregate checks.  The ordinary PTY smoke covers
## a distinct host terminal path and remains behind the long boot: even after
## removing both duplicate ash boots, running it in the full QEMU fan-out can
## leave its QMP interaction stalled under host load.  Everything remains in
## one dependency graph, so $(TAKIBI) is still built exactly once (see the
## allcheck comment below).  The timing-sensitive DDB checks deliberately
## remain sequential within kernelcheck-ddb-qemu.
## kernelcheck-repeat: run a lane N times and report the failure RATE
## (make kernelcheck-repeat N=20 LANE=kernelcheck-qemu)
##
## An intermittent failure was declared fixed on a clean run of eight --
## twice, wrongly -- because nobody computed that a clean eight against a
## one-in-six event happens 23% of the time. This prints the observed rate
## and how many clean runs the claim would actually need, so the number is
## in front of whoever is about to say "fixed".
##
## Every sample keeps its own artifact directory, and PORT_BASE separates
## concurrent runs: two agents in different worktrees pick different bases
## and stop colliding on the fixed lane ports.
PORT_BASE ?=
REPEAT_MODE ?= measure
N ?= 10
LANE ?= kernelcheck-qemu
kernelcheck-repeat:
	@bash scripts/repeat_kernel_lane.sh --mode "$(REPEAT_MODE)" \
	    $(if $(PORT_BASE),--port-base "$(PORT_BASE)",) \
	    "$(N)" $(MAKE) $(LANE)

kernelcheck-qemu: kernelcheck-qemu-main kernelcheck-qemu-fdt-multibank kernelcheck-dma-qemu kernelcheck-invariant-qemu

# A separate performance run, outside allcheck/cicheck's concurrent fan-out.
# Other host activity can still affect QEMU; run this on a quiet host.
.PHONY: kernelperf-qemu
kernelperf-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ env KERNEL_QEMU_BOOT_DURATION_MODE=enforce $(MAKE) _kernelcheck-qemu-main

kernelcheck-qemu-main: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-main

_kernelcheck-qemu-main:
	@# GitHub issue #1205/#834: a view line its filter cannot select fails
	@# here in seconds, before the boot that would fail on it.
	@bash scripts/check_kernel_view_filters.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" python3 scripts/run_kernel_shell_qemu_smoketest.py

kernelcheck-qemu-fdt-multibank: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-fdt-multibank

_kernelcheck-qemu-fdt-multibank:
	@python3 kernel/tests/check_fdt_multibank_qemu.py

kernelcheck-qemu-ash: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-ash

_kernelcheck-qemu-ash:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_ash_qemutest.sh

## Exercise make -> /dev/tty -> miniterm -> ash in a pseudo-terminal.  This
## complements the UART protocol tests above by covering the interactive entry
## point and its host-side terminal file descriptors.  It also makes two real
## HTTP requests through the raw-Ethernet bridge, proving that the init-managed
## service is ready and remains alive in this interactive boot profile.
kernelcheck-shell-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-shell-qemu

_kernelcheck-shell-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" python3 scripts/run_kernel_shell_qemu_smoketest.py

kernelcheck-qemu-debug: kernelcheck-qemu-debug-main kernelcheck-gdb-helpers-qemu

# The documented gdb helpers, run against a live debug kernel (#744 audit).
.PHONY: kernelcheck-gdb-helpers-qemu _kernelcheck-gdb-helpers-qemu
kernelcheck-gdb-helpers-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-gdb-helpers-qemu

_kernelcheck-gdb-helpers-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_gdb_helpers_qemu.sh

kernelcheck-qemu-debug-main: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-debug-main

_kernelcheck-qemu-debug-main:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_TRACE_FROM_BOOT=on KERNEL_QEMU_ELF="$(KERNEL_QEMU_DEBUG_ELF)" KERNEL_QEMU_LABEL=qemu-debug KERNEL_QEMU_HWTEST_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-hwtest-qemu-debug" KERNEL_QEMU_SERIAL_PORT=18683 KERNEL_QEMU_QMP_PORT=18678 KERNEL_QEMU_NETDEV_LOCAL_PORT=18684 KERNEL_QEMU_NETDEV_REMOTE_PORT=18685 bash scripts/run_kernel_qemutest.sh

# GitHub issue #965: the negative control for debug-main's trace-from-boot
# variant. On demand, not in allcheck; see the script's header.
.PHONY: kernelcheck-trace-from-boot-control
kernelcheck-trace-from-boot-control: kernelbuild-check
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_trace_from_boot_control.sh

## Preserve every boot separately when chasing a probabilistic failure.
## This is intentionally not part of allcheck: repetition is a diagnostic
## sampling tool, not additional product coverage. Override the default with
## KERNEL_QEMU_DEBUG_REPEAT=<count>.
KERNEL_QEMU_DEBUG_REPEAT ?= 5
kernelcheck-qemu-debug-repeat: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-debug-repeat

## Pinned to check mode. scripts/run_lane.sh reads this target's exit
## status as a verdict, and repeat_kernel_lane.sh's measure mode
## reports a failure RATE and still exits 0 -- which would make the
## lane's PASS receipt say every step passed when some did not.
## Measurement is run by calling that script directly.
_kernelcheck-qemu-debug-repeat:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_DEBUG_REPEAT="$(KERNEL_QEMU_DEBUG_REPEAT)" KERNEL_QEMU_DEBUG_REPEAT_MODE=check bash scripts/repeat_kernel_qemu_debug_check.sh

kernelcheck-qemu-debug-ash: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-qemu-debug-ash

_kernelcheck-qemu-debug-ash:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ASH_ELF="$(KERNEL_QEMU_DEBUG_ELF)" KERNEL_QEMU_ASH_LABEL=qemu-debug KERNEL_QEMU_ASH_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-hwtest-qemu-debug-ash" KERNEL_QEMU_ASH_SERIAL_PORT=18686 KERNEL_QEMU_ASH_NETDEV_LOCAL_PORT=18687 KERNEL_QEMU_ASH_NETDEV_REMOTE_PORT=18688 bash scripts/run_kernel_ash_qemutest.sh

.PHONY: kernelcheck-console-gdb-qemu _kernelcheck-console-gdb-qemu
kernelcheck-console-gdb-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-console-gdb-qemu

_kernelcheck-console-gdb-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" python3 scripts/run_kernel_console_qemutest.py

.PHONY: kernelcheck-churn-gdb-qemu _kernelcheck-churn-gdb-qemu churn-asid-qemu
kernelcheck-churn-gdb-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-churn-gdb-qemu

_kernelcheck-churn-gdb-qemu:
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _build/kernel-churn-layout.gdb
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" python3 scripts/run_kernel_churn_gdb_qemutest.py

## Focused terminal-path check.  This is deliberately separate from the
## ordinary QEMU suite because its expected result is a terminal fail-stop
## serving the read-only UART crash console.
kernelcheck-oops-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-oops-qemu

_kernelcheck-oops-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issue #1404: a frame ELR that differs from the live one must be flagged.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_ELR_CONTROL=frame KERNEL_QEMU_OOPS_GDB_PORT=18537 KERNEL_QEMU_OOPS_SERIAL_PORT=18538 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-elr-control" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=data_abort_write KERNEL_QEMU_OOPS_GDB_PORT=18693 KERNEL_QEMU_OOPS_SERIAL_PORT=18694 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-data-abort" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=child_exec KERNEL_QEMU_OOPS_GDB_PORT=18695 KERNEL_QEMU_OOPS_SERIAL_PORT=18696 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-child-exec" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=child_exec_prepare_failure KERNEL_QEMU_OOPS_GDB_PORT=18691 KERNEL_QEMU_OOPS_SERIAL_PORT=18692 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-child-exec-prepare-failure" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=child_exec_prepare_failure KERNEL_QEMU_OOPS_CONTEXT_CONTROL=invalid_address KERNEL_QEMU_OOPS_GDB_PORT=18607 KERNEL_QEMU_OOPS_SERIAL_PORT=18608 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-invalid-frame" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=child_exec_prepare_failure KERNEL_QEMU_OOPS_CONTEXT_CONTROL=invalid_generation KERNEL_QEMU_OOPS_GDB_PORT=18614 KERNEL_QEMU_OOPS_SERIAL_PORT=18615 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-invalid-generation" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issue #619: the peer's entry is replaced before anything
	@# executes, so core 1 fail-stops during bring-up and its report stops
	@# core 0 for good.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=peer_fault KERNEL_QEMU_OOPS_GDB_PORT=18707 KERNEL_QEMU_OOPS_SERIAL_PORT=18708 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-peer-fault" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issue #556: the same fault while core 0 still holds its CPU
	@# start reservation; GDB holds core 0 there until the peer has been
	@# refused once, so the crash stop must wait for the reservation.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=peer_fault_start_window KERNEL_QEMU_OOPS_GDB_PORT=18605 KERNEL_QEMU_OOPS_SERIAL_PORT=18606 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-peer-fault-start-window" bash scripts/run_kernel_oops_qemutest.sh
	@# The start reservation releases between the failed CAS and its
	@# classification; the refusal uses the value the CAS observed (#613)
	@# and the crash stop retries acquisition.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=peer_fault_start_release KERNEL_QEMU_OOPS_GDB_PORT=18616 KERNEL_QEMU_OOPS_SERIAL_PORT=18617 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-peer-fault-start-release" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issue #1032: EL1 must not execute a writable kernel page
	@# (WXN, identity PXN) or a user page (PXN); each fetch fail-stops.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=el1_exec_writable KERNEL_QEMU_OOPS_GDB_PORT=18626 KERNEL_QEMU_OOPS_SERIAL_PORT=18627 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-el1-exec-writable" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=el1_exec_user KERNEL_QEMU_OOPS_GDB_PORT=18628 KERNEL_QEMU_OOPS_SERIAL_PORT=18629 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-el1-exec-user" bash scripts/run_kernel_oops_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=el1_read_user KERNEL_QEMU_OOPS_GDB_PORT=18630 KERNEL_QEMU_OOPS_SERIAL_PORT=18729 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-el1-read-user" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issue #1032 point 5: a store to a static stack's guard page
	@# takes a translation fault instead of landing in the run below.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=el1_stack_guard KERNEL_QEMU_OOPS_GDB_PORT=18671 KERNEL_QEMU_OOPS_SERIAL_PORT=18672 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-el1-stack-guard" bash scripts/run_kernel_oops_qemutest.sh
	@# GitHub issues #486 and #634: two online cores fault before either
	@# can stop the other, and both reports survive in fault order.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_OOPS_MODE=concurrent_fault KERNEL_QEMU_OOPS_GDB_PORT=18679 KERNEL_QEMU_OOPS_SERIAL_PORT=18680 KERNEL_QEMU_OOPS_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-oops-qemu-concurrent-fault" bash scripts/run_kernel_oops_qemutest.sh

## A real PL011 BREAK enters the resumable, interrupt-safe DDB subset. The
## check inspects state and guarded kernel memory, then proves `continue`
## resumes ordinary boot.
kernelcheck-ddb-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-ddb-qemu

_kernelcheck-ddb-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_DDB_ELF="$(KERNEL_QEMU_DEBUG_ELF)" bash scripts/run_kernel_ddb_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_DDB_ELF="$(KERNEL_QEMU_DEBUG_ELF)" KERNEL_QEMU_DDB_BREAK_SOURCE=software KERNEL_QEMU_DDB_SERIAL_PORT=18704 KERNEL_QEMU_DDB_QMP_PORT=18705 KERNEL_QEMU_DDB_GDB_PORT=18706 KERNEL_QEMU_DDB_NETDEV_LOCAL_PORT=18709 KERNEL_QEMU_DDB_NETDEV_REMOTE_PORT=18710 KERNEL_QEMU_DDB_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-ddb-qemu-software" bash scripts/run_kernel_ddb_qemutest.sh

## Issue #377 regression: the exception-entry stack guard.  Deliberately
## separate from the ordinary QEMU suite for the same reason as
## kernelcheck-oops-qemu -- its expected result is a parked fail-stop.  GDB
## moves SP to just above the boot stack's bottom at a real IRQ entry and
## sends PC back to the entry symbol; the generated single-bit test then
## fires on the ordinary path, with nothing about the kernel modified.
kernelcheck-stack-overflow-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-stack-overflow-qemu

_kernelcheck-stack-overflow-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_stack_overflow_qemutest.sh

## Issues #546/#547/#587: deterministic UART and NetRx publication windows.
## GDB holds the guest at each cross-core race point. The generated lockless
## NetRx control boots weekly (kernelcheck-reverted-boots-qemu).
## GitHub issue #615: each named race window, widened by a source overlay so
## it is crossed on every run. Armed, the ordinary suite must pass; with the
## check the window exercises reverted, the boot must fail-stop with that
## check's activity. The reverted halves of KERNEL_QEMU_RACE_WEEKLY boot
## weekly (kernelcheck-reverted-boots-qemu, #2868).
kernelcheck-race-window-qemu: kernelcheck-race-window-609-qemu kernelcheck-race-window-603-qemu kernelcheck-race-window-633-qemu kernelcheck-race-window-635-qemu kernelcheck-race-window-678-qemu kernelcheck-race-window-830-qemu kernelcheck-race-window-761-qemu

## One lane per window, so an aggregate runs them side by side: each is
## two boots in sequence, and the two together as one lane were the
## aggregate's longest by far.
kernelcheck-race-window-609-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-609-qemu

_kernelcheck-race-window-609-qemu:
	@# GitHub issue #2181: a child that reads its parent link without the run
	@# lock while its parent is reaped takes PID 1's exit; in this lane rather
	@# than one of its own.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=2181-unlocked KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^init: PID 1 exited unexpectedly status=118' KERNEL_QEMU_SERIAL_PORT=18557 KERNEL_QEMU_QMP_PORT=18558 KERNEL_QEMU_NETDEV_LOCAL_PORT=18559 KERNEL_QEMU_NETDEV_REMOTE_PORT=18560 bash scripts/run_kernel_race_window_qemutest.sh

kernelcheck-race-window-603-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-603-qemu

_kernelcheck-race-window-603-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=603 KERNEL_QEMU_RACE_WINDOW_ARMED_WITH=$(KERNEL_QEMU_RACE_COMBINED) KERNEL_QEMU_RACE_WINDOW_REVERTED=skip KERNEL_QEMU_SERIAL_PORT=18676 KERNEL_QEMU_QMP_PORT=18681 KERNEL_QEMU_NETDEV_LOCAL_PORT=18682 KERNEL_QEMU_NETDEV_REMOTE_PORT=18700 bash scripts/run_kernel_race_window_qemutest.sh

kernelcheck-race-window-633-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-633-qemu

_kernelcheck-race-window-633-qemu:
	@# The shell that lost a child asks for it for good, and wait4 answers ECHILD
	@# (the trace's peer), as on Linux (#2150). While WNOHANG answered 0 it slept.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=633 KERNEL_QEMU_RACE_WINDOW_WORKLOAD=churn KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^ddb: trace seq=[0-9]+ cpu=[0-9]+ event=13 pid=[0-9]+ gen=[0-9]+ peer=18446744073709551606 ' KERNEL_QEMU_SERIAL_PORT=18636 KERNEL_QEMU_QMP_PORT=18637 KERNEL_QEMU_NETDEV_LOCAL_PORT=18638 KERNEL_QEMU_NETDEV_REMOTE_PORT=18639 bash scripts/run_kernel_race_window_qemutest.sh

kernelcheck-race-window-635-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-635-qemu

_kernelcheck-race-window-635-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=635 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^workload: settings wake FAILED: the reader is still asleep' KERNEL_QEMU_SERIAL_PORT=18730 KERNEL_QEMU_QMP_PORT=18731 KERNEL_QEMU_NETDEV_LOCAL_PORT=18732 KERNEL_QEMU_NETDEV_REMOTE_PORT=18733 bash scripts/run_kernel_race_window_qemutest.sh
	@# GitHub issue #1626 (ii): with the idle pass gone nothing drains a
	@# deferred inode reclaim, in this lane rather than one of its own.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=1626-no-idle-reclaim KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^protocol-trace: deferred reclaim never completed' KERNEL_QEMU_SERIAL_PORT=18553 KERNEL_QEMU_QMP_PORT=18554 KERNEL_QEMU_NETDEV_LOCAL_PORT=18555 KERNEL_QEMU_NETDEV_REMOTE_PORT=18556 bash scripts/run_kernel_race_window_qemutest.sh
	@# GitHub issue #1216: #1211's RX-resume drain lost wake, in this lane
	@# rather than one of its own (docs/LANE_INVENTORY.md).
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=1211 KERNEL_QEMU_RACE_WINDOW_ARMED=combined KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^ddb: wait pid=[0-9]+ state=blocked waits-for event=uart-tx' KERNEL_QEMU_SERIAL_PORT=18517 KERNEL_QEMU_QMP_PORT=18518 KERNEL_QEMU_NETDEV_LOCAL_PORT=18519 KERNEL_QEMU_NETDEV_REMOTE_PORT=18520 bash scripts/run_kernel_race_window_qemutest.sh

.PHONY: kernelcheck-race-window-678-qemu _kernelcheck-race-window-678-qemu
kernelcheck-race-window-678-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-678-qemu

_kernelcheck-race-window-678-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=678 KERNEL_QEMU_RACE_WINDOW_ARMED=combined KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^freelist contention stage: incomplete$$' KERNEL_QEMU_SERIAL_PORT=18509 KERNEL_QEMU_QMP_PORT=18510 KERNEL_QEMU_NETDEV_LOCAL_PORT=18511 KERNEL_QEMU_NETDEV_REMOTE_PORT=18512 bash scripts/run_kernel_race_window_qemutest.sh

## kernelcheck-profile-qemu: a sampling profile session end to end (#497):
## /proc/takibi/profile start/stop, DDB profile dump, every PMU interrupt
## accounted, a core-1 workload sampled on core 1.
.PHONY: kernelcheck-profile-qemu _kernelcheck-profile-qemu
kernelcheck-profile-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-profile-qemu

_kernelcheck-profile-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_profile_qemutest.sh
	@# GitHub issue #1678: three reverted controls moved here from probe-ticks,
	@# which ran eight guests in a row; same commands, ports and signatures.
	@# GitHub issue #1194: a hand-made frame whose SPSR says EL0t must not reach the El1 landing.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=1194-el0-spsr KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^oops: fail-stop .* ec=0x0000000000000020 ' KERNEL_QEMU_SERIAL_PORT=18521 KERNEL_QEMU_QMP_PORT=18522 KERNEL_QEMU_NETDEV_LOCAL_PORT=18523 KERNEL_QEMU_NETDEV_REMOTE_PORT=18524 bash scripts/run_kernel_race_window_qemutest.sh
	@# And one without PAN must be refused by the probe rather than leave user pages open.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=1194-no-pan KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^scheduler: failed' KERNEL_QEMU_SERIAL_PORT=18525 KERNEL_QEMU_QMP_PORT=18526 KERNEL_QEMU_NETDEV_LOCAL_PORT=18527 KERNEL_QEMU_NETDEV_REMOTE_PORT=18528 bash scripts/run_kernel_race_window_qemutest.sh

.PHONY: kernelcheck-probe-ticks-qemu _kernelcheck-probe-ticks-qemu
kernelcheck-probe-ticks-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-probe-ticks-qemu

_kernelcheck-probe-ticks-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_probe_refusals_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_PROBE_REFUSALS_CONTROL=admitted-drain bash scripts/run_kernel_probe_refusals_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_PROBE_REFUSALS_CONTROL=old-baseline bash scripts/run_kernel_probe_refusals_qemutest.sh

# GitHub issue #761: a functional negative control. A connected read that
# reports the requested length instead of the copied count must fail the
# fixture's long-then-short read.
.PHONY: kernelcheck-race-window-761-qemu _kernelcheck-race-window-761-qemu
kernelcheck-race-window-761-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-761-qemu

_kernelcheck-race-window-761-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=761-unbounded KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^userspace syscall fixture: failed' KERNEL_QEMU_SERIAL_PORT=18622 KERNEL_QEMU_QMP_PORT=18623 KERNEL_QEMU_NETDEV_LOCAL_PORT=18624 KERNEL_QEMU_NETDEV_REMOTE_PORT=18625 bash scripts/run_kernel_race_window_qemutest.sh

# GitHub issue #830: a functional negative control. The NIC fixture pinned
# to core 0 must fail the pinned-phase check.
.PHONY: kernelcheck-race-window-830-qemu _kernelcheck-race-window-830-qemu
kernelcheck-race-window-830-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-race-window-830-qemu

_kernelcheck-race-window-830-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=830-core0 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^nic irq: pinned phase FAILED: cpu 0 ' KERNEL_QEMU_SERIAL_PORT=18618 KERNEL_QEMU_QMP_PORT=18619 KERNEL_QEMU_NETDEV_LOCAL_PORT=18620 KERNEL_QEMU_NETDEV_REMOTE_PORT=18621 bash scripts/run_kernel_race_window_qemutest.sh
	@# GitHub issue #905: a tick-wake one tick late must fail peer_sleep_mask
	@# (#863's first-tick verdict), in this lane rather than one of its own.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=905-late-wake KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^workload: peer sleeper not woken on time while core 0 was masked, registered=1 woken_core_plus_one=2 first_tick=0' KERNEL_QEMU_SERIAL_PORT=18533 KERNEL_QEMU_QMP_PORT=18534 KERNEL_QEMU_NETDEV_LOCAL_PORT=18535 KERNEL_QEMU_NETDEV_REMOTE_PORT=18536 bash scripts/run_kernel_race_window_qemutest.sh
	@# GitHub issue #1802 (slice 5): #705's two controls, removing ToIdle and
	@# never opening CPU 0, must be observed as failure; in this lane rather
	@# than one of their own. Same commands, ports and signatures.
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=705 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^spread: the child never completed EL0 timer ToIdle' KERNEL_QEMU_SERIAL_PORT=18501 KERNEL_QEMU_QMP_PORT=18502 KERNEL_QEMU_NETDEV_LOCAL_PORT=18503 KERNEL_QEMU_NETDEV_REMOTE_PORT=18504 bash scripts/run_kernel_race_window_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=705-missed-arrival KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^spread: the child never completed EL0 timer ToIdle' KERNEL_QEMU_SERIAL_PORT=18505 KERNEL_QEMU_QMP_PORT=18506 KERNEL_QEMU_NETDEV_LOCAL_PORT=18507 KERNEL_QEMU_NETDEV_REMOTE_PORT=18508 bash scripts/run_kernel_race_window_qemutest.sh

kernelcheck-uart-wake-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-uart-wake-qemu

_kernelcheck-uart-wake-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_uart_wake_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_UART_WAKE_MODE=peer-suite KERNEL_QEMU_UART_WAKE_SERIAL_PORT=18713 KERNEL_QEMU_UART_WAKE_GDB_PORT=18714 KERNEL_QEMU_UART_WAKE_NETDEV_LOCAL_PORT=18715 KERNEL_QEMU_UART_WAKE_NETDEV_REMOTE_PORT=18716 KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-uart-wake-qemu-peer-suite" bash scripts/run_kernel_uart_wake_qemutest.sh

## Two windows around /bin/affinity, watched with gdb rather than printed by
## the kernel. GitHub issue #9's migration gate: the probe pins itself to
## CPU 1 and asks for a syscall outside the peer-safety table, and gdb must
## see the gate fire on CPU 1 for it and core 0 dispatch it again. GitHub
## issue #571's wait4 window: gdb stops CPU0 between wait4's two walks of its
## child list and lets only CPU1 run, which is the interleaving that answered
## ECHILD for a child that was collectable.
kernelcheck-affinity-gdb-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-affinity-gdb-qemu

_kernelcheck-affinity-gdb-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_AFFINITY_GDB_MODE=exec-enomem KERNEL_QEMU_AFFINITY_GDB_SERIAL_PORT=18725 KERNEL_QEMU_AFFINITY_GDB_GDB_PORT=18726 KERNEL_QEMU_AFFINITY_GDB_NETDEV_LOCAL_PORT=18727 KERNEL_QEMU_AFFINITY_GDB_NETDEV_REMOTE_PORT=18728 KERNEL_QEMU_AFFINITY_GDB_ELF="kernel/build/qemu/kernel-debug.elf" KERNEL_QEMU_AFFINITY_GDB_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-exec-enomem-qemu" bash scripts/run_kernel_affinity_gdb_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" bash scripts/run_kernel_affinity_gdb_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_AFFINITY_GDB_MODE=reap KERNEL_QEMU_AFFINITY_GDB_SERIAL_PORT=18721 KERNEL_QEMU_AFFINITY_GDB_GDB_PORT=18722 KERNEL_QEMU_AFFINITY_GDB_NETDEV_LOCAL_PORT=18723 KERNEL_QEMU_AFFINITY_GDB_NETDEV_REMOTE_PORT=18724 KERNEL_QEMU_AFFINITY_GDB_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-affinity-reap-qemu" bash scripts/run_kernel_affinity_gdb_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_AFFINITY_GDB_MODE=rollover KERNEL_QEMU_AFFINITY_GDB_SERIAL_PORT=18660 KERNEL_QEMU_AFFINITY_GDB_GDB_PORT=18661 KERNEL_QEMU_AFFINITY_GDB_NETDEV_LOCAL_PORT=18662 KERNEL_QEMU_AFFINITY_GDB_NETDEV_REMOTE_PORT=18663 KERNEL_QEMU_AFFINITY_GDB_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-affinity-rollover-qemu" bash scripts/run_kernel_affinity_gdb_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_AFFINITY_GDB_MODE=starve KERNEL_QEMU_AFFINITY_GDB_SERIAL_PORT=18664 KERNEL_QEMU_AFFINITY_GDB_GDB_PORT=18665 KERNEL_QEMU_AFFINITY_GDB_NETDEV_LOCAL_PORT=18666 KERNEL_QEMU_AFFINITY_GDB_NETDEV_REMOTE_PORT=18667 KERNEL_QEMU_AFFINITY_GDB_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-affinity-starve-qemu" bash scripts/run_kernel_affinity_gdb_qemutest.sh

## Issue #414: fail each of the five scheduled_process_alloc acquisitions
## once, one QEMU boot per point. GDB returns the allocator's OutOfMemory
## variant directly, including the second root-page request after the first
## root page has been acquired. The kernel's own end-of-run counters prove
## the refusal was reported and every pooled record and page came back.
## Uses the DWARF-enabled ELF.
kernelcheck-alloc-rollback-qemu: kernelbuild-check
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-alloc-rollback-qemu

## The five points are five independent boots, each with ports of its own,
## so `make -j` runs them at once: the lane took 223.6 s of a 249.1 s
## allcheck span when they ran one after another, 120.6 s of it alone after
## every other lane had finished. Under TAKIBI_JOBS=1 (CI) they still run one
## at a time. process-record keeps the runner's default ports.
ALLOC_ROLLBACK_POINTS := process-record stack-run address-space-root \
	image-record fd-context address-space-backing cow-read
_kernelcheck-alloc-rollback-qemu: \
	$(addprefix _kernelcheck-alloc-rollback-,$(ALLOC_ROLLBACK_POINTS))

.PHONY: $(addprefix _kernelcheck-alloc-rollback-,$(ALLOC_ROLLBACK_POINTS))
_kernelcheck-alloc-rollback-process-record:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=process-record bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-stack-run:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=stack-run KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18640 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18641 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18642 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18643 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18644 bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-address-space-root:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=address-space-root KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18645 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18646 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18647 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18648 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18649 bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-image-record:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=image-record KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18650 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18651 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18652 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18653 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18654 bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-fd-context:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=fd-context KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18655 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18656 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18657 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18658 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18659 bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-address-space-backing:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=address-space-backing KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18631 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18632 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18633 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18634 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18635 bash scripts/run_kernel_alloc_rollback_qemutest.sh
_kernelcheck-alloc-rollback-cow-read:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_ALLOC_ROLLBACK_POINT=cow-read KERNEL_QEMU_ALLOC_ROLLBACK_SERIAL_PORT=18600 KERNEL_QEMU_ALLOC_ROLLBACK_GDB_PORT=18601 KERNEL_QEMU_ALLOC_ROLLBACK_QMP_PORT=18602 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_LOCAL_PORT=18603 KERNEL_QEMU_ALLOC_ROLLBACK_NETDEV_REMOTE_PORT=18604 bash scripts/run_kernel_alloc_rollback_qemutest.sh

## Issue #713: the debug sidecar's variant return ABI, executed. A small
## bare-metal fixture returns variants of four leaves (32 bytes), eight and
## nine leaves from real non-inlined callees; GDB forces a payload-free case
## at each callee's first instruction from the sidecar alone, and the caller
## reports what arrived. Production and -g lowering are separate boots. Two
## counterfactuals feed a regressed classification (every leaf in a
## register; the C over-16-bytes rule) and must fail with the mismatch at
## the probe they break. Each boot takes about a second.
kernelcheck-debug-return-abi-qemu: build
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-debug-return-abi-qemu

DEBUG_RETURN_ABI_RUNS := production debug direct-classifier c-size-rule per-field-registers
_kernelcheck-debug-return-abi-qemu: \
	$(addprefix _kernelcheck-debug-return-abi-,$(DEBUG_RETURN_ABI_RUNS))

.PHONY: kernelcheck-debug-return-abi-qemu _kernelcheck-debug-return-abi-qemu \
	$(addprefix _kernelcheck-debug-return-abi-,$(DEBUG_RETURN_ABI_RUNS))
_kernelcheck-debug-return-abi-production:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env DEBUG_RETURN_ABI_FLAVOR=production bash scripts/run_kernel_debug_return_abi_qemutest.sh
_kernelcheck-debug-return-abi-debug:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env DEBUG_RETURN_ABI_FLAVOR=debug DEBUG_RETURN_ABI_GDB_PORT=18611 bash scripts/run_kernel_debug_return_abi_qemutest.sh
_kernelcheck-debug-return-abi-direct-classifier:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env DEBUG_RETURN_ABI_COUNTERFACTUAL=direct-classifier DEBUG_RETURN_ABI_GDB_PORT=18612 bash scripts/run_kernel_debug_return_abi_qemutest.sh
_kernelcheck-debug-return-abi-c-size-rule:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env DEBUG_RETURN_ABI_COUNTERFACTUAL=c-size-rule DEBUG_RETURN_ABI_GDB_PORT=18613 bash scripts/run_kernel_debug_return_abi_qemutest.sh
_kernelcheck-debug-return-abi-per-field-registers:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env DEBUG_RETURN_ABI_COUNTERFACTUAL=per-field-registers DEBUG_RETURN_ABI_GDB_PORT=18609 bash scripts/run_kernel_debug_return_abi_qemutest.sh

## kernelsh-qemu: boot the standalone kernel, attach the current terminal to
## its TCP-backed UART console, and forward localhost:18080 to guest httpd.
## Exit miniterm with Ctrl-].
kernelsh-qemu: kernelbuild-qemu
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	@TAKIBI_EXT2_POSTCHECK=report-only bash scripts/run_kernel_shell_qemu.sh

## kernelsh-rpi5: inject the standalone kernel over SWD and attach the current
## terminal to the RPi5 Debug Probe UART. Requires python3-serial (the Debian
## package is python3-serial); exit miniterm with Ctrl-].
kernelsh-rpi5: kernelbuild-rpi5
	@RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" bash scripts/run_kernel_shell_rpi5.sh

## kernelcheck-shell-rpi5: opt-in HTTP smoke of the same interactive shell ELF,
## then (#1827) the fan tach: spinning after fan on, stopped after fan off.
## Overwrites the dedicated sacrificial USB drive; deliberately in no aggregate.
.PHONY: kernelcheck-shell-rpi5 _kernelcheck-shell-rpi5
kernelcheck-shell-rpi5: kernelbuild-rpi5
	@bash scripts/run_lane.sh $@ $(MAKE) _kernelcheck-shell-rpi5

_kernelcheck-shell-rpi5:
	@RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" bash scripts/run_kernel_shell_rpi5_smoketest.sh

## churn-qemu / hwcheck-churn-rpi5: one sample of the process-churn workload
## (/bin/churn.sh through the interactive shell image; GitHub issue #584).
## A finder, deliberately in no aggregate: take a rate with
## `scripts/repeat_kernel_lane.sh N make churn-qemu`. CHURN_ROUNDS sets the
## rounds per sample. The RPi5 one takes the board lease like any other.
CHURN_ROUNDS ?= 100
churn-qemu: kernelbuild-qemu
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	@python3 scripts/run_kernel_churn.py --platform qemu --rounds $(CHURN_ROUNDS)

hwcheck-churn-rpi5: kernelbuild-rpi5
	@RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" python3 scripts/run_kernel_churn.py --platform rpi5 --rounds $(CHURN_ROUNDS)

## load-qemu / hwcheck-load-rpi5: GitHub issue #742 stage 1, one sample of
## the multicore load
## with programs Linux distributions ship (BusyBox xargs -P, stress-ng's
## fork/pipe/exec stressors, hackbench) under four vCPUs, through the
## interactive shell. A finder in no aggregate, like churn-qemu: what it
## finds gets a deterministic lane; its times are RECORDED, never judged on
## QEMU. LOAD_SECONDS is each stressor's run, LOAD_JOBS the xargs jobs,
## LOAD_LOOPS hackbench's loops. The report lands in
## _build/kernel-load-<platform>/load-report.txt, and each sample is appended
## to docs/LOAD_SERIES.md beside Linux on the same machine (#1158). Both boot
## the same rootfs. LOAD_LINUX_TRANSCRIPT is the board's output under Raspberry
## Pi OS, which no runner here can produce.
## Both boot the production roots, not the test kernels (#1799).
## Time verdicts are the board's, over repeated samples
## (scripts/repeat_kernel_lane.sh N make hwcheck-load-rpi5).
LOAD_SECONDS ?= 10
LOAD_JOBS ?= 64
LOAD_LOOPS ?= 200
# Empty means the runner's default: the phases this kernel can run today.
# The others, and the issue each waits for, are named in every report.
LOAD_PHASES ?=
# GitHub issue #1799: the load and perf-weekly boot the production roots,
# not the test kernels (kernel-production.elf on QEMU, its shell-image patch
# kernel-production-shell.elf on the RPi5). The _-prefixed recipes carry no
# build, so slowcheck_kernel_load_invocation.py reads them with make -n.
KERNEL_LOAD_ELF_ENV = KERNEL_QEMU_SHELL_ELF=$(CURDIR)/$(KERNEL_QEMU_PRODUCTION_ELF) \
	KERNEL_RPI5_SHELL_ELF=$(CURDIR)/$(KERNEL_RPI5_PRODUCTION_SHELL_ELF)
.PHONY: load-qemu _load-qemu
load-qemu: kernelbuild-production
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	@$(MAKE) --no-print-directory _load-qemu
_load-qemu:
	@$(KERNEL_LOAD_ELF_ENV) KERNEL_QEMU_SHELL_SMP=4 python3 scripts/run_kernel_load.py --platform qemu --seconds $(LOAD_SECONDS) --jobs $(LOAD_JOBS) --loops $(LOAD_LOOPS) --record $(if $(LOAD_PHASES),--phases $(LOAD_PHASES))

## cpython-canary-qemu / cpython-canary-image / cpython-canary-host: Alpine's
## CPython on the production QEMU kernel (#2367): run the two L1 commands of
## #1711, kernel/tests/cpython/checks.py and app.py, and report the syscalls the
## kernel lacks, also when CPython fails. kernelcheck-dma-qemu runs all but app.py
## without that report, in every land and CI run. The -host target runs them
## under qemu-aarch64 user mode, which says whether the image itself works. The
## packages are cached outside the tree.
## CPYTHON_CANARY_KERNEL=ELF boots another kernel; CPYTHON_CANARY_FLAGS goes to
## scripts/run_cpython_canary.py (for example --run 'python3 -B -m json.tool').
CPYTHON_CANARY_DIR := _build/cpython-canary
CPYTHON_CANARY_IMAGE := $(CPYTHON_CANARY_DIR)/ext2.img
CPYTHON_CANARY_KERNEL ?=
CPYTHON_CANARY_FLAGS ?=
$(CPYTHON_CANARY_IMAGE): scripts/cpython_canary_image.py scripts/cpython_canary_packages.mk kernel/tests/cpython/checks.py kernel/tests/cpython/app.py $(KERNEL_BUSYBOX_STATIC) $(KERNEL_THREAD_LINUX_ELF)
	python3 scripts/cpython_canary_image.py --busybox $(KERNEL_BUSYBOX_STATIC) --thread-probe $(KERNEL_THREAD_LINUX_ELF) --out $@ --stage $(CPYTHON_CANARY_DIR)/stage
.PHONY: cpython-canary-packages cpython-canary-image cpython-canary-host cpython-canary-qemu
cpython-canary-packages:
	@python3 scripts/cpython_canary_image.py --fetch-only
cpython-canary-image:
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(CPYTHON_CANARY_IMAGE)
cpython-canary-host: cpython-canary-image
	@python3 scripts/run_cpython_canary.py --host-only --stage $(CPYTHON_CANARY_DIR)/stage $(CPYTHON_CANARY_FLAGS)
cpython-canary-qemu: build cpython-canary-image
	@$(if $(CPYTHON_CANARY_KERNEL),:,$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_QEMU_PRODUCTION_ELF))
	@python3 scripts/run_cpython_canary.py --kernel $(or $(CPYTHON_CANARY_KERNEL),$(KERNEL_QEMU_PRODUCTION_ELF)) --image $(CPYTHON_CANARY_IMAGE) --stage $(CPYTHON_CANARY_DIR)/stage $(CPYTHON_CANARY_FLAGS)

## cpythonsh-qemu: kernelsh-qemu's terminal session with the canary's image and
## kernel: type python3 at the prompt. Exit miniterm with Ctrl-].
.PHONY: cpythonsh-qemu
cpythonsh-qemu: build cpython-canary-image
	@$(if $(CPYTHON_CANARY_KERNEL),:,$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_QEMU_PRODUCTION_ELF))
	@TAKIBI_EXT2_POSTCHECK=report-only KERNEL_QEMU_SHELL_SKIP_NETWORK=1 \
		KERNEL_QEMU_SHELL_ELF=$(or $(CPYTHON_CANARY_KERNEL),$(KERNEL_QEMU_PRODUCTION_ELF)) \
		KERNEL_SHELL_EXT2_IMAGE=$(CPYTHON_CANARY_IMAGE) bash scripts/run_kernel_shell_qemu.sh

## linux-reference-qemu / linux-reference-rpi5 / rpi5-sdcard: the Linux
## reference environment, reproducible from make (#1158, maintainer decision
## D51: no full-device backup). Each builds or fetches pinned, SHA-256-checked
## inputs around the same ext2-shell fixture the Takibi side boots. QEMU virt
## (four vCPUs): kernel/build/user/load-linux/{Image,initramfs.cpio}, which
## load-qemu boots beside Takibi. RPi5: kernel/build/user/rpi5-linux/{Image,
## initramfs.cpio,SHA256SUMS}, entered from RAM over SWD
## (docs/RPI5_LINUX_LOAD.md); its init carries the pristine fixture and
## `usb-root` rewrites the USB prefix from it before and after a run, as the
## Takibi shell kernel does on every boot. rpi5-sdcard SDCARD_BOOT=<mounted
## boot partition> (re)installs the Takibi stub, the card's only Takibi part.
## None of these touches a board; downloads are cached outside the tree.
.PHONY: linux-reference-qemu linux-reference-rpi5 rpi5-sdcard
linux-reference-qemu: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	bash scripts/build_load_linux_reference.sh $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_USER_BUILD_DIR)/load-linux
	@cd $(KERNEL_USER_BUILD_DIR)/load-linux && sha256sum Image initramfs.cpio
linux-reference-rpi5: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	bash scripts/build_rpi5_linux_reference.sh $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_USER_BUILD_DIR)/rpi5-linux
## usb-root-qemu-check: #1657, usb-root inspect/restore/run from the RPi5
## RAM init archive against a QEMU usb-storage disk, with a corrupted prefix
## restored to the pristine digest. Not in an aggregate; run it after
## changing the Linux reference scripts.
.PHONY: usb-root-qemu-check
usb-root-qemu-check: linux-reference-rpi5 linux-reference-qemu
	bash scripts/vcpu_lease_run.sh 4 bash scripts/run_usb_root_qemu.sh $(KERNEL_USER_BUILD_DIR)/rpi5-linux $(KERNEL_USER_BUILD_DIR)/load-linux
rpi5-sdcard: rpi5-jtag-stub
	@test -n "$(SDCARD_BOOT)" || { echo "usage: make rpi5-sdcard SDCARD_BOOT=/path/to/mounted/boot/partition" >&2; exit 2; }
	bash scripts/rpi5_prepare_sdcard.sh "$(SDCARD_BOOT)"

.PHONY: hwcheck-load-rpi5 _hwcheck-load-rpi5
hwcheck-load-rpi5: kernelbuild-rpi5
	@$(MAKE) --no-print-directory _hwcheck-load-rpi5
_hwcheck-load-rpi5:
	@$(KERNEL_LOAD_ELF_ENV) RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" python3 scripts/run_kernel_load.py --platform rpi5 --seconds $(LOAD_SECONDS) --jobs $(LOAD_JOBS) --loops $(LOAD_LOOPS) --record $(if $(LOAD_LINUX_TRANSCRIPT),--linux-transcript "$(LOAD_LINUX_TRANSCRIPT)") $(if $(LOAD_LINUX_TIMING_LOG),--linux-timing-log "$(LOAD_LINUX_TIMING_LOG)") $(if $(LOAD_PHASES),--phases $(LOAD_PHASES))

## perf-weekly: GitHub issue #1158's weekly time/space record (maintainer,
## 2026-12-09). In no aggregate and never run by land: scripts/land.sh only
## prints a 'measurement due' notice after a push when the newest docs/perf/
## record is seven or more days old, and the coordinator runs this as a
## separate job on the published commit while no land is queued. It runs the
## stage-1 load (as hwcheck-load-rpi5, through the same board lease)
## PERF_REPETITIONS times and appends one JSON line to
## docs/perf/<platform>.jsonl (docs/perf/README.md). A failure is recorded
## and exits 1. PERF_PLATFORM=qemu records the QEMU four-vCPU series, whose
## times measure the host. Linux is NOT re-run weekly: an RPi5 record names
## the stored reference in docs/perf/linux-reference.jsonl (or
## PERF_LINUX_REFERENCE_ID), stored once per environment with
## `scripts/perf_weekly.py --record-linux-reference`; with none it says
## "pending manual step". PERF_USB_STORAGE and PERF_NETWORK describe the
## measured USB stick and network setup, recorded in every record.
PERF_PLATFORM ?= rpi5
PERF_REPETITIONS ?= 5
.PHONY: perf-weekly _perf-weekly
perf-weekly: $(if $(filter qemu,$(PERF_PLATFORM)),kernelbuild-production,kernelbuild-$(PERF_PLATFORM))
	@$(if $(filter qemu,$(PERF_PLATFORM)),$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE) &&) $(MAKE) --no-print-directory _perf-weekly
_perf-weekly:
	@$(KERNEL_LOAD_ELF_ENV) KERNEL_QEMU_SHELL_SMP=4 RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" PERF_USB_STORAGE="$(PERF_USB_STORAGE)" PERF_NETWORK="$(PERF_NETWORK)" python3 scripts/perf_weekly.py --platform $(PERF_PLATFORM) --repetitions $(PERF_REPETITIONS) --seconds $(LOAD_SECONDS) --jobs $(LOAD_JOBS) --loops $(LOAD_LOOPS) $(if $(PERF_LINUX_REFERENCE_ID),--linux-reference-id "$(PERF_LINUX_REFERENCE_ID)") $(if $(PERF_OUT),--out "$(PERF_OUT)")

## churn-long-qemu / hwcheck-churn-long-rpi5: the single long boot, for what
## only accumulates. Two phases of CHURN_LONG_ROUNDS with DDB `vm` readings
## around them. It passes only if the ASID counter rolled over during the
## run and the second phase kept no pages the first did not. Measured on
## QEMU, a round assigns about 4 ASIDs, so 2 x 9000 rounds pass the 65533
## numbers of a 16-bit generation once. About two hours on QEMU.
CHURN_LONG_ROUNDS ?= 9000
churn-long-qemu: kernelbuild-qemu
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE)
	@python3 scripts/run_kernel_churn.py --platform qemu --long --rounds $(CHURN_LONG_ROUNDS)

# Four-core shortened rollover finder, deliberately in no aggregate.
churn-asid-qemu: kernelbuild-qemu
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE) _build/kernel-churn-layout.gdb
	@KERNEL_QEMU_SHELL_SMP=4 python3 scripts/run_kernel_churn.py --platform qemu --long --rounds 300 --asid-jump 65000 --gdb-stall-dump --stall-seconds 300

hwcheck-churn-long-rpi5: kernelbuild-rpi5
	@RPI5_SERIAL_DEV="$(RPI5_SERIAL_DEV)" RPI5_SWD_SPEED="$(RPI5_SWD_SPEED)" python3 scripts/run_kernel_churn.py --platform rpi5 --long --rounds $(CHURN_LONG_ROUNDS)

## lane-delta: before land, list the allcheck lanes this branch adds, removes
## or changes against origin/main and project the lane CPU total against the
## budget from the kept green receipts (GitHub issue #1569). Outside every
## aggregate; scripts/land.sh prints the same estimate as a warning before
## its prechecks (D17 (A)). MEASURED=dir supplies receipts for new or changed lanes.
.PHONY: lane-delta
lane-delta:
	@python3 scripts/lane_delta.py --base $(or $(BASE),origin/main) $(if $(MEASURED),--measured $(MEASURED))

## lease-status: report which session holds each shared resource, and since when
lease-status:
	@bash -c '. scripts/vcpu_lease.sh; resource_lease_status; resource_lease_vcpu_status'

## The QEMU lanes, named apart from the RPi5 one so `cicheck` below can be
## exactly allcheck minus the hardware without repeating the list. Adding a
## lane to KERNELCHECK_QEMU_LANES puts it in both aggregates, which is the
## behaviour wanted: a lane that allcheck runs and CI does not is a lane
## whose failures only a person sitting at this machine ever sees.
KERNELCHECK_QEMU_LANES := kernelcheck-qemu kernelcheck-qemu-debug \
	kernelcheck-oops-qemu kernelcheck-ddb-qemu \
	kernelcheck-stack-overflow-qemu \
	kernelcheck-alloc-rollback-qemu kernelcheck-uart-wake-qemu \
	kernelcheck-affinity-gdb-qemu kernelcheck-race-window-609-qemu \
	kernelcheck-race-window-603-qemu kernelcheck-race-window-633-qemu \
	kernelcheck-race-window-635-qemu kernelcheck-race-window-678-qemu \
	kernelcheck-race-window-830-qemu kernelcheck-race-window-761-qemu \
	kernelcheck-debug-return-abi-qemu kernelcheck-probe-ticks-qemu kernelcheck-console-gdb-qemu kernelcheck-churn-gdb-qemu \
	kernelcheck-profile-qemu

KERNELCHECK_LANES := $(KERNELCHECK_QEMU_LANES) kernelcheck-rpi5 gemtxcheck

kernelcheck: $(KERNELCHECK_LANES)

## gemtxcheck: the two GEM TX board lanes, when origin/main...HEAD changes
## what they exercise (scripts/gem_tx_lanes.py, GitHub issue #2938);
## otherwise a skip receipt for each. The weekly full set runs them always.
GEM_TX_SELECT_ARGS ?=
.PHONY: gemtxcheck
gemtxcheck:
	@out=$$(python3 scripts/gem_tx_lanes.py $(GEM_TX_SELECT_ARGS)) || { echo "FAIL gemtxcheck: scripts/gem_tx_lanes.py failed" >&2; exit 1; }; \
	echo "$$out"; \
	case "$$out" in \
	  "gem-tx: run "*) $(MAKE) --no-print-directory kernelcheck-gem-tx-rpi5 kernelcheck-gem-tx-irq-rpi5 ;; \
	  "gem-tx: skip "*) for lane in kernelcheck-gem-tx-rpi5 kernelcheck-gem-tx-irq-rpi5; do \
	      bash scripts/lane_timing.sh record $$lane "$$(bash scripts/lane_timing.sh now)" 0 0 || exit 1; \
	      echo "SKIP $$lane: not selected (skip receipt written)"; done ;; \
	  *) echo "FAIL gemtxcheck: unexpected selection '$$out'" >&2; exit 1 ;; \
	esac

## allcheck: run every check this Makefile knows about -- langcheck, test,
## linuxcheck, kernelcheck -- so a single command surfaces a failure
## anywhere in the compiler/kernel/linux_user surface. kernelcheck talks to
## real RPi5 hardware (RPI5_SERIAL_DEV) same as it always has; nothing about
## bundling it into allcheck changes that. Parallel by default like
## everything else in this file (MAKEFLAGS -j at the top); safe because
## every one of these four ultimately funnels through the single shared
## $(TAKIBI) prerequisite, which Make's own dependency tracking runs (and
## therefore serializes `dune build`) at most once regardless of how many
## targets reach it concurrently -- see "Known dune footgun" above for why
## that invariant matters and must not be bypassed by a future change. In
## particular, do NOT split the remaining lane fan-out into concurrent
## `$(MAKE) <target>` invocations
## (e.g. one recursive make per lane) to add output locking -- that was
## tried (issue #295 session) and each lane became an independent make
## process with its own view of $(TAKIBI), so up to four genuinely
## concurrent `dune build` invocations raced on dune's build-directory
## lock file and hung (multiple `dune build` processes stuck at 0% CPU
## for 15-29+ minutes, twice, both requiring a manual kill) -- exactly the
## footgun this comment warns about, just one level removed. langcheck/
## test/linuxcheck/kernelcheck's own recipes now route their OWN output
## through the same line lock (KERNEL_CHECK_OUTPUT_LOCK, scripts/
## run_line_locked.sh) that kernelcheck's sub-targets already used, fixing
## the original interleaved/garbled-output report without spawning any
## new recursive make process or touching this target's single `$(MAKE)`
## call.
# One run's lane receipts. Emptied at the start of each allcheck so the
# summary describes ONE run: the records are append-only, so keeping the
# previous run's would average two runs into a critical path that neither
# had. Copy the directory to compare two runs (GitHub issue #471).
LANE_TIMING_DIR := $(CURDIR)/_build/lane-timing
# GitHub issue #1198: the lanes timed by `lane_timing.sh begin`/`end` run each
# recipe line through scripts/lane_cpu_shell.sh, which adds the CPU the line
# used to the lane's receipt; run_lane.sh lanes take their own. The budget
# sums CPU, not wall time. scripts/check_lane_budget.py refuses a begin/end
# lane missing from this list, since its receipt would have no CPU.
LANE_CPU_SHELL_LANES := langcheck slowcheck test linuxcheck modelcheck
$(LANE_CPU_SHELL_LANES): SHELL := $(CURDIR)/scripts/lane_cpu_shell.sh
langcheck: export TAKIBI_CPU_LANE := langcheck
slowcheck: export TAKIBI_CPU_LANE := slowcheck
test: export TAKIBI_CPU_LANE := test
linuxcheck: export TAKIBI_CPU_LANE := linuxcheck
modelcheck: export TAKIBI_CPU_LANE := modelcheck
AWAIT_TIMING_DIR := $(CURDIR)/_build/await-timing

# GitHub issue #1193: build what the lanes read before the first lane
# starts. After land.sh's `make clean`, the kernel images (the race-window
# kernels among them) and linux_user were compiled on every core while the
# host lanes' receipts were already open, so those lanes measured the
# contention: the test lane took 79.5 s in one green run and 13.7 s in
# another, the buildcheck lanes doubled, and the busy lane-seconds the budget
# reads moved by hundreds of seconds with no lane doing more work (#1193 A/B
# on a quiet host: kernelcheck-qemu-main 269.6 s before #1172 and 269.5 s
# after, race-window-609 262.3 s and 262.2 s). Built first, a receipt holds
# check and guest time, and the build shows as the summary's pre-lane time.
# `build` also builds the test executable (dune's default alias), so the
# test lane only runs it. The lanes keep their prerequisites, so a lane run
# alone still builds what it needs. The AMD64 entry image is here because
# langcheck builds it (GitHub issue #2781).
# Read compiler facts after both builds, under the normal facts writer lock.
EXT2_HOST_SIGNATURE_CHECK = python3 scripts/buildcheck_ext2_host_signatures.py \
	$(EXT2_HOST_CALLGRAPH) $(KERNEL_QEMU_MAIN_O).facts/callgraph.tsv \
	$(KERNEL_RPI5_MAIN_O).facts/callgraph.tsv

.PHONY: allcheck-prebuild _allcheck-prebuild-kernel
allcheck-prebuild: build amd64-entry-image
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _allcheck-prebuild-kernel
	@$(LINUX_BUILD_LOCK_RUN) $(MAKE) _linuxbuild
	@$(KERNEL_BUILD_LOCK_RUN) $(EXT2_HOST_SIGNATURE_CHECK)

# GitHub issue #1861: the fixture disk too. kernelcheck-dma-qemu builds it
# in its recipe, after the lane cache has keyed kernel/build/user/, so a land
# that rebuilt the shell image recorded no verdict at all
# (scripts/slowcheck_lane_cache_prebuild.py).
_allcheck-prebuild-kernel: _kernelbuild-images $(KERNEL_FIXTURES_EXT2_IMAGE)
	python3 scripts/check_trust_ledger.py --check-raw-sites $(KERNEL_DIR)/build
# The trust-class classification (scripts/trust_class.py) of every built
# depfile. trustedbasecheck runs it too, but only CI ran that target, so a
# missing hook row failed every CI run while land stayed green (D2683).
	python3 scripts/measure_trusted_base.py > $(KERNEL_DIR)/build/trusted_base.txt || { cat $(KERNEL_DIR)/build/trusted_base.txt; exit 1; }

# GitHub issue #1973: every kernel .tkb file (and linux_user .tkb file,
# #1976) is compiled by some lane of allcheck. Each compile that passes
# writes its use closure under SOURCE_RECORD_DIR (bin/main.ml); a kernel
# image or linux_user executable that was up to date is covered by its
# depfile and input records (#1949, #1963). A file no lane
# compiles needs a row with its reason in
# scripts/kernel_source_coverage_exempt.tsv.
SOURCE_RECORD_DIR := $(CURDIR)/_build/source-record
KERNEL_SOURCE_COVERAGE_CHECK = python3 scripts/buildcheck_kernel_source_coverage.py \
	"$(SOURCE_RECORD_DIR)" $(KERNEL_RECORD_DIRS) linux_user
# GitHub issue #1975: CI runs cicheck's parts on separate runners, so no one
# job sees every compile. Each cicheck target exports the in-scope paths its
# records name to SOURCE_COVERAGE_DIR/<target>.covered; `make cicheck` checks
# its own export, and CI's source-coverage job checks every part's together.
SOURCE_COVERAGE_DIR := $(CURDIR)/_build/source-coverage

.PHONY: allcheck
# Keep model jobs below the measured allcheck contention point. Empty values
# follow the runner's unset convention; explicit nonempty overrides survive.
# Drain the model workers before starting the remaining lanes. Keep both
# phases in the same suite lease, and run the remaining lanes if a model fails.
# The z3 time budgets are judged here and only reported by other builds
# (scripts/buildcheck_range_obligations.py, budget_enforced).
allcheck: export TAKIBI_PROOF_BUDGET := enforce
allcheck: override export MODELCHECK_JOBS := $(or $(strip $(MODELCHECK_JOBS)),$(shell nproc | awk '{print ($$1 < 8 ? $$1 : 8)}'))
allcheck:
	@status=0; . scripts/resource_lease.sh; \
	rm -rf "$(LANE_TIMING_DIR)"; mkdir -p "$(LANE_TIMING_DIR)"; \
	export TAKIBI_LANE_TIMING_DIR="$(LANE_TIMING_DIR)" TAKIBI_PASS_CACHE=0; bash scripts/lane_timing.sh origin; \
	python3 scripts/untracked_leaks.py snapshot "$(LANE_TIMING_DIR)" || true; \
	python3 scripts/signal_env.py $@ || true; \
	rm -rf "$(AWAIT_TIMING_DIR)"; mkdir -p "$(AWAIT_TIMING_DIR)"; \
	export TAKIBI_AWAIT_TIMING_DIR="$(AWAIT_TIMING_DIR)"; \
	python3 scripts/buildcheck_kernel_source_coverage.py --reset "$(SOURCE_RECORD_DIR)" || exit $$?; \
	export TAKIBI_SOURCE_RECORD="$(SOURCE_RECORD_DIR)"; \
	resource_lease_run_suite allcheck bash -c \
		'$(MAKE) MODELCHECK_JOBS="$${MODELCHECK_JOBS}" allcheck-prebuild || exit $$?; \
		model_status=0; $(MAKE) MODELCHECK_JOBS="$${MODELCHECK_JOBS}" modelcheck || model_status=$$?; \
		$(MAKE) MODELCHECK_JOBS="$${MODELCHECK_JOBS}" langcheck slowcheck test linuxcheck riscvcheck kernelcheck || exit $$?; \
		$(KERNEL_SOURCE_COVERAGE_CHECK) || exit $$?; \
		exit $$model_status' \
		|| status=$$?; \
	echo; \
	python3 scripts/summarize_lane_timing.py "$(LANE_TIMING_DIR)" || true; \
	python3 scripts/summarize_await_timing.py "$(AWAIT_TIMING_DIR)" || true; \
	python3 scripts/untracked_leaks.py report "$(LANE_TIMING_DIR)" || true; \
	echo "lane timing artifact: $(LANE_TIMING_DIR:$(CURDIR)/%=%)"; \
	if [ $$status -eq 0 ]; then \
		echo "PASS allcheck: langcheck slowcheck test linuxcheck riscvcheck modelcheck $(KERNELCHECK_LANES)"; \
	else \
		echo "FAIL allcheck: one or more checks failed (see the lane output above)" >&2; \
		exit $$status; \
	fi

## cicheck: everything allcheck runs that does not touch a board.
##
## Named without `allcheck`, `hwcheck` or `kernelcheck` in it on purpose:
## AGENTS.md tells a reader to treat any target carrying one of those as
## hardware-touching, and this one deliberately is not. It is exactly
## allcheck minus `kernelcheck-rpi5`, derived from the same variable rather
## than a second list, so the two cannot drift.
##
## This is what a hosted CI runner can do. The hardware half is not a
## question of wiring: a GitHub-hosted runner has no board, and a self-hosted
## one here would queue behind a machine that is switched off overnight and
## would take the board at whatever moment it came back -- which is when a
## person is about to use it. See the RPi5 lane's own cost, measured
## 2026-09-06: it runs alone for 28.8 s of allcheck's 70.6 s span, and its
## intermittents have been measured at rates that make a single automated
## run a poor verdict.
##
## Takes the suite lease for the same reason allcheck does -- it is an
## aggregate with a compiler build and the unit suite, which is what
## saturates this machine. On a CI runner nothing else holds it, so the
## acquire returns immediately.
## The three parts below are cicheck split for CI's parallel jobs (GitHub
## issue #816): one serial runner had outgrown the 90-minute job limit, and
## the parts share nothing but the compiler build. cicheck is their union, so
## a part cannot drop a lane that allcheck runs without cicheck dropping it
## too. scripts/check_ci_parts.py checks that the workflow's matrix names
## every part exactly once.
CICHECK_PART_LANG := langcheck slowcheck test linuxcheck riscvcheck
CICHECK_PART_MODELS := modelcheck
##
## The QEMU lanes are two parts, split by measured duration (#816 follow-up):
## as one part, run 39108650565 spent 29 minutes building kernel images and
## 46 running lanes, 75 of the 90-minute limit. The race-window lanes took
## 1346 s there and the rest 1412 s, so the race windows are one part and
## everything else the other. Both are filters of KERNELCHECK_QEMU_LANES, so
## a new lane lands in one of them without being named here, and
## scripts/check_ci_parts.py expands the parts and refuses a lane in none or
## in two.
##
## The race part outgrew its own budget in turn (#1679: 70-83 of 67.5
## minutes on every push in run 48911808073, 761 alone 1425 s and 635 510 s
## of about 66 lane minutes). The two longest race windows are a third QEMU
## part, racelong; the rest stay in race. Named lanes, so a new race window
## lands in race by default; move one here when race nears its budget again.
##
## The qemu part outgrew its budget too (#1695: 71 and 79.1 of 67.5 minutes
## in runs 48977086484 and 48985378068; scripts/ci_time_budget.py --project
## put its lanes at 5137 local CPU seconds). The debugger-driven lanes (gdb,
## DDB, the profiler and the probe ticks, 2720 CPU seconds) are a fifth part,
## debug; the rest stay in qemu, so a new QEMU lane lands there by default.
## #1695 stage 2 (D51): the projection's per-part setup and CPU factor are
## fitted by a command. `make ci-refit` downloads the lane timing of the last
## green main CI runs (gh, into _build/ci-refit/) and prints the constants for
## scripts/ci_time_budget.py with the projection each gives; refit after
## moving a lane between parts or when CI wall times drift.
.PHONY: ci-refit
ci-refit:
	python3 scripts/ci_time_budget.py --refit $(CI_REFIT_RUNS)
CICHECK_PART_DEBUG := $(filter kernelcheck-qemu-debug kernelcheck-ddb-qemu kernelcheck-affinity-gdb-qemu kernelcheck-debug-return-abi-qemu kernelcheck-probe-ticks-qemu kernelcheck-console-gdb-qemu kernelcheck-churn-gdb-qemu kernelcheck-profile-qemu,$(KERNELCHECK_QEMU_LANES))
KERNELCHECK_RACE_WINDOW_LANES := $(filter kernelcheck-race-window-%-qemu,$(KERNELCHECK_QEMU_LANES))
KERNELCHECK_RACE_LONG_LANES := $(filter kernelcheck-race-window-761-qemu kernelcheck-race-window-635-qemu,$(KERNELCHECK_RACE_WINDOW_LANES))
CICHECK_PART_QEMU := $(filter-out $(KERNELCHECK_RACE_WINDOW_LANES) $(CICHECK_PART_DEBUG),$(KERNELCHECK_QEMU_LANES))
CICHECK_PART_RACELONG := $(KERNELCHECK_RACE_LONG_LANES)
CICHECK_PART_RACE := $(filter-out $(KERNELCHECK_RACE_LONG_LANES),$(KERNELCHECK_RACE_WINDOW_LANES))
CICHECK_LANES := $(CICHECK_PART_LANG) $(CICHECK_PART_MODELS) $(CICHECK_PART_DEBUG) $(CICHECK_PART_QEMU) $(CICHECK_PART_RACELONG) $(CICHECK_PART_RACE)
cicheck_lanes_cicheck := $(CICHECK_LANES)
cicheck_lanes_cicheck-lang := $(CICHECK_PART_LANG)
cicheck_lanes_cicheck-models := $(CICHECK_PART_MODELS)
cicheck_lanes_cicheck-qemu := $(CICHECK_PART_QEMU)
cicheck_lanes_cicheck-debug := $(CICHECK_PART_DEBUG)
cicheck_lanes_cicheck-racelong := $(CICHECK_PART_RACELONG)
cicheck_lanes_cicheck-race := $(CICHECK_PART_RACE)
.PHONY: cicheck cicheck-lang cicheck-models cicheck-qemu cicheck-debug cicheck-racelong cicheck-race
cicheck cicheck-lang cicheck-models cicheck-qemu cicheck-debug cicheck-racelong cicheck-race:
	@status=0; . scripts/resource_lease.sh; \
	rm -rf "$(LANE_TIMING_DIR)"; mkdir -p "$(LANE_TIMING_DIR)"; \
	export TAKIBI_LANE_TIMING_DIR="$(LANE_TIMING_DIR)" TAKIBI_PASS_CACHE=0; bash scripts/lane_timing.sh origin; \
	python3 scripts/untracked_leaks.py snapshot "$(LANE_TIMING_DIR)" || true; \
	python3 scripts/signal_env.py $@ || true; \
	rm -rf "$(AWAIT_TIMING_DIR)"; mkdir -p "$(AWAIT_TIMING_DIR)"; \
	export TAKIBI_AWAIT_TIMING_DIR="$(AWAIT_TIMING_DIR)"; \
	python3 scripts/buildcheck_kernel_source_coverage.py --reset "$(SOURCE_RECORD_DIR)" || exit $$?; \
	rm -f "$(SOURCE_COVERAGE_DIR)/$@.covered"; \
	export TAKIBI_SOURCE_RECORD="$(SOURCE_RECORD_DIR)"; \
	resource_lease_run_suite $@ \
		$(MAKE) $(cicheck_lanes_$@) \
		|| status=$$?; \
	[ $$status -ne 0 ] || python3 scripts/buildcheck_kernel_source_coverage.py \
		--export "$(SOURCE_COVERAGE_DIR)/$@.covered" "$(SOURCE_RECORD_DIR)" $(KERNEL_RECORD_DIRS) linux_user \
		|| status=$$?; \
	[ $$status -ne 0 ] || [ "$@" != cicheck ] || python3 scripts/buildcheck_kernel_source_coverage.py \
		"$(SOURCE_COVERAGE_DIR)/$@.covered" || status=$$?; \
	echo; \
	python3 scripts/summarize_lane_timing.py "$(LANE_TIMING_DIR)" || true; \
	python3 scripts/summarize_await_timing.py "$(AWAIT_TIMING_DIR)" || true; \
	python3 scripts/untracked_leaks.py report "$(LANE_TIMING_DIR)" || true; \
	echo "lane timing artifact: $(LANE_TIMING_DIR:$(CURDIR)/%=%)"; \
	if [ $$status -eq 0 ]; then \
		echo "PASS $@: $(cicheck_lanes_$@)"; \
	else \
		echo "FAIL $@: one or more checks failed (see the lane output above)" >&2; \
		exit $$status; \
	fi

## cicheck-as-ci: the same checks under a hosted runner's constraints, so a
## failure that only happens there can be reproduced here instead of by
## pushing again. Standing this workflow up took five rounds, and four of them
## were spent learning what the runner constrains that this host does not.
##
## What it reproduces: four cores, one lane at a time, and the widened guest
## budget CI uses. `nproc` respects CPU affinity, so `taskset` is enough to
## make the default job count follow.
##
## What it does NOT reproduce, measured 2026-09-06: per-core SPEED. Two jobs
## on four cores passed here and still starved the guest on a runner, so a
## green run of this is weaker evidence than a green run of CI. Add load to
## the same cores when that distinction matters.
##
## The obvious way to fix that -- a CPU quota -- was tried and does not work
## from inside this devcontainer, checked 2026-09-07: `systemd-run --user
## --scope -p CPUQuota=` cannot reach a bus, and /sys/fs/cgroup is not
## delegated. It would have to run on the host outside the container, so
## nothing here attempts it.
##
## MAKEFLAGS and MAKELEVEL are cleared so the inner make is a genuine top
## level: without that it inherits this one's `-j`, and TAKIBI_JOBS would be
## set while the job count stayed put.
CI_CORES ?= 0-3
.PHONY: cicheck-as-ci
cicheck-as-ci:
	@command -v taskset >/dev/null || { \
		echo "cicheck-as-ci needs taskset (util-linux)" >&2; exit 1; }
	@echo "[cicheck-as-ci] cores $(CI_CORES), one lane at a time, 240s guest budget, hosted timing profile"
	@env -u MAKEFLAGS -u MAKELEVEL taskset -c $(CI_CORES) \
		env TAKIBI_JOBS=1 KERNEL_QEMU_TIMEOUT=240 KERNEL_QEMU_CEILING=0 KERNEL_QEMU_TIMING_PROFILE=hosted $(MAKE) cicheck

# allcheck's recursive Make invocation intentionally fans out the independent
# lanes in parallel. It is wrapped in one shell recipe so a failing lane still
# produces a final, unmistakable allcheck failure receipt after Make has
# waited for the other scheduled jobs.
ifneq (,$(filter allcheck,$(MAKECMDGOALS)))
$(info [allcheck] includes: langcheck, slowcheck, compiler unit tests, linux_user, QEMU integration, QEMU debug integration, QEMU oops, QEMU DDB (UART BREAK and software BRK), QEMU stack overflow, QEMU allocation rollback, and RPi5 integration -- one board load, ending at the view line; the silicon-only software-BRK pass is make kernelcheck-ddb-rpi5-software)
endif

## allbuild: a fast, no-execution/no-hardware smoke gate across both
## source trees (kernel/, linux_user/) -- COMPILES everything
## (type-checks, since this compiler has no separate type-check-only mode;
## codegen/link still runs, but nothing is ever executed or flashed) without
## the QEMU boot/UART-diff/hardware time allcheck's full lanes spend. Exists
## specifically to catch a new lib/type_inf.ml or lib/llvm_gen.ml check that
## is too strict (or too loose) somewhere allcheck's own kernel-only build
## step would never reach -- kernel/ does not exercise every generic
## instantiation or code shape linux_user/ does (e.g. kernel/ never
## instantiates kernel/lib/freelist.tkb's Freelist(T) with T=usize; only
## linux_user/freelist_generic/freelist_generic.tkb does), so a compiler
## change that only ran `make kernelbuild` before landing can still break
## `make allcheck` elsewhere. Run this after any lib/*.ml change, before
## considering it done.
# -- the AMD64 boot image (GitHub issue #2671) --
# A PE32+ file that UEFI firmware and GRUB can load, from kernel/arch/amd64.
# Built and judged by every kernelbuild; amd64-boot-qemu boots it and is in no
# aggregate. scripts/check_kernel_compile_flags.py requires confinement and the
# execution model of this compile.
AMD64_BOOT_DIR := $(KERNEL_DIR)/arch/amd64/boot
KERNEL_AMD64_BOOT_ENTRY_O := $(KERNEL_AMD64_BUILD_DIR)/efi_entry.o
KERNEL_AMD64_BOOT_TLB_O := $(KERNEL_AMD64_BUILD_DIR)/tlb.o
# The assembly objects that the image links beside its entry. amd64-boot-qemu
# links its planted images with the same ones.
KERNEL_AMD64_BOOT_LEAF_OBJS := $(KERNEL_AMD64_BOOT_TLB_O)
KERNEL_AMD64_BOOT_ELF := $(KERNEL_AMD64_BUILD_DIR)/kernel.elf
KERNEL_AMD64_BOOT_EFI := $(KERNEL_AMD64_BUILD_DIR)/takibi.efi
# The files that only this image compiles, checked for unused functions here;
# scripts/buildcheck_kernel_unused_coverage.py holds the list complete.
KERNEL_UNUSED_CHECKED_AMD64 := \
	kernel/arch/amd64/boot/main.tkb \
	kernel/arch/amd64/boot/fault.tkb \
	kernel/arch/amd64/boot/tables.tkb \
	kernel/arch/amd64/boot/clock.tkb \
	kernel/arch/amd64/boot/event_check.tkb \
	kernel/arch/amd64/boot/firmware.tkb \
	kernel/arch/amd64/boot/devices.tkb \
	kernel/arch/amd64/boot/pci_report.tkb \
	kernel/arch/amd64/mm/device_space.tkb \
	kernel/arch/amd64/kernel/ecam.tkb \
	kernel/arch/amd64/kernel/com1.tkb \
	kernel/arch/amd64/kernel/halt.tkb \
	kernel/arch/amd64/kernel/event_wait.tkb \
	kernel/arch/amd64/kernel/descriptors.tkb \
	kernel/arch/amd64/kernel/cpu_control.tkb \
	kernel/arch/amd64/mm/page_table.tkb \
	kernel/arch/amd64/kernel/clock_math.tkb \
	kernel/arch/amd64/kernel/pit.tkb \
	kernel/arch/amd64/kernel/timer.tkb \
	kernel/boot/acpi.tkb \
	kernel/boot/acpi_walk.tkb \
	kernel/boot/uefi.tkb \
	kernel/lib/boot_hardware.tkb
# The Takibi functions that the AMD64 kernel assembly names, held to the .S
# files by scripts/buildcheck_kernel_asm_entries.py.
KERNEL_AMD64_ASM_ENTRIES := amd64_boot_main
# The narrow device accesses that kernel/lib/device_mmio.tkb asks every
# platform for (GitHub issues #2701, #2673) and that nothing in the image calls
# yet. Not in the list above, since no assembly names them.
KERNEL_AMD64_NARROW_ENTRIES := platform_device_read8 platform_device_write8 \
	platform_device_read16 platform_device_write16
KERNEL_AMD64_UNUSED_CHECK = \
	$(foreach entry,$(KERNEL_AMD64_ASM_ENTRIES) $(KERNEL_AMD64_NARROW_ENTRIES),--external-entry $(entry)) \
	$(foreach file,$(KERNEL_UNUSED_CHECKED_AMD64),--check-unused-file $(file))

$(KERNEL_AMD64_BUILD_DIR):
	mkdir -p $@

$(KERNEL_AMD64_BOOT_O): $(AMD64_BOOT_DIR)/main.tkb $(TAKIBI) scripts/allowed_callers.tsv $(KERNEL_RAW_DEREF_DEPS) kernel/RAW_MINT_FILES kernel/EXECUTION_MODEL scripts/buildcheck_frame_size.py scripts/buildcheck_stack_depth.py scripts/call_graph_table.py | $(KERNEL_AMD64_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $< $(KERNEL_AMD64_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_AMD64_UNUSED_CHECK) --kernel-allowed-callers scripts/allowed_callers.tsv --facts $@.facts --require-ir -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_unused_coverage.py amd64 $@.facts/deps.d
	python3 scripts/buildcheck_frame_size.py $@
	python3 scripts/buildcheck_stack_depth.py $@
	$(NICE_HEAVY) python3 scripts/buildcheck_range_obligations.py $@.facts/rangeobl
	python3 scripts/measure_trusted_base.py --check-raw-deref amd64 $@.facts/rawderef.tsv $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-string-casts amd64 $@.facts/deps.d
-include $(KERNEL_AMD64_BOOT_O).facts/deps.d

$(KERNEL_AMD64_BOOT_ENTRY_O): $(AMD64_BOOT_DIR)/efi_entry.S | $(KERNEL_AMD64_BUILD_DIR)
	$(LLVM_MC) --triple=x86_64-unknown-none-elf --filetype=obj $< -o $@
	$(record_inputs)

# The invlpg and CR3 reload leaves of the typed table layer (mm/table.tkb).
$(KERNEL_AMD64_BOOT_TLB_O): kernel/arch/amd64/mm/tlb.S | $(KERNEL_AMD64_BUILD_DIR)
	$(LLVM_MC) --triple=x86_64-unknown-none-elf --filetype=obj $< -o $@
	$(record_inputs)

$(KERNEL_AMD64_BOOT_ELF): $(AMD64_BOOT_DIR)/link.ld $(KERNEL_AMD64_BOOT_ENTRY_O) $(KERNEL_AMD64_BOOT_O) $(KERNEL_AMD64_BOOT_LEAF_OBJS)
	$(LLD) -static -nostdlib -T $< $(KERNEL_AMD64_BOOT_ENTRY_O) $(KERNEL_AMD64_BOOT_O) $(KERNEL_AMD64_BOOT_LEAF_OBJS) -o $@
	$(record_inputs)

$(KERNEL_AMD64_BOOT_EFI): $(KERNEL_AMD64_BOOT_ELF) scripts/build_amd64_boot_image.py scripts/buildcheck_amd64_boot_image.py
	python3 scripts/build_amd64_boot_image.py $< $@.$(MAKE_PID).tmp
	python3 scripts/buildcheck_amd64_boot_image.py $@.$(MAKE_PID).tmp
	mv $@.$(MAKE_PID).tmp $@

.PHONY: amd64-boot-image _amd64-boot-image
_amd64-boot-image: $(KERNEL_AMD64_BOOT_EFI)
## amd64-boot-image: build the AMD64 UEFI boot image (part of kernelbuild)
amd64-boot-image: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _amd64-boot-image

.PHONY: amd64-boot-qemu
## amd64-boot-qemu: boot the AMD64 image under OVMF (needs qemu-system-x86_64 and ovmf)
amd64-boot-qemu: amd64-boot-image
	python3 scripts/run_amd64_boot_qemutest.py $(KERNEL_AMD64_BOOT_ELF) $(KERNEL_AMD64_BOOT_EFI) $(KERNEL_AMD64_BOOT_ENTRY_O) $(KERNEL_AMD64_BOOT_LEAF_OBJS) -- $(NICE_HEAVY) $(abspath $(TAKIBI)) $(AMD64_BOOT_DIR)/main.tkb $(KERNEL_AMD64_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_AMD64_UNUSED_CHECK) --kernel-allowed-callers $(abspath scripts/allowed_callers.tsv)

# -- test/amd64_entry_image: a freestanding AMD64 image (GitHub issue #2698) --
# The generated exception_entry and exception_restore on a CPU: it traps from
# ring 0 and ring 3, returns and prints, then makes system calls (#2710).
# amd64-entry-image only builds it: every kernelbuild, allcheck, CI (langcheck
# is in cicheck-lang) and allbuild do. With allbuild alone, an image that did
# not compile could be published (GitHub issue #2781). amd64-entry-qemu runs
# it and is in no aggregate.
AMD64_ENTRY_DIR   := test/amd64_entry_image
AMD64_ENTRY_BUILD := _build/amd64-entry-image
AMD64_ENTRY_IMAGE := $(AMD64_ENTRY_BUILD)/image.elf

# A kernel target, but no kernel compile: it takes no kernel regions, device
# semantics or AArch64 flags (scripts/check_kernel_compile_flags.py).
define AMD64_ENTRY_COMPILE
	$(NICE_HEAVY) $(TAKIBI) $< -o $@ --target x86_64-unknown-none-elf --arch-dir kernel/arch/amd64 --external-entry kmain --external-entry kernel_done --external-entry syscall_done --external-entry nest_next --check-unused-file $< --facts $@.facts
endef
$(AMD64_ENTRY_BUILD)/kernel.o: $(AMD64_ENTRY_DIR)/kernel.tkb kernel/printk/number.tkb kernel/arch/amd64/kernel/descriptors.tkb kernel/arch/amd64/kernel/syscall.tkb $(TAKIBI)
	@mkdir -p $(AMD64_ENTRY_BUILD)
	$(AMD64_ENTRY_COMPILE)
-include $(AMD64_ENTRY_BUILD)/kernel.o.facts/deps.d
$(AMD64_ENTRY_BUILD)/boot.o: $(AMD64_ENTRY_DIR)/boot.S
	@mkdir -p $(AMD64_ENTRY_BUILD)
	$(LLVM_MC) --triple=x86_64-unknown-none-elf --filetype=obj $< -o $@
$(AMD64_ENTRY_BUILD)/cpu_stop.o: kernel/arch/amd64/kernel/cpu_stop.S
	@mkdir -p $(AMD64_ENTRY_BUILD)
	$(LLVM_MC) --triple=x86_64-unknown-none-elf --filetype=obj $< -o $@
$(AMD64_ENTRY_BUILD)/tlb.o: kernel/arch/amd64/mm/tlb.S
	@mkdir -p $(AMD64_ENTRY_BUILD)
	$(LLVM_MC) --triple=x86_64-unknown-none-elf --filetype=obj $< -o $@
$(AMD64_ENTRY_IMAGE): $(AMD64_ENTRY_DIR)/link.ld $(AMD64_ENTRY_BUILD)/boot.o $(AMD64_ENTRY_BUILD)/kernel.o $(AMD64_ENTRY_BUILD)/cpu_stop.o $(AMD64_ENTRY_BUILD)/tlb.o
	$(LLD) -static -nostdlib -T $< -o $@ $(filter %.o,$^)

.PHONY: amd64-entry-image amd64-entry-qemu
## amd64-entry-image: build the freestanding AMD64 exception-entry image
amd64-entry-image: $(AMD64_ENTRY_IMAGE)

## amd64-entry-qemu: run it under QEMU (needs qemu-system-x86_64)
amd64-entry-qemu: amd64-entry-image
	bash $(AMD64_ENTRY_DIR)/run_qemu.sh $(AMD64_ENTRY_IMAGE)

.PHONY: allbuild
allbuild:
	@$(WORKER_LAND_WAIT)
	@# GitHub issue #526: this used to defer one named script past the
	@# compiler-heavy parallel section, because a four-core cold build could
	@# starve its fake UART server past the lane budget. The escape hatch is
	@# gone with the wall clock it was cut for: db9ecb8 drives that control's
	@# state machine in process against a fake clock, 13.4s -> 0.06s, and a
	@# check with no clock cannot be starved by a build.
	@status=0; $(MAKE) langcheck slowcheck test linuxbuild kernelbuild \
		|| status=$$?; \
	if [ $$status -eq 0 ]; then \
		$(KERNEL_BUILD_LOCK_RUN) $(EXT2_HOST_SIGNATURE_CHECK) || exit $$?; \
		echo "PASS allbuild: langcheck + slowcheck + compiler unit + linux_user + kernel (RPi5+QEMU) + AMD64 entry image, all build-only"; \
	else \
		echo "FAIL allbuild: one or more lanes failed to build (see the lane output above)" >&2; \
		exit $$status; \
	fi

# -- clean ---------------------------------------------------------------------
## clean: remove dune build artifacts, kernel/ link outputs, and linux_user/
## build outputs.
# GitHub issue #601: the TLA+ models under kernel/models/, checked with TLC
# and Apalache. Fetches the pinned tools on first use. A lane of allcheck
# and cicheck.
# GitHub issue #645: the kernel log's litmus tests under herd7 (from opam,
# pinned in .devcontainer/devcontainer.json; CI's from scripts/build_herd7.sh), and their tie to the
# instructions in the RPi5 kernel object.
.PHONY: modelcheck litmuscheck range-obligation-control range-obligation-compile-control
# GitHub issue #1891: as slowcheck (#1879), the land wait sits inside the
# receipt; scripts/check_lane_timing_waits.py holds every timed lane to it.
modelcheck: build litmuscheck range-obligation-control riscv32-ptr32-obligations
	@bash scripts/lane_timing.sh begin modelcheck
	@$(WORKER_LAND_WAIT)
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" $(NICE_HEAVY) bash scripts/run_model_checks.sh
	@bash scripts/lane_timing.sh end modelcheck 0

# GitHub issue #952: every kernel main.o build re-checks the ranges the
# compiler derived with z3 (scripts/buildcheck_range_obligations.py, pinned
# by scripts/fetch_model_tools.sh). This failing control plants #935's
# unsigned-Sub rule and requires z3 to report its counterexample. It lives
# in modelcheck because z3 comes with the model tools, which the CI lang
# part does not set up.
# The compile step alone needs no z3, so langcheck runs it: a compiler default
# that stops the control compiling is met before a land's modelcheck (#1027).
range-obligation-compile-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_range_obligations.py --control-compiles $(TAKIBI)

# GitHub issue #1550: compile-only riscv32 build (RISC-V port, #50).
# Decision D5 (#1550): the image roots still import kernel/arch/arm64, so
# the QEMU kernel's own compile is type-checked with a 32-bit usize and its
# diagnostics must equal the shrink-only scripts/riscv32_ptr32_inventory.tsv
# (#1552: with the QEMU unused-function entries, so it checks every phase).
# GitHub issue #1583: the RPi5 root too, so code reachable only from it is
# classified. Its own inventory pins only what QEMU does not report, with an
# owner per row; ext2.tkz is a placeholder (the script's docstring).
# Decision D20 (#1552): a build-layer check, so it runs in _kernelbuild-check
# beside the ARM kernel build checks (allcheck's and cicheck's QEMU lanes
# reach it), not in langcheck. No QEMU, no board; the target stays for a
# direct run.
RISCV32_COMPILE_CHECK = python3 scripts/buildcheck_riscv32_compile.py standalone $(TAKIBI) \
	&& python3 scripts/buildcheck_riscv32_compile.py arch-riscv $(TAKIBI) \
	&& python3 scripts/buildcheck_use_closure.py --inventory scripts/use_closure_inventory_riscv32.tsv _build/riscv32-arch-facts/*/useclosure.tsv \
	&& python3 scripts/buildcheck_riscv32_compile.py --controls \
	&& python3 scripts/buildcheck_riscv32_compile.py phase-control $(TAKIBI) \
	&& python3 scripts/buildcheck_riscv32_compile.py kernel-ptr32 scripts/riscv32_ptr32_inventory.tsv -- \
		$(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_UNUSED_CHECK_QEMU) \
	&& python3 scripts/buildcheck_riscv32_compile.py kernel-ptr32 scripts/riscv32_ptr32_inventory_rpi5.tsv \
		--shared scripts/riscv32_ptr32_inventory.tsv --embed-placeholder $(KERNEL_EXT2_TKZ) -- \
		$(abspath $(TAKIBI)) $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_FDT_TKB) $(KERNEL_RPI5_MAIN_TKB) $(KERNEL_RPI5_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_UNUSED_CHECK_RPI5)
.PHONY: riscv32-compile-check
riscv32-compile-check: build
	@$(NICE_HEAVY) bash -c '$(RISCV32_COMPILE_CHECK)'

# GitHub issue #2696: the neutral kernel files keep compiling for AMD64,
# before the port needs them; the controls plant an arm64 dependence.
.PHONY: amd64-compile-check
amd64-compile-check: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_amd64_compile.py $(TAKIBI)
	@$(NICE_HEAVY) python3 scripts/buildcheck_amd64_compile.py --controls $(TAKIBI)

# GitHub issue #1575: the compiler test cases rerun with riscv32 as the
# default target (each emits an RV32 object); the failing cases must equal
# the shrink-only scripts/riscv32_fixture_failures.tsv. Maintainer decision
# D18 (b), 2026-12-10: it runs in `make test` beside the Alcotest runs (it
# costs about 13 CPU-s, over the check lane's 2 s); the target stays for a
# direct run.
RISCV32_FIXTURES_CHECK = python3 scripts/buildcheck_riscv32_fixtures.py --controls \
	&& python3 scripts/buildcheck_riscv32_fixtures.py run scripts/riscv32_fixture_failures.tsv
.PHONY: riscv32-fixtures-check
riscv32-fixtures-check: build
	@$(NICE_HEAVY) bash -c '$(RISCV32_FIXTURES_CHECK)'

# GitHub issue #1552: z3 replays the range obligations of the ptr32 compile,
# so a bound the checker accepted at 32 bits is proved at 32 bits; the
# control plants a 2^32 bound on a real 64-bit no-wrap obligation.
.PHONY: riscv32-ptr32-obligations
riscv32-ptr32-obligations: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_riscv32_compile.py ptr32-obligations-control $(TAKIBI)
	@$(NICE_HEAVY) python3 scripts/buildcheck_riscv32_compile.py ptr32-obligations _build/riscv32-ptr32.facts scripts/riscv32_ptr32_obligation_inventory.tsv \
		--known scripts/riscv32_ptr32_inventory.tsv -- \
		$(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_UNUSED_CHECK_QEMU)

range-obligation-control: build
	@$(NICE_HEAVY) python3 scripts/buildcheck_range_obligations.py --control $(TAKIBI)

HERD7        ?= herd7
LLVM_OBJDUMP ?= llvm-objdump-20
# The kernel object is built under the kernel build lock, like every lane's
# kernel output: as a direct prerequisite it raced allcheck's kernel lanes
# building the same ext2.img (scripts/check_lane_kernel_prereqs.py).
litmuscheck: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_RPI5_MAIN_O)
	@command -v $(HERD7) >/dev/null 2>&1 || { \
		echo "FAIL litmus-herd7: $(HERD7) not on PATH; run eval \$$(opam env) (opam install herdtools7, pinned in .devcontainer/devcontainer.json) or set HERD7 (CI: scripts/build_herd7.sh)" >&2; exit 1; }
	@$(NICE_HEAVY) python3 scripts/run_litmus_checks.py $(HERD7) $(LLVM_OBJDUMP) $(KERNEL_RPI5_MAIN_O)

clean:
	$(NICE_HEAVY) dune clean
	find kernel/build -type f \( -name '*.o' -o -name '*.elf' -o -name '*.bin' -o -name '*.img' -o -name '*.efi' -o -name '*.d' -o -name '*.tmp' \) -delete 2>/dev/null || true
	find kernel/build -type d -name '*.facts' -prune -exec rm -rf {} + 2>/dev/null || true
	rm -f kernel/arch/arm64/kernel/exception_context_offsets.inc
	rm -rf $(LINUX_USER_BUILD_DIR)
	rm -f $(EXT2_HOST_CALLGRAPH)
	find $(LINUX_USER_DIR) -type f \( -name '*.o' -o -name '*.exe' \) -delete 2>/dev/null || true

# Test-only transport overlay: production token transitions remain unchanged.
KERNEL_DMA_SRCS := kernel/platform/qemu/uart.tkb kernel/platform/rpi5/pcie.tkb kernel/platform/qemu/usb_disk_absent.tkb kernel/platform/qemu/mmu_layout.tkb kernel/boot/fdt.tkb kernel/platform/fdt_boot.tkb kernel/drivers/net/virtio_net.tkb kernel/drivers/block/virtio_blk.tkb kernel/platform/qemu/init.tkb
# GitHub issue #637 stage 3: the production kernels confine raw access to
# the files in kernel/RAW_MINT_FILES (a ratchet; see that file).
KERNEL_RAW_MINT_FILES := $(shell grep -v '^\#\|^extern \|^call \|^authority ' kernel/RAW_MINT_FILES | grep -v '^$$')
# GitHub issue #2137: the `extern <file>` entries, whose `unsafe` may only
# call an extern function.
KERNEL_EXTERN_CALL_FILES := $(shell sed -n 's/^extern //p' kernel/RAW_MINT_FILES)
# Its `call <file>` entries, whose `unsafe` may only call an `unsafe fn` or a
# built-in that counts as one.
KERNEL_UNSAFE_CALL_FILES := $(shell sed -n 's/^call //p' kernel/RAW_MINT_FILES)
# Its `authority <file>` entries, whose `unsafe` may only make an authority.
KERNEL_AUTHORITY_MINT_FILES := $(shell sed -n 's/^authority //p' kernel/RAW_MINT_FILES)
KERNEL_RAW_CONFINE := --confine-raw-authority $(foreach f,$(KERNEL_RAW_MINT_FILES),--raw-mint-file $(f)) $(foreach f,$(KERNEL_EXTERN_CALL_FILES),--extern-call-file $(f)) $(foreach f,$(KERNEL_UNSAFE_CALL_FILES),--unsafe-call-file $(f)) $(foreach f,$(KERNEL_AUTHORITY_MINT_FILES),--authority-mint-file $(f)) --dma-fixed-module dma
# GitHub issue #988: every kernel file with a mutable global states its
# execution model (a static_assert naming a constant, or an exemption with a
# reason in kernel/EXECUTION_MODEL); replaces check_execution_model_coverage.py.
# The fixture images compile from their own directories, hence abspath.
KERNEL_EXECUTION_MODEL := --require-execution-model $(abspath kernel/EXECUTION_MODEL)
# GitHub issue #739: the compiler rejects a stale entry (a missing file, or
# a compiled file with no raw site). raw-site-counts prints each target's
# per-file raw-site counts (count, file; declared or not) to choose the
# next file to leave the list.
.PHONY: raw-site-counts
raw-site-counts: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O)
	@for o in $(KERNEL_QEMU_MAIN_O) $(KERNEL_RPI5_MAIN_O); do echo "== $$o"; sed 's|$(CURDIR)/||' $$o.facts/rawsites.tsv; done
# GitHub issue #720 option a: only the files in kernel/DEVICE_SEMANTICS_FILES
# may declare a device protocol (a region with a tx/rx direction). GitHub
# issue #796: the compiler rejects a stale entry (a missing file, or a
# compiled file that declares no device protocol), and a missing
# --check-unused-file entry.
KERNEL_DEVICE_SEMANTICS_FILES := $(shell grep -v '^\#' kernel/DEVICE_SEMANTICS_FILES | grep -v '^$$')
KERNEL_DEVICE_SEMANTICS := $(foreach f,$(KERNEL_DEVICE_SEMANTICS_FILES),--device-semantics-file $(f))
# GitHub issue #781: every kernel compile invocation -- images, debug
# builds, struct layouts, metadata, fixtures, race-window variants and the
# buildcheck scripts (through the environment, scripts/kernel_compile_flags.py)
# -- takes its flags from here, so the next kernel flag is added once.
# scripts/check_kernel_compile_flags.py refuses a kernel invocation that
# names a kernel target without these. Per-image options (raw confinement,
# unused checks, emit modes, -g) stay at the call site.
# The internal compiler frame is valid only after the linked PAN bodies pass.
# GitHub issue #1561: the architecture tree a `use "kernel/arch/@/...";`
# names. Relative, so the compiles that run in a copied tree resolve it there.
ARCH_DIR_FLAGS := --arch-dir kernel/arch/arm64
KERNEL_COMPILE_FLAGS := $(ARCH_DIR_FLAGS) --regions --internal-kernel-pan-frame $(KERNEL_DEVICE_SEMANTICS) --dma-rx-allowed-callers $(abspath scripts/allowed_callers.tsv)
KERNEL_QEMU_COMPILE_FLAGS := --target $(QEMU_TARGET) --cpu $(QEMU_CPU) $(KERNEL_COMPILE_FLAGS)
KERNEL_RPI5_COMPILE_FLAGS := --target $(RPI5_TARGET) --cpu $(RPI5_CPU) $(KERNEL_COMPILE_FLAGS)
# The AMD64 boot image (GitHub issue #2671). KERNEL_COMPILE_FLAGS is the
# arm64 kernels' set: it names their architecture tree and PAN frame.
KERNEL_AMD64_COMPILE_FLAGS := --target x86_64-unknown-none-elf --arch-dir kernel/arch/amd64 --regions
## rpi5-jtag-stub: the SD card's kernel_2712.img, a DTB-capturing spin stub
## that test kernels are injected over SWD on top of (kernel/README.md,
## "One-time SD-card preparation"). Raw binary, not ELF: the firmware loads
## kernel_2712.img as a flat image.
RPI5_JTAG_DIR := $(KERNEL_DIR)/platform/rpi5/jtag
.PHONY: rpi5-jtag-stub
rpi5-jtag-stub: $(KERNEL_BUILD_DIR)/jtag_stub.img
$(KERNEL_BUILD_DIR)/jtag_stub.o: $(RPI5_JTAG_DIR)/jtag_stub.S
	@mkdir -p $(dir $@)
	$(LLVM_MC) --triple=$(RPI5_TARGET) --filetype=obj $< -o $@
	$(record_inputs)
$(KERNEL_BUILD_DIR)/jtag_stub.elf: $(KERNEL_BUILD_DIR)/jtag_stub.o $(RPI5_JTAG_DIR)/jtag_stub.ld
	$(LLD) -T $(RPI5_JTAG_DIR)/jtag_stub.ld $< -o $@
	$(record_inputs)
$(KERNEL_BUILD_DIR)/jtag_stub.img: $(KERNEL_BUILD_DIR)/jtag_stub.elf
	$(LLVM_OBJCOPY) -O binary $< $@

kernel/build/qemu/main.o kernel/build/rpi5/main.o: kernel/RAW_MINT_FILES kernel/DEVICE_SEMANTICS_FILES kernel/EXECUTION_MODEL
KERNEL_DMA_FLAGS := $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_EXECUTION_MODEL) --external-entry main --check-unused-file kernel/tests/qemu/dma/virtio_blk_fixture.tkb
KERNEL_DMA_ELF := $(KERNEL_QEMU_BUILD_DIR)/kernel-dma-fixture-positive.elf
.PHONY: _kernelbuild-dma-qemu kernelbuild-dma-qemu kernelcheck-dma-qemu
# Positive has no planted mutation; the four named controls change one real
# ownership/state branch each. They are available on demand, outside allbuild.
$(KERNEL_QEMU_BUILD_DIR)/dma-fixture-%.o: $(KERNEL_QEMU_MAIN_O) scripts/build_qemu_dma_fixture.py scripts/build_virtio_net_native_fixture.py kernel/tests/qemu/dma/virtio_blk_fixture.tkb Makefile $(KERNEL_RAW_DEREF_DEPS)
	python3 scripts/build_qemu_dma_fixture.py . _build/qemu-dma-fixture-$* $(if $(filter positive,$*),,$*)
	cd _build/qemu-dma-fixture-$* && $(NICE_HEAVY) $(abspath $(TAKIBI)) $(KERNEL_DMA_SRCS) $(KERNEL_DMA_FLAGS) --facts $(abspath $@).facts -o $(abspath $@)
	python3 scripts/buildcheck_kernel_unused_coverage.py qemu $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d
$(KERNEL_QEMU_BUILD_DIR)/kernel-dma-fixture-%.elf: $(KERNEL_QEMU_BUILD_DIR)/dma-fixture-%.o $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_LINK_LD) scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py --pan-leaves-only $@
_kernelbuild-dma-qemu: $(KERNEL_DMA_ELF)
kernelbuild-dma-qemu: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-dma-qemu
# GitHub issue #1800 (D43 revised 2026-12-16): every land also boots
# kernel-production.elf, the production root without the self-test driver,
# the boot probes or the ext2 fixture, on the shell ext2 image to ash
# readiness. It rides this short lane rather than a leaf of its own (the
# QEMU lane count is at its limit, #1802 merges lanes), after the DMA guest
# exits, so it adds no wall time to the critical path.
kernelcheck-dma-qemu: kernelbuild-dma-qemu kernelbuild-production
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_FIXTURES_EXT2_IMAGE) $(CPYTHON_CANARY_IMAGE)
	@bash scripts/run_lane.sh $@ $(MAKE) --no-print-directory _kernelcheck-dma-qemu

.PHONY: _kernelcheck-dma-qemu _kernelcheck-production-qemu
_kernelcheck-dma-qemu:
	@python3 scripts/run_kernel_dma_qemutest.py $(KERNEL_DMA_ELF)
	@$(MAKE) --no-print-directory _kernelcheck-production-qemu
	@# GitHub issue #2154: one vCPU, times in instruction counts.
	@python3 scripts/run_kernel_sleepers_qemutest.py $(KERNEL_QEMU_PRODUCTION_ELF) $(KERNEL_SHELL_EXT2_IMAGE)
	@# GitHub issue #1711: unmodified CPython on the production kernel.
	@env KERNEL_QEMU_SHELL_SKIP_NETWORK=1 KERNEL_QEMU_SHELL_SERIAL_PORT=18569 \
		python3 scripts/run_cpython_canary.py --gate --stall-seconds 120 --limit-seconds 300 \
		--kernel $(KERNEL_QEMU_PRODUCTION_ELF) --image $(CPYTHON_CANARY_IMAGE) --stage $(CPYTHON_CANARY_DIR)/stage

# An isolated ordinary call validates explicit provenance without a frame.
KERNEL_INVARIANT_ELF := $(KERNEL_QEMU_BUILD_DIR)/kernel-invariant-fixture.elf
.PHONY: kernelbuild-invariant-qemu _kernelbuild-invariant-qemu kernelcheck-invariant-qemu
$(KERNEL_QEMU_BUILD_DIR)/invariant-fixture.o: $(KERNEL_QEMU_MAIN_O) scripts/build_qemu_invariant_fixture.py scripts/build_qemu_dma_fixture.py kernel/tests/qemu/invariant_stop/fixture.tkb Makefile $(KERNEL_RAW_DEREF_DEPS)
	python3 scripts/build_qemu_invariant_fixture.py . _build/qemu-invariant-fixture
	cd _build/qemu-invariant-fixture && $(NICE_HEAVY) $(abspath $(TAKIBI)) $(KERNEL_DMA_SRCS) $(KERNEL_QEMU_COMPILE_FLAGS) --external-entry main --check-unused-file kernel/tests/qemu/invariant_stop/fixture.tkb --facts $(abspath $@).facts -o $(abspath $@)
	python3 scripts/buildcheck_kernel_unused_coverage.py qemu $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d
$(KERNEL_INVARIANT_ELF): $(KERNEL_QEMU_BUILD_DIR)/invariant-fixture.o $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_LINK_LD) scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py $@ 1 --asm-entries "$(KERNEL_ASM_ENTRIES)" --takibi-object $(KERNEL_QEMU_BUILD_DIR)/invariant-fixture.o $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O)
_kernelbuild-invariant-qemu: $(KERNEL_INVARIANT_ELF)
kernelbuild-invariant-qemu: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-invariant-qemu
kernelcheck-invariant-qemu: kernelbuild-invariant-qemu
	@bash scripts/run_lane.sh $@ python3 scripts/run_kernel_invariant_qemutest.py $(KERNEL_INVARIANT_ELF)

# GitHub issue #1630 (maintainer decision D43 (C)): the production images,
# each platform's production.tkb root -- the boot without the self-test
# driver, the boot probes and the ext2 fixture. Every land builds them and
# scripts/buildcheck_production_image.py checks that the depfile names no
# kernel-test file (scripts/trust_class.tsv; #1629 inverted the last
# counter hooks). No lane boots them per land; the weekly full set (D43, `make fullcheck`, #1637) boots the QEMU one.
# GitHub issue #1638 (D65): the production roots run the
# unused check on the files their test roots check, less the kernel-test
# files (scripts/trust_class.tsv) they do not link. A production-file
# function only the test root calls is #[test_only]: the compiler drops it
# from these roots and rejects one they reach, and the test roots, whose
# main is #[test_only], still report a dead one.
KERNEL_QEMU_PRODUCTION_TKB := $(KERNEL_DIR)/platform/qemu/production.tkb
KERNEL_QEMU_PRODUCTION_O := $(KERNEL_QEMU_BUILD_DIR)/main-production.o
KERNEL_QEMU_PRODUCTION_ELF := $(KERNEL_QEMU_BUILD_DIR)/kernel-production.elf
KERNEL_RPI5_PRODUCTION_TKB := $(KERNEL_DIR)/platform/rpi5/production.tkb
KERNEL_RPI5_PRODUCTION_O := $(KERNEL_BUILD_DIR)/main-production.o
KERNEL_PRODUCTION_ENTRIES := $(foreach entry,$(KERNEL_ASM_ENTRIES) $(KERNEL_DEBUGGER_ENTRIES),--external-entry $(entry))
KERNEL_TEST_CLASS_TKB := $(shell awk -F'\t' '$$1 == "test" { print $$2 }' scripts/trust_class.tsv)
KERNEL_PRODUCTION_UNUSED_CHECK_QEMU := $(KERNEL_PRODUCTION_ENTRIES) \
	$(foreach file,$(filter-out $(KERNEL_TEST_CLASS_TKB),$(KERNEL_UNUSED_CHECKED) $(KERNEL_UNUSED_CHECKED_QEMU)),--check-unused-file $(file))
KERNEL_PRODUCTION_UNUSED_CHECK_RPI5 := $(KERNEL_PRODUCTION_ENTRIES) $(KERNEL_PCI_DMA_ENTRIES) \
	$(foreach file,$(filter-out $(KERNEL_TEST_CLASS_TKB),$(KERNEL_UNUSED_CHECKED) $(KERNEL_UNUSED_CHECKED_RPI5)),--check-unused-file $(file))
$(KERNEL_QEMU_PRODUCTION_O): $(KERNEL_QEMU_PRODUCTION_TKB) $(KERNEL_EXT2_IMAGE) $(TAKIBI) Makefile scripts/allowed_callers.tsv scripts/buildcheck_production_image.py scripts/trust_class.py scripts/trust_class.tsv scripts/measure_trusted_base.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_QEMU_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_QEMU_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_QEMU_USB_ABSENT_TKB) $(KERNEL_QEMU_MMU_LAYOUT_TKB) $(KERNEL_FDT_TKB) $(KERNEL_FDT_BOOT_TKB) $(KERNEL_QEMU_VIRTIO_NET_TKB) $(KERNEL_VIRTIO_BLK_TKB) $< $(KERNEL_QEMU_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_PRODUCTION_UNUSED_CHECK_QEMU) --kernel-allowed-callers scripts/allowed_callers.tsv --facts $@.facts --require-ir -o $@
	$(record_inputs)
	python3 scripts/buildcheck_ir_coverage.py $@.facts
	python3 scripts/buildcheck_production_image.py $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-string-casts qemu $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-raw-deref qemu $@.facts/rawderef.tsv $@.facts/deps.d
-include $(KERNEL_QEMU_PRODUCTION_O).facts/deps.d
$(KERNEL_RPI5_PRODUCTION_O): $(KERNEL_RPI5_PRODUCTION_TKB) $(KERNEL_EXT2_TKZ) $(TAKIBI) Makefile scripts/allowed_callers.tsv scripts/buildcheck_production_image.py scripts/trust_class.py scripts/trust_class.tsv scripts/measure_trusted_base.py $(KERNEL_RAW_DEREF_DEPS) | $(KERNEL_BUILD_DIR)
	$(NICE_HEAVY) $(TAKIBI) $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_FDT_TKB) $< $(KERNEL_RPI5_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) $(KERNEL_PRODUCTION_UNUSED_CHECK_RPI5) --kernel-allowed-callers scripts/allowed_callers.tsv --facts $@.facts --require-ir -o $@
	$(record_inputs)
	python3 scripts/buildcheck_ir_coverage.py $@.facts
	python3 scripts/buildcheck_production_image.py $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-string-casts rpi5 $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-raw-deref rpi5 $@.facts/rawderef.tsv $@.facts/deps.d
-include $(KERNEL_RPI5_PRODUCTION_O).facts/deps.d
$(KERNEL_QEMU_PRODUCTION_ELF): $(KERNEL_QEMU_PRODUCTION_O) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $(KERNEL_QEMU_LINK_LD) scripts/buildcheck_production_image.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_QEMU_LINK_LD) $(KERNEL_QEMU_ENTRY_O) $(KERNEL_QEMU_USER_ENTRY_O) $(KERNEL_QEMU_FPSIMD_O) $(KERNEL_QEMU_PMU_O) $(KERNEL_QEMU_CALLER_FRAME_O) $(KERNEL_QEMU_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_production_image.py $(KERNEL_QEMU_PRODUCTION_O).facts/deps.d --elf $@
$(KERNEL_RPI5_PRODUCTION_ELF): $(KERNEL_RPI5_PRODUCTION_O) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_LINK_LD) scripts/buildcheck_production_image.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_RPI5_LINK_LD) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_production_image.py $(KERNEL_RPI5_PRODUCTION_O).facts/deps.d --elf $@
.PHONY: _kernelbuild-production kernelbuild-production
_kernelbuild-production: $(KERNEL_QEMU_PRODUCTION_ELF) $(KERNEL_RPI5_PRODUCTION_ELF)
kernelbuild-production: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-production
_kernelbuild: _kernelbuild-production
# GitHub issue #1801: the test kernel's test-only text (symbols it links that
# the production image does not) stays under scripts/test_production_delta.tsv.
.PHONY: _kernelbuild-test-production-delta
_kernelbuild-test-production-delta: $(KERNEL_QEMU_ELF) $(KERNEL_QEMU_PRODUCTION_ELF) $(KERNEL_RPI5_ELF) $(KERNEL_RPI5_PRODUCTION_ELF) scripts/buildcheck_test_production_delta.py scripts/test_production_delta.tsv
	python3 scripts/buildcheck_test_production_delta.py qemu $(KERNEL_QEMU_ELF) $(KERNEL_QEMU_PRODUCTION_ELF) --callgraph $(KERNEL_QEMU_BUILD_DIR)/main.o.facts/callgraph.tsv
	python3 scripts/buildcheck_test_production_delta.py rpi5 $(KERNEL_RPI5_ELF) $(KERNEL_RPI5_PRODUCTION_ELF) --callgraph $(KERNEL_BUILD_DIR)/main.o.facts/callgraph.tsv
_kernelbuild: _kernelbuild-test-production-delta

## fullcheck: the weekly full set (maintainer decision D43 (C), GitHub issue
## #1637), the one weekly entry: the coordinator runs it every Saturday
## (Sunday or Monday when lands are queued), never inside land. Lanes too
## costly or too rarely informative for every land. In no aggregate: allcheck
## and cicheck never run it, so it adds nothing to the lane budget
## (scripts/check_lane_budget.py). Each FULLCHECK_LANES entry runs even when an
## earlier one failed; the run fails naming every failure. A green run
## stamps FULLCHECK_RECEIPT, and land.sh prints "fullcheck due" once that
## stamp is seven or more days old.
##   (kernelcheck-production-qemu left this set for every land, #1800: it
##       runs inside kernelcheck-dma-qemu. The shell runner's measure-only
##       mode exits 0 at the first ash prompt; KERNEL_PRODUCTION_BOOT_TIMEOUT
##       bounds a boot that never gets there.)
##   riscv-tier-full  `make riscv-tier RISCV_TIER=full` (docs/RISCV_TIERS.md;
##       its FPGA lanes need FPGA_I9_FLASH_KERNEL=1 from the caller).
##   perf-weekly  the #1158 time/space record (docs/perf/).
##   ir-interp-check  every linux_user program in the reference interpreter
##       (#2134); every land compares the ones that are not expensive.
##   kernelcheck-reverted-boots-qemu  reverted kernels the compiler refuses
##       on every land (#2868).
##   kernelcheck-gem-tx-rpi5, -irq-rpi5  the physical GEM TX controls on the
##       board; a land runs them only through gemtxcheck (#2938).
KERNEL_PRODUCTION_BOOT_TIMEOUT ?= 120
# The production boots' artifact root; slowcheck_kernel_net_readiness.py points
# it at a temporary directory so its planted runners leave _build alone (#1801).
KERNEL_PRODUCTION_ARTIFACT_ROOT ?= $(CURDIR)/_build
# The runner is a variable so slowcheck_kernel_net_readiness.py can plant one
# that never reaches the prompt and see the recipe fail (#1800, D51).
KERNEL_PRODUCTION_BOOT_RUNNER ?= scripts/run_kernel_shell_qemu.sh
FULLCHECK_LANES := riscv-tier-full perf-weekly ir-interp-check kernelcheck-reverted-boots-qemu kernelcheck-gem-tx-rpi5 kernelcheck-gem-tx-irq-rpi5
FULLCHECK_RECEIPT = $(shell git rev-parse --git-common-dir 2>/dev/null)/takibi-land/fullcheck-pass
.PHONY: fullcheck kernelcheck-production-qemu _kernelcheck-production-qemu riscv-tier-full
fullcheck:
	@failed=""; for lane in $(FULLCHECK_LANES); do \
	  echo "fullcheck: $$lane"; \
	  $(MAKE) --no-print-directory $$lane || failed="$$failed $$lane"; done; \
	if [ -n "$$failed" ]; then echo "FAIL fullcheck:$$failed" >&2; exit 1; fi; \
	mkdir -p "$(dir $(FULLCHECK_RECEIPT))" && \
	echo "$$(git rev-parse HEAD) $$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$(FULLCHECK_RECEIPT)"; \
	echo "PASS fullcheck: $(FULLCHECK_LANES)"
riscv-tier-full:
	@$(MAKE) --no-print-directory riscv-tier RISCV_TIER=full
## GitHub issue #2868 (maintainer decision): reverted-kernel
## boots that a land no longer runs, because the build refuses each defect
## on every land (scripts/buildcheck_reverted_controls.py; 609 by
## scripts/check_stack_proof_states.py). They still show that the runtime
## evidence notices the defect: #603's idle starvation report, #609's
## start-on-owned-stack stop, #638's preempt scenario, #651's probe entry
## hold and #829's NetRx GDB stage.
## Weekly, by make fullcheck.
## scripts/check_race_window_builds.py holds this wiring on every land.
.PHONY: kernelcheck-reverted-boots-qemu _kernelcheck-reverted-boots-qemu
kernelcheck-reverted-boots-qemu: kernelbuild-check
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) --no-print-directory $(KERNEL_QEMU_RACE_WEEKLY_ELFS) $(KERNEL_QEMU_NET_WAKE_CONTROL_ELF)
	@bash scripts/run_lane.sh $@ $(MAKE) --no-print-directory _kernelcheck-reverted-boots-qemu
_kernelcheck-reverted-boots-qemu:
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=603 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^sched: STARVED cpu=[0-9]+ idled beside Ready pid=' KERNEL_QEMU_SERIAL_PORT=18570 KERNEL_QEMU_QMP_PORT=18571 KERNEL_QEMU_NETDEV_LOCAL_PORT=18572 KERNEL_QEMU_NETDEV_REMOTE_PORT=18573 bash scripts/run_kernel_race_window_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=638-no-consult KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^(protocol-trace: el1 preempt|oops:|scheduler: kernel preempt: failed)' KERNEL_QEMU_SERIAL_PORT=18529 KERNEL_QEMU_QMP_PORT=18530 KERNEL_QEMU_NETDEV_LOCAL_PORT=18531 KERNEL_QEMU_NETDEV_REMOTE_PORT=18532 bash scripts/run_kernel_race_window_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=651 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_REQUIRE_FAILURE=1 KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^console contention stage: secondary-never-ready$$' KERNEL_QEMU_SERIAL_PORT=18513 KERNEL_QEMU_QMP_PORT=18514 KERNEL_QEMU_NETDEV_LOCAL_PORT=18515 KERNEL_QEMU_NETDEV_REMOTE_PORT=18516 bash scripts/run_kernel_race_window_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_RACE_WINDOW=609 KERNEL_QEMU_RACE_WINDOW_ARMED=skip KERNEL_QEMU_RACE_WINDOW_SIGNATURE='^oops: activity=start-on-owned-stack$$' KERNEL_QEMU_SERIAL_PORT=18668 KERNEL_QEMU_QMP_PORT=18669 KERNEL_QEMU_NETDEV_LOCAL_PORT=18670 KERNEL_QEMU_NETDEV_REMOTE_PORT=18675 bash scripts/run_kernel_race_window_qemutest.sh
	@bash scripts/run_line_locked.sh "$(KERNEL_CHECK_OUTPUT_LOCK)" env KERNEL_QEMU_UART_WAKE_MODE=peer-net-control KERNEL_QEMU_UART_WAKE_ELF="$(KERNEL_QEMU_NET_WAKE_CONTROL_ELF)" KERNEL_QEMU_UART_WAKE_SERIAL_PORT=18574 KERNEL_QEMU_UART_WAKE_GDB_PORT=18575 KERNEL_QEMU_UART_WAKE_NETDEV_LOCAL_PORT=18576 KERNEL_QEMU_UART_WAKE_NETDEV_REMOTE_PORT=18577 KERNEL_QEMU_UART_WAKE_ARTIFACT_DIR="$(TAKIBI_LANE_ARTIFACT_ROOT)/kernel-reverted-boots-netrx" bash scripts/run_kernel_uart_wake_qemutest.sh
# On demand, the production boot alone; every land runs it inside
# kernelcheck-dma-qemu (#1800).
kernelcheck-production-qemu: kernelbuild-production
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) $(KERNEL_SHELL_EXT2_IMAGE) $(KERNEL_FIXTURES_EXT2_IMAGE)
	@bash scripts/run_lane.sh $@ $(MAKE) --no-print-directory _kernelcheck-production-qemu
_kernelcheck-production-qemu:
	@# GitHub issue #2230: ports of its own. The shell runner's defaults belong
	@# to the smoke script, which another lane runs at the same time.
	@# GitHub issue #1899: hold the vCPU lease before the timeout starts, so a
	@# lane queued behind others is not killed before its guest boots.
	@bash scripts/vcpu_lease_run.sh $${KERNEL_QEMU_SHELL_SMP:-$${TAKIBI_QEMU_SMP:-4}} \
		timeout --foreground $(KERNEL_PRODUCTION_BOOT_TIMEOUT) \
		env KERNEL_QEMU_SHELL_MEASURE_ONLY=1 KERNEL_QEMU_SHELL_ELF=$(KERNEL_QEMU_PRODUCTION_ELF) \
		KERNEL_QEMU_SHELL_SERIAL_PORT=18565 KERNEL_QEMU_SHELL_HTTP_PORT=18566 \
		KERNEL_QEMU_SHELL_NETDEV_QEMU_PORT=18567 KERNEL_QEMU_SHELL_NETDEV_PEER_PORT=18568 \
		KERNEL_QEMU_SHELL_ARTIFACT_DIR=$(KERNEL_PRODUCTION_ARTIFACT_ROOT)/kernel-production-qemu \
		bash $(KERNEL_PRODUCTION_BOOT_RUNNER)
	@# GitHub issue #1801 (S1): the same image boots the fixture disk; the
	@# runner's sysinit step finishes before the prompt the boot stops at.
	@# GitHub issue #1899: hold the vCPU lease before the timeout starts, so a
	@# lane queued behind others is not killed before its guest boots.
	@bash scripts/vcpu_lease_run.sh $${KERNEL_QEMU_SHELL_SMP:-$${TAKIBI_QEMU_SMP:-4}} \
		timeout --foreground $(KERNEL_PRODUCTION_BOOT_TIMEOUT) \
		env KERNEL_QEMU_SHELL_MEASURE_ONLY=1 KERNEL_QEMU_SHELL_ELF=$(KERNEL_QEMU_PRODUCTION_ELF) \
		KERNEL_SHELL_EXT2_IMAGE=$(KERNEL_FIXTURES_EXT2_IMAGE) KERNEL_QEMU_SHELL_SKIP_NETWORK=1 \
		KERNEL_QEMU_SHELL_SERIAL_PORT=18565 \
		KERNEL_QEMU_SHELL_ARTIFACT_DIR=$(KERNEL_PRODUCTION_ARTIFACT_ROOT)/kernel-production-fixtures-qemu \
		bash $(KERNEL_PRODUCTION_BOOT_RUNNER)
	@python3 scripts/production_fixtures_verdict.py $(KERNEL_PRODUCTION_ARTIFACT_ROOT)/kernel-production-fixtures-qemu/uart-transcript.log

# Physical GEM failure-branch fixtures preserve the production ownership and
# halt bodies, hiding only completion/quiescence observations. These images
# are built with the maintained kernels; their board execution is on demand.
KERNEL_GEM_TX_MODES := confirmed-ready confirmed-reply unconfirmed-ready unconfirmed-reply window-closed irq-primary irq-wrong-enable
KERNEL_GEM_TX_SRCS := $(KERNEL_RPI5_UART_TKB) $(KERNEL_RPI5_PCIE_TKB) $(KERNEL_RPI5_MMU_LAYOUT_TKB) $(KERNEL_RPI5_GEM_TKB) $(KERNEL_VIRTIO_BLK_TKB) $(KERNEL_FDT_TKB) $(KERNEL_RPI5_MAIN_TKB)
KERNEL_GEM_TX_FLAGS := $(KERNEL_RPI5_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) --external-entry main
KERNEL_GEM_TX_ELFS := $(foreach mode,$(KERNEL_GEM_TX_MODES),$(KERNEL_BUILD_DIR)/kernel-gem-tx-fixture-$(mode).elf)
.PHONY: _kernelbuild-gem-tx-rpi5 kernelbuild-gem-tx-rpi5
$(KERNEL_BUILD_DIR)/gem-tx-fixture-%.o: $(KERNEL_RPI5_MAIN_O) scripts/build_rpi5_gem_tx_fixture.py kernel/tests/rpi5/gem_tx/fixture.tkb kernel/tests/rpi5/gem_tx/irq_fixture.tkb Makefile $(KERNEL_RAW_DEREF_DEPS)
	python3 scripts/build_rpi5_gem_tx_fixture.py . _build/rpi5-gem-tx-$* $*
	cd _build/rpi5-gem-tx-$* && $(NICE_HEAVY) $(abspath $(TAKIBI)) $(KERNEL_GEM_TX_SRCS) $(KERNEL_GEM_TX_FLAGS) --check-unused-file $(if $(filter irq-%,$*),kernel/tests/rpi5/gem_tx/irq_fixture.tkb,kernel/tests/rpi5/gem_tx/fixture.tkb) --facts $(abspath $@).facts -o $(abspath $@)
	python3 scripts/buildcheck_kernel_unused_coverage.py rpi5 $@.facts/deps.d
	python3 scripts/measure_trusted_base.py --check-raw-deref rpi5 $@.facts/rawderef.tsv $@.facts/deps.d
$(KERNEL_BUILD_DIR)/kernel-gem-tx-fixture-%.elf: $(KERNEL_BUILD_DIR)/gem-tx-fixture-%.o $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $(KERNEL_RPI5_LINK_LD) scripts/buildcheck_kernel_asm_invariants.py
	$(LLD) $(KERNEL_LDFLAGS) -T $(KERNEL_RPI5_LINK_LD) $(KERNEL_RPI5_ENTRY_O) $(KERNEL_RPI5_USER_ENTRY_O) $(KERNEL_RPI5_FPSIMD_O) $(KERNEL_RPI5_PMU_O) $(KERNEL_RPI5_CALLER_FRAME_O) $(KERNEL_RPI5_CACHE_GEOMETRY_O) $< -o $@
	$(record_inputs)
	python3 scripts/buildcheck_kernel_asm_invariants.py --pan-leaves-only $@
# The reset of both lanes reads the maintained kernel's symbols
# (scripts/rpi5_jtag_reset.sh), so a fresh tree needs that ELF too.
_kernelbuild-gem-tx-rpi5: $(KERNEL_GEM_TX_ELFS) $(KERNEL_RPI5_ELF)
kernelbuild-gem-tx-rpi5: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelbuild-gem-tx-rpi5
_kernelbuild: _kernelbuild-gem-tx-rpi5

.PHONY: kernelcheck-gem-tx-rpi5
kernelcheck-gem-tx-rpi5: kernelbuild-gem-tx-rpi5
	@bash scripts/run_lane.sh $@ bash scripts/run_kernel_gem_tx_rpi5.sh

.PHONY: _kernelcheck-gem-tx-api kernelcheck-gem-tx-api
_kernelcheck-gem-tx-api: _kernelbuild-gem-tx-rpi5
	$(NICE_HEAVY) python3 scripts/run_gem_tx_api_control.py . _build/rpi5-gem-tx-negative -- $(abspath $(TAKIBI)) $(KERNEL_GEM_TX_SRCS) $(KERNEL_GEM_TX_FLAGS) --check-unused-file kernel/tests/rpi5/gem_tx/fixture.tkb
kernelcheck-gem-tx-api: build
	@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _kernelcheck-gem-tx-api

.PHONY: kernelcheck-gem-tx-irq-rpi5
kernelcheck-gem-tx-irq-rpi5: kernelbuild-gem-tx-rpi5
	@bash scripts/run_lane.sh $@ bash scripts/run_kernel_gem_tx_rpi5.sh --irq

## Boot Linux on the takibi-hardware SoC pinned in hardware.lock, in
## Verilator. Not part of any aggregate: it downloads the hardware toolchain
## on first use and takes minutes.
.PHONY: hardware-linux-sim
hardware-linux-sim:
	@$(WORKER_LAND_WAIT)
	scripts/hardware_linux_sim.sh

## riscv-formal on the takibi-hardware RV32I core (#1690, stage 1): the
## RV32I insn checks, reg, pc_fwd, pc_bwd, causal and unique, and a
## planted-bug control that must fail. Not part of any aggregate and not
## in slowcheck (maintainer decision (B) on #1919): hardware_publish.sh runs
## it on every core-tier rev before pushing (1-2 h). hardware-formal-rv32-smoke
## runs takibi-hardware's make ci subset (#1947, about 4 min; a checkout
## from that commit on). JOBS=<n> bounds the parallel solvers;
## TAKIBI_HARDWARE_DIR=<clone> runs an unpublished clone.
.PHONY: hardware-formal-rv32 hardware-formal-rv32-smoke
hardware-formal-rv32:
	@$(WORKER_LAND_WAIT)
	scripts/hardware_formal_rv32.sh
hardware-formal-rv32-smoke:
	@$(WORKER_LAND_WAIT)
	scripts/hardware_formal_rv32.sh --smoke

## The Colorlight i9 board and takibi-hardware's own checks (#1631,
## docs/FPGA_I9.md). Not in any aggregate. fpga-i9-* hold the host-wide
## fpga-i9 board lease; fpga-i9-kernel-prog writes the SPI flash's kernel
## slot and needs FPGA_I9_FLASH_KERNEL=1, as does fpga-i9-hdmi-fb (#1835).
## fpga-i9-hdmi-dvi [HDMI_MODE=640x480|1080p30] checks dvi_i9's bars. fpga-hw-ci runs the pinned
## checkout's make ci set plus the WORKFLOW.md extras, pass/fail per check
## (CHECKS="a b" selects some).
.PHONY: fpga-i9-prog fpga-i9-kernel-prog fpga-i9-kernel-smoke fpga-i9-mcu-smoke fpga-i9-term fpga-hw-ci
.PHONY: fpga-i9-hdmi-dvi fpga-i9-hdmi-fb
fpga-i9-prog:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh prog
fpga-i9-kernel-prog:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh kernel-prog
fpga-i9-kernel-smoke:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh kernel-smoke
fpga-i9-mcu-smoke:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh mcu-smoke
fpga-i9-hdmi-dvi:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hdmi-dvi $(HDMI_MODE)
fpga-i9-hdmi-fb:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hdmi-fb
## SLIDES=file.tks (scripts/slides.py convert) shows other slides than the
## three test slides.
.PHONY: fpga-i9-hdmi-slides
fpga-i9-hdmi-slides:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hdmi-slides $(SLIDES)
## The same check of the linked kernel, whose keys arrive as interrupts.
.PHONY: fpga-i9-hdmi-core-slides
fpga-i9-hdmi-core-slides:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hdmi-core-slides $(SLIDES)
## The same check of the same viewer on Linux (#2588).
.PHONY: fpga-i9-hdmi-linux-slides
fpga-i9-hdmi-linux-slides:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hdmi-linux-slides $(SLIDES)
fpga-i9-term:
	scripts/fpga_i9.sh term
fpga-hw-ci:
	@$(WORKER_LAND_WAIT)
	scripts/fpga_i9.sh hw-ci $(CHECKS)

## riscv-tier: the RISC-V check tier of #1556 (docs/RISCV_TIERS.md). The tier
## is scripts/riscv_tier.py's classification of origin/main...HEAD unless
## RISCV_TIER=none|software|full is given (full for the weekly run and RTL
## bumps). Runs every lane of the tier, then fails if any failed. In no
## aggregate: the coordinator runs it as a separate job, never inside land.
## The FPGA lanes write the board's flash kernel slot and need
## FPGA_I9_FLASH_KERNEL=1 (docs/FPGA_I9.md).
.PHONY: riscv-tier
riscv-tier:
	@python3 scripts/riscv_tier.py --controls || exit 1; \
	tier="$(RISCV_TIER)"; \
	if [ -z "$$tier" ]; then \
	  python3 scripts/riscv_tier.py || exit 1; \
	  tier=$$(python3 scripts/riscv_tier.py | sed -n 's/^tier: //p'); fi; \
	lanes=$$(python3 scripts/riscv_tier.py --lanes "$$tier") || exit 1; \
	failed=""; \
	for lane in $$lanes; do \
	  echo "riscv-tier $$tier: $$lane"; \
	  $(MAKE) --no-print-directory $$lane || failed="$$failed $$lane"; \
	done; \
	if [ "$$tier" = full ]; then scripts/fpga_smoke_owed.sh report; fi; \
	if [ -n "$$failed" ]; then echo "FAIL riscv-tier $$tier:$$failed" >&2; exit 1; fi; \
	echo "PASS riscv-tier $$tier"

## riscvcheck: allcheck's RISC-V lane (maintainer decision D54, #1668).
## When scripts/riscv_tier.py classifies origin/main...HEAD as software or
## full, it runs riscv32-bare-qemu, riscv32-kernel-qemu (#1671) and riscv32-core-qemu (#1841) under run_lane.sh (the full tier's RTL
## lanes and the FPGA lanes stay weekly / on request, docs/RISCV_TIERS.md).
## At tier none, under GitHub Actions (whose image installs no
## qemu-system-riscv32), or with no origin/main to classify against,
## it runs nothing and writes a skip receipt with 0 CPU-s, so the lane
## budget reads one receipt for the lane either way. A classification that
## fails fails the lane.
.PHONY: riscvcheck
riscvcheck:
	@if [ -n "$${GITHUB_ACTIONS:-}" ]; then tier="none (GitHub Actions: no qemu-system-riscv32 or origin/main history)"; \
	elif git rev-parse -q --verify origin/main >/dev/null; then \
	  out=$$(python3 scripts/riscv_tier.py) || { echo "FAIL riscvcheck: scripts/riscv_tier.py failed" >&2; exit 1; }; \
	  tier=$$(printf '%s\n' "$$out" | sed -n 's/^tier: //p'); \
	else tier="none (no origin/main)"; fi; \
	echo "riscvcheck: RISC-V tier $$tier"; \
	case "$$tier" in \
	  software|full) bash scripts/run_lane.sh $@ $(MAKE) --no-print-directory riscv32-bare-qemu riscv32-kernel-qemu riscv32-core-qemu ;; \
	  none*) bash scripts/lane_timing.sh record $@ "$$(bash scripts/lane_timing.sh now)" 0 0 || exit 1; \
	    echo "SKIP riscvcheck: RISC-V tier $$tier, riscv32-bare-qemu, riscv32-kernel-qemu and riscv32-core-qemu not run (skip receipt written)" ;; \
	  *) echo "FAIL riscvcheck: unexpected tier '$$tier'" >&2; exit 1 ;; \
	esac

# GitHub issue #1549: hardware.lock against the shared takibi-hardware cache,
# with planted controls. No network, about 0.1 s, so it runs in langcheck.
.PHONY: hardware-lock-check
hardware-lock-check:
	@python3 scripts/buildcheck_hardware_lock.py
	@python3 scripts/buildcheck_hardware_lock.py --controls
	@bash scripts/check_fpga_i9_stamp.sh

## The framebuffer register contract (#1628, maintainer decision D60 Q2
## (b)): kernel/drivers/video/fb_contract.tkb is generated by the
## takibi-hardware checkout pinned in hardware.lock. fb-contract-check
## regenerates it and fails on any difference; fb-contract-update rewrites
## it after a hardware.lock bump. Both build the hardware checkout with its
## own toolchain, so they are in no aggregate (like hardware-linux-sim).
## fb-contract-compile compiles the checked-in file for riscv32 (seconds).
.PHONY: fb-contract-check fb-contract-update fb-contract-compile
fb-contract-check:
	@$(WORKER_LAND_WAIT)
	@bash scripts/fb_contract.sh check
fb-contract-update:
	@bash scripts/fb_contract.sh update
fb-contract-compile: build
	@$(NICE_HEAVY) bash scripts/fb_contract.sh compile $(TAKIBI) $(KERNEL_DIR)/build/fb_contract

## The riscv32 tools bare-metal RISC-V work (#1553) needs: qemu-system-riscv32,
## llc-20 with riscv32, ld.lld-20 and the hardware toolchain's gcc. Not in any
## aggregate: it depends on the container image and TAKIBI_HARDWARE_HOME.
.PHONY: riscv32-tools-check
riscv32-tools-check:
	@python3 scripts/buildcheck_hardware_lock.py --tools

## Bare-metal Takibi on riscv32 (#1553): kernel/tests/riscv32_bare/ prints
## one line over the ns16550 UART (on QEMU virt first the ns16550 console check,
## #1934, with one BREAK sent on stdin). riscv32-bare-qemu boots it on QEMU virt
## (exit through the test finisher); riscv32-bare-soc on the takibi-hardware
## SoC pinned in hardware.lock, in Verilator (needs make hardware-linux-sim
## once). riscv32-bare-qemu runs in allcheck through riscvcheck (D54, #1668);
## the others are in no aggregate. The -controls targets plant a wrong line and a
## hung program, which must be refused within their bounds.
RISCV32_BARE_BUILD_DIR := $(KERNEL_DIR)/build/riscv32_bare
.PHONY: riscv32-bare-qemu riscv32-bare-qemu-controls riscv32-bare-soc riscv32-bare-soc-controls
riscv32-bare-qemu: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py qemu $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/qemu
riscv32-bare-qemu-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py qemu --controls $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/qemu-controls
riscv32-bare-soc: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py soc $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/soc
riscv32-bare-soc-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py soc --controls $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/soc-controls
## #1628: the framebuffer driver (kernel/drivers/video/fb.tkb) on the SoC
## simulated with its framebuffer (--fb); in no aggregate, like
## riscv32-bare-soc (needs make hardware-linux-sim once).
.PHONY: riscv32-bare-soc-fb riscv32-bare-soc-fb-controls
riscv32-bare-soc-fb: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py soc-fb $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/soc-fb
riscv32-bare-soc-fb-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py soc-fb --controls $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/soc-fb-controls

## The riscv32 kernel-shaped harness (#1671, D58): the boot ROM (a TEMPORARY
## stand-in until takibi-hardware#37 is pinned) drops to S-mode and
## kernel/arch/riscv/boot/entry.S runs kernel/tests/riscv32_kernel/boot.tkb
## on QEMU virt (aclint=on, Sstc, -m 8M). riscvcheck runs it beside
## riscv32-bare-qemu; the -controls target plants a wrong line, a hung start
## and a kernel entered in M-mode.
RISCV32_KERNEL_BUILD_DIR := $(KERNEL_DIR)/build/riscv32_kernel
.PHONY: riscv32-kernel-qemu riscv32-kernel-qemu-controls
riscv32-kernel-qemu: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/qemu
riscv32-kernel-qemu-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --controls $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/qemu-controls

## The first riscv32 image that links the memory and process core (#1841),
## on the same QEMU machine with one hart. riscvcheck runs it; the -controls
## target plants its faults.
.PHONY: riscv32-core-qemu riscv32-core-qemu-controls
riscv32-core-qemu: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py $(TAKIBI) $(KERNEL_DIR)/build/riscv32_core/qemu
riscv32-core-qemu-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py --controls $(TAKIBI) $(KERNEL_DIR)/build/riscv32_core/qemu-controls
## riscv32-linux-slides: the slide viewer on Linux (#2588) on takibi-hardware's
## model of the SoC with a framebuffer added, then Takibi's slides image there
## with a limit on its instructions (#2591); no RTL and no QEMU. In no
## aggregate. It builds a Linux kernel: needs make hardware-linux-sim once, for
## the hardware toolchain. The controls build six more images.
.PHONY: riscv32-linux-slides riscv32-linux-slides-controls
riscv32-linux-slides: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_linux_slides.py $(TAKIBI) _build/riscv32-linux-slides/check
riscv32-linux-slides-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_linux_slides.py --controls $(TAKIBI) _build/riscv32-linux-slides/controls
## #1628: slides from the linked kernel on the takibi-hardware SoC's
## simulation. Minutes; in no aggregate, as riscv32-kernel-soc-slides.
.PHONY: riscv32-core-soc-slides riscv32-core-soc-slides-controls
riscv32-core-soc-slides: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py --soc $(TAKIBI) $(KERNEL_DIR)/build/riscv32_core/soc-slides
riscv32-core-soc-slides-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py --soc --controls $(TAKIBI) $(KERNEL_DIR)/build/riscv32_core/soc-slides-controls

## The same harness on the takibi-hardware SoC's Verilator simulation, one
## hart (#1628 W1), and with the framebuffer driver attached in the kernel
## (W2). Minutes each; in no aggregate.
.PHONY: riscv32-kernel-soc riscv32-kernel-soc-controls riscv32-kernel-soc-fb riscv32-kernel-soc-fb-controls
riscv32-kernel-soc: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --platform soc $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc
riscv32-kernel-soc-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --controls --platform soc $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-controls
riscv32-kernel-soc-fb: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --platform soc-fb $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-fb
riscv32-kernel-soc-fb-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --controls --platform soc-fb $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-fb-controls
## #1628 stage a: slides from the harness kernel, changed by typed keys.
.PHONY: riscv32-kernel-soc-slides riscv32-kernel-soc-slides-controls
riscv32-kernel-soc-slides: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --platform soc-slides $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-slides
riscv32-kernel-soc-slides-controls: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --controls --platform soc-slides $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-slides-controls
# GitHub issue #1972: the takibi step of the soc-fb kernel alone, in
# langcheck; fb.tkb is compiled by no other langcheck or allcheck lane.
.PHONY: riscv32-kernel-soc-fb-compile
riscv32-kernel-soc-fb-compile: build
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only --platform soc-fb $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-fb-compile
# GitHub issue #1973: the takibi step of every other riscv32 lane root, in
# langcheck. riscvcheck runs the QEMU lanes only on some tiers and no gate
# runs the SoC lanes, so these files were compiled by no land gate
# (scripts/buildcheck_kernel_source_coverage.py found them).
.PHONY: riscv32-roots-compile
riscv32-roots-compile: build
	@for p in qemu soc soc-fb; do \
	  $(NICE_HEAVY) python3 scripts/run_riscv32_bare_qemutest.py $$p --compile-only $(TAKIBI) $(RISCV32_BARE_BUILD_DIR)/$$p-compile || exit $$?; \
	done
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/qemu-compile
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only --platform soc $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-compile
	@$(NICE_HEAVY) python3 scripts/run_riscv32_kernel_qemutest.py --compile-only --platform soc-slides $(TAKIBI) $(RISCV32_KERNEL_BUILD_DIR)/soc-slides-compile
	@$(NICE_HEAVY) python3 scripts/run_riscv32_core_qemutest.py --compile-only $(TAKIBI) $(KERNEL_DIR)/build/riscv32_core/compile
