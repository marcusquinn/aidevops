<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Managed OpenCode service

One per-user OpenCode V1 server owns an isolated SQLite shard. Desktop and attached
TUIs share conversations through its loopback API; they never share SQLite file
handles. Project directories remain explicit on attached clients. Normal plugins,
Build+, provider integrations and aidevops tools remain enabled.

> **OpenCode V2 remote clients (Mobile & remote Desktop):** Mobile pairing and
> remote Desktop connections on another machine target the isolated V2
> background service (`opencode2`), not this V1 managed service. See
> `tools/opencode/opencode-v2-remote.md` (linked from `tools/opencode/opencode.md`).

## Install and everyday use

Setup/update reconciles the service after deploying runtime plugins. macOS uses a
LaunchAgent at login; Linux and WSL2 use a systemd user service. No root service,
sudo, login-shell sourcing, database migration, or automatic Desktop restart is
performed. The default port is 49036 and the default shard is `managed-default`.

```bash
aidevops opencode service install
aidevops opencode service status
aidevops opencode managed --dir ~/Git/repo
aidevops opencode managed --dir ~/Git/repo --session ses_example
```

Use `service install --route-new` to make **plain new TUI launches** attach to this
owner. Setup opts into that route only on a fresh installation with no detected
OpenCode database. Existing installations retain their direct route unless the
user explicitly opts in. Updates preserve that decision and never change the
registered port or shard. A stopped foreground prototype can be adopted with
`service install --port 49036 --shard existing-server-shard`; stop its known owner
first. `--shard` is a storage identity, not a `ses_...` conversation ID.

**Existing histories are not imported or hidden:** `aidevops opencode --direct`
retains the old per-project history; explicit `--session-id` and `--shared-db`
retain their original meaning. Tabby's existing automatic/exact-session recovery
also remains direct. Use `aidevops opencode managed` explicitly in Tabby for shared
history; automatic managed-session Tabby recovery is not implemented. With managed
routing enabled outside Tabby, unsupported raw OpenCode flags fail with guidance
instead of silently opening another database.

## Desktop 2: automatic local sign-in on macOS

After installing `/Applications/OpenCode.app`, run `aidevops update` or `aidevops opencode-desktop native-enable`. Check `aidevops opencode-desktop status` for the recommended **next launch**. When compatible, fully quit Desktop once and open the official **OpenCode** app from Finder or the Dock. Keep that icon pinned. Status checks configuration, not which server a running window uses. `opencode2 service status` identifies the managed server; a launcher `--dry-run` does not test a stock launch.

On standard macOS zsh accounts, setup and updates maintain a marked block in `~/.zlogin`. Only the official app's framed login-shell environment probe gets the managed V2 directories. Desktop can reuse its existing registration and session database instead of starting another server on the default port (49374). The probe does not change the app bundle, global launch environment, Dock, provider credentials or saved connections. `aidevops opencode-desktop native-disable` removes the block and persists across updates; `native-enable` reverses it.

**Restart default:** When Desktop and the managed CLI match and no separate stock service is configured or registered, setup, updates and `native-enable` remember managed V2. If a later fallback creates stock service files, the next compatible app launch still uses the managed history, including after a macOS restart. `status` reports the saved default without changing it. This works on demand; it does not require a login job or an automatic snapshot restore.

**Optional staged updates:** If Desktop is behind the CLI, let Desktop download its update, quit it and run `aidevops opencode-desktop native-updates-on`. This opts in to applying a matching update now and during setup and scheduled V2 maintenance, even if the CLI is already current. To stop, use `aidevops opencode-desktop native-updates-off`. Disabling native integration or holding a CLI rollback also suspends application updates.

Only Desktop's own staged stable release matching the managed CLI and any live service registration is eligible. The installer checks the publisher signature, Gatekeeper, architecture and bundled CLI, then atomically exchanges the closed, user-owned app on the same volume. It keeps the previous bundle at `~/.aidevops/runtimes/opencode-v2/desktop.previous/OpenCode.app`. It never quits Desktop, downloads an app, requests admin privileges or downgrades the app. If no eligible update is available, use the fallback below.

**Fallback only:** If Desktop and the managed CLI or running service versions differ, use `aidevops opencode-desktop` or the optional **OpenCode AIDevOps** shortcut in `~/Applications`. The stock app can replace a different-version server, so the probe deliberately leaves it on its own defaults in that case. The fallback also works for other shells, custom XDG roots, existing stock service settings, or a Desktop release that no longer sends the supported zsh probe. Do not link the two `service.json` files.

The shortcut can show a second running Dock icon even though it runs the official executable. It does not replace your pinned app. Once `status` recommends the official app again, wait until work is idle, quit Desktop with Command-Q and reopen **OpenCode** from its usual icon. Do not restore an old snapshot just to switch icons.

With a managed V2 installation the shortcut starts or reuses `opencode2` and selects its loopback URL. Desktop reads the matching password from the isolated service registration, not from arguments, the clipboard or an exported password. It does not need a provider key. A locked saved server such as `aidevops-plugin` is a different connection. Select **This computer** and expand its chevron to see local projects. A red dot means the server is unreachable; check the versions above rather than authenticating a different server. The wrapper does not change saved servers or a running app's selection. For a remote device use the [remote Desktop guide](../tools/opencode/opencode-v2-remote.md).

Set `AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT=0` to opt out. V1, explicit `--data-dir` or `--session-id`, and `--connect-managed` retain their original routes.

### Protect and recover the macOS Desktop sidebar

After a crash, opening a different server can prune saved pins and tabs even though the sessions still exist. Avoid repeatedly reopening the wrong profile. Check `opencode2 service status` and `aidevops opencode-desktop status`. A stale local registration with a dead PID no longer blocks a matching Desktop and CLI. A live version mismatch still requires **OpenCode AIDevOps**.

These opt-ins are independent:

- If stock service files already exist at first setup, `aidevops opencode-desktop native-prefer-managed` explicitly selects managed. Neither set of files is rewritten. `native-disable` clears the saved default. Sessions created on the other service stay there; restoring a layout does not import them.
- `aidevops opencode-runtime reboot-trigger enable` starts the managed service once at login. Use `reboot-trigger disable` to remove it.
- `aidevops opencode-desktop recovery enable` installs a user LaunchAgent and a standalone recovery helper. Every two minutes it checks for changed, nonempty layouts referencing the managed endpoint. It reads a stable copy including the SQLite WAL. The private local snapshots in `~/.aidevops/desktop-recovery` include **the entire Desktop UI store**, including drafts, previews, settings and plugin data, not the service session database. Keep this directory private. The newest 12 changes and up to seven sampled days are retained. `recovery disable` unloads the job without erasing copies.

**Rolling back aidevops:** An existing snapshot job keeps running. If you first enabled snapshots on a newer release, v3.39.485 can refuse to re-enable its unfamiliar `recovery.py`. Leave the snapshots intact. After `recovery disable`, review and move only the helper to a private backup location, then run `aidevops opencode-desktop recovery enable` with the installed release.

Run `aidevops opencode-desktop recovery list` to compare saved pin and tab counts. Save any newer drafts elsewhere and fully quit Desktop. In an **external terminal**, run `opencode2 service start` and then `aidevops opencode-desktop recovery restore <exact-filename>`. After a managed restore, follow the printed launch recommendation or run `aidevops opencode-desktop status`. Open the official app when recommended. If Desktop inherits server or path overrides that your terminal cannot see, use the managed fallback instead. Recovery does not launch either app or change the Dock.

Restore replaces the local UI store, not session history. It refuses pending outbox operations, schema or plugin trust changes and a running client. Restore the printed `undo-…` file the same way to reverse it. Check the original service before reopening an undo layout: it may not be managed. Undo and manually saved copies do not rotate. Never restore automatically over newer work or assume the most recent layout is the best one.

**Updating the standalone helper:** `recovery enable` refuses to overwrite differing code. Run `aidevops opencode-desktop recovery disable`, then compare `~/.aidevops/desktop-recovery/recovery.py` with `~/.aidevops/agents/scripts/opencode_desktop_recovery.py`. After reviewing any local edits, rename only `recovery.py` to an unused backup name in the same private directory. Run `aidevops opencode-desktop recovery enable` and `aidevops opencode-desktop recovery list`. If installation fails, keep the backups and review the error before restarting the job.

## Sync Recent sessions with completed work (V2)

`aidevops opencode-runtime archive-sync` previews eligible roots without writing.
Setup and updates enable standard sync on managed local V2 installations that
have no previous preference. Existing extended and disabled choices survive
updates. Use `--disable` to stop, `--enable` to resume standard sync, or
`--apply --limit 40` for a bounded one-off batch. Native archive is reversible
from OpenCode; it does not delete history, clear resume links or move rows.

After an isolated worker or Pulse run exits and merges, AIDevOps records the
exact root ID and terminal activity stamps, not the title or prompt. Only a
single, unviewed, idle root with matching local history qualifies. A resume
invalidates its receipt before work starts. The managed service archives it
on completion or retries on maintenance after two hours if unavailable. A
manual restore is respected. Ambiguous older entries without a completion
receipt are not swept by default. Managed V2 canaries already run standalone
in disposable storage; a similar-looking chat is not a diagnostic.

`AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE=0` excludes workers. In a new managed
Tabby TUI, explicitly exiting OpenCode from an idle root starts a two-minute
grace period. Reopening cancels it. A closed terminal window, lost connection,
plugin restart or crash alone does not qualify. Receipts expire after a day.
Live work, pending permissions and forms protect the whole session family.

Preview the broader policy with `aidevops opencode-runtime archive-sync --extended`.
Use `--apply --extended --limit 40` for one batch or `--enable --extended` to
include it on maintenance ticks. Preview and apply follow the saved policy.
`--enable` alone switches back to the standard rules; `--disable` stops both.

After seven quiet days, the extended policy includes idle, unviewed ledger
workers with an ended lifecycle, even in persistent checkouts. It also covers
successful single-prompt tasks in removed workspaces with ended runs, untitled
empty roots in removed workspaces and successful Tabby conversations in
removed worktrees. Other interactive conversations need
30 quiet days and evidence of viewing or a V2 Tabby recovery marker. Activity
includes viewing, message edits and recovery updates, not just creation time.

The extra rules skip client presence, unfinished turns, forks, pending work,
provider resume links, shared sessions and previous archive receipts.
Children and inbox items also block cleanup, except for those ledger workers
and unviewed one-turn tasks in retired worktrees whose only children are
finished `research-only` leaves. Only old, non-waking synthetic notices of
cancelled shell jobs or terminal results for those children are allowed.
No child or notification is removed. Titles alone never qualify a session.
Selection requires trusted local history, ledger, lifecycle and client evidence.
Only the managed service writes archives; SQLite is read-only for selection.

## Desktop 1: one remaining manual connection step

This section covers a **same-host** macOS Desktop app connecting to the V1
managed loopback service. To connect an OpenCode V2 Desktop app on **another
machine** (for example Windows/Linux Desktop over Tailscale/NetBird) to the
isolated `opencode2` service, see `tools/opencode/opencode-v2-remote.md`
("OpenCode Desktop on another machine (V2)").

Launch **OpenCode AIDevOps.app**, not the unwrapped application, to wait for the
owner before Desktop's initial protocol probe. Select the service URL in Desktop's
Servers UI and add the project using that server row's folder-plus **Add project**.
The same project path must be used by the TUI. Save the server as Desktop's default
where supported by the installed Desktop version.

OpenCode Desktop 1.18.32 has no supported CLI option/deep link for setting its
default server. The launcher deliberately does not edit Electron's private state.
Consequently this is **not yet zero-touch Desktop onboarding**. The wrapper also
cannot force a running Desktop instance to change its selected server. Existing
local Desktop history remains separate and accessible by selecting Local.

If Desktop first probed while the owner was offline, fully quit and reopen it once
the service is healthy. A green status alone does not prove correct API routing or
that the project is open. See the cross-client acceptance procedure in
[OpenCode maintenance](opencode-maintenance.md).

### Opt-in connection requests for capable Desktop builds

```bash
aidevops opencode-desktop --connect-managed --dir ~/Git/repo --dry-run
aidevops opencode-desktop --connect-managed --dir ~/Git/repo
```

This path requires a Desktop build advertising `connect-project: 1` in its public
`Contents/Resources/capabilities.json`. Desktop 1.18.32 does not advertise that
capability and is rejected with manual-selection guidance, including in dry-run.
The associated OpenCode source change adds an `opencode://connect` request carrying
only the verified loopback service URL and explicit project directory. It is not a
claim that released Desktop versions already implement the interface.

Desktop displays the server and folder for confirmation before connecting. Confirming
opens a draft on that server; cancelling changes nothing. Existing default-server
choices, saved connections, credentials and histories are preserved. No private
Desktop preferences are read or edited. The launcher does not silently enable a
disabled service or install one, and dry-run does not start it. Regular setup/update
and Desktop launches remain unchanged unless this option is supplied. This is guided
onboarding, not unattended default-server replacement or proof of live continuity.

## Lifecycle, updates and rollback

```bash
aidevops opencode service stop     # graceful stop; next managed launch can start it
aidevops opencode service start
aidevops opencode service disable  # persistent opt-out, including across setup/update
aidevops opencode service enable
```

Stop/start only when sessions are idle. No helper forcibly restarts an active
owner during setup/update. An unchanged definition is reconciled without replacing
the process. Changed definitions require an explicit stop before reinstalling;
CLI/server version mismatch blocks new attaches until an idle stop/start updates
the owner. Existing open clients are not killed. A failed first installation
disables itself instead of leaving a restart loop.

Configuration: `~/.config/aidevops/opencode-service.json` (0600). It stores identity,
routing and executable paths, not credentials. The owner helper and launcher are
staged under `~/.aidevops/.agent-workspace/work/opencode-service/runtime/`; service
definitions point there, not at a disposable worktree or a replaceable framework
bundle. Setup refreshes this small runtime without restarting the owner. Shared
safety tools still load through `~/.aidevops/agents/scripts/`. This also preserves
owner startup when an older framework without the new CLI commands is deployed.
For that recovery case, use:

```bash
python3 ~/.aidevops/.agent-workspace/work/opencode-service/runtime/opencode-service-helper.py status
aidevops opencode attach http://127.0.0.1:49036 --dir ~/Git/repo
```

Credentials continue through the existing auth file/provider
configuration; arbitrary interactive shell environment and overlays are not
inherited. Provider setups depending only on shell-exported keys need a supported
secure credential/configuration source available to the service.

Readiness verifies the service-manager PID, shard lock, listener process ancestry,
health response and exact CLI/server version. An unrelated healthy listener is
never adopted. Dead owner locks can recover after a crash/reboot only when the old
PID is gone and no process holds database files; uncertain or reused PIDs fail
closed. There is no fallback to a second local conversation.

macOS definition: `~/Library/LaunchAgents/sh.aidevops.opencode-server.plist`.
Logs: `~/.aidevops/logs/opencode-server.{out,err}.log` (private). Linux unit:
`~/.config/systemd/user/aidevops-opencode-server.service`; inspect it with
`journalctl --user -u aidevops-opencode-server.service`. Do not publish raw logs.

Rollback is `service disable`, then `--direct` for the original TUI history and
Local in Desktop. All databases and saved managed conversations remain untouched.
Set `AIDEVOPS_OPENCODE_SERVICE=0` to skip setup reconciliation; this alone does not
stop an already-enabled service. Disable it explicitly first. When OpenCode V1 is
retired (`AIDEVOPS_OPENCODE_V1=retired` or `{"opencode": {"v1": "retired"}}` in
`~/.config/aidevops/settings.json`), setup also skips V1 managed-service
reconciliation automatically unless `AIDEVOPS_OPENCODE_PROFILE=v1` is explicitly
requested for rollback.

## Platform and verification boundaries

- **macOS:** launchd lifecycle and real attached-client acceptance tested locally.
  The service runs in the logged-in user's GUI domain, not before login.
- **Linux/WSL2:** systemd unit generation and lifecycle contracts have mocked tests;
  no live systemd or WSL2 execution has been verified in this change. Requires a
  working `systemctl --user`, Python 3.9+, and `lsof`. No cron fallback. A user
  service normally ends at logout; lingering is an explicit administrator choice.
- **Native Windows:** unsupported; no Windows service is installed and no Windows
  test claim is made. Use WSL2. Windows Desktop-to-WSL loopback forwarding has not
  been validated here.

Focused checks:

```bash
python3 .agents/scripts/tests/test_opencode_service.py
/bin/bash .agents/scripts/tests/test-opencode-server-launcher.sh
/bin/bash .agents/scripts/tests/test-opencode-launcher-helper.sh
```

Runtime acceptance must additionally demonstrate a completed Build+ model/tool
request, shared session IDs/messages, client reopen, an idle owner restart with
history retained, and zero attached-TUI session-database handles. A health check
or an agent-selector entry alone is not sufficient.
