# Scalake Constitution

Scalake is an open source alternative to Databricks. Every spec, plan and task
list is checked against this page.

## Core Principles

### I. Zig and Svelte

The platform is written in Zig: engine, storage, catalog, server, cluster and
command line. Everything shown in a browser is written in Svelte. Python
is offered through the SDK: a client library that runs in the user's own
process. The platform never embeds or runs Python. Another client library needs
a named case in a plan.

### II. Correct Before Fast (NON-NEGOTIABLE)

A wrong answer is the worst defect this project can ship. Every operator is
checked against an independent oracle: a reference engine, a published answer
set or a recorded result. What is not supported is refused with a message that
names it. It never returns a partial or approximate answer silently.

### III. Measure, Then Claim

A performance claim gives the number, the command and the machine. An
optimization lands with a before and after. A result inside the noise floor is
reported as no difference.

### IV. Open Formats, No Lock-in

Data stays in open formats, in storage the user owns, and other engines can read
it. Public protocols come before private ones. Leaving Scalake must never
require an export.

### V. One Binary to Start

A single binary with no required services runs on a laptop. The same binary
forms a cluster. A new third-party dependency needs a written reason in the plan.

### VI. Secure by Default

Access is denied unless it is granted, and every protocol goes through the same
check. All input from files, networks and users is hostile: parsers have limits
and are fuzzed. Secrets never reach logs, errors or the repository.

### VII. Tests First

A bug is closed by a failing test, then the fix. Every wave names its exit test
before work starts.

## Constraints

- **Layout.** `apps/` holds what ships, `packages/` holds the libraries it is
  built from. Each is a moon project, and moon tasks are the only entry point CI
  uses.
- **License.** Apache-2.0. A dependency must have a compatible license.
- **Versions.** `.prototools` pins moon, Bun and Zig.
- **Public repository.** `specs/` stays local and is never committed. Committed
  files do not link to it.

## Workflow

- Work is grouped into numbered waves, one `specs/NNN-name/` directory each,
  with one exit test.
- The order is `/speckit-specify`, `/speckit-clarify` when something is
  ambiguous, `/speckit-plan`, `/speckit-tasks`, `/speckit-analyze`,
  `/speckit-implement`.
- A plan has a Constitution Check that names the principles it touches.
- A wave that misses its exit stays open. The exit is not rewritten to match the
  result.

## Governance

This constitution takes precedence over habit. An amendment is a commit that
edits this file, raises the version, and updates the specs it affects.
Principle II cannot be waived for a single wave.

**Version**: 1.1.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2026-12-25
