# hookd

`hookd` is a small CLI daemon written in Blood that listens for
GitHub, Gitea, GitLab, Bitbucket, and generic HMAC webhook deliveries and runs shell commands
you configure for one or many events.

- Receives webhooks over HTTP (`POST /` by default; a trailing slash is optional).
- Auto-detects `github`, `gitea`, `gitlab`, `bitbucket`, and `generic` from provider headers by
  default (`server.provider: auto`); set `server.provider` to a provider name to force one.
- Verifies provider signatures/tokens in constant time when a secret is configured:
  GitHub `X-Hub-Signature-256` (`sha256=<hex>`), Gitea `X-Gitea-Signature` (bare hex),
  GitLab `X-Gitlab-Token` or standard-webhooks `webhook-signature`, Bitbucket
  `X-Hub-Signature` (`sha256=<hex>`), and generic HMAC headers.
- Accepts verified, non-duplicate deliveries immediately with `202 Accepted` and executes
  commands/Quadlets asynchronously from a durable SQLite pending spool next to the config file.
- Deduplicates deliveries by the provider delivery id (`X-GitHub-Delivery`, `X-Gitea-Delivery`,
  `X-Gitlab-Webhook-UUID`/`X-Gitlab-Event-UUID`, `X-Request-UUID` for Bitbucket, or generic
  delivery headers) in the same SQLite database.
- Recovers accepted-but-unexecuted deliveries on start: logs them and applies a local command
  or global server `pending_strategy` (`skip` default, or `run`).
- Optionally captures accepted/duplicate real deliveries with their full raw payload in the
  SQLite delivery log (`server.capture.enabled: true`), prunes captures according to an ISO 8601
  `server.capture.retention` window (default `P2W`), lists/filters them with `hookd deliveries`,
  and replays a saved delivery exactly with `hookd replay --delivery ID`.
- Serializes commands that share a `concurrency` group across concurrent deliveries.
- Scopes commands per repository: each top-level config key is a fully qualified repository name
  (`owner/repo` or `group/sub/repo`) and only runs for matching `repository.full_name` values.
- Matches events by name, action, or wildcard: `push`, `issues`, `issues.opened`,
  `issues.*`, `*.opened`, `*`.
- Lets one command subscribe to many events with an `events` list (or a single `event`).
- Narrows matches by payload fields with `when` filters.
- Runs shell scripts or manages Podman/Systemd Quadlets (writes the unit, reloads systemd, and
  starts/restarts the generated service).
- Works with any GitHub webhook event, including branch/tag `create` and `delete`, `release`
  (including drafts), `package`, and `registry_package` (including container images).
- Passes event metadata to commands through `HOOKD_*` environment variables and writes the
  raw JSON payload to an owner-only temporary file (`0600` on POSIX) named by `HOOKD_PAYLOAD_PATH`.
- Redacts configured webhook secrets as `[REDACTED]` from logged command output and errors.
- Optionally emits structured JSON logs (`server.log_format: json` or `hookd serve --log-format json`),
  one JSON object per line on standard error, for deliveries and command results.
- Simulates events locally with `hookd test` so rules can be tested without GitHub.
- Generates a fully annotated `hookd.yaml` with `hookd init`, showcasing all features with
  optional entries commented out, and ships bash/zsh/fish completion via `hookd completions <shell>`.
- Optionally initializes and starts or restarts hookd as a host service with `hookd init -s`/
  `--start[=METHOD]`: systemd user/system units on Linux, launchd user/system services on macOS,
  or an existing Windows service. When only one mechanism is available it is used automatically;
  otherwise `--start` requires a method. Privilege escalation for system-level services explains
  why it is needed and asks for consent first.
- Upgrades itself in place with `hookd upgrade`: compares the running executable's SHA-256 with
  the latest GitHub release asset, verifies downloads, atomically replaces the real executable
  path while preserving symlinks and executable permissions, and restarts an existing host
  service whose definition runs that executable when an update was installed.
- Configured with YAML in `./hookd.yaml`, `$HOME/.config/hookd.yaml`, or `/etc/hookd/hookd.yaml`
  (or an explicit `--config`/`$HOOKD_CONFIG` path).
- Validation errors carry documented codes, `file:line:column` or argument positions, and fix hints.
- Checks environment-specific config up front: Quadlet requires Linux with a healthy systemd manager, and
  non-Linux hosts reject Quadlet commands before validating/starting other work.
- Exposes loopback-safe, configurable health endpoints (`GET /healthz` and `GET /readyz` by
  default, opt out with `server.health.enabled: false`) for watchdog and monitoring probes.
- Exports OpenTelemetry traces and metrics over OTLP/HTTP when standard `OTEL_*` environment variables are set.
- Optionally serves Prometheus text metrics at `server.metrics.endpoint` (for example `/metrics`,
  opt in with `server.metrics.enabled: true`).
- Reloads its configuration on `SIGHUP`: validates with existing diagnostics, atomically swaps the
  active config, recompiles routes, and keeps the listener open (failed reloads keep the previous
  config).

## Build

```sh
make check
make lint
make test
make build
```

The Makefile and CI regenerate `version.blood` from `package.blood` before running
Blood, so the generated file is not committed. `--opt z` optimizes for code size and
`--strip-blame` drops the source-location and blame tables from the release executable;
together they cut the binary and release build time substantially. If invoking Blood
directly, run `sh scripts/sync-version.sh` first.
The package depends on `http`, `yaml`, `otel`, `otel.http`, and `bsqlite` (see `package.blood`
and `package.lock`).

## Releases

Pushes to `main` run `blood check`, `blood lint`, `blood test`, and a Linux x64 build, then
publish a GitHub release tagged `v<version>` from `package.blood` unless that release already exists. Release assets
use fixed `<prefix>-<platform>-<cpu>[-<libc>][.exe]` names:

| Asset | Platform | CPU |
|---|---|---|
| `hookd-linux-x64` | Linux (glibc) | x86_64 |
| `hookd-linux-x64-musl` | Linux (musl, static) | x86_64 |
| `hookd-linux-arm64` | Linux (glibc) | arm64 |
| `hookd-linux-arm64-musl` | Linux (musl, static) | arm64 |
| `hookd-macos-x64` | macOS | x86_64 |
| `hookd-macos-arm64` | macOS | arm64 |
| `hookd-windows-x64.exe` | Windows | x86_64 |
| `hookd-windows-arm64.exe` | Windows | arm64 |

Download an asset from
`https://github.com/<owner>/<repo>/releases/latest/download/<asset>`. Every asset has a matching
`<asset>.sha256` file, and `SHA256SUMS.txt` lists all asset hashes.

## Quick start

```sh
./hookd init
# edit hookd.yaml: uncomment and set your repositories, commands and server options
export GITHUB_WEBHOOK_SECRET="the-same-secret-you-enter-in-github"
./hookd check
./hookd list
./hookd serve
```

Point a GitHub repository or organization webhook at the running server:

1. Open **Settings → Webhooks → Add webhook**.
2. **Payload URL:** `https://your-host/` (or `http://localhost:8787/` — the trailing slash is optional — for local
   tunnels such as `gh webhook forward` / `smee` / `ngrok`).
3. **Content type:** `application/json`.
4. **Secret:** the value of `GITHUB_WEBHOOK_SECRET` (or `server.secret`).
5. Choose the events you want, or "Send me everything".
6. On save GitHub sends a `ping` delivery. `hookd` answers `200` and runs any command whose
   patterns match `ping` (including `*`).

`hookd` speaks plain HTTP. Put it behind a TLS-terminating reverse proxy (Caddy, nginx, a
tunnel) when exposing it to GitHub.

## Configuration (`hookd.yaml`)

`hookd` resolves its config path in this order: `--config` / `-c`, `$HOOKD_CONFIG`, then the
first existing file among `./hookd.yaml`, `$HOME/.config/hookd.yaml`, and
`/etc/hookd/hookd.yaml` (defaulting to `./hookd.yaml` when none exists yet).

`serve` keeps a SQLite delivery log beside the selected config file, so the database follows the
same directory precedence: `./hookd.yaml` uses `./hookd.deliveries.sqlite3`,
`$HOME/.config/hookd.yaml` uses `$HOME/.config/hookd.deliveries.sqlite3`, and
`/etc/hookd/hookd.yaml` uses `/etc/hookd/hookd.deliveries.sqlite3`. See
[Delivery deduplication](#delivery-deduplication).

```yaml
server:
  host: 127.0.0.1          # IPv4 address or localhost; use 0.0.0.0 to listen everywhere
  port: 8787
  path: /                  # root by default; trailing slash is optional
  provider: auto           # auto (default), github, gitea, gitlab, bitbucket or generic
  # log_format: text       # text (default) or json for structured delivery/result logs
  health:                  # enabled by default; set enabled: false to opt out
    enabled: true
    liveness: /healthz     # liveness probe path
    readiness: /readyz     # readiness probe path
  # metrics:
  #   enabled: true        # opt in to Prometheus scrape endpoint
  #   endpoint: /metrics   # scrape path (default: /metrics)
  secret_env: GITHUB_WEBHOOK_SECRET  # or: secret: "literal-secret"
  cwd: .                   # default working directory for commands (default: current directory)
  timeout_secs: 60         # default timeout per command; 0 = no limit (default: 0)
  max_body_bytes: 10485760 # largest accepted request body (default: 10 MiB)
  # workers: 8             # concurrent workers (default: up to 8, capped by host limit)
  # queue_depth: 64        # waiting deliveries beyond workers before 503 (default: 64)
  # retry_after_secs: 1    # Retry-After seconds on 503 (default: 1)
  # drain_secs: 30         # graceful shutdown wait after SIGINT/SIGTERM (default: 30)
  # pending_strategy: skip # accepted-but-unexecuted events on start: skip (default) or run
  capture:
    enabled: false         # save real deliveries for `hookd replay` and `hookd deliveries`
    retention: P2W         # ISO 8601 duration; older captures are deleted (default: P2W)

# Each top-level key other than `server:` is a repository scope, named by the
# repository's fully qualified name. Its commands only match deliveries whose
# payload repository.full_name matches that key. Prefix the key with a provider
# in brackets, e.g. "[gitlab]:group/project:", to distinguish identical repo
# names on different providers (quote keys that start with '[').
octocat/hello-world:
  # One command matching one event:
  - name: notify-push
    event: push
    sh: 'echo "push to $HOOKD_REF in $HOOKD_REPOSITORY"'

  # One command matching many events:
  - name: triage-issue
    events:
      - issues.opened
      - issues.reopened
    sh: './scripts/triage.sh "$HOOKD_PAYLOAD_PATH"'
    cwd: ./scripts          # overrides server.cwd
    timeout_secs: 300       # overrides server.timeout_secs

  # Wildcards and multi-line scripts:
  - name: log-everything
    event: "*"
    sh: |
      echo "$HOOKD_EVENT from $HOOKD_REPOSITORY"
      jq -r '.action // empty' "$HOOKD_PAYLOAD_PATH"

  # Payload filters for tags, releases and container packages:
  - name: tag-created
    event: create
    when:
      ref_type: tag
    sh: 'echo "new tag $HOOKD_REF"'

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
    sh: 'echo "stable release published"'

  - name: container-published
    events: [package.published, registry_package.published]
    when:
      - package.package_type: [container, docker]
      - registry_package.package_type: [container, docker]
    sh: './scripts/on-image.sh "$HOOKD_PAYLOAD_PATH"'

  # Deploy a Podman/Systemd Quadlet on push:
  - name: deploy-app
    event: push
    quadlet:
      container: |
        [Container]
        Image=ghcr.io/example/demo:latest
        PublishPort=8080:8080
      name: demo-app
      action: restart

# Another repository, including nested groups, on the same server:
my-org/apps/web:
  - name: deploy-web
    event: release.published
    sh: ./scripts/deploy-web.sh

# Wildcard scopes: match every repository under an owner or group:
acme/*:
  - name: audit-events
    event: "*"
    sh: 'echo "$HOOKD_EVENT $HOOKD_REPOSITORY"'
```
```

Any GitHub webhook event can be used by its `X-GitHub-Event` name; optional `.action` comes
from the payload's top-level `action`. See [Payload filters](#payload-filters-when) and
[Tags, releases, packages and containers](#tags-releases-packages-and-containers).

### Repository scopes

The top-level keys of `hookd.yaml` are `server` and one or more repository scope keys. Each
repository key maps to a list of commands and matches the delivery's extracted repository
name (for example `octocat/hello-world` from GitHub/Gitea `repository.full_name`, or
`group/project` from GitLab `project.path_with_namespace` / Bitbucket `repository.full_name`):

- Use the fully qualified repository name: `owner/repo` or a nested group path such as
  `user/proj/repo`. Keys must contain at least two `/`-separated segments.
- Optionally prefix a key with `[provider]:`, for example `"[gitlab]:group/project":` or
  `"[bitbucket]:team/project":`. Supported providers are `github`, `gitea`, `gitlab`,
  `bitbucket`, and `generic`. An unprefixed key matches any provider; a prefixed key matches
  only deliveries from that provider, so identical repository names on different providers
  can have separate commands. Quote YAML keys that start with `[`.
- Matching is ASCII case-insensitive (`Octocat/Demo` and `octocat/demo` are the same scope).
- `*` wildcards are allowed in a key, e.g. `octocat/*` or `acme/team-*`. All matching sections
  run, with sections processed in configuration order.
- Deliveries without a repository (`repository.full_name` missing or empty) match no repository
  section. In `hookd test`, supply `--repository owner/repo` when the payload has none.
- Command names must be unique within a repository section; different sections may reuse names.
- The old top-level `commands:` key is rejected with a message pointing to repository scopes.

### `server` fields

| Field | Default | Meaning |
| --- | --- | --- |
| `host` | `127.0.0.1` | IPv4 address or `localhost` to bind. |
| `port` | `8787` | TCP port (`1..65535`). |
| `path` | `/` | HTTP route that accepts `POST` deliveries. `/hooks` and `/hooks/` are treated as the same route; the root `/` accepts both `http://host:port` and `http://host:port/`. |
| `provider` | `auto` | Provider profile: `auto` detects GitHub, Gitea, GitLab, Bitbucket, or generic from request headers. Setting `github`, `gitea`, `gitlab`, `bitbucket`, or `generic` forces that profile. Selects header names, signature/token verification, and payload field extraction (`repository`, `sender`, `action`, `ref`). |
| `log_format` | `text` | Log output format on stderr: `text` for human-readable lines or `json` for one JSON object per line. A top-level `log_format` key is accepted as an alias; `--log-format` overrides both for `serve`. |
| `health.enabled` | `true` | Health endpoints are enabled by default; set `false` to opt out and register no health routes (`404`). |
| `health.liveness` | `/healthz` | Route path for the liveness probe (`GET`). |
| `health.readiness` | `/readyz` | Route path for the readiness probe (`GET`). |
| `metrics.enabled` | `false` (when omitted) | Opt in to the Prometheus scrape endpoint with `metrics: { enabled: true, endpoint: /metrics }`. Omit `metrics` (or set `enabled: false`) to register no metrics route (`404`). OTLP metrics export is controlled independently by `OTEL_*` variables. |
| `metrics.endpoint` | `/metrics` | Route path for the Prometheus scrape endpoint when metrics are enabled. |
| `secret` | empty | Literal webhook secret; empty disables signature checks. |
| `secret_env` | empty | Environment variable holding the secret. Mutually exclusive with `secret`. A missing or empty variable makes `serve` fail at startup. |
| `cwd` | empty | Default working directory for commands; empty stays in the directory `hookd` was started from. |
| `timeout_secs` | `0` | Default per-command wall timeout; `0` means no limit. |
| `max_body_bytes` | `10485760` | Largest accepted request body before the HTTP layer answers `413`. |
| `workers` | automatic | Positive number of concurrent background delivery executions (and HTTP acceptance workers). When omitted, uses up to 8 workers, capped by the host worker limit. Must be greater than 0 when set. |
| `queue_depth` | `64` | Extra concurrent HTTP acceptance requests allowed while all `workers` are busy; requests beyond `workers + queue_depth` receive `503` + `Retry-After`. Accepted deliveries wait durably in the SQLite pending spool. |
| `retry_after_secs` | `1` | Seconds placed in the `Retry-After` header on a `503 Service Unavailable` rejection. `0` emits `Retry-After: 0`. |
| `drain_secs` | `30` | Graceful shutdown window for open HTTP connections after `SIGINT`/`SIGTERM`. Running commands/Quadlets always finish before exit; accepted deliveries not started remain pending for the next start. `0` closes HTTP connections immediately. |
| `pending_strategy` | `skip` | Default start-up policy for accepted deliveries whose commands/Quadlets have not executed yet: `skip` logs and ignores them, `run` executes them. Command-level `pending_strategy` overrides. |
| `capture.enabled` | `false` | Opt in to saving each accepted (and duplicate) delivery and its full raw payload in the SQLite delivery log for `hookd deliveries` and `hookd replay`. |
| `capture.retention` | `P2W` | ISO 8601 duration used to prune captured deliveries older than the window at startup and on each delivery; `P2W` is two weeks. A trailing empty `T` (for example `P2WT`) is also tolerated. The full payload is stored and projections (repository/sender/ref) are recomputed when listing or replaying. |

Concurrency and execution: `serve` verifies, deduplicates, and spools a delivery before replying
`202 Accepted`; matching commands then run asynchronously on up to `workers` background workers.
Commands within one delivery still run sequentially. The HTTP acceptance pool uses
`workers + queue_depth` as its admission limit for concurrent requests and sheds excess with
`503 Service Unavailable` and `Retry-After: <retry_after_secs>`. Accepted deliveries wait in the
durable SQLite pending spool regardless of `queue_depth`. Setting `workers` above the host's
worker limit makes `serve` exit with an error naming the limit.

CLI flags override the matching `server` settings: `-H`/`--host`, `-P`/`--port`,
`-w`/`--path`, `-o`/`--provider`, `--log-format`, `-s`/`--secret`, `-S`/`--secret-env`.

### Command fields

Each item in a repository section is a command:

| Field | Required | Meaning |
| --- | --- | --- |
| `name` | no | Label used in logs and results. Defaults to `command-1`, `command-2`, …; names must be unique within a repository section. |
| `event` **or** `events` | yes | One pattern (`event: push`), a list of patterns (`events: [issues.opened, push]`), or a mapping of patterns to optional per-event conditions (`events: { release.published: { when: ... }, release.released: }`). Setting both `event` and `events` is an error. |
| `sh` **or** `cmd` **or** `ps` **or** `quadlet` | yes | Exactly one action. `sh` runs a POSIX shell script (`/bin/sh -c` on Linux/macOS; Git Bash `sh.exe`/`bash.exe` on Windows). `cmd` runs Windows CMD (`cmd.exe`), Windows only. `ps` runs Windows PowerShell (`powershell.exe` or `pwsh.exe`), Windows only. `quadlet` manages a Podman/Systemd Quadlet, Linux with systemd only. The legacy `run:` key is rejected. |
| `cwd` | no | Working directory for this command; falls back to `server.cwd`. Also the base for a quadlet `file` path. |
| `timeout_secs` | no | Timeout for this command; falls back to `server.timeout_secs`. |
| `when` | no | Payload condition tree (`and`, `or`, `xor`, `not`, field comparisons). At command level it applies to every event; under an `events` mapping entry it applies only to that event. See below. |
| `concurrency` | no | Named concurrency group; commands sharing the same group run one at a time across deliveries. See below. |
| `pending_strategy` | no | Start-up recovery policy for this command when its delivery was accepted but not executed: `inherit` (default, use `server.pending_strategy`), `skip`, or `run`. |

Unknown keys, wrong types, duplicate YAML keys, invalid repository keys, empty values,
duplicate command names within a repository section, and invalid patterns or filter paths are
rejected by `hookd check`, `hookd serve`, `hookd list`, and `hookd test`.

### Concurrency groups

Set an optional `concurrency` group name on a command to serialize it with every other command
that uses the same group name:

```yaml
octocat/hello-world:
  - name: deploy
    event: push
    concurrency: deploy-app
    sh: ./scripts/deploy.sh
```

- The lock is exclusive and server-wide: two commands with the same group never execute at the
  same time, even in different deliveries or different repository sections (and for both shell
  and Quadlet commands). Commands with different groups, or no `concurrency`, still run in
  parallel up to `server.workers`.
- Group names are global; use distinct names per repository (for example
  `octocat/hello-world-deploy`) when repositories should not share a lock.
- A delivery waits for the group to become free before starting the command. Waiting does not
  count toward `timeout_secs`, which bounds the command itself; the lock is released when the
  command finishes, fails, or times out.
- Commands within one delivery still run sequentially in configuration order. If consecutive
  commands in one delivery share a group, the lock is acquired and released around each command.
- `hookd list` and `hookd test --dry-run` show each command's group.

### Pending accepted deliveries on start

Every accepted delivery is persisted in the SQLite pending spool before the `202` response is
sent; its commands/Quadlets run asynchronously afterward. If `hookd` stops before a delivery's
commands start (or crashes mid-delivery), that pending row stays in the database for the next
`serve` process.

On start, `hookd` logs each pending accepted event (delivery id where present, event,
repository, and internal id) and re-matches it against the current configuration. For every
matching command/Quadlet it resolves the effective strategy:

- `pending_strategy` on the command when set to `skip` or `run` (local override);
- otherwise `server.pending_strategy` (global default, `skip`).

`skip` logs the pending command/Quadlet as ignored and removes the pending row once no command
is selected to run. `run` logs it as selected and queues it; when a delivery has mixed strategies,
only the commands whose effective strategy is `run` execute, and the pending row is removed
after they finish. Default behavior (`server.pending_strategy: skip` with commands inheriting)
is therefore to log pending accepted deliveries and skip them. New deliveries accepted after
start always execute all matching commands; `pending_strategy` only affects startup recovery.
If the process crashed mid-delivery, a `run` strategy may execute commands that already ran
before the crash; the default `skip` avoids repeating side effects.

### Event patterns

An incoming delivery has an event name (`X-GitHub-Event` for GitHub, `X-Gitea-Event` for Gitea,
normalized `X-Gitlab-Event`/`object_kind` for GitLab, `X-Event-Key` `resource:action` for
Bitbucket, or a generic event header/payload field) and usually an `action` field in the JSON
payload (e.g. `opened`). Its qualified name is `issues.opened` when an action is present,
otherwise just `issues`. Bitbucket event keys such as `repo:push` map to `repo` + `push`
(`repo.push`), and `pullrequest:created` maps to `pullrequest.created`.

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
The snippets below show commands inside a repository section; the repository key already scopes
them to one repository (or wildcard pattern).

#### Field conditions

```yaml
- name: tag-created
  event: create
  when:
    ref_type: tag
  sh: 'echo "new tag $HOOKD_REF"'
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
  sh: 'echo "triaged release"'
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
  sh: 'echo "stable release published"'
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

### Shell commands

Each shell command sets exactly one of `sh:`, `cmd:`, or `ps:`. Setting more than one, or mixing a
shell key with `quadlet:`, is a conflict error (`HOOKD-CFG006`). The legacy `run:` key is rejected
with `HOOKD-CFG007` and a hint to choose one of the new keys.

| Key | Interpreter | Supported on |
| --- | --- | --- |
| `sh` | `/bin/sh -c -- <script>` on POSIX; Git Bash `sh.exe -c -- <script>` or `bash.exe -c -- <script>` on Windows | Linux, macOS, and Windows when Git Bash (`sh.exe` or `bash.exe` on `PATH` or a standard Git for Windows install) is available |
| `cmd` | `cmd.exe` (`/d /s /c <script>` via [`std.sys.Command.win_shell`](https://github.com/anomalyco/blood) semantics) | Windows only |
| `ps` | Windows PowerShell `powershell.exe` (or `pwsh.exe`) with `-NoLogo -NoProfile -NonInteractive -Command <script>` | Windows only |

All three keys accept single-line scalars or multiline YAML block scripts (`|`):

```yaml
octocat/hello-world:
  - name: posix-or-git-bash
    event: push
    sh: |
      echo "deploying $HOOKD_REPOSITORY"
      ./scripts/deploy.sh
  - name: windows-cmd
    event: push
    cmd: |
      echo %HOOKD_EVENT%
      scripts\deploy.cmd
  - name: windows-powershell
    event: release.published
    ps: |
      Write-Host "Release $env:HOOKD_REF in $env:HOOKD_REPOSITORY"
      ./scripts/notify.ps1
```

`hookd check`, `list`, `serve`, and `test` validate shell support before running anything:

- `cmd:` or `ps:` on Linux/macOS/Wasm → `HOOKD-CFG011` at the command's YAML line/key path.
- `sh:` on Windows without Git Bash (or `cmd:`/`ps:` when the executable is unavailable) →
  `HOOKD-CFG013` with a hint to install Git for Windows/enable PowerShell or choose another shell.
- `sh:` on Linux/macOS and `cmd:`/`ps:`/`sh:` on Windows with the required executables are accepted.
- Shell environment checks run without invoking `systemctl`; systemd is probed only when a
  Quadlet command is configured.

### Quadlet commands

Instead of a shell command (`sh:`, `cmd:`, or `ps:`), a command can use `quadlet` to manage a
Podman/Systemd Quadlet.

- **`file:`** takes a Quadlet file of any type. The file extension gives the type
  (`.container`, `.pod`, `.volume`, `.network`, `.image`, `.build`, `.kube`, `.artifact`) and
  the filename stem gives the name unless `name` is set.
- **`container:`, `pod:`, `volume:`, `network:`, `image:`, `build:`, `kube:`, `artifact:`**
  take inline Quadlet content for that type and require `name`.

```yaml
octocat/hello-world:
  - name: deploy-app
    event: push
    quadlet:
      container: |               # inline content for a container unit
        [Container]
        Image=ghcr.io/example/demo:latest
        PublishPort=8080:8080
      name: demo-app             # required for inline content
      action: restart            # start or restart (default: restart)
      user: true                 # optional; see below

  - name: deploy-pod
    events: [release.published]
    quadlet:
      file: ./quadlets/api.pod   # any type: .pod gives type, "api" gives name
      service: api-pod           # optional override of the generated service name
      dir: /etc/containers/systemd  # optional target directory override
      action: start
      user: false

  - name: deploy-web
    event: push
    quadlet:
      file: ./quadlets/web.container
      name: web-prod             # optional: override the file stem
```

| Quadlet field | Required | Meaning |
| --- | --- | --- |
| `file` **or** a `<type>` key | yes, exactly one | `file` is a path to a Quadlet file of any type; its extension determines the type (unknown extensions are rejected). `<type>` is one of `container`, `pod`, `volume`, `network`, `image`, `build`, `kube`, `artifact` and its value is inline unit content. Setting `file` together with a type key, or two type keys, is an error. |
| `name` | inline: yes; file: no | Base unit name without extension; the written file is `<name>.<type>`. Defaults to the source file stem. Letters, digits, `_`, `-`, `.`, `@` only. |
| `service` | no | Systemd unit base name override (`.service` is appended if omitted). Useful when the Quadlet sets `ServiceName=`. |
| `dir` | no | Target directory override. `~/` expands to the current user's home. |
| `user` | no | `true` forces `systemctl --user`; `false` forces the system manager. When absent, the user running the CLI decides: effective uid 0 (root) uses the system manager; every other user uses `--user`. |
| `action` | no | `restart` (default) or `start`. |

**Generated unit names.** Podman Quadlet derives the service from the written file name:

| Quadlet type | File | Generated service |
| --- | --- | --- |
| `container`, `kube` | `name.container` / `name.kube` | `name.service` |
| `pod` | `name.pod` | `name-pod.service` |
| `volume` | `name.volume` | `name-volume.service` |
| `network` | `name.network` | `name-network.service` |
| `image` | `name.image` | `name-image.service` |
| `build` | `name.build` | `name-build.service` |
| `artifact` | `name.artifact` | `name-artifact.service` |

**Directories and `systemctl` mode.** With no `dir` override:

- Root / system manager: `/etc/containers/systemd`
- User manager (`--user`): `$XDG_CONFIG_HOME/containers/systemd`, falling back to
  `~/.config/containers/systemd`
- `dir: ~/...` expands `~` using the current user's home directory.

After writing the file, `hookd` runs:

```sh
systemctl [--user] daemon-reload
systemctl [--user] start|restart <generated-service>
```

Both calls use the command's or server's timeout and are reported like shell commands (status,
stdout/stderr, trace span). A failure in `daemon-reload` stops before the service action. The
systemd/Podman Quadlet generator must be available on the host; Podman Quadlets are Linux-only.

**Environment validation.** Because Quadlet commands are systemd-specific, `hookd check`, `list`,
`serve`, and `test` validate the host before using a config that contains any `quadlet:` command:

- On Windows, macOS or Wasm, a Quadlet command is rejected at its YAML location with
  `HOOKD-CFG011` and a hint to run on Linux with systemd or remove the Quadlet.
- On Linux, `hookd` probes the systemd manager that each Quadlet targets (`systemctl is-system-running`
  or `systemctl --user is-system-running`, chosen from `quadlet.user` and the root/non-root default).
  - `systemctl` absent, systemd not running as init (for example OpenRC/SysVinit), a stopped user
    manager, degraded/maintenance state, or a timeout is rejected with `HOOKD-CFG012` and the
    offending command's file/line/column and `...quadlet` key path.
  - Servers therefore refuse to start when a configured Quadlet cannot run on the host.
  - Configs without Quadlet commands do not run `systemctl` at all.

### Windows support

`hookd` supports Windows for webhook serving, shell commands, and the rest of the CLI/config except
Quadlet commands:

- `cmd:` runs scripts through `cmd.exe` (Windows CMD); `ps:` runs through Windows PowerShell
  (`powershell.exe`, falling back to `pwsh.exe`); `sh:` runs through Git Bash (`sh.exe`/`bash.exe`)
  when Git Bash is installed. `cmd:`/`ps:` are rejected on non-Windows hosts with
  `HOOKD-CFG011`, and `sh:` on Windows without Git Bash is rejected with `HOOKD-CFG013`.
- Windows-style paths are accepted for `--config`, `--payload`, `server.cwd`, command `cwd`, and
  other path fields; CLI values are not Unix-path-normalized.
- Payload temp files use the host temp directory (`TEMP`, `TMP`, `TMPDIR`, then
  `%SystemRoot%\Temp` on Windows) instead of a hard-coded `/tmp`, with an unpredictable name
  and owner-only permissions (`0600` on POSIX).
- Quadlet configs and their systemd-only options (`file`, `container`, `pod`, ..., `user`, `dir`,
  `service`, `action`) are rejected on Windows with `HOOKD-CFG011`.

### Environment passed to commands

Commands inherit the server's environment plus these overrides:

| Variable | Example | Meaning |
| --- | --- | --- |
| `HOOKD_EVENT` | `issues.opened` | Qualified event name (`push` when there is no action). |
| `HOOKD_EVENT_NAME` | `issues` | Provider event name (for example `X-GitHub-Event` / `X-Gitea-Event`, or normalized GitLab event). |
| `HOOKD_ACTION` | `opened` | Payload `action` (GitLab `object_attributes.action`, or Bitbucket `X-Event-Key` action), or empty. |
| `HOOKD_DELIVERY` | `72d3162e-...` | Provider delivery id (`X-GitHub-Delivery`, `X-Gitea-Delivery`, GitLab UUID, ...), or empty. |
| `HOOKD_REPOSITORY` | `octocat/hello-world` | Extracted repository (`repository.full_name` on GitHub/Gitea/Bitbucket, `project.path_with_namespace` on GitLab), or empty. |
| `HOOKD_SENDER` | `octocat` | Extracted sender (`sender.login` on GitHub/Gitea, `user.username` or `user_username` on GitLab, `actor.nickname` on Bitbucket), or empty. |
| `HOOKD_REF` | `refs/heads/main` | Top-level `ref` from the payload (push events), or empty. |
| `HOOKD_PAYLOAD_PATH` | `/tmp/hookd-payload-1234-...` | Owner-only temporary file (`0600` on POSIX) with the raw JSON body; removed after all matching commands finish. |

Example command using the payload with `jq`:

```yaml
octocat/hello-world:
  - name: label-issue
    events: [issues.opened]
    sh: jq -r '.issue.title, .issue.html_url' "$HOOKD_PAYLOAD_PATH"
```

YAML block scalars (`sh: |`) are handy for multi-line scripts, and single-quoted scalars
(`sh: 'echo "$HOOKD_EVENT"'`) keep `$` and double quotes literal.

## CLI

```
hookd <command> [options]
```

| Command | What it does |
| --- | --- |
| `serve` | Starts the webhook listener and runs matching commands as deliveries arrive. Reloads config on `SIGHUP`; stops cleanly on `SIGINT`/`SIGTERM`. |
| `test` | Runs commands matching a simulated event and repository locally, without the HTTP server or signature check. |
| `deliveries` | Lists captured deliveries from the SQLite delivery log, newest first; `--status` filters by `pending`, `running`, `success`, `failed`, `skipped`, `duplicate`, or `all` (default). |
| `replay` | Replays a captured delivery synchronously from the delivery log (`--delivery ID`); it does not claim dedup or require a valid signature. |
| `list` | Validates the config and host environment, then prints the server settings, delivery log path, secret source (never the secret itself), and repository sections with their commands. |
| `check` | Parses and validates the config file, including host support for Quadlet/systemd, and exits non-zero on errors. |
| `init [PATH]` | Writes a fully annotated example config (default `hookd.yaml`) showcasing all capabilities with optional entries commented out; `-f`/`--force` overwrites. `-s`/`--start[=METHOD]` also installs and starts or restarts hookd as a host service. |
| `completions <shell>` | Prints a completion script for `bash`, `zsh`, or `fish`. |
| `upgrade` | Downloads the latest GitHub release asset for the current platform, verifies its SHA-256 checksum, and atomically replaces the running executable's real path while preserving its labels and metadata. |

Global options: `-c, --config PATH`, `-h, --help`, `-v, --version`.

`hookd -h`/`--help` prints a short summary of the subcommands, and
`hookd <command> -h`/`--help` prints that command's own help. There are no aliases or
separate `help`/`version` subcommands: use `-h`/`--help` and `-v`/`--version` directly.

### `serve` options

`-H, --host HOST`, `-P, --port PORT`, `-w, --path PATH`, `-o, --provider NAME`,
`--log-format FORMAT`, `-s, --secret SECRET`, `-S, --secret-env VAR`.
`--provider` accepts `auto` (default), `github`, `gitea`, `gitlab`, `bitbucket`, or `generic`.
`--log-format` accepts `text` (default) or `json`.

Startup logs list every loaded command with its repository scope and event patterns, and log
any pending accepted deliveries found from a previous run with their strategy decisions. Each
accepted delivery replies `202` immediately; executed commands log status, duration, and any
trimmed stdout/stderr to standard error. Configured webhook secret values (`server.secret`,
`server.secret_env`, `--secret`, or `--secret-env`) are replaced with `[REDACTED]` in logged
command error/stdout/stderr text and in `hookd test`/`hookd replay` command reports.

### Structured (JSON) logs

Set `server.log_format: json` in the config (or a top-level `log_format: json`) or pass
`hookd serve --log-format json` to emit one JSON object per line on standard error instead of
the default text lines. `--log-format` wins over config and survives `SIGHUP` reloads.

- Delivery records have `"type":"delivery"` with `status` (`accepted`, `duplicate`, `rejected`,
  `error`, `pending`, or `skipped`), `event`, `event_name`, `action`, `delivery`, `repository`,
  `sender`, `ref`, `provider`, `message`, `level`, and where applicable `http_status`,
  `pending_id` and `capture_id`.
- Command results have `"type":"command_result"` with `name` (also `command`), `ok`, `status`,
  `timed_out`, `elapsed_ms`, trimmed `stdout` and `stderr`, `error`, `message`, `level`, and the
  event metadata (`event`, `event_name`, `action`, `delivery`, `repository`, `sender`, `ref`,
  `provider`).
- Server lifecycle, pending recovery, reload, shutdown and error records use `"type"` values
  such as `server_start`, `command_loaded`, `pending`, `reload`, `shutdown`, `server_stop` and
  `error`, with `level` and `message` plus structured context fields.
- Configured webhook secrets are redacted as `[REDACTED]` in JSON fields too.

```sh
./hookd serve --log-format json 2>&1 | jq -c 'select(.type == "command_result")'
```

### `test` options

```sh
./hookd test --event issues.opened --payload issue.json
./hookd test --event issues --payload issue.json --dry-run
./hookd test --event issues --action opened --repository octocat/hello-world
cat issue.json | ./hookd test --event issues --payload -
./hookd test --event push --repository octocat/hello-world --dry-run
```

- `-e, --event EVENT`: concrete event name, optionally with `.action` (`issues.opened`). `*` is
  rejected here.
- `-a, --action ACTION`: overrides the payload's `action` field.
- `-r, --repository REPO`: repository scope to match, e.g. `octocat/hello-world`; overrides the
  payload's `repository.full_name`. Use it when no payload (or a payload without `repository`)
  is supplied.
- `-p, --payload PATH`: JSON payload file, or `-` for stdin. Optional; without it the payload is
  empty and fields like repository/sender are blank unless `--repository` is given.
- `-d, --delivery ID`: sets `HOOKD_DELIVERY` (default `local-test`).
- `-n, --dry-run`: prints matching commands and their effective settings without running them.

`test` exits `0` when every matched command succeeded (or nothing matched), `1` when a command
failed, and `2` for usage or configuration errors (which print a `HOOKD-*` diagnostic to stderr).

### `deliveries` and `replay` options

Enable capture in the server config first:

```yaml
server:
  capture:
    enabled: true
    retention: P2W         # ISO 8601; default is P2W (two weeks)
```

Then inspect and replay:

```sh
./hookd deliveries
./hookd deliveries --status failed
./hookd replay --delivery d-4f2a --dry-run
./hookd replay --delivery d-4f2a
```

- `deliveries` prints each captured record's numeric capture id, status, event, delivery id,
  repository (recomputed from the stored payload), timestamps, and status detail; use
  `-t`/`--status` to filter.
- `replay` looks up `-d`/`--delivery ID` by provider delivery id (preferring non-duplicate
  captures), or by numeric capture id when no delivery id matches. It loads the saved full payload,
  recomputes event fields/repository/sender/ref from that payload, prints the event summary, and
  runs matching commands synchronously with the current config (or prints them with
  `-n`/`--dry-run`).
  Replay exits `0` when every matched command succeeded (or nothing matched), `1` when a command
  failed, and `2` for usage/config/lookup errors. Replay does not alter the capture's recorded
  status.

### `init`

`hookd init [PATH]` writes `hookd.yaml` (or the path given by `--config`/the positional argument)
with a working starter config and a survey of hookd's full feature set: server tuning, default
health endpoint config, metrics, capture/replay, shell commands (`sh`, `cmd`, `ps`), payload
`when` filters, multi-event
mappings, concurrency and pending strategies, container package filtering, inline/file
Podman/Systemd Quadlet deployment, and an active self-update scope for
`[github]:SansarWork/hookd` that runs `hookd upgrade` on `release.published`. The self-update
command uses `ps:` on Windows when PowerShell is available, `cmd:` on Windows otherwise, and
`sh:` elsewhere. Service restarts happen inside `hookd upgrade` itself when the replaced
executable matches an existing host service, so the generated rule stays a plain
`hookd upgrade`. Optional server and command entries are included as comments to uncomment and
edit.
Existing files are not overwritten unless `-f`/`--force` is given.

`-s, --start[=METHOD]` initializes the config and then installs and starts (or restarts) hookd as
a host service using the resolved absolute config path and executable path:

- `systemd-user` / `systemd-system` (Linux): writes `hookd.service` under
  `$XDG_CONFIG_HOME/systemd/user` or `$HOME/.config/systemd/user` for the user manager, or
  `/etc/systemd/system/hookd.service` for the system manager, then runs `systemctl [--user]
  daemon-reload`, `enable hookd.service`, and `restart hookd.service`. The unit runs
  `hookd serve --config <config>`, sets `WorkingDirectory` to the config file's directory,
  restarts on failure, and is wanted by `default.target` (user) or `multi-user.target` (system).
- `launchd-user` / `launchd-system` (macOS): writes
  `~/Library/LaunchAgents/com.sansarwork.hookd.plist` or
  `/Library/LaunchDaemons/com.sansarwork.hookd.plist`, then loads it with `launchctl bootstrap`
  for the `gui/<uid>` or `system` domain and starts it with `launchctl kickstart -k`. The plist
  runs `hookd serve --config <config>` with `RunAtLoad` and `KeepAlive` and the config file's
  directory as `WorkingDirectory`.
- `windows-service` (Windows): restarts an existing Windows service whose command line runs the
  current hookd executable, using PowerShell or `net stop`/`net start` with Windows UAC if
  needed. hookd cannot register a new native Windows service; create the service with a service
  wrapper such as NSSM or WinSW first.

Without `=METHOD`, hookd probes the available mechanisms. If exactly one is available it uses
it; if none is available it reports `HOOKD-SVC001`; if several are available (for example both
the systemd user and system managers, or both launchd domains) it reports `HOOKD-CLI001` and
requires a method, such as `--start=systemd-user`. A service already pointing at the same
executable and config path is restarted rather than duplicated. An existing service file at the
target path that does not reference that executable and config is only replaced with
`--force`/`-f`.

With `--start`, the generated self-upgrade rule uses the absolute executable path (YAML-single-
quoted and shell-quoted when needed) so `hookd upgrade` still finds the binary under a service
manager's minimal `PATH`; the rule still runs plain `hookd upgrade` because `hookd upgrade`
restarts the matching host service itself. The example's active
`secret_env: GITHUB_WEBHOOK_SECRET` line is also commented out in `--start` mode, because a host service does
not inherit the invoking shell's environment and `hookd serve` would otherwise fail at startup;
uncomment it after configuring the variable in the service manager (for example a systemd
`Environment=`/`EnvironmentFile=` drop-in) or set `secret:` directly in the config.

When `--start` needs administrator privileges (a system-level service on Linux/macOS), hookd
first prints which files and service-manager commands require root and why they affect the
whole machine, then asks `[y/N]` on standard input before consenting. Only after an affirmative
answer does it request escalation through `sudo`, `doas`, or `pkexec` (or `osascript`
administrator authorization on macOS). If consent is declined or no escalation helper is
available, no privileged action is taken, the config remains written, and the command exits
non-zero with `HOOKD-SVC003` (or `HOOKD-SVC002` if the manager command fails). When already
running as root, no prompt is needed. For Windows services, hookd explains the restart and lets
Windows UAC ask for consent when elevation is required.

```sh
./hookd init
./hookd init deploy.yaml
./hookd init -f
./hookd init --start
./hookd init deploy.yaml --start=systemd-user
```

### `upgrade`

`hookd upgrade` updates the running executable in place from the public
`https://github.com/SansarWork/hookd` GitHub release:

```sh
./hookd upgrade
```

- Selects the release asset for the current platform: `hookd-linux-x64` or
  `hookd-linux-x64-musl` (glibc vs static musl is detected from the executable's ELF
  interpreter), `hookd-linux-arm64` / `hookd-linux-arm64-musl`,
  `hookd-macos-x64` / `hookd-macos-arm64`, `hookd-windows-x64.exe`, or
  `hookd-windows-arm64.exe`. Unsupported platforms report `HOOKD-UPG001`.
- Downloads `<asset>.sha256` from the latest release and compares it with the SHA-256 of the
  running executable's resolved real path. If they match, it prints that hookd is already up to
  date and exits `0` without downloading the binary. Downloads use hookd's existing
  `http.Client` transport (the system `curl` program, as OTLP export does).
- Otherwise downloads the latest asset, verifies its SHA-256 matches the published checksum,
  and atomically replaces the real executable path. Symbolic links to hookd are preserved (the
  link's target is replaced, not the link itself), and the existing executable's permission bits,
  ownership, timestamps, and extended attributes (including SELinux contexts and file
  capabilities) are retained. If replacing the executable requires administrator privileges,
  `hookd upgrade` requests privilege escalation via `sudo`, `doas`, or `pkexec` and retries the
  install there; the verified download is staged first. A failed download or checksum mismatch
  leaves the current executable untouched.
- After a successful replacement, if the updated executable path is referenced by an existing
  host service, `hookd upgrade` restarts that service with its original context: the matching
  systemd user or system unit, launchd gui or system domain, or Windows service. User-space
  services restart without elevation; system services run directly when already root, use
  passwordless `sudo -n` without prompting when available, and otherwise explain why
  administrator privileges are needed before requesting elevation through `sudo`, `doas`,
  `pkexec`, or macOS administrator authorization (and Windows UAC when needed). No service is
  restarted when the executable was already up to date or the upgrade failed. A restart failure
  reports `HOOKD-UPG005` after the binary has been updated.
- No arguments are accepted. Failures print a `HOOKD-UPG*` diagnostic and exit non-zero.

### Shell completions

`hookd completions <shell>` prints a completion script to standard output for `bash`, `zsh`, or
`fish`. It completes subcommands, options, file paths, provider and status values, and event names.

```sh
# bash: current shell or install for future shells
source <(./hookd completions bash)
./hookd completions bash > ~/.local/share/bash-completion/completions/hookd

# zsh: add to a directory on $fpath, then restart zsh
./hookd completions zsh > "${fpath[1]}/_hookd"

# fish
./hookd completions fish | source
./hookd completions fish > ~/.config/fish/completions/hookd.fish
```

An invalid or missing shell argument prints a `HOOKD-CLI*` diagnostic and exits non-zero.

## Diagnostics and error codes

Config and command-line validation errors are printed to standard error in a consistent
multi-line form with:

- an **error code** in square brackets (`[HOOKD-...]`), backed by the `ErrorCode` enum in
  `diagnostics.blood`;
- a **trace to the offending place**:
  - configuration errors: `file:line:column` plus the YAML key path in parentheses, for example
    `hookd.yaml:12:5 (server.port)` or `hookd.yaml:42:7 (octocat/hello-world[0].quadlet)`;
  - CLI errors: the 1-based argument position after the program name (argument 1 is the first
    subcommand or option), for example `argument 3 ('abc')`;
- the **problem** in plain language;
- a **hint** with a suggested fix whenever one applies (typos get a nearest-match suggestion).

```text
hookd: error [HOOKD-CFG002] hookd.yaml:2:3 (server.prot)
  unknown key 'prot' in server
  hint: did you mean 'port'? valid keys: host, port, path, provider, metrics, health, secret, secret_env, cwd, timeout_secs, max_body_bytes, workers, queue_depth, retry_after_secs, drain_secs, pending_strategy, capture

hookd: error [HOOKD-CLI003] at argument 3 ('abc')
  invalid --port value 'abc': expected an integer 1..65535
  hint: use an integer from 1 to 65535, for example --port 8787
```

### Error code reference

#### Configuration and YAML

| Code | Meaning |
| --- | --- |
| `HOOKD-CFG000` | Generic configuration error fallback (should not normally appear). |
| `HOOKD-CFG001` | Wrong YAML shape or type: expected a mapping, list, string, boolean or integer. |
| `HOOKD-CFG002` | Unknown key; for mistyped keys the hint suggests the nearest valid key, and top-level keys suggest repository names like `octocat/hello-world`. |
| `HOOKD-CFG003` | Missing required section, field or choice: repository sections, `event`/`events`, `run`/`quadlet`, or a Quadlet `name`. |
| `HOOKD-CFG004` | Duplicate repository scope (case-insensitive) or duplicate command name within a repository section. |
| `HOOKD-CFG005` | Invalid value or format: host, port, path, event pattern, filter path, repository key, Quadlet name/extension/service/action, and similar. |
| `HOOKD-CFG006` | Conflicting fields: `event` with `events`, `run` with `quadlet`, `secret` with `secret_env`, `file` with a type key, or multiple Quadlet type keys. |
| `HOOKD-CFG007` | Removed or unsupported syntax: top-level `commands:`. |
| `HOOKD-CFG008` | Empty required value, list, pattern, name or Quadlet content. |
| `HOOKD-CFG009` | Environment variable named by `server.secret_env` is missing or empty at startup. |
| `HOOKD-CFG010` | Cannot determine the home directory for user Quadlets; set `XDG_CONFIG_HOME`/`HOME` or `quadlet.dir`. |
| `HOOKD-CFG011` | Environment-specific feature is not supported on this OS: Quadlet requires Linux with systemd; `cmd:`/`ps:` require Windows; `sh:` is unsupported on Wasm (rejected with the offending YAML location). |
| `HOOKD-CFG012` | Required systemd manager is unavailable for a Quadlet command: `systemctl` absent, systemd not running/another init implementation, user/system manager stopped, degraded/broken state, or probe timeout. |
| `HOOKD-CFG013` | Required shell executable is unavailable: `sh:` on Windows without Git Bash (`sh.exe`/`bash.exe`), or missing `cmd.exe`/`powershell.exe`/`pwsh.exe` on Windows. |
| `HOOKD-YAML001` | YAML syntax error (indentation, quotes, brackets, directives, trailing content, and so on) with the parser's line and column. |
| `HOOKD-YAML002` | Invalid UTF-8 encountered while parsing YAML. |
| `HOOKD-YAML003` | Duplicate YAML key; remove or rename it. |
| `HOOKD-YAML004` | Undefined YAML alias; define the anchor with `&name` before `*name`. |
| `HOOKD-YAML005` | Multiple YAML documents in one config file. |
| `HOOKD-YAML006` | YAML size/complexity limit exceeded (depth, node count, aliases, decoded/input size, or implicit key length). |
| `HOOKD-IO001` | Cannot read or write a file: config file, payload file, stdin, or `init` output; includes the path. |
| `HOOKD-IO002` | Config, payload or stdin is not valid UTF-8. |
| `HOOKD-IO003` | `hookd init` target already exists and `--force` was not given. |

#### Command line

| Code | Meaning |
| --- | --- |
| `HOOKD-CLI001` | Option requires a value (for example `--port` at the end of the command line), or `hookd init --start` needs a method when several host service mechanisms are available. |
| `HOOKD-CLI002` | Option requires a non-empty value. |
| `HOOKD-CLI003` | Invalid option value: port number, host, route path, concrete event, action, repository name, service start method, or completion shell. |
| `HOOKD-CLI004` | Unknown option; the hint suggests the nearest valid option when close enough. |
| `HOOKD-CLI005` | Unknown command; suggests a close command name when applicable. |
| `HOOKD-CLI006` | Option is not accepted by the selected subcommand; the hint lists valid options for it. |
| `HOOKD-CLI007` | Positional argument error: extra path or positional argument given where none is accepted. |
| `HOOKD-CLI008` | Conflicting options, such as `--secret` together with `--secret-env`. |
| `HOOKD-CLI009` | Missing required option or argument, such as `--event` for `hookd test` or a shell name for `hookd completions`. |
| `HOOKD-CLI010` | Unexpected empty command-line argument. |

#### Upgrade

| Code | Meaning |
| --- | --- |
| `HOOKD-UPG001` | No hookd release asset is available for the current OS/CPU platform. |
| `HOOKD-UPG002` | Cannot download the latest release checksum or asset from GitHub, or the response failed. |
| `HOOKD-UPG003` | The release checksum file is malformed or the downloaded asset failed SHA-256 verification. |
| `HOOKD-UPG004` | Cannot locate, read, or atomically replace the running executable. |
| `HOOKD-UPG005` | The executable was updated but restarting the detected host service failed. |

#### Host service start (`init --start`)

| Code | Meaning |
| --- | --- |
| `HOOKD-SVC001` | The requested `--start` host service method is unavailable on this host, or no supported host service mechanism is available. |
| `HOOKD-SVC002` | Cannot write the host service definition, run the service manager, restart the existing service, or complete an escalated operation. |
| `HOOKD-SVC003` | Privilege escalation was declined after the informed-consent prompt, or no escalation helper was found. The config file remains written. |

## Delivery deduplication

`serve` records accepted deliveries in a SQLite database next to the resolved config file
(`./hookd.yaml` -> `./hookd.deliveries.sqlite3`,
`$HOME/.config/hookd.yaml` -> `$HOME/.config/hookd.deliveries.sqlite3`,
`/etc/hookd/hookd.yaml` -> `/etc/hookd/hookd.deliveries.sqlite3`), so GitHub redeliveries and
manual retries do not run the same delivery's commands twice.

- After the `X-GitHub-Event` and signature checks pass, `hookd` atomically claims the
  `X-GitHub-Delivery` id and inserts the delivery into `pending_deliveries` in one SQLite
  transaction. Deliveries without that header (or with an empty value) are not deduplicated but
  are still spooled (each gets a unique internal pending id).
- A fresh delivery answers `202` with `ok: true`, `accepted: true`, `event`, `delivery`, and
  `duplicate: false` before any command starts. Commands run in the background and log their
  own results.
- A repeated delivery logs `hookd: duplicate delivery ignored event=... delivery=...`, runs no
  commands, and answers `200` with `ok: true`, `accepted: false`, and `duplicate: true`.
- Deliveries that match no commands are still recorded and spooled; they run nothing and are
  removed from the pending spool when executed. Deduplication is at most once: a manual
  redelivery after a failed command is skipped too. To replay a captured delivery, use
  `hookd replay --delivery ID`; to let a provider re-run the same id through the HTTP listener,
  stop `hookd`, remove its row with
  `sqlite3 hookd.deliveries.sqlite3 "DELETE FROM deliveries WHERE delivery = 'THE-ID'"`
  (and remove any matching pending row), or delete the file.
- `serve` creates and validates the database before listening; an unreadable or corrupt log
  stops startup with a `HOOKD-IO001` diagnostic naming the file. If claiming/spooling fails
  while handling a delivery, the server answers `500` and runs no commands.
- Claimed ids are pruned after 30 days when `serve` starts and on each claim. Pending rows are
  not expired by id retention: they stay until executed or skipped on start.
- `hookd test`, `check`, and `list` do not claim or modify deliveries; `list` prints the
  delivery log path.

## Capture and replay

Capture is opt-in with `server.capture.enabled: true`. When enabled, each valid real delivery (including
duplicate deliveries, recorded with status `duplicate`) is saved in the `captures` table of the
delivery log database with its raw full JSON payload plus the provider event/action/delivery
metadata and a status. The raw payload is the source of truth: repository, sender, and ref
projections are recomputed from it when listing or replaying rather than stored separately.

Capture status moves through `pending`, `running`, and a terminal state:

| Status | Meaning |
| --- | --- |
| `pending` | Accepted/spooled, waiting for execution. |
| `running` | A worker started executing the delivery. |
| `success` | All matched commands succeeded (detail reports the command count). |
| `failed` | At least one matched command failed or timed out. |
| `skipped` | No commands matched, or startup pending recovery skipped the delivery. |
| `duplicate` | The delivery id was already seen and no commands were queued. |

- Captured rows older than `server.capture.retention` (an ISO 8601 duration, default `P2W` =
  two weeks) are deleted from the database at startup and on each accepted delivery. Years and
  months use fixed 365-day and 30-day lengths; fractional units are not accepted. The config
  generated by `hookd init` emits `capture: { enabled: false, retention: P2W }`.
- `hookd deliveries [-t STATUS]` lists captures newest first; filter by `pending`,
  `running`, `success`, `failed`, `skipped`, `duplicate`, or `all` (default).
- `hookd replay -d ID [-n]` loads a capture by provider delivery id (preferring
  an accepted capture over a duplicate) or numeric capture id, recomputes the event fields from
  the saved payload, and runs matching commands synchronously with the current config. Replay
  bypasses HTTP signature checks and deduplication and leaves the original capture status
  unchanged.
- Pending deliveries keep a reference to their capture row, so a capture's status is updated
  whether the delivery executes normally or is skipped during startup pending recovery. Capture
  retention does not delete pending spool rows.

## Graceful shutdown

`serve` handles `SIGINT` and `SIGTERM` gracefully:

- It stops accepting new connections immediately and logs the signal with the current background
  execution count, for example `hookd: SIGTERM received; draining 2 in-flight delivery(ies)
  (timeout 30s)`.
- Open HTTP connections are drained for up to `server.drain_secs` (default `30`) and responses
  are sent with `Connection: close`. Because accepted deliveries already received their `202`,
  this normally completes immediately; `drain_secs: 0` closes connections immediately.
- Commands and Quadlets that are already running are never cancelled or killed by shutdown;
  `hookd` waits for them to finish before exiting.
- Accepted deliveries whose commands/Quadlets have not started when shutdown begins are not
  executed now. Their SQLite pending rows stay in place for the next start, where they are
  logged and handled by the pending strategy (default: log and skip). A queued delivery counts as
  `left pending` in the shutdown summary.
- After running work finishes, `hookd` logs the counts, for example
  `hookd: drain complete: 1 delivery(ies) drained, 1 left pending`, then `hookd: stopped` and
  exits with status `0`. Additional signals received while draining are logged as ignored.
- A running command is still bounded by its own `timeout_secs`.

## Config hot reload

`serve` handles `SIGHUP` by re-reading the same config file (with the same `--config`,
`--host`, `--port`, `--path`, `--provider`, `--secret` and `--secret-env` overrides) and
re-validating it through the normal parser, host checks and existing `HOOKD-*` diagnostics:

- On success, the new config is validated completely, including that the webhook, health and
  metrics routes compile, and then atomically swapped. Webhook requests and background delivery
  workers take a complete config snapshot per request/job, so commands, secrets, provider,
  `server.path`, `health.enabled`, `health.liveness`, `health.readiness`, `metrics.enabled`,
  `metrics.endpoint`, `cwd`, timeouts, `pending_strategy`, `capture.enabled`,
  `capture.retention`, `log_format` and concurrency groups apply without dropping the listener or closing
  existing connections. The server logs
  `hookd: reloaded configuration from '<path>' (N command(s) in M repository scope(s), generation G)`.
- Routes are recompiled on the next server turn, so a changed `server.path`, health endpoint or
  `server.metrics.endpoint` takes effect immediately on the same bound address/port.
- On failure (missing/unreadable file, YAML/config/host error, missing `secret_env`, or route
  conflict), the standard diagnostic is printed to stderr followed by
  `hookd: config reload failed; keeping the previous configuration`; the active config, routes
  and listener stay unchanged.
- Listener and process-level settings cannot be swapped live: `server.host`, `server.port`,
  `server.workers`, `server.queue_depth`, `server.retry_after_secs`, `server.drain_secs` and
  `server.max_body_bytes` keep their startup values (a warning is logged when changed); restart
  `hookd` to apply them.
- Running deliveries keep the config snapshot they started with; queued deliveries that start
  after the swap use the new config. `SIGHUP` does not trigger draining or exit.

## HTTP behavior

| Request | Response |
| --- | --- |
| Valid `POST` on `server.path` | `202` with JSON summary: `ok`, `accepted: true`, `event`, `delivery`, `duplicate: false`. Commands execute asynchronously afterward. |
| Repeated `X-GitHub-Delivery` id | `200` with `ok: true`, `accepted: false`, `duplicate: true`, and no commands queued. |
| Missing provider event header (e.g. `X-GitHub-Event`, `X-Gitea-Event`, `X-Gitlab-Event`, `X-Event-Key`) | `400` with a JSON error. |
| Invalid or missing provider signature/token when a secret is set | `401` with a JSON error. The body is not parsed and no command runs. |
| `GET <server.health.liveness>` (default `/healthz`) | `200` JSON liveness reply (`{"ok":true,"status":"ok"}`), outside the webhook route; `404` when health is disabled. |
| `GET <server.health.readiness>` (default `/readyz`) | `200` JSON ready reply, or `503` with `status: "draining"` while shutting down; `404` when health is disabled. |
| `GET <server.metrics.endpoint>` (only when enabled) | `200` Prometheus text exposition; `POST`/other registered methods return `405`. When disabled, no metrics route is registered (`404`). |
| Non-`POST` on `server.path` | `405` with `Allow: POST`. |
| Any other path | `404`. |
| Body over `max_body_bytes` | `413` from the HTTP layer. |
| More than `workers + queue_depth` concurrent HTTP acceptance requests | `503 Service Unavailable` with `Retry-After: <retry_after_secs>`. |

Only commands in repository sections matching the payload's `repository.full_name` are
considered. Matching commands run in configuration order (repository sections in order, commands
in each section). A failing command does not stop later commands; its failure is logged and
recorded in command telemetry, not in the HTTP response. `ping` deliveries follow the same
matching rules as any other event.

Commands within one delivery run sequentially in configuration order on background workers
while the HTTP reactor stays free. Concurrent deliveries run in parallel up to
`server.workers`; extra accepted deliveries wait in the durable pending spool. A `timeout_secs`
on the command or `server` bounds each command run.

## Health endpoints

`hookd` serves two configurable `GET` endpoints on the webhook listener for systemd watchdogs
and monitoring. They are enabled by default and can be renamed or disabled under `server.health`:

```yaml
server:
  health:
    enabled: true          # opt out with false
    liveness: /healthz     # default
    readiness: /readyz     # default
```

| Endpoint | Response |
| --- | --- |
| `GET /healthz` (default) | `200` with `{"ok":true,"status":"ok"}` while the process is alive. |
| `GET /readyz` (default) | `200` with `{"ok":true,"status":"ready"}` while accepting deliveries; `503` with `{"ok":false,"status":"draining"}` during graceful shutdown drain. |

- They are distinct from the configurable webhook route (`server.path`), require no secret,
  signature, or provider event header, and are safe to probe over loopback.
- Set `server.health.enabled: false` to opt out; no health routes are registered (`404`). Custom
  `liveness` and `readiness` paths must be valid routes distinct from each other, the webhook
  route, and any enabled metrics endpoint.
- Health requests are answered inline without occupying worker slots, writing to the delivery
  log/pending spool, or running commands. `POST`/other methods on these paths return `405`.

## OpenTelemetry and metrics

`hookd` turns on OpenTelemetry OTLP traces and metrics automatically when standard `OTEL_*`
environment variables are configured. With no OTLP trace/metrics exporter configured, no OTLP
network traffic happens. The local Prometheus endpoint is opt-in via `server.metrics` in YAML
(default disabled); for example:

```yaml
server:
  metrics:
    enabled: true
    endpoint: /metrics
```

When `metrics` is omitted or `enabled: false`, no metrics route is registered (`404`), so it is
not accidentally exposed on the Internet. `endpoint` defaults to `/metrics` when enabled. The
configured metrics URL is logged on the same startup line as the health endpoints.

```sh
export OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318"   # -> /v1/traces and /v1/metrics
export OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf"           # http/json is traces-only
export OTEL_SERVICE_NAME="hookd-prod"
export OTEL_RESOURCE_ATTRIBUTES="deployment.environment.name=production"
./hookd serve
# hookd: OpenTelemetry enabled
```

Recognized environment variables:

| Variable | Meaning |
| --- | --- |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | Full OTLP/HTTP traces URL. Takes precedence over the base endpoint. |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Base collector URL; `/v1/traces` and `/v1/metrics` are appended for the respective signal when missing. |
| `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` | Full OTLP/HTTP metrics URL. Takes precedence over the base endpoint. |
| `OTEL_EXPORTER_OTLP_TRACES_PROTOCOL` / `OTEL_EXPORTER_OTLP_METRICS_PROTOCOL` / `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` (default) or `http/json`; `http/json` is accepted for traces only, while metrics require `http/protobuf`. |
| `OTEL_EXPORTER_OTLP_TRACES_COMPRESSION` / `OTEL_EXPORTER_OTLP_METRICS_COMPRESSION` / `OTEL_EXPORTER_OTLP_COMPRESSION` | `gzip` or `none`. |
| `OTEL_EXPORTER_OTLP_TRACES_HEADERS` / `OTEL_EXPORTER_OTLP_METRICS_HEADERS` / `OTEL_EXPORTER_OTLP_HEADERS` | Comma-separated `key=value` request headers (values may be percent-encoded). |
| `OTEL_EXPORTER_OTLP_TRACES_TIMEOUT` / `OTEL_EXPORTER_OTLP_METRICS_TIMEOUT` / `OTEL_EXPORTER_OTLP_TIMEOUT` | Total per-export timeout in milliseconds across attempts and retry backoff sleeps. |
| `OTEL_SERVICE_NAME` | `service.name` resource attribute (defaults to `hookd`; blank or whitespace-only is treated as unset). |
| `OTEL_RESOURCE_ATTRIBUTES` | Extra resource attributes (`key=value,key=value`); a `service.name` here overrides the `hookd` default unless `OTEL_SERVICE_NAME` is set. |
| `OTEL_TRACES_SAMPLER` | `always_on`, `always_off`, `traceidratio`, `parentbased_always_on` (default), `parentbased_always_off`, `parentbased_traceidratio`. |
| `OTEL_TRACES_SAMPLER_ARG` | Ratio (`0..1`) for the `traceidratio` samplers (default `1.0`). |
| `OTEL_TRACES_EXPORTER` | `otlp` (default when configured) or `none` to disable tracing. |
| `OTEL_METRICS_EXPORTER` | `otlp` (default when configured) or `none` to disable metrics export. |
| `OTEL_METRIC_EXPORT_INTERVAL` | Metrics export interval in milliseconds (default `60000`). |
| `OTEL_SDK_DISABLED` | `true` disables all telemetry even when other variables are set. |

Setting any exporter, sampler, or resource variable from the table enables OTLP telemetry; the
default trace endpoint is `http://127.0.0.1:4318/v1/traces` and the default metrics endpoint is
`http://127.0.0.1:4318/v1/metrics`. Signal endpoints and transport settings are loaded with
`otel.http.Config.from_env`. An invalid value prints a warning to stderr and disables the affected
signal without stopping the server; for example, `http/json` disables OTLP metrics while JSON
trace export continues. If neither signal remains valid, OTLP telemetry stays off.

Telemetry resources include the OpenTelemetry SDK defaults (`telemetry.sdk.name`,
`telemetry.sdk.language`, and `telemetry.sdk.version`) in addition to `service.name` and
`OTEL_RESOURCE_ATTRIBUTES`. OTLP/HTTP exports send
`User-Agent: OTel-OTLP-Exporter-blood/<version>` unless a `User-Agent` header is configured, and
retry backoff uses full jitter by default.

### What is traced

- One **server span** per HTTP webhook delivery, named `POST <server.path>`, kind `Server`.
  - Continues an incoming W3C trace when the request carries `traceparent` / `tracestate`
    headers.
  - Attributes: `http.request.method`, `http.route`, `url.path`, `http.response.status_code`,
    `hookd.event`, `hookd.event.name`, `hookd.action`, `hookd.delivery`,
    `hookd.repository`, `hookd.sender`, `hookd.ref`.
  - The span finishes when acceptance completes (`202`/`200`), or with status `Error` on
    rejected deliveries.
- One **command span per matching command** when the background executor runs it, named
  `hookd.command <name>`, kind `Internal`.
  - Attributes: `hookd.command.name`, `hookd.command.ok`, `hookd.command.status`,
    `hookd.command.timed_out`, `hookd.command.elapsed_ms`.
  - Failed commands set status `Error` and record a `CommandFailed` exception event.
- Spans are exported as one OTLP/HTTP batch after each accepted delivery's command execution
  (`hookd test` flushes its command spans when the run ends). Background command spans are
  independent of the short acceptance server span. Export errors are logged to stderr and never
  fail webhook acceptance.

### Metrics

The same telemetry layer records these hookd metrics and exports them over OTLP/HTTP alongside
traces (and renders them as Prometheus text at the configured `server.metrics.endpoint`,
`/metrics` by default):

| Metric | Type | Meaning |
| --- | --- | --- |
| `hookd_deliveries_total` | counter | Webhook deliveries received (including rejected/duplicate requests). |
| `hookd_commands_matched_total` | counter | Configured commands matched to deliveries. |
| `hookd_commands_succeeded_total` | counter | Commands that succeeded. |
| `hookd_commands_failed_total` | counter | Commands that failed or timed out. |
| `hookd_delivery_duration_seconds` | histogram | Webhook acceptance duration. |
| `hookd_command_duration_seconds` | histogram | Command execution duration (including timeouts/failures). |

- When metrics are enabled, `GET` on `server.metrics.endpoint` (default `/metrics`) returns
  Prometheus text (`text/plain; version=0.0.4; charset=utf-8`) on the same listener. It is
  distinct from the webhook route and requires no secret/signature, so keep it disabled unless
  you intentionally expose it (firewall/proxy it if the listener is public).
- OTLP metrics use `OTEL_EXPORTER_OTLP_METRICS_*` variables with `OTEL_EXPORTER_OTLP_*`
  fallbacks; the default endpoint is `http://127.0.0.1:4318/v1/metrics`.
- OTLP export uses the system `curl` program as its HTTP/TLS transport, so `curl` must be
  available on `PATH` when OTLP telemetry is enabled. Traces and metrics use `otel` data models
  and the shared `otel.http.Exporter` (Protobuf for metrics, Protobuf or JSON for traces) with
  the same compression, header, timeout, and retry/backoff settings.
- Logs are not exported via OTLP.

## Project layout

- `main.blood` — minimal entry point wiring the host, task pool, and curl client.
- `dedup.blood` — SQLite delivery log/pending spool/capture store (`DeliveryLog` service) and delivery log path derivation.
- `capture.blood` — captured-delivery types, ISO 8601 retention duration parsing, status filtering, and replay projection helpers.
- `executor.blood` — background delivery queue (`DeliveryExecutor`), worker loop, capture status updates, and startup pending recovery.
- `shutdown.blood` — graceful drain counters/logging (`ShutdownTracker`) and signal watch layer.
- `reload.blood` — hot-reloadable active config store (`ActiveConfig`), config reload/validation,
  CLI override reapplication, and the SIGHUP `Signals.ReloadWatch` layer.
- `concurrency.blood` — named concurrency-group locks (`ConcurrencyGate` service) and group collection.
- `cli.blood` — `Options` (with field defaults), argument parsing, help text, and command
  dispatch.
- `commands.blood` — `serve`, `test`, `replay`, `deliveries`, `list`, `check`, `init`, `completions`, and `upgrade` subcommand implementations, including the annotated `init` config.
- `upgrade.blood` — self-update asset selection, release SHA-256 verification, and atomic real-path executable replacement.
- `service.blood` — host service detection by executable or config path (systemd, launchd, Windows services), systemd unit/launchd plist generation, method probing, informed-consent privilege escalation, and service install/start/restart used by `hookd init --start` and `hookd upgrade`.
- `completions.blood` — bash, zsh, and fish completion script generation (`hookd completions`).
- `config.blood` — config types, YAML parsing/validation (server and repository scopes), config
  file loading, host/path/pattern/repository checks, and event matching.
- `environment.blood` — OS/shell/systemd capability detection and environment-specific validation.
- `shells.blood` — `ShellKind` (`sh`, `cmd`, `ps`), Windows Git Bash/PowerShell discovery, and shell command construction.
- `diagnostics.blood` — diagnostic struct, rendering, error code suggestions and typo matching.
- `yaml_source.blood` — maps YAML nodes to source line/column and key-path traces.
- `provider.blood` — provider abstraction for GitHub, Gitea, GitLab, Bitbucket, and generic HMAC
  webhooks: header names, auto-detection, signature/token verification, event normalization,
  and payload extraction.
- `metrics.blood` — hookd counters/histograms, Prometheus text exposition, and OTLP metrics
  model/export through `otel.http.Exporter`.
- `webhook.blood` — provider-compatible signature verification/payload wrappers, environment snapshot helpers,
  `Runner` service and shell layer, and temp payload file handling.
- `logs.blood` — text/JSON log format selection, structured delivery/command-result/server records,
  and JSON-safe diagnostic emission.
- `curl_client.blood` — the `http.Client` transport for OpenTelemetry export and self-upgrade
  backed by the system `curl` program, keeping the HTTP/TLS client stack out of the executable.
- `quadlet.blood` — Quadlet naming, target directory resolution, `systemctl` invocation, and
  writing/starting/restarting generated units.
- `server.blood` — webhook acceptance handler (`202`), configurable loopback-safe health and
  metrics endpoints, in-memory `http.App` layer, offloaded `http.Exchange` /
  `http.WorkerHandler` layers, HTTP responses, and the serve lifecycle.
- `telemetry.blood` — OpenTelemetry settings from `OTEL_*` via `otel.http.Config.from_env`,
  per-delivery trace sessions, span and metric recording, OTLP flushing, and the shareable
  `Telemetry` service (`FromSettings` / `Disabled` layers).
- `cli_tests.blood`, `completions_tests.blood`, `upgrade_tests.blood`, `service_tests.blood`,
  `config_tests.blood`, `diagnostics_tests.blood`, `yaml_source_tests.blood`,
  `webhook_tests.blood`, `provider_tests.blood`, `telemetry_tests.blood`, `quadlet_tests.blood`, `dedup_tests.blood`,
  `concurrency_tests.blood`, `shutdown_tests.blood`, `executor_tests.blood`, `reload_tests.blood`,
  `capture_tests.blood`, `logs_tests.blood` — tests covering CLI parsing, `init` output, bash/zsh/fish completion
  scripts, self-upgrade platform selection/checksum verification/symlink-safe replacement, config validation,
  diagnostics and source locations, matching, signatures, payload parsing, shell execution,
  telemetry environment settings, Quadlet naming/execution, delivery deduplication, background
  execution, pending recovery strategies, capture storage/retention/status tracking, replay,
  concurrency groups, graceful shutdown tracking/signals, config hot reload, structured JSON
  logs, and the HTTP handler through in-memory calls.

## Notes and limits

- Signature verification is provider-specific: GitHub uses `X-Hub-Signature-256` only (legacy
  SHA-1 signatures are refused), Gitea uses `X-Gitea-Signature` (bare hex) or its GitHub-compatible
  header, GitLab uses `X-Gitlab-Token` or `webhook-signature`, Bitbucket uses `X-Hub-Signature`,
  and the generic provider accepts common HMAC-SHA256 signature headers.
- Execution is asynchronous: `serve` answers `202` after verification, dedup claim, and durable
  pending-spool insert; commands/Quadlets run in the background. `hookd test` remains
  synchronous.
- Delivery deduplication is at most once per provider delivery id (`X-GitHub-Delivery`,
  `X-Gitea-Delivery`, GitLab UUID, `X-Request-UUID` for Bitbucket, ...), backed by a SQLite file
  beside the config; ids expire after 30 days and deliveries without an id are not tracked.
  Pending accepted deliveries live in the same file until executed or skipped on start.
- Logged command stdout/stderr and errors redact configured webhook secret values, and payload
  temp files are created exclusively with owner-only permissions (`0600` on POSIX) under an
  unpredictable name.
- Capture is off by default and stores full raw payloads only when
  `server.capture.enabled: true`. Captured rows expire according to `server.capture.retention`
  (default `P2W`); `hookd replay` executes from the saved payload with the current config and
  does not change the capture's recorded status.
- Commands sharing a `concurrency` group serialize on an in-process lock; a command waiting for
  its group occupies its background worker until the group is free, and the wait is not bounded
  by `timeout_secs`.
- Repository scoping relies on the payload `repository.full_name`; deliveries without it match no
  repository section.
- The listener is HTTP-only. The HTTP reactor runs on one thread; acceptance is offloaded to
  the HTTP worker pool and command/Quadlet execution runs asynchronously on background workers,
  so long-running work does not block the reactor or the `202` reply. Commands within one
  delivery still run sequentially in configuration order. Accepted deliveries not started when
  `hookd` stops stay pending in SQLite for the next start.
- `server.cwd` and command `cwd` are passed to the child process as given; relative paths
  depend on where `hookd` was started.

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for the full text.
