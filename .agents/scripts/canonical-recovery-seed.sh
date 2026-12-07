#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# seed-empty-remote (GH#41512): publish one empty root commit as the default
# branch of a brand-new, empty GitHub repository whose canonical clone is on an
# unborn branch. Only an object and remote-tracking refs are written locally;
# HEAD, the index, local branches and tracked files are untouched. The
# remote-tracking refs record the published tip so the advertised `sync-mirror`
# can resolve the canonical branch without a network round-trip.
# Sourced by canonical-recovery-helper.sh (needs REAL_GIT, SCRIPT_DIR).

#######################################
# Print the single push destination for a remote.
# `git push <remote>` resolves remote.<name>.pushurl, so checking emptiness and
# pushing through one explicit destination makes both address the same place.
# Multiple push URLs are ambiguous for a one-commit seed, so refuse them.
# Args: $1 repo path, $2 remote name
# Returns: 0 and the push URL on stdout, 1 otherwise
#######################################
seed_single_push_destination() {
	local repo="$1"
	local remote="$2"
	local push_urls=""
	local url="" destination="" count=0

	push_urls=$("$REAL_GIT" -C "$repo" remote get-url --push --all "$remote" 2>/dev/null) || return 1
	while IFS= read -r url; do
		[[ -n "$url" ]] || continue
		count=$((count + 1))
		destination="$url"
	done <<<"$push_urls"
	[[ "$count" -eq 1 && -n "$destination" ]] || return 1
	printf '%s\n' "$destination"
	return 0
}

# Args: $1 repo path, $2 audit reference, $3 validated remote name, $4 issue.
# Returns 0 seeded, 1 refused.
seed_empty_remote() {
	local repo="$1"
	local audit_ref="$2"
	local remote="$3"
	local issue="${4:-}"
	local branch="" tree="" sha="" remote_heads="" push_out="" push_dest=""
	local issue_arg="--issue <N>"
	local audit="${SCRIPT_DIR}/audit-log-helper.sh"
	local audit_file="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"

	[[ -n "$remote" ]] || {
		printf 'BLOCKED: seed-empty-remote requires a validated canonical remote\n' >&2
		return 1
	}
	"$REAL_GIT" -C "$repo" remote get-url "$remote" >/dev/null 2>&1 || {
		printf 'BLOCKED: seed-empty-remote requires an %s remote\n' "$remote" >&2
		return 1
	}
	push_dest=$(seed_single_push_destination "$repo" "$remote") || {
		printf 'BLOCKED: seed-empty-remote needs exactly one %s push destination\n' "$remote" >&2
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
	remote_heads=$("$REAL_GIT" -C "$repo" ls-remote --heads "$push_dest" 2>/dev/null) || {
		printf 'BLOCKED: could not list %s heads (transient network/auth failure; retry)\n' "$remote" >&2
		return 1
	}
	if [[ -n "$remote_heads" ]]; then
		printf 'BLOCKED: %s already has branches; use sync-mirror instead\n' "$remote" >&2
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
	# Record authorization before publishing: a missing record must stop the push.
	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit" log operation.verify \
		"Empty remote seed authorized" \
		--detail "reference=${audit_ref}" --detail "repo=${repo}" \
		--detail "operation=seed-empty-remote" --detail "remote=${remote}" \
		--detail "target=${branch}" --detail "sha=${sha}" || {
		printf 'BLOCKED: could not record seed authorization; nothing was pushed\n' >&2
		return 1
	}
	if ! push_out=$("$REAL_GIT" -C "$repo" push "$push_dest" "${sha}:refs/heads/${branch}" 2>&1); then
		printf 'BLOCKED: push of authorized seed commit %s failed and it was not published: %s\n' \
			"$sha" "$push_out" >&2
		return 1
	fi
	# Record the published tip locally so sync-mirror resolves the branch without
	# trusting an absent <remote>/HEAD, while HEAD stays unborn for the CAS.
	"$REAL_GIT" -C "$repo" update-ref "refs/remotes/${remote}/${branch}" "$sha" || {
		printf 'BLOCKED: seed commit %s was pushed to %s/%s but the local remote-tracking ref could not be recorded\n' \
			"$sha" "$remote" "$branch" >&2
		return 1
	}
	"$REAL_GIT" -C "$repo" symbolic-ref "refs/remotes/${remote}/HEAD" "refs/remotes/${remote}/${branch}" || {
		printf 'BLOCKED: seed commit %s was pushed to %s/%s but %s/HEAD could not be recorded\n' \
			"$sha" "$remote" "$branch" "$remote" >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit" log operation.verify \
		"Empty remote seeded with root commit" \
		--detail "reference=${audit_ref}" --detail "repo=${repo}" \
		--detail "operation=seed-empty-remote" --detail "remote=${remote}" \
		--detail "target=${branch}" --detail "sha=${sha}" || {
		printf 'BLOCKED: seed commit %s was pushed to %s/%s but its completion audit record could not be written; record it before relying on this seed\n' \
			"$sha" "$remote" "$branch" >&2
		return 1
	}
	if [[ "$issue" =~ ^[0-9]+$ ]]; then
		issue_arg="--issue ${issue}"
	fi
	printf 'SEEDED: %s/%s at %s; next: canonical-recovery-helper.sh sync-mirror --repo %q %s --confirm SYNCHRONIZE_CANONICAL_MIRROR\n' \
		"$remote" "$branch" "$sha" "$repo" "$issue_arg"
	return 0
}
