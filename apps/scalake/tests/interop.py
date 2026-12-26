"""Uses `scalake sql` in a pseudo-terminal as a person would. pyte, a terminal
emulator, says what the screen shows, and DuckDB reads the exported files."""

import codecs
import fcntl
import os
import pty
import random
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

import duckdb
import pyte

EXE = str(Path(__file__).parents[1] / "zig-out/bin/scalake")
UP, LEFT, RIGHT, HOME, END = "\x1b[A", "\x1b[D", "\x1b[C", "\x1b[H", "\x1b[F"
CTRL_A, CTRL_C, CTRL_D, CTRL_K, CTRL_U, CTRL_W = "\x01", "\x03", "\x04", "\x0b", "\x15", "\x17"
# So slow that only a cancel ends it
SLOW = "select count(*) from range(100000000000) t(n) where n % 7 = 3;"


class Terminal:
    def __init__(self, folder, columns=80, lines=30):
        self.screen = pyte.HistoryScreen(columns, lines, history=1000)
        self.stream = pyte.Stream(self.screen)
        self.decoder = codecs.getincrementaldecoder("utf-8")()
        self.raw = b""
        environ = {"PATH": os.environ["PATH"], "HOME": str(folder), "TERM": "xterm-256color"}
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(folder)
            os.execve(EXE, [EXE, "sql"], environ)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", lines, columns, 0, 0))
        self.wait(lambda: self.ready())

    def read(self, seconds):
        if not select.select([self.fd], [], [], seconds)[0]:
            return False
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            return None
        self.raw += data
        self.stream.feed(self.decoder.decode(data))
        return True if data else None

    def lines(self):
        return [line.rstrip() for line in self.screen.display]

    def text(self):
        return "\n".join(self.lines()).rstrip()

    def ready(self):
        """An empty prompt, with the cursor behind it"""
        c = self.screen.cursor
        return self.lines()[c.y] == "scalake>" and c.x == 9

    def wait(self, condition, seconds=20):
        end = time.monotonic() + seconds
        while not condition():
            assert time.monotonic() < end, f"waited too long, the screen is:\n{self.text()}"
            assert self.read(0.05) is not None, f"the shell ended:\n{self.text()}"

    def send(self, keys):
        os.write(self.fd, keys.encode())

    def expect(self, keys, *texts):
        """Sends keys and waits until the screen shows the texts"""
        self.send(keys)
        self.wait(lambda: all(t in self.text() for t in texts))

    def run(self, keys, *texts):
        """Then the prompt is back, too"""
        self.send(CTRL_C + "\x0c")  # No text, and Ctrl+L clears the screen
        self.wait(lambda: self.text() == "scalake>")
        self.send(keys)
        self.wait(lambda: self.ready() and self.text() != "scalake>")
        for t in texts:
            assert t in self.text(), (t, self.text())
        return self.text()

    def end(self, keys):
        self.send(keys)
        while self.read(10):
            pass
        modes = termios.tcgetattr(self.fd)[3]
        assert modes & termios.ICANON and modes & termios.ECHO and modes & termios.ISIG, modes
        _, status = os.waitpid(self.pid, 0)
        os.close(self.fd)
        return os.waitstatus_to_exitcode(status)


def edit(t):
    t.run("select 1 + 1 as two;\r", " two", "   2", "(1 row, ")
    # A word in the middle, the start and the end
    t.run("select 10 as b;" + LEFT * 6 + "0" + HOME + RIGHT * 7 + "2" + END + "\r", " 2100")
    t.run("slect 5 as five;" + CTRL_A + RIGHT + "e" + END + "\r", " five")
    # Backspace, a word less, the rest of the line, the start of the line
    t.run("select 34\x7f\x7f42 wrong" + CTRL_W + "as x;\r", " 42")
    t.run("select 6 as y; more" + LEFT * 5 + CTRL_K + "\r", " y", " 6")
    t.run("nonsense" + CTRL_U + "select 8 as z;\r", " z", " 8")
    # Several lines, and back to the first
    t.expect("select 'a\r", "scalake> select 'a\n      ->")
    t.run("select 1 as a,\r2 as b\r;\r", " a │ b")
    t.run("select 7\ras c;" + UP + HOME + RIGHT * 7 + "7" + END + "\x1b[B" + END + "\r", " 77")
    # Characters of two cells and of none, longer than the screen is wide
    t.run("select '" + "日本" * 30 + "e\u0301x' as t;" + LEFT * 7 + "\x7fy" + END + "\r", "\u00e9y")  # pyte puts both into one
    text = t.run("select length('" + "ab" * 200 + "') as n;" + HOME + END + LEFT * 7 + RIGHT * 7 + "\r")
    assert " 400" in text, text
    # Pasted lines wait for Enter
    t.expect("\x1b[200~select 3 as p,\n  4 as q;\n\x1b[201~", "4 as q;")
    assert "(1 row" not in t.text()[t.text().rindex("scalake>") :]
    t.wait(lambda: t.read(0.1) is False)
    t.run("\x1b[200~select 3 as p,\r\t4 as q;\x1b[201~\r", " p │ q", " 3 │ 4")
    t.run("select 1 +;\r", "line 1, column 11", "^")
    t.run("select x from range(3) t(n);\r", "x")
    print("a query can be edited anywhere, over several lines, and pasted", flush=True)


def recall(t, folder):
    t.run("select 1 as first_one,\r 2 as b;\r")
    t.run(" select 'secret';\r", "secret")
    t.run(UP + "\r", "first_one │ b")
    t.run("select 55 as draft" + UP + "\x1b[B" + ";\r", " 55")
    assert t.end(CTRL_D) == 0
    kept = folder / ".local/state/scalake/history"
    assert kept.stat().st_mode & 0o777 == 0o600
    assert "secret" not in kept.read_text()
    again = Terminal(folder)
    again.run(UP + UP + "\r", "first_one │ b")
    print("history: queries come back whole, also in the next session", flush=True)
    return again


def complete(t, folder):
    (folder / "some folder").mkdir()
    (folder / "some folder" / "it's.csv").write_text("n\n5\n6\n")
    t.run("sel\t 1 as a;\r", "scalake> select 1 as a;")
    t.run("SEL\t 1 as a;\r", "scalake> SELECT 1 as a;")
    t.run("select sum(n) as total from 'so\tit\t;\r", "from 'some folder/it''s.csv';", " 11")
    t.expect("select date_\t\t", "date_trunc", "date_diff")
    t.run(".ex\t\r", ".export")
    print("completion: keywords, functions, commands and files", flush=True)


def cancel(t):
    t.send("\x0c" + SLOW + "\r")
    t.wait(lambda: "rows read" in t.text() and "Ctrl+C" in t.text())
    first = t.text()
    t.wait(lambda: "rows read" in t.text() and t.text() != first)
    start = time.monotonic()
    t.send(CTRL_C)
    t.wait(t.ready)
    seconds = time.monotonic() - start
    assert seconds < 1, seconds
    assert "Cancelled" in t.text() and "rows read" not in t.text(), t.text()
    t.run("select 9 as after;\r", " 9")
    print(f"Ctrl+C ends a query after {seconds * 1000:.0f} ms, and the shell goes on", flush=True)


def export(t, folder):
    query = """select n, n / 4 as part, 'row, ' || n || ' "x"' as t, case when n % 3 = 0 then null else n end as m,
        date '2026-01-01' + cast(n as integer) as d from range(50000) r(n)"""
    db = duckdb.connect()
    expected = db.sql(query).fetchall()
    for name in ["out.parquet", "out.csv", "out.json"]:
        t.run(f".export {name}\r", name)
        t.run(" ".join(query.split()) + ";\r", "50,000 rows", name)
        found = db.sql(f"select n, part, t, m, d from '{folder / name}'").fetchall()
        assert found == expected, (name, found[:3], expected[:3])
    # Only the one query
    t.run("select 12 as twelve;\r", " 12")
    # A cancelled export leaves the older file as it was, and nothing else
    before, names = (folder / "out.csv").read_bytes(), sorted(os.listdir(folder))
    t.run(".export out.csv\r")
    t.send("select n from range(100000000000) r(n);\r")
    t.wait(lambda: "rows read" in t.text())
    t.send(CTRL_C)
    t.wait(t.ready)
    assert (folder / "out.csv").read_bytes() == before and sorted(os.listdir(folder)) == names
    t.run(".export nowhere/x.csv\r")
    t.run("select 1 as a;\r", "nowhere/x.csv")
    t.run(".export x.xlsx\r", ".parquet")
    print("export: DuckDB reads the same 50,000 rows from Parquet, CSV and JSON", flush=True)


def shown(t, folder):
    t.run("select n from range(1000) r(n);\r", " 9", "More rows")
    # Wider than the screen
    text = t.run("select repeat('long ', 100) as a, 5 as b, repeat('w', 90) as c;\r", "…", " b ")
    assert max(map(len, text.split("\n")[1:])) <= 80
    (folder / "evil.csv").write_text("a\n\x1b[2J\x1b]0;title\x07x\u202ey\n")
    start = len(t.raw)
    t.run("select a from 'evil.csv';\r", "\\x1b[2J")
    t.run("select cast(a as integer) from 'evil.csv';\r", "\\x1b[2J")
    t.run(".format csv\r")
    t.run("select a from 'evil.csv';\r", "\\x1b[2J")
    t.run(".format table\r")
    assert b"\x1b]0" not in t.raw[start:] and "\u202e".encode() not in t.raw[start:]
    print("output: fits the screen, and the terminal gets no control characters from data", flush=True)


def draw(t):
    """Random edits: a model of the text says what each cell must show"""
    random.seed(19)
    t.send(CTRL_C + "\x0c")
    t.wait(lambda: t.text() == "scalake>")
    text, at = [], 0
    for step in range(400):
        keys = ""
        for _ in range(random.randint(1, 6)):
            kind = random.choices(["insert", "left", "right", "backspace", "home", "end"], [12, 5, 3, 3, 1, 1])[0]
            if kind == "insert":
                new = random.choices(["a", "b c", "日", "é", "🦆", "word " * 6], [5, 3, 3, 2, 2, 1])[0]
                text[at:at] = new
                at += len(new)
                keys += new
            elif kind == "left":
                at, keys = max(0, at - 1), keys + LEFT
            elif kind == "right":
                at, keys = min(len(text), at + 1), keys + RIGHT
            elif kind == "backspace":
                if at:
                    del text[at - 1]
                    at -= 1
                keys += "\x7f"
            else:
                at, keys = (0, keys + HOME) if kind == "home" else (len(text), keys + END)
        if len(text) > 900:
            text, at, keys = [], 0, keys + CTRL_A + CTRL_K
        rows, cells, cursor = [""], 0, None
        for i, c in enumerate(["scalake> ", *text, ""]):
            size = 2 if c in ("日", "🦆") else len(c)
            if cells + size > 80 or (i == len(text) + 1 and cells == 80):
                rows, cells = [*rows, ""], 0
            if i == at + 1:
                cursor = (len(rows) - 1, cells)
            rows[-1] += c
            cells += size
        rows = "\n".join(row.rstrip() for row in rows).rstrip()
        t.send(keys)
        t.wait(lambda: t.text() == rows and (t.screen.cursor.y, t.screen.cursor.x) == cursor, 5)
    print("400 random edits show as they should, cell by cell", flush=True)


def without_terminal(folder):
    def call(*args, **more):
        return subprocess.run([EXE, "sql", *args], cwd=folder, capture_output=True, text=True, timeout=60, **more)

    r = call("select 1 as a, 'x' as b")
    assert (r.returncode, r.stdout, r.stderr) == (0, "a,b\n1,x\n", ""), r
    r = call(input="select 1 as a; select 2 as b;")
    assert (r.returncode, r.stdout) == (0, "a\n1\nb\n2\n"), r
    r = call("--format", "json", "select 1 as a where false")
    assert (r.returncode, r.stdout) == (0, ""), r
    r = call("--format", "table", "select 1 as a where false")
    assert r.returncode == 0 and "(0 rows)" in r.stdout, r
    r = call("select 1 as a where false")
    assert (r.returncode, r.stdout) == (0, "a\n"), r
    r = call("-o", "o.parquet", "select n from range(10) r(n)")
    assert r.returncode == 0 and r.stdout == "", r
    assert duckdb.sql(f"select sum(n) from '{folder / 'o.parquet'}'").fetchall() == [(45,)]
    for args, code in [(["selec 1"], 1), (["select x"], 1), (["--what"], 2), (["-o"], 2), (["-o", "a.b", "select 1"], 2)]:
        r = call(*args)
        assert r.returncode == code and r.stdout == "" and r.stderr, (args, r)
    p = subprocess.Popen([EXE, "sql", SLOW], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    time.sleep(0.5)
    p.send_signal(signal.SIGINT)
    assert p.wait(5) == 130, p.returncode
    print("without a terminal: arguments, stdin, files and exit codes", flush=True)


def main():
    with tempfile.TemporaryDirectory() as f:
        folder = Path(f)
        without_terminal(folder)
        t = Terminal(folder)
        edit(t)
        t = recall(t, folder)
        complete(t, folder)
        cancel(t)
        export(t, folder)
        shown(t, folder)
        draw(t)
        assert t.end(CTRL_C + ".quit\r") == 0
        t = Terminal(folder)
        os.kill(t.pid, signal.SIGTERM)
        assert t.end("") == -signal.SIGTERM
    print("the scripted session is right", flush=True)


if __name__ == "__main__":
    sys.exit(main())
