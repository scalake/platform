"""Runs random queries on Parquet files in scaupdb and in our own engine, which
is compared with DuckDB elsewhere. scaupdb may refuse a query, but not answer
it in another way."""

import csv
import io
import math
import os
import random
import re
import subprocess
import sys
import tempfile
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "packages/exec/tests"))
import interop as queries  # noqa: E402

EXE = str(HERE.parent / "zig-out/bin/scalake")
SEED = int(os.environ.get("SEED", 0))
COUNT = int(os.environ.get("COUNT", 250))
# Those that both read in the same way. A file with another goes to our own engine.
KINDS = {**{c: k for c, k in queries.COLUMNS.items() if k in ("TINYINT", "SMALLINT", "INTEGER", "BIGINT", "DECIMAL(9,2)", "DECIMAL(18,4)", "DOUBLE", "VARCHAR", "BOOLEAN", "DATE", "TIMESTAMP")}, "u8": "SMALLINT"}


def make_table(r, rows, path):
    values = lambda t: [None if r.random() < 0.15 else queries.value(r, t) for _ in range(rows)]
    columns = {c: pa.array(values(t), pa.string() if t == "VARCHAR" else queries.ARROW[t]) for c, t in KINDS.items()}
    for c in ("i8", "i32"):
        columns[c] = pa.array([None if r.random() < 0.15 else r.randrange(-2, 8) for _ in range(rows)], queries.ARROW[KINDS[c]])
    columns["u8"] = pa.array([None if r.random() < 0.15 else r.randrange(9) for _ in range(rows)], pa.int16())
    columns["id"] = pa.array(range(rows), pa.int32())
    pq.write_table(pa.table(columns), path, row_group_size=max(1, r.choice([rows, rows // 3])))


def run(text, engine, threads=1, limit=None):
    more = ["--memory-limit", limit] if limit else []
    p = subprocess.run([EXE, "sql", "--format", "csv", "--engine", engine, "--threads", str(threads), *more, text], capture_output=True, text=True, timeout=120)
    return list(csv.reader(io.StringIO(p.stdout)))[1:] if p.returncode == 0 else p.stderr


def near(a, b):
    if a == b:
        return True
    try:
        return math.isclose(float(a), float(b), rel_tol=1e-9, abs_tol=1e-9)
    except ValueError:
        return False


def order(row):
    """Sums of floats may differ a little"""

    def key(v):
        try:
            return f"{float(v):.6g}"
        except ValueError:
            return v

    return [key(v) for v in row]


def seed_run(seed):
    r = random.Random(12000 + seed)
    counts, failures = Counter(), []
    with tempfile.TemporaryDirectory() as folder:
        for i in range(4):
            make_table(r, r.choice([0, 1, 9, 40, 40, 300]), f"{folder}/t{i}.parquet")
        make_table(r, r.choice([12, 40, 70]), f"{folder}/t.parquet")
        for i in range(COUNT):
            kind, text = r.choice([
                lambda: ("nested", queries.Relation(r).text()), lambda: ("nested", queries.Relation(r).text()),
                lambda: ("joins", queries.join_text(r)), lambda: ("subqueries", queries.subquery_text(r, i)[2]),
                lambda: ("windows", queries.window_text(r, i)[2]), lambda: ("sorted", queries.order_text(r)),
            ])()
            text = re.sub(r"\b(t[0-3])(?= AS )", rf"'{folder}/\1.parquet'", text)
            text = re.sub(r"\b(FROM|JOIN) t\b(?! *\.)(?= [a-z]| AS)", rf"\1 '{folder}/t.parquet'", text)
            text = re.sub(r"\b(FROM|JOIN) t\b(?! *\.)", rf"\1 '{folder}/t.parquet' AS t", text)
            text = re.sub(r"\bu(16|32|64)\b", "i16", text)
            # That is refused before anything runs
            text = text.replace("TRY_CAST(", "CAST(") if r.random() < 0.5 else text
            fast = run(text, "scaupdb", r.choice([1, 3]))
            if isinstance(fast, str):
                counts[f"{kind} refused"] += 1
                counts["why: " + re.sub(r"'[^']*'|\d+", "…", fast.split("cannot run this query: ")[-1].split("\n")[0])[:80]] += 1
                continue
            own = run(text, "scalake")
            if isinstance(own, str) and re.search("this is no|does not fit|Could not", own) and "CAST(" in text:
                # Which condition comes first is not said, so only one may meet the text
                counts["only our own meets a bad value"] += 1
                continue
            if isinstance(own, str):
                counts["only our own fails"] += 1
                failures.append((text, f"ours: {own}"))
                continue
            if kind != "sorted":
                fast.sort(key=order)
                own.sort(key=order)
            is_same = len(fast) == len(own) and all(len(a) == len(b) and all(map(near, a, b)) for a, b in zip(fast, own))
            counts[f"{kind} {'the same' if is_same else 'different'}{'' if own else ', no rows'}"] += 1
            if not is_same:
                failures.append((text, f"{len(fast)} rows, ours {len(own)}: {[(a, b) for a, b in zip(fast, own) if not all(map(near, a, b))][:1]}"))
    return counts, failures


def choices(folder):
    """What decides which engine runs"""
    path = f"{folder}/a.parquet"
    pq.write_table(pa.table({"n": pa.array(range(300000), pa.int64())}), path)
    pq.write_table(pa.table({"f": pa.array([0.1], pa.float32())}), f"{folder}/f.parquet")
    for text in [f"SELECT sum(n) FROM '{path}'", f"SELECT sum(n) FROM read_parquet('{path}')"]:
        assert run(text, "scaupdb") == run(text, "auto") == run(text, "scalake") == [["44999850000"]], text
    for text in [f"SELECT sum(n) FROM '{folder}/a*.parquet'", f"SELECT f FROM '{folder}/f.parquet'", "SELECT count(*) FROM range(10)", f"SELECT TRY_CAST('2024-1-5' AS DATE) FROM '{path}' LIMIT 1", f"SELECT list(n) FROM '{path}' WHERE n < 2",
                 # Where scaupdb gave other answers
                 f"SELECT n % (n - 5) FROM '{path}' WHERE n < 3", f"SELECT count(*) FROM '{path}' GROUP BY n / 200000 > 1, n * 0e0", f"SELECT a.n, (SELECT coalesce(sum(b.n), -5) FROM '{path}' b WHERE b.n = a.n + 300000) FROM '{path}' a WHERE a.n < 3"]:
        assert "scaupdb cannot run this query" in run(text, "scaupdb"), text
        assert isinstance(run(text, "auto"), list) and run(text, "auto") == run(text, "scalake"), text
    text = f"SELECT count(*), sum(n) FROM (SELECT n FROM '{path}' ORDER BY n % 1000, n)"
    assert "it needs more memory" in run(text, "scaupdb", limit="1MB"), text
    print("the engine is chosen as asked", flush=True)


def main():
    with tempfile.TemporaryDirectory() as folder:
        choices(folder)
    counts, failed = Counter(), 0
    with ProcessPoolExecutor() as pool:
        for count, failures in pool.map(seed_run, range(SEED, SEED + 12)):
            counts += count
            for failure in failures:
                failed += 1
                if failed <= 25:
                    print(*failure, sep="\n  ")
    for name, n in counts.most_common():
        print(f"{n:6} {name}")
    answered = sum(n for name, n in counts.items() if "the same" in name)
    # A test that compares hardly anything must not pass
    assert answered > COUNT * 12 / 10, "scaupdb refused nearly everything"
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
