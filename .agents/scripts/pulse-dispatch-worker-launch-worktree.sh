#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree pre-creation, reuse, seed-base resolution and failure reporting.
# Sourced by pulse-dispatch-worker-launch.sh; uses LOGFILE, SCRIPT_DIR and the
# _dlw_pre_runtime_failure/_ds_record helpers from the caller.
# Function bodies remain unchanged from the launch orchestrator (GH#28839, GH#41514).

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_DISPATCH_WORKER_LAUNCH_WORKTREE_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_WORKER_LAUNCH_WORKTREE_LOADED=1

#######################################
# Pre-create a worker worktree so the worker can start coding immediately
# instead of spending 5-8 tool calls on worktree setup. Populates module-level
# worktree and optional continuation-transfer globals:
#   _DLW_WORKTREE_PATH    — absolute path on success, empty on failure
#   _DLW_WORKTREE_BRANCH  — branch name on success, empty on failure
#   _DLW_WORKTREE_REUSED  — 1 when an existing issue worktree was reused, else 0
#   _DLW_WORKTREE_TRANSFER_MODE and _DLW_WORKTREE_EXPECTED_OWNER_* — exact
#       registry owner snapshot for an explicitly validated continuation
# All are reset on entry so the orchestrator always sees the fresh state.
#
# Issue-linked branch naming (GH#19042):
#   Branch format: feature/auto-YYYYMMDD-HHMMSS-gh<issue_number>
#   The -gh<N> suffix enables cleanup traceability (pulse-cleanup.sh
#   regex gh[-]?([0-9]+)), dedup branch scanning, and worktree reuse.
#   Previously branches were timestamp-only (feature/auto-YYYYMMDD-HHMMSS)
#   making orphaned worktrees untraceable — 57 accumulated in 24h on one
#   machine (2.2 GB wasted).
#
# Reuse-before-create:
#   Before creating a new worktree, scans existing worktrees for one
#   already linked to this issue (branch contains gh<N>). If found,
#   resets it to latest main and returns it — preventing accumulation
#   of duplicate worktrees when the same issue is dispatched repeatedly.
#
# On failure, the worker falls back to creating its own via
# full-loop-helper.sh.
#
# GH#18671: ANSI stripping — strip CSI sequences from worktree-helper.sh
# output before path extraction to avoid phantom directory suffixes.
#
# Arguments: issue_number, repo_path
#######################################
# t19076 (GH#38818): a cleanup pass killed inside `git worktree remove` leaves
# the tree registered with tracked files deleted from disk. That looked like a
# dirty resume below, so workers inherited a checkout missing lockfiles and
# tooling. When unstaged deletions are the only tracked change, restore them
# from HEAD: no content is lost and untracked files are never touched.
_dlw_restore_missing_tracked_files() {
	local existing_path="$1"
	local tracked_status="" deleted=0 other=0
	tracked_status=$(git -C "$existing_path" status --porcelain --untracked-files=no 2>/dev/null) || return 0
	[[ -n "$tracked_status" ]] || return 0
	deleted=$(grep -c '^ D ' <<<"$tracked_status" || true)
	other=$(grep -vc '^ D ' <<<"$tracked_status" || true)
	[[ "$deleted" =~ ^[0-9]+$ && "$other" =~ ^[0-9]+$ ]] || return 0
	[[ "$deleted" -gt 0 && "$other" -eq 0 ]] || return 0
	if git -C "$existing_path" checkout -- . 2>/dev/null; then
		echo "[dispatch_with_dedup] Restored ${deleted} tracked files missing after an interrupted worktree removal: ${existing_path}" >>"$LOGFILE"
		return 0
	fi
	echo "[dispatch_with_dedup] Could not restore ${deleted} missing tracked files; preserving worktree as found: ${existing_path}" >>"$LOGFILE"
	return 0
}

_dlw_prepare_existing_worktree() {
	local existing_path="$1"
	local repo_path="$2"
	local preserve_owner_state="${3:-0}"
	if [[ "$preserve_owner_state" == "1" ]]; then
		echo "[dispatch_with_dedup] Preserving reused worktree until its expected continuation owner transfers: ${existing_path}" >>"$LOGFILE"
		return 0
	fi

	_dlw_restore_missing_tracked_files "$existing_path"
	local existing_status=""
	# Report untracked files whatever status.showUntrackedFiles says: the reset
	# path below runs `git clean`, and must never reach a tree holding them.
	existing_status=$(git -C "$existing_path" status --porcelain --untracked-files=all 2>/dev/null || true)
	if [[ -n "$existing_status" ]]; then
		# A same-runner retry must resume staged, unstaged, and untracked edits.
		# Resetting here destroyed the only useful copy before GH#27138.
		echo "[dispatch_with_dedup] Preserving dirty existing worktree for same-runner resume: ${existing_path}" >>"$LOGFILE"
		return 0
	fi

	local main_branch=""
	main_branch=$(git -C "$repo_path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||' || true)
	main_branch="${main_branch:-main}"
	# GH#41208: full refname; a local refs/heads/origin/<branch> would win the
	# short name and reset the reused worktree to the stale shadow commit.
	local main_ref="refs/remotes/origin/${main_branch}"
	# Pin one commit for both the ahead check and the reset; a concurrent
	# fetch from another worktree can move the shared tracking ref between them.
	local main_oid="" ahead_count=""
	main_oid=$(git -C "$existing_path" rev-parse --verify --quiet "${main_ref}^{commit}" 2>/dev/null || true)
	if [[ -z "$main_oid" ]]; then
		echo "[dispatch_with_dedup] Preserving existing worktree because ${main_ref} is unresolvable: ${existing_path}" >>"$LOGFILE"
		return 0
	fi
	ahead_count=$(git -C "$existing_path" rev-list --count "${main_oid}..HEAD" 2>/dev/null || true)
	if [[ ! "$ahead_count" =~ ^[0-9]+$ ]]; then
		echo "[dispatch_with_dedup] Preserving existing worktree because ahead state is unverified: ${existing_path}" >>"$LOGFILE"
		return 0
	fi
	if [[ "$ahead_count" -gt 0 ]]; then
		echo "[dispatch_with_dedup] Preserving ahead existing worktree for same-runner resume: ${existing_path} (ahead=${ahead_count})" >>"$LOGFILE"
		return 0
	fi

	# Only clean, verified zero-ahead retries restart from the default branch
	# (or from the trusted seed head, GH#34233).
	git -C "$existing_path" checkout -- . 2>/dev/null || true
	git -C "$existing_path" clean -fd 2>/dev/null || true
	git -C "$existing_path" reset --hard "${_DLW_SEED_OID:-$main_oid}" 2>/dev/null || true
	return 0
}

#######################################
# GH#34233: resolve a trusted seed draft PR for issues labelled seed-pr and
# fetch its exact head so the worker branch can start from it. Unseeded issues
# cost no API call. Sets _DLW_SEED_PR/_DLW_SEED_REF/_DLW_SEED_OID.
# Records a seed_pr_unavailable pre-runtime failure and returns 2 (skip this
# cycle) only when a labelled seed cannot be read or fetched; no seed or a
# rejected seed falls back to the default branch.
#######################################
_dlw_resolve_seed_base() {
	local issue_number="$1" repo_slug="$2"
	_dlw_resolve_seed_base_inner "$@" && return 0
	_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "seed_pr_unavailable" 2
	return $?
}

# Print the worker prompt addition for a resolved seed (nothing otherwise).
_dlw_seed_prompt_note() {
	[[ -n "${_DLW_SEED_PR:-}" ]] || return 0
	printf '\n\nSeed: this worktree starts from seed draft PR #%s (head %s); its companion files are already present. Build on them and open your own PR with full-loop commit-and-pr, which closes the superseded seed. Do not edit, ready or merge the seed PR.' \
		"$_DLW_SEED_PR" "${_DLW_SEED_OID:0:12}"
	return 0
}

_dlw_resolve_seed_base_inner() {
	local issue_number="$1" repo_slug="$2" issue_meta_json="$3" repo_path="$4"
	local seed_row="" seed_rc=0
	_DLW_SEED_PR="" _DLW_SEED_REF="" _DLW_SEED_OID=""
	printf '%s' "$issue_meta_json" | jq -e '[.labels[]?.name] | index("seed-pr") != null' >/dev/null 2>&1 || return 0
	seed_row=$("${SCRIPT_DIR}/seed-pr-helper.sh" find "$issue_number" --repo "$repo_slug" 2>>"$LOGFILE") || seed_rc=$?
	case "$seed_rc" in
	0) ;;
	3 | 4)
		echo "[dispatch_with_dedup] #${issue_number}: no usable seed PR (rc=${seed_rc}); worker starts from the default branch" >>"$LOGFILE"
		return 0
		;;
	*)
		echo "[dispatch_with_dedup] #${issue_number}: seed PR lookup failed (rc=${seed_rc}); skipping this cycle" >>"$LOGFILE"
		return 1
		;;
	esac
	IFS=$'\t' read -r _DLW_SEED_PR _DLW_SEED_REF _DLW_SEED_OID <<<"$seed_row"
	if ! git -C "$repo_path" fetch -q origin "refs/heads/${_DLW_SEED_REF}" 2>/dev/null ||
		! git -C "$repo_path" cat-file -e "${_DLW_SEED_OID}^{commit}" 2>/dev/null; then
		echo "[dispatch_with_dedup] #${issue_number}: seed PR #${_DLW_SEED_PR} head ${_DLW_SEED_OID:0:12} unavailable after fetch; skipping this cycle" >>"$LOGFILE"
		_DLW_SEED_PR="" _DLW_SEED_REF="" _DLW_SEED_OID=""
		return 1
	fi
	echo "[dispatch_with_dedup] #${issue_number}: worker base is seed PR #${_DLW_SEED_PR} head ${_DLW_SEED_OID:0:12}" >>"$LOGFILE"
	return 0
}

_dlw_capture_reused_worktree_owner() {
	local issue_number="$1"
	local worktree_path="$2"
	declare -F check_worktree_owner_snapshot >/dev/null 2>&1 || return 2

	local owner_info=""
	owner_info=$(check_worktree_owner_snapshot "$worktree_path" 2>/dev/null) || return $?
	[[ -n "$owner_info" ]] || return 2

	local owner_pid="" owner_session="" owner_batch="" owner_task="" owner_created_at="" owner_process_start=""
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created_at owner_process_start <<<"$owner_info"
	if [[ ! "$owner_pid" =~ ^[0-9]+$ || -z "$owner_session" ||
		"$owner_task" != "$issue_number" || -z "$owner_created_at" || -z "$owner_process_start" ]]; then
		echo "[dispatch_with_dedup] Rejected incomplete or mismatched registry owner for #${issue_number}; attempting an atomic same-task claim instead: ${worktree_path}" >>"$LOGFILE"
		return 1
	fi

	_DLW_WORKTREE_EXPECTED_OWNER_PID="$owner_pid"
	_DLW_WORKTREE_EXPECTED_OWNER_SESSION="$owner_session"
	_DLW_WORKTREE_EXPECTED_OWNER_BATCH="$owner_batch"
	_DLW_WORKTREE_EXPECTED_OWNER_TASK="$owner_task"
	_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT="$owner_created_at"
	_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START="$owner_process_start"
	_DLW_WORKTREE_TRANSFER_MODE="continuation"
	echo "[dispatch_with_dedup] Captured expected registry owner for #${issue_number} continuation without replacing it: ${worktree_path}" >>"$LOGFILE"
	return 0
}

_dlw_claim_unowned_reused_worktree() {
	local issue_number="$1"
	local worktree_path="$2"
	local branch="$3"
	local session_id="dispatch-precreate-${issue_number}"

	if ! declare -F claim_worktree_ownership >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] Refusing reused worktree without an atomic owner claim for #${issue_number}: ${worktree_path}" >>"$LOGFILE"
		return 1
	fi
	# GH#43068: a transient dispatcher hold; worker-launch.py admits the worker run.
	if ! claim_worktree_ownership "$worktree_path" "$branch" \
		--task "$issue_number" --session "$session_id" --owner-pid "$$" --no-lifecycle-admit 2>/dev/null; then
		echo "[dispatch_with_dedup] Atomic owner claim rejected for reused worktree #${issue_number}: ${worktree_path}" >>"$LOGFILE"
		return 1
	fi
	return 0
}

DLW_LIVE_OWNER_REFUSED_REASON="worktree_live_owner_refused"
# GH#40916: worktree-helper.sh emits this token when the repo's cached default
# branch is gone upstream and no live default could be refreshed.
DLW_BASE_BRANCH_MISSING_REASON="base_branch_missing_on_remote"
# GH#41208: a local ref such as refs/heads/origin/main shadows the remote
# tracking ref on the canonical checkout. Repo-wide, never issue-specific.
DLW_CANONICAL_REF_SHADOWED_REASON="canonical_ref_shadowed"
_DLW_SHADOW_REPORTED_REPOS=""

# GH#33026: identify the live owner that refused a reused-worktree claim.
# An identity-verified live owner is a stable state, not an infrastructure
# fault, so it gets its own reason and an owner-generation key that dispatch
# can hold on. Read-only: never removes, resets or takes over the owner row.
_dlw_capture_live_owner_refusal() {
	local worktree_path="$1"
	declare -F check_worktree_owner_snapshot >/dev/null 2>&1 || return 1
	declare -F _wt_process_start_token_for_pid >/dev/null 2>&1 || return 1

	local owner_info="" owner_pid="" owner_session="" owner_batch="" owner_task="" owner_created_at="" owner_process_start=""
	owner_info=$(check_worktree_owner_snapshot "$worktree_path" 2>/dev/null) || return 1
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created_at owner_process_start <<<"$owner_info"
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ && "$owner_pid" != "$$" ]] || return 1

	local live_start=""
	live_start=$(_wt_process_start_token_for_pid "$owner_pid" 2>/dev/null) || return 1
	# A recorded generation that differs from the live process means PID reuse:
	# that is not a stable live owner, so keep the generic failure path.
	[[ -z "$owner_process_start" || "$owner_process_start" == "$live_start" ]] || return 1

	_DLW_PRECREATE_FAILURE_REASON="$DLW_LIVE_OWNER_REFUSED_REASON"
	_DLW_REFUSING_OWNER_PID="$owner_pid"
	_DLW_REFUSING_OWNER_START="${live_start//[^A-Za-z0-9_.:-]/_}"
	return 0
}

# Classify a failed pre-creation. Only the live-owner refusal is keyed for a
# cross-cycle hold; SQLite and worktree-helper faults stay generic.
_dlw_report_precreate_failure() {
	local issue_number="$1"
	local repo_slug="$2"
	if [[ "${_DLW_PRECREATE_FAILURE_REASON:-}" == worktree_reuse_sealed_generation ]]; then
		_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worktree_reuse_sealed_generation" 2
		return $?
	fi
	# GH#43268: a same-task owner-observed (owner-cgroup) generation whose owner
	# is live, unknown or unsealable defers before launch. It never reaches
	# reserve(), so it is not a worker_launch_failed or circuit-breaker strike.
	if [[ "${_DLW_PRECREATE_FAILURE_REASON:-}" == worktree_reuse_owner_observed_active ]]; then
		_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
		pulse_stats_increment "worktree_reuse_owner_observed_count" 2>/dev/null || true
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worktree_reuse_owner_observed_active" 2
		return $?
	fi
	if [[ "${_DLW_PRECREATE_FAILURE_REASON:-}" == "$DLW_LIVE_OWNER_REFUSED_REASON" ]]; then
		_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
		pulse_stats_increment "worktree_live_owner_refused_count" 2>/dev/null || true
		echo "[dispatch_with_dedup] WORKTREE_LIVE_OWNER_REFUSED issue=#${issue_number} repo=${repo_slug} owner_pid=${_DLW_REFUSING_OWNER_PID} owner_start=${_DLW_REFUSING_OWNER_START} action=hold_until_owner_exits_or_changes worktree=${_DLW_WORKTREE_PATH}" >>"$LOGFILE"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "$DLW_LIVE_OWNER_REFUSED_REASON" 2
		return $?
	fi
	# GH#40916: the repo's cached default branch was deleted upstream and no live
	# default could be refreshed. Every candidate in the repo fails the same way.
	if [[ -n "${DLW_BASE_BRANCH_MISSING_REASON:-}" && "${_DLW_PRECREATE_FAILURE_REASON:-}" == "$DLW_BASE_BRANCH_MISSING_REASON" ]]; then
		_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
		pulse_stats_increment "worktree_base_branch_missing_count" 2>/dev/null || true
		echo "[dispatch_with_dedup] BASE_BRANCH_MISSING_ON_REMOTE issue=#${issue_number} repo=${repo_slug} action=repair_canonical_default (canonical-recovery-helper.sh follow-default)" >>"$LOGFILE"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "$DLW_BASE_BRANCH_MISSING_REASON" 2
		return $?
	fi
	# GH#41208: shadowing local refs break every candidate in the repo. Log the
	# repair action once per repo per process (pulse cycle), not per issue.
	if [[ -n "${DLW_CANONICAL_REF_SHADOWED_REASON:-}" && "${_DLW_PRECREATE_FAILURE_REASON:-}" == "$DLW_CANONICAL_REF_SHADOWED_REASON" ]]; then
		_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
		pulse_stats_increment "canonical_ref_shadowed_count" 2>/dev/null || true
		if [[ " ${_DLW_SHADOW_REPORTED_REPOS:-} " != *" ${repo_slug} "* ]]; then
			_DLW_SHADOW_REPORTED_REPOS="${_DLW_SHADOW_REPORTED_REPOS:-} ${repo_slug}"
			echo "[dispatch_with_dedup] CANONICAL_REF_SHADOWED issue=#${issue_number} repo=${repo_slug} scope=repo action=repair_canonical_refs (canonical-recovery-helper.sh remove-shadow-refs --repo PATH --issue N --confirm REMOVE_SHADOWING_REFS)" >>"$LOGFILE"
		fi
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "$DLW_CANONICAL_REF_SHADOWED_REASON" 2
		return $?
	fi
	pulse_stats_increment "worktree_precreation_failed_count" 2>/dev/null || true
	# GH#41374: the same failure repeating for one issue is escalated, not re-queued silently.
	_dlw_precreate_streak_record "$issue_number" "$repo_slug" "${_DLW_PRECREATE_FAILURE_REASON:-}"
	if [[ "${_DLW_PRECREATE_STREAK_COUNT:-0}" -ge "$DLW_PRECREATE_STREAK_THRESHOLD" ]]; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worktree_precreation_repeated" 2
		return $?
	fi
	echo "[dispatch_with_dedup] Skipping #${issue_number} — pre-creation failed; will retry next cycle" >>"$LOGFILE"
	_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worktree_precreation_failed" 2
	return $?
}

# GH#41374: consecutive same-reason pre-creation failures per issue. Each retry
# costs a dispatch claim and a slot, so a loop that repeats unchanged is surfaced
# once, with its reason and recovery steps, and from then on reported under its own
# reason. The streak is a private hint: unreadable state counts as a first failure.
DLW_PRECREATE_STREAK_THRESHOLD="${AIDEVOPS_DISPATCH_PRECREATE_STREAK_THRESHOLD:-3}"
[[ "$DLW_PRECREATE_STREAK_THRESHOLD" =~ ^[1-9][0-9]*$ ]] || DLW_PRECREATE_STREAK_THRESHOLD=3
DLW_PRECREATE_STREAK_WINDOW_SECONDS=21600
_DLW_PRECREATE_STREAK_COUNT=0

_dlw_precreate_streak_file() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[1-9][0-9]*$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s\n' "${AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR:-${HOME}/.aidevops/logs/dispatch-precreate-streak}" "${repo%%/*}" "${repo##*/}-${issue}"
	return 0
}

# Args: issue, repo slug, failure reason. Sets _DLW_PRECREATE_STREAK_COUNT.
_dlw_precreate_streak_record() {
	local issue="$1" repo="$2" reason="$3"
	local file="" tmp="" prev_reason="" prev_count="" prev_stamp="" now="" count=1
	_DLW_PRECREATE_STREAK_COUNT=0
	file=$(_dlw_precreate_streak_file "$issue" "$repo") || return 0
	[[ "$reason" =~ ^[A-Za-z0-9_.:-]+$ ]] || reason="unspecified"
	now=$(date +%s)
	if [[ -f "$file" && ! -L "$file" ]]; then
		IFS='|' read -r prev_reason prev_count prev_stamp <"$file" || true
		if [[ "$prev_reason" == "$reason" && "$prev_count" =~ ^[0-9]+$ && "$prev_stamp" =~ ^[0-9]+$ ]] &&
			((now >= prev_stamp && now - prev_stamp < DLW_PRECREATE_STREAK_WINDOW_SECONDS)); then
			count=$((prev_count + 1))
		fi
	fi
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp=$(mktemp "${file}.XXXXXX") || return 0
	if printf '%s|%s|%s\n' "$reason" "$count" "$now" >"$tmp" && mv -f "$tmp" "$file"; then
		_DLW_PRECREATE_STREAK_COUNT="$count"
	else
		rm -f "$tmp"
		return 0
	fi
	if [[ "$count" -eq "$DLW_PRECREATE_STREAK_THRESHOLD" ]]; then
		pulse_stats_increment "worktree_precreation_repeated_count" 2>/dev/null || true
		echo "[dispatch_with_dedup] WORKTREE_PRECREATION_REPEATED issue=#${issue} repo=${repo} reason=${reason} attempts=${count} action=operator_review (inspect: git -C <repo> worktree list; worker-registry.py cleanup converges interrupted .lifecycle-retire-* containers)" >>"$LOGFILE"
	fi
	return 0
}

# Args: issue, repo slug. Called once a worktree is ready for the issue.
_dlw_precreate_streak_reset() {
	local issue="$1" repo="$2" file=""
	file=$(_dlw_precreate_streak_file "$issue" "$repo") || return 0
	rm -f "$file" 2>/dev/null || true
	return 0
}

_dlw_reset_precreated_worktree_state() {
	_DLW_WORKTREE_PATH=""
	_DLW_WORKTREE_BRANCH=""
	_DLW_WORKTREE_REUSED=0
	_DLW_MANAGED_WORKTREE=0
	_DLW_WORKTREE_GENERATION=""
	_DLW_PRECREATE_FAILURE_REASON=""
	_DLW_REFUSING_OWNER_PID=""
	_DLW_REFUSING_OWNER_START=""
	_DLW_WORKTREE_TRANSFER_MODE=""
	_DLW_WORKTREE_EXPECTED_OWNER_PID=""
	_DLW_WORKTREE_EXPECTED_OWNER_SESSION=""
	_DLW_WORKTREE_EXPECTED_OWNER_BATCH=""
	_DLW_WORKTREE_EXPECTED_OWNER_TASK=""
	_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT=""
	_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START=""
	return 0
}

# GH#43097: `ready` is read-only, so an exited owner whose launch record still
# says running fails its quiescence check on every cycle. Refresh the
# recorded-identity process evidence once (as GH#42955 does for `match`), then
# re-check. Only reconcile-processes records completion; launches still unknown
# afterwards remain refused.
# Args: worktree path.
_dlw_managed_worktree_ready() {
	local worktree_path="$1"
	local helper="${SCRIPT_DIR}/worktree-managed-lifetime.py"
	WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$helper" ready "$worktree_path" >/dev/null 2>&1 && return 0
	WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$helper" reconcile-processes "$worktree_path" >/dev/null 2>&1 || true
	WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$helper" ready "$worktree_path" >/dev/null || return 1
	return 0
}

_dlw_resume_existing_worktree() {
	local issue_number="$1" repo_path="$2" worktree_path="$3" branch="$4"
	_DLW_WORKTREE_PATH="$worktree_path"
	_DLW_WORKTREE_BRANCH="$branch"
	_DLW_WORKTREE_REUSED=1
	local managed_status=0 managed_record=""
	managed_record=$(WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "${SCRIPT_DIR}/worktree-managed-lifetime.py" status "$worktree_path" 2>/dev/null) || managed_status=$?
	if [[ "$managed_status" -eq 0 ]]; then
		# GH#43268: reserve() admits only Pulse generations. Refuse an
		# owner-observed one here, as a deferral, instead of failing the launch.
		if ! jq -e '.manager == "pulse"' <<<"$managed_record" >/dev/null 2>&1; then
			_DLW_PRECREATE_FAILURE_REASON="worktree_reuse_owner_observed_active"
			echo "[dispatch_with_dedup] Refusing reused worktree whose managed generation is not Pulse-admitted for #${issue_number}: ${worktree_path}" >>"$LOGFILE"
			return 1
		fi
		# An enrolled generation must never silently switch to unmanaged launch.
		[[ "$(_dlw_select_worker_backend)" == "$_DLW_SYSTEMD_BACKEND" ]] || return 1
		_dlw_managed_worktree_ready "$worktree_path" || return 1
		_DLW_MANAGED_WORKTREE=1
	elif [[ "$managed_status" -ne 3 ]]; then
		return 1
	fi
	local has_continuation_owner=0 owner_snapshot_status=0
	_dlw_capture_reused_worktree_owner "$issue_number" "$worktree_path" || owner_snapshot_status=$?
	if [[ "$owner_snapshot_status" -eq 0 ]]; then
		has_continuation_owner=1
	elif [[ "$owner_snapshot_status" -ne 1 ]]; then
		_DLW_PRECREATE_FAILURE_REASON="worktree_owner_unavailable"
		echo "[dispatch_with_dedup] Refusing reused worktree with unavailable ownership evidence for #${issue_number}: ${worktree_path}" >>"$LOGFILE"
		return 1
	elif ! _dlw_claim_unowned_reused_worktree "$issue_number" "$worktree_path" "$branch"; then
		_dlw_capture_live_owner_refusal "$worktree_path" || true
		return 1
	fi
	_dlw_prepare_existing_worktree "$worktree_path" "$repo_path" "$has_continuation_owner"
	_dlw_restore_worktree_deps "$worktree_path" "$repo_path"
	_dlw_precreate_streak_reset "$issue_number" "${repo_slug:-}"
	echo "[dispatch_with_dedup] Reusing existing worktree for #${issue_number}: ${worktree_path} (branch: ${branch})" >>"$LOGFILE"
	return 0
}

# A trusted partial-merge receipt nominates a PR; GitHub must still confirm
# its merge and exact source repository before its branch is retired from reuse.
_dlw_merged_partial_branch() {
	local issue_number="$1" repo_slug="$2"
	local comments="" pr_numbers="" pr_number="" pr_json="" pair=""
	[[ "$repo_slug" == */* ]] || return 1
	[[ "$issue_number" =~ ^[1-9][0-9]*$ ]] || return 1
	comments=$(gh api --paginate --slurp "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" 2>/dev/null) || comments='[]'
	# Every delivered generation is excluded, not only the newest receipt.
	pr_numbers=$(printf '%s' "$comments" | jq -r '
		flatten | map(select(.author_association | . == "OWNER" or . == "MEMBER" or . == "COLLABORATOR"))
		| [.[] | (.body // "") | capture("<!-- aidevops:ops kind=merged-partial-continuation pr=(?<pr>[0-9]+)(?: | -->)"; "g").pr]
		| unique | .[]
	') || return 1
	while IFS= read -r pr_number; do
		[[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || continue
		pr_json=$(gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null) || continue
		pair=$(printf '%s' "$pr_json" | jq -er --arg repo "$repo_slug" '
			select(.merged == true and .head.repo.full_name == $repo and .base.repo.full_name == $repo)
			| select(.head.ref | type == "string" and length > 0)
			| select(.head.sha | test("^[0-9a-f]{40}$")) | [.head.ref, .head.sha] | @tsv
		') || continue
		printf '%s\n' "$pair"
	done <<<"$pr_numbers"
	return 0
}

# Returns 0 to resume, 1 to create, 2 for a selector refusal. The caller's
# merged_partial_branch carries the verified receipt into new-session setup.
_dlw_select_continuation_worktree() {
	local issue_number="$1" repo_path="$2" repo_slug="$3"
	_DLW_LAUNCH_ENTRYPOINT="pulse" _DLW_LAUNCH_TRIGGER="scheduled" _DLW_LAUNCH_TRIGGER_EVIDENCE="pulse-cycle"
	_DLW_LAUNCH_TASK="$issue_number" _DLW_LAUNCH_REPO="$repo_slug"
	local select_rc=0 merged_partial=""
	merged_partial=$(_dlw_merged_partial_branch "$issue_number" "$repo_slug") || merged_partial=""
	merged_partial_branch="${merged_partial%%$'\t'*}"
	_DLW_DELIVERED_PARTIAL_BRANCH=""
	_DLW_DELIVERED_SKIPPED_TREES=""
	_dlw_select_issue_worktree "$repo_path" "$issue_number" "$repo_slug" "$merged_partial" || select_rc=$?
	# A receipt-free exact-head match must fence persisted sessions as well.
	[[ -z "$_DLW_DELIVERED_PARTIAL_BRANCH" ]] || merged_partial_branch="$_DLW_DELIVERED_PARTIAL_BRANCH"
	if [[ "$select_rc" -ne 0 && "$select_rc" -ne 1 ]]; then
		_DLW_PRECREATE_FAILURE_REASON="$_DLW_REUSE_REFUSAL"
		return 2
	fi
	return "$select_rc"
}

# Only exclude an unchanged, clean delivered head. Never abandon post-merge
# edits/commits, or turn missing Git evidence into permission to retire a tree.
_dlw_reuse_head_delivered() {
	local worktree_path="$1" branch="$2" merged_partial="$3"
	local repo_slug="${4:-}" issue_number="${5:-}"
	local candidate_head="" candidate_status="" prs=""
	local pair="" matched=0
	candidate_head=$(git -C "$worktree_path" rev-parse HEAD 2>/dev/null) || return 1
	while IFS= read -r pair; do
		[[ "$pair" == "$branch"$'\t'* ]] || continue
		[[ "$candidate_head" == "${pair#*$'\t'}" ]] && matched=1
	done <<<"$merged_partial"
	candidate_status=$(git -C "$worktree_path" status --porcelain --untracked-files=all 2>/dev/null) || return 1
	[[ -z "$candidate_status" ]] || return 1
	if [[ "$matched" -ne 1 ]]; then
		# GH#41499: receipts are an optimisation, not an exhaustive delivery log.
		# Query every PR associated with this exact candidate head, including older
		# generations. Never confuse a commit contained in a PR with its head.
		[[ "$repo_slug" == */* && "$issue_number" =~ ^[1-9][0-9]*$ && "$candidate_head" =~ ^[0-9a-f]{40}$ ]] || return 1
		prs=$(gh api --paginate --slurp "repos/${repo_slug}/commits/${candidate_head}/pulls?per_page=100" 2>/dev/null) || return 1
		printf '%s' "$prs" | jq -e --arg repo "$repo_slug" --arg head "$candidate_head" --arg issue "$issue_number" '
			flatten | any(.merged_at != null and .head.sha == $head
				and .head.repo.full_name == $repo and .base.repo.full_name == $repo
				and ((.body // "") | test("(?i)\\b(for|refs?|close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]:]+#" + $issue + "(?![[:alnum:]_])")))
		' >/dev/null 2>&1 || return 1
	fi
	_DLW_DELIVERED_PARTIAL_BRANCH="$branch"
	# GH#41730: remember the skipped tree so a fresh creation can retire it.
	_DLW_DELIVERED_SKIPPED_TREES+="${worktree_path}"$'\t'"${branch}"$'\n'
	return 0
}

# GH#41730: a delivered same-issue tree that the selector skipped is clean and
# its head is merged, yet it keeps a full checkout until the reclaim pass's idle
# window. Retire each through the lifecycle-registry-guarded removal. The guard
# alone decides ownership (live owner, unknown registry state, coverage gaps);
# age and branch state never do. A refusal, timeout or error is logged and the
# tree is left for reclaim: it must never fail or delay the new dispatch beyond
# the total budget AIDEVOPS_DISPATCH_DELIVERED_RETIRE_TIMEOUT (seconds).
# Args: issue number, canonical repo path. Always returns 0.
_dlw_retire_delivered_skipped_trees() {
	local issue_number="$1" repo_path="$2"
	local entries="${_DLW_DELIVERED_SKIPPED_TREES:-}"
	local _wt_helper="${SCRIPT_DIR}/worktree-helper.sh"
	local budget="${AIDEVOPS_DISPATCH_DELIVERED_RETIRE_TIMEOUT:-30}"
	local started="$SECONDS" remaining=0 entry="" path="" branch="" output="" rc=0 detail=""
	_DLW_DELIVERED_SKIPPED_TREES=""
	[[ -n "$entries" ]] || return 0
	[[ "$budget" =~ ^[0-9]+$ ]] || budget=30
	while IFS= read -r entry; do
		[[ -n "$entry" ]] || continue
		path="${entry%%$'\t'*}"
		branch="${entry#*$'\t'}"
		# Never retire the canonical checkout or an already-absent path.
		[[ -n "$path" && "$path" != "$repo_path" && -d "$path" ]] || continue
		remaining=$((budget - (SECONDS - started)))
		if [[ "$remaining" -le 0 ]] || ! declare -F timeout_sec >/dev/null 2>&1 || [[ ! -x "$_wt_helper" ]]; then
			echo "[dispatch_with_dedup] WORKTREE_DELIVERED_RETIRE_SKIPPED issue=#${issue_number} branch=${branch} reason=budget_or_tooling_unavailable action=left_for_reclaim" >>"$LOGFILE"
			continue
		fi
		rc=0
		output=$(timeout_sec "$remaining" "$_wt_helper" remove "$path" 2>&1) || rc=$?
		if [[ "$rc" -eq 0 && ! -e "$path" ]]; then
			echo "[dispatch_with_dedup] WORKTREE_DELIVERED_RETIRED issue=#${issue_number} branch=${branch} action=retired_before_fresh_tree" >>"$LOGFILE"
			continue
		fi
		# Keep the guard's one-line reason only; never log raw command output.
		detail=$(grep -m1 'retirement-refused' <<<"$output") || detail=""
		detail="${detail:0:160}"
		echo "[dispatch_with_dedup] WORKTREE_DELIVERED_RETIRE_REFUSED issue=#${issue_number} branch=${branch} rc=${rc} detail='${detail}' action=left_for_reclaim" >>"$LOGFILE"
	done <<<"$entries"
	return 0
}

_dlw_precreate_worktree() {
	local issue_number="$1"
	local repo_path="$2"
	_dlw_reset_precreated_worktree_state
	_DLW_PARTIAL_CONTINUATION_BRANCH=""

	local _wt_helper="${SCRIPT_DIR}/worktree-helper.sh"
	if [[ ! -x "$_wt_helper" || ! -d "$repo_path" ]]; then
		return 0
	fi

	# --- Reuse check (GH#19042): branch gh<N>/gh-<N> nominates candidates; the
	# shared selector requires exact enrolled task identity and refuses
	# ambiguity instead of first-match (GH#35295). Pulse provenance is automatic.
	local _select_rc=0 merged_partial_branch=""
	_dlw_select_continuation_worktree "$issue_number" "$repo_path" "${repo_slug:-}" || _select_rc=$?
	if [[ "$_select_rc" -eq 0 ]]; then
		_DLW_WORKTREE_GENERATION="$_DLW_REUSE_GENERATION"
		# Keep the session fence on reused continuation branches too.
		[[ -z "$merged_partial_branch" ]] || _DLW_PARTIAL_CONTINUATION_BRANCH="$_DLW_REUSE_BRANCH"
		_dlw_resume_existing_worktree "$issue_number" "$repo_path" "$_DLW_REUSE_PATH" "$_DLW_REUSE_BRANCH"
		return $?
	fi
	[[ "$_select_rc" -eq 1 ]] || return 1
	# GH#41730: free the delivered predecessor first (bounded, never blocking).
	# Tolerate harnesses that eval this function without the helper.
	if declare -F _dlw_retire_delivered_skipped_trees >/dev/null 2>&1; then
		_dlw_retire_delivered_skipped_trees "$issue_number" "$repo_path" || true
	fi
	# GH#41530: opt-in warm pool. Rotating a preserved, sealed pool tree replaces
	# a full per-issue checkout; every refusal falls through to normal creation.
	_DLW_POOL_NEW_SLOT=""
	if [[ -n "${_DLW_POOL_CLASS:-}" ]] && declare -F _dlwp_acquire >/dev/null 2>&1; then
		local _pool_rc=0
		_dlwp_acquire "$issue_number" "$repo_path" "$merged_partial_branch" || _pool_rc=$?
		[[ "$_pool_rc" -ne 0 ]] || return 0
		[[ "$_pool_rc" -ne 2 ]] || return 1
	fi
	local _create_rc=0
	_dlw_create_continuation_worktree "$issue_number" "$repo_path" "$merged_partial_branch" || _create_rc=$?
	if [[ "$_create_rc" -ne 0 && -n "${_DLW_POOL_NEW_SLOT:-}" ]]; then
		# A failed pool-slot build must never cost the dispatch: retry once per-issue.
		echo "[dispatch_with_dedup] WORKTREE_POOL_SLOT_FAILED issue=#${issue_number} class=${_DLW_POOL_CLASS:-} slot=${_DLW_POOL_NEW_SLOT} action=per_issue_creation" >>"$LOGFILE"
		_DLW_POOL_NEW_SLOT=""
		_DLW_WORKTREE_PATH="" _DLW_WORKTREE_BRANCH=""
		_create_rc=0
		_dlw_create_continuation_worktree "$issue_number" "$repo_path" "$merged_partial_branch" || _create_rc=$?
	fi
	return "$_create_rc"
}

_dlw_create_continuation_worktree() {
	local issue_number="$1" repo_path="$2" merged_partial_branch="$3"
	local _precreate_session="dispatch-precreate-${issue_number}"
	local _wt_helper="${SCRIPT_DIR}/worktree-helper.sh"
	# --- Create new worktree with issue-linked branch name ---
	# Format: feature/auto-YYYYMMDD-HHMMSS-gh<N>
	# The -gh<N> suffix enables:
	#   1. pulse-cleanup.sh crash classification (regex: gh[-]?([0-9]+))
	#   2. dispatch-dedup-layers.sh remote branch scan (regex: (t|gh-?)N)
	#   3. Reuse check above on subsequent dispatches for the same issue
	# Without it, orphaned worktrees are untraceable and accumulate (57
	# observed on one machine in 24h, 2.2 GB wasted).
	local _branch _wt_output="" _managed_create="" _pc_t0=""
	_dlw_managed_creation_env || return 1
	_managed_create="$_DLW_MANAGED_CREATE_MODE"
	# UTC, matching DISPATCH_CLAIM ts= for provenance proofs (GH#38042).
	_branch="feature/auto-$(date -u +%Y%m%d-%H%M%S)-gh${issue_number}"
	# Enrollment is only permitted for this creation, never an existing branch.
	if git -C "$repo_path" show-ref --verify --quiet "refs/heads/$_branch"; then
		return 1
	fi
	# GH#41530: a new pool slot is built on its pool branch (stable path slug),
	# as a full checkout, and moved to the issue branch right after creation.
	local _add_branch="$_branch" _pool_slot="" _sparse_flag="${AIDEVOPS_WORKTREE_SPARSE:-1}"
	if [[ -n "${_DLW_POOL_NEW_SLOT:-}" && -n "$_managed_create" ]] && declare -F _dlwp_slot_branch >/dev/null 2>&1; then
		_pool_slot="$_DLW_POOL_NEW_SLOT" _add_branch=$(_dlwp_slot_branch "$_DLW_POOL_NEW_SLOT") _sparse_flag=0
	fi
	# Run from repo_path (pulse cwd is typically /); GH#34233: a resolved seed SHA is the branch base.
	# GH#35602: the exported stage context lets the helper record precreate.* sub-stages.
	_pc_t0=$(_ds_now_ns)
	local _wt_rc=0
	# Give the helper's first ownership write an attempt-specific identity so
	# rejection can compensate only this attempt, never a replacement owner.
	local _helper_session="${_precreate_session}-$$-${RANDOM}"
	_wt_output=$(cd "$repo_path" && export "${_DLW_MANAGED_CREATE_ENV[@]}" && \
		AIDEVOPS_SESSION_ORIGIN=worker \
		AIDEVOPS_WORKTREE_PULSE_CREATE=1 \
		AIDEVOPS_SKIP_AUTO_CLAIM=1 \
		OPENCODE_PID="$$" OPENCODE_SESSION_ID="$_helper_session" \
		WORKTREE_NODE_MODULES_RESTORE_ENABLED=0 \
		AIDEVOPS_DISPATCH_STAGE_ISSUE="$issue_number" AIDEVOPS_DISPATCH_STAGE_REPO="${repo_slug:-}" \
		AIDEVOPS_WORKTREE_BASE="${_DLW_SEED_OID:-${AIDEVOPS_WORKTREE_BASE:-}}" \
		AIDEVOPS_WORKTREE_SPARSE="$_sparse_flag" \
		"$_wt_helper" add "$_add_branch" --issue "$issue_number" 2>&1) || _wt_rc=$?
	_ds_record "$issue_number" "${repo_slug:-}" "precreate.helper_add" "$_pc_t0"
	_wt_output=$(printf '%s' "$_wt_output" | sed $'s/\x1b\\[[0-9;]*m//g')
	local _path _path_source="porcelain"
	_path=$(_dlw_worktree_path_for_branch "$repo_path" "$_add_branch") || _path=""
	if [[ -z "$_path" ]]; then
		_path_source="helper-output"
		_path=$(_dlw_extract_worktree_path_from_output "$_wt_output") || _path=""
	fi
	echo "[dispatch_with_dedup] Worktree path resolution for #${issue_number}: source=${_path_source} branch=${_branch} path='${_path:-<empty>}' exists=$([[ -n "$_path" && -d "$_path" ]] && printf '1' || printf '0')" >>"$LOGFILE"
	# GH#35781: a failed helper may leave a preserved generation behind; never
	# register or dispatch from it, or its owner row could be replaced.
	if [[ "$_wt_rc" -eq 0 && -n "$_path" && -d "$_path" ]]; then
		_DLW_WORKTREE_PATH="$_path"
		_DLW_WORKTREE_BRANCH="$_branch"
		if [[ -n "$merged_partial_branch" ]]; then
			_DLW_PARTIAL_CONTINUATION_BRANCH="$_branch"
		fi
		# Reject before dispatcher registration; the real helper has already
		# registered ownership, so compensate that exact attempt (GH#35828).
		if [[ -n "$_managed_create" ]]; then
			if ! _dlw_require_managed_generation "$issue_number" "${repo_slug:-}" "$_wt_rc" "$_wt_output"; then
				if ! unregister_worktree_if_owner_contract "$_path" "$$" "$_helper_session" "$issue_number"; then
					echo "[dispatch_with_dedup] Preserving changed or unavailable ownership after managed rejection for #${issue_number}" >>"$LOGFILE"
				fi
				return 1
			fi
		fi
		if [[ -n "$_pool_slot" ]] && ! _dlwp_finalize_new_slot "$_path" "$_branch" "$_add_branch" "$_pool_slot"; then
			unregister_worktree_if_owner_contract "$_path" "$$" "$_helper_session" "$issue_number" || true
			return 1
		fi
		_dlw_register_precreated_owner "$issue_number" "$_precreate_session" || return 1
		# Restore gitignored deps (node_modules) that git doesn't track
		_pc_t0=$(_ds_now_ns)
		_dlw_restore_worktree_deps "$_DLW_WORKTREE_PATH" "$repo_path"
		_ds_record "$issue_number" "${repo_slug:-}" "precreate.restore_deps" "$_pc_t0"
		_dlw_precreate_streak_reset "$issue_number" "${repo_slug:-}"
		echo "[dispatch_with_dedup] Pre-created worktree for #${issue_number}: ${_DLW_WORKTREE_PATH} (branch: ${_DLW_WORKTREE_BRANCH})" >>"$LOGFILE"
		# GH#41529: record the task-scoped sparse plan and outcome, if any.
		local _sparse_lines=""
		_sparse_lines=$(printf '%s\n' "$_wt_output" | grep -E '^WORKTREE_SPARSE(_PLAN)?=' | tr '\n' ' ') || _sparse_lines=""
		[[ -z "$_sparse_lines" ]] || echo "[dispatch_with_dedup] Sparse worktree for #${issue_number}: ${_sparse_lines% }" >>"$LOGFILE"
	else
		# GH#18671: emit the raw extracted string on failure so future
		# regressions in path parsing are visible in the log. Previously
		# this message gave no diagnostic — 247 failures accumulated in
		# a single pulse.log before the root cause was found.
		# t2981: return 1 so the caller can skip dispatch instead of
		# falling back to the canonical repo on the default branch.
		echo "[dispatch_with_dedup] Warning: worktree pre-creation failed for #${issue_number} — dispatch will be skipped this cycle (helper_rc=${_wt_rc}, extracted: '${_path:-<empty>}', helper_reason: '$(_dlw_precreate_helper_reason "$_wt_output")', wt_helper stdout head: '${_wt_output:0:120}')" >>"$LOGFILE"
		_dlw_tag_base_branch_missing "$_wt_output" 2>/dev/null || true
		return 1
	fi
	return 0
}

# GH#40916: name a repo-wide base-branch failure instead of a generic one when
# worktree-helper.sh output carries the base_branch_missing token.
# Args: helper output. Sets _DLW_PRECREATE_FAILURE_REASON on a match.
_dlw_tag_base_branch_missing() {
	local helper_output="$1"
	if [[ -n "${DLW_BASE_BRANCH_MISSING_REASON:-}" && "$helper_output" == *"${DLW_BASE_BRANCH_MISSING_REASON}"* ]]; then
		_DLW_PRECREATE_FAILURE_REASON="$DLW_BASE_BRANCH_MISSING_REASON"
		return 0
	fi
	# GH#41208: worktree-helper.sh reports shadowing refs after a failed add.
	if [[ -n "${DLW_CANONICAL_REF_SHADOWED_REASON:-}" && "$helper_output" == *"CANONICAL_REF_SHADOWED"* ]]; then
		_DLW_PRECREATE_FAILURE_REASON="$DLW_CANONICAL_REF_SHADOWED_REASON"
	fi
	return 0
}

# Register the transferable dispatcher owner only after enrollment is accepted.
_dlw_register_precreated_owner() {
	local issue_number="$1"
	local precreate_session="$2"
	if ! declare -F register_worktree >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] Worktree registry helper unavailable for #${issue_number}; dispatch will be skipped" >>"$LOGFILE"
		return 1
	fi
	# GH#43068: a transient dispatcher hold; the tree stays never-bound until launch.
	if ! register_worktree "$_DLW_WORKTREE_PATH" "$_DLW_WORKTREE_BRANCH" \
		--task "$issue_number" --session "$precreate_session" --owner-pid "$$" --no-lifecycle-admit 2>/dev/null; then
		echo "[dispatch_with_dedup] Worktree ownership registration failed for #${issue_number}; dispatch will be skipped" >>"$LOGFILE"
		return 1
	fi
	return 0
}

# A managed creation must classify as this issue's managed generation before
# launch. Sets _DLW_WORKTREE_GENERATION and _DLW_MANAGED_WORKTREE on success.
# GH#35781: name the exact refusal instead of a bare precreation failure.
_dlw_require_managed_generation() {
	local issue_number="$1"
	local repo_slug="$2"
	local helper_rc="$3"
	local helper_output="$4"
	local class=""
	class=$(_dlw_classify_reuse_candidate "$_DLW_WORKTREE_PATH" "$issue_number" "$repo_slug") || class="unavailable"
	if [[ "$class" != managed\ * ]]; then
		echo "[dispatch_with_dedup] MANAGED_ENROLLMENT_MISSING issue=#${issue_number} helper_rc=${helper_rc} class=${class:-other-task} path='${_DLW_WORKTREE_PATH}' helper_reason='$(_dlw_precreate_helper_reason "$helper_output")'" >>"$LOGFILE"
		return 1
	fi
	_DLW_WORKTREE_GENERATION="${class#managed }"
	_DLW_MANAGED_WORKTREE=1
	return 0
}

# GH#35781: decisive diagnostic from worktree-helper.sh add output, single-line
# and bounded for pulse.log. A managed-lifetime error names the cause, so it
# wins over the generic lifecycle disposition or Error: line that follows it.
# GH#40000: then the shared creator's refusal or Git's own fatal:/error: line;
# failing those, the last non-empty output line. Prints "none" only when the
# helper printed nothing.
_dlw_precreate_helper_reason() {
	local output="$1"
	local reason="" pattern=""
	# GH#36142: an enrollment refusal names its own cause, so it outranks the
	# generic "Worktree retained" disposition that follows it. GH#38095: so does
	# a cleanup-receipt refusal, which precedes RECONCILIATION_FAILED.
	for pattern in 'managed-worktree:' 'Generation enrollment refused:' 'Cleanup-receipt reconciliation refused:' \
		'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=|Error:' 'Native worktree creation refused|Worktree retained:' '^(fatal|error):'; do
		reason=$(printf '%s\n' "$output" | grep -E "$pattern" | tail -n 1 | tr -d "'\r" | cut -c1-200) || reason=""
		[[ -z "$reason" ]] || break
	done
	if [[ -z "$reason" ]]; then
		reason=$(printf '%s\n' "$output" | tr -d "'\r" | grep -v '^[[:space:]]*$' | tail -n 1 | cut -c1-200) || reason=""
	fi
	printf '%s' "${reason:-none}"
	return 0
}

_dlw_worktree_path_for_branch() {
	local repo_path="$1"
	local branch_name="$2"
	local _path=""
	_path=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null | awk -v branch="refs/heads/${branch_name}" '/^worktree / { path = substr($0, 10) } /^branch / { line_branch = substr($0, 8); if (line_branch == branch && !found) { print path; found=1 } }') || _path=""
	printf '%s' "$_path"
	return 0
}

_dlw_extract_worktree_path_from_output() {
	local wt_output="$1"
	local _path=""
	_path=$(printf '%s' "$wt_output" | awk '!found && /^Path:[[:space:]]*\// { sub(/^Path:[[:space:]]*/, ""); print; found=1 } !found && /^[[:space:]]*cd[[:space:]]+\// { sub(/^[[:space:]]*cd[[:space:]]+/, ""); print; found=1 } !found && /^Created worktree at[[:space:]]*\// { sub(/^Created worktree at[[:space:]]*/, ""); print; found=1 }') || _path=""
	printf '%s' "$_path"
	return 0
}
