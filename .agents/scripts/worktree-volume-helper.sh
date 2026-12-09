#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# worktree-volume-helper.sh — opt-in macOS worktree volume (t19548, GH#41531).
#
# Time Machine local snapshots are APFS volume snapshots: deleted worktree data
# on the Data volume stays pinned until snapshots thin, even when the worktree
# directory is TM-excluded. A dedicated APFS volume in the same container shares
# free space but is excluded from Time Machine and Spotlight, so deletes free
# space immediately.
#
# APFS clonefile(2) cannot cross volumes, so node_modules clones from the
# canonical repo would silently become full copies. `seed` places a per-repo,
# lockfile-stamped copy of the hoisted node_modules on the new volume;
# _worktree_dependency_hoisted_seed.py clones from it (AIDEVOPS_DEPENDENCY_SEED_DIR)
# and refuses cross-volume cloning when no current seed exists.
#
# Usage:
#   worktree-volume-helper.sh create [--name NAME] [--container diskN] [--apply]
#   worktree-volume-helper.sh seed <repo-path> [--name NAME] [--apply]
#   worktree-volume-helper.sh status [--name NAME]
#   worktree-volume-helper.sh help
#
# Dry-run is the default; --apply mutates. Existing worktrees are never moved;
# they drain through normal cleanup. No quota is set (space is shared).
#
# Linux equivalent: use a separate btrfs subvolume or zfs dataset for the
# worktree base and exclude it from snapshot tooling (snapper config / zfs
# `com.sun:auto-snapshot=false`); reflink (`cp --reflink`) also needs one
# filesystem, so keep the dependency seed on the same subvolume's filesystem.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
DEFAULT_NAME="aidevops-worktrees"
SEED_DIR_NAME=".aidevops-dependency-seed"

_usage() {
	sed -n '/^# Usage:/,/^# Linux equivalent/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | sed '$d'
	return 0
}

_require_macos() {
	if [[ "$(uname -s)" != "Darwin" ]]; then
		printf 'worktree-volume-helper: APFS volumes are macOS-only (see header for Linux btrfs/zfs notes)\n' >&2
		return 1
	fi
	return 0
}

# Print a command; execute it only when apply is "1".
_run() {
	local apply="$1"
	shift
	printf '%s %s\n' "$([[ "$apply" == "1" ]] && echo '+' || echo '[dry-run]')" "$*"
	if [[ "$apply" == "1" ]]; then
		"$@"
	fi
	return 0
}

_data_container() {
	local ref
	ref="$(diskutil info /System/Volumes/Data 2>/dev/null | awk -F: '/APFS Container Reference/ && !seen {gsub(/[ \t]/,"",$2); print $2; seen=1}')"
	if [[ -z "$ref" ]]; then
		ref="$(diskutil info /System/Volumes/Data 2>/dev/null | awk -F: '/Part of Whole/ && !seen {gsub(/[ \t]/,"",$2); print $2; seen=1}')"
	fi
	printf '%s\n' "$ref"
	return 0
}

_volume_path() {
	local name="$1"
	printf '%s%s\n' "/Volumes/" "$name"
	return 0
}

_is_mounted_apfs_volume() {
	local volume="$1"
	local info="" mount_point="" fs_type=""
	[[ -d "$volume" && ! -L "$volume" ]] || return 1
	info="$(diskutil info "$volume" 2>/dev/null)" || return 1
	mount_point="$(printf '%s\n' "$info" | awk -F: '/^[[:space:]]*Mount Point:/ && !seen {sub(/^[[:space:]]+/, "", $2); print $2; seen=1}')"
	fs_type="$(printf '%s\n' "$info" | awk -F: '/^[[:space:]]*(File System Personality|Type \(Bundle\)):/ && !seen {sub(/^[[:space:]]+/, "", $2); print $2; seen=1}')"
	[[ "$mount_point" == "$volume" && "$fs_type" == *APFS* ]]
	return $?
}

_cmd_create() {
	local name="$DEFAULT_NAME" container="" apply=0
	local opt
	while [[ $# -gt 0 ]]; do
		opt="${1:-}"
		case "$opt" in
		--name) name="${2:?--name needs a value}"; shift 2 ;;
		--container) container="${2:?--container needs a value}"; shift 2 ;;
		--apply) apply=1; shift ;;
		*) printf 'unknown option: %s\n' "$opt" >&2; return 2 ;;
		esac
	done
	_require_macos || return 1
	if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
		printf 'invalid volume name: %s\n' "$name" >&2
		return 2
	fi
	local volume
	volume="$(_volume_path "$name")"
	if [[ -e "$volume" || -L "$volume" ]]; then
		if _is_mounted_apfs_volume "$volume"; then
			printf 'volume already mounted at %s; skipping addVolume\n' "$volume"
		else
			printf 'refusing to reuse %s: exists but is not a mounted APFS volume\n' "$volume" >&2
			return 1
		fi
	else
		[[ -n "$container" ]] || container="$(_data_container)"
		if [[ -z "$container" ]]; then
			printf 'cannot detect APFS container; pass --container diskN\n' >&2
			return 1
		fi
		_run "$apply" diskutil apfs addVolume "$container" APFS "$name"
	fi
	_run "$apply" tmutil addexclusion -v "$volume"
	_run "$apply" mdutil -i off "$volume"
	printf '\nAdd to your shell profile or ~/.config/aidevops/credentials.sh (new worktrees only):\n'
	printf '  export AIDEVOPS_WORKTREE_BASE_DIR="%s/worktrees"\n' "$volume"
	printf '  export AIDEVOPS_DEPENDENCY_SEED_DIR="%s/%s"\n' "$volume" "$SEED_DIR_NAME"
	printf 'Before seeding, configure the same-volume pnpm store and refresh each canonical repo so .modules.yaml matches:\n'
	printf '  pnpm config set store-dir %s/.pnpm-store --location=global\n' "$volume"
	printf '  pnpm --dir <repo-path> install --frozen-lockfile\n'
	printf 'Then per repo: worktree-volume-helper.sh seed <repo-path> --apply\n'
	return 0
}

_cmd_seed() {
	local repo="" name="$DEFAULT_NAME" apply=0
	local opt
	while [[ $# -gt 0 ]]; do
		opt="${1:-}"
		case "$opt" in
		--name) name="${2:?--name needs a value}"; shift 2 ;;
		--apply) apply=1; shift ;;
		-*) printf 'unknown option: %s\n' "$opt" >&2; return 2 ;;
		*) repo="$opt"; shift ;;
		esac
	done
	[[ -n "$repo" && -d "$repo" ]] || { printf 'seed needs an existing <repo-path>\n' >&2; return 2; }
	_require_macos || return 1
	local volume
	volume="$(_volume_path "$name")"
	_is_mounted_apfs_volume "$volume" || { printf 'volume %s is not a mounted APFS volume; run create first\n' "$volume" >&2; return 1; }
	local seed_dir="$volume/$SEED_DIR_NAME" store_dir="$volume/.pnpm-store"
	local current_store=""
	if command -v pnpm >/dev/null 2>&1; then
		current_store="$(pnpm config get store-dir 2>/dev/null || true)"
		if [[ -n "$current_store" && "$current_store" != "$store_dir" && "$current_store" != "$store_dir"/* ]]; then
			printf 'warning: active pnpm store-dir (%s) differs from %s; set store-dir and run pnpm install --frozen-lockfile in %s before seeding so .modules.yaml matches reconciliation\n' \
				"$current_store" "$store_dir" "$repo" >&2
		fi
	fi
	_run "$apply" mkdir -p "$seed_dir" "$volume/worktrees"
	if [[ "$apply" == "1" ]]; then
		python3 "$SCRIPT_DIR/_worktree_dependency_hoisted_seed.py" seed "$repo" "$seed_dir" || {
			printf 'refusing to enable the volume for %s: dependency provisioning would copy\n' "$repo" >&2
			return 1
		}
	else
		printf '[dry-run] python3 _worktree_dependency_hoisted_seed.py seed %s %s\n' "$repo" "$seed_dir"
	fi
	return 0
}

_cmd_status() {
	local name="$DEFAULT_NAME"
	[[ "${1:-}" == "--name" ]] && name="${2:?--name needs a value}"
	_require_macos || return 1
	local volume
	volume="$(_volume_path "$name")"
	if [[ ! -e "$volume" && ! -L "$volume" ]]; then
		printf 'volume=absent\n'
		return 0
	fi
	if ! _is_mounted_apfs_volume "$volume"; then
		printf 'volume=not-apfs-mount (%s)\n' "$volume"
		return 1
	fi
	printf 'volume=%s\n' "$volume"
	printf 'tm_excluded=%s\n' "$(tmutil isexcluded "$volume" 2>/dev/null | grep -c Excluded || true)"
	printf 'spotlight=%s\n' "$(mdutil -s "$volume" 2>/dev/null | tail -1 | sed 's/^[[:space:]]*//')"
	printf 'local_snapshots=%s\n' "$(tmutil listlocalsnapshots "$volume" 2>/dev/null | grep -c '^com\.apple\.TimeMachine\.' || true)"
	printf 'AIDEVOPS_WORKTREE_BASE_DIR=%s\n' "${AIDEVOPS_WORKTREE_BASE_DIR:-<unset>}"
	return 0
}

main() {
	local cmd="${1:-help}"
	[[ $# -gt 0 ]] && shift
	case "$cmd" in
	create) _cmd_create "$@" ;;
	seed) _cmd_seed "$@" ;;
	status) _cmd_status "$@" ;;
	help | -h | --help) _usage ;;
	*) printf 'unknown command: %s\n' "$cmd" >&2; _usage >&2; return 2 ;;
	esac
}

main "$@"
