# BusyBox applet classification

`busybox-applets.tsv` has one row for every name of the pinned
`busybox-static` 1.37.0-r35. The maintainer agreed the classes on 2026-12-26
(189 class A, 64 class B, 52 class C; `DECISIONS.md`, 2026-12-26); a change
to a class needs a reason.

- Audited binary: `kernel/build/user/busybox-static`, sha256
  `09f52d938190b3b101505c4011ee1a611c5a61ea745008aa6b37bc8f3cdc0345`
- Applet list: `busybox-applet-names.txt`, the 305 lines of `busybox --list`
- Table: `busybox-applets.tsv`, columns `applet`, `class`, `reason`,
  `issues`, `command`, `syscalls`
- Check: `scripts/check_busybox_applet_table.py` refuses a missing or extra
  name, a class outside A/B/C, a missing class B reason or issue, a missing
  class C reason, a missing command line or syscall list, and a class A row
  that makes a syscall with no supported row in `kernel/SYSCALLS.md` without
  naming an issue. Its controls are
  `scripts/check_busybox_applet_table_controls.py`.

## BusyBox Extras

BusyBox Extras is **not included** in this table. It is a separate pinned
binary, `busybox-extras` 1.37.0-r35, with its own 15-name `--list`:
`conspy dnsd dumpleases fakeidentd ftpd ftpget ftpput httpd inetd tcpsvd
telnet telnetd tftp tftpd udhcpd`. The root file system links only `httpd`
from it. The 305 names and the agreed 189/64/52 classes are the static
binary's.

## Method

The first pass ran 213 command lines for 179 applets under
`qemu-aarch64 -strace` as an ordinary user and compared call names with
`kernel/SYSCALLS.md` at cf179a693. This table reran every class A and B
applet with a typical command line in a private sandbox, using the same
pinned binary and the calls were compared by name with `kernel/SYSCALLS.md`
at e6f841bee. The sandbox gave the binary a `PATH` of applet links and a
fixture directory; interactive and long-running applets (`vi`, `less`, `more`,
`top`, `watch`, `nc -l`, `crond`, `nologin`, `getty`, `inotifyd`, `yes`,
`tail -f`) were driven through a PTY or stopped after a timeout. A timeout
records the calls made before it stopped; a call whose row is Partial can
still refuse the argument used. The `command` column is the typical command
line and the `syscalls` column is the union of call names observed for it.

On Takibi, the same QEMU shell image (built from this tree) ran the
interactive and long-running names and the commands below. The full
transcript is in the audit evidence.

| Result on Takibi | Applets |
| --- | --- |
| worked | `vi`, `less`, `more`, `watch`, `nc -l`, `tail -f`, `yes`, `nologin`, `ps`, `pgrep`, `pidof`, `killall`, `pkill`, `killall5 -l`, `dmesg`, `uptime`, `date`, `ls`, `readlink /proc/self/exe`, `getty` (stopped by a signal), `sync`, `readahead` |
| failed with a gap | `top` and `crond` (`chdir` to `/proc` or `/etc`, #2630); `free` and `df` (`/proc/meminfo`, `/proc/mounts`, #2394); `nc` connect (`bind` port 0, #2170, then `connect`, #2380); `nslookup` (`socket` `SOCK_DGRAM`, #2633); `wget`, `sendmail` and `pscan` (`connect`, #2380); `ln` and `ln -s` (#2628); `inotifyd` (#2718); `fallocate` (#2654); `nice` (`setpriority`, #2606); `chroot` (#2641) |

## Class A gaps and their issues

| Gap | Applets | Issue |
| --- | --- | --- |
| `fchownat`, `fchown` | `chown`, `chgrp`, `cp -a`, `tar x`, `dos2unix`, `unix2dos` | #2632, #2376 |
| `linkat`, `symlinkat` | `ln`, `link`, `cp -a` | #2628 |
| Symbolic-link path lookup and `readlinkat` on ext2 | `readlink`, `realpath`, `ls`, `tree`, `cp`, `tar`, `dos2unix`, `unix2dos` | #2627 |
| Symbolic links longer than 60 bytes | symbolic-link applets | #539 |
| `mknodat` and FIFO behavior | `mkfifo`, `mknod` | #2121 |
| `connect`, `getsockname` | `nc`, `wget`, `sendmail`, `pscan`, `whois` | #2380 |
| UDP sockets and DNS | `nslookup` | #2633 |
| `bind` to port 0 or a local address | `nc`, `nslookup`, `whois` | #2170 |
| `recvfrom` with a NULL source address | TCP and UDP receive callers | #1122 |
| `recvmsg` | `whois` | #2384 |
| `getpriority`, `setpriority` | `nice`, `renice` | #2606 |
| `times` (`ash` builtin) | `ash` | #2576 |
| `flock` | `flock` | #2652 |
| `sync`, `readahead`, `fallocate` | `sync`, `readahead`, `fallocate` | #2654 |
| `chroot` | `chroot` | #2641 |
| `personality` | `linux32`, `linux64` | #2853 |
| `truncate`/`ftruncate` to a length other than 0; `dd seek=` | `truncate`, `dd` | #2631 |
| Large file writes past the singly-indirect range | `cp` (512 KiB) and other writers | #1099 |
| A working directory other than `/` (`chdir`, `cd`) | `ash`, `top`, `crond` | #2630 |
| `/proc/meminfo` and `/proc/mounts` | `free`, `df` | #2394 |
| Release of large files, symbolic links and grown directories | `rm`, `unlink`, `rmdir` | #2629 |
| File-system permission checks and the login/privilege survey | `chmod`, `chown`, `chgrp`, `install`, `touch`, `su`, `passwd`, `chpasswd`, `adduser`, `addgroup`, `deluser`, `delgroup` | #2266, #2690 |
| The real date (`CLOCK_REALTIME` fixed epoch) | `date` | #2656 |
| `getppid` always 0 (`timeout` never stops its command) | `timeout` | #2260 |

Every class A gap in this table names an issue. #2853 was filed while turning
the survey into this table; the other issues already existed.

## Class B postponed groups

The class B rows carry their group reason and issue in the table. The groups
are:

| Group | Applets | Issues |
| --- | --- | --- |
| Job control or sessions on a terminal | `getty`, `login` | #1001, #2690, #2849 |
| Mounts and namespaces | `mount`, `umount`, `mountpoint`, `pivot_root`, `switch_root`, `unshare`, `nsenter`, `setpriv`, `rdev`, `fsck` | #2717, #2641, #2851, #2690 |
| File systems and block devices as files | `mkdosfs`, `mkfs.vfat`, `fdisk`, `blkid`, `findfs`, `fatattr`, `chattr`, `lsattr` | #2851, #2657 |
| Interface setup, raw or packet sockets, netlink | `ip`, `ipaddr`, `iplink`, `ipneigh`, `iproute`, `iprule`, `ifconfig`, `ifup`, `ifdown`, `route`, `arp`, `arping`, `ether-wake`, `udhcpc`, `udhcpc6`, `zcip`, `ping`, `ping6`, `traceroute`, `traceroute6` | #2721, #2719, #2852, #2653, #2170, #2380, #1122, #2384 |
| AF_UNIX datagrams (syslog) or login records | `syslogd`, `logger`, `logread`, `klogd`, `who`, `last` | #2384, #2850, #2849 |
| More of `/proc`, SysV IPC, inotify, other | `lsof`, `fuser`, `pmap`, `pwdx`, `pstree`, `netstat`, `iostat`, `mpstat`, `nmeter`, `sysctl`, `ipcs`, `ipcrm`, `inotifyd`, `ionice`, `adjtimex`, `microcom`, `ntpd`, `rdate` | #2719, #2394, #2850, #2718, #2854, #2633, #2380, #2656, #2605, #2630 |

#2849, #2850, #2851, #2852 and #2854 were filed while turning the survey into
this table; the other issues already existed.

## Class C out of scope

The 52 class C rows name their out-of-scope reason in the table: the
hardware, kernel facility or device does not exist here. They end with an
error as on Linux; no issue is opened for them.
