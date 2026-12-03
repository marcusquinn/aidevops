#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# canonical-recovery-follow-default.sh - follow a remote default-branch rename
# on a canonical checkout (GH#41108).
#
# After an upstream rename (e.g. dev -> main) the cached <remote>/HEAD keeps
# pointing at the pruned tracking ref, so every audited recovery command
# resolved the deleted branch. This step re-points <remote>/HEAD at the
# remote's advertised default, only once the old branch is confirmed absent
# upstream, and ensures a local tracking branch exists. The caller then hands
# off to restore-default, which owns the switch and its preservation rules.
#
# Sourced library: callers own `set -euo pipefail`, REAL_GIT, SCRIPT_DIR and
# crl_acquire/crl_release (canonical-recovery-lock.sh). Public function:
#   crfd_follow_default REPO REMOTE AUDIT_REFERENCE LOCK_DIR
#     0 = <remote>/HEAD follows the advertised default; 1 = blocked, no write

CRFD_AUDIT_MESSAGE="Canonical remote default-branch follow authorized"

# Print the branch the remote advertises as HEAD, from ls-remote --symref.
_crfd_advertised_default() {
	local repo="$1"
	local remote="$2"
	local advertised=""
	local branch=""
	advertised=$("$REAL_GIT" -C "$repo" ls-remote --symref -- "$remote" HEAD 2>/dev/null) || return 1
	branch=$(printf '%s\n' "$advertised" | awk -F'\t' \
		'$2 == "HEAD" && $1 ~ /^ref: refs\/heads\// { sub(/^ref: refs\/heads\//, "", $1); print $1; exit }')
	[[ -n "$branch" ]] || return 1
	"$REAL_GIT" check-ref-format --branch "$branch" >/dev/null 2>&1 || return 1
	printf '%s\n' "$branch"
	return 0
}

# Writes run under the shared recovery lock; the caller releases it.
_crfd_apply() {
	local repo="$1"
	local remote="$2"
	local audit_reference="$3"
	local old_branch="$4"
	local new_branch="$5"
	local tracking_ref="refs/remotes/${remote}/${new_branch}"
	local target_sha=""
	local audit_helper="${SCRIPT_DIR}/audit-log-helper.sh"
	local audit_file="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"
	local head_target=""
	local upstream=""

	"$REAL_GIT" -C "$repo" fetch --no-tags -- "$remote" \
		"+refs/heads/${new_branch}:${tracking_ref}" >/dev/null 2>&1 || {
		printf 'BLOCKED: %s/%s could not be fetched\n' "$remote" "$new_branch" >&2
		return 1
	}
	target_sha=$("$REAL_GIT" -C "$repo" rev-parse --verify --quiet "${tracking_ref}^{commit}") || {
		printf 'BLOCKED: %s/%s tip cannot be resolved\n' "$remote" "$new_branch" >&2
		return 1
	}
	[[ -x "$audit_helper" ]] || {
		printf 'BLOCKED: tamper-evident audit helper is unavailable\n' >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" "$audit_helper" verify --quiet || {
		printf 'BLOCKED: audit chain verification failed\n' >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit_helper" log \
		operation.verify "$CRFD_AUDIT_MESSAGE" \
		--detail "reference=${audit_reference}" --detail "repo=${repo}" \
		--detail "operation=follow-default" --detail "remote=${remote}" \
		--detail "previous_default=${old_branch:-none}" \
		--detail "new_default=${new_branch}" --detail "target_sha=${target_sha}" >/dev/null || {
		printf 'BLOCKED: recovery audit record could not be written\n' >&2
		return 1
	}
	"$REAL_GIT" -C "$repo" remote set-head "$remote" "$new_branch" >/dev/null || {
		printf 'BLOCKED: %s/HEAD could not be updated\n' "$remote" >&2
		return 1
	}
	head_target=$("$REAL_GIT" -C "$repo" symbolic-ref --quiet "refs/remotes/${remote}/HEAD" 2>/dev/null || true)
	[[ "$head_target" == "$tracking_ref" ]] || {
		printf 'BLOCKED: %s/HEAD did not verify after update\n' "$remote" >&2
		return 1
	}
	# restore-default switches to an existing local branch; create it at the
	# verified tip when the rename left none (a new ref, nothing overwritten).
	if ! "$REAL_GIT" -C "$repo" show-ref --verify --quiet "refs/heads/${new_branch}"; then
		"$REAL_GIT" -C "$repo" branch --quiet --track "$new_branch" "$tracking_ref" || {
			printf 'BLOCKED: local %s could not be created from %s/%s\n' "$new_branch" "$remote" "$new_branch" >&2
			return 1
		}
	fi
	upstream=$("$REAL_GIT" -C "$repo" rev-parse --abbrev-ref --symbolic-full-name "${new_branch}@{u}" 2>/dev/null || true)
	if [[ -z "$upstream" ]]; then
		"$REAL_GIT" -C "$repo" branch --quiet --set-upstream-to="$tracking_ref" "$new_branch" || {
			printf 'BLOCKED: %s upstream could not be set\n' "$new_branch" >&2
			return 1
		}
	fi
	printf 'FOLLOWED_DEFAULT: %s/HEAD %s -> %s\n' "$remote" "${old_branch:-none}" "$new_branch"
	return 0
}

crfd_follow_default() {
	local repo="$1"
	local remote="$2"
	local audit_reference="$3"
	local lock_dir="$4"
	local old_branch=""
	local new_branch=""
	local ls_rc=0
	local apply_rc=0

	# GH#41208: full refname; --short is ambiguous under a local <remote>/* ref.
	old_branch=$("$REAL_GIT" -C "$repo" symbolic-ref --quiet "refs/remotes/${remote}/HEAD" 2>/dev/null || true)
	[[ "$old_branch" == "refs/remotes/${remote}/"?* ]] || old_branch=""
	old_branch="${old_branch#"refs/remotes/${remote}/"}"
	new_branch=$(_crfd_advertised_default "$repo" "$remote") || {
		printf 'BLOCKED: %s does not advertise a verifiable default branch\n' "$remote" >&2
		return 1
	}
	if [[ -n "$old_branch" && "$old_branch" != "$new_branch" ]]; then
		# Only a deleted old default proves a rename; a live branch means the
		# cached pointer is not dangling and needs maintainer judgement.
		"$REAL_GIT" -C "$repo" ls-remote --exit-code -- "$remote" \
			"refs/heads/${old_branch}" >/dev/null 2>&1 || ls_rc=$?
		if [[ "$ls_rc" -eq 0 ]]; then
			printf 'BLOCKED: %s/%s still exists upstream; default change is not a rename\n' "$remote" "$old_branch" >&2
			return 1
		fi
		[[ "$ls_rc" -eq 2 ]] || {
			printf 'BLOCKED: absence of %s/%s upstream cannot be verified\n' "$remote" "$old_branch" >&2
			return 1
		}
	fi
	crl_acquire "$lock_dir" follow-default || {
		printf 'BLOCKED: canonical recovery lock is already held\n' >&2
		return 1
	}
	_crfd_apply "$repo" "$remote" "$audit_reference" "$old_branch" "$new_branch" || apply_rc=$?
	crl_release "$lock_dir"
	return "$apply_rc"
}
