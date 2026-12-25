<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# aidevops Settings Reference

**File**: `~/.config/aidevops/settings.json` — created by `setup.sh` or `settings-helper.sh init`
**Helper**: `~/.aidevops/agents/scripts/settings-helper.sh`

**Precedence** (highest wins): env var (`AIDEVOPS_*`) → `settings.json` → built-in default

## Settings

### auto_update

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `auto_update.enabled` | boolean | `true` | `AIDEVOPS_AUTO_UPDATE` | Master switch for all auto-updates. |
| `auto_update.interval_minutes` | number | `10` | `AIDEVOPS_UPDATE_INTERVAL` | Minutes between update checks (1–1440). |
| `auto_update.skill_auto_update` | boolean | `true` | `AIDEVOPS_SKILL_AUTO_UPDATE` | Daily skill freshness checks. |
| `auto_update.skill_freshness_hours` | number | `24` | `AIDEVOPS_SKILL_FRESHNESS_HOURS` | Hours between skill checks. |
| `auto_update.tool_auto_update` | boolean | `true` | `AIDEVOPS_TOOL_AUTO_UPDATE` | Periodic tool updates (npm, brew, pip) — idle-only. |
| `auto_update.tool_freshness_hours` | number | `6` | `AIDEVOPS_TOOL_FRESHNESS_HOURS` | Hours between tool checks. |
| `auto_update.tool_idle_hours` | number | `6` | `AIDEVOPS_TOOL_IDLE_HOURS` | Required idle time before tool updates run. |
| `auto_update.openclaw_auto_update` | boolean | `true` | `AIDEVOPS_OPENCLAW_AUTO_UPDATE` | Daily OpenClaw update checks (if installed). |
| `auto_update.openclaw_freshness_hours` | number | `24` | `AIDEVOPS_OPENCLAW_FRESHNESS_HOURS` | Hours between OpenClaw checks. |
| `auto_update.upstream_watch` | boolean | `true` | `AIDEVOPS_UPSTREAM_WATCH` | Daily upstream repo release monitoring. |
| `auto_update.upstream_watch_hours` | number | `24` | `AIDEVOPS_UPSTREAM_WATCH_HOURS` | Hours between upstream checks. |

### supervisor

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `supervisor.pulse_enabled` | boolean | `true` | `AIDEVOPS_SUPERVISOR_PULSE` | Enable pulse scheduler — dispatches workers every `orchestration.pulse_interval_seconds`. |
| `orchestration.pulse_interval_seconds` | number | `180` | -- | Seconds between pulse cycles (30–3600). Default raised from 120 in t2744 to reduce GraphQL pressure. Run `setup.sh --non-interactive` to regenerate the scheduler unit after changing it. `supervisor.pulse_interval_seconds` is DEPRECATED (legacy fallback, t2946). |
| `supervisor.stale_threshold_seconds` | number | `1800` | -- | Seconds before a worker is considered stuck. |
| `supervisor.circuit_breaker_max_failures` | number | `3` | -- | Consecutive failures before dispatch pauses. |
| `supervisor.strategic_review_hours` | number | `4` | -- | Hours between thinking-tier queue health reviews. |
| `supervisor.peak_hours_enabled` | boolean | `false` | `AIDEVOPS_PEAK_HOURS_ENABLED` | Deprecated, ignored. The legacy global cap is retired. |
| `supervisor.peak_hours_start` | number | `5` | `AIDEVOPS_PEAK_HOURS_START` | Deprecated, ignored. |
| `supervisor.peak_hours_end` | number | `11` | `AIDEVOPS_PEAK_HOURS_END` | Deprecated, ignored. |
| `supervisor.peak_hours_tz` | string | `"America/Los_Angeles"` | `AIDEVOPS_PEAK_HOURS_TZ` | Deprecated, ignored. |
| `supervisor.peak_hours_worker_fraction` | number | `0.2` | `AIDEVOPS_PEAK_HOURS_WORKER_FRACTION` | Deprecated, ignored. |

### repo_sync

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `repo_sync.enabled` | boolean | `true` | `AIDEVOPS_REPO_SYNC` | Daily read-only drift report on clean repos; never fetches or pulls canonical checkouts. |
| `repo_sync.schedule` | string | `"daily"` | -- | Check schedule (`daily` only). |

### quality

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `quality.shellcheck_enabled` | boolean | `true` | -- | Run ShellCheck on shell scripts. |
| `quality.sonarcloud_enabled` | boolean | `true` | -- | Run SonarCloud analysis. |
| `quality.write_time_linting` | boolean | `true` | -- | Lint after each edit, not just at commit. |

### runtime.opencode

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `runtime.opencode.astra_context_cap` | boolean | `true` | -- | Manage Astra limits; `false` leaves provider/user metadata untouched. |
| `runtime.opencode.astra_compaction_target` | number | `240000` | -- | Usable input target matching GPT-5.6; `400000` opts into an extended Astra budget and other values fall back to `240000`. |
| `runtime.opencode.gpt6_context_cap` | boolean | `true` | -- | Default GPT-6 Sol/Luna and their Fast variants to ~240K usable input; explicit model limits are preserved unless this is set to `true`. `false` leaves native metadata untouched. |
| `runtime.opencode.v2_compaction_target` | number/false | `240000` | -- | OpenCode 2 usable-input compaction target on models with larger windows; `false` (or any value other than `240000`) keeps native limits. |
| `runtime.opencode.v2_compaction_buffer` | integer | `32000` | -- | Fixed token reserve for managed isolated V2 setup. Existing host buffers are preserved; match any explicit override to `compaction.buffer` (0–100000). |
| `runtime.opencode.specialist_visibility` | string | `"hide"` | `AIDEVOPS_SPECIALIST_VISIBILITY` | OpenCode interactive specialist picker visibility (`"hide"` shows only Build+; `"show"` reveals generated specialist main agents). Survives V2 service restarts and `aidevops update`. |
| `runtime.opencode.denied_external_directories` | array | `[]` | `AIDEVOPS_OPENCODE_DENIED_EXTERNAL_DIRECTORIES` | Opt-in list of external directories denied on OpenCode V2 agents (for example `["/Volumes"]` on macOS, or `["/media", "/mnt"]` on Linux). Tool-permission boundary only, not an OS sandbox. |
| `runtime.opencode.auto_resume_interrupted` | boolean | `false` | `AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED` | Auto-resume actively executing OpenCode V2 root sessions after a service restart or crash via one bounded synthetic wake (`keepalive on` sessions already resume; reporting is always on). |

All models target 240K usable input unless their native window is smaller
(GH#32807). xAI Grok targets 190K, below xAI's 200K long-context price band
(GH#34538). There is no setting for it; an explicit
`provider.<name>.models.<id>.limit.input` overrides it in OpenCode 1, and
`v2_compaction_target` opts OpenCode 2 out of both targets. The next `aidevops update` after that release resets raised values
of these keys (`astra_compaction_target: 400000`, `astra_context_cap`/`gpt6_context_cap`/
`gpt56_context_cap: false`, non-240K `v2_compaction_target`) to the defaults
once, with a backup under `~/.aidevops/config-backups/migrations/`. Opt-outs set
after that are kept.

Use `aidevops astra-context enable` to select the default 240K target and enable
the managed cap. `disable` selects the extended 400K target without clearing an existing native-metadata
opt-out. `status` distinguishes the saved selection from fresh-process config
evidence. Restart OpenCode after changes. These are file-only preferences, read
at startup and retained by normal updates; no environment override is defined.
The CLI/plugin support `AIDEVOPS_SETTINGS_FILE` for isolated probes and tests.
Earlier compaction is not a guarantee of subscription savings.

GPT-6 Sol, Sol Fast, Luna, and Luna Fast default to a ~240K usable-input
compaction budget unless model context/input limits were explicitly set.
Use `aidevops gpt6-context enable` to force the cap over explicit limits;
`disable` restores native provider metadata on the next OpenCode start.
`status` reports the saved setting
and validates nonce-bound fresh-process config evidence without changing global
compaction settings or unrelated models.

Model routing is configured separately through
`configs/model-routing-table.json`; the obsolete `settings.json`
`model_routing` section is removed automatically during updates.

`runtime.opencode.denied_external_directories` is opt-in and defaults to `[]`
(no behavior change when unset). OpenCode V2 defaults `external_directory` to
`allow` and `aidevops opencode` launches with `--auto`, which auto-approves
`ask` rules; only explicit `deny` rules block access. Each configured path
(trailing `/*` or `/**` normalized) adds `deny` rules for both `<path>` and
`<path>/**` before aidevops managed-directory allows, so configured worktree
bases (including on an external volume), `~/.aidevops`, `~/.config/aidevops`,
temp directories, the session's own canonical repository, and registered
repositories (unless `isolate_external_reads` is enabled) continue to work.
Restricted subagents with wildcard external-directory denies (such as
`research-only`) keep their tighter boundary. Root (`/`), `$HOME`, ancestors of
`$HOME`, relative paths, `..`, and interior wildcards are ignored safely. These
rules are an `external_directory` tool-permission boundary, not an OS sandbox
(shell commands are governed separately by command policy).

### onboarding

Tracks onboarding state. Written by `/onboarding`, readable by scripts.

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `onboarding.completed` | boolean | `false` | -- | Whether `/onboarding` has been completed. |
| `onboarding.work_type` | string | `""` | -- | Primary work type (e.g., `"web"`, `"devops"`, `"seo"`, `"wordpress"`). |
| `onboarding.familiarity` | array | `[]` | -- | Concepts the user knows (e.g., `["git", "terminal", "api_keys"]`). |

### wordpress.plugin_defaults

The maker's details for new WordPress plugins (`tools/wordpress/wp-plugin-new.md`).
Empty until the user gives their own: each user is asked once, never handed
another user's details. Saved with `wp-plugin-new-helper.sh save-defaults`.

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `wordpress.plugin_defaults.author` | string | `""` | -- | Author header. |
| `wordpress.plugin_defaults.author_uri` | string | `""` | -- | Author URI and the settings screen's website button. |
| `wordpress.plugin_defaults.contributors` | string | `""` | -- | readme.txt Contributors (WordPress.org usernames). |
| `wordpress.plugin_defaults.donate` | string | `""` | -- | Donate link, or `none`; empty means none. |
| `wordpress.plugin_defaults.github_owner` | string | `""` | -- | GitHub owner for new plugin repos; empty means your login. |

### ui

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `ui.color_output` | boolean | `true` | -- | Colored terminal output. |
| `ui.verbose` | boolean | `false` | -- | Verbose/debug output in scripts. |

### browser

| Key | Type | Default | Env Var | Description |
|-----|------|---------|---------|-------------|
| `browser.playwright_executable` | string | `""` | `AIDEVOPS_PLAYWRIGHT_EXECUTABLE` | Standalone browser (Brave, Chrome, Edge) for managed Playwright, Browser QA, Playwright MCP and `playwright-runtime.mjs`; replaces bundled Chromium without per-script `channel:` edits. Read by non-interactive processes (launchd, auto-update, pulse, GUI-launched MCP clients). Isolated repository-runner probes (`browser-readiness-probe.mjs`) intentionally stay on the target repo's bundled Chromium. |

## Usage

```bash
settings-helper.sh init                          # create with defaults
settings-helper.sh get auto_update.enabled       # read a value
settings-helper.sh set auto_update.enabled false # write a value
settings-helper.sh list                          # all settings
settings-helper.sh validate                      # check file
eval "$(settings-helper.sh export-env)"          # export as env vars
```

From scripts — use the helper (respects env > file > default precedence):

```bash
value=$(~/.aidevops/agents/scripts/settings-helper.sh get auto_update.enabled)
# or direct jq (file only, no env precedence):
value=$(jq -r '.auto_update.enabled' ~/.config/aidevops/settings.json)
```

Edit directly: `${EDITOR:-vi} ~/.config/aidevops/settings.json`

## Migration from Environment Variables

Env vars continue to work as overrides — no migration required. To consolidate, remove `AIDEVOPS_*` exports from your shell config and set values in `settings.json` instead. The `Env Var` column in each table above shows the mapping.

## Retired Peak Hours Policy

The global clock-based cap originated with Anthropic peak-window assumptions,
not an OpenAI capacity contract. All `supervisor.peak_hours_*` settings and their
environment overrides are now inert, including previously enabled configurations.
Existing files need no migration. Resource limits, provider availability, actual
rate-limit signals, and explicit per-repository scheduling remain in force.
