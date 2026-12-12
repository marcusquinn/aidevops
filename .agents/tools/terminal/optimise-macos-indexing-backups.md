---
description: macOS indexing and backup optimisation guidance for Spotlight, Time Machine, and Backblaze
mode: subagent
tools:
  read: true
  bash: true
  grep: true
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# macOS Indexing and Backup Optimisation

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Purpose**: Reduce local CPU, disk I/O, and backup churn from reproducible caches and generated files.
- **Command**: `/optimise-macos-indexing-backups`.
- **Helper**: `scripts/optimise-indexing-backups-helper.sh macos scan`.
- **Default**: dry-run recommendations only.
- **Beyond indexing**: for applications, file watchers, workers and builds, see `/optimise-cpu` (`tools/terminal/optimise-cpu.md`). Do not carry approval between workflows.

<!-- AI-CONTEXT-END -->

## Distinguish Apple background work

Use repeated CPU-time deltas and Activity Monitor's disk counters during the same workload. Process names vary by macOS version. Check these separately; neither a large index nor a feature being enabled proves current CPU use.

- **Volume search:** `mdutil -s /` reports indexing policy for that volume, not activity. Check `mds`, `mds_stores` and `mdworker*` against recent writes and the `macos spotlight` report.
- **App search and suggestions:** `corespotlightd`, `spotlightknowledged*` and `suggestd` can be busy independently of volume search. Do not infer Apple Intelligence activity or a specific requesting app from their names alone.
- **iCloud and File Provider:** compare `bird`, `cloudd` and `fileproviderd` activity with Finder's iCloud status and the relevant provider's progress or errors. Shared services can handle other apps. Check whether the writer targets a synced folder, including Desktop or Documents if enabled. A deletion backlog can outlast a build; compare progress before assuming a stall.
- **Photos and media:** distinguish library sync (`photolibraryd`, `cloudphotod`) from analysis or conversion (`photoanalysisd`, `mediaanalysisd`, `VideoConversionService`). Check Photos' sync status if available. Recent imports or OS upgrades can trigger finite work.

Use aggregate status only. Do not enumerate filenames, download placeholders, inspect private CloudDocs or Accounts databases, wipe indexes or history, disable Apple services or sign out. Missing status is unknown, not an empty queue. An indexing or backup approval does not cover cloud sync or feature changes.

## Safe exclusions

Prefer generated/cache directories: `~/Library/Caches/`, `~/Library/Logs/`, `~/.cache/`, package-manager caches, reinstallable toolchains (`~/.bun/`, `~/.rustup/`), re-downloadable local models (`~/.lmstudio/`), OrbStack VM data (`~/Library/Group Containers/HUAQ24HBR6.dev.orbstack/`, a continuously rewritten disk image), OpenCode generated session data (`~/.local/share/opencode/snapshot/` and `storage/`; keep `opencode.db`), simulator caches, aidevops cache/log/lock directories, and generated project paths like `<repo-root>/**/node_modules/`, `<repo-root>/**/.next/`, `<repo-root>/**/.turbo/`, `<repo-root>/**/dist/`, `<repo-root>/**/build/`, and `<repo-root>/**/coverage/`.

Do not exclude the whole home directory, project source trees, `Documents`, `Desktop`, `Downloads`, `.ssh`, `.gnupg`, broad configuration directories, or entire application support trees.

## Coverage report

`scan` lists each existing candidate with its Time Machine (`tmutil isexcluded`) and Backblaze (longest `bzdirfilter` prefix match in `bzinfo.xml`) status, and `--json` emits it as `coverage`. Backblaze `excluded-via-apple` means the path is Time Machine-excluded and no uploads under it appear in the two newest daily upload logs; `included-uploading:N` means Backblaze uploaded N files there anyway, so add a Backblaze folder exclusion. Override the Backblaze data paths with `AIDEVOPS_BACKBLAZE_BZINFO` and `AIDEVOPS_BACKBLAZE_BZDATA`. Scan is read-only; `apply` writes Spotlight markers and sticky `tmutil addexclusion` entries only.

Backblaze's "Also exclude Apple-specified exclusions" setting (`use_time_machine_excludes` in `bzinfo.xml`, reported as `backblaze.apple_exclusions`) honours some Time Machine exclusions, which helps with project `node_modules` that Backblaze folder rules cannot match by pattern. It is not reliable for directories whose children rotate: with it enabled, Backblaze still uploaded about 227,000 files in two days from tmutil-excluded `~/.aidevops/agents-backups/<timestamp>/`. Trust upload evidence over the setting. Recommend enabling it when it is `false`.

`macos spotlight` is an opt-in, read-only report that shows Spotlight visibility and Time Machine/Backblaze coverage side by side for repo/worktree roots, the isolated OpenCode v2 runtime root and its generated leaves (`data/pnpm/store`, `cache/uv`, `tmp/node-compile-cache`), and separate Antigravity app, IDE, agy and browser-cache locations. Counts use `kMDItemContentTypeTree == "public.item"` with a `/Applications` positive control. A missing `mdfind`/`timeout`, timeout, malformed count or failed control gives `unknown`, never 0; 0 only means no matches, not proof of exclusion or inactivity. Spotlight and backup decisions are independent: Spotlight evidence never justifies stopping backups. Only after backup churn evidence, consider Search Privacy for generated cache leaves (never databases, brain, history, sources or whole application support trees), then rerun the same query to verify before/after. It never writes markers, exclusions or settings, and prints no filenames.

`macos churn [--days N] [--min-files N] [--top N] [--json]` ranks directories by recent Backblaze uploads from `bzdata/bzlogs/bzreports_lastfilestransmitted/*.log` (read-only, via `scripts/backup-churn-report.py`). Rotating names such as timestamps, PIDs and hashes collapse to `*`. Each row shows Backblaze and Time Machine status. Exclude generated, cache and rotating-state rows from both tools; keep source files and `.git/objects`.

For system-wide offenders beyond fseventsd/Backblaze (sustained CPU, physical footprint, app groups, OpenCode session mapping, Spotlight on external volumes), run `scripts/resource-hotspots-helper.sh report` (read-only, no sudo).

Runaway `fseventsd` memory can come from high file churn combined with full backup rescans. `fseventsd` itself cannot exclude paths, so the fix is to reduce churn and exclude churn-heavy paths from FSEvents consumers. Use `sudo fs_usage -w -f filesys` to identify the top writers.

Canonical `.git` with many workers: `.git/objects` sees steady loose-object and repack churn (observed ~42,000 daily Backblaze entries at ~480 linked worktrees). Do not exclude it, because it holds unpushed commits. Run `canonical-recovery-helper.sh maintenance-gc --repo <path>` and apply its `INCREMENTAL_MAINTENANCE_*` recommendation when shown. `.git/worktrees/` is per-worktree admin metadata for trees that are already excluded, so it is safe to exclude: `worktree-exclusions-helper.sh backfill` applies Spotlight/Time Machine exclusions to it, and `setup-backblaze` prints valid `excludefname_rule` lines (all criteria attributes, `"*"` to skip) for `/.git/worktrees/` and `/.git/logs/refs/remotes/` (remote-tracking reflogs, about 32% of observed uploads in one 36 h sample). Local-branch reflogs (`.git/logs/refs/heads/`) stay included as the recovery path for unpushed work. The rules file is root-owned and rewritten on "Inherit Backup State" merges, so output is print-only: back it up, edit, restart Backblaze.

## System notes

- Spotlight: use `.metadata_never_index` for writable generated directories; use `mdutil -s` and `mdutil -a -s` for status only.
- Time Machine: recommend `tmutil addexclusion` and verify with `tmutil isexcluded` when permissions allow.
- Backblaze: editable rules live in `/Library/Backblaze.bzpkg/bzdata/bzexcluderules_editable.xml`; GUI-visible directory exclusions are `bzdirfilter` entries in `/Library/Backblaze.bzpkg/bzdata/bzinfo.xml` and should be mirrored to `.sidecopy` when present. Back up XML files, validate XML, and never print account, login, token, or identity fields. `skipFirstCharThenStartsWith` omits the leading slash, for example `users/<user>/` or `volumes/<volume>/`.
