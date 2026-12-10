# cirqueduci

A command-line tool for the [CircleCI](https://circleci.com) v2 REST API. View
current and recent pipelines, trigger them, approve manual-approval gates, wait
on a build to completion, and pull step logs and artifacts.

`cirqueduci` is built as a Swift package: all logic lives in the `CircleCIKit`
library (fully unit-tested against mocked API replies — no live network in
tests), and the CLI executable is a thin wrapper that parses arguments and
formats output.

## Installation

Install globally using [Mint](https://github.com/yonaskolb/Mint):

```bash
mint install adamwulf/cirqueduci@main --force
```

Or build from source:

```bash
swift build -c release
cp .build/release/cirqueduci /usr/local/bin/
```

## Authentication

`cirqueduci` reads a CircleCI [personal API token](https://app.circleci.com/settings/user/tokens)
from the environment variable `CIRCLECI_API_KEY` (with `CIRCLECI_TOKEN` accepted
as a fallback). If neither is set, it searches **up** the directory hierarchy for
a `.env` file and reads the same keys from it:

```bash
# .env
CIRCLECI_API_KEY=your_circleci_personal_token
```

The token is sent to CircleCI as the `Circle-Token` header.

## Usage

Every listing command accepts `--format table|json|jsonl|id` (default `table`).
Project slugs use the v2 form, e.g. `gh/museapphq/Muse`.

`recent` scans the newest 50 pipelines by default (`--limit`) and sorts matching
rows by descending pipeline number. `--hours` controls the window for completed
jobs, approval waits, and pipelines still starting (24 hours by default).
Running and queued jobs within the scan have no age limit. Use `--running` to
see only those jobs.

`DETAILS` counts matching jobs across workflow attempts by state, including
running and queued jobs, pending approval gates, and recently completed jobs.
A `+` after an approval count means the latest attempt of at least one workflow
reports a hold within the activity window without listing a gate. Jobs named
`slack/approval-notification-*` are counted as notifications. `STATUS` uses the
latest attempt of each workflow and can reflect builds outside the activity
window. `LAST ACTIVITY` uses the latest matching job timestamp, with workflow
and pipeline timestamps as fallbacks.
Use `--format json` or `--format jsonl` for the matching jobs, including names
and job numbers, alongside each pipeline and its workflows.

```bash
# Who am I / my orgs
cirqueduci me
cirqueduci me --orgs

# List followed projects, or show one
cirqueduci projects
cirqueduci projects gh/museapphq/Muse

# List pipelines for a project (optionally by branch), an org, or by id
cirqueduci pipelines --project gh/museapphq/Muse --branch main --limit 10
cirqueduci pipelines --org gh/museapphq --mine
cirqueduci pipelines <pipeline-id>

# Show running, waiting, and recent pipelines
cirqueduci recent --project gh/museapphq/Muse
cirqueduci recent --project gh/museapphq/Muse --hours 6
cirqueduci recent --project gh/museapphq/Muse --running

# Drill down: pipeline -> workflows -> jobs
cirqueduci workflows <pipeline-id>
cirqueduci jobs <workflow-id>
cirqueduci jobs <workflow-id> --approvable      # only manual-approval gates

# Job details, steps, and logs (needs the project slug + build job number)
cirqueduci job 40796 --project gh/museapphq/Muse
cirqueduci steps 40796 --project gh/museapphq/Muse
cirqueduci logs 40796 --project gh/museapphq/Muse
cirqueduci logs 40796 --project gh/museapphq/Muse --step "Spin up environment" --raw

# Artifacts and test metadata
# Listings show the path and node only. Artifact URLs need a login session, so
# they are never printed; use --download to get the files.
cirqueduci artifacts 40796 --project gh/museapphq/Muse
cirqueduci artifacts 40796 --project gh/museapphq/Muse --download ./artifacts
# --match keeps artifacts whose path contains the text (case-sensitive):
# a full path gets one artifact, a shorter string gets many.
cirqueduci artifacts 40796 --project gh/museapphq/Muse --download ./artifacts --match build/app.zip
# An artifact that is found but cannot be saved is reported on stderr as
# "skipped <path>: <reason>", followed by a count line, and the command exits 1.
cirqueduci tests 40796 --project gh/museapphq/Muse

# Trigger (start) a pipeline
cirqueduci trigger --project gh/museapphq/Muse --branch main
cirqueduci trigger --project gh/museapphq/Muse --tag v1.2.3 --param deploy=true

# Approve a manual-approval gate (e.g. the release-mac gate)
cirqueduci approve <workflow-id>                      # when there is one gate
cirqueduci approve <workflow-id> --job approve-mac-release
cirqueduci approve <workflow-id> --approval-request-id <id>

# Cancel / rerun a workflow
cirqueduci cancel <workflow-id>
cirqueduci rerun <workflow-id>

# Watch a single build job until it finishes (polls; prints a status line each interval)
cirqueduci watch 40796 --project gh/museapphq/Muse
# Status lines go to stderr; the final snapshot goes to stdout. Once the job
# finishes (pass or fail) its artifacts are surfaced too: on stdout for the
# table and jsonl formats, and (to keep those stdout streams valid/unambiguous)
# as a one-line stderr pointer to `artifacts --download` for the json and id formats.
# Exit codes: 0 = success (not_run/retried also pass), 1 = failed, 2 = timed out. Default interval 60s.
```

### Read-only mode

`cirqueduci ro <command>` runs only the commands that change nothing on
CircleCI and write no local file. `trigger`, `approve`, `cancel`, and `rerun`
are not available there, and under `ro` cirqueduci refuses to send any request
other than a GET. To let an agent read CI state and watch jobs but never start
or change CI work, allow it `Bash(cirqueduci ro:*)` and nothing else. Run
`cirqueduci ro --help` for the list.

Under `ro`, `artifacts --download` takes one artifact path, exactly as the
listing shows it, and writes that artifact's bytes to stdout instead of saving
files. stdout must not be a terminal, so redirect it. Artifact paths often start
with `~`, so quote the path to keep the shell from expanding it:

```bash
cirqueduci ro artifacts 40796 --project gh/museapphq/Muse                                          # list the paths
cirqueduci ro artifacts 40796 --project gh/museapphq/Muse --download '~/build/app.zip' > app.zip
```

### End-to-end (agent) flow

```bash
# start a build, approve the release gate, then wait on the mac-release build and pull its logs
PIPELINE=$(cirqueduci trigger --project gh/museapphq/Muse --branch main --format id)
WORKFLOW=$(cirqueduci workflows "$PIPELINE" --format id | head -1)
cirqueduci approve "$WORKFLOW" --job approve-mac-release
cirqueduci jobs "$WORKFLOW"                              # read the mac-release JOB_NUMBER
cirqueduci watch 40796 --project gh/museapphq/Muse      # wait until that one build finishes
cirqueduci logs 40796 --project gh/museapphq/Muse
```

## Architecture

- **`CircleCIKit`** (library) — the API client, request/response models, `.env`
  discovery, token resolution, and output formatting. The HTTP layer is abstracted
  behind an `HTTPTransport` protocol so the client is unit-tested with canned JSON
  and no live network.
  - `CircleCIAPI` — low-level client: one page per call, returns `Result`.
  - `CircleCIClient` — high-level facade: throws, paginates, returns arrays.
- **`cirqueduci`** (executable) — a thin [ArgumentParser](https://github.com/apple/swift-argument-parser)
  command tree. No business logic; it calls into `CircleCIKit` and formats output.

## Development

```bash
swift build
swift test
```

Tests inject a `StubTransport` that returns canned JSON, so the whole client —
URL building, headers, pagination, decoding — is verified offline.
