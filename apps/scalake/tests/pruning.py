"""Asks for a few rows of a large file on S3, and counts what is read: as EXPLAIN
ANALYZE reports it, and as the server saw it."""

import random
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import duckdb
import pyarrow as pa
import pyarrow.parquet

APP = Path(__file__).parent.parent
sys.path.insert(0, str(APP.parent.parent / "packages/storage/tests"))
from s3_server import NAME, Handler, s3  # noqa: E402

EXE = APP / "zig-out/bin/scalake"
ROWS = 1_000_000
QUERIES = {
    "a range": "select * from {t} where id between 123456 and 123999",
    "a range past the dictionaries": "select * from {t} where id between 900000 and 900499",
    "one value": "select note from {t} where id = 77",
    "a day": "select count(*), sum(amount) from {t} where day = date '2024-03-05'",
}


def write(path):
    rnd = random.Random(1)
    table = pa.table({
        "id": pa.array(range(ROWS)),
        "day": pa.array([19000 + i // 500 for i in range(ROWS)], pa.int32()).cast(pa.date32()),
        "amount": pa.array([rnd.randrange(10**9) for _ in range(ROWS)]),
        "note": pa.array([rnd.randbytes(20).hex() for _ in range(ROWS)]),
    })
    pa.parquet.write_table(table, path, write_page_index=True, data_page_size=20_000, write_batch_size=500)


def by_folder(client, run):
    """Files that their folders exclude must not be asked for"""
    for year in range(2020, 2025):
        for month in range(1, 5):
            buffer = pa.BufferOutputStream()
            pa.parquet.write_table(pa.table({"x": [year * 100 + month]}), buffer)
            client.put_object(Bucket="scalake", Key=f"t/year={year}/month={month}/a.parquet", Body=buffer.getvalue().to_pybytes())
    table = "from 's3://scalake/t/*/*/*.parquet'"
    first = "t/year=2020/month=1/a.parquet"  # it says which columns there are
    for condition, wanted in {
        "year = 2023 and month > 2": [(2023, 3), (2023, 4)],
        "year = 2022 and x % 2 = 0": [(2022, m) for m in range(1, 5)],
        "month = 4 and (year = 2020 or year > 2023)": [(2020, 4), (2024, 4)],
        "year is null": [],
    }.items():
        for threads in ("1", "4"):
            text, _ = run(f"explain analyze select x, month {table} where {condition}", "--threads", threads)
            assert f"skipped {20 - len(wanted)} of 20 files" in text, (condition, text)
            if NAME != "MinIO":
                assert set(Handler.sent) - {first} == {f"t/year={y}/month={m}/a.parquet" for y, m in wanted} - {first}, (condition, Handler.sent)
    print("only files in the right folders are read", flush=True)


def main():
    with tempfile.TemporaryDirectory() as folder, s3() as (client, environ):
        path = f"{folder}/big.parquet"
        write(path)
        size = Path(path).stat().st_size
        with open(path, "rb") as f:
            client.put_object(Bucket="scalake", Key="big.parquet", Body=f)

        def run(query, *options):
            Handler.sent.clear()
            # A cache would hide a part of what is asked for
            p = subprocess.run([EXE, "sql", "--cache-memory", "0", *options, query], capture_output=True, text=True, env=environ)
            assert p.returncode == 0, (query, p.stderr)
            return p.stdout, Handler.sent["big.parquet"]

        for name, query in QUERIES.items():
            for threads in ("1", "4"):
                on_s3 = query.format(t="'s3://scalake/big.parquet'")
                rows, _ = run(on_s3, "--threads", threads, "--format", "csv")
                expected = duckdb.sql(query.format(t=f"'{path}'")).fetchall()
                assert len(expected) > 0
                assert sorted(rows.splitlines()[1:]) == sorted(",".join(map(str, r)) for r in expected), name

                text, sent = run("explain analyze " + on_s3, "--threads", threads)
                read, of = map(int, re.search(r"read (\d+) of (\d+) bytes", text).groups())
                assert of == size, text
                print(f"{name}, {threads} threads: {read / size:.1%} of the file by our count, {sent / size:.1%} by that of the server", flush=True)
                assert read < size / 20, f"{name}: {read} of {size} bytes, says EXPLAIN ANALYZE"
                if NAME != "MinIO":
                    # The binder reads the footer for itself
                    assert read <= sent < size / 20, f"{name}: {sent} of {size} bytes, says the server, and {read} we"
        by_folder(client, run)
        # Nothing but the values themselves says where these rows are
        on_s3 = "select * from 's3://scalake/big.parquet' where amount between 500000000 and 500005000"
        column = sum(g.column(2).total_compressed_size for g in map(pa.parquet.ParquetFile(path).metadata.row_group, range(pa.parquet.ParquetFile(path).num_row_groups)))
        for threads in ("1", "4"):
            rows, _ = run(on_s3, "--threads", threads, "--format", "csv")
            expected = duckdb.sql(f"select * from '{path}' where amount between 500000000 and 500005000").fetchall()
            assert 0 < len(expected) < 20 and sorted(rows.splitlines()[1:]) == sorted(",".join(map(str, r)) for r in expected)
            text, sent = run("explain analyze " + on_s3, "--threads", threads)
            read = int(re.search(r"read (\d+) of", text)[1])
            print(f"{len(expected)} rows anywhere, {threads} threads: {read / size:.1%} of the file, and {column / size:.1%} is the column of the condition", flush=True)
            assert read < column + size / 10, text
        # Or the count means nothing
        text, sent = run("explain analyze select * from 's3://scalake/big.parquet'")
        assert int(re.search(r"read (\d+) of", text)[1]) > size * 0.95, text
        assert NAME == "MinIO" or sent > size * 0.95


main()
