# CLAUDE.md

Guidance for Claude Code when it works in this repository.

## What this is

`cirqueduci` is a command-line tool for the CircleCI v2 REST API. It lists
pipelines, workflows, and jobs. It triggers pipelines, approves manual-approval
gates, watches pipelines until they finish, and pulls step logs, artifacts, and
test metadata.

The project is a Swift package with two targets. All logic is in the
`CircleCIKit` library. The `cirqueduci` executable is a thin wrapper. The
executable parses arguments, calls into `CircleCIKit`, and formats output. Do not
put business logic in the executable.

## Build and test

```bash
swift build
swift test
```

Tests do not use the live network. Each test injects a `StubTransport` that
returns canned JSON. This makes URL building, headers, pagination, and decoding
verifiable offline.

## Repository structure

- `Package.swift` — the package manifest. It declares the two targets, the two
  test targets, and the single dependency (`swift-argument-parser`).
- `Sources/CircleCIKit/` — the library. It holds the API client, the models, the
  HTTP layer, `.env` discovery, token resolution, and output formatting.
- `Sources/cirqueduci/` — the executable. It holds the root command and one file
  per subcommand.
- `Tests/CircleCIKitTests/` — the library tests, with shared helpers in
  `Support/`.
- `Tests/CLITests/` — the command-parsing tests for the executable.

### Inside `Sources/CircleCIKit/`

- `APIs/` — the client. There are two layers (see Architecture below):
  `CircleCIAPI` (low-level) and `CircleCIClient` (high-level facade). The facade
  has extensions for logs, watch, and artifacts.
- `Models/` — the `Codable` request and response types (pipelines, workflows,
  jobs, steps, artifacts, projects, and the `Paged` and `Status` helpers).
- `HTTP/` — the `HTTPTransport` protocol and its `URLSession` implementation.
  Tests replace the transport.
- `Helpers/` — output formatting (`OutputFormatter`, `Rows`) and JSON coding
  (`CircleCIJSON`).
- `CircleCIError.swift`, `DotEnv.swift`, `TokenResolver.swift` — the error type,
  the `.env` reader, and the token resolver.

### Inside `Sources/cirqueduci/`

- `Cirqueduci.swift` — the `@main` root command. It lists every subcommand,
  resolves the token once at start, and holds the shared `emit` helper and shared
  option groups.
- `Commands/` — one file per subcommand (for example `PipelinesCommand`,
  `TriggerCommand`, `ApproveCommand`, `WatchCommand`, `LogsCommand`).

## Architecture

The client has two layers. Keep the split when you add features.

- `CircleCIAPI` (low-level) — holds the token and the injectable
  `HTTPTransport`. It builds each request with the `Circle-Token` header and
  returns **one page** as `Result<Model, CircleCIError>`. Retry and backoff for
  429 and 5xx responses live here.
- `CircleCIClient` (high-level facade) — wraps `CircleCIAPI`. It `throws` typed
  errors, walks pages until the limit or the last page, and returns arrays.
  **Pagination lives only here**, not in the low-level client. This is the entry
  point the CLI and higher-level code use.

The design mirrors the `hunch` tool: `CircleCIAPI` is like `NotionAPI`, and
`CircleCIClient` is like `HunchAPI`. Unlike `hunch`, the initializers are public
and take the transport, so tests inject canned JSON.

## Conventions

- Every listing command accepts `--format table|json|jsonl|id`. The default is
  `table`.
- Project slugs use the v2 form, for example `gh/museapphq/Muse`.
- The token comes from the `CIRCLECI_API_KEY` environment variable (with
  `CIRCLECI_TOKEN` as a fallback). If neither is set, the tool searches up the
  directory tree for a `.env` file and reads the same keys. It sends the token as
  the `Circle-Token` header.
- Keep the executable thin. Add new behavior to `CircleCIKit` and call it from a
  command.
- When you add a command, decide whether it is read-only or a write command
  (see below). A read-only one gets `ReadOnlyCommand` and a line in
  `ReadOnly.sharedCommands`.

## Read-only and write commands

`cirqueduci ro <command>` holds only the read-only commands, so Adam can allow
an agent `Bash(cirqueduci ro:*)` and nothing else.
`Sources/cirqueduci/Commands/ReadOnlyCommand.swift` defines it.

- A **read-only** command changes nothing on CircleCI (it sends only GET
  requests) **and** writes no local file. Declare it
  `struct X: ReadOnlyCommand` and add it to `ReadOnly.sharedCommands`. It then
  appears both as `cirqueduci x` and `cirqueduci ro x`, as the same type.
- A **write** command (`trigger`, `approve`, `cancel`, `rerun`) is declared
  `struct X: AsyncParsableCommand` and added only to
  `Cirqueduci.configuration.subcommands`, after the shared commands. Never mark
  it `ReadOnlyCommand`. The ro arrays are typed `[any ReadOnlyCommand.Type]`, so
  the compiler keeps write commands out of `ro`.
- A **command whose only write is an option that saves files** gets two types
  with the same `commandName`. `artifacts` is one: its `--download <dir>` writes
  files. The full form (`ArtifactsCommand`) goes only at the top level. The ro
  form (`ReadOnlyArtifactsCommand`) goes in `ReadOnly.commands`, not
  `sharedCommands`, and its `--download` takes one exact artifact path and
  writes the bytes to stdout. Under `ro`, any file write is the caller's shell
  redirect, inside the agent's sandbox. Both share one `@OptionGroup`
  (`ArtifactsOptions`) and its listing, so they cannot drift.
- `ro` stays the last root subcommand. A static lookup by type (such as
  `helpMessage(for:)`) finds a shared command at its first parent, which must be
  the top level.
- Backstop: `Cirqueduci.main` sets `CircleCIAPI.shared.readOnly` when
  `ReadOnly.isInvoked(by:)` sees `ro` as the first argument. `CircleCIAPI.send`,
  the only function that calls the transport, then refuses every request other
  than a GET with `.readOnlyViolation`, before any network.

`ReadOnlyCommandTests` pins the exact ro list and every ro command's USAGE line.
It checks that every top-level read-only command is under `ro` as the same type,
and that write commands fail to parse under `ro`. A new option on a shared
command changes its pinned USAGE line, which forces a decision on whether `ro`
may have it. `ReadOnlyTests` checks the GET-only guard.

## More detail

See `README.md` for the full command reference and end-to-end examples.
