#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-process-update-branch.sh — Update-Branch and CI-Drift Rebase Helpers
# =============================================================================
# Branch-refresh mechanics for the merge pass: head-bound semantic-conflict
# cooldowns, update-branch salvage of CONFLICTING PRs, desynced-head resync,
# UNKNOWN mergeable retry, CI-drift rebase (t2805), and green+BEHIND refresh
# for PRs with and without native auto-merge (GH#24839, GH#26659).
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-process-update-branch.sh"
#        (sourced by pulse-merge-process.sh; split out for GH#27171)
#
# Dependencies:
#   - shared-constants.sh (gh_pr_view, gh_pr_list, etc.)
#   - LOGFILE (defaulted by pulse-merge-process.sh)
#   - pulse-merge-rest-state.sh (_pmp_update_branch_rest, _pmp_rest_pr_merge_state)
#   - pulse-merge-required-checks.sh (_check_required_checks_has_terminal_failure)
#   - pulse-merge-process.sh (_check_required_checks_passing, update-branch defaults)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_MERGE_PROCESS_UPDATE_BRANCH_LOADED:-}" ]] && return 0
_PULSE_MERGE_PROCESS_UPDATE_BRANCH_LOADED=1

# --- Functions ---

#######################################
# Return the persistent state path for one interactive PR's semantic
# update-branch conflict. The head SHA in the state file is the freshness
# signal: a pushed head bypasses the stored cooldown immediately.
#
# Args: $1=pr_number, $2=repo_slug
#######################################
_pmp_update_branch_conflict_cooldown_file() {
	local pr_number="$1"
	local repo_slug="$2"
	local state_key=""

	state_key=$(printf '%s-%s' "$repo_slug" "$pr_number" | tr -c '[:alnum:]._-' '_')
	[[ -n "$state_key" ]] || return 1
	printf '%s/%s' "$AIDEVOPS_UPDATE_BRANCH_CONFLICT_COOLDOWN_DIR" "$state_key"
	return 0
}

#######################################
# Check whether this exact PR head remains in a semantic-conflict cooldown.
#
# Args: $1=pr_number, $2=repo_slug, $3=head_sha
#######################################
_pmp_update_branch_conflict_cooldown_active() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local state_file=""
	local recorded_head_sha=""
	local expires_at=""
	local now=""

	[[ -n "$expected_head_sha" ]] || return 1
	state_file=$(_pmp_update_branch_conflict_cooldown_file "$pr_number" "$repo_slug") || return 1
	[[ -f "$state_file" ]] || return 1
	IFS=$'\t' read -r recorded_head_sha expires_at <"$state_file" || return 1
	[[ "$recorded_head_sha" == "$expected_head_sha" ]] || return 1
	[[ "$expires_at" =~ ^[0-9]+$ ]] || return 1
	_pmp_now_epoch_into now
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	[[ "$now" -lt "$expires_at" ]] || return 1
	return 0
}

#######################################
# Persist a semantic-conflict cooldown for this exact interactive PR head. The
# normal conflict path still runs after the first failed write, preserving
# worker feedback routing and close policy. Pulse serialises merge passes, so
# replacing this single-PR state atomically is sufficient.
#
# Args: $1=pr_number, $2=repo_slug, $3=head_sha
#######################################
_pmp_record_update_branch_conflict_cooldown() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local state_file=""
	local state_dir=""
	local state_tmp=""
	local now=""
	local expires_at=""

	[[ -n "$expected_head_sha" ]] || return 1
	[[ "$AIDEVOPS_UPDATE_BRANCH_CONFLICT_COOLDOWN_SECONDS" =~ ^[0-9]+$ ]] || return 1
	_pmp_now_epoch_into now
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	expires_at=$((now + AIDEVOPS_UPDATE_BRANCH_CONFLICT_COOLDOWN_SECONDS))
	state_file=$(_pmp_update_branch_conflict_cooldown_file "$pr_number" "$repo_slug") || return 1
	state_dir=$(dirname "$state_file")
	mkdir -p "$state_dir" || return 1
	state_tmp=$(mktemp "${state_file}.XXXXXX") || return 1
	printf '%s\t%s\n' "$expected_head_sha" "$expires_at" >"$state_tmp" || {
		rm -f "$state_tmp"
		return 1
	}
	mv -f "$state_tmp" "$state_file" || {
		rm -f "$state_tmp"
		return 1
	}
	echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — recorded semantic update-branch conflict cooldown for head ${expected_head_sha:0:12} until ${expires_at} (GH#30396)" >>"$LOGFILE"
	return 0
}

#######################################
# Attempt to fast-forward the PR's branch to the latest base branch head
# via GitHub's update-a-pull-request-branch REST endpoint. The server-side
# merger will merge main
# into the branch when the changes don't semantically conflict; this
# salvages a large class of CONFLICTING PRs where the only issue is that
# main advanced while the worker was finishing or waiting (t2116).
#
# Returns 0 on success (branch now up to date, caller should re-fetch
# mergeable state), 1 on failure (true semantic conflict, caller should
# fall through to the close path).
#
# Rate-limit considerations: one REST update-branch call per CONFLICTING
# PR per merge cycle. A confirmed semantic conflict (any PR origin) is
# persisted for a bounded cooldown so later cycles do not retry an impossible
# write until the head changes or the cooldown expires (GH#30396, GH#34560).
#
# Args: $1=pr_number, $2=repo_slug, $3=expected current head SHA
#######################################
_attempt_pr_update_branch() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="${3:-}"
	_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_PR=""
	_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_REPO=""
	_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_HEAD=""

	if _pmp_update_branch_conflict_cooldown_active "$pr_number" "$repo_slug" "$expected_head_sha"; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — skipping update-branch; semantic conflict cooldown active for unchanged head ${expected_head_sha:0:12} (GH#30396)" >>"$LOGFILE"
		return 1
	fi

	local _ub_output _ub_exit
	_ub_output=$(_pmp_update_branch_rest "$pr_number" "$repo_slug" "$expected_head_sha" 2>&1)
	_ub_exit=$?

	if [[ $_ub_exit -eq 0 ]]; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — update-branch succeeded (t2116)" >>"$LOGFILE"
		# Brief pause so GitHub recomputes mergeable state before the
		# caller re-fetches it.
		sleep 2
		return 0
	fi

	if [[ "$_ub_output" == *"HTTP 422"* ]]; then
		_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_PR="$pr_number"
		_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_REPO="$repo_slug"
		_PMP_UPDATE_BRANCH_SEMANTIC_CONFLICT_HEAD="$expected_head_sha"
		# The head-bound cooldown is recorded for every PR origin inside
		# _pmp_update_branch_rest so all callers share it (GH#34560).
	fi
	echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — update-branch failed, falling through to close (t2116): ${_ub_output}" >>"$LOGFILE"
	return 1
}

#######################################
# Resync a PR whose GitHub head (headRefOid) fell behind its head branch ref.
# GitHub never processed the latest push, so mergeability is never computed.
# update-branch bound to the branch-ref SHA recovers it; attempted at most once
# per (PR, branch SHA). Always returns 0; the caller still skips the PR this pass.
# Args: $1=pr_number, $2=repo_slug, $3=PR head SHA, $4=PR labels (csv), $5=head ref name
#######################################
_pmp_resync_desynced_pr_head() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_head_sha="${3:-}"
	local pr_labels="${4:-}"
	local head_ref_name="${5:-}"
	[[ -n "$pr_head_sha" && -n "$head_ref_name" ]] || return 0

	local cross_repo=""
	cross_repo=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json isCrossRepository --jq '.isCrossRepository' 2>/dev/null) || return 0
	[[ "$cross_repo" == false ]] || return 0

	local encoded_ref="" branch_sha=""
	encoded_ref=$(printf '%s' "$head_ref_name" | jq -sRr '@uri' 2>/dev/null) || return 0
	[[ -n "$encoded_ref" ]] || return 0
	branch_sha=$(gh api "repos/${repo_slug}/git/ref/heads/${encoded_ref}" --jq .object.sha 2>/dev/null) || return 0
	[[ "$branch_sha" =~ ^[0-9a-f]{40}$ ]] || return 0
	[[ "$branch_sha" != "$pr_head_sha" ]] || return 0

	local state_dir="${AIDEVOPS_PULSE_DESYNC_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse-desynced-pr-heads}"
	local state_file="" safe_slug=""
	safe_slug=$(printf '%s' "$repo_slug" | tr -c '[:alnum:]._-' '_')
	state_file="${state_dir}/${safe_slug}-${pr_number}"
	local attempted=0
	if mkdir -p "$state_dir" 2>/dev/null; then
		find "$state_dir" -type f -mtime +7 -delete 2>/dev/null || true
		[[ -f "$state_file" ]] && grep -qxF "$branch_sha" "$state_file" 2>/dev/null && attempted=1
	else
		attempted=1 # fail closed: cannot record the attempt, so never write
	fi

	# #aidevops:trust-boundary — only worker-routable PRs are resynced.
	if [[ "$attempted" -eq 0 ]] && declare -F _feedback_route_labels_allow_worker_route >/dev/null 2>&1 &&
		_feedback_route_labels_allow_worker_route "$pr_labels" 1; then
		printf '%s\n' "$branch_sha" >>"$state_file" 2>/dev/null || true
		local ub_rc=0
		_pmp_update_branch_rest "$pr_number" "$repo_slug" "$branch_sha" >/dev/null 2>&1 || ub_rc=$?
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — PR head ${pr_head_sha:0:12} desynced from branch ref ${branch_sha:0:12}; update-branch resync rc=${ub_rc}" >>"$LOGFILE"
		[[ "$ub_rc" -ne 0 ]] || return 0
	fi
	echo "[pulse-merge] ATTENTION: PR #${pr_number} in ${repo_slug} head ${pr_head_sha:0:12} is desynced from branch ref ${branch_sha:0:12} (GitHub did not process the latest push); push to the branch or close/reopen the PR to resync" >>"$LOGFILE"
	return 0
}

#######################################
# Resolve PR mergeable status, retrying once for UNKNOWN state.
# Returns 0 if MERGEABLE, 1 if not (caller should skip this PR).
# Args: $1=pr_number, $2=repo_slug, $3=current_mergeable_state
#       $4=PR head SHA, $5=PR labels (csv), $6=head ref name (all optional;
#       absent → no desync check)
#######################################
_resolve_pr_mergeable_status() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_mergeable="$3"
	local pr_head_sha="${4:-}"
	local pr_labels="${5:-}"
	local head_ref_name="${6:-}"
	local original_mergeable="$pr_mergeable"
	_pmp_normalize_mergeable_state_into pr_mergeable "$pr_mergeable"

	if [[ "$pr_mergeable" == "UNKNOWN" || -z "$pr_mergeable" ]]; then
		local _was_label="$original_mergeable"
		[[ -z "$original_mergeable" ]] && _was_label="empty"
		# Separate local declaration from assignment to preserve exit code (SC2181).
		local _retry_output _retry_exit
		_retry_output=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json mergeable --jq '.mergeable // ""')
		_retry_exit=$?
		[[ $_retry_exit -eq 0 && -n "$_retry_output" ]] && pr_mergeable="$_retry_output" || pr_mergeable="UNKNOWN"
		_pmp_normalize_mergeable_state_into pr_mergeable "$pr_mergeable"
		if [[ "$pr_mergeable" == "MERGEABLE" ]]; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — mergeable resolved to MERGEABLE after retry" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — mergeable=${pr_mergeable} (was ${_was_label}, still not MERGEABLE after retry)" >>"$LOGFILE"
			if [[ "$pr_mergeable" == UNKNOWN ]]; then
				_pmp_resync_desynced_pr_head "$pr_number" "$repo_slug" "$pr_head_sha" "$pr_labels" "$head_ref_name"
			fi
			return 1
		fi
	fi
	if [[ "$pr_mergeable" != "MERGEABLE" ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — mergeable=${pr_mergeable}" >>"$LOGFILE"
		return 1
	fi
	return 0
}

#######################################
# Return 0 when every terminal failed required context is a policy gate
# (maintainer-gate, Maintainer Review & Assignee Gate, review-bot-gate).
# Unknown/empty state returns 1 (not policy-only) so existing behaviour holds.
# Arguments: $1=repo_slug, $2=pr_number, $3=head_sha
#######################################
_pmp_ci_rebase_policy_gate_only_failure() {
	local repo_slug="$1"
	local pr_number="$2"
	local head_sha="${3:-}"
	local names="" name="" seen=0
	names=$(_required_checks_terminal_failure_names "$repo_slug" "$pr_number" "$head_sha" 2>/dev/null) || return 1
	while IFS= read -r name; do
		[[ -n "$name" ]] || continue
		case "$name" in
		"maintainer-gate" | "Maintainer Review & Assignee Gate" | "review-bot-gate") seen=1 ;;
		*) return 1 ;;
		esac
	done <<<"$names"
	[[ "$seen" -eq 1 ]]
	return $?
}

#######################################
# Return 0 when the PR is external/fork (isCrossRepository or the
# external-contributor label). Unknown state returns 1.
# Arguments: $1=pr_number, $2=repo_slug
#######################################
_pmp_ci_rebase_pr_is_external() {
	local pr_number="$1"
	local repo_slug="$2"
	local info=""
	info=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json isCrossRepository,labels \
		--jq '((.isCrossRepository // false) or ([.labels[]?.name] | index("external-contributor") != null)) | if . then 1 else 0 end' 2>/dev/null) || return 1
	[[ "$info" == "1" ]]
	return $?
}

#######################################
# Return 0 (skip) when update-branch must not run: policy-gate-only failures
# or external/fork PRs. Logs the reason. Arguments: $1=pr, $2=repo, $3=head.
#######################################
_pmp_ci_rebase_should_skip() {
	local pr_number="$1"
	local repo_slug="$2"
	local head_sha="${3:-}"
	if _pmp_ci_rebase_policy_gate_only_failure "$repo_slug" "$pr_number" "$head_sha"; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: skipping CI-drift update-branch because every terminal failed required context is a policy gate (maintainer-gate/review-bot-gate); a new base cannot fix a policy verdict" >>"$LOGFILE"
		return 0
	fi
	if _pmp_ci_rebase_pr_is_external "$pr_number" "$repo_slug"; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: skipping CI-drift update-branch for external/fork PR because a head change would invalidate the head-bound maintainer approval" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# Attempt to rebase a MERGEABLE PR with failing CI before routing to a
# fix-worker. When a PR is behind its base branch, failing CI is often
# caused by base-drift (e.g. a pre-existing test failure fixed in a
# later commit to the base branch), not by the PR's own code.
#
# Returns 0 if update-branch succeeded (caller should skip fix-worker
# routing and let the next pulse cycle re-check CI on the rebased HEAD).
# Returns 1 if the PR is already up-to-date with its base or if update-branch
# failed. Standard callers may route a fix worker. Review-repair callers must
# preserve CHANGES_REQUESTED; a typed caller may separately evaluate trust-gated
# CI repair after a no-op, but must always return before merge.
#
# Rate-limit: one call per PR per merge cycle — same as t2116.
#
# t2805
#######################################
_attempt_pr_ci_rebase_retry() {
	local pr_number="$1"
	local repo_slug="$2"
	local _base_branch="${3:-}"
	local _head_oid="${4:-}"
	local _rebase_policy="${5:-standard}"
	local _review_repair_policy="review-repair"

	if [[ "$_rebase_policy" != "standard" && "$_rebase_policy" != "$_review_repair_policy" ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: refusing unknown CI-drift rebase policy ${_rebase_policy}" >>"$LOGFILE"
		return 1
	fi

	# Prefer per-cycle PR list context; direct/webhook callers may omit it.
	if [[ -z "$_base_branch" || -z "$_head_oid" ]]; then
		local _pr_info
		_pr_info=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json baseRefName,headRefOid --jq '(.baseRefName // "") + " " + (.headRefOid // "")' 2>/dev/null) || _pr_info=""
		read -r _base_branch _head_oid <<< "$_pr_info"
	fi

	if [[ "$_rebase_policy" == "$_review_repair_policy" && ( -z "$_base_branch" || -z "$_head_oid" ) ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: strict review-repair rebase lacks current base/head evidence; preserving CHANGES_REQUESTED" >>"$LOGFILE"
		return 1
	fi

	if [[ -n "$_base_branch" && -n "$_head_oid" ]]; then
		local _compare_behind
		_compare_behind=$(gh api "repos/${repo_slug}/compare/${_base_branch}...${_head_oid}" \
			--jq '.behind_by' 2>/dev/null) || _compare_behind=""
		if [[ "$_rebase_policy" == "$_review_repair_policy" && ! "$_compare_behind" =~ ^[1-9][0-9]*$ ]]; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: strict review-repair rebase requires explicit behind_by>0 evidence; preserving CHANGES_REQUESTED" >>"$LOGFILE"
			return 1
		fi
		if [[ "$_compare_behind" == "0" ]]; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: already up-to-date with ${_base_branch}, skipping CI-drift rebase (t2805)" >>"$LOGFILE"
			return 1
		fi
	fi

	# GH#26406: branch updates restart the current head's check suite. Only use
	# update-branch as a CI-drift repair when the current head has a terminal
	# required-check failure. Pending/in-progress required checks are not failures,
	# and stale failures from older head SHAs must not trigger a branch refresh.
	local _terminal_check_rc=0
	_check_required_checks_has_terminal_failure "$repo_slug" "$pr_number" "$_head_oid"
	_terminal_check_rc=$?
	if [[ $_terminal_check_rc -eq 1 ]]; then
		if _check_required_checks_have_pending_or_in_progress "$repo_slug" "$pr_number" "$_head_oid" >/dev/null 2>&1; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: skipping CI-drift update-branch because required checks are active on the current head; wait for current CI or rely on native auto-merge to avoid restarting checks (GH#26406)" >>"$LOGFILE"
			return 1
		fi
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: skipping CI-drift update-branch because no terminal required-check failure belongs to the current head; stale/non-required failure ignored (GH#26406)" >>"$LOGFILE"
		return 1
	fi
	if [[ $_terminal_check_rc -ne 0 ]]; then
		if [[ "$_rebase_policy" == "$_review_repair_policy" ]]; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: terminal required-check evidence unavailable before strict review-repair rebase; preserving CHANGES_REQUESTED" >>"$LOGFILE"
			return 1
		fi
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: required-check head-state unavailable before CI-drift update-branch; fail-open to existing update-branch behaviour (GH#26406)" >>"$LOGFILE"
	fi
	# Skip policy-gate-only failures and external PRs (GH#39381).
	_pmp_ci_rebase_should_skip "$pr_number" "$repo_slug" "$_head_oid" && return 1
	if [[ "$_rebase_policy" == "$_review_repair_policy" ]]; then
		local _pending_check_rc=0
		_check_required_checks_have_pending_or_in_progress "$repo_slug" "$pr_number" "$_head_oid" >/dev/null 2>&1 || _pending_check_rc=$?
		if [[ "$_pending_check_rc" -ne 1 ]]; then
			if [[ "$_pending_check_rc" -eq 0 ]]; then
				echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: strict review-repair rebase deferred because required checks remain active on the current head" >>"$LOGFILE"
			else
				echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: active required-check state unavailable before strict review-repair rebase; preserving CHANGES_REQUESTED" >>"$LOGFILE"
			fi
			return 1
		fi
		# #aidevops:trust-boundary — update-branch is a write. Revalidate live PR
		# labels, linked-issue holds, author permission, external authority, and
		# the exact expected head immediately before the repair mutation. This
		# keeps PR-level needs-maintainer-review authoritative even though the
		# repair-only gate intentionally stops before merge-only final checks.
		if ! declare -F _pulse_merge_admin_safety_check >/dev/null 2>&1 \
			|| ! _pulse_merge_admin_safety_check "$pr_number" "$repo_slug" "$_head_oid" "$_review_repair_policy"; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: live PR authority failed before strict review-repair rebase; preserving CHANGES_REQUESTED" >>"$LOGFILE"
			return 1
		fi
	fi

	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: attempting CI-drift rebase via update-branch (t2805)" >>"$LOGFILE"

	local _ub_output _ub_exit
	_ub_output=$(_pmp_update_branch_rest "$pr_number" "$repo_slug" "$_head_oid" 2>&1)
	_ub_exit=$?
	if [[ $_ub_exit -eq 0 ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift rebase succeeded via update-branch, deferring to next cycle (t2805)" >>"$LOGFILE"
		return 0
	fi

	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift rebase failed (update-branch exit ${_ub_exit}), falling through to fix-worker routing (t2805): ${_ub_output}" >>"$LOGFILE"
	return 1
}

#######################################
# Update an already-auto-merge-enabled PR that is otherwise green but behind.
#
# GitHub native auto-merge does not merge a PR while mergeStateStatus=BEHIND;
# it waits for the branch to be updated first. Pulse used to defer forever once
# autoMergeRequest was present because _set_native_auto_merge_or_skip treated
# every existing auto-merge request as GitHub-owned unless it was BLOCKED+stuck.
#
# Caller must have already passed maintainer/review/security gates and stopped
# DRY_RUN before invoking because this helper performs a GitHub write.
#
# Returns 0 if update-branch succeeded and caller should defer to the next
# cycle; 1 if no update was needed or update-branch failed.
# GH#24839 / GH#24840
#######################################
_attempt_existing_auto_merge_behind_update_branch() {
	local pr_number="$1"
	local repo_slug="$2"

	local _pr_state=""
	_pr_state=$(_pmp_rest_pr_merge_state "$pr_number" "$repo_slug" 2>/dev/null) || _pr_state=""
	[[ -n "$_pr_state" ]] || return 1

	local _existing_auto="" _merge_state="" _mergeable="" _head_oid=""
	_pmp_extract_update_branch_state _existing_auto _merge_state _mergeable "$_pr_state" _head_oid

	[[ -n "$_existing_auto" ]] || return 1
	[[ "$_merge_state" == BEHIND ]] || return 1
	[[ "$_mergeable" == MERGEABLE ]] || return 1
	_check_required_checks_passing "$repo_slug" "$pr_number" >/dev/null 2>&1 || return 1

	local _ub_output="" _ub_exit=0
	_ub_output=$(_pmp_update_branch_rest "$pr_number" "$repo_slug" "$_head_oid" 2>&1)
	_ub_exit=$?
	if [[ $_ub_exit -eq 0 ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: auto_merge is green but BEHIND — update-branch succeeded, deferring to next cycle (GH#24839)" >>"$LOGFILE"
		return 0
	fi

	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: auto_merge is green but BEHIND — update-branch failed, falling through: ${_ub_output}" >>"$LOGFILE"
	return 1
}

#######################################
# Update a green PR that is BEHIND when no native auto-merge request exists.
#
# Repositories with allow_auto_merge disabled cannot use the native auto-merge
# fallback. If a protected green PR is behind, admin/direct merge attempts can
# fail forever with "head branch is not up to date" unless pulse updates the
# branch before trying those merge paths.
#
# Caller must have already passed maintainer/review/security gates and stopped
# DRY_RUN before invoking because this helper performs a GitHub write.
#
# Returns 0 if update-branch succeeded and caller should defer to the next
# cycle; 1 if no update was needed or update-branch failed.
# GH#26659
#######################################
_attempt_green_behind_update_branch() {
	local pr_number="$1"
	local repo_slug="$2"

	local _pr_state=""
	_pr_state=$(_pmp_rest_pr_merge_state "$pr_number" "$repo_slug" 2>/dev/null) || _pr_state=""
	[[ -n "$_pr_state" ]] || return 1

	local _existing_auto="" _merge_state="" _mergeable="" _head_oid=""
	_pmp_extract_update_branch_state _existing_auto _merge_state _mergeable "$_pr_state" _head_oid

	[[ -z "$_existing_auto" ]] || return 1
	[[ "$_merge_state" == BEHIND ]] || return 1
	[[ "$_mergeable" == MERGEABLE ]] || return 1
	_check_required_checks_passing "$repo_slug" "$pr_number" >/dev/null 2>&1 || return 1

	local _ub_output="" _ub_exit=0
	_ub_output=$(_pmp_update_branch_rest "$pr_number" "$repo_slug" "$_head_oid" 2>&1)
	_ub_exit=$?
	if [[ $_ub_exit -eq 0 ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: green but BEHIND without native auto-merge — update-branch succeeded, deferring to next cycle (GH#26659)" >>"$LOGFILE"
		return 0
	fi

	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: green but BEHIND without native auto-merge — update-branch failed, falling through: ${_ub_output}" >>"$LOGFILE"
	return 1
}
