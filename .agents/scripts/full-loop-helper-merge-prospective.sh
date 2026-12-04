#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Merge Prospective Objects -- pinned PR refs and isolated Git store
# =============================================================================
# Extracted verbatim from full-loop-helper-merge.sh (GH#30748). Reads the
# fresh PR head/base refs over REST, validates the target remote, and builds
# the config-isolated, lazy-fetch-free object store that
# _merge_guard_prospective_todo (still in full-loop-helper-merge.sh) uses to
# merge the exact PR head into the fresh base without touching the caller's
# Git context.
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-merge-prospective.sh"
#        (sourced by full-loop-helper-merge.sh; do not execute directly)
#
# Dependencies:
#   - shared-constants.sh (print_error, timeout_sec)
#   - full-loop-helper-merge.sh (_flm_gh_read)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_FULL_LOOP_MERGE_PROSPECTIVE_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_MERGE_PROSPECTIVE_LIB_LOADED=1

_merge_fetch_head_sha_rest() {
	local pr_number="$1"
	local repo="$2"
	local head_sha="" err_file="" rc=0
	err_file=$(mktemp "${TMPDIR:-/tmp}/merge-head-sha.XXXXXX") || {
		printf 'Could not capture PR head read diagnostics; refusing read\n' >&2
		return 1
	}
	head_sha=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}" --jq '.head.sha // empty' 2>"$err_file") || rc=$?
	if [[ "$rc" -ne 0 || -z "$head_sha" ]]; then
		# Surface transport diagnostics (e.g. local-admission deferral) on stderr
		# and retain the status even when a failed transport emitted a partial SHA.
		cat "$err_file" >&2
		rm -f "$err_file"
		if [[ "$rc" -eq 0 ]]; then
			printf 'PR head read returned empty output after successful transport\n' >&2
			rc=1
		else
			printf 'PR head read failed (exit %s); refusing captured output\n' "$rc" >&2
		fi
		return "$rc"
	fi
	rm -f "$err_file"
	printf '%s\n' "$head_sha"
	return 0
}

# Return the fresh base ref, base SHA, head SHA, base repository, and clone URL
# that GitHub currently binds to the PR. These fields form the pinned evidence
# boundary for a local prospective merge-tree check and keep explicit-repository
# merges independent of the caller's current Git remote.
_merge_fetch_pr_refs_rest() {
	local pr_number="$1"
	local repo="$2"
	local refs=""
	refs=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}" \
		--jq '[.base.ref // empty, .base.sha // empty, .head.sha // empty, .base.repo.full_name // empty, .base.repo.clone_url // empty] | @tsv') || return 1
	[[ "$refs" == *$'\t'*$'\t'*$'\t'*$'\t'* ]] || return 1
	printf '%s\n' "$refs"
	return 0
}

# GH#38703: a PR's REST base.sha is the base commit recorded when the PR was
# opened or last synchronised, not the branch tip the merge will land on. Return
# the live commit tip of refs/heads/<base_ref> so prospective validation sees
# TODO rows the base gained later. Fails closed on any unresolvable answer.
_merge_fetch_base_tip_rest() {
	local repo="$1"
	local base_ref="$2"
	local encoded_ref=""
	local tip_sha=""
	[[ -n "$repo" && -n "$base_ref" ]] || return 1
	encoded_ref=$(jq -rn --arg ref "$base_ref" '$ref | split("/") | map(@uri) | join("/")') || return 1
	[[ -n "$encoded_ref" ]] || return 1
	tip_sha=$(_flm_gh_read gh api "repos/${repo}/git/ref/heads/${encoded_ref}" \
		--jq 'if .object.type == "commit" then (.object.sha // empty) else empty end') || return 1
	_merge_is_pinned_object_id "$tip_sha" || return 1
	printf '%s\n' "$tip_sha"
	return 0
}

_merge_validate_target_remote_url() {
	local target_repo="$1"
	local remote_url="$2"
	local git_host="${GH_HOST:-github.com}"
	local expected_url=""
	local normalized_remote_url=""
	local normalized_expected_url=""
	[[ "$git_host" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
	[[ "$target_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	expected_url="https://${git_host}/${target_repo}.git"
	normalized_remote_url=$(printf '%s' "$remote_url" | tr '[:upper:]' '[:lower:]')
	normalized_expected_url=$(printf '%s' "$expected_url" | tr '[:upper:]' '[:lower:]')
	[[ "$normalized_remote_url" == "$normalized_expected_url" ]] || return 1
	return 0
}

_merge_fetch_pinned_commit_objects() {
	local pr_number="$1" base_ref="$2" base_sha="$3" head_sha="$4"
	local object_repo="${5:-}" remote_url="${6:-}" real_git="${7:-}" target_repo="${8:-}"
	if [[ -n "$object_repo" && -n "$target_repo" ]] &&
		_merge_try_prospective_cache "$real_git" "$object_repo" "$remote_url" "$target_repo" "$base_ref"; then
		if _merge_materialize_pinned_commit_objects "$pr_number" "$base_ref" "$base_sha" "$head_sha" \
			"$object_repo" "$remote_url" "$real_git"; then
			return 0
		fi
		# A cache is only an optimisation. Missing/corrupt graph objects must
		# retry from an empty store, never change the merge-base set or verdict.
		print_info "Prospective cache unusable; retrying isolated full fetch" >&2
		rm -rf "$object_repo" || return 1
		_merge_create_prospective_object_context "${object_repo%/*}" "$real_git" >/dev/null || return 1
	fi
	_merge_materialize_pinned_commit_objects "$pr_number" "$base_ref" "$base_sha" "$head_sha" \
		"$object_repo" "$remote_url" "$real_git" || return 1
	return 0
}

_merge_materialize_pinned_commit_objects() {
	local pr_number="$1"
	local base_ref="$2"
	local base_sha="$3"
	local head_sha="$4"
	local object_repo="${5:-}"
	local remote_url="${6:-}"
	local real_git="${7:-}"
	local fetched_sha=""
	if [[ -z "$object_repo" ]]; then
		git cat-file -e "${base_sha}^{commit}" 2>/dev/null ||
			git fetch --quiet --no-tags origin "refs/heads/${base_ref}" || return 1
		if ! git cat-file -e "${head_sha}^{commit}" 2>/dev/null &&
			! git fetch --quiet --no-tags origin "refs/pull/${pr_number}/head"; then
			# GH#34079: the pinned SHA is verified as a commit object below.
			_merge_is_pinned_object_id "$head_sha" || return 1
			git fetch --quiet --no-tags origin "$head_sha" || return 1
		fi
		git cat-file -e "${base_sha}^{commit}" 2>/dev/null || return 1
		git cat-file -e "${head_sha}^{commit}" 2>/dev/null || return 1
		return 0
	fi

	[[ -x "$real_git" && -n "$remote_url" ]] || return 1
	_merge_configure_prospective_remote "$real_git" "$object_repo" "$remote_url" || return 1
	if ! _merge_run_repository_isolated_git "$real_git" -C "$object_repo" cat-file -e "${base_sha}^{commit}" 2>/dev/null; then
		_merge_fetch_partial_objects "$real_git" "$object_repo" "" \
			-- "$_MERGE_PROSPECTIVE_REMOTE" "refs/heads/${base_ref}" || return 1
		fetched_sha=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
			rev-parse FETCH_HEAD 2>/dev/null) || return 1
		if [[ "$fetched_sha" != "$base_sha" ]]; then
			_merge_fetch_partial_objects "$real_git" "$object_repo" "" \
				-- "$_MERGE_PROSPECTIVE_REMOTE" "$base_sha" || return 1
			fetched_sha=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
				rev-parse FETCH_HEAD 2>/dev/null) || return 1
			[[ "$fetched_sha" == "$base_sha" ]] || return 1
		fi
	fi
	if ! _merge_run_repository_isolated_git "$real_git" -C "$object_repo" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then
		if ! _merge_fetch_partial_objects "$real_git" "$object_repo" "" \
			-- "$_MERGE_PROSPECTIVE_REMOTE" "refs/pull/${pr_number}/head"; then
			# GH#34079: a remote may omit the generated pull ref even though the
			# REST-pinned head commit is reachable. Retry once by object ID, only
			# for Git's exact missing-ref diagnostic; auth, timeout and filter
			# failures stay fail-closed. FETCH_HEAD equality below binds the result.
			_merge_pull_ref_was_missing "$object_repo" "$pr_number" || return 1
			_merge_is_pinned_object_id "$head_sha" || return 1
			print_info "Pull ref refs/pull/${pr_number}/head is absent; fetching the pinned head commit ${head_sha} directly" >&2
			_merge_fetch_partial_objects "$real_git" "$object_repo" "" \
				-- "$_MERGE_PROSPECTIVE_REMOTE" "$head_sha" || return 1
		else
			fetched_sha=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
				rev-parse FETCH_HEAD 2>/dev/null) || return 1
			if [[ "$fetched_sha" != "$head_sha" ]]; then
				# GH#35304: GitHub can serve a stale generated pull ref after a push.
				_merge_is_pinned_object_id "$head_sha" || return 1
				print_info "Pull ref refs/pull/${pr_number}/head is stale (${fetched_sha}); fetching the pinned head commit ${head_sha} directly" >&2
				if ! _merge_fetch_partial_objects "$real_git" "$object_repo" "" \
					-- "$_MERGE_PROSPECTIVE_REMOTE" "$head_sha"; then
					print_error "Stale pull ref head ${fetched_sha} differs from pinned head ${head_sha}; direct pinned-head fetch failed" >&2
					return 1
				fi
			fi
		fi
		fetched_sha=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
			rev-parse FETCH_HEAD 2>/dev/null) || return 1
		if [[ "$fetched_sha" != "$head_sha" ]]; then
			print_error "Fetched head ${fetched_sha} differs from pinned head ${head_sha} after pinned-head fetch" >&2
			return 1
		fi
	fi
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		cat-file -e "${base_sha}^{commit}" 2>/dev/null || return 1
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		cat-file -e "${head_sha}^{commit}" 2>/dev/null || return 1
	_merge_prefetch_prospective_blobs "$real_git" "$object_repo" \
		"$base_sha" "$head_sha" || return 1
	return 0
}

# GH#41314: one commit/tree cache per pinned target, never the caller's Git
# object directory or an environment-selected cache. Refresh is serialised;
# contention immediately falls back rather than queueing merge workers. Each
# guard hard-links immutable packs into its private context before releasing
# the lock. Rotation cannot remove an active guard's objects, even on another
# filesystem (where ln fails and the ordinary fetch path is used instead).
_merge_try_prospective_cache() (
	local real_git="$1" object_repo="$2" remote_url="$3" target_repo="$4" base_ref="$5"
	local context_root="${object_repo%/*}" cache_root="" cache_repo="" lock_dir=""
	local cache_key="" pack="" tip="" size_kb=""
	[[ -n "${HOME:-}" && "$HOME" == /* ]] || return 1
	_merge_validate_target_remote_url "$target_repo" "$remote_url" || return 1
	# Repository names may contain dots, but never path traversal components.
	[[ "$target_repo" != ../* && "$target_repo" != ./* &&
		"$target_repo" != */.. && "$target_repo" != */. ]] || return 1
	cache_key=$(printf '%s' "$target_repo" | tr '[:upper:]' '[:lower:]') || return 1
	cache_root="${HOME}/.aidevops/.agent-workspace/cache/prospective/${GH_HOST:-github.com}"
	cache_repo="${cache_root}/${cache_key}.git"
	lock_dir="${cache_repo}.lock"
	mkdir -p "${cache_repo%/*}" || return 1
	mkdir "$lock_dir" 2>/dev/null || return 1
	trap 'rmdir "$lock_dir"' EXIT
	trap 'exit 129' HUP
	trap 'exit 130' INT
	trap 'exit 143' TERM
	[[ ! -L "$cache_repo" ]] || return 1
	# Size-bounded rotation on next use; this is outside temp/worktree cleanup.
	if [[ -d "$cache_repo" ]]; then
		size_kb=$(du -sk "$cache_repo" | awk '{print $1}') || return 1
		[[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
		if [[ "$size_kb" -gt 524288 ]]; then
			rm -rf "$cache_repo" || return 1
		fi
	fi
	# Cache commands share the temporary context's empty config homes. A cache
	# config is regenerated, not trusted as a source of includes/hooks/remotes.
	unset GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM
	# The gh credential helper finds its login through GH_CONFIG_DIR, then
	# XDG_CONFIG_HOME, then HOME. Pin the real gh config before the homes are
	# emptied so the cache fetch authenticates as the ordinary fetch does (GH#41345).
	if [[ -z "${GH_CONFIG_DIR:-}" ]]; then
		export GH_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/gh"
	fi
	# A keyring-stored gh token (macOS Keychain) is found through the real HOME,
	# not GH_CONFIG_DIR. Git keeps the empty homes; only the gh credential helper
	# runs with this HOME (_merge_fetch_partial_objects, GH#41345).
	export _MERGE_PROSPECTIVE_CREDENTIAL_HOME="$HOME"
	export _MERGE_PROSPECTIVE_CACHE_STEP=1
	export HOME="${context_root}/home" XDG_CONFIG_HOME="${context_root}/xdg"
	export GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
	if [[ ! -e "$cache_repo" ]]; then
		_merge_run_repository_isolated_git "$real_git" -c init.templateDir= \
			init --bare --quiet "$cache_repo" || return 1
	fi
	[[ -d "${cache_repo}/objects/pack" && ! -L "${cache_repo}/config" &&
		! -e "${cache_repo}/objects/info/alternates" && ! -e "${cache_repo}/shallow" &&
		! -e "${cache_repo}/info/grafts" && ! -e "${cache_repo}/refs/replace" ]] || return 1
	printf '[core]\n\tbare = true\n\trepositoryformatversion = 1\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[fetch]\n\tunpackLimit = 0\n' >"${cache_repo}/config" || return 1
	_merge_configure_prospective_remote "$real_git" "$cache_repo" "$remote_url" || return 1
	_merge_fetch_partial_objects "$real_git" "$cache_repo" "" \
		-- "$_MERGE_PROSPECTIVE_REMOTE" "+refs/heads/${base_ref}:refs/heads/cache-base" || return 1
	tip=$(_merge_run_repository_isolated_git "$real_git" -C "$cache_repo" rev-parse refs/heads/cache-base) || return 1
	_merge_is_pinned_object_id "$tip" || return 1
	mkdir -p "${context_root}/cache-objects/pack" || return 1
	for pack in "${cache_repo}/objects/pack/"*; do
		[[ -f "$pack" ]] || continue
		ln "$pack" "${context_root}/cache-objects/pack/${pack##*/}" || return 1
	done
	# Publish the alternate only after the snapshot is complete. A local ref
	# makes fetch negotiation advertise cached history, not just object lookup.
	printf '%s\n' "${context_root}/cache-objects" >"${object_repo}/objects/info/alternates" || {
		rm -f "${object_repo}/objects/info/alternates"
		return 1
	}
	if ! _merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		update-ref refs/heads/cache-base "$tip"; then
		rm -f "${object_repo}/objects/info/alternates"
		return 1
	fi
	return 0
)

# A pinned object ID is a full lowercase SHA-1 or SHA-256 hex name; anything
# else (abbreviated, ref-like, option-like) is never used as a fetch refspec.
_merge_is_pinned_object_id() {
	local object_id="$1"
	[[ "$object_id" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
	return 0
}

# Succeeds only when the last bounded fetch failed with Git's exact diagnostic
# for the requested generated pull ref being absent on the remote (GH#34079).
_merge_pull_ref_was_missing() {
	local object_repo="$1"
	local pr_number="$2"
	local stderr_file="${object_repo}/fetch.stderr"
	[[ "$pr_number" =~ ^[1-9][0-9]*$ && -f "$stderr_file" ]] || return 1
	grep -qxF "fatal: couldn't find remote ref refs/pull/${pr_number}/head" \
		"$stderr_file" 2>/dev/null || return 1
	return 0
}

# Dedicated remote for the isolated object store. A named remote is required
# for partial fetch from path and URL remotes alike; the name is unusual so
# caller-level remote configuration cannot shadow the pinned URL.
_MERGE_PROSPECTIVE_REMOTE="aidevops-prospective-target"

_merge_configure_prospective_remote() {
	local real_git="$1"
	local object_repo="$2"
	local remote_url="$3"
	local remote_key="remote.${_MERGE_PROSPECTIVE_REMOTE}"
	local configured_urls=""
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local core.repositoryformatversion 1 || return 1
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local "${remote_key}.url" "$remote_url" || return 1
	# Fail closed if any other config scope adds or overrides the pinned URL.
	configured_urls=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --get-all "${remote_key}.url") || return 1
	[[ "$configured_urls" == "$remote_url" ]] || return 1
	_merge_prospective_store_is_lazy_fetch_free "$real_git" "$object_repo" || {
		print_error "Merge blocked: Git configuration marks a remote as a promisor (remote.<name>.promisor); prospective TODO validation refuses implicit object transfer"
		return 1
	}
	return 0
}

# Git lazily fetches a missing object only when a promisor remote is
# configured. GIT_NO_LAZY_FETCH (Git 2.44+) also disables that, but older Git
# ignores it (GH#33752), so the store is a partial clone only while an explicit,
# bounded fetch runs. Every other command sees a plain repository in which a
# missing object is an error on every Git version.
_merge_enable_prospective_promisor() {
	local real_git="$1"
	local object_repo="$2"
	local remote_key="remote.${_MERGE_PROSPECTIVE_REMOTE}"
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local extensions.partialClone "$_MERGE_PROSPECTIVE_REMOTE" || return 1
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local "${remote_key}.promisor" true || return 1
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local "${remote_key}.partialclonefilter" blob:none || return 1
	return 0
}

_merge_disable_prospective_promisor() {
	local real_git="$1"
	local object_repo="$2"
	local remote_key="remote.${_MERGE_PROSPECTIVE_REMOTE}"
	local key=""
	local rc=0
	# Fetch may register partial-clone keys itself; remove every local copy.
	for key in extensions.partialClone "${remote_key}.promisor" "${remote_key}.partialclonefilter"; do
		rc=0
		_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
			config --local --unset-all "$key" || rc=$?
		# Exit 5 means the key was not set, which is the desired state.
		[[ "$rc" -eq 0 || "$rc" -eq 5 ]] || return 1
	done
	_merge_prospective_store_is_lazy_fetch_free "$real_git" "$object_repo" || return 1
	return 0
}

# Succeeds only when no config scope makes any remote a promisor for the store.
_merge_prospective_store_is_lazy_fetch_free() {
	local real_git="$1"
	local object_repo="$2"
	local promisor_entries=""
	local rc=0
	# extensions.partialClone is honoured only in repository-local config.
	if _merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --local --get extensions.partialClone >/dev/null 2>&1; then
		return 1
	fi
	promisor_entries=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		config --get-regexp '^remote\..*\.promisor$' 2>/dev/null) || rc=$?
	# Exit 1 means no promisor key exists in any scope.
	[[ "$rc" -eq 1 ]] && return 0
	[[ "$rc" -eq 0 ]] || return 1
	# A valueless boolean key means true; only explicit false values are safe.
	printf '%s\n' "$promisor_entries" | awk '
		{ value = tolower($2) }
		value != "false" && value != "no" && value != "off" && value != "0" { unsafe = 1 }
		END { exit unsafe }
	' || return 1
	return 0
}

# Fetch from the pinned remote without blob content. Commits and trees are
# enough for merge-base discovery; blobs the prospective merge can read are
# requested explicitly afterwards, so unrelated history never crosses the
# network (GH#32641). Every transfer is time-bounded and a server that ignores
# the filter fails closed instead of starting an unbounded full transfer.
# The promisor configuration exists only for the duration of this fetch.
_merge_fetch_partial_objects() {
	local real_git="$1"
	local object_repo="$2"
	local stdin_file="$3"
	shift 3
	local stderr_file="${object_repo}/fetch.stderr"
	local timeout_secs="${AIDEVOPS_PROSPECTIVE_FETCH_TIMEOUT:-300}"
	local rc=0
	local attempt=0
	# Literal on purpose: the helper's shell expands the variable at run time.
	# shellcheck disable=SC2016
	local credential_helper='!gh auth git-credential'
	[[ "$timeout_secs" =~ ^[1-9][0-9]*$ ]] || timeout_secs=300
	# Fetches by object ID (stdin) advertise no haves, as Git's own promisor
	# lazy fetch does. Otherwise the cached cache-base ref makes the server send
	# a thin pack whose delta bases are blobs the blob:none store never had, and
	# index-pack fails on the missing base (GH#41345).
	local negotiation="consecutive"
	[[ -z "$stdin_file" ]] || negotiation="noop"
	if [[ "${_MERGE_PROSPECTIVE_CACHE_STEP:-0}" == "1" && "${_MERGE_PROSPECTIVE_CREDENTIAL_HOME:-}" == /* ]]; then
		# shellcheck disable=SC2016
		credential_helper='!HOME="$_MERGE_PROSPECTIVE_CREDENTIAL_HOME" gh auth git-credential'
	fi
	_merge_enable_prospective_promisor "$real_git" "$object_repo" || {
		print_error "Merge blocked: unable to configure the bounded prospective fetch"
		return 1
	}
	# Credential routing (GH#33904): command-line config is read last, so the
	# empty value resets every inherited helper (system osxkeychain, libsecret,
	# GCM, URL-scoped entries) before the gh helper -- the principal that pinned
	# the PR refs; GH_TOKEN wins when set -- is installed. OS helpers therefore
	# never receive get/store/erase, and no Git configuration is persisted.
	# A transient gh/keychain credential read can fail under pulse load (GH#41332).
	# Retry authentication once, not arbitrary transport errors or deadlines. Each
	# attempt reopens stdin and stderr and retains the same isolation and bound.
	for attempt in 1 2; do
		rc=0
		_merge_run_bounded_isolated_git "$timeout_secs" "$stdin_file" "$real_git" \
			-c credential.helper= -c "credential.helper=${credential_helper}" \
			-c core.askPass= -c "fetch.negotiationAlgorithm=${negotiation}" -C "$object_repo" \
			fetch --quiet --no-tags --recurse-submodules=no --filter=blob:none "$@" \
			2>"$stderr_file" || rc=$?
		[[ "$rc" -ne 0 && "$attempt" -eq 1 ]] || break
		[[ "$rc" -ne 124 && "$rc" -ne 137 && "$rc" -ne 143 ]] || break
		grep -qiE 'could not read (username|password)|terminal prompts disabled|authentication failed' \
			"$stderr_file" 2>/dev/null || break
		print_info "Prospective fetch authentication failed transiently; retrying once"
		sleep 1
	done
	_merge_disable_prospective_promisor "$real_git" "$object_repo" || {
		print_error "Merge blocked: unable to disable implicit object transfer after the bounded prospective fetch"
		return 1
	}
	if [[ "$rc" -ne 0 && "${_MERGE_PROSPECTIVE_CACHE_STEP:-0}" == "1" ]]; then
		# The cache is only an optimisation: report a failed refresh as cache
		# unavailability, never as a merge block. Keep non-authentication Git
		# diagnostics visible so a persistent cache fault is disclosed (GH#41345).
		if ! grep -qiE 'could not read (username|password)|terminal prompts disabled|authentication failed' \
			"$stderr_file" 2>/dev/null; then
			cat "$stderr_file" >&2 2>/dev/null || true
		fi
		print_info "prospective cache unavailable (fetch exit ${rc}); using direct fetch"
		return 1
	fi
	if [[ "$rc" -eq 124 || "$rc" -eq 137 || "$rc" -eq 143 ]]; then
		print_error "Merge blocked: prospective object transfer exceeded ${timeout_secs}s (AIDEVOPS_PROSPECTIVE_FETCH_TIMEOUT)"
		return 1
	fi
	if [[ "$rc" -ne 0 ]]; then
		cat "$stderr_file" >&2 2>/dev/null || true
		if grep -qiE 'could not read (username|password)|terminal prompts disabled|authentication failed' \
			"$stderr_file" 2>/dev/null; then
			print_error "Merge blocked: prospective fetch could not authenticate to the target host through the gh credential helper; run 'gh auth status' (or provide GH_TOKEN) and retry"
		fi
		return 1
	fi
	if grep -qi 'filtering not recognized by server' "$stderr_file" 2>/dev/null; then
		print_error "Merge blocked: target remote does not support partial fetch; refusing an unbounded object transfer"
		return 1
	fi
	return 0
}

# Upper bound on merge pairs enumerated for one prospective merge. Ordinary
# histories need one pair; each criss-cross level adds pairs of merge bases.
_MERGE_PROSPECTIVE_PAIR_LIMIT=32

# Materialize only blobs a prospective merge can read: every path changed
# between a merge base and either side, plus both sides' TODO.md. Unchanged
# paths resolve by object ID without content. With several merge bases,
# merge-ort first merges those bases into a virtual base, which reads blobs
# changed between the bases and their own merge bases (GH#33513), so pairs of
# merge bases are enumerated recursively. Outside the explicit fetch the store
# has no promisor remote, and every wanted blob is verified present, so a
# missed object fails closed with a count instead of transferring more data.
_merge_prefetch_prospective_blobs() {
	local real_git="$1"
	local object_repo="$2"
	local base_sha="$3"
	local head_sha="$4"
	local context_root="${object_repo%/*}"
	local candidates="${context_root}/prospective-blob-candidates"
	local wanted="${context_root}/prospective-blobs"
	local -a pairs=("${base_sha} ${head_sha}")
	local -a bases=()
	local seen_pairs=" "
	local pair_index=0
	local pair=""
	local left=""
	local right=""
	local merge_bases=""
	local merge_base=""
	local side=""
	local todo_oid=""
	local i=0
	local j=0
	local rc=0
	: >"$candidates" || return 1
	while [[ "$pair_index" -lt "${#pairs[@]}" ]]; do
		if [[ "$pair_index" -ge "$_MERGE_PROSPECTIVE_PAIR_LIMIT" ]]; then
			print_error "Merge blocked: prospective merge history exceeds ${_MERGE_PROSPECTIVE_PAIR_LIMIT} merge-base pairs"
			return 1
		fi
		pair="${pairs[$pair_index]}"
		pair_index=$((pair_index + 1))
		left="${pair% *}"
		right="${pair#* }"
		rc=0
		merge_bases=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
			merge-base --all "$left" "$right" 2>/dev/null) || rc=$?
		# Exit 1 means unrelated histories; merge-tree reports that itself.
		[[ "$rc" -eq 0 || "$rc" -eq 1 ]] || return 1
		bases=()
		for merge_base in $merge_bases; do
			bases+=("$merge_base")
			for side in "$left" "$right"; do
				_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
					diff-tree -r --no-renames "$merge_base" "$side" >"${candidates}.raw" || return 1
				# Raw lines: ":<old mode> <new mode> <old oid> <new oid> <status>\t<path>".
				# Gitlink (160000) entries name commits in other repositories.
				awk '$1 != ":160000" { print $3 } $2 != "160000" { print $4 }' \
					"${candidates}.raw" >>"$candidates" || return 1
			done
		done
		[[ "${#bases[@]}" -gt 1 ]] || continue
		for ((i = 0; i < ${#bases[@]}; i++)); do
			for ((j = i + 1; j < ${#bases[@]}; j++)); do
				pair="${bases[$i]} ${bases[$j]}"
				[[ "$seen_pairs" == *" ${pair} "* ]] && continue
				seen_pairs+="${pair} "
				pairs+=("$pair")
			done
		done
	done
	for side in "$base_sha" "$head_sha"; do
		if todo_oid=$(_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
			rev-parse --verify --quiet "${side}:TODO.md"); then
			printf '%s\n' "$todo_oid" >>"$candidates" || return 1
		fi
	done
	awk '!/^0+$/ && NF && !seen[$0]++' "$candidates" >"$wanted" || return 1
	[[ -s "$wanted" ]] || return 0
	_merge_fetch_partial_objects "$real_git" "$object_repo" "$wanted" \
		--no-write-fetch-head --stdin -- "$_MERGE_PROSPECTIVE_REMOTE" || return 1
	_merge_verify_prospective_blobs "$real_git" "$object_repo" "$wanted" || return 1
	return 0
}

# A zero fetch exit status does not prove every wanted object arrived. Check
# presence locally (no promisor remote, so no lazy fetch) and report only
# counts, never paths.
_merge_verify_prospective_blobs() {
	local real_git="$1"
	local object_repo="$2"
	local wanted="$3"
	local report="${wanted}.present"
	local wanted_count=0
	local missing_count=0
	_merge_run_repository_isolated_git "$real_git" -C "$object_repo" \
		cat-file --batch-check <"$wanted" >"$report" 2>/dev/null || {
		print_error "Merge blocked: unable to verify prospective blob presence"
		return 1
	}
	wanted_count=$(awk 'END { print NR }' "$wanted")
	missing_count=$(awk '$2 != "blob" { n++ } END { print n + 0 }' "$report")
	if [[ "$missing_count" -ne 0 ]]; then
		print_error "Merge blocked: ${missing_count} of ${wanted_count} required prospective blobs were not materialized by the bounded fetch"
		return 1
	fi
	return 0
}

_merge_unset_repository_git_env() {
	unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_ATTR_SOURCE GIT_COMMON_DIR GIT_DIR
	unset GIT_EXEC_PATH GIT_GRAFT_FILE GIT_INDEX_FILE GIT_NAMESPACE
	unset GIT_OBJECT_DIRECTORY GIT_QUARANTINE_PATH GIT_REPLACE_REF_BASE
	unset GIT_SHALLOW_FILE GIT_WORK_TREE
	# Partial object stores must never contact a remote implicitly; every
	# transfer goes through the explicit, bounded fetches above. Removing the
	# promisor configuration outside those fetches enforces this on every Git
	# version; GIT_NO_LAZY_FETCH (Git 2.44+) is defence in depth.
	export GIT_NO_LAZY_FETCH=1
	return 0
}

_merge_run_repository_isolated_git() (
	local git_bin="$1"
	shift
	_merge_unset_repository_git_env
	"$git_bin" "$@"
	return $?
)

_merge_run_bounded_isolated_git() (
	local timeout_secs="$1"
	local stdin_file="$2"
	shift 2
	_merge_unset_repository_git_env
	# Transfers run non-interactively: no terminal, askpass, or GCM prompt may
	# outlive the bound or open an OS dialog (GH#33904).
	unset GIT_ASKPASS SSH_ASKPASS
	export GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never
	if [[ -n "$stdin_file" ]]; then
		timeout_sec "$timeout_secs" "$@" <"$stdin_file"
		return $?
	fi
	timeout_sec "$timeout_secs" "$@" </dev/null
	return $?
)

_merge_run_config_isolated_git() (
	local real_git="$1"
	local config_root="$2"
	shift 2
	unset GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM
	export HOME="${config_root}/home" XDG_CONFIG_HOME="${config_root}/xdg"
	export GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
	# Config-isolated commands never transfer objects: they run while the store
	# has no promisor remote. Never wait on a credential prompt regardless.
	export GIT_TERMINAL_PROMPT=0
	_merge_run_repository_isolated_git "$real_git" "$@"
	return $?
)

_merge_create_prospective_object_context() {
	local context_root="$1"
	local real_git="$2"
	local object_repo="${context_root}/repository.git"
	[[ -x "$real_git" ]] || return 1
	mkdir -p "${context_root}/home" "${context_root}/xdg" || return 1
	# Do not borrow objects or object-format details from the caller's Git
	# context. Pulse runs this guard from a non-Git workspace through
	# `full-loop-helper.sh prospective-todo-guard` (GH#38703).
	# The pinned target remote below supplies every object required for validation.
	_merge_run_config_isolated_git "$real_git" "$context_root" -c init.templateDir= \
		-C "$context_root" init --bare --quiet repository.git || return 1
	[[ -d "${object_repo}/objects/info" ]] || return 1
	printf '%s\n' "$object_repo"
	return 0
}
