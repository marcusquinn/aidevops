#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dispatch-brief-scope.sh — self-healing for missing_files_scope brief
# holds (GH#32689).
#
# The pre-claim scope gate (GH#32531/GH#32598) holds auto-dispatch briefs that
# lack a canonical Files Scope. Two gaps turned that gate into manual toil:
#   1. Briefs with explicit "Files to Modify" EDIT:/NEW: declarations were held
#      even though brief-readiness-helper.sh scope-normalize derives the exact
#      canonical scope from them (claim-task-id.sh already normalizes).
#   2. status:blocked never cleared after the brief owner repaired the body.
#
# This module is sourced by pulse-dispatch-core.sh. Depends on gh, jq,
# gh_issue_edit_safe, gh_issue_comment, set_issue_status,
# repo_allows_pulse_write_actions, and core's _dispatch_brief_hold_body_hash /
# _dispatch_brief_hold_recorded.
#
# Functions in this module (in source order):
#   - _brief_scope_log_block
#   - _brief_scope_author_trusted
#   - _brief_scope_signed_approval_valid
#   - _brief_scope_untrusted_state_file / _deferred / _record
#   - _brief_scope_worker_discovery_enabled
#   - _brief_scope_passes
#   - _brief_scope_normalized_body
#   - _dispatch_brief_scope_self_heal
#   - _brief_scope_hold_is_latest_blocker
#   - _release_repaired_brief_hold
#   - _brief_scope_deadline_reached / _brief_scope_stage_reserve
#   - _release_repaired_brief_holds_repo
#   - release_repaired_brief_holds

[[ -n "${_PULSE_DISPATCH_BRIEF_SCOPE_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_BRIEF_SCOPE_LOADED=1

_BRIEF_SCOPE_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
_BRIEF_SCOPE_HOLD_MARKER='aidevops:brief-hold reason=missing_files_scope'
# Trusted comment content that means something newer than the brief hold owns
# the blocked state (dispatch attempts, worker/watchdog/stale/breaker blocks,
# permission or human holds). Any match after the hold keeps the issue blocked.
_BRIEF_SCOPE_LATER_BLOCKERS='ops:start|status:blocked|Dispatching worker|CLAIM_|Worker Watchdog Kill|Terminal blocker|ACTION REQUIRED|HUMAN_UNBLOCK_REQUIRED|STALE_'

# GH#32979: one reason line per pre-claim block. A durable hold (label present,
# hold comment recorded/posted, body rewritten for next cycle) is an expected
# benign block; everything else is an unscoped brief the pulse cannot hold —
# untrusted author, validator/read/write failure — and needs brief repair.
_brief_scope_log_block() {
	local issue_number="$1"
	local repo_slug="$2"
	local block="$3"
	local reason="missing_worker_context"
	case "$block" in
	status_blocked | self_heal_rewritten | hold_recorded | hold_posted) reason="brief_scope_hold" ;;
	esac
	echo "[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=${reason} signal=brief_scope_${block} issue=#${issue_number} repo=${repo_slug}" >>"${LOGFILE:-/dev/null}"
	return 0
}

# aidevops:trust-boundary — only briefs authored by write-capable collaborators
# may be held, rewritten or released by the pulse; everything else stays on the
# normal external-review path.
_brief_scope_author_trusted() {
	local repo_slug="$1"
	local author="$2"
	local permission=""
	[[ "$author" =~ ^[A-Za-z0-9-]+$ ]] || return 1
	permission=$(gh api "repos/${repo_slug}/collaborators/${author}/permission" --jq '.permission' 2>/dev/null) || return 1
	case "$permission" in admin | maintain | write) ;; *) return 1 ;; esac
	declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 || return 1
	repo_allows_pulse_write_actions "$repo_slug" || return 1
	return 0
}

# GH#37052: an external author's brief that carries a verified signed maintainer
# approval is trusted for worker-owned scope discovery. approval-helper.sh
# verify binds the signature to the CURRENT body/title digests, so an unsigned,
# forged or stale-digest approval returns non-zero. The body is never rewritten
# here (that would invalidate the digest); the worker records the scope itself.
# #aidevops:trust-boundary
_brief_scope_signed_approval_valid() {
	local repo_slug="$1"
	local issue_number="$2"
	local helper="${BRIEF_SCOPE_APPROVAL_HELPER:-${_BRIEF_SCOPE_SCRIPT_DIR}/approval-helper.sh}"
	local result=""
	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1
	[[ -f "$helper" ]] || return 1
	declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 || return 1
	repo_allows_pulse_write_actions "$repo_slug" || return 1
	result=$(bash "$helper" verify "$issue_number" "$repo_slug" 2>/dev/null) || return 1
	[[ "$result" == "VERIFIED" ]] || return 1
	return 0
}

# GH#37052: unchanged untrusted bodies are not re-evaluated every pass. The
# marker records the body hash; any body edit changes the hash and re-arms the
# check. TTL (default 900s) bounds how long a freshly posted approval waits.
_brief_scope_untrusted_state_file() {
	local repo_slug="$1"
	local issue_number="$2"
	local dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/brief-scope-untrusted"
	printf '%s/%s-%s\n' "$dir" "${repo_slug//\//_}" "$issue_number"
	return 0
}

# Returns 0 when this exact body was already found untrusted within the TTL.
_brief_scope_untrusted_deferred() {
	local repo_slug="$1"
	local issue_number="$2"
	local body_hash="$3"
	local ttl="${PULSE_BRIEF_SCOPE_UNTRUSTED_DEFER_SECS:-900}"
	local file="" recorded_hash="" recorded_at="" now=0
	file=$(_brief_scope_untrusted_state_file "$repo_slug" "$issue_number")
	[[ -f "$file" ]] || return 1
	IFS=' ' read -r recorded_hash recorded_at <"$file" || return 1
	[[ "$recorded_hash" == "$body_hash" && "$recorded_at" =~ ^[0-9]+$ ]] || return 1
	now=$(date +%s)
	[[ $((now - recorded_at)) -lt "$ttl" ]] || return 1
	return 0
}

_brief_scope_untrusted_record() {
	local repo_slug="$1"
	local issue_number="$2"
	local body_hash="$3"
	local file=""
	file=$(_brief_scope_untrusted_state_file "$repo_slug" "$issue_number")
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	printf '%s %s\n' "$body_hash" "$(date +%s)" >"$file" 2>/dev/null || true
	return 0
}

# GH#33243: trusted briefs without a derivable canonical scope dispatch and the
# worker records the scope before editing (reference/worker-discipline.md
# "Missing Files Scope"). Set AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY=0 to restore
# the brief-author hold.
_brief_scope_worker_discovery_enabled() {
	[[ "${AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY:-1}" == "0" ]] && return 1
	return 0
}

# Same validator the pre-claim gate uses, so release and hold never disagree.
_brief_scope_passes() {
	local issue_number="$1"
	local issue_body="$2"
	"${_BRIEF_SCOPE_SCRIPT_DIR}/pre-dispatch-validator-helper.sh" scope-check \
		"$issue_number" "$issue_body" 1 >/dev/null 2>&1
	return $?
}

# Print the normalized body when explicit author declarations derive a canonical
# scope that passes the gate. Pure and local: no GitHub calls.
_brief_scope_normalized_body() {
	local issue_number="$1"
	local issue_body="$2"
	local normalized=""
	normalized=$(bash "${_BRIEF_SCOPE_SCRIPT_DIR}/brief-readiness-helper.sh" \
		scope-normalize "$issue_body" 2>/dev/null) || return 1
	[[ -n "$normalized" && "$normalized" != "$issue_body" ]] || return 1
	_brief_scope_passes "$issue_number" "$normalized" || return 1
	printf '%s' "$normalized"
	return 0
}

# Rewrite a trusted body with its normalized canonical scope, at most once per
# original body hash so an external body sync cannot cause edit churn.
# Returns 0 when the body was rewritten, 1 when the caller must hold instead.
_dispatch_brief_scope_self_heal() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body="$3"
	local normalized="" body_hash="" marker="" recorded_rc=0 body_file="" note_file=""
	normalized=$(_brief_scope_normalized_body "$issue_number" "$issue_body") || return 1
	body_hash=$(_dispatch_brief_hold_body_hash "$issue_body") || return 1
	marker="<!-- aidevops:brief-scope-normalized body=${body_hash} -->"
	_dispatch_brief_hold_recorded "$issue_number" "$repo_slug" "$marker" || recorded_rc=$?
	# 0 = this exact body was normalized before and came back; 2 = unreadable.
	[[ "$recorded_rc" -eq 1 ]] || return 1
	body_file=$(mktemp) || return 1
	printf '%s\n' "$normalized" >"$body_file"
	if ! gh_issue_edit_safe "$issue_number" --repo "$repo_slug" --body-file "$body_file" >/dev/null 2>&1; then
		rm -f "$body_file"
		return 1
	fi
	rm -f "$body_file"
	note_file=$(mktemp) || return 0
	aidevops_ops_marker brief-scope-normalized >"$note_file" || return 1
	# shellcheck disable=SC2016 # literal Markdown backticks, not expansions
	printf '%s\nBrief scope normalized: appended a canonical Files Scope derived from the explicit `EDIT:`/`NEW:` declarations in Files to Modify (line ranges dropped). Edit that section if the intended write surface differs.\n' \
		"$marker" >>"$note_file"
	gh_issue_comment "$issue_number" --repo "$repo_slug" --body-file "$note_file" >/dev/null 2>&1 || true
	rm -f "$note_file"
	echo "[dispatch_with_dedup] Brief scope normalized for #${issue_number} in ${repo_slug}; dispatch resumes next cycle (GH#32689)" >>"${LOGFILE:-/dev/null}"
	return 0
}

# Returns 0 only when the most recent trusted missing_files_scope hold is still
# the newest blocking/dispatch signal on the issue.
_brief_scope_hold_is_latest_blocker() {
	local repo_slug="$1"
	local issue_number="$2"
	local comments_json="" verdict=""
	comments_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	verdict=$(printf '%s' "$comments_json" | jq -r \
		--arg hold "$_BRIEF_SCOPE_HOLD_MARKER" --arg later "$_BRIEF_SCOPE_LATER_BLOCKERS" '
		arrays
		| (if ([.[0]? | arrays] | length) > 0 then add else . end)
		| map(select((.author_association // "") | IN("OWNER", "MEMBER", "COLLABORATOR")) | (.body // ""))
		| . as $bodies
		| ([range(0; length) | select($bodies[.] | contains($hold))] | last) as $i
		| if $i == null then "absent"
		  elif any($bodies[($i + 1):][]; test($later)) then "superseded"
		  else "brief-hold" end
	' 2>/dev/null) || return 1
	[[ "$verdict" == "brief-hold" ]]
	return $?
}

# Release one held issue whose brief is now scoped, deterministically
# normalizable, or (GH#33243) eligible for worker-owned scope discovery. With
# discovery disabled, still-unscoped bodies return before any GitHub call.
_release_repaired_brief_hold() {
	local repo_slug="$1"
	local issue_number="$2"
	local issue_body="$3"
	local author="$4"
	local mode="discovery"
	if _brief_scope_passes "$issue_number" "$issue_body"; then
		mode="scoped"
	elif _brief_scope_normalized_body "$issue_number" "$issue_body" >/dev/null; then
		mode="normalize"
	elif ! _brief_scope_worker_discovery_enabled; then
		return 1
	fi
	_brief_scope_hold_is_latest_blocker "$repo_slug" "$issue_number" || return 1
	_brief_scope_author_trusted "$repo_slug" "$author" || return 1
	if [[ "$mode" == "normalize" ]]; then
		_dispatch_brief_scope_self_heal "$issue_number" "$repo_slug" "$issue_body" || return 1
	fi
	set_issue_status "$issue_number" "$repo_slug" available >/dev/null || return 1
	if [[ "$mode" == "discovery" ]]; then
		echo "[pulse-wrapper] brief-hold-release: #${issue_number} in ${repo_slug} — no canonical Files Scope; released for worker-owned scope discovery; status:blocked → status:available (GH#33243)" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	echo "[pulse-wrapper] brief-hold-release: #${issue_number} in ${repo_slug} — brief now has a canonical Files Scope; status:blocked → status:available (GH#32689)" >>"${LOGFILE:-/dev/null}"
	return 0
}

# GH#38178: cooperative deadline check (helpers from pulse-simplification-review.sh,
# GH#38171). Without the helpers or a stage deadline the stage never yields.
_brief_scope_deadline_reached() {
	local reserve="$1"
	declare -F _pulse_scanner_deadline_reached >/dev/null 2>&1 || return 1
	_pulse_scanner_deadline_reached "$reserve"
	return $?
}

# Reserve sized to the real watchdog window (a quarter of it, capped).
_brief_scope_stage_reserve() {
	local configured="${AIDEVOPS_BRIEF_HOLD_RELEASE_STAGE_RESERVE_SECONDS:-5}"
	[[ "$configured" =~ ^[0-9]+$ ]] || configured=5
	if declare -F _pulse_scanner_effective_reserve >/dev/null 2>&1; then
		_pulse_scanner_effective_reserve "$configured" "$(date +%s)"
		return 0
	fi
	printf '%s\n' "$configured"
	return 0
}

# Args: $1 repo slug, $2 optional deadline reserve seconds (GH#38178).
# Stdout: number of holds released. Stops before the next candidate once the
# stage deadline is near; the caller then yields before the next repo.
_release_repaired_brief_holds_repo() {
	local repo_slug="$1"
	local reserve="${2:-}"
	local limit="${PULSE_BRIEF_HOLD_RELEASE_LIMIT:-30}"
	local issues_json="" count=0 idx=0 released=0 row="" number="" body="" author=""
	declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 || return 0
	repo_allows_pulse_write_actions "$repo_slug" || return 0
	issues_json=$(gh issue list --repo "$repo_slug" --state open \
		--label auto-dispatch --label status:blocked --limit "$limit" \
		--json number,body,author,labels 2>/dev/null) || return 0
	# Dependency, permission, review and explicit holds have their own owners.
	issues_json=$(printf '%s' "$issues_json" | jq -c '
		[.[] | select(([.labels[]?.name] | any(
			(startswith("needs-") and (startswith("needs-secret:") | not)) or startswith("blocked-by:") or
			. == "hold-for-review" or . == "no-auto-dispatch" or . == "lockdown")) | not)
		| select((.body // "") | test("(?im)^[[:space:]]*(- )?blocked[- ]by:") | not)]
	' 2>/dev/null) || return 0
	count=$(printf '%s' "$issues_json" | jq 'length' 2>/dev/null) || count=0
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	while [[ "$idx" -lt "$count" ]]; do
		if [[ -n "$reserve" ]] && _brief_scope_deadline_reached "$reserve"; then
			break
		fi
		row=$(printf '%s' "$issues_json" | jq -c --argjson i "$idx" '.[$i]') || break
		idx=$((idx + 1))
		number=$(printf '%s' "$row" | jq -r '.number // empty')
		[[ "$number" =~ ^[0-9]+$ ]] || continue
		body=$(printf '%s' "$row" | jq -r '.body // ""')
		author=$(printf '%s' "$row" | jq -r '.author.login // ""')
		if _release_repaired_brief_hold "$repo_slug" "$number" "$body" "$author"; then
			released=$((released + 1))
		fi
	done
	printf '%s\n' "$released"
	return 0
}

# Pulse stage: iterate the dependency-graph repo set built earlier in the cycle.
# GH#38178: the stage runs in a 12 s housekeeping slice, so it rotates repos
# from a cursor and yields (rc 0) before the watchdog deadline; every repo is
# visited across successive runs instead of the first sorted repo forever.
release_repaired_brief_holds() {
	local cache_file="${DEP_GRAPH_CACHE_FILE:-}"
	local cursor_file="${AIDEVOPS_BRIEF_HOLD_RELEASE_CURSOR_DIR:-${HOME:-}/.aidevops/logs/brief-hold-release-scanner}/repo.cursor"
	local slugs="" slug="" released="" total=0 visited=0 yielded=0 reserve=""
	[[ -n "$cache_file" && -f "$cache_file" ]] || return 0
	slugs=$(jq -r '.repos | keys[]' "$cache_file" 2>/dev/null) || return 0
	if declare -F _pulse_scanner_rotated_slugs >/dev/null 2>&1; then
		slugs=$(_pulse_scanner_rotated_slugs "$cursor_file" "$slugs")
	fi
	reserve=$(_brief_scope_stage_reserve)
	while IFS= read -r slug; do
		[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || continue
		if _brief_scope_deadline_reached "$reserve"; then
			yielded=1
			break
		fi
		if declare -F _pulse_scanner_mark_started >/dev/null 2>&1; then
			_pulse_scanner_mark_started "$cursor_file" "$slug"
		fi
		visited=$((visited + 1))
		released=$(_release_repaired_brief_holds_repo "$slug" "$reserve") || released=0
		[[ "$released" =~ ^[0-9]+$ ]] && total=$((total + released))
	done <<<"$slugs"
	if [[ "$total" -gt 0 ]]; then
		echo "[pulse-wrapper] brief-hold-release: released ${total} repaired brief hold(s) (GH#32689)" >>"${LOGFILE:-/dev/null}"
	fi
	if [[ "$yielded" -eq 1 ]]; then
		echo "[pulse-wrapper] brief-hold-release: yielded after ${visited} repo(s) (deadline reserve ${reserve}s); rotation cursor kept (GH#38178)" >>"${LOGFILE:-/dev/null}"
	fi
	return 0
}
