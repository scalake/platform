# Scalake

Marketing site for Scalake — the AI Knowledge Database.

## Setup

Requires [Bun](https://bun.sh/).

```sh
bun install
```

## Commands

| Command            | Action                                      |
| :----------------- | :------------------------------------------ |
| `bun run dev`      | Start local dev server at `localhost:4321`  |
| `bun run build`    | Build production site to `./dist/`          |
| `bun run preview`  | Preview the production build locally        |
| `bun run deploy`   | Build and deploy to Cloudflare (scalake.com)|

## Deploy

The site is a static Astro build published to Cloudflare Workers via Wrangler, on `scalake.com` and `www.scalake.com`.

```sh
bun run deploy
```

You need a Cloudflare account with the `scalake.com` zone, and to be logged in (`bunx wrangler login`). Wrangler needs permission to edit DNS so Custom Domains can create records; if `scalake.com` does not resolve after deploy, refresh login or add the hostname under the Worker’s **Domains & Routes** in the Cloudflare dashboard.
