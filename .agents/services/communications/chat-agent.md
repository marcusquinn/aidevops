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
| Helper | `chat-agent-helper.sh [setup\|doctor\|install\|uninstall\|start\|stop\|restart\|status\|rooms\|attach\|reconcile\|post\|logs\|sandbox-profile] <profile>` |
| Daemon | `chat-agent-bridge.mjs` (Node ≥ 22, zero dependencies), wiring `chat-agent-*.mjs` modules: `context` (config, state, clients), `inbox` + `access` + `commands` (mentions, groups, `!status`/`!stop`/`!reset`/`!help`), `turns` + `prompt` (delivery), `watchdog` + `server` (stall and crash recovery), `rooms` (managed channels), `broker` (+ `-files`, `-issues`, `-data`: optional audience-scoped files, review-held issue filing and named read-only data queries), adapters `talk`, `push`, `opencode`; `post` is the handoff CLI |
| Config | `~/.config/aidevops/chat-agent/<profile>.json` (600). No secrets inside: it names aidevops secrets |
| State, logs | `~/.aidevops/.agent-workspace/chat-agent/<profile>/` (`state.json`, `rooms-index.json`, `logs/`, `transcripts/`) |
| launchd | `sh.aidevops.chat-agent-<profile>-server` (sandboxed `opencode serve`) and `…-bridge` |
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

<!-- AI-CONTEXT-END -->

## Design

```text
Talk channel ──@mention──▶ notify_push websocket / poll ──▶ bridge ──prompt_async──▶ opencode serve (sandboxed)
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

## Setup (Nextcloud)

1. **Create the agent user** (admin): display name such as "Team AI", member of no privileged groups. Sign in once as it and create an app password (Settings → Security → Devices & sessions). Store both with `aidevops secret set`.
2. **Share what it needs** as that user's shares: project folders (edit), calendars and task lists (CalDAV), a shared address book (CardDAV). Notes app: set its `notesPath` to the shared notes folder (`PUT /apps/notes/api/v1/settings`). A folder that already contains shares cannot be re-shared (HTTP 403); files posted in channels the agent belongs to are shared with it automatically.
3. **Enable notify_push** for instant mentions (below). Without it the agent still works, polling every 20 s.
4. **Configure the profile** (`chat-agent-helper.sh setup <profile>`): `nextcloud.url`, secret names, `opencode.workdir` (the repo whose agents and guidance the sessions should use), `opencode.agent`, `opencode.model`, `opencode.variant` (reasoning effort, required for creative delegation; see below), `systemPromptFile` (role, scope, response style, authorisation rules, the file-link rule above), `allowGroups`, `pathMap`, `sandbox`.
5. `doctor`, then `install`. Add the agent user to channels; it answers @mentions there.

On a dedicated machine use launchd user agents with automatic login, or the jobs start only after someone logs in.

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

For an installed profile, check `chat-agent-helper.sh status <profile>` and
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

**Handoffs.** To continue work from a local OpenCode session in chat, have that session write a summary (done, in progress, next steps, key paths) and `post` it. The message appears in the channel under the agent's name; the channel's session receives it as context on its next turn (it never starts a turn itself). Mechanism: the bridge tags its own replies with a `chat-agent-bridge-` `referenceId` and leaves only those out of transcripts.

**Daily repository digest.** `repo-activity-digest.py --repo owner/repo` (repeatable), or `--org owner` for every non-archived repository of an organization or user, prints one read-only Markdown message (items shown as `repo#N` and merges counted per repository when several are covered) for the last `--hours` (24): what each person asked for, releases, merged PRs counted by `--group NAME=REGEX` or conventional type and by runner, and earlier chat-filed issues updated (`--marker-label`), with GitHub search links. Attribution rule: a person's activity is only the `origin:interactive` issues they created in the window (chat-filed ones credit the `--requester-prefix` label, e.g. `talk:alice`); worker PRs, merges, closes, assignments and comments are automation and never credited to a person, even when a person's account runs the worker. Items labelled `security`/`security-review` are left out. Pipe it into `post <profile> "<channel>" -` from a single-owner routine adapter (`reference/routines.md`); the channel's session then has it as context for follow-up questions. The agent must already be a member of that channel.

Moving to another machine: install aidevops, copy the profile config, set the secrets (prefer a new Nextcloud user for the new machine), `install`, then `uninstall` on the old machine. Sessions are per machine; on the new one each channel bootstraps from its history.

## Related

- `services/communications/nextcloud-talk.md`: Talk APIs, bots and webhooks
- `services/hosting/cloudron.md`: Cloudron apps and App Proxy
- `reference/secret-handling.md`: `aidevops secret`
