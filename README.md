<h1 align="center">Scalake</h1>

<p align="center">
<b>The lakehouse you run yourself.</b>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
  <a href="https://github.com/scalake/platform/actions/workflows/ci.yml"><img alt="Tests" src="https://img.shields.io/github/actions/workflow/status/scalake/platform/ci.yml?branch=main&label=tests" /></a>
</p>

<p align="center">
  <a href="https://scalake.github.io/platform/">Website</a> ·
  <a href="#features">Features</a> ·
  <a href="#web-console">Web console</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="docs/quickstart.md">Quickstart</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#license">License</a>
</p>

```console
$ scalake sql --format table "select status, count(*) as notes from 'notes/*.md' group by status order by notes desc"
 status │ notes
────────┼───────
 open   │     2
 done   │     1
(2 rows)
```

Scalake is an open source alternative to Databricks. From source, one binary
queries files, keeps named Iceberg tables, and answers SQL on localhost. There
is no packaged release yet.

## Features

These parts work today:

- Query files in a shell with history and completion, or in a script. It writes tables, CSV, JSON and Parquet.
- Read and write Parquet, CSV and JSON files.
- Take columns from folders such as `year=2024/month=5`, and open only the files that a query needs. `EXPLAIN ANALYZE` shows what was read.
- Read a folder of Markdown files as a table, with their front matter as columns.
- Keep files on a local disk or in S3 storage, tested with MinIO.
- Keep what was read from S3 in memory, and with `--cache-dir` on disk, so that a second query fetches no data again. An object that changed is always read again.
- Parse SQL, and point at the mistakes in it. As in DuckDB, `FROM` can come first, and `DESCRIBE`, `SUMMARIZE` and `SHOW TABLES` say what is there.
- Plan a query: find its tables and columns, and the type of every result.
- Calculate expressions on columns, with more than 230 SQL functions, and regular expressions as in RE2.
- Group and summarize rows with DISTINCT, FILTER, GROUPING SETS, ROLLUP and CUBE.
- Keep to a memory limit with `--memory-limit`. Sorts, joins and most groupings that do not fit continue on disk.
- Run queries on a local Parquet file faster with `--engine auto`. It uses [scaupdb](https://github.com/dbrrt/scaupdb) for the queries that both engines answer alike, and keeps what they read in memory.
- Join tables: INNER, LEFT, RIGHT, FULL, CROSS, SEMI and ANTI.
- Sort rows by any type, and combine queries with UNION, INTERSECT and EXCEPT.
- Use subqueries, WITH RECURSIVE, and window functions with every kind of frame.
- Query Parquet, CSV, JSON and Markdown files with SQL, in a folder or in S3. All 22 TPC-H queries return the reference answers, and all 43 ClickBench queries give the rows of DuckDB.
- Keep named Iceberg tables in a warehouse folder. `CREATE TABLE`, `INSERT`, `UPDATE`, `DELETE`, `MERGE` and `VERSION AS OF` keep the same rows as DuckDB, and DuckDB can read the tables Scalake writes.
- Answer SQL on localhost with `scalake serve`. Anonymous requests are denied. A bind off localhost needs Authdog.
- Hand data to other tools in the [Arrow](https://arrow.apache.org/) layout.

## Web console

Start `scalake serve`, then run `moon run console:dev`. The catalog and the SQL
editor call that local server. Dashboards, pipelines and the other activity
screens still show sample data.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/dashboards-dark.webp">
  <img src=".github/screenshots/dashboards-light.webp" alt="A dashboard with revenue, orders and returns, and charts by country">
</picture>

<table>
  <tr>
    <td width="50%">
      <b>SQL editor</b><br/>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/sql-dark.webp">
        <img src=".github/screenshots/sql-light.webp" alt="The SQL editor with a query of named notes and the rows it returned">
      </picture>
    </td>
    <td width="50%">
      <b>Pipelines</b><br/>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/pipelines-dark.webp">
        <img src=".github/screenshots/pipelines-light.webp" alt="The tables of a pipeline as a graph, and how long its updates took">
      </picture>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <b>Compute</b><br/>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/compute-dark.webp">
        <img src=".github/screenshots/compute-light.webp" alt="The load, memory and disk of three machines">
      </picture>
    </td>
    <td width="50%">
      <b>Query history</b><br/>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/history-dark.webp">
        <img src=".github/screenshots/history-light.webp" alt="Queries in each hour, and where their time went">
      </picture>
    </td>
  </tr>
</table>

## Architecture

This is a prototype of the design. Solid boxes are built, dashed boxes are planned.

```mermaid
flowchart TB
    subgraph clients["Clients"]
        direction LR
        console["Web console"] ~~~ shell["SQL shell"] ~~~ sdk["Python SDK"] ~~~ bi["BI tools"]
    end
    subgraph server["Server"]
        direction LR
        api["HTTP on<br/>localhost"] ~~~ catalog["Catalog and<br/>permissions"] ~~~ jobs["Pipelines"]
    end
    subgraph engine["SQL engine"]
        direction LR
        parser["Parser"] --> planner["Planner"] --> executor["Execution"]
    end
    subgraph lake["Tables and files"]
        direction LR
        tables["Iceberg"] --> files["Parquet, CSV,<br/>JSON, Markdown"] --> columns["Columns in memory,<br/>Arrow layout"]
    end
    subgraph storage["Storage you own"]
        direction LR
        disk[("Local disk")] ~~~ s3[("S3")]
    end

    clients --> server --> engine --> lake --> storage

    classDef planned stroke-dasharray: 5 5
    class sdk,bi,catalog,jobs planned
```

The server, the engine and the tables layer are one binary, written in Zig.
The web console is written in Svelte. Python code runs in your own process
through the SDK, never inside the platform. The shell needs no server: it runs
the engine itself. `scalake serve` is the local HTTP server. A shared catalog
that other engines reach, jobs, and the Python SDK are still planned.

## Build from source

You need [moon](https://moonrepo.dev/docs/install), [Bun](https://bun.sh/) and
[Zig](https://ziglang.org/download/) 0.16.0. `.prototools` pins the versions.

```sh
git clone https://github.com/scalake/platform.git
cd platform
bun install
moon run scalake:build
apps/scalake/zig-out/bin/scalake sql
```

This build checks a lot and is slow. For large files, run
`zig build -Doptimize=ReleaseSafe` in `apps/scalake`, which takes some minutes.

| Task | Description |
| :-- | :-- |
| `moon run :check` | Check formatting and types |
| `moon run :test` | Run the tests |
| `moon run :interop` | Compare with DuckDB, pyarrow and others. Needs uv |
| `moon run :build` | Build every project |
| `moon run bench:compare -- main work` | Compare the speed of two commits, or of your changes, on TPC-H and ClickBench. Takes about 8 minutes. Needs uv |
| `moon run site:dev` | Serve the website on `localhost:5173` |
| `moon run console:dev` | Serve the web console on `localhost:5174`. Catalog and SQL need `scalake serve` |
| `moon run site:deploy` | Publish the website to `scalake.com`. Needs `bunx wrangler login` with access to that zone and its DNS |

## License

[Apache-2.0](LICENSE). [CONTRIBUTING.md](CONTRIBUTING.md) says how to help. Contributions submitted for inclusion in Scalake are licensed as Apache-2.0, with no additional terms.
