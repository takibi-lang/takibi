#!/usr/bin/env bash
# Give one TLC JVM private standard-module files; the pinned resolver writes
# fixed module names under java.io.tmpdir and deletes them on JVM exit.
set -euo pipefail

tlc_tmp=$(mktemp -d "${TMPDIR:-/tmp}/takibi-tlc.XXXXXX")
trap 'rm -rf "$tlc_tmp"' EXIT
# GitHub issue #1598: one CPU's worth of JVM threads (GC, compiler, common
# pool), so the CPU seconds a run spends do not grow with host load. TLC runs
# one worker and modelcheck runs MODELCHECK_JOBS JVMs side by side.
# check_model_jvm_pin.py keeps this list and its copies in step.
JVM_PIN=(-XX:ActiveProcessorCount=1 -XX:ParallelGCThreads=1 -XX:ConcGCThreads=1)
java "-Djava.io.tmpdir=$tlc_tmp" "${JVM_PIN[@]}" "$@"
