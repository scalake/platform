"""Compares values with DuckDB's, and with the answers of sqllogictest."""

import ctypes
import functools
import hashlib
import io
import math
import os
import random
import re
import sys
import tarfile
import tempfile
import urllib.request
import zlib
from collections import Counter
from datetime import date, datetime, time, timedelta
from decimal import Decimal
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import duckdb
import pyarrow as pa

COMMIT = "c93ac416f05635ff5cc490009add936d9753d01d"
CORPUS = Path.home() / f".cache/scalake/sqllogictest-{COMMIT}"
PACKAGE = Path(__file__).parent.parent
suffix = "dylib" if sys.platform == "darwin" else "so"
LIBRARY = PACKAGE / f"zig-out/lib/libinterop.{suffix}"
# The tests of apps/scalake take only the random queries from here
if __name__ == "__main__" or LIBRARY.exists():
    lib = ctypes.CDLL(str(LIBRARY))
    lib.open.restype = ctypes.c_void_p
    lib.load.restype = ctypes.c_bool
    lib.run.restype = ctypes.c_char_p
    lib.spilled.restype = ctypes.c_uint64
# Where rows go that do not fit into memory. The files have no name.
SPILL = f"{tempfile.gettempdir()}/scalake-interop"


class Session:
    def __init__(self, script, tables, zone="UTC"):
        self.handle = ctypes.c_void_p(lib.open(script.encode(), zone.encode()))
        assert self.handle, script
        for name, table in tables.items():
            batch = (table.combine_chunks().to_batches() or [pa.RecordBatch.from_pylist([], table.schema)])[0]
            schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
            batch._export_to_c(ctypes.addressof(array), ctypes.addressof(schema))
            assert lib.load(self.handle, name.encode(), schema, array), name

    def run(self, text, batch_rows=8192, optimize=True, threads=None, limit=0):
        """A batch, or the message. Without `threads` the text decides, so that a failure happens again. `limit`: bytes of memory, 0 for all."""
        # Which row any_value takes depends on the threads, and is compared here
        threads = threads or (1 if "any_value" in text else [1, 2, 3, 8][zlib.crc32(text.encode()) % 4])
        schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
        if error := lib.run(self.handle, text.encode(), ctypes.c_size_t(batch_rows), ctypes.c_bool(optimize), ctypes.c_size_t(threads), ctypes.c_size_t(limit), SPILL.encode(), schema, array):
            return error.decode()
        return pa.RecordBatch._import_from_c(ctypes.addressof(array), ctypes.addressof(schema))

    def spilled(self):
        """Bytes that the last query wrote to disk"""
        return lib.spilled(self.handle)


# sqllogictest


# Queries of random/select and random/aggregates count if they have more than one table
SUITES = {
    "sqllogictest": ["random/expr/"],
    "joins-1": ["select4.test", "select5.test", "random/groupby/", "random/select/"],
    "joins-2": ["random/aggregates/"],
    "order-1": ["index/orderby/"],
    "order-2": ["index/orderby_nosort/"],
    "selects": ["select1.test", "select2.test", "select3.test", "index/in/", "index/between/", "index/commute/", "index/random/"],
}


def corpus(part):
    folder = CORPUS / part
    if not folder.exists():
        url = f"https://codeload.github.com/gregrahn/sqllogictest/tar.gz/{COMMIT}"
        with urllib.request.urlopen(url) as response:
            data = response.read()
        partial = folder.with_suffix(".partial")
        partial.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            for member in tar:
                name = member.name.partition("/test/")[2]
                if member.isfile() and name.endswith(".test") and any(name.startswith(s) for s in SUITES[part]):
                    (partial / name.replace("/", "-")).write_bytes(tar.extractfile(member).read())
        partial.rename(folder)
    # The longest first, so that none is alone at the end
    return sorted(folder.glob("*.test"), key=lambda p: -p.stat().st_size)


def shown(value, kind):
    if value is None:
        return "NULL"
    if kind == "I" and isinstance(value, str):
        # As in SQLite: the number that the text starts with
        return str(int(re.match(r"\s*([+-]?\d+)?", value)[1] or 0))
    if kind == "I":
        return str(int(value))
    return f"{value:.3f}" if kind == "R" else str(value) or "(empty)"


def answer(columns, head, threshold):
    """What the file would say about these columns."""
    found = list(zip(*[[shown(v, k) for v in column] for k, column in zip(head[1], columns)]))
    if "rowsort" in head:
        found.sort()
    values = [v for row in found for v in row]
    if "valuesort" in head:
        values.sort()
    if len(values) > threshold:
        return [f"{len(values)} values hashing to {hashlib.md5(''.join(v + chr(10) for v in values).encode()).hexdigest()}"]
    return values


@functools.lru_cache(1)
def empty_tables(tables):
    db = duckdb.connect()
    for name, *columns in tables:
        db.execute(f"CREATE TABLE {name} ({', '.join(columns)})")
    return db


def other_rules(text, rows, result, session, judge):
    """The answers come from SQLite and others. Null, or why ours differs from them on purpose."""
    if isinstance(result, str) and result.endswith("is too large for INTEGER"):
        wide = re.sub(r"\b\d+\b", r"CAST(\g<0> AS BIGINT)", text.replace("AS INTEGER", "AS BIGINT"))
        wide = session.run(wide)
        if not isinstance(wide, str) and judge([c.to_pylist() for c in wide.columns]):
            return "right once integers have 64 bits"
    if isinstance(result, str) and "is not in GROUP BY" in result:
        db = duckdb.connect()
        for name, (columns, _) in rows.items():
            db.execute(f"CREATE TABLE {name} ({', '.join(f'{c} {k}' for c, k in columns)})")
        try:
            db.execute(text)
        except duckdb.BinderException as e:
            if "GROUP BY clause" in str(e):
                return "a column outside of GROUP BY, which DuckDB refuses too"
    if isinstance(result, str) and result.endswith("needs a number, but this is VARCHAR"):
        db = empty_tables(tuple((name, *(f"{c} {k}" for c, k in columns)) for name, (columns, _) in rows.items()))
        try:
            db.execute(text)
        except duckdb.BinderException as e:
            if re.search(r"No function matches .*'[+-]\(VARCHAR", str(e)):
                return "a sign before text, which DuckDB refuses too"
    has_fractions = any(k == "DOUBLE" for columns, _ in rows.values() for _, k in columns)
    if not isinstance(result, str) and "//" in text and ("AS REAL" in text or "AVG" in text or has_fractions):
        db = duckdb.connect()
        for name, (columns, values) in rows.items():
            db.execute(f"CREATE TABLE {name} ({', '.join(f'{c} {k}' for c, k in columns)})")
            db.executemany(f"INSERT INTO {name} VALUES ({', '.join('?' * len(values[0]))})", values)
        if judge(list(zip(*db.execute(text).fetchall()))):
            return "right if // keeps the fraction of a REAL, as in DuckDB"


MORE_TABLES = re.compile(r"\bJOIN\b|\bFROM\s[^()]*?,", re.I)


def insert(rows, text):
    if copied := re.fullmatch(r"INSERT INTO (\w+) SELECT \* FROM (\w+)", text):
        rows[copied[1]][1].extend(rows[copied[2]][1])
        return
    name, names, values = re.fullmatch(r"INSERT INTO (\w+)\s*(?:\(([\w, ]+)\))?\s*VALUES\s*\((.*)\)", text).groups()
    columns, data = rows[name]
    found = [None if v == "NULL" else v[1:-1] if v[0] == "'" else float(v) if "." in v else int(v) for v in re.findall(r"'[^']*'|[^,\s]+", values)]
    order = [n.strip() for n in names.split(",")] if names else [c for c, _ in columns]
    given = dict(zip(order, found, strict=True))
    data.append([given.get(c) for c, _ in columns])


def create(rows, text):
    name, inner = re.fullmatch(r"CREATE TABLE (\w+)\s*\((.*)\)", text, re.S).groups()
    columns = [(c.split()[0], "VARCHAR" if "CHAR" in c or "TEXT" in c else "DOUBLE" if "FLOAT" in c else "INTEGER") for c in inner.split(",")]
    rows[name] = (columns, [])
    return f"CREATE TABLE {name} ({', '.join(f'{c} {k}' for c, k in columns)});"


def logic_file(path):
    counts, failures = Counter(), []
    records = [r.split("\n") for r in path.read_text().split("\n\n")]
    script, rows, session, threshold = [], {}, None, 8
    for lines in records:
        # Made for one other engine
        if any(line.startswith("onlyif") for line in lines):
            continue
        lines = [line for line in lines if line and line[0] != "#" and not line.startswith("skipif")]
        if not lines:
            continue
        head = lines[0].split()
        if head[0] == "hash-threshold":
            threshold = int(head[1])
        elif head[0] == "statement":
            text = "\n".join(lines[1:])
            if text.startswith("CREATE TABLE"):
                script.append(create(rows, text))
            elif not re.match("CREATE (UNIQUE )?INDEX", text):
                insert(rows, text)
        else:
            if session is None:
                tables = {
                    n: pa.table({c: pa.array([r[i] for r in data], ARROW[k]) for i, (c, k) in enumerate(columns)})
                    for n, (columns, data) in rows.items()
                }
                session = Session("\n".join(script), tables)
            split = lines.index("----")
            # They divide whole numbers with /
            text = "\n".join(lines[1:split]).replace("/", "//")
            if path.name.startswith(("random-select", "random-aggregates")) and not MORE_TABLES.search(text):
                continue
            result = session.run(text)
            if result == "not yet":
                counts["a subquery" if re.search(r"\(\s*SELECT\b", text) else "not supported"] += 1
                continue
            # SQLite has NULL there
            if isinstance(result, str) and result.startswith("run: division by zero"):
                counts["we refuse to divide by zero"] += 1
                continue
            judge = lambda columns: answer(columns, head, threshold) == lines[split + 1 :]
            if not isinstance(result, str) and judge([c.to_pylist() for c in result.columns]):
                counts["right"] += 1
            elif reason := other_rules(text, rows, result, session, judge):
                counts[reason] += 1
            else:
                counts["wrong"] += 1
                if not isinstance(result, str):
                    result = answer([c.to_pylist() for c in result.columns], head, threshold)[:9]
                failures.append((path.name, text, f"{result} instead of {lines[split + 1:][:9]}"))
    return counts, failures


# The table of the unit test


def check_values():
    """What src/values.tsv says about DuckDB is true."""
    connection = duckdb.connect()
    connection.execute("SET TimeZone = 'UTC'")
    bad = count = 0
    for line in (PACKAGE / "src/values.tsv").read_text().splitlines():
        if line[0] == "#":
            continue
        expression, expected, *reason = line.split("\t")
        count += 1
        try:
            value = connection.execute(f"SELECT CAST(({expression}) AS VARCHAR) FROM range(3)").fetchall()[0][0]
            value = {None: "NULL", "-nan": "nan"}.get(value, value)
        except duckdb.Error:
            value = "!"
        same = expected[0:1] == "!" if value == "!" else value == expected
        if same == bool(reason):
            bad += 1
            print(f"values.tsv: {expression} is {value}, not {expected}. Reason: {reason}")
    print(f"values.tsv: {count} expressions, {bad} wrong about DuckDB")
    return bad


# Random expressions

COLUMNS = {
    "i8": "TINYINT", "i16": "SMALLINT", "i32": "INTEGER", "i64": "BIGINT",
    "u8": "UTINYINT", "u16": "USMALLINT", "u32": "UINTEGER", "u64": "UBIGINT",
    "f32": "FLOAT", "f64": "DOUBLE", "d9": "DECIMAL(9,2)", "d18": "DECIMAL(18,4)", "d38": "DECIMAL(38,6)",
    "s": "VARCHAR", "s2": "VARCHAR", "b": "BOOLEAN", "b2": "BOOLEAN", "d": "DATE", "d2": "DATE", "ts": "TIMESTAMP",
    "tz": "TIMESTAMP WITH TIME ZONE", "tm": "TIME", "iv": "INTERVAL", "up": "INTERVAL", "li": "INTEGER[]", "ls": "VARCHAR[]",
}
KINDS = {
    "number": ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f64", "d9", "d18", "d38"],
    "integer": ["i8", "i16", "i32", "i64", "u8", "u16", "u32"],
    "text": ["s", "s2"], "bool": ["b", "b2"], "date": ["d", "d2"], "stamp": ["ts", "tz", "d"],
    "interval": ["iv", "up"], "time": ["tm"], "list": ["li"], "words": ["ls"],
}
WORDS = ["", "a", "b", "ab", "abc", "ABBA", "ä", "Äß", "a b", " a ", "%", "a%", "_b", "12", "-3.5", "日本語", "🦆a", "2024-02-29", "a long text of more than twelve bytes", "a-b-c"]


def value(r, type):
    if type.endswith("[]"):
        return [None if r.random() < 0.2 else value(r, type[:-2]) for _ in range(r.randrange(4))]
    if type == "INTERVAL":
        return pa.MonthDayNano([r.randrange(-14, 15), r.randrange(-40, 41), r.randrange(-10**11, 10**11) * 1000])
    if "INT" in type or "DEC" in type or type in ("FLOAT", "DOUBLE"):
        n = r.choice([0, 1, 2, 3, 5, 7, 10, 12, 100, r.randrange(100)])
        if type[0] != "U" and r.random() < 0.3:
            n = -n
        if "INT" in type:
            return n
        if type in ("FLOAT", "DOUBLE"):
            return r.choice([float(n), n / 4, n / 8, math.nan, math.inf, -0.0] if r.random() < 0.3 else [n / 2])
        return Decimal(n) + r.choice([Decimal(0), Decimal("0.5"), Decimal("0.25"), Decimal("0.01")])
    if type == "VARCHAR":
        return r.choice(WORDS)
    if type == "BOOLEAN":
        return r.random() < 0.5
    if type == "DATE":
        return r.choice([date(2024, 2, 29), date(1999, 12, 31), date(1970, 1, 1), date(1969, 12, 28) + timedelta(days=r.randrange(40000))])
    if type.startswith("TIMESTAMP"):
        # Not where a local time happens twice: DuckDB takes the second
        return r.choice([datetime(2024, 3, 31, 0, 30), datetime(1950, 1, 1) + timedelta(seconds=r.randrange(3 * 10**9), microseconds=r.randrange(10**6))])
    if type == "TIME":
        return time(r.randrange(24), r.randrange(60), r.randrange(60), r.randrange(10**6))
    raise ValueError(type)


ARROW = {
    "TINYINT": pa.int8(), "SMALLINT": pa.int16(), "INTEGER": pa.int32(), "BIGINT": pa.int64(),
    "UTINYINT": pa.uint8(), "USMALLINT": pa.uint16(), "UINTEGER": pa.uint32(), "UBIGINT": pa.uint64(),
    "FLOAT": pa.float32(), "DOUBLE": pa.float64(), "DECIMAL(9,2)": pa.decimal128(9, 2), "DECIMAL(18,4)": pa.decimal128(18, 4),
    "DECIMAL(38,6)": pa.decimal128(38, 6), "VARCHAR": pa.string_view(), "BOOLEAN": pa.bool_(), "DATE": pa.date32(),
    "TIMESTAMP": pa.timestamp("us"), "TIMESTAMP WITH TIME ZONE": pa.timestamp("us", "UTC"), "TIME": pa.time64("us"),
    "INTERVAL": pa.month_day_nano_interval(), "INTEGER[]": pa.list_(pa.int32()), "VARCHAR[]": pa.list_(pa.string_view()),
}


def random_table(r, rows):
    # Without a minus: DuckDB adds the days before the months if there is one, on the calendar of a zone
    # Nor both of them: there it stops at each on the way, which may be a time that does not exist
    ups = [None if r.random() < 0.15 else pa.MonthDayNano([*r.choice([(r.randrange(15), 0), (0, r.randrange(41))]), r.randrange(10**11) * 1000]) for _ in range(rows)]
    table = pa.table({c: pa.array([None if r.random() < 0.15 else value(r, t) for _ in range(rows)], ARROW[t]) for c, t in COLUMNS.items() if c != "up"})
    return table.append_column("up", pa.array(ups, ARROW["INTERVAL"])).select(list(COLUMNS))


class Writer:
    """Writes expressions that mostly mean something."""

    def __init__(self, r):
        self.r = r

    def pick(self, *options):
        return self.r.choice(options)

    def literal(self, kind):
        return self.r.choice({
            "number": ["1", "0", "300", "1.5", "0.05", "12.678", "1e1", "-7", "-2.25"],
            "integer": ["1", "2", "30", "-1", "0"],
            "text": ["'a'", "''", "'12'", "'b'", "'%a%'", "'日'"], "bool": ["true", "false", "NULL::BOOLEAN"],
            "date": ["DATE '2024-01-31'", "DATE '1970-01-01'"], "stamp": ["TIMESTAMP '2024-01-31 10:00:00'", "TIMESTAMPTZ '2024-06-30 23:10:00+00'"],
            "interval": ["INTERVAL 1 DAY", "INTERVAL '3 hours'", "INTERVAL '-1 month'"], "time": ["TIME '10:00:00'"],
            "list": ["[1, NULL]", "[3, 2, 3]", "[]::INTEGER[]"], "words": ["['a', NULL, 'b']"],
        }[kind])

    def expr(self, kind, depth):
        r = self.r
        if depth <= 0 or r.random() < 0.2:
            return r.choice(KINDS[kind]) if r.random() < 0.8 else self.literal(kind)
        e = lambda k: self.expr(k, depth - 1)
        n, i, s, b, d, st, iv, tm, li, w = "number", "integer", "text", "bool", "date", "stamp", "interval", "time", "list", "words"
        small = lambda: self.pick("0", "1", "2", "3", "-1", "-2", "i8 % 4", "li[1] % 5")
        some = lambda *kinds: e(self.pick(*kinds))
        general = [
            lambda: f"CASE WHEN {e(b)} THEN {e(kind)} ELSE {e(kind)} END",
            lambda: f"CASE WHEN {e(b)} THEN {e(kind)} WHEN {e(b)} THEN {e(kind)} END",
            lambda: f"CASE {e(s)} WHEN {e(s)} THEN {e(kind)} ELSE {e(kind)} END",
            lambda: f"coalesce({e(kind)}, {e(kind)})",
            lambda: f"nullif({e(kind)}, {e(kind)})",
            lambda: f"{self.pick('greatest', 'least')}({e(kind)}, {e(kind)}, {e(kind)})",
        ]
        # DuckDB compares their months first
        if kind == iv:
            general.pop()
        special = {
            n: [lambda: f"({e(n)} {self.pick('+', '-', '*')} {e(n)})"] * 5 + [
                lambda: f"({e(n)} / {e(n)})", lambda: f"({self.pick(e(i), 'd9', 'd18')} % nullif({e(i)}, 0))", lambda: "(f64 % 0.75)", lambda: f"({e(i)} // nullif({e(i)}, 0))",
                lambda: f"(-{self.pick('i8', 'i32', 'i64', 'f64', 'd9', 'd38', f'({e(n)} * 1.5)')})", lambda: f"{self.pick('abs', 'sign', 'ceil', 'floor', 'round', 'trunc')}({e(n)})",
                lambda: f"{self.pick('sqrt', 'exp', 'ln', 'log10', 'log2', 'sin', 'cos', 'tan', 'asin', 'acos', 'atan', 'cbrt', 'degrees', 'radians')}({e(n)})",
                lambda: f"round({e(n)} * 1.5, {self.pick(0, 1, 2)})", lambda: f"length({self.pick(e(s), e(li), e(w))})", lambda: e(i),
                lambda: f"({e(d)} - {e(d)})", lambda: f"atan2({e(n)}, {e(n)})", lambda: f"({e(n)} ^ 2)", lambda: f"ascii({e(s)})",
                lambda: f"extract({self.pick('year', 'month', 'day', 'dow', 'isodow', 'doy', 'quarter', 'week')} FROM {some(d, st)})",
                lambda: f"extract({self.pick('hour', 'minute', 'second', 'millisecond', 'microsecond')} FROM {some(st, tm, iv)})",
                lambda: f"extract({self.pick('year', 'month', 'day', 'quarter', 'epoch')} FROM {e(iv)})", lambda: f"epoch({some(d, st)})",
                lambda: f"date_diff('{self.pick('year', 'quarter', 'month', 'week', 'day', 'decade', 'century')}', {self.pick('ts', 'd', 'tz')}, {self.pick('ts', 'd', 'tz')})",
                # Of an hour that comes twice in a zone DuckDB takes the second
                lambda: f"date_diff('{self.pick('hour', 'minute', 'second')}', {self.pick('ts', 'd')}, {self.pick('ts', 'd')})",
                lambda: f"position({e(s)} IN {e(s)})", lambda: f"CAST({e(n)} AS {self.pick('DOUBLE', 'BIGINT', 'INTEGER')})", lambda: f"CAST({self.pick('d18', 'd38', e(i))} AS DECIMAL(20,3))",
                lambda: f"TRY_CAST({e(n)} AS {self.pick('INTEGER', 'UTINYINT')})", lambda: f"TRY_CAST({e(s)} AS {self.pick('DOUBLE', 'DECIMAL(9,2)')})",
                # Next to other numbers DuckDB makes them FLOAT, which has no room for their digits
                lambda: f"CAST(({self.pick('f32', '(-f32)')} {self.pick('+', '-', '*', '/')} {self.pick('f32', 'abs(f32)')}) AS DOUBLE)", lambda: f"CAST(CAST({e(n)} AS FLOAT) AS DOUBLE)", lambda: f"({e(li)})[{small()}]", lambda: f"CAST({e(b)} AS INTEGER)",
            ],
            i: [lambda: f"({e(i)} {self.pick('+', '-', '*')} {e(i)})", lambda: f"({e(i)} {self.pick('&', '|')} {e(i)})", lambda: f"xor({e(i)}, {e(i)})", lambda: f"(~{self.pick('i32', 'i64', 'i8')})",
                lambda: f"({e(i)} >> {self.pick('1', '3', 'u8 % 8')})", lambda: f"(u8 << {self.pick('1', '3', 'u8 % 9')})"],
            s: [lambda: f"({e(s)} || {e(s)})", lambda: f"{self.pick('upper', 'lower', 'trim', 'ltrim', 'rtrim', 'reverse', 'md5')}({e(s)})",
                lambda: f"{self.pick('trim', 'ltrim', 'rtrim')}({e(s)}, {e(s)})", lambda: f"{self.pick('lpad', 'rpad')}({e(s)}, {small()}, 'xä')",
                lambda: f"substring({e(s)}, {small()}, {small()})", lambda: f"substring({e(s)}, {small()})", lambda: f"CAST({some(i, d, st, b, s, tm, iv)} AS VARCHAR)",
                lambda: f"CAST({self.pick('d9', 'd18', 'd38', 'f64')} AS VARCHAR)", lambda: f"concat({e(s)}, {some(i, d, b)}, {e(s)})", lambda: f"concat_ws({e(s)}, {e(s)}, {e(s)}, {e(s)})",
                lambda: f"replace({e(s)}, {e(s)}, {e(s)})", lambda: f"{self.pick('left', 'right', 'repeat')}({e(s)}, {small()})", lambda: f"split_part({e(s)}, {self.pick(e(s), chr(39) + '-' + chr(39))}, {small()})",
                lambda: f"({e(w)})[{small()}]", lambda: f"({e(s)})[{small()}:{small()}]", lambda: f"chr({self.pick('97 + abs(i8)', 'u16')})",
                lambda: f"strftime({e(st)}, '{' '.join(r.sample(['%Y', '%m', '%d', '%H', '%I', '%M', '%S', '%f', '%g', '%j', '%a', '%A', '%b', '%B', '%p', '%y', '%-d', '%-m', '%-H', '%-I', '%U', '%W', '%V', '%G', '%u', '%w', '%%'], 4))}')"],
            b: [lambda: f"({(k := self.pick(n, n, s, d, st, iv, tm, li, w)) and e(k)} {self.pick('=', '<>', '<', '<=', '>', '>=')} {e(k)})"] * 4 + [
                lambda: f"({e(b)} {self.pick('AND', 'OR')} {e(b)})", lambda: f"({e(b)} {self.pick('AND', 'OR')} {e(b)} {self.pick('AND', 'OR')} {e(b)})", lambda: f"(NOT {e(b)})",
                lambda: f"({some(n, s, d, li)} IS {self.pick('', 'NOT ')}NULL)", lambda: f"({e(b)} IS {self.pick('TRUE', 'NOT FALSE', 'NOT TRUE')})",
                lambda: f"({(k := self.pick(n, s, st, li, iv)) and e(k)} IS {self.pick('', 'NOT ')}DISTINCT FROM {e(k)})",
                lambda: f"({(k := self.pick(n, s, d)) and e(k)} {self.pick('', 'NOT ')}IN ({e(k)}, {e(k)}, {self.pick('NULL', e(k))}))",
                lambda: f"({(k := self.pick(n, d, st)) and e(k)} BETWEEN {e(k)} AND {e(k)})", lambda: f"{self.pick('isnan', 'isinf')}({self.pick('f64', 'f32', 'f64 * 2')})",
                lambda: f"({e(s)} {self.pick('LIKE', 'NOT LIKE', 'ILIKE')} {self.pick(e(s), "'%a%'", "'a_%'", "'%b'", "'_'")})",
                lambda: f"{self.pick('starts_with', 'ends_with', 'contains')}({e(s)}, {e(s)})", lambda: f"list_contains({e(li)}, {e(i)})", lambda: f"list_contains({e(w)}, {e(s)})"],
            d: [lambda: f"({e(d)} {self.pick('+', '-')} {self.pick('1', 'i8', 'i32')})", lambda: f"CAST({e(st)} AS DATE)", lambda: f"last_day({some(d, st)})",
                lambda: f"make_date(2000 + i8, 1 + u8 % 12, 1 + u16 % 28)"],
            st: [lambda: f"(CAST({some(d, st)} AS TIMESTAMP) {self.pick('+', '-')} {e(iv)})", lambda: f"(CAST({e(st)} AS TIMESTAMPTZ) + up)", lambda: f"({e(d)} + {e(tm)})", lambda: f"CAST({e(st)} AS {self.pick('TIMESTAMP', 'TIMESTAMPTZ')})",
                 lambda: f"date_trunc('{self.pick('year', 'quarter', 'month', 'week', 'day', 'hour', 'minute', 'second', 'milliseconds', 'decade', 'century')}', {e(st)})",
                 lambda: f"timezone('{self.pick('America/New_York', 'Asia/Kolkata', 'UTC')}', {e(st)})"],
            iv: [lambda: f"({self.pick('ts', 'd::TIMESTAMP')} - {self.pick('ts', 'd2::TIMESTAMP')})", lambda: f"({e(iv)} {self.pick('+', '-')} {e(iv)})", lambda: f"({e(iv)} * {self.pick('i8', '2', '-3')})", lambda: f"(-{e(iv)})"],
            tm: [lambda: f"({e(tm)} {self.pick('+', '-')} {e(iv)})", lambda: f"CAST(ts AS TIME)"],
            li: [lambda: f"[{e(i)}, {e(i)}]", lambda: f"({e(li)})[{small()}:{small()}]", lambda: f"list_sort({e(li)})", lambda: f"list_sort(list_distinct({e(li)}))", lambda: f"({e(li)} || {e(li)})"],
            w: [lambda: f"[{e(s)}, {e(s)}]", lambda: f"list_sort({e(w)})", lambda: f"split({e(s)}, {self.pick(f'coalesce({e(s)}, {chr(39) * 2})', chr(39) + '-' + chr(39))})", lambda: f"({e(w)})[{small()}:{small()}]"],
        }[kind]
        return r.choice(special if r.random() < 0.8 else general)()


def same(mine, theirs):
    if mine is None or theirs is None:
        return mine is theirs
    if isinstance(mine, list):
        return isinstance(theirs, list) and len(mine) == len(theirs) and all(map(same, mine, theirs))
    if isinstance(mine, float) or isinstance(theirs, float):
        mine, theirs = float(mine), float(theirs)
        if math.isnan(mine) or math.isnan(theirs):
            return math.isnan(mine) and math.isnan(theirs)
        return mine == theirs or math.isclose(mine, theirs, rel_tol=1e-12, abs_tol=1e-12)
    if isinstance(mine, Decimal) and isinstance(theirs, Decimal) and theirs.as_tuple().exponent > mine.as_tuple().exponent:
        # With 38 digits DuckDB gives up those after the point
        return abs(mine - theirs) <= Decimal(1).scaleb(theirs.as_tuple().exponent)
    if isinstance(mine, datetime) and mine.tzinfo:
        # Python calls an hour that comes twice unequal in another zone
        return mine.timestamp() == theirs.timestamp()
    return mine == theirs


def random_run(seed):
    r = random.Random(seed)
    zone = ["UTC", "Europe/Zurich", "America/New_York"][seed % 3]
    # More than a vector, and not a whole number of them
    t = random_table(r, 150)
    connection = duckdb.connect()
    connection.execute("SET threads = 1")
    connection.execute(f"SET TimeZone = '{zone}'")
    types = ", ".join(f"{c} {k}" for c, k in COLUMNS.items())
    connection.execute(f"CREATE TABLE t ({types})")
    connection.register("rows", t.cast(pa.schema([(f.name, pa.string() if f.type == pa.string_view() else pa.list_(pa.string()) if f.name == "ls" else f.type) for f in t.schema])))
    connection.execute("INSERT INTO t SELECT * FROM rows")
    session = Session(f"CREATE TABLE t ({types});", {"t": t}, zone)
    sizes = random.Random(seed)
    counts, failures = Counter(), []
    for _ in range(QUERIES):
        w = Writer(r)
        kind = w.pick("number", "number", "integer", "text", "text", "bool", "bool", "date", "stamp", "interval", "time", "list", "words")
        text = f"SELECT {w.expr(kind, 3)} AS x FROM t" + (f" WHERE {w.expr('bool', 2)}" if r.random() < 0.2 else "")
        mine = session.run(text, sizes.choice([1, 7, 64, 8192]))
        try:
            theirs = connection.execute(text).to_arrow_table().column(0).to_pylist()
        except duckdb.Error as e:
            theirs = str(e).split("\n")[0]
        except (OverflowError, ValueError) as e:
            # A year after 9999, which we refuse
            theirs = f"a value Python does not have: {e}"
        if mine == "IntervalTooLong":
            counts["Arrow has no room for the interval"] += 1
            continue
        if isinstance(mine, str) or isinstance(theirs, str):
            if isinstance(mine, str) and isinstance(theirs, str):
                counts["both fail"] += 1
            elif re.search(r"Overflow in (\w+ of U?INT|left shift)", str(theirs)):
                # Next to a literal it keeps the type of the column, where ours has room
                counts["only a small type of DuckDB overflows"] += 1
            else:
                who = "we fail" if isinstance(mine, str) else "DuckDB fails"
                message = mine if isinstance(mine, str) else theirs
                counts[who] += 1
                failures.append((text, f"{who}: {message}"))
            continue
        column = mine.column(0)
        column.validate(full=True)
        mine = column.to_pylist()
        if len(mine) != len(theirs):
            counts["different"] += 1
            failures.append((text, f"{len(mine)} rows, not {len(theirs)}"))
            continue
        bad = [i for i, (a, b) in enumerate(zip(mine, theirs)) if not same(a, b)]
        if bad and "AS TIMESTAMPTZ)" in text and all(isinstance(mine[i], datetime) and mine[i].tzinfo and theirs[i] and theirs[i].timestamp() - mine[i].timestamp() == 3600 for i in bad):
            # See differences.tsv
            counts["of a time that happens twice DuckDB takes the second"] += 1
            continue
        counts["different" if bad else "same"] += 1
        if bad:
            failures.append((text, f"different: {len(bad)} rows, as {mine[bad[0]]!r}, DuckDB has {theirs[bad[0]]!r}"))
    return counts, failures


# Random aggregates


def aggregate(w, r, several):
    """An aggregate, and what it is in DuckDB. `several`: there are grouping sets."""
    e = lambda kind, depth=1: w.expr(kind, depth)
    any_kind = lambda: r.choice(["number", "integer", "text", "bool", "date", "stamp", "interval", "time", "list", "words"])
    number = lambda: r.choice(["i8", "i32", "i64", "u64", "d9", "d18", "d38", "(f64 * 2)", e("integer")])
    # Sums of floats that may be infinite or NaN are for expressions
    plain = lambda: r.choice(["i8", "i32", "d9", "d18", "u16", "(i8 / 4)"])
    order = f"i32 {r.choice(['', 'DESC'])} NULLS {r.choice(['FIRST', 'LAST'])}, {ROW}"
    share = r.choice(["0", "0.1", "0.25", "0.5", "0.9", "1"])
    name, args, ordered = r.choice([
        lambda: ("count", "*", ""), lambda: ("count", e(any_kind()), ""), lambda: ("count_if", e("bool"), ""),
        lambda: ("sum", number(), ""), lambda: ("sum", plain(), ""), lambda: ("avg", plain(), ""), lambda: ("avg", number(), ""),
        lambda: (r.choice(["min", "max"]), e(any_kind()), ""), lambda: (r.choice(["min", "max"]), e(any_kind(), 0), ""),
        lambda: (r.choice(["min", "max"]), r.choice(["f32", "f64"]), ""),
        lambda: (r.choice(["arg_min", "arg_max"]), f"{e(any_kind(), 0)}, {ROW}", ""),
        lambda: (r.choice(["first", "last", "any_value"]), e(any_kind(), 0), f" ORDER BY {order}"),
        lambda: (r.choice(["first", "last", "any_value"]), e(any_kind(), 0), ""),
        lambda: (r.choice(["bool_and", "bool_or"]), e("bool"), ""),
        lambda: (r.choice(["stddev_samp", "stddev_pop", "var_samp", "var_pop"]), plain(), ""),
        lambda: (r.choice(["corr", "covar_samp", "covar_pop"]), f"{plain()}, {plain()}", ""),
        lambda: ("median", plain(), ""), lambda: ("quantile_cont", f"{plain()}, {share}", ""),
        lambda: ("quantile_disc", f"{r.choice(['i32', 'd18', 'd', 'ts', 's'])}, {share}", ""),
        lambda: ("string_agg", f"{e('text')}, {r.choice([chr(39) + ', ' + chr(39), chr(39) * 2])}", f" ORDER BY {order}"),
        lambda: ("list", e(any_kind()), f" ORDER BY {order}"), lambda: ("list", e(any_kind()), ""),
        # Few enough to be exact with us. DuckDB always estimates.
        lambda: ("approx_count_distinct", e(any_kind()), ""),
        lambda: ("avg", r.choice(["iv", "up"]), ""),
    ])()
    # From fine groups DuckDB makes coarse ones, so there is no first row
    if several and not ordered and name in ("first", "last", "any_value", "list"):
        ordered = f" ORDER BY {order}"
    distinct = ""
    if name in ("count", "sum", "avg", "min", "max", "median", "bool_or") and args != "*" and "f64" not in args and r.random() < 0.3:
        distinct = "DISTINCT "
    text = f"{name}({distinct}{args}{ordered})"
    theirs = f"count(DISTINCT {args})" if name == "approx_count_distinct" else text
    # A decimal between two others it cuts off
    if name in ("median", "quantile_cont"):
        value, *share_ = args.split(", ")
        theirs = f"{name}({distinct}{', '.join([f'CAST({value} AS DOUBLE)', *share_])})"
    filter = f" FILTER (WHERE {e('bool')})" if r.random() < 0.2 else ""
    # Of no rows theirs is null
    return text + filter, f"coalesce({theirs + filter}, 0)" if name == "count_if" else theirs + filter


# Tells the rows apart
ROW = "id"


def group_by(w, r):
    keys = []
    for _ in range(r.choice([0, 1, 1, 1, 2, 2, 3])):
        kind = r.choice(["number", "integer", "text", "bool", "date", "interval", "time", "list", "words"])
        key = r.choice(["b", "b2", "s", "s2", "i8 % 4", "u8 % 3", "li", "ls", "f64", "f32", "iv", "d9", w.expr(kind, 1)])
        # A constant would be the number of a column
        if key not in keys and any(c in key for c in COLUMNS) and "id" not in key:
            keys.append(key)
    how = r.random()
    if not keys or how < 0.6:
        return keys, ", ".join(keys), False
    if how < 0.75:
        return keys, f"{r.choice(['ROLLUP', 'CUBE'])} ({', '.join(keys)})", True
    sets = [r.sample(keys, r.randint(0, len(keys))) for _ in range(r.randint(1, 4))]
    # All of them, so that each may be selected
    sets.append(keys)
    return keys, f"GROUPING SETS ({', '.join('(' + ', '.join(s) + ')' for s in sets)})", True


def sort_key(row):
    """Any order that both have. Floats are rounded, as sums may differ a little."""

    def plain(v):
        if v is None:
            return ""
        if isinstance(v, (float, Decimal, int)) and not isinstance(v, bool):
            return "nan" if v != v else f"{float(v) + 0.0:.6g}"
        if isinstance(v, list):
            return "[" + ",".join(plain(x) + "." for x in v) + "]"
        if isinstance(v, datetime) and v.tzinfo:
            return str(v.timestamp())
        if isinstance(v, pa.MonthDayNano):
            return str((v.months * 30 + v.days) * 86400 * 10**9 + v.nanoseconds)
        return repr(v)

    return [plain(v) for v in row]


def aggregates_run(seed):
    r = random.Random(1000 + seed)
    zone = ["UTC", "Europe/Zurich"][seed % 2]
    t = random_table(r, r.choice([0, 1, 20, 150, 150, 1000]))
    t = t.append_column(ROW, pa.array(range(len(t)), pa.int32()))
    connection = duckdb.connect()
    connection.execute("SET threads = 1")
    connection.execute(f"SET TimeZone = '{zone}'")
    types = ", ".join(f"{c} {k}" for c, k in {**COLUMNS, ROW: "INTEGER"}.items())
    connection.execute(f"CREATE TABLE t ({types})")
    connection.register("rows", t.cast(pa.schema([(f.name, pa.string() if f.type == pa.string_view() else pa.list_(pa.string()) if f.name == "ls" else f.type) for f in t.schema])))
    connection.execute("INSERT INTO t SELECT * FROM rows")
    session = Session(f"CREATE TABLE t ({types});", {"t": t}, zone)
    sizes = random.Random(seed)
    counts, failures = Counter(), []
    for _ in range(QUERIES // 2):
        w = Writer(r)
        where = f" WHERE {w.expr('bool', 1)}" if r.random() < 0.3 else ""
        rough = set()
        if r.random() < 0.1:
            columns = ", ".join(r.sample(["b", "s", "i8", "li", "iv", "f64", "d", "u8 % 2 AS x", "f32", "ls"], r.randint(1, 3)))
            text = theirs = f"SELECT DISTINCT {columns} FROM t{where}"
        else:
            keys, groups, several = group_by(w, r)
            calls = [aggregate(w, r, several) for _ in range(r.randint(0 if keys else 1, 3))]
            rough = {len(keys) + several + i for i, c in enumerate(calls) if c[0].startswith("approx")}
            grouping = [f"grouping({', '.join(r.sample(keys, r.randint(1, len(keys))))})"] if several else []
            tail = f" FROM t{where}" + (f" GROUP BY {groups}" if groups else "") + (" HAVING count(*) > 1" if r.random() < 0.1 else "")
            text, theirs = (f"SELECT {', '.join([*keys, *grouping, *[c[i] for c in calls]])}{tail}" for i in (0, 1))
        mine = session.run(text, sizes.choice([1, 7, 64, 8192]))
        try:
            expected = connection.sql(theirs).to_arrow_table()
            expected = list(zip(*[c.to_pylist() for c in expected.columns]))
        except (duckdb.Error, OverflowError, ValueError) as e:
            expected = str(e).split("\n")[0]
        if mine == "IntervalTooLong":
            counts["Arrow has no room for the interval"] += 1
            continue
        if isinstance(mine, str) or isinstance(expected, str):
            if isinstance(mine, str) and isinstance(expected, str):
                counts["both fail"] += 1
            elif re.search(r"Overflow in (\w+ of U?INT|left shift)", str(expected)):
                counts["only a small type of DuckDB overflows"] += 1
            else:
                who = "we fail" if isinstance(mine, str) else "DuckDB fails"
                counts[who] += 1
                failures.append((text, f"{who}: {mine if isinstance(mine, str) else expected}"))
            continue
        for column in mine.columns:
            column.validate(full=True)
        mine = list(zip(*[c.to_pylist() for c in mine.columns]))
        if len(mine) != len(expected):
            counts["different"] += 1
            failures.append((text, f"{len(mine)} rows, not {len(expected)}"))
            continue
        mine.sort(key=sort_key)
        expected.sort(key=sort_key)
        bad = [(a, b) for a, b in zip(mine, expected) if not all(near(x, y) or i in rough and y >= 384 and abs(x - y) <= 0.07 * y for i, (x, y) in enumerate(zip(a, b)))]
        counts["different" if bad else "same"] += 1
        if bad:
            failures.append((text, f"different: {len(bad)} of {len(mine)} rows, as {bad[0][0]!r}, DuckDB has {bad[0][1]!r}"))
    return counts, failures


# Random sorts and set operations


def order_text(r):
    """Rows in one order that both must have: at the end `id` tells them apart."""
    w = Writer(r)
    keys = []
    for _ in range(r.choice([1, 1, 2, 3])):
        kind = r.choice(["number", "integer", "text", "bool", "date", "stamp", "interval", "time", "list", "words"])
        # Of results that are nearly equal the order may differ
        key = r.choice(list(COLUMNS)) if r.random() < 0.7 or kind == "number" else w.expr(kind, 1)
        key = r.choice([key] * 9 + ["[s, s2]", "[li, li]", "{'a': i8, 'b': s}", "{'a': li, 'b': f64}"])
        if any(c in key for c in COLUMNS):
            keys.append(f"{key}{r.choice(['', ' ASC', ' DESC'])}{r.choice(['', '', ' NULLS FIRST', ' NULLS LAST'])}")
    by = ", ".join([*keys, f"id{r.choice(['', ' DESC'])}"])
    where = f" WHERE {w.expr('bool', 1)}" if r.random() < 0.2 else ""
    limit = r.choice(["", "", f" LIMIT {r.choice([0, 1, 5, 40, 200])}", f" LIMIT {r.choice([1, 7])} OFFSET {r.choice([1, 30, 500])}", f" OFFSET {r.choice([3, 100])}"])
    if r.random() < 0.1:
        on = r.choice(["i8", "s", "b", "li", "d9"])
        return f"SELECT DISTINCT ON ({on}) {on}, id FROM t{where} ORDER BY {on} {r.choice(['', 'DESC'])}, {by}{limit}"
    return f"SELECT id, {', '.join(r.sample(list(COLUMNS), 2))} FROM t{where} ORDER BY {by}{limit}"


def sets_text(r):
    w = Writer(r)
    alike = r.choices([["i8", "i32", "u8", "i8 % 4", "u8 % 5"], ["d9", "d18", "i8"], ["s", "s2"], ["b", "b2"], ["d", "d2"], ["f64", "f32", "i8"], ["li", "[i8, i32]"], ["iv", "up"], ["ls"], ["tm"]], k=r.choice([1, 1, 2]))
    branch = lambda: f"SELECT {', '.join(r.choice(among) for among in alike)} FROM t" + (f" WHERE {r.choice(['id % 3 = 0', 'id < 40', 'false', 'i8 > 1', w.expr('bool', 1)])}" if r.random() < 0.8 else "")
    text = branch()
    for _ in range(r.choice([1, 1, 2, 3])):
        text += f" {r.choice(['UNION', 'INTERSECT', 'EXCEPT'])}{r.choice(['', ' ALL'])} {branch()}"
    return text


def on_one_table(seed, start, sizes, write, queries=1000, batches=(1, 7, 64, 8192), limits=None):
    r = random.Random(start + seed)
    t = random_table(r, sizes[seed % len(sizes)])
    t = t.append_column(ROW, pa.array(range(len(t)), pa.int32()))
    kinds = ", ".join(f"{c} {k}" for c, k in {**COLUMNS, ROW: "INTEGER"}.items())
    connection = duckdb.connect()
    connection.execute("SET threads = 1")
    connection.execute("SET TimeZone = 'UTC'")
    connection.execute(f"CREATE TABLE t ({kinds})")
    connection.register("rows", t.cast(pa.schema([(f.name, pa.string() if f.type == pa.string_view() else pa.list_(pa.string()) if f.name == "ls" else f.type) for f in t.schema])))
    connection.execute("INSERT INTO t SELECT * FROM rows")
    session = Session(f"CREATE TABLE t ({kinds});", {"t": t})
    counts, failures = Counter(), []
    for i in range(queries):
        what, is_sort, text = write(r, i)
        # Each thread needs some memory
        threads = (1 if "any_value" in text else r.choice([1, 2, 3, 8])) if limits else None
        mine = session.run(text, r.choice(batches), limit=r.choice(limits) * threads if limits else 0, threads=threads)
        if session.spilled():
            what += " on disk"
        try:
            expected = connection.sql(text).to_arrow_table()
            expected = list(zip(*[c.to_pylist() for c in expected.columns]))
        except (duckdb.Error, OverflowError, ValueError) as e:
            expected = str(e).split("\n")[0]
        if mine == "IntervalTooLong":
            counts["Arrow has no room for the interval"] += 1
            continue
        if isinstance(mine, str) or isinstance(expected, str):
            if isinstance(mine, str) and isinstance(expected, str):
                counts["both fail"] += 1
            elif re.search(r"Overflow in (\w+ of U?INT|left shift)", str(expected)):
                counts["only a small type of DuckDB overflows"] += 1
            elif limits and "needs more memory" in str(mine) and "GROUP BY" in text and re.search(r"(list|string_agg|median|quantile_\w+)\(|ORDER BY i32|\(DISTINCT", text):
                # Groups that keep all their rows stay in memory once they are there
                counts["growing groups do not fit"] += 1
            elif limits and "needs more memory" in str(mine) and re.search(r"(=|DISTINCT FROM) y\.id % 3\b(?!000)", text):
                # A third of all rows has the same key
                counts["a key does not fit"] += 1
            elif limits and "needs more memory" in str(mine) and "OVER (PARTITION BY CASE" in text:
                # The nulls, a fifth of all rows, are one partition
                counts["a partition does not fit"] += 1
            elif "WITH ORDINALITY" in text and 'Ambiguous reference to table "u"' in str(expected):
                counts["DuckDB does not number a constant list"] += 1
            elif "ORDER BY non-integer literal" in str(expected):
                counts["DuckDB does not sort by a constant"] += 1
            else:
                counts["one fails"] += 1
                failures.append((text, f"we: {mine if isinstance(mine, str) else 'rows'}, DuckDB: {expected if isinstance(expected, str) else 'rows'}"))
            continue
        found = list(zip(*[c.to_pylist() for c in mine.columns]))
        if not is_sort:
            found.sort(key=sort_key)
            expected.sort(key=sort_key)
        if len(found) == len(expected) and all(all(map(near, a, b)) for a, b in zip(found, expected)):
            counts[f"{what} the same" if found else f"{what} the same, no rows"] += 1
        else:
            counts[f"{what} different"] += 1
            bad = [(a, b) for a, b in zip(found, expected) if not all(map(near, a, b))]
            failures.append((text, f"{len(found)} rows, DuckDB has {len(expected)}: {bad[:1]}"))
    return counts, failures


def order_run(seed):
    def write(r, i):
        return ("sorted", True, order_text(r)) if i % 3 > 0 else ("sets", False, sets_text(r))

    return on_one_table(seed, 3000, [0, 20, 150, 1000, 150, 1000], write)


def many_groups(r):
    w = Writer(r)
    key = f"id % {r.choice([3000, 9000, 20000])}"
    if r.random() < 0.2:
        return f"SELECT DISTINCT {key}, {r.choice(['s', 'li', 'i8', 'd38'])} FROM t"
    several = r.random() < 0.2
    calls = []
    while len(calls) < r.randint(1, 3):
        mine, theirs = aggregate(w, r, several)
        # Those that are written in another way for DuckDB are compared elsewhere,
        # and so are averages of intervals: it rounds them with each row
        if mine == theirs and not re.match(r"avg\((DISTINCT )?(iv|up)\)", mine):
            calls.append(mine)
    other = r.choice(["s", "b", "ls", "iv", "i8"])
    groups = r.choice([f"GROUPING SETS (({key}), ({key}, {other}), ({other}), ())", f"ROLLUP ({key}, {other})"]) if several else r.choice([key, key, f"{key}, {other}"])
    keys = [key, other] if several or other in groups else [key]
    grouping = [f"grouping({', '.join(keys)})"] if several else []
    return f"SELECT {', '.join([*keys, *grouping, *calls])} FROM t GROUP BY {groups}"


def large_joins(r):
    """Joins of the table with itself, where a row has a few partners"""

    def key(n):
        k = r.choice([f"{n}.id", f"{n}.id", f"{n}.id % 7000", f"{n}.id // 2", f"{n}.id * 3", f"CASE WHEN {n}.id % 5 = 0 THEN NULL ELSE {n}.id END"])
        return k

    def on(a, b):
        x, y = key(a), key(b)
        # Few keys with many rows cannot be divided well
        if r.random() < 0.1:
            x, y = f"{a}.id", f"{b}.id % 3"
        elif r.random() < 0.2:
            x, y = f"'number ' || ({x})", f"'number ' || ({y})"
        elif r.random() < 0.2:
            x, y = f"{x}, {a}.id % 2", f"{y}, {b}.id % 2"
        equal = " AND ".join(f"{p} = {q}" for p, q in zip(x.split(", "), y.split(", ")))
        if "NULL" not in x or "NULL" not in y:
            equal = r.choice([equal, equal, equal.replace(" = ", " IS NOT DISTINCT FROM ") if "CASE" not in equal else equal])
        return equal + r.choice(["", "", f" AND {a}.i8 < {b}.i32", f" AND {a}.id <> {b}.id", f" AND {b}.b"])

    kind = r.choice(["JOIN", "JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "SEMI JOIN", "ANTI JOIN"])
    columns = lambda n: f"{n}.id, {n}.{r.choice(['s', 'li', 'd38', 'i8', 'iv'])}"
    text = f"FROM t x {kind} t y ON {on('x', 'y')}"
    names = ["x"] if kind in ("SEMI JOIN", "ANTI JOIN") else ["x", "y"]
    if r.random() < 0.3:
        text += f" {r.choice(['JOIN', 'LEFT JOIN'])} t z ON {names[-1]}.id = z.id"
        names.append("z")
    where = r.choice(["", "", " WHERE x.id % 3 = 0"])
    if r.random() < 0.2:
        return f"SELECT x.id % 5000, count(*), min({names[-1]}.s) {text}{where} GROUP BY 1"
    return f"SELECT {', '.join(map(columns, names))} {text}{where}"


def large_windows(r):
    key = r.choice(["id % 4000", "id // 3", "id % 900, s", "'number ' || (id % 6000)", "CASE WHEN id % 5 = 0 THEN NULL ELSE id // 2 END", "id"])
    calls = [
        "row_number() OVER ({} ORDER BY i32, id)", "sum(i8) OVER ({} ORDER BY id ROWS BETWEEN 3 PRECEDING AND CURRENT ROW)", "max(s) OVER ({})", "lag(li) OVER ({} ORDER BY id DESC)",
        "count(*) OVER ({}, id % 2)", "first_value(s2) OVER ({} ORDER BY d9, id)", "rank() OVER ({} ORDER BY i8)", "sum(d38) OVER ({} ORDER BY i32 RANGE BETWEEN 5 PRECEDING AND 5 FOLLOWING)",
    ]
    calls = [c.format(f"PARTITION BY {key}") for c in r.sample(calls, r.randint(1, 3))]
    return f"SELECT id, {r.choice(['s', 'li', 'd38', 'i8'])}, {', '.join(calls)} FROM t{r.choice(['', '', ' WHERE id % 4 > 0'])}"


def rows_read_twice(r):
    some = lambda n: f"{n}.id, {n}.{r.choice(['s', 'li', 'd38', 'iv'])}"
    text = f"WITH w AS MATERIALIZED (SELECT id, s, li, d38, iv, i32 FROM t{r.choice(['', ' WHERE id % 3 > 0'])}) "
    return text + r.choice([
        lambda: f"SELECT {some('a')}, {some('b')} FROM w a JOIN w b ON a.id = b.id + 1",
        lambda: f"SELECT {some('w')} FROM w WHERE i32 > 3 UNION ALL SELECT {some('w')} FROM w".replace(".li", ".s").replace(".d38", ".s").replace(".iv", ".s"),
        lambda: f"SELECT {some('a')} FROM w a WHERE a.id % 7 = (SELECT count(*) % 7 FROM w)",
        lambda: "SELECT a.i32, count(*), (SELECT max(s) FROM w) FROM w a GROUP BY a.i32",
    ])()


def spill_run(seed):
    """Queries whose rows do not fit into memory"""

    def write(r, i):
        return [lambda: ("groups", False, many_groups(r)), lambda: ("sorted", True, order_text(r)), lambda: ("joined", False, large_joins(r)), lambda: ("windows", False, large_windows(r)), lambda: ("WITH", False, rows_read_twice(r))][i % 5]()

    counts, failures = on_one_table(seed, 14000, [20000], write, 100, (64, 256), (3 << 19, 2 << 20))
    if not any("on disk" in c for c in counts):
        failures.append(("nothing went to disk", dict(counts)))
    return counts, failures


# Random subqueries

ALIKE = [["i8", "i32", "u8"], ["i8", "u8"], ["s", "s2"], ["d", "d2"], ["b", "b2"], ["d9", "i8"], ["f64", "i8"]]


def tie(r, inner, outer):
    """How rows of a subquery belong to a row around it"""
    x, y = (r.choice(k) for k in [r.choice(ALIKE)] * 2)
    a, b = f"{inner}.{x}", f"{r.choice(outer)}.{y}"
    return r.choice([f"{a} = {b}"] * 5 + [f"{a} IS NOT DISTINCT FROM {b}", f"{a} < {b}", f"{a} <> {b}", f"{b} IS NULL", f"({a} = {b} OR {inner}.id = {r.choice(outer)}.id)", f"{inner}.i8 % 3 = {r.choice(outer)}.u8 % 3"])


def rows_text(r, outer, depth, wanted):
    """FROM ... WHERE ... of a subquery, and the name of its table"""
    me = f"q{len(outer)}_{r.randrange(1000)}"
    conditions = [tie(r, me, outer) for _ in range(r.choice([0, 1, 1, 1, 2]))]
    if r.random() < 0.4:
        conditions.append(r.choice([f"{me}.id % 3 = 0", f"{me}.i8 > 1", f"{me}.s IS NOT NULL", "false", f"{me}.id < 12"]))
    if depth > 0 and r.random() < 0.35:
        conditions.append(condition_text(r, [*outer, me], depth - 1))
    source = f"t {me}"
    if r.random() < 0.25:
        other = me + "j"
        kind = r.choice(["JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "LEFT JOIN"])
        source += f" {kind} t {other} ON {other}.{r.choice(['id', 'i8'])} = {me}.id"
        if kind in ("JOIN", "LEFT JOIN") and r.random() < 0.4:
            source += f" AND {tie(r, other, outer)}"
    return f"FROM {source}" + (f" WHERE {' AND '.join(conditions)}" if conditions else ""), me


def value_text(r, outer, depth):
    text, me = rows_text(r, outer, depth, 1)
    x = r.choice(["i8", "i32", "u8"])
    return r.choice([
        lambda: f"(SELECT {r.choice(['count(*)', f'count({me}.{x})', f'sum({me}.{x})', f'min({me}.{x})', f'max({me}.{x}) + 1', f'count(DISTINCT {me}.{x})', f'coalesce(sum({me}.{x}), -5)'])} {text})",
        lambda: f"(SELECT {me}.{x} {text} ORDER BY {me}.id {r.choice(['', 'DESC'])}, {me}.{x} LIMIT 1{r.choice(['', ' OFFSET 1'])})",
        lambda: f"(SELECT count(*) FROM (SELECT {me}.{x} {text} GROUP BY {me}.{x} HAVING count(*) > 1) g)",
        lambda: f"(SELECT count(*) FROM (SELECT DISTINCT {me}.{x}, {me}.s {text}) g)",
        lambda: f"(SELECT sum(n) FROM (SELECT row_number() OVER (PARTITION BY {me}.b ORDER BY {me}.{x}, {me}.id) AS n {text}) g WHERE n < 3)",
        lambda: f"(SELECT {r.choice(outer)}.i8 + count(*) {text})",
    ])()


def condition_text(r, outer, depth):
    kind = r.random()
    if kind < 0.2:
        return f"{r.choice(['', 'NOT '])}EXISTS (SELECT 1 {rows_text(r, outer, depth, 1)[0]})"
    if kind < 0.35:
        return f"{value_text(r, outer, depth)} {r.choice(['=', '<', '>', '<>'])} {r.choice(outer)}.{r.choice(['i8', 'u8', 'i32'])}"
    alike = r.choice(ALIKE)
    text, me = rows_text(r, outer, depth, 1)
    query = f"SELECT {me}.{r.choice(alike)} {text}"
    if r.random() < 0.2:
        text, me = rows_text(r, outer, depth, 1)
        query += f" {r.choice(['UNION', 'UNION ALL', 'INTERSECT', 'EXCEPT'])} SELECT {me}.{r.choice(alike)} {text}"
    left = f"{r.choice(outer)}.{r.choice(alike)}"
    if kind < 0.75:
        return f"{left} {r.choice(['', '', 'NOT '])}IN ({query})"
    return f"{left} {r.choice(['=', '<>', '<', '>', '<=', '>='])} {r.choice(['ANY', 'ALL'])} ({query})"


def subquery_text(r, i):
    shape = r.random()
    if shape < 0.45:
        c = condition_text(r, ["a"], 2)
        c = r.choice([c, c, f"({c} OR a.i8 = 1)", f"a.i8 > 0 AND {c}", f"({c}) IS NULL", f"{c} AND {condition_text(r, ['a'], 1)}"])
        return "conditions", False, f"SELECT a.id FROM t a WHERE {c}"
    if shape < 0.8:
        return "values", False, f"SELECT a.id, {r.choice([value_text, condition_text])(r, ['a'], 2)} AS x FROM t a"
    if shape < 0.85:
        return "values", False, f"SELECT a.i8, sum({value_text(r, ['a'], 1)}) AS x FROM t a GROUP BY a.i8"
    if shape < 0.9:
        return "values", False, f"SELECT a.id, o.id FROM t a LEFT JOIN t o ON a.i8 = o.id AND {condition_text(r, ['o'], 1)}"
    if shape < 0.95:
        return "WITH", False, f"WITH w AS (SELECT id, i8, u8, i32, s, s2, d, d2, b, b2, d9, f64 FROM t WHERE i8 > {r.randrange(4)}) SELECT a.id, {value_text(r, ['a'], 1).replace('FROM t ', 'FROM w ')} FROM w a WHERE {condition_text(r, ['a'], 1).replace('FROM t ', 'FROM w ')}"
    step = r.choice(["n + 1", "n * 2", "(n * 7 + 1) % 50", "n + t.id + 1"])
    source = "w JOIN t ON t.id = n % 20" if "t.id" in step else "w"
    all_ = r.choice(["", " ALL"])
    return "WITH", False, f"WITH RECURSIVE w(n) AS (SELECT id + 1 FROM t WHERE id < {r.randrange(1, 9)} UNION{all_} SELECT {step} FROM {source} WHERE n < {r.randrange(2, 60)}{' AND n < (n * 7 + 1) % 50' if '%' in step and all_ else ''}) SELECT n, count(*) FROM w GROUP BY n"


# Lists, LAMBDA, UNNEST and LATERAL


def lambda_text(r, table, depth=2, around=()):
    """A list of whole numbers. `around`: names that LAMBDAs around it have"""
    def number(names):
        x = lambda: r.choice([*names, *names, f"{table}.i8", f"{table}.u8", "2", "NULL"])
        return r.choice([
            lambda: f"{x()} + {x()}", lambda: f"{x()} * 3", lambda: x(), lambda: f"CASE WHEN {x()} > {x()} THEN {x()} ELSE {x()} END",
            lambda: f"coalesce({x()}, {x()})", lambda: f"length({lambda_text(r, table, depth - 1, names)})" if depth > 0 else x(),
        ])()

    def truth(names):
        x = lambda: r.choice([*names, *names, f"{table}.i8", "1"])
        return r.choice([lambda: f"{x()} > {x()}", lambda: f"{x()} % 2 = 0", lambda: f"{x()} IS NOT NULL", lambda: f"({x()} < 3 OR {table}.b)", lambda: f"{table}.b"])()

    if depth <= 0 or r.random() < 0.25:
        return r.choice([f"{table}.li"] * 4 + [f"[{table}.i8, NULL, 5]", "[1, 2, NULL]", "[]::INTEGER[]", f"list_sort({table}.li)", f"list_transform({table}.ls, LAMBDA w: length(w))"])
    inner = lambda_text(r, table, depth - 1, around)
    x, i = f"x{len(around)}", f"i{len(around)}"
    given, names = r.choice([(x, (*around, x)), (f"{x}, {i}", (*around, x, i))])
    return r.choice([
        lambda: f"list_transform({inner}, LAMBDA {given}: {number(names)})", lambda: f"list_filter({inner}, LAMBDA {given}: {truth(names)})",
        lambda: f"[{number(names)} FOR {given} IN {inner} IF {truth(names)}]", lambda: f"[{number(names)} FOR {given} IN {inner}]",
    ])()


def lists_text(r, i):
    lists = lambda table: lambda_text(r, table, r.choice([0, 1, 2]))
    # DuckDB takes no list without elements here
    reduced = lambda table: f"list_reduce([1, {table}.i8, {table}.u8] || {lists(table)}, LAMBDA a, x: {r.choice(['a + x', 'coalesce(a, 0) - x', 'CASE WHEN x > a THEN x ELSE a END', f'a + {table}.i8'])}{r.choice(['', ', 7'])})"
    shape = r.random()
    if shape < 0.35:
        return "lambdas", False, f"SELECT t.id, {lists('t')} AS x, {r.choice([lists, reduced])('t')} AS y FROM t"
    if shape < 0.4:
        x = lists("t")
        return "lambdas", False, f"SELECT {x} AS x, count(*) FROM t WHERE length({lists('t')}) > 1 GROUP BY {r.choice([x, 'x'])}"
    if shape < 0.6:
        more = r.choice(["", f", unnest({lists('t')}) AS y", ", unnest(t.ls) AS y", f", {lists('t')} AS y"])
        where = r.choice(["", " WHERE t.i8 > 1", " WHERE t.b"])
        return "UNNEST in SELECT", False, r.choice([
            f"SELECT t.id, unnest({lists('t')}) AS x{more} FROM t{where}", f"SELECT DISTINCT unnest({lists('t')}) + 1 AS x FROM t{where}",
            f"SELECT t.i8, count(*), unnest([count(*), sum(t.u8), t.i8]) AS x FROM t{where} GROUP BY t.i8",
            f"SELECT x, count(*) FROM (SELECT unnest({lists('t')}) AS x{more} FROM t{where}) AS g WHERE x > {r.choice([0, 2])} GROUP BY x",
        ])
    word = r.choice(["", "LATERAL "])
    join = r.choice([", {}", " CROSS JOIN {}", " JOIN {} ON {}", " LEFT JOIN {} ON {}", " LEFT JOIN {} ON {}"])
    if shape < 0.75:
        condition = r.choice(["true", "u.x > 1", "u.x = a.i8", "a.b"])
        text = join.format(f"{word}unnest({lists('a')}){r.choice(['', ' WITH ORDINALITY'])} AS u(x)", condition)
        where = r.choice(["", " WHERE u.x > 2", " WHERE a.i8 < 4 AND u.x IS NOT NULL", " WHERE a.id % 3 = 0", " WHERE u.x IN (SELECT i8 FROM t)"])
        return "UNNEST in FROM", False, f"SELECT a.id, u.* FROM t a{text}{where}"
    text, me = rows_text(r, ["a"], r.choice([0, 0, 1]), 1)
    query = r.choice([
        f"SELECT {me}.id, {me}.i8::INTEGER + a.i8 AS n {text}", f"SELECT count(*) AS id, sum({me}.u8) AS n {text}", f"SELECT {me}.i8 AS id, count(*) AS n {text} GROUP BY {me}.i8",
        f"SELECT {me}.id, a.id AS n {text} ORDER BY {me}.i8 DESC, {me}.id LIMIT {r.choice([1, 3])}", "SELECT a.id, a.i8 + 1 AS n", f"SELECT a.i8 AS id, x AS n FROM unnest({lists('a')}) AS u(x) WHERE x > a.i8",
        f"SELECT id, n FROM (SELECT DISTINCT {me}.i8 AS id, {me}.b AS n {text}) AS g", f"SELECT a.id, 1 AS n UNION ALL SELECT {me}.id, a.i8 {text}",
    ])
    text = join.format(f"{word}({query}) AS u", r.choice(["true", "u.id > 1", "u.id = a.i8", "a.b"]))
    if r.random() < 0.3:
        text += f", {word}(SELECT u.id + a.id AS m{r.choice(['', ' WHERE a.b'])}) AS v"
    return "LATERAL", False, r.choice([
        f"SELECT a.id, u.* FROM t a{text}{r.choice(['', ' WHERE a.i8 > 1', ' WHERE u.id < 5'])}",
        f"SELECT o.id, (SELECT count(*) FROM t a{text} WHERE a.i8 = o.i8) AS x FROM t o",
    ])


def lists_run(seed):
    return on_one_table(seed, 9000, [0, 12, 40, 70], lists_text, 500)


# Random windows


def window_text(r, i):
    def over():
        partition = r.choice(["", "", "PARTITION BY i8 % 3 ", "PARTITION BY b ", "PARTITION BY s, b2 ", "PARTITION BY f64 "])
        key = r.choice(["i8", "i32", "d9", "f64", "d", "ts", "u8", "s", "b"])
        order = f"{key}{r.choice(['', ' DESC'])}{r.choice(['', ' NULLS FIRST'])}"
        unit = r.choice(["ROWS", "ROWS", "RANGE", "GROUPS"])
        # Which rows are near is only certain if none are equal.
        whole = unit == "ROWS" or r.random() < 0.5
        distance = lambda: str(r.choice([0, 1, 2, 5, 300]))
        if unit == "RANGE":
            if key in ("s", "b") or (whole and r.random() < 0.9):
                distance = None
            elif key in ("d", "ts"):
                distance = lambda: f"INTERVAL {r.choice([1, 40, 900])} {r.choice(['DAY', 'MONTH'])}"
            elif key in ("d9", "f64"):
                distance = lambda: r.choice(["0.5", "10", "100.25"])
            else:
                distance = lambda: str(r.choice([0, 1, 3, 1000]))
        if whole and not (unit == "RANGE" and distance):
            order += ", id"
        else:
            whole = False
        points = ["UNBOUNDED PRECEDING", *([f"{distance()} PRECEDING"] * 2 if distance else []), "CURRENT ROW", *([f"{distance()} FOLLOWING"] * 2 if distance else []), "UNBOUNDED FOLLOWING"]
        rank = lambda p: ["UNBOUNDED P", "PRECEDING", "CURRENT", "FOLLOWING", "UNBOUNDED F"].index("UNBOUNDED " + p[10] if p.startswith("UNB") else "CURRENT" if p[0] == "C" else p.split()[-1])
        start, end = sorted([r.choice(points[:-1]), r.choice(points[1:])], key=rank)
        if rank(start) == 4 or rank(end) == 0:
            start, end = points[0], points[-1]
        frame = r.choice(["", f" {unit} BETWEEN {start} AND {end}", f" {unit} BETWEEN {start} AND {end}{r.choice(['', ' EXCLUDE CURRENT ROW', ' EXCLUDE GROUP', ' EXCLUDE TIES'])}"])
        return partition, order, frame, whole

    calls = []
    for _ in range(r.choice([1, 1, 2])):
        partition, order, frame, whole = over()
        x = r.choice(["i8", "i32", "d9", "s", "d", "b", "u8"])
        n = r.choice(["i8", "i32", "d9", "f64", "u8"])
        calls.append(r.choice([
            lambda: f"{r.choice(['rank()', 'dense_rank()', 'percent_rank()', 'cume_dist()'])} OVER ({partition}ORDER BY {order})",
            lambda: f"{r.choice(['row_number()', f'ntile({r.choice([1, 3, 7, 500])})', f'lag({x})', f'lead({x}, {r.choice([0, 1, 3, -2])})', f'lag({x}, i8, {x})', f'lead({x}, 2 IGNORE NULLS)'])} OVER ({partition}ORDER BY {order}{'' if whole else ', id'})",
            lambda: f"{r.choice([f'first_value({x})', f'last_value({x})', f'nth_value({x}, 2)', f'first_value({x} IGNORE NULLS)', f'last_value({x} IGNORE NULLS)', f'nth_value({x}, 3 IGNORE NULLS)', f'list({x})', f'string_agg(s, chr(45))'])} OVER ({partition}ORDER BY {order}{'' if whole or 'RANGE' in frame and ('INTERVAL' in frame or any(c.isdigit() for c in frame)) else ', id'}{frame})",
            lambda: f"{r.choice(['count(*)', f'count({x})', f'sum({n})', f'avg({n})', f'min({x})', f'max({x})', f'count(DISTINCT {x})', f'median({n}::DOUBLE)', f'sum({n}) FILTER (WHERE b)', 'bool_or(b)', f'stddev_pop(i8)'])} OVER ({partition}ORDER BY {order}{frame})",
            lambda: f"sum({n}) OVER ({partition.strip()})",
        ])())
    text = ", ".join(calls)
    # Equal rows have no order of their own
    kind = "order of equal rows" if re.search(r"(first_value|last_value|nth_value|list|string_agg)\(", text) and not all(", id" in c for c in calls if re.match(r"(first_value|last_value|nth_value|list|string_agg)\(", c)) else None
    if kind:
        return window_text(r, i)
    where = r.choice(["", "", " WHERE i8 > 0"])
    return "windows", False, f"SELECT id, {text} FROM t{where}"


def subqueries_run(seed):
    return on_one_table(seed, 5000, [0, 12, 40, 70], subquery_text, 400)


def windows_run(seed):
    return on_one_table(seed, 6000, [0, 20, 150, 400], window_text)


# Regular expressions

LETTERS = ["a", "b", "c", "A", "B", "0", "7", "_", " ", "-", ".", "\n", "é", "É", "日", "ß", "k", "K", "\u212a", "s", "\u017f", "i", "\u0131", "Σ", "ς"]


def pattern_text(r, depth=0):
    def one():
        kind = r.randrange(12 if depth < 3 else 8)
        if kind < 4:
            return r.choice([c for c in LETTERS if c not in ".-"])
        if kind == 4:
            return r.choice([".", "\\d", "\\D", "\\w", "\\W", "\\s", "\\S", "\\.", "\\-", "\\x41", "\\x{e9}", "\\n", "\\101", "\\Qa.\\E"])
        if kind == 5:
            return r.choice(["^", "$", "\\b", "\\B", "\\A", "\\z"])
        if kind < 8:
            items = []
            for _ in range(r.randint(1, 3)):
                a, b = sorted(r.choices([c for c in LETTERS if c not in "-\n "], k=2))
                items.append(r.choice([a, a, f"{a}-{b}", "\\d", "\\W", "\\s", "[:alpha:]", "[:^digit:]", "[:punct:]", "-", "\\-", "\\n"]))
            return "[" + r.choice(["", "", "^"]) + "".join(items) + "]"
        inside = pattern_text(r, depth + 1)
        return r.choice(["(", "(", "(?:", "(?i:", "(?s:", "(?U:", "(?m:", "(?i)(", f"(?P<n{r.randrange(10**6)}>"]) + inside + ")"

    def repeated():
        x = one()
        if r.random() < 0.35:
            x += r.choice(["*", "+", "?", "*?", "+?", "??", "{2}", "{1,3}", "{0,2}?", "{2,}", "{0}", "{,2}", "{x"])
        return x

    parts = ["".join(repeated() for _ in range(r.randint(0 if depth else 1, 4))) for _ in range(r.choice([1, 1, 1, 2, 3]))]
    text = "|".join(parts)
    if depth == 0 and r.random() < 0.1:
        # Mostly wrong
        i = r.randint(0, len(text))
        text = text[:i] + r.choice(list("()[]{}*+?\\|^-") + ["(?", "(?i", "\\1", "\\8", "[[:x:]]", "{3,1}", "(?-i)", "(?i-s:"]) + text[i:]
    return text


def regex_run(seed):
    r = random.Random(8000 + seed)
    texts = ["", None] + ["".join(r.choices(LETTERS, k=r.randint(1, 12))) for _ in range(60)]
    ascii_only = [s is not None and s.isascii() for s in texts]
    t = pa.table({"s": pa.array(texts, pa.string_view()), "a": pa.array(ascii_only)})
    connection = duckdb.connect()
    connection.execute("SET threads = 1")
    connection.register("t", pa.table({"s": pa.array(texts, pa.string()), "a": pa.array(ascii_only)}))
    # With it, a(?i:) finds nothing in "a"
    connection.execute("PRAGMA disable_optimizer")
    session = Session("CREATE TABLE t (s VARCHAR, a BOOLEAN);", {"t": t})
    counts, failures = Counter(), []
    for i in range(2500):
        quoted = lambda s: "'" + s.replace("'", "''") + "'"
        pattern = quoted(pattern_text(r))
        options = r.choice(["", "i", "s", "c", "is", "m"])
        with_ = quoted("".join(r.choices(["x", "\\0", "\\1", "\\2", "\\\\", "é"], [4, 4, 2, 1, 1, 1], k=r.randint(0, 3))))
        text = r.choice(
            [
                f"SELECT regexp_matches(s, {pattern}, '{options}'), regexp_full_match(s, {pattern}, '{options}') FROM t",
                f"SELECT regexp_extract(s, {pattern}, {r.choice([0, 0, 1, 2, 3])}, '{options}') FROM t",
                f"SELECT regexp_replace(s, {pattern}, {with_}, '{options}{r.choice(['', 'g', 'g'])}') FROM t",
                f"SELECT s SIMILAR TO {pattern}, s ~ {pattern} FROM t",
            ]
        )
        # RE2 finds \\B in the middle of a character. DuckDB then breaks off, or worse
        if "\\B" in text:
            text += " WHERE a"
        mine = session.run(text)
        try:
            expected = [c.to_pylist() for c in connection.sql(text).to_arrow_table().columns]
        except duckdb.Error as e:
            expected = str(e).split("\n")[0]
        found = mine if isinstance(mine, str) else [c.to_pylist() for c in mine.columns]
        if isinstance(found, str) and isinstance(expected, str):
            counts["both refuse"] += 1
        elif found == expected:
            counts["the same"] += 1
        elif isinstance(found, str) and "nothing comes before" in found and re.search(r"\(\?-?i\)[*+?{]", text):
            counts["we refuse to repeat flags"] += 1
        else:
            counts["different"] += 1
            bad = [(a, b) for a, b in zip(found, expected) for a, b in zip(a, b) if a != b] if isinstance(found, list) and isinstance(expected, list) else (found if isinstance(found, str) else "rows", expected if isinstance(expected, str) else "rows")
            failures.append((repr(text), str(bad[:2])))
    return counts, failures


# Random joins


def join_text(r):
    """Up to four small tables with few values, so that there are partners and nulls."""
    names = "abcd"[: r.choice([2, 2, 2, 3, 3, 4])]
    column = lambda among: f"{r.choice(among)}.{r.choice(['i8', 'i32', 'd9', 's', 'b', 'd', 'f64', 'iv', 'li'])}"

    def condition(left, right):
        kind = r.choice(["i8", "i8", "i32", "s", "s", "d9", "b", "d", "f64", "iv", "li", "ls"])
        x, y = f"{r.choice(left)}.{kind}", f"{right}.{kind}"
        number = lambda: r.choice(["i8", "i32", "d9", "f64"])
        return r.choice([
            lambda: f"{x} = {y}", lambda: f"{x} = {y}", lambda: f"{y} = {x}", lambda: f"{x} IS NOT DISTINCT FROM {y}", lambda: f"{x} < {y}", lambda: f"{x} <> {y}",
            lambda: f"{r.choice(left)}.{number()} = {right}.{number()}", lambda: f"{r.choice(left)}.i8 + 1 = {right}.i32", lambda: f"{right}.b", lambda: f"{r.choice(left)}.i8 > 1",
            lambda: f"length({r.choice(left)}.s) = {right}.i8", lambda: f"({x} = {y} OR {right}.b2)", lambda: f"{r.choice(left)}.i8 % 3 = {right}.i8 % 3", lambda: "false",
            lambda: f"{r.choice(left)}.i8 + {right}.i8 = 3", lambda: f"{r.choice(left)}.i32 = 2",
        ])()

    text, seen, near_by, where = f"t0 AS {names[0]}", [names[0]], [names[0]], []
    for i, n in enumerate(names[1:], 1):
        kind = r.choice([",", "CROSS JOIN", "JOIN", "JOIN", "LEFT JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "SEMI JOIN", "ANTI JOIN"])
        # A comma binds less than JOIN, so ON does not see what stands before it
        on = " AND ".join(condition(seen if kind == "," else near_by, n) for _ in range(r.choice([1, 1, 2, 3])))
        if kind == ",":
            where.append(on)
            near_by = []
        text = f"{text}{kind} t{i} AS {n}" if kind == "," else f"{text} {kind} t{i} AS {n}" + ("" if kind == "CROSS JOIN" else f" ON {on}")
        if kind in ("SEMI JOIN", "ANTI JOIN"):
            continue
        seen.append(n)
        near_by.append(n)
    if r.random() < 0.3:
        where.append(condition(seen, r.choice(seen)))
    where = f" WHERE {' AND '.join(where)}" if where else ""
    return f"SELECT {', '.join([f'{n}.id' for n in seen] + [column(seen)])} FROM {text}{where}"


def using_text(r):
    kind = r.choice(["JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN"])
    names = ", ".join(r.sample(["i8", "s", "b"], r.randint(1, 2)))
    return f"SELECT {names}, a.id, b.id, a.i8, b.i8 FROM t0 AS a {kind} t1 AS b USING ({names})"


def four_tables(r, sizes):
    connection = duckdb.connect()
    connection.execute("SET threads = 1")
    tables, script = {}, ""
    for i in range(4):
        t = random_table(r, r.choice(sizes))
        t = t.append_column(ROW, pa.array(range(len(t)), pa.int32()))
        # Smaller numbers have more partners
        for c in ("i8", "i32"):
            t = t.set_column(t.schema.get_field_index(c), c, pa.array([None if r.random() < 0.15 else r.randrange(-2, 8) for _ in range(len(t))], ARROW[COLUMNS[c]]))
        kinds = ", ".join(f"{c} {k}" for c, k in {**COLUMNS, ROW: "INTEGER"}.items())
        script += f"CREATE TABLE t{i} ({kinds});\n"
        connection.execute(f"CREATE TABLE t{i} ({kinds})")
        connection.register("rows", t.cast(pa.schema([(f.name, pa.string() if f.type == pa.string_view() else pa.list_(pa.string()) if f.name == "ls" else f.type) for f in t.schema])))
        connection.execute(f"INSERT INTO t{i} SELECT * FROM rows")
        tables[f"t{i}"] = t
    connection.execute("CREATE TABLE t AS FROM t3")
    return connection, Session(f"{script}CREATE TABLE t ({kinds});", {**tables, "t": t})


def joins_run(seed):
    r = random.Random(2000 + seed)
    connection, session = four_tables(r, [0, 1, 5, 20, 40])
    counts, failures = Counter(), []
    for _ in range(QUERIES // 2):
        text = using_text(r) if r.random() < 0.1 else join_text(r)
        mine = session.run(text, r.choice([1, 7, 64, 8192]))
        try:
            result = connection.sql(text).to_arrow_table()
            expected = list(zip(*[c.to_pylist() for c in result.columns]))
        except duckdb.Error as e:
            expected = str(e).split("\n")[0]
        if isinstance(mine, str) or isinstance(expected, str):
            both = isinstance(mine, str) and isinstance(expected, str)
            if not both and str(expected).startswith("Not implemented Error"):
                counts["DuckDB cannot"] += 1
                continue
            counts["both fail" if both else "one fails"] += 1
            if not both:
                failures.append((text, f"we: {mine if isinstance(mine, str) else 'rows'}, DuckDB: {expected if isinstance(expected, str) else 'rows'}"))
            continue
        found = list(zip(*[c.to_pylist() for c in mine.columns]))
        found.sort(key=sort_key)
        expected.sort(key=sort_key)
        if len(found) == len(expected) and all(all(map(near, a, b)) for a, b in zip(found, expected)):
            counts["same" if found else "same, no rows"] += 1
        else:
            counts["different"] += 1
            failures.append((text, f"{len(found)} rows, DuckDB has {len(expected)}: {[a for a in found if a not in expected][:2]} instead of {[a for a in expected if a not in found][:2]}"))
    return counts, failures


# Plans before and after the optimizer

BASE = {"i8": "n", "i32": "n", "id": "n", "s": "s", "s2": "s", "b": "b", "b2": "b", "d9": "m", "f64": "f", "d": "d"}


class Relation:
    """Writes queries within queries. Columns have a name and a kind."""

    def __init__(self, r):
        self.r, self.count, self.ctes = r, 0, []

    def name(self, letter="c"):
        self.count += 1
        return f"{letter}{self.count}"

    def value(self, columns, depth=1):
        """An expression, and its kind"""
        r = self.r
        c, kind = r.choice(columns)
        if depth == 0 or r.random() < 0.4:
            return (c, kind) if r.random() < 0.9 else r.choice([("1", "n"), ("NULL::BIGINT", "n"), ("'a'", "s"), ("true", "b"), ("2 + 3", "n"), ("1 // 0", "n"), ("lower('B')", "s")])
        x, y = (self.value(columns, depth - 1) for _ in range(2))
        if x[1] == "n":
            n = y[0] if y[1] == "n" else "3"
            return r.choice([(f"({x[0]} % 100 + {n} % 7)", "n"), (f"({x[0]} % 9 * 2)", "n"), (f"coalesce({x[0]}, {n})", "n"), (f"CASE WHEN {x[0]} > 1 THEN {n} ELSE 0 END", "n"), (f"(100 // {x[0]})", "n"), (f"CASE WHEN {x[0]} <> 0 THEN 7 // {x[0]} END", "n")])
        if x[1] == "s":
            return r.choice([(f"upper({x[0]})", "s"), (f"length({x[0]})", "n"), (f"({x[0]} || 'x')", "s"), (f"coalesce({x[0]}, 'none')", "s"), (f"TRY_CAST({x[0]} AS DATE)", "d")])
        return r.choice([(f"({x[0]} IS NULL)", "b"), (f"CAST({x[0]} AS VARCHAR)", "s"), x])

    def condition(self, columns, depth=1):
        r = self.r
        if depth > 0 and r.random() < 0.25:
            a, b = self.condition(columns, depth - 1), self.condition(columns, depth - 1)
            return r.choice([f"({a} AND {b})", f"({a} OR {b})", f"NOT ({a})", f"(({a} AND {b}) OR ({a} AND {self.condition(columns, 0)}))"])
        x, kind = self.value(columns, r.choice([0, 0, 1]))
        others = [c for c, k in columns if k == kind]
        if others and r.random() < 0.3:
            return f"{x} {r.choice(['=', '<', '>=', '<>', 'IS NOT DISTINCT FROM', 'IS DISTINCT FROM'])} {r.choice(others)}"
        if kind == "n":
            return f"{x} {r.choice(['= 1', '= 2', '> 1', '< 3', '<> 0', 'IN (1, 2, NULL)', 'IS NULL', 'IS NOT NULL', '= 1 + 1', '> NULL', 'BETWEEN 0 AND 4'])}"
        if kind == "s":
            return f"{x} {r.choice(['> ' + chr(39) + 'b' + chr(39), 'IS NOT NULL', 'LIKE ' + chr(39) + '%a%' + chr(39), '= lower(' + chr(39) + 'A' + chr(39) + ')'])}"
        if kind == "b":
            return r.choice([x, f"NOT {x}", f"{x} IS NULL", f"({x} OR 1 = 1)", f"({x} AND 1 = 2)"])
        return f"{x} IS {r.choice(['', 'NOT '])}NULL"

    def where(self, columns, chance=0.5):
        return f" WHERE {self.condition(columns, 2)}" if self.r.random() < chance else ""

    def table(self):
        r = self.r
        me = self.name("t")
        return f"t{r.randrange(4)} AS {me}", [(f"{me}.{c}", k) for c, k in BASE.items()]

    def source(self, depth):
        """Something for FROM, and its columns"""
        r = self.r
        if depth == 0 or r.random() < 0.15:
            return self.table()
        if r.random() < 0.45:
            (a, x), (b, y) = self.source(depth - 1), self.source(r.choice([0, depth - 1]))
            kind = r.choice(["CROSS JOIN", "JOIN", "JOIN", "LEFT JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "SEMI JOIN", "ANTI JOIN"])
            pairs = [(p, q) for p, k in x for q, l in y if k == l and k != "f"]
            on = [f"{p} {r.choice(['=', '=', '=', 'IS NOT DISTINCT FROM'])} {q}" for p, q in r.sample(pairs, min(len(pairs), r.choice([1, 1, 2])))] or ["true"]
            if r.random() < 0.3:
                on.append(self.condition(x + y))
            return f"({a} {kind} {b}{'' if kind == 'CROSS JOIN' else ' ON ' + ' AND '.join(on)})", x if kind in ("SEMI JOIN", "ANTI JOIN") else x + y
        text, columns = self.query(depth - 1)
        me = self.name("q")
        if r.random() < 0.2:
            self.ctes.append(f"{me}w AS {r.choice(['', '', 'MATERIALIZED '])}({text})")
            text = f"{me}w"
            if r.random() < 0.4:
                on = " AND ".join(f"{me}.{c} IS NOT DISTINCT FROM {me}b.{c}" for c, _ in columns[:2])
                return f"({text} AS {me} {r.choice(['JOIN', 'LEFT JOIN'])} {text} AS {me}b ON {on})", [(f"{m}.{c}", k) for m in (me, me + "b") for c, k in columns]
            return f"{text} AS {me}", [(f"{me}.{c}", k) for c, k in columns]
        return f"({text}) AS {me}", [(f"{me}.{c}", k) for c, k in columns]

    def items(self, values):
        names = [(self.name(), k) for _, k in values]
        return ", ".join(f"{x} AS {n}" for (x, _), (n, _) in zip(values, names)), names

    def query(self, depth):
        r = self.r
        source, columns = self.source(depth)
        shape = r.random()
        few = lambda: [self.value(columns) for _ in range(r.randint(1, 4))]
        if shape < 0.35:
            items, names = self.items(few())
            return f"SELECT {items} FROM {source}{self.where(columns)}", names
        if shape < 0.6:
            keys = r.sample(plain := [c for c in columns if c[1] != "f"], min(len(plain), r.choice([0, 1, 1, 2]))) if r.random() < 0.8 else [v for v in [self.value(columns)] if "." in v[0]]
            n = lambda: next((x for x, k in (self.value(columns) for _ in range(20)) if k == "n"), "1")
            v = lambda: r.choice(columns)
            calls = []
            for _ in range(r.randint(1, 4)):
                c, k = v()
                calls.append(r.choice([("count(*)", "n"), (f"count({c})", "n"), (f"sum({n()})::BIGINT", "n"), (f"min({c})", k), (f"max({c})", k), (f"count(DISTINCT {c})", "n"), (f"sum({n()}) FILTER (WHERE {self.condition(columns, 0)})::BIGINT", "n")]))
            items, names = self.items(keys + calls)
            by = ", ".join(k for k, _ in keys)
            if by:
                by = " GROUP BY " + r.choice([by, by, by, f"ROLLUP ({by})", f"GROUPING SETS (({by}), ({keys[0][0]}))"])
            having = f" HAVING {r.choice(['count(*) > 1', *(f'{k} IS NOT NULL' for k, _ in keys)])}" if by and r.random() < 0.3 else ""
            return f"SELECT {items} FROM {source}{self.where(columns)}{by}{having}", names
        if shape < 0.72:
            items, names = self.items(few())
            return f"SELECT DISTINCT {items} FROM {source}{self.where(columns)}", names
        if shape < 0.87:
            values = few()
            items, names = self.items(values)
            parts = [f"SELECT {items} FROM {source}{self.where(columns)}"]
            other, theirs = self.source(depth - 1 if depth > 0 else 0)
            same_kind = [r.choice([c for c, k in theirs if k == kind] or ["NULL"]) for _, kind in values]
            parts.append(f"SELECT {', '.join(same_kind)} FROM {other}{self.where(theirs)}")
            return f" {r.choice(['UNION ALL', 'UNION ALL', 'UNION', 'INTERSECT', 'EXCEPT', 'EXCEPT ALL'])} ".join(parts), names
        by, over = r.choice([c for c in columns if c[1] != "f"] or [("1", "n")]), r.choice(columns)
        items, names = self.items([by, *few(), (f"count({over[0]}) OVER (PARTITION BY {by[0]})", "n"), (f"min({over[0]}) OVER (PARTITION BY {by[0]}, {over[0]} IS NULL)", over[1])])
        return f"SELECT {items} FROM {source}{self.where(columns)}", names

    def text(self):
        r = self.r
        text, columns = self.query(r.choice([1, 2, 2, 3]))
        # Often not all columns are read, and there is a condition above
        kept = r.sample(columns, r.randint(1, len(columns)))
        text = f"SELECT {r.choice([', '.join(c for c, _ in kept)] * 3 + ['count(*)'])} FROM ({text}) AS top{self.where(columns, 0.7)}"
        return (f"WITH {', '.join(self.ctes)} " if self.ctes else "") + text


def rows_of(batch):
    return sorted(zip(*[c.to_pylist() for c in batch.columns]), key=sort_key)


def alike(a, b):
    return len(a) == len(b) and all(all(map(near, x, y)) for x, y in zip(a, b))


def optimizer_run(seed):
    r = random.Random(8000 + seed)
    connection, session = four_tables(r, [0, 1, 4, 9, 9, 14])
    # Without the optimizer a mistake is found that DuckDB has as well
    connection.execute("PRAGMA disable_optimizer")
    counts, failures = Counter(), []
    for i in range(QUERIES):
        text = [lambda: join_text(r), lambda: subquery_text(r, i)[2], lambda: window_text(r, i)[2]][i % 10]() if i % 10 < 3 else Relation(r).text()
        size = r.choice([1, 7, 64, 8192])
        after, before = session.run(text, size), session.run(text, size, optimize=False)
        if isinstance(before, str):
            if isinstance(after, str) and before.split(":")[0] != "run":
                counts["refused"] += 1
                failures.append((text, before))
            else:
                counts["both fail" if isinstance(after, str) else "only the original fails"] += 1
            continue
        if isinstance(after, str):
            counts["only the new plan fails"] += 1
            failures.append((text, after))
            continue
        a, b = rows_of(after), rows_of(before)
        if not alike(a, b):
            counts["different"] += 1
            failures.append((text, f"{len(a)} rows, before {len(b)}: {[x for x in a if x not in b][:2]} instead of {[x for x in b if x not in a][:2]}"))
            continue
        counts["the same" if a else "the same, no rows"] += 1
        try:
            result = connection.sql(text).to_arrow_table()
            theirs = sorted(zip(*[c.to_pylist() for c in result.columns]), key=sort_key)
        except (duckdb.Error, OverflowError, ValueError) as e:
            counts["DuckDB fails"] += 1
            continue
        counts["as DuckDB" if alike(a, theirs) else "not as DuckDB"] += 1
        if not alike(a, theirs):
            failures.append((text, f"both ways {len(a)} rows, DuckDB has {len(theirs)}: {[x for x in a if x not in theirs][:2]} instead of {[x for x in theirs if x not in a][:2]}"))
    return counts, failures


def near(mine, theirs):
    """The order in which floats are added is not said."""
    if isinstance(mine, float) and isinstance(theirs, (float, Decimal)) and math.isfinite(mine):
        return math.isclose(mine, float(theirs), rel_tol=1e-9, abs_tol=1e-9)
    if isinstance(mine, pa.MonthDayNano) and isinstance(theirs, pa.MonthDayNano):
        # Equal ones are one group, whichever came first. Averages of DuckDB are
        # rounded on the way, ours are not.
        a, b = ((v.months * 30 + v.days) * 86400 * 10**9 + v.nanoseconds for v in (mine, theirs))
        return abs(a - b) <= 1_000_000
    return same(mine, theirs)


def threads_text(r):
    """A query, and whether the order of its rows is known."""
    big = f"range({r.choice([1, 100, 3000, 20000] * 10 + [200000])}) g(n)"
    source = r.choice([
        f"(SELECT n, n % {r.choice([1, 7, 900, 5000, 150000])} AS k, CASE WHEN n % 3 = 0 THEN NULL ELSE n % 11 END AS v, 'text ' || (n % {r.choice([3, 2000])}) AS s FROM {big})",
        "(SELECT i32 AS n, i8 AS k, i32 AS v, s FROM t1)",
    ])
    where = r.choice(["", " WHERE v > 4", " WHERE n % 2 = 0 AND s <> 'text 1'", " WHERE k < 0"])
    calls = ["count(*)", "count(v)", "sum(v)", "avg(v)", "min(s)", "max(s)", "min(n)", "stddev(v)", "corr(v, n)", "bool_or(v > 3)", "bool_and(v > 3)", "arg_min(s, n)", "arg_max(n, n)", "approx_count_distinct(n)", "count(DISTINCT v)", "sum(n) FILTER (WHERE v < 5)", "median(n)", "first(n)", "last(s)", "list(n)", "string_agg(s, ',')"]
    some = ", ".join(r.sample(calls, r.randint(1, 5)))
    division = r.choice(["n", "n", "n", f"n // (n - {r.choice([50, 2500])})", "CAST(s AS INTEGER)"])
    return r.choice([
        lambda: (f"SELECT n, k, v, s FROM {source}{where}", True),
        lambda: (f"SELECT n, s FROM {source}{where} LIMIT {r.choice([1, 10, 5000])} OFFSET {r.choice([0, 3, 900])}", True),
        lambda: (f"SELECT {division} FROM {source}{where}", True),
        lambda: (f"SELECT {division} FROM {source}{where} LIMIT {r.choice([1, 40])}", True),
        lambda: (f"SELECT x.n, y.s FROM {source} x JOIN {source} y ON x.n = y.n AND x.k <= y.k", True),
        # Rows without a partner come after the others of their piece
        lambda: (f"SELECT x.n, y.s FROM {source} x {r.choice(['LEFT', 'RIGHT', 'FULL'])} JOIN {source} y ON x.n = y.n AND x.k <= y.k", False),
        lambda: (f"SELECT x.n FROM {source} x WHERE {r.choice(['', 'NOT '])}EXISTS (SELECT 1 FROM {source} y WHERE x.k = y.n)", True),
        lambda: (f"SELECT n FROM {source}{where} UNION ALL SELECT k FROM {source} UNION ALL SELECT 1", True),
        lambda: (f"SELECT {some} FROM {source}{where}", True),
        lambda: (f"SELECT k, {some}, any_value(n) IS NULL, any_value(k) IS NOT DISTINCT FROM k FROM {source}{where} GROUP BY k", False),
        lambda: (f"SELECT s, k, {some} FROM {source}{where} GROUP BY {r.choice(['ROLLUP (s, k)', 'CUBE (s, k)', 's, k', 'GROUPING SETS ((s), (k), ())'])}", False),
        lambda: (f"SELECT DISTINCT k, v FROM {source}{where}", False),
        lambda: (f"WITH w AS MATERIALIZED (SELECT k, count(*) c FROM {source} GROUP BY k) SELECT x.k, x.c, y.c FROM w x JOIN w y ON x.k = y.k", False),
        lambda: (f"SELECT k, sum(n) FROM (SELECT k, n FROM {source} UNION ALL SELECT DISTINCT k, 5 FROM {source}) GROUP BY k", False),
    ])()


def threads_run(seed):
    r = random.Random(9000 + seed)
    _, session = four_tables(r, [0, 1, 4, 9, 9, 14])
    counts, failures = Counter(), []
    for i in range(QUERIES // 4):
        text, is_ordered = threads_text(r)
        size, threads = r.choice([1, 7, 64, 1024]), r.choice([2, 3, 8, 16])
        if "20000" in text:
            size = max(size, 64)
        if "200000" in text:
            size = 8192
        many, one = session.run(text, size, threads=threads), session.run(text, size, threads=1)
        if isinstance(one, str) or isinstance(many, str):
            counts["both fail alike" if one == many else "fail differently"] += 1
            if one != many:
                failures.append((text, f"{threads} threads, batches of {size}: {str(many)[:200]}\n  one: {str(one)[:200]}"))
            continue
        a, b = (list(zip(*[c.to_pylist() for c in x.columns])) if is_ordered else rows_of(x) for x in (many, one))
        counts["the same" if alike(a, b) else "different"] += 1
        if not alike(a, b):
            failures.append((text, f"{threads} threads, batches of {size}: {len(a)} rows, one {len(b)}: {[(x, y) for x, y in zip(a, b) if not all(map(near, x, y))][:2]}"))
    return counts, failures


# Functions, each with arguments of its own

NEW = {
    # Name: kinds of the arguments
    **{n: ["f"] for n in ("sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "cot", "even", "gamma", "lgamma", "isfinite", "signbit", "to_timestamp")},
    **{n: ["f", "f"] for n in ("nextafter", "fdiv", "fmod")},
    "factorial": ["tiny"], "gcd": ["int", "int"], "lcm": ["int", "int"],
    **{n: ["s", "s"] for n in ("levenshtein", "editdist3", "damerau_levenshtein", "hamming", "jaccard", "jaro_similarity", "jaro_winkler_similarity")},
    **{n: ["s"] for n in ("sha1", "sha256", "hex", "bin", "url_encode", "url_decode", "bit_length", "unicode", "ord", "regexp_escape", "parse_filename", "encode", "unhex", "from_hex", "from_base64")},
    **{n: ["long"] for n in ("hex", "to_hex", "bin", "to_binary", "format_bytes", "formatReadableDecimalSize", "make_timestamp")},
    **{n: ["blob"] for n in ("to_base64", "base64", "decode", "sha256")},
    "{} GLOB {}": ["ab", "glob"], "{} NOT GLOB {}": ["s", "glob"],
    "translate": ["s", "s", "s"], "parse_filename ": ["s", "bool"], "jaro_similarity ": ["s", "s", "share"], "jaro_winkler_similarity ": ["s", "s", "share"],
    **{n + suffix: [kind] for n in ("century", "decade", "millennium", "era", "isoyear", "yearweek", "dayname", "monthname", "julian", "epoch_us", "epoch_ns", "epoch_ms", "days_in_month") for suffix, kind in (("", "d"), (" ", "ts"), ("  ", "tz"))},
    **{n + "   ": ["iv"] for n in ("century", "decade", "millennium")},
    "make_time": ["hour", "sixty", "second"], "make_timestamp ": ["year", "month", "dayno", "hour", "sixty", "second"],
    **{"to_" + n: ["small"] for n in ("microseconds", "milliseconds", "seconds", "minutes", "hours", "days", "weeks", "months", "quarters", "years", "decades", "centuries", "millennia")},
}
# Of lists and maps
LISTS = [
    *[f"{f}({{}}, {{}})" for f in ["list_append", "array_push_back", "list_position", "array_has"]], "list_resize({}, abs({}))",
    *[f"{f}({{}})" for f in ["list_reverse", "list_unique", "array_pop_back", "array_pop_front", "list_grade_up", "list_reverse_sort", "list_sum", "list_avg", "list_count", "list_min", "list_max", "list_first", "list_last", "list_any_value", "list_median",
        "list_product", "list_entropy", "list_stddev_pop", "list_var_samp", "list_bit_or", "list_bit_xor", "list_string_agg", "list_approx_count_distinct", "list_sem", "list_mad"]],
    "list_prepend({1}, {0})", "array_push_front({}, {})", "list_resize({}, abs({}), 7)", "list_grade_up({}, 'desc')", "list_sort({}, 'desc')", "list_sort({}, 'desc', 'nulls first')", "list_sort({}, 'asc', 'nulls first')", "array_to_string({}, '-')",
    "list_aggregate({}, 'string_agg', '|')", "list_aggregate({}, 'quantile_cont', 0.3)", "list_aggregate({}, 'max')", "list_bool_and(list_transform({}, LAMBDA x: x > 0))", "list_bool_or(list_transform({}, LAMBDA x: x > 0))",
    "range({1})", "range({1}, 5)", "generate_series({1}, 6, 2)", "generate_series(5, {1}, -2)", "list_sum(list_filter({}, LAMBDA x: x > {}))", "list_inner_product([{1}, 2, 3]::DOUBLE[], [4, 5, {1}])", "list_distance([{1}, 2, 3]::DOUBLE[], [4, 5, {1}])",
    "list_cosine_similarity(range(1, 12)::DOUBLE[], range({1} + 1, {1} + 12)::DOUBLE[])", "list_cosine_similarity([1, 2]::FLOAT[], [{1}, 4]::FLOAT[])::DOUBLE", "list_negative_inner_product([{1}, 2]::DOUBLE[], [4, 5])", "list_cosine_distance([1, 2, 3]::DOUBLE[], [4, 5, {1}])",
    "map_contains(MAP {{1: 2, 3: 4}}, {1})", "map_extract(MAP {{1: 2, 3: 4}}, {1})", "map_extract_value(MAP {{1: 2, 3: 4}}, {1})", "map_contains_value(MAP {{1: 2, 3: 4}}, {1})", "map_contains_entry(MAP {{1: 2, 3: 4}}, {1}, 4)", "map_values(map_from_entries([{{'k': 1, 'v': {1}}}]))",
    "add({1}, 1)", "multiply({1}, 2)", "subtract({1}, 2)",
]
TWO_LISTS = [f"{f}({{}}, {{}})" for f in ["list_concat", "array_cat", "list_has_any", "list_has_all"]] + ["list_sort(list_intersect({}, {}))", "flatten([{}, {}])", "list_where({}, list_transform({}, LAMBDA x: coalesce(x > 0, true)))", "list_select({}, list_filter({}, LAMBDA x: x <> 0))", "list_concat({}, {}, [8])"]
NEW |= {name: ("list", "element") for name in LISTS} | {name: ("list", "list") for name in TWO_LISTS}
NEW_AGGREGATES = {
    **{n: ["int"] for n in ("bit_and", "bit_or", "bit_xor", "entropy", "mode")}, "mode ": ["s"], "entropy ": ["s"],
    **{n: ["tenth"] for n in ("product", "sem", "skewness", "kurtosis", "kurtosis_pop", "mad", "fsum", "favg", "kahan_sum")}, "geomean": ["share"],
    **{n: ["tenth", "tenth"] for n in ("regr_avgx", "regr_avgy", "regr_count", "regr_intercept", "regr_r2", "regr_slope", "regr_sxx", "regr_sxy", "regr_syy", "wavg")},
}
NEW_KINDS = {
    "f": ("DOUBLE", lambda r: r.choice([0.0, -0.0, 1.0, -1.0, 0.5, 2.0, 1e300, math.inf, -math.inf, math.nan, r.uniform(-3, 3), r.uniform(-60, 60)])),
    "small": ("BIGINT", lambda r: r.choice([0, 1, 33, -1, r.randrange(-40, 40)])),
    "tiny": ("INTEGER", lambda r: r.randrange(-3, 36)),
    "int": ("BIGINT", lambda r: r.choice([0, 1, -1, r.randrange(-60, 60), r.randrange(-10**6, 10**6)])),
    "long": ("BIGINT", lambda r: r.choice([0, 1, -1, 1023, 1024, 1536, 10**6, 2**62, -(2**40), r.randrange(-2**r.randrange(1, 50), 2**50)])),
    "s": ("VARCHAR", lambda r: r.choice([*WORDS, "martha", "marhta", "kitten", "sitting", "DIXON", "DICKSONX", "abcdef", "4A6f", "f", "YWJj", "YQ==", "a/b.c/d.tar.gz", "\\x\\y.z", "%41%zz%", "%C3%A4", "".join(r.choice("abcAB%. ") for _ in range(r.randrange(9)))])),
    "ab": ("VARCHAR", lambda r: "".join(r.choice("abcä-]![*") for _ in range(r.randrange(5)))),
    "glob": ("VARCHAR", lambda r: "".join(r.choice(["a", "b", "ä", "*", "*", "?", "[a-c]", "[!a]", "[a-", "[]a]", "[!]]", "[b-a]", "[-a]", "[!", "\\", "\\*", "\\[", "]", "-", "[ä]", "[a-ä]", "[", "[^a]"]) for _ in range(r.randrange(1, 5)))),
    "blob": ("BLOB", lambda r: r.choice([b"", b"abc", "ä".encode(), bytes(r.randrange(256) for _ in range(r.randrange(8)))])),
    "bool": ("BOOLEAN", lambda r: r.random() < 0.5), "share": ("DOUBLE", lambda r: r.choice([0.5, 0.75, 0.9, 1.0, r.random() + 0.01])),
    "tenth": ("DOUBLE", lambda r: r.choice([1.0, 2.0, r.randrange(-50, 50) / 8])),
    "d": ("DATE", lambda r: r.choice([date(1, 1, 1), date(2000, 12, 31), date(2001, 1, 1), date(1900, 1, 1), date(9999, 12, 31), date(1970, 1, 1) + timedelta(days=r.randrange(-60000, 60000))])),
    "ts": ("TIMESTAMP", lambda r: value(r, "TIMESTAMP")), "tz": ("TIMESTAMP WITH TIME ZONE", lambda r: value(r, "TIMESTAMP")), "iv": ("INTERVAL", lambda r: pa.MonthDayNano([r.randrange(-30000, 30000), 0, 0])),
    "hour": ("BIGINT", lambda r: r.randrange(24)), "sixty": ("BIGINT", lambda r: r.randrange(61)), "second": ("DOUBLE", lambda r: r.randrange(61 * 8) / 8),
    "year": ("BIGINT", lambda r: r.randrange(1900, 2100)), "month": ("BIGINT", lambda r: r.randrange(1, 14)), "dayno": ("BIGINT", lambda r: r.randrange(1, 33)),
}

NEW_KINDS |= {"list": ("INTEGER[]", lambda r: [r.choice([None, 0, 1, 2, 3, -2, 5]) for _ in range(r.choice([0, 1, 2, 3, 6]))]), "element": ("INTEGER", lambda r: r.randrange(-1, 8))}


def functions_run(seed):
    """Row by row, so that one that fails hides no other"""
    r, counts, failures = random.Random(seed), Counter(), []
    zone = ["UTC", "Europe/Zurich"][seed % 2]
    connection = duckdb.connect()
    connection.execute(f"SET TimeZone = '{zone}'")
    arrow = {**ARROW, "BLOB": pa.binary(), "VARCHAR": pa.string()}
    ours = {**ARROW, "BLOB": pa.binary_view()}

    def both(calls, kinds, rows, tail=""):
        names = [f"a{i}" for i in range(len(kinds))] + ["k"]
        kinds = [NEW_KINDS[k][0] for k in kinds] + ["BIGINT"]
        t = pa.table({n: pa.array([row[i] for row in rows], arrow[k]) for i, (n, k) in enumerate(zip(names, kinds))})
        session = Session(f"CREATE TABLE t ({', '.join(map(' '.join, zip(names, kinds)))});", {"t": t.cast(pa.schema([(n, ours[k]) for n, k in zip(names, kinds)]))}, zone)
        connection.register("t", t)
        text = f"SELECT {calls} FROM t{tail}"
        mine = session.run(text, threads=r.choice([1, 3]))
        try:
            theirs = connection.sql(text).to_arrow_table()
            theirs = list(zip(*[c.to_pylist() for c in theirs.columns]))
        except (duckdb.Error, OverflowError, ValueError) as e:
            theirs = f"{type(e).__name__}: {str(e).splitlines()[0]}"
        return text, mine if isinstance(mine, str) else list(zip(*[c.to_pylist() for c in mine.columns])), theirs

    def is_mode(rows, found):
        """Of several that come as often any will do."""
        for k, v in found:
            often = Counter(x for x, group in rows if group == k and x is not None)
            if v is None and often or v is not None and often[v] < max(often.values()):
                return False
        return True

    def judge(name, given, mine, theirs):
        if isinstance(mine, str) or isinstance(theirs, str):
            alike = isinstance(mine, str) and isinstance(theirs, str)
        else:
            alike = len(mine) == len(theirs) and (is_mode(given, mine) if "mode(" in name else all(all(map(near, a, b)) for a, b in zip(sorted(mine, key=sort_key), sorted(theirs, key=sort_key))))
        counts[name] += alike and not isinstance(mine, str)
        counts["both fail" if alike and isinstance(mine, str) else "the same" if alike else "different"] += 1
        if not alike:
            if not isinstance(mine, str) and not isinstance(theirs, str):
                found = list(zip(sorted(mine, key=sort_key), sorted(theirs, key=sort_key)))
                mine, theirs = zip(*[(a, b) for a, b in found if not all(map(near, a, b))][:3] or [(len(mine), len(theirs))])
            failures.append((name, str(given)[:200], f"{str(mine)[:200]}, DuckDB has {str(theirs)[:200]}"))

    for name, kinds in NEW.items():
        rows = [tuple(None if k != "bool" and r.random() < 0.04 else NEW_KINDS[k][1](r) for k in kinds) + (0,) for _ in range(60)]
        call = name.format("a0", "a1") if "{" in name else f"{name.strip()}({', '.join(f'a{i}' for i in range(len(kinds)))})"
        text, mine, theirs = both(call, kinds, rows)
        if not isinstance(mine, str) and not isinstance(theirs, str):
            judge(text, "all", mine, theirs)
            continue
        for row in rows[:12]:
            _, mine, theirs = both(call, kinds, [row])
            judge(text, row, mine, theirs)
    for name, kinds in NEW_AGGREGATES.items():
        for _ in range(4):
            rows = [tuple(None if r.random() < 0.1 else NEW_KINDS[k][1](r) for k in kinds) + (r.randrange(8),) for _ in range(r.choice([1, 5, 40, 300]))]
            call = f"{name.strip()}({', '.join(f'a{i}' for i in range(len(kinds)))})"
            text, mine, theirs = both(f"k, {call}", kinds, rows, " GROUP BY k")
            judge(text, rows, mine, theirs)
    return counts, failures


# Forms of statements on the tables t (id, num, s, li) and u (id, num). `!` compares the names of columns too.
FORMS = r"""
array(select id from t order by id desc)
array(select num from t where id > 900)
id, array(select num from u where u.id = t.id order by num) from t
id, length(array(select s from u where u.num < t.num)) from t
(id, num) = (1, 10), (id, num) <> (1, 10), (id, num) < (3, 10), (num, id) >= (10, 2) from t
(id, num) in ((1, 10), (2, null), (3, 4)) from t
(id, num) not in ((1, 10), (3, 4)) from t
(id, num) between (1, 10) and (4, 0) from t
(id, num) is distinct from (1, null) from t
(id, num) in (select id, num from u) from t
(id, s)[1], (id, s)[2], row(id, s)[2], struct_extract((id, s), 1), struct_extract({'a': id}, 'a') from t
id from t where (id, num) = (3, 30)
(1, null) = (1, null), (1, null) = (1, 2), (1, 2) < (1, null), (1, null) < (1, 3)
id = any([1, 2]), id > all([1, 2]), id < any([null, 3]), id = any(li), num > all(li) from t
1 = any([]), 1 = all([])
id from t where id <> all([1, 2, 3])
!columns(*) from t
!min(columns(*)), count(id) as n from t
!columns('n|s') from t
!columns('^(.)(.*)$') as 'x_\2_\1' from t
!columns(* exclude (s, li)) + columns(* exclude (s, li)) from t
!columns(* exclude (s, li)) + 1 as same from t
!columns(['id', 's']) from t
!columns(t.*), u.id as other from t join u on t.id = u.id
!columns(* replace (id + 1 as id)) from t
!sum(columns(* exclude (s, li))) over () from t
!max(columns('id|num')) as 'max_\0' from t group by s
!coalesce(*columns(['num', 'id'])) as c from t
!greatest(*columns('id|num'), 5) as c from t
!* like 'n%' from t
!* not like 'n%' from t
!* ilike 'N%' from t
!* similar to 'n.*|id' from t
!* not similar to 'n.*|id' from t
!* glob 'n*' from t
* from t where columns(*) is not null
* from t where columns('id|num') > 3
id from t where not (columns('id|num') > 3)
try(10 // num), try(s::int), try(1 // 0), try('a'::int) from t
try(id // (id - 2)) from t
coalesce(try(s::int), -1) from t
sum(try(id // (num - 10))) from t
id from t where try(10 // (id - 1) > 2)
try(list_sum([num, id])) from t
try([id // (id - 1)]) from t
try(columns('id|num') // 0) from t
f.id, f.num from t f where (f.id, f.num) in ((1, 10))
id from t order by id, num limit 50%
id from t order by id, num limit 34 percent offset 1
id from t order by id, num limit 0.5%
id from t order by id, num limit 100% offset 3
count(*) from (from t limit 7%)
count(*) from (from t limit 29%)
count(*) from (from t limit 57.3%)
count(*) from (from t limit 101%)
count(*) from (from t limit 0%)
id from (from t order by id, num limit 40%) where id > 1
!* from (from t order by all) a positional join (from u order by all) b
a.id, b.id, c.x from (from t order by all) a positional join (from u order by all) b positional join (values (1), (2)) c(x) where c.x = 2
count(*), count(a.id), count(b.id) from t a positional join u b
count(*) from t using sample 3
count(*) from t tablesample 4 rows
count(*) from t tablesample 0%
count(*) from t tablesample 100%
count(*) from t using sample reservoir(50%)
count(distinct i) from (from range(5000) r(i) using sample 700 rows)
count(*) between 4500 and 5500 from range(50000) r(i) using sample 10% (bernoulli)
count(*) = 0 from range(3000000) r(i) where i < 1 using sample 2 rows
count(distinct random()) from t
r = r, r >= 0 and r < 1 from (select random() as r from t)
random() = random() from t
count(*) from (select random() as r from t) where r < 0.5 and r >= 0.5
bool_and(r >= before) from (select r, lag(r, 1, 0) over (order by n) as before from (select r, row_number() over () as n from (select random() as r from t order by r)))
count(*) between 2150 and 2850 from range(5000) where random() < 0.5
""".strip().split("\n")


def forms_run(seed):
    r, counts, failures = random.Random(seed), Counter(), []
    connection = duckdb.connect()
    for _ in range(12):
        null = lambda v: None if r.random() < 0.15 else v
        n, m = r.choice([1, 5, 9, 200, 5000]), r.choice([0, 4, 60])
        t = pa.table({
            "id": pa.array([i if n < 10 else r.randrange(300) for i in range(1, n + 1)], pa.int64()), "num": pa.array([null(r.choice([10, 20, 30, i])) for i in range(n)], pa.int64()),
            "s": pa.array([null(r.choice(["a", "b", "12", " 7", ""])) for _ in range(n)], pa.string()), "li": pa.array([null([null(r.randrange(9)) for _ in range(r.randrange(4))]) for _ in range(n)], pa.list_(pa.int64())),
        })
        u = pa.table({"id": pa.array([r.randrange(1, 9) for _ in range(m)], pa.int64()), "num": pa.array([null(r.randrange(40)) for _ in range(m)], pa.int64())})
        ours = t.cast(pa.schema([("id", pa.int64()), ("num", pa.int64()), ("s", pa.string_view()), ("li", pa.list_(pa.int64()))]))
        session = Session("CREATE TABLE t (id BIGINT, num BIGINT, s VARCHAR, li BIGINT[]); CREATE TABLE u (id BIGINT, num BIGINT);", {"t": ours, "u": u}, "UTC")
        connection.register("t", t)
        connection.register("u", u)
        for form in FORMS:
            text = "SELECT " + form.lstrip("!")
            mine = session.run(text, threads=r.choice([1, 3]))
            try:
                theirs = connection.sql(text)
                names, theirs = theirs.columns, theirs.fetchall()
            except duckdb.Error as e:
                theirs = str(e).splitlines()[0]
            if isinstance(mine, str) or isinstance(theirs, str):
                alike = isinstance(mine, str) and isinstance(theirs, str)
                what = mine if isinstance(mine, str) else "rows"
            else:
                found = list(zip(*[c.to_pylist() for c in mine.columns])) if mine.num_columns else []
                alike = len(found) == len(theirs) and all(all(map(near, a, b)) for a, b in zip(sorted(found, key=sort_key), sorted(theirs, key=sort_key)))
                what = str(found)[:200]
                if form[0] == "!" and mine.column_names != names:
                    alike, what, theirs = False, mine.column_names, names
            counts["different" if not alike else "both fail" if isinstance(mine, str) else "the same"] += 1
            if not alike:
                failures.append((text, f"{what}, DuckDB has {str(theirs)[:200]}"))
    return counts, failures


QUERIES = 2000
SEED = int(os.environ.get("SEED", 0))


def main():
    parts = [a for a in sys.argv[1:] if a != "-v"] or ["values", "sqllogictest", "random", "aggregates", "joins", "joins-1", "joins-2", "order", "order-1", "order-2", "selects", "subqueries", "lists", "windows", "regex", "optimizer", "threads", "spill", "functions"]
    failed = check_values() if "values" in parts else 0
    with ProcessPoolExecutor() as pool:
        for name in parts:
            if name == "values":
                continue
            if name in SUITES:
                results = pool.map(logic_file, corpus(name))
            else:
                results = pool.map({"random": random_run, "aggregates": aggregates_run, "joins": joins_run, "order": order_run, "subqueries": subqueries_run, "lists": lists_run, "windows": windows_run, "regex": regex_run, "optimizer": optimizer_run, "threads": threads_run, "spill": spill_run, "functions": functions_run, "forms": forms_run}[name], range(SEED, SEED + 12))
            counts, shown = Counter(), 0
            for count, failures in results:
                counts.update(count)
                failed += len(failures)
                for failure in failures:
                    if shown < (400 if "-v" in sys.argv else 40):
                        shown += 1
                        print(*failure, sep="\n  ")
            for text in [k for k in counts if k.startswith("SELECT ")]:
                if counts.pop(text) == 0:
                    failed += 1
                    print(text, "never gave a value", sep="\n  ")
            print(f"{name}:", dict(counts))
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
