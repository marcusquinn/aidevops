#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Shared, head-bound finalization for Pulse feedback routing.

[[ -n "${_PULSE_MERGE_FEEDBACK_FINALIZER_LOADED:-}" ]] && return 0
_PULSE_MERGE_FEEDBACK_FINALIZER_LOADED=1

PULSE_FEEDBACK_ROUTE_DEFERRED_RC=75
PULSE_FEEDBACK_ROUTE_MAINTAINER_RC=76
PULSE_FEEDBACK_ROUTE_HANDLED_RC=77
PULSE_FEEDBACK_ROUTE_CLOSED_STATE="CLOSED"
PULSE_FEEDBACK_ROUTE_HOLD_LABEL="hold-for-review"
PULSE_FEEDBACK_ROUTE_NMR_LABEL="needs-maintainer-review"
PULSE_FEEDBACK_ROUTE_OPEN_STATE="OPEN"
PULSE_FEEDBACK_ROUTE_AVAILABLE_LABEL="status:available"
PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE="array"
PULSE_FEEDBACK_ROUTE_WORKER_TAKEOVER_LABEL="origin:worker-takeover"
PULSE_FEEDBACK_ROUTE_WORKER_ORIGIN_LABEL="origin:worker"
PULSE_FEEDBACK_ROUTE_INTERACTIVE_ORIGIN_LABEL="origin:interactive"
PULSE_FEEDBACK_ROUTE_MARKER_OPEN="<!--"
PULSE_FEEDBACK_ROUTE_REVIEW_STATUS="status:in-review"
PULSE_FEEDBACK_ROUTE_CONVERGE_DELETE_LIMIT=20
PULSE_FEEDBACK_ROUTE_PREMATURE_REASON="prematurely completed with an open unmerged PR"

_PULSE_FEEDBACK_ROUTE_CONTEXT_KIND=""
_PULSE_FEEDBACK_ROUTE_CONTEXT_HEAD=""
_PULSE_FEEDBACK_ROUTE_SUPERSEDE_PRIOR=0

_feedback_route_comments_endpoint() {
	local linked_issue="$1" repo_slug="$2"
	printf '%s/comments?per_page=100' "$(_feedback_route_issue_endpoint "$repo_slug" "$linked_issue")"
	return 0
}

# Re-read ownership at each destructive boundary, independently of the PR's
# original worker provenance. A preserved worker PR can have a live interactive
# repair owner on this runner or another runner (GH#31305).
_feedback_route_owner_allows() {
	local linked_issue="$1"
	local repo_slug="$2"
	local metadata="" comments="" endpoint=""
	local issue_state=""
	local candidates=""
	local trusted=""
	local meta_file="" pages_file="" jq_rc=0
	if ! declare -F _interactive_claim_fence_blocks_dispatch >/dev/null 2>&1; then
		# shellcheck source=interactive-claim-fence.sh
		source "${BASH_SOURCE[0]%/*}/interactive-claim-fence.sh"
	fi
	if _interactive_claim_fence_blocks_dispatch "$linked_issue" "$repo_slug"; then
		return 1
	fi
	metadata=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || return 1
	issue_state=$(printf '%s' "$metadata" | jq -r '.state // empty' 2>/dev/null) || return 1
	[[ "$issue_state" == "open" ]] || return 1
	endpoint=$(_feedback_route_comments_endpoint "$linked_issue" "$repo_slug") || return 1
	comments=$(gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	#aidevops:trust-boundary — a forged claim comment cannot fence another owner.
	# Match comment authors to current assignees, not text attribution, then
	# verify authority independently of the reading token (GH#34605).
	# Pass large payloads via files, not argv: a >128 KiB comment thread hits
	# MAX_ARG_STRLEN and jq never starts (GH#41464). A read failure is a
	# distinct, logged outcome, not "a live owner exists".
	meta_file=$(mktemp) || return 1
	pages_file=$(mktemp) || {
		rm -f "$meta_file"
		return 1
	}
	if ! printf '%s' "$metadata" >"$meta_file" || ! printf '%s' "$comments" >"$pages_file"; then
		rm -f "$meta_file" "$pages_file"
		return 1
	fi
	candidates=$(jq -cn --slurpfile issue_in "$meta_file" --slurpfile pages_in "$pages_file" \
		--arg review_status "$PULSE_FEEDBACK_ROUTE_REVIEW_STATUS" '
		$issue_in[0] as $issue | $pages_in[0] as $pages |
		($issue.assignees | map(.login)) as $owners |
		($pages | if (.[0]? | type) == "array" then add else . end) as $comments |
		[$comments[]?
		 | select(.user.login as $u | $owners | index($u))
		 | select(.user.login as $u | (.body // "") | contains("Interactive session claimed by @" + $u))
		 | select(($issue.labels | map(.name) | any(. == $review_status or . == "status:claimed")))
		 | select((.created_at | fromdateiso8601) as $at | now - $at >= 0 and now - $at < 7200)
		 | {id, created_at, login: .user.login, association: (.author_association // "")}]
	' 2>/dev/null) || jq_rc=$?
	rm -f "$meta_file" "$pages_file"
	if [[ "$jq_rc" -ne 0 ]]; then
		printf 'feedback finalizer: ownership read failed (jq rc=%s) for issue #%s in %s\n' \
			"$jq_rc" "$linked_issue" "$repo_slug" >&2
		return 1
	fi
	# An author whose authority cannot be verified still fences: fail closed.
	trusted=$(_feedback_route_trusted_entries "$repo_slug" <<<"$candidates") || return 1
	printf '%s' "$trusted" | jq -e 'length == 0' >/dev/null 2>&1
	return $?
}

# A live headless worker lease is an owner too. Routing an OPEN PR while its
# worker still pushes strips the worker's assignee and status, races the close
# against the worker's next head, and strands both on a maintainer hold
# (GH#35939, PR #35835). Only exit 1 from the claim helper means "no active
# claim"; a live lease or unreadable state defers until the terminal lease or
# expiry (DISPATCH_READY_LEASE_TTL bounds a dead worker's lease).
_feedback_route_worker_lease_allows() {
	local linked_issue="$1"
	local repo_slug="$2"
	local claim_helper="${BASH_SOURCE[0]%/*}/dispatch-claim-helper.sh"
	local check_rc=0
	[[ -x "$claim_helper" ]] || return 1
	"$claim_helper" check "$linked_issue" "$repo_slug" >/dev/null 2>&1 || check_rc=$?
	[[ "$check_rc" -eq 1 ]] || return 1
	return 0
}

#######################################
# Decide whether a comment author is a trusted repository writer, independently
# of the token that read the comment (GH#34605). GitHub only reports OWNER,
# MEMBER or COLLABORATOR when that relationship is visible, but App installation
# reads report org members as CONTRIBUTOR, so every other association is
# resolved through the cached collaborator-permission API.
# Args: $1=repo_slug, $2=author login, $3=author_association
# Returns: 0=trusted, 1=confirmed untrusted, 2=unknown (callers fail closed).
#######################################
_feedback_route_author_trusted() {
	local repo_slug="$1"
	local login="$2"
	local association="${3:-}"
	local rc=0
	#aidevops:trust-boundary — positive associations are authoritative; absent
	# or downgraded associations require the live permission API.
	case "$association" in
	OWNER | MEMBER | COLLABORATOR) return 0 ;;
	esac
	_feedback_route_actor_is_valid "$login" || return 1
	if ! declare -F _is_collaborator_author >/dev/null 2>&1; then
		# shellcheck source=pulse-merge-author-checks.sh
		source "${BASH_SOURCE[0]%/*}/pulse-merge-author-checks.sh" >/dev/null 2>&1 || return 2
		declare -F _is_collaborator_author >/dev/null 2>&1 || return 2
	fi
	_is_collaborator_author "$login" "$repo_slug" || rc=$?
	case "$rc" in
	0 | 1) return "$rc" ;;
	esac
	return 2
}

#######################################
# Keep only trusted entries from a JSON array of comment summaries.
# Entries carry {login, association} and optionally own=true for this runner's
# own comments (matched by numeric user ID), which need no lookup.
# Args: $1=repo_slug; stdin: JSON array
# Output: JSON array of trusted entries, in input order.
# Returns: 0=all authors resolved, 2=at least one author was unknown (excluded).
#######################################
_feedback_route_trusted_entries() {
	local repo_slug="$1"
	local entries="" index="" login="" association="" own="" rc=0
	local keep="" unknown=0 verdicts="|"
	entries=$(cat)
	[[ -n "$entries" ]] || entries='[]'
	# Unit separator, not tab: IFS whitespace would collapse an empty login.
	while IFS=$'\x1f' read -r index login association own; do
		[[ "$index" =~ ^[0-9]+$ ]] || continue
		if [[ "$own" == "true" ]]; then
			keep="${keep},${index}"
			continue
		fi
		# Memoize per author so one call costs at most one lookup per login.
		if [[ "$verdicts" == *"|${login}:${association}="* ]]; then
			rc="${verdicts#*"|${login}:${association}="}"
			rc="${rc%%|*}"
		else
			rc=0
			_feedback_route_author_trusted "$repo_slug" "$login" "$association" || rc=$?
			verdicts="${verdicts}${login}:${association}=${rc}|"
		fi
		case "$rc" in
		0) keep="${keep},${index}" ;;
		2) unknown=1 ;;
		esac
	done < <(printf '%s' "$entries" | jq -r 'to_entries[]
		| [(.key | tostring), (.value.login // ""), (.value.association // ""),
		   ((.value.own // false) | tostring)]
		| map(gsub("[\u001f\n]"; "")) | join("\u001f")' 2>/dev/null)
	printf '%s' "$entries" | jq -c --arg keep "${keep#,}" '
		($keep | split(",") | map(select(length > 0) | tonumber)) as $kept
		| [to_entries[] | select(.key as $k | $kept | index($k)) | .value]' 2>/dev/null || printf '[]\n'
	[[ "$unknown" -eq 0 ]] || return 2
	return 0
}

_feedback_route_gh_write() {
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout write gh "$@"
		return $?
	fi
	gh "$@"
	return $?
}

_feedback_route_labels_include() {
	local labels="$1"
	local expected_label="$2"
	[[ ",${labels}," == *",${expected_label},"* ]]
	return $?
}

_feedback_route_labels_block_routing() {
	local labels="$1"
	local ignore_hold="${2:-0}"

	if _feedback_route_labels_include "$labels" "no-takeover" \
		|| _feedback_route_labels_include "$labels" "external-contributor" \
		|| _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_NMR_LABEL"; then
		return 0
	fi
	if [[ "$ignore_hold" != "1" ]] \
		&& _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		return 0
	fi
	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_INTERACTIVE_ORIGIN_LABEL" \
		&& ! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_WORKER_TAKEOVER_LABEL"; then
		return 0
	fi
	return 1
}

_feedback_route_labels_allow_worker_route() {
	local labels="$1"
	local ignore_hold="${2:-0}"

	_feedback_route_labels_block_routing "$labels" "$ignore_hold" && return 1
	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_WORKER_ORIGIN_LABEL" \
		|| _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_WORKER_TAKEOVER_LABEL"; then
		return 0
	fi
	return 1
}

_feedback_route_terminal_label_for_kind() {
	local kind="$1"
	case "$kind" in
	review) printf '%s\n' 'review-routed-to-issue' ;;
	conflict) printf '%s\n' 'conflict-feedback-routed' ;;
	ci) printf '%s\n' 'ci-feedback-routed' ;;
	*) return 1 ;;
	esac
	return 0
}

_feedback_route_body_has_other_head_evidence() {
	local issue_body="$1"
	local kind="$2"
	local pr_number="$3"
	local start_marker="$4"
	local completion_marker="$5"
	local start_prefix="${PULSE_FEEDBACK_ROUTE_MARKER_OPEN} feedback-route:start:${kind}:PR${pr_number}:SHA"
	local completion_prefix="${PULSE_FEEDBACK_ROUTE_MARKER_OPEN} feedback-route:complete:${kind}:PR${pr_number}:SHA"
	local start_lines=""
	local completion_lines=""

	# No early-exit pipe readers: callers run under pipefail, and a grep -q that
	# exits mid-body turns a match into SIGPIPE 141 (GH#36235). An empty capture
	# must not reach grep -v, which would match the here-string's empty line.
	start_lines=$(grep -F -- "$start_prefix" <<<"$issue_body") || start_lines=""
	if [[ -n "$start_lines" ]] && grep -qvF -- "$start_marker" <<<"$start_lines"; then
		return 0
	fi
	completion_lines=$(grep -F -- "$completion_prefix" <<<"$issue_body") || completion_lines=""
	if [[ -n "$completion_lines" ]] && grep -qvF -- "$completion_marker" <<<"$completion_lines"; then
		return 0
	fi
	return 1
}

_feedback_route_issue_endpoint() {
	local repo_slug="$1"
	local linked_issue="$2"
	printf 'repos/%s/issues/%s' "$repo_slug" "$linked_issue"
	return 0
}

_feedback_route_release_marker() {
	local kind="$1"
	local pr_number="$2"
	local expected_head="$3"
	printf '<!-- feedback-route:dispatch-release:%s:PR%s:SHA%s -->' \
		"$kind" "$pr_number" "$expected_head"
	return 0
}

_feedback_route_release_comments() {
	local linked_issue="$1"
	local repo_slug="$2"
	local marker="$3"
	local endpoint=""
	endpoint=$(_feedback_route_comments_endpoint "$linked_issue" "$repo_slug") || return 1
	local comments_json=""
	local candidates=""
	# #aidevops:trust-boundary — only trusted automation comments can satisfy or
	# win release-marker convergence; copied markers from untrusted users do not.
	# Authority is verified independently of the reading token (GH#34605);
	# authors that cannot be verified are excluded.
	# shellcheck disable=SC2016 # $marker is a jq variable supplied below.
	local filter='[
		(if type == $array_type and ((.[0]? | type) == $array_type) then .[] else . end)[]?
		| select((.body // "") | startswith("CLAIM_RELEASED reason=feedback_route_") and contains($marker))
		| {id, created_at, login: (.user.login // ""), association: (.author_association // "")}
	] | sort_by([.created_at, .id])'

	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		comments_json=$(_gh_with_timeout read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	else
		comments_json=$(gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	fi
	candidates=$(printf '%s' "$comments_json" | jq -c --arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" \
		--arg marker "$marker" "$filter" 2>/dev/null) || return 1
	_feedback_route_trusted_entries "$repo_slug" <<<"$candidates" || true
	return 0
}

_feedback_route_release_exists() {
	local linked_issue="$1"
	local repo_slug="$2"
	local marker="$3"
	local comments_json=""

	comments_json=$(_feedback_route_release_comments "$linked_issue" "$repo_slug" "$marker") || return 1
	printf '%s' "$comments_json" | jq -e 'length > 0' >/dev/null 2>&1
	return $?
}

_feedback_route_reconcile_release_comments() {
	local linked_issue="$1"
	local repo_slug="$2"
	local marker="$3"
	local comments_json=""
	local duplicate_id=""

	comments_json=$(_feedback_route_release_comments "$linked_issue" "$repo_slug" "$marker") || return 1
	while IFS= read -r duplicate_id; do
		[[ "$duplicate_id" =~ ^[0-9]+$ ]] || continue
		_feedback_route_gh_write api "repos/${repo_slug}/issues/comments/${duplicate_id}" \
			--method DELETE >/dev/null 2>&1 || true
	done < <(printf '%s' "$comments_json" | jq -r '.[1:][]?.id' 2>/dev/null)
	return 0
}

_feedback_route_release_dispatch_claim() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local marker=""
	local comment_body=""
	local comment_status=0

	marker=$(_feedback_route_release_marker "$kind" "$pr_number" "$expected_head")
	if _feedback_route_release_exists "$linked_issue" "$repo_slug" "$marker"; then
		_feedback_route_reconcile_release_comments "$linked_issue" "$repo_slug" "$marker" || true
		return 0
	fi
	comment_body="CLAIM_RELEASED reason=feedback_route_${kind} runner=pulse ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
${marker}"
	if declare -F gh_issue_comment >/dev/null 2>&1; then
		gh_issue_comment "$linked_issue" --repo "$repo_slug" --body "$comment_body" >/dev/null 2>&1 || comment_status=$?
	else
		_feedback_route_gh_write issue comment "$linked_issue" --repo "$repo_slug" \
			--body "$comment_body" >/dev/null 2>&1 || comment_status=$?
	fi
	[[ "$comment_status" -eq 0 ]] || return "$comment_status"
	_feedback_route_reconcile_release_comments "$linked_issue" "$repo_slug" "$marker" || true
	return 0
}

_feedback_route_hold_reason_key() {
	local reason="$1"
	local reason_key=""
	reason_key=$(printf '%s' "$reason" | tr -cs '[:alnum:]_.:-' '-')
	reason_key="${reason_key#-}"
	reason_key="${reason_key%-}"
	[[ -n "$reason_key" ]] || reason_key="unknown"
	printf '%.120s' "$reason_key"
	return 0
}

_feedback_route_actor_is_valid() {
	local actor="$1"
	[[ "$actor" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ \
		|| "$actor" =~ ^[A-Za-z0-9-]+\[bot\]$ ]]
	return $?
}

_feedback_route_authenticated_actor() {
	local actor=""
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		actor=$(_gh_with_timeout read gh api user --jq '.login // ""' 2>/dev/null) || return 1
	else
		actor=$(gh api user --jq '.login // ""' 2>/dev/null) || return 1
	fi
	_feedback_route_actor_is_valid "$actor" || return 1
	printf '%s' "$actor"
	return 0
}

#######################################
# Resolve the writer identity used to recognise this runner's own comments.
# `gh api user` names no repository, so Pulse App read routing
# (github_auth_routing.py) keeps it on the original credential, which also
# performs writes. AIDEVOPS_PULSE_REPO is cleared so an ambient repo context
# cannot scope it to an installation token. If /user still fails, callers must
# not write (fail closed, never a comment loop).
# Output: "<numeric user id>\t<login>"
# Returns: 0=resolved, 1=unresolved.
#######################################
_feedback_route_authenticated_identity() {
	local identity="" user_id="" login=""
	local jq_identity='[(.id | tostring), (.login // "")] | @tsv'
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		identity=$(AIDEVOPS_PULSE_REPO="" _gh_with_timeout read gh api user --jq "$jq_identity" 2>/dev/null) || return 1
	else
		identity=$(AIDEVOPS_PULSE_REPO="" gh api user --jq "$jq_identity" 2>/dev/null) || return 1
	fi
	IFS=$'\t' read -r user_id login <<<"$identity"
	[[ "$user_id" =~ ^[0-9]+$ ]] || return 1
	_feedback_route_actor_is_valid "$login" || return 1
	printf '%s\t%s\n' "$user_id" "$login"
	return 0
}

# Attribution only, never trust: which runner posted a marker (GH#34605).
# Hashes the host name so no host or path detail is published.
_feedback_route_runner_id() {
	local runner_id="${AIDEVOPS_PULSE_RUNNER_ID:-}"
	if [[ ! "$runner_id" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
		runner_id=$(uname -n 2>/dev/null | cksum 2>/dev/null) || runner_id=""
		runner_id="${runner_id%% *}"
	fi
	[[ "$runner_id" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || runner_id="unknown"
	printf '%s' "$runner_id"
	return 0
}

_feedback_route_automation_hold_marker() {
	local kind="$1"
	local pr_number="$2"
	local expected_head="$3"
	local reason="$4"
	local issue_event_id="$5"
	local pr_event_id="$6"
	local automation_actor="$7"
	local reason_key=""
	reason_key=$(_feedback_route_hold_reason_key "$reason")
	printf '<!-- feedback-route:automation-hold:%s:PR%s:SHA%s:REASON%s:ISSUEEVENT%s:PREVENT%s:ACTOR%s -->' \
		"$kind" "$pr_number" "$expected_head" "$reason_key" "$issue_event_id" "$pr_event_id" "$automation_actor"
	return 0
}

_feedback_route_latest_hold_event() {
	local target_number="$1"
	local repo_slug="$2"
	local endpoint="repos/${repo_slug}/issues/${target_number}/timeline?per_page=100"
	local timeline_json=""
	# shellcheck disable=SC2016 # $hold_label is a jq variable supplied below.
	local filter='[
		(if type == $array_type and ((.[0]? | type) == $array_type) then .[] else . end)[]?
		| select((.event // "") == "labeled" and (.label.name // "") == $hold_label)
		| select((.id // 0) > 0)
		| {id, created_at, actor: (.actor.login // "")}
	] | sort_by([.created_at, .id]) | last
	| if . == null then empty else [(.id | tostring), .actor] | @tsv end'

	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		timeline_json=$(_gh_with_timeout read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	else
		timeline_json=$(gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	fi
	printf '%s' "$timeline_json" | jq -r --arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" \
		--arg hold_label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" "$filter" 2>/dev/null
	return 0
}

_feedback_route_automation_hold_comments() {
	local linked_issue="$1"
	local repo_slug="$2"
	local marker_prefix="$3"
	local marker_suffix="${4:-}"
	local automation_actor="${5:-}"
	local endpoint=""
	endpoint=$(_feedback_route_comments_endpoint "$linked_issue" "$repo_slug") || return 1
	local comments_json=""
	# #aidevops:trust-boundary — copied hold markers from any other login do
	# not authorize automated removal of a maintainer-created hold. The login is
	# pinned to the authenticated actor; author_association is not checked
	# because GitHub App read auth reports org members as CONTRIBUTOR (GH#34600).
	# shellcheck disable=SC2016 # $marker_prefix is a jq variable supplied below.
	local filter='[
		(if type == $array_type and ((.[0]? | type) == $array_type) then .[] else . end)[]?
		| select($automation_actor != "" and (.user.login // "") == $automation_actor)
		| select((.body // "") | contains($marker_prefix) and contains($marker_suffix))
		| {id, created_at}
	] | sort_by([.created_at, .id])'

	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		comments_json=$(_gh_with_timeout read gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	else
		comments_json=$(gh api "$endpoint" --paginate --slurp 2>/dev/null) || return 1
	fi
	printf '%s' "$comments_json" | jq -c --arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" \
		--arg marker_prefix "$marker_prefix" \
		--arg marker_suffix "$marker_suffix" --arg automation_actor "$automation_actor" "$filter" 2>/dev/null
	return $?
}

_feedback_route_automation_hold_exists() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local marker_prefix="<!-- feedback-route:automation-hold:${kind}:PR${pr_number}:SHA${expected_head}:REASON"
	local issue_event="" pr_event="" issue_event_id="" pr_event_id=""
	local issue_actor="" pr_actor="" authenticated_actor="" marker_suffix="" comments_json=""
	issue_event=$(_feedback_route_latest_hold_event "$linked_issue" "$repo_slug") || return 1
	pr_event=$(_feedback_route_latest_hold_event "$pr_number" "$repo_slug") || return 1
	IFS=$'\t' read -r issue_event_id issue_actor <<<"$issue_event"
	IFS=$'\t' read -r pr_event_id pr_actor <<<"$pr_event"
	[[ "$issue_event_id" =~ ^[0-9]+$ && "$pr_event_id" =~ ^[0-9]+$ ]] || return 1
	_feedback_route_actor_is_valid "$issue_actor" || return 1
	[[ "$issue_actor" == "$pr_actor" ]] || return 1
	authenticated_actor=$(_feedback_route_authenticated_actor) || return 1
	[[ "$issue_actor" == "$authenticated_actor" ]] || return 1
	marker_suffix=":ISSUEEVENT${issue_event_id}:PREVENT${pr_event_id}:ACTOR${issue_actor} -->"
	comments_json=$(_feedback_route_automation_hold_comments "$linked_issue" "$repo_slug" \
		"$marker_prefix" "$marker_suffix" "$issue_actor") || return 1
	printf '%s' "$comments_json" | jq -e 'length > 0' >/dev/null 2>&1
	return $?
}

_feedback_route_record_automation_hold() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local reason="$6"
	local issue_event_id="$7"
	local pr_event_id="$8"
	local automation_actor="$9"
	local marker="" safe_reason="" comment_body=""

	[[ "$issue_event_id" =~ ^[0-9]+$ && "$pr_event_id" =~ ^[0-9]+$ ]] || return 1
	_feedback_route_actor_is_valid "$automation_actor" || return 1
	marker=$(_feedback_route_automation_hold_marker "$kind" "$pr_number" "$expected_head" "$reason" \
		"$issue_event_id" "$pr_event_id" "$automation_actor")
	if _feedback_route_automation_hold_comments "$linked_issue" "$repo_slug" "$marker" \
		"" "$automation_actor" \
		| jq -e 'length > 0' >/dev/null 2>&1; then
		return 0
	fi
	safe_reason="${reason//$'\r'/ }"
	safe_reason="${safe_reason//$'\n'/ }"
	safe_reason="${safe_reason:0:500}"
	comment_body="AUTOMATION_HOLD_PROVENANCE route=${kind} pr=${pr_number} head=${expected_head} actor=${automation_actor}
reason=${safe_reason}
${marker}"
	_feedback_route_gh_write issue comment "$linked_issue" --repo "$repo_slug" \
		--body "$comment_body" >/dev/null 2>&1
	return $?
}

_feedback_route_marker() {
	local phase="$1"
	local kind="$2"
	local pr_number="$3"
	local expected_head="$4"
	local evidence_fingerprint="${5:-}"
	if [[ -n "$evidence_fingerprint" ]]; then
		printf '<!-- feedback-route:%s:%s:PR%s:SHA%s:EVIDENCE%s -->' \
			"$phase" "$kind" "$pr_number" "$expected_head" "$evidence_fingerprint"
		return 0
	fi
	printf '<!-- feedback-route:%s:%s:PR%s:SHA%s -->' "$phase" "$kind" "$pr_number" "$expected_head"
	return 0
}

# Return success only when every prior evidence-bound review start marker has
# an exact completion partner and every completion has an exact start partner.
# The current start marker may be incomplete because this call resumes it.
_feedback_route_review_generations_complete() {
	local issue_body="$1"
	local pr_number="$2"
	local current_start="$3"
	local start_prefix="<!-- feedback-route:start:review:PR${pr_number}:SHA"
	local completion_prefix="<!-- feedback-route:complete:review:PR${pr_number}:SHA"
	local marker=""
	local partner=""

	while IFS= read -r marker; do
		[[ -n "$marker" ]] || continue
		[[ "$marker" == *":EVIDENCE"*" -->" ]] || return 1
		[[ "$marker" == "$current_start" ]] && continue
		partner="${marker/feedback-route:start:/feedback-route:complete:}"
		grep -qF -- "$partner" <<<"$issue_body" || return 1
	done < <(printf '%s\n' "$issue_body" | grep -F "$start_prefix" || true)

	while IFS= read -r marker; do
		[[ -n "$marker" ]] || continue
		[[ "$marker" == *":EVIDENCE"*" -->" ]] || return 1
		partner="${marker/feedback-route:complete:/feedback-route:start:}"
		grep -qF -- "$partner" <<<"$issue_body" || return 1
	done < <(printf '%s\n' "$issue_body" | grep -F "$completion_prefix" || true)
	return 0
}

# Return success only when every prior non-review route marker is a complete,
# exact start/completion pair. The current generation may be absent, but a
# partial, malformed, or evidence-bearing marker remains ambiguous.
_feedback_route_generations_complete() {
	local issue_body="$1"
	local kind="$2"
	local pr_number="$3"
	local current_start="$4"
	local start_prefix="${PULSE_FEEDBACK_ROUTE_MARKER_OPEN} feedback-route:start:${kind}:PR${pr_number}:SHA"
	local completion_prefix="${PULSE_FEEDBACK_ROUTE_MARKER_OPEN} feedback-route:complete:${kind}:PR${pr_number}:SHA"
	local marker=""
	local partner=""
	local head=""

	while IFS= read -r marker; do
		[[ -n "$marker" ]] || continue
		[[ "$marker" == "$current_start" ]] && continue
		head="${marker#"${start_prefix}"}"
		head="${head% -->}"
		[[ "$marker" == "${start_prefix}${head} -->" && "$head" =~ ^[0-9A-Za-z]{7,64}$ ]] || return 1
		partner="${marker/feedback-route:start:/feedback-route:complete:}"
		grep -qF -- "$partner" <<<"$issue_body" || return 1
	done < <(printf '%s\n' "$issue_body" | grep -F "$start_prefix" || true)

	while IFS= read -r marker; do
		[[ -n "$marker" ]] || continue
		head="${marker#"${completion_prefix}"}"
		head="${head% -->}"
		[[ "$marker" == "${completion_prefix}${head} -->" && "$head" =~ ^[0-9A-Za-z]{7,64}$ ]] || return 1
		partner="${marker/feedback-route:complete:/feedback-route:start:}"
		grep -qF -- "$partner" <<<"$issue_body" || return 1
	done < <(printf '%s\n' "$issue_body" | grep -F "$completion_prefix" || true)
	return 0
}

# A completed old-head generation may be superseded only when the route's
# terminal/source labels still bind it to the managed worker lifecycle.
_feedback_route_prior_generation_is_automation_owned() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local source_label="$4"
	local terminal_label="$5"
	local pr_labels="$6"
	local issue_snapshot=""
	local issue_labels=""
	local issue_assignees=""

	_feedback_route_labels_include "$pr_labels" "$terminal_label" || return 1
	issue_snapshot=$(_feedback_route_issue_snapshot "$linked_issue" "$repo_slug") || return 1
	IFS=$'\t' read -r issue_labels issue_assignees <<<"$issue_snapshot"
	: "$pr_number" "$issue_assignees"
	_feedback_route_labels_include "$issue_labels" "$source_label" || return 1
	_feedback_route_labels_include "$issue_labels" "$PULSE_FEEDBACK_ROUTE_WORKER_ORIGIN_LABEL" || return 1
	! _feedback_route_labels_include "$issue_labels" "$PULSE_FEEDBACK_ROUTE_INTERACTIVE_ORIGIN_LABEL" || return 1
	return 0
}

_feedback_route_review_evidence_completed() {
	local issue_body="$1"
	local pr_number="$2"
	local evidence_fingerprint="$3"
	local completion_prefix="<!-- feedback-route:complete:review:PR${pr_number}:SHA"
	local evidence_suffix=":EVIDENCE${evidence_fingerprint} -->"
	local completion_lines=""

	completion_lines=$(grep -F -- "$completion_prefix" <<<"$issue_body") || return 1
	grep -qF -- "$evidence_suffix" <<<"$completion_lines"
	return $?
}

_feedback_route_pr_snapshot() {
	local pr_number="$1"
	local repo_slug="$2"
	local endpoint="repos/${repo_slug}/pulls/${pr_number}"
	local filter='[if .merged_at != null then "MERGED" else ((.state // "") | ascii_upcase) end, (.head.sha // ""), ([.labels[].name] | join(","))] | @tsv'

	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read gh api "$endpoint" --jq "$filter" 2>/dev/null
		return $?
	fi
	gh api "$endpoint" --jq "$filter" 2>/dev/null
	return $?
}

_feedback_route_issue_body() {
	local linked_issue="$1"
	local repo_slug="$2"
	local endpoint=""
	endpoint=$(_feedback_route_issue_endpoint "$repo_slug" "$linked_issue")
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read gh api "$endpoint" --jq '.body // ""' 2>/dev/null
		return $?
	fi
	gh api "$endpoint" --jq '.body // ""' 2>/dev/null
	return $?
}

_feedback_route_issue_snapshot() {
	local linked_issue="$1"
	local repo_slug="$2"
	local endpoint=""
	endpoint=$(_feedback_route_issue_endpoint "$repo_slug" "$linked_issue")
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read gh api "$endpoint" \
			--jq '[([.labels[].name] | join(",")), ([.assignees[].login] | join(","))] | @tsv' 2>/dev/null
		return $?
	fi
	gh api "$endpoint" \
		--jq '[([.labels[].name] | join(",")), ([.assignees[].login] | join(","))] | @tsv' 2>/dev/null
	return $?
}

_feedback_route_issue_is_ready() {
	local linked_issue="$1"
	local repo_slug="$2"
	local source_label="$3"
	local snapshot=""
	local labels=""
	local assignees=""

	snapshot=$(_feedback_route_issue_snapshot "$linked_issue" "$repo_slug") || return 1
	IFS=$'\t' read -r labels assignees <<<"$snapshot"
	_feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_AVAILABLE_LABEL" || return 1
	_feedback_route_labels_include "$labels" "$source_label" || return 1
	_feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_WORKER_ORIGIN_LABEL" || return 1
	! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_INTERACTIVE_ORIGIN_LABEL" || return 1
	! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_WORKER_TAKEOVER_LABEL" || return 1
	! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" || return 1
	! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_NMR_LABEL" || return 1
	[[ -z "$assignees" ]] || return 1
	return 0
}

_feedback_route_body_contains() {
	local linked_issue="$1"
	local repo_slug="$2"
	local marker="$3"
	local body=""
	body=$(_feedback_route_issue_body "$linked_issue" "$repo_slug") || return 1
	grep -qF -- "$marker" <<<"$body"
	return $?
}

_feedback_route_hold_for_maintainer() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local reason="$4"
	local kind="${5:-${_PULSE_FEEDBACK_ROUTE_CONTEXT_KIND:-unknown}}"
	local expected_head="${6:-${_PULSE_FEEDBACK_ROUTE_CONTEXT_HEAD:-unknown}}"
	local issue_hold_rc=0
	local pr_hold_rc=0
	local provenance_rc=0
	local issue_snapshot="" issue_labels="" issue_assignees=""
	local pr_snapshot="" pr_state="" pr_head="" pr_labels=""
	local issue_hold_preexisting=1 pr_hold_preexisting=1
	local issue_event="" pr_event="" issue_event_id="" pr_event_id=""
	local issue_actor="" pr_actor="" authenticated_actor=""

	issue_snapshot=$(_feedback_route_issue_snapshot "$linked_issue" "$repo_slug" 2>/dev/null) || issue_snapshot=""
	if [[ -n "$issue_snapshot" ]]; then
		IFS=$'\t' read -r issue_labels issue_assignees <<<"$issue_snapshot"
		if ! _feedback_route_labels_include "$issue_labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
			issue_hold_preexisting=0
		fi
	fi
	pr_snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug" 2>/dev/null) || pr_snapshot=""
	if [[ -n "$pr_snapshot" ]]; then
		IFS=$'\t' read -r pr_state pr_head pr_labels <<<"$pr_snapshot"
		if ! _feedback_route_labels_include "$pr_labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
			pr_hold_preexisting=0
		fi
	fi
	: "$issue_assignees" "$pr_state" "$pr_head"

	if declare -F set_issue_status >/dev/null 2>&1; then
		set_issue_status "$linked_issue" "$repo_slug" "in-review" \
			--add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || issue_hold_rc=$?
	else
		_feedback_route_gh_write issue edit "$linked_issue" --repo "$repo_slug" \
			--add-label "$PULSE_FEEDBACK_ROUTE_REVIEW_STATUS" --add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" \
			--remove-label "$PULSE_FEEDBACK_ROUTE_AVAILABLE_LABEL" >/dev/null 2>&1 || issue_hold_rc=$?
	fi
	_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" \
		--add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || pr_hold_rc=$?
	if [[ "$issue_hold_rc" -eq 0 && "$pr_hold_rc" -eq 0 \
		&& "$issue_hold_preexisting" -eq 0 && "$pr_hold_preexisting" -eq 0 ]]; then
		authenticated_actor=$(_feedback_route_authenticated_actor 2>/dev/null) || authenticated_actor=""
		issue_event=$(_feedback_route_latest_hold_event "$linked_issue" "$repo_slug" 2>/dev/null) || issue_event=""
		pr_event=$(_feedback_route_latest_hold_event "$pr_number" "$repo_slug" 2>/dev/null) || pr_event=""
		IFS=$'\t' read -r issue_event_id issue_actor <<<"$issue_event"
		IFS=$'\t' read -r pr_event_id pr_actor <<<"$pr_event"
		if [[ "$issue_event_id" =~ ^[0-9]+$ && "$pr_event_id" =~ ^[0-9]+$ \
			&& -n "$authenticated_actor" && "$issue_actor" == "$pr_actor" \
			&& "$issue_actor" == "$authenticated_actor" ]]; then
			_feedback_route_record_automation_hold "$kind" "$pr_number" "$repo_slug" \
				"$linked_issue" "$expected_head" "$reason" "$issue_event_id" "$pr_event_id" \
				"$issue_actor" || provenance_rc=$?
		else
			provenance_rc=1
		fi
	fi
	echo "[pulse-wrapper] feedback finalizer: preserving PR #${pr_number} and issue #${linked_issue} in ${repo_slug} for maintainer review — ${reason} (kind=${kind}, head=${expected_head}, provenance_rc=${provenance_rc}, issue_hold_rc=${issue_hold_rc}, pr_hold_rc=${pr_hold_rc})" >>"$LOGFILE"
	return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
}

# List the authorized receipts for one closed-issue hold generation, oldest
# first. Any Pulse runner's receipt counts, so several runners (servers or
# accounts) share one comment (GH#34605).
# Args: $1=pr_number, $2=repo_slug, $3=marker core (no terminator), $4=self user id
# Output: JSON array of {id, created_at, login, association, own}
# Returns: 0=listed, 1=read/parse failure.
_feedback_route_closed_issue_receipts() {
	local pr_number="$1" repo_slug="$2" marker_core="$3" self_id="$4"
	local comments=""
	local candidates=""
	comments=$(gh api "repos/${repo_slug}/issues/${pr_number}/comments?per_page=100" --paginate --slurp 2>/dev/null) || return 1
	#aidevops:trust-boundary — a copied marker counts only when written by this
	# runner's own user ID or by a verified repository writer (another runner).
	# The marker core is terminated (legacy close, current RUNNER field) so a
	# head SHA prefix cannot match a longer SHA.
	candidates=$(printf '%s' "$comments" | jq -c --arg self_id "$self_id" \
		--arg legacy "${marker_core} -->" --arg current "${marker_core}:RUNNER" \
		--arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" '
		(if (.[0]? | type) == $array_type then add else . end)
		| [.[]?
			| select((.body // "") as $body
				| ($body | contains($legacy)) or ($body | contains($current)))
			| {id, created_at, login: (.user.login // ""), association: (.author_association // ""),
				own: ($self_id != "" and ((.user.id // "") | tostring) == $self_id)}]
		| sort_by([.created_at, .id])' 2>/dev/null) || return 1
	_feedback_route_trusted_entries "$repo_slug" <<<"$candidates" || true
	return 0
}

# Converge duplicate receipts: the oldest authorized receipt wins and this
# runner deletes only its own later copies, bounded per call so a historical
# comment storm drains over several cycles.
_feedback_route_converge_closed_issue_receipts() {
	local repo_slug="$1" receipts="$2"
	local duplicate_id="" deleted=0
	while IFS= read -r duplicate_id; do
		[[ "$duplicate_id" =~ ^[0-9]+$ ]] || continue
		[[ "$deleted" -lt "$PULSE_FEEDBACK_ROUTE_CONVERGE_DELETE_LIMIT" ]] || break
		_feedback_route_gh_write api "repos/${repo_slug}/issues/comments/${duplicate_id}" \
			--method DELETE >/dev/null 2>&1 || true
		deleted=$((deleted + 1))
	done < <(printf '%s' "$receipts" | jq -r '.[1:][]? | select(.own == true) | .id' 2>/dev/null)
	return 0
}

# Returns: 0=receipt present (duplicates converged), 1=absent, 75=unverifiable.
_feedback_route_closed_issue_receipt() {
	local pr_number="$1" repo_slug="$2" marker_core="$3" self_id="$4"
	local receipts="" count=""
	receipts=$(_feedback_route_closed_issue_receipts "$pr_number" "$repo_slug" "$marker_core" "$self_id") \
		|| return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	count=$(printf '%s' "$receipts" | jq 'length' 2>/dev/null) || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	[[ "$count" =~ ^[0-9]+$ ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	[[ "$count" -gt 0 ]] || return 1
	_feedback_route_converge_closed_issue_receipts "$repo_slug" "$receipts"
	return 0
}

# Local write fuse: once this runner has posted a generation's hold comment it
# never posts it again, even when the GitHub read-back cannot see it. This
# bounds the worst case to one comment per runner (GH#34600, GH#34605).
_feedback_route_closed_issue_fuse_path() {
	local repo_slug="$1" pr_number="$2" linked_issue="$3" head="$4"
	local fuse_dir="${AIDEVOPS_PULSE_FEEDBACK_FUSE_DIR:-${HOME}/.aidevops/state/pulse-feedback-route-fuse}"
	local key=""
	key=$(printf '%s_PR%s_ISSUE%s_SHA%s' "$repo_slug" "$pr_number" "$linked_issue" "$head" | tr -c '[:alnum:]._-' '_')
	printf '%s/closed-issue-%s' "$fuse_dir" "$key"
	return 0
}

_feedback_route_closed_issue_record_fuse() {
	local fuse_path="$1"
	mkdir -p "${fuse_path%/*}" 2>/dev/null || return 1
	: >"$fuse_path" 2>/dev/null || return 1
	return 0
}

_feedback_route_closed_issue_current_labels() {
	local pr_number="$1" repo_slug="$2" expected_head="$3"
	local snapshot="" state="" head="" labels=""
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	IFS=$'\t' read -r state head labels <<<"$snapshot"
	[[ "$state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]] || return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
	[[ "$head" == "$expected_head" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	_feedback_route_labels_allow_worker_route "$labels" 1 || return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
	printf '%s' "$labels"
	return 0
}

#######################################
# Prove that a PR's hold-for-review is the closed-issue guard's own receipt
# for the current head: the latest hold-related comment is a trusted
# closed-issue receipt for that head, and the latest hold label event was
# applied by the same account within 300s of it.
# Args: $1=pr_number $2=repo_slug $3=current head SHA from the caller's snapshot
# Output: "<linked issue>\t<hold label event id>\t<hold label actor>"
# Returns: 0 when proven; 1 otherwise, including any read failure.
#######################################
_feedback_route_closed_issue_hold_receipt() {
	local pr_number="$1" repo_slug="$2" sha="$3"
	local comments='' candidate='' trusted='' author='' linked_issue='' event='' event_id='' actor='' marker='' timeline='' comment_time=''
	comments=$(gh api "repos/${repo_slug}/issues/${pr_number}/comments?per_page=100" --paginate --slurp 2>/dev/null) || return 1
	marker="<!-- feedback-route:closed-issue:PR${pr_number}:ISSUE"
	# aidevops:trust-boundary: never let an older receipt override a later hold comment.
	candidate=$(printf '%s' "$comments" | jq -c --arg marker "$marker" --arg head "$sha" --arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" '
		(if (.[0]? | type) == $array_type then add else . end)
		| [ .[]? | select((.body // "") | test("hold|feedback-route:"; "i")) ]
		| sort_by([.created_at, .id]) | last
		| select(. != null and ((.body // "") | startswith($marker))
			and ((.body // "") | contains(":SHA" + $head + ":RUNNER")))
		| [{login: .user.login, association: .author_association, created_at,
			issue: ((.body // "") | ltrimstr($marker) | capture("^(?<n>[0-9]+):SHA").n)}]' 2>/dev/null) || return 1
	[[ -n "$candidate" ]] || return 1
	trusted=$(_feedback_route_trusted_entries "$repo_slug" <<<"$candidate") || return 1
	author=$(printf '%s' "$trusted" | jq -r 'if length == 1 then .[0].login else empty end') || return 1
	[[ -n "$author" ]] || return 1
	linked_issue=$(printf '%s' "$trusted" | jq -r '.[0].issue // empty') || return 1
	[[ "$linked_issue" =~ ^[0-9]+$ ]] || return 1
	event=$(_feedback_route_latest_hold_event "$pr_number" "$repo_slug") || return 1
	IFS=$'\t' read -r event_id actor <<<"$event"
	[[ "$event_id" =~ ^[0-9]+$ && "$actor" == "$author" ]] || return 1
	comment_time=$(printf '%s' "$trusted" | jq -r '.[0].created_at // empty') || return 1
	timeline=$(gh api "repos/${repo_slug}/issues/${pr_number}/timeline?per_page=100" --paginate --slurp 2>/dev/null) || return 1
	# A later re-applied hold by the same account is not the original receipt.
	printf '%s' "$timeline" | jq -e --arg id "$event_id" --arg time "$comment_time" --arg array_type "$PULSE_FEEDBACK_ROUTE_JSON_ARRAY_TYPE" '
		(if (.[0]? | type) == $array_type then add else . end)
		| any(.[]?; ((.id // 0) | tostring) == $id and
			(((.created_at | fromdateiso8601) - ($time | fromdateiso8601)) as $age | $age >= 0 and $age <= 300))' >/dev/null 2>&1 || return 1
	printf '%s\t%s\t%s\n' "$linked_issue" "$event_id" "$actor"
	return 0
}

# Release only a hold whose latest hold-related comment and label event agree.
_feedback_route_release_projection_hold() {
	local pr_number="$1" repo_slug="$2"
	local snapshot='' pr_status='' sha='' labels='' body='' receipt='' event_id='' actor=''
	[[ "${DRY_RUN:-0}" != "1" ]] || return 1
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return 1
	IFS=$'\t' read -r pr_status sha labels <<<"$snapshot"
	[[ "$pr_status" == "OPEN" && "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	_feedback_route_labels_allow_worker_route "$labels" 1 || return 1
	_feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" || return 1
	body=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null) || return 1
	_pm_pr_body_is_todo_projection "$body" || return 1
	receipt=$(_feedback_route_closed_issue_hold_receipt "$pr_number" "$repo_slug" "$sha") || return 1
	IFS=$'\t' read -r _ event_id actor <<<"$receipt"
	[[ "$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug")" == "$snapshot" ]] || return 1
	[[ "$(_feedback_route_latest_hold_event "$pr_number" "$repo_slug")" == "${event_id}"$'\t'"${actor}" ]] || return 1
	_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" --remove-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || return 1
	echo "[pulse-wrapper] feedback finalizer: released stale closed-issue projection hold on PR #${pr_number} in ${repo_slug}" >>"$LOGFILE"
	return 0
}

# t19286: worker PRs whose linked issue another merged PR closed are
# superseded work, not a maintainer question. Ownership labels that block
# worker routing and the GH#24399 follow-up protections keep the PR open.
_feedback_route_labels_allow_supersede() {
	local labels="$1"
	_feedback_route_labels_allow_worker_route "$labels" 1 || return 1
	case ",${labels}," in
	*,do-not-close,* | *,follow-up,* | *,intentional-follow-up,* | *,no-auto-dispatch,*) return 1 ;;
	esac
	return 0
}

# Print the merged PR whose closure is the linked issue's latest closed event,
# when that PR is not this one. pr-supersession-helper.sh owns the proof
# (GH#39018); without it nothing is superseded.
# Args: $1=pr_number $2=repo_slug $3=linked_issue
_feedback_route_superseding_closer() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3"
	local closer=""
	[[ "$linked_issue" =~ ^[0-9]+$ ]] || return 1
	declare -F _psh_find_merged_closer_for_closed_issue >/dev/null 2>&1 || return 1
	closer=$(_psh_find_merged_closer_for_closed_issue "$repo_slug" "$linked_issue" "$pr_number" 2>/dev/null) || return 1
	[[ "$closer" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$closer"
	return 0
}

# Close a superseded PR after revalidating the caller's snapshot at the write
# boundary. The branch is kept so unmerged changes stay recoverable.
# Args: $1=pr_number $2=repo_slug $3=linked_issue $4=merged closer $5=snapshot
_feedback_route_close_superseded() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3" closer="$4" snapshot="$5"
	local body=""
	[[ "${DRY_RUN:-0}" != "1" ]] || return 1
	[[ "$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug")" == "$snapshot" ]] || return 1
	body="Closing as superseded: linked issue #${linked_issue} is already closed by merged PR #${closer}, so this PR is no longer needed for it. It is closed rather than held for maintainer review. The branch is kept; reopen this PR if any of its unmerged changes are still wanted.

_Closed by deterministic merge pass (t19286)._"
	_feedback_route_gh_write pr close "$pr_number" --repo "$repo_slug" --comment "$body" >/dev/null 2>&1 || return 1
	if declare -F _pulse_merge_invalidate_pr_list_cache >/dev/null 2>&1; then
		_pulse_merge_invalidate_pr_list_cache "$repo_slug" "closed superseded PR #${pr_number}"
	fi
	echo "[pulse-wrapper] feedback finalizer: closed superseded PR #${pr_number} in ${repo_slug} — issue #${linked_issue} already closed by merged PR #${closer} (t19286)" >>"$LOGFILE"
	return 0
}

# Classify a closed linked issue. Not-planned and consolidated closures are
# orphaned even when a merged PR closed them, so both the guard and the
# held-PR path read this one rule.
# Args: $1=issue metadata JSON
_feedback_route_closed_issue_reason() {
	local metadata="$1"
	printf '%s' "$metadata" | jq -r --arg premature "$PULSE_FEEDBACK_ROUTE_PREMATURE_REASON" '
		if .state_reason == "not_planned" or any(.labels[]?; .name == "consolidated" or .name == "not-planned")
		then "orphaned (not planned or consolidated)"
		elif .state_reason == "completed" then $premature
		else "closed with an open unmerged PR" end'
	return $?
}

# Returns 0 only when the linked issue is closed as completed and not orphaned.
_feedback_route_closed_issue_is_premature() {
	local repo_slug="$1" linked_issue="$2"
	local endpoint='' metadata='' state='' reason=''
	endpoint=$(_feedback_route_issue_endpoint "$repo_slug" "$linked_issue") || return 1
	metadata=$(gh api "$endpoint" 2>/dev/null) || return 1
	state=$(printf '%s' "$metadata" | jq -r '.state // empty') || return 1
	reason=$(_feedback_route_closed_issue_reason "$metadata") || return 1
	[[ "$state" == "closed" && "$reason" == "$PULSE_FEEDBACK_ROUTE_PREMATURE_REASON" ]]
	return $?
}

# Merge-pass entry for an already-held PR: close it as superseded only when
# its hold is the closed-issue guard's receipt for the current head, the
# receipt names the issue the PR links now, that issue is completed rather
# than orphaned, and its latest closure is another merged PR. A hold a
# maintainer re-applied or commented on later, up to the last read, is kept.
# Args: $1=pr_number $2=repo_slug $3=the PR's current linked issue
# Returns: 0 when the PR was closed; 1 otherwise.
_feedback_route_close_superseded_closed_issue_hold() {
	local pr_number="$1" repo_slug="$2" expected_issue="${3:-}"
	local snapshot='' pr_state='' head='' labels='' receipt='' linked_issue='' closer='' body=''
	[[ "${DRY_RUN:-0}" != "1" ]] || return 1
	[[ "$expected_issue" =~ ^[0-9]+$ ]] || return 1
	declare -F _psh_find_merged_closer_for_closed_issue >/dev/null 2>&1 || return 1
	declare -F _pm_pr_body_is_todo_projection >/dev/null 2>&1 || return 1
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return 1
	IFS=$'\t' read -r pr_state head labels <<<"$snapshot"
	[[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" && "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
	_feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" || return 1
	_feedback_route_labels_allow_supersede "$labels" || return 1
	receipt=$(_feedback_route_closed_issue_hold_receipt "$pr_number" "$repo_slug" "$head") || return 1
	IFS=$'\t' read -r linked_issue _ _ <<<"$receipt"
	# A PR relinked to another issue keeps its hold.
	[[ "$linked_issue" == "$expected_issue" ]] || return 1
	_feedback_route_closed_issue_is_premature "$repo_slug" "$linked_issue" || return 1
	closer=$(_feedback_route_superseding_closer "$pr_number" "$repo_slug" "$linked_issue") || return 1
	# TODO projections are regenerated by their publisher, never superseded here.
	body=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null) || return 1
	! _pm_pr_body_is_todo_projection "$body" || return 1
	# Re-prove after the last read: a newer hold comment or label event wins.
	# The close write itself has no precondition, so a small window remains;
	# the kept branch makes a wrong close reversible.
	[[ "$(_feedback_route_closed_issue_hold_receipt "$pr_number" "$repo_slug" "$head")" == "$receipt" ]] || return 1
	_feedback_route_close_superseded "$pr_number" "$repo_slug" "$linked_issue" "$closer" "$snapshot"
	return $?
}

# t19286: close a worker PR whose completed issue another merged PR closed.
# A PR that already carries hold-for-review closes only through the held-PR
# proof above, so a manual hold is never overridden.
# Args: $1=pr_number $2=repo_slug $3=linked_issue $4=labels $5=snapshot
# Returns: 0 when the PR was closed; 1 otherwise.
_feedback_route_close_superseded_open_pr() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3" labels="$4" snapshot="$5"
	local closer=''
	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		_feedback_route_close_superseded_closed_issue_hold "$pr_number" "$repo_slug" "$linked_issue"
		return $?
	fi
	_feedback_route_labels_allow_supersede "$labels" || return 1
	closer=$(_feedback_route_superseding_closer "$pr_number" "$repo_slug" "$linked_issue") || return 1
	_feedback_route_close_superseded "$pr_number" "$repo_slug" "$linked_issue" "$closer" "$snapshot" && return 0
	echo "[pulse-wrapper] feedback finalizer: could not close superseded PR #${pr_number} in ${repo_slug} (issue #${linked_issue} closed by merged PR #${closer}); holding instead (t19286)" >>"$LOGFILE"
	return 1
}

# Closed issues have no redispatch executor. Hold only the PR, without creating
# recoverable automation-hold provenance or changing the closed issue (GH#34531).
# A worker PR whose issue another merged PR completed is closed as superseded
# instead (t19286); the MAINTAINER rc then still means "stop routing this PR".
_feedback_route_guard_closed_issue() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3" kind="$4"
	local expected_head="${5:-}"
	local metadata="" state="" reason="" snapshot="" pr_state="" head="" labels=""
	local marker_core="" identity="" self_id="" actor="" body="" fuse_path="" receipt_rc=0 pr_body=""

	# Review evidence routing retains its existing lifecycle policy.
	[[ "$kind" == "conflict" || "$kind" == "ci" ]] || return 0
	metadata=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	state=$(printf '%s' "$metadata" | jq -r '.state // empty') || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	[[ "$state" != "open" ]] || return 0
	[[ "$state" == "closed" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	pr_body=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null) || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	if _pm_pr_body_is_todo_projection "$pr_body"; then
		return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	fi
	[[ "${DRY_RUN:-0}" != "1" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	IFS=$'\t' read -r pr_state head labels <<<"$snapshot"
	[[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]] || return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
	[[ "$head" =~ ^[0-9A-Za-z]{7,64}$ ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	[[ -z "$expected_head" || "$head" == "$expected_head" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	_feedback_route_labels_allow_worker_route "$labels" 1 || return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
	reason=$(_feedback_route_closed_issue_reason "$metadata") || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	if [[ "$reason" == "$PULSE_FEEDBACK_ROUTE_PREMATURE_REASON" ]] \
		&& _feedback_route_close_superseded_open_pr "$pr_number" "$repo_slug" "$linked_issue" "$labels" "$snapshot"; then
		return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
	fi
	marker_core="<!-- feedback-route:closed-issue:PR${pr_number}:ISSUE${linked_issue}:SHA${head}"
	identity=$(_feedback_route_authenticated_identity) || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	IFS=$'\t' read -r self_id actor <<<"$identity"
	[[ "$self_id" =~ ^[0-9]+$ && -n "$actor" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	fuse_path=$(_feedback_route_closed_issue_fuse_path "$repo_slug" "$pr_number" "$linked_issue" "$head")
	_feedback_route_closed_issue_receipt "$pr_number" "$repo_slug" "$marker_core" "$self_id" || receipt_rc=$?
	[[ "$receipt_rc" -le 1 ]] || return "$receipt_rc"
	if [[ "$receipt_rc" -eq 1 && -e "$fuse_path" ]]; then
		# Already posted by this runner but not visible: never repost.
		echo "[pulse-wrapper] feedback finalizer: closed-issue hold comment for PR #${pr_number} in ${repo_slug} was already posted by this runner but is not visible; not reposting (write fuse)" >>"$LOGFILE"
	elif [[ "$receipt_rc" -eq 1 ]]; then
		# Persist the comment first: a failed hold write retries without another comment.
		body="${marker_core}:RUNNER$(_feedback_route_runner_id) -->
Holding this ${kind} repair PR for maintainer review: linked issue #${linked_issue} is ${reason}. The closed issue is unchanged; no repair worker will be dispatched. Review the linked issue's closing rationale before resolving this hold."
		_feedback_route_gh_write pr comment "$pr_number" --repo "$repo_slug" --body "$body" >/dev/null 2>&1 || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		_feedback_route_closed_issue_record_fuse "$fuse_path" \
			|| echo "[pulse-wrapper] feedback finalizer: could not record closed-issue write fuse for PR #${pr_number} in ${repo_slug}" >>"$LOGFILE"
		_feedback_route_closed_issue_receipt "$pr_number" "$repo_slug" "$marker_core" "$self_id" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	fi
	# Revalidate the receipt's generation and ownership at the label boundary.
	labels=$(_feedback_route_closed_issue_current_labels "$pr_number" "$repo_slug" "$head") || return $?
	if ! _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" \
			--add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	fi
	labels=$(_feedback_route_closed_issue_current_labels "$pr_number" "$repo_slug" "$head") || return $?
	_feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	if [[ "$receipt_rc" -eq 1 ]]; then
		echo "[pulse-wrapper] feedback finalizer: terminal closed-issue hold for PR #${pr_number} and issue #${linked_issue} in ${repo_slug} (${reason})" >>"$LOGFILE"
	fi
	return "$PULSE_FEEDBACK_ROUTE_MAINTAINER_RC"
}

_feedback_route_defer() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local reason="$4"
	echo "[pulse-wrapper] feedback finalizer: deferred PR #${pr_number} and issue #${linked_issue} in ${repo_slug} — ${reason}" >>"$LOGFILE"
	return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
}

_feedback_route_restore_unverified_hold() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local reason="$4"
	local issue_rc=0 pr_rc=0

	if declare -F set_issue_status >/dev/null 2>&1; then
		set_issue_status "$linked_issue" "$repo_slug" "in-review" \
			--add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || issue_rc=$?
	else
		_feedback_route_gh_write issue edit "$linked_issue" --repo "$repo_slug" \
			--add-label "$PULSE_FEEDBACK_ROUTE_REVIEW_STATUS" --add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" \
			--remove-label "$PULSE_FEEDBACK_ROUTE_AVAILABLE_LABEL" >/dev/null 2>&1 || issue_rc=$?
	fi
	_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" \
		--add-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || pr_rc=$?
	echo "[pulse-wrapper] feedback finalizer: restored unverified hold for PR #${pr_number} and issue #${linked_issue} in ${repo_slug} — ${reason} (issue_rc=${issue_rc}, pr_rc=${pr_rc})" >>"$LOGFILE"
	[[ "$issue_rc" -eq 0 && "$pr_rc" -eq 0 ]]
	return $?
}

_feedback_route_transition_and_verify() {
	local linked_issue="$1"
	local repo_slug="$2"
	local source_label="$3"
	local clear_hold="${4:-0}"
	local pr_number="${5:-}"
	local kind="${6:-}"
	local expected_head="${7:-}"
	local companion_source_label="${8:-}"

	_feedback_route_owner_allows "$linked_issue" "$repo_slug" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
	if [[ "$clear_hold" == "1" ]]; then
		[[ "$pr_number" =~ ^[0-9]+$ && -n "$kind" && -n "$expected_head" ]] || return 1
		if ! _feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" \
			"$linked_issue" "$expected_head"; then
			_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
				"automation hold generation changed before issue transition" || true
			return 1
		fi
	fi
	if ! _transition_issue_for_redispatch "$linked_issue" "$repo_slug" "$source_label" "$clear_hold" \
		"$companion_source_label"; then
		if [[ "$clear_hold" == "1" ]]; then
			_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
				"issue transition failed while clearing an automation hold" || true
		fi
		return 1
	fi
	if [[ "$clear_hold" == "1" ]] \
		&& ! _feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" \
			"$linked_issue" "$expected_head"; then
		_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"automation hold generation changed while clearing it" || true
		return 1
	fi
	if ! _feedback_route_issue_is_ready "$linked_issue" "$repo_slug" "$source_label"; then
		if [[ "$clear_hold" == "1" ]]; then
			_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
				"issue readiness changed while clearing an automation hold" || true
		fi
		return 1
	fi
	return 0
}

_feedback_route_apply_terminal_label() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head="$3"
	local terminal_label="$4"
	local linked_issue="$5"
	local kind="$6"
	local snapshot=""
	local pr_state=""
	local current_head=""
	local labels=""

	_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" --add-label "$terminal_label" >/dev/null 2>&1 || return 1
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return 1
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	[[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_CLOSED_STATE" && "$current_head" == "$expected_head" ]] || return 1
	_feedback_route_labels_include "$labels" "$terminal_label" || return 1
	if _feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" "$linked_issue" "$expected_head"; then
		_feedback_route_recover_automation_pr_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"$expected_head" "$kind" || return 1
	fi
	return 0
}

# GH#40768: a conflict route may proceed past a worker-applied hold whose only
# trusted scope is runtime-pending. The hold stays on the PR (the new head is
# runtime-verified again) and no automation-hold marker is written. Any other
# kind, scope, untrusted author or failed lookup returns 1 (caller defers).
_feedback_route_runtime_pending_hold_bypass() {
	local pr_number="$1"
	local repo_slug="$2"
	local kind="$3"

	[[ "$kind" == "conflict" || "$kind" == "ci" ]] || return 1
	if ! declare -F _dps_hold_is_runtime_pending_only >/dev/null 2>&1; then
		# shellcheck source=pulse-dirty-pr-sweep.sh
		# shellcheck disable=SC1091
		source "${SCRIPT_DIR:-.}/pulse-dirty-pr-sweep.sh" 2>/dev/null || return 1
		declare -F _dps_hold_is_runtime_pending_only >/dev/null 2>&1 || return 1
	fi
	#aidevops:trust-boundary GH#40768 -- _dps_latest_hold_scope requires a write-authority record author
	_dps_hold_is_runtime_pending_only "$repo_slug" "$pr_number"
	return $?
}

# GH#40768: print 1 when the PR's current hold may be ignored for this route
# (labels carry the hold and the runtime-pending-only bypass holds), else 0.
_feedback_route_hold_ignore_flag() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local labels="$4"

	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" \
		&& _feedback_route_runtime_pending_hold_bypass "$pr_number" "$repo_slug" "$kind"; then
		printf '1'
		return 0
	fi
	printf '0'
	return 0
}

_feedback_route_recover_automation_pr_hold() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local expected_head="$4"
	local kind="$5"
	local snapshot="" pr_state="" current_head="" labels=""

	_feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" \
		"$linked_issue" "$expected_head" || return 1
	_feedback_route_gh_write pr edit "$pr_number" --repo "$repo_slug" \
		--remove-label "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL" >/dev/null 2>&1 || return 1
	if ! snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug"); then
		_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"PR snapshot unavailable after automation hold removal" || true
		return 1
	fi
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	: "$pr_state"
	if [[ "$current_head" != "$expected_head" ]] \
		|| _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"automation PR hold removal could not be verified" || true
		return 1
	fi
	if ! _feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" \
		"$linked_issue" "$expected_head"; then
		_feedback_route_restore_unverified_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"automation PR hold generation changed during removal" || true
		return 1
	fi
	return 0
}

_feedback_route_prepare_start() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local pr_state="$6"
	local issue_body="$7"
	local start_marker="$8"
	local legacy_marker="$9"
	local feedback_section="${10}"
	local caller="${11}"
	local legacy_match="${12:-$legacy_marker}"

	if grep -qF -- "$start_marker" <<<"$issue_body"; then
		return 0
	fi
	if [[ "${_PULSE_FEEDBACK_ROUTE_SUPERSEDE_PRIOR:-0}" != "1" ]] \
		&& grep -qF -- "$legacy_match" <<<"$issue_body"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"legacy ${kind} route marker has no head-bound start evidence"
		return $?
	fi
	if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"new ${kind} route expected OPEN at head ${expected_head}, observed ${pr_state:-unknown}"
		return $?
	fi

	_append_feedback_to_issue "$linked_issue" "$repo_slug" "$start_marker" \
		"${legacy_marker}
${feedback_section}" "$caller" || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "could not persist the head-bound ${kind} route start marker"
		return $?
	}
	if ! _feedback_route_body_contains "$linked_issue" "$repo_slug" "$start_marker"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "head-bound ${kind} route start marker was not verifiable after write"
		return $?
	fi
	return 0
}

_feedback_route_restore_after_postclose_failure() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local expected_head="$4"
	local reason="$5"
	local snapshot=""
	local pr_state=""
	local current_head=""
	local labels=""

	_feedback_route_gh_write pr reopen "$pr_number" --repo "$repo_slug" >/dev/null 2>&1 || {
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"${reason}; compensating reopen failed"
		return $?
	}
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || snapshot=""
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" || "$current_head" != "$expected_head" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"${reason}; compensating reopen could not verify the original head"
		return $?
	fi
	_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "${reason}; restored OPEN state for retry"
	return $?
}

_feedback_route_finish_closed() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local terminal_label="$6"
	local completion_marker="$7"
	local caller="$8"
	local closed_by_this_call="$9"
	local completion_write_rc=0

	_append_feedback_to_issue "$linked_issue" "$repo_slug" "$completion_marker" "" "$caller" || completion_write_rc=$?
	if [[ "$completion_write_rc" -ne 0 ]]; then
		if [[ "$completion_write_rc" -eq "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC" ]]; then
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
				"closed ${kind} route completion evidence write was transiently deferred"
			return $?
		fi
		if [[ "$closed_by_this_call" == "1" ]]; then
			_feedback_route_restore_after_postclose_failure "$pr_number" "$repo_slug" "$linked_issue" \
				"$expected_head" "could not persist ${kind} completion evidence"
			return $?
		fi
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"closed ${kind} route could not persist completion evidence"
		return $?
	fi
	if ! _feedback_route_body_contains "$linked_issue" "$repo_slug" "$completion_marker"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"closed ${kind} route completion evidence could not be verified after write"
		return $?
	fi
	if ! _feedback_route_release_dispatch_claim "$kind" "$pr_number" "$repo_slug" \
		"$linked_issue" "$expected_head"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route could not retire the prior dispatch claim"
		return $?
	fi

	if ! _feedback_route_apply_terminal_label "$pr_number" "$repo_slug" "$expected_head" "$terminal_label" \
		"$linked_issue" "$kind"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route could not apply and verify terminal label ${terminal_label}"
		return $?
	fi
	echo "[pulse-wrapper] feedback finalizer: completed ${kind} route for PR #${pr_number} head ${expected_head} to issue #${linked_issue} in ${repo_slug}" >>"$LOGFILE"
	return 0
}

_feedback_route_resume_completed() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local pr_state="$6"
	local source_label="$7"
	local terminal_label="$8"
	local labels="$9"
	local issue_snapshot="" issue_labels="" issue_assignees="" clear_automation_hold=0

	issue_snapshot=$(_feedback_route_issue_snapshot "$linked_issue" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route could not inspect linked issue hold provenance"
		return $?
	}
	IFS=$'\t' read -r issue_labels issue_assignees <<<"$issue_snapshot"
	if _feedback_route_labels_include "$issue_labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		if _feedback_route_automation_hold_exists "$kind" "$pr_number" "$repo_slug" "$linked_issue" "$expected_head"; then
			clear_automation_hold=1
		else
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
				"completed ${kind} route found hold-for-review without exact automation provenance; preserving maintainer hold"
			return $?
		fi
	fi
	: "$issue_assignees"

	if [[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed same-head ${kind} route was reopened; refusing automatic re-close"
		return $?
	fi
	if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_CLOSED_STATE" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route expected CLOSED at head ${expected_head}, observed ${pr_state:-unknown}"
		return $?
	fi
	if _feedback_route_labels_include "$labels" "$terminal_label"; then
		if _feedback_route_issue_is_ready "$linked_issue" "$repo_slug" "$source_label"; then
			_feedback_route_release_dispatch_claim "$kind" "$pr_number" "$repo_slug" \
				"$linked_issue" "$expected_head" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
			return 0
		fi
		if ! _feedback_route_transition_and_verify "$linked_issue" "$repo_slug" "$source_label" \
			"$clear_automation_hold" "$pr_number" "$kind" "$expected_head"; then
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "completed ${kind} route could not restore redispatch issue state"
			return $?
		fi
		_feedback_route_release_dispatch_claim "$kind" "$pr_number" "$repo_slug" \
			"$linked_issue" "$expected_head" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		return 0
	fi
	if ! _feedback_route_transition_and_verify "$linked_issue" "$repo_slug" "$source_label" \
		"$clear_automation_hold" "$pr_number" "$kind" "$expected_head"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "completed ${kind} route could not re-verify redispatch issue state"
		return $?
	fi
	if ! _feedback_route_release_dispatch_claim "$kind" "$pr_number" "$repo_slug" \
		"$linked_issue" "$expected_head"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route could not retire the prior dispatch claim"
		return $?
	fi
	if ! _feedback_route_apply_terminal_label "$pr_number" "$repo_slug" "$expected_head" "$terminal_label" \
		"$linked_issue" "$kind"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed ${kind} route could not recover terminal label ${terminal_label}"
		return $?
	fi
	return 0
}

_feedback_route_close_and_finish() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local terminal_label="$6"
	local completion_marker="$7"
	local caller="$8"
	local close_comment="$9"
	local pr_state="${10}"
	local start_marker="${11}"
	local snapshot=""
	local current_head=""
	local labels=""
	local close_rc=0
	local close_snapshot_rc=0
	local closed_by_this_call=0
	local preclose_guard_rc=0

	if [[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]]; then
		if [[ "$kind" == "review" && "${_PULSE_FEEDBACK_ROUTE_REVIEW_PRECLOSE_GUARD:-0}" == "1" ]]; then
			if ! declare -F _review_feedback_route_preclose_allows >/dev/null 2>&1; then
				preclose_guard_rc="${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
			else
				_review_feedback_route_preclose_allows "$pr_number" "$repo_slug" "$expected_head" || preclose_guard_rc=$?
			fi
			if [[ "$preclose_guard_rc" -ne 0 ]]; then
				_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
					"review readiness changed immediately before close; preserving remediated PR"
				return $?
			fi
		fi
		# Guarded interactive takeover normalizes the preserved PR itself. Do not
		# rely on a label snapshot taken before repair ownership changed.
		snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
		[[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" && "$current_head" == "$expected_head" ]] || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		_feedback_route_labels_allow_worker_route "$labels" \
			"$(_feedback_route_hold_ignore_flag "$kind" "$pr_number" "$repo_slug" "$labels")" \
			|| return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		_feedback_route_owner_allows "$linked_issue" "$repo_slug" || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		_feedback_route_gh_write pr close "$pr_number" --repo "$repo_slug" \
			--comment "${close_comment}

${start_marker}" >/dev/null 2>&1 || close_rc=$?
		[[ "$close_rc" -eq 0 ]] && closed_by_this_call=1
		snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || close_snapshot_rc=$?
		if [[ "$close_snapshot_rc" -ne 0 || -z "$snapshot" ]]; then
			if [[ "$closed_by_this_call" -eq 1 ]]; then
				_feedback_route_restore_after_postclose_failure "$pr_number" "$repo_slug" "$linked_issue" \
					"$expected_head" "PR snapshot unavailable after acknowledged ${kind} close"
				return $?
			fi
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"${kind} close outcome is unknown after failed close and unavailable verification"
			return $?
		fi
		IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
		if [[ "$current_head" != "$expected_head" ]]; then
			if [[ "$closed_by_this_call" -eq 1 ]]; then
				_feedback_route_restore_after_postclose_failure "$pr_number" "$repo_slug" "$linked_issue" \
					"$expected_head" "${kind} route head changed during close (${expected_head} to ${current_head:-unknown})"
				return $?
			fi
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"${kind} route head changed during an ambiguous close (${expected_head} to ${current_head:-unknown})"
			return $?
		fi
		if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_CLOSED_STATE" ]]; then
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "${kind} PR close was not verified (close_rc=${close_rc})"
			return $?
		fi
		if declare -F _pulse_merge_invalidate_pr_list_cache >/dev/null 2>&1; then
			_pulse_merge_invalidate_pr_list_cache "$repo_slug" "closed feedback-routed PR #${pr_number}"
		fi
		_feedback_route_finish_closed "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
			"$expected_head" "$terminal_label" "$completion_marker" "$caller" "$closed_by_this_call"
		return $?
	fi
	if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_CLOSED_STATE" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"started ${kind} route expected OPEN or CLOSED at head ${expected_head}, observed ${pr_state:-unknown}"
		return $?
	fi
	_feedback_route_finish_closed "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
		"$expected_head" "$terminal_label" "$completion_marker" "$caller" 0
	return $?
}

_feedback_route_existing_evidence_gate() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local source_label="$6"
	local terminal_label="$7"
	local evidence_fingerprint="$8"
	local start_marker="$9"
	local completion_marker="${10}"
	local issue_body="${11}"
	local pr_state="${12}"
	local labels="${13}"

	if grep -qF -- "$completion_marker" <<<"$issue_body"; then
		if ! grep -qF -- "$start_marker" <<<"$issue_body"; then
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"${kind} completion evidence has no matching start marker"
			return $?
		fi
		if [[ -n "$evidence_fingerprint" && "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]]; then
			echo "[pulse-wrapper] feedback finalizer: review evidence ${evidence_fingerprint} for PR #${pr_number} was already routed at head ${expected_head}; leaving reopened PR unchanged" >>"$LOGFILE"
			return "$PULSE_FEEDBACK_ROUTE_HANDLED_RC"
		fi
		_feedback_route_resume_completed "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
			"$expected_head" "$pr_state" "$source_label" "$terminal_label" "$labels" || return $?
		return "$PULSE_FEEDBACK_ROUTE_HANDLED_RC"
	fi
	if [[ -n "$evidence_fingerprint" ]]; then
		if _feedback_route_review_evidence_completed "$issue_body" "$pr_number" "$evidence_fingerprint"; then
			echo "[pulse-wrapper] feedback finalizer: review evidence ${evidence_fingerprint} for PR #${pr_number} was already routed on another head; skipping duplicate route" >>"$LOGFILE"
			return "$PULSE_FEEDBACK_ROUTE_HANDLED_RC"
		fi
		if ! _feedback_route_review_generations_complete "$issue_body" "$pr_number" "$start_marker"; then
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"existing review route generation is incomplete or ambiguous"
			return $?
		fi
	elif _feedback_route_body_has_other_head_evidence "$issue_body" "$kind" "$pr_number" \
		"$start_marker" "$completion_marker"; then
		if ! _feedback_route_generations_complete "$issue_body" "$kind" "$pr_number" "$start_marker"; then
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"existing ${kind} route generation is incomplete or ambiguous"
			return $?
		fi
		if ! _feedback_route_prior_generation_is_automation_owned "$pr_number" "$repo_slug" \
			"$linked_issue" "$source_label" "$terminal_label" "$labels"; then
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"completed old-head ${kind} route lacks trusted automation ownership"
			return $?
		fi
		echo "[pulse-wrapper] feedback finalizer: superseding completed automation-owned ${kind} route generation for PR #${pr_number} with current head ${expected_head}" >>"$LOGFILE"
		_PULSE_FEEDBACK_ROUTE_SUPERSEDE_PRIOR=1
	fi
	return 0
}

_feedback_route_prepare_finalization_snapshot() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local snapshot=""
	local pr_state=""
	local current_head=""
	local labels=""
	local clear_automation_hold=0
	local keep_hold=0

	_feedback_route_guard_closed_issue "$pr_number" "$repo_slug" "$linked_issue" "$kind" "$expected_head" || return $?
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"current PR snapshot unavailable before ${kind} finalization"
		return $?
	}
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	# Before the head-drift hold, issue transition and close: a live worker's
	# push must defer the route, not strand the PR on a maintainer hold.
	if [[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]] \
		&& ! _feedback_route_worker_lease_allows "$linked_issue" "$repo_slug"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"linked issue dispatch lease is live or unreadable; ${kind} route waits for its terminal lease or expiry"
		return $?
	fi
	if [[ "$current_head" != "$expected_head" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"${kind} route head drifted from ${expected_head} to ${current_head:-unknown}"
		return $?
	fi
	if ! _feedback_route_labels_allow_worker_route "$labels" 1; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"current PR ownership labels prohibit ${kind} finalization"
		return $?
	fi
	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		if _feedback_route_runtime_pending_hold_bypass "$pr_number" "$repo_slug" "$kind"; then
			keep_hold=1
		elif ! _feedback_route_recover_automation_pr_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"$expected_head" "$kind"; then
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
				"current ${kind} hold has no exact automation generation provenance; preserving maintainer hold"
			return $?
		else
			clear_automation_hold=1
		fi
		snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || {
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
				"PR snapshot unavailable after exact automation hold recovery"
			return $?
		}
		IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
		if [[ "$current_head" != "$expected_head" ]]; then
			_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
				"${kind} route head changed during automation hold recovery"
			return $?
		fi
	fi
	if ! _feedback_route_labels_allow_worker_route "$labels" "$keep_hold"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"current PR ownership labels prohibit ${kind} finalization"
		return $?
	fi
	printf '%s\t%s\t%s\t%s' "$pr_state" "$current_head" "$labels" "$clear_automation_hold"
	return 0
}

_finalize_feedback_route() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local expected_head="$5"
	local source_label="$6"
	local terminal_label="$7"
	local legacy_marker="$8"
	local feedback_section="$9"
	local caller="${10}"
	local close_comment="${11}"
	local legacy_match="${12:-$legacy_marker}"
	local evidence_fingerprint="${13:-}"
	local companion_source_label="${14:-}"
	local start_marker=""
	local completion_marker=""
	local snapshot=""
	local pr_state=""
	local current_head=""
	local labels=""
	local issue_body=""
	local evidence_gate_rc=0
	local clear_automation_hold=0
	local preflight="" preflight_rc=0
	_PULSE_FEEDBACK_ROUTE_SUPERSEDE_PRIOR=0

	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "dry-run forbids ${kind} finalization writes"
		return $?
	fi
	[[ "$expected_head" =~ ^[0-9A-Za-z]{7,64}$ ]] || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "missing or malformed expected head for ${kind} route"
		return $?
	}
	if [[ -n "$evidence_fingerprint" ]] && \
		{ [[ "$kind" != "review" ]] || [[ ! "$evidence_fingerprint" =~ ^[0-9a-f]{64}$ ]]; }; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "malformed evidence identity for ${kind} route"
		return $?
	fi
	start_marker=$(_feedback_route_marker start "$kind" "$pr_number" "$expected_head" "$evidence_fingerprint")
	completion_marker=$(_feedback_route_marker complete "$kind" "$pr_number" "$expected_head" "$evidence_fingerprint")
	_PULSE_FEEDBACK_ROUTE_CONTEXT_KIND="$kind"
	_PULSE_FEEDBACK_ROUTE_CONTEXT_HEAD="$expected_head"
	preflight=$(_feedback_route_prepare_finalization_snapshot "$kind" "$pr_number" "$repo_slug" \
		"$linked_issue" "$expected_head") || preflight_rc=$?
	[[ "$preflight_rc" -eq 0 ]] || return "$preflight_rc"
	IFS=$'\t' read -r pr_state current_head labels clear_automation_hold <<<"$preflight"
	issue_body=$(_feedback_route_issue_body "$linked_issue" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "linked issue body unavailable before ${kind} finalization"
		return $?
	}
	_feedback_route_existing_evidence_gate "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
		"$expected_head" "$source_label" "$terminal_label" "$evidence_fingerprint" \
		"$start_marker" "$completion_marker" "$issue_body" "$pr_state" "$labels" || evidence_gate_rc=$?
	[[ "$evidence_gate_rc" -eq 0 ]] || {
		[[ "$evidence_gate_rc" -eq "$PULSE_FEEDBACK_ROUTE_HANDLED_RC" ]] && return 0
		return "$evidence_gate_rc"
	}
	if [[ "$pr_state" != "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" \
		&& "$pr_state" != "$PULSE_FEEDBACK_ROUTE_CLOSED_STATE" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"started ${kind} route expected OPEN or CLOSED at head ${expected_head}, observed ${pr_state:-unknown}"
		return $?
	fi
	_feedback_route_prepare_start "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
		"$expected_head" "$pr_state" "$issue_body" "$start_marker" "$legacy_marker" \
		"$feedback_section" "$caller" "$legacy_match" || return $?
	if ! _feedback_route_transition_and_verify "$linked_issue" "$repo_slug" "$source_label" \
		"$clear_automation_hold" "$pr_number" "$kind" "$expected_head" "$companion_source_label"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "${kind} issue transition was not fully verified"
		return $?
	fi
	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "PR snapshot unavailable after ${kind} issue transition"
		return $?
	}
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	if [[ "$current_head" != "$expected_head" ]]; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"${kind} route head changed after issue transition (${expected_head} to ${current_head:-unknown})"
		return $?
	fi
	if ! _feedback_route_labels_allow_worker_route "$labels" \
		"$(_feedback_route_hold_ignore_flag "$kind" "$pr_number" "$repo_slug" "$labels")"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"PR ownership labels changed during ${kind} finalization"
		return $?
	fi
	_feedback_route_close_and_finish "$kind" "$pr_number" "$repo_slug" "$linked_issue" \
		"$expected_head" "$terminal_label" "$completion_marker" "$caller" \
		"$close_comment" "$pr_state" "$start_marker"
	return $?
}

_feedback_route_guard_existing_terminal_label() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local kind="$4"
	local snapshot=""
	local pr_state=""
	local current_head=""
	local labels=""
	local issue_body=""
	local start_marker=""
	local completion_marker=""
	local terminal_label=""
	local marker_prefix="<!-- feedback-route:start:${kind}:PR${pr_number}:SHA"
	local keep_hold=0

	snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "cannot inspect existing ${kind} terminal label"
		return $?
	}
	IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	_PULSE_FEEDBACK_ROUTE_CONTEXT_KIND="$kind"
	_PULSE_FEEDBACK_ROUTE_CONTEXT_HEAD="$current_head"
	terminal_label=$(_feedback_route_terminal_label_for_kind "$kind") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "unknown feedback route kind ${kind}"
		return $?
	}
	if _feedback_route_labels_block_routing "$labels" 1; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"current PR ownership labels prohibit ${kind} route recovery"
		return $?
	fi
	if _feedback_route_labels_include "$labels" "$PULSE_FEEDBACK_ROUTE_HOLD_LABEL"; then
		if _feedback_route_runtime_pending_hold_bypass "$pr_number" "$repo_slug" "$kind"; then
			keep_hold=1
		elif ! _feedback_route_recover_automation_pr_hold "$pr_number" "$repo_slug" "$linked_issue" \
			"$current_head" "$kind"; then
			_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
				"current ${kind} hold has no exact automation generation provenance; preserving maintainer hold"
			return $?
		fi
		snapshot=$(_feedback_route_pr_snapshot "$pr_number" "$repo_slug") || return "$PULSE_FEEDBACK_ROUTE_DEFERRED_RC"
		IFS=$'\t' read -r pr_state current_head labels <<<"$snapshot"
	fi
	if _feedback_route_labels_block_routing "$labels" "$keep_hold"; then
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" \
			"current PR ownership labels prohibit ${kind} route recovery"
		return $?
	fi
	if ! _feedback_route_labels_include "$labels" "$terminal_label"; then
		return 0
	fi
	issue_body=$(_feedback_route_issue_body "$linked_issue" "$repo_slug") || {
		_feedback_route_defer "$pr_number" "$repo_slug" "$linked_issue" "cannot inspect route evidence behind existing ${kind} terminal label"
		return $?
	}
	start_marker=$(_feedback_route_marker start "$kind" "$pr_number" "$current_head")
	completion_marker=$(_feedback_route_marker complete "$kind" "$pr_number" "$current_head")
	if [[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]] && grep -qF -- "$completion_marker" <<<"$issue_body"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"completed same-head ${kind} route was manually reopened"
		return $?
	fi
	if [[ "$pr_state" == "$PULSE_FEEDBACK_ROUTE_OPEN_STATE" ]] && grep -qF -- "$start_marker" <<<"$issue_body"; then
		return 0
	fi
	if grep -qF -- "$marker_prefix" <<<"$issue_body"; then
		_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
			"existing ${kind} route evidence belongs to a different PR head"
		return $?
	fi
	_feedback_route_hold_for_maintainer "$pr_number" "$repo_slug" "$linked_issue" \
		"legacy ${kind} terminal label has no unambiguous head-bound route evidence"
	return $?
}
