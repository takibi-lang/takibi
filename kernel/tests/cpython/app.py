"""L2 of GitHub issue #1711: the app script ten times in a row, then a wheel.

scripts/run_cpython_canary.py runs this after checks.py, but not under --gate,
since it takes more than half as long as all of those checks (#2383). It prints
a line for each run, and the last line is the verdict.
"""

import hashlib
import http.server
import json
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import threading
import urllib.request
import zipfile

RUNS = 10


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"path": self.path}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


def app(directory, run):
    """A server in a thread, three requests, a database, a shell and a digest."""
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        address = f"http://127.0.0.1:{server.server_port}"
        paths = []
        for page in range(3):
            with urllib.request.urlopen(f"{address}/{run}/{page}", timeout=60) as answer:
                paths.append(json.load(answer)["path"])
        server.shutdown()
    with sqlite3.connect(directory / "app.db") as database:
        database.execute("create table if not exists pages (path text)")
        database.executemany("insert into pages values (?)", [(path,) for path in paths])
    database.close()
    shell = subprocess.run(["/bin/sh", "-c", "cat; exit 3"], input=json.dumps(paths).encode(),
                           stdout=subprocess.PIPE, check=False)
    assert shell.returncode == 3, shell
    with sqlite3.connect(directory / "app.db") as database:
        stored = [path for path, in database.execute("select path from pages order by rowid")]
    database.close()
    assert len(stored) == 3 * (run + 1)
    wanted = json.dumps([f"/{run}/{page}" for page in range(3)]).encode()
    assert hashlib.sha256(json.dumps(stored[-3:]).encode()).digest() == \
        hashlib.sha256(shell.stdout).digest() == hashlib.sha256(wanted).digest()


def wheel(directory):
    """pip installs a local wheel, which then imports."""
    path = directory / "canary_wheel-1.0-py3-none-any.whl"
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("canary_wheel.py", "ANSWER = 42\n")
        information = "canary_wheel-1.0.dist-info"
        archive.writestr(f"{information}/METADATA",
                         "Metadata-Version: 2.1\nName: canary-wheel\nVersion: 1.0\n")
        archive.writestr(f"{information}/WHEEL",
                         "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
        archive.writestr(f"{information}/RECORD", "")
    target = directory / "installed"
    subprocess.run([sys.executable, "-m", "pip", "install", "--no-index", "--no-color",
                    "--root-user-action", "ignore", "--target", target, path], check=True)
    answer = subprocess.run([sys.executable, "-c", "import canary_wheel; print(canary_wheel.ANSWER)"],
                            env={"PYTHONPATH": str(target)}, stdout=subprocess.PIPE, check=True)
    assert answer.stdout == b"42\n", answer


def main():
    with tempfile.TemporaryDirectory(prefix="canary-app-") as name:
        directory = pathlib.Path(name)
        for run in range(RUNS):
            app(directory, run)
            print(f"app: run {run + 1} ok", flush=True)
        wheel(directory)
    print(f"app: {RUNS} of {RUNS} runs, and the wheel imports")


if __name__ == "__main__":
    main()
