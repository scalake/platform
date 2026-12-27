"""Asks the same of S3 again, and counts what the server is asked for."""

import json
import re
import subprocess
import sys
import tempfile
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pyarrow as pa
import pyarrow.compute
import pyarrow.csv
import pyarrow.parquet

APP = Path(__file__).parent.parent
sys.path.insert(0, str(APP.parent.parent / "packages/storage/tests"))
from s3_server import NAME, Handler, s3  # noqa: E402

EXE = APP / "zig-out/bin/scalake"
QUERIES = {
    "all": "select count(*), sum(id), max(note), sum(amount) from {t}",
    "a few rows": "select * from {t} where id between 40000 and 40010 order by id",
    "a column": "select sum(amount) from {t}",
}


def table(add):
    n = 200_000
    return pa.table({"id": range(n), "amount": [i * 7919 % 10007 + add for i in range(n)], "note": [f"{i * 7919 % 100003:06}" for i in range(n)]})


def put(client, add):
    """The bytes of all versions have the same lengths"""
    out = pa.BufferOutputStream()
    pa.parquet.write_table(table(add), out, compression="none", use_dictionary=False, write_page_index=True, write_statistics=["id"], row_group_size=50_000)
    client.put_object(Bucket="scalake", Key="a.parquet", Body=out.getvalue().to_pybytes())
    out = pa.BufferOutputStream()
    pa.csv.write_csv(table(add), out)
    client.put_object(Bucket="scalake", Key="a.csv", Body=out.getvalue().to_pybytes())
    return client.head_object(Bucket="scalake", Key="a.parquet")["ContentLength"]


def expected(add):
    t = table(add)
    amount = pa.compute.sum(t["amount"]).as_py()
    return {
        "all": [f"{len(t)},{pa.compute.sum(t['id']).as_py()},{pa.compute.max(t['note']).as_py()},{amount}"],
        "a few rows": [",".join(map(str, r.values())) for r in t.slice(40000, 11).to_pylist()],
        "a column": [str(amount)],
    }


def main():
    is_fake = NAME != "MinIO"
    with tempfile.TemporaryDirectory() as folder, s3() as (client, environ):
        environ = {k: v for k, v in environ.items() if not k.startswith("SCALAKE_CACHE")}

        def run(query, *options):
            Handler.sent.clear()
            p = subprocess.run([EXE, "sql", "--format", "csv", *options, query], capture_output=True, text=True, env=environ)
            assert p.returncode == 0, (query, p.stderr)
            return p.stdout.splitlines()[1:], Counter(Handler.sent)

        size = put(client, 100)
        for kind in ("parquet", "csv"):
            for threads in ("1", "4"):
                for name, query in QUERIES.items():
                    kept = ("--threads", threads, "--cache-dir", f"{folder}/{kind}{threads}{name}")
                    query, rows = query.format(t=f"'s3://scalake/a.{kind}'"), expected(100)[name]
                    cold, sent = run(query, *kept)
                    assert cold == rows and (not is_fake or sent.total() > 0), (kind, name, cold, sent)
                    # Another process, and one that has it only on disk
                    for more in ((), ("--cache-memory", "0")):
                        warm, sent = run(query, *kept, *more)
                        assert warm == rows, (kind, name, warm)
                        assert not is_fake or not sent, f"{kind}, {name}: a warm query was sent {sent}"
                    # Without a folder, twice in one process
                    once = run(query, "--threads", threads)[1]
                    _, twice = run(f"{query}; {query}", "--threads", threads)
                    none = run(f"{query}; {query}", "--threads", threads, "--cache-memory", "0")[1]
                    assert not is_fake or once.total() == twice.total() < none.total(), (once, twice, none)
        print("a warm query asks for no data, in the same process and in another", flush=True)

        text = "\n".join(run("explain analyze " + QUERIES["all"].format(t="'s3://scalake/a.parquet'"), "--cache-dir", f"{folder}/parquet4all")[0])
        read, cached = map(int, re.search(r"read (\d+) of \d+ bytes, (\d+) of them from the cache", text).groups())
        assert read == cached > 0, text

        # The same key and size, and all the caches of before
        for add in (200, 300):
            assert put(client, add) == size, "the test needs files of the same size"
            for kind in ("parquet", "csv"):
                for threads in ("1", "4"):
                    for name, query in QUERIES.items():
                        for _ in range(2):
                            got, _ = run(query.format(t=f"'s3://scalake/a.{kind}'"), "--threads", threads, "--cache-dir", f"{folder}/{kind}{threads}{name}")
                            assert got == expected(add)[name], f"stale: {kind}, {name}: {got}"
        print("a changed object is read again", flush=True)

        # Several processes in one folder that is too small for all
        small = Path(folder, "small")
        jobs = [(kind, name) for kind in ("parquet", "csv") for name in QUERIES] * 6
        with ThreadPoolExecutor(6) as pool:
            for (kind, name), (got, _) in zip(jobs, pool.map(lambda j: run(QUERIES[j[1]].format(t=f"'s3://scalake/a.{j[0]}'"), "--threads", "2", "--cache-dir", small, "--cache-size", "6MB"), jobs)):
                assert got == expected(300)[name], (kind, name, got)
        run(QUERIES["all"].format(t="'s3://scalake/a.csv'"), "--cache-dir", small, "--cache-size", "6MB")
        kept = sum(f.stat().st_size for f in small.rglob("*") if f.is_file())
        assert 0 < kept <= 6_000_000, kept
        assert all(f.stat().st_mode & 0o077 == 0 for f in small.rglob("*")), "others may read the cache"
        print(f"6 processes with one folder: {kept} bytes of 6,000,000 stay", flush=True)

        served(client, environ, folder, is_fake)


def served(client, environ, folder, is_fake):
    server = subprocess.Popen([EXE, "serve", "--port", "0"], stdout=subprocess.PIPE, text=True, cwd=folder, env=environ)
    try:
        url = re.search(r"http://\S+", server.stdout.readline())[0]
        token = json.load(urllib.request.urlopen(f"{url}/v1/local-session", timeout=10))["token"]

        def ask():
            Handler.sent.clear()
            query = QUERIES["all"].format(t="'s3://scalake/a.parquet'").encode()
            with urllib.request.urlopen(urllib.request.Request(f"{url}/v1/sql", query, {"Authorization": f"Bearer {token}"}), timeout=60) as answer:
                return answer.read(), Handler.sent.total()

        first, sent = ask()
        again, warm = ask()
        assert first == again and (not is_fake or warm == 0 < sent), (first, again, sent, warm)
        put(client, 400)
        changed, _ = ask()
        assert str(pa.compute.sum(table(400)["amount"]).as_py()).encode() in changed, changed
        print("the server keeps what it read, until it changes", flush=True)
    finally:
        server.terminate()
        server.wait()


main()
