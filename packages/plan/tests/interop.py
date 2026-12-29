"""Compares the names and types of our results with those of DuckDB."""

import ctypes
import json
import random
import re
import sys
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import duckdb

PACKAGE = Path(__file__).parent.parent
suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(PACKAGE / f"zig-out/lib/libinterop.{suffix}"))
lib.open.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.open.restype = ctypes.c_void_p
lib.bind.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p]
lib.free.argtypes = [ctypes.c_void_p, ctypes.c_size_t]


def tables(script):
    source = script.encode()
    memory = lib.open(source, len(source))
    assert memory, script
    return memory


def ours(memory, text):
    source = text.encode()
    data, size = ctypes.c_void_p(), ctypes.c_size_t()
    lib.bind(memory, source, len(source), ctypes.byref(data), ctypes.byref(size))
    try:
        return json.loads(ctypes.string_at(data, size.value))
    finally:
        lib.free(data, size.value)


def benchmark(name):
    connection = duckdb.connect()
    connection.execute(f"INSTALL {name}; LOAD {name}")
    connection.execute("CALL dbgen(sf=0)" if name == "tpch" else "CALL dsdgen(sf=0)")
    script = "\n".join(r[0] for r in connection.execute("SELECT sql FROM duckdb_tables() ORDER BY table_name").fetchall())
    queries = connection.execute(f"SELECT query_nr, query FROM {name}_queries() ORDER BY 1").fetchall()
    return connection, script, queries


DECIMAL = re.compile(r"DECIMAL\((\d+),(\d+)\)")


def same_type(mine, theirs):
    """Equal, but for differences on purpose."""
    # HUGEINT is no type of ours. How many digits a decimal needs we count
    # differently: main() checks that the values fit.
    theirs = theirs.replace("HUGEINT", "DECIMAL(38,0)").replace('"', "")
    # At 38 digits DuckDB gives up those after the point
    if (a := DECIMAL.search(mine)) and (b := DECIMAL.search(theirs)) and b[1] == "38" and int(a[2]) > int(b[2]):
        theirs = theirs.replace(b[0], a[0])
    mine, theirs = (DECIMAL.sub(r"DECIMAL(\2)", t) for t in (mine, theirs))
    # FLOAT has no room for the digits of an INTEGER or DECIMAL next to it.
    # A lone NULL is an INTEGER.
    # An integer literal next to a column is one more INTEGER, where DuckDB makes
    # it as small as the column and then has no room for the result.
    return (
        mine == theirs
        or mine == re.sub(r"\bFLOAT\b", "DOUBLE", theirs)
        or (mine, theirs) == ("INTEGER", "NULL")
        or WHOLE.sub("INT", mine) == WHOLE.sub("INT", theirs)
    )


INTEGER = re.compile(r"\bU?(TINYINT|SMALLINT|INTEGER|BIGINT)\b")
WHOLE = re.compile(INTEGER.pattern + r"|DECIMAL\(0\)")
BITS = {"TINYINT": 8, "SMALLINT": 16, "INTEGER": 32, "BIGINT": 64}


def fits(value, type):
    if value is None:
        return True
    if d := DECIMAL.fullmatch(type):
        return abs(value) < 10 ** (int(d[1]) - int(d[2]))
    if i := INTEGER.fullmatch(type):
        bits = BITS[i[1]]
        return 0 <= value < 2**bits if type[0] == "U" else -(2 ** (bits - 1)) <= value < 2 ** (bits - 1)
    return True


def compare(connection, memory, text):
    """None if both agree."""
    try:
        theirs = [(r[0], r[1]) for r in connection.execute("DESCRIBE " + text).fetchall()]
    except duckdb.Error as e:
        theirs = str(e)
    result = ours(memory, text)
    if "columns" not in result:
        return None if isinstance(theirs, str) else f"we refuse: {result.get('fault') or result['syntax']}"
    if isinstance(theirs, str):
        return f"DuckDB refuses: {theirs}"
    mine = result["columns"]
    if len(mine) != len(theirs):
        return f"{len(mine)} columns, DuckDB has {len(theirs)}"
    for column, (m, u) in zip(mine, theirs):
        n, t = column["name"], column["type"]
        # DuckDB gives up exact numbers for // and % of large decimals, and has a
        # DOUBLE for the part of a date that is always null
        if u == "DOUBLE" and (("//" in m or "%" in m) and t.startswith("DECIMAL") or "date_part(" in m and t == "BIGINT"):
            continue
        # Expressions without an alias are called differently
        if n != m and re.fullmatch(r"[a-z_]\w*", m) and m not in ("true", "false") or not same_type(t, u):
            return f"{n} {t}, DuckDB has {m} {u}"
    return None


GOLDEN = PACKAGE / "src/golden"


def record():
    """Writes src/golden: read the changes before you commit them."""
    _, script, queries = benchmark("tpch")
    (GOLDEN / "schema.sql").write_text(script + "\n")
    memory = tables(script)
    sections = []
    for number, text in queries:
        text = text.strip()
        sections.append(f"-- Q{number}\n{text}\n----\n{ours(memory, text)['plan']}")
    (GOLDEN / "tpch.txt").write_text("\n".join(sections))
    small = tables("create table t (a int not null, b varchar, c decimal(9,2)); create table u (a int, d date)")
    for name, memory, key in ("errors.txt", memory, "fault"), ("plans.txt", small, "plan"):
        old = (GOLDEN / name).read_text()
        lines = []
        # New ones can be added as single lines
        for section in old.split("\n\n") if "----" in old else old.splitlines():
            text = section.split("\n----\n")[0].strip()
            result = ours(memory, text)
            assert key in result, (text, result)
            lines.append(f"{text}\n----\n{result[key].strip()}\n")
        (GOLDEN / name).write_text("\n".join(lines))


COLUMNS = {
    "i8": "TINYINT", "i16": "SMALLINT", "i32": "INTEGER", "i64": "BIGINT",
    "u8": "UTINYINT", "u16": "USMALLINT", "u32": "UINTEGER", "u64": "UBIGINT",
    "f32": "FLOAT", "f64": "DOUBLE", "d9": "DECIMAL(9,2)", "d18": "DECIMAL(18,4)", "d38": "DECIMAL(38,6)",
    "s": "VARCHAR", "s2": "VARCHAR", "b": "BOOLEAN", "d": "DATE", "ts": "TIMESTAMP",
    "tz": "TIMESTAMP WITH TIME ZONE", "tm": "TIME", "iv": "INTERVAL", "li": "INTEGER[]", "ls": "VARCHAR[]",
}
KINDS = {
    "number": ["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64", "d9", "d18", "d38"],
    "integer": ["i8", "i16", "i32", "i64", "u8", "u16", "u32"],
    "text": ["s", "s2"], "bool": ["b"], "date": ["d"], "stamp": ["ts", "tz", "d"],
    "interval": ["iv"], "time": ["tm"], "list": ["li"],
}
VALUES = {
    "number": ["0", "1", "2", "3"], "text": ["'a'", "'b'", "''", "'12'"], "bool": ["true", "false"],
    "date": ["DATE '2024-02-29'", "DATE '1999-12-31'"], "stamp": ["TIMESTAMP '2024-02-29 12:30:00'", "TIMESTAMP '2001-01-01'"],
    "interval": ["INTERVAL 1 DAY", "INTERVAL '2 months'"], "time": ["TIME '12:34:56'"], "list": ["[1, 2]", "[3]"],
}
KIND_OF = {c: k for k, cs in KINDS.items() if k not in ("integer", "stamp") for c in cs} | {"ts": "stamp", "tz": "stamp", "ls": "list"}


def random_tables():
    """Table t allows nulls and has some, table n allows none."""
    r = random.Random(7)
    script = "\n".join(
        f"CREATE TABLE {t} ({', '.join(f'{c} {k}{null}' for c, k in COLUMNS.items())});" for t, null in (("t", ""), ("n", " NOT NULL")))
    connection = duckdb.connect()
    connection.execute("SET TimeZone = 'UTC'")
    connection.execute(script)
    for table in "t", "n":
        for _ in range(8):
            values = []
            for c, k in COLUMNS.items():
                v = r.choice(VALUES[KIND_OF[c]])
                if c == "ls":
                    v = "['x', 'y']"
                values.append("NULL" if table == "t" and r.random() < 0.3 else v)
            connection.execute(f"INSERT INTO {table} VALUES ({', '.join(values)})")
    return connection, script


class Writer:
    """Writes queries that mostly mean something."""

    def __init__(self, r):
        self.r = r
        self.tables = ["t"]
        self.pure = False
        self.grouped = False

    def pick(self, *options):
        return self.r.choice(options)

    def column(self, kind):
        return f"{self.r.choice(self.tables)}.{self.r.choice(KINDS[kind])}"

    def literal(self, kind):
        r = self.r
        return r.choice({
            "number": ["1", "0", "300", "3000000000", "1.5", "0.05", "12345.678", "1e3", "-7", "-2.25"],
            "integer": ["1", "2", "300", "-1"],
            "text": ["'a'", "''", "'12'"], "bool": ["true", "false"],
            "date": ["DATE '2024-01-31'", "current_date"], "stamp": ["TIMESTAMP '2024-01-31 10:00:00'", "now()", "TIMESTAMPTZ '2024-01-31 10:00:00+00'"],
            "interval": ["INTERVAL 1 DAY", "INTERVAL '3 hours'"], "time": ["TIME '10:00:00'"], "list": ["[1, NULL]", "[1.5, 2]"],
        }[kind])

    def expr(self, kind, depth, null=False):
        """NULL alone stands only where the others give it a type."""
        r = self.r
        if null and r.random() < 0.15:
            return "NULL"
        if depth <= 0 or r.random() < 0.25:
            return self.column(kind) if r.random() < 0.7 else self.literal(kind)
        e = lambda k: self.expr(k, depth - 1)
        null = lambda k: self.expr(k, depth - 1, True)
        n, i, s, b, d, st, iv, tm, li = "number", "integer", "text", "bool", "date", "stamp", "interval", "time", "list"
        general = [
            lambda: f"CASE WHEN {e(b)} THEN {e(kind)} ELSE {null(kind)} END",
            lambda: f"CASE WHEN {e(b)} THEN {e(kind)} END",
            lambda: f"CASE {e(s)} WHEN {e(s)} THEN {e(kind)} ELSE {e(kind)} END",
            lambda: f"coalesce({null(kind)}, {e(kind)})",
            lambda: f"nullif({e(kind)}, {e(kind)})",
            lambda: f"if({null(b)}, {null(kind)}, {e(kind)})",
        ]
        special = {
            n: [lambda: f"({e(n)} {self.pick('+', '-', '*', '/', '%', '//')} {e(n)})"] * 5 + [
                lambda: f"(-{e(n)})", lambda: f"{self.pick('abs', 'sqrt', 'exp', 'sign')}({e(n)})",
                lambda: f"{self.pick('ceil', 'floor', 'round', 'trunc')}({e(n)} * 1.5)", lambda: f"round({e(n)} * 1.5, {self.pick(0, 1, 2)})", lambda: f"length({e(s)})", lambda: e(i),
                lambda: f"({e(d)} - {e(d)})", lambda: f"greatest({e(n)}, {e(n)})", lambda: f"least({e(n)}, {e(n)}, {e(n)})",
                lambda: f"extract({self.pick('year', 'month', 'day', 'dow', 'quarter', 'week')} FROM {self.pick(e(d), e(st))})",
                lambda: f"position({e(s)} IN {e(s)})", lambda: f"CAST({e(n)} AS {self.pick('DOUBLE', 'DECIMAL(20,3)', 'BIGINT', 'FLOAT')})",
                lambda: f"TRY_CAST({e(s)} AS {self.pick('INTEGER', 'DOUBLE', 'DECIMAL(9,2)')})", lambda: f"({e(n)} ^ 2)",
            ],
            i: [lambda: f"({e(i)} {self.pick('+', '-', '*', '%', '//')} {e(i)})", lambda: f"abs({e(i)})"],
            s: [lambda: f"({e(s)} || {self.pick(e(s), e(n), e(d))})", lambda: f"{self.pick('upper', 'lower', 'trim', 'ltrim', 'reverse')}({e(s)})",
                lambda: f"substring({e(s)}, {self.pick(1, 2)}, {self.pick(1, 2)})", lambda: f"CAST({e(self.pick(n, d, st, b, s))} AS VARCHAR)",
                lambda: f"concat({e(s)}, {e(n)})", lambda: f"concat_ws('-', {e(s)}, {e(s)})", lambda: f"replace({e(s)}, 'a', {e(s)})",
                lambda: f"{self.pick('left', 'right', 'repeat')}({e(s)}, 2)", lambda: f"min({e(s)}) OVER ()" if not self.pure else e(s)],
            b: [lambda: f"({(k := self.pick(n, n, s, d, st, iv, tm)) and e(k)} {self.pick('=', '<>', '<', '<=', '>', '>=')} {e(k)})"] * 4 + [
                lambda: f"({e(b)} {self.pick('AND', 'OR')} {e(b)})", lambda: f"(NOT {e(b)})",
                lambda: f"({e(self.pick(n, s, d, li))} IS {self.pick('', 'NOT ')}NULL)", lambda: f"({e(b)} IS {self.pick('TRUE', 'NOT FALSE', 'NOT TRUE')})",
                lambda: f"({(k := self.pick(n, s, st)) and e(k)} IS {self.pick('', 'NOT ')}DISTINCT FROM {e(k)})",
                lambda: f"({(k := self.pick(n, s, d)) and e(k)} {self.pick('', 'NOT ')}IN ({e(k)}, {e(k)}))",
                lambda: f"({(k := self.pick(n, d, st)) and e(k)} BETWEEN {e(k)} AND {e(k)})",
                lambda: f"({e(s)} {self.pick('LIKE', 'NOT LIKE', 'ILIKE')} {e(s)})", lambda: f"starts_with({e(s)}, {e(s)})",
                lambda: f"({(k := self.pick(n, s)) and e(k)} IN (SELECT x.{r.choice(KINDS[k])} FROM t x))",
                lambda: f"EXISTS (SELECT 1 FROM t x WHERE x.i32 = {self.column(n)})",
            ],
            d: [lambda: f"({e(d)} {self.pick('+', '-')} {self.pick('1', self.column(i))})", lambda: f"CAST({e(st)} AS DATE)"],
            st: [lambda: f"({e(self.pick(d, st))} {self.pick('+', '-')} {e(iv)})", lambda: f"date_trunc('{self.pick('month', 'hour')}', {e(st)})", lambda: f"({e(d)} + {e(tm)})"],
            iv: [lambda: f"({e(st)} - CAST({e(st)} AS TIMESTAMP))", lambda: f"({e(iv)} + {e(iv)})", lambda: f"({e(iv)} * {e(i)})", lambda: f"(-{e(iv)})"],
            tm: [lambda: f"({e(tm)} + {e(iv)})"],
            li: [lambda: f"[{e(n)}, {e(n)}]", lambda: f"({e(li)})[1:2]", lambda: f"list_distinct({e(li)})"],
        }[kind]
        while True:
            text = r.choice(special if r.random() < 0.75 else general)()
            # A subquery in SELECT is another one than in GROUP BY, for us
            if not (self.grouped and "SELECT" in text):
                return text

    def any(self, depth=2):
        return self.expr(self.pick("number", "number", "number", "text", "bool", "date", "stamp", "interval", "time", "list"), depth)

    def aggregate(self):
        inner = self.expr("number", 1)
        return self.pick(
            f"sum({inner})", f"avg({inner})", f"min({self.any(1)})", f"max({self.any(1)})", "count(*)", f"count({self.any(1)})",
            f"count(DISTINCT {inner})", f"stddev({inner})", f"string_agg({self.expr('text', 1)}, ',')", f"any_value({self.any(1)})",
            f"sum({inner}) FILTER (WHERE {self.expr('bool', 1)})", f"bool_and({self.expr('bool', 1)})", "median(" + self.column("integer") + ")",
            f"list({self.any(1)})", f"arg_max({self.any(1)}, {inner})",
        )

    def window(self):
        part = self.pick("", f"PARTITION BY {self.column('integer')}")
        order = f"ORDER BY {self.column('integer')}, {self.column('text')}"
        frame = self.pick("", "", "ROWS BETWEEN 1 PRECEDING AND CURRENT ROW", "ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING")
        call = self.pick("row_number()", "rank()", "dense_rank()", "ntile(3)", "percent_rank()", f"lag({self.any(1)})", f"lead({self.column('number')}, 2, 0)")
        if self.r.random() < 0.5:
            return f"{call} OVER ({part} {order})"
        return f"{self.pick('sum', 'avg', 'min', 'max', 'count', 'first_value', 'last_value')}({self.expr('number', 1)}) OVER ({part} {order} {frame})"

    def query(self):
        r = self.r
        self.tables = ["t"]
        source = "t"
        where = ""
        for name in ["n", "u"][: r.choice([0, 0, 1, 1, 2])]:
            join = self.pick("JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN")
            table = "n" if name == "n" else "t u"
            key = r.choice(["i32", "s", "d9"])
            if r.random() < 0.3 and name == "n":
                source += f" {join} {table} USING ({key})"
            else:
                source += f" {join} {table} ON t.{key} = {name}.{key}"
            self.tables.append(name)
        if r.random() < 0.3:
            source, self.tables = "n", ["n"]
        if r.random() < 0.3:
            where = f" WHERE {self.expr('bool', 2)}"
        shape = r.random()
        if shape < 0.45:
            text = f"SELECT {', '.join(self.any() for _ in range(3))} FROM {source}{where}"
            return text
        if shape < 0.6:
            return f"SELECT {self.any(1)}, {self.window()}, {self.window()} FROM {source}{where}"
        self.pure = True
        if shape < 0.8:
            self.grouped = True
            # A number alone would be the place of a column
            keys = [self.pick(self.column(self.pick("integer", "text", "date")), f"({self.any(1)} IS NULL)", f"coalesce({self.any(1)}, NULL)") for _ in range(r.choice([1, 2]))]
            self.grouped = False
            group = self.pick(", ".join(keys), f"ROLLUP ({', '.join(keys)})", f"CUBE ({', '.join(keys)})", f"GROUPING SETS (({', '.join(keys)}), ())")
            text = f"SELECT {', '.join(keys)}, {self.aggregate()}, {self.aggregate()}, coalesce({keys[0]}, {keys[0]}) FROM {source}{where} GROUP BY {group}"
            if r.random() < 0.3:
                text += " HAVING count(*) > 1"
            return text
        if shape < 0.9:
            return f"SELECT {self.aggregate()}, {self.aggregate()} FROM {source}{where}"
        kinds = [self.pick("number", "number", "text", "date", "stamp") for _ in range(2)]
        half = lambda: f"SELECT {', '.join(self.expr(k, 1) for k in kinds)} FROM {source}{where}"
        text = f" {self.pick('UNION ALL', 'UNION', 'INTERSECT', 'EXCEPT')} ".join(half() for _ in range(r.choice([2, 2, 3])))
        return f"SELECT * FROM ({text}) q(x, y)" if r.random() < 0.5 else text


def random_run(seed):
    connection, script = random_tables()
    memory = tables(script)
    r = random.Random(seed)
    counts, failures = Counter(), []
    for _ in range(2500):
        text = Writer(r).query()
        difference = compare(connection, memory, text)
        if difference is None:
            mine = ours(memory, text)
            if "columns" not in mine:
                counts["both refuse"] += 1
                continue
            counts["same types"] += 1
            try:
                rows = connection.execute(text).fetchall()
            except duckdb.Error:
                counts["fails when it runs"] += 1
                continue
            for i, column in enumerate(mine["columns"]):
                if not all(fits(row[i], column["type"]) for row in rows):
                    failures.append((text, f"values too large for {column['type']}"))
                if not column["nullable"] and any(row[i] is None for row in rows):
                    failures.append((text, f"{column['name']} has nulls, but we say NOT NULL"))
        else:
            kind = difference.split(":")[0] if "refuse" in difference else "other types"
            counts[kind] += 1
            failures.append((text, difference))
    # Whatever stands there, we answer. A crash ends this process.
    words = re.compile(r"\w+(?:\.\w+)?|'[^']*'|\s+|.")
    for _ in range(5000):
        parts = words.findall(Writer(r).query())
        other = words.findall(Writer(r).query())
        for _ in range(r.randint(1, 4)):
            parts[r.randrange(len(parts))] = r.choice(other)
        counts["damaged: " + next(iter(ours(memory, "".join(parts))))] += 1
    return counts, failures


def main():
    if sys.argv[1:] == ["--record"]:
        return record()
    failures = 0
    for name in "tpch", "tpcds":
        connection, script, queries = benchmark(name)
        memory = tables(script)
        bad = 0
        for number, text in queries:
            if difference := compare(connection, memory, text.strip().rstrip(";")):
                bad += 1
                print(f"{name} {number}: {difference}")
        print(f"{name}: {len(queries)} queries, {bad} differ")
        failures += bad
    counts = Counter()
    with ProcessPoolExecutor(8) as pool:
        for count, bad in pool.map(random_run, range(8)):
            counts += count
            failures += len(bad)
            for text, difference in bad[:6]:
                print(f"{text}\n  {difference}\n")
    print("random:", dict(counts))
    sys.exit(failures > 0)


if __name__ == "__main__":
    main()
