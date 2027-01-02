<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

![AI DevOps — 17 main agents, 2,350+ sub agents, 3,150+ helper scripts, and 110+ slash commands](docs/assets/og-image.png)

# AI DevOps Framework

**[aidevops.sh](https://aidevops.sh)** is a free, open-source AI DevOps
framework and multi-harness operating layer — shipping a native
[OpenCode](https://opencode.ai/) plugin alongside first-class integrations for
Google Antigravity, Claude Code, Codex CLI, Grok Build (formerly Cursor),
Gemini CLI, and 10+ other AI coding harnesses. It carries work from intent to a
verified outcome across software development, infrastructure, security, business,
marketing, SEO/GEO, research, and creative production.

AI coding assistants generate diffs and plans quickly, yet shipping reliable
work still stalls in the gap between a plausible answer and work that is
verified, safe, and worth the cost. aidevops is a collaborative,
token-efficient harness built so you spend less time wiring tooling and less
money on tokens — and put more focus back into building and solving real
problems.

**Free and open source under the MIT licence — always. Bring your own model
subscriptions, API keys, or local models.**

[![GitHub Actions](https://github.com/marcusquinn/aidevops/actions/workflows/code-quality.yml/badge.svg?branch=main)](https://github.com/marcusquinn/aidevops/actions/workflows/code-quality.yml)
[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=marcusquinn_aidevops&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=marcusquinn_aidevops)
[![Maintainability](https://qlty.sh/gh/marcusquinn/projects/aidevops/maintainability.svg)](https://qlty.sh/gh/marcusquinn/projects/aidevops)
[![Codacy Badge](https://app.codacy.com/project/badge/Grade/2b1adbd66c454dae92234341e801b984)](https://app.codacy.com/gh/marcusquinn/aidevops/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Version](https://img.shields.io/badge/Version-3.39.504-blue.svg)](https://github.com/marcusquinn/aidevops/releases)
[![npm version](https://img.shields.io/npm/v/aidevops)](https://www.npmjs.com/package/aidevops)
[![Homebrew](https://img.shields.io/badge/homebrew-marcusquinn%2Ftap-orange)](https://github.com/marcusquinn/homebrew-tap)

[![Lines of code](docs/metrics/badges/loc.svg)](docs/metrics/repo-metrics.md)
[![Dependencies](docs/metrics/badges/dependencies.svg)](docs/metrics/repo-metrics.md)

[![Languages by lines of code](docs/metrics/badges/languages.svg)](docs/metrics/repo-metrics.md)

[Why aidevops](#why-aidevops) ·
[What Makes It Different](#what-makes-aidevops-different) ·
[Get Started](#get-started) ·
[Supported Harnesses](#supported-ai-harnesses-and-runtimes) ·
[Prompting Guide](#prompting-guide-and-slash-commands) ·
[Running & Maintenance](#running-and-maintenance-commands) ·
[Capabilities](#capabilities-at-a-glance) ·
[Security & Vault](#security-secrets-and-encrypted-vault) ·
[Contributing](#contributing-feedback-and-license)

## Why aidevops

**Spend less time on tooling and less money on tokens, so more of your focus
goes to building and solving real problems.** aidevops brings DevOps discipline,
token efficiency, and tool leverage to AI-assisted work so your output compounds
without compounding your supervision.

- Load focused domain guidance and on-demand MCP servers only when a task needs
  them, avoiding bloated system prompts and idle tool schemas.
- Route work across provider-neutral `simple`, `standard`, and `thinking` tiers
  so routine steps stay fast and inexpensive while judgment gets stronger models.
- Run interactive sessions and autonomous workers in isolated Git worktrees,
  leaving canonical `main`/`master` as a clean read-only mirror.
- Keep tasks, plans, curated knowledge, decisions, and cross-session memory in
  your repository and local store so progress survives chat resets and forge
  changes.
- Keep secrets, protected data, and private paths out of chat logs and Git.
- Detect stuck cycles, failing checks, review traps, and repeated friction, then
  turn real-world discoveries into better guides, helpers, and follow-up tasks.
- Reserve human attention for taste, authority, secrets, billing, and genuine
  ambiguity.

aidevops is free to use (including commercially) and always will be. It grows
through real-world use: practical discoveries, workflow fixes, and cost-saving
patterns are gathered and shared back so every user benefits without rebuilding
the same harness from scratch. The "100x more capable" goal is an ambition to
substantiate, not a guaranteed or measured result; canonical purpose and
decision criteria live in [`.agents/aidevops/purpose.md`](.agents/aidevops/purpose.md).

## What Makes aidevops Different

Most AI coding tools focus on a single chat window, one editor, or one model
provider. aidevops is a portable operating layer you can run across harnesses,
repositories, and domains.

| Dimension | Typical AI coding harness | AI DevOps (`aidevops`) |
|---|---|---|
| **Harness lock-in** | Rules, prompts, and hooks belong to one client and break when you switch tools | Shared operating layer across OpenCode, Antigravity, Claude Code, Codex CLI, Grok Build (formerly Cursor), Devin Desktop (formerly Windsurf), Gemini CLI, and 10+ runtimes |
| **Where work lives** | Plans, context, and decisions stay trapped in chat history or one issue tracker | Repository-owned `TODO.md`, `todo/`, `_knowledge/`, `DESIGN.md`, and cross-session memory; GitHub, GitLab, Gitea, and Forgejo remain linked execution surfaces |
| **Judgment vs guardrails** | Prompts ask models to remember safety rules, or brittle scripts hardcode open-ended decisions | Models own prioritization, diagnosis, and trade-offs; deterministic hooks and helpers enforce worktree isolation, exact-head CI, secret hygiene, and signed releases |
| **Parallel Git safety** | Agents edit the main checkout directly and overwrite parallel sessions | Every interactive task and headless worker gets a linked worktree; canonical branches stay protected |
| **Token and tool efficiency** | Every MCP server and skill schema loads into context up front | Single coordinator (**Build+**) loads guides on demand, keeps MCPs disconnected until needed, and supports multi-account OAuth rotation |
| **End-to-end delivery** | Stops at a local diff or an unverified draft PR | `/full-loop` carries changes through verification, review bots, authority-aware merge, and (when explicitly requested) signed multi-channel release |
| **Autonomous operations** | Manual one-prompt-at-a-time execution | Pulse supervision, issue-scoped workers, multi-milestone missions, scheduled routines, circuit breakers, and cross-session messaging |
| **Domain scope** | Code generation only | Software plus infrastructure, security, product, business/finance, SEO/GEO, marketing, PR, evidence-led reports, and creative production |

Strategy and execution stay deliberately separated: aidevops replaced a
37,000-line deterministic supervisor after seeing scripts encode prioritization
and stuck-detection without context. Agent guidance now owns open-ended judgment
while tested helpers enforce schemas, path safety, exact state transitions, and
reproducible checks.

## Get Started

Start with the three-step fast path below — it takes under five minutes regardless
of your experience with Git, terminals, or DevOps. Add provider pooling, project
organization, and autonomous background workers later only when you want them.

### Fast Path (5 minutes)

#### 1. Install aidevops

Pick one installation method (all commands are safe to rerun):

```bash
# macOS (Homebrew)
brew install marcusquinn/tap/aidevops && aidevops update

# Linux / cross-platform (npm)
npm install -g aidevops && aidevops update

# Bun
bun install -g aidevops && aidevops update

# Direct installer
bash <(curl -fsSL https://aidevops.sh/install)
```

Or install directly from source:

```bash
git clone https://github.com/marcusquinn/aidevops.git ~/Git/aidevops
~/Git/aidevops/setup.sh
```

Setup deploys the framework to `~/.aidevops/agents/`, installs the `aidevops`
CLI, configures every detected supported harness, and offers optional tools
(accept **Tabby** if you want per-project terminal profiles). Existing personal
settings and custom agents are preserved. Verify the install anytime with
`aidevops status`; `aidevops doctor --fix` resolves duplicate installs and PATH
conflicts.

#### 2. Open your AI harness

Launch your preferred terminal harness with the **Build+** coordinator:

```bash
aidevops opencode       # Recommended — full native plugin, MCP filtering, and session bus
aidevops agy            # Google Antigravity CLI (alias: aidevops antigravity; or open Antigravity App)
aidevops claude         # Claude Code with Build+ guidance and safety hooks
aidevops codex          # Codex CLI with Build+ guidance and native skills
```

If you use **Antigravity App**, **Grok Build** (formerly Cursor), or **Devin
Desktop** (formerly Windsurf), open your project folder in the app directly —
setup has already registered aidevops in your user config.

#### 3. Run `/onboarding` and describe your first outcome

Inside an AI session, run `/onboarding`. The wizard checks your familiarity with
Git, terminals, API keys, and hosting, then walks through only the accounts and
integrations you need.

When you are ready to track tasks, plans, and Git workflows in a repository:

```bash
cd /path/to/your-project && aidevops init
```

Then describe what you want in plain English — no specialist selection needed:

```text
Audit this repository and recommend the top three improvements worth making first.
/skills recommend "SEO audit for a marketing site"
/full-loop "Fix the broken pagination on the users table"
```

### Optional Next Steps

Add these once the basic loop feels comfortable.

#### A. Connect model subscriptions and OAuth account pools

You can use API keys or existing model subscriptions, and add multiple accounts
per provider so aidevops rotates automatically when a provider hits rate limits:

```bash
# OpenCode Go or NanoGPT API keys (or run /connect inside OpenCode)
opencode auth login                          # choose "OpenCode Go" or "NanoGPT"

# OAuth account pool for subscription plans (browser sign-in; add one or more each)
aidevops model-accounts-pool add anthropic   # Claude Pro/Max
aidevops model-accounts-pool add openai      # ChatGPT Plus/Pro
aidevops model-accounts-pool add cursor      # Grok Build (formerly Cursor) Pro

aidevops model-accounts-pool status          # pool health
aidevops model-accounts-pool check           # live token test
```

Restart OpenCode after changing pool accounts. Never paste keys or tokens into an
AI chat; store other service credentials with `aidevops secret set NAME`.

For Gemini, use official Antigravity (`agy`) or a billing-backed Gemini API key
with OpenCode V2's native Google provider. The V1 pool proxy ignores the key.
Eligible personal Ultra subscribers can use OpenCode `/connect` → **Google AI Ultra plan**
→ **Sign in with Google (AI Ultra)** instead of the pool. **Privacy:** Google may
review submitted prompts, code, tool calls and responses and use them for model
training. [Check the data terms](.agents/tools/credentials/auth-troubleshooting.md#google-gemini)
before connecting. Do not send confidential code through this plan.

#### B. Organize local repositories and terminal workspaces

Keep canonical Git clones on your local drive, not inside cloud-synced folders
such as iCloud Drive, Dropbox, or OneDrive. Recommended layout: personal
repositories at `$HOME/Git/<repo>`, organization or third-party repositories at
`$HOME/Git/<owner>/<repo>` ([repository organization](.agents/reference/repo-organization.md)).

```bash
mkdir -p "$HOME/Git"
gh repo clone example-org/service "$HOME/Git/example-org/service"   # clone fresh, or move existing repos here
cd "$HOME/Git/my-project" && aidevops init                          # add conventions and register
aidevops detect                                                     # find and register other local repos
aidevops repos clean                                                # remove entries for moved paths
aidevops repos                                                      # review registered projects
```

Already-registered repositories in an older layout can preview a guarded move
with `aidevops repos migrate-layout plan`. Run `/setup-git` inside a session when
a repository needs platform-specific secrets (such as `SYNC_PAT` for TODO sync)
or workflows.

Initialize only selected features when a repository needs less than the default
set:

```bash
aidevops init planning
aidevops init planning,git-workflow,code-quality
aidevops init deployment-context
aidevops init wordpress-context
```

Depending on selected features and existing files, `aidevops init` creates
`.aidevops.json`, project `.agents/AGENTS.md`, `TODO.md` and `todo/`, `DESIGN.md`
(when a UI is detected), `context/keywords.md` search targets (standard scope;
public repositories keep keyword data in a private team hub per the
[keywords standard](.agents/seo/keywords-standard.md)), and optional deployment
or WordPress manifests.

For optional **Tabby** terminal workspaces (one profile per registered project)
and persistent remote tmux tabs across SSH hosts:

```bash
brew install --cask tabby                    # macOS, if skipped during setup
aidevops tabby sync                          # refresh profiles after adding projects
aidevops tabby sessions list                 # persistent remote tmux tabs (new|restore|doctor)
```

Details: [Tabby profiles](.agents/reference/tabby-profiles.md) and
[remote Tabby sessions](.agents/tools/terminal/remote-sessions.md).

#### C. Enable auto-update, Pulse supervision, workers, and routines

```bash
aidevops auto-update enable                                # check for updates every 10 minutes
aidevops repo-sync enable                                  # daily read-only drift report under ~/Git
aidevops config set orchestration.supervisor_pulse true    # unattended Pulse, survives reboots
aidevops setup --scope pulse                               # install or refresh the Pulse scheduler
aidevops pulse status                                      # consent layers, workers, repos
aidevops init-routines                                     # private aidevops-routines repo (--local: no remote)
```

Pulse runs every 2 minutes and dispatches headless workers **only** for
repositories marked `"pulse": true` in `~/.config/aidevops/repos.json` on issues
labelled `auto-dispatch`. Pause supervision anytime with `aidevops pulse stop`.
In an AI session, use `/routine` to create recurring jobs, `/pulse` to supervise,
and `/runners` for runner setup. Details: [routines](.agents/reference/routines.md)
and [worker diagnostics](.agents/reference/worker-diagnostics.md).

## Supported AI Harnesses and Runtimes

`aidevops update` and `setup.sh` detect installed harnesses automatically and
wire framework guidance through each client's native mechanism. For terminal
harnesses, `aidevops <runtime> [main-agent]` launches an interactive session with
**Build+** (or an explicit specialist) without altering your global client
defaults. Pass `--dry-run` to inspect flags, `--list-agents` to see main agents,
or `--native` immediately after the runtime name to pass through untouched.

### Native Full Integrations

| Harness | Launch / Entry | What aidevops wires automatically | Notes & Guide |
|---|---|---|---|
| **OpenCode** (Primary / Recommended) | `aidevops opencode` (or `oc`), Desktop, Rune, extensions | Native `.opencode/` plugin, per-agent MCP filtering, compaction plugin, per-session DB isolation, managed background service, cross-session bus, headless worker dispatch | Defaults to OpenCode 2 (`opencode2`) alongside OpenCode 1 (`opencode`) as rollback; avoid `brew install opencode` (overwrites V1 rollback). [OpenCode](.agents/tools/opencode/opencode.md) · [Managed service](.agents/reference/opencode-service.md) |
| **Google Antigravity** (`agy` CLI & App) | `aidevops agy` (or `antigravity`), Antigravity App | Native plugin (`~/.gemini/config/plugins/aidevops/`): always-on & contextual rules, `aidevops-build-plus` main agent + specialist subagents, explicit `/aidevops:aidevops-*` skills, `SessionStart`/`PreInvocation`/`PreToolUse`/`Stop` safety hooks, shared `aidevops sessions` bus with OpenCode (plus optional wake-relay sidecar & `aidevops agy-serve`), optional headless worker fallback (`--runtime agy`) | Auto-reconciled by `aidevops update` whenever `agy` or `~/.gemini/config` exists. [Antigravity guide](.agents/tools/ai-assistants/antigravity.md) |
| **Claude Code** | `aidevops claude` (or `claude-code`) | `AGENTS.md` autodiscovery, slash commands (`~/.claude/commands/`), `git_safety_guard.py` and complexity hooks, companion headless execution (`claude -p`) | Preserves personal settings; works interactively or as a companion runner. [Claude Code guide](.agents/tools/ai-assistants/claude-code.md) |
| **Codex CLI** | `aidevops codex` | Managed `$CODEX_HOME/AGENTS.md` block, native `$aidevops-*` skills (`~/.agents/skills/`), legacy `/prompts:aidevops-*` prompts, `SessionStart` & `PreToolUse` safety hooks | Open `/hooks` once inside Codex to review and trust installed hooks. [Codex CLI guide](.agents/tools/ai-assistants/codex-cli.md) |

### Additional CLI and Editor Harnesses

| Harness | Launcher command | Integration mechanism |
|---|---|---|
| **Grok Build** (formerly Cursor) | `aidevops cursor` | `~/.cursor/rules/aidevops.md`, commands, and repo `.cursorrules` pointer |
| **Gemini CLI** | `aidevops gemini` | `~/.gemini/AGENTS.md` and `--prompt-interactive` launcher |
| **Droid (Factory)** | `aidevops droid` | `~/.factory/skills/aidevops.md` (retains configured interactive autonomy) |
| **Continue** | `aidevops continue` (or `cn`) | `~/.continue/` rules and session `--rule` launcher |
| **Kilo Code** | `aidevops kilo` | `AGENTS.md` autodiscovery and TUI `--prompt` launcher |
| **Kiro** | `aidevops kiro` | `AGENTS.md` autodiscovery and `kiro-cli chat` launcher |
| **Aider** | `aidevops aider` | Read-only framework and agent context via `.aider.conf.yml` / launcher |
| **Amp** | `aidevops amp` | Native `.agents/commands/` links (via `aidevops init`) and piped-input TUI launcher |
| **Kimi CLI** | `aidevops kimi` | Generated YAML agent extending native `default` tools |
| **Qwen Code** | `aidevops qwen` | `--prompt-interactive` launcher |
| **Devin Desktop** (formerly Windsurf) | Editor only | Rules, `.windsurfrules` pointer, and `.windsurf/workflows/` symlink via `aidevops init` |

Harnesses beyond the daily-tested core (OpenCode, Antigravity, Claude Code, and
Codex CLI) are deployed through each tool's standard rules, skills, or CLI
conventions; if a rebrand or upstream config change affects your harness, open
a [GitHub issue](https://github.com/marcusquinn/aidevops/issues) so we can
update the adapter.

**Using another AGENTS.md-compatible tool?** Add one line to its global rules or
system instructions:

```text
Add ~/.aidevops/agents/AGENTS.md to context for AI DevOps capabilities.
```

**Companion interfaces:** [Tabby](.agents/reference/tabby-profiles.md) (project
terminal profiles & persistent remote tmux sessions),
[Buzz Desktop](.agents/tools/ai-assistants/buzz-team-interface.md) (optional
owner-reviewed team provisioning via `aidevops buzz`), and
[OpenClaw](.agents/tools/ai-assistants/openclaw.md) (multi-channel messaging
assistant). Full launcher matrix and flags:
[runtime launchers](.agents/tools/ai-assistants/runtime-launchers.md).

## Prompting Guide and Slash Commands

You do not need to memorize agents, scripts, or flags to get strong results.
Start in **Build+** and describe the outcome you want. Build+ reads the matching
domain guides on demand and stays responsible for the result.

### How your phrasing sets execution intent

| What you want | How to ask | What aidevops does |
|---|---|---|
| **Explore, design, or compare options** | `"Let's design..."`, `"Compare trade-offs for..."`, `/define`, `/show-plan` | Researches and deliberates without modifying files |
| **Implement now, end to end** | `/full-loop "Add CSV export to reports"`, `"Work on #123 now"` | Creates a linked worktree, implements, verifies, opens a PR, handles checks, and merges where authorized |
| **Implement and publish a release** | `"Full-loop through to release"`, `/release` | Completes the loop, sweeps eligible session-filed issues, and runs a signed release (merge never implies release) |
| **Save for later without acting now** | `"Save this to TODO for later"`, `/save-todo` | Records the item in `TODO.md` / `todo/` without starting execution or dispatching a worker |
| **Queue for autonomous background work** | `"File a worker-ready issue for background dispatch"`, `/dispatch-issue` | Creates an `auto-dispatch` issue with target files, reference pattern, and verification for Pulse |
| **Discover the right capability** | `/skills recommend "Migrate DNS to Cloudflare"` | Searches the catalogue and recommends matching guides and workflows |

### High-leverage prompt examples

State the **outcome**, any **constraints**, and how **done** should be verified:

```text
# End-to-end software fix
/full-loop "Fix empty-cursor pagination in src/api/users.ts; keep the JSON schema backwards-compatible and verify with existing unit tests."

# Cross-domain audit and deliverable
"Audit example.com for Core Web Vitals, technical SEO, and meta tags, then generate a Markdown and PDF summary with /report-render."

# Recurring operational routine
/routine "Every Monday at 08:00, check TLS expiry and DNS records for my registered domains and save a summary report."

# Compounding lessons across sessions
/remember "This monorepo needs pnpm -F web test instead of root test to stay within memory limits."
/recall "monorepo test memory"

# Coordinate live sessions on the same machine (OpenCode and Antigravity share one bus)
"Check aidevops sessions to see if another session is editing auth.ts and ask before changing it."
```

**Habits that save time and tokens:**

- Point to existing file paths, PRs, or issues when you know them; let Build+ use
  exact code search for the rest.
- Never paste API keys or passwords into chat — store them with
  `aidevops secret set NAME` and refer to the secret name.
- Steer naturally mid-task: corrections update the active plan, extra context
  applies immediately, and unrelated ideas queue cleanly for the next pause.

### Essential Slash Commands

| Area | Commands |
|---|---|
| **Setup & discovery** | `/onboarding`, `/setup-git`, `/skills recommend "TASK"` |
| **Planning & delivery** | `/define`, `/goals`, `/mission`, `/show-plan`, `/save-todo`, `/full-loop "TASK"` |
| **Review & quality** | `/review`, `/cross-review`, `/security-audit`, `/performance` |
| **Autonomous ops** | `/pulse`, `/dashboard`, `/routine`, `/runners`, `/dispatch-issue` |
| **Memory & learning** | `/remember`, `/recall`, `/patterns`, `/session-review` |
| **Reports, SEO & creative** | `/report-render`, `/vault`, `/seo-audit`, `/seo-geo`, `/auto-browse`, `/design-artifact`, `/3d-modelling`, `/video`, `/audio` |

Slash-command syntax adapts to each harness: OpenCode uses `/command`,
Antigravity namespaces commands as `/aidevops:aidevops-command`, and Codex CLI
invokes native skills as `$aidevops-command` (or legacy
`/prompts:aidevops-command`).

## Running and Maintenance Commands

### Daily operations

```bash
aidevops status                     # Installation, runtime, and storage health
aidevops init [features]            # Add aidevops conventions to a repository
aidevops detect                     # Discover and register local repositories
aidevops repos                      # List and manage registered repositories
aidevops worktree list              # Inspect active linked worktrees (alias: aidevops wt)
aidevops sessions list              # View live OpenCode / Antigravity sessions (send|ask|who)
aidevops skills recommend "TASK"    # Discover workflows and specialist guides
aidevops metrics generate           # Refresh local repository LOC/language/dependency badges
```

### Updates, health, and cleanup

Most updates deploy automatically every 10 minutes once `auto-update` is enabled,
or on demand with `aidevops update`.

```bash
aidevops update                     # Update framework, agents, runtime adapters, and managed tools
aidevops doctor --fix               # Resolve duplicate installs and PATH conflicts
aidevops setup --scope agents       # Scoped deploy (agents|opencode|hooks|tabby|pulse|source-access|ai-session|full)
aidevops auto-update status         # Check background updater (enable|disable|check)
aidevops repo-sync status           # Check daily read-only drift reports (enable|disable|check)
aidevops update-tools               # Check outdated CLI tools (--update to upgrade)
aidevops cleanup                    # Storage report and guarded reclaim (all --apply)
aidevops opencode-db check          # Inspect or maintain OpenCode SQLite databases
aidevops runtime-bundle             # Inspect retained bundles or run an audited rollback
```

### Accounts, usage, and context

```bash
aidevops model-accounts-pool status            # OAuth pool health at a glance
aidevops model-accounts-pool check             # Live token validity test
aidevops model-accounts-pool diagnose          # Full auth, plugin, and runtime check
aidevops model-accounts-pool rotate PROVIDER   # Switch account immediately on rate limits
aidevops model-accounts-pool reset-cooldowns   # Clear cooldowns once limits recover
aidevops stats                                 # 30-day usage summary (models|projects|costs|trend)
~/.aidevops/agents/scripts/observability-helper.sh efficiency --days 1 --learning
~/.aidevops/agents/scripts/observability-helper.sh efficiency --days 1 --cache
```

`observability-helper.sh efficiency` produces a local
[usage and memory report](.agents/reference/observability.md); `--learning`
checks retained signals for repeated corrections without publishing
conversations or calling a model. `--cache` shows [OpenCode 2 OpenAI cache
reuse](.agents/reference/observability.md#openai-prompt-cache) and which
parts of the prompt changed on requests with large uncached inputs.

### Autonomous operations

```bash
aidevops pulse status               # Consent layers, active workers, and supervised repos
aidevops pulse start                # Start session-based Pulse (stop to pause)
aidevops circuit-breaker status     # Check supervisor circuit breaker (aidevops cb reset to resume)
aidevops launch-worker              # Manually launch a headless worker for a GitHub issue
aidevops check-routines             # Verify scheduled routine health
aidevops schedule status            # Inspect durable one-shot jobs (once|cancel)
aidevops issue status               # Inspect interactive issue claims (claim|release|scan-stale)
```

### Upgrading and Targeted Recovery

- **When auto-update pauses for the source-access broker (`deploy_refused` / exit 78):**
  Security releases that update the root-owned `source-access-helper.py` broker
  cannot apply unattended by design. When session startup prints
  `AUTO_UPDATE_DEPLOY_REFUSED` (or `aidevops auto-update status` reports
  `deploy_refused`), run once in an attached interactive terminal and approve the
  `sudo` prompt:

  ```bash
  aidevops update
  aidevops setup --scope source-access
  ```

  Automatic updates resume immediately afterward.
- **OpenCode 1.x to 2.x runtime and rollback:**
  `aidevops update` installs `opencode2` alongside V1 `opencode`, shares the
  `.lock.d`-locked `~/.aidevops/oauth-pool.json`, seeds V2 model preferences, and
  migrates static V1 `type: "api"` keys into a running `opencode2` service.
  Inspect status or preview optional migrations anytime:

  ```bash
  aidevops opencode-runtime status
  aidevops opencode-runtime migrate-credentials --dry-run
  aidevops opencode-runtime migrate-mcp --dry-run
  aidevops opencode-runtime migrate-history --dry-run
  ```

  To roll back temporarily, set `AIDEVOPS_OPENCODE_PROFILE=v1` or run
  `aidevops opencode-runtime use-stable`. Setup also manages a persistent
  OpenCode owner on macOS and Linux/WSL2 (`aidevops opencode managed --dir PATH`;
  see [managed-service guide](.agents/reference/opencode-service.md)). Desktop
  builds advertising connection-link support can opt in with
  `aidevops opencode-desktop --connect-managed --dir PATH` (unsupported builds,
  including released 1.18.32, retain manual server selection).
  On Desktop 2.6.6, enable the optional [AI DevOps companion](.agents/tools/opencode/desktop-companion.md)
  for project colours, workflow presets, Antigravity via ACP and Pulse receipts in Automations.
- **Repositories where GitHub Actions cannot run:**
  Record `aidevops repos actions off owner/repo "billing blocked"` so full-loop
  and workers verify with configured local checks and trusted exact-head PR
  evidence instead of polling unavailable Actions. Restore normal CI with
  `aidevops repos actions on owner/repo`. Non-billing failures, reviews, and
  branch protection still block; see the
  [local-verification contract](.agents/reference/ci-gate-policy.md#github-actions-unavailable).
- **Restoring a missing ignored `.aidevops.json`:**
  Preview with
  `aidevops project-config restore owner/repo --backup /path/to/verified-backup.json`
  (or omit `--backup` to preview only explicitly recorded registry features;
  unrecorded fields such as plugins and `counter_branch` remain **unknown**, not
  defaults). Review the output, then rerun with `--apply` in an attached terminal
  and type the exact destination path. The helper writes only a new ignored local
  config and refuses tracked configs, linked-worktree registrations, symlinks,
  ambiguous entries, and overwrites. Do not rerun full `aidevops init` as a
  config-only repair.
- **OpenCode context-cap tuning:**
  OpenCode defaults large-window models to a ~240K usable-input compaction budget
  without expanding smaller native windows or overriding explicit per-model
  limits. GPT-6.1 Sol/Terra, GPT-6 Sol/Luna, and their Fast variants also
  advertise that budget; run `aidevops gpt6-context status` to inspect or
  `disable` to restore native limits, then restart OpenCode.

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Install:** `brew install marcusquinn/tap/aidevops && aidevops update` (macOS) or `npm install -g aidevops && aidevops update` (Linux / cross-platform)
- **Primary runtime:** OpenCode (`opencode2` default, `opencode` V1 rollback); native integrations for Antigravity (`agy`), Claude Code, and Codex CLI, plus 10+ additional CLI/editor harnesses
- **Entry points:** `aidevops`, `~/.aidevops/agents/AGENTS.md`, runtime commands and skills
- **Default interactive coordinator:** Build+
- **Routing:** provider-neutral `simple`, `standard`, and `thinking` workload tiers
- **Core lifecycle:** understand → isolate → implement → verify → PR → authority-aware merge/release
- **Agent sandbox backends:** [Apple container (opt-in executable); Firecracker Linux KVM (host probe only, not yet executable)](.agents/reference/agent-sandbox-lifecycle.md#backend-matrix)
- **Primary sources:** [user guide](.agents/AGENTS.md), [domain index](.agents/reference/domain-index.md), [architecture](.agents/aidevops/architecture.md), [configuration](.agents/reference/configuration.md)

### Source inventory

<!-- aidevops:inventory:start -->
Exact source inventory: **17 main agents**, **2,369 sub agents**, **3,158 helper scripts**, **113 slash commands**.
<!-- aidevops:inventory:end -->

These are tracked source modules and entry points, not simultaneously running
agents. Audit the inventory with
`bash .agents/scripts/readme-helper.sh counts --inventory`; counting and hero
maintenance rules live in [DESIGN.md](DESIGN.md#readme-hero-counts).

<!-- AI-CONTEXT-END -->

## Capabilities at a Glance

| Area | What aidevops provides |
|---|---|
| **Software delivery** | Planning, implementation, reviews, testing, accessibility, APIs, databases, mobile, extensions, CI, releases, and maintenance through linked worktrees and evidence gates |
| **Blood ecosystem** | On-demand guidance for [Blood projects and pinned compilers](.agents/tools/runtime/blood.md), [Bloodshot films and BloodGrip camera moves](.agents/tools/video/bloodshot.md), and [Transfuse HTTP collections](.agents/tools/api/transfuse.md). No automatic installs or MCP registration. |
| **Autonomous operations** | Pulse supervision, issue-scoped workers, missions, routines, scheduling, cross-session messaging, diagnostics, recovery, and budget-aware concurrency |
| **Knowledge and continuity** | Repository-owned tasks, plans, decisions, evidence, cross-session memory, knowledge ingestion, search, and compaction checkpoints |
| **Security and protected data** | Secret hygiene, prompt-injection defence, source-read approvals, supply-chain checks, operation verification, Vault, and audit trails |
| **Infrastructure and storage** | Hosting, [AWS](.agents/services/hosting/aws.md) (SSO, secret-backed CLI, SES), Google Cloud, Cloudflare, Coolify, Vercel, Cloudron, containers, DNS, VPNs, local HTTPS, Backblaze B2, IDrive E2, Wasabi, and S3 inventories |
| **Product, business, and finance** | PRDs, validation, roadmaps, onboarding, analytics, monetisation, accounting, QuickFile, receipts, reconciliation, forecasts, invoices, and management reporting |
| **Growth, SEO/GEO, and PR** | Technical SEO, GEO/AI visibility, GSC, keywords, entities, schema, paid ads, CRO, CRM, email, outreach, content, social publishing, journalist research, and coverage tracking |
| **External data and transcription** | Native providers and authorized extraction first, cost-gated GetAnyAPI fallback, and local-first transcription (`python3 .agents/scripts/youtube-transcript.py VIDEO_ID` tries captions then local speech-to-text, with opt-in `--source api` and optional [local speaker diarization](.agents/tools/voice/nemotron-diarization.md); see [transcription guide](.agents/tools/voice/transcription.md)) |
| **Evidence-led reports** | Markdown or JSON canonical sources rendered to styled HTML, PDF, DOCX, or slide profiles via `/report-render` with citations, source cards, and executive summaries ([reports](.agents/reports/general.md) · [`_reports/examples/`](_reports/examples/)) |
| **Design and creative production** | `DESIGN.md` brand systems, UI, [Affinity Studio](.agents/tools/design/affinity.md) ([setup](.agents/tools/design/affinity-setup.md)), Playwright-first browser QA and [Stagehand v4](.agents/tools/browser/stagehand.md), Expo/Swift/Xcode mobile workflows and [opt-in Mobile MCP](.agents/tools/mobile/mobile-mcp.md), Blender/FreeCAD/OpenSCAD 3D/CAD, DaVinci Resolve/Remotion video, Ableton/MIDI audio, and image provenance ([creative production](.agents/workflows/creative-production.md)) |
| **Personal operations** | Calendar, health, macOS diagnostics, productivity, recurring checks, and private local-AI investigations |
| **Extensibility** | Custom agents, security-scanned imported skills, private agent repositories, on-demand MCPs, API helpers, OpenAPI exploration, and project bundles |

The [domain index](.agents/reference/domain-index.md) maps user intent to
specialist guidance. The generated
[capability registry](.agents/reference/capability-registry.md) separately
records runtime readiness requirements.

> **Catalogue is not readiness.** A listed capability may still require local
> deployment, compatible runtime support, installation, configuration,
> authentication, authorization, network reachability, or explicit operator
> approval. aidevops checks these states (`capability-readiness-helper.py query`)
> before provider actions and falls back rather than pretending unavailable
> tooling worked.

### Primary Agents

Start with **Build+** and describe the outcome. OpenCode hides managed
specialists from the default picker while keeping them available to direct
workers. To show the full specialist picker persistently across updates, run
`settings-helper.sh set runtime.opencode.specialist_visibility show` (or set
`AIDEVOPS_SPECIALIST_VISIBILITY=show` during config generation and launch) and
restart the host. See
[interactive capabilities](.agents/reference/interactive-capabilities.md).

| Agent | Focus |
|---|---|
| **3D Modelling** | Editable 3D creation, parametric CAD, reconstruction, configurable products, and rendering |
| **Audio** | Music composition, arrangement, sound design, editing, mixing, and reproducible audio projects |
| **Automate** | Scheduling, dispatch, monitoring, routines, and background orchestration |
| **Build+** | Default coordinator: planning and full-loop delivery across code, apps, systems, CI, releases, and DevOps |
| **Business** | Company operations, strategy, accounting, finance, invoices, and management reporting |
| **Content** | Writing, images, social, multi-channel stories, and [media provider selection](.agents/content/media-generation-providers.md), including [VidLab cost estimates](.agents/content/video-vidlab.md) |
| **Health** | Evidence-aware health, fitness, nutrition, and wellness guidance |
| **Legal** | Legal research, contracts, privacy, compliance, and GDPR guidance |
| **Marketing-Sales** | Campaigns, CRM, email, outreach, paid ads, direct response, and CRO |
| **PR** | Earned media, newsworthiness, journalist research, media lists, and coverage tracking |
| **Private Local AI** | Sensitive investigations using verified privacy-first and local-compute boundaries |
| **Product** | Product strategy, validation, PRDs, roadmaps, onboarding, growth, and analytics |
| **Reports** | Evidence contracts, decision-ready reports, exporters, citations, and routine handoffs |
| **Research** | Technical, market, competitive, and source-grounded research |
| **SEO** | Technical SEO, GEO/AI search, keyword research, content analysis, schema, and search data |
| **Vault** | Protected-data classification, encrypted stores, fleet trust, secure sync, and lock policy |
| **Video** | Editing, compositing, grading, animation, source projects, and verified delivery |

Explore guides with `~/.aidevops/agents/scripts/subagent-index-helper.sh profiles`
(or pass a topic such as `audio`), or run `/skills recommend "TASK"`. For the
optional expanded OpenCode selector, see
[agent configuration](.agents/tools/opencode/opencode.md#maintaining-agent-parity).

## How Work Gets Done

```text
User intent
   ↓
Build+ (interactive) or a directly assigned worker
   ↓
Focused guidance + capability-readiness check
   ↓
Linked worktree, bounded operation, or approved service action
   ↓
Runtime evidence + the narrowest applicable quality gates
   ↓
PR / report / artifact / operational receipt
   ↓
Authority-aware merge, publication, handoff, or follow-up
```

### Full-loop delivery and repository authority

`/full-loop` keeps one interactive owner responsible from implementation through
verification and PR completion using fresh linked worktrees, exact-head checks,
review evidence, protected merge helpers, and durable cleanup receipts.

Repository authority controls the terminal path:

- **Maintained aidevops work:** verified PR, merge, and — only with explicit
  trusted publication intent — immutable snapshot release, postflight, and
  deployment.
- **Other maintained repositories:** verified PR, merge, and guarded
  synchronization of the merged PR base branch.
- **External contributions:** verified ready PR handed to upstream maintainers;
  no unauthorized merge, metadata mutation, or publication.

Releases pin an immutable source snapshot, coordinate through a repository-wide
publisher lane, bind provenance to the exact tag, and reconcile publication and
deployment evidence. See [full-loop](.agents/workflows/full-loop.md),
[Git workflow](.agents/workflows/git-workflow.md), and
[release coordination](.agents/reference/release-lane-coordination.md).

### Pulse, workers, missions, routines, and session messaging

- **Pulse** supervises opted-in repositories: evaluates ready work, merges
  eligible PRs, dispatches workers, diagnoses failures, and recovers stalled
  activity within API and resource budgets.
- **Workers** run issue-scoped tasks in isolated worktrees with scoped authority,
  model routing, runtime limits, and traceable Git outcomes.
- **Missions** decompose larger objectives into milestones and validated
  deliverables with budget tracking and automatic advancement.
- **Routines** turn recurring reports, audits, monitoring, content, outreach, and
  operational checks into scheduled, evidence-bearing workflows.
- **Cross-session bus (`aidevops sessions`)** lets live OpenCode and Antigravity
  sessions on the same machine see what peers are working on and exchange bounded
  asks or notices without manual copy-paste.

Start with [orchestration](.agents/reference/orchestration.md),
[worker discipline](.agents/reference/worker-discipline.md),
[routines](.agents/reference/routines.md), and
[session bus](.agents/reference/session-bus.md).

### Knowledge, planning, and model efficiency

The repository owns durable work: `TODO.md` and `todo/` hold tasks, PRDs, plans,
and verification state; `_knowledge/` holds curated source material; cross-session
memory stores verified solutions and failures with privacy filtering; compaction
checkpoints preserve objective, evidence, blockers, and next actions across long
sessions.

Routing stays provider-neutral through `simple`, `standard`, and `thinking` tiers
mapped to available models and account pools (priority-first by default, with
opt-in provider round-robin per tier). Progressive disclosure, TOON registries,
compact CLI output, exact search, and prompt caching trim wasted context without
hiding required evidence. Optional
[Jev structured decisions](.agents/tools/ai-assistants/jev.md) and
[reversible retrieval/shadow-triage pilots](.agents/tools/ai-assistants/jev-pilots.md)
remain opt-in evaluation experiments with no default routing or hook changes.

See [knowledge plane](.agents/aidevops/knowledge-plane.md),
[memory](.agents/reference/memory.md),
[self-improvement](.agents/reference/self-improvement.md),
[model routing](.agents/tools/context/model-routing.md),
[context efficiency](.agents/reference/context-efficiency.md), and
[model-effort evaluation](.agents/reference/model-effort-evaluation.md).

## Security, Secrets, and Encrypted Vault

aidevops assumes agents can run powerful local and remote commands, so security
gates operate during normal work rather than as a final checklist.

- Credentials live in `aidevops secret` (`gopass` or 600-mode private config),
  never in chat or committed files.
- Prompt-injection scanning treats external content as untrusted data and
  extracts facts without surrendering control.
- Git hooks and wrappers guard canonical branches, secrets, private paths, issue
  authority, signatures, and exact-head merge evidence.
- High-risk destructive operations require confirmation and may require
  independent cross-provider verification.
- Imported skills are scanned before activation; high-severity findings block
  normal installation.
- Source-read approvals are exact-path, digest-bound, session-bound, short-lived,
  and mediated by a root-owned broker.
- Audit logs record security-relevant operations without credential values.

```bash
aidevops secret set NAME
aidevops security
aidevops security status
aidevops security scan
aidevops secret audit-credentials  # Names-only JSON Lines, including tenant stores
aidevops security fix              # Separate interactive terminal only
aidevops source-access status
```

Credential hygiene scans report parser errors, gopass drift, prune candidates,
unsafe permissions, leftover backups, and literal MCP environment secrets without
printing values. Interactive fixes confirm pruning and trash moves on the active
tenant and never probe provider APIs. SSH checks parse `~/.ssh/config` and its
`Include` files as plain text (never `ssh -G`, which executes `Match exec`),
flagging passphrase-less keys, loose permissions, and risky directives by keyword
and line only, and offering confirmed `chmod 600` on owned regular files (never
through symlinks).

### Vault

Vault adds protected-data classes, local encrypted stores, provider-routing
labels, device trust, fleet lock/unlock policy, secure sync guidance, and
approval-aware task metadata. It cannot protect information once decrypted into a
third-party model prompt, and it cannot recover a lost passphrase. Review
[Vault boundaries](.agents/reference/vault.md) before storing protected data.

## Integrations, MCP Servers, and Custom Skills

aidevops combines CLI tools, shell/Python/TypeScript helpers, direct APIs,
OpenAPI exploration, browser automation, and on-demand MCP servers. MCPs stay
disconnected until an approved specialist needs them, reducing idle processes,
tool-schema context, and accidental authority.

Integration families include GitHub, GitLab, Gitea, Forgejo, CI and code quality
platforms, hosting/DNS/cloud/object storage, analytics, email, communications,
social and outreach platforms, accounting, ecommerce, WordPress (including
[Rank Math SEO MCP](.agents/tools/wordpress/rankmath-mcp.md)), documents/OCR,
browser automation, creative apps, Context7, exact code search, OpenAPI search,
local models, and OAuth model-account pools.

### Skills and private agent sources

```bash
aidevops skill add owner/repo
aidevops skill list
aidevops skill check
aidevops skill scan NAME

aidevops sources add /path/to/private-agent-repo
aidevops sources sync
```

Imported skills retain source metadata, pass security scanning, and adapt to
aidevops conventions. Private agent repositories deploy organization- or
client-specific guidance beside the shared framework without publishing it.

| Tier | Location | Purpose |
|---|---|---|
| **Draft** | `~/.aidevops/agents/draft/` | Experimental and evaluation-stage capabilities |
| **Custom** | `~/.aidevops/agents/custom/` | Durable private user or organization capabilities (survives updates) |
| **Shared** | `.agents/` | Reviewed open-source framework capabilities |

## Configuration, Architecture, and Platform Support

### Configuration

| File | Purpose |
|---|---|
| [`~/.config/aidevops/config.jsonc`](.agents/reference/configuration.md) | Framework updates, models, safety, quality, orchestration, and paths |
| [`~/.config/aidevops/settings.json`](.agents/reference/configuration.md) | User preferences and onboarding state |
| `~/.config/aidevops/repos.json` | Registered repositories, platforms, bundles, Pulse, and context metadata |
| `.aidevops.json` | Repository-local feature and workflow configuration |
| `configs/*.json.txt` | Safe committed templates for service configuration |
| `configs/*.json` | Gitignored working service configuration |

```bash
aidevops config list
aidevops config validate
aidevops config set updates.auto_update false
```

Precedence is `AIDEVOPS_*` environment variables, then user configuration, then
built-in defaults.

### Architecture and repository data planes

```text
aidevops/
├── setup.sh                    # Source installer and deployment entry point
├── aidevops.sh                 # CLI implementation
├── AGENTS.md                   # Contributor guidance
├── .agents/
│   ├── AGENTS.md               # Deployed user guide
│   ├── *.md                    # Main agents
│   ├── workflows/              # Reusable operating workflows
│   ├── tools/                  # Cross-domain capabilities
│   ├── services/               # Provider and service integrations
│   ├── reference/              # Shared contracts and policies
│   └── scripts/                # Deterministic helpers and validators
├── .opencode/                  # OpenCode-native plugin tools
├── configs/                    # Safe configuration templates
├── docs/                       # Public documentation and generated metrics
├── templates/                  # Project and user-home templates
├── tests/                      # Framework verification
└── _*/                         # Repository-local data planes
```

| Plane | Purpose |
|---|---|
| `_knowledge/` | Curated, source-identified knowledge for repository work |
| `_cases/` | Structured case material and reusable case evidence |
| `_campaigns/` | Campaign inputs, execution state, and reviewed reusable assets |
| `_inbox/` | Controlled intake and transit before classification |
| `_feedback/` | Product and framework feedback evidence |
| `_projects/` | Non-software project work outside task or campaign planes |
| `_performance/` | Performance evidence and optimization state |
| `_reports/` | Canonical report sources, drafts, examples, and derived outputs |

See [architecture](.agents/aidevops/architecture.md),
[repository layout](.agents/configs/repo-layout-policy.conf), and
[storage lifecycle](.agents/reference/storage-lifecycle.md).

### Requirements and platform support

aidevops is primarily Markdown, shell, Python, and TypeScript/Bun tooling. Cloud
workflows do not require a local GPU; local models, media generation, creative
apps, simulators, and voice pipelines carry their own optional hardware or
licence requirements.

- **Supported host platforms:** macOS 12+ (primary development platform,
  `launchd`), Ubuntu 22.04+, Debian 11+, Fedora 38+, Arch Linux (including
  **Omarchy** on supported hardware), and Windows via WSL2 (`systemd` / `cron`).
  Tools resolve through `PATH` without hardcoded `/usr/bin` roots (compatible
  with non-FHS environments such as NixOS). Native Windows has limited support;
  use WSL2 for full capabilities.
- **Recommended OS starting points:** For local Linux desktops and laptops on
  supported hardware, aidevops recommends **Omarchy** (Arch-based, opinionated
  developer desktop; verify hardware/drivers and rolling-release fit). For Linux
  servers, containers, and reproducible environments, our preferred flavours are
  **Rocky Linux** (general-purpose VPS and bare metal), **Alpine Linux**
  (minimal containers and musl/static appliance workloads), and **NixOS**
  (reproducible dev, CI, and shared team hosts — plus Ubuntu where a platform
  such as Cloudron requires it). See [OS selection](.agents/reference/os-selection.md)
  for full trade-offs and vendor constraints.
- **Runtime dependencies:** Published CLI requires Node.js 20+ (Bun is not
  required for end users; Bun is used for OpenCode plugin development). Setup
  discovers common CLI tools such as `git`, `curl`, `jq`, `fd`, and `ripgrep` and
  installs optional tools only through documented consent-aware paths.

Check [platform support](.agents/reference/platform-support.md) and
[OS selection](.agents/reference/os-selection.md) before relying on OS-specific
tooling.

## Development and Verification

All interactive changes use a linked worktree; canonical `main` or `master`
checkouts remain read-only service mirrors. Full lifecycle:
[Git workflow](.agents/workflows/git-workflow.md).

```bash
./setup.sh --non-interactive
.agents/scripts/linters-local.sh --changed
.agents/scripts/readme-helper.sh check
.agents/scripts/managed-readme-helper.sh check --repo marcusquinn/aidevops --root .
```

Verification follows risk and blast radius: exercise the real user-facing path
where practical, inspect diagnostics or generated evidence, run the narrowest
checks covering changed files first, broaden only when shared contracts or
release scope require it, and bind remote evidence to the exact PR head.

## Troubleshooting

| Symptom | First commands / action |
|---|---|
| **Installation or PATH conflict** | Run `aidevops status`, `aidevops doctor --fix`, then `aidevops update` |
| **Model auth or rate-limit failure** | Run `aidevops model-accounts-pool diagnose`, `status`, `check`, then `rotate PROVIDER` and restart the runtime |
| **Auto-update paused (`deploy_refused` / exit 78)** | Run `aidevops update && aidevops setup --scope source-access` in an interactive terminal and approve `sudo` |
| **Capability listed but unavailable** | Inspect the [capability registry](.agents/reference/capability-registry.md) and owning guide; verify install, auth, reachability, and fallback |
| **Stuck worker, PR, or Pulse cycle** | Start with read-only diagnostics in [worker diagnostics](.agents/reference/worker-diagnostics.md); pending CI is a wait state, not a failure |
| **Security advisory during update** | Review the advisory and run `aidevops security fix` in a separate attached terminal; never paste secrets into chat |

## Documentation

- [Getting Started](.wiki/Getting-Started.md)
- [CLI Reference](.wiki/CLI-Reference.md)
- [Configuration Reference](.agents/reference/configuration.md)
- [Domain Index](.agents/reference/domain-index.md)
- [Capability Registry](.agents/reference/capability-registry.md)
- [Agent Routing](.agents/reference/agent-routing.md)
- [Runtime Launchers](.agents/tools/ai-assistants/runtime-launchers.md)
- [Session Bus](.agents/reference/session-bus.md)
- [Platform Support](.agents/reference/platform-support.md)
- [OS Selection](.agents/reference/os-selection.md)
- [Git Workflow](.agents/workflows/git-workflow.md)
- [Security](.agents/aidevops/security.md)
- [Browser Automation](.agents/tools/browser/browser-automation.md)
- [Blood Browser (opt-in test page automation)](.agents/tools/browser/blood-browser.md)
- [Stagehand v4 (opt-in local browser)](.agents/tools/browser/stagehand.md)
- [Creative Production](.agents/workflows/creative-production.md)
- [Reports](.agents/reports/general.md)
- [Changelog](CHANGELOG.md)

## Contributing, Feedback, and License

**aidevops is free, open source, and always will be.** You do not need to write
code or open a pull request to contribute. The most valuable contribution is
using aidevops on real-world projects and sharing what happened — what broke,
what felt slow or confusing, which prompt or workflow saved tokens, or which
tool integration would help next.

Because aidevops is a collaborative harness, practical discoveries from everyday
use get folded back into shared agents, guards, helpers, and documentation so
everyone spends less time maintaining AI tooling and less money on tokens.

- **Share real-world feedback, ideas, or rough edges:** open a
  [GitHub issue](https://github.com/marcusquinn/aidevops/issues) (or run
  `/log-issue-aidevops` from inside an AI session).
- **Contribute code, guides, or skills:** read [CONTRIBUTING.md](CONTRIBUTING.md),
  work from a safe linked worktree, preserve security and attribution boundaries,
  run the applicable checks, and open a focused pull request with verification
  evidence.

aidevops is licensed under the [MIT License](LICENSE). Free and commercial reuse
is welcome when copyright and licence notices are retained. Derivative
frameworks, automation products, and distinctive workflow reuse should also
follow [ATTRIBUTION.md](ATTRIBUTION.md).

Founded by [Marcus Quinn](https://github.com/marcusquinn) on 9 November 2025.

<!-- aidevops:managed-readme:start -->
<!-- managed by aidevops; refresh with managed-readme-helper.sh sync -->
## Star History

![marcusquinn/aidevops stars over time](docs/assets/star-history.svg)

## Built with aidevops

This project was created and is maintained with
[aidevops.sh](https://aidevops.sh).

[View marcusquinn on GitHub](https://github.com/marcusquinn) ·
[aidevops repository](https://github.com/marcusquinn/aidevops)
<!-- aidevops:managed-readme:end -->
