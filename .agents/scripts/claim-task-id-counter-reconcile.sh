#!/usr/bin/env bash
# shellcheck disable=SC2154  # globals are owned by the claim-task-id.sh entrypoint that sources this module
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Claim Task ID — Counter Reconciliation Sub-Library
# =============================================================================
# Counter status, counter-branch fetch/reconcile, local lock and TODO.md seed
# helpers split from claim-task-id-counter.sh (GH#40777). Pure move; no
# behaviour change. Loaded via claim-task-id-counter.sh.
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_CLAIM_TASK_ID_COUNTER_RECONCILE_LIB_LOADED:-}" ]] && return 0
_CLAIM_TASK_ID_COUNTER_RECONCILE_LIB_LOADED=1

# Emit a stable machine-readable allocation status without contaminating stdout.
# Stdout is reserved for claim-task-id.sh key=value results; status belongs on
# stderr via log_info so wrappers can parse it without breaking callers.
_task_counter_status() {
	local status="$1"
	local detail="${2:-}"
	if [[ -n "$detail" ]]; then
		log_info "AIDEVOPS_TASK_COUNTER_STATUS=${status} detail=${detail}"
	else
		log_info "AIDEVOPS_TASK_COUNTER_STATUS=${status}"
	fi
	return 0
}

# Fetch the counter branch with transport timeouts. In the isolated bare context
# use --depth=1 --no-tags so large repos do not transfer full history; never
# add depth otherwise (a shallow file would truncate the shared object store).
# Any leading arguments are passed through as git global options (e.g. -c k=v).
# shellcheck disable=SC2120  # callers in claim-task-id-counter-alloc.sh pass git options
_cas_fetch_counter_branch() {
	local -a git_opts=("$@")
	local -a depth_args=()

	_counter_context_is_isolated && read -r -a depth_args <<<"$(_counter_isolated_fetch_args)"
	_run_git_with_ssh_fallback "${CAS_HTTPS_TIMEOUT_S:-30}" \
		${git_opts[@]+"${git_opts[@]}"} \
		fetch -q ${depth_args[@]+"${depth_args[@]}"} "$REMOTE_NAME" "$COUNTER_BRANCH" >/dev/null
}

_cas_fetch_counter_branch_for_reconcile() {
	local repo_path="$1"

	cd "$repo_path" || return 1
	_cas_fetch_counter_branch || {
		log_error "UNRECOVERABLE_COUNTER_DESYNC: cannot fetch ${REMOTE_NAME}/${COUNTER_BRANCH} for reconciliation"
		_task_counter_status "unrecoverable_desync" "fetch_failed"
		return 1
	}
	return 0
}

_cas_resolve_counter_ref_for_reconcile() {
	local counter_ref="$1"

	_counter_git rev-parse "$counter_ref" 2>/dev/null || {
		log_error "UNRECOVERABLE_COUNTER_DESYNC: cannot resolve ${counter_ref} after fetch"
		_task_counter_status "unrecoverable_desync" "resolve_failed"
		return 1
	}
	return 0
}

_cas_read_counter_file_from_ref() {
	local ref_sha="$1"
	local repo_path="$2"
	local counter_value=""

	counter_value=$(_counter_show "${ref_sha}:${COUNTER_FILE}" 2>/dev/null | tr -d '[:space:]' || true)
	if [[ -z "$counter_value" ]] || ! [[ "$counter_value" =~ ^[0-9]+$ ]]; then
		counter_value=$(_compute_counter_seed "$repo_path")
	fi
	printf '%s\n' "$counter_value"
	return 0
}

_cas_read_default_counter_for_reconcile() {
	local default_branch="$1"
	local default_counter="0"
	local default_ref=""
	local depth_args=()

	if [[ -n "$default_branch" && "$default_branch" != "$COUNTER_BRANCH" ]]; then
		# Only the tip's counter file is read. Never shallow a shared object store:
		# its shallow boundary would also affect the checkout and other worktrees.
		_counter_context_is_isolated && read -r -a depth_args <<<"$(_counter_isolated_fetch_args)"
		_run_git_with_ssh_fallback "${CAS_HTTPS_TIMEOUT_S:-30}" \
			fetch -q "${depth_args[@]}" "$REMOTE_NAME" "$default_branch" >/dev/null || true
		default_ref="${REMOTE_NAME}/${default_branch}"
		default_counter=$(_counter_show "${default_ref}:${COUNTER_FILE}" 2>/dev/null | tr -d '[:space:]' || true)
		if [[ -z "$default_counter" ]] || ! [[ "$default_counter" =~ ^[0-9]+$ ]]; then
			default_counter="0"
		fi
	fi
	printf '%s\n' "$default_counter"
	return 0
}

# Seed (highest TODO.md task ID + 1) from a git ref's TODO.md. Echoes 0 when
# the ref or file is unavailable (GH#33157).
_cas_todo_seed_from_ref() {
	local ref="$1"
	local todo_content=""
	local highest="0"

	todo_content=$(_counter_show "${ref}:TODO.md" 2>/dev/null || true)
	if [[ -n "$todo_content" ]]; then
		highest=$(get_highest_task_id "$todo_content")
		if [[ "$highest" =~ ^[0-9]+$ ]] && ((10#$highest > 0)); then
			printf '%s\n' "$((10#$highest + 1))"
			return 0
		fi
	fi
	printf '0\n'
	return 0
}

# Highest TODO.md-derived seed across the remote counter branch and default
# branch tips. Never reads the local working tree (GH#33157).
_cas_todo_seed_from_remote_refs() {
	local default_branch="${1:-}"
	local best="0"
	local candidate=""
	local refs=("${REMOTE_NAME}/${COUNTER_BRANCH}")
	local ref

	[[ -n "$default_branch" ]] && refs+=("${REMOTE_NAME}/${default_branch}")
	for ref in "${refs[@]}"; do
		candidate=$(_cas_todo_seed_from_ref "$ref")
		((10#$candidate > 10#$best)) && best="$candidate"
	done
	printf '%s\n' "$best"
	return 0
}

_cas_reconciled_counter_value() {
	local repo_path="$1"
	local branch_counter="$2"
	local default_counter="$3"
	local default_branch="${4:-}"
	local todo_seed=""
	local reconciled_counter="$branch_counter"

	# GH#33157: seed from remote refs only; the local working tree may be a
	# stale mirror that misses recently published IDs.
	todo_seed=$(_cas_todo_seed_from_remote_refs "$default_branch")
	((10#$default_counter > 10#$reconciled_counter)) && reconciled_counter="$default_counter"
	((10#$todo_seed > 10#$reconciled_counter)) && reconciled_counter="$todo_seed"
	printf '%s\n' "$reconciled_counter"
	return 0
}

_cas_build_reconciled_counter_tree() {
	local pinned_sha="$1"
	local reconciled_counter="$2"
	local blob_sha existing_tree tree_sha

	blob_sha=$(printf '%s\n' "$reconciled_counter" | _counter_git hash-object -w --stdin 2>/dev/null) || {
		log_error "UNRECOVERABLE_COUNTER_DESYNC: failed to create reconciled counter blob"
		_task_counter_status "unrecoverable_desync" "blob_failed"
		return 1
	}
	existing_tree=$(_counter_git ls-tree "$pinned_sha") || {
		log_error "UNRECOVERABLE_COUNTER_DESYNC: failed to inspect reconciled counter tree"
		_task_counter_status "unrecoverable_desync" "tree_read_failed"
		return 1
	}
	if grep -q "${COUNTER_FILE}$" <<<"$existing_tree"; then
		tree_sha=$(printf '%s\n' "$existing_tree" | sed "s|[0-9a-f]\{40,64\}	${COUNTER_FILE}$|${blob_sha}	${COUNTER_FILE}|" | _counter_mktree) || {
			log_error "UNRECOVERABLE_COUNTER_DESYNC: failed to replace reconciled counter tree entry"
			_task_counter_status "unrecoverable_desync" "tree_replace_failed"
			return 1
		}
	else
		tree_sha=$(
			{
				[[ -n "$existing_tree" ]] && printf '%s\n' "$existing_tree"
				printf '100644 blob %s\t%s\n' "$blob_sha" "$COUNTER_FILE"
			} | _counter_mktree
		) || {
			log_error "UNRECOVERABLE_COUNTER_DESYNC: failed to add reconciled counter tree entry"
			_task_counter_status "unrecoverable_desync" "tree_add_failed"
			return 1
		}
	fi
	printf '%s\n' "$tree_sha"
	return 0
}

_cas_create_reconciliation_commit() {
	local pinned_sha="$1"
	local tree_sha="$2"
	local branch_counter="$3"
	local reconciled_counter="$4"

	_counter_git commit-tree "$tree_sha" -p "$pinned_sha" -m "chore: reconcile task counter (${branch_counter}->${reconciled_counter})" 2>/dev/null || {
		log_error "UNRECOVERABLE_COUNTER_DESYNC: failed to create reconciliation commit"
		_task_counter_status "unrecoverable_desync" "commit_failed"
		return 1
	}
	return 0
}

_cas_push_reconciliation_commit() {
	local commit_sha="$1"
	local push_rc=0
	local push_stderr=""
	local push_err_file=""

	push_err_file=$(mktemp "${TMPDIR:-/tmp}/claim-task-id-reconcile-push.XXXXXX" 2>/dev/null) || push_err_file=""
	if [[ -n "$push_err_file" ]]; then
		_run_git_with_ssh_fallback "${CAS_HTTPS_TIMEOUT_S:-30}" \
			push -q "$REMOTE_NAME" "${commit_sha}:refs/heads/${COUNTER_BRANCH}" >/dev/null 2>"$push_err_file" || push_rc=$?
	else
		_run_git_with_ssh_fallback "${CAS_HTTPS_TIMEOUT_S:-30}" \
			push -q "$REMOTE_NAME" "${commit_sha}:refs/heads/${COUNTER_BRANCH}" >/dev/null || push_rc=$?
	fi
	if [[ -n "$push_err_file" ]]; then
		push_stderr=$(<"$push_err_file")
		rm -f "$push_err_file" 2>/dev/null || true
	fi
	if [[ $push_rc -ne 0 ]]; then
		if _cas_push_rejection_is_protected_branch "$push_stderr"; then
			_cas_log_protected_branch_rejection
			_task_counter_status "unrecoverable_desync" "protected_counter_branch"
			return 1
		fi
		log_warn "Counter reconciliation push raced with another allocator; retrying allocation from refreshed branch"
		_task_counter_status "recovered_contention" "reconcile_raced"
		_cas_fetch_counter_branch || true
		return 2
	fi
	return 0
}

# Re-fetch and reconcile a counter branch after CAS contention/desync.
#
# Normal CAS failures are retryable, but a non-main counter branch can become
# desynchronised with the repository's default branch (for example, develop has
# an older .task-counter than main after release/merge activity).  Before any
# fallback or fatal outcome, reconcile by pushing a counter-only commit on the
# configured counter branch with the maximum safe next-ID observed across:
#   - current counter branch
#   - default branch (when different and available)
#   - TODO.md seed (highest tNNN + 1)
#
# Returns:
#   0 — reconciliation pushed or branch already safe
#   1 — hard/unrecoverable desync (diagnostic emitted)
#   2 — race/contention while reconciling; caller may retry allocation
_cas_reconcile_counter_branch() {
	local repo_path="$1"
	local default_branch="${2:-main}"

	cd "$repo_path" || return 1
	_task_counter_status "reconciling" "branch=${REMOTE_NAME}/${COUNTER_BRANCH}"
	_cas_fetch_counter_branch_for_reconcile "$repo_path" || return 1

	local counter_ref="${REMOTE_NAME}/${COUNTER_BRANCH}"
	local pinned_sha=""
	pinned_sha=$(_cas_resolve_counter_ref_for_reconcile "$counter_ref") || return 1

	local branch_counter=""
	branch_counter=$(_cas_read_counter_file_from_ref "$pinned_sha" "$repo_path")

	# Reconciliation must not silently repair an explicitly stale selection.
	_cas_validate_explicit_counter_branch "$pinned_sha" "$branch_counter" || return $?

	local default_counter="0"
	default_counter=$(_cas_read_default_counter_for_reconcile "$default_branch")

	local reconciled_counter=""
	reconciled_counter=$(_cas_reconciled_counter_value "$repo_path" "$branch_counter" "$default_counter" "$default_branch")

	if [[ "$reconciled_counter" == "$branch_counter" ]]; then
		_task_counter_status "recovered_contention" "refetched"
		return 0
	fi

	local tree_sha=""
	tree_sha=$(_cas_build_reconciled_counter_tree "$pinned_sha" "$reconciled_counter") || return 1
	local commit_sha=""
	commit_sha=$(_cas_create_reconciliation_commit "$pinned_sha" "$tree_sha" "$branch_counter" "$reconciled_counter") || return 1

	_cas_push_reconciliation_commit "$commit_sha" || return $?

	_task_counter_status "recovered_contention" "counter=${reconciled_counter}"
	_cas_fetch_counter_branch || true
	return 0
}

# =============================================================================
# Machine-local mutex for CAS serialisation (Phase 2 / t2568 / GH#20001)
# =============================================================================
# macOS has no flock(1); use atomic mkdir as the lock primitive.
# Pattern mirrors pulse-instance-lock.sh (see reference/bash-fd-locking.md).
#
# Lock path: ~/.aidevops/locks/claim-task-id.<remote>.<branch>.lock/
# Shared across repos on the same host so local runners serialise on the
# same remote/branch — they are contending for the same .task-counter anyway.
#
# Bounded wait: poll for up to CAS_LOCAL_LOCK_TIMEOUT_S (default 10s).
# If the timeout elapses, fall through UNLOCKED — the git push is still the
# authoritative CAS gate and must never be blocked by the local mutex.
# =============================================================================

CAS_LOCAL_LOCK_DIR="${CAS_LOCAL_LOCK_DIR:-${HOME}/.aidevops/locks}"
CAS_LOCAL_LOCK_TIMEOUT_S="${CAS_LOCAL_LOCK_TIMEOUT_S:-10}"

# Return the path of the lock directory for the current remote+branch pair.
_cas_local_lock_path() {
	local safe_remote safe_branch
	safe_remote=$(printf '%s' "${REMOTE_NAME:-origin}" | tr -c 'A-Za-z0-9._-' '_')
	safe_branch=$(printf '%s' "${COUNTER_BRANCH:-main}" | tr -c 'A-Za-z0-9._-' '_')
	printf '%s/claim-task-id.%s.%s.lock' "$CAS_LOCAL_LOCK_DIR" "$safe_remote" "$safe_branch"
	return 0
}

# Attempt to acquire the local mutex within CAS_LOCAL_LOCK_TIMEOUT_S seconds.
# Returns: 0 — lock acquired, 1 — timeout elapsed (proceed unlocked).
# Stale-lock reclaim: if pid file points at a dead process the lock is cleared
# and acquisition is retried (mirrors pulse-instance-lock.sh pattern).
_cas_acquire_local_lock() {
	local lock_dir
	lock_dir=$(_cas_local_lock_path)
	mkdir -p "$CAS_LOCAL_LOCK_DIR" 2>/dev/null || true

	local deadline
	deadline=$(( $(date +%s) + CAS_LOCAL_LOCK_TIMEOUT_S ))

	while (( $(date +%s) < deadline )); do
		if mkdir "$lock_dir" 2>/dev/null; then
			printf '%s' "${BASHPID:-$$}" > "${lock_dir}/pid" 2>/dev/null || true
			return 0
		fi

		# Stale-lock reclaim: if pid file points at a dead process, remove
		# the lock dir and retry the mkdir on the next loop iteration.
		local lock_pid=""
		if [[ -r "${lock_dir}/pid" ]]; then
			lock_pid=$(cat "${lock_dir}/pid" 2>/dev/null || true)
		fi
		if [[ -n "$lock_pid" ]] && [[ "$lock_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$lock_pid" 2>/dev/null; then
			rm -rf "$lock_dir" 2>/dev/null || true
			continue
		fi

		sleep 0.25
	done

	return 1
}

# Release the local mutex unconditionally.
_cas_release_local_lock() {
	local lock_dir
	lock_dir=$(_cas_local_lock_path)
	rm -rf "$lock_dir" 2>/dev/null || true
	return 0
}

# =============================================================================
# Counter Reads
# =============================================================================

# Get highest task ID from TODO.md content (used for migration only). The
# todo-archive high-water comment counts too: archived rows live in
# todo/done/*.md, which ref-based seeds do not read (GH#41532).
get_highest_task_id() {
	local todo_content="$1"
	local highest=0
	local marker_re='<!-- todo-archive: high-water=t([0-9]+)'

	# Extract all task IDs (tNNN or tNNN.N format)
	while IFS= read -r line; do
		local task_num=""
		if [[ "$line" =~ ^[[:space:]]*-[[:space:]]\[[[:space:]xX]\][[:space:]]t([0-9]+) ]]; then
			task_num="${BASH_REMATCH[1]}"
		elif [[ "$line" =~ $marker_re ]]; then
			task_num="${BASH_REMATCH[1]}"
		fi
		if [[ -n "$task_num" ]] && ((10#$task_num > 10#$highest)); then
			highest="$task_num"
		fi
	done <<<"$todo_content"

	echo "$highest"
}

# Check if a task ID already appears in TODO.md (any status: active or completed).
# Used to detect .task-counter drift: IDs the counter thinks are unclaimed may
# already exist as historical TODO entries (GH#19454).
#
# Args:
#   $1 — numeric task ID without the "t" prefix (e.g. 2155, not "t2155")
#   $2 — repo path (default: current directory)
# Returns: 0 if the ID exists in TODO.md, 1 if not found
_id_exists_in_todo() {
	local id_num="$1"
	local repo_path="${2:-$PWD}"
	local todo_file="${repo_path}/TODO.md"

	[[ -f "$todo_file" ]] || return 1

	# Match "- [?] tNNN" for any single checkbox state (space, x, -, ~, !, ...);
	# zero-padded variant included via 0*. Archived rows (todo/done/*.md,
	# GH#41532) are historical entries too.
	local -a corpus=("$todo_file")
	local archived=""
	for archived in "${repo_path}/todo/done/"*.md; do
		[[ -f "$archived" ]] && corpus+=("$archived")
	done
	if grep -qE "^[[:space:]]*-[[:space:]]\[.\][[:space:]]t0*${id_num}([[:space:]]|$)" "${corpus[@]}"; then
		return 0
	fi

	return 1
}

# Check whether "t<id>:" is already used as a PR or issue title prefix on
# GitHub (GH#39657). Worker PRs use t<issue-number>, which can collide with
# counter-allocated IDs once issue numbers pass the counter. Fail-open: no gh,
# no GitHub slug, API failure, or CLAIM_TASK_ID_SKIP_TITLE_CHECK=1 -> not found.
# Args: $1 numeric id, $2 repo path. Returns 0 if a title prefix match exists.
_id_used_as_title_prefix() {
	local id_num="$1"
	local repo_path="${2:-$PWD}"
	local slug="" kind="" titles=""

	[[ "${CLAIM_TASK_ID_SKIP_TITLE_CHECK:-0}" == "1" ]] && return 1
	command -v gh >/dev/null 2>&1 || return 1
	slug=$(_cas_extract_github_slug "$repo_path" 2>/dev/null) || return 1

	for kind in pr issue; do
		# Bounded by timeout_sec (fail-open) and a wide limit so matches are not truncated.
		titles=$(timeout_sec "${CAS_HTTPS_TIMEOUT_S:-30}" gh "$kind" list --repo "$slug" --state all --limit "${CAS_TITLE_SEARCH_LIMIT:-300}" \
			--search "t${id_num}: in:title" --json title --jq '.[].title' 2>/dev/null) || continue
		if grep -qE "^t0*${id_num}([^0-9.]|$)" <<<"$titles"; then
			return 0
		fi
	done

	return 1
}

# Compute seed value for .task-counter bootstrap from TODO.md (or default 1).
# Reads TODO.md from the repo root; falls back to 1 if not found or empty.
# Returns the seed value (highest task ID + 1, minimum 1).
_compute_counter_seed() {
	local repo_path="$1"
	local todo_file="${repo_path}/TODO.md"
	local seed=1

	if [[ -f "$todo_file" ]]; then
		local todo_content
		todo_content=$(cat "$todo_file" 2>/dev/null || true)
		if [[ -n "$todo_content" ]]; then
			local highest
			highest=$(get_highest_task_id "$todo_content")
			# Force base-10 (10#) so leading-zero IDs like "068" don't trip
			# bash's octal parser. Without this, repos that have any TODO entry
			# with t008-t009 or t08x-t09x ranges fail counter bootstrap with
			# "value too great for base (error token is "068")" on either the
			# -gt test below or the arithmetic on the next line.
			if [[ "$highest" =~ ^[0-9]+$ ]] && ((10#$highest > 0)); then
				seed=$((10#$highest + 1))
			fi
		fi
	fi

	echo "$seed"
	return 0
}
