<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Platform Support

This page describes aidevops runtime compatibility. For opinionated desktop,
server, development, and security OS recommendations, see
[OS selection](os-selection.md). Those preferences do not add supported platforms
here or imply that every derivative, architecture, or provider image was tested.

## Supported Platforms

| Platform | Status | Scheduler | Notes |
|----------|--------|-----------|-------|
| macOS 12+ | Full | launchd | Primary development platform |
| Ubuntu 22.04+ | Full | systemd / cron | Native Linux and WSL2 |
| Debian 11+ | Full | systemd / cron | |
| Fedora 38+ | Full | systemd / cron | |
| Arch Linux | Full | systemd / cron | |
| WSL2 (Ubuntu) | Full | systemd / cron | Recommended Windows path |
| Windows (native) | Limited | — | Experimental `/optimise-windows-indexing-backups` and read-only `/optimise-cpu` guidance; use WSL2 for full support |

## JavaScript runtime policy

- **Published CLI / end users:** Bun is never required. `package.json` declares `engines.node >= 20`; the shipped surface is shell plus a Node.js postinstall.
- **Global tool installs:** npm-first; Bun only when npm is absent, never after npm fails. This avoids EEXIST conflicts and duplicate global copies (#2158, `e9397e8c0a`, #25532, #39999).
- **One-shot package runs and local script execution:** Bun-preferred with npx/Node.js fallback for speed (`3cae407f90`), selected through `scripts/js-runtime-lib.sh`, not open-coded.
- **Repository development (`.opencode/`, `packages/`):** Bun is mandatory, not a preference: the OpenCode plugin host is a Bun process, code uses `Bun.serve`/`Bun.spawn`/`Bun.file`, tests import `bun:test`, and `package.json` pins `packageManager: bun@1.3.11`.

Helpers inherit the lazy library through `shared-constants.sh`. `js_runner_argv`
sets `JS_RUNNER_ARGV`; invoke it as `"${JS_RUNNER_ARGV[@]}"`, never a split string.
Its default mode selects `bun x`/`npx`; `install`, `install-project` and `init`
select local package-manager argv without making a local install global.
`js_runtime_bin` prints an interpreter path, `js_global_install` installs tools
npm-first with lifecycle scripts disabled, and `require_bun` rejects Node-only
environments. Failures return nonzero; callers retain their contextual guidance.
Detection is lazy and cached per shell; overrides are evaluated on every call.
Paths containing spaces remain single argv elements. A Bun binary outside PATH
at `${HOME}/.bun/bin/bun` is supported for non-interactive workers.

`AIDEVOPS_JS_RUNTIME=auto|bun|node` controls interpreters;
`AIDEVOPS_JS_PM=auto|bun|npm` controls local installs and the default runner;
`AIDEVOPS_JS_RUNNER=auto|bun|npx` overrides only one-shot runs. Unavailable or
invalid explicit selections fail closed. None changes npm-first global installs
or lockfile-driven worktree installs. Existing `setup/`, development-browser and
installation-owner repair paths remain separate; the standalone Agent-UI startup
script intentionally embeds the policy because it cannot source the framework.
`tests/test-js-runtime-lib.sh` ratchets remaining ad-hoc Bun detection.

## Worktree lifecycle backends

Worktree creation and owner registration share `shared-worktree-create.sh`.
macOS keeps the existing synchronous publication and legacy cleanup guards;
it does not require systemd or a replacement launchd runner. New legacy creations
record their backend and physical identity in `worktree_creation_backends`, not
as managed descendant-completion receipts.

Profile publication uses the managed runner only when Linux cgroup v2 and a
reachable user-systemd version supporting `ExitType=cgroup` are available.
`python3 scripts/worktree-managed-run.py --check-backend` probes that capability
without starting a service. Other hosts select the legacy path **before** creating
the worktree. A failure after managed execution starts is not retried as legacy.
Existing managed records cannot be downgraded by a platform or backend change.

These backends have different evidence: legacy cleanup retains its existing
guards, while managed cleanup requires its cgroup completion receipts. Neither
backend selection nor a dead owner PID is itself permission to delete a worktree.

The shared creator covers host CLI, profile, Pulse, release/recovery, branch
cleanup, planning, workflow-sync, plugin and archive-restore producers. Test
fixtures and the isolated Frontier benchmark guest bootstrap are separate from
the host worktree lifecycle. Callers retain their base-ref, path and ownership
policies; an explicitly reserved empty directory may be admitted without
dropping its reservation. Registration failure preserves the new tree.

Recreating a removed managed worktree at the same path starts a fresh generation,
not a reuse of its completion receipt. The ownership transaction preserves the
closed prior record in `worktree_lifetime_history` before replacing it. Rotation
requires valid completion evidence and a matching creation token durably recorded
**before** Git runs. That fence invalidates the old receipt even if the filesystem
reuses both inode numbers or the creator crashes before registration. Failed
registration rolls back the history/active-record transition but preserves the
pre-creation fence. Incomplete evidence, a different lifetime manager or a stale
token fails closed. Existing trees cannot use this creation-only transition.

Registration does not itself start a supervisor. Inside a managed run, generic
producers bind to the invocation leader; outside one, unavailable Linux
descendant-completion evidence remains unavailable. Temporary cleanup must
preserve managed trees without closed proof, even after its synchronous Git
commands finish. This is not a fallback to a full worktree copy or permission
to downgrade the recorded backend.

Branch-cleanup deletion transports (`<repo>-{local,remote}-branch-cleanup-<pid>`)
are synchronous, process-scoped, detached trees that never host handed-off
work. Their helpers choose the legacy backend before creation and remove the
transport on exit, including timeout signals (GH#35490). Guarded cleanup
(`worktree-helper.sh clean` and the async all-repo pass) reclaims transports
retained by hard kills or by earlier owner-cgroup enrollment. Reclaim requires
an exited creator and recorded owners, no checkout or an unmodified one, and
the usual canonical and lock guards (no process cwd check). It never adopts Pulse records.

## Command lookup (PATH only)

Tools are resolved through PATH on every platform; there are no distro-specific
roots. This lets hosts without `/usr/bin/git` or `/bin/bash` (for example NixOS
without envfs) work with the same code as macOS and Ubuntu.

- **PATH order**: aidevops directories first, then the inherited PATH, then
  `/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` (plus `/opt/homebrew/bin` for
  services) only as a de-duplicated fallback. Builder: `scripts/runtime-env.sh`.
- **Services**: generated systemd units and cron lines bake the installing
  user's sanitised PATH and start via `/usr/bin/env bash`. Launchd plists keep
  `/bin/bash` (macOS only). Re-run setup to regenerate existing units; running
  processes keep their original environment.
- **Shebangs**: `#!/usr/bin/env bash|python3` (`-S python3 -I` for isolated
  mode). `tests/test-portable-shebangs.sh` rejects new absolute interpreters.
- **Native Git**: `aidevops_resolve_native_git` walks PATH, skipping the aidevops
  Git shim, and exports `AIDEVOPS_REAL_GIT_BIN`. Python policy adapters share
  `scripts/native_git.py`. Both identify shims by a resolved sibling
  `canonical-git-command-guard.py`, including symlinked runtime generations.
  Overrides (`AIDEVOPS_REAL_GIT_BIN`, legacy `AIDEVOPS_REAL_GIT`) must be absolute,
  executable regular files and not shims; invalid overrides and missing native
  Git fail closed with `BLOCKED:` rather than falling back to `/usr/bin/git`.
- **Trusted tools** (source access, vault Python, sudo, release-lane `ps`,
  `ssh-keygen`, team-interface helpers): root-owned executable, symlink chain
  and parent directories, with no group/other write. Sticky directories are
  allowed only as ancestors, never as the executable's immediate PATH directory.
  Shell selection delegates to `trusted_executable.py` through an unmodifiable
  `python3 -I -S -B`; the bootstrap uses standard-path portable stat and fails
  closed when unavailable. The Python CLI accepts `<name> [search_path]`:
  exit 1 means unavailable, 2 invalid arguments, 3 untrusted interpreter.
  Python and `trusted-executable.mjs` append platform defaults (`/bin:/usr/bin`)
  for implicit PATH searches; an explicit search path remains exact.
- **Runtime library**: source `runtime-env.sh`, never execute it directly.
  Set `AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1` when sourcing to load functions
  without modifying PATH or Git overrides. Service PATHs preserve stable
  per-user directories even before installation; all builders strip trailing
  slashes before deduplication.

This covers command discovery, not full packaging compatibility: downloaded FHS
binaries may still need native packages, and the model-replay `bwrap` sandbox
still looks for `bwrap` in fixed locations.

The separate opt-in [SRT egress prototype](worker-egress-srt.md) accepts explicit
tool paths for Linux/NixOS and implements a stricter macOS Seatbelt path. It is
synthetic qualification tooling, not a default backend or verified three-platform
security boundary; that reference records AppArmor prerequisites and open gates.

## Native Windows Support Posture

Native Windows remains outside full aidevops platform support. `/optimise-cpu` includes [read-only PowerShell and native monitor guidance](../workflows/optimise-cpu.md#native-windows) for agents with Windows host access. A WSL report observes the Linux guest, not the whole host.

`/optimise-windows-indexing-backups` is a limited experimental local-ops command that audits Windows Search, File History/Windows Backup, OneDrive, and backup-client churn with dry-run recommendations by default.

`/optimise-windows-indexing-backups --apply` writes a user-owned recommendation file only; it does not mutate Windows Search, File History, Windows Backup, OneDrive, Windows Defender, or third-party backup-client settings. WSL2 users should continue to use `/optimise-linux-indexing-backups`.

## WSL2 Getting Started (Windows)

Native Windows (PowerShell) is not supported for full aidevops operation — use WSL2.

**1. Install WSL2** (PowerShell as Administrator):

```powershell
wsl --install
```

Installs Ubuntu by default. Restart when prompted.

**2. Open a WSL2 terminal** — launch "Ubuntu" from the Start menu, or run `wsl` in PowerShell.

**3. Install Homebrew (recommended) or use apt:**

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Add brew to your PATH per post-install instructions. Alternatively, use apt — aidevops detects and uses it automatically.

**4. Install aidevops:**

```bash
# Via npm (recommended)
npm install -g aidevops && aidevops update

# Via Homebrew tap
brew install marcusquinn/tap/aidevops && aidevops update

# Manual
bash <(curl -fsSL https://aidevops.sh/install)
```

**5. Run setup** (detects Linux/WSL2 automatically):

```bash
./setup.sh
```

## Platform Detection

Source `.agents/scripts/platform-detect.sh` to get platform-specific variables:

```bash
source ~/.aidevops/agents/scripts/platform-detect.sh

echo "$AIDEVOPS_PLATFORM"   # macos | linux | wsl2 | windows-native
echo "$AIDEVOPS_SCHEDULER"  # launchd | systemd | cron
```

### Host Facts vs Other Capability Authorities (GH#41327)

To avoid overlapping capability authorities, each layer owns a distinct set of facts:

| Authority | Owner | Facts Owned | Read/Mutate Boundary |
|-----------|-------|-------------|----------------------|
| **Host facts** | `.agents/scripts/platform-detect.sh` | OS platform (`AIDEVOPS_PLATFORM`), effective scheduler backend (`aidevops_scheduler_backend` / `aidevops_use_systemd`), systemd host gate (`aidevops_systemd_host`), and read-only binary resolution for `node` (`aidevops_host_fact_resolve_node`), `shellcheck` (`aidevops_host_fact_resolve_shellcheck`), and Nix-store ownership (`aidevops_host_fact_is_nix_managed`) | Strictly read-only; emits a named refusal on stderr and returns non-zero when a fact cannot be resolved |
| **Runner preclaim capability** | `.agents/scripts/runner-capability-helper.sh` + `project-node-runtime.sh` | Runner-local dispatch admission checks (host IPC health, worker shell, per-repo pinned Node satisfaction) | Admission gate; never owns global OS/scheduler detection |
| **Agent/service capability registry** | `.agents/configs/capability-registry.json` + `.agents/scripts/capability-readiness-helper.py` | Runtime-compatible agent/service readiness and routing metadata (`reference/capability-registry.md`) | Conceptual selection and service readiness; never owns OS/scheduler host facts |

Re-deriving scheduler host facts outside `platform-detect.sh` (for example mixing `uname -s` with scheduler decisions, probing `systemctl --user status`, or selecting backends from `command -v systemctl` without `aidevops_systemd_host`) is checked by `.agents/scripts/capability-rederivation-check.sh` against `.agents/configs/capability-rederivation-allowlist.conf` (advisory step in `.github/workflows/code-quality.yml`).

### Exported variables

| Variable | macOS | Linux (systemd) | Linux (no systemd) | WSL2 |
|----------|-------|-----------------|-------------------|------|
| `AIDEVOPS_PLATFORM` | `macos` | `linux` | `linux` | `wsl2` |
| `AIDEVOPS_SCHEDULER` | `launchd` | `systemd` | `cron` | `systemd` or `cron` |
| `AIDEVOPS_CLIPBOARD_COPY` | `pbcopy` | `xclip -selection clipboard` | `xclip ...` or empty | `clip.exe` |
| `AIDEVOPS_CLIPBOARD_PASTE` | `pbpaste` | `xclip -selection clipboard -o` | ... | `powershell.exe -c Get-Clipboard` |
| `AIDEVOPS_OPEN_CMD` | `open` | `xdg-open` | `xdg-open` | `wslview` |
| `AIDEVOPS_FILE_SEARCH` | `mdfind` | `fd` | `fd` or `locate` | `fd` |
| `AIDEVOPS_PKG_INSTALL` | `brew install` | `sudo apt-get install -y` | varies | `sudo apt-get install -y` |

## Scheduler Backends

### macOS — launchd

Pulse and scheduled tasks run as LaunchAgents in `~/Library/LaunchAgents/`.

- Label prefix: `com.aidevops.*`
- Manage: `launchctl list | grep aidevops`
- Disable pulse: `aidevops config set orchestration.supervisor_pulse false && ./setup.sh`

### Linux — systemd user services (preferred)

When the host runs systemd (`/run/systemd/system` exists, the `sd_booted()` check; `aidevops_systemd_host` in `platform-detect.sh`), aidevops installs systemd user timers. Detection never depends on the exit code of `systemctl --user status`. If `systemctl --user enable` fails on a systemd host, the command prints systemctl's error and exits non-zero; it does not fall back to cron. Cron is used only on hosts without `/run/systemd/system`, or when the operator sets `AIDEVOPS_SCHEDULER=cron` (below). Systemd is preferred over cron: supports `Restart=on-failure`, journal logging, and dependency ordering.

- Service files: `~/.config/systemd/user/aidevops-*.{service,timer}`
- List: `systemctl --user list-timers | grep aidevops`
- Disable pulse: `systemctl --user disable --now aidevops-supervisor-pulse.timer`

#### Scheduler override (`AIDEVOPS_SCHEDULER`)

One resolver, `aidevops_scheduler_backend` / `aidevops_use_systemd` in `platform-detect.sh`, applies the override for every Linux install/enable decision. Sourcing `platform-detect.sh` also keeps an explicit value; `AIDEVOPS_SCHEDULER_DETECTED` always holds the host-detected backend.

| Requested on Linux | Result |
|--------------------|--------|
| unset, or equal to the host backend | host backend (`systemd` when `/run/systemd/system` exists, else `cron`) |
| `cron` on a systemd host | honoured: cron entries are installed, and a timer left by an earlier systemd install is removed so one backend stays active |
| `systemd` on a host without systemd | refused with a stderr diagnostic; the host backend (`cron`) is used |
| anything else (`launchd`, typos) | refused with a stderr diagnostic; the host backend is used |

- Cron may be absent (for example NixOS). With `cron` selected and no `crontab`, setup, deferred jobs, auto-update, repo-sync and repo-aidevops-health print an error naming the missing `crontab` and install nothing. They never report success and never substitute the other backend. Unset `AIDEVOPS_SCHEDULER` or install cron.
- A failed `systemctl --user enable` is reported and never retried as cron, with or without an override.
- Paths that follow the host instead of the override, because they only remove: `setup.sh` scheduler uninstall (`_uninstall_scheduler`, `_uninstall_pulse`), `cleanup_legacy_dashboard_launchagent` and the legacy pulse-merge-routine unit removal.
- `migrate_cron_to_systemd` only removes cron entries that have a matching timer. With `AIDEVOPS_SCHEDULER=cron` it skips, without writing its once-only marker, so it still runs after the override is unset.
- macOS (`launchd`), Windows and unknown platforms have one backend; an override there is reported and ignored.
- `repo-sync`, `repo-aidevops-health` and `auto-update` status commands use an explicit value as given; their install and disable paths remove the other backend's leftovers.

### Linux — cron (fallback)

Used when systemd is unavailable (containers, older distros, WSL2 without systemd).

- List: `crontab -l | grep aidevops`
- Disable pulse: `crontab -e` and remove the `supervisor-pulse` line

## Known Limitations on Linux/WSL2

Ubuntu 26.04 uses uutils coreutils 0.10.0, whose `mkdir` can report success to
both concurrent creators of the same directory (GH#40582). In the original
2,000-iteration reproduction, double successes were: uutils `mkdir` **885**,
GNU `gnumkdir` **0**, and uutils `ln -s` **0**. Locking scripts source
`scripts/mkdir-exclusive.sh` (also loaded by `shared-constants.sh`): on uutils
it selects `gnumkdir`, or Python's exclusive `os.mkdir` when GNU is absent.
The Python fallback supports plain operands, `--`, octal `-m` (000–777) and `-v`; unsupported
options/modes fail closed and `-p` retains native behavior. GNU and macOS commands
are unchanged. New standalone lock scripts must source this library before locking.

| Feature | macOS | Linux | Notes |
|---------|-------|-------|-------|
| Clipboard auto-copy | pbcopy | xclip / xsel / wl-copy | Install `xclip` for clipboard support |
| Open URL | `open` | `xdg-open` | Works in desktop Linux; no-op in headless |
| Spotlight search | mdfind | fd / locate | `fd` recommended |
| Apple Mail integration | Full | Not available | macOS-only (Contacts.app, Calendar.app) |
| osascript / AppleScript | Full | Not available | macOS-only |
| Reminders.app | Full | todoman (via caldav) | Different backend |
| Calendar.app | Full | khal (via caldav) | Different backend |
| Contacts.app | Full | khard (via carddav) | Different backend |
| OrbStack VMs | macOS only | N/A | Use native Docker on Linux |
| MiniSim | macOS only | N/A | iOS/Android emulator launcher |
| serve-sim | macOS Apple Silicon only | N/A | Browser-visible Apple Simulator stream/control |
| ClaudeBar | macOS only | N/A | Menu bar quota monitor with live background refresh for Claude, Codex, Gemini, Copilot, Antigravity, Kimi, Kiro, and Amp |

## Local runtime substitutes (headless workers)

A macOS runner usually can run "Linux-only" or WordPress work locally. Before a
worker ends with `runner_capability_unmet` for a missing platform or runtime
(GH#40636), it checks these routes, one bounded attempt each:

| Need | Detect | Route |
|------|--------|-------|
| Linux userland or tool (`bwrap`, GNU tools, `apt` packages) | `docker info`, `orb version`, `container --version` | `docker run --rm -v "$PWD":/w -w /w <image> <cmd>` or `container run --rm -v "$PWD":/w -w /w <image> <cmd>`; for a full Linux host, `orb create ubuntu aidevops-<issue>`, `orb run -m aidevops-<issue> <cmd>`, then `orb delete -f aidevops-<issue>` on success and failure |
| Container runtime | `docker info` (OrbStack engine), `container --version` (Apple, macOS 26+) | `docker run` or `container run` as above; label anything that outlives the command per `tools/containers/disposable-resources.md` |
| WordPress site | `npx --version`, `php --version`, `docker info` | per-worktree WordPress Playground, run from the plugin or theme root (`npx @wp-playground/cli server --auto-mount`), or a labelled Docker `wordpress` stack; see `tools/wordpress/wp-dev.md` |
| Existing LocalWP site | `localhost-helper.sh list-localwp` | read-only, or `local-site-sync-helper.sh` only; LocalWP sites are shared by all sessions |
| Private network peer | mesh client already connected (NetBird, Tailscale, ZeroTier) | use the existing route only |

Limits:

- Never connect, disconnect or switch a host VPN (IVPN, WireGuard, Nostr VPN).
  It changes routing for every session on the runner and for the operator.
  When a brief needs a specific exit network, run that work in a container
  with its own tunnel only if the brief names the config secret. Otherwise the
  blocker stands.
- A repo doc that requires "a Linux runner" is met by an OrbStack Linux VM or
  container unless it forbids VMs or containers, or needs real hardware
  (for example a self-hosted runner's devices or network identity).
- Inside a Linux `pulse-cgroup-v1` managed worktree, the containment rule in
  `prompts/worker-efficiency-protocol.md` still forbids container handoff.
- `runner_capability_unmet` remains correct when no route exists, the route
  fails (record the command and error), or the brief forbids it.

## Installing Clipboard Tools on Linux

```bash
# Ubuntu/Debian
sudo apt-get install -y xclip

# Fedora
sudo dnf install -y xclip

# Arch
sudo pacman -S xclip

# Wayland (use wl-clipboard instead)
sudo apt-get install -y wl-clipboard
```

## Enabling systemd in WSL2

WSL2 Ubuntu 22.04+ supports systemd by default. Enable if not already active:

```bash
systemctl --user status

# If not running, enable in /etc/wsl.conf then restart WSL
echo -e "[boot]\nsystemd=true" | sudo tee /etc/wsl.conf
# wsl --shutdown (from PowerShell), then reopen Ubuntu
```

## CI/CD

Required CI runs on `ubuntu-latest`; macOS `/bin/bash` 3.2 parse coverage comes from a digest-pinned `bash:3.2` container in `.github/workflows/code-quality.yml` and from `pre-commit-hook.sh` on any Mac. Hosted macOS runners are not on the merge path (GH#36686); PATH portability CI also runs only on Ubuntu.

`commit-and-pr` runs `.agents/scripts/macos-local-checks.sh` for macOS-sensitive
changes, including sandbox/model replay, platform detection and PATH portability.
On Darwin it runs native platform assertions, the model replay benchmark and the
former macOS PATH suites, recording results in the PR's Runtime Testing section.
On other hosts it adds `needs-macos-verification` and requests review from the
registered `macos_maintainer` (falling back to `maintainer`); assignment is used
when review cannot be requested, including self-review. No sensitive diff means
no label or request. Missing/ambiguous registration is reported, never guessed.

On a Darwin pulse host authenticated as that repository's registered macOS
maintainer, `pulse-macos-verification.sh` automatically checks open, non-draft PRs
labelled `needs-macos-verification` after early dispatch. It only executes
same-repository heads whose authors have write, maintain or admin permission and
whose required checks have passed. Unknown permissions, forks and pending or
failed required checks fail closed. Other hosts do not query GitHub for this stage;
other logins do not query PRs.

The isolated background stage attempts at most one PR per cycle, in an owned,
locked, clean detached scratch worktree at the exact head SHA. Its default total
budget is 1,200 seconds (`AIDEVOPS_PULSE_MACOS_VERIFICATION_BUDGET_SECONDS`), so
native suites never consume dispatch budget. Guarded non-force cleanup preserves
unexpected dirty state. Attempts are keyed by repository, PR and head under
`~/.aidevops/.agent-workspace/state/macos-verification/`; a failed or interrupted
head is not executed again. A failure retains the label and posts one SHA-keyed
comment naming the failing suite with at most 40 output lines. Failed comment
delivery is retried without rerunning code; a new head gets a fresh attempt.

For a manual run (including retrying a failed head), the maintainer checks out the
exact clean PR head on a Mac and runs:

```bash
bash .agents/scripts/macos-local-checks.sh verify-pr PR_NUMBER OWNER/REPO
```

This records native results in Runtime Testing and clears the label only after
successful checks and an unchanged remote head. Fetch the PR base first if its
object is unavailable locally. `macos-verification-refresh.yml` restores the
handoff label on every later push to a sensitive PR, without executing PR code.
Previous SHA-scoped Runtime Testing results remain historical evidence, not
verification of the new head. A delayed event can conservatively restore the
label after verification; rerun `verify-pr` for the current head in that case.
`AIDEVOPS_MACOS_CHECKS_HOST=Linux` forces the
handoff path for testing; it cannot manufacture a native pass on Linux. The
label is a verification handoff, not a hosted runner or approval bypass.
