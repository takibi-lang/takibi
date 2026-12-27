"""What CPython does on the Takibi kernel today, checked in the guest (GitHub issue #1711).

scripts/run_cpython_canary.py runs this from the image of
scripts/cpython_canary_image.py, and under qemu-aarch64 user mode as the
reference. Each check prints one line, and the exit status is 0 only when all
of them passed. Work that the kernel does not serve yet (sockets, epoll) is
absent: it joins with the change that makes it work.
"""

import fcntl
import glob
import mmap
import os
import pathlib
import shutil
import signal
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


def randomness():
    assert len(os.urandom(64)) == 64 and os.urandom(16) != os.urandom(16)


CHECKS = (files, map_file, child, no_child, broken_pipe, threads, thread_children,
          signals, database, file_locks, randomness)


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
