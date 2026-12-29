"""Compares our reading of SQL with that of DuckDB and sqlglot.

We print every tree with all its parentheses. If the other parser finds the same
tree in our text as in the original, we understood the original as it does.
"""

import ctypes
import json
import logging
import random
import re
import subprocess
import sys
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import duckdb
import sqlglot

PACKAGE = Path(__file__).parent.parent
suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(PACKAGE / f"zig-out/lib/libinterop.{suffix}"))
lib.parse.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_void_p]
lib.free.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
connection = None


def ours(text):
    source = text.encode()
    data, size = ctypes.c_void_p(), ctypes.c_size_t()
    lib.parse(source, len(source), ctypes.byref(data), ctypes.byref(size))
    try:
        result = json.loads(ctypes.string_at(data, size.value))
    finally:
        lib.free(data, size.value)
    return result["statements"], result["errors"]


def execute(*arguments):
    global connection
    if connection is None:
        connection = duckdb.connect()
        for extension in ("json", "tpch", "tpcds"):
            connection.execute(f"INSTALL {extension}")
            connection.execute(f"LOAD {extension}")
    return connection.execute(*arguments).fetchall()


def tree(text):
    """The tree DuckDB sees, or its message."""
    result = json.loads(execute("SELECT json_serialize_sql(?)", [text])[0][0])
    if result["error"]:
        return result["error_message"]
    return without_places(result["statements"])


def without_places(node):
    if isinstance(node, dict):
        if "text" in node and "kind" in node:
            # 1_000 is 1000 for us, and x'ab' X'AB'
            return node | {"text": node["text"].upper() if node["kind"] not in ("STRING", "VARCHAR") else node["text"], **({"text": node["text"].replace("_", "")} if node["kind"] in ("INTEGER", "FLOAT", "DECIMAL") else {})}
        if node.get("function_name") == "**":
            node = node | {"function_name": "^"}
        if node.get("path") == ["**"]:
            return node | {"path": ["^"]}
        # LIMIT ALL
        if "modifiers" in node:
            is_all = lambda m: ((m.get("limit") or {}).get("literal") or {}).get("kind") == "NULL_LITERAL"
            modifiers = [m | {"limit": None} if is_all(m) else m for m in node["modifiers"]]
            node = node | {"modifiers": [m for m in modifiers if m["type"] != "LIMIT_MODIFIER" or m["limit"] or m["offset"]]}
        return {k: without_places(v) for k, v in node.items() if k not in ("query_location", "query_location_length")}
    if isinstance(node, list):
        return [without_places(v) for v in node]
    return node


def first_difference(a, b, path=""):
    if type(a) is type(b) and isinstance(a, dict) and a.keys() == b.keys():
        return next((d for k in a if (d := first_difference(a[k], b[k], f"{path}.{k}"))), None)
    if type(a) is type(b) and isinstance(a, list) and len(a) == len(b):
        return next((d for i in range(len(a)) if (d := first_difference(a[i], b[i], f"{path}[{i}]"))), None)
    return None if a == b else f"{path}: {str(a)[:300]} | {str(b)[:300]}"


def check_benchmarks():
    failed = 0
    for name in ("tpch", "tpcds"):
        queries = [q for (q,) in execute(f"SELECT query FROM {name}_queries() ORDER BY query_nr")]
        good = 0
        for number, query in enumerate(queries, 1):
            statements, errors = ours(query)
            if errors or len(statements) != 1:
                print(name, number, *errors)
                continue
            want, got = tree(query.strip().rstrip(";")), tree(statements[0])
            if isinstance(want, list) and want == got:
                good += 1
            else:
                print(name, number, first_difference(want, got))
        print(f"{name}: {good} of {len(queries)} queries have the same tree in DuckDB")
        failed += len(queries) - good
        assert len(queries) == {"tpch": 22, "tpcds": 99}[name]
    return failed


# Random queries, with as few parentheses as their author would dare


class Writer:
    def __init__(self, seed):
        self.rng = random.Random(seed)

    def one(self, *options):
        return self.rng.choice(options)

    def some(self, make, most=3, separator=", "):
        return separator.join(make() for _ in range(self.rng.randint(1, most)))

    def maybe(self, text, chance=0.3):
        return text() if self.rng.random() < chance else ""

    def name(self):
        return self.one("a", "b", "c", "x1", '"q r"', "Value", "day", "name", "t.a", "s.t.b")

    def word(self):
        return self.one("a", "b", "c", "x1", '"q r"')

    def constant(self):
        return self.one("1", "2", "2.5", "1e3", ".5", "'x'", "'it''s'", "NULL", "true", "FALSE", "date '2024-01-01'", "interval '1' day", "interval 3 months", "interval '1 day'", "E'a\\nb'", "$$x$$", "-1", "- 2.5", "timestamp '2024-01-01 00:00:00'", "1_000", "x'0aFF'")

    def expression(self, depth=3):
        if depth == 0 or self.rng.random() < 0.15:
            return self.one(self.name, self.name, self.constant)()
        e = lambda: self.expression(depth - 1)
        op = lambda *ops: f"{e()} {self.one(*ops)} {e()}"
        return self.one(
            lambda: op("+", "-", "*", "/", "%", "//"), lambda: op("+", "-", "*", "/"), lambda: op("^", "**"), lambda: op("=", "<>", "!=", "<", "<=", ">", ">="),
            lambda: op("AND", "OR"), lambda: op("and", "or"), lambda: op("||", "&", "|", "<<", ">>"), lambda: op("->>", "~"), lambda: f"({self.name()} -> {self.name()})",
            lambda: f"NOT {e()}", lambda: f"-{self.name()}", lambda: f"{self.one('-', '+', '~')} {e()}",
            lambda: f"{e()} IS {self.one('', 'NOT ')}{self.one('NULL', 'TRUE', 'FALSE', 'UNKNOWN')}", lambda: f"{e()} IS {self.one('', 'NOT ')}DISTINCT FROM {e()}", lambda: f"{e()} {self.one('ISNULL', 'NOTNULL')}",
            lambda: f"{e()} {self.one('', 'NOT ')}BETWEEN {e()} AND {e()}", lambda: f"{e()} {self.one('', 'NOT ')}IN ({self.some(e)})", lambda: f"{e()} {self.one('', 'NOT ')}IN ({self.query(depth - 1)})",
            lambda: f"{e()} {self.one('', 'NOT ')}{self.one('LIKE', 'ILIKE', 'SIMILAR TO')} {e()}", lambda: f"{e()} LIKE {e()} ESCAPE '!'",
            lambda: f"CASE {self.maybe(e)} {self.some(lambda: f'WHEN {e()} THEN {e()}', 2, ' ')} {self.maybe(lambda: 'ELSE ' + e())} END",
            lambda: f"CAST({e()} AS {self.type()})", lambda: f"TRY_CAST({e()} AS {self.type()})", lambda: f"{e()}::{self.type()}",
            lambda: f"EXTRACT({self.one('year', 'DAY', 'epoch', 'dow')} FROM {e()})", lambda: f"substring({e()} FROM {e()} FOR {e()})", lambda: f"trim({self.one('LEADING', 'TRAILING', 'BOTH', '')} {self.constant()} FROM {e()})", lambda: f"position({self.name()} IN {self.name()})",
            lambda: f"{self.one('f', 'sum', 'left', 's.g')}({self.maybe(lambda: self.some(e), 0.8)})", lambda: f"coalesce({self.some(e)})", lambda: f"count({self.one('*', 'DISTINCT a', 'ALL a')})",
            lambda: f"sum({e()} ORDER BY {self.order(depth - 1)}) {self.maybe(lambda: f'FILTER (WHERE {e()})')}", lambda: f"{self.one('sum', 'lag', 'rank')}({self.name()}) OVER {self.one('w', self.window(depth - 1))}",
            lambda: f"percentile_cont(0.5) WITHIN GROUP (ORDER BY {self.name()})", lambda: f"f(x => {e()})",
            lambda: f"EXISTS ({self.query(depth - 1)})", lambda: f"({self.query(depth - 1)})", lambda: f"({self.name()} {self.one('=', '<')} {self.one('ANY', 'ALL', 'SOME')} ({self.query(depth - 1)}))",
            lambda: f"({e()})", lambda: f"({e()}, {e()})", lambda: f"ROW({self.some(e)})", lambda: f"[{self.maybe(lambda: self.some(e), 0.8)}]",
            lambda: f"{{'k': {e()}, b: {e()}}}", lambda: f"MAP {{{e()}: {e()}}}", lambda: f"{self.name()}[{e()}]", lambda: f"{self.name()}[{self.maybe(self.name)} : {self.maybe(self.name)}]", lambda: f"({e()}).{self.word()}",
            lambda: f"{e()} AT TIME ZONE {self.constant()}", lambda: f"{e()} COLLATE nocase", lambda: f"list_transform(a, lambda x: {e()})",
        )()

    def type(self):
        return self.one("int", "BIGINT", "varchar", "varchar(10)", "decimal(10, 2)", "double precision", "timestamp with time zone", "time", "date", "int[]", "int[][]", "int[3]", "struct(a int, b varchar)", "map(int, varchar)", "character varying", "timestamptz", "interval", "text")

    def order(self, depth):
        return self.some(lambda: f"{self.expression(depth)} {self.one('', 'ASC', 'DESC')} {self.one('', '', 'NULLS FIRST', 'NULLS LAST')}", 2)

    def window(self, depth):
        bound = lambda way: self.one("CURRENT ROW", f"UNBOUNDED {way}", f"{self.one('1', 'a', 'a + 1')} {way}")
        frame = lambda: f"{self.one('ROWS', 'RANGE', 'GROUPS')} {self.one(bound('PRECEDING'), 'BETWEEN ' + bound('PRECEDING') + ' AND ' + bound('FOLLOWING'))} {self.maybe(lambda: 'EXCLUDE ' + self.one('CURRENT ROW', 'GROUP', 'TIES', 'NO OTHERS'), 0.2)}"
        return f"({self.maybe(lambda: 'PARTITION BY ' + self.some(lambda: self.expression(depth)), 0.5)} ORDER BY {self.order(depth)} {self.maybe(frame, 0.5)})"

    def table(self, depth):
        alias = lambda: self.one("", "", " u", " AS v", " AS w(a, b)")
        plain = lambda: self.one("t", "s.t", "c.s.t", '"q r"', "u") + alias()
        if depth <= 0 or self.rng.random() < 0.4:
            return plain()
        t = lambda: self.table(depth - 1)
        on = lambda: self.one(f"ON {self.expression(1)}", "USING (a, b)")
        kind = lambda: self.one("JOIN", "INNER JOIN", "LEFT JOIN", "LEFT OUTER JOIN", "RIGHT JOIN", "FULL OUTER JOIN", "SEMI JOIN", "ANTI JOIN")
        return self.one(
            lambda: f"{t()} {kind()} {t()} {on()}", lambda: f"{t()} {kind()} {t()} {on()}", lambda: f"{t()} JOIN {plain()} {self.one('JOIN', 'LEFT JOIN')} {plain()} {on()} {on()}", lambda: f"{t()} CROSS JOIN {t()}", lambda: f"{t()} NATURAL {self.one('', 'LEFT ')}JOIN {t()}",
            lambda: f"({t()} JOIN {t()} {on()})", lambda: f"({self.query(depth - 1)}){alias()}", lambda: f"LATERAL ({self.query(depth - 1)}) l", lambda: f"range({self.constant()}){alias()}", lambda: "'a.parquet'" + alias(), lambda: "read_csv('x', header => true)" + alias(),
        )()

    def select(self, depth):
        e = lambda: self.expression(depth)
        item = lambda: self.one(e, e, lambda: f"{e()} AS {self.one('a', 'select', 'Total')}", lambda: f"{self.name()} z", lambda: "*", lambda: "t.*", lambda: f"* EXCLUDE (a, b)", lambda: f"* REPLACE ({e()} AS a)")()
        group = lambda: self.one(e, lambda: f"ROLLUP ({self.some(e)})", lambda: f"CUBE ({self.some(e)})", lambda: f"GROUPING SETS (({self.name()}, {self.name()}), {self.name()}, ())")()
        return " ".join((
            "SELECT", self.one("", "", "", "ALL", "DISTINCT", "DISTINCT ON (a, b)"), self.some(item), "FROM", self.some(lambda: self.table(depth), 2),
            self.maybe(lambda: "WHERE " + e()), self.maybe(lambda: "GROUP BY " + self.one("ALL", self.some(group, 2))), self.maybe(lambda: "HAVING " + e(), 0.2),
            self.maybe(lambda: "WINDOW w AS " + self.window(depth), 0.2), self.maybe(lambda: "QUALIFY " + e(), 0.1),
        ))  # fmt: skip

    def body(self, depth):
        if depth <= 0 or self.rng.random() < 0.6:
            return self.select(max(0, depth))
        b = lambda: self.one(lambda: self.body(depth - 1), lambda: f"({self.query(depth - 1)})", lambda: "VALUES (1, 'a'), (2, 'b')")()
        return f"{b()} {self.one('UNION', 'UNION ALL', 'INTERSECT', 'EXCEPT', 'EXCEPT ALL', 'UNION DISTINCT', 'UNION ALL BY NAME')} {b()}"

    def query(self, depth=2):
        cte = lambda: f"{self.word()}{self.one('', '(a, b)')} AS {self.one('', '', 'MATERIALIZED ', 'NOT MATERIALIZED ')}({self.query(depth - 1)})"
        return " ".join((
            self.maybe(lambda: f"WITH {self.one('', 'RECURSIVE ')}{self.some(cte, 2)}", 0.15 if depth > 0 else 0), self.body(depth),
            self.maybe(lambda: "ORDER BY " + self.one("ALL", self.order(max(0, depth - 1)), self.order(max(0, depth - 1)))), self.maybe(lambda: "LIMIT " + self.one("5", "a + 1", "ALL"), 0.2), self.maybe(lambda: "OFFSET 2", 0.1),
        ))  # fmt: skip


def query_round(seed):
    """Both refuse it, or both see the same tree."""
    w = Writer(seed)
    text = w.query() if seed % 2 else f"SELECT {w.expression(w.rng.randint(1, 4))} FROM t WINDOW w AS (ORDER BY a)"
    want = tree(text)
    statements, errors = ours(text)
    if isinstance(want, str) and re.search("window .* does not exist|encountered for collate|window functions are not allowed|recursive query is not allowed|Duplicate CTE name", want):
        return "refused by DuckDB for what it means"
    if isinstance(want, str):
        assert errors, ("DuckDB refuses", want[:200], text)
        return "refused by both"
    # What reads differently elsewhere, or looks like something else
    if errors and re.search("needs parentheses|found NOT|cannot be chained", errors[0]):
        return "we ask for parentheses"
    assert not errors, ("we refuse", errors[0], text)
    got = tree(statements[0])
    assert got == want, (first_difference(want, got), text, statements[0])
    return "the same"


def statement(w):
    """DDL and DML in the words sqlglot knows."""
    e = lambda: w.one(w.constant, w.word, lambda: f"{w.word()} {w.one('+', '=', '*', 'AND')} {w.word()} {w.one('-', '/', 'OR')} 2", lambda: f"coalesce({w.word()}, 1)")()
    names = lambda: "(" + ", ".join(w.rng.sample(["a", "b", "c", '"q r"'], w.rng.randint(1, 3))) + ")"
    query = lambda: w.one("SELECT 1 AS a", "SELECT a, b FROM u WHERE a > 1", "SELECT a FROM u UNION ALL SELECT b FROM v", "WITH x AS (SELECT 1) SELECT * FROM x")
    path = lambda: w.one("t", "s.t", "c.s.t", '"q r"')
    of_column = lambda: w.one("NOT NULL", f"DEFAULT {w.one('1', '(a + 1)', 'NULL')}", "PRIMARY KEY", "UNIQUE", f"CHECK ({e()})", "REFERENCES u (a)")
    column = lambda: f"{w.word()} {w.type()} {w.maybe(of_column, 0.5)}"
    of_table = lambda: w.one(f"PRIMARY KEY {names()}", f"UNIQUE {names()}", f"CHECK ({e()})", f"CONSTRAINT k CHECK ({e()})", "FOREIGN KEY (a) REFERENCES u (b)")
    exists, not_exists = w.one("", "IF EXISTS"), w.one("", "IF NOT EXISTS")
    set_ = lambda: w.some(lambda: f"{w.word()} = {w.one(e(), e(), 'DEFAULT')}")
    where = lambda: w.maybe(lambda: "WHERE " + e(), 0.6)
    return w.one(
        lambda: f"CREATE TABLE {not_exists} {path()} ({w.some(column)}{w.maybe(lambda: ', ' + of_table())})", lambda: f"CREATE {w.one('', 'OR REPLACE', 'TEMPORARY')} TABLE {path()} AS {query()}",
        lambda: f"CREATE {w.one('', 'OR REPLACE')} VIEW {path()} {w.maybe(names)} AS {query()}", lambda: f"CREATE SCHEMA {not_exists} {w.one('s', 'c.s')}", lambda: f"DROP {w.one('TABLE', 'VIEW', 'SCHEMA')} {exists} {path()} {w.one('', 'CASCADE')}",
        lambda: f"INSERT INTO {path()} {w.maybe(names)} {query()}", lambda: f"INSERT INTO {path()} {w.maybe(names)} VALUES ({w.some(e)}), ({w.some(e)})", lambda: f"UPDATE {path()} {w.one('', 'AS x')} SET {set_()} {w.maybe(lambda: 'FROM u')} {where()}", lambda: f"DELETE FROM {path()} {w.maybe(lambda: 'USING u')} {where()}",
        lambda: f"ALTER TABLE {exists} {path()} {w.one(f'ADD COLUMN {not_exists} {column()}', f'DROP COLUMN {exists} a', 'RENAME COLUMN a TO b', 'RENAME TO u', f'ALTER COLUMN a SET DATA TYPE {w.type()}', 'ALTER COLUMN a SET DEFAULT 1', 'ALTER COLUMN a DROP DEFAULT', 'ALTER COLUMN a SET NOT NULL', 'ALTER COLUMN a DROP NOT NULL')}",
        lambda: f"MERGE INTO {path()} AS x USING {w.one('u', '(SELECT 1 AS a) AS u')} ON x.a = u.a WHEN MATCHED {w.maybe(lambda: 'AND u.b')} THEN {w.one('DELETE', 'UPDATE SET a = u.a, b = 1')} WHEN NOT MATCHED THEN INSERT (a, b) VALUES (u.a, 2)", lambda: f"TRUNCATE TABLE {path()}", lambda: f"EXPLAIN {query()}",
    )()  # fmt: skip


def statement_round(seed):
    text = statement(Writer(seed))
    # sqlglot takes the x of x'0a' for a name, and tells these from their plain forms
    for special, plain in (("x'0aFF'", "'x'"), ("$$x$$", "'x'"), ("E'a\\nb'", "'a'"), ("months", "month"), ("character varying", "varchar")):
        text = text.replace(special, plain)
    statements, errors = ours(text)
    assert not errors, (text, errors)
    want, got = sqlglot_tree(text), sqlglot_tree(statements[0])
    assert want == got, (text, statements[0], want, got)
    return "the same"


def sqlglot_tree(text):
    """Its own SQL for what it read, without parentheses that only group."""
    tree = sqlglot.parse_one(text, dialect="duckdb")
    return repr(tree.transform(lambda node: node.this if isinstance(node, sqlglot.exp.Paren) else node))


def attempt(job):
    name, seed = job
    try:
        return name, seed, globals()[name](seed), None
    except Exception as error:
        return name, seed, None, f"{type(error).__name__} {error}"


def run_all(pool, rounds):
    failures = 0
    for name, count in rounds:
        results, kinds = Counter(), []
        for _, seed, result, error in pool.map(attempt, ((name, s) for s in range(count)), chunksize=50):
            if error is None:
                results[result] += 1
            else:
                kinds.append((len(error), seed, error))
        # The shortest of each kind say most
        shown = Counter()
        for _, seed, error in sorted(kinds):
            kind = re.sub(r"[\"'].*?[\"']", "", error[:110])
            shown[kind] += 1
            if shown[kind] <= 2 and len(shown) <= 10:
                print(name, seed, error[:1500])
        print(f"{name}: {count} rounds, {dict(results)}, {len(kinds)} failures")
        failures += len(kinds)
    return failures


if __name__ == "__main__":
    logging.disable()  # sqlglot knows little of EXPLAIN and says so
    fuzzing = subprocess.Popen([PACKAGE / "zig-out/bin/fuzz", "10"])
    failed = check_benchmarks()
    with ProcessPoolExecutor() as pool:
        failed += run_all(pool, (("query_round", int(sys.argv[1]) if len(sys.argv) > 1 else 20_000), ("statement_round", 5_000)))
    sys.exit(bool(failed or fuzzing.wait()))
