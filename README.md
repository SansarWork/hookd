# hookd

`hookd` is a small CLI daemon written in Blood that listens for
GitHub webhook deliveries and runs shell commands you configure for one or many events.

- Receives GitHub webhooks over HTTP (`POST /webhook` by default).
- Verifies `X-Hub-Signature-256` (HMAC-SHA-256, constant-time) when a secret is configured.
- Matches events by name, action, or wildcard: `push`, `issues`, `issues.opened`,
  `issues.*`, `*.opened`, `*`.
- Lets one command subscribe to many events with an `events` list (or a single `event`).
- Narrows matches by payload fields with `when` filters.
- Works with any GitHub webhook event, including branch/tag `create` and `delete`, `release`
  (including drafts), `package`, and `registry_package` (including container images).
- Passes event metadata to commands through `HOOKD_*` environment variables and writes the
  raw JSON payload to a temporary file named by `HOOKD_PAYLOAD_PATH`.
- Simulates events locally with `hookd test` so rules can be tested without GitHub.
- Configured with YAML in `hookd.yaml` (or `hookd.yml`).

## Build

```sh
blood check
blood test
blood build hookd.main -o hookd
```

The package depends on `http` and `yaml` (see `package.blood` and `package.lock`).

## Quick start

```sh
./hookd init
# edit hookd.yaml: set your commands and server options
export GITHUB_WEBHOOK_SECRET="the-same-secret-you-enter-in-github"
./hookd check
./hookd list
./hookd serve
```

Point a GitHub repository or organization webhook at the running server:

1. Open **Settings → Webhooks → Add webhook**.
2. **Payload URL:** `https://your-host/webhook` (or `http://localhost:8787/webhook` for local
   tunnels such as `gh webhook forward` / `smee` / `ngrok`).
3. **Content type:** `application/json`.
4. **Secret:** the value of `GITHUB_WEBHOOK_SECRET` (or `server.secret`).
5. Choose the events you want, or "Send me everything".
6. On save GitHub sends a `ping` delivery. `hookd` answers `200` and runs any command whose
   patterns match `ping` (including `*`).

`hookd` speaks plain HTTP. Put it behind a TLS-terminating reverse proxy (Caddy, nginx, a
tunnel) when exposing it to GitHub.

## Configuration (`hookd.yaml`)

`hookd` reads `hookd.yaml` from the current directory, or `hookd.yml` when only that file
exists, or the file named by `--config` / `-c`, or `$HOOKD_CONFIG`.

```yaml
server:
  host: 127.0.0.1          # IPv4 address or localhost; use 0.0.0.0 to listen everywhere
  port: 8787
  path: /webhook
  secret_env: GITHUB_WEBHOOK_SECRET  # or: secret: "literal-secret"
  cwd: .                   # default working directory for commands (default: current directory)
  timeout_secs: 60         # default timeout per command; 0 = no limit (default: 0)
  max_body_bytes: 10485760 # largest accepted request body (default: 10 MiB)

commands:
  # One command matching one event:
  - name: notify-push
    event: push
    run: 'echo "push to $HOOKD_REF in $HOOKD_REPOSITORY"'

  # One command matching many events:
  - name: triage-issue
    events:
      - issues.opened
      - issues.reopened
    run: './scripts/triage.sh "$HOOKD_PAYLOAD_PATH"'
    cwd: ./scripts          # overrides server.cwd
    timeout_secs: 300       # overrides server.timeout_secs

  # Wildcards and multi-line scripts:
  - name: log-everything
    event: "*"
    run: |
      echo "$HOOKD_EVENT from $HOOKD_REPOSITORY"
      jq -r '.action // empty' "$HOOKD_PAYLOAD_PATH"

  # Payload filters for tags, releases and container packages:
  - name: tag-created
    event: create
    when:
      ref_type: tag
    run: 'echo "new tag $HOOKD_REF"'

  # Per-event conditions in an `events` mapping:
  - name: stable-release
    events:
      release.created:
        when:
          release.draft: false
          release.prerelease: false
      release.published:
      release.released:
        when:
          or:
            release.draft: false
            release.prerelease: false
          and:
            release.tag_name: "v*"
    run: 'echo "stable release published"'

  - name: container-published
    events: [package.published, registry_package.published]
    when:
      - package.package_type: [container, docker]
      - registry_package.package_type: [container, docker]
    run: './scripts/on-image.sh "$HOOKD_PAYLOAD_PATH"'
```

Any GitHub webhook event can be used by its `X-GitHub-Event` name; optional `.action` comes
from the payload's top-level `action`. See [Payload filters](#payload-filters-when) and
[Tags, releases, packages and containers](#tags-releases-packages-and-containers).

### `server` fields

| Field | Default | Meaning |
| --- | --- | --- |
| `host` | `127.0.0.1` | IPv4 address or `localhost` to bind. |
| `port` | `8787` | TCP port (`1..65535`). |
| `path` | `/webhook` | HTTP route that accepts `POST` deliveries. |
| `secret` | empty | Literal webhook secret; empty disables signature checks. |
| `secret_env` | empty | Environment variable holding the secret. Mutually exclusive with `secret`. A missing or empty variable makes `serve` fail at startup. |
| `cwd` | empty | Default working directory for commands; empty stays in the directory `hookd` was started from. |
| `timeout_secs` | `0` | Default per-command wall timeout; `0` means no limit. |
| `max_body_bytes` | `10485760` | Largest accepted request body before the HTTP layer answers `413`. |

CLI flags override the matching `server` settings: `--host`, `--port`, `--path`,
`--secret`, `--secret-env`.

### `commands` fields

| Field | Required | Meaning |
| --- | --- | --- |
| `name` | no | Label used in logs and results. Defaults to `command-1`, `command-2`, …; names must be unique. |
| `event` **or** `events` | yes | One pattern (`event: push`), a list of patterns (`events: [issues.opened, push]`), or a mapping of patterns to optional per-event conditions (`events: { release.published: { when: ... }, release.released: }`). Setting both `event` and `events` is an error. |
| `run` | yes | Shell script executed with the host shell (`/bin/sh -c` on POSIX, `cmd.exe` on Windows). |
| `cwd` | no | Working directory for this command; falls back to `server.cwd`. |
| `timeout_secs` | no | Timeout for this command; falls back to `server.timeout_secs`. |
| `when` | no | Payload condition tree (`and`, `or`, `xor`, `not`, field comparisons). At command level it applies to every event; under an `events` mapping entry it applies only to that event. See below. |

Unknown keys, wrong types, duplicate YAML keys, empty values, duplicate names, and invalid
patterns or filter paths are rejected by `hookd check`, `hookd serve`, `hookd list`, and
`hookd test`.

### Event patterns

An incoming delivery has an event name (`X-GitHub-Event`, e.g. `issues`) and usually an
`action` field in the JSON payload (e.g. `opened`). Its qualified name is `issues.opened` when
an action is present, otherwise just `issues`.

| Pattern | Matches |
| --- | --- |
| `*` | Every event (including `ping`). |
| `issues` | Every `issues` delivery, whatever its action. |
| `issues.opened` | Only `issues` with action `opened`. |
| `issues.*` | Every `issues` delivery, whatever its action. |
| `*.opened` | Any event whose payload action is `opened`. |

Patterns are lowercase ASCII: letters, digits, `_`, `.`, and `*` in the forms above. Quote `*`
when a pattern starts with it or could be read as a YAML alias: `event: "*"` or
`events: ["*.opened"]`.

### Payload filters (`when`)

Event patterns match the event name and the top-level `action`. Many GitHub events carry the
interesting detail elsewhere in the JSON payload, so conditions can be attached with `when`.

#### Field conditions

```yaml
- name: tag-created
  event: create
  when:
    ref_type: tag
  run: 'echo "new tag $HOOKD_REF"'
```

- A `when` mapping has dotted JSON field paths as keys. All keys in one mapping are combined with
  **AND**.
- A value may be a scalar, a list of alternatives (OR for that field), or contain `*`, which
  matches any run of characters. Comparison is ASCII case-insensitive for strings; booleans and
  numbers compare as `true`/`false` and their JSON text (`42`, `1.5`).
- The field must exist and hold a scalar JSON value (string, number, boolean). A missing field
  or a non-scalar value makes that leaf condition false. In particular,
  `release.prerelease: false` means "the field exists and is `false`", not "not true".
- `when` may also be a list of mappings at the top level; that is shorthand for `or:` over those
  mappings.

#### Boolean combinators

Mappings can contain the reserved keys `and`, `or`, `xor`, and `not`; they nest arbitrarily.
Because ordinary mapping keys are ANDed, sibling combinator keys are ANDed as well.

```yaml
- name: release-triage
  event: release.published
  when:
    or:                              # either branch may hold
      release.draft: false
      release.prerelease: false
      release.tag_name: "v0.*"       # ...but this sibling `and` must also hold
    and:
      release.draft: false
    not:
      repository.full_name: octocat/experimental
  run: 'echo "triaged release"'
```

- `or:` is true when at least one operand is true.
- `and:` is true when every operand is true.
- `xor:` is true when exactly one operand is true.
- `not:` negates its nested condition.

`and`, `or`, and `xor` accept either a mapping of operands or a list of condition mappings. In the
mapping form each key/value pair is one operand; use the list form to group several field checks
inside one branch:

```yaml
when:
  xor:
    - release.draft: false
      release.prerelease: false
    - release.tag_name: "v*"
  not:
    release.body: "*wip*"
```

The example above holds when exactly one of the two grouped branches is true, and the release
body does not contain `wip`. `not:` accepts a nested condition mapping (or list, which is OR).

#### Per-event conditions

Instead of `events: [...]`, `events` can be a mapping. Each key is an event pattern and its value
is optional: leave it empty (or `null`) for no extra condition, or give it a `when` block:

```yaml
- name: stable-release
  events:
    release.created:
      when:
        release.draft: false
        release.prerelease: false
    release.published:
    release.released:
      when:
        or:
          release.draft: false
          release.prerelease: false
        and:
          release.tag_name: "v*"
  run: 'echo "stable release published"'
```

- If several keys in the `events` mapping match the delivery (for example `release.*` and
  `release.published`), any matching entry whose condition holds makes the command match (OR).
- A command-level `when` (outside `events`) is ANDed with the matching event entry's `when`, so it
  can hold common conditions for every event.
- An entry value can also be a condition mapping directly, without the `when:` wrapper.

### Tags, releases, packages and containers

`hookd` has no fixed event allowlist: any `X-GitHub-Event` name and payload `action` can be
matched, and `when` narrows by payload fields. Common examples:

| Goal | Event pattern | `when` filter |
| --- | --- | --- |
| Tag created | `create` | `ref_type: tag` |
| Tag deleted | `delete` | `ref_type: tag` |
| Tag pushed (e.g. `v1.2.3`) | `push` | `ref: "refs/tags/*"` |
| Branch created / deleted | `create` / `delete` | `ref_type: branch` |
| Draft release saved | `release.created` | `release.draft: true` |
| Draft release edited / deleted | `release.edited` / `release.deleted` | `release.draft: true` |
| Stable release published | `release.published` or `release.released` | `release.draft: false`, `release.prerelease: false` |
| Pre-release published | `release.published` or `release.prereleased` | `release.prerelease: true` |
| Any package published | `package.published` or `registry_package.published` | none |
| Container image pushed | `package.published` / `registry_package.published` | `package_type: container` (or list `[container, docker]`) |
| npm package published | `package.published` | `package.package_type: npm` |

Notes:

- **Tags:** GitHub has no separate `tag` event. Tag creation and deletion are `create` and
  `delete` deliveries whose payload has `ref_type: tag` (branch events share those event
  names). Pushing an existing tag is a `push` event whose `ref` starts with `refs/tags/`;
  for `create`/`delete`, `HOOKD_REF` is the tag or branch name.
- **Releases and drafts:** `release` actions are `created`, `edited`, `deleted`, `prereleased`,
  `published`, `unpublished`, and `released`. A draft is saved as `release.created` with
  `release.draft: true`. `release.published` fires for stable releases, pre-releases, and
  drafts that are published; filter `release.prerelease` when you need to tell them apart
  (pre-releases published from a draft may emit `published` without `prereleased`). Useful
  payload fields include `release.tag_name`, `release.name`, `release.body`,
  `release.html_url`, and `release.assets`. Use per-event `when` blocks (see
  [Per-event conditions](#per-event-conditions)) when each release event needs different
  conditions.
- **Packages and containers:** GitHub Packages deliveries use the `package` event (actions
  `published`, `updated`); older integrations and GitHub Actions historically use
  `registry_package` with the same actions. The package type lives at `package.package_type`
  or `registry_package.package_type`; container images on GHCR report `container`/`CONTAINER`
  (matched case-insensitively), and `[container, docker]` also covers the older Docker
  registry type. Use the OR-group example above to accept either payload shape.
- **Everything else:** the same mechanism covers `workflow_run.completed`, `check_run`,
  `issue_comment.created`, `discussion`, `branch_protection_rule`, and any other webhook
  event; inspect `$HOOKD_PAYLOAD_PATH` with `jq` for fields you need in scripts.

### Environment passed to commands

Commands inherit the server's environment plus these overrides:

| Variable | Example | Meaning |
| --- | --- | --- |
| `HOOKD_EVENT` | `issues.opened` | Qualified event name (`push` when there is no action). |
| `HOOKD_EVENT_NAME` | `issues` | The `X-GitHub-Event` header value. |
| `HOOKD_ACTION` | `opened` | Payload `action`, or empty. |
| `HOOKD_DELIVERY` | `72d3162e-...` | `X-GitHub-Delivery` id, or empty. |
| `HOOKD_REPOSITORY` | `octocat/hello-world` | `repository.full_name` from the payload, or empty. |
| `HOOKD_SENDER` | `octocat` | `sender.login` from the payload, or empty. |
| `HOOKD_REF` | `refs/heads/main` | Top-level `ref` from the payload (push events), or empty. |
| `HOOKD_PAYLOAD_PATH` | `/tmp/hookd-1234-1735392000000.json` | Temporary file with the raw JSON body; removed after all matching commands finish. |

Example command using the payload with `jq`:

```yaml
commands:
  - name: label-issue
    events: [issues.opened]
    run: jq -r '.issue.title, .issue.html_url' "$HOOKD_PAYLOAD_PATH"
```

YAML block scalars (`run: |`) are handy for multi-line scripts, and single-quoted scalars
(`run: 'echo "$HOOKD_EVENT"'`) keep `$` and double quotes literal.

## CLI

```
hookd <command> [options]
```

| Command | What it does |
| --- | --- |
| `serve` | Starts the webhook listener and runs matching commands as deliveries arrive. Stops cleanly on `SIGINT`/`SIGTERM`. |
| `test` (aliases: `simulate`, `trigger`) | Runs commands matching a simulated event locally, without the HTTP server or signature check. |
| `list` | Prints the server settings, secret source (never the secret itself), and configured commands. |
| `check` (alias: `validate`) | Parses and validates the config file and exits non-zero on errors. |
| `init [PATH]` | Writes the starter config (default `hookd.yaml`); `--force` overwrites. |
| `help`, `version` | Print help or the version. |

Global options: `-c, --config PATH`, `-h, --help`, `-V, --version`.

### `serve` options

`--host HOST`, `--port PORT`, `--path PATH`, `--secret SECRET`, `--secret-env VAR`.

Startup logs list every loaded command and its event patterns. Each delivery logs matched
commands, status, duration, and any trimmed stdout/stderr to standard error.

### `test` options

```sh
./hookd test --event issues.opened --payload issue.json
./hookd test --event issues --payload issue.json --dry-run
./hookd test --event issues --action opened
cat issue.json | ./hookd test --event issues --payload -
./hookd test --event push --dry-run
```

- `-e, --event EVENT`: concrete event name, optionally with `.action` (`issues.opened`). `*` is
  rejected here.
- `-a, --action ACTION`: overrides the payload's `action` field.
- `-p, --payload PATH`: JSON payload file, or `-` for stdin. Optional; without it the payload is
  empty and fields like repository/sender are blank.
- `--delivery ID`: sets `HOOKD_DELIVERY` (default `local-test`).
- `--dry-run`: prints matching commands and their effective settings without running them.

`test` exits `0` when every matched command succeeded (or nothing matched), `1` when a command
failed, and `2` for usage/config errors.

## HTTP behavior

| Request | Response |
| --- | --- |
| Valid `POST` on `server.path` | `200` with JSON summary: `ok`, `event`, `delivery`, `matched`, `succeeded`, `failed`, and per-command `results` (`name`, `ok`, `status`, `timed_out`, `elapsed_ms`). |
| Missing `X-GitHub-Event` | `400` with a JSON error. |
| Invalid or missing `X-Hub-Signature-256` when a secret is set | `401` with a JSON error. The body is not parsed and no command runs. |
| Non-`POST` on `server.path` | `405` with `Allow: POST`. |
| Any other path | `404`. |
| Body over `max_body_bytes` | `413` from the HTTP layer. |

Matching commands run in configuration order. A failing command does not stop later commands;
its failure is recorded in the response (`ok: false`, `failed: 1`) and logs. The HTTP status is
still `200` so GitHub does not redeliver and duplicate successful side effects. `ping`
deliveries follow the same matching rules as any other event.

Commands run synchronously and sequentially while the server handles the request, so keep them
short or background long work yourself (`run: 'long-task >/tmp/task.log 2>&1 &'`). A
`timeout_secs` on the command or `server` bounds each run.

## Project layout

- `main.blood` — minimal entry point wiring the host and shell runner.
- `cli.blood` — `Options` (with field defaults), argument parsing, help text, and command
  dispatch.
- `commands.blood` — `serve`, `test`, `list`, `check`, and `init` subcommand implementations.
- `config.blood` — config types, YAML parsing/validation, config file loading, host/path/pattern
  checks, and event matching.
- `webhook.blood` — signature verification, payload extraction, `Runner` service and shell
  layer, environment and temp payload file handling.
- `server.blood` — `http.App` layer, webhook handler, HTTP responses, serve lifecycle.
- `cli_tests.blood`, `config_tests.blood`, `webhook_tests.blood` — tests covering CLI parsing,
  config validation, matching, signatures, payload parsing, shell execution, and the HTTP
  handler through in-memory calls.

## Notes and limits

- Signature verification uses `X-Hub-Signature-256` only (legacy SHA-1 signatures are refused).
- The listener is HTTP-only and the HTTP server handles connections on one reactor thread;
  long-running commands delay other deliveries until they finish.
- `server.cwd` and command `cwd` are passed to the child process as given; relative paths
  depend on where `hookd` was started.
