"""What CPython does on the Takibi kernel today, checked in the guest (GitHub issue #1711).

scripts/run_cpython_canary.py runs this from the image of
scripts/cpython_canary_image.py, and under qemu-aarch64 user mode as the
reference. Each check prints one line, and the exit status is 0 only when all
of them passed. Work that the kernel does not serve yet is absent: it joins
with the change that makes it work.
"""

import asyncio
import ctypes
import errno
import fcntl
import glob
import http.server
import mmap
import os
import pathlib
import select
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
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


def loopback():
    """Both ends in one process, with more than the connection holds."""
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


def randomness():
    assert len(os.urandom(64)) == 64 and os.urandom(16) != os.urandom(16)


CHECKS = (files, map_file, child, no_child, broken_pipe, all_threads_drop_root,
          exec_from_thread, threads, thread_probe, thread_children, signals,
          database, file_locks, growing_memory, cpu_clocks, cancelled_thread,
          nonblocking, long_pipe, free_port, loopback, connection_ends,
          web_server, socket_pair, messages, wait_and_keep, event_loop,
          events, closed_by_another_thread, randomness)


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
