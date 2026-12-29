"""Runs queries on files and compares the rows with DuckDB's.

Parts, all by default: random, prune, tpch, s3, cancel, groups, queries, clickbench, folders, joins. random-1 and random-2 are the
halves of random, for two machines, as prune-1 and prune-2 are of prune."""

import ctypes
import json
import math
import os
import random
import re
import sys
import tempfile
import threading
import time
import zlib
from collections import Counter
from decimal import Decimal
from pathlib import Path

import duckdb
import pyarrow as pa
import pyarrow.compute  # noqa: F401
import pyarrow.parquet  # noqa: F401

PACKAGE = Path(__file__).parent.parent
sys.path.insert(0, str(PACKAGE.parent / "storage/tests"))
import clickbench  # noqa: E402
from tpch_files import TABLES, on_files  # noqa: E402
from s3_server import NAME, s3 as s3_server  # noqa: E402

suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(PACKAGE / f"zig-out/lib/libinterop.{suffix}"))
lib.open.restype = ctypes.c_void_p
lib.files_skipped.restype = ctypes.c_uint64
lib.start.restype = lib.next.restype = ctypes.c_char_p


class Failed(Exception):
    pass


class Session:
    def __init__(self, environ={}):
        self.handle = ctypes.c_void_p(lib.open("\n".join(f"{k}={v}" for k, v in environ.items()).encode()))

    def batches(self, text, batch_rows=8192, memory_limit=0, threads=None):
        # The text decides, so that a failure happens again
        threads = threads or [1, 2, 3, 8][zlib.crc32(text.encode()) % 4]
        if error := lib.start(self.handle, text.encode(), ctypes.c_size_t(batch_rows), ctypes.c_size_t(memory_limit), ctypes.c_size_t(threads)):
            raise Failed(error.decode())
        try:
            while True:
                schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
                error = lib.next(self.handle, schema, array)
                if error == b"":
                    return
                if error:
                    raise Failed(error.decode())
                yield pa.RecordBatch._import_from_c(ctypes.addressof(array), ctypes.addressof(schema))
        finally:
            lib.finish(self.handle)

    def rows(self, text, batch_rows=8192, threads=None):
        return [tuple(row.values()) for batch in self.batches(text, batch_rows, threads=threads) for row in batch.to_pylist()]

    def optimize(self, on):
        lib.optimize(self.handle, ctypes.c_bool(on))

    def pruned(self):
        out = (ctypes.c_uint64 * 6)()
        lib.pruned(self.handle, out)
        return list(out)

    def files_skipped(self):
        return lib.files_skipped(self.handle)

    def cancel(self):
        lib.cancel(self.handle)


def duck():
    db = duckdb.connect()
    db.sql("set timezone = 'UTC'; set enable_progress_bar = false; set threads = 2")
    return db


# Random queries

TABLE = """create table t as select i::integer as i,
    case when random() < 0.9 then (random() * 200 - 100)::bigint end as n,
    case when random() < 0.9 then (random() * 1000)::decimal(9, 2) end as d,
    case when random() < 0.9 then round(random() * 8 - 4, 3)::double end as f,
    case when random() < 0.9 then ['', 'a', 'B,"c"', 'é' || chr(10) || 'x', 'a longer text ' || i][1 + (random() * 4)::int] end as s,
    case when random() < 0.9 then date '2020-02-27' + (random() * 900)::int end as day,
    case when random() < 0.9 then timestamp '2021-01-01' + to_microseconds((random() * 1e14)::bigint) end as ts,
    random() < 0.5 as b
from range({rows}) r(i)"""

VALUES = ["i", "n", "d", "f", "s", "day", "ts", "b", "i + n", "n * 2 - i", "d * 3", "f * f", "length(s)", "upper(s)", "extract(year from day)",
          "coalesce(n, i)", "case when b then n else -i end", "s || '!'", "day + 1", "n is null", "date_trunc('month', ts)", "abs(f)"]
KEYS = ["n", "s", "b", "day", "d", "i % 5", "extract(year from day)", "length(s)", "n is null", "f > 0"]
CONDITIONS = ["b", "not b", "n > {k}", "n between -{k} and {k}", "d < {k} * 5", "f >= 0", "s like '%a%'", "s = ''", "s is null", "n is not null",
              "day >= date '2021-01-01'", "extract(month from ts) = 3", "i % 7 = 3", "i < {k} * 30", "n in (1, 2, 3, {k})", "n > {k} or b", "10 // n > 0"]
TOTALS = ["count(*)", "count(n)", "count(s)", "sum(n)", "sum(i)", "sum(d)", "sum(f)", "sum(d * n)", "sum(case when b then 1 else 0 end)", "sum(n) + count(*)"]


def random_query(rnd):
    def condition():
        return rnd.choice(CONDITIONS).format(k=rnd.randint(1, 99))

    text = "from T"
    if rnd.random() < 0.8:
        text += " where " + " and ".join(condition() for _ in range(rnd.randint(1, 3)))
    if rnd.random() < 0.3:
        return f"select {', '.join(rnd.sample(TOTALS, rnd.randint(1, 4)))} {text}"
    if rnd.random() < 0.3:
        keys = rnd.sample(KEYS, rnd.randint(1, 3))
        return f"select {', '.join([*keys, *rnd.sample(TOTALS, rnd.randint(0, 3))])} {text} group by {', '.join(keys)}"
    text = f"select {', '.join(rnd.sample(VALUES, rnd.randint(1, 5)))} {text}"
    if rnd.random() < 0.2:
        text = f"select * from ({text} limit {rnd.randint(0, 3000)}) as q"
    if rnd.random() < 0.6:
        text += f" limit {rnd.choice([0, 1, 5, 100, 5000])}"
    if rnd.random() < 0.3:
        text += f" offset {rnd.choice([0, 1, 50, 3000])}"
    return text


def same(a, b):
    if isinstance(a, float) or isinstance(b, float):
        if a is None or b is None:
            return a is b
        return math.isclose(a, b, rel_tol=1e-9, abs_tol=1e-9)
    return a == b


def different_files():
    """Parquet files that do not go together, and a damaged one."""
    db, ours = duck(), Session()
    with tempfile.TemporaryDirectory() as folder:
        for name, query in {"a": "1 as x, 'a' as y", "b": "'b' as y, 2 as x", "c": "1 as x", "d": "1 as x, 2 as z", "e": "1.5 as x, 'a' as y"}.items():
            db.sql(f"copy (select {query}) to '{folder}/{name}.parquet'")
        data = Path(f"{folder}/a.parquet").read_bytes()
        # The order of the columns may differ
        assert ours.rows(f"select x, y from '{folder}/[ab].parquet'") == [(1, "a"), (2, "b")]
        for files, message in {
            "ac": "{}/c.parquet has 1 columns, but {}/a.parquet has 2",
            "ad": "{}/d.parquet has no column y, but {}/a.parquet has",
            "ae": "the column x has another type in {}/e.parquet than in {}/a.parquet",
        }.items():
            try:
                raise AssertionError(ours.rows(f"select * from '{folder}/[{files}].parquet'"))
            except Failed as e:
                assert str(e) == message.replace("{}", folder), e
        Path(f"{folder}/g.parquet").write_bytes(data[: len(data) // 2])
        try:
            raise AssertionError(ours.rows(f"select * from '{folder}/g.parquet'"))
        except Failed as e:
            assert "no Parquet file" in str(e), e
    print("files that do not go together are refused by name", flush=True)


def random_queries(seed, count=400):
    rnd = random.Random(seed)
    db, ours, counts = duck(), Session(), Counter()
    db.sql(f"select setseed({rnd.random()})")
    with tempfile.TemporaryDirectory() as folder:
        size = rnd.randint(1, 6000)
        db.sql(TABLE.format(rows=size))
        cuts = sorted(rnd.choices(range(size + 1), k=2))
        for kind, options in {
            "parquet": f"format parquet, row_group_size {rnd.choice([2048, 4096, 100000])}, compression {rnd.choice(['snappy', 'zstd', 'uncompressed'])}",
            "csv": "format csv, header",
            "json": "format json",
        }.items():
            for part, (a, b) in enumerate(zip([0, *cuts], [*cuts, size])):
                # Files without rows have no types in CSV and no columns in JSON
                if a < b or kind == "parquet":
                    db.sql(f"copy (select * from t where i >= {a} and i < {b} order by i) to '{folder}/{part}.{kind}' ({options})")
        # The types come from the first file, which may be small. Theirs are then set to ours.
        sources = {"parquet": f"read_parquet('{folder}/*.parquet')"}
        for kind in ["csv", "json"]:
            try:
                [batch] = ours.batches(f"select * from read_{kind}('{folder}/*.{kind}') limit 1")
                kinds = {f.name: duck_type(f.type) for f in batch.schema}
            except Failed as e:
                raise AssertionError(f"seed {seed}, {kind}: {e}")
            if kinds != WANTED[kind]:
                counts[f"{kind} with other types, as the first file is small"] += 1
                continue
            sources[kind] = f"read_{kind}('{folder}/*.{kind}')"
        for _ in range(count):
            text = random_query(rnd)
            kind = rnd.choice(list(sources))
            mine = text.replace("from T", f"from {sources[kind]}")
            batch_rows = rnd.choice([1, 7, 100, 2048, 8192])
            casts = ", ".join(f"{name}::{t} as {name}" for name, t in WANTED[kind].items())
            theirs = text.replace("from T", f"from (select {casts} from t)")
            try:
                expected = db.sql(theirs).fetchall()
            except duckdb.Error as e:
                expected = str(e)
            try:
                found = ours.rows(mine, batch_rows)
            except Failed as e:
                found = str(e)
            errors = [e for e in (expected, found) if isinstance(e, str)]
            # LIMIT and the order of the conditions decide which rows are divided
            if len(errors) == 1 and "10 // n" in text and "ivision by zero" in errors[0]:
                counts["only one divides by a zero"] += 1
                continue
            if errors:
                assert isinstance(expected, str) and isinstance(found, str), f"seed {seed}: {mine}\n{str(expected)[:300]}\n{str(found)[:300]}"
                counts["fail in both"] += 1
                continue
            assert len(expected) == len(found), f"seed {seed}: {mine}\n{len(expected)} rows, not {len(found)}"
            if " group by " in text:
                # Keys first, and those are unique
                expected.sort(key=repr)
                found.sort(key=repr)
            for a, b in zip(expected, found):
                assert all(map(same, a, b)), f"seed {seed}, batches of {batch_rows}: {mine}\n{a}\n{b}"
            counts[f"{kind} the same"] += 1
    return counts


# What the columns of a file are for us
WANTED = {"parquet": {"i": "integer", "n": "bigint", "d": "decimal(9,2)", "f": "double", "s": "varchar", "day": "date", "ts": "timestamp", "b": "boolean"}}
WANTED["csv"] = WANTED["parquet"] | {"i": "bigint", "d": "double"}
WANTED["json"] = WANTED["csv"]


def duck_type(t):
    return {"int64": "bigint", "double": "double", "string": "varchar", "large_string": "varchar", "string_view": "varchar", "bool": "boolean",
            "date32[day]": "date", "timestamp[us]": "timestamp"}.get(str(t), str(t))


# TPC-H

Q6 = """select sum(l_extendedprice * l_discount) as revenue from {}
where l_shipdate >= cast('1994-01-01' as date) and l_shipdate < cast('1995-01-01' as date)
  and l_discount between 0.05 and 0.07 and l_quantity < 24"""
# The published answer for one gigabyte
ANSWER = Decimal("123141078.2283")


Q1 = """select l_returnflag, l_linestatus, sum(l_quantity) as sum_qty, sum(l_extendedprice) as sum_base_price,
  sum(l_extendedprice * (1 - l_discount)) as sum_disc_price, sum(l_extendedprice * (1 - l_discount) * (1 + l_tax)) as sum_charge,
  avg(l_quantity) as avg_qty, avg(l_extendedprice) as avg_price, avg(l_discount) as avg_disc, count(*) as count_order
from {} where l_shipdate <= cast('1998-12-01' as date) - interval '90' day
group by l_returnflag, l_linestatus"""
# Published too, with two digits after the point. The averages as well.
Q1_ANSWER = [
    ("A", "F", "37734107.00", "56586554400.73", "53758257134.87", "55909065222.83", "25.52", "38273.13", "0.05", 1478493),
    ("N", "F", "991417.00", "1487504710.38", "1413082168.05", "1469649223.19", "25.52", "38284.47", "0.05", 38854),
    ("N", "O", "74476040.00", "111701729697.74", "106118230307.61", "110367043872.50", "25.50", "38249.12", "0.05", 2920374),
    ("R", "F", "37719753.00", "56568041380.90", "53741292684.60", "55889619119.83", "25.51", "38250.85", "0.05", 1478870),
]


def lineitem(folder):
    start, db = time.monotonic(), duck()
    db.sql("set threads = 4; install tpch; load tpch; call dbgen(sf = 1)")
    assert db.sql(Q6.format("lineitem")).fetchall() == [(ANSWER,)]
    db.sql(f"copy lineitem to '{folder}/lineitem.parquet' (format parquet)")
    # Only what the query needs, or the JSON has more than 2 GB
    for kind in ["csv, header", "json"]:
        db.sql(f"copy (select l_quantity, l_extendedprice, l_discount, l_tax, l_returnflag, l_linestatus, l_shipdate from lineitem) to '{folder}/lineitem.{kind.split(',')[0]}' (format {kind})")
    db.close()
    print(f"made the files in {time.monotonic() - start:.0f} s", flush=True)


def q6(session, path, name):
    start = time.monotonic()
    [[found]] = session.rows(Q6.format(f"'{path}'"))
    seconds = time.monotonic() - start
    assert found == ANSWER if isinstance(found, Decimal) else round(found, 4) == float(ANSWER), (name, found)
    print(f"TPC-H Q6 at scale 1 is right from {name}, {seconds:.2f} s", flush=True)


def q1(session, path, name):
    start = time.monotonic()
    # ORDER BY is for another wave
    found = sorted(session.rows(Q1.format(f"'{path}'")))
    seconds = time.monotonic() - start
    for row, right in zip(found, Q1_ANSWER, strict=True):
        # Decimals are exact. From CSV and JSON the numbers are DOUBLE.
        ok = [f"{a:.2f}" == b if isinstance(a, Decimal) else math.isclose(a, float(b), rel_tol=1e-9, abs_tol=0.0051) for a, b in zip(row[2:9], right[2:9])]
        assert all(ok) and row[:2] == right[:2] and row[9] == right[9], (name, row, right)
    print(f"TPC-H Q1 at scale 1 is right from {name}, {seconds:.2f} s", flush=True)


def tpch(folder):
    # Every digit, against DuckDB
    path = f"'{folder}/lineitem.parquet'"
    for mine, theirs in zip(sorted(Session().rows(Q1.format(path))), sorted(duck().sql(Q1.format(path)).fetchall()), strict=True):
        assert all(map(same, mine, theirs)), (mine, theirs)
    threads = [threading.Thread(target=run, args=(q1, Session(), f"{folder}/lineitem.{kind}", kind)) for kind in ["parquet", "csv", "json"]]
    join(threads)
    threads = [threading.Thread(target=run, args=(q6, Session(), f"{folder}/lineitem.{kind}", kind)) for kind in ["parquet", "csv", "json"]]
    join(threads)


def s3(folder):
    with s3_server() as (client, environ):
        with open(f"{folder}/lineitem.parquet", "rb") as f:
            client.put_object(Bucket="scalake", Key="tpch/lineitem.parquet", Body=f)
        client.put_object(Bucket="scalake", Key="small/1.csv", Body=b"x\n1\n")
        client.put_object(Bucket="scalake", Key="small/2.csv", Body=b"x\n2\n")
        session = Session({k: v for k, v in environ.items() if k.startswith("AWS_")})
        q6(session, "s3://scalake/tpch/lineitem.parquet", f"Parquet on {NAME}")
        assert session.rows("select x from 's3://scalake/small/*.csv'") == [(1,), (2,)]
        for text, message in {
            "select * from 's3://scalake/none.csv'": "s3://scalake/none.csv: there is no such file",
            "select * from 's3://scalake/none*.csv'": "no file is like 's3://scalake/none*.csv'",
        }.items():
            try:
                raise AssertionError(session.rows(text))
            except Failed as e:
                assert str(e) == message, e
        print(f"patterns and mistakes on {NAME} are as they should be", flush=True)


QUERIES = range(1, 23)


def queries(folder):
    db, session = duck(), Session()
    db.sql("set threads = 4; install tpch; load tpch; call dbgen(sf = 1)")
    for table in TABLES:
        db.sql(f"copy {table} to '{folder}/{table}.parquet'")
    texts = dict(db.sql("from tpch_queries()").fetchall())
    # Those that TPC-H gives for this scale
    answers = dict(db.sql("select query_nr, answer from tpch_answers() where scale_factor = 1").fetchall())
    for number in QUERIES:
        text = on_files(texts[number], folder)
        expected = db.sql(text).fetchall()
        for threads in (1, 8):
            start = time.monotonic()
            found = session.rows(text, threads=threads)
            seconds = time.monotonic() - start
            assert len(found) == len(expected) > 0, (number, len(found), len(expected))
            for a, b in zip(found, expected):
                assert all(map(same, a, b)), (number, a, b)
            answer = [line.split("|") for line in answers[number].strip("\n").split("\n")[1:]]
            assert len(answer) == len(found), (number, len(answer), len(found))
            for a, b in zip(found, answer):
                assert len(a) == len(b) and all(map(is_answer, a, b)), (number, a, b)
            print(f"TPC-H Q{number} at scale 1 has the {len(found)} rows of DuckDB and of the reference answer in order, {seconds:.2f} s with {threads} threads", flush=True)


def clickbench_part():
    """Many queries leave open which of equal rows they give. So each row must be
    one that DuckDB gives without the limit, and the values to sort by the same."""
    db, session = duck(), Session()
    db.sql("set threads = 4")
    sorted_by = 0
    for number, text in enumerate(clickbench.queries(), 1):
        for threads in (1, 8):
            start = time.monotonic()
            found = [row for batch in session.batches(text, threads=threads) for row in zip(*[c.to_pylist() for c in batch.columns])]
            seconds = time.monotonic() - start
            limit = re.search(r" LIMIT \d+( OFFSET \d+)?$", text)
            expected = db.sql(text).fetchall()
            every = db.sql(text[: limit.start()]).fetchall() if limit else expected
            plain = lambda row: tuple(float(f"{v:.9g}") if isinstance(v, float) else v for v in row)
            missing = Counter(map(plain, found)) - Counter(map(plain, every))
            assert len(found) == len(expected) and not missing, (number, len(found), len(expected), list(missing)[:2])
            # The columns in which DuckDB's rows are in order
            order = re.search(r" ORDER BY (.*?)( DESC)?( LIMIT|$)", text)
            items, depth = [""], 0
            for c in text[len("SELECT ") : text.index(" FROM read_parquet")]:
                depth += (c == "(") - (c == ")")
                if c == "," and depth == 0:
                    items.append("")
                else:
                    items[-1] += c
            for at, item in enumerate(items):
                if order and order[1] in (item.strip(), item.split(" AS ")[-1]):
                    assert [plain(r)[at] for r in found] == [plain(r)[at] for r in expected], (number, at)
                    sorted_by += 1
            print(f"ClickBench Q{number} on 1 million rows has DuckDB's {len(found)} rows, {seconds:.2f} s with {threads} threads", flush=True)
    assert sorted_by == 2 * 28, sorted_by


def is_answer(value, text):
    if value is None:
        return text in ("", "NULL")
    if isinstance(value, (int, float, Decimal)):
        return abs(float(value) - float(text)) <= 1e-9 * max(1, abs(float(text)))
    return str(value) == text


GROUPS = 100_000_000


def many_groups(limit):
    """Runs in a process of its own, to see how much memory that takes."""
    import resource

    # In bytes on macOS, in kilobytes elsewhere
    unit = 1 if sys.platform == "darwin" else 1024
    before = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * unit
    start, rows, total, session = time.monotonic(), 0, 0, Session()
    text = f"select x, count(*) as n from (select range * 7 as x from range({GROUPS})) as t group by x"
    try:
        for batch in session.batches(text, memory_limit=limit):
            rows += batch.num_rows
            # Each of them once
            total += pa.compute.sum(batch.column(0)).as_py()
            assert pa.compute.min_max(batch.column(1)).as_py() == {"min": 1, "max": 1}
        result = (rows, total)
    except Failed as e:
        result = str(e)
    return result, resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * unit - before, time.monotonic() - start


def groups():
    import multiprocessing

    enough, little = 5 << 30, 1 << 30
    with multiprocessing.get_context("spawn").Pool(1, maxtasksperchild=1) as pool:
        for limit in (little, enough):
            result, used, seconds = pool.apply(many_groups, (limit,))
            if limit == little:
                assert result == "the query needs more memory than its limit of 1.0GiB", result
            else:
                assert result == (GROUPS, 7 * GROUPS * (GROUPS - 1) // 2), result
            assert used < limit * 1.1, used
            print(f"{GROUPS:,} groups with a limit of {limit >> 30} GiB: {'refused' if limit == little else 'right'} after {seconds:.1f} s, {used / 2**30:.2f} GiB used", flush=True)


def cancel(folder):
    session = Session()

    def cancelled(text, delay):
        stopped = []

        def stop():
            time.sleep(delay)
            stopped.append(time.monotonic())
            session.cancel()

        thread = threading.Thread(target=stop)
        thread.start()
        try:
            session.rows(text, threads=8)
            thread.join()
            # It was faster than thought
            assert delay > 0.01, text
            return cancelled(text, delay / 2)
        except Failed as e:
            assert str(e) == "Canceled", e
        seconds = time.monotonic() - stopped[0]
        thread.join()
        assert seconds < 1, (text, delay, seconds)
        return seconds

    seconds = cancelled(f"select sum(l_quantity) from '{folder}/lineitem.csv'", 0.3)
    # And the session still works
    assert len(session.rows(f"select l_orderkey from '{folder}/lineitem.parquet' limit 5")) == 5
    print(f"a cancelled query ends after {seconds * 1000:.0f} ms", flush=True)
    # While rows are read, sorted and merged
    text = "select max(k) from (select range * 7919 % 20000003 as k from range(20000000) order by k) as t"
    start = time.monotonic()
    assert session.rows(text, threads=8) == [(20000002,)]
    whole = time.monotonic() - start
    seconds = max(cancelled(text, whole * share) for share in (0.2, 0.5, 0.7))
    print(f"20 million rows are sorted in {whole:.1f} s, and a cancelled sort ends after {seconds * 1000:.0f} ms", flush=True)


failures = []


def run(f, *args):
    try:
        f(*args)
    except BaseException as e:
        failures.append(e)
        raise


def join(threads):
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert not failures, failures


# Leaving out row groups

def scattered(rnd, rows):
    """Columns of many types whose values lie close together in each row group."""
    def column(kind, make, *, nulls):
        values, at = [], rnd.randint(-90, 50)
        mode = rnd.choice(["rising", "steps", "random", "same"])
        empty_from = rnd.randint(0, rows) if nulls and rnd.random() < 0.3 else rows
        for i in range(rows):
            if mode == "rising":
                at = min(90, at + (rnd.random() < 100 / rows))
            elif mode == "steps" and rnd.random() < 0.01:
                at = rnd.randint(-90, 90)
            elif mode == "random":
                at = rnd.randint(-90, 90)
            values.append(None if i >= empty_from or (nulls and rnd.random() < 0.1) else make(at))
        return pa.array(values, kind)

    from datetime import date, datetime, time as clock, timedelta
    text = ["", "a", "ab", "b", "é", "zz", "\U0010ffff", "a" * 80, "\x7f", "Z"]
    special = rnd.random() < 0.5
    floats = {7: math.nan, 9: math.inf, -9: -math.inf, 0: -0.0} if special else {0: -0.0}
    moment = lambda n: datetime(1970, 1, 3) + timedelta(hours=n, milliseconds=n)
    makers = {
        "i8": (pa.int8(), lambda n: n), "i32": (pa.int32(), lambda n: n * 1000), "i64": (pa.int64(), lambda n: n * 10**12),
        "u8": (pa.uint8(), lambda n: n + 100), "u32": (pa.uint32(), lambda n: 2**31 + n), "u64": (pa.uint64(), lambda n: 2**63 + n),
        "f32": (pa.float32(), lambda n: floats.get(n, n / 4)), "f64": (pa.float64(), lambda n: floats.get(n, n / 10)),
        "d9": (pa.decimal128(9, 2), lambda n: Decimal(n * 7) / 100), "d30": (pa.decimal128(30, 3), lambda n: Decimal(n * 10**15) / 1000),
        "s": (pa.string(), lambda n: text[n % 10] + (str(n) if n > 40 else "")), "y": (pa.binary(), lambda n: bytes([n + 128, 0])),
        "day": (pa.date32(), lambda n: date(1970, 1, 1) + timedelta(days=n)), "t": (pa.time64("us"), lambda n: clock(12, (n + 90) % 60, 0, n + 90)),
        "ms": (pa.timestamp("ms"), moment), "us": (pa.timestamp("us"), moment), "ns": (pa.timestamp("ns"), moment),
        "tz": (pa.timestamp("us", "UTC"), moment), "b": (pa.bool_(), lambda n: n > 0),
    }
    # Only read: their pages must stay beside those of the others
    lists = [None if rnd.random() < 0.1 else [i] * rnd.choice([0, 1, 2, 30]) for i in range(rows)]
    structs = [None if rnd.random() < 0.1 else {"a": i, "b": rnd.choice([None, f"text {i % 50}"])} for i in range(rows)]
    more = {"id": pa.array(range(rows), pa.int32()), "l": pa.array(lists, pa.list_(pa.int64())), "st": pa.array(structs, pa.struct({"a": pa.int32(), "b": pa.string()}))}
    return pa.table({name: column(kind, make, nulls=rnd.random() < 0.7) for name, (kind, make) in makers.items()} | more)


def literal(name, value):
    if name in ("f32", "f64"):
        return f"'{value}'::{'float' if name == 'f32' else 'double'}"
    if name == "y":
        return "'" + "".join(f"\\x{b:02X}" for b in value) + "'::blob"
    kinds = {"day": "date", "t": "time", "ms": "timestamp", "us": "timestamp", "ns": "timestamp", "tz": "timestamptz"}
    if name == "s":
        return f"'{value}'"
    return f"{kinds[name]} '{value}'" if name in kinds else str(value).lower()


def pruning_condition(rnd, table, depth=0):
    if depth < 2 and rnd.random() < 0.35:
        parts = [pruning_condition(rnd, table, depth + 1) for _ in range(rnd.randint(2, 3))]
        return "(" + rnd.choice([" and ", " or "]).join(parts) + ")"
    if rnd.random() < 0.15:
        return f"not ({pruning_condition(rnd, table, depth + 1)})"
    name = rnd.choice([n for n in table.column_names if n not in ("l", "st")])
    column = table[name]
    some = lambda: next((v for v in (column[rnd.randrange(len(column))].as_py() for _ in range(20)) if v is not None), None)
    kind = rnd.random()
    values = [some() for _ in range(3)]
    if kind < 0.12 or None in values:
        return f"{name} is {rnd.choice(['', 'not '])}null"
    if name == "b" and kind < 0.6:
        return name
    a, b, c = (literal(name, v) for v in values)
    if kind < 0.25:
        return f"{name} in ({a}, {b}, {c})"
    if kind < 0.35:
        return f"{name} between {a} and {b}"
    if kind < 0.45 and name in ("i8", "i32", "i64", "u8", "u32", "d9", "f32"):
        return f"{name}::{rnd.choice(['double', 'bigint', 'decimal(38, 1)'])} {rnd.choice(['=', '<', '>='])} {rnd.randint(-90000, 90000) / rnd.choice([1, 10, 1000])}"
    if kind < 0.5 and name == "day":
        return f"day {rnd.choice(['<', '>', '='])} timestamp '1970-01-{rnd.randint(1, 31):02} {rnd.choice(['00', '12'])}:00:00'"
    op = rnd.choice(["=", "=", "<", "<=", ">", ">=", "<>"])
    return f"{a} {op} {name}" if rnd.random() < 0.2 else f"{name} {op} {a}"


def pruning(seed):
    rnd, db, ours, counts = random.Random(seed), duck(), Session(), Counter()
    with tempfile.TemporaryDirectory() as folder:
        for round in range(4):
            table = scattered(rnd, rnd.randint(1, 3000))
            db.register("t", table)
            path = f"{folder}/{round}.parquet"
            size = rnd.choice([20, 100, 700, 3000])
            if rnd.random() < 0.7:
                filters = {n: {"ndv": rnd.choice([10, 1000]), "fpp": 0.05} for n in table.column_names if n not in ("b", "l", "st") and rnd.random() < 0.7}
                pa.parquet.write_table(table, path, row_group_size=size, version=rnd.choice(["2.4", "2.6"]), write_page_index=rnd.random() < 0.8,
                                       store_decimal_as_integer=rnd.random() < 0.5, write_statistics=rnd.random() < 0.9,
                                       data_page_size=rnd.choice([50, 500, 1 << 20]), write_batch_size=rnd.choice([1, 7, 64, 1024]), data_page_version=rnd.choice(["1.0", "2.0"]),
                                       use_dictionary=rnd.random() < 0.6, dictionary_pagesize_limit=rnd.choice([30, 300, 1 << 20]), bloom_filter_options=filters, compression=rnd.choice(["none", "snappy", "zstd"]))
            else:
                # Its own limit is 2,048 rows
                db.sql(f"copy t to '{path}' (format parquet, row_group_size {size})")
            for _ in range(30):
                # From the footer where it knows them
                names = [n for n in table.column_names if n not in ("l", "st")]
                calls = [f"{rnd.choice(['min', 'max'])}({rnd.choice(names)})" for _ in range(rnd.randint(1, 4))]
                some = rnd.random()
                calls += ["count(*)"] if some < 0.1 else []
                calls = [f"{call} as c{i}" for i, call in enumerate(calls)]
                tail = " where id > 50" if 0.1 < some < 0.2 else ""
                query, found = f"select {', '.join(calls)} from read_parquet('{path}'){tail}", []
                expected = db.sql(f"select {', '.join(calls)} from t{tail}").fetchall()
                for on in (True, False):
                    ours.optimize(on)
                    found.append(ours.rows(query, rnd.choice([1, 13, 8192])))
                    if on:
                        counts["MIN and MAX without reading"] += ours.pruned()[4] == 0
                assert repr(found[0]) == repr(found[1]), f"seed {seed}: {query}: {found[0]}, but {found[1]} from the rows"
                assert repr(found[0]) == repr(expected), f"seed {seed}: {query}: {found[0]}, but DuckDB has {expected[0]}"
                counts["MIN and MAX the same"] += 1
            for _ in range(100):
                condition = pruning_condition(rnd, table)
                columns = ", ".join(["id", *rnd.sample(["l", "st", "s", "i64", "day", "b", "d30"], rnd.randint(0, 4))])
                try:
                    expected = sorted(db.sql(f"select {columns} from t where {condition}").fetchall(), key=lambda r: r[0])
                except duckdb.Error as e:
                    expected = str(e)
                query = f"select {columns} from read_parquet('{path}') where {condition}"
                found = []
                for on in (True, False):
                    ours.optimize(on)
                    try:
                        found.append(sorted(ours.rows(query, rnd.choice([13, 300, 1000, 8192])), key=lambda r: r[0]))
                    except Failed as e:
                        found.append(str(e))
                    if on:
                        groups, skipped, rows, rows_skipped, _, filtered = ours.pruned()
                if isinstance(expected, str) or isinstance(found[1], str):
                    counts["fails"] += 1
                    continue
                assert found[0] == found[1], f"seed {seed}: {query}: {len(found[0])} rows, but {len(found[1])} without skipping"
                if found[1] != expected:
                    raise AssertionError(f"seed {seed}: {query}: {len(found[1])} rows, but DuckDB has {len(expected)}")
                counts["the same"] += 1
                counts["row groups"] += groups
                counts["skipped"] += skipped
                counts["left out by a bloom filter"] += filtered
                counts["rows with a page index"] += rows
                counts["rows skipped by it"] += rows_skipped
                counts["queries that skip"] += skipped > 0
            db.unregister("t")
    return counts


def planted_bound():
    """A wrong bound in a file must lead to other rows, or the test sees nothing."""
    ours, value = Session(), 987654321987
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "x.parquet"
        pa.parquet.write_table(pa.table({"x": pa.array([1, 2, value])}), path)
        data = path.read_bytes()
        cut = len(data) - 8 - int.from_bytes(data[-8:-4], "little")
        assert value.to_bytes(8, "little") in data[cut:]
        query = f"select x from '{path}' where x = {value}"
        assert ours.rows(query) == [(value,)]
        path.write_bytes(data[:cut] + data[cut:].replace(value.to_bytes(8, "little"), (5).to_bytes(8, "little")))
        assert ours.rows(query) == [], "the wrong bound was not used"
        largest = f"select max(x) from '{path}'"
        assert ours.rows(largest) == [(5,)], "MAX did not use the footer"
        assert ours.rows(f"select max(x), count(*) from '{path}'") == [(value, 3)]
        ours.optimize(False)
        assert ours.rows(query) == [(value,)]
        assert ours.rows(largest) == [(value,)]


def prune_part(half):
    from concurrent.futures import ProcessPoolExecutor

    planted_bound()
    first, counts = int(os.environ.get("SEED", "0")), Counter()
    with ProcessPoolExecutor(min(8, os.cpu_count())) as pool:
        for c in pool.map(pruning, [first + s for s in {None: range(40), 1: range(20), 2: range(20, 40)}[half]]):
            counts += c
    print("prune:", json.dumps(dict(counts)), flush=True)
    assert counts["the same"] > (10000 if half is None else 5000) and counts["skipped"] > counts["row groups"] / 5 and counts["left out by a bloom filter"] > 500 and counts["rows skipped by it"] > counts["rows with a page index"] / 50 and counts["fails"] < counts["the same"] / 20, counts


def folder_tree(rnd, db, root):
    """Files in folders like key=value, and what is the same for all of them"""
    kind = rnd.choice(["parquet", "parquet", "parquet", "csv", "json"])
    day = lambda: f"2024-0{rnd.randint(1, 9)}-1{rnd.randint(0, 9)}"
    makers = {
        "year": lambda: str(rnd.randint(2020, 2024)),
        "month": lambda: f"{rnd.randint(1, 12):02}",
        "day": day,
        "name": lambda: rnd.choice(["a", "b%20c", "1%2F2", "é", "x y", "%zz"]),
        "n": lambda: str(rnd.randint(-5, 5)),
        "S": lambda: str(rnd.randint(1, 3)),  # the files have a column s
        "at": lambda: rnd.choice([day() + " 03:04:05", day() + " 23:59:59.5"]),
    }
    keys = rnd.sample(list(makers), rnd.randint(1, 3))
    files = set()
    for _ in range(rnd.randint(1, 12)):
        some = keys if rnd.random() < 0.8 else rnd.sample(keys, len(keys))
        parts = [f"{k}={'__HIVE_DEFAULT_PARTITION__' if rnd.random() < 0.1 else makers[k]()}" for k in some]
        folder = Path(root, *parts)
        folder.mkdir(parents=True, exist_ok=True)
        files.add(folder / f"{rnd.randint(1, 3)}.{kind}")
    for i, file in enumerate(sorted(files)):
        rows = rnd.choice([1, 5, 3000])
        db.sql(f"copy (select {i} * 10000 + i as id, 's' || i % 7 as s, i % 50 as k from range({rows}) r(i)) to '{file}' (format {kind})")
    return kind, keys, len(files)


def folder_condition(rnd, db, t, columns):
    column, kind = rnd.choice(columns)
    if rnd.random() < 0.15:
        return f'"{column}" is {rnd.choice(["", "not "])}null'
    values = [v for v, in db.sql(f'select distinct "{column}"::varchar from {t} where "{column}" is not null order by 1 limit 20').fetchall()] or ["1"]
    literal = lambda: f"cast('{rnd.choice(values)}' as {kind})" if kind != "VARCHAR" else f"'{rnd.choice(values)}'"
    if rnd.random() < 0.2:
        return f'"{column}" in ({literal()}, {literal()})'
    return f'"{column}" {rnd.choice(["=", "=", "<", ">=", "<>"])} {literal()}'


def folder_queries(seed):
    rnd, db, counts = random.Random(seed), duck(), Counter()
    ours = Session()
    for _ in range(6):
        with tempfile.TemporaryDirectory() as root:
            kind, keys, files = folder_tree(rnd, db, root)
            pattern = f"'{root}{'/*' * len(keys)}/*.{kind}'"
            t = f"(from {pattern})"
            described = [(name, str(type)) for name, type, *_ in db.sql(f"describe from {pattern}").fetchall()]
            found = [name for name, _ in described]
            batch = next(iter(ours.batches(f"select * from {pattern}")))
            assert batch.schema.names == found, f"seed {seed}: {batch.schema.names}, but DuckDB has {found}"
            for _ in range(25):
                columns = ", ".join(f'"{n}"' for n in dict.fromkeys(["id", *rnd.sample(found, rnd.randint(0, len(found)))]))
                both = [folder_condition(rnd, db, t, described) for _ in range(rnd.randint(0, 3))]
                where = " where " + rnd.choice([" and ", " or "]).join(both) if both else ""
                query = f"select {columns} from {pattern}{where}"
                expected = sorted(db.sql(query).fetchall(), key=lambda r: r[0])
                rows = sorted(ours.rows(query, rnd.choice([7, 1000, 8192])), key=lambda r: r[0])
                assert rows == expected, f"seed {seed}: {query}: {len(rows)} rows, DuckDB has {len(expected)}: {rows[:3]} {expected[:3]}"
                counts["the same"] += 1
                counts["files"] += files
                counts["files skipped"] += ours.files_skipped()
            # Without the folders
            query = f"select count(*) as n, min(id) as low from {{}}({pattern}, hive_partitioning = false)".format({"parquet": "read_parquet", "csv": "read_csv", "json": "read_json"}[kind])
            assert ours.rows(query) == db.sql(query).fetchall(), query
    return counts


def folders_part():
    from concurrent.futures import ProcessPoolExecutor

    first, counts = int(os.environ.get("SEED", "0")), Counter()
    with ProcessPoolExecutor(min(8, os.cpu_count())) as pool:
        for c in pool.map(folder_queries, range(first, first + 48)):
            counts += c
    print("folders:", json.dumps(dict(counts)), flush=True)
    assert counts["the same"] == 48 * 6 * 25 and counts["files skipped"] > counts["files"] / 10, counts


# Joins of files, whose sizes and bounds decide about the order


def joined_tables(rnd, db, folder):
    """Tables of very different sizes. Returns them with their columns."""
    db.execute(f"select setseed({rnd.random()})").fetchall()
    out = []
    for i in range(6):
        rows = rnd.choice([0, 7, 40, 40, 300, 300, 1000])
        keys = rnd.choice([20, 60, 200])
        nulls = rnd.choice([0, 0.1])
        db.sql(f"""create or replace table j{i} as select
            case when random() >= {nulls} then (random() * {keys})::{rnd.choice(["integer", "bigint"])} end as a{i},
            (random() * {rnd.choice([30, 100])})::integer as b{i},
            ['x', 'y', 'zz', 'a longer text'][1 + (random() * 3)::int] as s{i},
            (random() * 100)::decimal(9, 2) as d{i},
            date '2024-01-01' + (random() * 300)::int as t{i} from range({rows})""")
        path = f"{folder}/j{i}.parquet"
        db.sql(f"copy j{i} to '{path}' (format parquet, row_group_size {rnd.choice([100, 2048])})")
        db.sql(f"create or replace view v{i} as from '{path}'")
        out.append(path)
    return out


def joined_query(rnd, paths):
    used = rnd.sample(range(len(paths)), rnd.randint(2, 5))
    inner = rnd.random() < 0.6

    def link(i, before):
        o = rnd.choice(before)
        out = [rnd.choice([f"a{i} = a{o}"] * 4 + [f"b{i} = b{o}", f"a{i} = b{o}", f"a{i} = a{o} and s{i} = s{o}", f"a{i} = a{o} and b{i} = b{o}"])]
        if rnd.random() < 0.15:
            out.append(f"((s{i} = 'x' and s{o} = 'y') or (s{i} = 'zz' and b{o} < 3))")
        if rnd.random() < 0.1:
            out.append(f"b{i} <> b{o}")
        return " and ".join(out)

    def alone(i):
        return rnd.choice([f"s{i} = 'y'", f"b{i} < 3", f"a{i} between 2 and 9", f"t{i} >= date '2024-06-01'", f"d{i} > 40", f"a{i} is null", f"b{i} in (1, 2)", f"s{i} like '%z%'"])

    where = [alone(i) for i in used if rnd.random() < 0.15]
    text = f"'{paths[used[0]]}' q{used[0]}"
    for k, i in enumerate(used[1:], 1):
        if inner and rnd.random() < 0.5:
            text += f" cross join '{paths[i]}' q{i}"
            where.append(link(i, used[:k]))
        else:
            kind = "" if inner else rnd.choice(["", "left ", "right ", "full "])
            text += f" {kind}join '{paths[i]}' q{i} on {link(i, used[:k])}"
    if rnd.random() < 0.25:
        i, o = rnd.choice(used), rnd.choice(range(len(paths)))
        where.append(f"{rnd.choice(['', 'not '])}exists (select 1 from '{paths[o]}' e where e.a{o} = q{i}.a{i})")
    totals = ", ".join(f"count({c}{i}), sum(b{i}), min(s{i}), max(d{i})" for i in used for c in "a")
    condition = f" where {' and '.join(where)}" if where else ""
    if rnd.random() < 0.5:
        return f"select count(*), {totals} from {text}{condition}"
    return f"select s{used[0]}, count(*), {totals} from {text}{condition} group by s{used[0]}"


def random_joins(seed, sets=10, count=60):
    rnd = random.Random(seed)
    db, session, seen = duck(), Session(), Counter()
    with tempfile.TemporaryDirectory() as folder:
        for _ in range(sets):
            paths = joined_tables(rnd, db, folder)
            for _ in range(count):
                query = joined_query(rnd, paths)
                pairs = db.sql("select count(*)" + query[query.index(" from ") :].split(" group by ")[0]).fetchall()[0][0]
                if pairs > 5_000_000:
                    seen["too large"] += 1
                    continue
                expected = sorted(db.sql(query).fetchall(), key=repr)
                got = sorted(session.rows(query), key=repr)
                assert got == expected, f"seed {seed}: {query}\n{got[:3]}\n{expected[:3]}"
                seen["with rows" if any(row[0 if query.startswith("select count") else 1] for row in expected) else "without"] += 1
    return seen


def joins_part():
    from concurrent.futures import ProcessPoolExecutor

    seen = Counter()
    first = int(os.environ.get("SEED", "0"))
    with ProcessPoolExecutor(min(8, os.cpu_count())) as pool:
        for one in pool.map(random_joins, range(first, first + 8)):
            seen.update(one)
    print(f"joins of files, all the same: {json.dumps(seen)}")


def random_part(half):
    from concurrent.futures import ProcessPoolExecutor

    different_files()
    first = int(os.environ.get("SEED", "0"))
    seeds = {None: range(24), 1: range(12), 2: range(12, 24)}[half]
    counts = Counter()
    with ProcessPoolExecutor(min(8, os.cpu_count())) as pool:
        for c in pool.map(random_queries, [first + s for s in seeds]):
            counts += c
    print("random queries:", json.dumps(dict(counts)), flush=True)
    assert all(counts[f"{kind} the same"] > 500 for kind in WANTED), counts


def main():
    parts = sys.argv[1:] or ["random", "prune", "tpch", "s3", "cancel", "groups", "queries", "clickbench", "folders", "joins"]
    assert set(parts) <= {"random", "prune", "prune-1", "prune-2", "random-1", "random-2", "tpch", "s3", "cancel", "groups", "queries", "clickbench", "folders", "joins"}, parts
    for name, half in {"random": None, "random-1": 1, "random-2": 2}.items():
        if name in parts:
            random_part(half)
    for name, half in {"prune": None, "prune-1": 1, "prune-2": 2}.items():
        if name in parts:
            prune_part(half)
    if "folders" in parts:
        folders_part()
    if "joins" in parts:
        joins_part()
    if "groups" in parts:
        groups()
    if "clickbench" in parts:
        clickbench_part()
    if "queries" in parts:
        with tempfile.TemporaryDirectory() as folder:
            queries(folder)
    if set(parts) & {"tpch", "s3", "cancel"}:
        with tempfile.TemporaryDirectory() as folder:
            lineitem(folder)
            for name in ["tpch", "s3", "cancel"]:
                if name in parts:
                    globals()[name](folder)


if __name__ == "__main__":
    main()
