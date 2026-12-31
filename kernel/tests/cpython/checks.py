"""What CPython does on the Takibi kernel today, checked in the guest (GitHub issue #1711).

scripts/run_cpython_canary.py runs this from the image of
scripts/cpython_canary_image.py, and under qemu-aarch64 user mode as the
reference. Each check prints one line, and the exit status is 0 only when all
of them passed. Work that the kernel does not serve yet (connect, epoll) is
absent: it joins with the change that makes it work.
"""

import ctypes
import errno
import fcntl
import glob
import mmap
import os
import pathlib
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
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


def child():
    result = subprocess.run(["/bin/sh", "-c", "read a; echo $a $B; exit 3"], input=b"in\n",
                            capture_output=True, env={"B": "x" * 40000}, check=False)
    assert (result.returncode, result.stdout) == (3, b"in " + b"x" * 40000 + b"\n")


def no_child():
    try:
        os.waitpid(1, 0)
    except ChildProcessError:
        return
    raise AssertionError("waitpid of a process that is no child returned")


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
    path = os.path.join(TMP, "count")
    pathlib.Path(path).write_text("0")

    def add():
        with open(path, "r+", encoding="ascii") as file:
            for _ in range(10):
                fcntl.lockf(file, fcntl.LOCK_EX)
                value = int(os.pread(file.fileno(), 9, 0))
                os.sched_yield()
                os.pwrite(file.fileno(), str(value + 1).encode(), 0)
                fcntl.lockf(file, fcntl.LOCK_UN)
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
    thread_start, process_start = time.thread_time(), time.process_time()
    time.sleep(0.3)
    assert time.thread_time() - thread_start < 0.2

    def spin():
        end = time.thread_time() + 0.3
        while time.thread_time() < end:
            pass
    main_start = time.thread_time()
    thread = threading.Thread(target=spin)
    thread.start()
    thread.join()
    assert time.thread_time() - main_start < 0.2
    assert time.process_time() - process_start >= 0.3
    assert time.clock_gettime(time.pthread_getcpuclockid(threading.get_ident())) > 0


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


def randomness():
    assert len(os.urandom(64)) == 64 and os.urandom(16) != os.urandom(16)


CHECKS = (files, map_file, child, no_child, broken_pipe, all_threads_drop_root, threads,
          thread_children, signals, database, file_locks, growing_memory, cpu_clocks,
          cancelled_thread, nonblocking, long_pipe, free_port, randomness)


def main():
    failed = 0
    for check in CHECKS:
        started = time.monotonic()
        try:
            check()
            print(f"{check.__name__}: ok, {time.monotonic() - started:.1f} s", flush=True)
        except Exception as error:
            failed += 1
            print(f"{check.__name__}: FAILED {type(error).__name__}: {error}", flush=True)
    shutil.rmtree(TMP)
    print(f"checks: {len(CHECKS) - failed} of {len(CHECKS)} ok")
    return failed != 0


if __name__ == "__main__":
    sys.exit(main())
