---
description: Audit and safely optimise macOS indexing and backup exclusions
agent: Build+
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

```bash
~/.aidevops/agents/scripts/optimise-indexing-backups-helper.sh macos scan $ARGUMENTS
```

## Safety contract

- Dry-run is the default.
- Do not exclude the whole home directory, project source trees, `Documents`, `Desktop`, `Downloads`, `.ssh`, `.gnupg`, or broad app support directories.
- Redact or avoid backup identity, login, token, and account fields in all output.
- Config-file mutation requires `--apply`, a backup copy, and XML/config validation.

## macOS coverage

- Spotlight: check `mdutil` status and create `.metadata_never_index` only in writable generated/cache directories.
- Time Machine: recommend `tmutil addexclusion`; verify with `tmutil isexcluded` when permissions allow.
- Backblaze: detect editable XML locations, recommend generic `bzexcluderules_editable.xml` rules, and avoid printing sensitive fields.
- Backblaze health (read-only): `optimise-indexing-backups-helper.sh macos health` reports `ok`, `stale:<hours>` (no upload for 48 h, override `AIDEVOPS_BACKBLAZE_STALE_HOURS`), `safety_frozen:<hint>`, `unknown` or `not-installed`; a non-ok result surfaces via `reminder` as a one-line user action (resolving a freeze needs the user's private encryption key, never AI).
- fseventsd health (read-only, macOS only): `macos health` also prints `fseventsd_health=ok`, `runaway:<rss_gib>` or `unknown` using `pgrep` and `ps` RSS/%CPU telemetry; `health --json` includes the `fseventsd_health` field. RSS above 2 GiB is runaway (override with a positive `AIDEVOPS_FSEVENTSD_RSS_GB`). Unavailable telemetry or an invalid threshold is `unknown`, not healthy. The existing `reminder` path surfaces a warning with observed RSS and `sysctl vm.swapusage` swap use, asking the user to run `sudo killall fseventsd` in a terminal or reboot; the helper never executes sudo. Reminder consumers also record runaway capacity loss through `throttle-report-helper.sh report` at most once per day after a successful report, without changing dispatch limits. Desktop notifications use the existing notification interval and respect `--no-notify` and headless mode; health itself never reports or notifies.
- High-churn paths: user caches, package caches, simulator caches, aidevops runtime cache/log/lock directories, and generated project directories such as `<repo-root>/**/node_modules/`, `<repo-root>/**/.turbo/`, `<repo-root>/**/dist/`, and `<repo-root>/**/coverage/`.

## Repeated dependency installs during worker launches

Before limiting workers, compare `precreate.restore_deps` timings and restore skips in the dispatch log with each worktree's private `aidevops/js-restore.json` under `git rev-parse --absolute-git-dir`. A busy **same worktree** means another writer holds that destination; a busy **global copy** means a copy or policy install holds the shared lock. Independent macOS hoisted pnpm clones use separate destination locks. Never point two worktrees at a writable shared `node_modules`.

One `pnpm install --frozen-lockfile --prefer-offline --ignore-scripts` is expected during clone reconciliation. A later rewrite of `node_modules/.modules.yaml` is a clue to another install, not proof of waste. Check the project's fresh-worktree instructions, required local binaries, generated files and lifecycle hooks before making an install conditional. A successful restore does not mean install scripts ran.

## Opt-in worktree volume (t19548)

Time Machine local snapshots are APFS volume snapshots, so deleting worktrees on the Data volume can free no `df` space until snapshots thin, even when the worktree base is TM-excluded. `worktree-volume-helper.sh` (dry-run by default) adds a no-quota APFS volume in the same container, excludes it from Time Machine and Spotlight, and prints `AIDEVOPS_WORKTREE_BASE_DIR` / `AIDEVOPS_DEPENDENCY_SEED_DIR`. Existing worktrees are never moved.

```bash
# Privileged human-owned setup (requires root + Full Disk Access for tmutil -v / mdutil):
sudo ~/.aidevops/agents/scripts/worktree-volume-helper.sh create --apply
# Configure the same-volume pnpm store and reconcile canonical node_modules BEFORE seeding
# so the seed's .modules.yaml matches reconciliation:
pnpm config set store-dir /Volumes/aidevops-worktrees/.pnpm-store --location=global
pnpm --dir <repo-path> install --frozen-lockfile
# Run seed as the regular repository-owning user (trusted-source checks reject foreign-owned files):
~/.aidevops/agents/scripts/worktree-volume-helper.sh seed <repo-path> --apply
~/.aidevops/agents/scripts/worktree-volume-helper.sh status
```

- `clonefile(2)` cannot cross volumes. `seed` copies the repo's hoisted `node_modules` onto the volume, stamped with the `pnpm-lock.yaml` digest; worktree clones then use it. Without a current seed, cross-volume cloning is refused (`cross-volume-seed-missing`) instead of silently full-copying. Re-run `seed` after lockfile changes. Repos that are not hoisted pnpm workspaces are refused. Set pnpm `store-dir` on the volume as the helper prints.
- Before relying on it, verify on your macOS version: `tmutil listlocalsnapshots /Volumes/<name>` stays empty after a backup, and deleting a 10 GB file there restores `df` free space while a Data-volume snapshot exists. Not enabled by default until the sparse-checkout, O(1) retirement and pool children are measured.
- Linux: use a separate btrfs subvolume or zfs dataset for the worktree base, excluded from snapshot tooling, with the dependency seed on the same filesystem for `cp --reflink`.

## Verification

Run:

```bash
~/.aidevops/agents/scripts/optimise-indexing-backups-helper.sh macos scan --dry-run --json
~/.aidevops/agents/scripts/optimise-indexing-backups-helper.sh macos status
```

## Optional coverage audit

Run `optimise-indexing-backups-helper.sh macos spotlight` (read-only, opt-in; no apply changes). It reports Spotlight counts validated by an `/Applications` positive control (failures are `unknown`, never 0) next to Time Machine and Backblaze coverage for repo roots, isolated runtime cache leaves and Antigravity locations. Treat Spotlight and backup coverage as independent decisions; validate any Search Privacy change by rerunning the same query before and after. See `tools/terminal/optimise-macos-indexing-backups.md`.
