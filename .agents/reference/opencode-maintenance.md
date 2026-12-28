<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# OpenCode Database Maintenance

Periodic SQLite maintenance for opencode's session database to reduce
"database is locked" errors under concurrent session load.

## The problem

opencode stores session state in `~/.local/share/opencode/opencode.db`
(SQLite with WAL journaling). Under heavy use:

- **DB grows large**. Active users accumulate 1 GB+ of `message` and `part`
  rows (typical ratio: 65% message, 30% part, 5% indexes).
- **WAL single-writer limit**. SQLite WAL allows concurrent readers but only
  one writer at a time. Long write transactions (large tool outputs — see
  anomalyco/opencode#21000) block other writers.
- **busy_timeout caps retry time**. opencode applies `PRAGMA busy_timeout =
  5000ms`. When a writer exceeds 5 s, `SQLITE_BUSY` surfaces as the red
  "database is locked" banner and the session halts mid-turn.

The architectural fix is upstream — per-session-tree sharding (PR
anomalyco/opencode#21579) or a multi-writer backend. Until that lands,
keeping the DB compact and WAL truncated minimises write-lock hold time.

## What this routine does

Two schedulers keep the DB compact: an archive run hourly 00:00–07:00 local
until one complete pass per day (`opencode-db-archive-async-helper.sh` →
`opencode-db-archive.sh archive-all`, split retention below) and the weekly
maintenance below. Every `aidevops update`/auto-update (`setup.sh --stage
ai-session`) re-installs both; the installers are idempotent, so unchanged
schedulers are left as they are.

**Held DBs (GH#35517, GH#43026):** archived only when every holder is `opencode` with either a plugin heartbeat (`.agent-workspace/state/opencode-activity/`) idle for 15 min or (for the resident V2 service without a loaded location plugin) an authenticated loopback `/api/info` + `/api/session/active` check matching `service.json` PID, plus 30 min keyboard idle where measurable; 10 sessions/batch, re-checked each batch, open/active excluded, no VACUUM. Tune via `OPENCODE_DB_ARCHIVE_{IDLE_SECONDS,USER_IDLE_SECONDS,HELD_BATCH_SIZE,IDLE_GATE}` in `opencode-db-idle-gate-lib.sh`.

`r913 Weekly opencode DB maintenance` runs every Sunday at 04:00 local
time and invokes `opencode-db-maintenance-helper.sh auto`, which:

1. **Guards**. Exits 0 silently if opencode isn't installed. Throttles
   if the last successful run was within 6 days. Refuses to run while
   opencode processes are active (requires exclusive DB access).
2. **wal_checkpoint(TRUNCATE)**. Folds pending WAL writes back into the
   main DB and truncates the WAL file to zero.
3. **PRAGMA optimize**. Refreshes query planner statistics so common
   session queries pick the right indexes.
4. **VACUUM** (conditional). Rewrites the DB file, reclaiming free pages
   from deleted rows. Runs when the DB is larger than 500 MB or free pages
   exceed 10% of total pages. Typical reclaim: 20–40% on DBs with heavy
   prune activity.
5. **Final WAL checkpoint**. VACUUM itself can write a DB-sized WAL. The helper
   runs a final `wal_checkpoint(TRUNCATE)` before declaring success.

## Subcommands

User-facing CLI entry point:

```bash
aidevops opencode-db check    # preflight: DB exists, no locks, integrity OK
aidevops opencode-db report   # stats (size, pages, free list, top tables)
aidevops opencode-db maintain # run once (refuses if processes active)
aidevops opencode-db maintenance-window --force-opencode
aidevops opencode-db status   # scheduler install state
```

The CLI delegates to the helper; direct helper calls remain supported for tests
and advanced scripting:

```bash
opencode-db-maintenance-helper.sh check    # preflight: DB exists, no locks, integrity OK
opencode-db-maintenance-helper.sh report   # stats (size, pages, free list, top tables)
opencode-db-maintenance-helper.sh maintain # run once (refuses if processes active)
opencode-db-maintenance-helper.sh maintain --force  # run anyway (may cause session errors)
opencode-db-maintenance-helper.sh maintenance-window --force-opencode
opencode-db-maintenance-helper.sh auto     # scheduled mode (silent, throttled)
opencode-db-maintenance-helper.sh notice   # one-line session-start toast notice
opencode-db-maintenance-helper.sh help
```

## Session-start notice

OpenCode session-start toasts include a one-line maintenance notice when either:

- maintenance is recommended (no previous run, DB/WAL above thresholds, or the
  last run is older than `AUTO_MIN_SECONDS_BETWEEN`), or
- `OPENCODE_DB_MAINTENANCE_MODE=maintenance-window` is configured.

The disruptive scheduled-mode notice includes the weekly day/time and explicitly
states that pulse/headless workers pause during the maintenance window.

### Sample output

```text
== OpenCode DB Report ==

  Path:          /Users/alice/.local/share/opencode/opencode.db
  DB size:       1.22 GB
  WAL size:      3.0 MB
  Pages:         320588 (page_size=4096B)
  Free pages:    29312 (9.14% of total)

  PRAGMAs (fresh CLI connection — not what opencode uses):
    journal_mode = wal
    synchronous  = 1
    busy_timeout = 0
    mmap_size    = 0

  Top 5 tables/indexes by size:
    message                                  793.3 MB
    part                                     561.2 MB
    part_message_id_id_idx                   12.0 MB
    part_session_idx                         6.7 MB
    sqlite_autoindex_part_1                  6.7 MB
```

The `busy_timeout = 0` shown is from a fresh `sqlite3` CLI connection, not
from opencode's internal connections. opencode applies `PRAGMA busy_timeout
= 5000` at connection open time; that setting is per-connection and does not
persist to the DB file. Useful when diagnosing edge cases where opencode
opens a new connection path that forgets to apply the standard pragmas.

## Configuration

All thresholds overrideable via environment variables:

| Variable | Default | Description |
|---|---|---|
| `VACUUM_FREELIST_THRESHOLD` | `0.10` | VACUUM if free-page fraction >= this |
| `FORCE_VACUUM_SIZE_MB` | `500` | Always VACUUM above this size (MB) |
| `AUTO_MIN_SECONDS_BETWEEN` | `518400` | Throttle for `auto` mode (6 days) |
| `WAL_LARGE_THRESHOLD_MB` | `500` | Report checkpoint/busy details above this WAL size |
| `AUTO_SKIP_ESCALATION_COUNT` | `3` | Consecutive holder-blocked `auto` skips before `notice` and `aidevops cleanup` advise `maintenance-window --force-opencode` |
| `MAINTENANCE_WINDOW_KEEP_SESSIONS` | `500` | Count target used by `maintenance-window` archive |
| `MAINTENANCE_WINDOW_RETENTION_DAYS` | `30` | Age target used by `maintenance-window` archive |
| `OPENCODE_DB_MAINTENANCE_HOUR` | `4` | Scheduled local hour for the weekly routine |
| `OPENCODE_DB_MAINTENANCE_MINUTE` | `0` | Scheduled local minute for the weekly routine |
| `OPENCODE_DB_MAINTENANCE_MODE` | `auto` | `auto` or disruptive `maintenance-window` scheduler mode |

Always-on hosts: `auto` never forces past holders, so VACUUM is unreachable; use `OPENCODE_DB_MAINTENANCE_MODE=maintenance-window`.

Example: force VACUUM on every run regardless of fragmentation:

```bash
FORCE_VACUUM_SIZE_MB=0 VACUUM_FREELIST_THRESHOLD=0.0 \
  opencode-db-maintenance-helper.sh maintain
```

## Archive retention modes

`opencode-db-archive.sh archive` supports these retention targets:

- **Split age-based retention (default, GH#35492)** archives headless/worker
  sessions after 7 idle days (`--worker-retention-days`) and interactive ones
  after 30 (`--interactive-retention-days`; 90 before GH#38431); ages use last
  update. Headless = in the headless-runtime ledger (`headless-runtime/state.db`
  tables `worker_sessions`, `provider_sessions`), a subagent of one, a temp-dir
  one-shot run, or a supervisor session. Anything unproven stays interactive.
- **Uniform age-based retention** (`--retention-days N`) sets both cutoffs.
- **Count-based retention** (`--keep-sessions N`) keeps the newest `N` active
  sessions by last update (ties: creation time, session ID), archiving the rest;
  use it when TUI startup tracks session count more than age. Under split
  retention it protects interactive sessions only.

Env defaults: `OPENCODE_DB_ARCHIVE_WORKER_RETENTION_DAYS`,
`OPENCODE_DB_ARCHIVE_INTERACTIVE_RETENTION_DAYS`, `OPENCODE_DB_HEADLESS_LEDGER`.

**Archived history restores automatically** (session plus subagent children in
one transaction, `opencode-db-archive.sh restore --session <id>`): workers via
`_seed_worker_db_session_context`; interactive sessions (GH#38431) via
`opencode-session-restart-helper.sh resume` (before each relaunch) and its `open
ses_... [--dir PATH]` (restore, then `opencode -s`; `XDG_DATA_HOME` picks a shard).
A missing archive or row is a no-op; a failed interactive restore only warns;
plain `opencode -s` never restores. Lookup: `opencode-db-maintenance-helper.sh
sessions --include-archive --id ses_...`. Manual: `opencode-db-archive.sh
restore --session ses_... [--dry-run]` (exit `0` restored/already active, `4`
not archived, `3` incompatible schema; nothing changed). Archived rows free
pages for reuse; shrinking the file still needs a maintenance-window VACUUM. Event retention: `reference/opencode-event-retention.md`.

The archive helper follows OpenCode's active DB resolution (`OPENCODE_DB_PATH`,
then `OPENCODE_DB`, then `XDG_DATA_HOME/opencode/opencode.db`, then
`~/.local/share/opencode/opencode.db`); the archive DB sits beside it, including
isolated shards under `~/.aidevops/.agent-workspace/work/opencode-interactive/`.

Archiving moves `session`, `message`, `part`, `todo` and `session_share` rows
plus `event` rows where `event.aggregate_id = session.id`. On recent OpenCode
releases `event` can dominate DB size (repeated message update payloads), so
leaving those rows behind would not reduce startup cost.

Examples:

```bash
# Keep roughly the 500 most recently active sessions, archive older sessions
opencode-db-archive.sh archive --keep-sessions 500

# Preview a stricter active-session budget first
opencode-db-archive.sh archive --keep-sessions 250 --dry-run

# Conservative: inactive for 30 days AND outside the newest 500 sessions
opencode-db-archive.sh archive --retention-days 30 --keep-sessions 500
```

When both modes are provided, the archive uses the conservative intersection: a
session is kept if it is within either the age window or the session budget.

Archive mutation is also fail-closed. Before selecting or moving rows, the helper
requires positive evidence that no process holds the active DB, the WAL remains
stable across two observations, and the complete session-linked schema matches
the supported archive contract. Missing holder tooling, a changing WAL,
unavailable schema, new columns, or unknown session-linked tables leave the
active database untouched. The async runner records these as protected or
unsupported skips and does not advance its successful-run marker.

After committed archive batches, SQLite compaction is independent of logical
retention. VACUUM runs only when free pages exist and a second idle-holder plus
stable-WAL check succeeds. A truncating checkpoint runs before and after VACUUM,
then both active and archive databases are checked for queryability. An
interrupted batch rolls back atomically; previously committed batches remain in
the verified archive.

## Unified storage report

`aidevops status` reports OpenCode storage as separate ownership-aware records:

- active database and logical-session bytes (`joint`, active or unknown);
- active WAL/shared-memory bytes (`joint`, protected);
- the aidevops-coordinated archive (`joint`, archive or unknown);
- legacy formats, tool output, and unclassified future formats (`unknown`).

The report never reads session content, never marks an OpenCode component
reclaimable, and never infers logical-session retention from age or file size.
Unavailable schemas and unknown future formats remain visible and untouched with
an upstream/manual next action.

## Disruptive maintenance window

`opencode-db-maintenance-helper.sh maintenance-window` is for explicit off-hours
windows where the operator accepts interruption risk to get a compact DB and a
truncated WAL.

It does this in order:

1. Stops aidevops-managed pulse/headless workers with `pulse-lifecycle-helper.sh
   stop`.
2. Archives old sessions with `opencode-db-archive.sh archive
   --worker-retention-days ${MAINTENANCE_WINDOW_WORKER_RETENTION_DAYS:-7}
   --interactive-retention-days ${MAINTENANCE_WINDOW_INTERACTIVE_RETENTION_DAYS:-30}
   --keep-sessions ${MAINTENANCE_WINDOW_KEEP_SESSIONS}`. A legacy
   `MAINTENANCE_WINDOW_RETENTION_DAYS` (or `--retention-days N`) sets both.
3. Runs normal maintenance, including final post-VACUUM WAL checkpoint.
4. Runs `PRAGMA quick_check`.
5. Restarts pulse in a trap/finally path with `pulse-lifecycle-helper.sh start`.

Interactive OpenCode TUIs are not killed automatically. If any TUI still holds
the DB, the command exits with guidance unless `--force-opencode` is passed. Use
that flag only when the remaining holder is the session coordinating the window.

To schedule the disruptive mode instead of the safe no-op mode:

```bash
OPENCODE_DB_MAINTENANCE_MODE=maintenance-window \
OPENCODE_DB_MAINTENANCE_HOUR=8 \
  aidevops opencode-db install
```

## Safety

- **Never runs with active opencode processes** in `auto` or plain
  `maintain` mode. A running opencode TUI holds WAL locks; VACUUM
  requires exclusive access. The check uses `pgrep` for `opencode-ai/bin/.opencode`.
- **Disruptive mode is explicit**. `maintenance-window` may stop pulse/headless
  workers and requires `--force-opencode` before it continues with an
  interactive TUI holding the DB.
- **No data loss from VACUUM**. SQLite VACUUM rewrites the DB file
  page by page, preserving every row. If interrupted, SQLite's journal
  restores the previous state.
- **Throttled**. `auto` mode skips if `last-run.json` shows success
  within the last 6 days. Manual `maintain` is not throttled.

## State

- `~/.aidevops/.agent-workspace/work/opencode-maintenance/last-run.json`
  — last run outcome, timestamps, reclaimed bytes, VACUUM decision
- `~/.aidevops/.agent-workspace/work/opencode-maintenance/maintenance.log`
  — append-only history

## OpenCode Desktop isolation on macOS

**Desktop 2:** Run `aidevops opencode-desktop status`. When it recommends
the official app, open `/Applications/OpenCode.app` from Finder or the Dock.
The managed service owns the history; the app does not need a separate
Desktop database. Use `aidevops opencode-desktop` as a fallback if versions
differ or native sign-in is unavailable. The optional **OpenCode AIDevOps**
shortcut can show a second running icon. There is no need to pin it.
See [sign-in and sidebar recovery](opencode-service.md#desktop-2-automatic-local-sign-in-on-macos).

### Desktop 1 and explicit isolated launches

For Desktop 1, `aidevops opencode-desktop` sets `XDG_DATA_HOME` to an isolated
directory under `~/.aidevops/.agent-workspace/work/opencode-desktop/` before
starting the app. This keeps Desktop sessions out of the shared CLI database
while preserving window state and preferences.

Desktop and TUI shards intentionally do not reuse each other's
`XDG_DATA_HOME`. Older launcher versions wrote an
`opencode-launcher/last-data-dir` marker; current launchers ignore that marker
because directing independent Desktop and TUI processes to one SQLite WAL
reintroduces the write contention that isolation prevents. Direct launch modes
therefore keep separate Desktop and TUI history by design.

Desktop 1 CLI entry points:

```bash
aidevops opencode-desktop                 # launch Desktop with isolated DB
aidevops opencode-desktop --dir ~/Git/repo # per-project Desktop shard
aidevops opencode-desktop install-shortcut # install the optional wrapper
```

### Opt-in server-backed continuity prototype

For a persistent per-user owner, setup/update behavior, rollback, and platform
limits, see [Managed OpenCode service](opencode-service.md). The foreground
commands below remain available for isolated experiments.

Shared Desktop/TUI history uses one foreground server as the only SQLite owner.
This is an explicit disposable-shard prototype; it does not replace direct
launches or migrate an existing database.

Start the owner in its own terminal with an explicit free loopback port:

```bash
aidevops opencode server --dir ~/Git/repo --port 49036
```

The command creates a stable project shard under
`~/.aidevops/.agent-workspace/work/opencode-server/`, copies only `auth.json`,
binds `127.0.0.1`, and enables the Desktop renderer origin. Use
`--session-id disposable-test-name` when each experiment needs a distinct
shard. Dry-run is observational:

```bash
aidevops opencode server --dir ~/Git/repo --port 49036 --dry-run
```

The server loads the normal configured plugins, including aidevops. Do not use
`--pure` or inherit `OPENCODE_PURE=1` for this workflow: agent definitions can
remain visible while plugin tools, safety hooks, and provider integration are
missing. Seeing Build+ in an agent selector alone is not a plugin health check.

Keep that terminal open. In a second terminal, attach the TUI:

```bash
aidevops opencode attach http://127.0.0.1:49036 --dir ~/Git/repo
```

Attach accepts only an explicit `http://127.0.0.1:<port>` endpoint, requires a
healthy `/global/health` response, and rejects a server version different from
the installed CLI. It clears direct database ownership variables before
starting `opencode attach`, so the TUI never receives the server shard path.
Use `--session ses_...` to resume a specific server-owned session.

This loopback prototype does not support authenticated server environment
variables. If `OPENCODE_SERVER_PASSWORD` or `OPENCODE_SERVER_USERNAME` is
inherited, server and attach modes fail before writing or connecting. Unset both
for this local-only flow; authenticated or non-loopback operation requires a
separate security-reviewed mode.

To connect Desktop without editing Electron state files:

1. Start the server and confirm `/global/health` is healthy before opening
   Desktop. Then open Desktop and its **Servers** dialog.
2. Choose **Add server** and enter `http://127.0.0.1:49036`.
3. Select that endpoint, not **Local Server**. Set it as the **Default server**
   only if it should be the normal destination while the owner is running.
4. In the home sidebar, hover over that server row and use its folder-plus
   **Add project** button to open the exact directory passed to `--dir`.
   Desktop tracks opened projects separately for each server; its home page
   filters sessions to those projects even when the API already lists them.
5. Confirm the same `ses_...` ID is visible through the API, attached TUI, and
   Desktop before treating the prototype as successful.
6. Send a unique marker in the TUI with Build+ and confirm its completed reply in
   Desktop. Continue that same session from Desktop and confirm the new reply in
   the TUI. Verify the project directory and actual request destination; an
   already-open local Desktop tab may still belong to its local server.

On Desktop 1.18.32, opening the app while a saved server is offline can cache a
V2 protocol assumption for that connection. Health polling can later turn green
without rebuilding the protocol context. If `/project` returns the expected
project but Desktop requests `/api/project` and gets HTML, fully quit Desktop
and reopen it after the server is healthy. Confirm requests switch to `/project`
and `/global/event`; then add the project under that server if the view remains
empty. Do not delete history or reset settings to repair this connection state.

For diagnosis, `/experimental/tool/ids` on the managed endpoint should include
aidevops plugin tools such as `aidevops_memory` and `aidevops_pre_edit_check`.
A green health response or a session list does not prove response streaming,
plugin execution, or bidirectional Desktop/TUI continuity.

Keep Desktop and CLI versions aligned. The launcher validates CLI/server
compatibility, while Desktop reports its own connection incompatibility through
the supported UI.

Safety boundaries:

- The explicit port must be free; unknown listeners fail closed.
- Authentication variables fail closed rather than being ignored or exposed.
- An owner lock and DB-holder check prevent a second managed owner from opening
  the same server shard.
- Never point direct Desktop/TUI launchers at the server shard or copy a live DB
  into it.
- Stop the owner with `Ctrl-C`. A clean stop releases the listener, SQLite
  handles, and owner lock; no replacement owner starts automatically.
- Rollback is to stop the server, switch Desktop back to its local server, and
  use the unchanged direct launch commands. Disposable server data is retained
  for inspection and is never deleted automatically.

Background service management, automatic port allocation, and live-shard
migration remain out of scope until this prototype passes cross-client UI
verification.

## Hidden session lookup — child, archive, and project ID drift

**Symptom:** The TUI `/sessions` picker or `opencode session list` does not show a session that should still exist. Closing and reopening opencode does not help.

**First checks:**

```bash
opencode session list --format json -n 50
aidevops opencode-db sessions --query "issue-or-title-text" --include-archive
aidevops opencode-db sessions --directory "/absolute/path/to/repo" --include-archive --limit 50
```

The aidevops lookup is read-only. It searches the active OpenCode DB and, with `--include-archive`, `opencode-archive.db`. Use `--id ses_...` for an exact session ID and `--json` for scriptable output.

**Interpretation:**

- `active-top-level`: active DB row with no `parent_id`; normal top-level session lists should usually be able to show it.
- `active-child`: active DB row with `parent_id` set. Child/subagent sessions can be hidden from top-level OpenCode list UX even though they are still present and recoverable from SQLite metadata.
- `archived`: row is in `opencode-archive.db`. The OpenCode TUI/CLI does not read the archive DB.
- `possible-project-id-mismatch`: the same directory has multiple `project_id` values, so the current picker may be filtering out older rows.

Do not manually mutate SQLite during diagnosis. Restore/remap operations should use a dedicated safe workflow with the OpenCode TUI closed and a DB backup.

## Project ID drift — /sessions loses history

**Symptom:** The TUI `/sessions` picker shows only the current session (or a handful of recent ones), not the full history. Closing and reopening opencode does not help. Prefer the read-only `aidevops opencode-db sessions --directory "/absolute/path/to/repo" --include-archive` lookup before writing manual SQL.

**Cause:** Opencode identifies git-tracked projects by a **git commit SHA** stored in `session.project_id`. The `/sessions` picker filters by the *current* session's `project_id`. When opencode regenerates this SHA (binary update, rebase, or certain git reference events), prior sessions orphan onto the old `project_id` and disappear from the picker. They are NOT deleted.

**Diagnose:** Close opencode TUI first, then inspect the DB:

```bash
# List project_ids seen for a given repo directory, ordered by session count
sqlite3 ~/.local/share/opencode/opencode.db \
  "SELECT project_id, COUNT(*) FROM session
    WHERE directory='/absolute/path/to/repo'
    GROUP BY project_id ORDER BY 2 DESC;"
```

If two or more project_ids appear, the one with the highest count is the orphaned history; the one the TUI currently uses is whichever matches a new session (usually lower count).

**Fix:** Remap orphaned sessions to the current project_id. Close the opencode TUI first to avoid WAL lock contention:

```bash
# Replace OLD_SHA and NEW_SHA with the actual values from the diagnose step
sqlite3 ~/.local/share/opencode/opencode.db \
  "UPDATE session SET project_id='NEW_SHA' WHERE project_id='OLD_SHA';"
```

Reopen the TUI — `/sessions` now shows the full history.

**Archive DB:** `opencode-archive.db` is not read by the TUI regardless of `project_id`. No remap is needed there unless you are restoring archived sessions (in which case apply the same remap to the archive DB before running `opencode-db-archive.sh restore`).

## Related upstream issues

- [anomalyco/opencode#21215](https://github.com/anomalyco/opencode/issues/21215) — concurrent sessions crash with SQLITE_BUSY
- [anomalyco/opencode#21000](https://github.com/anomalyco/opencode/issues/21000) — Bash tool hangs and locks database on massive output
- [anomalyco/opencode#20935](https://github.com/anomalyco/opencode/issues/20935) — per-session-tree database sharding (architectural fix, open)
- [anomalyco/opencode#21579](https://github.com/anomalyco/opencode/pull/21579) — harden per-session SQLite sharding (PR, open)
- [anomalyco/opencode#19521](https://github.com/anomalyco/opencode/issues/19521) — database is locked (original report)

## What aidevops cannot fix from outside opencode

These require upstream opencode changes: raising `busy_timeout` (5000 ms → 30000 ms) and enabling `mmap_size` at open, retrying `SQLITE_BUSY` with backoff, switching read paths from `BEGIN IMMEDIATE` to `BEGIN DEFERRED`, and session-tree DB sharding (PR #21579). Periodic VACUUM + checkpoint is the main mitigation from outside opencode.

## One-shot V2 runs and file watchers

Headless V2 workers, canaries, and Buzz ACP set `OPENCODE_DISABLE_FILEWATCHER=1` automatically (respecting any caller override) to avoid ~350 synchronous bundle file-watcher registrations per one-shot run and macOS `fseventsd` pressure (GH#43457, GH#43493). Scripts invoking `opencode2 --standalone run` directly should export `OPENCODE_DISABLE_FILEWATCHER=1`; the shared interactive V2 service keeps live watchers enabled.

## Isolated OpenCode V2 runtime upgrade deferral

`aidevops update` and scheduled checks [stage stable V2 releases](auto-update.md#opencode-2-stable-channel) even while busy. Connected clients alone do not block activation: the service must have quiet heartbeats (`AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_QUIET_SECONDS`, default `60`), no active sessions or running jobs, a matching loopback service PID, and no external DB holders. By default check immediately; an explicit positive `AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_GRACE_SECONDS` adds a grace period, `0` disables automatic idle-client restarts. Pending changes (`state/opencode/upgrade-deferral.json`) appear in `aidevops status`, `aidevops opencode-runtime status` and throttled V2 toasts. From outside the host service, `AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 aidevops update` bypasses client grace but not active-work or database checks.

Runtime-bundle restarts (`state/opencode/bundle-restart-deferral.json`) run much more often than OpenCode binary upgrades, so when clients are connected they coalesce behind `AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_GRACE_SECONDS` (default `14400`, 4 hours; `0` disables automatic connected-client bundle restarts) and require quiet heartbeats (`AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_QUIET_SECONDS`, default `900`, 15 minutes; falls back to `AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_QUIET_SECONDS`) plus an empty `/api/session/active` probe. A deferral logged by `setup.sh` stays final for the rest of that `aidevops update` run; zero connected clients still restart immediately.
