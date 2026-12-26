# Contributing

Thank you for helping. Scalake is young, so small and well tested changes get in fastest.

## Before you start

- For a bug, open an issue with the query, what came out, and what `scalake version` prints. If you can, add a small file that shows it.
- For a feature, open an issue first, so that nobody builds what does not fit.

## Set up

Follow [Build from source](README.md#build-from-source). Before you push, run:

```sh
moon run :check :test :build
```

`moon run <package>:interop` compares a package with DuckDB, pyarrow and others. It needs [uv](https://docs.astral.sh/uv/). Run it for the packages you change.

## What we look for

- **Correct before fast.** A new function or operator is compared with an independent program, not only with values you worked out by hand.
- **A clear refusal beats a wrong answer.** What is not supported yet says so by name.
- **A speed claim needs a measurement** that others can repeat.
- The platform is Zig, web interfaces are Svelte. Python stays in tests and in the SDK.
- New dependencies need a reason in the pull request.

## Pull requests

Keep one change in each. Say what it does and how you tested it. Contributions are licensed as [Apache-2.0](LICENSE), with no additional terms.
