"""Checks that PostgreSQL wire clients (`libpq` via psycopg, and `psql` when on
PATH) see the exact same rows as `scalake serve` over HTTP, enforce local and
Authdog authentication, and refuse unsupported operations by name."""

import json
import os
import shutil
import subprocess
import tempfile
import threading
import urllib.request
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import psycopg
from psycopg import pq

EXE = str(Path(__file__).parents[1] / "zig-out/bin/scalake")

AUTHDOG_USERINFO = json.dumps(
    {
        "meta": {"code": 200, "message": "Success"},
        "session": {"remainingSeconds": 3600},
        "user": {
            "id": "user-1",
            "externalId": "ext-1",
            "userName": "eva",
            "displayName": "Eva",
            "nickName": None,
            "profileUrl": None,
            "title": None,
            "userType": None,
            "preferredLanguage": None,
            "locale": "en-US",
            "timezone": None,
            "active": True,
            "names": {
                "id": "name-1",
                "formatted": None,
                "familyName": "Eva",
                "givenName": "Eva",
                "middleName": None,
                "honorificPrefix": None,
                "honorificSuffix": None,
            },
            "photos": [],
            "phoneNumbers": [],
            "addresses": [],
            "emails": [{"id": "email-1", "value": "eva@example.com", "type": None}],
            "verifications": [],
            "provider": "authdog",
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z",
            "environmentId": "env-1",
        },
    }
).encode()


def http_json(url, token=None, sql=None):
    headers = {}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(
        url,
        data=sql.encode() if sql is not None else None,
        headers=headers,
        method="POST" if sql is not None else "GET",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode())


def start_server(folder, extra_args=(), extra_env=None):
    env = {"PATH": os.environ["PATH"], "USER": "eva"}
    if extra_env:
        env.update(extra_env)
    proc = subprocess.Popen(
        [EXE, "serve", "--port", "0", "--pg-port", "0", *extra_args],
        cwd=folder,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    line = proc.stdout.readline().strip()
    assert "http://127.0.0.1:" in line and "postgres://127.0.0.1:" in line, line
    http_port = int(line.split("http://127.0.0.1:")[1].split()[0])
    pg_port = int(line.split("postgres://127.0.0.1:")[1].split()[0])
    return proc, http_port, pg_port


def normalize(value):
    if value is None or isinstance(value, (bool, int, str, list, dict)):
        return value
    if isinstance(value, Decimal):
        return int(value) if value == value.to_integral_value() else round(float(value), 6)
    if isinstance(value, float):
        return round(value, 6)
    return str(value)


def normalize_http(value):
    if isinstance(value, float):
        return round(value, 6)
    return value


def check_local_parity():
    assert pq.__impl__ == "binary", pq.__impl__
    with tempfile.TemporaryDirectory() as raw:
        folder = Path(raw)
        (folder / "notes.csv").write_text("owner,status,points\nEva,open,10\nLin,done,25\nEva,open,15\n")
        proc, http_port, pg_port = start_server(folder)
        try:
            base = f"http://127.0.0.1:{http_port}"
            session = http_json(f"{base}/v1/local-session")
            token = session["token"]

            # Bad and empty credentials fail closed
            for bad in ("", "wrong-token"):
                try:
                    psycopg.connect(
                        host="127.0.0.1",
                        port=pg_port,
                        user="eva",
                        password=bad,
                        dbname="scalake",
                        autocommit=True,
                    ).close()
                    raise AssertionError("expected authentication failure")
                except psycopg.OperationalError as exc:
                    assert "wrong-token" not in str(exc)

            # Both dedicated --pg-port and first-byte detection on --port work
            for target_port in (pg_port, http_port):
                with psycopg.connect(
                    host="127.0.0.1",
                    port=target_port,
                    user="eva",
                    password=token,
                    dbname="scalake",
                    autocommit=True,
                ) as conn:
                    assert conn.execute("SELECT 1 + 1 AS two").fetchall() == [(2,)]

            with psycopg.connect(
                host="127.0.0.1",
                port=pg_port,
                user="eva",
                password=token,
                dbname="scalake",
                autocommit=True,
            ) as conn:
                conn.execute(
                    "CREATE TABLE items (id INT, owner VARCHAR, active BOOLEAN, ratio DOUBLE, day DATE)"
                )
                cur = conn.execute(
                    "INSERT INTO items VALUES "
                    "(1, 'Eva', true, 1.25e0, DATE '2026-03-01'), "
                    "(2, 'Lin', false, NULL, DATE '2026-03-02'), "
                    "(3, '', true, -4.5e0, DATE '2026-03-03')"
                )
                assert cur.rowcount == 3
                conn.execute("UPDATE items SET ratio = 2.5e0 WHERE id = 2")
                conn.execute("CREATE VIEW active_items AS SELECT id, owner, ratio FROM items WHERE active")

                queries = [
                    "SELECT id, owner, active, ratio, CAST(day AS VARCHAR) AS day FROM items ORDER BY id",
                    "SELECT id, owner, ratio FROM active_items ORDER BY id",
                    "SELECT owner, count(*) AS n, sum(points) AS total FROM 'notes.csv' GROUP BY owner ORDER BY owner",
                    "SELECT 12.34 AS price, [1, 2, 3] AS nums, {'k': 'v'} AS meta, '日本語' AS label",
                    "SHOW TABLES",
                    "DESCRIBE items",
                ]
                for sql in queries:
                    http_res = http_json(f"{base}/v1/sql", token=token, sql=sql)
                    http_rows = [[normalize_http(v) for v in r] for r in http_res["rows"]]

                    # Extended / standard psycopg execute + prepared statement
                    for prepare in (False, True):
                        cur = conn.execute(sql, prepare=prepare)
                        pg_cols = [d.name for d in cur.description]
                        pg_rows = [[normalize(v) for v in r] for r in cur.fetchall()]
                        assert pg_cols == [c["name"] for c in http_res["columns"]], (sql, pg_cols, http_res["columns"])
                        assert pg_rows == http_rows, (sql, pg_rows, http_rows)

                    # Raw libpq PQexec (Simple Query protocol, identical to psql)
                    pg_res = conn.pgconn.exec_(sql.encode())
                    assert pg_res.status == pq.ExecStatus.TUPLES_OK, (sql, pg_res.error_message)
                    assert pg_res.ntuples == len(http_rows), (sql, pg_res.ntuples, len(http_rows))
                    assert [pg_res.fname(i).decode() for i in range(pg_res.nfields)] == [
                        c["name"] for c in http_res["columns"]
                    ]
                    for r_idx, expected_row in enumerate(http_rows):
                        for c_idx, expected_val in enumerate(expected_row):
                            raw_val = pg_res.get_value(r_idx, c_idx)
                            assert (raw_val is None) == (expected_val is None), (sql, r_idx, c_idx, raw_val, expected_val)
                            if raw_val is not None and isinstance(expected_val, str):
                                assert raw_val.decode() == expected_val

                # Zero-row query still sends RowDescription
                cur = conn.execute("SELECT id, owner FROM items WHERE id > 999")
                assert [d.name for d in cur.description] == ["id", "owner"]
                assert cur.fetchall() == []

                # Empty query returns EMPTY_QUERY cleanly
                empty_res = conn.pgconn.exec_(b"  -- nothing here\n")
                assert empty_res.status == pq.ExecStatus.EMPTY_QUERY

                # Unsupported operations are refused by name and connection recovers
                try:
                    conn.execute("BEGIN")
                    raise AssertionError("expected BEGIN refusal")
                except psycopg.errors.FeatureNotSupported as exc:
                    assert "transactions are not supported yet" in str(exc)

                try:
                    with psycopg.RawCursor(conn) as raw_cur:
                        raw_cur.execute("SELECT $1", (42,))
                    raise AssertionError("expected parameter refusal")
                except psycopg.errors.FeatureNotSupported as exc:
                    assert "parameters are not supported yet" in str(exc)

                assert conn.execute("SELECT count(*) FROM items").fetchall() == [(3,)]

                # If psql CLI is installed on this machine, run it directly too
                psql = shutil.which("psql")
                if psql:
                    psql_env = {**os.environ, "PGPASSWORD": token}
                    out = subprocess.check_output(
                        [
                            psql,
                            "-X",
                            "-h",
                            "127.0.0.1",
                            "-p",
                            str(pg_port),
                            "-U",
                            "eva",
                            "-d",
                            "scalake",
                            "-A",
                            "-t",
                            "-F",
                            "|",
                            "-c",
                            "SELECT id, owner FROM items WHERE id <= 2 ORDER BY id",
                        ],
                        env=psql_env,
                        text=True,
                    )
                    assert out.strip().splitlines() == ["1|Eva", "2|Lin"], out
        finally:
            proc.kill()
            proc.wait()
    print("postgres wire: local session auth, simple & extended queries, and HTTP parity match", flush=True)


def check_authdog_session():
    live_token = "live-authdog-token-abc"

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/v1/userinfo" and self.headers.get("Authorization") == f"Bearer {live_token}":
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(AUTHDOG_USERINFO)))
                self.end_headers()
                self.wfile.write(AUTHDOG_USERINFO)
            else:
                body = b'{"error":"unauthorized"}'
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        def log_message(self, *_args):
            pass

    mock = HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=mock.serve_forever, daemon=True)
    thread.start()
    authdog_url = f"http://127.0.0.1:{mock.server_address[1]}"

    with tempfile.TemporaryDirectory() as raw:
        proc, http_port, pg_port = start_server(Path(raw), extra_env={"AUTHDOG_URL": authdog_url})
        try:
            try:
                psycopg.connect(
                    host="127.0.0.1",
                    port=pg_port,
                    user="eva",
                    password="expired-token",
                    dbname="scalake",
                    autocommit=True,
                ).close()
                raise AssertionError("expected Authdog denial")
            except psycopg.OperationalError:
                pass

            with psycopg.connect(
                host="127.0.0.1",
                port=pg_port,
                user="eva",
                password=live_token,
                dbname="scalake",
                autocommit=True,
            ) as conn:
                conn.execute("CREATE TABLE shared_notes (n INT, title VARCHAR)")
                conn.execute("INSERT INTO shared_notes VALUES (1, 'Pricing'), (2, 'Hiring')")
                pg_rows = conn.execute("SELECT n, title FROM shared_notes ORDER BY n").fetchall()
                http_rows = http_json(
                    f"http://127.0.0.1:{http_port}/v1/sql",
                    token=live_token,
                    sql="SELECT n, title FROM shared_notes ORDER BY n",
                )["rows"]
                assert [list(r) for r in pg_rows] == http_rows
        finally:
            proc.kill()
            proc.wait()
            mock.shutdown()
            mock.server_close()
    print("postgres wire: Authdog userinfo gating matches HTTP", flush=True)


if __name__ == "__main__":
    check_local_parity()
    check_authdog_session()
