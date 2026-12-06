#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# seed-empty-remote (GH#41512): publish one empty root commit as the default
# branch of a brand-new, empty GitHub repository whose canonical clone is on an
# unborn branch. Only an object is written locally (git commit-tree); the
# canonical checkout, index and refs are untouched. Follow with `sync-mirror`.
# Sourced by canonical-recovery-helper.sh (needs REAL_GIT, SCRIPT_DIR).

# Args: $1 repo path, $2 audit reference. Returns 0 seeded, 1 refused.
seed_empty_remote() {
	local repo="$1"
	local audit_ref="$2"
	local branch="" tree="" sha="" remote_heads="" push_out=""
	local audit="${SCRIPT_DIR}/audit-log-helper.sh"
	local audit_file="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"

	"$REAL_GIT" -C "$repo" remote get-url origin >/dev/null 2>&1 || {
		printf 'BLOCKED: seed-empty-remote requires an origin remote\n' >&2
		return 1
	}
	if "$REAL_GIT" -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
		printf 'BLOCKED: local checkout already has commits; use sync-mirror\n' >&2
		return 1
	fi
	branch=$("$REAL_GIT" -C "$repo" symbolic-ref --short HEAD 2>/dev/null) || branch=""
	[[ -n "$branch" ]] || {
		printf 'BLOCKED: canonical HEAD is detached; expected an unborn branch\n' >&2
		return 1
	}
	remote_heads=$("$REAL_GIT" -C "$repo" ls-remote --heads origin 2>/dev/null) || {
		printf 'BLOCKED: could not list origin heads (transient network/auth failure; retry)\n' >&2
		return 1
	}
	if [[ -n "$remote_heads" ]]; then
		printf 'BLOCKED: origin already has branches; use sync-mirror instead\n' >&2
		return 1
	fi
	[[ -x "$audit" ]] || {
		printf 'BLOCKED: tamper-evident audit helper is unavailable\n' >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" "$audit" verify --quiet || {
		printf 'BLOCKED: audit chain verification failed\n' >&2
		return 1
	}

	tree=$(printf '' | "$REAL_GIT" -C "$repo" mktree) || return 1
	sha=$(GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-aidevops}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-aidevops@localhost}" \
		GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-aidevops}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-aidevops@localhost}" \
		"$REAL_GIT" -C "$repo" commit-tree "$tree" -m "chore: initial empty commit") || return 1
	if ! push_out=$("$REAL_GIT" -C "$repo" push origin "${sha}:refs/heads/${branch}" 2>&1); then
		printf 'BLOCKED: push of seed commit failed: %s\n' "$push_out" >&2
		return 1
	fi
	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit" log operation.verify \
		"Empty remote seeded with root commit" \
		--detail "reference=${audit_ref}" --detail "repo=${repo}" \
		--detail "operation=seed-empty-remote" --detail "target=${branch}" --detail "sha=${sha}" || true
	printf 'SEEDED: origin/%s at %s; next: canonical-recovery-helper.sh sync-mirror --repo %s\n' "$branch" "$sha" "$repo"
	return 0
}
