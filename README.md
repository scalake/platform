# Scalake

An open source alternative to Databricks: a lakehouse you run yourself, on open
formats, in storage you own.

Scalake is at the start. The engine is not written yet; this repository holds
the workspace, a `scalake` binary that reports its version, and the website. The platform will be written in
[Zig](https://ziglang.org/) and its web interface in [Svelte](https://svelte.dev/). Python support will come as an
SDK.

## Layout

| Path | What it is |
| :-- | :-- |
| `apps/site` | The website, a static SvelteKit build |
| `apps/scalake` | The `scalake` binary |
| `packages/core` | The Zig library the binary is built from |
| `packages/compress` | Snappy, LZ4, gzip and Zstandard |
| `packages/parquet` | Reads and writes Parquet files |
| `packages/textfile` | Reads and writes CSV and JSON files |
| `packages/sql` | Reads and writes SQL, and points at the mistakes in it |
| `packages/markdown` | Reads Markdown files as a table, with their front matter |
| `packages/storage` | One interface over object storage: local files and S3 |
| `packages/types` | SQL types, casts, and a time zone database that is part of the binary |
| `packages/columnar` | Columns in memory, in the [Arrow](https://arrow.apache.org/) layout |
| `.moon` | [moon](https://moonrepo.dev/) workspace configuration |
| `.specify` | [Spec Kit](https://github.com/github/spec-kit) templates and the project constitution |

## Development

You need [moon](https://moonrepo.dev/docs/install), [Bun](https://bun.sh/) and
[Zig](https://ziglang.org/download/) 0.16.0. `.prototools` pins the versions.

```sh
bun install
moon run :check        # check formatting and types in every project
moon run :test         # run the tests
moon run :interop      # compare with DuckDB, pyarrow, zoneinfo and MinIO, needs uv and Go
moon run :build        # build every project
apps/scalake/zig-out/bin/scalake version
moon run site:dev      # the website on http://localhost:5173
```

## Publishing the website

A push to `main` that changes the site publishes it to
[GitHub Pages](https://scalake.github.io/platform/).

`moon run site:deploy` publishes it to Cloudflare Workers on `scalake.com` and
`www.scalake.com`. It needs `bunx wrangler login` with access to the
`scalake.com` zone and permission to edit DNS.

## License

[Apache License 2.0](LICENSE)
