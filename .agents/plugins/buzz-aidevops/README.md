<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# aidevops plugin for Buzz Desktop

Part of t18883. The plugin adds:

- **Settings → aidevops**: a card showing `aidevops buzz status` for this
  computer (phase 0).
- **An aidevops agent type** (phase 1, GH#37233): Buzz agents that run aidevops
  OpenCode agents on this computer, each in its own linked worktree of a
  registered project, using your normal OpenCode models and logins.

It needs Buzz Desktop 1.0 or later (tested on 1.0.0), or a 0.7.0 desktop
preview. Buzz 0.5.x has no plugin support.

## Install (owner action)

1. Buzz Desktop → **Settings → Plugins → Manage plugins → Add**.
2. Under "Add from folder", choose **Browse** and pick this folder. Use Browse
   rather than drag and drop: a dropped folder is copied and can't be reloaded.
   In the file picker, press **Cmd+Shift+G**, paste the folder path, press
   Return, then select the folder itself (not a file inside it).
3. Review the host access (see below) and select **Install plugin**.
4. Open **Settings → aidevops** to see the card.

Folder paths:

| Source | Path |
|--------|------|
| Installed by `aidevops update` / `setup.sh` (stable) | `~/.aidevops/plugins/buzz-aidevops` |
| aidevops repo checkout | `<repo>/.agents/plugins/buzz-aidevops` |

Use the stable path. It is a real folder (not a symlink) that `aidevops update`
refreshes in place. Do not add the plugin from `~/.aidevops/agents/plugins/...`: that
path resolves into a versioned runtime bundle, and Buzz saves the versioned
path, so later updates never reach it. After an update that adds host access,
Buzz asks you to review it again.

**One-time migration** if you installed from the old path: open **Settings →
Plugins → Manage plugins → aidevops**, choose **⋯ → remove**, then **Add** and
choose `~/.aidevops/plugins/buzz-aidevops` (in the macOS folder picker, press
⌘⇧G and paste the path). Buzz has no control to change an installed plugin's
source folder: its **Update** button appears only after the saved folder
changes, and adding the plugin again without removing it fails with "Already
installed".

## Updating

The Settings → aidevops card shows the loaded plugin version. After
`aidevops update` deploys a newer version, refresh the card to see its update
notice. Open **Settings → Plugins → Manage plugins → aidevops**, press
**Update**, and review the requested access. A copy installed before this
notice existed cannot show it: update it manually once this way, and later
versions will announce themselves. Buzz checks the folder for changes
only while that plugin's detail panel is open and visible; it does not update
the loaded plugin automatically. Bump `PLUGIN_VERSION` in `plugin.js` when
changing plugin files, not for unchanged deployments.

## Create an aidevops agent

1. **Agents → New agent**, choose the **aidevops** type.
2. Name it after the aidevops agent and this computer, such as
   `aidevops-marcus-macbook-pro-01` or `build-plus-marcus-macbook-pro-01`. The
   canonical names are lowercase (`<agent>-<lowercased LocalHostName>`), matching
   the per-computer names `aidevops` uses for Buzz 0.5 agents; desktop launch
   matches member names case-insensitively when one canonical agent matches.
   Each Mac needs a distinct `LocalHostName`
   (`scutil --get LocalHostName`); see
   `.agents/reference/team-interface-buzz-provisioning.md`.
3. **Project folder** is prefilled with `~/Git/aidevops` for the aidevops main
   agents, including drafts another agent requests. Empty means the aidevops
   repository registered in `repos.json` on this computer. For an
   agent that works on one project, set that project's folder in your Git
   folder. It must be a repository registered with aidevops (`repos.json`): a
   full path, or one starting with `~/`. The agent works in its own linked worktree
   (`<repo>-buzz-<computer>-<agent>` in the aidevops worktree folder), never in
   the folder itself.
4. Leave **aidevops agent** empty to use the Buzz agent's name, or enter the
   per-computer name when the Buzz agent has a different one (for example a
   test agent named `aidevops-test`). A name that is not an aidevops agent, or
   was made for another computer, is refused.

   To change these later, open **Agents**, choose the agent, and edit the fields
   on its **Identity** tab, then press **Save**. Buzz shows the plugin's settings
   there; the agent's own **Settings** tab only has Buzz's details.
5. Mention the agent, or DM it. In a one-to-one DM every message reaches the
   agent; in a channel or group DM every message needs the agent's @mention
   chip, including thread replies. Keep the `@agent` chip in a channel thread's
   reply box. An [upstream request](https://github.com/block/buzz-app/issues/2923)
   proposes relaxing this for threads. Only your own messages (or ones you
   attested) start a turn; Buzz enforces that before the plugin sees them.

How a turn runs:

- Buzz shows the turn as working as soon as the plugin picks it up, before any
  OpenCode process or session exists. A turn that must start a new process shows
  a "Starting aidevops" step.
- The first message starts `aidevops buzz acp` for that agent. On OpenCode V2
  most start-up work happens inside the first `session/new` (often 20 to 60
  seconds), so the first session open or resume on a new process may take up
  to 3 minutes. Later session requests on that process get 60 seconds. If
  opening the session times out, the plugin restarts the process once before
  reporting the failure (GH#43458). The process stops after 30 minutes without
  a turn and recycles between turns
  after 12 hours or when `aidevops update` activates a new runtime bundle. If
  the agent's worktree disappears while idle, the proxy detects the dead cwd
  before the next turn, stops the stale process, and the plugin transparently
  restarts `aidevops buzz acp` (pruning any stale missing Git worktree entry
  and recreating the locked agent home) and retries once.
- Each thread is one OpenCode session, or each channel with **One session per
  channel**.
- For "what version are you running?", agents should run `aidevops --version`
  (instant) or `aidevops status --quick` (offline, seconds). Plain
  `aidevops status` is the full report and can take over a minute on a large
  OpenCode database.
- Turns run one at a time per runtime without pre-empting a running turn (use
  **Stop** to cancel). Owner messages (`mention`/DM) run ahead of queued
  timer/Attention turns (`attention`/`plugin`) while keeping FIFO order among
  owner messages; identical pending timer turns for the same conversation
  coalesce instead of stacking, and queued timer turns run once the owner queue
  clears. When an owner message has to wait behind an active turn, the plugin
  posts one short queue-position reply in its thread.
- The agent replies with Buzz's `send` tool. If it only writes text, the plugin
  posts that text as its reply.
- To end a turn without a reply, the agent makes no `send` call and ends its
  written text with an empty `<buzz-reply></buzz-reply>` block. The plugin posts
  the last `<buzz-reply>` block instead of all the text, so an empty one posts
  nothing on a clean no-op turn. Use this for scheduled or Attention work whose
  expected result is no output, for example by stating it in the timer prompt.
  A non-empty block is still posted, declined-permission reports are still sent,
  and a silent turn whose tool calls hit a policy refusal (`BLOCKED:`) or all
  failed posts a concise owner-notifying notice once per failure signature
  (deduplicated across identical consecutive turns until a clean or answered
  turn occurs).
- Session-bus messages (`aidevops_sessions`) reach the agent on its next Buzz
  turn and never wake it. Its sends carry a `chat:` origin and never wake local
  sessions.
- **Explicit background handoff to Pulse**: only when you explicitly ask an
  agent to delegate work in the background, it either (a) creates a worker-ready
  issue via the normal aidevops wrappers and binds the thread with
  `aidevops buzz handoff bind`, or (b) starts an already-registered, enabled
  routine for that repository via `aidevops buzz handoff run-routine` (enforcing
  the routine's existing registry entry, approval gates, credentials, and
  single-run lock without adding free-form commands). Bindings are stored with
  mode `0600` under `~/.aidevops/.agent-workspace/state/buzz-issue-watches/`
  (7-day expiry). Outbox callbacks carry strictly factual state, exit status,
  duration, sanitized labels, GitHub URLs, or validated receipt paths — never
  comment bodies or report contents — and notify the owner on merge, close,
  blocker, or routine failure. Normal Buzz requests stay interactive and are
  never auto-converted into background issues or routines.
- **Stop** cancels the running turn.
- A turn may run for up to 30 minutes. The plugin then cancels it and replies
  that it was cancelled. If OpenCode has not ended the turn a minute later (for
  example a stalled model request), the plugin restarts that agent's
  `aidevops buzz acp` process, so later messages still run.
- Reads (`read`, `glob`, `list`) inside repositories registered in `repos.json`
  run without a prompt, except Git internals and credential files. Projects that
  store large binary media outside Git can declare up to five owner-owned,
  non-symlink directories under `buzz_media_roots` on that repository's entry in
  `~/.config/aidevops/repos.json` (never in `.aidevops.json`). Declared roots
  and the verified Buzz media download directory allow read-only `read`/`glob`/`list`;
  filing images into a declared root uses the audited helper
  `aidevops buzz media-store --source <file> --dest <relpath>` rather than
  widening general shell writes. Every other OpenCode permission prompt is
  declined, because nobody at the computer can approve it from Buzz and a chat
  reply is never an approval. The agent then replies with what it was blocked
  from, so a turn never ends silently. (Buzz's bundled harnesses allow instead.)
- **Opt-in cross-repo routing**: repositories stay read-only to other agents by
  default. To let a Buzz agent route turns into another registered repository's
  own isolated linked worktree, configure routing via the locked CLI in
  `~/.config/aidevops/repos.json` (never in `.aidevops.json`): run
  `aidevops repos buzz-cross-repo default on` to opt in all owner-maintained
  repositories (`role: "maintainer"`, active maintenance, non-`local_only`,
  non-`contributed`), or `aidevops repos buzz-cross-repo <owner/repo> on|off|unset`
  for per-repo overrides (`false` always beats the registry default). Optional
  `"buzz_channels": ["<channel-id>"]` maps a channel directly to a repo. Address
  a target explicitly with `repo:<owner/repo>` or `repo:<name>` (or post in its
  mapped channel), or name one cross-repo-enabled repository unambiguously in an
  owner message (plain name or `owner/repo` slug outside URLs, emails, and code
  spans). Explicit `repo:` selectors and channel mappings take precedence;
  dotted bare names (such as `example.us`) and repos with
  `"buzz_name_routing": false` still require `repo:`. Ambiguous matches ask you
  to specify `repo:<owner/repo>`, and non-opted-in repositories return a
  read-only refusal (and never route by bare name). Each agent keeps a
  bounded LRU pool of up to 4 warm per-repo ACP processes (evicting the
  least-recently-used idle process before starting a 5th).

## Set up a community

For the macOS preview, use its app-data directory and the same normalized host
slug used in your agent names (replace `my-mac-01`):

```bash
buzz-team-provision-helper.sh community plan --host-slug my-mac-01 \
  --app-data-dir "$HOME/Library/Application Support/xyz.block.buzz.desktop"
```

This prints a read-only plan of missing channels, agent drafts and `member_add`
requests from the base layout in
`.agents/configs/buzz-community-base.json`. Limits and the membership route:
`.agents/reference/team-interface-buzz-provisioning.md`.

## Host access

| Access | Purpose |
|--------|---------|
| Command `aidevops buzz status` | The Settings card; no shell, 5 s deadline, 16 KiB of output |
| Process `aidevops buzz acp` | One aidevops OpenCode ACP process per agent; the plugin appends `--member <name> --project <folder>` |
| MCP | Serves each agent's Buzz tools to its OpenCode process on a loopback address |
| Files | Reads a file an agent's Buzz tools send or upload (attachments, a proposed profile picture): absolute, `~/…`, or relative to its project folder |

Buzz refuses those tool calls with "This agent cannot read …" when the agent
type has no file reader. The agent's OpenCode process can already read the
same files, so this adds no reach beyond it. No network origins or agent hooks.
No Buzz key reaches the process: the
Buzz tools arrive over the loopback MCP server, and the plugin clears
`BUZZ_PRIVATE_KEY`, `BUZZ_AUTH_TAG` and `BUZZ_RELAY_URL` from its environment.

`aidevops` is found on the login-shell PATH, not pinned by `artifact`. The
`/usr/local/bin/aidevops` launcher re-executes the setup-deployed
`~/.aidevops/agents/aidevops.sh`, so a launcher hash would not cover the code
that runs, and it differs per install, so a shipped manifest can't carry it.

## Limits

- OpenCode registers MCP servers per folder, not per session, so an agent's
  sessions share one Buzz tools server and its turns run one at a time. OpenCode
  2.x names the session on each tool call (`ai.opencode/sessionID`); the plugin
  already routes by it when present (OpenCode upgrade: GH#35902).
- After an ACP process restart (idle stop, 12-hour rollover, runtime update,
  dead-cwd recovery, or pool eviction), the next turn reopens the
  conversation's saved OpenCode session via ACP `session/resume` or
  `session/load` with the new loopback MCP server when the agent, member, and
  project/worktree still match (falling back cleanly to `session/new` when the
  saved session is missing, expired, fails to load, or the project/member
  changed).
- Buzz 0.5 agents are unaffected: they keep using the runtime installed by
  `aidevops buzz` and the 0.5 agent store.
- **Do not run aidevops OpenCode agents via Buzz's built-in `buzz.acp` type**
  (introduced in Buzz Desktop 1.0.13): `buzz.acp` auto-allows OpenCode
  `session/request_permission` prompts during a turn and bypasses worktree
  binding, health rollovers, and policy-refusal notices. Always use the
  **aidevops** plugin agent type; `aidevops buzz doctor` emits a report-only
  warning when it detects a Buzz-launched `opencode acp` running outside the
  aidevops proxy.
- **Hold `minBuzzVersion` in `manifest.json`:** Buzz parses plugin manifests
  with `deny_unknown_fields`, so setting `minBuzzVersion` (added in Buzz
  1.0.13) breaks plugin loading on Buzz Desktop 1.0.11 and earlier. Keep
  feature-detecting host APIs (`ctx.host?.x?.()`) until the oldest supported
  Buzz Desktop release is 1.0.13 or later.

## Remove

Settings → Plugins → aidevops → Remove. aidevops agents stop with it. Their
worktrees stay in the aidevops worktree folder for normal worktree cleanup.

## Checks

- Manifest: `cargo run -q -p buzzodz-plugins -- --home <empty temp dir> plugin install <this folder>`
  in a buzz-app checkout.
- Module: `node --check plugin.js`.
- Launcher: send an ACP `initialize` and `session/new` to
  `aidevops buzz acp --member <name> --project <folder>` over stdio; stdout
  must carry only JSON-RPC lines, and closing stdin must end it with exit 0.
