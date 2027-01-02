# Quickstart

Ask questions of a folder of Markdown files with SQL, keep a named Iceberg table, and serve SQL on localhost. After the build, it takes a few minutes.

> There is no release yet. Until there is, [build from source](../README.md#build-from-source) and start at step 2.

## 1. Install

For Linux and macOS, on x86_64 and ARM. The script checks what it downloads.

```sh
curl -fsSL https://raw.githubusercontent.com/scalake/platform/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
```

## 2. Take some notes

Any folder of Markdown works. Fields at the top of the files become columns.

```sh
mkdir -p notes
printf -- '---\nstatus: open\nowner: Eva\n---\n# Pricing\nThree plans.\n' > notes/pricing.md
printf -- '---\nstatus: done\nowner: Eva\n---\n# Launch\nShip it.\n' > notes/launch.md
printf -- '---\nstatus: open\nowner: Lin\n---\n# Hiring\nTwo people.\n' > notes/hiring.md
```

## 3. Ask

```sh
scalake sql --format table "select owner, count(*) as open from 'notes/*.md' where status = 'open' group by owner order by owner"
```

```text
 owner │ open
───────┼──────
 Eva   │    1
 Lin   │    1
(2 rows)
```

The text of the files is there, too:

```sh
scalake sql --format table "select path from 'notes/*.md' where body like '%plans%'"
```

```text
 path
──────────────────
 notes/pricing.md
(1 row)
```

## 4. Keep a table

Name the rows once. Scalake writes Iceberg under `warehouse/`, and the table is still there after the process stops.

```sh
scalake sql "create table notes as select path, status, owner, body from 'notes/*.md'"
scalake sql --format table "select owner, count(*) as open from notes where status = 'open' group by owner order by owner"
```

```text
 owner │ open
───────┼──────
 Ada   │    1
 Lin   │    1
(2 rows)
```

## 5. Serve SQL on localhost

```sh
scalake serve
```

In another terminal:

```sh
curl -s http://127.0.0.1:8080/health
```

```text
{"ok":true}
```

Anonymous requests are denied. The console catalog and SQL editor fetch a local session, then call this server. From a clone, `moon run console:dev` opens the console on `localhost:5174`. A bind off localhost needs Authdog.

`psql` and other PostgreSQL clients speak to the same port (or a dedicated `--pg-port 5432`) with the session token as the password:

```sh
PGPASSWORD=$(cat warehouse/.scalake/session) psql -h 127.0.0.1 -p 8080 -U "$USER" -d scalake -c "select owner, count(*) as open from notes where status = 'open' group by owner order by owner"
```

## 6. Go on

- `scalake sql` without a query opens a shell. `.help` says what it can do.
- `'folder/*.parquet'`, `'data.csv'` and `'events.json'` can be queried the same way.
- `scalake sql -o open.parquet "select ..."` writes the rows to a file.
- `INSERT`, `UPDATE`, `DELETE`, `MERGE` and `VERSION AS OF` work on a named table.
- `OPTIMIZE` compacts small files of a named table into larger Parquet files while keeping old snapshots readable.
- `ALTER TABLE ... EXPIRE SNAPSHOTS` prunes old snapshots and unreferenced files while keeping retained versions readable.
- `ALTER TABLE` adds, renames and drops columns on a named table while keeping old versions readable.
- `CREATE VIEW` and `DROP VIEW` keep a query under a name.
