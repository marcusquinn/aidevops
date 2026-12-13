<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Owner-reviewed Buzz team and runtime provisioning

The write-capable Buzz onboarding surface is deliberately separate from the
read-only `adapter.buzz` described in `team-interface-buzz.md`. It generates one
portable `buzz-team-snapshot` from the canonical aidevops roster. Fourteen
imported members use the full `aidevops-interactive-v1` OpenCode runtime while
Private AI uses the reviewed `buzz-agent`/`relay-mesh`/`auto` shared-compute
route. When the official LM Studio CLI reports a running local server and exactly
one loaded LLM, generation adds a separate `private-lm-studio-<host>` member using
the fail-closed `aidevops-lm-studio-v1` runtime. Buzz remains the ingress and
identity authority. Import the snapshot with Buzz Desktop's native
preview-and-confirm flow, or queue the same preview through the optional local
owner-review broker. The helper never confirms an import, reads Buzz credentials,
edits Buzz identity/team stores, downloads or loads a model, or calls a relay.

The earlier `aidevops-conversation-v1` runtime remains available as a read-only
diagnostic profile. Team snapshots do not select it.

Buzz Desktop 0.7+ (the `block/buzz-app` previews) has no custom-runtime store
for these snapshots to target. There, the `buzz-aidevops` plugin
(`.agents/plugins/buzz-aidevops/README.md`) adds an **aidevops** agent type: the
owner creates each agent with its per-computer `role-host` name and a registered
project, and the plugin starts `aidevops buzz acp --member NAME --project DIR`.
That launcher reuses the roster selection, linked worktree, remote-interactive
overlay and launcher below; Buzz's harness kit replaces the 0.5 owner-only
environment checks and reply publishing.

## Recommended virtual-assistant topology

Each VA server is one execution principal with its own local aidevops runtime,
workspace, memory, mailbox, forge account, app API accounts, and AI-provider
accounts. Its `role-host` members are specialist Buzz identities bound to that
server. Authorized people may ask those agents to work, but their request cannot
widen the permissions granted to the VA's server-local accounts or bypass normal
aidevops gates. The current runtime stays owner-only by default; multi-user
invocation requires a separate verified requester allowlist or policy broker,
never channel membership alone.

Buzz is the shared high-level interface, while private reasoning, tools,
credentials, and control state stay inside the VA runtime. Provider actions are
attributed to the VA account that performs them, with requester correlation kept
in private audit evidence. The origin forge remains authoritative, Buzz
repository records stay read-only, and implementation uses the VA's writable
linked worktree plus origin APIs. Adding a repo to a Buzz community does not retarget a running ACP process's
registered project root. Opt-in cross-repo routing uses `aidevops repos buzz-cross-repo`
to manage `buzz.cross_repo_default` (applies to maintained repos only) and
per-repo `"buzz_cross_repo"` overrides in `~/.config/aidevops/repos.json`
(optional `"buzz_channels"` mappings require editing `repos.json` directly)
so the Buzz Desktop plugin routes deterministic
`repo:<owner/repo>` selectors into a bounded per-repo ACP runtime pool (each
still pinned to its own linked worktree). Full operating guidance is in
`tools/ai-assistants/buzz-team-interface.md`.

For repository discovery, default to one Buzz community per verified forge owner
or organization. Reconcile approved canonical repositories from the owner-based
`~/Git` layout and explicit `repos.json` registrations before using the Buzz CLI
to announce repositories and create projects. Discovery is never bulk-publication
consent, and community creation remains an owner-reviewed operation. The mapping,
CLI sequence, access-channel requirement, and disclosure checks are defined in
`tools/ai-assistants/buzz-team-interface.md`.

## Generate and inspect

Several Macs can join one community. Before generating a snapshot for each Mac,
give it a distinct `LocalHostName` (System Settings > General > Sharing > Local
hostname, or `sudo scutil --set LocalHostName Marcus-MacBook-Pro-02`), then
check it with `scutil --get LocalHostName`. Identical hostnames would otherwise
produce clashing agent names; numbering (`-01`, `-02`) keeps mentions unambiguous.
If using `AIDEVOPS_BUZZ_HOST_SLUG` or `--host-slug`, use a distinct normalized
slug for each Mac instead: overrides take precedence over `LocalHostName`. The
interactive runtime must resolve the same slug as generation; set the environment
override for the runtime when generation used `--host-slug`.

Generate a mode-0600 snapshot in the user-facing Downloads folder:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh generate
```

The default path is `~/Downloads/aidevops.team.json`. Use `--output FILE` for a
different reviewed destination or `--stdout` for an explicit pipeline. Internal
`.agent-workspace` storage remains reserved for `submit`'s ephemeral broker file
and other headless/pipeline artifacts.

Generation resolves `.agents/scripts/team-interface-agent-roster.py`; the roster
remains the only discovery and stable-identity source. Current output contains
14 primary specialists and the framework guide, sorted by display name in the
**AI DevOps** team. Additions, removals, workload tiers, source references, and
source digests flow from canonical discovery rather than a duplicated provider
list. The optional LM Studio member is derived from the canonical Private AI
source without becoming a second roster entry.

Member names use lowercase dashed `role-host` identifiers so mentions reveal the
provisioning host. The host suffix is not proof of local or on-device execution;
Private AI uses shared compute. The separately named LM Studio member represents
local inference only when its runtime revalidates the loopback server and loaded
model. On macOS, generation normalizes the
system `LocalHostName`; for example, `Marcus-MacBook-Pro-01` produces
`aidevops-marcus-macbook-pro-01`, `build-plus-marcus-macbook-pro-01`, and
`seo-marcus-macbook-pro-01`. Use `--host-slug NAME` only for an explicit stable
override. The interactive runtime requires the same current or overridden host
slug and fails closed if a copied or stale snapshot name points at another host.

Each member carries only its bounded description, a portable inline SVG avatar,
a reviewed logical runtime requirement, and a pointer containing
the deployment-relative `agents:<filename>` source, exact source digest, and
portable workload tier. Canonical instruction bodies, absolute paths, models,
providers, commands, environment values, relay URLs, identities, auth tags,
private keys, and memory are excluded. Private AI includes reviewed
`provider: relay-mesh` and `model: auto` fields with `runtime: buzz-agent`; the
other fourteen baseline members omit provider/model and use
`aidevops-interactive-v1`. When ready, Private LM Studio includes the exact
loaded identifier with `provider: openai` and `runtime: aidevops-lm-studio-v1`.
No endpoint, placeholder API key, command, environment value, or LM Studio
credential enters the portable snapshot.

The avatar geometry matches the canonical circular terminal-prompt avatar from
the aidevops website. A reviewed hue is assigned by stable `agent_id` across the
colour spectrum, so source edits and display-name changes do not silently alter
the visual identity. The framework guide retains the canonical cyan. Hues are
decorative identity cues only and never communicate status, authority, or risk.

## Import with native Desktop review

Native import does not require the local control broker:

1. Generate the snapshot while Buzz is stopped or running.
2. In Buzz Desktop, open **Agents**, then use the **Teams** import action.
3. Select the generated `.team.json` file.
4. Inspect the complete **Import team snapshot** preview and select **Import**.

The preview states that Buzz creates a new team with fresh keypairs. Cancel if
the roster, owner-only response policy, or `aidevops-interactive-v1` runtime is
not exactly as expected.

## Enable the optional LM Studio member

LM Studio's supported `lms` interface must report both a running local server and
a loaded LLM. Application presence alone is insufficient, and embedding models
do not qualify:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh lm-studio-status
```

If multiple LLMs are loaded, set `AIDEVOPS_LM_STUDIO_MODEL` to one exact loaded
identifier before generation. Use `--lm-studio required` to fail generation
instead of producing the 15-member baseline when local inference is not ready;
use `--lm-studio off` for deterministic pipeline output.

To add LM Studio after importing the baseline team, generate only its standalone
agent snapshot:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh generate-lm-studio-agent
```

This command always requires a running server and one unambiguous loaded LLM. It
fails without writing an artifact when readiness cannot be proven. The default
mode-0600 output is
`~/Downloads/private-lm-studio-<host>.agent.json`; `--output FILE` and
`--stdout` remain available for reviewed destinations and explicit pipelines.
In Buzz Desktop, use **Agents** → **Import snapshot** and select the generated
`.agent.json`. Buzz imports a brand-new agent with a fresh identity; existing
teams and identities are not modified, and team membership remains a separate
owner-reviewed Buzz action.

Before importing a snapshot that includes Private LM Studio, quit Buzz and
install its local runtime beside the interactive runtime:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh runtime-install \
  --project-root "$HOME/Git/aidevops" \
  --runtime lm-studio
```

At every launch, `aidevops-buzz-lm-studio-acp` re-runs the bounded CLI checks,
connects Buzz Agent only to the CLI-reported port on `127.0.0.1`, selects the
OpenAI-compatible chat route, and uses the reviewed loaded identifier. It fails
closed if the server stopped, no LLM is loaded, multiple models are ambiguous,
or the selected model changed. The runtime does not start the server, load a
model, enable LAN access, or persist an endpoint.

## Queue Desktop review through the optional broker

The broker-enabled Buzz Desktop build must be running. Check it, then queue the
complete team draft:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh status
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh submit
```

`submit` regenerates the snapshot into a private aidevops temporary directory,
calls `buzz desktop status`, and then calls
`buzz desktop agents import-team-draft <private-file>`. The fixed local CLI
transport validates its API version and queues a durable preview. The temporary
snapshot is removed after the synchronous request. Only the owner can confirm or
cancel the complete import in Buzz Desktop.

## Register the full interactive runtime

For unpinned OpenCode 2 launches, set `model` (the full `provider/model` ID)
and `default_agent` (defaults to `Build+`) in the managed V2 `opencode.json`.
`opencode-runtime-profile.py v2-readiness --acp` checks the named provider
against the same OAuth pool as the shim, native credentials or `auth.json`.
Buzz strips direct API key variables. A recent TUI selection alone is not a
remote default. The launcher refuses a missing remote plugin or a different
agent/model before forwarding prompts. Use `AIDEVOPS_OPENCODE_PROFILE=v1`
for explicit rollback; pinned V1 anchors are unchanged.

Set `AIDEVOPS_PROVIDER_ALLOWLIST` and/or `AIDEVOPS_MODEL_ALLOWLIST` in the
operator environment before starting V2. These comma-separated exact IDs
intersect with each other and, for workers, `AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST`.
The V2 plugin checks interactive, ACP, child and headless requests. `opencode`
(Zen) and `openrouter` require explicit inclusion by provider, full model ID,
or the managed config's `enabled_providers`. For example, `openai/example`
does not permit `openrouter/openai/example`. `disabled_providers` still wins.
Replacing `tiers.thinking.models` in a custom routing table also changes the
advisor default unless that table sets `specialist_advisor` explicitly.

### Pin one member's model

Members share the V2 `model` by default. To run one Buzz 0.7+ member on
another route, such as a low-stakes notification agent on a local
OpenAI-compatible server, pin it by its aidevops agent name (case-insensitive):

```bash
aidevops buzz model-pin set --member ops-marcus-macbook-pro --model lmstudio/qwen3-8b
aidevops buzz model-pin list
aidevops buzz model-pin unset --member ops-marcus-macbook-pro
```

Restart that Buzz agent to apply a change. Pins live in the operator-local
`~/.config/aidevops/buzz-model-pins.json` (mode 600, names only). At launch the
pinned route passes the same `v2-readiness --acp` checks as the shared default:
provider auth, `enabled_providers`/`disabled_providers`, the allowlists and the
Zen/OpenRouter opt-in. A custom provider declared in the managed
`opencode.json` with its own `npm` package and `options.baseURL` counts as
configured; a built-in provider with only a base-URL override still needs
credentials. An unroutable pin refuses to
start; there is no fallback to the shared model. The ACP proxy then sets each
opened, loaded or resumed session to the pinned model itself and verifies it
before releasing the session, so the member's turns and native compaction use
the pin. Clients still cannot change the route. Title generation keeps the
shared `small_model`. Pins require the V2 remote runtime; a V1 rollback or
pinned V1 anchor refuses a pinned member until it is unpinned.

The canonical custom-harness manifest is machine-neutral. Materialization binds
the stable absolute aidevops launcher and the absolute, registered project root
used as the trust anchor. It sets both the aidevops trust binding and Buzz's
`BUZZ_ACP_CWD`; Buzz validates and sends that canonical path in every ACP
`session/new`, while the launcher requires the two paths to match before starting
OpenCode. The launcher resolves a persistent host-and-agent-qualified linked
worktree and enforces that worktree on the child `session/new`. This preserves
parallel Git safety while allowing the normal interactive write, shell, MCP,
subagent, model-routing, observability, and approval surfaces. Its installation
guidance points to `https://aidevops.sh/docs`:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh runtime-manifest \
  --project-root "$HOME/Git/aidevops" \
  --runtime interactive
```

Quit Buzz Desktop before installing the manifest into its documented
`custom_harnesses` extension directory:

```bash
~/.aidevops/agents/scripts/buzz-team-provision-helper.sh runtime-install \
  --project-root "$HOME/Git/aidevops" \
  --runtime interactive
```

The project root must be an absolute, non-symlink canonical repository or linked
worktree registered in `~/.config/aidevops/repos.json`. A canonical repository is
the recommended trust anchor: the runtime lazily creates a persistent worktree at
`${AIDEVOPS_BUZZ_WORKTREE_BASE_DIR:-~/Git/_worktrees-buzz}/<repo>-buzz-<host>-<agent>`
(or `buzz_worktree_base_dir` in `repos.json`) on branch `buzz/<host>/<agent>`. An
explicitly registered linked worktree is reused, which is useful for bounded testing.

Agent homes are kept out of the generic `_worktrees` base and carry a Git worktree
lock, so cleanup, capacity recovery, relocation and lifecycle registry cleanup
never close admission on, remove or move a home that commits nothing (GH#41521,
GH#42082). Both shell and registry cleanup skip any `buzz/<host>/<agent>` branch
and any path under the configured Buzz base.
Buzz maintenance owns these homes: `aidevops buzz worktrees status` reports each
home (lock, ahead/behind, dirty) and flags orphan directories, missing homes, unlocked
homes, sealed lifecycle generations, unpublished commits and homes still in the
legacy `_worktrees` location; `maintain` restores missing locks; `maintain --migrate`
moves legacy homes into the Buzz base only while no process runs inside them;
`release <worktree>` unlocks and retires a sealed or unwanted idle home (archiving
WIP and preserving its branch so the next agent start recreates a fresh open
generation). Both `status` and `maintain` exit 1 when anything needs
attention. Keep the Buzz base inside the Git workspace (`~/Git`) so the canonical
write policy trusts agent writes there. Use `--app-data-dir DIR` only when Buzz's
app-data location is known and non-default. Installation is idempotent, refuses a
different existing definition, and accepts `--replace` only while Buzz is stopped;
replacement first writes a private rollback copy to `~/.aidevops/buzz-backups/`.

Reinstalling the interactive runtime also refreshes imported agents' source
digests in place, preserving Buzz identities, DMs and threads. With Buzz stopped,
the installer matches this host's roster against the new anchor and changes only
the digest line of otherwise exact canonical pointer prompts. Locally edited
prompts are skipped and reported; launch-time source verification remains strict.
Before changing the store or replacing the manifest, it saves the original
`agents/managed-agents.json` as
`~/.aidevops/buzz-backups/managed-agents.<timestamp>.json` (mode 600). Output lists
only matched agent names and old/new 12-character digest prefixes, not store fields.
An unchanged reinstall does not rewrite or back up the store again.

Installation also repoints exact interactive command overrides from older anchors
of the same runtime to the new anchor, with a private store backup before the
change. Other commands are untouched. `aidevops buzz status` reports the number
of stale interactive overrides against the installed manifest before reinstall.

To roll back, quit Buzz, restore that private store backup to Buzz's
`agents/managed-agents.json`, and restore the matching
`~/.aidevops/buzz-backups/aidevops-interactive-v1.<timestamp>.json` manifest to
`custom_harnesses/aidevops-interactive-v1.json`; keep both files mode 600. Restore
both together so the stored digests agree with the previous immutable anchor.
After pruning, first restore the old anchor from Trash to its original path;
manifest and store backups alone do not contain the runtime files.

Installation snapshots the complete agents tree, required local Node validator
dependencies, the exact installed OpenCode plugin/SDK/Zod closure, and sanitized
normal OpenCode config into an immutable owner-only anchor under
`~/.aidevops/buzz-runtimes/aidevops-interactive-v1/`. The installed manifest names
that anchor directly rather than the mutable deployment links changed by aidevops
auto-update. The pinned config selects only the anchored aidevops plugin while
retaining normal interactive commands, agents, non-secret MCP definitions, and
model routing. Credential-shaped provider fields plus MCP environment and header
containers are removed before hashing or copying. A real ACP `session/prompt`
canary verifies tool-schema resolution rather than stopping after startup.

Successful installs prune unused sibling anchors to Trash using `trash` or
`gio trash`, logging each move. The just-installed manifest protects its anchor.
All `custom_harnesses/*.json` references in macOS `xyz.block.buzz.*` app-data
directories (including development bundles), the selected app-data directory,
and `AIDEVOPS_BUZZ_APP_DATA_DIR` are retained, as are anchors referenced by running
processes. CLI installs and pruning share a nonblocking lock. Unreadable or invalid
manifests and unavailable process checks refuse cleanup. Missing/failing Trash
tools retain the anchor; there is no permanent-delete fallback and a cleanup
failure does not undo a successful install.

Inspect or prune independently (no project registration is needed):

```bash
python3 ~/.aidevops/agents/scripts/team-interface-buzz-runtime.py prune --dry-run
python3 ~/.aidevops/agents/scripts/team-interface-buzz-runtime.py prune
```

On non-macOS hosts, set `AIDEVOPS_BUZZ_APP_DATA_DIR` or pass `--app-data-dir DIR`.
Repeat `--app-data-dir` to protect additional non-default app-data directories;
include every such location before pruning. Symlinks, staging directories and
directories without a recognized anchor name and marker are never pruned.
Use `verify-anchor --root /absolute/path/to/anchor` after restoring from Trash.

After restarting Buzz, verify that **Aidevops Full Interactive V1** is ready before
manually starting any imported member. The pinned `aidevops-buzz-acp-interactive`
command accepts no arguments, requires Buzz's owner-only launch metadata, maps the
exact host-qualified Buzz display name to the canonical roster, generates a
process-scoped `remote_interactive_v1` overlay, and launches the selected agent in
its persistent worktree. The OpenCode database shard is stable per host and agent,
and native OpenCode compaction remains enabled. Buzz currently keeps its
channel-to-ACP session map in process memory, so persisted OpenCode state does not
yet guarantee automatic conversation resumption after Buzz or ACP restarts.

The ACP proxy is the only publication path carrying the managed Buzz identity. It
removes `BUZZ_*`, `AIDEVOPS_BUZZ_*`, and `NOSTR_PRIVATE_KEY` from OpenCode while
retaining ordinary interactive environment needed by the full runtime. The
publisher subprocess receives only the bounded Buzz credential allowlist and a
destination derived from trusted Buzz fields. Buzz CLI relay operations require
an explicit private key; a separately supplied identity remains subject to that
identity's normal Buzz channel membership and permissions. The local Desktop
control socket exposes status and owner-reviewed team-draft staging only; it
cannot confirm an import or publish a relay message.

To materialize or retain the diagnostic read-only runtime, explicitly use
`--runtime conversation`. Its launcher remains `aidevops-buzz-acp` and its label
is **Aidevops Restricted Conversation V1**.

## Community layout and channel membership

`.agents/configs/buzz-community-base.json` is a reusable layout: sections,
channels with visibility, and which `<role>-<host-slug>` agents join which
channels. `buzz-team-provision-helper.sh community plan [--host-slug S]` is
read-only. It compares the template with the local identity store
(`agents/identities.json` under the Buzz app-data directory, type
`sh.aidevops.buzz/aidevops`) and `buzz channels list` / `channels members`, then
prints: missing channels, missing agent drafts, one `member_add` request per
channel (channel id, pubkeys, role `bot`), and private channels where the owner
must first add the sending agent.

Repository mappings in `agents.repo_channels` also contribute channels and agent
memberships. Failed membership reads are listed as `unreadable_memberships`, not
treated as missing members; no `member_add` requests are emitted for those
channels until membership can be read successfully. Private channels only need
owner action when the executing `aidevops-<host-slug>` agent is not already a
member.

Membership route and limits (observed on Buzz 1.0.0, plugin 1.2.x):

- The local `buzz` CLI cannot add members: `channels add-member` is refused with
  `Kind 9000 can't be signed by a local tool; use Buzz`.
- An existing aidevops Buzz agent's `member_add {channel, pubkeys, role}` tool
  works for channels it belongs to. Send it the planned request with
  `buzz messages send --mention`.
- For private channels the agent has not joined it is refused with
  `restricted: not a channel member`; the owner adds that agent first.
- `buzz-ctl` in a Cloudron container manages relay membership only.
- Sidebar sections are per user: they can be captured, not pushed to others.
- Do not work around these limits by editing the relay database.

## Safety and lifecycle

- Imported records receive fresh Buzz identities only after confirmation. No
  identity or credential material crosses the broker response.
- The portable definitions use `respondTo: owner-only`, set parallelism to one,
  contain no portable memory, and inherit Buzz import's disabled start-on-launch
  state. Fourteen definitions omit model/provider and use the
  `aidevops-interactive-v1` logical runtime, which fails closed until the full
  harness is explicitly registered. Private AI alone uses the reviewed
  `buzz-agent`/`relay-mesh`/`auto` route; shared compute must never be represented
  as proof of local, private, or on-device execution. The optional Private LM
  Studio member is the only member that may claim local inference, and only while
  its runtime revalidates the loopback server and exact loaded LLM.
- The full runtime preserves the normal aidevops permission profile and native
  compaction; it does not turn a Buzz message into destructive, billing,
  publication, release, credential, or administrator authority. Those actions
  retain their normal explicit gates.
- Owner-only is the current implemented ingress scope. Do not widen `respondTo`
  or `BUZZ_ACP_ALLOWED_RESPOND_TO` until an explicit trusted-team allowlist is
  implemented and verified. Public channel membership alone is never authority
  to start this runtime.
- Team membership, owner review, source pointers, and message content grant no
  aidevops authority. Existing security, worktree, destructive-operation,
  publication, and release gates remain authoritative.
- Snapshot import is create-only because Buzz snapshot v1 has no stable external
  IDs or revision/CAS semantics. Inspect existing teams first and cancel the
  draft if **AI DevOps** already exists. Unattended reconciliation remains blocked
  until the managed-provisioning requirements in mission feature 4.4 are met.
  Deleting and recreating an agent changes its identity and strands existing DMs
  and threads on the removed identity; routine updates must reconcile in place.
- `adapter.buzz` never invokes this helper. Removing the generated file or
  cancelling a pending Desktop draft is sufficient rollback before confirmation;
  deleting confirmed identities or teams remains an explicit Buzz owner action.

## Health diagnostics (`aidevops buzz doctor`)

Run `aidevops buzz doctor` (or `--json`) to inspect Buzz agent health across:
worktree locks and missing/prunable directories (`team-interface-buzz-worktree.sh status`),
read-only `worker-registry.py reuse-status`, live Buzz ACP processes with dead cwds
or stale runtime bundles, deployed vs active `buzz-aidevops` `PLUGIN_VERSION`, and
read-only 24h telemetry across both legacy V1 `opencode-interactive/buzz-*` SQLite
shards and the shared isolated OpenCode V2 database.

- **Shared OpenCode V2 telemetry contract (GH#42864):** Buzz V2 ACP agents share the
  isolated OpenCode V2 SQLite database (`~/.aidevops/runtimes/opencode-v2/data/opencode/opencode.db`)
  rather than creating per-member V1 `opencode-interactive/buzz-*` shards (per-member V2
  `XDG_DATA_HOME` isolation is intentionally out of scope). `aidevops buzz doctor` opens
  the shared V2 DB strictly read-only (`mode=ro`, `PRAGMA query_only = ON`, non-symlink),
  attributes `session_v2` rows to Buzz members by matching `session_v2.directory` against
  registered Buzz worktrees, and reports metadata-only metrics (tool calls/errors/policy
  blocks, assistant turns, input token totals, `Instructions updated` reload counts, and
  root-session `(agent, model)` drift against isolated V2 config plus
  `~/.config/aidevops/buzz-model-pins.json`). No user prompt, assistant response, or
  tool payload text is read or emitted.
- `aidevops buzz doctor --fix` performs only safe repairs: relocking unlocked agent
  homes (`team-interface-buzz-worktree.sh maintain`) and sending `SIGTERM` to
  verified current-user Buzz ACP processes whose cwd disappeared or whose bundle is
  stale. It never deletes directories or mutates `worker-registry.py` SQLite rows.
- Alert deduplication state is stored with mode `0600` at
  `~/.aidevops/.agent-workspace/state/buzz-doctor-state.json`.
- `aidevops buzz status` includes a fast single-line `Buzz health:` summary within
  the Settings card's 5 s / 16 KiB budget.

## Verification

```bash
node --test .agents/scripts/tests/test-team-interface-buzz-team-snapshot.mjs
node --test .agents/scripts/tests/test-team-interface-buzz-lm-studio.mjs
node --test .agents/scripts/tests/test-team-interface-buzz-runtime.mjs
node --test .agents/scripts/tests/test-team-interface-acp-cwd-proxy.mjs
node --test .agents/scripts/tests/test-team-interface-buzz-worktree.mjs
node .agents/scripts/tests/test-team-interface-buzz-installed-startup.mjs
node --test .agents/plugins/opencode-aidevops/tests/test-team-interface-remote-interactive-profile.mjs
node --test .agents/scripts/tests/test-team-interface-agent-roster.mjs
node --test .agents/scripts/tests/test-team-interface-buzz-adapter.mjs
shellcheck .agents/bin/aidevops-buzz-acp \
  .agents/bin/aidevops-buzz-acp-interactive \
  .agents/bin/aidevops-buzz-lm-studio-acp \
  .agents/scripts/buzz-team-provision-helper.sh \
  .agents/scripts/team-interface-buzz-worktree.sh
.agents/scripts/linters-local.sh --changed
```
