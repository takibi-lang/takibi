#!/bin/sh
# GitHub issue #1801: the EL0 fixture runner. Both kernels run it: the test
# kernel from /etc/init.sh (the fixtures view), the production image from the
# fixture disk's sysinit inside kernelcheck-dma-qemu. Every fixture
# prints one result line, and the last line names how many passed. The host
# (scripts/production_fixtures_verdict.py) fails the lane on any FAILED line,
# a missing end line, or a count that disagrees with the fixtures it saw.
PATH=/bin:/usr/bin
passed=0
failed=0

report() {
    if [ "$2" -eq 0 ]; then
        echo "fixture $1: ok"
        passed=$((passed + 1))
    else
        echo "fixture $1: FAILED"
        failed=$((failed + 1))
    fi
}

# ext2 create, write, read back and unlink through ordinary EL0 system calls.
fixture_ext2_roundtrip() {
    path=/fixture-roundtrip.txt
    echo "takibi fixture" > "$path" || return 1
    [ "$(cat "$path")" = "takibi fixture" ] || return 1
    rm "$path" || return 1
    [ ! -e "$path" ]
}
fixture_ext2_roundtrip
report ext2-roundtrip $?

# Free blocks and free inodes of the root filesystem, through statfs(2).
free_counts_once() {
    /bin/busybox stat -f -c '%f %d' /
}

# The same, once two reads a second apart agree. Blocks of an unlinked file
# whose last reference an earlier step dropped come back in the idle pass's
# deferred reclaim (#1626, #1721), so a single read can be taken while a
# batch is still pending and differ from a later one by that batch.
free_counts() {
    tries=0
    previous=$(free_counts_once) || return 1
    while [ "$tries" -lt 10 ]; do
        sleep 1
        current=$(free_counts_once) || return 1
        if [ "$current" = "$previous" ]; then
            echo "$current"
            return 0
        fi
        previous=$current
        tries=$((tries + 1))
    done
    return 1
}

# GitHub issue #1801 S3 (moved from the in-kernel ext2 create probes): a file
# with content created in the root, read back, unlinked, and gone, with the
# free counts back where they were.
fixture_ext2_create_root() {
    before=$(free_counts) || return 1
    echo "created on ext2" > /created.txt || return 1
    [ "$(cat /created.txt)" = "created on ext2" ] || return 1
    [ "$(free_counts_once)" != "$before" ] || return 1
    rm /created.txt || return 1
    [ ! -e /created.txt ] || return 1
    [ "$(free_counts)" = "$before" ]
}
fixture_ext2_create_root
report ext2-create-root $?

# The same in /etc, a directory that is not the root; the root must not gain
# the name (a mutation that ignored its directory would pass the rest).
fixture_ext2_create_in_directory() {
    before=$(free_counts) || return 1
    echo "created in /etc" > /etc/nested.txt || return 1
    [ "$(cat /etc/nested.txt)" = "created in /etc" ] || return 1
    [ ! -e /nested.txt ] || return 1
    rm /etc/nested.txt || return 1
    [ ! -e /etc/nested.txt ] || return 1
    [ "$(free_counts)" = "$before" ]
}
fixture_ext2_create_in_directory
report ext2-create-in-directory $?

# Write until the disk is full: the write that does not fit fails with
# ENOSPC, fewer free blocks are left than that write asked for, and
# unlinking the file gives every block back.
fixture_ext2_enospc() {
    before=$(free_counts) || return 1
    # One writer, not one process per chunk: an exec per write loaded the
    # busybox image hundreds of times and took minutes. The error text is
    # kept in the shell, not in a file: a full disk has no block for it.
    # No 2>/dev/null: before #1846 /dev/null was a regular ext2 file here,
    # and truncating it freed a block and skewed the counts.
    # bs=1024, the kernel's write chunk: a write of several chunks that
    # fills the disk part way returns short and dd retries it, so the
    # kernel would log ENOSPC once or twice by how the free blocks fall
    # (RPi5 lost a line when #1846 freed one block). One chunk per write
    # fails whole, so linux_file sees exactly one line.
    err=$(/bin/busybox yes 0123456789abcdef |
          /bin/busybox dd of=/fill bs=1024 2>&1)
    status=$?
    full=$(free_counts_once)
    rm /fill
    removed=$?
    after=$(free_counts)
    # A failing run says which part failed; the fixtures view does not
    # select these lines.
    echo "fixture-detail ext2-enospc: before=[$before] full=[$full] after=[$after] dd=$status rm=$removed"
    [ "$status" -ne 0 ] || return 1
    case "$err" in
        *"No space left on device"*) ;;
        *) return 1 ;;
    esac
    # The write that failed asked for at most 1024 bytes (two blocks when
    # unaligned, three with an indirect block), so fewer than five are left.
    set -- $full
    [ "$1" -lt 5 ] || return 1
    [ "$removed" -eq 0 ] || return 1
    [ "$after" = "$before" ]
}
fixture_ext2_enospc
report ext2-enospc $?

# GitHub issue #1853: the kernel logs `resource exhausted: ext2 blocks` once
# per write that returns ENOSPC. It logged per block, so a write that stored a
# prefix before the disk filled logged once and the caller's retry of the
# rest logged again. Fill the disk one block per write, free two blocks, then
# write 8 KiB at once: that write is short, dd retries the rest, and exactly
# one line may appear. Both writes read /dev/zero, which fills every read:
# from a pipe, dd's single 8 KiB read could come back short (4 KiB), fit in
# the four blocks a pipe-paced fill sometimes left, and never hit ENOSPC.
exhausted_lines() {
    /bin/dmesg | busybox grep -c 'resource exhausted: ext2 blocks'
}
fixture_ext2_enospc_log_once() {
    before=$(free_counts) || return 1
    printf '%2047s\n' spare >/spare || return 1
    err=$(/bin/busybox dd if=/dev/zero of=/fill bs=1024 2>&1)
    rm /spare || return 1
    freed=$(free_counts) || return 1
    first=$(exhausted_lines)
    err=$(/bin/busybox dd if=/dev/zero of=/short bs=8192 count=1 2>&1)
    status=$?
    last=$(exhausted_lines)
    rm /short /fill
    after=$(free_counts)
    echo "fixture-detail ext2-enospc-log-once: freed=[$freed] dd=$status lines=$first..$last after=[$after]"
    [ "$status" -ne 0 ] || return 1
    [ $((last - first)) -eq 1 ] || return 1
    [ "$after" = "$before" ]
}
fixture_ext2_enospc_log_once
report ext2-enospc-log-once $?

# GitHub issue #1853: 64 shell redirects that truncate and rewrite one
# regular ext2 file, then a dd copy into it with its stderr
# redirected there too; statfs still answers afterwards, and standard output
# still reaches the console. A regression guard for the #1846 negative
# control's one stat -f failure, which six reruns did not reproduce.
fixture_ext2_truncate_repeat() {
    path=/fixture-truncate.txt
    before=$(busybox stat -f -c '%f %d' /)
    first=$?
    i=0
    while [ "$i" -lt 64 ]; do
        echo "rewritten line $i" >"$path" || { echo "fixture-detail ext2-truncate-repeat: redirect $i failed"; return 1; }
        i=$((i + 1))
    done
    echo "fixture-detail ext2-truncate-repeat: stdout after redirects"
    [ "$(cat "$path")" = "rewritten line 63" ] || { echo "fixture-detail ext2-truncate-repeat: content [$(cat "$path")]"; return 1; }
    busybox dd if=/hello.txt of="$path" bs=512 count=8 2>"$path"
    copied=$?
    after=$(busybox stat -f -c '%f %d' /)
    second=$?
    echo "fixture-detail ext2-truncate-repeat: stat1=$first [$before] dd=$copied stat2=$second [$after]"
    [ "$first" -eq 0 ] && [ "$copied" -eq 0 ] && [ "$second" -eq 0 ] || return 1
    rm "$path"
}
fixture_ext2_truncate_repeat
report ext2-truncate-repeat $?


# GitHub issue #1801 S3 (option (ii) for G1a/G1b): the syscall results an EL0
# program sees, from /lib/syscall-fixture (kernel/arch/arm64/kernel/
# syscall_fixture.tkb). It exits with one bit per failed check: 1 descriptors
# grow to RLIMIT_NOFILE then EMFILE, 2 EFAULT, 4 EINVAL, 8 ENOMEM, 16 fan-out
# and wait4 by pid, 32 a parent reaped while its child exits (#2181)
# and exits that wake a sleeper on their own CPU (#1768), and getppid naming
# the parent and answering 1 for an orphan (#2260),
# 64 execveat's directory descriptor and flags (#2007). Any other status (it
# did not run, or died) fails all seven.
/lib/syscall-fixture
syscall_status=$?
[ "$syscall_status" -lt 128 ] || syscall_status=127
report process-fanout $(((syscall_status >> 4) & 1))
report process-orphan $(((syscall_status >> 5) & 1))
report exec-at $(((syscall_status >> 6) & 1))
report fd-emfile $((syscall_status & 1))
report syscall-efault $(((syscall_status >> 1) & 1))
report syscall-einval $(((syscall_status >> 2) & 1))
report syscall-enomem $(((syscall_status >> 3) & 1))
# GitHub issue #2260: BusyBox timeout watches its command with getppid and
# kill(ppid, 0); with getppid stuck at 0 it exits early and reports success.
# The shell's PPID must be the pid of the shell that started it.
fixture_shell_ppid() {
    /bin/sh -c 'echo $PPID' > /fixture-ppid.txt || return 1
    inner=$(cat /fixture-ppid.txt)
    rm /fixture-ppid.txt
    [ "$inner" = "$$" ]
}
fixture_shell_ppid
report shell-ppid $?

fixture_timeout() {
    /bin/busybox timeout 0.2 /bin/busybox sleep 2 >/dev/null 2>&1
    status=$?
    [ "$status" -eq 143 ]
}
fixture_timeout
report timeout $?
# GitHub issue #1846: /dev/null is a device, not an ext2 file. A shell
# redirection (O_CREAT|O_TRUNC) and a plain open both reach it; writes are
# taken whole, reads are end of file, and ext2's free counts do not move.
# The image links only some applets into /bin; the rest run as `busybox X`.
fixture_dev_null() {
    before=$(free_counts) || return 1
    i=0
    while [ "$i" -lt 64 ]; do
        echo "discarded line $i" >/dev/null || return 1
        i=$((i + 1))
    done
    busybox dd if=/hello.txt of=/dev/null bs=512 count=8 2>/dev/null || return 1
    [ -z "$(cat /dev/null)" ] || return 1
    [ "$(busybox dd if=/dev/null bs=512 count=1 2>/dev/null | busybox wc -c)" -eq 0 ] || return 1
    after=$(free_counts) || return 1
    [ "$before" = "$after" ]
}
fixture_dev_null
report dev-null $?

# GitHub issue #1978: /dev/zero opens for writing as Linux's does
# (drivers/char/mem.c: zero_fops writes as write_null), so a shell
# redirection (O_CREAT|O_TRUNC) and an O_RDWR open reach the device:
# writes are taken whole and discarded, a read still answers, and ext2's free
# counts do not move. The subshell keeps a refused `exec 3<>` from ending
# the runner.
fixture_dev_zero() {
    before=$(free_counts) || return 1
    (
        echo "discarded" >/dev/zero || exit 1
        busybox dd if=/hello.txt of=/dev/zero bs=512 count=1 2>/dev/null || exit 1
        exec 3<>/dev/zero || exit 1
        echo "discarded" >&3 || exit 1
        [ "$(busybox head -c 7 <&3 | busybox wc -c)" -eq 7 ]
    ) || return 1
    after=$(free_counts) || return 1
    [ "$before" = "$after" ]
}
fixture_dev_zero
report dev-zero $?

# GitHub issue #2627: path lookup follows symbolic links, readlinkat reads
# an ext2 link, lstat reports the link itself, and a loop and a dangling
# link give Linux's errno.
fixture_symlinks() {
    [ "$(cat /lib/symlink-file)" = "hello from ext2" ] || return 1
    [ "$(cat /lib/abslink)" = "hello from ext2" ] || return 1
    [ "$(cat /lib/symlink-root/hello.txt)" = "hello from ext2" ] || return 1
    [ "$(busybox readlink /lib/symlink-file)" = "../hello.txt" ] || return 1
    [ "$(busybox readlink /lib/symlink-dir)" = "../bin" ] || return 1
    [ "$(busybox readlink /lib/abslink)" = "/hello.txt" ] || return 1
    [ "$(busybox readlink /lib/dangling)" = "missing" ] || return 1
    [ "$(busybox readlink /lib/loop-a)" = "loop-b" ] || return 1
    [ "$(busybox stat -c '%F %s' /lib/symlink-file)" = "symbolic link 12" ] || return 1
    [ "$(busybox stat -L -c '%F %s' /lib/symlink-file)" = "regular file 16" ] || return 1
    err=$(busybox cat /lib/dangling 2>&1)
    status=$?
    echo "fixture-detail symlink-dangling: status=$status [$err]"
    [ "$status" -ne 0 ] || return 1
    case "$err" in
        *"No such file or directory"*) ;;
        *) return 1 ;;
    esac
    err=$(busybox cat /lib/loop-a 2>&1)
    status=$?
    echo "fixture-detail symlink-loop: status=$status [$err]"
    [ "$status" -ne 0 ] || return 1
    case "$err" in
        *"Symbolic link loop"*|*"Too many levels of symbolic links"*) ;;
        *) return 1 ;;
    esac
    # GitHub issue #2632: a link has its own owner, and the file it names another.
    # The owners are those of the account that made the image.
    link_owner=$(busybox stat -c '%u:%g' /lib/symlink-file)
    file_owner=$(busybox stat -L -c '%u:%g' /lib/symlink-file)
    busybox chown -h 3:4 /lib/symlink-file || return 1
    [ "$(busybox stat -c '%u:%g' /lib/symlink-file)" = "3:4" ] || return 1
    [ "$(busybox stat -L -c '%u:%g' /lib/symlink-file)" = "$file_owner" ] || return 1
    busybox chown -h "$link_owner" /lib/symlink-file || return 1
    # GitHub issue #2630: a directory is a working directory under its own name,
    # whatever link led there.
    [ "$(cd -P /lib/symlink-dir && busybox pwd -P && ./echo from-there)" = "/bin
from-there" ] || return 1
    [ "$(/lib/symlink-dir/echo through-symlink-dir)" = "through-symlink-dir" ] || return 1
    # GitHub issue #2628: the same made here, a target longer than an inode
    # holds and a second name included, then renamed over and removed.
    at=/links-made
    busybox mkdir $at || return 1
    far=/lib/../lib/../lib/../lib/../lib/../lib/../lib/../lib/../lib/symlink-file
    busybox ln -s ../hello.txt $at/near && busybox ln -s $far $at/far || return 1
    busybox ln $at/near $at/twice || return 1
    [ "$(cat $at/near)$(cat $at/far)" = "hello from ext2hello from ext2" ] || return 1
    [ "$(busybox stat -c '%F %s %h' $at/near $at/far)" = "symbolic link 12 2
symbolic link 73 1" ] || return 1
    busybox ln -s near $at/far 2>/dev/null && return 1
    busybox mv $at/far $at/twice || return 1
    [ "$(busybox readlink $at/twice)$(busybox stat -c %h $at/near)" = "${far}1" ] || return 1
    busybox rm $at/near $at/twice && busybox rmdir $at || return 1
}
fixture_symlinks
report symlink $?

# GitHub issue #1980: read(2) of a directory descriptor is EISDIR, as
# Linux's generic_read_dir (fs/libfs.c) answers; it was EBADF.
fixture_read_directory() {
    busybox cat / 2>&1 | busybox grep -q "Is a directory"
}
fixture_read_directory
report read-directory $?

# GitHub issue #1725: vhangup, timer_create and clone3 answer ENOSYS; all three
# made a process. Only the production fixture disk has the program: the kernel
# notes each number that it does not serve, and the test lanes compare the note.
# The production verdict wants this line, so a disk without it fails.
if [ -e /lib/syscall-unlisted ]; then
    /lib/syscall-unlisted
    report syscall-unlisted $?
fi

# A planted failure for the lane's own control (never set on a land).
if [ -e /etc/fixture-fail ]; then
    false
    report planted-failure $?
fi

if [ "$failed" -eq 0 ]; then
    echo "fixtures: end $passed ok"
else
    echo "fixtures: end $passed ok $failed failed"
    exit 1
fi
