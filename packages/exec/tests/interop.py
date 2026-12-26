"""Compares values with DuckDB's, and with the answers of sqllogictest."""

import ctypes
import hashlib
import io
import math
import os
import random
import re
import sys
import tarfile
import urllib.request
from collections import Counter
from datetime import date, datetime, time, timedelta
from decimal import Decimal
from multiprocessing import Pool
from pathlib import Path

import duckdb
import pyarrow as pa

COMMIT = "c93ac416f05635ff5cc490009add936d9753d01d"
CORPUS = Path.home() / f".cache/scalake/sqllogictest-{COMMIT}"
PACKAGE = Path(__file__).parent.parent
lib = ctypes.CDLL(str(PACKAGE / "zig-out/lib/libinterop.so"))
lib.open.restype = ctypes.c_void_p
lib.load.restype = ctypes.c_bool
lib.run.restype = ctypes.c_char_p


class Session:
    def __init__(self, script, tables, zone="UTC"):
        self.handle = ctypes.c_void_p(lib.open(script.encode(), zone.encode()))
        assert self.handle, script
        for name, table in tables.items():
            batch = table.combine_chunks().to_batches()[0]
            schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
            batch._export_to_c(ctypes.addressof(array), ctypes.addressof(schema))
            assert lib.load(self.handle, name.encode(), schema, array), name

    def run(self, text):
        """A batch, or the message."""
        schema, array = ctypes.create_string_buffer(72), ctypes.create_string_buffer(80)
        if error := lib.run(self.handle, text.encode(), schema, array):
            return error.decode()
        return pa.RecordBatch._import_from_c(ctypes.addressof(array), ctypes.addressof(schema))


# sqllogictest


def corpus():
    """Only the part that is about expressions."""
    if not CORPUS.exists():
        url = f"https://codeload.github.com/gregrahn/sqllogictest/tar.gz/{COMMIT}"
        with urllib.request.urlopen(url) as response:
            data = response.read()
        partial = CORPUS.with_suffix(".partial")
        partial.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            for member in tar:
                if "/test/random/expr/" in member.name and member.isfile():
                    (partial / Path(member.name).name).write_bytes(tar.extractfile(member).read())
        partial.rename(CORPUS)
    return sorted(CORPUS.glob("*.test"))


def shown(value, kind):
    if value is None:
        return "NULL"
    if kind == "I":
        return str(int(value))
    return f"{value:.3f}" if kind == "R" else str(value) or "(empty)"


# Where the answers follow other rules than ours, by the start of the query
OTHER_RULES = {
    "SELECT DISTINCT + 20 + CAST ( 6 AS REAL ) // - 32 AS col2": "a REAL is divided as such",
    "SELECT - 42 // CAST ( + - 96 AS REAL ) + + - 46": "a REAL is divided as such",
    "SELECT - 99 + - CAST ( NULL AS INTEGER ) - 38 * - 58 * + ( + - 87 ) * - 80 * - 99 // - 22 * + 80": "every integer has 64 bits",
}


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
            text = lines[1]
            if text.startswith("CREATE"):
                script.append(text + ";")
                rows[text.split("(")[0].split()[-1]] = []
            else:
                name, values = re.fullmatch(r"INSERT INTO (\w+) VALUES\((.*)\)", text).groups()
                rows[name].append([int(v) for v in values.split(",")])
        else:
            if session is None:
                tables = {n: pa.table({f"col{i}": pa.array(c, pa.int32()) for i, c in enumerate(zip(*r))}) for n, r in rows.items()}
                session = Session("\n".join(script), tables)
            split = lines.index("----")
            # They divide whole numbers with /
            text = "\n".join(lines[1:split]).replace("/", "//")
            result = session.run(text)
            if result == "not yet":
                counts["need aggregates or joins"] += 1
                continue
            # SQLite has NULL there
            if text in OTHER_RULES or isinstance(result, str) and result.startswith("run: division by zero"):
                counts["other rules"] += 1
                continue
            if isinstance(result, str):
                counts["failed"] += 1
                failures.append((path.name, text, result))
                continue
            columns = [[shown(v, k) for v in column.to_pylist()] for k, column in zip(head[1], result.columns)]
            found = list(zip(*columns))
            if "rowsort" in head:
                found.sort()
            values = [v for row in found for v in row]
            if "valuesort" in head:
                values.sort()
            if len(values) > threshold:
                values = [f"{len(values)} values hashing to {hashlib.md5(''.join(v + chr(10) for v in values).encode()).hexdigest()}"]
            if values == lines[split + 1 :]:
                counts["right"] += 1
            else:
                counts["wrong"] += 1
                failures.append((path.name, text, f"{values[:9]} instead of {lines[split + 1:][:9]}"))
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
    counts, failures = Counter(), []
    for _ in range(QUERIES):
        w = Writer(r)
        kind = w.pick("number", "number", "integer", "text", "text", "bool", "bool", "date", "stamp", "interval", "time", "list", "words")
        text = f"SELECT {w.expr(kind, 3)} AS x FROM t" + (f" WHERE {w.expr('bool', 2)}" if r.random() < 0.2 else "")
        mine = session.run(text)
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
        counts["different" if bad else "same"] += 1
        if bad:
            failures.append((text, f"different: {len(bad)} rows, as {mine[bad[0]]!r}, DuckDB has {theirs[bad[0]]!r}"))
    return counts, failures


QUERIES = 2000
SEED = int(os.environ.get("SEED", 0))


def main():
    parts = [a for a in sys.argv[1:] if a != "-v"] or ["values", "sqllogictest", "random"]
    failed = check_values() if "values" in parts else 0
    with Pool() as pool:
        for name in parts:
            if name == "values":
                continue
            results = pool.imap_unordered(logic_file, corpus()) if name == "sqllogictest" else pool.imap_unordered(random_run, range(SEED, SEED + 12))
            counts, shown = Counter(), 0
            for count, failures in results:
                counts += count
                failed += len(failures)
                for failure in failures:
                    if shown < (400 if "-v" in sys.argv else 40):
                        shown += 1
                        print(*failure, sep="\n  ")
            print(f"{name}:", dict(counts))
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
