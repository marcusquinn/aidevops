<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Tabby profiles

For live multi-host tmux tabs, use `aidevops tabby sessions new|restore|list|doctor`;
see [Remote Tabby sessions](../tools/terminal/remote-sessions.md). Session leases
are separate from profile reconciliation and do not change `tabby status`.

Use `.agents/scripts/tabby-profile-sync.py` to generate project profiles from
`repos.json` only for paths strictly inside the resolved Git workspace root
(`~/Git`, or `AIDEVOPS_GIT_WORKSPACE_ROOT`). Existing user-owned profiles outside
that root are preserved; the obsolete managed Buzz workspace profile is removed.

`tabby-helper.sh status` reports pending reconciliation without changing the
configuration. `tabby-helper.sh sync`, including the setup/update path, removes
only profiles confidently identified as aidevops-generated inside the root when their cwd is
both missing and unregistered, or when a later managed profile duplicates an
earlier managed profile's normalized cwd. It preserves custom profiles,
custom/managed same-cwd pairs, existing unregistered profiles, and missing paths
still registered in `repos.json`. The validated write is atomic and a second
sync must be a no-op. Sync also self-repairs the narrowly identified legacy
corruption where generated list entries were appended beneath `profiles: []`.
Other invalid YAML remains unchanged and fails visibly.

For missing-PyYAML failures, use `aidevops tabby sync`, not repeated status
checks or another YAML repair. Sync first selects a Python interpreter that can
import PyYAML; if none is usable, it creates the dedicated environment at
`~/.aidevops/.agent-workspace/python-env/tabby` and installs pinned
`PyYAML==6.0.3`, then continues reconciliation. It does not install into system
Python. `aidevops tabby status` remains read-only and cannot bootstrap the
dependency. If environment creation or dependency installation fails, sync
stops before backing up or modifying the active config.

When this symptom persists, inspect the deployed `tabby-helper.sh` and its
actual sync output before modifying recovery logic. Verify valid YAML and a
successful subsequent status check; an update summary alone is not proof of
Tabby recovery. Existing regression coverage lives in
`.agents/scripts/tests/test-tabby-profile-sync.sh` and
`tests/test-tabby-profile-sync.py` (bootstrap fix: PR #32328).

OpenCode profiles must not launch with `zsh -i -c opencode`. That shape runs an
interactive zsh startup while executing a command string, which can make
Powerlevel10k/gitstatus initialize before job control is available and emit
errors such as `setopt: can't change option: monitor` or `gitstatus failed to
initialize` before the TUI starts.

Do not use `TABBY_AUTORUN=opencode` for generated profiles. It depends on a
`.zshrc` startup hook and can fail silently, leaving users in a plain shell.

Do not put `/bin/zsh -l -c 'opencode; exec zsh'` in Tabby's `command` field.
Tabby expects `command` to be the executable path and shell flags to be separate
`args`; using the whole command string can make profile launches fail.

Tabby's command-line editor parses unquoted shell operators (`&&`, `;`, `>`,
and similar) into object-valued arguments. Its PTY launcher accepts only string
arguments, so such a saved profile can leave the Tabby renderer unresponsive.
For a custom command containing operators, paste the complete quoted invocation
`<login-shell> -l -c '<command>'` into the combined command-line field. Do not paste
only the inner command. `tabby-helper.sh status` reports profiles containing
non-string arguments and exits nonzero; repair them before launch.

The safe generated shape is:

```yaml
command: /absolute/path/to/login-shell
args:
  - '-l'
  - '-c'
  - 'exec aidevops opencode --tabby-shell'
env: {}
```

`--tabby-shell` enables exact crash restoration for managed profiles. The
OpenCode plugin creates a private marker for the root session and reports that
marker as Tabby's current directory with `OSC 1337`. When Tabby restores the
tab, the launcher validates marker ownership and permissions, isolated-storage
containment, the session ID, original directory, and the matching SQLite row
before running `opencode --session <id>`. Invalid markers fail closed. A normal
OpenCode exit returns to the same resolved login shell in the original project
directory. Resolution accepts only an absolute executable POSIX shell, prefers
`AIDEVOPS_TABBY_LOGIN_SHELL`, the configured `SHELL`, and the account login
shell, then uses deterministic platform fallbacks (`/bin/zsh` first on macOS,
`/bin/bash` first elsewhere). Sync fails visibly if no safe shell is available.

Tabby stores a snapshot of each recovered tab's profile command. Tabs saved
before the managed profile migration may therefore keep launching plain
`aidevops opencode` even after `config.yaml` contains `--tabby-shell`. The
launcher detects Tabby's `TERM_PROGRAM` and config-directory environment in
isolated mode and implicitly enables the same recovery path, allowing those
stale recovery tokens to self-heal after one launch.

Recovery markers live under
`~/.aidevops/.agent-workspace/work/opencode-tabby-recovery/`. They contain only
the OpenCode session ID and local directory references, use owner-only
permissions, and are inert unless Tabby starts the launcher from that exact
marker directory.

Tabby uses the reported directory both for restoration and as the starting
directory of any new tab opened from the focused OpenCode tab. Restored
plain-shell tabs also start there. Setup therefore sources
`scripts/tabby-recovery-shell-guard.sh` from interactive bash/zsh startup files
(`setup_tabby_recovery_shell_guard`, run only when Tabby is installed). An
interactive shell that starts inside a marker moves to the session's project
directory, or to `$HOME` if the marker is unusable. When the owning OpenCode
process is gone, the shell prints the `cd <marker> && aidevops opencode
--tabby-shell` (or `opencode2`) resume command at the first prompt.
Command-string shells (`-c`), including managed profiles, skip the guard so
they can still restore the session. Set `AIDEVOPS_TABBY_MARKER_GUARD=0` to opt
out.

### Maintenance restarts

`aidevops opencode-db maintenance-window --restart-interactive`
(`opencode-session-restart-helper.sh`) stops idle TUIs. Under `--tabby-shell`
the TUI is a child of the launcher, so the helper writes a hold file named
after the launcher PID (`opencode-session-restart/tabby-holds/<pid>`) before
the stop. The launcher also runs plain terminal TUIs as children, to restore
the terminal after a crash, so the helper writes a hold only for sessions
with a Tabby recovery marker. The launcher waits in the same tab and, once `resume` releases the
hold, reopens `opencode --session <id>`, keeping the tab's profile name,
colour and position. Ctrl-C while waiting leaves a shell instead.

When the tab is gone, or its launcher predates hold support (tabs opened
before the update leave a shell after the stop), `resume` (or
`opencode-session-restart-helper.sh tabby-open <ses_id>`) opens a new tab with
`Tabby profile <name>`. Tabby's CLI
cannot pass a directory or command, and it does not reload an externally
edited `config.yaml`, so the helper finds the unique aidevops OpenCode profile
for the session's directory (`tabby_session_resume.py`) and writes a
short-lived claim under `opencode-tabby-recovery/launch-claims/`. The first
`--tabby-shell` launch in that profile directory takes the claim and resumes
the claimed marker with the normal validation. `Tabby run` would also resume
the session, but in an anonymous tab without the profile name or colours.

## OpenCode V2 (`opencode2`)

V2 server plugins run in the tty-less background service, so the V2 TUI plugin
(`plugins/opencode-aidevops/v2-plugin/tui.mjs`) writes the marker instead. When
the `opencode2` shim starts an interactive TUI inside Tabby, it exports
`AIDEVOPS_TABBY_V2_RECOVERY=1`. The TUI then records a schema-2 `runtime: "v2"`
marker for the routed root session and reports it with `OSC 1337`. Switching
sessions rewrites the marker.

Launching `opencode2` from a marker directory, whether Tabby re-runs the
profile command or you run the printed resume command in a restored shell tab, resolves the marker
against the V2 data home and the `session_v2` table, then runs
`--session <id>` in the session's directory. The shim only opens the project
directory, without resuming, when:

- the marker's owner TUI is still live (a split or duplicated tab);
- the caller passed `--session` or `--continue`;
- the marker belongs to V1.

The V1 launcher likewise opens a V2 marker's directory without resuming it.
Owner liveness uses `/proc` on Linux and `ps -o lstart=` on macOS.

After a normal TUI exit, the shim reports the project directory back to Tabby.
When Tabby quits or crashes, the marker remains the tab's saved directory, so
the next launch restores that session. Set `AIDEVOPS_TABBY_V2_RECOVERY=0` to
opt out. With V2's own tab strip disabled (`"tabs": {"mode": "off"}` in V2
`cli.json`), each Tabby tab maps to one session. Run
`aidevops opencode-runtime migrate-display --dry-run` to preview copying
allowlisted display preferences (theme, diff view, and Tabby `tabs.mode = "off"`)
into isolated V2 `cli.json` without overwriting existing V2 settings or copying
V1 plugins, credentials, or server config.

### Migrating saved V1 tabs to V2 (opt-in)

`aidevops opencode-runtime migrate-tabby-sessions <preview|apply|status|rollback>`
selects V1 conversations from Tabby's saved workspace (`tabsRecovery`), not just
live TUIs. Input is an exported JSON file (`--recovery-json`). Raw Chromium
LevelDB scanning is unsafe (deleted, fragmented or stale records); without a
logical storage reader, `--tabby-storage` refuses and requires the JSON export.
Export only `localStorage.getItem('tabsRecovery')` using Tabby's developer tools
to a private local UTF-8 JSON file, not the entire local storage or a screenshot.
Do not post the export in issues or chat. Tabby's configuration
and Chromium storage are never written, so unrelated tabs, splits, profile names,
colours, order and lazy start are untouched. Close Tabby before restoring.

`preview` is read-only and prints opaque tab refs, profile names and match kinds,
never titles, env or arguments:

Select and configure V2 before applying. Only saved
`aidevops opencode --tabby-shell` launches without a V1, shared-storage or session
override are eligible; direct `opencode` commands are `unsupported-launch` and
remain unchanged. This tool does not rewrite saved profile commands.

| Kind | Evidence | Selection |
|------|----------|-----------|
| `exact` | tab cwd is a V1 recovery marker with a known session | `--select REF` or `--select-confident`; archives always require `REF=SESSION_ID` |
| `suffix` | unique session-ID suffix in the title plus the project | `--select REF` or `--select-confident` |
| `title` | truncated title only, same directory | `--select REF=SESSION_ID` |
| `archive` | match lives in a sealed archive | `--select REF=SESSION_ID` |
| `none`, `stale-marker`, `already-v2`, `unrelated`, `unsupported-launch` | never guessed from directory | unchanged |

Duplicate exact tabs share a marker. Directory claims require an existing
absolute launch directory unique among saved OpenCode tabs, including V2 tabs.
`apply` backs up the V2 database, imports only selected sessions and verifies
every projected message against V2, including creation/order and assistant completion timestamps.
Unsupported message parts or mismatches block redirects. Exact tabs get their marker replaced
by a V2 marker (the V1 marker is backed up). Other kinds arm a one-shot launch
claim for the tab's project directory, valid until `--claim-ttl-hours` (default
72); the next V2-aware `--tabby-shell` launch consumes it. A 0600 receipt under
`opencode-tabby-recovery/v2-migration/receipts/` records the run; re-running is
a no-op. `status` shows pending, expired or consumed claims; `rollback` restores V1
markers and removes unconsumed claims (imported V2 sessions are kept).
Normal V2 process-owner updates do not prevent rollback. Unrelated marker changes
are left untouched and the receipt remains retryable. Busy/suspended tabs are not
restarted or awakened; changes take effect only at a subsequent launcher start.
Directory claims assume the exported workspace is still current: do not open new
OpenCode tabs in a claimed directory before consuming or rolling back the claim.

For manual one-off profiles that should run OpenCode and then leave a shell open,
use the same non-interactive login command instead of mixing `-i` and `-c`:

```yaml
command: /absolute/path/to/login-shell
args:
  - '-l'
  - '-c'
  - 'exec aidevops opencode --tabby-shell'
```
