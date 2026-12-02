#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Interactive Session Commands -- claim, lockdown, unlock, release, status, write-stamp
# =============================================================================
# Core subcommand implementations for interactive issue ownership.
# Extracted from interactive-session-helper.sh (GH#21320).
#
# Usage: source "${SCRIPT_DIR}/interactive-session-helper-commands.sh"
#
# Dependencies:
#   - shared-constants.sh (set_issue_status, gh_issue_comment)
#   - interactive-session-helper-stamp.sh (_isc_write_stamp, _isc_delete_stamp, _isc_post_claim_comment)
#   - Logging/utility functions from orchestrator (_isc_info, _isc_warn, _isc_err,
#     _isc_gh_reachable, _isc_current_user, _isc_can_manage_issue_state,
#     _isc_read_claim_metadata, _isc_has_label, _isc_carve_out_required,
#     _isc_cmd_help)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_ISC_COMMANDS_LIB_LOADED:-}" ]] && return 0
_ISC_COMMANDS_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# Permission gate for lockdown/unlock. Returns 0 to proceed, 1 to skip with a
# warning that distinguishes a lookup failure (retryable) from a confirmed
# insufficient permission.
_isc_state_permission_gate() {
	local action="$1"
	local issue="$2"
	local slug="$3"
	local user="$4"
	local external_detail="${5:-}"
	local gate_rc=0

	_isc_can_manage_issue_state "$slug" "$user" || gate_rc=$?
	if [[ "$gate_rc" -eq 0 ]]; then
		return 0
	fi
	if [[ "$gate_rc" -eq 2 ]]; then
		_isc_warn "$action: #$issue in $slug not applied — collaborator permission lookup failed (${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unknown}); retry the $action"
		return 1
	fi
	_isc_warn "$action: #$issue in $slug skipped — @${user} is not a maintainer-equivalent collaborator (http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unknown} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unknown})"
	[[ -n "$external_detail" ]] && _isc_warn "$external_detail"
	return 1
}

_isc_resolve_manageable_user() {
	local action="$1"
	local issue="$2"
	local slug="$3"
	local offline_warning="$4"
	local offline_detail="${5:-}"
	local external_detail="${6:-}"

	if ! _isc_gh_reachable; then
		_isc_warn "$offline_warning"
		[[ -n "$offline_detail" ]] && _isc_warn "$offline_detail"
		return 75
	fi

	local user
	user=$(_isc_current_user)
	if [[ -z "$user" ]]; then
		_isc_warn "could not resolve gh user login — skipping $action on #$issue"
		return 75
	fi

	local permission_rc=0
	_isc_can_manage_issue_state "$slug" "$user" || permission_rc=$?
	if [[ "$permission_rc" -eq 75 ]]; then
		_isc_warn "$action: #$issue in $slug deferred — GitHub permission read admission deferred; retry when capacity returns"
		return 75
	fi
	if [[ "$permission_rc" -eq 2 ]]; then
		_isc_warn "$action: #$issue in $slug not applied — collaborator permission lookup failed (${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unknown}); retry the $action"
		return 2
	fi
	if [[ "$permission_rc" -ne 0 ]]; then
		_isc_warn "$action: #$issue in $slug skipped — @${user} is not a maintainer-equivalent collaborator (http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unknown} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unknown})"
		[[ -n "$external_detail" ]] && _isc_warn "$external_detail"
		return 1
	fi

	printf '%s' "$user"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: claim
# -----------------------------------------------------------------------------
# GH#27871: terminal issues skip before claim idempotency, which can refresh a
# stamp. Lookup failures return 1 and preserve the existing fail-open contract.
_isc_claim_closed_issue_guard() {
	local issue="$1"
	local slug="$2"
	_isc_issue_is_closed "$issue" "$slug" || return 1
	_isc_info "claim: #$issue is closed — skipping interactive claim lifecycle"
	return 0
}

# Apply status:in-review, self-assign, and write a stamp in repos where the
# authenticated account has maintainer-equivalent issue-management access.
#
# SCOPE: blocks pulse DISPATCH only. Does NOT block enrich, completion-sweep,
# or other non-dispatch pulse operations that modify issue state. For full
# insulation from all pulse paths, use `lockdown` instead. (GH#19861)
#
# Arguments:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   [--worktree PATH] = optional worktree path to record in the stamp
#   [--implementing] = opt in to claim an `auto-dispatch`-tagged issue
#                      that the caller intends to implement themselves.
#                      Without this flag, the helper refuses to claim
#                      auto-dispatch issues so the pulse can dispatch a
#                      worker (see auto-dispatch carve-out below).
#   [--defer-comment] = defer the audit comment until a worktree refresh
#                       supplies the linked path.
#
# Auto-dispatch carve-out (GH#20946):
#   Calling claim on an `auto-dispatch`-tagged issue WITHOUT `--implementing`
#   is a no-op — it warns and exits 0. Three creation-time entry points already
#   skip self-assign on auto-dispatch (t2218, t2132, t2157/t2406); this probe
#   extends the same invariant to the manual `claim` subcommand. Without the
#   probe, claim would create the (origin:interactive + assignee + status:in-review)
#   combination that `_has_active_claim` in dispatch-dedup-helper.sh treats as an
#   active claim, permanently blocking pulse dispatch (t1996/GH#18352).
#
#   `parent-task` issues are exempt from the probe — they're decomposition
#   trackers the maintainer needs to own, and `parent-task` already blocks
#   dispatch via `PARENT_TASK_BLOCKED` upstream of the auto-dispatch path.
#
#   Use `--implementing` when the AGENTS.md "Implementing a #auto-dispatch
#   task interactively" mandate applies — i.e. when the agent legitimately
#   intends to take the issue itself instead of letting a worker pick it up.
#
# Behaviour:
#   - Transient identity/permission failures: warn and exit 75 when
#     --implementing; otherwise preserve the warn-and-continue exit 0.
#   - Confirmed external non-maintainers: skip without writes (exit 0).
#   - Idempotent: a re-call by the sole current assignee refreshes the stamp
#     without a redundant GitHub edit.
#   - Ownership failures fail closed: unavailable metadata, a foreign live
#     interactive owner, or an unverifiable takeover never writes a stamp.
#
# Exit: 0 on a verified claim/idempotent skip, 1 on ownership conflict or
# unverifiable metadata/transition, 2 on invalid arguments, 75 on a transient
# identity/permission failure with --implementing (no stamp written).
_isc_existing_stamp_worktree() {
	local issue="$1"
	local slug="$2"
	local stamp_file=""
	stamp_file=$(_isc_stamp_path "$issue" "$slug")
	[[ -f "$stamp_file" ]] || return 0
	jq -r '.worktree_path // empty' "$stamp_file" 2>/dev/null || true
	return 0
}

_isc_refresh_existing_claim() {
	local issue="$1"
	local slug="$2"
	local worktree_path="$3"
	local user="$4"
	local defer_comment="$5"
	local existing_worktree_path=""
	existing_worktree_path=$(_isc_existing_stamp_worktree "$issue" "$slug")
	local refreshed_worktree_path="$worktree_path"
	[[ -n "$refreshed_worktree_path" ]] || refreshed_worktree_path="$existing_worktree_path"
	_isc_write_stamp "$issue" "$slug" "$refreshed_worktree_path" "$user"
	if [[ "$defer_comment" -eq 0 && -n "$worktree_path" && -z "$existing_worktree_path" ]]; then
		_isc_post_claim_comment "$issue" "$slug" "$user" "$worktree_path"
	fi
	_isc_normalize_owned_pr "$issue" "$slug" "$refreshed_worktree_path" "$user" || return 1
	return 0
}

_isc_claim_ownership_class() {
	local metadata="$1"
	local user="$2"
	local now_epoch=""
	now_epoch=$(date +%s)
	printf '%s' "$metadata" | jq -r --arg user "$user" --argjson now "$now_epoch" '
		(.state // "" | ascii_downcase) as $state |
		([.labels[]?.name] | any(. == "status:claimed" or . == "status:in-progress" or . == "status:in-review")) as $active |
		([.labels[]?.name] | any(. == "status:queued" or . == "status:in-progress")) as $worker |
		[.assignees[]?.login] as $assignees |
		[.comments[]?
			| select((.body // "") | contains("Interactive session claimed by @"))
			| select((.author.login // "") as $author
				| ($assignees | index($author)) != null
				and ((.body // "") | contains("Interactive session claimed by @\($author)")))
			| select((.createdAt // "" | fromdateiso8601?) as $created
				| $created != null and ($now - $created) >= 0 and ($now - $created) < 7200)
		] | sort_by(.createdAt) | reverse as $live_claims |
		($live_claims | first) as $live_claim |
		($live_claims | map(select(.author.login != $user)) | first) as $live_foreign_claim |
		if $state != "open" then "invalid-state"
		elif ($active | not) and $live_foreign_claim != null
		then "foreign-interactive:" + $live_foreign_claim.author.login
		elif ($assignees | length) == 1 and $assignees[0] == $user and $worker
		then "own-worker"
		elif ($active | not) then "unclaimed"
		elif ($assignees | length) == 1 and $assignees[0] == $user then "own"
		elif $live_claim != null then "foreign-interactive:" + $live_claim.author.login
		elif ($assignees | length) == 0 then "unclaimed"
		else "foreign-worker" end
	' 2>/dev/null
	return $?
}

_isc_verified_caller_owns_claim() {
	local issue="$1"
	local slug="$2"
	local user="$3"
	local metadata=""
	metadata=$(_isc_read_claim_metadata "$issue" "$slug") || return 1
	printf '%s' "$metadata" | jq -e --arg user "$user" '
		(.state | ascii_downcase) == "open" and
		([.labels[]?.name] | index("status:claimed") != null) and
		([.assignees[]?.login] == [$user])
	' >/dev/null 2>&1
	return $?
}

_isc_apply_new_claim() {
	local issue="$1"
	local slug="$2"
	local worktree_path="$3"
	local user="$4"
	local defer_comment="$5"
	shift 5
	local -a transition_args=(--add-assignee "$user" "$@")
	if ! set_issue_status "$issue" "$slug" "claimed" "${transition_args[@]}" >/dev/null 2>&1; then
		_isc_err "claim: ownership transition failed on #$issue; no stamp written"
		return 1
	fi
	if ! _isc_verified_caller_owns_claim "$issue" "$slug" "$user"; then
		_isc_err "claim: ownership transition on #$issue could not be verified; no stamp written"
		return 1
	fi
	_isc_info "claim: #$issue in $slug → status:claimed + sole assignee $user"
	_isc_write_stamp "$issue" "$slug" "$worktree_path" "$user"
	if [[ "$defer_comment" -eq 0 || -n "$worktree_path" ]]; then
		_isc_post_claim_comment "$issue" "$slug" "$user" "$worktree_path"
	fi
	_isc_normalize_owned_pr "$issue" "$slug" "$worktree_path" "$user" || return 1
	return 0
}

_isc_take_over_worker_claim() {
	local issue="$1"
	local slug="$2"
	local worktree_path="$3"
	local user="$4"
	local defer_comment="$5"
	local assignees_csv="$6"
	local -a remove_args=()
	local -a assignees=()
	local saved_ifs="${IFS:-}"
	IFS=',' read -ra assignees <<<"$assignees_csv"
	IFS="$saved_ifs"
	local assignee=""
	for assignee in "${assignees[@]}"; do
		[[ -n "$assignee" && "$assignee" != "$user" ]] && remove_args+=(--remove-assignee "$assignee")
	done
	_isc_apply_new_claim "$issue" "$slug" "$worktree_path" "$user" "$defer_comment" "${remove_args[@]}"
	return $?
}

_isc_handle_existing_claim_ownership() {
	local issue="$1"
	local slug="$2"
	local worktree_path="$3"
	local user="$4"
	local defer_comment="$5"
	local implementing="$6"
	local claim_metadata="$7"
	local ownership_class=""
	if ! ownership_class=$(_isc_claim_ownership_class "$claim_metadata" "$user"); then
		_isc_err "claim: ownership metadata invalid for #$issue; no stamp written"
		return 1
	fi
	case "$ownership_class" in
	own-worker)
		# Shared login is not shared session ownership. Refuse even with
		# --implementing: relabeling queued work trips the runtime fence, while
		# refreshing an in-progress claim writes a misleading interactive stamp.
		# Do not rely on local PID visibility; the worker may be on another host.
		_isc_err "claim: #$issue in $slug has queued/in-progress worker ownership under @$user; refusing interactive claim (including --implementing); no labels or stamps changed"
		_isc_err "claim: continue the dispatched worker session; recover stale worker ownership explicitly before claiming interactively"
		return 1
		;;
	own)
		_isc_info "claim: #$issue already belongs to $user — refreshing stamp"
		_isc_refresh_existing_claim "$issue" "$slug" "$worktree_path" "$user" "$defer_comment"
		return $?
		;;
	foreign-interactive:*)
		_isc_err "claim: #$issue has a live interactive owner @${ownership_class#*:}; refusing takeover"
		return 1
		;;
	foreign-worker)
		local foreign_assignees=""
		foreign_assignees=$(printf '%s' "$claim_metadata" | jq -r \
			'[.assignees[]?.login] | join(",")' 2>/dev/null) || return 1
		if [[ "$implementing" -eq 0 ]]; then
			_isc_err "claim: #$issue is assigned to another principal ($foreign_assignees); re-run with --implementing for an explicit worker takeover"
			return 1
		fi
		_isc_info "claim: #$issue has foreign worker ownership (${foreign_assignees:-unassigned}) — performing verified interactive takeover"
		_isc_take_over_worker_claim "$issue" "$slug" "$worktree_path" "$user" "$defer_comment" "$foreign_assignees"
		return $?
		;;
	unclaimed)
		return 3
		;;
	*)
		_isc_err "claim: unrecognized ownership state for #$issue; no stamp written"
		return 1
		;;
	esac
}

_isc_guard_existing_open_pr() {
	local issue="$1"
	local slug="$2"
	local replacement_pr="$3"
	local replacement_reason="$4"
	local claim_metadata="$5"
	local user="$6"
	local current_branch=""
	local open_pr_guard_rc=0
	local parent_issue=0

	current_branch=$(git branch --show-current 2>/dev/null || true)
	printf '%s' "$claim_metadata" | jq -e \
		'any(.labels[]?; .name == "parent-task" or .name == "meta")' >/dev/null 2>&1 && parent_issue=1
	if [[ "$parent_issue" -eq 0 ]]; then
		issue_open_pr_guard_check "$issue" "$slug" "$current_branch" \
			"$replacement_pr" "$replacement_reason" 0 "" "$user" || open_pr_guard_rc=$?
	fi
	case "$open_pr_guard_rc" in
	0 | 3) ;;
	1)
		_isc_err "claim: issue #$issue already has open PR #${ISSUE_OPEN_PR_NUMBER}; continue branch '${ISSUE_OPEN_PR_HEAD_REF}' instead of taking over ownership"
		return 1
		;;
	*)
		_isc_err "claim: open-PR linkage evidence unavailable or ambiguous for #$issue; refusing ownership mutation"
		return 1
		;;
	esac
	if [[ -n "$replacement_pr" && "$replacement_pr" == "$ISSUE_OPEN_PR_NUMBER" ]]; then
		local replacement_marker="<!-- aidevops:replacement-pr original=${replacement_pr} -->"
		if ! printf '%s' "$claim_metadata" | jq -e --arg marker "$replacement_marker" \
			'any(.comments[]?; (.body // "") | contains($marker))' >/dev/null 2>&1; then
			gh_issue_comment "$issue" --repo "$slug" --body "${replacement_marker}
Explicit replacement authorized for open PR #${replacement_pr}. Rationale: ${replacement_reason}. The replacement must preserve the original PR head before PR creation." >/dev/null || return 1
		fi
	fi
	return 0
}

_isc_validate_claim_request() {
	local issue="$1"
	local slug="$2"
	local replacement_pr="$3"
	local replacement_reason="$4"
	local implementing="$5"
	if [[ -z "$issue" || -z "$slug" ]]; then
		_isc_err "claim: <issue> and <slug> are required"
		_isc_err "usage: interactive-session-helper.sh claim <issue> <slug> [--worktree PATH] [--implementing] [--defer-comment]"
		return 2
	fi
	if [[ ! "$issue" =~ ^[0-9]+$ ]]; then
		_isc_err "claim: <issue> must be numeric (got: $issue)"
		return 2
	fi
	if [[ -n "$replacement_pr" || -n "$replacement_reason" ]] &&
		[[ ! "$replacement_pr" =~ ^[1-9][0-9]*$ || ${#replacement_reason} -lt 20 ]]; then
		_isc_err "claim: explicit replacement requires --replace-pr N and a rationale of at least 20 characters"
		return 2
	fi
	if [[ "${AIDEVOPS_INTERACTIVE_ISSUE_IMPLEMENTATION:-0}" == "1" && $implementing -eq 0 ]]; then
		_isc_err "claim: interactive issue implementation requires --implementing; refusing worker-claim routing"
		return 2
	fi
	return 0
}

# GH#38798: one fresh gh-fallback permission read, bypassing memo and ETag.
# #aidevops:trust-boundary — only a confirmed admin|maintain|write verdict from
# this fresh request grants; failures, 404s and 304s never do.
# Args: $1=slug, $2=user. Returns 0 only for a confirmed write-level verdict.
_isc_fresh_permission_confirms_write() {
	local slug="$1"
	local user="$2"
	local fresh_perm="" fresh_rc=0
	[[ -n "$slug" && -n "$user" ]] || return 1
	declare -F _gh_collaborator_permission_lookup_uncached >/dev/null 2>&1 || return 1
	AIDEVOPS_GH_COLLAB_SKIP_ETAG=1 _gh_collaborator_permission_lookup_uncached \
		"$slug" "$user" fresh_perm "${_AIDEVOPS_GH_COLLAB_GH_FALLBACK_ROUTE:-gh-fallback}" || fresh_rc=$?
	[[ "$fresh_rc" -eq 0 ]] || return 1
	case "$fresh_perm" in
	admin | maintain | write) return 0 ;;
	esac
	return 1
}

# Resolve a claim principal, distinguishing a transient implementing failure
# from the legacy/external skip. Only a verified principal is printed.
_isc_resolve_claim_user() {
	local issue="$1"
	local slug="$2"
	local implementing="$3"
	local user="" resolve_rc=0
	user=$(_isc_resolve_manageable_user "claim" "$issue" "$slug" \
		"gh offline or not authenticated — skipping claim on #$issue ($slug)" \
		"" \
		"external repos should receive a PR when possible plus at most one concise explanatory issue comment, not aidevops dispatch claims") || resolve_rc=$?
	# GH#38798/GH#38946: every claim re-verifies a confirmed non-write verdict
	# once with a fresh request before accepting it, so a stale or
	# cross-credential memo entry cannot skip a repository admin.
	if [[ "$resolve_rc" -eq 1 ]]; then
		local recheck_user=""
		recheck_user=$(_isc_current_user)
		if _isc_fresh_permission_confirms_write "$slug" "$recheck_user"; then
			_isc_info "claim: #$issue in $slug — fresh permission re-check confirmed @${recheck_user}; continuing"
			printf '%s' "$recheck_user"
			return 0
		fi
		# An auto-dispatch label implies we are maintainers on this repo, so an
		# unapplied implementing claim must not look like a benign external skip.
		if [[ "$implementing" -eq 1 ]] && _isc_has_label "$issue" "$slug" "auto-dispatch"; then
			_isc_warn "claim NOT applied for #$issue in $slug; a worker may pick it up. Re-run: interactive-session-helper.sh claim $issue $slug --implementing"
			return 75
		fi
	fi
	if [[ "$resolve_rc" -ne 0 ]]; then
		# Lookup failure (2) on an implementing claim is retryable: surface it as
		# an unapplied claim so the caller does not run parallel to a worker.
		if [[ ( "$resolve_rc" -eq 75 || "$resolve_rc" -eq 2 ) && "$implementing" -eq 1 ]]; then
			_isc_warn "claim NOT applied for #$issue in $slug; a worker may pick it up. Re-run: interactive-session-helper.sh claim $issue $slug --implementing"
			return 75
		fi
		return 1
	fi
	printf '%s' "$user"
	return 0
}

# t18895: advisory only. Lists other live OpenCode sessions and pulse workers
# already presenting the issue (from the local session bus) before the claim
# proceeds. Silent when the bus helper is missing, fails or exceeds 5 s.
_isc_claim_live_sessions_warning() {
	local issue="$1"
	local slug="$2"
	local helper="${AIDEVOPS_SESSION_BUS_HELPER:-${SCRIPT_DIR}/session-bus-helper.sh}"
	[[ -x "$helper" && "$issue" =~ ^[0-9]+$ ]] || return 0
	local out="" row=""
	out=$(mktemp) || return 0
	timeout_sec 5 "$helper" who "#${issue}" --repo "$slug" >"$out" 2>/dev/null || : >"$out"
	if [[ -s "$out" ]]; then
		_isc_warn "claim: other live session(s) already on #$issue; compare approaches before continuing (aidevops sessions show <handle>):"
		while IFS= read -r row; do
			_isc_warn "  $row"
		done <"$out"
	fi
	rm -f "$out"
	return 0
}

_isc_cmd_claim() {
	local issue="" slug="" worktree_path="" implementing=0 defer_comment=0
	local replacement_pr="" replacement_reason=""

	# Parse positional + flags
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--worktree)
			worktree_path="${2:-}"
			shift 2
			;;
		--worktree=*)
			worktree_path="${arg#--worktree=}"
			shift
			;;
		--implementing)
			implementing=1
			shift
			;;
		--defer-comment)
			defer_comment=1
			shift
			;;
		--replace-pr)
			replacement_pr="${2:-}"
			shift 2
			;;
		--replacement-reason)
			replacement_reason="${2:-}"
			shift 2
			;;
		-h | --help)
			_isc_cmd_help
			return 0
			;;
		*)
			if [[ -z "$issue" ]]; then
				issue="$arg"
			elif [[ -z "$slug" ]]; then
				slug="$arg"
			else
				_isc_warn "unexpected argument: $arg (ignored)"
			fi
			shift
			;;
		esac
	done

	_isc_validate_claim_request "$issue" "$slug" "$replacement_pr" "$replacement_reason" "$implementing" || return $?
	_isc_validate_worktree_origin "$slug" "$worktree_path" || return 1
	_isc_claim_live_sessions_warning "$issue" "$slug"

	local user="" resolve_rc=0
	user=$(_isc_resolve_claim_user "$issue" "$slug" "$implementing") || resolve_rc=$?
	[[ "$resolve_rc" -ne 75 ]] || return 75
	[[ "$resolve_rc" -eq 0 ]] || return 0

	_isc_claim_closed_issue_guard "$issue" "$slug" && return 0

	local claim_metadata=""
	if ! claim_metadata=$(_isc_read_claim_metadata "$issue" "$slug"); then
		_isc_err "claim: ownership metadata unavailable for #$issue; no stamp written"
		return 1
	fi
	_isc_guard_existing_open_pr "$issue" "$slug" "$replacement_pr" \
		"$replacement_reason" "$claim_metadata" "$user" || return 1
	local ownership_rc=0
	_isc_handle_existing_claim_ownership "$issue" "$slug" "$worktree_path" "$user" \
		"$defer_comment" "$implementing" "$claim_metadata" || ownership_rc=$?
	case "$ownership_rc" in
	0) return 0 ;;
	3) ;;
	*) return "$ownership_rc" ;;
	esac

	# Auto-dispatch carve-out (GH#20946): refuse to claim auto-dispatch issues
	# unless --implementing was passed or the issue is also a parent-task.
	# `_isc_carve_out_required` does both label checks in one gh round-trip and
	# fails OPEN on rc=2 (lookup failed) — the `&&` short-circuit only enters
	# the skip branch on rc=0, so rc=1 (no carve-out) and rc=2 (lookup failed)
	# both fall through to the normal claim path. See PR #20977 review thread
	# (augmentcode rc=2 + gemini consolidation findings) for context.
	if [[ $implementing -eq 0 ]] && _isc_carve_out_required "$issue" "$slug"; then
		_isc_warn "claim: #$issue carries 'auto-dispatch' without 'parent-task' — skipping to avoid permanent dispatch block (t2218 invariant; GH#20946)"
		_isc_warn "if you intend to implement #$issue yourself instead of letting a worker pick it up, re-run with: claim $issue $slug --implementing"
		return 0
	fi

	# Inactive issues can retain stale assignees. Replace them in the same
	# status:claimed transition, after the live-interactive and dispatch guards.
	# The shared transition still verifies sole ownership before writing a stamp.
	local stale_assignees=""
	stale_assignees=$(printf '%s' "$claim_metadata" | jq -r \
		'[.assignees[]?.login] | join(",")' 2>/dev/null) || return 1
	_isc_take_over_worker_claim "$issue" "$slug" "$worktree_path" "$user" "$defer_comment" "$stale_assignees"
	return $?
}

# -----------------------------------------------------------------------------
# Subcommand: lockdown (GH#19861)
# -----------------------------------------------------------------------------
# Stricter protection than `claim`. Applies ALL of:
#   1. `no-auto-dispatch` label — blocks the pulse enrich path from modifying
#      issue state and prevents any auto-dispatch.
#   2. `status:in-review` + self-assignment — blocks pulse dispatch (same as claim).
#   3. GitHub conversation lock — prevents non-collaborator edits.
#   4. Audit-trail comment — visible marker explaining the lockdown.
#   5. Crash-recovery stamp — same as claim.
#
# Use this when investigating a pulse bug or when you need maximum insulation
# from ALL pulse operations, not just dispatch.
#
# Arguments:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   [--worktree PATH] = optional worktree path to record in the stamp
#
# Exit: 0 always (warn-and-continue contract).
_isc_cmd_lockdown() {
	local issue="" slug="" worktree_path=""

	# Parse positional + flags
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--worktree)
			worktree_path="${2:-}"
			shift 2
			;;
		--worktree=*)
			worktree_path="${arg#--worktree=}"
			shift
			;;
		-h | --help)
			_isc_cmd_help
			return 0
			;;
		*)
			if [[ -z "$issue" ]]; then
				issue="$arg"
			elif [[ -z "$slug" ]]; then
				slug="$arg"
			else
				_isc_warn "unexpected argument: $arg (ignored)"
			fi
			shift
			;;
		esac
	done

	if [[ -z "$issue" || -z "$slug" ]]; then
		_isc_err "lockdown: <issue> and <slug> are required"
		_isc_err "usage: interactive-session-helper.sh lockdown <issue> <slug> [--worktree PATH]"
		return 2
	fi

	if [[ ! "$issue" =~ ^[0-9]+$ ]]; then
		_isc_err "lockdown: <issue> must be numeric (got: $issue)"
		return 2
	fi

	# Offline gate
	if ! _isc_gh_reachable; then
		_isc_warn "gh offline or not authenticated — skipping lockdown on #$issue ($slug)"
		return 0
	fi

	local user
	user=$(_isc_current_user)
	if [[ -z "$user" ]]; then
		_isc_warn "could not resolve gh user login — skipping lockdown on #$issue"
		return 0
	fi

	_isc_state_permission_gate "lockdown" "$issue" "$slug" "$user" \
		"external repos must not receive aidevops lockdown labels, locks, or audit comments" || return 0

	# Step 1: Apply status:in-review + self-assign (same as claim)
	if set_issue_status "$issue" "$slug" "in-review" --add-assignee "$user" >/dev/null 2>&1; then
		_isc_info "lockdown: #$issue → status:in-review + assigned $user"
	else
		_isc_warn "lockdown: status transition failed on #$issue — continuing"
	fi

	# Step 2: Apply no-auto-dispatch label (blocks enrich + dispatch paths)
	if gh issue edit "$issue" --repo "$slug" --add-label "no-auto-dispatch" >/dev/null 2>&1; then
		_isc_info "lockdown: #$issue → no-auto-dispatch label applied"
	else
		_isc_warn "lockdown: could not apply no-auto-dispatch label on #$issue"
	fi

	# Step 3: Lock the conversation
	if gh issue lock "$issue" --repo "$slug" --reason "resolved" >/dev/null 2>&1; then
		_isc_info "lockdown: #$issue → conversation locked"
	else
		_isc_warn "lockdown: could not lock conversation on #$issue — continuing"
	fi

	# Step 4: Write crash-recovery stamp
	_isc_write_stamp "$issue" "$slug" "$worktree_path" "$user"

	# Step 5: Post audit-trail comment
	local body
	# shellcheck disable=SC2016 # backticks are intentional markdown formatting
	body="$(printf '<!-- lockdown-marker -->\n**Lockdown applied** by `%s` (interactive session).\n\nThis issue is under active human investigation. All pulse operations (dispatch, enrich, completion-sweep) are blocked via `no-auto-dispatch` + `status:in-review` + conversation lock.\n\nTo release: `interactive-session-helper.sh unlock %s %s`' "$user" "$issue" "$slug")"
	gh_issue_comment "$issue" --repo "$slug" --body "$body" >/dev/null 2>&1 || {
		_isc_warn "lockdown: audit comment failed on #$issue — continuing"
	}

	_isc_info "lockdown: #$issue in $slug fully locked down"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: unlock (GH#19861)
# -----------------------------------------------------------------------------
# Reverse a lockdown: remove no-auto-dispatch, transition to available,
# unlock conversation, delete stamp.
#
# Arguments:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   [--unassign] = also remove self from assignees
#
# Exit: 0 always.
_isc_cmd_unlock() {
	local issue="" slug="" unassign=0

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--unassign)
			unassign=1
			shift
			;;
		-h | --help)
			_isc_cmd_help
			return 0
			;;
		*)
			if [[ -z "$issue" ]]; then
				issue="$arg"
			elif [[ -z "$slug" ]]; then
				slug="$arg"
			else
				_isc_warn "unexpected argument: $arg (ignored)"
			fi
			shift
			;;
		esac
	done

	if [[ -z "$issue" || -z "$slug" ]]; then
		_isc_err "unlock: <issue> and <slug> are required"
		return 2
	fi

	if [[ ! "$issue" =~ ^[0-9]+$ ]]; then
		_isc_err "unlock: <issue> must be numeric (got: $issue)"
		return 2
	fi

	# Delete local stamp regardless of gh state
	_isc_delete_stamp "$issue" "$slug"

	if ! _isc_gh_reachable; then
		_isc_warn "gh offline — stamp deleted locally, lockdown unchanged on #$issue"
		return 0
	fi

	local user
	user=$(_isc_current_user)
	if [[ -z "$user" ]]; then
		_isc_warn "could not resolve gh user login — stamp deleted locally, skipping unlock on #$issue"
		return 0
	fi

	_isc_state_permission_gate "unlock" "$issue" "$slug" "$user" || return 0

	# Step 1: Unlock conversation
	if gh issue unlock "$issue" --repo "$slug" >/dev/null 2>&1; then
		_isc_info "unlock: #$issue → conversation unlocked"
	else
		_isc_warn "unlock: could not unlock conversation on #$issue — continuing"
	fi

	# Step 2: Remove no-auto-dispatch label
	if gh issue edit "$issue" --repo "$slug" --remove-label "no-auto-dispatch" >/dev/null 2>&1; then
		_isc_info "unlock: #$issue → no-auto-dispatch label removed"
	else
		_isc_warn "unlock: could not remove no-auto-dispatch label on #$issue"
	fi

	# Step 3: Transition status:in-review -> status:available
	local -a extra_flags=()
	if [[ $unassign -eq 1 ]]; then
		if [[ -n "$user" ]]; then
			extra_flags+=(--remove-assignee "$user")
		fi
	fi

	# GH#41153: a closed issue keeps status:done, as in release (GH#21805).
	local target_status="available"
	if _isc_issue_is_closed "$issue" "$slug"; then
		target_status="done"
	fi

	if set_issue_status "$issue" "$slug" "$target_status" ${extra_flags[@]+"${extra_flags[@]}"} >/dev/null 2>&1; then
		_isc_info "unlock: #$issue → status:${target_status}"
	else
		_isc_warn "unlock: status transition failed on #$issue"
	fi

	# Step 4: Post audit comment
	local body
	# shellcheck disable=SC2016 # backticks are intentional markdown formatting
	body="$(printf '<!-- unlock-marker -->\n**Lockdown released** by `%s`. Issue returned to normal pulse operation.' "${user:-unknown}")"
	gh_issue_comment "$issue" --repo "$slug" --body "$body" >/dev/null 2>&1 || {
		_isc_warn "unlock: audit comment failed on #$issue — continuing"
	}

	_isc_info "unlock: #$issue in $slug fully unlocked"
	return 0
}

_isc_unassign_released_issue() {
	local issue="$1"
	local slug="$2"
	local user="$3"
	local unassign_err=""
	local unassign_rc=0

	unassign_err=$(gh issue edit "$issue" --repo "$slug" \
		--remove-assignee "$user" 2>&1 >/dev/null) || unassign_rc=$?
	if [[ $unassign_rc -eq 0 ]]; then
		_isc_info "release: #$issue already outside status:in-review — unassigned $user"
		return 0
	fi
	_isc_warn "release: gh failed to unassign $user from #$issue (rc=$unassign_rc): $unassign_err"
	return 0
}

_isc_release_legacy_in_review_or_unassigned() {
	local issue="$1"
	local slug="$2"
	local user="$3"
	local unassign="$4"
	local in_review_rc=0

	_isc_has_label "$issue" "$slug" "status:in-review" || in_review_rc=$?
	if [[ $in_review_rc -eq 0 ]]; then
		return 2
	fi
	if [[ $in_review_rc -eq 2 ]]; then
		_isc_warn "release: could not read labels for #$issue — preserving ownership state"
		return 1
	fi
	if [[ $unassign -eq 0 ]]; then
		_isc_info "release: #$issue not in an active interactive status — no-op"
		_isc_delete_stamp "$issue" "$slug"
		return 0
	fi
	_isc_unassign_released_issue "$issue" "$slug" "$user"
	_isc_delete_stamp "$issue" "$slug"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: release
# -----------------------------------------------------------------------------
# Transition an interactive status:claimed ownership record to status:available.
#
# Arguments:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   [--unassign] = also remove self from assignees
#
# Behaviour:
#   - Idempotent: when the label is not set, only a requested unassignment runs.
#   - Offline or unreadable gh: warn and preserve the stamp and remote state.
#
# Exit: 0 always.
_isc_release_stamp_pid() {
	local issue="$1"
	local slug="$2"
	local reason="${3:-}"
	[[ -n "$reason" ]] || return 0
	jq -r '.pid // empty' "$(_isc_stamp_path "$issue" "$slug")" 2>/dev/null || true
	return 0
}

_isc_cmd_release() {
	local issue="" slug="" unassign=0 reason=""

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--unassign)
			unassign=1
			shift
			;;
		--reason)
			reason="${2:-}"
			shift
			[[ $# -gt 0 ]] && shift
			;;
		-h | --help)
			_isc_cmd_help
			return 0
			;;
		*)
			if [[ -z "$issue" ]]; then
				issue="$arg"
			elif [[ -z "$slug" ]]; then
				slug="$arg"
			else
				_isc_warn "unexpected argument: $arg (ignored)"
			fi
			shift
			;;
		esac
	done

	if [[ -z "$issue" || -z "$slug" ]]; then
		_isc_err "release: <issue> and <slug> are required"
		return 2
	fi

	if [[ ! "$issue" =~ ^[0-9]+$ ]]; then
		_isc_err "release: <issue> must be numeric (got: $issue)"
		return 2
	fi

	local user
	if ! user=$(_isc_resolve_manageable_user "release" "$issue" "$slug" \
		"gh offline — stamp deleted locally, label unchanged on #$issue"); then
		return 0
	fi

	# Idempotency: release status:claimed and legacy status:in-review records.
	# `_isc_has_claimed` returns 0 = present, 1 = absent, 2 = lookup failed;
	# capture rc with `|| has_rc=$?` so `set -e` does not propagate it.
	local has_rc=0
	_isc_has_claimed "$issue" "$slug" || has_rc=$?
	if [[ $has_rc -eq 1 ]]; then
		local legacy_rc=0
		_isc_release_legacy_in_review_or_unassigned "$issue" "$slug" "$user" "$unassign" || legacy_rc=$?
		case "$legacy_rc" in
		0 | 1) return 0 ;;
		2) ;;
		esac
	fi
	if [[ $has_rc -eq 2 ]]; then
		_isc_warn "release: could not read labels for #$issue — preserving ownership state"
		return 0
	fi

	# Bash 3.2 empty-array guard — see reference/bash-compat.md.
	local -a extra_flags=()
	if [[ $unassign -eq 1 && -n "$user" ]]; then
		extra_flags+=(--remove-assignee "$user")
	fi

	# GH#21805: apply status:done for closed issues instead of
	# status:available (meaningless on closed issues). Fail-open on errors.
	local _target_status="available"
	if _isc_issue_is_closed "$issue" "$slug"; then
		_target_status="done"
	fi

	# Capture stderr so failures surface with the actual gh error message
	# rather than being silently swallowed. Previously >/dev/null 2>&1 hid
	# the root cause of stuck-claim incidents (GH#21057).
	local _stamp_pid
	_stamp_pid=$(_isc_release_stamp_pid "$issue" "$slug" "$reason")
	local _set_status_err
	_set_status_err=$(set_issue_status "$issue" "$slug" "$_target_status" \
		${extra_flags[@]+"${extra_flags[@]}"} 2>&1 >/dev/null)
	local _set_status_rc=$?
	if [[ $_set_status_rc -eq 0 ]]; then
		# Automatic releases must leave an audit comment (GH#40572).
		[[ -z "$reason" ]] || _isc_post_release_comment "$issue" "$slug" "$reason" "$_stamp_pid"
		_isc_delete_stamp "$issue" "$slug"
		_isc_info "release: #$issue → status:$_target_status"
		return 0
	fi
	_isc_warn "release: gh failed on #$issue (rc=$_set_status_rc): $_set_status_err"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: status
# -----------------------------------------------------------------------------
# Print active claims from the stamp directory. With <issue>: exit 0 if this
# user holds a claim on that issue, 1 otherwise.
#
# Output is human-readable on stdout so the agent can parse it.
_isc_cmd_status() {
	local target_issue="${1:-}"

	if [[ ! -d "$CLAIM_STAMP_DIR" ]]; then
		if [[ -n "$target_issue" ]]; then
			return 1
		fi
		printf 'No active interactive claims.\n'
		return 0
	fi

	local found=0
	local stamp
	local local_host
	local_host=$(hostname 2>/dev/null || echo "unknown")
	for stamp in "$CLAIM_STAMP_DIR"/*.json; do
		[[ -f "$stamp" ]] || continue
		local issue slug worktree claimed pid hostname user
		issue=$(jq -r '.issue // empty' "$stamp" 2>/dev/null || echo "")
		slug=$(jq -r '.slug // empty' "$stamp" 2>/dev/null || echo "")
		worktree=$(jq -r '.worktree_path // empty' "$stamp" 2>/dev/null || echo "")
		claimed=$(jq -r '.claimed_at // empty' "$stamp" 2>/dev/null || echo "")
		pid=$(jq -r '.pid // empty' "$stamp" 2>/dev/null || echo "")
		hostname=$(jq -r '.hostname // empty' "$stamp" 2>/dev/null || echo "")
		user=$(jq -r '.user // empty' "$stamp" 2>/dev/null || echo "")

		if [[ -z "$issue" || -z "$slug" ]]; then
			continue
		fi

		if [[ -n "$target_issue" && "$issue" != "$target_issue" ]]; then
			continue
		fi

		# Same-host owners are verifiable; mark dead ones so stale stamps are
		# not presented as active claims (GH#33873).
		local liveness=""
		if [[ "$pid" =~ ^[0-9]+$ && "$hostname" == "$local_host" ]]; then
			local stored_hash stored_start
			stored_hash=$(jq -r '.owner_argv_hash // empty' "$stamp" 2>/dev/null || echo "")
			stored_start=$(jq -r '.owner_start_token // empty' "$stamp" 2>/dev/null || echo "")
			liveness=" (owner dead)"
			if _isc_stamp_owner_alive "$pid" "${WORKER_PROCESS_PATTERN:-}" "$stored_hash" "$stored_start" "$claimed"; then
				liveness=" (owner alive)"
			fi
		fi

		found=1
		printf '#%s in %s\n' "$issue" "$slug"
		printf '  user:     %s\n' "${user:-unknown}"
		printf '  worktree: %s\n' "${worktree:-unknown}"
		printf '  claimed:  %s\n' "${claimed:-unknown}"
		printf '  pid:      %s on %s%s\n' "${pid:-unknown}" "${hostname:-unknown}" "$liveness"
	done

	if [[ $found -eq 0 ]]; then
		if [[ -n "$target_issue" ]]; then
			return 1
		fi
		printf 'No active interactive claims.\n'
	fi
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: write-stamp (t2943)
# -----------------------------------------------------------------------------
# Write a crash-recovery stamp WITHOUT performing any GitHub status transitions.
#
# Used by `_auto_assign_issue` in claim-task-id-issue.sh to atomically record
# a stamp at the moment of self-assign, closing the gap where `_auto_assign_issue`
# self-assigned but the subsequent `_interactive_session_auto_claim_new_task`
# call failed before writing the stamp (API error, carve-out mismatch, etc.).
#
# The full `claim` subcommand still runs afterwards and overwrites the stamp
# with the status:in-review transition, worktree path, etc. — this is the
# safety-net write that ensures no stampless claim exists if `claim` fails.
#
# Arguments:
#   <issue> — GitHub issue number (numeric)
#   <slug>  — owner/repo slug
#
# worktree_path is left empty; the subsequent `claim` call overwrites the stamp
# with full lifecycle info (status:in-review, worktree, etc.).
#
# Returns 0 always (best-effort, non-blocking).
_isc_cmd_write_stamp() {
	# Require exactly <issue> and <slug>. Check arg count before using $1/$2
	# so set -u does not trigger on positional params when called with no args.
	if [[ $# -lt 2 ]]; then
		_isc_err "write-stamp: <issue> and <slug> are required"
		return 2
	fi
	local issue="$1"
	local slug="$2"

	if [[ ! "$issue" =~ ^[0-9]+$ ]]; then
		_isc_err "write-stamp: <issue> must be numeric (got: $issue)"
		return 2
	fi

	# Resolve the current user — best-effort; stamp is still useful without it.
	local user
	user=$(_isc_current_user 2>/dev/null || echo "")

	# worktree_path is always empty for the primary write-stamp caller
	# (_auto_assign_issue) — the full `claim` that follows records the path.
	_isc_write_stamp "$issue" "$slug" "" "$user"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: branch-has-active-claim (t2916/GH#21074)
# -----------------------------------------------------------------------------
# Thin CLI wrapper around the sourceable `_isc_branch_has_active_claim` helper
# in interactive-session-helper-stamp.sh. Lets shell consumers (worktree
# cleanup paths, pulse-cleanup) check claim state via subprocess invocation
# without sourcing the entire orchestrator graph.
#
# Stdout: silent (exit code carries the answer).
# Stderr: silent on success; one warn line on parse failure.
# Exit:
#   0 — branch's issue has an active claim (stamp present, PID alive)
#   1 — no active claim (no stamp, no parseable issue, or stamp is stale)
#   2 — usage error (no branch supplied)
_isc_cmd_branch_has_active_claim() {
	if [[ $# -lt 1 ]]; then
		_isc_err "branch-has-active-claim: <branch> is required"
		return 2
	fi
	# Delegate to the sourceable helper. It does its own arg parsing
	# (--worktree PATH, --worktree=PATH) and exit-code contract, so we
	# pass through verbatim.
	if _isc_branch_has_active_claim "$@"; then
		return 0
	fi
	return 1
}
