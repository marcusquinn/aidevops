---
description: Chat agent — an AI team member in Nextcloud Talk (@mention it in a channel) backed by one persistent OpenCode session per channel, with sandboxed file access, launchd persistence, stall recovery and provisioned project channels
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: false
  grep: false
  webfetch: false
  task: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Chat Agent (AI team member in team chat)

<!-- AI-CONTEXT-START -->

## Quick Reference

| Item | Value |
|------|-------|
| Helper | `chat-agent-helper.sh [setup\|doctor\|install\|uninstall\|start\|stop\|restart\|status\|rooms\|migrate-sessions\|attach\|reconcile\|post\|logs\|sandbox-profile] <profile>` |
| Daemon | `chat-agent-bridge.mjs` (Node ≥ 22, zero dependencies), wiring `chat-agent-*.mjs` modules: `context` (config, state, clients), `inbox` + `access` + `commands` (mentions, groups, `!status`/`!stop`/`!reset`/`!help`), `turns` + `prompt` (delivery), `watchdog` + `server` (stall and crash recovery), `rooms` (managed channels), `broker` (+ `-files`, `-issues`, `-data`: optional audience-scoped files, review-held issue filing and named read-only data queries), adapters `talk`, `push`, `opencode`; `post` is the handoff CLI |
| Config | `~/.config/aidevops/chat-agent/<profile>.json` (600). No secrets inside: it names aidevops secrets |
| State, logs | `~/.aidevops/.agent-workspace/chat-agent/<profile>/` (`state.json`, `rooms-index.json`, `logs/`, `transcripts/`) |
| launchd | `sh.aidevops.chat-agent-<profile>-server` (sandboxed `opencode2 serve` on V2) and `…-bridge` |
| Platforms | Nextcloud Talk (an ordinary user account, not a Talk bot). The bridge is split so other chat adapters can be added |
| Instant delivery | Nextcloud `notify_push` websocket; falls back to polling (20 s without push, 60 s safety poll with push) |

```bash
chat-agent-helper.sh setup team-ai        # writes a config template; edit it
aidevops secret set CHAT_AGENT_NC_USER    # the agent's Nextcloud login name
aidevops secret set CHAT_AGENT_NC_APP_PASSWORD
chat-agent-helper.sh doctor team-ai       # secrets, login, push, sandbox, paths
chat-agent-helper.sh install team-ai      # launchd: survives reboots and crashes
chat-agent-helper.sh status               # all profiles
```

In chat: `@Team AI <request>`. Also `@Team AI !status`, `!reset` (start a fresh session) and `!help`.

Setting up another instance or team: follow "New deployment checklist", "System prompt checklist" and, for live data, "Data adapters".

<!-- AI-CONTEXT-END -->

## Migrating an installed profile to OpenCode 2

The helper follows `opencode-runtime-profile.py selected`. With `v2`, it runs the managed `opencode2` shim, not Homebrew's legacy `opencode`. There is no automatic downgrade if the shim is missing. To pin one chat profile, set `opencode.runtime` to `"v2"` or, for rollback, `"v1"` in its JSON and reinstall both jobs.

1. Check that the configured agent and model are available in V2. Let active turns finish, then run `chat-agent-helper.sh uninstall team-ai` to stop both jobs without deleting state. Substitute the profile name throughout.
2. Before restarting the bridge, preview the import with `chat-agent-helper.sh migrate-sessions team-ai --dry-run`. Check the counts, then run `chat-agent-helper.sh migrate-sessions team-ai`. Resolve any import errors before accepting mentions: a missing session causes the bridge to start a new one. The importer preserves exact `ses_...` IDs, so leave `state.json` unchanged.
3. Review `sandbox.allowPaths`: remove legacy `~/.local/share/opencode` entries. The V2 sandbox denies that tree. If `protectRoots` covers `~/.aidevops/runtimes/opencode-v2`, explicitly allow the required existing subdirectories: `bin`, `runtime`, `config` (read-only), `data`, `state`, `cache` and `tmp` (writable). Do not allow the entire home directory.
4. Run `chat-agent-helper.sh install team-ai` to regenerate launchd PATH and restart both jobs. For subsequent changes see [Rolling upgrades](#rolling-upgrades).
5. Run `chat-agent-helper.sh doctor team-ai` and `chat-agent-helper.sh status team-ai`. Look for `v2.x` from authenticated `/api/info`, then send a test mention that checks prior context. Only explicit V1 selection uses `/global/health` and the old database.

By default, the helper includes descendant subagent sessions from `$XDG_DATA_HOME/opencode/opencode.db` (normally `~/.local/share/opencode/opencode.db`). Use `--source PATH` on both commands for another V1 database or `--no-children` to select only active channel sessions. With no saved sessions the helper does nothing.

Before importing, `migrate-history` backs up the existing V2 database under `~/.aidevops/runtimes/opencode-v2/data/opencode/aidevops-maintenance/backups/` and verifies the backup with `PRAGMA quick_check`. Keep it until live replies confirm continuity, then remove the migration backup if no longer needed.

The V2 import API does not copy V1 per-session `permission` rulesets. The watchdog (`ServerSupervisor.answerPending`) automatically handles permission and question prompts during active turns. Use `!reset` to start a fresh session with native V2 permissions instead of continuing the imported one.

V2 queues turns via `/api/session/{id}/prompt`. Its API has no per-turn system field, so the bridge prefixes the chat context to the user text. Treat that context as session-visible, not a security boundary. Keep secrets out of prompt files.

## Design

```text
Talk channel ──@mention──▶ notify_push websocket / poll ──▶ bridge ──queued turn──▶ OpenCode server (sandboxed)
     ▲                                                        │  one session per channel
     └──────────────── reply (Markdown, file links) ◀─────────┘  watchdog: stall → resume → re-run
```

- **The agent is a team member, not a bot.** It has its own Nextcloud user, so it can be @mentioned, added to channels, given file/calendar/task/contact shares, and its actions are attributable. Give each machine running it its own user (for example "Claudia", "Amelia"), so the name also shows which machine answered.
- **One OpenCode session per channel.** The session is the channel's long-running memory, and OpenCode auto-compaction keeps it bounded. Requests in different channels run in parallel, up to `maxConcurrent`; mentions in a busy channel queue and run as the next turn.
- **Incremental context, never re-sent.** The bridge records the last message ID it delivered to each session. A turn delivers every channel message since the previous turn, not only mentions, once, then names the mention(s) to answer. The first turn bootstraps with the channel history. A chunk over `chunkMaxChars` is written to `transcripts/` and the newest part is inlined with the file path. Compacted history is therefore never pasted again, and the agent always sees what was said before the latest mention.
- **Answers only on @mention.** Plain messages are context for the next turn. Direct (one-to-one) conversations count as mentions when `directMessages` is true.
- **Authorisation by group.** `allowGroups` lists the Nextcloud groups that may make requests, and other users get a polite refusal. The agent account usually cannot list group members, so membership comes from `users` (static map) or `roles` in the provisioner output. Finer rules (who may request client email, for example) belong in the system prompt file and the agent's guidance.
- **Headless and non-interactive.** The server runs with `AIDEVOPS_HEADLESS=1`. The question tool is denied (the agent states what it needs in its reply). Sessions are created with `opencode.permission` (default: allow all but `question`) and any pending permission request is approved once, so nothing hangs waiting for a human. The sandbox, not prompts, is the file boundary.
- **File links.** Make the system prompt require a clickable link for every file or folder a reply mentions, so readers go straight to what needs attention: `` - [Site plan.pdf](https://cloud.example.com/f/<fileid>) · `/local/sync/path/Site plan.pdf` ``. Talk renders the Markdown link; the local path serves people who work in Finder. Use `/f/<fileid>` links: they open for every user who already has access to the file, whereas path-based Files URLs differ between accounts because shares mount at different paths. A link grants no access by itself, so share the folders with the channel's groups (or keep the agent's work inside folders they already share). Give the agent a small lookup script (WebDAV `PROPFIND` with `<oc:fileid/>`, `Depth: 0`, one call for all paths) and tell it to run it just before replying; new files have IDs only after the sync client uploads them. `pathMap` maps the agent's Nextcloud folders to local sync paths, so files shared in a channel show both forms in the turn context.

### Reliability

| Failure | Handling |
|---------|----------|
| Reboot / crash | launchd `RunAtLoad` + `KeepAlive`. State is saved atomically; a room token is persisted the moment the room is created, so a crash never duplicates channels |
| Bridge restarted mid-turn | In-flight turns are in `state.json`; the new bridge resumes watching and posts the answer |
| OpenCode server down at turn start | Mentions are re-queued with backoff (30 s doubling to 10 min); after 3 failures the channel is told the agent is retrying |
| Server killed mid-turn | Watchdog sees the run end without a reply and resumes the session (continue where you left off, then reply), up to `maxResumes`, then re-runs from the queued mentions |
| Session stalls (no progress) | `stallMinutes` (12), `toolStallMinutes` (60, long tool runs such as renders), `retryStallMinutes` (45, provider retry). Abort → resume. A progress notice is posted after `progressNoticeMinutes` |
| Server unhealthy > `serverDownRestartSeconds` | Bridge kickstarts the server's launchd job |
| External volume not mounted after boot | `run-server` exits until every `sandbox.allowPaths` entry exists; launchd retries every 30 s |
| Push socket lost | Reconnects with backoff; the poll keeps mentions flowing |

### Sandbox (macOS)

`sandbox.enabled` wraps `opencode serve` (and so every tool it runs, including Blender or other CLIs) in `sandbox-exec`:

- `protectRoots`: trees where only `allowPaths` may be read or written (for example the whole Nextcloud sync root, with the project folders allowed).
- `denyWritePaths`: always read-only (`~/.ssh`, keychains, the deployed agents tree).
- Everything else follows the user's normal permissions, so tools, caches and the repo work unchanged.

- `denyPaths`: neither readable nor writable (credential stores, other sync roots, other repositories).
- `unsetEnv`: removed from the server's environment (`SSH_AUTH_SOCK`, `GH_TOKEN`): credentials that need no file read.
- Built in, emitted last so no `allowPaths` entry reopens them: the chat-agent config directory, `broker.keyFile` and `broker.files.localRoot` are always unreadable, and with a broker `stateDir` (whose `state.json` holds the roles and access map) is read-only. By default so are `~/.ssh`, `~/.gnupg`, gopass stores, `~/.config/gh` and aidevops secret files (`credentials.sh`, `mcp-env.sh`, `keys/`, `vault/`, `tenants/`), and keychain (`securityd`) lookups are denied, since they would return the `gh` token. A profile whose sessions deliberately run `aidevops secret`, `gh` or `ssh` sets `sandbox.allowCredentials: true`.

`chat-agent-helper.sh sandbox-profile <profile>` prints the generated profile; `doctor` compiles it. Seatbelt is a macOS mechanism. On Linux, run the server as a dedicated user with group-scoped folder access instead.

The sandbox is one boundary for every channel of a profile. When channel members see different folders, or the agent should file issues, keep the sync tree out of the sandbox and use the broker.

### Broker (audience-scoped files, review-held issues, named data queries)

`chat-agent-broker.mjs` runs inside the bridge, outside the sandbox, on `127.0.0.1:<broker.port>`. Each turn's system prompt carries a capability (`<turnId>.<hmac>`) that is valid only while that turn runs, so an old capability never works. The HMAC key is `~/.config/aidevops/chat-agent/<profile>.broker-key` (600), denied to the sandbox. Limit: every channel shares one `opencode serve`, whose session store a session can read, so during concurrent turns a deliberately misbehaving session could find another live turn's capability. Where that matters, run one profile per audience or `maxConcurrent: 1`.

- **Files** (`broker.files.localRoot`, the sync account's synced files root): `scope`, `files/list`, `files/find`, `files/read` (text; PDF via `pdftotext`, Word via `textutil`, Excel), `files/raw`, `files/link` (`/f/<fileid>`, needs `davUserEnv`/`davPasswordEnv` for the sync account). A path is readable only when it lies under an access root of **every** channel member. Members come from the channel's participants (groups expanded with `roles`); any guest, e-mail, federated or bot participant, an unknown user, or an access map older than `maxAccessAgeMinutes` (60) closes file access. Symlinks are resolved and re-checked.
- **Access map**: the `reconcile.command` provisioner prints `access: {"<user>": ["<path relative to the synced root>", …]}`, `""` meaning the whole tree. For a Cloudron-hosted Nextcloud, `chat-agent-nc-access.py --ssh <host> --app <app-id> --sync-user <uid> --exclude-user <agent-uid>` derives it read-only from `oc_mounts` (each user's home and share mount roots mapped onto the sync account's mount points) and prints `roles` from group membership.
- **Issues** (`broker.issues.repo`): `issues/search` and `issues/view` (only issues with `markerLabel`; `searchAll: true` widens search to every issue title), `POST issues` `{type, title, body, hold?}`. The bridge sets every label: `hold-for-review` (dispatch labels in `labels` are dropped), `origin:interactive`, `labels`, `typeLabels[type]`, and `requesterLabelPrefix` + the user ID of each person whose mention started the turn, then appends a footer naming them, the channel and the message. When every requester is in `maintainers` (Nextcloud user IDs) or `maintainerGroups`, the hold is replaced by `maintainerLabels` (default `["auto-dispatch"]`: a maintainer's confirmed issue is the decision to implement), unless the request sends `"hold": true`; `scope` reports `issues.held` for the turn. Requester identity comes from Talk, never from the model. At most `maxPerTurn` (3) per turn. Creation runs `gh-write-helper.sh issue create` with the bridge user's `gh` login and no self-assignment.
- **Data** (`broker.data.command`, an operator-owned adapter outside the repo, e.g. under `custom/scripts/`): `GET data` lists named queries, `GET data/run?name=&<param>=` runs one. The model never writes a query. `<command> describe` prints `{"queries": {"<name>": {"description", "visibility": "public"|"team", "groups": ["<Nextcloud group ID>"], "params": {"<p>": {"type": "string"|"int", "required", "default", "min", "max", "minLength", "maxLength", "pattern", "enum"}}}}}`; `<command> run <name>` reads the broker-validated params as JSON on stdin and prints JSON. `team` queries close when any participant is not a known account. Optional `groups` (e.g. finance figures) implies `team` and also requires every reader to be in at least one listed group, from the reconciled group roles; unknown or malformed membership fails closed. `GET scope` lists `data.queriesHere` for the current channel. Exit 3 is a user-facing input error (last stderr line); other failures return a generic 502. The adapter receives only `PATH`, `HOME`, `USER`, locale, `TMPDIR`, `SSH_AUTH_SOCK` and the variables in `broker.data.env` (list them in `secrets` too); `timeoutSeconds` (30, max 120), `maxBytes` (256 KiB). Every run is logged with query, params, requesters and channel. Keep the adapter read-only at its source as well: fixed SQL in a `READ ONLY` transaction, parameters bound as variables, public-visibility predicates copied from the application, and aggregates only for non-public data.

```json
"broker": {
  "port": 4321,
  "files": { "localRoot": "/Volumes/Data/Nextcloud/cloud.example.com", "davUserEnv": "EXAMPLE_NC_DAV_USER", "davPasswordEnv": "EXAMPLE_NC_DAV_APP_PASSWORD" },
  "issues": { "repo": "owner/repo", "labels": ["nextcloud-talk"], "markerLabel": "nextcloud-talk",
              "typeLabels": { "bug": "bug", "request": "enhancement" }, "requesterLabelPrefix": "talk:", "maintainers": ["alice"] },
  "data": { "command": ["/absolute/path/to/custom/scripts/example-chat-data.sh"], "env": ["EXAMPLE_DB_SSH_HOST"] }
}
```

Add the DAV secrets to `secrets`, put `localRoot` under `sandbox.protectRoots` (not `allowPaths`), and tell the agent in its system prompt to clarify a request and get the requester's confirmation before filing.

#### Data adapters

The adapter is the data boundary; the broker only decides who may see each query.

- **Least privilege at the source.** Databases: a read-only role or a `READ ONLY` transaction with a statement timeout. Provider APIs (payments, analytics, CRM): a dedicated read-only token with only the scopes the queries use, not the application's runtime token or a personal one. Prefer the provider's aggregate (metrics) endpoints when the token has that scope; otherwise list the records and aggregate inside the adapter.
- **Aggregates out, nothing personal.** Everything printed reaches the model and the channel, so output totals and counts per category only: never names, e-mail or billing addresses, invoice, order or customer identifiers.
- **Money.** Sum integer minor units and convert to major units last. Report per currency and never convert or add currencies together. Say in a `notes` field what totals include (tax, discounts, refunds, provider fees) so the agent can repeat it.
- **Bounded and partial.** Paginate with a page cap and a time budget below `timeoutSeconds`, and report `truncated`. Run independent sources concurrently. When one source fails, return the rest with `{"available": false, "reason": "…"}` for that section rather than failing the whole query, and print only a generic reason to stderr.
- **HTTP clients.** Send an explicit `User-Agent`: some API fronts reject default library agents.
- **Freshness.** Include a `readAt` timestamp and tell the agent to quote it.
- **Sensitive figures** (finance, HR) use `groups`. Before relying on it, exercise the deployed broker module with synthetic audiences (`DataDesk` and `userGroups` from `chat-agent-broker-data.mjs`, roles from the profile's `state.json`): an in-group reader must succeed, and a reader outside the groups or a guest must get a 403 with a reason.

## Setup (Nextcloud)

1. **Create the agent user** (admin): display name such as "Team AI", member of no privileged groups. Sign in once as it and create an app password (Settings → Security → Devices & sessions). Store both with `aidevops secret set`.
2. **Share what it needs** as that user's shares: project folders (edit), calendars and task lists (CalDAV), a shared address book (CardDAV). Notes app: set its `notesPath` to the shared notes folder (`PUT /apps/notes/api/v1/settings`). A folder that already contains shares cannot be re-shared (HTTP 403); files posted in channels the agent belongs to are shared with it automatically.
3. **Enable notify_push** for instant mentions (below). Without it the agent still works, polling every 20 s.
4. **Configure the profile** (`chat-agent-helper.sh setup <profile>`): `nextcloud.url`, secret names, `opencode.workdir` (the repo whose agents and guidance the sessions should use), `opencode.agent`, `opencode.model`, `opencode.variant` (reasoning effort, required for creative delegation; see below), `systemPromptFile` (role, scope, response style, authorisation rules, the file-link rule above), `allowGroups`, `pathMap`, `sandbox`.
5. `doctor`, then `install`. Add the agent user to channels; it answers @mentions there.

On a dedicated machine use launchd user agents with automatic login, or the jobs start only after someone logs in.

### New deployment checklist

One profile per Nextcloud instance, or per audience that needs a different boundary. Each profile needs its own `opencode.port` and `broker.port`; launchd labels and state directories follow the profile name.

1. **Choose the boundary.** One folder tree that every member of every channel may see: `sandbox` with `allowPaths`. Channels with different members, issue filing or live application data: keep the sync tree under `sandbox.protectRoots` and use the broker. Wider operator access (application data, the operator's `gh` login) reaches the agent only through named queries and broker-filed issues, never as credentials inside the sandbox.
2. **Agent user and groups** (Setup 1–3). Note the Nextcloud group IDs, which can differ from display names, for `allowGroups`, `maintainerGroups`, `--auto-join-group` and query `groups`. `chat-agent-nc-access.py … --dry-run` prints `roles`, so you can check them.
3. **Files** (broker): a sync-client account whose synced root becomes `broker.files.localRoot`, its DAV app password in `secrets`, and a `reconcile.command` that prints `access` and `roles`.
4. **Profile and secrets.** `opencode.workdir` is a clone of the repository whose guidance the sessions should follow. Store every secret with `aidevops secret set` and list it by name only.
5. **Issues**: `broker.issues.repo`, `labels`/`markerLabel` (for example `nextcloud-talk`), `requesterLabelPrefix` (for example `talk:`), `typeLabels`, and `maintainers` or `maintainerGroups`. Labels are created on first use. Everyone else's issues carry `hold-for-review`, so nothing is dispatched until a maintainer has clarified, confirmed, declined or asked for more.
6. **Data** (optional): an adapter under `custom/scripts/` (see "Data adapters"), its variables in both `secrets` and `broker.data.env`.
7. **System prompt** (below).
8. **Channels**: add the agent to channels, or use auto-join for group rooms (dry-run first).
9. `doctor`, `install`, then test live: a direct message, a group channel, and a channel with a guest (file and team-data access must close there). File one test issue, check its labels, then close it.
10. **Digest** (optional): a `run:custom/scripts/<name>.sh` routine on the owner host (see "Daily repository digest"). Post a preview to a direct message before pointing it at the team channel.

### System prompt checklist

`systemPromptFile` is the operator's policy. Each turn the bridge also adds the broker's capability description, so the file should cover the policy, not the API:

- Who the users are, what the agent helps with, and the reply style (short; Talk renders Markdown).
- For bugs and feature requests: search existing issues first, clarify, restate the request and get the requester's confirmation before filing, and explain that a maintainer reviews it before work starts.
- For each data query: what it covers, units and caveats, quoting `readAt`, and never estimating a figure the query did not return.
- When the broker refuses (403), repeat its reason and suggest a direct message or a channel with the right people. Never work around a refusal.
- The file-link rule, and what the agent cannot reach, so that it says so instead of guessing.

### Model, effort and profile-specific instructions

Merge these fields into the profile's existing `opencode` object. This is an
example, not a global default. Check the **profile server's** connected provider
and supported variants; an interactive client can have a different catalogue.

```json
{
  "model": "openai/gpt-6.3-astra",
  "variant": "high"
}
```

Keep `variant` separate from the model ID. If a creative task reports
`Creative parent model/effort unavailable`, check both fields on the parent
turn before changing file permissions. The specialist needs to inherit both.

For site-specific procedures, keep `systemPromptFile` and optionally merge
this example into `opencode.env`. `OPENCODE_CONFIG_CONTENT` is a JSON **string**.
Preserve any existing settings and instructions. Substitute a trusted,
operator-controlled file readable by the sandbox, not a channel upload.
This affects every room on that profile.

```json
{
  "OPENCODE_CONFIG_CONTENT": "{\"instructions\":[\"/absolute/path/to/chat-workflow.md\"]}"
}
```

For a managed profile, check `chat-agent-helper.sh status <profile>` and
allow the [rolling upgrade](#rolling-upgrades) to finish. For manual recovery
wait for active and queued work to finish. Restart only the affected roles:

- Model, effort or `systemPromptFile`: `chat-agent-helper.sh restart <profile> bridge`.
  The bridge sends the model and variant on each new or resumed prompt.
  Existing rooms pick them up on their next turn; do not use `!reset`.
- Server environment or sandbox: `chat-agent-helper.sh restart <profile> server`.
  If changing both roles, restart the server first and verify health before
  restarting the bridge.

Compare `chat-agent-helper.sh rooms <profile>` before and after. Verify the next
assistant turn's model and effort, not just the startup log. For native artwork,
follow the [Affinity Talk workflow](../../tools/design/affinity-setup.md#nextcloud-talk-working-copies):
a headless chat server does not make a desktop app headless.

### Provisioned channels (optional)

`reconcile.command` runs a provisioner every `reconcile.intervalMinutes` (and on `chat-agent-helper.sh reconcile`). It prints JSON:

```json
{
  "roles": {"alice": ["Directors"], "bob": ["Editor"]},
  "rooms": [{
    "key": "project-412879",
    "name": "Rose Cottage",
    "description": "Rose Cottage, St Martin",
    "participants": [{"type": "group", "id": "Directors"}, {"type": "group", "id": "Editor"}],
    "bots": ["Daily Digest"],
    "state": "active",
    "context": "Project folder: Client Projects/2. Open/Rose Cottage (local: …)"
  }]
}
```

The bridge creates a group channel per `key` (the agent becomes moderator), renames it when `name` changes, adds participants, enables the named Talk bots (the bot must be in state "enabled", not "no-setup": `occ talk:bot:state <id> 1`), and gives each session its `context`. `state: "archived"` makes the channel read-only. Nextcloud Talk archiving is per user, so it hides the channel only for the agent; also mark archived names (for example a ✓ prefix) so people can see the state. Channels are not created for keys that are already archived. Key on something stable, such as the Nextcloud file ID of a project folder, so renamed or moved folders keep their channel. `rooms-index.json` maps keys to tokens for other tools, for example posting each project's lines of a daily digest into its own channel.

### Auto-join group channels (optional)

So people can @mention the agent in channels an admin never added it to (Talk only offers room members), `chat-agent-nc-access.py` can add the agent itself: `--agent-user <agent-uid> --auto-join-group Team [--auto-join-group …] [--auto-join-exclude <room-token> …]` in `reconcile.command`. Each pass it runs `occ talk:room:add --user <agent-uid> <token>` for every group conversation (type 2) whose participants are all users in, or groups among, the listed groups. Rooms with guests, e-mail, federated or other participants, attached objects (files, shares), excluded tokens and one-to-one rooms are skipped. The JSON gains `joined: ["<token>", …]` (only new joins, so idempotent) and the bridge logs it. `--dry-run` prints the rooms it would join without adding anyone. Without these flags nothing changes. Verify with `chat-agent-helper.sh rooms <profile>`.

### notify_push on Cloudron

Cloudron's Nextcloud package ships the `notify_push` app but not its daemon, and its nginx config is generated. `cloudron-nextcloud-notify-push-heal.sh` runs the app's own static binary in a sidecar container on the `cloudron` network:

1. Per instance, create a Cloudron **App Proxy** (`io.cloudron.builtin.appproxy`) at a push subdomain (for example `cloud-push.example.com`) pointing at `http://127.0.0.1:<port>`, with SSO **off**. If Cloudflare proxies DNS, websocket upgrades must pass, or use DNS-only.
2. Copy the script to the server (for example `/root/nc-notify-push/`) and write `instances.conf`: `<app-container-id> <host-port> <https-push-origin>` per line.
3. Run it, then cron it (`*/10 * * * * root /root/nc-notify-push/nc-notify-push-heal.sh # aidevops: notify_push heal`). It installs/enables the app, recreates the sidecar when DB/Redis credentials, the binary or the IP change (Cloudron updates and restores do this), re-asserts `trusted_proxies`/`trusted_domains`, and registers the endpoint.
4. Verify: `occ notify_push:self-test`, then `chat-agent-helper.sh doctor <profile>` reports "notify_push websocket advertised". Capabilities show `notify_push` only to authenticated users.

The sidecar talks to the app container directly because Cloudron's nginx overwrites `X-Forwarded-For`, which fails notify_push's trusted-proxy check.

## Operations

```bash
chat-agent-helper.sh status [profile]            # processes, heartbeat, channels, in-flight, queued
chat-agent-helper.sh logs <profile> bridge 100   # or: server
chat-agent-helper.sh rooms <profile>             # channel → session map
chat-agent-helper.sh attach <profile> [token]    # open a channel's session in the OpenCode TUI
chat-agent-helper.sh restart <profile> [bridge|server]
chat-agent-helper.sh post <profile> "<channel name|token|key>" summary.md   # handoff into a channel
```

**Secret scope.** `run-bridge` resolves `secrets` and exports them to the bridge process only. A data adapter receives only the names in `broker.data.env`. The sandboxed `opencode serve` (the model) receives neither, only `opencode.env`, so never put a credential in `opencode.env`.

### Rolling upgrades

Managed macOS LaunchAgents using the stable installed helper check the validated
bundle and deployment stamp every 31 seconds. A bridge predating the monitor
reports `untracked`: **once**, when both in-flight and queued counts are zero,
restart that bridge. Its first check of a legacy server without a generation
receipt schedules one supervised server replacement. Do not reinstall jobs or
reset rooms on routine updates.

- Bridge modules, model, effort and prompt content affect the bridge. Sandbox
  and server environment affect the server. The shared launcher affects both.
  An unrelated version bump alone does nothing. Live V2 plugin reload gets
  first chance: only a stale post-update request receipt with changed plugin
  code requests a server fallback. Secret **values** are never fingerprinted;
  after rotating them, restart the bridge manually when idle.
- `pending:stable` waits for consistent inputs. `deferred:*` retries without
  interrupting turns, queued mentions, polls, submissions or reconciliation.
  During replacement the bridge stops admitting work; Talk retains incoming
  messages behind the saved cursor. The server goes first, with a new PID,
  matching launch inputs, listener ownership and authenticated health required
  before the bridge exits into launchd KeepAlive. No synthetic turn, compaction,
  replay or `!reset` is part of an upgrade.
- `current` means the roles match, **not** that a model request ran.
  `adapter: verified` requires a matching V2 version receipt for a mapped room
  after the latest plugin generation was observed, not a hash attestation.
  `pending` waits for ordinary activity; `unavailable` means telemetry cannot
  be read; `stale` reports a mismatch. Check `status` and the role logs for
  `failed:server` or `failed:bridge` (one automatic attempt per target), a stale
  process receipt or sustained deferral. Correct the cause before manual recovery.
- `manual:identity` protects account, endpoint, permission, store and runtime
  changes. Review the migration and preserve the old mapping before changing
  those inputs. A restart is not a permission migration. Never assume another
  transport or a manually started daemon is a managed launchd profile.

**Handoffs.** To continue work from a local OpenCode session in chat, have that session write a summary (done, in progress, next steps, key paths) and `post` it. The message appears in the channel under the agent's name; the channel's session receives it as context on its next turn (it never starts a turn itself). Mechanism: the bridge tags its own replies with a `chat-agent-bridge-` `referenceId` and leaves only those out of transcripts.

**Daily repository digest.** `repo-activity-digest.py --repo owner/repo` (repeatable), or `--org owner` for every non-archived repository of an organization or user, prints one read-only Markdown message (items shown as `repo#N` and merges counted per repository when several are covered) for the last `--hours` (24): what each person asked for, releases, merged PRs counted by `--group NAME=REGEX` or conventional type and by runner, and earlier chat-filed issues updated (`--marker-label`), with GitHub search links. Attribution rule: a person's activity is only the `origin:interactive` issues they created in the window (chat-filed ones credit the `--requester-prefix` label, e.g. `talk:alice`); worker PRs, merges, closes, assignments and comments are automation and never credited to a person, even when a person's account runs the worker. Items labelled `security`/`security-review` are left out. Pipe it into `post <profile> "<channel>" -` from a single-owner routine adapter (`reference/routines.md`); the channel's session then has it as context for follow-up questions. The agent must already be a member of that channel.

Moving to another machine: install aidevops, copy the profile config, set the secrets (prefer a new Nextcloud user for the new machine), `install`, then `uninstall` on the old machine. Sessions are per machine; on the new one each channel bootstraps from its history.

## Related

- `services/communications/nextcloud-talk.md`: Talk APIs, bots and webhooks
- `services/hosting/cloudron.md`: Cloudron apps and App Proxy
- `reference/secret-handling.md`: `aidevops secret`
