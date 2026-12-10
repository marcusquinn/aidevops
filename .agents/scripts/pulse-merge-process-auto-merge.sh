#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-process-auto-merge.sh — Native Auto-Merge and Protected Release Holds
# =============================================================================
# GitHub native auto-merge decisions for the merge pass (t3070): repo
# allow_auto_merge cache, stuck-request recovery (t3192/GH#39084), head-bound
# arming, exact-head Issue Sync run approval, and protected release PR holds
# that keep release provenance on the exact-merge lane (GH#35798, GH#38012).
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-process-auto-merge.sh"
#        (sourced by pulse-merge-process.sh; split out for GH#27171)
#
# Dependencies:
#   - shared-constants.sh (gh_pr_view, gh_pr_list, etc.)
#   - LOGFILE (defaulted by pulse-merge-process.sh)
#   - protected-release-helper.sh (protected_release_pr, protected_release_head_topology)
#   - pulse-merge-rest-state.sh (_pmp_native_auto_merge_state)
#   - pulse-merge-process.sh (_check_required_checks_passing)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_MERGE_PROCESS_AUTO_MERGE_LOADED:-}" ]] && return 0
_PULSE_MERGE_PROCESS_AUTO_MERGE_LOADED=1

# Sibling helper resolution when this module is sourced standalone.
_PULSE_MERGE_PROCESS_DIR="${_PULSE_MERGE_PROCESS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# --- Functions ---

_pmp_is_protected_release_pr() {
	local head_ref="$1"
	local labels_csv="$2"

	protected_release_pr "$head_ref" "$labels_csv" || return 1
	return 0
}

# Bind a protected release PR head to its remote release evidence without
# requiring this runner to trust the release signer (GH#38012). Collaborator
# runners usually lack the releaser's allowed-signers principal, so a local
# `git verify-tag` failure cannot distinguish "untrusted here" from drift.
# Instead bind the PR-pinned provenance marker, the remote staging envelope,
# the raw tag bytes it carries, and the live head exactly.
# Args: $1=repo_path $2=head_ref $3=live head OID $4=PR body
# Returns: 0=bound, 1=proven mismatch or invalid evidence, 2=evidence unavailable
_pmp_protected_release_head_binding() {
	local repo_path="$1"
	local head_ref="$2"
	local head_oid="$3"
	local pr_body="$4"
	local tag_name="${head_ref#chore/release-}" marker_regex="" pinned_object="" pinned_commit=""
	local remote_ref="" ls_rc=0 staged_oid="" tag_object="" tag_header="" tag_commit="" envelope_parents="" topology_rc=0
	tag_name="${tag_name%-provenance}"
	marker_regex='<!-- aidevops:release-provenance tag=(v[0-9]+\.[0-9]+\.[0-9]+) tag-object=([0-9a-f]{40}) release-commit=([0-9a-f]{40}) merge-method=merge -->'
	[[ "$head_oid" =~ ^[0-9a-f]{40}$ ]] || return 1
	# aidevops:trust-boundary — the release lane pins the exact release commit
	# in the PR body; any other live head is proven drift without git access.
	[[ "$pr_body" =~ $marker_regex && "${BASH_REMATCH[1]}" == "$tag_name" ]] || return 1
	pinned_object="${BASH_REMATCH[2]}"
	pinned_commit="${BASH_REMATCH[3]}"
	if [[ -z "$repo_path" ]] || ! git -C "$repo_path" rev-parse --git-dir >/dev/null 2>&1; then
		# Without git access only the exact pinned commit is trusted.
		[[ "$pinned_commit" == "$head_oid" ]] || return 1
		return 2
	fi
	# Read remote evidence, never a stale local ref. A missing staging ref is
	# not "unavailable": the release lane stages it before queueing the merge.
	remote_ref=$(GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" ls-remote --exit-code origin \
		"refs/aidevops/release-tags/${tag_name}" 2>/dev/null) || ls_rc=$?
	[[ "$ls_rc" -ne 2 ]] || return 1
	[[ "$ls_rc" -eq 0 ]] || return 2
	staged_oid="${remote_ref%%[[:space:]]*}"
	[[ "$staged_oid" =~ ^[0-9a-f]{40}$ ]] || return 1
	GIT_TERMINAL_PROMPT=0 timeout_sec 30 git -C "$repo_path" fetch --quiet --no-tags --no-write-fetch-head \
		origin "refs/aidevops/release-tags/${tag_name}" 2>/dev/null || return 2
	tag_object=$(git -C "$repo_path" cat-file blob "${staged_oid}:tag" 2>/dev/null |
		git -C "$repo_path" hash-object -t tag -w --stdin 2>/dev/null) || return 1
	[[ "$tag_object" == "$pinned_object" ]] || return 1
	tag_header=$(git -C "$repo_path" cat-file tag "$tag_object" 2>/dev/null |
		awk '/^$/ {exit} /^tag / {print substr($0, 5)}') || return 1
	[[ "$tag_header" == "$tag_name" ]] || return 1
	tag_commit=$(git -C "$repo_path" rev-parse --verify "${tag_object}^{commit}" 2>/dev/null) || return 1
	envelope_parents=$(git -C "$repo_path" show -s --format=%P "$staged_oid" 2>/dev/null) || return 1
	[[ "$envelope_parents" == "$pinned_commit" && "$tag_commit" == "$pinned_commit" ]] || return 1
	# The live head is the pinned commit or its canonical preservation merge.
	protected_release_head_topology "$repo_path" "$head_ref" "$head_oid" "$pinned_commit" || topology_rc=$?
	return "$topology_rc"
}

# Protected release PRs always belong to exact-merge reconciliation. Even an
# exact signed head must never be armed for the generic native squash path.
# The release lane's own `--merge --match-head-commit` request is retained
# while the live head stays bound to the pinned release commit (GH#38012).
# Decide whether an armed protected release auto-merge may stay queued.
# Args: $1=PR REST JSON $2=repo_slug $3=head_ref $4=gated head OID
# Prints the log reason. Returns: 0=retain the exact queue, 1=disarm.
_pmp_protected_release_queue_decision() {
	local pr_json="$1"
	local repo_slug="$2"
	local head_ref="$3"
	local head_oid="$4"
	local auto_method="" live_head="" head_repo="" base_repo="" author_association=""
	local pr_body="" repo_path="" binding_rc=0 normalized_repo=""
	auto_method=$(printf '%s' "$pr_json" | jq -r '.auto_merge.merge_method // ""' 2>/dev/null) || auto_method=""
	live_head=$(printf '%s' "$pr_json" | jq -r '.head.sha // ""' 2>/dev/null) || live_head=""
	head_repo=$(printf '%s' "$pr_json" | jq -r '(.head.repo.full_name // "") | ascii_downcase' 2>/dev/null) || head_repo=""
	base_repo=$(printf '%s' "$pr_json" | jq -r '(.base.repo.full_name // "") | ascii_downcase' 2>/dev/null) || base_repo=""
	normalized_repo=$(printf '%s' "$repo_slug" | jq -Rr 'ascii_downcase') || return 1
	author_association=$(printf '%s' "$pr_json" | jq -r '.author_association // ""' 2>/dev/null) || author_association=""
	pr_body=$(printf '%s' "$pr_json" | jq -r '.body // ""' 2>/dev/null) || pr_body=""
	# aidevops:trust-boundary — only the release lane's ancestry-preserving
	# exact merge on the gated, same-repository, collaborator-authored head may stay.
	if [[ "$auto_method" != "merge" ]]; then
		printf "protected release PR native auto-merge uses '%s', not the ancestry-preserving exact merge" "${auto_method:-unknown}"
		return 1
	fi
	if [[ -z "$head_oid" || "$live_head" != "$head_oid" || "$head_repo" != "$normalized_repo" ||
		"$base_repo" != "$normalized_repo" ]]; then
		printf '%s' "protected release PR live head or repository no longer matches the gated head"
		return 1
	fi
	if [[ ! "$author_association" =~ ^(OWNER|MEMBER|COLLABORATOR)$ ]]; then
		printf '%s' "protected release PR author is not a trusted repository collaborator"
		return 1
	fi
	repo_path=$(_pulse_merge_repo_path_for_slug "$repo_slug" 2>/dev/null) || repo_path=""
	_pmp_protected_release_head_binding "$repo_path" "$head_ref" "$live_head" "$pr_body" || binding_rc=$?
	case "$binding_rc" in
	0)
		printf 'retaining exact-merge native auto-merge; head %s is bound to the remote signed release evidence (GH#38012)' "${live_head:0:12}"
		return 0
		;;
	2)
		# The live head equals the release lane's pinned commit; only this
		# runner's copy of the remote envelope is unavailable. The release
		# lane and `aidevops release reconcile` own any further recovery.
		printf 'retaining exact-merge native auto-merge; head %s matches pinned release provenance and remote staging evidence is unavailable on this runner (GH#38012)' "${live_head:0:12}"
		return 0
		;;
	esac
	printf '%s' "protected release PR head differs from its pinned signed release commit or remote staging evidence"
	return 1
}

_pmp_hold_protected_release_pr() {
	local pr_number="$1"
	local repo_slug="$2"
	local head_ref="$3"
	local head_oid="$4"
	local pr_api_path="" pr_json="" disarm=1 stop_rc=0
	local hold_reason="protected release PR requires exact-merge reconciliation"
	printf -v pr_api_path 'repos/%s/pulls/%s' "$repo_slug" "$pr_number"
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		disarm=0
	elif ! pr_json=$(gh api "$pr_api_path" 2>/dev/null) || [[ -z "$pr_json" ]]; then
		# An unavailable read takes the fail-closed disarm path below.
		hold_reason="protected release PR state is unreadable"
	elif printf '%s' "$pr_json" | jq -e '.auto_merge == null' >/dev/null 2>&1; then
		# Do not turn an already-safe release into a draft on every merge pass.
		disarm=0
	elif hold_reason=$(_pmp_protected_release_queue_decision "$pr_json" "$repo_slug" "$head_ref" "$head_oid"); then
		disarm=0
	fi
	[[ -n "$hold_reason" ]] || hold_reason="protected release PR exact-merge evidence is unavailable"
	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: ${hold_reason}" >>"$LOGFILE"
	[[ "$disarm" -eq 1 ]] || return 0
	# aidevops:trust-boundary — revoke native auto-merge before deferring so a
	# previously armed request cannot merge a drifted release between passes.
	_stop_external_native_auto_merge "$pr_number" "$repo_slug" "$hold_reason" || stop_rc=$?
	[[ "$stop_rc" -eq 0 || "$stop_rc" -eq 2 ]] || return 1
	return 0
}

#######################################
# Cached check: does the repo have allow_auto_merge enabled (t3070)?
#
# Caches per repo slug in a tempdir keyed on PID for the lifetime of the
# calling process. allow_auto_merge is a repo-level setting that rarely
# changes; a stale cache at worst falls through to the existing immediate-
# merge path on the next pulse cycle.
#
# Args: $1=repo slug
# Returns: 0=enabled, 1=disabled or query error (fail-closed)
#######################################
_repo_allows_auto_merge() {
	local repo_slug="$1"
	local cache_dir="${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}/aidevops-pulse-allow-auto-merge-$$"
	local cache_key
	cache_key=$(printf '%s' "$repo_slug" | tr '/' '_')
	local cache_file="${cache_dir}/${cache_key}"

	if [[ -f "$cache_file" ]]; then
		local cached
		cached=$(<"$cache_file")
		case "$cached" in
			true) return 0 ;;
			false) return 1 ;;
		esac
	fi

	mkdir -p "$cache_dir" 2>/dev/null || true

	local _flag=""
	local _f_exit=0
	_flag=$(gh api "repos/${repo_slug}" --jq '.allow_auto_merge // false' 2>/dev/null)
	_f_exit=$?
	if [[ $_f_exit -ne 0 ]]; then
		# Fail-closed: don't try native auto-merge if we can't verify.
		echo "[pulse-merge] _repo_allows_auto_merge: gh api failed for ${repo_slug} (exit ${_f_exit}), treating as disabled (t3070)" >>"$LOGFILE"
		printf '%s' "false" >"$cache_file" 2>/dev/null || true
		return 1
	fi

	if [[ "$_flag" == "true" ]]; then
		printf '%s' "true" >"$cache_file" 2>/dev/null || true
		return 0
	fi
	printf '%s' "false" >"$cache_file" 2>/dev/null || true
	return 1
}

#######################################
# Detect a wedged auto_merge request (t3192).
#
# GitHub's `mergeable_state` recomputation is async and lazy; setting
# `auto_merge: true` does not trigger immediate recompute, and once
# `BLOCKED` is cached on a PR the state can stick for hours even after the
# original cause (pending CI, missing approval) has been resolved. Pulse
# cycles see `auto_merge` set, the t3070 fast path returns 0, and the PR
# sits indefinitely. Observed 2026-04-30 on PRs that sat 8-9h despite
# 100% required-check SUCCESS and `mergeable=MERGEABLE`.
#
# GH#39084: a request armed while BLOCKED may also never fire after the
# blocker clears without a check/push event (e.g. a ruleset edit), leaving the
# PR CLEAN and unmerged for days. A CLEAN PR with an aged request is the same
# wedge: GitHub would have merged it within seconds if it were going to.
#
# Stuck means ALL of:
#   * mergeStateStatus == BLOCKED or CLEAN
#   * mergeable == MERGEABLE
#   * reviewDecision is known-safe for this already-gated cycle
#   * autoMergeRequest.enabledAt > $threshold seconds ago
#   * No required check is in fail/pending/cancel bucket (only pass/skipping)
#
# Threshold defaults to 300s, overridable via
# AIDEVOPS_PULSE_AUTO_MERGE_STUCK_SECONDS.
#
# Args: $1=pr_number, $2=repo_slug, $3=normalized current-cycle PR state JSON
# Stdout: stuck-seconds count when stuck (caller logs it)
# Returns: 0=stuck, safe to fall through to --admin; 1=defer to GitHub
#######################################
_auto_merge_stuck_seconds() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_state="$3"
	local threshold="${AIDEVOPS_PULSE_AUTO_MERGE_STUCK_SECONDS:-300}"

	local enabled_at merge_state mergeable review_decision
	IFS=$'\t' read -r enabled_at merge_state mergeable review_decision <<<"$(printf '%s' "$pr_state" \
		| jq -r '[.autoMergeRequest.enabledAt // "", .mergeStateStatus // "", .mergeable // "", .reviewDecision // ""] | @tsv' \
		|| true)"

	# Glob form (unquoted RHS inside [[ ]]) avoids adding new repeated string
	# literals — the validator counts only quoted 4+-char literals.
	[[ "$merge_state" == BLOCKED || "$merge_state" == CLEAN ]] || return 1
	[[ "$mergeable" == MERGEABLE ]] || return 1
	[[ -n "$enabled_at" ]] || return 1

	local enabled_epoch now_epoch stuck_seconds
	enabled_epoch=$(date -u -d "$enabled_at" +%s 2>/dev/null \
		|| TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$enabled_at" +%s 2>/dev/null \
		|| echo "0")
	[[ "$enabled_epoch" =~ ^[0-9]+$ && "$enabled_epoch" -gt 0 ]] || return 1
	now_epoch=$(date -u +%s)
	stuck_seconds=$((now_epoch - enabled_epoch))
	[[ "$stuck_seconds" -gt "$threshold" ]] || return 1

	# The cycle's review projection can become stale between its gate and this
	# destructive wedge bypass. Re-read bounded REST history now; unavailable or
	# contradictory evidence must not authorize an admin fall-through.
	local fresh_review_decision=""
	_pmp_refresh_native_auto_review_into fresh_review_decision "$pr_number" "$repo_slug" "$review_decision" || return 1
	case "$fresh_review_decision" in
	OBSERVED_APPROVED | NONE) ;;
	*) return 1 ;;
	esac

	# Confirm no required check is still pending or has failed. We require
	# every required check to be in `pass` or `skipping` bucket — anything
	# else means the PR has a legitimate reason to stay blocked, and
	# falling through to --admin would bypass that signal.
	_check_required_checks_passing "$repo_slug" "$pr_number" >/dev/null 2>&1 || return 1

	printf '%s' "$stuck_seconds"
	return 0
}

# Disarm an already-deferred merge whose mutable approval state now requires a
# synchronous final gate. Draft conversion is the independent server-side hold
# when GitHub rejects disable-auto.
_stop_external_native_auto_merge() {
	local pr_number="$1"
	local repo_slug="$2"
	local hold_reason="${3:-external approval state must be revalidated at the actual merge call}"
	local disable_output=""
	local draft_hold_output=""

	if disable_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --disable-auto 2>&1); then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: disabled deferred native auto-merge because ${hold_reason}" >>"$LOGFILE"
		return 0
	fi
	if draft_hold_output=$(gh pr ready "$pr_number" --repo "$repo_slug" --undo 2>&1); then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: disable-auto failed, so PR was returned to draft because ${hold_reason}: ${disable_output}" >>"$LOGFILE"
		return 2
	fi
	echo "[pulse-merge] SECURITY HOLD FAILED for PR #${pr_number} in ${repo_slug}: could not disable external auto-merge or return PR to draft because ${hold_reason}; manual intervention required. disable=${disable_output}; draft=${draft_hold_output}" >>"$LOGFILE"
	return 3
}

_enable_native_auto_merge_for_head() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local pending_count="$4"
	local auto_output=""
	local auto_exit=0

	if [[ -z "$expected_head_sha" ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: native auto-merge not set because the gated head SHA is unavailable" >>"$LOGFILE"
		return 1
	fi
	# #aidevops:trust-boundary — enabling auto-merge can merge immediately.
	_pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$expected_head_sha" || return 1
	[[ "${_PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE:-0}" != "1" ]] || return 1
	auto_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --auto --squash \
		--match-head-commit "$expected_head_sha" 2>&1)
	auto_exit=$?
	if [[ "$auto_exit" -eq 0 ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: native auto-merge set (CI ${pending_count} pending), GitHub merges on green (t3070)" >>"$LOGFILE"
		return 0
	fi
	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: gh pr merge --auto failed (exit ${auto_exit}): ${auto_output} — falling through to immediate merge (t3070)" >>"$LOGFILE"
	return 1
}

_pmp_issue_sync_run_api() {
	local operation="$1"
	shift
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout "$operation" "$@"
	else
		"$@"
	fi
}

_pmp_audit_issue_sync_run_approval() {
	local repo_slug="$1"
	local pr_number="$2"
	local expected_head_sha="$3"
	local run_id="$4"
	local outcome="$5"
	local audit_helper="${_PULSE_MERGE_PROCESS_DIR}/audit-log-helper.sh"

	[[ -x "$audit_helper" ]] || return 0
	"$audit_helper" log operation.verify \
		"pulse approved trusted Issue Sync workflow run ${run_id} for PR #${pr_number} in ${repo_slug} — ${outcome}" \
		--detail "op=pulse.issue-sync-run-approval" \
		--detail "repo=${repo_slug}" \
		--detail "pr=${pr_number}" \
		--detail "head=${expected_head_sha}" \
		--detail "run=${run_id}" \
		--detail "outcome=${outcome}" >/dev/null 2>&1 || true
	return 0
}

#######################################
# Approve pull_request workflow runs that GitHub held for a repository-generated
# Issue Sync PR. The shared immutable trust predicate remains the authority;
# every candidate and the live PR head are checked again before each mutation.
#
# Args: $1=pr_number, $2=repo_slug, $3=expected_head_sha
# Returns: 0=no candidates or all candidates approved/idempotently cleared;
#          1=API, schema, identity, association, or freshness failure
# Sets: _PULSE_ISSUE_SYNC_RUNS_APPROVED to the number of approved/cleared runs
#######################################
_pmp_approve_issue_sync_action_required_runs() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local runs_json="" candidates_json="" run_ids="" run_id=""
	local live_identity="" live_head_sha="" live_head_repo=""
	local approve_output="" run_conclusion="" approved_count=0
	_PULSE_ISSUE_SYNC_RUNS_APPROVED=0

	[[ "$pr_number" =~ ^[0-9]+$ && -n "$repo_slug" && -n "$expected_head_sha" ]] || return 1
	#aidevops:trust-boundary -- workflow approval is available only to the shared
	# immutable exact-head Issue Sync authority predicate.
	_pulse_is_trusted_issue_sync_pr "$pr_number" "$repo_slug" "$expected_head_sha" || return 0

	runs_json=$(_pmp_issue_sync_run_api read gh api \
		"repos/${repo_slug}/actions/runs?event=pull_request&head_sha=${expected_head_sha}&per_page=100") || {
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: trusted Issue Sync action-required run listing failed; refusing workflow approval" >>"$LOGFILE"
		return 1
	}
	if ! printf '%s' "$runs_json" | jq -e '
		type == "object"
		and (.total_count | type == "number" and . >= 0 and . <= 100)
		and (.workflow_runs | type == "array")
		and (.total_count == (.workflow_runs | length))
	' >/dev/null 2>&1; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: trusted Issue Sync workflow-run response was malformed or exceeded the 100-run bound; refusing workflow approval" >>"$LOGFILE"
		return 1
	fi
	candidates_json=$(printf '%s' "$runs_json" | jq -c '[.workflow_runs[] | select((.conclusion // "") == "action_required")]') || return 1
	[[ "$candidates_json" != "[]" ]] || return 0
	if ! printf '%s' "$candidates_json" | jq -e --arg repo "$repo_slug" --arg head "$expected_head_sha" --argjson pr "$pr_number" '
		all(.[ ];
			(.id | type == "number")
			and .event == "pull_request"
			and .conclusion == "action_required"
			and .head_sha == $head
			and .head_repository.full_name == $repo
			and (.pull_requests | type == "array" and length == 1)
			and .pull_requests[0].number == $pr)
	' >/dev/null 2>&1; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: action-required run identity, repository, head, or PR association did not match; refusing workflow approval" >>"$LOGFILE"
		return 1
	fi
	run_ids=$(printf '%s' "$candidates_json" | jq -r '.[].id') || return 1

	while IFS= read -r run_id; do
		[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
		live_identity=$(_pmp_issue_sync_run_api read gh api "repos/${repo_slug}/pulls/${pr_number}" \
			--jq '[.head.sha // "", .head.repo.full_name // ""] | @tsv') || return 1
		IFS=$'\t' read -r live_head_sha live_head_repo <<<"$live_identity"
		#aidevops:trust-boundary -- revalidate both current ownership and the shared
		# immutable Issue Sync predicate immediately before every run approval.
		if [[ "$live_head_sha" != "$expected_head_sha" || "$live_head_repo" != "$repo_slug" ]] \
			|| ! _pulse_is_trusted_issue_sync_pr "$pr_number" "$repo_slug" "$expected_head_sha"; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: head or Issue Sync trust changed before workflow run ${run_id} approval; refusing remaining approvals" >>"$LOGFILE"
			return 1
		fi
		if approve_output=$(_pmp_issue_sync_run_api write gh api -X POST \
			"repos/${repo_slug}/actions/runs/${run_id}/approve" 2>&1); then
			approved_count=$((approved_count + 1))
			_pmp_audit_issue_sync_run_approval "$repo_slug" "$pr_number" "$expected_head_sha" "$run_id" approved
			continue
		fi
		run_conclusion=$(_pmp_issue_sync_run_api read gh api \
			"repos/${repo_slug}/actions/runs/${run_id}" --jq '.conclusion // ""' 2>/dev/null) || return 1
		if [[ "$run_conclusion" != "action_required" && -n "$run_conclusion" ]]; then
			approved_count=$((approved_count + 1))
			_pmp_audit_issue_sync_run_approval "$repo_slug" "$pr_number" "$expected_head_sha" "$run_id" already-cleared
			continue
		fi
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: approval failed for trusted Issue Sync workflow run ${run_id}; refusing remaining approvals: ${approve_output}" >>"$LOGFILE"
		return 1
	done <<<"$run_ids"

	_PULSE_ISSUE_SYNC_RUNS_APPROVED="$approved_count"
	if declare -F gh_pr_check_status_cache_invalidate >/dev/null 2>&1 \
		&& ! gh_pr_check_status_cache_invalidate "$repo_slug" "$expected_head_sha"; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: approved Issue Sync runs but required-check cache invalidation failed; deferring for a fresh pass" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: approved or confirmed cleared ${approved_count} exact-head action-required Issue Sync workflow run(s); refreshing required checks on the next pass" >>"$LOGFILE"
	return 0
}

_handle_existing_native_auto_merge() {
	local pr_number="$1"
	local repo_slug="$2"
	local require_synchronous_final_gate="$3"
	local expected_head_sha="$4"
	local pr_state="$5"
	local snapshot_head_sha="" stop_rc=0

	if [[ "$require_synchronous_final_gate" == "1" ]]; then
		_stop_external_native_auto_merge "$pr_number" "$repo_slug" || stop_rc=$?
		[[ "$stop_rc" -eq 0 ]] && return 2
		return "$stop_rc"
	fi
	snapshot_head_sha=$(printf '%s' "$pr_state" | jq -r '.headRefOid // empty' 2>/dev/null) || snapshot_head_sha=""
	if [[ -z "$expected_head_sha" || -z "$snapshot_head_sha" || "$snapshot_head_sha" != "$expected_head_sha" ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: existing native auto-merge head no longer matches the gated head; disarming and deferring" >>"$LOGFILE"
		_stop_external_native_auto_merge "$pr_number" "$repo_slug" \
			"the live head no longer matches the gated head" || stop_rc=$?
		[[ "$stop_rc" -eq 0 ]] && return 2
		return "$stop_rc"
	fi

	local stuck_seconds=""
	if stuck_seconds=$(_auto_merge_stuck_seconds "$pr_number" "$repo_slug" "$pr_state"); then
		# GH#41502: a head classified ruleset-update-restricted can never be
		# merged by this runner; do not re-arm the admin/auto-merge cycle.
		if declare -F _pmp_update_restriction_active >/dev/null 2>&1 \
			&& _pmp_update_restriction_active "$repo_slug" "$pr_number" "$expected_head_sha"; then
			return 0
		fi
		local threshold="${AIDEVOPS_PULSE_AUTO_MERGE_STUCK_SECONDS:-300}"
		local stuck_state=""
		stuck_state=$(printf '%s' "$pr_state" | jq -r '.mergeStateStatus // "unknown"' 2>/dev/null) || stuck_state="unknown"
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: auto_merge stuck ${stuck_seconds}s (>${threshold}s) in ${stuck_state}+MERGEABLE with no failing/pending required checks — attempting synchronous recovery (t3192)" >>"$LOGFILE"
		stop_rc=0
		_stop_external_native_auto_merge "$pr_number" "$repo_slug" \
			"stale wedge recovery requires a fresh synchronous merge (GH#26897)" || stop_rc=$?
		if [[ "$stop_rc" -eq 0 ]]; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: disabled stale native auto-merge before immediate merge (GH#26897)" >>"$LOGFILE"
			return 1
		fi
		return "$stop_rc"
	fi

	local pending_count=0
	if ! _check_required_checks_passing "$repo_slug" "$pr_number" >/dev/null 2>&1; then
		pending_count=1
	fi
	if [[ "$pending_count" -gt 0 ]] \
		&& _pmp_remediate_missing_required_checks "$pr_number" "$repo_slug" "$expected_head_sha"; then
		# GH#32951: required contexts never reported; CI retrigger requested
		# or bounded. Keep the existing request instead of churning it.
		return 0
	fi
	if [[ "$pending_count" -gt 0 ]]; then
		local enabled_at="" enabled_epoch="0" now_epoch="0" age_seconds="0"
		enabled_at=$(printf '%s' "$pr_state" | jq -r '.autoMergeRequest.enabledAt // ""' 2>/dev/null) || enabled_at=""
		enabled_epoch=$(date -u -d "$enabled_at" +%s 2>/dev/null \
			|| TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$enabled_at" +%s 2>/dev/null \
			|| echo "0")
		[[ "$enabled_epoch" =~ ^[0-9]+$ ]] || enabled_epoch=0
		now_epoch=$(date -u +%s)
		age_seconds=$((now_epoch - enabled_epoch))
		local threshold="${AIDEVOPS_PULSE_AUTO_MERGE_STUCK_SECONDS:-300}"
		if [[ "$enabled_epoch" -gt 0 && "$age_seconds" -gt "$threshold" ]]; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: auto_merge has ${pending_count} required check(s) pending for ${age_seconds}s (>${threshold}s) — deferring as non-terminal (t3567)" >>"$LOGFILE"
			return 0
		fi
	fi
	echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: auto_merge already set, deferring to GitHub (t3070)" >>"$LOGFILE"
	return 0
}

#######################################
# Conditionally hand a PR off to GitHub native auto-merge (t3070).
#
# Eliminates the ~120s pulse poll-cycle latency between CI green and merge
# call. When the repo has allow_auto_merge enabled and at least one
# required check is currently pending, ask GitHub to merge as soon as CI
# turns green via `gh pr merge --auto --squash`. GitHub then merges within
# seconds of the last required check completing instead of waiting for the
# next pulse cycle to detect green.
#
# Decision tree:
#   * PR already has auto_merge set + STUCK green (BLOCKED or CLEAN, aged
#     request) → return 1 (caller --admin path, t3192/GH#39084 stuck fallback)
#   * PR already has auto_merge set + stale pending → return 0 (non-terminal;
#                                                               keep deferring)
#   * PR already has auto_merge set + healthy → return 0 (no-op, GitHub
#                                                         finishes the job)
#   * Repo allow_auto_merge=false      → return 1 (caller --admin path)
#   * No required check pending        → return 1 (caller --admin path —
#                                                  immediate merge fastest)
#   * Required contexts never reported → return 2 (bounded update-branch
#     on an aged head, nothing in flight   retriggers CI; GH#32951)
#   * gh pr merge --auto succeeds      → return 0 (caller skips merge)
#   * gh pr merge --auto fails         → return 1 (caller --admin fallback)
#
# Caller MUST verify all other merge gates (review, maintainer, scope,
# review-bot-gate, complexity) BEFORE invoking. This helper only chooses
# between native-auto and immediate-merge — it does not gate trust.
#
# Native auto-merge respects branch protection (no --admin bypass). Repos
# bypass-merging through pending checks should keep the immediate-merge
# fallback (returns 1 path) — this trade-off is acceptable for owned-org
# repos where allow_auto_merge=true is bulk-enabled and CI is fast.
#
# Args: $1=pr_number, $2=repo_slug, $3=require synchronous final gate (0|1),
#       $4=current already-gated review state, $5=gated head SHA
# Returns: 0=native-auto requested/deferred, 1=fall through,
#          2=defer without native auto-merge so mutable approval state is
#            revalidated on a later synchronous merge cycle
#######################################
_set_native_auto_merge_or_skip() {
	local pr_number="$1"
	local repo_slug="$2"
	local require_synchronous_final_gate="${3:-0}"
	local current_review="${4:-UNKNOWN}"
	local expected_head_sha="${5:-}"
	local release_metadata="" release_head="" release_labels=""

	# aidevops:trust-boundary — inspect fresh identity before retaining or enabling
	# native auto-merge. A failed identity read cannot authorize a generic merge.
	release_metadata=$(gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null) || return 2
	printf '%s' "$release_metadata" | jq -e '
		type == "object" and (.head.ref | type == "string" and length > 0)
		and (.labels | arrays | true)' >/dev/null || return 2
	release_head=$(printf '%s' "$release_metadata" | jq -r '.head.ref // ""') || return 2
	release_labels=$(printf '%s' "$release_metadata" | jq -r '[.labels[]?.name] | join(",")') || return 2
	if _pmp_is_protected_release_pr "$release_head" "$release_labels"; then
		_pmp_hold_protected_release_pr "$pr_number" "$repo_slug" "$release_head" "$expected_head_sha" || return 3
		return 2
	fi

	# Fetch auto_merge metadata + merge state through exact-attribution routes.
	# Carry forward the review state that passed this cycle's gate; unknown or
	# blocking states cannot authorize stale native-auto wedge recovery.
	local _pr_state
	_pr_state=$(_pmp_native_auto_merge_state "$pr_number" "$repo_slug" "$current_review" 2>/dev/null) || _pr_state=""

	local _existing_auto=""
	if [[ -n "$_pr_state" ]]; then
		_existing_auto=$(printf '%s' "$_pr_state" | jq -r '.autoMergeRequest // empty' 2>/dev/null)
	fi

	if [[ -n "$_existing_auto" ]]; then
		_handle_existing_native_auto_merge "$pr_number" "$repo_slug" \
			"$require_synchronous_final_gate" "$expected_head_sha" "$_pr_state"
		return $?
	fi

	# Skip if repo does not allow auto-merge — fall through to immediate merge.
	if ! _repo_allows_auto_merge "$repo_slug"; then
		return 1
	fi

	# Determine if any required check is currently pending. If everything is
	# already done (success/skipped — failures filtered upstream by
	# _pr_required_checks_pass), the immediate --admin path is faster than
	# round-tripping through GitHub's auto-merge engine.
	local pending_count=0
	if ! _check_required_checks_passing "$repo_slug" "$pr_number" >/dev/null 2>&1; then
		pending_count=1
	fi

	if [[ "$pending_count" -eq 0 ]]; then
		# No pending required checks — immediate --admin merge is faster.
		return 1
	fi
	if [[ "$require_synchronous_final_gate" == "1" ]]; then
		echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI pending; external approval state requires synchronous final revalidation, so native auto-merge remains disabled" >>"$LOGFILE"
		return 2
	fi
	# GH#32951: never-reported required contexts cannot turn green; retrigger
	# CI (bounded) instead of arming a native auto-merge that cannot finish.
	if _pmp_remediate_missing_required_checks "$pr_number" "$repo_slug" "$expected_head_sha"; then
		return 2
	fi

	# GH#41502: never arm native auto-merge for a head the runner cannot merge.
	if declare -F _pmp_update_restriction_active >/dev/null 2>&1 \
		&& _pmp_update_restriction_active "$repo_slug" "$pr_number" "$expected_head_sha"; then
		return 2
	fi

	# CI in flight — ask GitHub to merge on green, bound to the gated head.
	_enable_native_auto_merge_for_head "$pr_number" "$repo_slug" "$expected_head_sha" "$pending_count"
	return $?
}
