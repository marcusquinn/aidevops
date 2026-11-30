<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Auth Troubleshooting

Use when a user reports "Key Missing", auth errors, or the model has stopped responding.
All recovery commands work from any terminal — no working model session required.

> **Anthropic uses OAuth only** (Claude Pro/Max). `opencode auth login` prompts for an API key — do not use it for OAuth. Use `aidevops model-accounts-pool add anthropic` (opens browser) or OpenCode TUI: `Ctrl+A` → Anthropic → Login with Claude.ai.

## Start here: diagnose

```bash
aidevops update                                   # ensure latest version first
aidevops model-accounts-pool diagnose             # full pipeline check — covers everything below
```

`diagnose` checks the entire auth pipeline in one command: pool file, auth.json, plugin
files, OpenCode version, CCH billing constants, live token validity, and recent errors.
Share its output when reporting auth issues.

## Recovery flow (run after diagnose identifies the issue)

```bash
aidevops model-accounts-pool status               # 1. pool health at a glance
aidevops model-accounts-pool check                # 2. live token validity per account
aidevops model-accounts-pool rotate anthropic     # 3. switch account if rate-limited
aidevops model-accounts-pool reset-cooldowns      # 4. clear cooldowns if all accounts stuck
aidevops model-accounts-pool add anthropic        # 5. re-add account if pool empty
```

## Symptom → command

| Symptom | Command |
|---------|---------|
| Any auth issue (start here) | `diagnose` |
| `rate-limited` in status | `rotate anthropic` |
| All accounts in cooldown | `reset-cooldowns` |
| `auth-error` in status | `add anthropic` (re-auth via browser) |
| Pool empty (no accounts) | `add anthropic` or `import claude-cli` |
| Re-authed but still broken | `assign-pending anthropic` |
| "invalid request data" | `diagnose` (checks CCH, plugin, full pipeline) |
| Error affects all providers | `reset-cooldowns all` then `check` |
| Google Gemini CLI rate-limited | `rotate google` |
| Google token expired | `refresh google` or `add google` |

## Command reference

| Command | Description |
|---------|-------------|
| `diagnose` | Full pipeline check (pool, plugin, CCH, runtime, recent errors) |
| `status` | Aggregate counts per provider |
| `list` | Per-account detail + expiry |
| `check [provider]` | Live API validity test |
| `rotate [provider]` | Switch to next available account NOW |
| `reset-cooldowns [all]` | Clear rate-limit cooldowns (pool file only) |
| `assign-pending <provider>` | Assign stranded pending token |
| `add anthropic` | Claude Pro/Max — browser OAuth |
| `add openai` | ChatGPT Plus/Pro — browser OAuth |
| `add cursor` | Cursor Pro — reads from local IDE |
| `add google` | Google AI Pro/Ultra/Workspace — browser OAuth |
| `import claude-cli` | Import from existing Claude CLI auth |
| `remove <provider> <email>` | Remove an account |

All commands prefixed with `aidevops model-accounts-pool`.

## Google AI Pool

Supports Google AI Pro (~$25/mo), Ultra (~$65/mo), and Workspace with Gemini add-on. Tokens injected as `GOOGLE_OAUTH_ACCESS_TOKEN` (ADC bearer token) — picked up by Gemini CLI, Vertex AI SDK, and `generativelanguage.googleapis.com` automatically. Google auth failures never affect Anthropic/OpenAI/Cursor providers.

**Health check:** `aidevops model-accounts-pool check google` validates against `generativelanguage.googleapis.com/v1beta/models`.

## Linux: GNOME Keyring

Applies when `gh` keeps its token in the Secret Service keyring: no `GH_TOKEN`/`GITHUB_TOKEN`, and no `oauth_token` in `~/.config/gh/hosts.yml`.

- **Locked keyring.** Every keyring-backed `gh` call opens an unlock prompt and blocks. Pulse, routines and the merge routine skip the cycle instead, with one WARN (`Linux Secret Service keyring is locked or unavailable; skipping cycle without prompting`) in `~/.aidevops/logs/pulse.log`. Re-checks back off for 10 minutes through `~/.aidevops/.agent-workspace/tmp/keychain-locked.marker` (GH#40782).
- **Check state** (never prompts): `busctl --user call org.freedesktop.secrets /org/freedesktop/secrets/collection/login org.freedesktop.DBus.Properties GetAll s org.freedesktop.Secret.Collection`. `"Locked" b true` means locked; no `Locked` value means the state is unknown. Do not use `busctl get-property ... Locked`: as the first call on a new connection it can abort gnome-keyring-daemon (`assertion 'client' failed`, upstream race in 48.0 through 51.1), and the daemon restarts locked (GH#40814).
- **Unlock** from the desktop session (log in, or Seahorse). The next cycle after the backoff resumes; delete the marker to resume at once.
- **Daemon crash or restart.** A crashed or restarted gnome-keyring-daemon comes back locked, because it has no login password. Check with `journalctl --user -u gnome-keyring-daemon`. After unlocking, restart Secret Service clients that cached the old daemon, such as GNOME Remote Desktop (`systemctl --user restart gnome-remote-desktop`); they keep failing until restarted.
- **Memory leak.** gnome-keyring before 51.0 leaks a session on every secret read (fixed upstream in 51.0). The daemon can grow to gigabytes, be OOM-killed, and restart locked. Check with `gnome-keyring-daemon --version`. aidevops warns through the `gnome-keyring-session-leak` advisory, and `memory-pressure-monitor.sh` logs a WARNING when the provider passes `KEYRING_RSS_WARN_MB` (default 256). Fix: upgrade gnome-keyring to 51.0 or later.
- **Fewer reads.** Pulse and the merge routine read the token once per run and reuse it for their own `gh` calls; it is never exported to workers. A token supplied in the environment, or `gh auth login --insecure-storage` (plaintext `hosts.yml`, mode 600), bypasses the keyring entirely; weigh that against storing the token unencrypted.

## Key diagnostic facts

- "Key Missing" = plugin didn't load or pool is empty — check `aidevops model-accounts-pool status`.
- `rotate` updates `process.env.ANTHROPIC_API_KEY` (and `OPENAI_API_KEY`, `GOOGLE_OAUTH_ACCESS_TOKEN`) and `auth.json` immediately — takes effect on the next API call.
- `reset-cooldowns` clears **pool file** cooldowns only; in-memory cooldown in a running process requires a restart or `/model-accounts-pool reset-cooldowns` inside an active session.
- `assign-pending` needed when OAuth completes but email lookup fails — token saved as `_pending_<provider>` until assigned.
- Pool file: `~/.aidevops/oauth-pool.json` — if corrupt or missing, `add` recreates it.
- If `ANTHROPIC_API_KEY` is set in your shell (e.g. `.bashrc`), pool injection overrides it at startup. Remove manual API key env vars to avoid confusion.
- Google tokens expire after ~1 hour (standard OAuth2). Pool auto-refreshes via stored refresh token; if refresh fails, re-auth with `add google`.
