# Quickstart

Ask questions of a folder of Markdown files with SQL. It takes about a minute.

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
printf -- '---\nstatus: open\nowner: Ada\n---\n# Pricing\nThree plans.\n' > notes/pricing.md
printf -- '---\nstatus: done\nowner: Ada\n---\n# Launch\nShip it.\n' > notes/launch.md
printf -- '---\nstatus: open\nowner: Lin\n---\n# Hiring\nTwo people.\n' > notes/hiring.md
```

## 3. Ask

```sh
scalake sql --format table "select owner, count(*) as open from 'notes/*.md' where status = 'open' group by owner order by owner"
```

```text
 owner │ open
───────┼──────
 Ada   │    1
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

## 4. Go on

- `scalake sql` without a query opens a shell. `.help` says what it can do.
- `'folder/*.parquet'`, `'data.csv'` and `'events.json'` can be queried the same way.
- `scalake sql -o open.parquet "select ..."` writes the rows to a file.
