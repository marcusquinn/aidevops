#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Shared protected release identity; safe to source without runtime side effects.

protected_release_pr() {
	local head_ref="$1"
	local labels_csv="$2"
	[[ ",${labels_csv}," == *",release,"* ]] || return 1
	[[ "$head_ref" =~ ^chore/release-v[0-9]+\.[0-9]+\.[0-9]+-provenance$ ]] || return 1
	return 0
}

# Verify a PR head is the signed release commit or the canonical 2-parent
# preservation merge (parent 1 = origin/main, parent 2 = signed release commit),
# mirroring _version_manager_verify_recovery_head. Never mutates local branches.
# Args: $1=repo_path $2=head_ref $3=head OID $4=signed release commit OID
# Returns: 0=accepted, 1=proven mismatch, 2=transient fetch failure
protected_release_head_topology() {
	local repo_path="$1"
	local head_ref="$2"
	local head_oid="$3"
	local release_oid="$4"
	local ls_out="" ls_rc=0 remote_head="" remote_main="" parents="" first_parent="" second_parent=""
	[[ "$head_oid" =~ ^[0-9a-f]{40}$ && "$release_oid" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$head_oid" == "$release_oid" ]] && return 0
	# aidevops:trust-boundary — any other head must be a verified preservation merge.
	[[ -n "$repo_path" ]] || return 1
	ls_out=$(GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" ls-remote --exit-code origin \
		"refs/heads/${head_ref}" 2>/dev/null) || ls_rc=$?
	[[ "$ls_rc" -ne 2 ]] || return 1
	[[ "$ls_rc" -eq 0 ]] || return 2
	remote_head="${ls_out%%[[:space:]]*}"
	ls_rc=0
	ls_out=$(GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" ls-remote --exit-code origin \
		"refs/heads/main" 2>/dev/null) || ls_rc=$?
	[[ "$ls_rc" -ne 2 ]] || return 1
	[[ "$ls_rc" -eq 0 ]] || return 2
	remote_main="${ls_out%%[[:space:]]*}"
	[[ "$remote_head" =~ ^[0-9a-f]{40}$ && "$remote_main" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$remote_head" == "$head_oid" ]] || return 1
	GIT_TERMINAL_PROMPT=0 timeout_sec 60 git -C "$repo_path" fetch --quiet --no-tags --no-write-fetch-head \
		origin "refs/heads/${head_ref}" "refs/heads/main" 2>/dev/null || return 2
	git -C "$repo_path" cat-file -e "${remote_main}^{commit}" 2>/dev/null || return 2
	git -C "$repo_path" cat-file -e "${head_oid}^{commit}" 2>/dev/null || return 2
	parents=$(git -C "$repo_path" rev-list --parents -n 1 "$head_oid" 2>/dev/null) || return 1
	local -a parent_tokens=()
	read -r -a parent_tokens <<<"$parents"
	[[ "${#parent_tokens[@]}" -eq 3 && "${parent_tokens[0]}" == "$head_oid" ]] || return 1
	first_parent="${parent_tokens[1]}"
	second_parent="${parent_tokens[2]}"
	[[ "$second_parent" == "$release_oid" ]] || return 1
	git -C "$repo_path" merge-base --is-ancestor "${release_oid}^1" "$first_parent" 2>/dev/null || return 1
	git -C "$repo_path" merge-base --is-ancestor "$first_parent" "$remote_main" 2>/dev/null || return 1
	return 0
}

protected_release_head_matches_staged() {
	local repo_path="$1"
	local head_ref="$2"
	local head_oid="$3"
	local tag_name="${head_ref#chore/release-}" staged_oid="" tag_object="" release_oid=""
	local remote_ref="" tag_header="" envelope_parents=""
	protected_release_pr "$head_ref" release || return 1
	[[ -n "$repo_path" && -n "$head_oid" ]] || return 1
	tag_name="${tag_name%-provenance}"
	# aidevops:trust-boundary — read remote evidence, never a stale local ref.
	remote_ref=$(GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" ls-remote --exit-code origin "refs/aidevops/release-tags/${tag_name}" 2>/dev/null) || return 1
	staged_oid="${remote_ref%%[[:space:]]*}"
	[[ "$staged_oid" =~ ^[0-9a-f]{40}$ ]] || return 1
	GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" fetch --quiet --no-tags --no-write-fetch-head origin "refs/aidevops/release-tags/${tag_name}" 2>/dev/null || return 1
	# The staging commit is an envelope, not the signed release commit. Recover
	# the raw annotated tag without creating or replacing any public tag ref.
	tag_object=$(git -C "$repo_path" cat-file blob "${staged_oid}:tag" 2>/dev/null |
		git -C "$repo_path" hash-object -t tag -w --stdin) || return 1
	git -C "$repo_path" verify-tag "$tag_object" >/dev/null 2>&1 || return 1
	tag_header=$(git -C "$repo_path" cat-file tag "$tag_object" | awk '/^$/ {exit} /^tag / {print substr($0, 5)}') || return 1
	[[ "$tag_header" == "$tag_name" ]] || return 1
	release_oid=$(git -C "$repo_path" rev-parse --verify "${tag_object}^{commit}" 2>/dev/null) || return 1
	envelope_parents=$(git -C "$repo_path" show -s --format=%P "$staged_oid") || return 1
	[[ "$envelope_parents" == "$release_oid" ]] || return 1
	protected_release_head_topology "$repo_path" "$head_ref" "$head_oid" "$release_oid" || return 1
	return 0
}
