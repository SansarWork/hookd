# hookd

`hookd` is a small CLI daemon written in Blood that listens for
GitHub webhook deliveries and runs shell commands you configure for one or many events.

- Receives GitHub webhooks over HTTP (`POST /` by default; a trailing slash is optional).
- Verifies `X-Hub-Signature-256` (HMAC-SHA-256, constant-time) when a secret is configured.
- Deduplicates deliveries by `X-GitHub-Delivery` using a SQLite log next to the config file.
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
  raw JSON payload to a temporary file named by `HOOKD_PAYLOAD_PATH`.
- Simulates events locally with `hookd test` so rules can be tested without GitHub.
- Configured with YAML in `hookd.yaml` (or `hookd.yml`).
- Validation errors carry documented codes, `file:line:column` or argument positions, and fix hints.
- Checks environment-specific config up front: Quadlet requires Linux with a healthy systemd manager, and
  non-Linux hosts reject Quadlet commands before validating/starting other work.
- Exports OpenTelemetry traces over OTLP/HTTP when standard `OTEL_*` environment variables are set.

## Build

```sh
blood check
blood test
blood build hookd.main -o hookd --release --opt z --strip-blame
```

`--opt z` optimizes for code size and `--strip-blame` drops the source-location
and blame tables from the release executable; together they cut the binary and
release build time substantially. `make build` runs the same command.
The package depends on `http`, `yaml`, `otel`, and `bsqlite` (see `package.blood` and
`package.lock`).

## Quick start

```sh
./hookd init
# edit hookd.yaml: set your repositories, commands and server options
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

`hookd` reads `hookd.yaml` from the current directory, or `hookd.yml` when only that file
exists, or the file named by `--config` / `-c`, or `$HOOKD_CONFIG`.

`serve` also keeps a SQLite delivery log beside the config file: `hookd.yaml` uses
`hookd.deliveries.sqlite3`, and `/etc/hookd/prod.yml` uses
`/etc/hookd/prod.deliveries.sqlite3`. See [Delivery deduplication](#delivery-deduplication).

```yaml
server:
  host: 127.0.0.1          # IPv4 address or localhost; use 0.0.0.0 to listen everywhere
  port: 8787
  path: /                  # root by default; trailing slash is optional
  secret_env: GITHUB_WEBHOOK_SECRET  # or: secret: "literal-secret"
  cwd: .                   # default working directory for commands (default: current directory)
  timeout_secs: 60         # default timeout per command; 0 = no limit (default: 0)
  max_body_bytes: 10485760 # largest accepted request body (default: 10 MiB)
  # workers: 8             # concurrent workers (default: up to 8, capped by host limit)
  # queue_depth: 64        # waiting deliveries beyond workers before 503 (default: 64)
  # retry_after_secs: 1    # Retry-After seconds on 503 (default: 1)
  # drain_secs: 30         # graceful shutdown wait after SIGINT/SIGTERM (default: 30)

# Each top-level key other than `server:` is a repository scope, named by the
# repository's fully qualified name. Its commands only match deliveries whose
# payload repository.full_name matches that key.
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
repository key maps to a list of commands and matches the delivery's
`repository.full_name` (for example `octocat/hello-world` from the webhook payload):

- Use the fully qualified repository name: `owner/repo` or a nested group path such as
  `user/proj/repo`. Keys must contain at least two `/`-separated segments.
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
| `secret` | empty | Literal webhook secret; empty disables signature checks. |
| `secret_env` | empty | Environment variable holding the secret. Mutually exclusive with `secret`. A missing or empty variable makes `serve` fail at startup. |
| `cwd` | empty | Default working directory for commands; empty stays in the directory `hookd` was started from. |
| `timeout_secs` | `0` | Default per-command wall timeout; `0` means no limit. |
| `max_body_bytes` | `10485760` | Largest accepted request body before the HTTP layer answers `413`. |
| `workers` | automatic | Positive number of concurrent delivery workers. When omitted, uses up to 8 workers, capped by the host worker limit. Must be greater than 0 when set. |
| `queue_depth` | `64` | Extra deliveries allowed to wait while all `workers` are busy. Total admitted at once is `workers + queue_depth`; `0` allows no waiting queue. |
| `retry_after_secs` | `1` | Seconds placed in the `Retry-After` header on a `503 Service Unavailable` rejection. `0` emits `Retry-After: 0`. |
| `drain_secs` | `30` | Graceful shutdown window after `SIGINT`/`SIGTERM` while in-flight deliveries finish and responses are still delivered. `0` closes connections immediately; running commands still finish before exit. |

Concurrency: deliveries run in parallel up to `workers`; commands within one delivery still run
sequentially. Up to `workers + queue_depth` deliveries are admitted at once (running or
waiting). Deliveries beyond that receive `503 Service Unavailable` with
`Retry-After: <retry_after_secs>`. Setting `workers` above the host's worker limit makes
`serve` exit with an error naming the limit.

CLI flags override the matching `server` settings: `--host`, `--port`, `--path`,
`--secret`, `--secret-env`.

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
  `%SystemRoot%\Temp` on Windows) instead of a hard-coded `/tmp`.
- Quadlet configs and their systemd-only options (`file`, `container`, `pod`, ..., `user`, `dir`,
  `service`, `action`) are rejected on Windows with `HOOKD-CFG011`.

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
| `serve` | Starts the webhook listener and runs matching commands as deliveries arrive. Stops cleanly on `SIGINT`/`SIGTERM`. |
| `test` (aliases: `simulate`, `trigger`) | Runs commands matching a simulated event and repository locally, without the HTTP server or signature check. |
| `list` | Validates the config and host environment, then prints the server settings, delivery log path, secret source (never the secret itself), and repository sections with their commands. |
| `check` (alias: `validate`) | Parses and validates the config file, including host support for Quadlet/systemd, and exits non-zero on errors. |
| `init [PATH]` | Writes the starter config (default `hookd.yaml`); `--force` overwrites. |
| `help`, `version` | Print help or the version. |

Global options: `-c, --config PATH`, `-h, --help`, `-V, --version`.

### `serve` options

`--host HOST`, `--port PORT`, `--path PATH`, `--secret SECRET`, `--secret-env VAR`.

Startup logs list every loaded command with its repository scope and event patterns. Each delivery logs matched
commands, status, duration, and any trimmed stdout/stderr to standard error.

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
- `--delivery ID`: sets `HOOKD_DELIVERY` (default `local-test`).
- `--dry-run`: prints matching commands and their effective settings without running them.

`test` exits `0` when every matched command succeeded (or nothing matched), `1` when a command
failed, and `2` for usage or configuration errors (which print a `HOOKD-*` diagnostic to stderr).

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
  hint: did you mean 'port'? valid keys: host, port, path, secret, secret_env, cwd, timeout_secs, max_body_bytes, workers, queue_depth, retry_after_secs, drain_secs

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
| `HOOKD-CLI001` | Option requires a value (for example `--port` at the end of the command line). |
| `HOOKD-CLI002` | Option requires a non-empty value. |
| `HOOKD-CLI003` | Invalid option value: port number, host, route path, concrete event, action or repository name. |
| `HOOKD-CLI004` | Unknown option; the hint suggests the nearest valid option when close enough. |
| `HOOKD-CLI005` | Unknown command; suggests a close command name when applicable. |
| `HOOKD-CLI006` | Option is not accepted by the selected subcommand; the hint lists valid options for it. |
| `HOOKD-CLI007` | Positional argument error: extra path or positional argument given where none is accepted. |
| `HOOKD-CLI008` | Conflicting options, such as `--secret` together with `--secret-env`. |
| `HOOKD-CLI009` | Missing required option, such as `--event` for `hookd test`. |
| `HOOKD-CLI010` | Unexpected empty command-line argument. |

## Delivery deduplication

`serve` records accepted deliveries in a SQLite database next to the config file
(`hookd.yaml` -> `hookd.deliveries.sqlite3`, `prod.yml` -> `prod.deliveries.sqlite3`), so
GitHub redeliveries and manual retries do not run the same delivery's commands twice.

- The `X-GitHub-Delivery` id is claimed after the `X-GitHub-Event` and signature checks pass
  and before any matching commands run. Deliveries without that header (or with an empty
  value) are not deduplicated.
- A repeated delivery logs `hookd: duplicate delivery ignored event=... delivery=...`, runs
  no commands, and answers `200` with `ok: true`, `duplicate: true`, `matched: 0`,
  `succeeded: 0`, `failed: 0`, and `results: []`.
- Deliveries that match no commands are still recorded. Deduplication is at most once: a
  manual redelivery after a failed command is skipped too. To replay an id, stop `hookd` and
  remove its row with `sqlite3 hookd.deliveries.sqlite3 "DELETE FROM deliveries WHERE
  delivery = 'THE-ID'"` or delete the file.
- `serve` creates and validates the database before listening; an unreadable or corrupt log
  stops startup with a `HOOKD-IO001` diagnostic naming the file. If a claim fails while
  handling a delivery, the server answers `500` and runs no commands.
- Recorded ids are pruned after 30 days when `serve` starts and on each claim.
- `hookd test`, `check`, and `list` do not claim or modify deliveries; `list` prints the
  delivery log path.

## Graceful shutdown

`serve` handles `SIGINT` and `SIGTERM` gracefully:

- It immediately stops accepting new connections and logs the signal with the number of admitted
  in-flight deliveries, for example `hookd: SIGTERM received; draining 2 in-flight delivery(ies)
  (timeout 30s)`.
- Deliveries that were already admitted (running or queued) continue during the drain window
  `server.drain_secs` (default `30`). Responses still owed to those connections are sent with
  `Connection: close`, and queued deliveries start as workers become free.
- When `drain_secs` expires, connections still open are closed. Queued deliveries that have not
  started are cancelled; commands already running are allowed to finish before the process exits,
  although their HTTP client may no longer be connected. `drain_secs: 0` closes connections
  immediately, cancels queued deliveries, and still waits for running commands.
- After the worker pool has finished, `hookd` logs the drained counts, for example
  `hookd: drain complete: 2 delivery(ies) drained, 0 cancelled`, then `hookd: stopped` and exits
  with status `0`. Additional signals received during the drain are logged as ignored.
- A running command is still bounded by its own `timeout_secs`.

## HTTP behavior

| Request | Response |
| --- | --- |
| Valid `POST` on `server.path` | `200` with JSON summary: `ok`, `event`, `delivery`, `matched`, `succeeded`, `failed`, `duplicate`, and per-command `results` (`name`, `ok`, `status`, `timed_out`, `elapsed_ms`). |
| Repeated `X-GitHub-Delivery` id | `200` with `duplicate: true`, `ok: true`, `matched: 0`, and no commands run. |
| Missing `X-GitHub-Event` | `400` with a JSON error. |
| Invalid or missing `X-Hub-Signature-256` when a secret is set | `401` with a JSON error. The body is not parsed and no command runs. |
| Non-`POST` on `server.path` | `405` with `Allow: POST`. |
| Any other path | `404`. |
| Body over `max_body_bytes` | `413` from the HTTP layer. |
| More than `workers + queue_depth` deliveries in flight | `503 Service Unavailable` with `Retry-After: <retry_after_secs>`. |

Only commands in repository sections matching the payload's `repository.full_name` are
considered. Matching commands run in configuration order (repository sections in order, commands
in each section). A failing command does not stop later commands; its failure is recorded in the
response (`ok: false`, `failed: 1`) and logs. The HTTP status is
still `200` so GitHub does not redeliver and duplicate successful side effects. `ping`
deliveries follow the same matching rules as any other event.

Commands within one delivery run sequentially in configuration order. Delivery handlers run on
a bounded `http.WorkerPool` over `std.tasks.PoolTasks`, so long-running commands do not block the
HTTP reactor or other deliveries; concurrent deliveries run in parallel up to `server.workers`,
and excess concurrent deliveries past `workers + server.queue_depth` receive `503 Service
Unavailable` with `Retry-After: <server.retry_after_secs>`. A `timeout_secs` on the command or
`server` bounds each run.

## OpenTelemetry

`hookd` turns on OpenTelemetry tracing automatically when standard `OTEL_*` environment
variables are configured. With none set, telemetry is disabled and no extra work or network
traffic happens.

```sh
export OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318"   # -> /v1/traces
export OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf"           # or http/json
export OTEL_SERVICE_NAME="hookd-prod"
export OTEL_RESOURCE_ATTRIBUTES="deployment.environment.name=production"
./hookd serve
# hookd: OpenTelemetry tracing enabled
```

Recognized environment variables:

| Variable | Meaning |
| --- | --- |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | Full OTLP/HTTP traces URL. Takes precedence over the base endpoint. |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Base collector URL; `/v1/traces` is appended when missing. |
| `OTEL_EXPORTER_OTLP_TRACES_PROTOCOL` / `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` (default) or `http/json`. |
| `OTEL_EXPORTER_OTLP_TRACES_COMPRESSION` / `OTEL_EXPORTER_OTLP_COMPRESSION` | `gzip` or `none`. |
| `OTEL_EXPORTER_OTLP_TRACES_HEADERS` / `OTEL_EXPORTER_OTLP_HEADERS` | Comma-separated `key=value` request headers (values may be percent-encoded). |
| `OTEL_EXPORTER_OTLP_TRACES_TIMEOUT` / `OTEL_EXPORTER_OTLP_TIMEOUT` | Per-export timeout in milliseconds. |
| `OTEL_SERVICE_NAME` | `service.name` resource attribute (defaults to `hookd`). |
| `OTEL_RESOURCE_ATTRIBUTES` | Extra resource attributes (`key=value,key=value`). |
| `OTEL_TRACES_SAMPLER` | `always_on`, `always_off`, `traceidratio`, `parentbased_always_on` (default), `parentbased_always_off`, `parentbased_traceidratio`. |
| `OTEL_TRACES_SAMPLER_ARG` | Ratio (`0..1`) for the `traceidratio` samplers (default `1.0`). |
| `OTEL_TRACES_EXPORTER` | `otlp` (default when configured) or `none` to disable tracing. |
| `OTEL_SDK_DISABLED` | `true` disables tracing even when other variables are set. |

Setting any exporter, sampler, or resource variable from the table enables tracing; the default endpoint is
`http://localhost:4318/v1/traces`. An invalid value prints a warning to stderr and disables
tracing without stopping the server.

### What is traced

- One **server span** per webhook delivery, named `POST <server.path>`, kind `Server`.
  - Continues an incoming W3C trace when the request carries `traceparent` / `tracestate`
    headers.
  - Attributes: `http.request.method`, `http.route`, `url.path`, `http.response.status_code`,
    `hookd.event`, `hookd.event.name`, `hookd.action`, `hookd.delivery`,
    `hookd.repository`, `hookd.sender`, `hookd.ref`, `hookd.commands.matched`,
    `hookd.commands.succeeded`, `hookd.commands.failed`.
  - Status is `Ok` on success and `Error` on rejected deliveries or failed commands.
- One **child span per matching command**, named `hookd.command <name>`, kind `Internal`.
  - Attributes: `hookd.command.name`, `hookd.command.ok`, `hookd.command.status`,
    `hookd.command.timed_out`, `hookd.command.elapsed_ms`.
  - Failed commands set status `Error` and record a `CommandFailed` exception event.
- Finished spans are exported as one OTLP/HTTP batch after each delivery; `hookd test` flushes
  its command spans when the run ends. Each delivery owns its trace session, so concurrent
  worker executions keep separate server and command spans. Export errors are logged to stderr
  and never fail the webhook response.
- The telemetry only covers traces (no metrics or logs). The OTLP HTTP client allows plain
  `http://` and private/loopback collector addresses so local collectors work out of the box.
- OTLP export uses the system `curl` program as its HTTP/TLS transport, so `curl` must be
  available on `PATH` when tracing is enabled. All OTLP encoding, retries, compression and
  response decoding still come from the `otel` package.

## Project layout

- `main.blood` — minimal entry point wiring the host, task pool, and curl client.
- `dedup.blood` — SQLite delivery log (`DeliveryLog` service) and delivery log path derivation.
- `shutdown.blood` — graceful drain counters/logging (`ShutdownTracker`) and signal watch layer.
- `concurrency.blood` — named concurrency-group locks (`ConcurrencyGate` service) and group collection.
- `cli.blood` — `Options` (with field defaults), argument parsing, help text, and command
  dispatch.
- `commands.blood` — `serve`, `test`, `list`, `check`, and `init` subcommand implementations.
- `config.blood` — config types, YAML parsing/validation (server and repository scopes), config
  file loading, host/path/pattern/repository checks, and event matching.
- `environment.blood` — OS/shell/systemd capability detection and environment-specific validation.
- `shells.blood` — `ShellKind` (`sh`, `cmd`, `ps`), Windows Git Bash/PowerShell discovery, and shell command construction.
- `diagnostics.blood` — diagnostic struct, rendering, error code suggestions and typo matching.
- `yaml_source.blood` — maps YAML nodes to source line/column and key-path traces.
- `webhook.blood` — signature verification, payload extraction, environment snapshot helpers,
  `Runner` service and shell layer, and temp payload file handling.
- `curl_client.blood` — the `http.Client` transport for OpenTelemetry export backed by the
  system `curl` program, keeping the HTTP/TLS client stack out of the executable.
- `quadlet.blood` — Quadlet naming, target directory resolution, `systemctl` invocation, and
  writing/starting/restarting generated units.
- `server.blood` — webhook handler, in-memory `http.App` layer, offloaded `http.Exchange` /
  `http.WorkerHandler` layers, HTTP responses, and the worker-pool serve lifecycle.
- `telemetry.blood` — OpenTelemetry settings from `OTEL_*`, per-delivery trace sessions, span
  recording, OTLP flushing, and the shareable `Telemetry` service (`FromSettings` / `Disabled`
  layers).
- `cli_tests.blood`, `config_tests.blood`, `diagnostics_tests.blood`, `yaml_source_tests.blood`,
  `webhook_tests.blood`, `telemetry_tests.blood`, `quadlet_tests.blood`, `dedup_tests.blood`,
  `concurrency_tests.blood`, `shutdown_tests.blood` — tests covering CLI parsing, config
  validation, diagnostics and source locations, matching, signatures, payload parsing, shell
  execution, telemetry environment settings, Quadlet naming/execution, delivery deduplication,
  concurrency groups, graceful shutdown tracking/signals, and the HTTP handler through in-memory
  calls.

## Notes and limits

- Signature verification uses `X-Hub-Signature-256` only (legacy SHA-1 signatures are refused).
- Delivery deduplication is at most once per `X-GitHub-Delivery` id, backed by a SQLite file
  beside the config; ids expire after 30 days and deliveries without an id are not tracked.
- Commands sharing a `concurrency` group serialize on an in-process lock; a command waiting for
  its group occupies its delivery worker until the group is free, and the wait is not bounded by
  `timeout_secs`.
- Repository scoping relies on the payload `repository.full_name`; deliveries without it match no
  repository section.
- The listener is HTTP-only. The HTTP reactor runs on one thread while command execution is
  offloaded to a bounded worker pool, so long-running commands do not block other deliveries.
  Commands within one delivery still run sequentially in configuration order.
- `server.cwd` and command `cwd` are passed to the child process as given; relative paths
  depend on where `hookd` was started.
