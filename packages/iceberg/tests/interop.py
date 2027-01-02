"""Compare Iceberg reads and writes with DuckDB."""

import json
import os
import subprocess
import tempfile
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parents[3]
SCALAKE = ROOT / "apps/scalake/zig-out/bin/scalake"


def write_table(folder: Path) -> None:
    con = duckdb.connect()
    con.execute("INSTALL iceberg; LOAD iceberg;")
    con.execute(
        "CREATE TABLE notes AS SELECT * FROM (VALUES (1, 'open', 'Eva'), (2, 'done', 'Lin')) t(id, status, owner)"
    )
    con.execute(f"COPY notes TO '{folder}' (FORMAT ICEBERG)")


def scalake_rows(sql: str) -> str:
    result = subprocess.run(
        [str(SCALAKE), "sql", "--format", "json", sql],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(result.stderr or result.stdout)
    return result.stdout


# Each is made into a view. Those that follow can read it.
VIEWS = [
    "select id, status from notes where id > 1",
    "with n as (select owner, id * 10 as x from notes) select owner, sum(x) as total from n group by owner",
    "select a.id, b.total from notes a left join v1 b on a.owner = b.owner",
    "select id, row_number() over (order by owner desc) as place from notes qualify place < 3",
    "select id from v0 union all select id + 100 from v2",
    "select id, (select max(x.id) from v0 x where x.id <= n.id) as latest from notes n",
    "select owner from notes order by id limit 2",
    "select n.owner, count(*) as c from v4 x join notes n on n.id = x.id % 100 group by all having count(*) > 1",
    "with recursive r as (select 1 as i union all select i + 1 from r where i < 4) select r.i, notes.owner from r left join notes on notes.id = r.i",
]


def compare_views(env: dict[str, str], ref: duckdb.DuckDBPyConnection) -> None:
    def run(sql: str) -> list[tuple]:
        ran = subprocess.run(
            [str(SCALAKE), "sql", "--rows", "0", "--format", "json", sql],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if ran.returncode != 0:
            raise SystemExit(f"{sql}\n{ran.stderr or ran.stdout}")
        return sorted((tuple(json.loads(line).values()) for line in ran.stdout.splitlines()), key=repr)

    for i, query in enumerate(VIEWS):
        run(f"create view v{i} as {query}")
        ref.execute(f"create view v{i} as {query}")
    for change in ("", "insert into notes values (2, 'open', 'Lin'), (3, 'done', 'Eva')"):
        if change:
            run(change)
            ref.execute(change)
        for i, query in enumerate(VIEWS):
            expected = sorted(ref.execute(f"select * from v{i}").fetchall(), key=repr)
            for sql in (f"select * from v{i}", query):
                if (got := run(sql)) != expected:
                    raise SystemExit(f"{sql}\n scalake {got}\n duckdb {expected}")


def compare_schema_evolution(
    env: dict[str, str], con: duckdb.DuckDBPyConnection, written: Path
) -> None:
    def run(sql: str, threads: int = 1) -> list[dict]:
        ran = subprocess.run(
            [str(SCALAKE), "sql", "--rows", "0", "--threads", str(threads), "--format", "json", sql],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if ran.returncode != 0:
            raise SystemExit(f"{sql}\n{ran.stderr or ran.stdout}")
        return [json.loads(line) for line in ran.stdout.splitlines() if line]

    def snap() -> int:
        table = written / "evolved"
        hint = (table / "metadata" / "version-hint.text").read_text().strip()
        return json.loads((table / "metadata" / f"{hint}.metadata.json").read_text())[
            "current-snapshot-id"
        ]

    ref = duckdb.connect()
    steps = [
        [
            "create table evolved (id int, label text, note text)",
            "insert into evolved values (1, 'a', 'first'), (2, 'b', 'second')",
        ],
        [
            "alter table evolved add column score int",
            "insert into evolved values (3, 'c', 'third', 300), (4, 'd', null, null)",
        ],
        [
            "alter table evolved rename column label to tag",
            "alter table evolved drop column note",
            "insert into evolved values (5, 'e', 500)",
        ],
        [
            "alter table evolved add column note text",
            "alter table evolved rename column id to item_id",
            "update evolved set score = 99 where score is null",
            "delete from evolved where item_id = 2",
        ],
    ]
    versions: list[tuple[int, list[str], list[tuple]]] = []
    for i, stmts in enumerate(steps):
        for stmt in stmts:
            run(stmt)
            ref.execute(stmt)
        order_col = "item_id" if i == 3 else "id"
        cols = [d[0] for d in ref.execute("select * from evolved limit 0").description]
        rows = ref.execute(f"select * from evolved order by {order_col}").fetchall()
        versions.append((snap(), cols, rows))

    table = written / "evolved"
    latest_cols, latest_rows = versions[-1][1], versions[-1][2]
    duck_latest = con.execute(
        f"SELECT {', '.join(latest_cols)} FROM iceberg_scan('{table}') ORDER BY item_id"
    ).fetchall()
    if duck_latest != latest_rows:
        raise SystemExit(f"duckdb iceberg_scan differs:\n duckdb {duck_latest}\n expected {latest_rows}")

    for threads in (1, 4):
        got = [
            tuple(row[c] for c in latest_cols)
            for row in run("select * from evolved order by item_id", threads=threads)
        ]
        if got != latest_rows:
            raise SystemExit(f"evolved rows differ (threads={threads}):\n scalake {got}\n expected {latest_rows}")

        filtered = [
            row["item_id"]
            for row in run("select item_id from evolved where score = 300 order by item_id", threads=threads)
        ]
        if filtered != [3]:
            raise SystemExit(f"filtered evolved rows differ (threads={threads}): {filtered}")

    for sid, cols, expected in versions:
        order_col = cols[0]
        got = [
            tuple(row[c] for c in cols)
            for row in run(f"select * from evolved version as of {sid} order by {order_col}")
        ]
        if got != expected:
            raise SystemExit(f"version {sid} differs:\n scalake {got}\n expected {expected}")


def compare_compaction(
    env: dict[str, str], con: duckdb.DuckDBPyConnection, written: Path
) -> None:
    def run(sql: str) -> list[dict]:
        ran = subprocess.run(
            [str(SCALAKE), "sql", "--rows", "0", "--format", "json", sql],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if ran.returncode != 0:
            raise SystemExit(f"{sql}\n{ran.stderr or ran.stdout}")
        return [json.loads(line) for line in ran.stdout.splitlines() if line]

    def metadata() -> dict:
        table = written / "compact_test"
        hint = (table / "metadata" / "version-hint.text").read_text().strip()
        return json.loads((table / "metadata" / f"{hint}.metadata.json").read_text())

    ref = duckdb.connect()
    for stmt in (
        "create table compact_test (id int, label text)",
        "insert into compact_test values (1, 'one'), (2, 'two')",
        "insert into compact_test values (3, 'three')",
        "insert into compact_test values (4, 'four')",
    ):
        run(stmt)
        ref.execute(stmt)

    pre_snap = metadata()["current-snapshot-id"]
    pre_cols = [d[0] for d in ref.execute("select * from compact_test limit 0").description]
    pre_rows = ref.execute("select * from compact_test order by id").fetchall()

    for stmt in (
        "alter table compact_test add column score int",
        "alter table compact_test rename column label to tag",
        "insert into compact_test values (5, 'five', 50)",
    ):
        run(stmt)
        ref.execute(stmt)

    before_meta = metadata()
    before_snap = next(
        s for s in before_meta["snapshots"] if s["snapshot-id"] == before_meta["current-snapshot-id"]
    )
    if int(before_snap["summary"]["total-data-files"]) <= 1:
        raise SystemExit(f"expected multiple data files before compaction: {before_snap['summary']}")

    run("optimize compact_test")

    after_meta = metadata()
    after_snap = next(
        s for s in after_meta["snapshots"] if s["snapshot-id"] == after_meta["current-snapshot-id"]
    )
    if after_snap["summary"].get("operation") != "replace":
        raise SystemExit(f"expected replace operation after compaction: {after_snap['summary']}")
    if after_snap["summary"].get("total-data-files") != "1":
        raise SystemExit(f"expected 1 data file after compaction: {after_snap['summary']}")

    table = written / "compact_test"
    latest_cols = [d[0] for d in ref.execute("select * from compact_test limit 0").description]
    latest_rows = ref.execute("select * from compact_test order by id").fetchall()

    duck_latest = con.execute(
        f"SELECT {', '.join(latest_cols)} FROM iceberg_scan('{table}') ORDER BY id"
    ).fetchall()
    if duck_latest != latest_rows:
        raise SystemExit(f"duckdb compacted rows differ:\n duckdb {duck_latest}\n expected {latest_rows}")

    got_latest = [
        tuple(row[c] for c in latest_cols)
        for row in run("select * from compact_test order by id")
    ]
    if got_latest != latest_rows:
        raise SystemExit(f"scalake compacted rows differ:\n scalake {got_latest}\n expected {latest_rows}")

    got_pre = [
        tuple(row[c] for c in pre_cols)
        for row in run(f"select * from compact_test version as of {pre_snap} order by id")
    ]
    if got_pre != pre_rows:
        raise SystemExit(f"scalake pre-compact snapshot {pre_snap} differs:\n scalake {got_pre}\n expected {pre_rows}")

    duck_pre = con.execute(
        f"SELECT {', '.join(pre_cols)} FROM iceberg_scan('{table}', snapshot_from_id = {pre_snap}) ORDER BY id"
    ).fetchall()
    if duck_pre != pre_rows:
        raise SystemExit(f"duckdb pre-compact snapshot {pre_snap} differs:\n duckdb {duck_pre}\n expected {pre_rows}")


def compare_expire_snapshots(env: dict[str, str], con: duckdb.DuckDBPyConnection, written: Path) -> None:
    def run(sql: str) -> list[dict]:
        ran = subprocess.run(
            [str(SCALAKE), "sql", "--format", "json", sql],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if ran.returncode != 0:
            raise SystemExit(f"{sql}\n{ran.stderr or ran.stdout}")
        return [json.loads(line) for line in ran.stdout.splitlines() if line]

    def metadata() -> dict:
        table = written / "expire_test"
        hint = (table / "metadata" / "version-hint.text").read_text().strip()
        return json.loads((table / "metadata" / f"{hint}.metadata.json").read_text())

    run("create table expire_test (id int, label text)")
    run("insert into expire_test values (1, 'old')")
    snap1 = metadata()["current-snapshot-id"]

    run("insert overwrite expire_test values (10, 'kept'), (20, 'twenty')")
    snap2 = metadata()["current-snapshot-id"]

    run("insert into expire_test values (30, 'thirty')")
    snap3 = metadata()["current-snapshot-id"]

    table = written / "expire_test"
    files_before = set((table / "data").glob("*.parquet"))
    if len(files_before) != 3:
        raise SystemExit(f"expected 3 parquet files before expiration, got {len(files_before)}")

    run("alter table expire_test expire snapshots retain last 2")

    after_meta = metadata()
    kept_ids = [s["snapshot-id"] for s in after_meta["snapshots"]]
    if kept_ids != [snap2, snap3]:
        raise SystemExit(f"expected kept snapshots {[snap2, snap3]}, got {kept_ids}")
    log_ids = [e["snapshot-id"] for e in after_meta["snapshot-log"]]
    if snap1 in log_ids:
        raise SystemExit(f"expired snapshot {snap1} still in snapshot-log: {log_ids}")

    files_after = set((table / "data").glob("*.parquet"))
    if len(files_after) != 2:
        raise SystemExit(f"expected 2 parquet files after expiring snap1, got {len(files_after)}")

    failed = subprocess.run(
        [str(SCALAKE), "sql", f"select * from expire_test version as of {snap1}"],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    if failed.returncode == 0 or "has no snapshot" not in failed.stderr:
        raise SystemExit(f"expected expired snapshot {snap1} to be refused, got: {failed.stderr}")

    expected_kept = [(10, "kept"), (20, "twenty")]
    expected_latest = [(10, "kept"), (20, "twenty"), (30, "thirty")]

    got_kept = [(r["id"], r["label"]) for r in run(f"select id, label from expire_test version as of {snap2} order by id")]
    if got_kept != expected_kept:
        raise SystemExit(f"scalake kept snapshot rows differ: {got_kept} != {expected_kept}")

    duck_kept = con.execute(
        f"SELECT id, label FROM iceberg_scan('{table}', snapshot_from_id = {snap2}) ORDER BY id"
    ).fetchall()
    if duck_kept != expected_kept:
        raise SystemExit(f"duckdb kept snapshot rows differ: {duck_kept} != {expected_kept}")

    got_latest = [(r["id"], r["label"]) for r in run("select id, label from expire_test order by id")]
    duck_latest = con.execute(
        f"SELECT id, label FROM iceberg_scan('{table}') ORDER BY id"
    ).fetchall()
    if got_latest != expected_latest or duck_latest != expected_latest:
        raise SystemExit(f"latest rows after expiration differ:\n scalake {got_latest}\n duckdb {duck_latest}")


def main() -> None:
    if not SCALAKE.exists():
        raise SystemExit(f"build the binary first: {SCALAKE}")
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp) / "notes"
        write_table(folder)
        con = duckdb.connect()
        con.execute("INSTALL iceberg; LOAD iceberg;")
        expected = con.execute(
            f"SELECT id, status, owner FROM iceberg_scan('{folder}') ORDER BY id"
        ).fetchall()
        printed = scalake_rows(
            f"select id, status, owner from iceberg_scan('{folder}') order by id"
        )
        got = [
            tuple(json.loads(line)[k] for k in ("id", "status", "owner"))
            for line in printed.splitlines()
            if line
        ]
        if got != expected:
            raise SystemExit(f"rows differ:\n scalake {got}\n duckdb {expected}")
        folder_rows = scalake_rows(f"select id from '{folder}' order by id")
        ids = [json.loads(line)["id"] for line in folder_rows.splitlines() if line]
        if ids != [1, 2]:
            raise SystemExit(f"folder read differs: {ids}")
        missing = subprocess.run(
            [str(SCALAKE), "sql", f"select * from iceberg_scan('{folder}-missing')"],
            capture_output=True,
            text=True,
        )
        if missing.returncode == 0 or "no such table" not in (missing.stderr + missing.stdout):
            raise SystemExit(f"missing table was not refused: {missing.stderr}")

        written = Path(tmp) / "written"
        env = {**os.environ, "SCALAKE_WAREHOUSE": str(written)}
        created = subprocess.run(
            [str(SCALAKE), "sql", "create table notes (id int, status text, owner text)"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if created.returncode != 0:
            raise SystemExit(created.stderr or created.stdout)
        inserted = subprocess.run(
            [
                str(SCALAKE),
                "sql",
                "insert into notes values (1, 'open', 'Eva'), (2, 'done', 'Lin')",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if inserted.returncode != 0:
            raise SystemExit(inserted.stderr or inserted.stdout)
        table = written / "notes"
        duck_written = con.execute(
            f"SELECT id, status, owner FROM iceberg_scan('{table}') ORDER BY id"
        ).fetchall()
        printed = subprocess.run(
            [str(SCALAKE), "sql", "--format", "json", "select id, status, owner from notes order by id"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if printed.returncode != 0:
            raise SystemExit(printed.stderr or printed.stdout)
        scalake_written = [
            tuple(json.loads(line)[k] for k in ("id", "status", "owner"))
            for line in printed.stdout.splitlines()
            if line
        ]
        if duck_written != expected or scalake_written != expected:
            raise SystemExit(
                f"written rows differ:\n scalake {scalake_written}\n duckdb {duck_written}\n expected {expected}"
            )
        hint = (table / "metadata" / "version-hint.text").read_text().strip()
        snapshot = json.loads((table / "metadata" / f"{hint}.metadata.json").read_text())[
            "current-snapshot-id"
        ]
        added = subprocess.run(
            [str(SCALAKE), "sql", "insert into notes values (3, 'open', 'Mo')"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if added.returncode != 0:
            raise SystemExit(added.stderr or added.stdout)
        traveled = subprocess.run(
            [
                str(SCALAKE),
                "sql",
                "--format",
                "json",
                f"select id, status, owner from notes version as of {snapshot} order by id",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if traveled.returncode != 0:
            raise SystemExit(traveled.stderr or traveled.stdout)
        as_of = [
            tuple(json.loads(line)[k] for k in ("id", "status", "owner"))
            for line in traveled.stdout.splitlines()
            if line
        ]
        if as_of != expected:
            raise SystemExit(f"time travel rows differ: {as_of}")
        restarted = subprocess.run(
            [str(SCALAKE), "sql", "--format", "json", "select id, status, owner from notes order by id"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if restarted.returncode != 0:
            raise SystemExit(restarted.stderr or restarted.stdout)
        after_restart = [
            tuple(json.loads(line)[k] for k in ("id", "status", "owner"))
            for line in restarted.stdout.splitlines()
            if line
        ]
        if after_restart != expected + [(3, "open", "Mo")]:
            raise SystemExit(f"rows after restart differ: {after_restart}")
        if not (table / "metadata" / "version-hint.text").exists():
            raise SystemExit(f"table files left the warehouse: {table}")

        for sql in (
            "update notes set status = 'done' where id = 1",
            "delete from notes where owner = 'Lin'",
            "create table incoming (id int, status text, owner text)",
            "insert into incoming values (1, 'open', 'Eva'), (4, 'open', 'Raj')",
            "merge into notes using incoming on notes.id = incoming.id when matched then update set status = incoming.status when not matched then insert (id, status, owner) values (incoming.id, incoming.status, incoming.owner)",
        ):
            ran = subprocess.run(
                [str(SCALAKE), "sql", sql],
                check=False,
                capture_output=True,
                text=True,
                env=env,
            )
            if ran.returncode != 0:
                raise SystemExit(ran.stderr or ran.stdout)
        ref = duckdb.connect()
        ref.execute(
            "create table notes as select * from (values (1, 'open', 'Eva'), (2, 'done', 'Lin'), (3, 'open', 'Mo')) t(id, status, owner)"
        )
        ref.execute("update notes set status = 'done' where id = 1")
        ref.execute("delete from notes where owner = 'Lin'")
        ref.execute(
            "create table incoming as select * from (values (1, 'open', 'Eva'), (4, 'open', 'Raj')) t(id, status, owner)"
        )
        ref.execute(
            """
            merge into notes using incoming on notes.id = incoming.id
            when matched then update set status = incoming.status
            when not matched then insert (id, status, owner)
            values (incoming.id, incoming.status, incoming.owner)
            """
        )
        expect_dml = ref.execute(
            "select id, status, owner from notes order by id"
        ).fetchall()
        duck_dml = con.execute(
            f"SELECT id, status, owner FROM iceberg_scan('{table}') ORDER BY id"
        ).fetchall()
        printed_dml = subprocess.run(
            [
                str(SCALAKE),
                "sql",
                "--format",
                "json",
                "select id, status, owner from notes order by id",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        if printed_dml.returncode != 0:
            raise SystemExit(printed_dml.stderr or printed_dml.stdout)
        scalake_dml = [
            tuple(json.loads(line)[k] for k in ("id", "status", "owner"))
            for line in printed_dml.stdout.splitlines()
            if line
        ]
        if duck_dml != expect_dml or scalake_dml != expect_dml:
            raise SystemExit(
                f"dml rows differ:\n scalake {scalake_dml}\n duckdb {duck_dml}\n expected {expect_dml}"
            )
        compare_views(env, ref)
        compare_schema_evolution(env, con, written)
        compare_compaction(env, con, written)
        compare_expire_snapshots(env, con, written)
    print("iceberg rows, views, schema evolution, compaction and snapshot expiration match DuckDB")


if __name__ == "__main__":
    main()
