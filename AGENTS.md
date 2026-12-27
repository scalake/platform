## Stack

- The platform (engine, server, command line) is written in Zig.
- Every web interface, including the website, is written in Svelte 5 with SvelteKit.
- Python is offered only through an SDK that runs in the user's process. The
  platform never embeds or runs Python.
- Bun is the package manager and JavaScript runtime. moon runs every task.
- `.prototools` pins moon, Bun and Zig.

## Layout

moon projects live in `apps/*` (what ships) and `packages/*` (Zig libraries).
Each has a `moon.yml`. A Zig project is tagged `zig` and inherits `check` and
`test` from `.moon/tasks/zig.yml`; they run the `zig` on `PATH`, because moon has
no Zig toolchain. `packages/core/build.zig` refuses any version but the pinned one.

`apps/console` is a single-page app. Its pages reach data only through the `Api`
interface in `src/lib/api`. The catalog and SQL editor call `scalake serve`.
`sample.ts` still implements the same interface with made-up tables. The jobs,
dashboards and other activity in `activity.ts` are made up too, from fixed seeds.

## Commands

```
bun install
moon run site:dev      # dev server on localhost:5173; run it in the background
moon run console:dev   # web console on localhost:5174; catalog and SQL need scalake serve
moon run :check        # formatting and types
moon run :test         # tests
moon run :interop      # compare with other implementations, needs uv
moon run exec:races    # find data races between threads
moon run :build        # build every project
moon run bench:compare -- main work   # is it faster? two commits, or `work`; run nothing else
moon run bench:scaling -- 1 8 --apart         # how much more cores bring; half an hour
```

Run `moon run :check :test :build` before a commit. A push runs the same in CI. The
interop comparisons run there only when started: `gh workflow run interop.yml`.

## Reference data

`packages/types/tests/casts.tsv` is recorded from DuckDB and `packages/types/src/zones.bin`
is built from tzdata. Never edit them by hand: run `record_casts.py` or
`make_zones.py` in `packages/types/tests` with the versions pinned in its
`moon.yml`. A cast that differs from DuckDB on purpose needs a row with a reason
in `differences.tsv`.

## Planning

Work follows Spec Kit in numbered waves: one `specs/NNN-name/` directory per
wave, one exit test per wave. Principles are in `.specify/memory/constitution.md`.

`specs/` is ignored by git, and this repository is public. Never commit it,
force-add it, or link to it from a committed file. If it exists in your
checkout, `specs/ROADMAP.md` holds the wave order.

## Deploy

- GitHub Pages: a push to `main` publishes `apps/site` under `/platform`. Build
  internal links with `resolve()` from `$app/paths` so they work there.
- Cloudflare Workers (scalake.com): `moon run site:deploy`.

## Documentation

- Svelte and SvelteKit: https://svelte.dev/docs
- moon: https://moonrepo.dev/docs
- Zig 0.16: https://ziglang.org/documentation/0.16.0/
