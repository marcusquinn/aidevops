#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# GH#43068: bridge shared-registry ownership writes into the worker-lifecycle
# registry, the sole cleanup authority. Sourced by shared-worktree-registry.sh.
#
# A process that registers or claims a worktree through register_worktree,
# claim_worktree_ownership, transfer_worktree_ownership_if_expected or
# `worktree-helper.sh adopt` is admitted as a lifecycle owner run of the tree's
# existing enrolled generation (`worker-registry.py admit-session --if-enrolled`).
# Cleanup then holds the tree as waiting-for-runs until that PID ends or its
# session relinquishes the run, instead of trash-renaming a live owner's cwd.
#
# - Never enrolls: unenrolled legacy trees and plain directories are a no-op.
# - Fails closed once a marker exists: a closed generation, a missing or
#   foreign store, or an unobservable PID refuses the ownership write.
# - Never censuses processes (GH#41439): only the declared owner PID is captured.
# - Transient Pulse pre-creation/prelaunch handoffs pass --no-lifecycle-admit
#   so pre-created trees stay never-bound until worker-launch.py admits the
#   worker run (GH#42309, GH#42465).

[[ -n "${_SHARED_WORKTREE_REGISTRY_LIFECYCLE_LOADED:-}" ]] && return 0
_SHARED_WORKTREE_REGISTRY_LIFECYCLE_LOADED=1

# Returns 0 when lifecycle admission must be skipped for this ownership write.
# Arguments: session ID, task ID, explicit opt-out (1 or 0).
_wt_lifecycle_admit_skipped() {
	local session_id="$1"
	local task_id="$2"
	local opt_out="${3:-0}"
	[[ "$opt_out" == 1 ]] && return 0
	[[ "${AIDEVOPS_WORKTREE_LIFECYCLE_ADMIT:-1}" == 0 ]] && return 0
	[[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 ]] && return 0
	# shared-worktree-create.sh owns creation-time enrollment and admission.
	[[ "${AIDEVOPS_WORKTREE_CREATING:-0}" == 1 ]] && return 0
	# Cleanup's own short removal lock is not an owner (shared-worktree-registry-owner.py).
	[[ "$task_id" == "worktree-removal" && "$session_id" =~ ^cleanup:[0-9]+$ ]] && return 0
	return 1
}

# Cheap pre-filter that avoids a Python start for trees which cannot carry an
# enrollment marker. Returns 1 only when the tree is provably unenrolled: no
# linked-worktree .git file, or a readable admin directory without a marker.
# Anything else defers to the authoritative registry check.
_wt_lifecycle_marker_possible() {
	local wt_path="$1"
	local line=""
	local git_dir=""
	[[ -f "${wt_path}/.git" && ! -L "${wt_path}/.git" ]] || return 1
	IFS= read -r line <"${wt_path}/.git" || [[ -n "$line" ]] || return 0
	git_dir="${line#gitdir: }"
	[[ "$git_dir" != "$line" && -n "$git_dir" ]] || return 0
	[[ "$git_dir" == /* ]] || git_dir="${wt_path}/${git_dir}"
	[[ -d "$git_dir" ]] || return 0
	[[ -e "${git_dir}/aidevops-generation.json" || -L "${git_dir}/aidevops-generation.json" ]] && return 0
	return 1
}

# Print the lifecycle session identity for an owner PID and registry session.
# A runtime's own declared identity is replayed when the owner is that runtime
# and the caller did not name a distinct session, so the existing
# relinquish-session handoffs end the exact run. Otherwise the registry session
# is used, or `owner-pid:<pid>` when none was recorded.
_wt_lifecycle_owner_session_id() {
	local owner_pid="$1"
	local session_id="$2"
	local runtime_pid="${AIDEVOPS_LIFECYCLE_RUNTIME_PID:-}"
	local runtime_session="${AIDEVOPS_LIFECYCLE_SESSION_ID:-}"
	local caller_session=""
	caller_session=$(_wt_caller_session_id)
	if [[ -n "$runtime_session" && "$owner_pid" == "$runtime_pid" ]] &&
		[[ -z "$session_id" || "$session_id" == "$runtime_session" || "$session_id" == "$caller_session" ]]; then
		session_id="$runtime_session"
	fi
	[[ -n "$session_id" ]] || session_id="owner-pid:${owner_pid}"
	printf '%s' "${session_id:0:256}"
	return 0
}

# Resolve the lifecycle CLI inputs for a marked tree. Sets the caller's
# `physical`, `state_dir`, `python` and, on failure, `cli_refusal` locals
# (dynamic scope). Returns 1 when any input is unavailable.
_wt_lifecycle_cli_inputs() {
	local wt_path="$1"
	# shellcheck source=worker-lifecycle-state.sh
	if ! source "${_WORKTREE_REGISTRY_SCRIPT_DIR}/worker-lifecycle-state.sh"; then
		cli_refusal="lifecycle state helper unavailable"
		return 1
	fi
	if ! physical=$(cd -- "$wt_path" && pwd -P); then
		cli_refusal="worktree path unreadable"
		return 1
	fi
	state_dir=$(worker_lifecycle_state_dir) || state_dir=""
	if [[ -z "$state_dir" ]]; then
		cli_refusal="lifecycle state directory unresolved"
		return 1
	fi
	if ! python=$(type -P python3); then
		cli_refusal="python3 unavailable"
		return 1
	fi
	return 0
}

# Admit OWNER_PID as a lifecycle owner run of the tree's enrolled generation.
# Arguments: worktree path, owner PID, registry session ID, task ID,
#            explicit opt-out (1 or 0).
# Returns: 0 when admitted, already admitted, skipped or not enrolled;
#          1 when an enrolled tree refused the owner (fail closed).
_wt_admit_lifecycle_owner() {
	local wt_path="$1"
	local owner_pid="$2"
	local session_id="$3"
	local task_id="$4"
	local opt_out="${5:-0}"
	local physical="" state_dir="" python="" result="" lifecycle_session="" cli_refusal=""
	_wt_lifecycle_admit_skipped "$session_id" "$task_id" "$opt_out" && return 0
	[[ -d "$wt_path" && ! -L "$wt_path" ]] || return 0
	_wt_lifecycle_marker_possible "$wt_path" || return 0
	if [[ ! "$owner_pid" =~ ^[1-9][0-9]*$ ]]; then
		printf 'Worktree owner lifecycle admission refused: invalid owner PID\n' >&2
		return 1
	fi
	if ! _wt_lifecycle_cli_inputs "$wt_path"; then
		printf 'Worktree owner lifecycle admission refused: %s\n' "$cli_refusal" >&2
		return 1
	fi
	lifecycle_session=$(_wt_lifecycle_owner_session_id "$owner_pid" "$session_id")
	if ! result=$("$python" -E -s -B "${_WORKTREE_REGISTRY_SCRIPT_DIR}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" admit-session --if-enrolled --path "$physical" \
		--pid "$owner_pid" --session-id "$lifecycle_session"); then
		printf 'Worktree owner lifecycle admission refused: %s\n' "$result" >&2
		return 1
	fi
	return 0
}

# Best-effort: end the lifecycle run that _wt_admit_lifecycle_owner admitted
# for OWNER_PID and SESSION_ID, so a finished tree becomes purgeable before a
# shared long-lived runtime exits. The registry requires OWNER_PID to be an
# ancestor of this command (#aidevops:trust-boundary); any refusal is ignored.
# Never closes admission, archives or removes. Always returns 0.
_wt_relinquish_lifecycle_owner() {
	local wt_path="$1"
	local owner_pid="$2"
	local session_id="$3"
	local physical="" state_dir="" python="" lifecycle_session="" cli_refusal=""
	[[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 ]] && return 0
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] || return 0
	# Cleanup's own removal lock was never admitted.
	[[ "$session_id" =~ ^cleanup:[0-9]+$ ]] && return 0
	[[ -d "$wt_path" && ! -L "$wt_path" ]] || return 0
	_wt_lifecycle_marker_possible "$wt_path" || return 0
	_wt_lifecycle_cli_inputs "$wt_path" 2>/dev/null || return 0
	lifecycle_session=$(_wt_lifecycle_owner_session_id "$owner_pid" "$session_id")
	"$python" -E -s -B "${_WORKTREE_REGISTRY_SCRIPT_DIR}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" relinquish-session --if-enrolled --path "$physical" \
		--pid "$owner_pid" --session-id "$lifecycle_session" >/dev/null 2>&1 || true
	return 0
}

# Undo an ownership write whose lifecycle admission was refused: delete the
# row only while it still names this exact owner PID, session and process
# start. Returns 0 when the row is gone or was replaced by another owner.
_wt_lifecycle_compensate_owner_row() {
	local wt_path="$1"
	local owner_pid="$2"
	local session_id="$3"
	local owner_process_start="$4"
	[[ "$owner_pid" =~ ^[0-9]+$ ]] || return 1
	[[ -f "$WORKTREE_REGISTRY_DB" ]] || return 0
	_wt_sqlite3 "$WORKTREE_REGISTRY_DB" "
		DELETE FROM worktree_owners
		WHERE worktree_path = '$(_wt_sql_escape "$wt_path")'
		  AND owner_pid = ${owner_pid}
		  AND COALESCE(owner_session, '') = '$(_wt_sql_escape "$session_id")'
		  AND COALESCE(owner_process_start, '') = '$(_wt_sql_escape "$owner_process_start")';
	" 2>/dev/null || return 1
	return 0
}
