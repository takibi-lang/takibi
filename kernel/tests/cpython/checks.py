"""What CPython does on the Takibi kernel today, checked in the guest (GitHub issue #1711).

scripts/run_cpython_canary.py runs this from the image of
scripts/cpython_canary_image.py, and under qemu-aarch64 user mode as the
reference. Each check prints one line, and the exit status is 0 only when all
of them passed. Its two arguments are for host_page, which is left out without
them. Work that the kernel does not serve yet is absent: it joins with the
change that makes it work.
"""

import asyncio
import ctypes
import errno
import fcntl
import functools
import glob
import http.server
import mmap
import os
import pathlib
import pty
import resource
import select
import shutil
import signal
import socket
import socketserver
import sqlite3
import stat
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

TMP = tempfile.mkdtemp(prefix="canary-")


def files():
    root = pathlib.Path(TMP, "files")
    (root / "a").mkdir(parents=True)
    (root / "a" / "one.txt").write_text("one\n")
    (root / "two.txt").write_text("two\n")
    (root / "two.txt").rename(root / "three.txt")
    assert glob.glob(f"{root}/*/") == [f"{root}/a/"]
    assert sorted(p.name for p in root.rglob("*.txt")) == ["one.txt", "three.txt"]
    os.utime(root / "three.txt", (1700000000, 1700000000))
    assert (root / "three.txt").stat().st_mtime == 1700000000


def map_file():
    with open(sys.executable, "rb") as program:
        with mmap.mmap(program.fileno(), 0, prot=mmap.PROT_READ, flags=mmap.MAP_PRIVATE) as mapped:
            assert mapped[:4] == b"\x7fELF"


OWNERS = """
import ctypes, errno, os, stat, sys

def at(name):
    return os.path.join(sys.argv[1], name)

def owned(name):
    found = os.stat(at(name))
    return found.st_uid, found.st_gid, oct(stat.S_IMODE(found.st_mode))

def asked(call, name, *arguments):
    try:
        call(name if isinstance(name, int) else at(name), *arguments)
    except OSError as error:
        return errno.errorcode[error.errno]

def made(name, mode):
    os.close(os.open(at(name), os.O_CREAT | os.O_EXCL, mode))
    return name

os.umask(0)
mine, other, several = made("mine", 0o666), made("other", 0o666), made("several", 0o666)
os.mkdir(at("group"))
os.chown(at("group"), 5, 6)
# The ids of 32 bits, one alone and by a descriptor.
os.chown(at(mine), 0x12345678, 70000)
os.chown(at(several), 8, -1)
with open(at(several)) as file:
    os.fchown(file.fileno(), -1, 9)
os.lchown(at(other), 3, 4)
print(owned(mine), owned(several), owned(other))
# What a file loses with its owner, and a directory does not.
for name, mode in (made("both", 0), 0o6755), (made("lock", 0), 0o2644), ("group", 0o6755):
    os.chmod(at(name), mode)
    os.chown(at(name), -1, -1)
    print(owned(name))
libc = ctypes.CDLL(None, use_errno=True)
with open(at(other)) as file:
    for name, flags in (b"", 0), (b"", 0x1000), (b"mine", 1):
        print(libc.fchownat(file.fileno(), name, 11, 12, flags) and errno.errorcode[ctypes.get_errno()])
print(owned(other), asked(os.chown, "none", 1, 1), asked(os.fchown, 99, 1, 1), asked(os.chown, "mine/a", 1, 1))
# Somebody who is not root, and what they make.
for name, mode in (("written", 0o6777), ("emptied", 0o2666), ("opened", 0o6666), ("kept", 0o6777), ("closed", 0o644),
                   ("copied", 0o6777), ("spliced", 0o6777)):
    os.chmod(at(made(name, 0)), mode)
with open(at("kept"), "w") as file:
    file.write("by root")
os.chmod(at("group"), 0o2777)
os.chmod(at(""), 0o777)
os.chown(at(mine), 1000, 1001)
os.setgroups([])
os.setresgid(1001, 1001, 1001)
os.setresuid(1000, 1000, 1000)
os.mkdir(at("group/inner"), 0o700)
print(owned(made("plain", 0o600)), owned(made("group/file", 0o2770)), owned("group/inner"))
print(asked(os.chown, mine, 1000, 1001), asked(os.chown, mine, 1000, 6), asked(os.chown, mine, 1, -1),
      asked(os.chown, other, -1, 12), asked(os.chown, other, -1, -1), asked(os.chmod, other, 0o600),
      asked(os.chmod, mine, 0o2600), asked(os.utime, mine, (5, 5)), asked(os.utime, other, (5, 5)))
os.chmod(at("group/file"), 0o2770)
print(owned(mine), owned("group/file"))
# What a file loses when somebody writes it, and who may give it the present time.
with open(at("written"), "r+") as file:
    print(owned("written")[2], file.write("x"), file.flush(), owned("written")[2])
os.truncate(at("emptied"), 0)
open(at("opened"), "w").close()
print(owned("emptied")[2], owned("opened")[2], owned("kept")[2])
# copy_file_range and splice write a file as write does.
with open(at("kept"), "rb") as source, open(at("copied"), "r+b") as copied:
    os.copy_file_range(source.fileno(), copied.fileno(), 7)
reader, writer = os.pipe()
os.write(writer, b"x")
with open(at("spliced"), "r+b") as spliced:
    os.splice(reader, spliced.fileno(), 1)
print(owned("copied")[2], owned("spliced")[2])
print(asked(os.utime, "opened"), asked(os.utime, "closed"), asked(os.utime, "opened", (1, 1)))
os.umask(0o077)
print(owned(made("group/masked", 0o2770)))
"""
# What Linux 6 prints for it on ext4.
OWNERS_PRINT = """\
(305419896, 70000, '0o666') (8, 9, '0o666') (3, 4, '0o666')
(0, 0, '0o755')
(0, 0, '0o2644')
(5, 6, '0o6755')
ENOENT
0
EINVAL
(11, 12, '0o666') ENOENT EBADF ENOTDIR
(1000, 1001, '0o600') (1000, 6, '0o770') (1000, 6, '0o2700')
None EPERM EPERM EPERM None EPERM None None EPERM
(1000, 1001, '0o2600') (1000, 6, '0o770')
0o6777 1 None 0o777
0o666 0o666 0o6777
0o777 0o777
None EACCES EPERM
(1000, 6, '0o700')
"""


def owners():
    """chown in its forms, who may, and whose a new file is."""
    directory = os.path.join(TMP, "owners")
    os.mkdir(directory)
    result = subprocess.run([sys.executable, "-B", "-c", OWNERS, directory],
                            stdout=subprocess.PIPE, text=True, check=True)
    assert result.stdout == OWNERS_PRINT, result.stdout


WORKING = r"""
import ctypes, errno, os, subprocess, sys, threading

def asked(call, *arguments):
    try:
        return call(*arguments)
    except OSError as error:
        return errno.errorcode[error.errno]

top = sys.argv[1]
def here():
    path = asked(os.getcwd)
    return path[len(top):] or "." if path.startswith(top) else path

os.makedirs(top + "/one/two")
os.chdir(top)
with open("one/file", "w") as file:
    file.write("found")
os.chdir("one/../one/./two/")
print(here(), sorted(os.listdir("../")), open("../file").read(), os.path.samefile(".", top + "/one/two"))
os.chdir("..")
os.mkdir("three")
os.rename("file", "three/moved")
with open("near", "w") as file:
    file.write("here")
print(here(), sorted(os.listdir(".")), open("three/moved").read(), os.access("three/moved", os.R_OK))
print(asked(os.chdir, "none"), asked(os.chdir, "near"), asked(os.chdir, ""), asked(os.chdir, "near/x"),
      asked(os.fchdir, 99), asked(os.chdir, "x" * 300), here())
directory = os.open("three", os.O_RDONLY | os.O_DIRECTORY)
with open("near") as file:
    print(asked(os.fchdir, file.fileno()), asked(os.fchdir, directory), here())
# A thread's is its process's, and a child has its own, which execve keeps.
thread = threading.Thread(target=os.chdir, args=("..",))
thread.start()
thread.join()
print(here())
with open("script", "w") as file:
    file.write("#!/bin/sh\npwd\ncd three && pwd && cat moved\n")
os.chmod("script", 0o755)
for command in ["./script"], ["three/../script"], ["/bin/sh", "./script"]:
    result = subprocess.run(command, stdout=subprocess.PIPE, text=True, check=True)
    print(result.stdout.replace(top, "").split())
result = subprocess.run(["/bin/sh", "-c", "pwd"], cwd="three", stdout=subprocess.PIPE, text=True, check=True)
print(result.stdout.replace(top, "").strip())
# The root has its own name everywhere, and the other calls start here too.
os.truncate("script", 0)
print(os.path.samefile("/", "//."), os.path.samefile("/", "."), os.listdir("/") == os.listdir("."),
      os.path.getsize(top + "/one/script"), os.statvfs("script").f_bsize == os.statvfs(top).f_bsize,
      asked(os.truncate, "none", 0), asked(os.statvfs, "none"))
for root in "/", "//", "/.":
    os.chdir(root)
    print(os.getcwd(), end=" ")
    os.chdir(top + "/one")
print()
# A directory that is renamed, and one that is gone, whose inode another one gets.
os.chdir("three")
os.rename("../three", "../four")
print(here())
os.unlink("moved")
os.rmdir(top + "/one/four")
os.mkdir(top + "/five")
print(here(), asked(os.stat, "x"), asked(os.listdir, "x"), asked(os.mkdir, "x"), asked(open, "x", "w"))
os.chdir("/")
print(os.getcwd())
os.chdir(top + "/five")
print(here(), os.listdir("."))
os.mkdir("gone")
directory = os.open("gone", os.O_RDONLY | os.O_DIRECTORY)
os.rmdir("gone")
os.fchdir(directory)
print(here())
# An empty path with AT_EMPTY_PATH names the working directory itself.
os.chdir(top + "/five")
libc = ctypes.CDLL(None, use_errno=True)
print(libc.utimensat(-100, b"", (ctypes.c_long * 4)(7, 0, 7, 0), 0x1000), int(os.stat(".").st_mtime))
"""
# What Linux 6 prints for it on ext4.
WORKING_PRINT = """\
/one/two ['file', 'two'] found True
/one ['near', 'three', 'two'] found True
ENOENT ENOTDIR ENOENT ENOTDIR EBADF ENAMETOOLONG /one
ENOTDIR None /one/three
/one
['/one', '/one/three', 'found']
['/one', '/one/three', 'found']
['/one', '/one/three', 'found']
/one/three
True False False 0 True ENOENT ENOENT
/ / / 
/one/four
ENOENT ENOENT ENOENT ENOENT ENOENT
/
/five []
ENOENT
0 7
"""


def working_directory():
    """chdir, fchdir and getcwd, whose they are, and a directory that is renamed or gone."""
    directory = os.path.join(TMP, "working")
    os.mkdir(directory)
    result = subprocess.run([sys.executable, "-B", "-c", WORKING, directory],
                            stdout=subprocess.PIPE, text=True, check=True)
    assert result.stdout == WORKING_PRINT, result.stdout




LINKS = '''\
import ctypes, errno, os, sys

os.chdir("/")
def at(name):
    return os.path.join(sys.argv[1], name)

def asked(call, *names, **options):
    try:
        return call(*(at(name) for name in names), **options)
    except OSError as error:
        return errno.errorcode[error.errno]

def made(target, name):
    try:
        os.symlink(target, at(name))
        return os.readlink(at(name)) == target, os.lstat(at(name)).st_size
    except OSError as error:
        return errno.errorcode[error.errno]

def links(*names):
    return [os.lstat(at(name)).st_nlink for name in names]

os.mkdir(at("d"))
with open(at("file"), "w") as file:
    file.write("text")
# In the inode, in a block, and the targets that are none.
print(made("file", "near"), made("x" * 59, "a59"), made("x" * 60, "a60"), made("./" * 509 + "file", "long"),
      made("", "none"), made("file", "near"), made("file", "no/near"), made("file", "slash/"), made("file", "d/"))
print(open(at("near")).read(), open(at("long")).read(), asked(os.stat, "a59"), asked(os.stat, "a60"))
print(made("../file", "d/up"), open(at("d/up")).read(), made(at("d"), "way")[0], sorted(os.listdir(at("way"))),
      open(at("way/up")).read(), os.path.realpath(at("way/up")) == os.path.realpath(at("file")))
print(made("round", "around"), made("around", "round"), asked(os.stat, "round"), asked(os.listdir, "round/x"))
# One file with several names, and a symlink with two.
print(asked(os.link, "file", "d/file"), links("file", "d/file", "d"), os.path.samefile(at("file"), at("d/file")))
print(asked(os.link, "near", "itself", follow_symlinks=False), os.readlink(at("itself")), links("near", "file"))
print(asked(os.link, "file", "near"), asked(os.link, "none", "x"), asked(os.link, "d", "x"),
      asked(os.link, "file", "x/"), asked(os.link, "file", "no/x"), asked(os.link, "file", "file/x"))
libc = ctypes.CDLL(None, use_errno=True)
def linkat(fd, old, new, flags):
    if libc.linkat(fd, old, -100, at(new).encode(), flags) == 0: return 0
    return errno.errorcode[ctypes.get_errno()]
print(linkat(-100, at("near").encode(), "followed", 0x400), links("near", "file"), open(at("followed")).read())
pipe = os.pipe()
print(linkat(pipe[0], b"", "x", 0x1000), linkat(pipe[0], b"", "file", 0x1000), linkat(-100, b"", "x", 0x1000),
      linkat(-100, b"", "no/x", 0x1000), linkat(os.open(at("d"), os.O_RDONLY), b"", "file", 0x1000))
# A slash asks for a directory, and a name has 255 bytes, in a target too.
print(asked(os.unlink, "near/"), asked(os.unlink, "way/"), asked(os.unlink, "d/"), asked(os.unlink, "none/"),
      asked(os.rename, "way/", "x"), asked(os.rename, "file", "x/"), asked(os.rename, "none/", "x"),
      made("y" * 256, "wide"), asked(os.stat, "wide"), asked(os.unlink, "wide"))
with open(at("file")) as file:
    print(linkat(file.fileno(), b"", "held", 0x1000), linkat(file.fileno(), b"", "x", 0),
          linkat(-100, at("file").encode(), "x", 2), linkat(99, b"", "x", 0x1000))
    for name in "file", "d/file", "followed", "held":
        os.unlink(at(name))
    print(os.fstat(file.fileno()).st_nlink, linkat(file.fileno(), b"", "x", 0x1000), file.read())
# Renamed, renamed over, and gone.
with open(at("file"), "w") as file:
    file.write("new")
os.rename(at("near"), at("nearer"))
os.replace(at("file"), at("a60"))
os.replace(at("long"), at("itself"))
print(os.readlink(at("nearer")), open(at("a60")).read(), len(os.readlink(at("itself"))), asked(os.rmdir, "way"))
for name in "nearer", "a59", "a60", "itself", "way", "round", "around", "d/up":
    os.unlink(at(name))
os.rmdir(at("d"))
print(os.listdir(sys.argv[1]))
'''
# What host Linux prints for it, as root.
LINKS_PRINT = '''\
(True, 4) (True, 59) (True, 60) (True, 1022) ENOENT EEXIST ENOENT ENOENT EEXIST
text text ENOENT ENOENT
(True, 7) text True ['up'] text True
(True, 5) (True, 6) ELOOP ELOOP
None [2, 2, 2] True
None file [2, 2]
EEXIST ENOENT EPERM ENOENT ENOENT ENOTDIR
0 [2, 3] text
EXDEV EEXIST EPERM ENOENT EEXIST
ENOTDIR ENOTDIR EISDIR ENOENT ENOTDIR ENOTDIR ENOENT (True, 256) ENAMETOOLONG None
0 ENOENT EINVAL EBADF
0 ENOENT text
file new 1022 ENOTDIR
[]
'''


def links():
    """Symlinks and hard links: what they answer, and what is left."""
    directory = os.path.join(TMP, "links")
    os.mkdir(directory)
    result = subprocess.run([sys.executable, "-B", "-c", LINKS, directory],
                            stdout=subprocess.PIPE, text=True, check=True)
    assert result.stdout == LINKS_PRINT, result.stdout




def refused(call, *arguments):
    try:
        call(*arguments)
    except OSError as error:
        return errno.errorcode[error.errno]
    return None


def copy_ranges():
    """copy_file_range at the files' positions and at others, and what it refuses."""
    data = bytes(i * 7 & 0xFF for i in range(10_000))
    path = pathlib.Path(TMP, "ranges")
    path.write_bytes(data)
    with open(path, "r+b", 0) as one, open(f"{path}2", "w+b", 0) as two:
        source, target = one.fileno(), two.fileno()
        assert os.copy_file_range(source, target, 3000) == 3000
        assert (one.tell(), two.tell()) == (3000, 3000)
        assert os.copy_file_range(source, target, 1 << 20, offset_src=5000, offset_dst=3001) == 5000
        assert (one.tell(), two.tell()) == (3000, 3000)
        assert os.copy_file_range(source, target, 10, offset_src=10_000) == 0
        two.seek(0)
        assert two.read() == data[:3000] + b"\0" + data[5000:]
        # Two ranges of one file, apart and not.
        assert os.copy_file_range(source, source, 100, offset_src=0, offset_dst=100) == 100
        assert path.read_bytes() == data[:100] * 2 + data[200:]
        # Onto its own end, where what it writes is not read again.
        assert os.copy_file_range(source, source, 1 << 20, offset_src=0, offset_dst=10_000) == 10_000
        assert path.read_bytes() == (data[:100] * 2 + data[200:]) * 2
        path.write_bytes(path.read_bytes()[:10_000])
        for arguments, wanted in (
                ((source, source, 100, 0, 99), "EINVAL"), ((source, source, 9_000, 5_000, 0), None),
                ((source, source, 100, 10_000, 9_999), None), ((source, 99, 1), "EBADF"),
                ((99, target, 1), "EBADF"),
                ((source, target, 0), None), ((source, target, 1, -1), "EOVERFLOW"),
                ((source, target, 1, -5), "EINVAL")):
            assert refused(os.copy_file_range, *arguments) == wanted, (arguments, wanted)
        read_only, directory = os.open(path, os.O_RDONLY), os.open(TMP, os.O_RDONLY)
        into, output = os.pipe()
        try:
            assert refused(os.copy_file_range, source, read_only, 1) == "EBADF"
            assert refused(os.copy_file_range, directory, target, 1) == "EISDIR"
            assert refused(os.copy_file_range, source, output, 0) == "EINVAL"
        finally:
            os.close(into)
            os.close(output)
            os.close(read_only)
            os.close(directory)


def splices():
    """splice from a file to a pipe and back, when it waits, and what it refuses."""
    data = bytes(i * 7 & 0xFF for i in range(10_000))
    path = pathlib.Path(TMP, "spliced")
    path.write_bytes(data)
    output, into = os.pipe()
    with open(path, "rb", 0) as one, open(f"{path}2", "w+b", 0) as two:
        source, target = one.fileno(), two.fileno()
        assert os.splice(source, into, 3000) == 3000 and one.tell() == 3000
        assert os.splice(source, into, 1 << 20, offset_src=9_000) == 1000 and one.tell() == 3000
        assert os.splice(source, into, 5, offset_src=10_000) == 0
        assert os.splice(output, target, 1000) == 1000 and two.tell() == 1000
        assert os.splice(output, target, 1 << 20, offset_dst=1001) == 3000 and two.tell() == 1000
        two.seek(0)
        assert two.read() == data[:1000] + b"\0" + data[1000:3000] + data[9_000:]
        late = threading.Timer(0.1, os.write, (into, b"late"))
        late.start()
        assert os.splice(output, target, 100, offset_dst=0) == 4
        late.join()
        for arguments, wanted in (
                ((output, target, 1, None, None, os.SPLICE_F_NONBLOCK), "EAGAIN"),
                ((source, target, 1), "EINVAL"), ((source, into, 1, None, 0), "ESPIPE"),
                ((output, target, 1, 0), "ESPIPE"), ((into, target, 1), "EBADF"),
                ((source, output, 1), "EBADF"), ((output, source, 1), "EBADF"), ((99, target, 1), "EBADF"),
                ((99, target, 0), None), ((source, into, 1, -1), "EINVAL"),
                ((source, into, 5, (1 << 63) - 1), "EINVAL"),
                ((source, into, 1, None, None, 16), "EINVAL")):
            assert refused(os.splice, *arguments) == wanted, (arguments, wanted)
        # A pipe's worth, and not more, goes into an empty pipe.
        os.pwrite(target, bytes(100_000), 0)
        size = fcntl.fcntl(into, fcntl.F_GETPIPE_SZ)
        assert os.splice(target, into, 1 << 20, offset_src=0) == size
        assert refused(os.splice, target, into, 1, 0, None, os.SPLICE_F_NONBLOCK) == "EAGAIN"
        assert os.splice(output, target, 1 << 20, offset_dst=0) == size
        os.close(into)
        assert os.splice(output, target, 1) == 0
        os.close(output)
        output, into = os.pipe()
        os.close(output)
        assert refused(os.splice, source, into, 1) == "EPIPE"
        os.close(into)


def child():
    result = subprocess.run(["/bin/sh", "-c", "read a; echo $a $B; exit 3"], input=b"in\n",
                            capture_output=True, env={"B": "x" * 40000}, check=False)
    assert (result.returncode, result.stdout) == (3, b"in " + b"x" * 40000 + b"\n")


def no_child():
    """waitpid says so, also about the child that was waited for last."""
    try:
        os.waitpid(1, 0)
    except ChildProcessError:
        pass
    else:
        raise AssertionError("waitpid of a process that is no child returned")
    child = subprocess.Popen([sys.executable, "-S", "-c", ""])
    os.waitpid(child.pid, 0)
    assert child.poll() is not None, "poll waits for a child that is gone"


def broken_pipe():
    reader, writer = os.pipe()
    os.close(reader)
    try:
        os.write(writer, b"x")
    except BrokenPipeError:
        os.close(writer)
        return
    raise AssertionError("a write to a pipe with no reader returned")


def threads():
    with ThreadPoolExecutor(8) as pool:
        assert list(pool.map(lambda x: x * x, range(200))) == [x * x for x in range(200)]
    barrier, ids = threading.Barrier(6), set()

    def member():
        barrier.wait()
        ids.add(threading.get_native_id())
        barrier.wait()
    group = [threading.Thread(target=member) for _ in range(6)]
    for thread in group:
        thread.start()
    for thread in group:
        thread.join()
    assert len(ids) == 6
    assert threading.Lock().acquire()
    assert not threading.Event().wait(0.02)


def thread_probe():
    """The kernel's own probe of threads (#2621), here with a CPU for each."""
    told = subprocess.run(["/canary/thread-probe"], capture_output=True, check=False)
    assert told.returncode == 0 and told.stdout.startswith(b"userspace threads: "), told


def thread_children():
    def run(number):
        return subprocess.run(["/bin/echo", str(number)], capture_output=True, check=True).stdout
    with ThreadPoolExecutor(2) as pool:
        assert list(pool.map(run, range(4))) == [b"%d\n" % number for number in range(4)]


def signals():
    ran = []
    signal.signal(signal.SIGUSR1, lambda *_: ran.append(threading.get_ident()))
    thread = threading.Thread(target=time.sleep, args=(0.2,))
    thread.start()
    signal.pthread_kill(thread.ident, signal.SIGUSR1)
    thread.join()
    assert ran == [threading.main_thread().ident]


def database():
    with sqlite3.connect(os.path.join(TMP, "canary.db")) as connection:
        connection.execute("create table t (a integer)")
        connection.executemany("insert into t values (?)", ((n,) for n in range(100)))
    connection.close()
    with sqlite3.connect(os.path.join(TMP, "canary.db")) as connection:
        assert connection.execute("select sum(a) from t").fetchone() == (4950,)
    connection.close()


def file_locks():
    for lock in (fcntl.lockf, fcntl.flock):
        count_with(lock)


def count_with(lock):
    path = os.path.join(TMP, "count")
    pathlib.Path(path).write_text("0")

    def add():
        with open(path, "r+", encoding="ascii") as file:
            for _ in range(10):
                lock(file, fcntl.LOCK_EX)
                value = int(os.pread(file.fileno(), 9, 0))
                os.sched_yield()
                os.pwrite(file.fileno(), str(value + 1).encode(), 0)
                lock(file, fcntl.LOCK_UN)
    children = []
    for _ in range(3):
        child_pid = os.fork()
        if child_pid == 0:
            add()
            os._exit(0)
        children.append(child_pid)
    assert [os.waitpid(pid, 0)[1] for pid in children] == [0, 0, 0]
    assert pathlib.Path(path).read_text() == "30"


def growing_memory():
    data = bytearray(b"ab" * 100000)
    for _ in range(20):
        data += b"x" * 100000
    child_pid = os.fork()
    if child_pid == 0:
        data += b"y" * 3000000
        os._exit(data[:2] != b"ab" or data.count(b"x") != 2000000)
    assert os.waitpid(child_pid, 0)[1] == 0
    assert (data[:2], len(data), data.count(b"y")) == (b"ab", 2200000, 0)


def cpu_clocks():
    """A thread's CPU clock stands still while it waits, and the process's counts its threads."""
    def spin():
        end = time.thread_time() + 0.3
        while time.thread_time() < end:
            pass

    def other_thread():
        thread = threading.Thread(target=spin)
        thread.start()
        thread.join()
    process_start = time.process_time()
    for wait in (functools.partial(time.sleep, 0.3), other_thread):
        # While a busy host runs something else, the guest counts that time for
        # the thread that it was running (#3002): one look can say too much.
        looks = []
        while not looks or looks[-1] >= 0.2 and len(looks) < 8:
            start = time.thread_time()
            wait()
            looks.append(time.thread_time() - start)
        assert looks[-1] < 0.2, (wait, looks)
    spent = time.process_time() - process_start
    assert spent >= 0.3, spent
    own = time.clock_gettime(time.pthread_getcpuclockid(threading.get_ident()))
    assert own > 0, own


def all_threads_drop_root():
    # Before every check that starts a thread: under qemu-aarch64 user mode, the
    # reference, a thread of a fork's child may hang once its parent had one.
    child_pid = os.fork()
    if child_pid == 0:
        seen, ready, dropped = [], threading.Event(), threading.Event()

        def look():
            ready.set()
            dropped.wait()
            seen.append(os.getresuid())
        thread = threading.Thread(target=look)
        thread.start()
        ready.wait()
        os.setgid(3)
        os.setuid(1)
        dropped.set()
        thread.join()
        os._exit(seen != [(1, 1, 1)] or os.getresuid() != (1, 1, 1) or os.getgid() != 3)
    assert os.waitpid(child_pid, 0)[1] == 0


def cancelled_thread():
    libc = ctypes.CDLL(None)
    handle, result = ctypes.c_ulong(), ctypes.c_long()
    pause = ctypes.cast(libc.pause, ctypes.c_void_p)
    assert libc.pthread_create(ctypes.byref(handle), None, pause, None) == 0
    time.sleep(0.1)
    assert libc.pthread_cancel(handle) == 0
    assert libc.pthread_join(handle, ctypes.byref(result)) == 0
    assert result.value == -1


def nonblocking():
    reader, writer = os.pipe()
    os.set_blocking(reader, False)
    os.set_blocking(writer, False)
    for call in (lambda: os.read(reader, 1), lambda: [os.write(writer, bytes(4096)) for _ in range(99)]):
        try:
            call()
        except BlockingIOError:
            continue
        raise AssertionError("a call that has to wait returned")
    os.close(reader)
    os.close(writer)
    with socket.create_server(("", 28377)) as server:
        server.settimeout(0.05)
        try:
            server.accept()
        except TimeoutError:
            return
    raise AssertionError("accept with no client returned")


def long_pipe():
    data = bytes(range(256)) * 1200
    assert subprocess.run(["/bin/cat"], input=data, capture_output=True, check=True).stdout == data
    reader, writer = os.pipe()
    sizes, parts = [], []
    thread = threading.Thread(target=lambda: sizes.append(os.write(writer, data)))
    thread.start()
    while sum(map(len, parts)) < len(data):
        parts.append(os.read(reader, 9999))
    thread.join()
    os.close(reader)
    os.close(writer)
    assert (sizes, b"".join(parts)) == ([len(data)], data)


def free_port():
    with socket.create_server(("127.0.0.1", 0)) as server:
        host, port = server.getsockname()
        assert (host, port > 1023) == ("127.0.0.1", True)
        assert server.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) == 1
        try:
            socket.create_server(("127.0.0.1", port))
        except OSError as error:
            assert error.errno == errno.EADDRINUSE
            return
    raise AssertionError("two servers have one port")


def loopback():
    """Both ends in one process, with more than the connection holds."""
    assert socket.gethostbyname("localhost") == "127.0.0.1"
    data = bytes(i * 7 & 0xFF for i in range(1 << 20))
    with socket.create_server(("127.0.0.1", 0)) as server:
        port = server.getsockname()[1]

        def echo():
            peer, _ = server.accept()
            with peer:
                while piece := peer.recv(65536):
                    peer.sendall(piece)

        with ThreadPoolExecutor(2) as pool, socket.create_connection(("127.0.0.1", port)) as client:
            answer = pool.submit(echo)
            sent = pool.submit(lambda: (client.sendall(data), client.shutdown(socket.SHUT_WR)))
            got = bytearray()
            while piece := client.recv(65536):
                got += piece
            sent.result()
            answer.result()
        assert got == data
    try:
        socket.create_connection(("127.0.0.1", port), timeout=5)
    except ConnectionRefusedError:
        return
    raise AssertionError("a connect to a closed port returned")


def connection_ends():
    """Resets, a full window's end and the use of the same port again."""
    def client(port, own=0):
        end = socket.socket()
        end.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        end.settimeout(30)
        end.bind(("127.0.0.1", own))
        end.connect(("127.0.0.1", port))
        return end

    with socket.create_server(("127.0.0.1", 0)) as server, ThreadPoolExecutor(1) as pool:
        server.settimeout(30)
        port = server.getsockname()[1]
        # A write that a reset cuts short says how much went, and the next one why.
        ours, (theirs, _) = client(port), server.accept()
        ours.settimeout(None)
        sent = pool.submit(ours.send, bytes(20 << 20))
        time.sleep(0.3)
        theirs.close()
        assert 0 < sent.result() < 20 << 20
        try:
            ours.send(b"x")
        except ConnectionResetError:
            pass
        else:
            raise AssertionError("the reset was lost")
        ours.close()
        # An end behind a window's worth of bytes closes nothing for the answer.
        ours, (theirs, _) = client(port), server.accept()
        with ours, theirs:
            ours.sendall(bytes(65535))
            ours.shutdown(socket.SHUT_WR)
            answered = pool.submit(theirs.sendall, bytes(300000))
            assert len(ours.makefile("rb").read(300000)) == 300000
            answered.result()
            assert len(theirs.makefile("rb").read()) == 65535
        # The server still has a connection that was reset, and later one in TIME_WAIT.
        ours, (theirs, _) = client(port), server.accept()
        theirs.send(b"unread")
        own = ours.getsockname()[1]
        time.sleep(0.1)
        ours.close()
        with client(port, own) as again, server.accept()[0] as peer:
            peer.shutdown(socket.SHUT_WR)
            assert again.recv(1) == b""
        theirs.close()
        time.sleep(0.1)
        began = time.monotonic()
        with client(port, own), server.accept()[0]:
            assert time.monotonic() - began < 0.8, "the port was not free at once"


def web_server():
    """http.server, asked by urllib from three threads at once."""
    pathlib.Path(TMP, "page.txt").write_text("page\n" * 20000)

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args):
            super().__init__(*args, directory=TMP)

        def log_message(self, *args):
            pass

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        serving = threading.Thread(target=server.serve_forever)
        serving.start()
        url = f"http://127.0.0.1:{server.server_port}/page.txt"
        try:
            with ThreadPoolExecutor(3) as pool:
                for body in pool.map(lambda _: urllib.request.urlopen(url, timeout=60).read(), range(6)):
                    assert body == b"page\n" * 20000
        finally:
            server.shutdown()
            serving.join()


def host_page():
    """A file of this image comes from a server on the host, where another port refuses."""
    page, refused = sys.argv[1:]
    with urllib.request.urlopen(page, timeout=60) as answer:
        body = answer.read()
    wanted = pathlib.Path(urllib.parse.urlsplit(page).path).read_bytes()
    assert body == wanted, (len(body), len(wanted))
    try:
        urllib.request.urlopen(refused, timeout=60)
    except urllib.error.URLError as error:
        assert isinstance(error.reason, ConnectionRefusedError), error
        return
    raise AssertionError("a connect to a closed port outside returned")


def socket_pair():
    """Two threads, one end each, with more than a pipe holds."""
    data = bytes(i * 7 & 0xFF for i in range(300_000))
    ours, theirs = socket.socketpair()
    assert ours.family == socket.AF_UNIX and ours.getsockname() == ours.getpeername() == ""
    with ours, theirs, ThreadPoolExecutor(1) as pool:
        sent = pool.submit(lambda: (theirs.sendall(data), theirs.shutdown(socket.SHUT_WR)))
        with ours.makefile("rb") as stream:
            assert stream.read() == data
        sent.result()
        ours.sendall(b"answer")
        assert theirs.recv(64) == b"answer"
        ours.close()
        assert theirs.recv(64) == b""
    # A write that the other end's close cuts short says how much went, without SIGPIPE.
    ours, theirs = socket.socketpair()
    child = os.fork()
    if child == 0:
        theirs.close()
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
        os._exit(0 if 0 < os.write(ours.fileno(), bytes(4 << 20)) < 4 << 20 else 1)
    ours.close()
    time.sleep(0.3)
    theirs.close()
    assert os.waitstatus_to_exitcode(os.waitpid(child, 0)[1]) == 0


def messages():
    """Several buffers in one call, a look ahead, and a read of a whole message."""
    listener = socket.create_server(("127.0.0.1", 0))
    client = socket.create_connection(listener.getsockname())
    server, _ = listener.accept()
    listener.close()
    for one, other in (socket.socketpair(), (client, server)):
        with one, other, ThreadPoolExecutor(1) as pool:
            assert one.sendmsg([b"head ", b"", b"body"]) == 9
            assert other.recv(4, socket.MSG_PEEK) == b"head"
            head, body = bytearray(5), bytearray(64)
            assert other.recvmsg_into([head, body], 64) == (9, [], 0, None)
            assert head == b"head " and body[:4] == b"body"
            whole = pool.submit(other.recv, 150_000, socket.MSG_WAITALL)
            for part in range(3):
                one.sendall(bytes([part]) * 50_000)
            assert whole.result() == b"".join(bytes([part]) * 50_000 for part in range(3))
            one.sendall(b"last")
            assert other.recvfrom(64) == (b"last", None)


def unix_sockets():
    """AF_UNIX: a server with a path, asked from three threads, by asyncio and with files."""
    path = os.path.join(TMP, "server.sock")

    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            for line in self.rfile:
                self.wfile.write(line.upper())

    def ask(name):
        with socket.socket(socket.AF_UNIX) as client:
            client.connect(path)
            assert client.getpeername() == path
            client.sendall(f"{name}\n".encode() * 50)
            client.shutdown(socket.SHUT_WR)
            with client.makefile("rb") as answers:
                return answers.read() == f"{name}\n".upper().encode() * 50

    with socketserver.ThreadingUnixStreamServer(path, Handler) as server:
        serving = threading.Thread(target=server.serve_forever)
        serving.start()
        try:
            with ThreadPoolExecutor(3) as pool:
                assert all(pool.map(ask, "abcdefghi"))
        finally:
            server.shutdown()
            serving.join()
    assert stat.S_ISSOCK(os.stat(path).st_mode)
    with socket.socket(socket.AF_UNIX) as one:
        for call, name, wanted in (
                (one.connect, path, "ECONNREFUSED"), (one.connect, f"{path}/a", "ENOTDIR"),
                (one.bind, f"{path}/a", "ENOTDIR"), (one.bind, path, "EADDRINUSE"),
                (one.bind, "/", "EADDRINUSE"), (one.bind, f"{path}2", None),
                (one.bind, path, "EADDRINUSE"), (one.bind, f"{path}3", "EINVAL")):
            assert refused(call, name) == wanted, (call, name, wanted)
    assert not os.path.exists(f"{path}3")
    os.unlink(f"{path}2")
    os.unlink(path)

    # A name without a slash in front is looked up from the working directory.
    before = os.getcwd()
    os.chdir(TMP)
    try:
        for name in "near.sock", "./near.sock":
            with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as client:
                listener.bind(name)
                listener.listen()
                client.connect(name)
                assert client.getpeername() == name
            assert stat.S_ISSOCK(os.stat(f"{TMP}/near.sock").st_mode)
            os.unlink(name)
    finally:
        os.chdir(before)

    async def over_asyncio():
        async def serve(reader, writer):
            writer.write(await reader.readline())
            writer.close()
        async with await asyncio.start_unix_server(serve, path):
            reader, writer = await asyncio.open_unix_connection(path)
            writer.write(b"through asyncio\n")
            answer = await reader.read()
            writer.close()
            return answer
    assert asyncio.run(asyncio.wait_for(over_asyncio(), 60)) == b"through asyncio\n"

    # A name that is no file, and files that outlive their sender.
    with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as client:
        listener.bind("\0canary")
        listener.listen()
        client.connect("\0canary")
        server, _ = listener.accept()
        with server:
            ends = [os.pipe() for _ in range(20)]
            socket.send_fds(client, [b"twenty"], [read for read, _ in ends])
            for read, _ in ends:
                os.close(read)
            # MSG_PEEK gives files of its own, and leaves the others there.
            data, controls, _, _ = server.recvmsg(64, socket.CMSG_LEN(80), socket.MSG_PEEK)
            (level, kind, numbers), = controls
            assert (data, level, kind) == (b"twenty", socket.SOL_SOCKET, socket.SCM_RIGHTS)
            assert len(numbers) == 80
            for file in memoryview(numbers).cast("i"):
                os.close(file)
            data, files, flags, _ = socket.recv_fds(server, 64, 20)
            assert data == b"twenty" and len(files) == 20 and flags == 0
            for number, (_, write) in enumerate(ends):
                os.write(write, bytes([number]))
                os.close(write)
            assert [os.read(file, 9) for file in files] == [bytes([number]) for number in range(20)]
            for file in files:
                os.close(file)
            listener.close()
            assert refused(client.connect, "\0canary") == "ECONNREFUSED"
            # Linux's SCM_MAX_FD.
            assert refused(socket.send_fds, client, [b"many"], [0] * 254) == "EINVAL"


PROCESSES = """
import multiprocessing, os, socket

def serve(pipe, listener):
    client, _ = listener.accept()
    client.sendall(b"from the child")
    client.close()
    pipe.send((os.getppid(), pipe.recv() * 2))

if __name__ == "__main__":
    assert multiprocessing.get_start_method() == "forkserver"
    with socket.create_server(("127.0.0.1", 0)) as listener:
        for round in range(2):
            ours, theirs = multiprocessing.Pipe()
            process = multiprocessing.Process(target=serve, args=(theirs, listener))
            process.start()
            theirs.close()
            with socket.create_connection(listener.getsockname()) as client:
                assert client.recv(64, socket.MSG_WAITALL) == b"from the child"
            ours.send("ab")
            parent, answer = ours.recv()
            process.join()
            # The server of the forks is the parent.
            assert answer == "abab" and parent != os.getpid() and process.exitcode == 0
"""


def processes():
    """multiprocessing as it starts by default: a fork server, which gets files by AF_UNIX."""
    program = pathlib.Path(TMP, "processes.py")
    program.write_text(PROCESSES)
    done = subprocess.run([sys.executable, program], capture_output=True, text=True, timeout=300)
    assert done.returncode == 0 and done.stderr == "", done.stderr


def event_loop():
    """asyncio: a server and its clients, a timer, a thread and a child."""
    async def serve(reader, writer):
        async for line in reader:
            writer.write(line.upper())
            await writer.drain()
        writer.close()

    async def ask(port, name):
        reader, writer = await asyncio.open_connection("127.0.0.1", port)
        answers = []
        for number in range(5):
            writer.write(f"{name} {number}\n".encode())
            answers.append(await reader.readline())
        writer.close()
        await writer.wait_closed()
        return answers == [f"{name.upper()} {number}\n".encode() for number in range(5)]

    async def child():
        process = await asyncio.create_subprocess_exec(
            "/bin/cat", stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        output, _ = await process.communicate(b"through a child")
        return output == b"through a child" and process.returncode == 0

    async def everything():
        async with await asyncio.start_server(serve, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            return await asyncio.gather(
                ask(port, "one"), ask(port, "two"), ask(port, "three"), child(),
                asyncio.to_thread(lambda: threading.current_thread() is not threading.main_thread()),
                asyncio.sleep(0.05, True))

    answers = asyncio.run(asyncio.wait_for(everything(), 60))
    assert all(answers), answers


def events():
    """eventfd, timerfd and pidfd, alone and in an epoll instance."""
    count = os.eventfd(3)
    assert select.select([count], [count], [], 0) == ([count], [count], [])
    assert os.eventfd_read(count) == 3
    reader = threading.Thread(target=lambda: os.eventfd_write(count, os.eventfd_read(count) + 1))
    reader.start()
    os.eventfd_write(count, 5)
    reader.join()
    assert os.eventfd_read(count) == 6
    steps = os.eventfd(2, os.EFD_SEMAPHORE | os.EFD_NONBLOCK)
    assert [os.eventfd_read(steps), os.eventfd_read(steps)] == [1, 1]
    try:
        os.eventfd_read(steps)
        raise AssertionError("an empty eventfd was read")
    except BlockingIOError:
        pass

    timer = os.timerfd_create(time.CLOCK_MONOTONIC)
    os.timerfd_settime(timer, initial=0.05, interval=0.02)
    before = time.monotonic()
    first = int.from_bytes(os.read(timer, 8), sys.byteorder)
    assert first >= 1 and time.monotonic() - before > 0.03
    time.sleep(0.1)
    assert int.from_bytes(os.read(timer, 8), sys.byteorder) >= 4
    left, interval = os.timerfd_gettime(timer)
    assert 0 <= left <= 0.02 and interval == 0.02
    os.timerfd_settime(timer, initial=0.05)

    child_pid = os.fork()
    if child_pid == 0:
        time.sleep(0.2)
        os._exit(7)
    process = os.pidfd_open(child_pid)
    with select.epoll() as poll:
        for fd in (steps, timer, process):
            poll.register(fd, select.EPOLLIN)
        assert poll.poll(5) == [(timer, select.EPOLLIN)]
        poll.unregister(timer)
        assert poll.poll(5) == [(process, select.EPOLLIN)]
    assert os.waitid(os.P_PIDFD, process, os.WEXITED).si_status == 7
    try:
        signal.pidfd_send_signal(process, 0)
        raise AssertionError("a process that is gone took a signal")
    except ProcessLookupError:
        pass
    for fd in (count, steps, timer, process):
        os.close(fd)


def closed_by_another_thread():
    """A blocked read keeps the file it began with, whatever becomes of the number."""
    def blocked(work):
        answer = pool.submit(work)
        time.sleep(0.2)
        return answer

    with ThreadPoolExecutor(1) as pool:
        for pair in (os.pipe, lambda: tuple(end.detach() for end in socket.socketpair())):
            reader, writer = pair()
            answer = blocked(lambda: os.read(reader, 10))
            os.close(reader)
            other = os.open("/dev/null", os.O_RDONLY)
            assert other == reader
            os.write(writer, b"x")
            assert answer.result() == b"x"
            os.close(other)
            os.close(writer)
        with socket.create_server(("127.0.0.1", 0)) as server:
            address = server.getsockname()
            answer = blocked(lambda number=server.fileno(): socket.socket(fileno=os.dup(number)).accept())
            client = socket.create_connection(address)
            peer, _ = answer.result()
            number = peer.detach()
            answer = blocked(lambda: os.read(number, 10))
            os.close(number)
            client.sendall(b"y")
            assert answer.result() == b"y"
            # The read was the last to hold it.
            assert client.recv(10) == b""
            client.close()


def wait_and_keep():
    """waitid says how a child ended, and with WNOWAIT leaves it to be asked again."""
    def refused(*asked):
        try:
            os.waitid(*asked)
        except ChildProcessError:
            return True
        return False

    keep = os.WEXITED | os.WNOWAIT
    assert refused(os.P_ALL, 0, os.WEXITED | os.WNOHANG)
    for end, code, status in ((lambda: os._exit(3), os.CLD_EXITED, 3),
                              (lambda: os.kill(os.getpid(), signal.SIGKILL), os.CLD_KILLED, 9)):
        child = os.fork()
        if child == 0:
            time.sleep(0.2)
            end()
        assert os.waitid(os.P_PID, child, keep | os.WNOHANG) is None
        for asked in ((os.P_PID, child, keep), (os.P_ALL, 0, keep), (os.P_PID, child, os.WEXITED)):
            answer = os.waitid(*asked)
            assert (answer.si_pid, answer.si_code, answer.si_status) == (child, code, status), answer
        assert refused(os.P_PID, child, os.WEXITED)


def exec_from_thread():
    """A program that a thread execs has the process's pid and parent, whatever main does."""
    def program():
        try:
            os.execv("/no/such/program", ["none"])
        except FileNotFoundError:
            pass
        # The new program has this thread's mask, not main's.
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
        os.execv("/bin/sh", ["sh", "-c", "kill $$; echo $$ $PPID; exit 7"])

    for main_thread in (lambda: time.sleep(60), lambda: ctypes.CDLL(None).pthread_exit(None),
                        lambda: os.read(os.pipe()[0], 1)):
        reader, writer = os.pipe()
        child = os.fork()
        if child == 0:
            os.dup2(writer, 1)
            for _ in range(2):
                threading.Thread(target=time.sleep, args=(60,)).start()
            threading.Thread(target=program).start()
            main_thread()
            os._exit(1)
        os.close(writer)
        with open(reader, encoding="ascii") as told:
            output = told.read()
        status = os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])
        assert (output, status) == (f"{child} {os.getpid()}\n", 7), (output, status, child)


def thread_count():
    """/proc/self/stat says how many threads there are, by which os.fork warns."""
    def threads():
        with open("/proc/self/stat", encoding="ascii") as stat:
            return int(stat.read().rpartition(")")[2].split()[17])

    before = threads()
    done = threading.Event()
    helpers = [threading.Thread(target=done.wait) for _ in range(3)]
    for helper in helpers:
        helper.start()
    during = threads()
    done.set()
    for helper in helpers:
        helper.join()
    assert during == before + 3, (before, during)


def pipe_size():
    """A pipe has 64 KiB of room, or as many pages as F_SETPIPE_SZ says."""
    reader, writer = os.pipe()
    sizes = (fcntl.fcntl(writer, fcntl.F_GETPIPE_SZ), fcntl.fcntl(reader, fcntl.F_SETPIPE_SZ, 5000),
             fcntl.fcntl(writer, fcntl.F_GETPIPE_SZ))
    os.set_blocking(writer, False)
    room = os.write(writer, bytes(65536))
    # What is in it does not fit in one page.
    try:
        fcntl.fcntl(writer, fcntl.F_SETPIPE_SZ, 4096)
    except OSError as error:
        sizes += (error.errno,)
    os.close(reader)
    os.close(writer)
    assert (sizes, room) == ((65536, 8192, 8192, errno.EBUSY), 8192), (sizes, room)


def cpu_timers():
    """A timer of the CPU time that the process uses, not of the time that passes."""
    hits = []
    for timer, number in ((signal.ITIMER_VIRTUAL, signal.SIGVTALRM),
                          (signal.ITIMER_PROF, signal.SIGPROF)):
        before = signal.signal(number, lambda got, frame: hits.append(got))
        assert signal.setitimer(timer, 0.05, 0.05) == (0.0, 0.0)
        left, interval = signal.getitimer(timer)
        assert 0 < left < 1 and interval == 0.05, (left, interval)
        end = time.monotonic() + 30
        while hits.count(number) < 2:
            assert time.monotonic() < end, hits
            sum(range(1000))
        assert signal.setitimer(timer, 0)[1] == 0.05
        assert signal.getitimer(timer) == (0.0, 0.0)
        signal.signal(number, before)


def awaited_signals():
    """sigwaitinfo says who sent it, and an open /proc/<pid> is a pidfd to send one with."""
    wanted = {signal.SIGUSR1}
    before = signal.pthread_sigmask(signal.SIG_BLOCK, wanted)
    os.kill(os.getpid(), signal.SIGUSR1)
    info = signal.sigwaitinfo(wanted)
    assert (info.si_signo, info.si_pid, info.si_code) == (signal.SIGUSR1, os.getpid(), 0), info
    assert signal.sigtimedwait(wanted, 0) is None
    place = os.open(f"/proc/{os.getpid()}", os.O_DIRECTORY)
    signal.pidfd_send_signal(place, signal.SIGUSR1)
    os.close(place)
    assert signal.sigtimedwait(wanted, 5).si_signo == signal.SIGUSR1
    signal.pthread_sigmask(signal.SIG_SETMASK, before)


def lowered_limit():
    """A child has the descriptors above a limit that was lowered after they were opened."""
    limits = resource.getrlimit(resource.RLIMIT_NOFILE)
    reader, writer = os.pipe()
    high = fcntl.fcntl(writer, fcntl.F_DUPFD, 40)
    resource.setrlimit(resource.RLIMIT_NOFILE, (20, limits[1]))
    try:
        child = os.fork()
        if child == 0:
            os.write(high, b"%d" % resource.getrlimit(resource.RLIMIT_NOFILE)[0])
            os._exit(0)
    finally:
        resource.setrlimit(resource.RLIMIT_NOFILE, limits)
    status = os.waitpid(child, 0)[1]
    for descriptor in (writer, high):
        os.close(descriptor)
    with open(reader, "rb") as told:
        assert (told.read(), status) == (b"20", 0), status


def own_descriptors():
    """/proc/self/fd lists what is open, by which subprocess closes it, whatever the limit is."""
    def is_open(number):
        try:
            os.fstat(number)
        except OSError:
            return False
        return True

    def listed():
        # The listing has the descriptor that it is read by, which is closed now.
        return {int(name) for name in os.listdir("/proc/self/fd") if is_open(int(name))}

    before = listed()
    limits = resource.getrlimit(resource.RLIMIT_NOFILE)
    reader = os.open("/etc/passwd", os.O_RDONLY)
    high = fcntl.fcntl(reader, fcntl.F_DUPFD, 50)
    os.set_inheritable(high, True)
    assert listed() == before | {reader, high}, (listed(), before)
    resource.setrlimit(resource.RLIMIT_NOFILE, (20, limits[1]))
    try:
        told = subprocess.run([sys.executable, "-S", "-c", f"import os; os.fstat({high})"],
                              stderr=subprocess.PIPE, check=False)
    finally:
        resource.setrlimit(resource.RLIMIT_NOFILE, limits)
    assert b"Bad file descriptor" in told.stderr, told
    for descriptor in (reader, high):
        os.close(descriptor)
    assert listed() == before, (listed(), before)


def terminal():
    """A program on a pseudo terminal of its own: its window, ^C, and its end."""
    # The ^C can come while the program is still in print, which a handler must
    # not enter again: it writes by itself.
    program = """import os, signal, sys, time
def told(number, frame):
    os.write(1, b"signal %d\\n" % number)
    sys.exit(3)
signal.signal(signal.SIGINT, told)
print(os.ttyname(0), *os.get_terminal_size(), input(), flush=True)
time.sleep(60)"""
    child, master = pty.fork()
    if child == 0:
        termios.tcsetwinsize(0, (30, 90))
        os.execv(sys.executable, [sys.executable, "-c", program])
    name = os.ptsname(master)
    os.write(master, b"lin\x7fne\n")
    shown = b""
    while b"line\r\n" not in shown.partition(b"\n")[2]:
        shown += os.read(master, 100)
    os.write(master, b"\x03")
    # What is left, and then EIO: the program has gone.
    try:
        while True:
            shown += os.read(master, 100)
    except OSError as error:
        assert error.errno == errno.EIO, error
    os.close(master)
    status = os.waitstatus_to_exitcode(os.waitpid(child, 0)[1])
    wanted = f"lin\b \bne\r\n{name} 90 30 line\r\n^Csignal 2\r\n".encode()
    assert (shown, status) == (wanted, 3), (shown, status)
    # Two reads take what one write put there, whatever their sizes are. The slave
    # keeps its name when the master is gone and another terminal is made.
    master, slave = pty.openpty()
    data = bytes(ord("a") + i % 26 for i in range(900))
    os.write(slave, data)
    assert os.read(master, 300) + os.read(master, 700) == data
    name = os.ttyname(slave)
    os.close(master)
    others = pty.openpty()
    assert os.ttyname(others[1]) != name
    for descriptor in (slave, *others):
        os.close(descriptor)


def randomness():
    assert len(os.urandom(64)) == 64 and os.urandom(16) != os.urandom(16)


CHECKS = (files, owners, working_directory, links, map_file, copy_ranges, splices, child, no_child, broken_pipe, all_threads_drop_root,
          exec_from_thread, threads, thread_probe, thread_children, signals,
          database, file_locks, growing_memory, cpu_clocks, cancelled_thread,
          nonblocking, long_pipe, free_port, loopback, connection_ends,
          web_server, socket_pair, messages, unix_sockets, processes, wait_and_keep, event_loop,
          events, closed_by_another_thread, thread_count, pipe_size,
          lowered_limit, own_descriptors, cpu_timers, awaited_signals,
          terminal, randomness)

# What qemu-aarch64 user mode cannot judge (#3001): an execve there looks for
# the program on the host, which for processes is another Python, and
# /proc/self/stat counts no thread.
NOT_IN_USER_MODE = (thread_probe, processes, thread_count)


def main():
    failed = 0
    checks = CHECKS + (host_page,) if sys.argv[1:] else CHECKS
    if "CPYTHON_CANARY_USER_MODE" in os.environ:
        print("left out under user mode:", *(check.__name__ for check in NOT_IN_USER_MODE))
        checks = tuple(check for check in checks if check not in NOT_IN_USER_MODE)
    for check in checks:
        started = time.monotonic()
        try:
            check()
            print(f"{check.__name__}: ok, {time.monotonic() - started:.1f} s", flush=True)
        except Exception as error:
            failed += 1
            print(f"{check.__name__}: FAILED {type(error).__name__}: {error}", flush=True)
    shutil.rmtree(TMP)
    print(f"checks: {len(checks) - failed} of {len(checks)} ok")
    return failed != 0


if __name__ == "__main__":
    sys.exit(main())
