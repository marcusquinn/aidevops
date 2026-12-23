#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# core-routines.sh — Core routine definitions for seeding into routines repos.
# Sourced by init-routines-helper.sh. Do not execute directly.
#
# Each describe_* function accepts $1 = OS name (darwin|linux) and outputs
# OS-appropriate markdown to stdout. The TODO entry format and metadata
# are returned by get_core_routine_entries().

# ---------------------------------------------------------------------------
# get_core_routine_entries
# Outputs one line per core routine in pipe-delimited format:
#   id|enabled|title|schedule|estimate|script|type|timezone (optional)
# ---------------------------------------------------------------------------
get_core_routine_entries() {
	cat <<'ENTRIES'
r901|x|Supervisor pulse — dispatch tasks across repos|repeat:persistent|~1m|scripts/pulse-wrapper.sh|script
r902|x|Auto-update — check for framework updates|repeat:cron(*/10 * * * *)|~30s|bin/aidevops-auto-update|script
r903|x|Process guard — kill runaway processes|repeat:cron(*/1 * * * *)|~5s|scripts/process-guard-helper.sh kill-runaways|script
r904|x|Worker watchdog — monitor headless workers|repeat:cron(*/2 * * * *)|~10s|scripts/worker-watchdog.sh --check|script
r905|x|Memory pressure monitor|repeat:cron(*/1 * * * *)|~5s|scripts/memory-pressure-monitor.sh|script
r906|x|Repo sync — pull latest across repos|repeat:daily(@19:00)|~5m|bin/aidevops-repo-sync|script
r907|x|Contribution watch — monitor FOSS activity|repeat:cron(0 * * * *)|~30s|scripts/contribution-watch-helper.sh scan|script
r908|x|Profile README update|repeat:cron(0 * * * *)|~30s|scripts/profile-readme-helper.sh update|script
r909|x|Screen time snapshot|repeat:cron(0 */6 * * *)|~10s|scripts/screen-time-helper.sh snapshot|script
r910|x|Skills sync — refresh agent skills|repeat:cron(*/5 * * * *)|~15s|bin/aidevops-skills-sync|script
r911|x|OAuth token refresh|repeat:cron(*/30 * * * *)|~10s|scripts/oauth-pool-helper.sh refresh|script
r912| |Dashboard server|repeat:persistent|~0s|server/index.ts|service
r913|x|Weekly opencode DB maintenance|repeat:weekly(sun@04:00)|~2m|scripts/opencode-db-maintenance-helper.sh auto|script
r914|x|Repo aidevops health — bump stale .aidevops.json, detect drift|repeat:daily(@03:30)|~2m|scripts/repo-aidevops-health-helper.sh run|script
r915|x|Pulse check — worker utilisation and self-improvement recommendations|repeat:daily(@06:20)|~5m|scripts/pulse-check-helper.sh apply|script
r916|x|Cloudron packages — check upstream releases|repeat:daily(@01:30)|~2m|scripts/cloudron-package-monitor-helper.sh upstream --apply|script|UTC
r917|x|Cloudron packages — audit compatibility|repeat:weekly(sun@07:40)|~5m|scripts/cloudron-package-monitor-helper.sh compatibility --apply|script
r918|x|Observability retention — archive bounded runtime evidence|repeat:daily(@03:10)|~2m|scripts/observability-helper.sh retention-maintenance --apply --max-partitions 20 --max-duration-seconds 120|script
r919|x|Private mirror upstream sync|repeat:daily(@20:00)|~5m|scripts/mirror-sync-helper.sh sync|script
r920|x|Memory audit — mine actionable learning patterns|repeat:daily(@04:00)|~2m|scripts/memory-audit-pulse.sh run --quiet|script
r921|x|README badges — remediate managed repo drift|repeat:weekly(sun@08:10)|~5m|scripts/badges-sync-helper.sh --apply --json|script
r922|x|Storage hygiene — reclaim tmp, worktrees, OpenCode DBs, observability|repeat:daily(@05:30)|~10m|scripts/storage-cleanup-helper.sh all --apply|script
r923|x|Cert watch — CT issuance and CAA audit for operated domains|repeat:daily(@06:40)|~3m|scripts/cert-watch-helper.sh run --apply|script
r924|x|Cloudron releases — process signed approvals|repeat:cron(*/30 * * * *)|~3m|scripts/cloudron-release-approval-helper.sh process --apply|script
ENTRIES
	return 0
}

# ---------------------------------------------------------------------------
# _is_darwin_os <os>
# Returns 0 when the routine description target is macOS.
# ---------------------------------------------------------------------------
_is_darwin_os() {
	local os="$1"
	if [[ "$os" == "darwin" ]]; then
		return 0
	fi
	return 1
}

# ---------------------------------------------------------------------------
# _platform_footnote <os>
# Outputs a cross-platform reference footnote for the other OS.
# ---------------------------------------------------------------------------
_platform_footnote() {
	local os="$1"
	if _is_darwin_os "$os"; then
		cat <<'FOOT'

---

> **Cross-platform note (Linux):** On Linux, this routine runs as a systemd
> timer/service unit instead of a launchd plist. Use `systemctl --user status`
> and `journalctl --user -u` for diagnostics. Timer units are in
> `~/.config/systemd/user/`. See `setup.sh` for the systemd installation path.
FOOT
	else
		cat <<'FOOT'

---

> **Cross-platform note (macOS):** On macOS, this routine runs as a launchd
> plist instead of a systemd unit. Use `launchctl list` and check
> `~/Library/LaunchAgents/` for diagnostics. Plist names follow the
> `sh.aidevops.*` or `com.aidevops.*` convention.
FOOT
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _scheduler_row <os> <interval_sec> <plist_label> <systemd_unit>
# Outputs the Scheduler row for the Schedule table.
# ---------------------------------------------------------------------------
_scheduler_row() {
	local os="$1"
	local interval_sec="$2"
	local plist_label="$3"
	local systemd_unit="$4"
	if _is_darwin_os "$os"; then
		echo "| Scheduler | launchd \`${plist_label}\` (StartInterval: ${interval_sec}) |"
	else
		echo "| Scheduler | systemd \`${systemd_unit}.timer\` (OnUnitActiveSec=${interval_sec}s) |"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _scheduler_row_calendar <os> <calendar_desc> <plist_label> <systemd_unit>
# Outputs the Scheduler row for calendar-based schedules.
# ---------------------------------------------------------------------------
_scheduler_row_calendar() {
	local os="$1"
	local calendar_desc="$2"
	local plist_label="$3"
	local systemd_unit="$4"
	if _is_darwin_os "$os"; then
		echo "| Scheduler | launchd \`${plist_label}\` (${calendar_desc}) |"
	else
		echo "| Scheduler | systemd \`${systemd_unit}.timer\` (OnCalendar=${calendar_desc}) |"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _scheduler_row_pulse <repeat_expression>
# Outputs the scheduler row for routines evaluated by the supervisor Pulse.
# ---------------------------------------------------------------------------
_scheduler_row_pulse() {
	local repeat_expression="$1"
	echo "| Scheduler | Supervisor Pulse evaluates version-controlled \`${repeat_expression}\` |"
	return 0
}

# ---------------------------------------------------------------------------
# _pulse_diag_commands <os>
# Outputs diagnostics for the real shared Pulse scheduler and routine state.
# ---------------------------------------------------------------------------
_pulse_diag_commands() {
	local os="$1"
	if _is_darwin_os "$os"; then
		cat <<'EOF'
- `launchctl print "gui/${UID}/com.aidevops.aidevops-supervisor-pulse"` — shared Pulse service health
EOF
	else
		cat <<'EOF'
- `systemctl --user status aidevops-supervisor-pulse.timer aidevops-supervisor-pulse.service` — shared Pulse scheduler health
EOF
	fi
	cat <<'EOF'
- `jq '.r916, .r917, .r918' ~/.aidevops/.agent-workspace/pulse/routine-state.json` — last-run state
- `aidevops status` — framework and supervisor overview
EOF
	return 0
}

# ---------------------------------------------------------------------------
# _scheduler_row_pulse_on_linux <os> <schedule_desc> <plist_label> <darwin_detail>
# macOS: launchd row (identical to _scheduler_row/_scheduler_row_calendar).
# Linux: no dedicated systemd unit exists; the supervisor Pulse evaluates it.
# ---------------------------------------------------------------------------
_scheduler_row_pulse_on_linux() {
	local os="$1"
	local schedule_desc="$2"
	local plist_label="$3"
	local darwin_detail="$4"
	if _is_darwin_os "$os"; then
		echo "| Scheduler | launchd \`${plist_label}\` (${darwin_detail}) |"
	else
		echo "| Scheduler | Supervisor Pulse evaluates this routine (${schedule_desc}); no dedicated systemd unit |"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _diag_commands_pulse_on_linux <os> <plist_label> <routine_id>
# macOS: same output as _diag_commands. Linux: shared Pulse scheduler checks.
# ---------------------------------------------------------------------------
_diag_commands_pulse_on_linux() {
	local os="$1"
	local plist_label="$2"
	local routine_id="$3"
	if _is_darwin_os "$os"; then
		_diag_commands "$os" "$plist_label" ""
	else
		cat <<EOF
- \`systemctl --user status aidevops-supervisor-pulse.timer aidevops-supervisor-pulse.service\` — shared Pulse scheduler health
- \`jq '.${routine_id}' ~/.aidevops/.agent-workspace/pulse/routine-state.json\` — last-run state
EOF
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _diag_commands <os> <plist_label> <systemd_unit>
# Outputs OS-specific diagnostic commands.
# ---------------------------------------------------------------------------
_diag_commands() {
	local os="$1"
	local plist_label="$2"
	local systemd_unit="$3"
	if _is_darwin_os "$os"; then
		cat <<EOF
- \`launchctl list | grep ${plist_label##*.}\` — PID and exit status
- \`log show --predicate 'subsystem == "com.apple.launchd"' --last 5m | grep ${plist_label##*.}\` — recent launches
EOF
	else
		cat <<EOF
- \`systemctl --user status ${systemd_unit}\` — unit status and recent logs
- \`journalctl --user -u ${systemd_unit} --since '5 min ago'\` — recent output
EOF
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Core routine descriptions — one function per routine.
# Each accepts $1 = OS (darwin|linux) and outputs markdown to stdout.
# ---------------------------------------------------------------------------

describe_r901() {
	local os="${1:-darwin}"
	cat <<EOF
# r901: Supervisor pulse

## Overview

The heartbeat of aidevops autonomous operations. Every 2 minutes, the pulse
scans all \`pulse: true\` repos in \`repos.json\`, evaluates open tasks and issues,
and dispatches headless workers to implement them.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 2 minutes |
| Type | script |
| Expected duration | ~1 minute |
| Script | \`scripts/pulse-wrapper.sh\` |
$(_scheduler_row "$os" 120 "com.aidevops.aidevops-supervisor-pulse" "aidevops-supervisor-pulse")

## What it does

1. Reads \`repos.json\` for pulse-enabled repos (respects \`pulse_hours\`, \`pulse_expires\`)
2. For each repo: checks open GitHub issues, TODO.md tasks, and enabled routines
3. Applies tier routing (\`tier:simple\` → Haiku, \`tier:standard\` → Sonnet, \`tier:thinking\` → Opus)
4. Dispatches headless workers via \`headless-runtime-helper.sh\`
5. Enforces concurrency limits (max workers per repo, global cap)
6. Evaluates and dispatches due routines from \`## Routines\` sections

## What to check

- \`~/.aidevops/.agent-workspace/cron/pulse/\` — execution logs
$(_diag_commands "$os" "com.aidevops.aidevops-supervisor-pulse" "aidevops-supervisor-pulse")
- \`gh pr list\` across pulse repos — PRs being created by workers
- \`routine-log-helper.sh status\` — last run metrics
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r902() {
	local os="${1:-darwin}"
	cat <<EOF
# r902: Auto-update

## Overview

Keeps the aidevops framework current by checking for new versions every
10 minutes. When an update is available, runs \`setup.sh --non-interactive\`
to deploy new agents, scripts, and configurations without interrupting
active sessions.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 10 minutes |
| Type | script |
| Expected duration | ~30 seconds (check only), ~2 minutes (when updating) |
| Script | \`bin/aidevops-auto-update\` (wraps \`aidevops auto-update check\`) |
$(_scheduler_row "$os" 600 "com.aidevops.aidevops-auto-update" "aidevops-auto-update")

## What it does

1. Runs \`git fetch\` on the aidevops repo
2. Compares local HEAD with remote HEAD
3. If behind: pulls changes and runs \`setup.sh --non-interactive\`
4. Deploys updated agents, scripts, configs to \`~/.aidevops/agents/\`
5. Reports update status in the session greeting cache

## What to check

- Session greeting shows current version
- \`~/.aidevops/agents/VERSION\` — deployed version
$(_diag_commands "$os" "com.aidevops.aidevops-auto-update" "aidevops-auto-update")
- \`git -C ~/Git/aidevops log --oneline -3\` — recent updates
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r903() {
	local os="${1:-darwin}"
	cat <<EOF
# r903: Process guard

## Overview

Prevents runaway AI processes from consuming excessive resources. Checks
every 30 seconds for processes that exceed time or memory limits and
terminates them gracefully.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 30 seconds |
| Type | script |
| Expected duration | ~5 seconds |
| Script | \`scripts/process-guard-helper.sh kill-runaways\` |
$(_scheduler_row "$os" 30 "sh.aidevops.process-guard" "aidevops-process-guard")

## What it does

1. Scans for AI runtime processes (opencode, shellcheck, node workers) using \`pgrep\`
2. Skips TTY-attached processes (interactive user sessions are never killed)
3. Checks wall-clock runtime against configurable limits per process type
4. Checks RSS memory usage against configurable thresholds
5. Sends SIGTERM to processes exceeding limits (graceful shutdown)
6. Escalates to SIGKILL after 1 second if process does not exit
7. Reaps orphan shellcheck processes (ppid=1, alive >120s)
8. Logs kills to \`~/.aidevops/logs/process-guard.log\`

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| \`AIDEVOPS_DEVICE_PROFILE\` | \`shared\` (\`safety.device_profile\`) | Host profile: \`shared\` (laptops/desktops/shared hosts) or \`dedicated\` (runners/servers) |
| \`CHILD_RSS_LIMIT_KB\` | Auto from host RAM & profile | Max RSS per child process (\`shared\`: 15% RAM clamped 1–8 GB; \`dedicated\`: 25% clamped 2–16 GB; override via \`safety.child_rss_limit_mb\` or env) |
| \`OPENCODE_V2_SERVICE_RSS_LIMIT_KB\` | Auto from host RAM & profile | Graceful-restart RSS ceiling for the registered shared OpenCode V2 service (\`shared\`: 20% RAM clamped 2–12 GB; \`dedicated\`: 30% clamped 3–24 GB; override via \`safety.v2_service_rss_limit_mb\` or env) |
| \`CHILD_RUNTIME_LIMIT\` | 7200 (2h) | Max runtime in seconds |
| \`SHELLCHECK_RSS_LIMIT_KB\` | 524288 (512MB) | ShellCheck-specific RSS limit |
| \`SHELLCHECK_RUNTIME_LIMIT\` | 120 (2min) | ShellCheck-specific runtime limit |
| \`SESSION_COUNT_WARN\` | 5 | Warn when interactive session count exceeds this |

## What to check

- \`~/.aidevops/logs/process-guard.log\` — kill log (stdout + stderr)
$(_diag_commands "$os" "sh.aidevops.process-guard" "aidevops-process-guard")
- \`process-guard-helper.sh scan\` — one-shot scan showing monitored processes
- \`process-guard-helper.sh sessions\` — count of interactive sessions
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r904() {
	local os="${1:-darwin}"
	cat <<EOF
# r904: Worker watchdog

## Overview

Monitors headless worker sessions dispatched by the pulse. Detects stalled,
crashed, or zombie workers and takes corrective action. Ensures workers
don't hold worktree locks indefinitely.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 2 minutes |
| Type | script |
| Expected duration | ~10 seconds |
| Script | \`scripts/worker-watchdog.sh --check\` |
$(_scheduler_row_pulse_on_linux "$os" "every 2 minutes" "sh.aidevops.worker-watchdog" "StartInterval: 120")

## What it does

1. Reads active worker state from \`~/.aidevops/.agent-workspace/tmp/\`
2. Checks if worker PIDs are still alive
3. Detects stalled workers (no output for configurable timeout)
4. Cleans up orphaned worktree locks
5. Posts kill/timeout comments on GitHub issues for failed workers
6. Updates dispatch state so the pulse can retry

## Failure modes detected

| Mode | Signal | Action |
|------|--------|--------|
| CPU idle | Tree CPU < threshold for idle timeout (default 5 min) | Kill — worker stuck in file-watcher |
| Progress stall | No log growth for progress timeout (default 10 min) | Kill — worker stuck on API or rate-limited |
| Zero-commit thrash | Running >1h with >120 messages but 0 commits | Kill + \`status:blocked\` |
| Runtime ceiling | Elapsed > max runtime (default 3h) | Kill — prevents infinite loops |
| Provider backoff | Provider hit auth_error or rate-limit | Kill immediately |

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| \`WORKER_IDLE_TIMEOUT\` | 300 | Seconds of low CPU before idle kill |
| \`WORKER_IDLE_CPU_THRESHOLD\` | 5 | CPU% below this = idle |
| \`WORKER_PROGRESS_TIMEOUT\` | 600 | Seconds without log growth = stuck |
| \`WORKER_THRASH_ELAPSED_THRESHOLD\` | 3600 | Min runtime before zero-commit thrash check |
| \`WORKER_THRASH_MESSAGE_THRESHOLD\` | 120 | Min messages for thrash check |
| \`WORKER_MAX_RUNTIME\` | 10800 | Hard ceiling in seconds (3h) |
| \`WORKER_DRY_RUN\` | false | Log but don't kill (for testing) |

## What to check

- \`~/.aidevops/.agent-workspace/tmp/session-*\` — active worker sessions
$(_diag_commands_pulse_on_linux "$os" "sh.aidevops.worker-watchdog" r904)
- \`~/.aidevops/logs/worker-watchdog.log\` — watchdog action log
- GitHub issue comments — kill notifications from watchdog
- \`routine-log-helper.sh status\` — watchdog run history
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r905() {
	local os="${1:-darwin}"
	local mem_check_cmd mem_monitor
	if _is_darwin_os "$os"; then
		mem_check_cmd="\`memory_pressure\` command — current system pressure"
		mem_monitor="Activity Monitor → Memory tab — pressure graph"
	else
		mem_check_cmd="\`free -h\` — current memory usage"
		mem_monitor="\`htop\` or \`cat /proc/meminfo\` — detailed memory stats"
	fi
	cat <<EOF
# r905: Memory pressure monitor

## Overview

Tracks system memory pressure to prevent OOM conditions during heavy
AI workloads. Logs memory snapshots and can trigger worker throttling
when pressure is high.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 60 seconds |
| Type | script |
| Expected duration | ~5 seconds |
| Script | \`scripts/memory-pressure-monitor.sh\` |
$(_scheduler_row "$os" 60 "sh.aidevops.memory-pressure-monitor" "aidevops-memory-pressure-monitor")

## What it does

1. Reads system memory pressure level (nominal/warn/critical)
2. Logs memory statistics (free, active, wired/cached, compressed/swap)
3. At warn level: reduces pulse concurrency limits
4. At critical level: pauses new worker dispatches
5. Writes pressure state for other routines to read

## What to check

- ${mem_check_cmd}
- ${mem_monitor}
$(_diag_commands "$os" "sh.aidevops.memory-pressure-monitor" "aidevops-memory-pressure-monitor")
- \`~/.aidevops/.agent-workspace/cron/memory-pressure/\` — pressure logs
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r906() {
	local os="${1:-darwin}"
	cat <<EOF
# r906: Repo sync

## Overview

Keeps all registered repos up to date by pulling latest changes daily.
Runs at 19:00 local time to sync before overnight pulse operations.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 19:00 |
| Type | script |
| Expected duration | ~5 minutes (depends on repo count) |
| Script | \`bin/aidevops-repo-sync\` (wraps \`aidevops repo-sync check\`) |
$(_scheduler_row_calendar "$os" "StartCalendarInterval: Hour=19, Minute=0" "sh.aidevops.repo-sync" "aidevops-repo-sync")

## What it does

1. Reads all repos from \`~/.config/aidevops/repos.json\`
2. Reads each default remote branch with \`git ls-remote\`
3. Reports repos that differ from their remote default branch
4. Leaves canonical HEAD, index, refs, tracked and untracked files unchanged
5. Skips repos with uncommitted changes (safety)

## What to check

$(_diag_commands "$os" "sh.aidevops.repo-sync" "aidevops-repo-sync")
- \`git -C <repo> status --short --branch\` — local state and reported drift
- \`~/.config/aidevops/repos.json\` — registered repos
- Repos with \`local_only: true\` are still synced locally (no fetch)
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r919() {
	local os="${1:-darwin}"
	cat <<EOF
# r919: Private mirror upstream sync

Daily at 20:00, synchronises only registered private mirrors with a string
\`mirror_upstream\` slug and without \`mirror_sync: false\`. All merge work is
isolated in a disposable temporary repository; canonical checkouts are read-only.

Runs \`mirror-sync-helper.sh sync\`. Fast-forward pushes go only to the mirror;
divergence creates a dated sync branch and merges without force. Conflicts leave
the mirror default branch unchanged. Inspect \`mirror-sync-helper.sh status\`.
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r920() {
	local os="${1:-darwin}"
	cat <<EOF
# r920: Memory audit

Runs the local memory hygiene and improvement scan once daily. The scan only
files bounded, deduplicated follow-up work for review; it never writes to a
canonical checkout.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 04:00 |
| Type | script |
| Expected duration | ~2 minutes |
| Script | \`scripts/memory-audit-pulse.sh run --quiet\` |
$(_scheduler_row_pulse_on_linux "$os" "daily at 04:00" "sh.aidevops.memory-audit" "StartCalendarInterval: Hour=4, Minute=0")

## What to check

- \`memory-audit-pulse.sh status\` — last successful audit and interval
- \`memory-audit-pulse.sh run --dry-run --force\` — candidate and routing preview
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r907() {
	local os="${1:-darwin}"
	cat <<EOF
# r907: Contribution watch

## Overview

Monitors external FOSS repos where we've contributed (issues, PRs, comments).
Detects new activity that needs a reply — review requests, comment threads,
merge notifications.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every hour |
| Type | script |
| Expected duration | ~30 seconds |
| Script | \`scripts/contribution-watch-helper.sh scan\` |
$(_scheduler_row "$os" 3600 "sh.aidevops.contribution-watch" "aidevops-contribution-watch")

## What it does

1. Reads repos with \`contributed: true\` from \`repos.json\`
2. Checks GitHub notifications for those repos
3. Filters for actionable items (review requests, mentions, replies)
4. Excludes managed \`pulse: true\` repos (handled by the pulse)
5. Reports items needing attention

## What to check

- \`gh notification list\` — pending notifications
$(_diag_commands "$os" "sh.aidevops.contribution-watch" "aidevops-contribution-watch")
- Repos with \`contributed: true\` in \`repos.json\`
- \`~/.aidevops/.agent-workspace/cron/contribution-watch/\` — scan logs
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r908() {
	local os="${1:-darwin}"
	cat <<EOF
# r908: Profile README update

## Overview

Keeps the GitHub profile README current with recent activity, stats,
and project highlights. Runs hourly to reflect latest contributions.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every hour |
| Type | script |
| Expected duration | ~30 seconds |
| Script | \`scripts/profile-readme-helper.sh update\` |
$(_scheduler_row "$os" 3600 "sh.aidevops.profile-readme-update" "aidevops-profile-readme-update")

## What it does

1. Collects recent commit activity across repos
2. Gathers GitHub stats (contributions, streaks, languages)
3. Updates the profile README with current data
4. Commits and pushes if content changed

## What to check

- GitHub profile page — README content
$(_diag_commands "$os" "sh.aidevops.profile-readme-update" "aidevops-profile-readme-update")
- \`git -C ~/Git/<username> log --oneline -3\` — recent README updates
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r909() {
	local os="${1:-darwin}"
	local screen_time_check
	if _is_darwin_os "$os"; then
		screen_time_check="System Settings → Screen Time — raw data; \`~/.aidevops/.agent-workspace/observability/screen-activity.jsonl\` — input-activity intervals from the per-minute \`sh.aidevops.screen-activity-sampler\` (HIDIdleTime, same 5-minute idle rule as Linux); \`screen-time-helper.sh input-stats\`"
	else
		screen_time_check="\`~/.aidevops/.agent-workspace/observability/screen-activity.jsonl\` — input-activity intervals from the per-minute \`aidevops-screen-activity-sampler\` (no native Screen Time on Linux); \`screen-time-helper.sh profile-stats\` reports \`unavailable\` until it has samples"
	fi
	cat <<EOF
# r909: Screen time snapshot

## Overview

Captures periodic screen time data for productivity tracking and
session analytics. Runs every 6 hours.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 6 hours |
| Type | script |
| Expected duration | ~10 seconds |
| Script | \`scripts/screen-time-helper.sh snapshot\` |
$(_scheduler_row "$os" 21600 "sh.aidevops.screen-time-snapshot" "aidevops-screen-time-snapshot")

## What it does

1. Captures active app usage durations (macOS Screen Time API or process sampling)
2. Logs development tool usage (IDE, terminal, browser)
3. Stores snapshots for trend analysis
4. Data stays local — never uploaded

## What to check

- ${screen_time_check}
$(_diag_commands "$os" "sh.aidevops.screen-time-snapshot" "aidevops-screen-time-snapshot")
- \`~/.aidevops/.agent-workspace/cron/screen-time/\` — snapshot logs
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r910() {
	local os="${1:-darwin}"
	cat <<EOF
# r910: Skills sync

## Overview

Refreshes agent skill definitions every 5 minutes. Ensures newly added
or updated skills are available to all runtimes without requiring a
full setup run.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 5 minutes |
| Type | script |
| Expected duration | ~15 seconds |
| Script | \`bin/aidevops-skills-sync\` (wraps \`aidevops skill generate\`) |
$(_scheduler_row_pulse_on_linux "$os" "every 5 minutes" "sh.aidevops.skills-sync" "StartInterval: 300")

## What it does

1. Checks for new or modified skill definitions in \`~/.aidevops/agents/\`
2. Regenerates SKILL.md files if source agents changed
3. Updates skill symlinks for runtime discovery
4. Lightweight — only processes changed files

## What to check

$(_diag_commands_pulse_on_linux "$os" "sh.aidevops.skills-sync" r910)
- \`~/.config/Claude/skills/\` — skill symlinks
- \`ls ~/.aidevops/agents/*/SKILL.md\` — generated skill files
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r911() {
	local os="${1:-darwin}"
	cat <<EOF
# r911: OAuth token refresh

## Overview

Refreshes OAuth tokens for AI provider accounts (Anthropic, OpenAI) to
maintain authenticated sessions. Runs every 30 minutes to stay ahead
of token expiry.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 30 minutes |
| Type | script |
| Expected duration | ~10 seconds |
| Script | \`scripts/oauth-pool-helper.sh refresh\` |
$(_scheduler_row "$os" 1800 "sh.aidevops.token-refresh" "aidevops-token-refresh")

## What it does

1. Iterates through configured provider accounts
2. Checks token expiry timestamps
3. Refreshes tokens that are within the renewal window
4. Rotates to next account in pool if refresh fails
5. Updates credential store with new tokens

## What to check

- \`oauth-pool-helper.sh status\` — account pool health
$(_diag_commands "$os" "sh.aidevops.token-refresh" "aidevops-token-refresh")
- \`~/.aidevops/.agent-workspace/cron/token-refresh/\` — refresh logs
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r912() {
	local os="${1:-darwin}"
	local status_cmd
	if _is_darwin_os "$os"; then
		status_cmd="\`launchctl list | grep dashboard\` — process status"
	else
		status_cmd="No systemd unit is installed (routine disabled; legacy \`aidevops-dashboard\` units are removed by setup)"
	fi
	cat <<EOF
# r912: Dashboard server

## Overview

Persistent web dashboard providing a real-time view of aidevops operations —
repo health, worker status, routine metrics, and task progress.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Persistent (always running) |
| Type | service |
| Expected duration | Continuous |
| Script | \`server/index.ts\` |
$(_scheduler_row_pulse_on_linux "$os" "routine disabled" "com.aidevops.dashboard" "KeepAlive: true")

## What it does

1. Serves a web UI on localhost
2. Aggregates data from repos.json, routine state, worker sessions
3. Displays real-time worker activity and pulse dispatch status
4. Shows routine execution history and health metrics
5. Provides quick links to GitHub issues and PRs

## What to check

- Browser: \`http://localhost:<port>\` — dashboard UI
- ${status_cmd}
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r913() {
	local os="${1:-darwin}"
	cat <<EOF
# r913: Weekly opencode DB maintenance

## Overview

Periodic SQLite maintenance for the opencode session database
(\`~/.local/share/opencode/opencode.db\`) to reduce "database is locked"
errors under concurrent session load.

opencode stores session state in SQLite with WAL journaling. Each process
opens multiple DB connections (read-pool + writer), so even a single TUI
already creates multi-writer contention at the SQLite layer. As the DB
grows (1 GB+ is common for active users), individual write transactions
exceed the compiled busy_timeout (5s) and surface as session-halting
\`SQLITE_BUSY\` errors.

This routine cannot fix the architectural problem — that requires upstream
changes in opencode (tracked in anomalyco/opencode #21215, #20935, #21579).
It DOES minimise lock-hold time by keeping the DB compact and the WAL
truncated.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Weekly, Sunday 04:00 local |
| Type | script |
| Expected duration | ~2 minutes (when VACUUM runs) |
| Script | \`scripts/opencode-db-maintenance-helper.sh auto\` |
$(_scheduler_row_calendar "$os" "StartCalendarInterval: Weekday=0, Hour=4, Minute=0" "sh.aidevops.opencode-db-maintenance" "aidevops-opencode-db-maintenance")

## What it does

1. Checks if opencode is installed (\`~/.local/share/opencode/opencode.db\` exists)
   — silent no-op if not, so users who don't use opencode see no errors
2. Refuses to run if any opencode processes are active (safety)
3. Runs \`PRAGMA wal_checkpoint(TRUNCATE)\` — folds pending writes into main DB
4. Runs \`PRAGMA optimize\` — refreshes query planner statistics
5. Runs \`VACUUM\` if free-page fraction >10% or DB larger than 500 MB
6. Records outcome in state file for throttling next run

## Safety

- **Never runs with active opencode processes** — maintenance requires
  exclusive DB access. If the Sunday 04:00 slot has live sessions, the
  run is skipped with a log entry.
- **Throttled** — \`auto\` mode skips if the last successful run was less
  than 6 days ago (\`AUTO_MIN_SECONDS_BETWEEN\`).
- **No data loss** — VACUUM rewrites the DB file but preserves all rows.
  Failure mid-VACUUM is recovered by SQLite's journal.

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| \`VACUUM_FREELIST_THRESHOLD\` | 0.10 | Fraction of free pages triggering VACUUM |
| \`FORCE_VACUUM_SIZE_MB\` | 500 | Always VACUUM above this size (MB) |
| \`AUTO_MIN_SECONDS_BETWEEN\` | 518400 | Seconds between auto runs (6 days) |

## Manual invocation

\`\`\`bash
# See current DB stats without mutating:
opencode-db-maintenance-helper.sh report

# Dry check — is maintenance safe to run now?
opencode-db-maintenance-helper.sh check

# Run now (only if no opencode sessions active):
opencode-db-maintenance-helper.sh maintain

# Run now even with active sessions (risks SQLITE_BUSY in those sessions):
opencode-db-maintenance-helper.sh maintain --force
\`\`\`

## What to check

- \`~/.aidevops/.agent-workspace/work/opencode-maintenance/last-run.json\` —
  last run outcome, duration, bytes reclaimed
- \`~/.aidevops/.agent-workspace/work/opencode-maintenance/maintenance.log\` —
  run history
$(_diag_commands "$os" "sh.aidevops.opencode-db-maintenance" "aidevops-opencode-db-maintenance")
- \`opencode-db-maintenance-helper.sh report\` — current DB state

## Related upstream issues

- anomalyco/opencode #21215 — SQLITE_BUSY on concurrent sessions
- anomalyco/opencode #21000 — Bash tool hangs on massive output, locks DB
- anomalyco/opencode #20935 — Per-session-tree sharding (architectural fix)
- anomalyco/opencode #21579 — Harden per-session SQLite sharding (PR)
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r914() {
	local os="${1:-darwin}"
	cat <<EOF
# r914: Repo aidevops health keeper

## Overview

Daily drift-keeper for the \`~/.config/aidevops/repos.json\` registry.

Three drift classes are silent by default — they only surface when someone
audits by hand. r914 closes that gap:

1. **Stale-version bump** (autonomous, safe). Repos whose \`.aidevops.json\`
   is older than the currently-installed framework get a one-commit version
   bump on their default branch.
2. **Missing-folder detection** (human-gated). Registry entries pointing at
   deleted folders are surfaced as \`needs-maintainer-review\` issues for
   re-clone / removal / archival.
3. **No-init detection** (human-gated). Git repos in \`git_parent_dirs[]\`
   that are not in \`initialized_repos[]\` and have no \`.aidevops.json\`
   or \`.aidevops-skip\` marker are surfaced the same way.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 03:30 |
| Type | script |
| Expected duration | ~2 minutes (depends on repo count) |
| Script | \`scripts/repo-aidevops-health-helper.sh run\` |
$(_scheduler_row_calendar "$os" "StartCalendarInterval: Hour=3, Minute=30" "sh.aidevops.repo-aidevops-health" "aidevops-repo-aidevops-health")

## What it does

1. Reads \`~/.config/aidevops/repos.json\` and the current framework \`VERSION\`.
2. For each \`initialized_repos[]\` entry whose path exists and \`.aidevops.json\`
   is older than the installed framework: rewrite with \`jq\`, commit on the
   default branch with message \`chore: bump .aidevops.json to v<new> (r914)\`,
   push (skipped when \`local_only: true\`).
3. For each entry whose path is missing and not \`archived: true\`: flag for
   human triage (MVP logs only; issue filing in follow-up).
4. For each untracked git repo in \`git_parent_dirs[]\` without a
   \`.aidevops-skip\` marker or \`.aidevops.json\`: flag for human triage.

## Safety rails

- Skips any repo with uncommitted changes (\`git status --porcelain\`).
- Skips repos not on their default branch (no branch-switching).
- Atomic \`jq\` rewrite with \`mktemp\` + \`mv\` — never edits JSON with \`sed\`.
- Dry-run mode via \`AIDEVOPS_REPO_HEALTH_DRY_RUN=1\` (detect-only).
- Disable via \`aidevops config set orchestration.repo_aidevops_health false\`
  or \`AIDEVOPS_REPO_HEALTH=false\` in the environment.

## What to check

$(_diag_commands "$os" "sh.aidevops.repo-aidevops-health" "aidevops-repo-aidevops-health")
- \`~/.aidevops/logs/repo-aidevops-health.log\` — per-run detections and commits.
- \`~/.aidevops/cache/repo-aidevops-health-state.json\` — last run summary.
- \`.aidevops/agents/VERSION\` — current framework version (bump target).
- Drift issues on \`marcusquinn/aidevops\` labelled \`repos-drift\` or \`no-init\`.
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r915() {
	local os="${1:-}"
	if [[ -z "$os" ]]; then
		os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	fi
	cat <<EOF
# r915: Pulse check

## Overview

Daily bounded diagnostics for pulse and worker productivity. It compares
current worker capacity, recent terminal worker metrics, provider/API budget,
and repos.json auto-dispatch queue depth, then files deduplicated
self-improvement issues only for high-confidence productivity gaps.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 06:20 |
| Type | script |
| Expected duration | ~5 minutes |
| Script | \`scripts/pulse-check-helper.sh apply\` |
$(_scheduler_row_pulse_on_linux "$os" "daily at 06:20" "sh.aidevops.pulse-check" "StartCalendarInterval: Hour=6, Minute=20")

## What it does

1. Runs \`pulse-current-state-helper.sh --window 15m --json\` for live
   dispatch, worker launch, guardrail, and API-budget evidence.
2. Runs \`worker-activity-helper.sh summary --since 1h/24h --json --no-pr-check\`
   for canonical recent and historical worker outcomes.
3. Scans pulse-enabled repos in \`repos.json\` for open \`auto-dispatch\`
   issues using aggregate counts only; repo names, local paths, and issue titles
   are intentionally omitted from output and filed issues.
4. Files or reuses self-improvement issues marked with
   \`<!-- aidevops:generator=pulse-check finding=... -->\` when a finding is
   high-confidence and worker-dispatchable.

## Safety rails

- Uses aggregate queue metrics to preserve private repo/path confidentiality.
- Uses wrapper-created issues with \`--body-file\` and dedupe markers.
- Does not increase concurrency by itself; recommendations must cite evidence.
- JSON output removes raw worker examples that may contain repo slugs or paths.
- \`apply\` collects within 300s total, 60s per component and 210s for the
  queue scan (interactive \`report\`/\`json\`: 45/10/20); override with
  \`PULSE_CHECK_REPORT_BUDGET_SECONDS\`, \`PULSE_CHECK_COMPONENT_BUDGET_SECONDS\`
  or \`PULSE_CHECK_QUEUE_BUDGET_SECONDS\`. The resolved values are reported
  under \`inputs.collection_budget_seconds\` (GH#39206).

## What to check

$(_diag_commands_pulse_on_linux "$os" "sh.aidevops.pulse-check" r915)
- \`pulse-check-helper.sh report\` — ad-hoc interactive report.
- \`pulse-check-helper.sh json\` — machine-readable evidence.
- Open issues carrying \`source:pulse-check\` — deduplicated improvements.
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r916() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r916: Cloudron package upstream releases

## Overview

Daily read-only comparison of registered Cloudron package upstream versions at 01:30 UTC.
New releases become deduplicated, worker-ready issues in the package repository.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 01:30 UTC |
| Type | script |
| Expected duration | ~2 minutes |
| Script | \`scripts/cloudron-package-monitor-helper.sh upstream --apply\` |
$(_scheduler_row_pulse "repeat:daily(@01:30) timezone:UTC")

Pulse reads the enabled routine from registered \`TODO.md\` files and evaluates
the version-controlled \`repeat:daily(@01:30) timezone:UTC\` contract; r916 has no
dedicated platform unit.

## Safety rails

- Reads only registrations with \`app_type: cloudron-package\` and explicit upstream metadata.
- Requires ADMIN or MAINTAIN authority before creating a target-local issue.
- Never changes package source, tags, releases, catalogs, images, or deployments.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r924() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r924: Cloudron signed release approvals

## Overview

Processes release-approval-required issues in registered Cloudron package repos.
The maintainer signs once with \`sudo aidevops approve issue <N> <repo>\`.

It also owns the worker release handoff (GH#36268). A held worker PR gets its
approval request once checks are green. Older unsigned upstream bumps that main
or the requested PR already bundles are closed with their findings.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Every 30 minutes |
| Type | script |
| Expected duration | ~3 minutes |
| Script | \`scripts/cloudron-release-approval-helper.sh process --apply\` |
$(_scheduler_row_pulse "repeat:cron(*/30 * * * *)")

## Safety rails

- Requires ADMIN/MAINTAIN authority and a verified signed issue approval.
- Binds the merge to the approved head; changed heads require re-approval.
- Keeps all existing merge, review, checks and publication workflow gates.
- Waits at most 120 seconds per catalog run, resuming on the next invocation.
- Closes only after verifying catalog version, tag and GitHub release.
- Never supersedes signed approvals, human PRs or non-upstream PRs; branches are kept.
- Never enables publication or deploys an app. NMR semantics are unchanged.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r917() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r917: Cloudron package compatibility audit

## Overview

Weekly validation of registered Cloudron manifests and final pinned base images.
Stable finding fingerprints prevent repeated issues for an already handled audit.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Weekly on Sunday at 07:40 |
| Type | script |
| Expected duration | ~5 minutes |
| Script | \`scripts/cloudron-package-monitor-helper.sh compatibility --apply\` |
$(_scheduler_row_pulse "repeat:weekly(sun@07:40)")

Pulse reads the enabled routine from registered \`TODO.md\` files and evaluates
the version-controlled \`repeat:\` expression; r917 has no dedicated platform unit.

## Safety rails

- Audits local package files without building or executing upstream content.
- Creates issues only after target-local deduplication and authority checks.
- Never acknowledges a finding when GitHub/API operations fail.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r923() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r923: Certificate Transparency and CAA watch

## Overview

Checks operated domains from the site inventory, Hostinger fleet, repository
registry and private cert-watch configuration. See \`tools/security/cert-watch.md\`.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 06:40 |
| Type | script |
| Expected duration | ~3 minutes (depends on domain count and crt.sh latency) |
| Script | \`scripts/cert-watch-helper.sh run --apply\` |
$(_scheduler_row_pulse "repeat:daily(@06:40)")

## Safety rails

- Baselines the first successful CT response; UNKNOWN responses preserve state.
- Serializes runs and spaces CT requests at least two seconds apart.
- Never changes DNS, revokes certificates or dispatches implementation workers.
- Files deduplicated operator issues only after verifying PRIVATE visibility;
  an unverified route falls back only to a verified private fallback repository.
- The CLI defaults to a dry run; local state remains private.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r921() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r921: README badge drift remediation

## Overview

Runs \`badges-check-helper.sh --json\` through the badge sync helper's existing
maintained-repository selector, then opens one combined sync PR per actionable
owned-org repository. Current repositories produce no PR.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Weekly on Sunday at 08:10 |
| Type | script |
| Expected duration | ~5 minutes |
| Script | \`scripts/badges-sync-helper.sh --apply --json\` |
$(_scheduler_row_pulse "repeat:weekly(sun@08:10)")

## Safety rails

- Honors \`badge-orgs.conf\`, maintenance opt-outs, local-only, contributed and
  contributor-role exclusions, and starter-owned badge blocks.
- Uses linked worktrees based on the remote default branch; canonical checkout
  branch, HEAD, index and working files remain unchanged even when dirty.
- Deduplicates open sync PRs and serializes each repository with a lock.
- Failed transactions retain their worktree for recovery; successful runs request
  guarded cleanup without forcing removal or merging the PR.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r918() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r918: Observability retention

## Overview

Daily producer-owned maintenance for the append-only runtime-event store. It
archives old rows through the existing verified partition transaction until
the candidate backlog is clear or an explicit work bound is reached.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 03:10 |
| Type | script |
| Expected duration | ~2 minutes |
| Script | \`scripts/observability-helper.sh retention-maintenance --apply --max-partitions 20 --max-duration-seconds 120\` |
$(_scheduler_row_pulse "repeat:daily(@03:10)")

Pulse reads the enabled routine from registered \`TODO.md\` files; r918 has no
dedicated launchd plist or systemd unit.

## Safety rails

- Each partition is bounded, immutable, checksum-verified, and committed only
  after the exact source range is rechecked in one immediate transaction.
- Protected lifecycle, terminal, error, permission, security, audit, release,
  deploy, and subagent evidence remains preserved verbatim in the archive.
- A run stops after 20 partitions or 120 seconds and reports whether backlog
  remains for the next scheduled run.
- Missing stores and empty candidate sets are successful no-ops.
$(_pulse_diag_commands "$os")
$(_platform_footnote "$os")
EOF
	return 0
}

describe_r922() {
	local os="${1:-}"
	[[ -n "$os" ]] || os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	cat <<EOF
# r922: Storage hygiene

## Overview

Daily run of \`aidevops cleanup all --apply\`. It calls the existing owning
cleaner for each aidevops store so disk usage stays bounded without anyone
having to remember a manual cleanup:

| Store | Cleaner |
|-------|---------|
| tmp | \`system-cleanup.sh --force\` (retention window, moves to Trash) |
| worktrees | \`cleanup-worktrees-async-helper.sh\` (merged/closed, guarded removal) |
| artefacts | \`worktree-artefact-reclaim.sh --force\` (ignored build output in idle worktrees, to Trash) |
| opencode | \`opencode-db-maintenance-helper.sh auto\` (idle DBs, layout backups) |
| observability | \`observability-helper.sh retention-maintenance --apply\` |
| gitlocks | \`canonical-recovery-helper.sh repair-stale-locks --apply\` (unheld Git locks 60+ min old and pack temporaries 2+ days old in canonical repos; audited) |

Run \`aidevops cleanup\` any time for a read-only size report, or
\`aidevops cleanup <store>\` to preview one store.

## Schedule

| Field | Value |
|-------|-------|
| Frequency | Daily at 05:30 local |
| Type | script |
| Expected duration | ~10 minutes (bounded per store) |
| Script | \`scripts/storage-cleanup-helper.sh all --apply\` |
$(_scheduler_row_calendar "$os" "Hour=5, Minute=30" "sh.aidevops.storage-hygiene" "aidevops-storage-hygiene")

The platform scheduler is installed by \`setup.sh\` and does not depend on the
supervisor Pulse. Pulse runs r922 only as a fallback when that job is missing
or cannot start.

## Safety rails

- Orchestrator only: it never deletes files itself, so each cleaner keeps its
  own safety gates (live-DB skips, dirty-worktree archives, verified archives).
- A single-runner lock prevents overlapping scheduled and manual runs.
- A failed store does not stop the others; the run exits non-zero and names
  the failed stores.

## Diagnostics

- \`aidevops cleanup\` — current sizes and whether r922 is installed
- \`~/.aidevops/.agent-workspace/logs/storage-hygiene.log\` — scheduled output
$(_diag_commands "$os" "sh.aidevops.storage-hygiene" "aidevops-storage-hygiene")
$(_platform_footnote "$os")
EOF
	return 0
}
