<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->
# OpenCode (Rune) desktop vs aidevops `opencode2` runtime

Issue: GH#42622. Related: GH#32523 (closed, legacy V1 Electron link).
Scope: read-only assessment. No runtime files, databases or upstream installers were touched or executed.

## Sources and method

Upstream (`anomalyco/opencode-rune`, default branch `dev`, latest release `v0.0.0-dev-581`, read via `gh api`; treated as untrusted data, facts only):

- `docs/trying-opencode-rune.md`
- `crates/opencode-kit/src/local_service.rs` (`service.json` discovery)
- `apps/desktop/src/workspace/servers/sidecar/service.rs` (probe, version decision, replace)
- `apps/desktop/src/workspace/servers/sidecar/cli.rs` (CLI resolution, staging)
- `apps/desktop/src/workspace/servers/sidecar/shell_env.rs` (service spawn environment)
- `apps/desktop/src/workspace/servers/sidecar/mod.rs` (`registration_file`, `server_flags`)

aidevops (this repo, `main`):

- `.agents/scripts/setup/modules/tool-install.sh` (`opencode2` shim, env exports around lines 1069-1095, 1172-1190)
- `.agents/scripts/setup/modules/mcp-setup.sh` (V2 state/`service.json` paths around lines 855, 914, 939)
- `.agents/scripts/_opencode_v2_readiness.py` (`resolve_v2_oauth_pool`, `check_v2_readiness`)
- `.agents/scripts/setup/_opencode_v2_service_env.py` (live service pool-env inspection via `ps eww`)
- `.agents/scripts/opencode-launcher-helper.sh` (`resolve_opencode_v2_bin`, `detect_desktop_binary`)

## Verified facts

### aidevops `opencode2` runtime

- Root: `${AIDEVOPS_OPENCODE_V2_ROOT:-~/.aidevops/runtimes/opencode-v2}`.
- The shim exports `XDG_CONFIG_HOME=<root>/config`, `XDG_DATA_HOME=<root>/data`, `XDG_CACHE_HOME=<root>/cache`, `XDG_STATE_HOME=<root>/state`, `OPENCODE_CONFIG_DIR=<config>/opencode`, `OPENCODE_CONFIG=<config>/opencode/opencode.json` and `AIDEVOPS_OAUTH_POOL_FILE` (default unified `~/.aidevops/oauth-pool.json`, legacy `<root>/auth/oauth-pool.json`).
- The V2 daemon registers at `<root>/state/opencode/service.json` (`mcp-setup.sh`); V1 data stays at `~/.local/share/opencode/`.
- The pool env is a property of the *running daemon process*: `_opencode_v2_service_env.py` inspects it with `ps eww`, so a daemon started without `AIDEVOPS_OAUTH_POOL_FILE` has no pool.
- `detect_desktop_binary` only knows `/Applications/OpenCode.app/Contents/MacOS/OpenCode` and the `~/Applications` equivalent. Rune's `OpenCode (Rune).app` and Linux AppImage/DEB/RPM are not detected. The desktop wrapper sets only `XDG_DATA_HOME` per project.

### Rune

- Discovery: `service.json` at `$XDG_STATE_HOME/opencode/service.json`, else `~/.local/state/opencode/service.json` (`service-local.json` when `OPENCODE_DESKTOP_SERVER_CHANNEL=local`). Fallbacks: `OPENCODE_CONFIG_DIR/service.json`, `$XDG_CONFIG_HOME/opencode/service.json`, then `http://127.0.0.1:4096`.
- `OPENCODE_SERVER_URL` set (non-empty) skips `service.json` discovery entirely; `service.json` credentials are used only when `OPENCODE_SERVER_PASSWORD` is unset.
- Version gate (`decide`, `matches_version`): when a required version exists, the running daemon's version must match exactly; otherwise the decision is `Replace` (PTY handoff when ready). The required version is the bundled CLI version (`opencode-cli.version`), except on `beta`, in reuse mode, or isolated dev mode.
- CLI resolution order: dev override (unpackaged only) -> bundled `opencode-cli` staged into `<app data>/cli/<version>-<arch>/` -> system `opencode` on login-shell `PATH`/standard dirs -> official Desktop CLI. It looks for the binary named `opencode`, never `opencode2`, and never the aidevops shim.
- Spawned service env (`service_env`): inherited process env, overlaid by the login-shell env (`env -0`), plus `OPENCODE_CLIENT=desktop`, filewatcher/icon flags and loopback `NO_PROXY`. If the login shell has no `XDG_STATE_HOME`, an inherited one is deleted (unless `RUNE_DIRS_ROOT` rooting). `isolated` (`OPENCODE_DESKTOP_ISOLATED_SERVER`) applies to unpackaged builds only.
- Updates: `dev` build auto-updates hourly on macOS/Windows; Linux is manual. Packaged macOS bundle path per docs: `/Applications/OpenCode (Rune).app`; PR builds use bundle ID `anomaly.opencode-rune.pr.<N>`.

## Compatibility matrix

| Area | Finding | Status |
|------|---------|--------|
| Daemon/service sharing | Default discovery reads `~/.local/state/opencode/service.json`; aidevops registers under `<root>/state/opencode/`. A Finder-launched Rune does not see the aidevops daemon. | Gap (fixable by wrapper) |
| Version-mismatch replacement | Rune requires exact bundled-CLI version. Any mismatch with the `opencode2` daemon replaces it, restarting it with Rune's env, not the shim's. | High risk |
| DB/session continuity, V1 isolation | A Rune-started service on default XDG dirs uses `~/.local/share/opencode` (the V1 data tree) and default config. Whether a V2 CLI migrates or locks the V1 `opencode.db` is not verified. | High risk, needs live proof |
| Plugins/agents/MCP/OAuth pool | Rune-spawned daemon lacks `OPENCODE_CONFIG`, `OPENCODE_CONFIG_DIR`, `AIDEVOPS_OAUTH_POOL_FILE` unless the app process env carries them and the login-shell overlay preserves them. | Gap (wrapper + live proof) |
| Launcher/wrapper support | `detect_desktop_binary` lacks Rune paths; no Linux handling. | Gap (code change) |

## Verdict: Compatible with wrapper/config (not compatible as-is)

Rune speaks the same V2 service protocol as `opencode2` (`/api/info`, `service.json`), so sharing the isolated daemon is feasible. As a bare double-click launch it is unsafe: it will not find the isolated daemon, and if it finds a differing version it replaces it with an unmanaged one. Do not recommend Rune to aidevops users until a wrapper exists and the live checks below pass. No upstream blocker was found; all gaps are on the aidevops launch side. Items marked *unverified* cannot be proven from source alone.

## Recommended integration design

1. Add a Rune launch mode to `opencode-launcher-helper.sh` (separate from the V1 `opencode-desktop` path), starting the Rune executable with the full `opencode2` shim environment exported: `XDG_*`, `OPENCODE_CONFIG_DIR`, `OPENCODE_CONFIG`, `AIDEVOPS_OAUTH_POOL_FILE`, `AIDEVOPS_OPENCODE_PROFILE=v2`, `OPENCODE_DISABLE_AUTOUPDATE=1`. Preferably source the same env builder the shim uses instead of duplicating it.
2. Make it fail closed on version mismatch: before launching, read `<root>/state/opencode/service.json`, query `/api/info`, and compare to the Rune bundled version (`opencode-cli.version` beside the bundle, `Contents/Resources` on macOS). On mismatch refuse and print the exact versions and the `aidevops opencode-runtime` actions, rather than let Rune replace the daemon.
3. Extend `detect_desktop_binary` for `/Applications/OpenCode (Rune).app/Contents/MacOS/*`, `~/Applications`, and Linux AppImage/`/opt`/`/usr/share/opencode-rune` locations; keep the V1 Electron `OpenCode.app` path as is.
4. Alternative if env overlay proves unreliable: set `OPENCODE_SERVER_URL` and `OPENCODE_SERVER_PASSWORD` for the app (skips discovery and replacement). This needs a stable password for the aidevops service; not currently provided, so it would be a larger change.
5. Keep `aidevops opencode-runtime use-stable` semantics: Rune must never be pointed at the V1 data dir.

Follow-up brief outline (only after live acceptance passes): files `.agents/scripts/opencode-launcher-helper.sh`, `.agents/scripts/tests/test-opencode-launcher-helper.sh`; reference pattern: existing desktop launch and `resolve_opencode_v2_bin`; verification: that test file plus `.agents/scripts/linters-local.sh --changed`.

## macOS live-GUI acceptance checklist (operator)

Unverified from source; run on a macOS host, with a backup of `~/.aidevops/runtimes/opencode-v2/` and `~/.local/share/opencode/` first.

1. Install `OpenCode (Rune).app` from the official DMG into `/Applications`. Do not launch it yet.
2. Record `cat ~/.aidevops/runtimes/opencode-v2/state/opencode/service.json` (redact password), `opencode2 --version`, and the Rune bundled version file.
3. With `opencode2` TUI running, launch Rune from Finder. Expect (to confirm the risk): different state dir, possibly a second daemon. Record `ps eww` for both daemons and whether the aidevops daemon was replaced.
4. Quit everything. Launch Rune from a shell with the shim env exported (design step 1). Confirm it adopts the aidevops daemon (same pid in `service.json`).
5. `lsof -p <daemon pid> | rg 'opencode.*\.db'` must show only `~/.aidevops/runtimes/opencode-v2/data/...`; `~/.local/share/opencode/opencode.db` must be unmodified (compare mtime/hash).
6. In Rune, confirm: OAuth pool accounts usable (`AIDEVOPS_OAUTH_POOL_FILE` visible in `ps eww`), Build+ agent and aidevops plugins listed, MCP servers connected.
7. Create a session in Rune and confirm it appears in the `opencode2` TUI (and Tabby), and vice versa.
8. Force a version mismatch (older/newer CLI) and confirm the wrapper refuses instead of replacing; confirm terminal PTY handoff is not lost.
9. After a Rune `dev` auto-update, repeat steps 4-6.
10. Roll back: quit Rune, `aidevops opencode-runtime use-stable`, confirm V1 data unchanged.

## Limits

- Report is from upstream `dev` at the time of writing; the daemon contract may change before a stable release. Re-run this assessment then.
- Login-shell env overlay behaviour with GUI-set `XDG_STATE_HOME`/`OPENCODE_CONFIG` and V2 DB location of a default-XDG daemon are source-inferred only.
