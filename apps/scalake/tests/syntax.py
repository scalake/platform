"""Compares what is written in the way of DuckDB with DuckDB."""

import csv
import io
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import duckdb

EXE = str(Path(__file__).resolve().parent.parent / "zig-out/bin/scalake")
ROWS = "(values (1, 'a', date '2024-01-01', 1.5::double, true), (2, 'b', null, 2.5, false), (4, 'b', date '2024-03-01', null, null)) t(i, s, d, f, b)"
QUERIES = f"""describe select * from {ROWS}
describe select i + 1 y, s x from {ROWS}
select column_name from (describe select * from {ROWS}) limit 2
describe (summarize select 1 a)
describe 'FILE'
from (summarize select * from {ROWS}) select * exclude (q25, q50, q75)
from (summarize {ROWS.split(" t(")[0]}) select * exclude (q25, q50, q75)
from (summarize 'FILE') select * exclude (approx_unique, q25, q50, q75)
summarize select 1 a where false
summarize select 1 a, 'x''y' "o'k"
summarize select timestamp '2024-01-01 10:00:00' t, timestamptz '2024-01-01 10:00:00+00' z, time '10:00:00' c, interval 1 day i, 1.5::float f, 'a'::blob b
from {ROWS} select i
from {ROWS} where i = 1
select i from (from {ROWS}) limit 1
from {ROWS} select i where i > 1 order by i desc limit 1
with a as (from range(3)) from a select sum(range) x
from range(3) union all from range(2) order by all
select i, from {ROWS} limit 1
select [1, 2,][2] x, 1 in (1, 2,) y, abs(-1,) z,
select i from {ROWS} group by i, order by i, limit 1
values (1,), (2,)
select 1 a, 2 b union all by name select 3 b, 'x' c
select 1 a union by name select 1 A
select 1 a, 2 a union by name select 1 a
select 1 a union by name select 1 b union by name select 2 a order by all
select * from range(3) r(a) union all by name select range::varchar b from range(2)
select 1 a except by name select 1 a
select 1 glob 'a'
select 'a' not glob 'b' x, 'ä.csv' glob '?.[a-d]*' y"""


def rows_of(text):
    return list(csv.reader(io.StringIO(text)))


def compare(query):
    p = subprocess.run([EXE, "sql", "--format", "csv", query], capture_output=True, text=True)
    mine = rows_of(p.stdout) if p.returncode == 0 else p.stderr
    assert p.returncode in (0, 1), p.stderr
    try:
        connection = duckdb.connect()
        connection.execute("SET TimeZone = 'UTC'")
        found = connection.execute(f"SELECT COLUMNS(*)::VARCHAR FROM ({query})")
        theirs = [[c[0] for c in found.description]] + [["" if v is None else v for v in row] for row in found.fetchall()]
    except duckdb.Error as e:
        theirs = str(e)
    if isinstance(mine, str) and isinstance(theirs, str) or mine == theirs:
        return None
    return f"{query}\n  {mine}\n  DuckDB has {theirs}"


with tempfile.TemporaryDirectory() as folder:
    file = f"{folder}/a.parquet"
    duckdb.sql(f"COPY (SELECT range i, range % 7 = 0 b, 'x' || range % 100 s, DATE '2024-01-01' + (range % 50)::INT d FROM range(10000)) TO '{file}'")
    queries = QUERIES.replace("FILE", file).split("\n")
    with ThreadPoolExecutor(8) as pool:
        bad = [b for b in pool.map(compare, queries) if b]
print(*bad, f"syntax: {len(queries)} queries, {len(bad)} differ", sep="\n")
sys.exit(len(bad) > 0)
