#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# canonical-shadow-refs.sh - detect and remove local refs that shadow
# remote-tracking refs on a canonical checkout (GH#41208).
#
# A local branch or tag named "<remote>/<branch>" (for example
# refs/heads/origin/main) makes the short name "origin/main" ambiguous. Git
# resolves refs/tags and refs/heads before refs/remotes, so
# `git worktree add -b x PATH origin/main` fails with "ambiguous object name",
# `symbolic-ref --short refs/remotes/origin/HEAD` prints "remotes/origin/main",
# and `rev-parse origin/main` silently returns the LOCAL ref.
#
# Sourced library: callers own `set -euo pipefail`. Git is invoked through
# REAL_GIT when set (canonical recovery), otherwise through `git`.
# Public functions:
#   csr_list_shadowing_refs REPO [REMOTE]
#     Read-only. Prints "<refname>\t<sha>\t<status>" per shadowing ref, where
#     status is contained (branch fully contained in its remote-tracking
#     counterpart), diverged (has commits the counterpart lacks), untracked
#     (no counterpart), symbolic (symref; never removed) or tag. Returns 1
#     only when refs cannot be enumerated.
#   csr_report_shadowing_refs REPO [REMOTE] [LOG_PREFIX]
#     Read-only diagnostic, one CANONICAL_REF_SHADOWED line per ref on stdout.
#     Returns 0 when shadows were reported, 1 when there are none.
#   csr_remove_contained_shadows REPO REMOTE AUDIT_REFERENCE LOCK_DIR
#     Audited recovery (needs SCRIPT_DIR and crl_acquire/crl_release). Deletes
#     only contained, not-checked-out branches; refuses everything else.
#     Returns 0 when no shadowing ref remains, 1 otherwise.

[[ -n "${_CANONICAL_SHADOW_REFS_LOADED:-}" ]] && return 0
_CANONICAL_SHADOW_REFS_LOADED=1

CSR_RECOVERY_CMD="canonical-recovery-helper.sh remove-shadow-refs --repo PATH --issue N --confirm REMOVE_SHADOWING_REFS"
CSR_STATUS_CONTAINED="contained"

_csr_git() {
	local git_bin="${REAL_GIT:-git}"
	"$git_bin" "$@"
	return $?
}

csr_list_shadowing_refs() {
	local repo="$1"
	local remote="${2:-origin}"
	local refs=""
	local refname="" sha="" symref="" name="" status="" tracking=""

	refs=$(_csr_git -C "$repo" for-each-ref --format='%(refname)%09%(objectname)%09%(symref)' \
		"refs/heads/${remote}" "refs/tags/${remote}" 2>/dev/null) || return 1
	[[ -n "$refs" ]] || return 0
	while IFS=$'\t' read -r refname sha symref; do
		case "$refname" in
		"refs/tags/${remote}/"*)
			status="tag"
			;;
		"refs/heads/${remote}/"*)
			# A symbolic shadow resolves to another branch's SHA; deleting
			# through it could remove that branch, so never classify it as
			# contained.
			if [[ -n "$symref" ]]; then
				printf '%s\t%s\t%s\n' "$refname" "$sha" "symbolic"
				continue
			fi
			name="${refname#"refs/heads/${remote}/"}"
			tracking="refs/remotes/${remote}/${name}"
			if ! _csr_git -C "$repo" show-ref --verify --quiet "$tracking"; then
				status="untracked"
			elif _csr_git -C "$repo" merge-base --is-ancestor "$sha" "$tracking" 2>/dev/null; then
				status="$CSR_STATUS_CONTAINED"
			else
				status="diverged"
			fi
			;;
		*)
			# A branch named exactly "<remote>" is not a <remote>/* shadow.
			continue
			;;
		esac
		printf '%s\t%s\t%s\n' "$refname" "$sha" "$status"
	done <<<"$refs"
	return 0
}

# Oldest reflog subject for a ref (e.g. "branch: Created from origin/main"),
# so the producer of a stray ref can be traced. Prints "unknown" when absent.
csr_first_reflog_entry() {
	local repo="$1"
	local refname="$2"
	local entries="" first=""

	entries=$(_csr_git -C "$repo" reflog show --format='%gs' "$refname" -- 2>/dev/null) || entries=""
	first="${entries##*$'\n'}"
	first="${first//[^[:print:]]/}"
	first="${first//\"/\'}"
	[[ -n "$first" ]] || first="unknown"
	printf '%s\n' "$first"
	return 0
}

csr_report_shadowing_refs() {
	local repo="$1"
	local remote="${2:-origin}"
	local log_prefix="${3:-[canonical-shadow-refs]}"
	local listing="" refname="" sha="" status="" created_by="" action=""

	listing=$(csr_list_shadowing_refs "$repo" "$remote") || return 1
	[[ -n "$listing" ]] || return 1
	while IFS=$'\t' read -r refname sha status; do
		created_by=$(csr_first_reflog_entry "$repo" "$refname")
		if [[ "$status" == "$CSR_STATUS_CONTAINED" ]]; then
			action="$CSR_RECOVERY_CMD"
		else
			action="inspect manually; ${status} refs are never removed automatically"
		fi
		printf '%s CANONICAL_REF_SHADOWED repo=%s ref=%s sha=%s status=%s created_by="%s" action=%s\n' \
			"$log_prefix" "$repo" "$refname" "$sha" "$status" "$created_by" "$action"
	done <<<"$listing"
	return 0
}

# True when any worktree of the repository has the branch checked out.
_csr_branch_checked_out() {
	local repo="$1"
	local refname="$2"
	local listing="" line=""

	listing=$(_csr_git -C "$repo" worktree list --porcelain 2>/dev/null) || return 0
	while IFS= read -r line; do
		[[ "$line" == "branch ${refname}" ]] && return 0
	done <<<"$listing"
	return 1
}

# Remove one contained shadow branch. The audit record (ref + SHA) is written
# before deletion so the removal can be reversed with `git branch NAME SHA`.
_csr_remove_one() {
	local repo="$1"
	local remote="$2"
	local audit_reference="$3"
	local refname="$4"
	local sha="$5"
	local audit_helper="$6"
	local audit_file="$7"
	local branch_name="${refname#refs/heads/}"
	local tracking="refs/remotes/${remote}/${refname#"refs/heads/${remote}/"}"
	local upstream_remote="" upstream_merge="" tracking_sha=""

	if _csr_branch_checked_out "$repo" "$refname"; then
		printf 'REFUSED: %s is checked out in a worktree; switch that worktree first\n' "$refname" >&2
		return 1
	fi
	# Pin the containment proof to one tracking SHA; the delete transaction
	# below verifies it is unchanged (a concurrent fetch --prune may move it).
	tracking_sha=$(_csr_git -C "$repo" rev-parse --verify --quiet "${tracking}^{commit}" 2>/dev/null) || tracking_sha=""
	if [[ -z "$tracking_sha" ]] ||
		! _csr_git -C "$repo" merge-base --is-ancestor "$sha" "$tracking_sha" 2>/dev/null; then
		printf 'REFUSED: %s is no longer contained in %s; nothing removed\n' "$refname" "$tracking" >&2
		return 1
	fi
	upstream_remote=$(_csr_git -C "$repo" config --get "branch.${branch_name}.remote" 2>/dev/null) || upstream_remote=""
	upstream_merge=$(_csr_git -C "$repo" config --get "branch.${branch_name}.merge" 2>/dev/null) || upstream_merge=""
	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit_helper" log \
		operation.verify "Canonical shadowing ref removal authorized" \
		--detail "reference=${audit_reference}" --detail "repo=${repo}" \
		--detail "operation=remove-shadow-ref" --detail "ref=${refname}" \
		--detail "sha=${sha}" --detail "tracking=${tracking}" \
		--detail "tracking_sha=${tracking_sha}" \
		--detail "upstream_remote=${upstream_remote:-none}" \
		--detail "upstream_merge=${upstream_merge:-none}" >/dev/null || {
		printf 'BLOCKED: recovery audit record could not be written\n' >&2
		return 2
	}
	# One atomic, non-dereferencing transaction: delete the shadow only if it
	# still has the verified SHA AND the tracking ref still has the SHA that
	# proved containment.
	printf 'verify %s %s\ndelete %s %s\n' "$tracking" "$tracking_sha" "$refname" "$sha" |
		_csr_git -C "$repo" update-ref --no-deref --stdin || {
		printf 'REFUSED: %s or %s changed during verification; nothing removed\n' "$refname" "$tracking" >&2
		return 1
	}
	# update-ref does not guard checkout state; undo if a worktree took the
	# branch between the check and the delete.
	if _csr_branch_checked_out "$repo" "$refname"; then
		if _csr_git -C "$repo" update-ref --no-deref "$refname" "$sha" "" >/dev/null 2>&1; then
			printf 'REFUSED: %s was checked out during removal; restored at %s\n' "$refname" "$sha" >&2
		else
			printf 'ERROR: %s was checked out during removal and could NOT be restored; audited SHA %s; recover with: git -C %s branch %s %s\n' \
				"$refname" "$sha" "$repo" "$branch_name" "$sha" >&2
		fi
		return 1
	fi
	_csr_git -C "$repo" config --remove-section "branch.${branch_name}" >/dev/null 2>&1 || true
	printf 'REMOVED: %s %s (restore with: git branch %s %s)\n' "$refname" "$sha" "$branch_name" "$sha"
	return 0
}

_csr_remove_locked() {
	local repo="$1"
	local remote="$2"
	local audit_reference="$3"
	local audit_helper="${SCRIPT_DIR}/audit-log-helper.sh"
	local audit_file="${AIDEVOPS_CANONICAL_RECOVERY_AUDIT_FILE:-${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl}"
	local listing="" refname="" sha="" status="" refused=0 one_rc=0

	[[ -x "$audit_helper" ]] || {
		printf 'BLOCKED: tamper-evident audit helper is unavailable\n' >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" "$audit_helper" verify --quiet || {
		printf 'BLOCKED: audit chain verification failed\n' >&2
		return 1
	}
	# Enumerate under the lock so the containment proof is current.
	listing=$(csr_list_shadowing_refs "$repo" "$remote") || {
		printf 'BLOCKED: local refs cannot be enumerated\n' >&2
		return 1
	}
	if [[ -z "$listing" ]]; then
		printf 'NO_SHADOWING_REFS: no local refs shadow %s/*\n' "$remote"
		return 0
	fi
	while IFS=$'\t' read -r refname sha status; do
		if [[ "$status" != "$CSR_STATUS_CONTAINED" ]]; then
			printf 'REFUSED: %s is %s; inspect it manually (unique commits or tags are never removed)\n' \
				"$refname" "$status" >&2
			refused=$((refused + 1))
			continue
		fi
		one_rc=0
		_csr_remove_one "$repo" "$remote" "$audit_reference" "$refname" "$sha" \
			"$audit_helper" "$audit_file" || one_rc=$?
		[[ "$one_rc" -ne 2 ]] || return 1
		[[ "$one_rc" -eq 0 ]] || refused=$((refused + 1))
	done <<<"$listing"
	AUDIT_LOG_FILE="$audit_file" "$audit_helper" verify --quiet || {
		printf 'BLOCKED: audit chain verification failed after removal\n' >&2
		return 1
	}
	[[ "$refused" -eq 0 ]] || return 1
	return 0
}

csr_remove_contained_shadows() {
	local repo="$1"
	local remote="$2"
	local audit_reference="$3"
	local lock_dir="$4"
	local remove_rc=0

	crl_acquire "$lock_dir" remove-shadow-refs || {
		printf 'BLOCKED: canonical recovery lock is already held\n' >&2
		return 1
	}
	_csr_remove_locked "$repo" "$remote" "$audit_reference" || remove_rc=$?
	crl_release "$lock_dir"
	return "$remove_rc"
}
