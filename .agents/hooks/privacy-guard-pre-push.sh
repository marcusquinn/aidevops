#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# privacy-guard-pre-push.sh — git pre-push hook.
#
# Blocks a push to a public GitHub repo if the push diff introduces any
# private repo slug (from ~/.config/aidevops/repos.json) or local/private path
# into repository content. The default scan surface is the full repo and can be
# narrowed with PRIVACY_SCAN_GLOBS_TEXT when a repository has a documented need.
#
# Install: see .agents/scripts/install-privacy-guard.sh
#
# Git pre-push protocol:
#   $1 = remote name
#   $2 = remote URL
#   stdin: one line per ref being pushed:
#     <local_ref> <local_sha> <remote_ref> <remote_sha>
#
# Exit 0 = allow push. Exit 1 = block push.
#
# Environment:
#   PRIVACY_GUARD_DISABLE=1  — bypass for this invocation (equivalent to --no-verify)
#   PRIVACY_GUARD_DEBUG=1    — verbose stderr trace
#
# Fail-open cases (exit 0 with warning):
#   - gh CLI unavailable or unauthenticated
#   - remote URL not parseable as github.com
#   - repos.json missing or malformed

set -u

if [[ "${PRIVACY_GUARD_DISABLE:-0}" == "1" ]]; then
	printf '[privacy-guard][INFO] PRIVACY_GUARD_DISABLE=1 — bypassing\n' >&2
	exit 0
fi

# Locate the helper library. Resolve relative to the hook's real path so it
# works whether installed as a symlink in .git/hooks or copied in place.
_resolve_self() {
	local src="${BASH_SOURCE[0]}"
	while [[ -L "$src" ]]; do
		local dir
		dir=$(cd -P "$(dirname "$src")" && pwd)
		src=$(readlink "$src")
		[[ "$src" != /* ]] && src="$dir/$src"
	done
	cd -P "$(dirname "$src")" && pwd
	return $?
}

HOOK_DIR=$(_resolve_self)
HELPER_REPO="${HOOK_DIR}/../scripts/privacy-guard-helper.sh"
HELPER_DEPLOYED="${HOME}/.aidevops/agents/scripts/privacy-guard-helper.sh"

if [[ -f "$HELPER_REPO" ]]; then
	# shellcheck source=/dev/null
	source "$HELPER_REPO"
elif [[ -f "$HELPER_DEPLOYED" ]]; then
	# shellcheck source=/dev/null
	source "$HELPER_DEPLOYED"
else
	printf '[privacy-guard][WARN] helper library not found — fail-open\n' >&2
	exit 0
fi

remote_name="${1:-}"
remote_url="${2:-}"

if [[ -z "$remote_url" ]]; then
	privacy_log WARN "pre-push called with no remote URL — fail-open"
	exit 0
fi

# Fast path: target is private → nothing to guard
if ! privacy_is_target_public "$remote_url"; then
	# exit 1 = private, exit 2 = unknown — both allow the push
	[[ "${PRIVACY_GUARD_DEBUG:-0}" == "1" ]] && privacy_log INFO "target private or unknown ($remote_url) — allowing push"
	exit 0
fi

[[ "${PRIVACY_GUARD_DEBUG:-0}" == "1" ]] && privacy_log INFO "target public ($remote_url) — scanning diff"
target_repo=""
if [[ "$remote_url" =~ github\.com[:/]([^/]+/[^/]+) ]]; then
	target_repo="${BASH_REMATCH[1]%.git}"
fi

# Tracking refs describe the fetch repository, which can differ from pushurl.
# Only a tree from the public push target may exempt private entities.
_fetch_repo=""
_fetch_url=$(git remote get-url "$remote_name" 2>/dev/null) || _fetch_url=""
if [[ "$_fetch_url" =~ github\.com[:/]([^/]+/[^/]+) ]]; then
	_fetch_repo="${BASH_REMATCH[1]%.git}"
fi

# Enumerate private entity inventory once for the whole push.
entities_file=$(mktemp 2>/dev/null) || {
	privacy_log WARN "mktemp failed — fail-open"
	exit 0
}
trap 'rm -f "$entities_file"' EXIT

if ! privacy_enumerate_private_entities "$entities_file"; then
	privacy_log ERROR "could not enumerate private entity inventory — failing closed"
	exit 1
fi

if [[ ! -s "$entities_file" ]]; then
	[[ "${PRIVACY_GUARD_DEBUG:-0}" == "1" ]] && privacy_log INFO "no private entities to guard against; secret-material scan still active"
fi

# ---------------------------------------------------------------------------
# Read all refs from stdin first (stdin is a one-shot stream). The helper owns
# the scan surface via PRIVACY_SCAN_GLOBS / PRIVACY_SCAN_GLOBS_TEXT; aidevops
# defaults to full-repo scanning so source/docs/tests are protected too.
# ---------------------------------------------------------------------------
_all_refs=()
while IFS=' ' read -r _lr _ls _rr _rs; do
	_all_refs+=("$_lr $_ls $_rr $_rs")
done

# Resolve one remote's verified default-branch tracking ref (GH#20177, GH#41419).
# Priority: refs/remotes/<r>/HEAD (verified commit) → main → master.
# Stays inline in the hook so copied hooks tolerate helper skew.
_resolve_remote_default_ref() {
	local rem="$1"
	local head_ref="" candidate=""
	_RESOLVED_REF=""
	_RESOLVED_DANGLING=""
	[[ -n "$rem" ]] || return 1
	head_ref=$(git symbolic-ref "refs/remotes/${rem}/HEAD" 2>/dev/null) || head_ref=""
	[[ "$head_ref" == "refs/remotes/${rem}/"* ]] || head_ref=""
	if [[ -n "$head_ref" ]]; then
		if git rev-parse --verify --quiet "${head_ref}^{commit}" >/dev/null 2>&1; then
			_RESOLVED_REF="$head_ref"
			return 0
		fi
		_RESOLVED_DANGLING="$head_ref"
	fi
	for candidate in "refs/remotes/${rem}/main" "refs/remotes/${rem}/master"; do
		if git rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
			_RESOLVED_REF="$candidate"
			return 0
		fi
	done
	return 1
}

# #aidevops:trust-boundary — GH#43397: collect verified-public default-branch
# tracking refs. Accept $remote_name only when its fetch repo matches the public
# push target (GH#34504 split-URL isolation), plus `upstream` and `origin` only
# when their fetch URL is affirmatively verified public (`privacy_is_target_public`
# returns 0; private=1 and unknown=2 fail closed). Never trust arbitrary remotes.
_default_remote_head=""
_default_remote_dangling=""
_public_default_refs=()
if [[ -n "$remote_name" ]]; then
	_resolve_remote_default_ref "$remote_name" || true
	_default_remote_head="$_RESOLVED_REF"
	_default_remote_dangling="$_RESOLVED_DANGLING"
	if [[ -n "$_default_remote_head" && -n "$_fetch_repo" && "$_fetch_repo" == "$target_repo" ]]; then
		_public_default_refs+=("$_default_remote_head")
	fi
fi
for _cand_remote in upstream origin; do
	[[ "$_cand_remote" == "$remote_name" ]] && continue
	_cand_url=$(git remote get-url "$_cand_remote" 2>/dev/null) || continue
	[[ "$_cand_url" =~ github\.com[:/]([^/]+/[^/]+) ]] || continue
	if privacy_is_target_public "$_cand_url" 2>/dev/null; then
		if _resolve_remote_default_ref "$_cand_remote"; then
			_public_default_refs+=("$_RESOLVED_REF")
		fi
	fi
done

# #aidevops:trust-boundary — GH#43397: choose the scan diff base and verified
# public tip for one pushed ref. New branches diff from the closest verified-
# public default merge-base (or the empty tree, never zeros, so helper code
# cannot fall back to an unverified origin). Existing branches narrow from
# remote_sha to that merge-base only when the pushed tip incorporates newer
# verified-public default commits (rebase or merge); normal fast-forward pushes
# retain remote_sha.
_select_push_diff_base() {
	local local_sha="$1"
	local remote_sha="$2"
	local ref="" mb="" best_mb="" best_ref="" best_count="" count=""
	_SELECTED_BASE=""
	_SELECTED_PUBLIC_HEAD=""

	if [[ "${#_public_default_refs[@]}" -gt 0 ]]; then
		for ref in "${_public_default_refs[@]}"; do
			mb=$(git merge-base "$local_sha" "$ref" 2>/dev/null) || mb=""
			[[ -n "$mb" ]] || continue
			if [[ -z "$best_mb" ]]; then
				best_mb="$mb"
				best_ref="$ref"
				continue
			fi
			[[ "$mb" == "$best_mb" ]] && continue
			if git merge-base --is-ancestor "$best_mb" "$mb" 2>/dev/null; then
				best_mb="$mb"
				best_ref="$ref"
				best_count=""
			elif ! git merge-base --is-ancestor "$mb" "$best_mb" 2>/dev/null; then
				[[ -n "$best_count" ]] || best_count=$(git rev-list --count "${best_mb}..${local_sha}" 2>/dev/null || printf '')
				count=$(git rev-list --count "${mb}..${local_sha}" 2>/dev/null || printf '')
				if [[ -n "$count" && -n "$best_count" && "$count" -lt "$best_count" ]]; then
					best_mb="$mb"
					best_ref="$ref"
					best_count="$count"
				fi
			fi
		done
	fi

	if [[ -n "$best_ref" ]]; then
		_SELECTED_PUBLIC_HEAD=$(git rev-parse --verify "${best_ref}^{commit}" 2>/dev/null) || _SELECTED_PUBLIC_HEAD=""
	elif [[ -n "$_default_remote_head" && -n "$_fetch_repo" && "$_fetch_repo" == "$target_repo" ]]; then
		_SELECTED_PUBLIC_HEAD=$(git rev-parse --verify "${_default_remote_head}^{commit}" 2>/dev/null) || _SELECTED_PUBLIC_HEAD=""
	fi

	if [[ -z "$remote_sha" || "$remote_sha" =~ ^0+$ ]]; then
		if [[ -n "$best_mb" ]]; then
			_SELECTED_BASE="$best_mb"
		else
			_SELECTED_BASE=$(git hash-object -t tree /dev/null)
		fi
		return 0
	fi

	if [[ -n "$best_mb" ]] && ! git merge-base --is-ancestor "$best_mb" "$remote_sha" 2>/dev/null; then
		_SELECTED_BASE="$best_mb"
	else
		_SELECTED_BASE="$remote_sha"
	fi
	return 0
}

# A dangling remote/HEAD with no verified fallback leaves a new branch with no
# scan base. Block with the repair instead of scanning every file (GH#41419).
if [[ -n "$_default_remote_dangling" ]]; then
	_dangling_message="${remote_name}/HEAD points at missing ${_default_remote_dangling#refs/remotes/}; run canonical-recovery-helper.sh follow-default --repo <canonical-checkout> --issue <N> --confirm FOLLOW_CANONICAL_DEFAULT"
	if [[ -n "$_default_remote_head" ]]; then
		privacy_log WARN "${_dangling_message} (scanning against ${_default_remote_head#refs/remotes/})"
	elif [[ "${#_public_default_refs[@]}" -gt 0 ]]; then
		privacy_log WARN "${_dangling_message} (scanning against ${_public_default_refs[0]#refs/remotes/})"
	else
		_needs_default_base=0
		for _ref_entry in "${_all_refs[@]}"; do
			read -r _lr _ls _rr _rs <<<"$_ref_entry"
			[[ -z "$_ls" || "$_ls" =~ ^0+$ ]] && continue
			[[ -z "$_rs" || "$_rs" =~ ^0+$ ]] && _needs_default_base=1
		done
		if [[ "$_needs_default_base" -eq 1 ]]; then
			privacy_log ERROR "${_dangling_message} — no verified default branch to diff a new branch against; blocking instead of scanning the whole repository"
			exit 1
		fi
		privacy_log WARN "$_dangling_message"
	fi
fi

# Both scans diff from the remote tip. When that commit is absent locally (for
# example GitHub's "Update branch" merged main into it), the diff cannot run
# and the push is a non-fast-forward anyway. Fail closed with the actionable
# cause instead of a generic scan failure (GH#34308).
missing_remote_tip=0
for _ref_entry in "${_all_refs[@]}"; do
	read -r _lr _ls _rr _rs <<<"$_ref_entry"
	[[ -z "$_ls" || "$_ls" =~ ^0+$ ]] && continue
	[[ -z "$_rs" || "$_rs" =~ ^0+$ ]] && continue
	if ! git cat-file -e "${_rs}^{commit}" 2>/dev/null; then
		privacy_log ERROR "remote ref ${_rr} is at ${_rs}, which is not in this clone — run git fetch and merge or rebase, then push again"
		missing_remote_tip=1
	fi
done
if [[ "$missing_remote_tip" -ne 0 ]]; then
	exit 1
fi

# Secret-material scan is global for public pushes. Unlike private-repo slug
# scanning, it is not limited to planning/docs paths because private-key blocks
# are unsafe in any public commit.
secret_exit_code=0
for _ref_entry in "${_all_refs[@]}"; do
	read -r _lr _ls _rr _rs <<<"$_ref_entry"
	[[ -z "$_ls" ]] && continue
	[[ "$_ls" =~ ^0+$ ]] && continue
	_select_push_diff_base "$_ls" "$_rs"
	_secret_base="$_SELECTED_BASE"
	secret_hits=$(privacy_scan_secret_material_diff "$_secret_base" "$_ls")
	secret_rc=$?
	if [[ "$secret_rc" -ne 0 && ("$secret_rc" -ne 1 || -z "$secret_hits") ]]; then
		privacy_log ERROR "secret-material scan failed (rc=${secret_rc}, ref=${_rr}) — failing closed; no verified findings"
		secret_exit_code=1
	elif [[ "$secret_rc" -eq 1 ]]; then
		printf '\n[privacy-guard][BLOCK] Push to %s contains secret/private-key material:\n\n' "$remote_name" >&2
		printf '%s\n\n' "$secret_hits" >&2
		printf '  Remove the secret material from committed content and amend/rewrite before pushing.\n' >&2
		printf '  Use synthetic fixtures in tests; never commit real private keys or credential values.\n\n' >&2
		secret_exit_code=1
	fi
done
if [[ "$secret_exit_code" -ne 0 ]]; then
	exit "$secret_exit_code"
fi

[[ "${PRIVACY_GUARD_DEBUG:-0}" == "1" ]] && privacy_log INFO "scanning all changed public-repo content for private entities"

# Walk each ref in the push (re-iterate over collected refs)
exit_code=0
for _ref_entry in "${_all_refs[@]}"; do
	read -r local_ref local_sha remote_ref remote_sha <<<"$_ref_entry"
	[[ -z "$local_sha" ]] && continue
	# Branch deletion (local_sha is zeros) — nothing to scan
	if [[ "$local_sha" =~ ^0+$ ]]; then
		continue
	fi

	_select_push_diff_base "$local_sha" "$remote_sha"
	_scan_base="$_SELECTED_BASE"
	_public_head="$_SELECTED_PUBLIC_HEAD"
	hits_output=$(privacy_scan_public_diff "$_scan_base" "$local_sha" "$entities_file" "$_public_head" "$target_repo")
	scan_rc=$?
	if [[ "$scan_rc" -ne 0 && ("$scan_rc" -ne 1 || -z "$hits_output") ]]; then
		privacy_log ERROR "private-entity scan failed (rc=${scan_rc}, ref=${remote_ref}) — failing closed; no verified findings"
		exit_code=1
	elif [[ "$scan_rc" -eq 1 ]]; then
		printf '\n[privacy-guard][BLOCK] Push to %s contains private references in public-repo content:\n\n' "$remote_name" >&2
		printf '%s\n\n' "$hits_output" >&2
		printf '  Remove the private material from the committed content and amend/rewrite the commit before pushing.\n' >&2
		printf '  To bypass (audit trail preserves the override): PRIVACY_GUARD_DISABLE=1 git push ... or git push --no-verify\n' >&2
		printf '  Sources scanned: local private entities plus built-in and configured local/private path patterns.\n\n' >&2
		exit_code=1
	fi
done

exit "$exit_code"
