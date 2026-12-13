#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime Worker Preparation -- Launch, retry, detach, and stall helpers
# =============================================================================
# Worker preparation helpers extracted from headless-runtime-worker.sh. The
# original worker library remains the public orchestrator and sources this file.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-worker-prepare.sh"
#
# Dependencies:
#   - headless-runtime-worker.sh module constants and lifecycle helpers
#   - headless-runtime-lib.sh provider and private-workload helpers
#   - shared-constants.sh print helpers
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_WORKER_PREPARE_LIB_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_WORKER_PREPARE_LIB_LOADED=1
# shellcheck source=./project-node-runtime.sh
source "${BASH_SOURCE[0]%/*}/project-node-runtime.sh"
# GH#33993: shared systemd user-manager probe for detached worker isolation.
# shellcheck source=./pulse-dispatch-worker-systemd.sh
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-worker-systemd.sh"
# Shared transient-scope launcher, also used by detached routines (GH#35760).
# shellcheck source=./systemd-scope-launch.sh
source "${BASH_SOURCE[0]%/*}/systemd-scope-launch.sh"
: "${_HRW_ROLE_WORKER:=worker}"
_HRW_PR_REPAIR_OWNERSHIP_LINKED_ISSUE="linked-issue"
_HRW_OUTCOME_LOST="lost"
_HRW_OUTCOME_UNKNOWN="unknown"

# Defensive SCRIPT_DIR fallback (test harnesses may not set it)
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

_hrw_permission_pending_path() {
	local work_dir="$1"
	local git_dir=""
	git_dir=$(git -C "$work_dir" rev-parse --absolute-git-dir 2>/dev/null) || return 1
	printf '%s/aidevops-permission-pending\n' "$git_dir"
	return 0
}

_hrw_mark_runtime_launch_started() {
	local session_key="$1"
	local runtime="$2"
	# This records intent before spawn, not proof that a runtime session exists.
	_WORKER_RUNTIME_LAUNCH_STARTED=1
	print_info "[lifecycle] pre_runtime_launch session=${session_key} runtime=${runtime} pid=$$"
	return 0
}

# A spawn intent (or a persisted continuation ID) cannot consume an approval.
# The result session ID comes from this invocation's output; activity snapshots
# survive isolated OpenCode DB finalization and cover failed invocations too.
_hrw_runtime_launch_confirmed() {
	local activity_count="0"
	[[ "${_WORKER_RUNTIME_LAUNCH_STARTED:-0}" == 1 ]] || return 1
	[[ -n "${_run_metric_session_id:-}" ]] && return 0
	# Isolated runs must not borrow shared-DB activity from other workers when
	# isolation failed before spawn: require this attempt's live DB or snapshot.
	if [[ "${AIDEVOPS_HEADLESS_AUTH_ISOLATION:-1}" == "1" &&
		"${_WORKER_ATTEMPT_ACTIVITY_START_MS:-}" != "${_WORKER_START_EPOCH_MS:-0}" &&
		! -f "${_WORKER_ISOLATED_DB_PATH:-}" ]]; then
		return 1
	fi
	activity_count=$(_hrff_worker_session_count)
	[[ "$activity_count" =~ ^[0-9]+$ && "$activity_count" -gt 0 ]] || return 1
	return 0
}

_hrw_ownership_log() {
	local level="$1"
	local message="$2"
	local rendered="[ownership-fence] ${message}"
	case "$level" in
	error) print_error "$rendered" ;;
	warning) print_warning "$rendered" ;;
	info) print_info "$rendered" ;;
	*) return 1 ;;
	esac
	return 0
}

_hrw_verify_checkpoint_target() {
	local ownership_helper="$1"
	shift
	local -a checkpoint_args=("$@")
	# Keep legacy calls unchanged; transferred checkpoints carry the original
	# author separately from the replacement issue owner.
	if [[ -n "${AIDEVOPS_PR_CHECKPOINT_AUTHOR:-}" ]]; then
		checkpoint_args+=("$AIDEVOPS_PR_CHECKPOINT_AUTHOR")
	fi
	"$ownership_helper" verify-pr-checkpoint-target "${checkpoint_args[@]}"
	return $?
}

#aidevops:trust-boundary — Enrichment workers analyze unclaimed open issues
# without holding a runner assignment. Bind the exemption strictly to an
# enrichment session key matching the exact target issue and verify live on
# GitHub that the issue is open and neither claimed/in-flight nor terminal.
# Fail closed on unreadable or mismatched state.
_hrw_verify_enrichment_target() {
	local issue_number="$1"
	local repo_slug="$2"
	local target_session="${3:-}"
	_HRW_OWNERSHIP_FENCE_OUTCOME=""
	if [[ ! "$issue_number" =~ ^[1-9][0-9]*$ || ! "$target_session" =~ ^enrichment-${issue_number}-[0-9A-Za-z._-]+$ ]]; then
		_HRW_OWNERSHIP_FENCE_OUTCOME="$_HRW_OUTCOME_LOST"
		_hrw_ownership_log error "invalid enrichment ownership contract issue=${issue_number} repo=${repo_slug} session=${target_session:-missing}"
		return 1
	fi
	local issue_json="" verdict=""
	if ! issue_json=$(gh issue view "$issue_number" --repo "$repo_slug" --json state,labels 2>/dev/null) || [[ -z "$issue_json" ]]; then
		_HRW_OWNERSHIP_FENCE_OUTCOME="$_HRW_OUTCOME_UNKNOWN"
		_hrw_ownership_log warning "enrichment target unreadable issue=${issue_number} repo=${repo_slug}"
		return 1
	fi
	verdict=$(printf '%s' "$issue_json" | jq -r --arg fallback "$_HRW_OUTCOME_UNKNOWN" '
		([.labels[]? | if type == "object" then (.name // empty) else . end | strings]) as $l
		| ([$l[] | select(. == "status:in-progress" or . == "status:queued" or . == "status:in-review"
			or . == "status:claimed" or . == "status:done" or . == "parent-task"
			or . == "no-auto-dispatch" or . == "hold-for-review")] | first // "") as $blocked
		| if (.state // "") != "OPEN" then "state=" + (.state // $fallback)
		  elif $blocked != "" then "label=" + $blocked
		  else "ok"
		  end
	' 2>/dev/null) || verdict=""
	if [[ "$verdict" == "ok" ]]; then
		_hrw_ownership_log info "enrichment target verified issue=${issue_number} repo=${repo_slug}"
		return 0
	fi
	if [[ -z "$verdict" ]]; then
		_HRW_OWNERSHIP_FENCE_OUTCOME="$_HRW_OUTCOME_UNKNOWN"
		_hrw_ownership_log warning "enrichment target state unparseable issue=${issue_number} repo=${repo_slug}"
		return 1
	fi
	_HRW_OWNERSHIP_FENCE_OUTCOME="$_HRW_OUTCOME_LOST"
	_hrw_ownership_log warning "enrichment target unavailable issue=${issue_number} repo=${repo_slug} ${verdict}"
	return 1
}

#######################################
# Verify that a worker still owns its exact dispatch target. Issue workers use
# their live assignment, direct PR workers use the exact open head, and draft
# checkpoints use the complete PR/linkage/assignee envelope. Linked-issue CI
# repairs use the exact PR head and closing linkage because any trusted Pulse
# runner may repair the branch after the implementation worker hands it off.
# This helper is read-only and fail-closed.
#######################################
_hrw_verify_dispatch_ownership() {
	local issue_number="${WORKER_ISSUE_NUMBER:-}"
	[[ -n "$issue_number" ]] || return 0
	local repo_slug="${DISPATCH_REPO_SLUG:-${WORKER_REPO_SLUG:-}}"
	local ownership_helper="${HEADLESS_RUNTIME_OWNERSHIP_HELPER:-${SCRIPT_DIR}/dispatch-claim-helper.sh}"
	if [[ -z "$repo_slug" || ! -x "$ownership_helper" ]]; then
		_hrw_ownership_log error "incomplete worker ownership contract issue=${issue_number} repo=${repo_slug:-missing} helper=$([[ -x "$ownership_helper" ]] && printf available || printf missing)"
		return 1
	fi

	local repair_pr_number="${AIDEVOPS_PR_REPAIR_NUMBER:-}"
	local repair_linked_issue="${AIDEVOPS_PR_REPAIR_LINKED_ISSUE:-}"
	local repair_ownership_mode="${AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE:-}"
	if [[ -n "$repair_linked_issue" && -z "$repair_pr_number" ]]; then
		_hrw_ownership_log error "incomplete PR checkpoint contract issue=${issue_number} repo=${repo_slug} pr=missing"
		return 1
	fi
	if [[ -n "$repair_ownership_mode" && -z "$repair_pr_number" ]]; then
		_hrw_ownership_log error "incomplete PR repair ownership contract issue=${issue_number} repo=${repo_slug} pr=missing mode=${repair_ownership_mode}"
		return 1
	fi
	if [[ -n "$repair_pr_number" ]]; then
		local expected_head_sha="${AIDEVOPS_PR_REPAIR_HEAD_SHA:-}"
		local expected_head_ref="${AIDEVOPS_PR_REPAIR_HEAD_REF:-}"
		if [[ -z "$expected_head_sha" || -z "$expected_head_ref" ]]; then
			_hrw_ownership_log error "incomplete direct PR repair contract pr=${repair_pr_number} repo=${repo_slug} head_sha=${expected_head_sha:-missing} head_ref=${expected_head_ref:-missing}"
			return 1
		fi
		local target_output=""
		local target_rc=0
		if [[ -n "$repair_linked_issue" ]]; then
			local expected_assignee="${AIDEVOPS_PR_REPAIR_ISSUE_ASSIGNEE:-}"
			if [[ ! "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" =~ ^(automatic|revision)$ ||
				-z "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" || -z "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" ]]; then
				_hrw_ownership_log error "incomplete claimed checkpoint admission contract"
				return 1
			fi
			if [[ -n "$repair_ownership_mode" ]]; then
				_hrw_ownership_log error "conflicting PR checkpoint ownership mode issue=${issue_number} pr=${repair_pr_number} mode=${repair_ownership_mode}"
				return 1
			fi
			if [[ "$repair_linked_issue" != "$issue_number" ]]; then
				_hrw_ownership_log error "PR checkpoint linked issue mismatch worker_issue=${issue_number} linked_issue=${repair_linked_issue}"
				return 1
			fi
			if [[ -z "$expected_assignee" || "${WORKER_GITHUB_LOGIN:-}" != "$expected_assignee" ]]; then
				_hrw_ownership_log error "incomplete PR checkpoint assignee contract issue=${issue_number} expected=${expected_assignee:-missing} worker=${WORKER_GITHUB_LOGIN:-missing}"
				return 1
			fi
			target_output=$(_hrw_verify_checkpoint_target "$ownership_helper" \
				"$repair_pr_number" "$repo_slug" "$expected_head_sha" "$expected_head_ref" \
				"$repair_linked_issue" "$expected_assignee" 2>&1) || target_rc=$?
			if [[ "$target_rc" -ne 0 ]]; then
				_hrw_ownership_log warning "PR checkpoint target unavailable pr=${repair_pr_number} issue=${repair_linked_issue} repo=${repo_slug} rc=${target_rc}: ${target_output}"
				return 1
			fi
			_hrw_ownership_log info "$target_output"
			return 0
		elif [[ "$repair_pr_number" == "$issue_number" && -z "$repair_ownership_mode" ]]; then
			target_output=$("$ownership_helper" verify-pr-repair-target \
				"$repair_pr_number" "$repo_slug" "$expected_head_sha" "$expected_head_ref" 2>&1) || target_rc=$?
			if [[ "$target_rc" -eq 0 ]]; then
				_hrw_ownership_log info "$target_output"
				return 0
			fi
			_hrw_ownership_log warning "direct PR repair target unavailable pr=${repair_pr_number} repo=${repo_slug} rc=${target_rc}: ${target_output}"
			return 1
		elif [[ "$repair_ownership_mode" == "$_HRW_PR_REPAIR_OWNERSHIP_LINKED_ISSUE" &&
			"$repair_pr_number" != "$issue_number" ]]; then
			target_output=$("$ownership_helper" verify-pr-repair-target \
				"$repair_pr_number" "$repo_slug" "$expected_head_sha" "$expected_head_ref" \
				"$issue_number" 2>&1) || target_rc=$?
			if [[ "$target_rc" -ne 0 ]]; then
				_hrw_ownership_log warning "linked-issue PR repair target unavailable pr=${repair_pr_number} issue=${issue_number} repo=${repo_slug} rc=${target_rc}: ${target_output}"
				return 1
			fi
			_hrw_ownership_log info "$target_output"
			return 0
		else
			_hrw_ownership_log error "unclassified PR repair ownership contract issue=${issue_number} pr=${repair_pr_number} repo=${repo_slug} mode=${repair_ownership_mode:-missing}"
			return 1
		fi
	fi

	if [[ "${AIDEVOPS_WORKER_ENRICHMENT_TARGET:-0}" == "1" ]]; then
		_hrw_verify_enrichment_target "$issue_number" "$repo_slug" "${session_key:-}"
		return $?
	fi

	local runner_login="${WORKER_GITHUB_LOGIN:-${AIDEVOPS_WORKER_GITHUB_LOGIN:-}}"
	if [[ -z "$runner_login" ]]; then
		_hrw_ownership_log error "incomplete worker ownership contract issue=${issue_number} repo=${repo_slug:-missing} runner=${runner_login:-missing}"
		return 1
	fi

	_hrw_verify_issue_worker_ownership "$ownership_helper" "$issue_number" "$repo_slug" "$runner_login"
	return $?
}

#######################################
# GH#41376: persist one bounded, non-secret ownership-fence line so rc 1 (lost)
# versus rc 2 (unknown) can be told apart after the prelaunch worker's stderr is
# gone. Appends to pulse.log (LOGFILE when the caller set it). Never fatal.
#
# Args: $1 = issue number, $2 = read attempt number, $3 = rc, $4 = fence output
#######################################
_hrw_ownership_fence_persist() {
	local issue_number="$1"
	local read_attempt="$2"
	local fence_rc="$3"
	local fence_output="$4"
	local log_file="${LOGFILE:-${HOME}/.aidevops/logs/pulse.log}"
	local summary=""
	if declare -F _headless_private_workload_enabled >/dev/null 2>&1 &&
		_headless_private_workload_enabled; then
		return 0
	fi
	summary=$(printf '%s' "$fence_output" | tr '\n\r' '  ' | tr -d '\000-\010\013\014\016-\037' | cut -c1-600) || summary=""
	[[ "$issue_number" =~ ^[0-9]+$ ]] || issue_number="unknown"
	mkdir -p "${log_file%/*}" 2>/dev/null || return 0
	printf '[%s] [ownership-fence] issue=#%s read=%s rc=%s: %s\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf unknown)" \
		"$issue_number" "$read_attempt" "$fence_rc" "$summary" >>"$log_file" 2>/dev/null || true
	return 0
}

#######################################
# GH#41376: sleep between ownership re-reads. A non-numeric or zero delay
# disables the pause (tests); the pause grows linearly with the re-read count.
#
# Args: $1 = re-read count already used (1-based)
#######################################
_hrw_ownership_fence_backoff() {
	local reread_count="$1"
	local delay="${AIDEVOPS_OWNERSHIP_FENCE_RETRY_DELAY:-2}"
	[[ "$delay" =~ ^[0-9]+$ && "$reread_count" =~ ^[0-9]+$ ]] || return 0
	[[ "$delay" -gt 0 ]] || return 0
	sleep "$((delay * reread_count))"
	return 0
}

#######################################
# GH#41376: pre-model ownership fence for a plain issue worker. The helper
# returns 0 (valid), 1 (state disagrees) or 2 (read failed). A failed read is
# retried a bounded number of times; a disagreement is re-read once so
# read-after-write lag right after the queued->in-progress transition cannot
# read as a loss. A degraded read that reports unparseable state is unknown,
# not a loss. The final class is left in _HRW_OWNERSHIP_FENCE_OUTCOME
# (lost|unknown) for the caller's failure reason.
#
# Args: $1 = helper, $2 = issue, $3 = repo slug, $4 = runner login
# Returns: 0 when ownership is valid, 1 otherwise
#######################################
_hrw_verify_issue_worker_ownership() {
	local ownership_helper="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local runner_login="$4"
	local unknown_retries="${AIDEVOPS_OWNERSHIP_FENCE_UNKNOWN_RETRIES:-2}"
	local lost_rereads=1
	local unknown_used=0 lost_used=0 read_attempt=0
	local ownership_output="" ownership_rc=0 outcome=""
	[[ "$unknown_retries" =~ ^[0-9]+$ ]] || unknown_retries=2
	_HRW_OWNERSHIP_FENCE_OUTCOME=""

	while true; do
		read_attempt=$((read_attempt + 1))
		ownership_rc=0
		ownership_output=$("$ownership_helper" verify-worker-ownership \
			"$issue_number" "$repo_slug" "$runner_login" 2>&1) || ownership_rc=$?
		if [[ "$ownership_rc" -eq 0 ]]; then
			_hrw_ownership_log info "$ownership_output"
			return 0
		fi
		_hrw_ownership_fence_persist "$issue_number" "$read_attempt" "$ownership_rc" "$ownership_output"
		if [[ "$ownership_rc" -eq 1 && "$ownership_output" != *"state=unparseable"* ]]; then
			outcome="$_HRW_OUTCOME_LOST"
			if [[ "$lost_used" -lt "$lost_rereads" ]]; then
				lost_used=$((lost_used + 1))
				_hrw_ownership_log info "ownership disagreement on issue=${issue_number}; re-reading before concluding loss (re-read ${lost_used}/${lost_rereads})"
				_hrw_ownership_fence_backoff "$lost_used"
				continue
			fi
		else
			outcome="$_HRW_OUTCOME_UNKNOWN"
			if [[ "$unknown_used" -lt "$unknown_retries" ]]; then
				unknown_used=$((unknown_used + 1))
				_hrw_ownership_log info "ownership read unavailable on issue=${issue_number} rc=${ownership_rc}; retrying (retry ${unknown_used}/${unknown_retries})"
				_hrw_ownership_fence_backoff "$unknown_used"
				continue
			fi
		fi
		break
	done
	_HRW_OWNERSHIP_FENCE_OUTCOME="$outcome"
	_hrw_ownership_log warning "worker ownership unavailable issue=${issue_number} repo=${repo_slug} runner=${runner_login} rc=${ownership_rc} class=${outcome}: ${ownership_output}"
	return 1
}

#######################################
# GH#41376: print the prelaunch failure reason for the last failed fence run.
# A persistent unknown read is distinct from a confirmed loss; anything else
# (including stubbed fences that never set the outcome) stays a loss.
#######################################
_hrw_ownership_failure_reason() {
	if [[ "${_HRW_OWNERSHIP_FENCE_OUTCOME:-}" == unknown ]]; then
		printf '%s\n' "${_HRW_REASON_OWNERSHIP_UNKNOWN:-worker_ownership_unknown}"
	else
		printf '%s\n' "${_HRW_REASON_OWNERSHIP_LOST:-worker_ownership_lost}"
	fi
	return 0
}

_private_workload_directory_lock_key() {
	local work_dir="$1"
	local resolved_work_dir=""
	local work_dir_hash=""
	resolved_work_dir=$(cd "$work_dir" 2>/dev/null && pwd -P) || return 1
	work_dir_hash=$(printf '%s' "$resolved_work_dir" | python3 -c \
		'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())') || return 1
	[[ "$work_dir_hash" =~ ^[a-f0-9]{64}$ ]] || return 1
	printf 'private-workload-dir-%s\n' "$work_dir_hash"
	return 0
}

_hrw_prepare_private_workload() {
	local session_key="$1"
	local work_dir="$2"
	local expected_model="$3"
	local expected_agent="$4"
	local expected_profile_sha256="$5"
	local workload_lock_key=""
	_private_workload_session_key_is_opaque "$session_key" || return 1
	_WORKER_WORKTREE_PATH=""
	WORKER_TARGET_BRANCH=""
	export WORKER_NO_EXIT_PUSH=1
	_acquire_session_lock "$session_key" || return 2
	workload_lock_key=$(_private_workload_directory_lock_key "$work_dir") || {
		_release_session_lock "$session_key"
		return 1
	}
	if ! _acquire_private_workload_lock "$workload_lock_key"; then
		_release_session_lock "$session_key"
		return 2
	fi
	if ! _validate_private_workload_profile "$work_dir" "$expected_model" \
		"$expected_agent" "$expected_profile_sha256"; then
		_release_private_workload_lock "$workload_lock_key"
		_release_session_lock "$session_key"
		return 1
	fi
	_PRIVATE_WORKLOAD_LOCK_KEY="$workload_lock_key"
	_WORKER_START_EPOCH_MS=$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0")
	# shellcheck disable=SC2064
	trap "_private_workload_exit_trap '$session_key' '$workload_lock_key'" EXIT
	return 0
}

#######################################
# Finalize a non-worker runtime without touching implementation-worker claims
# or worktree ownership. Used by both normal completion and the EXIT trap.
#
# Arguments:
#   $1 - session key
#######################################
_hrw_cleanup_non_worker_run() {
	local session_key="$1"
	local cleanup_status=0

	_release_session_lock "$session_key"
	if declare -F _cleanup_headless_runtime_temp_paths >/dev/null 2>&1; then
		_cleanup_headless_runtime_temp_paths || cleanup_status=$?
	fi
	aidevops_runtime_bundle_lease_release || print_warning "Failed to release the runtime bundle lease"
	unset _WORKER_WORKTREE_PATH WORKER_TARGET_BRANCH 2>/dev/null || true
	trap - EXIT
	return "$cleanup_status"
}

_hrw_non_worker_exit_trap() {
	local session_key="$1"
	local cleanup_status=0
	_hrw_cleanup_non_worker_run "$session_key" || cleanup_status=$?
	if [[ "$cleanup_status" -ne 0 ]]; then
		print_warning "[lifecycle] non_worker_runtime_temp_cleanup_failed session=${session_key} guardian=retained"
		trap - EXIT
		exit 86
	fi
	return 0
}

#######################################
# Remove implementation-worker authority from non-worker roles or load the
# worker-only pending permission request for an implementation worker.
#
# Arguments:
#   $1 - runtime role
#   $2 - work directory
#######################################
_hrw_prepare_role_context() {
	local role="$1"
	local work_dir="$2"

	if [[ "$role" != "$_HRW_ROLE_WORKER" ]]; then
		unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH \
			WORKER_GITHUB_LOGIN WORKER_SESSION_KEY AIDEVOPS_WORKER_GITHUB_LOGIN \
			DISPATCH_REPO_SLUG AIDEVOPS_DISPATCH_LEASE_TOKEN \
			AIDEVOPS_PR_CHECKPOINT_SESSION AIDEVOPS_PR_CHECKPOINT_AUTHOR AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE \
			AIDEVOPS_DISPATCH_LEASE_DEVICE AIDEVOPS_DISPATCH_LEASE_SESSION AIDEVOPS_ATTEMPT_ID \
			AIDEVOPS_PARENT_WORKER_ID AIDEVOPS_ROOT_WORKER_ID AIDEVOPS_WORKER_ID \
			AIDEVOPS_PERMISSION_GRANT_FILE AIDEVOPS_PERMISSION_REQUEST_ID \
			AIDEVOPS_WORKTREE_OWNER_PID AIDEVOPS_WORKTREE_OWNER_SESSION \
			AIDEVOPS_WORKTREE_OWNER_TASK AIDEVOPS_WORKTREE_OWNER_PATH \
			AIDEVOPS_WORKER_PREWARM_DIR \
			2>/dev/null || true
		return 0
	fi

	local permission_pending_file=""
	local permission_request_id=""
	# A pending marker carries scoped worker authority. Resume it only for the
	# exact issue and session that created it; retain mismatched markers on disk.
	unset AIDEVOPS_PERMISSION_GRANT_FILE AIDEVOPS_PERMISSION_REQUEST_ID 2>/dev/null || true
	permission_pending_file=$(_hrw_permission_pending_path "$work_dir" || true)
	if [[ -f "$permission_pending_file" ]] && permission_request_id=$(jq -er \
		--arg issue "${WORKER_ISSUE_NUMBER:-}" \
		--arg session "${WORKER_SESSION_KEY:-}" '
			select(($issue | test("^[1-9][0-9]*$")) and ($session | length > 0))
			| select(.issue == ($issue | tonumber) and .session == $session)
			| .request_id
			| select(type == "string" and length > 0)
		' "$permission_pending_file" 2>/dev/null); then
		export AIDEVOPS_PERMISSION_REQUEST_ID
		AIDEVOPS_PERMISSION_REQUEST_ID="$permission_request_id"
	fi
	return 0
}

_hrw_prepare_permission_grant_path() {
	local repo_slug="$1"
	local issue_number="${WORKER_ISSUE_NUMBER:-}"
	local permission_grant_slug=""
	unset AIDEVOPS_PERMISSION_GRANT_FILE 2>/dev/null || true
	[[ -n "${AIDEVOPS_PERMISSION_REQUEST_ID:-}" && -n "$issue_number" && -n "$repo_slug" ]] || return 0
	permission_grant_slug=$(printf '%s' "$repo_slug" | tr '/:' '__')
	export AIDEVOPS_PERMISSION_GRANT_FILE="${HOME}/.aidevops/permission-grants/${permission_grant_slug}/${issue_number}.json"
	return 0
}

# Select the project-required Node for this worker and publish it for tool
# shells. OpenCode tool shells do not inherit this process PATH; the plugin
# shell.env hook re-applies the selection from AIDEVOPS_PROJECT_NODE_BIN
# (GH#33290). _project_node_bin rc 0 with no output means the active node
# already satisfies; rc 1 is a fatal environment failure.
_hrw_prepare_project_node() {
	local work_dir="$1"
	local node_bin="" node_rc=0 selected_node=""
	node_bin=$(_project_node_bin "$work_dir" ".") || node_rc=$?
	if [[ "$node_rc" -eq 1 ]]; then
		_WORKER_PRELAUNCH_FAILURE_REASON="project_node_environment_failure"
		return 1
	fi
	[[ -n "$node_bin" ]] && export PATH="${node_bin}:$PATH"
	[[ "$node_rc" -eq 0 ]] && selected_node=$(command -v node 2>/dev/null || true)
	if [[ "$selected_node" == /* ]]; then
		export AIDEVOPS_PROJECT_NODE_BIN="${selected_node%/*}"
	else
		unset AIDEVOPS_PROJECT_NODE_BIN 2>/dev/null || true
	fi
	return 0
}

_cmd_run_prepare() {
	local session_key="$1"
	local work_dir="$2"
	local role="${3:-$_HRW_ROLE_WORKER}"
	_hrff_capture_external_outcome_contract
	_WORKER_RUNTIME_LAUNCH_STARTED=0
	unset _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true
	if _headless_private_workload_enabled; then
		local private_prepare_status=0
		_hrw_prepare_private_workload "$session_key" "$work_dir" \
			"${model_override:-}" "${agent_name:-}" \
			"${private_profile_sha256:-}" || private_prepare_status=$?
		return "$private_prepare_status"
	fi

	_hrw_prepare_role_context "$role" "$work_dir"

	# t2983 Fix C: Worker-role guard — WORKER_WORKTREE_PATH must be set.
	# After GH#21353 (Fix A), the dispatcher never launches a worker when
	# pre-creation fails. If WORKER_WORKTREE_PATH is somehow unset here despite
	# WORKER_ISSUE_NUMBER being set, a dispatcher bug bypassed pre-creation.
	# Abort immediately rather than proceeding in the canonical repo on main.
	if [[ "$role" == "$_HRW_ROLE_WORKER" && -n "${WORKER_ISSUE_NUMBER:-}" && -z "${WORKER_WORKTREE_PATH:-}" ]]; then
		printf '[fatal] WORKER_WORKTREE_PATH unset — pre-creation skipped or failed silently; aborting per t2983 Fix C\n' >&2
		return 1
	fi
	if [[ "$role" == "$_HRW_ROLE_WORKER" ]]; then
		# GH#20542: Export DISPATCH_REPO_SLUG before arming the worker EXIT
		# trap so claim release always has the repository identity available.
		local _prepare_repo_slug=""
		_prepare_repo_slug=$(git -C "$work_dir" remote get-url origin 2>/dev/null |
			sed -E 's|.*github\.com[:/]||; s|\.git$||' || true)
		if [[ -n "$_prepare_repo_slug" ]]; then
			export DISPATCH_REPO_SLUG="$_prepare_repo_slug"
		fi
		_hrw_prepare_permission_grant_path "${DISPATCH_REPO_SLUG:-}"
	fi

	# GH#6538: Acquire a session-key lock to prevent duplicate workers.
	if ! _acquire_session_lock "$session_key"; then
		return 2
	fi
	# shellcheck disable=SC2064
	if [[ "$role" == "$_HRW_ROLE_WORKER" ]]; then
		trap "_exit_trap_handler '$session_key'; aidevops_runtime_bundle_lease_release" EXIT
	else
		trap "_hrw_non_worker_exit_trap '$session_key'" EXIT
	fi
	if ! aidevops_sensitive_temp_root >/dev/null; then
		if [[ "$role" == "$_HRW_ROLE_WORKER" ]]; then
			_WORKER_PRELAUNCH_FAILURE_REASON="$_HRW_REASON_SENSITIVE_TEMP_PREFLIGHT"
		fi
		print_error "[lifecycle] sensitive_temp_preflight_failed role=${role} before runtime invocation"
		return 86
	fi
	_HRW_OWNERSHIP_FENCE_OUTCOME=""
	if [[ "$role" == "$_HRW_ROLE_WORKER" ]] && ! _hrw_verify_dispatch_ownership; then
		_WORKER_PRELAUNCH_FAILURE_REASON=$(_hrw_ownership_failure_reason)
		return 1
	fi

	_WORKER_START_EPOCH_MS=$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0")
	if [[ "$role" == "$_HRW_ROLE_WORKER" ]]; then
		export _WORKER_WORKTREE_PATH="$work_dir"
		WORKER_TARGET_BRANCH=$(git -C "$work_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
		export WORKER_TARGET_BRANCH
		_hrw_claim_worker_worktree "$session_key" "$work_dir" || return 1
		_hrw_prepare_project_node "$work_dir" || return 1
	else
		unset _WORKER_WORKTREE_PATH WORKER_TARGET_BRANCH 2>/dev/null || true
	fi

	if [[ "$role" == "$_HRW_ROLE_WORKER" ]]; then
		_register_dispatch_ledger "$session_key" "$work_dir"
		if [[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" && -n "${WORKER_ISSUE_NUMBER:-}" && -n "${DISPATCH_REPO_SLUG:-}" ]]; then
			if ! "${SCRIPT_DIR}/dispatch-ledger-helper.sh" ready --session-key "$session_key" \
				--lease-token "$AIDEVOPS_DISPATCH_LEASE_TOKEN" 2>/dev/null; then
				_WORKER_PRELAUNCH_FAILURE_REASON="worker_ledger_ready_failed"
				return 1
			fi
			_hrw_transition_claim_ready "$session_key" || return 1
			# GH#36646: checkpoint-only, non-fatal; ordinary workers are a no-op.
			# shellcheck source=./terminal-lease-recovery.sh
			source "${SCRIPT_DIR}/terminal-lease-recovery.sh"
			_terminal_lease_record_ready "$WORKER_ISSUE_NUMBER" "$DISPATCH_REPO_SLUG" \
				"${AIDEVOPS_DISPATCH_LEASE_SESSION:-$session_key}"
		fi
	fi
	return 0
}

#######################################
# Extract the allowlisted denial reason emitted by
# `dispatch-claim-helper.sh transition` (GH#34057). Never echoes raw stderr.
# Arguments: captured helper stderr
#######################################
_hrw_lease_transition_reason() {
	local captured="$1"
	local line="" reason="unclassified"
	while IFS= read -r line; do
		if [[ "$line" =~ ^DISPATCH_LEASE_TRANSITION_DENIED\ reason=([a-z_]+)$ ]]; then
			reason="${BASH_REMATCH[1]}"
		fi
	done <<<"$captured"
	case "$reason" in
	invalid_phase | invalid_arguments | identity_unavailable | claims_unavailable | \
		lease_unmatched | claim_malformed | owner_mismatch | device_mismatch | \
		session_mismatch | phase_disallowed | mutation_failed) ;;
	*) reason="unclassified" ;;
	esac
	printf '%s\n' "$reason"
	return 0
}

#######################################
# Extract the sanitized unrecovered read deferral reported by
# `dispatch-claim-helper.sh` (GH#42340): an allowlisted kind and an integer
# epoch only. Never echoes raw stderr.
# Arguments: captured helper stderr
# Stdout: " deferred_by=<kind> retry_at=<epoch|unknown>" or nothing
# Returns: 0 when a read deferral caused the failure, 1 otherwise
#######################################
_hrw_claim_read_deferral_fields() {
	local captured="$1"
	local line="" deferred_by="" retry_at="" pattern=""
	pattern='^DISPATCH_CLAIM_READ_DEFERRED op=[a-z_]+ outcome=unrecovered deferred_by=([a-z_]{1,32}) retry_at=([0-9]{1,10}|unknown)$'
	while IFS= read -r line; do
		if [[ "$line" =~ $pattern ]]; then
			deferred_by="${BASH_REMATCH[1]}"
			retry_at="${BASH_REMATCH[2]}"
		fi
	done <<<"$captured"
	[[ -n "$deferred_by" ]] || return 1
	case "$deferred_by" in
	local_admission | primary_cooldown | transport | singleflight) ;;
	*) deferred_by="other" ;;
	esac
	printf ' deferred_by=%s retry_at=%s\n' "$deferred_by" "$retry_at"
	return 0
}

#######################################
# Transition the worker's dispatch claim from prelaunch to ready.
# Propagates the bound lease device ID, allows a bounded wait on gh-transport
# read deferrals (never past the recorded prelaunch lease expiry), and logs the
# allowlisted denial reason on failure. A claims read that GitHub admission
# deferred is a deferred launch, worker_claim_ready_deferred (GH#42340).
# Arguments: $1 = session_key
# Returns: 0 on success, 1 on failure
#######################################
_hrw_transition_claim_ready() {
	local session_key="$1"
	local lease_session="${AIDEVOPS_DISPATCH_LEASE_SESSION:-$session_key}"
	local lease_device="${AIDEVOPS_DISPATCH_LEASE_DEVICE:-${AIDEVOPS_DEVICE_ID:-}}"
	local defer_budget="${AIDEVOPS_DISPATCH_READY_DEFER_BUDGET_SECONDS:-60}"
	local lease_expires_at="${_HRW_PRELAUNCH_LEASE_EXPIRES_AT:-}" defer_deadline=""
	local defer_margin="${AIDEVOPS_DISPATCH_READY_DEFER_MARGIN_SECONDS:-15}"
	local claim_stderr="" claim_rc=0 claim_reason="" deferral_fields=""

	# GH#42340: stop waiting a few seconds before the prelaunch lease lapses,
	# so the ready write still lands inside it. Unknown expiry keeps GH#41838's
	# budget-only local_admission wait.
	[[ "$defer_margin" =~ ^[0-9]{1,4}$ ]] || defer_margin=15
	if [[ "$lease_expires_at" =~ ^[0-9]{1,10}$ ]]; then
		defer_deadline=$((10#$lease_expires_at - 10#$defer_margin))
	fi
	# GH#34901: the claim's lease session (issue-N for manual dispatch)
	# may differ from the runtime session; the ledger keeps session_key.
	claim_stderr=$(env \
		AIDEVOPS_DEVICE_ID="$lease_device" \
		DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS="$defer_budget" \
		DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH="$defer_deadline" \
		"${SCRIPT_DIR}/dispatch-claim-helper.sh" transition ready "$WORKER_ISSUE_NUMBER" \
		"$DISPATCH_REPO_SLUG" "$AIDEVOPS_DISPATCH_LEASE_TOKEN" "$lease_session" \
		"${AIDEVOPS_DISPATCH_READY_LEASE_TTL:-7200}" 2>&1 >/dev/null) || claim_rc=$?
	if [[ "$claim_rc" -ne 0 ]]; then
		claim_reason=$(_hrw_lease_transition_reason "$claim_stderr")
		_WORKER_PRELAUNCH_FAILURE_REASON="worker_claim_ready_transition_failed"
		# Only read-side denials qualify; a deferral line beside any other
		# denial (lease, owner, mutation) keeps the generic failure.
		if [[ "$claim_reason" == claims_unavailable || "$claim_reason" == identity_unavailable ]] &&
			deferral_fields=$(_hrw_claim_read_deferral_fields "$claim_stderr"); then
			_WORKER_PRELAUNCH_FAILURE_REASON="worker_claim_ready_deferred"
		fi
		claim_stderr=""
		print_warning "[lifecycle] worker_claim_ready_transition_failed issue=${WORKER_ISSUE_NUMBER} repo=${DISPATCH_REPO_SLUG} session=${lease_session} helper_rc=${claim_rc} reason=${claim_reason}${deferral_fields} outcome=${_WORKER_PRELAUNCH_FAILURE_REASON}"
		return 1
	fi
	claim_stderr=""
	return 0
}

# shellcheck disable=SC2154 # _run_should_retry, _run_failure_reason set by caller in cmd_run loop
_cmd_run_prepare_retry() {
	local role="$1"
	local session_key="$2"
	local model_override="$3"
	local attempt="$4"
	local max_attempts="$5"
	local selected_model="$6"
	local attempt_exit="$7"
	local tier_override="${8:-standard}"
	local provider=""
	local next_model=""

	cmd_run_action="retry"
	cmd_run_next_model="$selected_model"

	if [[ -n "$model_override" || "$attempt" -ge "$max_attempts" ]]; then
		_cmd_run_finish "$session_key" "$_HRW_STATUS_FAIL"
		return "$attempt_exit"
	fi

	if [[ "$_run_should_retry" == "1" ]]; then
		print_warning "Retrying ${selected_model} once after pool account rotation"
		return 0
	fi

	# GH#36698 / GH#42875: model_unavailable (model-scoped) and quota_exceeded
	# (provider-scoped) were backed off, so exact-tier reselection picks the next
	# healthy same-tier candidate immediately within this dispatch.
	if [[ "$_run_failure_reason" != "access_denied" && "$_run_failure_reason" != "auth_error" && "$_run_failure_reason" != "rate_limit" && \
		"$_run_failure_reason" != "quota_exceeded" && "$_run_failure_reason" != "provider_error" && \
		"$_run_failure_reason" != "model_unavailable" && "$_run_failure_reason" != "startup_no_model_activity" ]]; then
		_cmd_run_finish "$session_key" "$_HRW_STATUS_FAIL"
		return "$attempt_exit"
	fi

	provider=$(extract_provider "$selected_model")
	next_model=$(choose_model "$role" "" "$tier_override" "exact-tier") || {
		_cmd_run_finish "$session_key" "$_HRW_STATUS_FAIL"
		return "$attempt_exit"
	}
	print_warning "$provider $_run_failure_reason detected; retrying with alternate provider model $next_model"
	cmd_run_action="switch"
	cmd_run_next_model="$next_model"
	return 0
}

#######################################
# Launch a detached worker in its own systemd user scope (GH#33993).
# A plain background subshell stays in the caller's cgroup, so a pulse unit
# with KillMode=control-group kills manually dispatched and CI-repair workers
# when it stops or hits TimeoutStartSec. The shared launcher never starts a
# second copy: an early exit is reported through the caller's readiness check
# with systemd-run's error preserved in the worker log.
# Args: $1 = session key, $2 = log file, $3.. = worker command
# Output: worker PID
# Returns: 0 always once launched; isolation evidence is logged
#######################################
_hrw_detach_systemd_scope() {
	local session_key="$1"
	local log_file="$2"
	shift 2
	local scope_name="" launch_result="" worker_pid="" isolation=""
	scope_name="aidevops-worker-$(printf '%s' "$session_key" | tr -c 'A-Za-z0-9_.-' '-')-$$-${RANDOM:-0}"
	launch_result=$(systemd_scope_launch "$scope_name" "aidevops worker ${session_key}" "$log_file" "$@")
	worker_pid="${launch_result%% *}"
	isolation="${launch_result#* }"
	if [[ "$isolation" == "systemd_scope" ]]; then
		print_info "[lifecycle] worker_detached session=${session_key} pid=${worker_pid} isolation=systemd_scope unit=${scope_name}.scope" >&2
	else
		print_warning "[lifecycle] worker_detach_unconfirmed session=${session_key} pid=${worker_pid} unit=${scope_name}.scope log=${log_file}" >&2
	fi
	printf '%s\n' "$worker_pid"
	return 0
}

#######################################
# Create the detached worker log in the managed per-user temp root (GH#34556).
# The root is AIDEVOPS_TEMP_DIR as set by aidevops_init_temp_workspace, so
# AIDEVOPS_WORKSPACE_DIR is the caller-approved override. There is no host /tmp
# fallback. Logs stay flat in the root so system-cleanup.sh ages each file.
# mktemp creates the file exclusively with mode 600: a planted symlink is never
# followed and repeated attempts for one session key never truncate each other.
# Pulse-side callers (revised checkpoint dispatch, PR review launch) are not
# managed session entry points, so an unset root is initialised here from the
# same contract. An explicitly set but unusable root still fails closed.
# Args: $1 = session key
# Output: absolute log path
# Returns: 0 created, 1 unusable root (caller must not spawn)
#######################################
_hrw_create_detached_log() {
	local session_key="$1"
	local root="${AIDEVOPS_TEMP_DIR:-}"
	local safe_key="" log_file=""
	if [[ -z "$root" ]]; then
		if ! declare -F aidevops_init_temp_workspace >/dev/null 2>&1; then
			# shellcheck source=./shared-temp-workspace.sh
			source "${BASH_SOURCE[0]%/*}/shared-temp-workspace.sh" || return 1
		fi
		aidevops_init_temp_workspace || return 1
		root="${AIDEVOPS_TEMP_DIR:-}"
	fi
	if [[ "$root" != /* || -L "$root" || ! -d "$root" || ! -O "$root" || ! -w "$root" ]]; then
		print_error "Detached worker log root is unusable: ${root:-<unset>} (must be an owned, writable, non-symlink directory; set AIDEVOPS_WORKSPACE_DIR to an approved location)"
		return 1
	fi
	# Session keys are caller-supplied; keep the name inside the root.
	safe_key=$(printf '%s' "$session_key" | tr -c 'A-Za-z0-9_.-' '-')
	safe_key="${safe_key:0:96}"
	log_file=$(mktemp "${root}/worker-${safe_key}.log.XXXXXX") || {
		print_error "Could not create detached worker log in ${root}"
		return 1
	}
	printf '%s\n' "$log_file"
	return 0
}

_detach_worker() {
	local session_key="$1"
	shift
	local log_file=""
	local arg="" child_pid=""
	local -a run_command=("$0" run)
	for arg in "$@"; do
		[[ "$arg" == "--detach" ]] && continue
		run_command+=("$arg")
	done
	log_file=$(_hrw_create_detached_log "$session_key") || return 1
	# Contract line: dispatch-single-issue-tracking.sh reads the runtime log
	# path from it. Plain printf keeps the path byte-exact (no echo -e).
	printf '[INFO] Detaching worker (log: %s)\n' "$log_file" >&2
	if _dlw_systemd_user_service_available; then
		child_pid=$(_hrw_detach_systemd_scope "$session_key" "$log_file" "${run_command[@]}")
	elif command -v setsid >/dev/null 2>&1; then
		setsid "${run_command[@]}" </dev/null >>"$log_file" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
		child_pid=$!
	else
		"${run_command[@]}" </dev/null >>"$log_file" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
		child_pid=$!
	fi
	print_info "Dispatched PID: $child_pid"
	return 0
}

#######################################
# Check whether per-session watchdog stall caps are exceeded.
# Returns: 0 if cap exceeded (caller should kill), 1 if within cap.
#######################################
_stall_session_cap_exceeded() {
	local count="$1"
	local cumulative_s="$2"
	local max_count="${3:-3}"
	local max_cumulative_s="${4:-1800}"

	[[ "$count" -gt "$max_count" ]] && return 0
	[[ "$cumulative_s" -ge "$max_cumulative_s" ]] && return 0
	return 1
}
