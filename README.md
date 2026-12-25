# Scalake

An open source alternative to Databricks: a lakehouse you run yourself, on open
formats, in storage you own.

Scalake is at the start. The engine is not written yet; this repository holds
the workspace and the website. The platform will be written in
[Zig](https://ziglang.org/) and its web interface in [Svelte](https://svelte.dev/). Python support will come as an
SDK.

## Layout

| Path | What it is |
| :-- | :-- |
| `apps/site` | The website, a static SvelteKit build |
| `apps/*` | What ships. The server and the console will live here |
| `packages/*` | The Zig libraries the apps are built from |
| `.moon` | [moon](https://moonrepo.dev/) workspace configuration |
| `.specify` | [Spec Kit](https://github.com/github/spec-kit) templates and the project constitution |

## Development

You need [moon](https://moonrepo.dev/docs/install) and [Bun](https://bun.sh/).
`.prototools` pins the versions.

```sh
bun install
moon run site:dev      # http://localhost:5173
moon run :check        # type-check every project
moon run :build        # build every project
```

## Publishing the website

A push to `main` that changes the site publishes it to
[GitHub Pages](https://scalake.github.io/platform/).

`moon run site:deploy` publishes it to Cloudflare Workers on `scalake.com` and
`www.scalake.com`. It needs `bunx wrangler login` with access to the
`scalake.com` zone and permission to edit DNS.

## License

[Apache License 2.0](LICENSE)
