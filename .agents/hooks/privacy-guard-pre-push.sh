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

# Determine default remote branch once for merge-base fallback (GH#20177).
# Uses the actual remote name (not hardcoded 'origin') to support non-standard
# remote names (e.g., 'upstream'). Leaves empty when unknown so line 139
# triggers a full scan — safer than falling back to HEAD, which may produce an
# empty diff and silently bypass the privacy guard (GH#20225).
# Priority: remote/HEAD (repo-configured) → remote/main → remote/master.
# GH#41419: remote/HEAD can outlive a default-branch rename and dangle. Using
# it fails merge-base and widens a one-commit push to a whole-repository scan,
# so accept it only when it resolves to a commit. This stays inline rather
# than calling a helper function so a copied hook tolerates helper skew.
_default_remote_head=""
_default_remote_dangling=""
if [[ -n "$remote_name" ]]; then
	_default_remote_head=$(git symbolic-ref "refs/remotes/${remote_name}/HEAD" 2>/dev/null)
	[[ "$_default_remote_head" == "refs/remotes/${remote_name}/"* ]] || _default_remote_head=""
	if [[ -n "$_default_remote_head" ]] &&
		! git rev-parse --verify --quiet "${_default_remote_head}^{commit}" >/dev/null 2>&1; then
		_default_remote_dangling="$_default_remote_head"
		_default_remote_head=""
	fi
	if [[ -z "$_default_remote_head" ]]; then
		for _candidate in "refs/remotes/${remote_name}/main" "refs/remotes/${remote_name}/master"; do
			if git rev-parse --verify --quiet "${_candidate}^{commit}" >/dev/null 2>&1; then
				_default_remote_head="$_candidate"
				break
			fi
		done
	fi
fi

# A dangling remote/HEAD with no verified fallback leaves a new branch with no
# scan base. Block with the repair instead of scanning every file (GH#41419).
if [[ -n "$_default_remote_dangling" ]]; then
	_dangling_message="${remote_name}/HEAD points at missing ${_default_remote_dangling#refs/remotes/}; run canonical-recovery-helper.sh follow-default --repo <canonical-checkout> --issue <N> --confirm FOLLOW_CANONICAL_DEFAULT"
	if [[ -n "$_default_remote_head" ]]; then
		privacy_log WARN "${_dangling_message} (scanning against ${_default_remote_head#refs/remotes/})"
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
	_secret_base="$_rs"
	if [[ -z "$_secret_base" || "$_secret_base" =~ ^0+$ ]]; then
		_secret_base=$(git merge-base "$_ls" "$_default_remote_head" 2>/dev/null || printf '')
		[[ -z "$_secret_base" ]] && _secret_base="0000000000000000000000000000000000000000"
	fi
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

	_scan_base="$remote_sha"
	_public_head=""
	if [[ -n "$_default_remote_head" && -n "$_fetch_repo" && "$_fetch_repo" == "$target_repo" ]]; then
		_public_head=$(git rev-parse --verify "${_default_remote_head}^{commit}" 2>/dev/null) || _public_head=""
	fi
	if [[ -z "$_scan_base" || "$_scan_base" =~ ^0+$ ]]; then
		_scan_base=$(git merge-base "$local_sha" "$_default_remote_head" 2>/dev/null || echo "")
		[[ -z "$_scan_base" ]] && _scan_base="$remote_sha"
	fi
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
