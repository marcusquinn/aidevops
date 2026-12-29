---
description: OpenCode CLI integration and configuration
mode: subagent
tools:
  read: true
  write: true
  edit: true
  bash: true
  glob: true
  grep: true
  webfetch: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# OpenCode Integration

## Quick Reference

- **Primary Agent**: `aidevops` — full framework access
- **Subagents**: hostinger, hetzner, wordpress, seo, code-quality, browser-automation, etc.
- **Setup**: `cd ~/Git/aidevops && .agents/scripts/generate-opencode-agents.sh`
- **MCPs disabled globally** — enabled per-agent to save context tokens
- **Runtime profile**: isolated V2 (`opencode2`) follows stable `@opencode/cli` releases. Use `aidevops opencode-runtime rollback` to restore the previous V2 package. Global V1 is separate.

### Capturing and interacting with the TUI

`opencode-test-helper.sh tui-capture` snapshots the session database and captures
the render without changing the live database. For interaction, use an isolated
overlay with absolute worktree plugin paths; `--isolated-config` is required to
load a worktree plugin instead of a globally installed plugin:

```bash
.agents/scripts/opencode-test-helper.sh tui-capture --session "$SESSION_ID" \
  --out "$OUTPUT_FILE" --isolated-config --tui-config "$OVERLAY_FILE" \
  --click-text "Messages" --expect "Status: not yet delivered to the model"
```

The last rendered occurrence is clicked after the initial render. A missing
target fails the command; `--expect` checks the post-click output. Optionally
pass `--keys '\x1b'` to send unicode-escape encoded keys after the click and
capture the resulting output. Without `--click-text`, capture is unchanged.

| Purpose | Path |
|---------|------|
| Main config | `~/.config/opencode/opencode.json` |
| Agent files | `~/.config/opencode/agent/*.md` |
| Alternative config | `~/.opencode/` (some installations) |
| aidevops agents | `~/.aidevops/agents/` (after setup.sh) |
| Credentials | `~/.config/aidevops/credentials.sh` |

## Runtime profiles

OpenCode 1 and 2 have incompatible packages, binaries, plugin contracts, and
configuration schemas. Aidevops keeps those differences in
`.agents/configs/opencode-runtime-profiles.json`; shared plugin behavior remains
runtime-neutral.

When `AIDEVOPS_OPENCODE_PROFILE` is unset, setup uses the global `opencode`
binary's major version for its plugin registration: version 2 or newer uses
the V2 contract, while version 1, a missing binary, or an unreadable version
uses V1. An explicit profile overrides detection; the isolated `opencode2`
preview remains separate.

| Profile | CLI package | Binary | Plugin implementation | Config loader | Config keys |
|---------|-------------|--------|-----------------------|---------------|-------------|
| `v1` (rollback) | `opencode-ai` | `opencode` | `index.mjs` | `index.mjs` | `agent`, `plugin`, `permission`, `provider` |
| `v2` (default, isolated) | `@opencode/cli` | `opencode2` | `v2.mjs` | `v2-plugin/` | `agents`, `plugins`, `permissions`, `providers` |

Setup and update install both binaries by default. V1 keeps its existing config
and data paths; the `opencode2` shim uses private config, data, cache, state, and
temporary roots under `~/.aidevops/runtimes/opencode-v2/`. Its default server
port is `4097`, while an explicit `--port` always wins. This allows V1 and V2
sessions to run concurrently without sharing configuration or session databases.
Setup seeds `"port": 4097` into the isolated `service.json` when unset (upstream's
`49374` is in the macOS ephemeral range); explicit `service set port` is kept.
Upstream's V2 curl installer replaces a V1 installation; the managed side-by-side
setup above uses separately installed npm packages and the isolated shim, not
that installer.

Select V2 as the primary profile for setup and headless execution, opt out of
the preview companion installation, or explicitly roll back:

```bash
AIDEVOPS_OPENCODE_PROFILE=v2 ./setup.sh --non-interactive

# Keep a V1-only installation.
AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 ./setup.sh --non-interactive

# Retire V1 (persist via ~/.config/aidevops/settings.json: {"opencode":{"v1":"retired"}}).
AIDEVOPS_OPENCODE_V1=retired ./setup.sh --non-interactive

# Explicit rollback. This converts managed config back to V1 keys and restores
# the V1 plugin entry and ~/.local/bin/opencode shim without deleting user-defined
# agents, providers, or MCPs.
AIDEVOPS_OPENCODE_PROFILE=v1 ./setup.sh --non-interactive
```

With V1 retired (`AIDEVOPS_OPENCODE_V1=retired` or `settings.json` `opencode.v1="retired"`), `~/.local/bin/opencode` execs `~/.local/bin/opencode2` (marked `# aidevops-opencode-v1-retired-shim` so `opencode-runtime-profile.py installed` stays on isolated V2), `~/.local/bin/opencode1` wraps any existing V1 binary without reinstalling or prompting, V1 plugins/services/maintenance are skipped, and `aidevops opencode-runtime status` reports `v1: retired`. Roll back via `AIDEVOPS_OPENCODE_PROFILE=v1 ./setup.sh --non-interactive` or by removing the opt-in.

V2 rejects duplicate plugin IDs (`Duplicate plugin ID: aidevops`), so setup
registers the V2 plugin once through the config `plugins` entry and removes the
legacy managed `plugins/aidevops-v2` symlink. It falls back to the symlink only
when the config entry cannot be written. To check this, run
`opencode2 api GET /api/plugin`: it should list exactly one `aidevops` entry
with `status: active`.

V1 loads the framework guide through its config `instructions`. V2's upstream
migration guide says `instructions` requires no migration, but aidevops setup
also links `~/.aidevops/agents/AGENTS.md` to
`~/.aidevops/runtimes/opencode-v2/config/opencode/AGENTS.md`; a user-authored
file there is kept. The V2 background service serves every later session, so
the shim drops caller session identity, headless flags, and bundle pins before
any command without `--standalone`/`--server` (GH#32498). A TUI started from a
Tabby recovery marker directory opens that marker's project directory instead.
Plugin log lines `Session greeting skipped for <session>: <reason>` explain a
missing greeting. Compare a fresh V2 `instruction_state` → `core/instructions`
with the V1 system prompt, or [verify a running V2 session](harness-status.md).

V2 promotion requires all six gates below (retained for future major version
bumps). All six gates passed on `@opencode/cli` `2.4.6` (tracked in GH#35902),
so `.agents/configs/opencode-runtime-profiles.json` now sets `"default": "v2"`
via the isolated `opencode2` runtime (`~/.aidevops/runtimes/opencode-v2/`),
leaving global `opencode` on V1 (`1.19.6`) as an instant rollback (`export
AIDEVOPS_OPENCODE_PROFILE=v1` or running `opencode` directly).

| Gate | Check before promotion |
|------|------------------------|
| Plugin loaded and tools present | `AIDEVOPS_OPENCODE_PROFILE=v2 .agents/scripts/opencode-pin-canary.sh canary latest` (plugin health marker and aidevops tools); inspect the native tool diff. |
| Security hooks | `node --test .agents/plugins/opencode-aidevops/tests/test-permission-broker.mjs` and manually deny an unsafe edit in a V2 session. |
| Lifecycle cleanup | Manually start then exit a standalone V2 session and verify the event subscription and MCP connections close without residual processes. |
| OAuth/MCP | Manually check a V2 OAuth-backed model and connect/disconnect one configured MCP server using the isolated profile. |
| Headless execution | The `OpenCode Pin Canary` workflow runs isolated baseline/candidate probes for both profiles; inspect the V2 artifact and result. |
| V1 rollback | `bash .agents/scripts/tests/test-opencode-runtime-profile.sh` then `AIDEVOPS_OPENCODE_PROFILE=v1 ./setup.sh --non-interactive` on an isolated installation and confirm V1 config and plugin are restored. |

### Stable updates and rollback

Interactive and headless V2 follow stable npm `latest`. The Linux canary is diagnostic. See [updates, staging and offline rollback](../../reference/auto-update.md#opencode-2-stable-channel).

On 2.6+ setup seeds `experimental.subagent_join: true` in isolated JSON unless already set or `codemode_wait` is enabled. Set the flag manually for user-managed JSONC. Join affects [completion](../../reference/agent-routing.md#interactive-subagent-progress), not routing, permissions, effort or parent acceptance.

V2 parity for V1's `experimental.text.complete` and `experimental.compaction.autocontinue`
hooks is implemented in `v2.mjs` and `v2-compaction-loop-guard.mjs` (GH#35902):

- **Text completion & steering (`textCompletionHook: true`)**: V2's event log is append-only, so `session.text.ended` feeds TTSR completion observation (`textCompleteHook`) and session continuation steering (`continuationGuard.completeText`) without mutating persisted assistant text. Queued steering and V2 TTSR corrections are delivered as V2 `{ role: "user", content }` messages in `session.hook("context")`.
- **Compaction loop guard**: `session.compaction.delta` is scanned live for repetition loops. Interactive runs interrupt via `ctx.session.interrupt()`, notify via the V2 TUI toast bridge, rerun via `ctx.session.compact()`, and resume automatic compactions via `ctx.session.synthetic({ resume: true })`. Headless runs avoid interrupting the worker and instead collapse repeated `<conversation-checkpoint>` `<summary>` runs in `session.hook("context")` / `session.hook("compaction")`.
- **Compaction auto-continue (`compactionAutocontinue: true`)**: OpenCode 2's `SessionRunner` runs automatic compaction strictly pre-step and never injects a synthetic post-compaction prompt after a completed child turn, eliminating the V1 GH#28017 completed-child resume defect structurally. For plugin-initiated compaction-loop reruns, `compaction-lifecycle.mjs` gates `ctx.session.synthetic({ resume: true })` with the same fail-closed child-completion check (`ctx.session.get` + `ctx.session.context` + `session.step.ended`).

The "via aidevops" Anthropic 4.x picker entries were OpenCode 1 config-hook
injections, not a separate OAuth transport; its native Anthropic models still
use the pool auth hook. OpenCode 2 uses its own provider-request auth adapter,
and does not call the OpenCode 1 picker config hook. The OpenCode 1 request-time
budget (240K for all models, 180K target for Haiku 4.5, ~200K for Opus 4.7)
is independent of the V2 policy below. OpenCode 2.4.6 uses the smaller of
input and context (or the only available limit), minus `compaction.buffer`.
The plugin uses `model.transform` (`catalog.transform` on older hosts) to
edit picker metadata. It cannot distinguish native from explicit user limits.
The V2 policy deliberately caps larger
input limits instead, without changing the compaction mechanism. Do not claim
the V1 per-family targets apply to V2. If the launcher is not on `PATH`, use the
managed
`~/.local/bin/opencode2` shim; invoking the raw binary under
`~/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/` bypasses its
private config/data/auth isolation.

### Language servers (LSP)

OpenCode 2 accepts and preserves `lsp` configuration, but does not run
language servers, expose LSP tools, or produce LSP diagnostics; its sidebar
has no LSP panel. Upstream directs users to the project's lint, typecheck, or
compiler commands instead (V2 migration guide, `migrate-v1.mdx`). Aidevops
follows the same rule on every runtime (`reference/ci-gate-policy.md`), and
headless profiles already set `lsp: false`. OpenCode 1 still supports
language servers, but framework verification never depends on them.

### Maintaining agent parity

The canonical main-agent roster is `.agents/subagent-index.toon` and its root
`.agents/<source>.md` files. V1 uses the generated agent configuration and its
config hook; V2's `v2-agent-profiles.mjs` registers those same sources with the
native `agent.transform` SDK, makes Build+ the default and removes built-in
Build only when the canonical Build+ source loads. Operator-supplied profiles
with the same name take precedence. Explicit `tools: ... false` source rules
become V2 deny rules; unrecognised tool syntax fails closed rather than quietly
granting access. Neither adapter should register every leaf as a primary agent.

Build+ is the sole visible managed coordinator by default. OpenCode still
registers specialist workers as `mode: primary` with `hidden: true`: `run
--agent SEO` must not fall back to Build+. V1 retains its subagent-only
exceptions (notably `aidevops.md`). Personal profiles and host controls are
separate. Visibility never changes permissions.

For the expanded selector across restarts and `aidevops update` (including V2's
non-shell service), run `settings-helper.sh set runtime.opencode.specialist_visibility show`
(`hide` to revert), then restart OpenCode (`opencode2 service restart` on V2) and
regenerate V1 config if used (`AIDEVOPS_SPECIALIST_VISIBILITY` overrides `settings.json`;
`subagent-index-helper.sh profiles TERM` searches profiles). Run
`aidevops opencode-runtime migrate-display --dry-run` to preview/migrate allowlisted
V1 display preferences (theme, diffs, Tabby `"tabs": {"mode": "off"}`) into V2 `cli.json`.

When adding, renaming, or modifying a primary agent, update the root source and
index, confirm V1's generated profile, run `node --test .agents/plugins/opencode-aidevops/tests/test-v2-agent-profiles.mjs`
and the V1 agent generator checks, then restart each runtime to verify selectors
and the resolved Build+ prompt (do not infer V2 parity from built-in Build).

### V2 240K local compaction target

V2 targets 240,000 tokens of usable input on models with larger windows by
default (GH#32807; it was opt-in before). To keep native limits, merge this into
`~/.config/aidevops/settings.json` (do not replace other settings):

```json
{
  "runtime": {
    "opencode": { "v2_compaction_target": false }
  }
}
```

Managed isolated V2 setup seeds `compaction.buffer: 32000` when no buffer
or legacy reserve exists (GH#42812). OpenCode 2.4.6 otherwise reserves 15%
(at least 16K on large windows). GPT-6.3 Astra's 272K input then gives
240K rather than 231.2K. Larger models such as GPT-6.2 Sol are capped at
272K input, the upper edge of OpenAI's short-context tier. This is a
compaction trigger, not a per-request billing guarantee. The buffer applies
profile-wide, including on shorter models. xAI Grok uses 222K input for a 190K
threshold below xAI's 200K long-context price band (GH#34538). Catalogue
entries that advertise output equal to the whole window (Grok 4.5+, Kimi K3)
are measured against a 32K request output rather than skipped. The model's
context, output, name, and variants stay native. Models
whose smaller native input or physical context already triggers earlier are not
expanded. This is an explicit policy override: it also caps any larger
user-supplied model input limit, because V2's catalogue transform does not expose
the limit's provenance. Set `v2_compaction_target` to `false` to restore native
limits; any value other than `240000` opts out.
Opting out stops the model caps but does not delete an existing host buffer.
Remove that setting separately to return to the host default. The plugin reads
fixed buffers from `OPENCODE_CONFIG` (JSON); for other profiles or project
overrides, match `runtime.opencode.v2_compaction_buffer` to the host's fixed
integer buffer. Percentage buffers do not give a uniform trigger. The option
does not take effect when the host has disabled
automatic compaction. Test the resolved model and threshold before relying on
it for expensive long-context work.

OpenCode V1 and V2 share the single `.lock.d`-locked aidevops OAuth pool
(`~/.aidevops/oauth-pool.json`, GH#42570) so V1, V2, and `oauth-pool-remote-sync`
coordinate token refreshes without racing on duplicate refresh tokens. During
`aidevops update` / `setup.sh`, any legacy preview pool at
`~/.aidevops/runtimes/opencode-v2/auth/oauth-pool.json` is automatically merged
under `.lock.d` (newest healthy expiry wins per account) and archived to
`oauth-pool.json.migrated`. Static V1 API keys (`type: "api"` in
`~/.local/share/opencode/auth.json`) are also migrated automatically into a
running loopback V2 service during `aidevops update` (opt out with
`AIDEVOPS_OPENCODE_V2_AUTO_MIGRATE_API_KEYS=0`), or run manually on demand:

```bash
aidevops opencode-runtime status
aidevops opencode-runtime migrate-credentials --dry-run
aidevops opencode-runtime migrate-credentials --provider openrouter
```

`migrate-credentials` submits API keys in-process via `POST /api/integration/{id}/connect/key`
without copying V1 OpenCode `auth.json` OAuth tokens or printing secret values.
Custom V1 `provider` config blocks are listed separately because V2 uses
`providers` with `package` and `settings.baseURL`.

To import active V1 session history (default and per-project V1 SQLite databases)
into the isolated V2 database without modifying V1 databases or unpacking sealed
`opencode-archive*.db` segments:

```bash
# Inspect pending V1 sessions with per-category counts
aidevops opencode-runtime migrate-history --dry-run

# Alternative import modes (choose one or combine flags):
aidevops opencode-runtime migrate-history --interactive-only
aidevops opencode-runtime migrate-history --since 2026-11-01 --exclude-title 'Pulse:*' --archive-automated
aidevops opencode-runtime migrate-history --session ses_abc123
aidevops opencode-runtime migrate-history --archive-automated
```

`migrate-history` creates a verified SQLite backup of the V2 database before
importing, preserves parent-before-child session ordering, reports per-category
counts (`interactive`, `headless-ledger`, `skill-eval`, `agent-workspace`,
`scratch-dir`, `headless-run`) in `--dry-run`, and persists a resumable state
file so reruns only import new V1 sessions (filtered-out sessions are never
recorded in `imported_ids` unless pulled in as an ancestor of a selected child,
and can be imported later via `--session`). Sealed monthly archive
segments remain read-only and searchable via `session_text_search.py`.

### OpenCode Mobile pairing & remote Desktop (V2 only)

OpenCode Mobile (Android/iOS) and remote OpenCode V2 Desktop clients connect
only to the isolated V2 background service (`opencode2`), not the V1 managed
service (`aidevops opencode service`). Complete `migrate-credentials` and
`migrate-history` before binding off loopback; `opencode2 service set` stops
the running service and interrupts live sessions.

- **Mobile pairing (`opencode2 pair`)**: use `--remote` for an OpenTunnel HTTPS
  URL, or bind `0.0.0.0` with host firewall rules (or the mesh IP directly) and
  pair with `opencode2 pair --url http://<mesh-ip>:<port>`. On Android with
  NetBird, set Private DNS to **Automatic** (or **Off** on older clients; only
  provider-hostname strict mode breaks NetBird) and reconnect the VPN.
- **Desktop on another machine**: connect to `http://<mesh-ip>:<port>` with
  HTTP Basic auth (`opencode` + `.password` read locally from
  `~/.aidevops/runtimes/opencode-v2/state/opencode/service.json`; never paste
  into chat). Full walkthrough (mesh ACLs, version skew, LAN firewall timeouts,
  and stray raw-binary recovery): `tools/opencode/opencode-v2-remote.md`.
- **Host firewall (`0.0.0.0` mesh binds)**: preview and apply opt-in loopback +
  mesh-only rules with `aidevops opencode-runtime firewall enable|status|disable --dry-run`
  (`sudo` required to apply; macOS `pf` fenced anchor / Linux `nftables` or `ufw`).
- **Reboot recovery**: `aidevops opencode-runtime reboot-trigger enable|status|disable`
  (`--dry-run`, `--now`) installs a one-shot login trigger (`anomalyco/opencode#65544`).

For pooled Anthropic and OpenAI OAuth auth, enroll into the shared aidevops pool
(set `AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE` only when intentionally isolating a
separate sandbox pool; never copy one pool file into a second live pool):

```bash
"$HOME/.aidevops/agents/scripts/oauth-pool-helper.sh" add anthropic
AIDEVOPS_OPENAI_ADD_MODE=callback \
  "$HOME/.aidevops/agents/scripts/oauth-pool-helper.sh" add openai
"$HOME/.aidevops/agents/scripts/oauth-pool-helper.sh" status all
```

When `opencode` itself is version 2 or later, OpenAI pool enrollment automatically
selects callback mode. With V1 `opencode`, the default device flow invokes
`opencode providers login` and reads V1's auth file. The explicit
`AIDEVOPS_OPENAI_ADD_MODE=callback` above is therefore still required when enrolling
into the V2 companion pool from a V1 host: it avoids importing V1 credentials.
Restart
the managed `~/.local/bin/opencode2` launcher after adding accounts. V2's
`auth login` and `auth list` refer to its separate native integration credentials,
not aidevops pool enrollment: the V2 adapter currently registers request hooks
for Anthropic and OpenAI, not a pool login method. Google and Cursor pool
accounts are not consumed by that adapter; qualify their native V2 integrations
independently before advertising subscription-based auth. The
aidevops OAuth callback server serializes concurrent interactive login flows on
its shared loopback port, while each OAuth pool locks token refresh and rotation
writes. Normal authenticated sessions may run concurrently. Editing sessions
must still use separate linked Git worktrees.

## Authentication

See `tools/opencode/opencode-anthropic-auth.md` for full auth setup (OAuth pool, API key, version-specific notes).

> Do NOT add `opencode-anthropic-auth` to `opencode.json` plugins — double-loading causes a TypeError.

## Agent Architecture

| Agent | Description | MCPs Enabled |
|-------|-------------|--------------|
| `aidevops` | Full framework (primary) | context7 |
| `hostinger` | Hosting, WordPress, DNS | hostinger-api |
| `hetzner` | Cloud infrastructure | hetzner-* (4 accounts) |
| `wordpress` | Local dev, MainWP | localwp, context7 |
| `seo` | Search Console, Ahrefs | gsc, ahrefs |
| `code-quality` | Quality scanning + learning loop | context7 |
| `browser-automation` | Testing, scraping | chrome-devtools, context7 |
| `git-platforms` | GitHub, GitLab, Gitea | context7 |
| `dns-providers` | DNS management | hostinger-api (DNS) |
| `agent-review` | Session analysis, improvements | (read/write only) |

## Configuration

MCPs defined `enabled: false` globally; each subagent enables its own tools. Agent markdown format (`~/.config/opencode/agent/*.md`):

```markdown
---
description: Short description
mode: subagent
temperature: 0.1
tools:
  bash: true
  mcp-name_*: true
---
```

V1 `opencode.json` pattern: `"mcp": { "name": { ..., "enabled": false } }` + `"agent": { "name": { "tools": { "name_*": true } } }`.

V2 uses `"mcp": { "servers": { "name": { ..., "disabled": true } } }`,
`"agents"`, ordered `"permissions"`, and the V2 plugin's MCP/tool transforms.
V2 has no global tool switch, so `v2-on-demand-mcp-agents.mjs` appends
`aidevops_mcp` and on-demand MCP tool denies to every agent, then registers each
registry activation agent from its source with the source's tool restrictions
and only its own MCP re-allowed (rules are last-match-wins). Verify with
`node --test .agents/plugins/opencode-aidevops/tests/test-v2-on-demand-mcp-agents.mjs`.

## Usage

**Tab**: cycle agents. **@agent-name**: invoke subagent (one per message).

### Navigating Long Sessions

Use `/timeline` or `<leader>g` to open **Jump to message**, choose a prompt, and scroll the transcript to it. The aidevops **Prompts** sidebar section in OpenCode 1.x and V2 makes this discoverable: up to eight recent user prompts appear newest first, with long text truncated. Click a row or the collapsed count to open the same native dialog; click the heading to collapse/expand. Synthetic/ignored text and messages without user text are excluded. Set `AIDEVOPS_TUI_PROMPTS=false` before starting OpenCode to hide just this section.

Optional navigation bindings in `tui.json` are `messages_last_user`, `messages_previous`, and `messages_next` (V1), or `session.message.user.previous` and `session.message.user.next` (V2). These are unbound by default; aidevops does not change user keybinds. Restart the TUI after changing bindings, environment settings, or plugins.

### Messages between sessions

Live OpenCode 1.x and V2 sessions on this machine can list each other and exchange short messages through the `aidevops_sessions` tool and `aidevops sessions` in a shell. A **Messages** sidebar section under **Prompts** shows the session's latest 6 messages: `←` received, `→` sent, `•` not yet delivered. Click a row to read the full message in a dialog. It is hidden when there is no traffic; set `AIDEVOPS_TUI_MESSAGES=false` to turn it off. In OpenCode 1.x each arrival also shows a toast; V2 server-plugin notices (local-only blocks, provider denials, stale-bundle updates, routing exhaustion, and overload retries) bridge to the V2 TUI toast API (`v2-plugin/tui.mjs`, disable with `AIDEVOPS_TUI_TOASTS=false`). Details: `reference/session-bus.md`.

### Workflow Order

| Phase | Agents | Execution |
|-------|--------|-----------|
| 1. Plan/Research | @context7-mcp-setup, @seo, @browser-automation | Parallel |
| 2. Infrastructure | @dns-providers → @hetzner → @hostinger | Sequential |
| 3. Development | @wordpress, @git-platforms, @crawl4ai-usage | Parallel |
| 4. Quality | @code-standards → @agent-review | Sequential (always last) |

### End-of-Session (MANDATORY)

1. **@code-standards** — fix quality issues
2. **@agent-review** — analyze session, suggest improvements, optionally create PR

`@agent-review` has restricted bash — only `git *` and `gh pr *` commands allowed.

## CLI Testing

TUI requires restart for config changes. Use CLI for quick iteration:

```bash
opencode run "List your available tools" --agent SEO
opencode run "Quick test" --agent Build+ --model anthropic/claude-sonnet-5-5

# Isolated V2 preview
opencode2 run "List your available tools" --agent SEO

# Persistent server (keeps MCPs warm)
opencode serve --port 4096                                             # Terminal 1
opencode run --attach http://localhost:4096 "Test query" --agent SEO  # Terminal 2

# Helper shortcuts
~/.aidevops/agents/scripts/opencode-test-helper.sh test-mcp dataforseo SEO
~/.aidevops/agents/scripts/opencode-test-helper.sh list-tools Build+
~/.aidevops/agents/scripts/opencode-test-helper.sh serve 4096
```

**Adding a new MCP:** Edit `opencode.json` → test with CLI → fix errors → restart TUI → update `generate-opencode-agents.sh`.

## MCP Server Configuration

Credentials in `~/.config/aidevops/credentials.sh`:

```bash
export HOSTINGER_API_TOKEN="your-token"
export HCLOUD_TOKEN_PROJECT="your-token"   # Hetzner per-account
# GSC: service account JSON at ~/.config/aidevops/gsc-credentials.json
```

**MCP env var limitation:** OpenCode `environment` blocks do NOT expand `${VAR}` — use bash wrapper:

```json
"ahrefs": {
  "type": "local",
  "command": ["/bin/bash", "-c", "API_KEY=$AHREFS_API_KEY /opt/homebrew/bin/npx -y @ahrefs/mcp@latest"]
}
```

## Troubleshooting

| Problem | Steps |
|---------|-------|
| MCPs not loading | Check `enabled` in opencode.json → verify env vars → test MCP command manually |
| Agent not found | Check file in `~/.config/opencode/agent/` → verify YAML frontmatter → restart |
| Tools not available | Check tools enabled in agent config → verify glob patterns → check MCP responding |

## Permission Model

Subagents do NOT inherit parent permission restrictions. Parent `write: false` does not apply to spawned subagents.

| Configuration | Actually Read-Only? |
|---------------|---------------------|
| `write: false, edit: false, task: true` | **NO** — subagents can write |
| `write: false, edit: false, bash: true` | **NO** — bash can write files |
| `write: false, edit: false, bash: false, task: false` | **YES** |

For true read-only: set both `bash: false` AND `task: false`.

```json
"@plan-plus": {
  "permission": { "edit": "deny", "write": "deny", "bash": "deny" },
  "tools": { "write": false, "edit": false, "bash": false, "task": false, "read": true, "glob": true, "grep": true, "webfetch": true }
}
```

## Parallel Sessions

See `workflows/session-manager.md` for session lifecycle, terminal tab spawning, and worktree integration.

```bash
opencode run "Task description" --agent Build+ --title "Task Name" &
opencode serve --port 4097
opencode run --attach http://localhost:4097 "Task" --agent Build+
~/.aidevops/agents/scripts/worktree-helper.sh add feature/parallel-task
```

**Docs**: [Agents](https://opencode.ai/docs/agents) · [MCP Servers](https://opencode.ai/docs/mcp-servers/)
