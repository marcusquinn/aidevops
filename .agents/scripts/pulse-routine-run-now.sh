#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# pulse-routine-run-now.sh — Explicitly start one registered, enabled routine
# in the background through Pulse's own routine execution path (GH#42186).
#
# Enforces:
#   - Target repository is registered in repos.json (maintenance != false, pulse == true)
#   - Routine is declared and enabled ([x]) in that repo's canonical ## Routines section
#   - Refuses disabled, unregistered, persistent, supervisor, platform-owned, or
#     interactive-approval-gated routines
#   - Enforces the per-routine runner lock (refuses with "already running since ...")
#   - Preserves scheduled calendar slots (passes empty schedule to _routine_execute)
#   - Optionally binds a Buzz handoff thread before launching so terminal receipts
#     carry factual status/exit/duration/path only.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
LOGFILE="${LOGFILE:-${HOME}/.aidevops/logs/pulse.log}"
REPOS_JSON="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
ROUTINE_STATE_FILE="${ROUTINE_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/state/routine-state.json}"
ROUTINE_LOG_HELPER="${ROUTINE_LOG_HELPER:-${SCRIPT_DIR}/routine-log-helper.sh}"
HEADLESS_RUNTIME_HELPER="${HEADLESS_RUNTIME_HELPER:-${SCRIPT_DIR}/headless-runtime-helper.sh}"
PULSE_DIR="${PULSE_DIR:-${HOME}/.aidevops/.agent-workspace/work}"

mkdir -p "$(dirname "$LOGFILE")" "$(dirname "$ROUTINE_STATE_FILE")" 2>/dev/null || true

# shellcheck source=./pulse-routines.sh
source "${SCRIPT_DIR}/pulse-routines.sh"

_run_now_fail() {
	local code="$1" message="$2"
	printf '%s\n' "$message" >&2
	return "$code"
}

_run_now_resolve_repo_path() {
	local repo_slug="$1"
	[[ -f "$REPOS_JSON" ]] || return 1
	jq -r --arg slug "$repo_slug" \
		'[.initialized_repos[] | select(.slug == $slug and .maintenance != false and .pulse == true) | .path][0] // empty' \
		"$REPOS_JSON" 2>/dev/null || true
	return 0
}

_run_now_requires_interactive_approval() {
	local line="$1"
	local re_gate='(^|[[:space:]])(#interactive|#needs-approval|#manual-only|#no-auto-dispatch|approval:interactive|interactive-approval|requires-approval)([[:space:]]|$)'
	[[ "$line" =~ $re_gate ]]
}

_run_now_running_since() {
	local routine_id="$1"
	local lock_dir="${ROUTINE_STATE_FILE}.${routine_id}.runner"
	local owner_file="" owner_pid="" mtime=0
	if [[ -d "$lock_dir" ]]; then
		for owner_file in "$lock_dir"/pid-*; do
			[[ -f "$owner_file" ]] || continue
			owner_pid="${owner_file##*/pid-}"
			if [[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$owner_pid" 2>/dev/null; then
				mtime=$(_file_mtime_epoch "$lock_dir" 2>/dev/null || echo 0)
				_routine_epoch_to_iso "${mtime:-0}"
				return 0
			fi
		done
	fi
	return 1
}

_run_now_find_routine() {
	local routine_section="$1" routine_id="$2"
	local line="" re_disabled="" re_enabled_match=""
	re_disabled="^[ ]*-[[:space:]]*\[[[:space:]]\][[:space:]]+${routine_id}([[:space:]]|$)"
	re_enabled_match="^[ ]*-[[:space:]]*\[x\][[:space:]]+${routine_id}([[:space:]]|$)"
	while IFS= read -r line; do
		if [[ "$line" =~ $re_disabled ]]; then
			_run_now_fail 2 "routine ${routine_id} is disabled in TODO.md"
			return 2
		fi
		[[ "$line" =~ $re_enabled_match ]] || continue
		if [[ "$line" == *"repeat:persistent"* ]]; then
			_run_now_fail 2 "routine ${routine_id} is persistent and managed externally"
			return 2
		fi
		if _run_now_requires_interactive_approval "$line"; then
			_run_now_fail 2 "routine ${routine_id} requires interactive approval"
			return 2
		fi
		if _routine_parse_line "$line" && [[ "$_RPL_ID" == "$routine_id" ]]; then
			return 0
		fi
	done <<<"$routine_section"
	_run_now_fail 2 "routine ${routine_id} is not registered or enabled"
	return 2
}

main() {
	local repo_slug="" routine_id="" run_id="" agent_key="" conversation_key=""
	local channel="" root="" ttl_days="7" now_epoch=""
	while [[ "$#" -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "$opt" in
		--repo) repo_slug="$val"; shift 2 ;;
		--routine) routine_id="$val"; shift 2 ;;
		--run-id) run_id="$val"; shift 2 ;;
		--agent-key) agent_key="$val"; shift 2 ;;
		--conversation-key) conversation_key="$val"; shift 2 ;;
		--channel) channel="$val"; shift 2 ;;
		--root) root="$val"; shift 2 ;;
		--ttl-days) ttl_days="${val:-7}"; shift 2 ;;
		--now) now_epoch="$val"; shift 2 ;;
		*) _run_now_fail 2 "unknown argument: $opt"; return 2 ;;
		esac
	done

	local re_routine_id='^r([[:alnum:]][[:alnum:]_-]*|-[[:alnum:]][[:alnum:]_-]*)$'
	[[ -n "$repo_slug" && "$routine_id" =~ $re_routine_id ]] || {
		_run_now_fail 2 "usage: pulse-routine-run-now.sh --repo <owner/repo> --routine <rNNN>"
		return 2
	}

	local repo_path=""
	repo_path=$(_run_now_resolve_repo_path "$repo_slug")
	if [[ -z "$repo_path" || ! -f "${repo_path}/TODO.md" ]]; then
		_run_now_fail 2 "repository ${repo_slug} is not registered for Pulse routines"
		return 2
	fi

	local routine_section=""
	routine_section=$(_routine_registry_section "$repo_slug" "${repo_path}/TODO.md") || {
		_run_now_fail 2 "routines registry for ${repo_slug} is unavailable or rejected"
		return 2
	}

	_run_now_find_routine "$routine_section" "$routine_id" || return $?

	if _routine_targets_supervisor "$_RPL_RUN"; then
		_run_now_fail 2 "routine ${routine_id} targets the supervisor and cannot be started manually"
		return 2
	fi
	if _routine_platform_owned "$_RPL_ID" "$_RPL_RUN"; then
		_run_now_fail 2 "routine ${routine_id} is platform-owned and cannot be started manually"
		return 2
	fi

	local since=""
	if since=$(_run_now_running_since "$_RPL_ID"); then
		_run_now_fail 3 "routine ${_RPL_ID} is already running since ${since}"
		return 3
	fi

	[[ -n "$now_epoch" ]] || now_epoch=$(date +%s)
	[[ -n "$run_id" ]] || run_id="${_RPL_ID}-${now_epoch}-$$"

	if [[ -n "$agent_key" && -n "$conversation_key" ]]; then
		local -a bind_args=(
			bind-routine
			--repo "$repo_slug"
			--routine "$_RPL_ID"
			--run-id "$run_id"
			--agent-key "$agent_key"
			--conversation-key "$conversation_key"
			--ttl-days "$ttl_days"
			--now "$now_epoch"
		)
		[[ -z "$channel" ]] || bind_args+=(--channel "$channel")
		[[ -z "$root" ]] || bind_args+=(--root "$root")
		python3 "${SCRIPT_DIR}/team-interface-buzz-handoff.py" "${bind_args[@]}" >/dev/null || return 1
	fi

	export AIDEVOPS_ROUTINE_HANDOFF_RUN_ID="$run_id"
	export AIDEVOPS_ROUTINE_HANDOFF_REPO="$repo_slug"
	_routine_execute "$_RPL_ID" "$_RPL_DESC" "$_RPL_RUN" "$_RPL_AGENT" "$repo_path" "" "$_RPL_TIMEZONE" "$_RPL_NOOP_ALERT"
	return $?
}

main "$@"
