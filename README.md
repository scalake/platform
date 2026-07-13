# Scalake

Marketing site for Scalake — the AI database for large Markdown lakes.

## Setup

Requires [Deno](https://deno.com/).

```sh
deno install
```

## Commands

| Command            | Action                                      |
| :----------------- | :------------------------------------------ |
| `deno task dev`    | Start local dev server at `localhost:4321`  |
| `deno task build`  | Build production site to `./dist/`          |
| `deno task preview`| Preview the production build locally        |
| `deno task deploy` | Build and deploy to Cloudflare (scalake.com)|

## Deploy

The site is a static Astro build published to Cloudflare Workers via Wrangler, on `scalake.com` and `www.scalake.com`.

```sh
deno task deploy
```

You need a Cloudflare account with the `scalake.com` zone, and to be logged in (`deno run -A npm:wrangler login`). Wrangler needs permission to edit DNS so Custom Domains can create records; if `scalake.com` does not resolve after deploy, refresh login or add the hostname under the Worker’s **Domains & Routes** in the Cloudflare dashboard.

Preview URL (always available): https://scalake.authdog.workers.dev
