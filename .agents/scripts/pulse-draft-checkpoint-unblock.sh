#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# pulse-draft-checkpoint-unblock.sh — GH#36028: return an issue that a worker
# release projected status:blocked while its draft PR stayed open to
# status:available, so the existing WORKER_DRAFT_CHECKPOINT dispatch route
# (pr-checkpoint-continuation-helper.sh dispatch-stalled) continues the exact
# draft head or records attention.
#
# Before v3.39.89 (GH#36019) a clean/worker_complete release with an open
# draft projected status:blocked. The dispatch candidate filter skips
# status:blocked and the stale-blocked sweep resolves only dependency blocks,
# so those drafts were never continued, merged or surfaced. Runners on older
# versions keep producing that state until they update.
#
# Every write requires trusted evidence that the block is that projection and
# nothing else; any unreadable or ambiguous read means no write:
#   - an open issue with status:blocked (plus available during retry), without a
#     protective label;
#   - exactly one open origin:worker draft PR closing it;
#   - the newest trusted CLAIM_RELEASED carries a continuable, non-terminal
#     reason, and no claim or live lease follows it;
#   - the newest `labeled status:blocked` event is that runner's, inside the
#     release projection window;
#   - assignees are only that runner;
#   - no audit marker exists for that release and the per-PR cap is unmet.
#
# GH#40005 also recovers GH#33115's assigned status:in-review projection without
# auto-dispatch. For/Ref links count for this state only. Require a terminal lease
# after release or a ready lease ended by worker_draft_checkpoint (GH#43321),
# the draft author as sole assignee, at least 30 minutes
# since release (PULSE_DRAFT_REVIEW_STALE_SECONDS), and unchanged live evidence.
# Recovery restores auto-dispatch, never readies the PR or launches a new branch.
# GH#42295: with no CLAIM_RELEASED, the newest trusted owner event may instead be
# a terminal lease, or a ready lease expired beyond the same grace period.
#
# Sourced by pulse-merge.sh. Reuses pulse-merge-partial-continuation.sh
# (trusted-comment jq definitions, bounded reads, owned assignees) and the
# shared set_issue_status / gh_issue_comment wrappers.

[[ -n "${_PULSE_DRAFT_CHECKPOINT_UNBLOCK_LOADED:-}" ]] && return 0
_PULSE_DRAFT_CHECKPOINT_UNBLOCK_LOADED=1

_pdcu_dir="${BASH_SOURCE[0]%/*}"
[[ "$_pdcu_dir" == "${BASH_SOURCE[0]}" ]] && _pdcu_dir="."
# shellcheck source=./pulse-merge-partial-continuation.sh
# shellcheck disable=SC1091  # sibling module resolved at runtime
source "${_pdcu_dir}/pulse-merge-partial-continuation.sh"
unset _pdcu_dir

_PDCU_MARKER_KIND="draft-checkpoint-unblock"
# Continuable release reasons: pr-checkpoint-continuation-helper.sh
# _PCC_STALL_RELEASE_PATTERN without the classes that keep or transfer
# ownership. Terminal-blocker classes stay held (GH#34775); ownership loss
# preserves a live owner.
_PDCU_RELEASE_REASON_PATTERN='^(no_activity|wall_clock_stale|stale_assignment_reset|worker_draft_checkpoint|worker_noop_zero_output|worker_incomplete_exit|worker_not_launched|worker_failed|crash_during_execution|worker_claim_ready_transition_failed|worker_claim_ready_deferred|temp_dir_recovery|hard_kill_cap_active|clean|worker_complete|watchdog_kill:[A-Za-z0-9_.:-]+|[a-z0-9_]*_stall|[a-z0-9_]*timeout[a-z0-9_]*)$'
_PDCU_HELD_REASON_PATTERN='^(blocked|push_policy_timeout|network_policy_timeout|worker_ownership_lost)$'
# A claim or a non-terminal lease after the release means a newer owner.
_PDCU_LEASE_PATTERN='(^|\n)DISPATCH_LEASE phase='
_PDCU_RELEASED_PATTERN='(^|\n)CLAIM_RELEASED reason='
_PDCU_OWNER_EVENT_PATTERN='(^|\n)(DISPATCH_CLAIM |DISPATCH_LEASE phase=(?!terminal )|Dispatching worker|(> )?Interactive session claimed)'
# `items(what)` accepts one REST page or `gh api --paginate --slurp` pages and
# fails on any other shape, so an unreadable list never reads as empty.
_PDCU_LIST_JQ_DEFS='
	def items(what): if type != "array" then error("unreadable " + what)
		elif (.[0]? | type) == "array" then [.[][]] else . end;
	def timeline: items("timeline")[];
	def labeled: .event == "labeled";
	def target: "status:available";
'
# GH#42493: mirror pr-checkpoint-target-lib.sh::_pr_checkpoint_pr_metadata_is_eligible
# (plus release-approval-required) so intentionally held draft PRs are never
# reopened to status:available only to stall in dedup/persistent_exclusion.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
_PDCU_PR_PROTECTED_JQ_DEFS='
	def pdcu_pr_label_names: [.labels[]? | (.name? // .) | strings];
	def pdcu_pr_protected:
		pdcu_pr_label_names as $names
		| ($names | any(. == "origin:worker-takeover")) as $handed_over
		| ($names | any(
			(. == "origin:interactive" and ($handed_over | not))
			or . == "hold-for-review"
			or . == "no-auto-dispatch"
			or . == "no-takeover"
			or . == "needs-maintainer-review"
			or . == "persistent"
			or . == "release-approval-required"
		));
'

#######################################
# List unprotected projected blocks, or GH#33115 in-review checkpoints.
# Args: $1=repo slug, $2=status (blocked or in-review)
# Stdout: one issue JSON object per line
# Returns: 0 on a readable list (possibly empty), 1 otherwise
#######################################
_pdcu_blocked_issues() {
	local repo_slug="$1" status="${2:-blocked}"
	local issues_json=""
	issues_json=$(_pmpc_gh_read api "repos/${repo_slug}/issues?state=open&labels=status%3A${status}&per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	printf '%s' "$issues_json" | jq -c --arg status "$status" "${_PDCU_LIST_JQ_DEFS}"'
		def names: [.labels[]? | if type == "string" then . else (.name // empty) end];
		items("issues")[]
		| select(.pull_request == null and ((.number | type) == "number"))
		| [names[] | select(startswith("status:"))] as $states
		| select(($states - [target]) == ["status:" + $status])
		| (names | index("auto-dispatch")) as $auto
		| select(if $status == "blocked" then $auto
			elif ($states | index(target)) then
				(.assignees | length == 1) or ((.assignees | length == 0) and $auto)
			else ($auto | not) and (.assignees | length == 1) end)
		| select(names | any(. == "hold-for-review" or . == "no-auto-dispatch"
			or . == "needs-maintainer-review" or . == "needs-maintainer-permissions"
			or . == "persistent" or . == "parent-task") | not)
	' 2>/dev/null || return 1
	return 0
}

#######################################
# Map open origin:worker draft PRs to linked issues.
# Args: $1=repo slug, $2=include non-closing checkpoint references (optional),
#       $3=include protective-label column before head_sha (optional)
# Stdout: "issue<TAB>pr<TAB>head_sha" (default), or
#         "issue<TAB>pr<TAB>protected<TAB>head_sha" when $3 is true
# Returns: 0 on a readable list, 1 otherwise
#######################################
_pdcu_draft_closing_refs() {
	local repo_slug="$1" include_checkpoint="${2:-false}" with_protection="${3:-false}"
	local prs_json=""
	prs_json=$(_pmpc_gh_read api "repos/${repo_slug}/pulls?state=open&per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	printf '%s' "$prs_json" | jq -r --arg slug "$repo_slug" \
		--argjson checkpoint "$include_checkpoint" --argjson with_protection "$with_protection" \
		"${_PDCU_LIST_JQ_DEFS}${_PDCU_PR_PROTECTED_JQ_DEFS}"'
		($slug | ascii_downcase | gsub("[.]"; "\\.")) as $slug_re
		| ("(^|[^a-z0-9_])(close[ds]?|fix(es|ed)?|resolve[ds]?" + (if $checkpoint then "|for|refs?" else "" end) + ")[\\s:]+((" + $slug_re
			+ ")?#|https?://github\\.com/" + $slug_re + "/issues/)(?<n>[0-9]+)") as $ref
		| items("PR list")[]
		| if (type != "object") or ((.number | type) != "number") then error("unreadable PR")
		else . end
		| select(.draft == true and .state == "open")
		| select(any(.labels[]?; .name == "origin:worker"))
		# GitHub only interprets closing keywords against the default branch.
		# Missing branch metadata cannot prove an effective closing reference.
		| select($checkpoint or (((.base.repo.default_branch | type) == "string")
			and ((.base.repo.default_branch | length) > 0) and .base.ref == .base.repo.default_branch))
		| . as $pr
		| ($pr | pdcu_pr_protected) as $protected
		| [(.body // "") | ascii_downcase | match($ref; "g") | .captures[] | select(.name == "n") | .string]
		| unique[]
		| if $with_protection then
			[., ($pr.number | tostring), ($protected | tostring), ($pr.head.sha // "")]
		else
			[., ($pr.number | tostring), ($pr.head.sha // "")]
		end
		| @tsv
	' 2>/dev/null || return 1
	return 0
}

#######################################
# Read the release evidence from trusted issue comments.
# Args: $1=comments JSON (`gh api --paginate --slurp` pages), $2=PR number
# Stdout: "release_id<TAB>reason<TAB>runner<TAB>released_epoch<TAB>pr_markers<TAB>release_marked"
# Returns: 0 when the newest trusted CLAIM_RELEASED has no later owner event,
#          1 otherwise (including unreadable comments)
#######################################
_pdcu_release_evidence() {
	local comments_json="$1"
	local pr_number="$2"
	local evidence=""
	evidence=$(printf '%s' "$comments_json" | jq -r \
		--arg owner "$_PDCU_OWNER_EVENT_PATTERN" --arg released "$_PDCU_RELEASED_PATTERN" \
		--arg marker "kind=${_PDCU_MARKER_KIND} pr=${pr_number} " "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted)
			| {id: ((.id // 0) | tonumber? // 0), created_at, updated_at: (.updated_at // .created_at),
				login: (.user.login // ""), body: (.body // "")}]
		| sort_by(.created_at, .id) as $trusted
		| ([$trusted[] | select(.body | test($released))] | last) as $release
		| if $release == null then empty
		elif any($trusted[]; [.created_at, .id] > [$release.created_at, $release.id]
			and (.body | test($owner))) then empty
		# An edited release is not the record the runner wrote.
		elif $release.updated_at != $release.created_at then empty
		else
			($release.body | capture("(^|\n)CLAIM_RELEASED reason=(?<reason>[^ \n]+)(?<rest>[^\n]*)")) as $line
			| (($line.rest | capture("(^| )runner=(?<r>[A-Za-z0-9._-]+(\\[bot\\])?)") | .r) // $release.login) as $runner
			# The poster must be the runner it names (GH#33850 attention rule).
			| select($runner == $release.login)
			| [($release.id | tostring), $line.reason, $runner,
				($release.created_at | fromdateiso8601 | tostring),
				([$trusted[] | select(.body | contains($marker))] | length | tostring),
				(any($trusted[]; .body | contains($marker + "release=" + ($release.id | tostring) + " ")) | tostring)]
			| @tsv
		end
	' 2>/dev/null) || return 1
	[[ -n "$evidence" ]] || return 1
	printf '%s' "$evidence"
	return 0
}

#######################################
# GH#42295: attempt-ended evidence for the in-review projection when no
# CLAIM_RELEASED was posted. #aidevops:trust-boundary — the newest trusted
# owner event must be an unedited DISPATCH_LEASE that is either phase=terminal,
# or phase=ready whose single expires_at is older than the stale grace period.
# Any later claim, "Dispatching worker" or live lease makes it the newest event
# and rejects the evidence.
# Args: $1=comments JSON
# Stdout: same TSV shape as _pdcu_release_evidence plus a trailing mode field
#         (terminal|expired); released_epoch is the lease creation (terminal)
#         or expiry (expired) time. pr_markers/release_marked use the lease id.
# Returns: 0 when evidence exists, 1 otherwise
#######################################
_pdcu_attempt_end_evidence() {
	local comments_json="$1"
	local pr_number="$2"
	local age="${PULSE_DRAFT_REVIEW_STALE_SECONDS:-1800}" now="" evidence=""
	[[ "$age" =~ ^[1-9][0-9]*$ ]] || age=1800
	now=$(date +%s) || return 1
	evidence=$(printf '%s' "$comments_json" | jq -r --argjson now "$now" --argjson age "$age" \
		--arg marker "kind=${_PDCU_MARKER_KIND} pr=${pr_number} " \
		--arg lease "$_PDCU_LEASE_PATTERN" --arg released "$_PDCU_RELEASED_PATTERN" --arg events "$_PMPC_EVENT_PATTERN" "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted)
			| {id: ((.id // 0) | tonumber? // 0), created_at, updated_at: (.updated_at // .created_at),
				login: (.user.login // ""), body: (.body // "")}]
		| sort_by(.created_at, .id) as $trusted
		| ([$trusted[] | select(.body | test($events))] | last) as $last
		| ([$trusted[] | select(.body | test("(^|\n)(Dispatching worker|DISPATCH_CLAIM )"))] | last) as $start
		# Only a current attempt with no release of any kind (including an
		# edited or held one) may rely on lease-only evidence.
		| if $last == null or $start == null then empty
		elif any($trusted[]; [.created_at, .id] > [$start.created_at, $start.id]
			and (.body | test($released))) then empty
		elif $last.updated_at != $last.created_at then empty
		elif ($last.body | test($lease) | not) then empty
		else
			($last.created_at | fromdateiso8601) as $created
			| (if ($last.body | test($lease + "terminal ")) then
				["terminal", $created]
			elif ($last.body | test($lease + "ready ")) then
				([$last.body | split("\n")[] | select(test("^DISPATCH_LEASE phase="))
					| capture("(^| )expires_at=(?<e>[0-9]+)([ \\r]|$)") | .e | tonumber]) as $exp
				| if ($exp | length) == 1 and $exp[0] > 0 and $exp[0] <= ($now - $age)
					then ["expired", $exp[0]] else empty end
			else empty end) as $mode
			| select($last.login != "")
			| [($last.id | tostring), "attempt_ended_" + $mode[0], $last.login,
				($mode[1] | tostring),
				([$trusted[] | select(.body | contains($marker))] | length | tostring),
				(any($trusted[]; .body | contains($marker + "release=" + ($last.id | tostring) + " ")) | tostring),
				$mode[0]]
			| @tsv
		end
	' 2>/dev/null) || return 1
	[[ -n "$evidence" ]] || return 1
	printf '%s' "$evidence"
	return 0
}

#######################################
# Prove the in-review label was applied by the runner (attempt-ended path,
# where no release comment anchors a time window).
# Args: $1=timeline JSON, $2=runner login
# Returns: 0 when the newest `labeled status:in-review` actor is the runner
#######################################
_pdcu_review_label_by_runner() {
	local timeline_json="$1"
	local runner_login="$2"
	printf '%s' "$timeline_json" | jq -e --arg runner "$runner_login" "${_PDCU_LIST_JQ_DEFS}"'
		[timeline | select(labeled and .label.name? == "status:in-review")]
		| sort_by(.created_at) | last
		| . != null and (.actor.login // "") == $runner
	' >/dev/null 2>&1
	return $?
}

#######################################
# Prove the current status:blocked label came from the release projection.
# Args: $1=timeline JSON (`gh api --paginate --slurp` pages), $2=runner login,
#       $3=release epoch
# Returns: 0 when the newest `labeled status:blocked` event is the runner's
#          and falls inside the window, 1 otherwise
#######################################
_pdcu_block_from_release() {
	local timeline_json="$1"
	local runner_login="$2"
	local released_epoch="$3" status="${4:-blocked}"
	local before="${PULSE_DRAFT_UNBLOCK_WINDOW_BEFORE_SECONDS:-60}"
	local after="${PULSE_DRAFT_UNBLOCK_WINDOW_AFTER_SECONDS:-600}"
	[[ "$before" =~ ^[0-9]+$ ]] || before=60
	[[ "$after" =~ ^[0-9]+$ ]] || after=600
	printf '%s' "$timeline_json" | jq -e --arg runner "$runner_login" --arg label "status:${status}" \
		--argjson released "$released_epoch" --argjson before "$before" --argjson after "$after" \
		"${_PDCU_LIST_JQ_DEFS}"'
		[timeline | select(labeled and .label.name? == $label)]
		| sort_by(.created_at) | last
		| if . == null then false
		else (.actor.login // "") == $runner
			and ((.created_at | fromdateiso8601) - $released) >= (0 - $before)
			and ((.created_at | fromdateiso8601) - $released) <= $after
		end
	' >/dev/null 2>&1
	return $?
}

#######################################
# Build the audit comment.
# Args: $1=PR number, $2=release comment id, $3=release reason, $4=head SHA
# Stdout: comment body
# Returns: 0
#######################################
_pdcu_comment_body() {
	local pr_number="$1"
	local release_id="$2"
	local reason="$3"
	local head_sha="$4"
	printf '%s\n' "<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- aidevops:ops kind=${_PDCU_MARKER_KIND} pr=${pr_number} release=${release_id} -->
Worker draft PR #${pr_number} (head \`${head_sha:-unknown}\`) is still open, but the \`${reason}\` release left a stranded checkpoint with no terminal blocker. Restored \`status:available\` so Pulse continues the exact draft head through the bounded checkpoint continuation, or records attention when that is exhausted. The draft is preserved and still blocks duplicate dispatch.
<!-- ops:end -->"
	return 0
}

_pdcu_read_comments() {
	local repo_slug="$1" issue_num="$2"
	_pmpc_gh_read api "repos/${repo_slug}/issues/${issue_num}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null || return 1
	return 0
}

#######################################
# Post the audit comment once; after a failed write, re-read for the marker
# before one retry so a write that landed server-side is not duplicated.
# Args: $1=repo slug, $2=issue, $3=PR, $4=release id, $5=reason, $6=head SHA
# Returns: 0 when the marker comment exists, 1 otherwise
#######################################
_pdcu_post_audit_comment() {
	local repo_slug="$1" issue_num="$2" pr_number="$3" release_id="$4" reason="$5" head_sha="$6"
	local body="" comments_json="" verdict=""
	body=$(_pdcu_comment_body "$pr_number" "$release_id" "$reason" "$head_sha")
	gh_issue_comment "$issue_num" --repo "$repo_slug" --body "$body" >/dev/null 2>&1 && return 0
	comments_json=$(_pdcu_read_comments "$repo_slug" "$issue_num") || return 1
	verdict=$(printf '%s' "$comments_json" | jq -r \
		--arg marker "kind=${_PDCU_MARKER_KIND} pr=${pr_number} release=${release_id} " "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted) | (.body // "") | contains($marker)]
		| if any then "present" else "absent" end
	' 2>/dev/null) || return 1
	[[ "$verdict" == "present" ]] && return 0
	[[ "$verdict" == "absent" ]] || return 1
	gh_issue_comment "$issue_num" --repo "$repo_slug" --body "$body" >/dev/null 2>&1 && return 0
	return 1
}

#######################################
# Log one decision for an issue.
# Args: $1=repo slug, $2=issue, $3=PR, $4=decision text
# Returns: 0
#######################################
_pdcu_log() {
	local repo_slug="$1" issue_num="$2" pr_number="$3" decision="$4"
	echo "[pulse-wrapper] ${_PDCU_MARKER_KIND}: #${issue_num} draft PR #${pr_number} in ${repo_slug} — ${decision} (GH#36028)" >>"${LOGFILE:-/dev/null}"
	return 0
}

#######################################
# Verify the evidence for one stranded issue and restore it.
# #aidevops:trust-boundary — only OWNER/MEMBER/COLLABORATOR comments count as
# release evidence, and the label actor must be that trusted release runner.
# The hard stop epoch is rechecked after the slow comment/timeline reads and
# before any write, so a read that crosses it never restores the candidate.
# Args: $1=repo slug, $2=issue JSON, $3=PR number, $4=PR head SHA, $5=stop epoch
# Returns: 0 when restored, 1 when skipped, 3 when the hard stop prevented a write
#######################################
_pdcu_try_issue() {
	local repo_slug="$1" issue_json="$2" pr_number="$3" head_sha="$4" stop="${5:-0}"
	local now_epoch="" status="${6:-blocked}"
	local issue_num="" comments_json="" evidence="" timeline_json="" assignees="" login=""
	local release_id="" reason="" runner="" released_epoch="" pr_markers="" release_marked="" end_mode=""
	local cap="${PULSE_DRAFT_UNBLOCK_MAX_PER_PR:-3}"
	local -a transition_args=() logins=()
	[[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=3
	issue_num=$(printf '%s' "$issue_json" | jq -r '.number') || return 1
	if ! comments_json=$(_pdcu_read_comments "$repo_slug" "$issue_num"); then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: comments unreadable"
		return 1
	fi
	if ! evidence=$(_pdcu_release_evidence "$comments_json" "$pr_number"); then
		# GH#42295: an in-review checkpoint whose attempt ended without
		# CLAIM_RELEASED may prove the end with a terminal or expired lease.
		if [[ "$status" == in-review ]] &&
			evidence=$(_pdcu_attempt_end_evidence "$comments_json" "$pr_number"); then
			end_mode="${evidence##*$'\t'}"
			evidence="${evidence%$'\t'*}"
		else
			_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: no current trusted worker release"
			return 1
		fi
	fi
	IFS=$'\t' read -r release_id reason runner released_epoch pr_markers release_marked <<<"$evidence"
	# Tab is IFS whitespace, so an empty field would shift the rest: validate all.
	if [[ ! "$release_id" =~ ^[1-9][0-9]*$ || ! "$runner" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ||
		! "$released_epoch" =~ ^[0-9]+$ || ! "$pr_markers" =~ ^[0-9]+$ ||
		! "$release_marked" =~ ^(true|false)$ ]]; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: release evidence unreadable"
		return 1
	fi
	# Attempt-ended evidence carries no release reason to classify.
	if [[ -z "$end_mode" ]] &&
		[[ ! "$reason" =~ $_PDCU_RELEASE_REASON_PATTERN || "$reason" =~ $_PDCU_HELD_REASON_PATTERN ]]; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: release reason ${reason} is held or not continuable"
		return 1
	fi
	if [[ "$release_marked" == true || "$pr_markers" -ge "$cap" ]]; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: already restored for release ${release_id} or per-PR cap ${cap} reached"
		return 1
	fi
	if ! timeline_json=$(_pmpc_gh_read api "repos/${repo_slug}/issues/${issue_num}/timeline?per_page=100" \
		--paginate --slurp 2>/dev/null); then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: timeline unreadable"
		return 1
	fi
	if [[ -n "$end_mode" ]]; then
		if ! _pdcu_review_label_by_runner "$timeline_json" "$runner"; then
			_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept in-review: status:in-review was not applied by the lease owner"
			return 1
		fi
	elif ! _pdcu_block_from_release "$timeline_json" "$runner" "$released_epoch" "$status"; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: status:blocked was not applied by the ${reason} release projection"
		return 1
	fi
	if ! assignees=$(_pmpc_owned_assignees "$issue_json" "$runner" ""); then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: assignee is not the releasing runner"
		return 1
	fi
	if [[ "$status" == in-review ]]; then
		[[ -n "$assignees" ]] || _pdcu_review_owner_removed "$timeline_json" "$runner" || return 1
		if ! _pdcu_review_evidence "$repo_slug" "$issue_json" "$pr_number" "$head_sha" \
			"$comments_json" "$runner" "$released_epoch" "$end_mode" "$reason"; then
			_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept in-review: stale terminal ownership or live checkpoint evidence not proven"
			return 1
		fi
		transition_args+=(--add-label auto-dispatch)
	fi
	if [[ -n "$assignees" ]]; then
		IFS=',' read -r -a logins <<<"$assignees"
		for login in "${logins[@]}"; do
			[[ -n "$login" ]] && transition_args+=(--remove-assignee "$login")
		done
	fi
	now_epoch=$(date +%s) || return 1
	if [[ "$stop" =~ ^[0-9]+$ && "$stop" -gt 0 && "$now_epoch" -ge "$stop" ]]; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept blocked: deadline reached before restoration"
		return 3
	fi
	if ! _pdcu_stage_available "$issue_num" "$repo_slug" "$status"; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "could not stage status:available"
		return 1
	fi
	if ! set_issue_status "$issue_num" "$repo_slug" available \
		${transition_args[@]+"${transition_args[@]}"} >/dev/null 2>&1; then
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "status transition failed"
		return 1
	fi
	_pdcu_post_audit_comment "$repo_slug" "$issue_num" "$pr_number" "$release_id" "$reason" "$head_sha" ||
		_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "restored but the audit comment did not land"
	_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "restored status:available after ${reason} release ${release_id} by ${runner}"
	return 0
}

# GH#43308: set_issue_status removes siblings first. Stage the target before
# even the assignee edits, leaving a selectable overlap on interruption.
_pdcu_stage_available() {
	local issue_num="$1" repo_slug="$2" status="$3"
	ensure_status_labels_exist "$repo_slug" || return 1
	_rest_issue_edit_preserving_deltas "$issue_num" --repo "$repo_slug" \
		--require-label "status:${status}" --add-label status:available || return 1
	return 0
}

# Require the staging actor to have removed the exact review owner afterwards.
_pdcu_review_owner_removed() {
	local timeline_json="$1" runner="$2"
	printf '%s' "$timeline_json" | jq -e --arg runner "$runner" "${_PDCU_LIST_JQ_DEFS}"'
		[timeline | select((labeled and (.label.name == target or .label.name == "status:in-review"))
			or .event == "assigned" or .event == "unassigned")] | .[-2:] |
		.[0].label.name == target and .[0].actor.login != null and
		.[1].event == "unassigned" and .[1].assignee.login == $runner and
		.[1].actor.login == .[0].actor.login
	' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# GH#40005: an assigned checkpoint is not abandoned merely because it is old.
# #aidevops:trust-boundary — require the newest trusted lease to be unedited
# and owned by the runner. GH#43321: checkpoint escalation releases without
# posting a terminal lease. _pdcu_release_evidence already rejects edited
# releases and later claims/non-terminal leases, including same-second races.
# Args: repo, issue JSON, PR, head, comments JSON, runner, release epoch, mode, reason
#######################################
_pdcu_review_evidence() {
	local repo_slug="$1" issue_json="$2" pr_number="$3" head_sha="$4"
	local comments_json="$5" runner="$6" released_epoch="$7" end_mode="${8:-}"
	local reason="${9:-}"
	local issue_num="" age="${PULSE_DRAFT_REVIEW_STALE_SECONDS:-1800}" now="" pr="" live="" fresh="" trusted=""
	[[ "$age" =~ ^[1-9][0-9]*$ ]] || age=1800
	now=$(date +%s) || return 1
	[[ $((now - released_epoch)) -ge "$age" ]] || return 1
	printf '%s' "$comments_json" | jq -e --arg runner "$runner" --argjson released "$released_epoch" \
		--arg lease "$_PDCU_LEASE_PATTERN" --arg reason "$reason" --arg mode "$end_mode" "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted) | select(.body | test($lease))]
		| sort_by(.created_at, .id) | last
		| ($mode == "expired") as $expired
		| . != null and .user.login == $runner and (.updated_at // .created_at) == .created_at
			and (if (.body | test($lease + "ready ")) then
					$expired or ($mode == "" and $reason == "worker_draft_checkpoint"
						and (.created_at | fromdateiso8601) <= $released)
				else ($expired | not) and (.created_at | fromdateiso8601) >= $released
					and (.body | test($lease + "terminal "))
				end)
	' >/dev/null 2>&1 || return 1
	pr=$(_pmpc_gh_read api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null) || return 1
	printf '%s' "$pr" | jq -e --arg runner "$runner" --arg head "$head_sha" --arg state open \
		"${_PDCU_PR_PROTECTED_JQ_DEFS}"'
		.state == $state and .draft == true and .user.login == $runner and .head.sha == $head
		and any(.labels[]?; .name == "origin:worker")
		and (pdcu_pr_protected | not)
	' >/dev/null 2>&1 || return 1
	issue_num=$(printf '%s' "$issue_json" | jq -r '.number') || return 1
	live=$(_pmpc_gh_read api "repos/${repo_slug}/issues/${issue_num}" 2>/dev/null) || return 1
	# Match all labels and assignees, including newly applied protective labels.
	printf '%s' "$live" | jq -e --argjson old "$issue_json" --arg runner "$runner" '
		.state == "open" and ([.labels[].name] | sort) == ([$old.labels[].name] | sort)
		and [.assignees[].login] == [$old.assignees[].login]
		and (.assignees == [] or [.assignees[].login] == [$runner])
	' >/dev/null 2>&1 || return 1
	# Slow PR/issue reads must not hide a newer claim, edited lease or blocker.
	# Compare normalized trusted history only; outsider comments are not authority.
	fresh=$(_pdcu_read_comments "$repo_slug" "$issue_num") || return 1
	trusted=$(printf '%s' "$comments_json" | jq -c "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted)]') || return 1
	fresh=$(printf '%s' "$fresh" | jq -c "${_PMPC_COMMENTS_JQ_DEFS}"'
		[comments[] | select(trusted)]') || return 1
	[[ "$fresh" == "$trusted" ]] || return 1
	return 0
}

#######################################
# GH#36041: rotation cursor. Kept-blocked candidates (held reason, cap reached)
# stay listed, so visiting from the top each sweep let them consume every share
# and starve later candidates. Best effort: an unreadable or unwritable cursor
# only restarts the rotation at the lowest issue number.
# Args: $1=repo slug
# Stdout: cursor file path
# Returns: 0
#######################################
_pdcu_cursor_file() {
	local repo_slug="$1"
	printf '%s/.aidevops/cache/%s-cursor/%s\n' "$HOME" "$_PDCU_MARKER_KIND" "${repo_slug//\//__}"
	return 0
}

#######################################
# Order candidate issues ascending after the cursor, then wrap around.
# Args: $1=issue JSON lines, $2=cursor file
# Stdout: issue JSON lines in visit order
# Returns: 0 on success, 1 when the list cannot be ordered
#######################################
_pdcu_rotated_issues() {
	local issues="$1" cursor_file="$2" cursor=0
	if [[ -r "$cursor_file" ]]; then
		IFS= read -r cursor 2>/dev/null <"$cursor_file" || cursor=0
	fi
	[[ "$cursor" =~ ^[0-9]{1,9}$ ]] || cursor=0
	printf '%s\n' "$issues" | jq -c -s --argjson cursor "$cursor" \
		'sort_by(.number) | (map(select(.number > $cursor)) + map(select(.number <= $cursor)))[]' \
		2>/dev/null || return 1
	return 0
}

#######################################
# Args: $1=cursor file, $2=issue number
# Returns: 0
#######################################
_pdcu_cursor_write() {
	local cursor_file="$1" issue_num="$2"
	mkdir -p "${cursor_file%/*}" 2>/dev/null || return 0
	printf '%s\n' "$issue_num" >"$cursor_file" 2>/dev/null || true
	return 0
}

# Visit a bounded, rotating slice of open worker drafts every pulse cycle.
# Claim validation and the final live read are performed by the claim helper.
_pdcu_sweep_expired_claims() {
	local repo_slug="$1" stop="${2:-0}" refs="" issues="" ordered="" issue_num="" cursor_file="" now=""
	local count=0 cap="${PULSE_CHECKPOINT_CLAIM_SWEEP_LIMIT:-10}"
	[[ "$cap" =~ ^[1-9][0-9]{0,2}$ ]] || cap=10
	[[ "$stop" =~ ^[0-9]+$ ]] || return 1
	now=$(date +%s) || return 1
	[[ "$stop" -eq 0 || "$now" -lt "$stop" ]] || return 3
	refs=$(_pdcu_draft_closing_refs "$repo_slug" true) || return 1
	[[ -n "$refs" ]] || return 0
	issues=$(printf '%s\n' "$refs" | jq -Rn '[inputs | split("\t")[0] | tonumber? | select(. != null)] | unique | .[] | {number:.}' -c) || return 1
	cursor_file="${HOME}/.aidevops/cache/checkpoint-claim-sweep/${repo_slug//\//__}"
	ordered=$(_pdcu_rotated_issues "$issues" "$cursor_file") || return 1
	while IFS= read -r issue_num; do
		[[ "$issue_num" =~ ^[1-9][0-9]*$ ]] || continue
		now=$(date +%s) || return 1
		[[ "$stop" -eq 0 || "$now" -lt "$stop" ]] || return 3
		"${SCRIPT_DIR}/dispatch-claim-helper.sh" sweep-pr-checkpoint-claim "$issue_num" "$repo_slug" "$stop" >>"${LOGFILE:-/dev/null}" 2>&1 || true
		_pdcu_cursor_write "$cursor_file" "$issue_num"
		count=$((count + 1))
		[[ "$count" -lt "$cap" ]] || break
	done < <(printf '%s\n' "$ordered" | jq -r '.number')
	return 0
}

#######################################
# Log the pass outcome when at least one candidate was considered, so a missing
# recovery is diagnosable without logging the many repos that have none.
# Args: $1=repo slug, $2=visited, $3=restored, $4=outcome text
# Returns: 0
#######################################
_pdcu_log_summary() {
	local repo_slug="$1" visited="$2" restored="$3" outcome="$4"
	[[ "$visited" -gt 0 || "$outcome" != complete ]] || return 0
	echo "[pulse-wrapper] ${_PDCU_MARKER_KIND}: ${repo_slug} — ${outcome}: visited=${visited} restored=${restored} (GH#36041)" >>"${LOGFILE:-/dev/null}"
	return 0
}

#######################################
# One bounded pass for a repository on the stale-blocked cadence.
# Costs one REST read when no issue qualifies, two when no draft matches.
# Candidates rotate from a persisted cursor. The pass deadline stops it after
# at least one visit; the optional stop epoch (the sweep's hard stop, default
# the pass deadline) stops it before any read or visit.
# Args: $1=repo slug, $2=deadline epoch, $3=optional stop epoch
# Returns: 0 when every candidate was visited, 3 when the deadline stopped
#          the pass, 1 when a listing was unreadable
#######################################
_pdcu_reconcile_status() {
	local repo_slug="$1" deadline="$2" stop="${3:-$2}" status="${4:-blocked}"
	local issues="" refs="" issue_json="" issue_num="" matches="" pr_number="" pr_protected="" head_sha="" now_epoch=""
	local visited=0 restored=0 cursor_file="" ordered="" try_rc=0
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$deadline" =~ ^[0-9]+$ ]] || return 1
	[[ "$stop" =~ ^[0-9]+$ ]] || stop="$deadline"
	now_epoch=$(date +%s) || return 1
	if [[ "$now_epoch" -ge "$stop" ]]; then
		_pdcu_log_summary "$repo_slug" 0 0 "deadline reached before the blocked-issue listing"
		return 3
	fi
	if ! issues=$(_pdcu_blocked_issues "$repo_slug" "$status"); then
		echo "[pulse-wrapper] ${_PDCU_MARKER_KIND}: ${repo_slug} — pass failed: blocked-issue listing unreadable (GH#36028)" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	[[ -n "$issues" ]] || return 0
	now_epoch=$(date +%s) || return 1
	if [[ "$now_epoch" -ge "$stop" ]]; then
		_pdcu_log_summary "$repo_slug" 0 0 "deadline reached before the open PR listing"
		return 3
	fi
	local checkpoint=false
	[[ "$status" != in-review ]] || checkpoint=true
	if ! refs=$(_pdcu_draft_closing_refs "$repo_slug" "$checkpoint" true); then
		echo "[pulse-wrapper] ${_PDCU_MARKER_KIND}: ${repo_slug} — pass failed: open PR listing unreadable (GH#36028)" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	[[ -n "$refs" ]] || return 0
	cursor_file=$(_pdcu_cursor_file "$repo_slug")
	[[ "$status" != in-review ]] || cursor_file="${cursor_file}-in-review"
	ordered=$(_pdcu_rotated_issues "$issues" "$cursor_file") || ordered="$issues"
	while IFS= read -r issue_json; do
		[[ -n "$issue_json" ]] || continue
		issue_num=$(printf '%s' "$issue_json" | jq -r '.number') || continue
		matches=$(printf '%s\n' "$refs" | awk -F'\t' -v n="$issue_num" '$1 == n')
		[[ -n "$matches" ]] || continue
		# Several drafts claiming one issue are ambiguous: leave them alone.
		[[ "$matches" != *$'\n'* ]] || continue
		IFS=$'\t' read -r _ pr_number pr_protected head_sha <<<"$matches"
		if [[ "$pr_protected" != false ]]; then
			_pdcu_log "$repo_slug" "$issue_num" "$pr_number" "kept ${status}: draft PR carries a protective label"
			continue
		fi
		now_epoch=$(date +%s) || return 1
		if [[ "$now_epoch" -ge "$stop" ]] || { [[ "$visited" -gt 0 ]] && [[ "$now_epoch" -ge "$deadline" ]]; }; then
			_pdcu_log_summary "$repo_slug" "$visited" "$restored" "deadline reached before #${issue_num}; the rest resume next sweep"
			return 3
		fi
		visited=$((visited + 1))
		try_rc=0
		if _pdcu_try_issue "$repo_slug" "$issue_json" "$pr_number" "$head_sha" "$stop" "$status"; then
			restored=$((restored + 1))
		else
			try_rc=$?
		fi
		_pdcu_cursor_write "$cursor_file" "$issue_num"
		if [[ "$try_rc" -eq 3 ]]; then
			_pdcu_log_summary "$repo_slug" "$visited" "$restored" "deadline reached before restoring #${issue_num}; the rest resume next sweep"
			return 3
		fi
	done <<<"$ordered"
	_pdcu_log_summary "$repo_slug" "$visited" "$restored" complete
	return 0
}

# Both projections share the cadence, deadline, audit marker and per-PR cap.
# Rotate the starting status after a partial pass so a backlog of blocks cannot
# consume every bounded share before the in-review checkpoints are considered.
_pm_reconcile_draft_checkpoint_blocks() {
	local repo_slug="$1" deadline="$2" stop="${3:-$2}"
	local cursor_file="" first=0 status="" rc=0
	local -a statuses=(blocked in-review)
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	cursor_file="$(_pdcu_cursor_file "$repo_slug")-status"
	if [[ -r "$cursor_file" ]]; then
		IFS= read -r first <"$cursor_file" || first=0
	fi
	[[ "$first" == 1 ]] && statuses=(in-review blocked)
	for status in "${statuses[@]}"; do
		rc=0
		_pdcu_reconcile_status "$repo_slug" "$deadline" "$stop" "$status" || rc=$?
		if [[ "$rc" -ne 0 ]]; then
			if [[ "$rc" -eq 3 ]]; then
				first=0
				[[ "$status" != blocked ]] || first=1
				_pdcu_cursor_write "$cursor_file" "$first"
			fi
			return "$rc"
		fi
	done
	return 0
}
