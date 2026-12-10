# 0011. A process witness kept across a context change

| Field | Value |
| --- | --- |
| Status | Enforced |
| Compared against | Linux current and might_sleep, Rust for Linux (2026-12-10) |
| Check | type error, witness change summary (`lib/type_inf.ml`) |
| Test case | `a real change beside a preserving sleep is still refused` |
| Introduced | 2026-12-10, GitHub issue #1586 |
| Specified in | [`SPEC.md`](../../SPEC.md) "Logical Context Changes and Witnesses" |

![A borrowed current-process witness that survives a sleep, then a real
context change while it is still live](assets/0011-process-witness-kept-across-a-context-change.svg)

## The defect

A kernel function that holds "the process running here" -- a pointer to its
record, a handle checked against the CPU -- relies on that process staying
the CPU's current one. Two calls look alike from the caller: a sleep, which
switches away and comes back as the same process, and an exit or exec
commit, which replaces the current process for good. After the first the
pointer is still right. After the second it names a record that may be
reaped and reused, and a later write through it corrupts another process.

## What C and Rust do about it

**C: nothing in the type.** Linux's `current` is re-read wherever it is
needed, and a cached `struct task_struct *` is the programmer's to keep
valid (by a reference count or by knowing the call does not exit).
`might_sleep()` checks atomic context at run time; nothing checks which
calls end the current task.

**Rust: not in the language.** A lifetime can tie a borrow to a scope, but
nothing in Rust for Linux marks which calls replace the current task.

Sources: [Linux include/linux/sched.h](https://github.com/torvalds/linux/blob/master/include/linux/sched.h).

## What Takibi does

The current process is a linear witness. A function that replaces it is
marked `changes_witness_<Kind>`, and the mark is inherited by every direct
caller, so a call that reaches a replacement while a witness of that kind is
live is a type error. The one sleep that returns as the same process is
marked `preserves_witness_<Kind>`: its callers inherit no change, its own
body is still checked, and only one function per kind may carry it. A real
replacement beside the sleep is still rejected.

## Code that does not compile

```takibi
private linear view Current[g: usize];
fn end(current: sink Current[g]) {}

// Replaces the CPU's current process: an exit, an exec commit.
fn replace() !{changes_witness_Current} {}

// Switches away and is switched back to the same process.
fn sleep() !{preserves_witness_Current} { replace(); }

fn wait_then_exit(current: borrow Current[g]) {
    sleep();
    replace();
}
```

```text
witness change 'replace' cannot run while 'current' contains a live Current witness
```

## Code that does compile

```takibi
private linear view Current[g: usize];
fn end(current: sink Current[g]) {}

// Replaces the CPU's current process: an exit, an exec commit.
fn replace() !{changes_witness_Current} {}

// Switches away and is switched back to the same process.
fn sleep() !{preserves_witness_Current} { replace(); }

fn wait_then_exit(current: Current[g]) {
    sleep();
    end(current);
    replace();
}
```

The witness survives the sleep and is given up before the replacement.

## Where this runs

`kernel/kernel/process.tkb`'s `kernel_process_sleep_in_place` is the one
`preserves_witness_ProcessCurrent` function: the TaskMutex, the ext2
reader drain and the scratch-pool sleeps go through it, at any depth of a
syscall that holds a borrowed `ProcessCurrent`.

## Limits of this entry

That the sleep really returns as the same process is trusted at that one
function and checked at run time by its landing, which fail-stops when the
returning task differs. Involuntary preemption (#1626) is a second way to
leave the CPU and is not covered by this rule yet.
