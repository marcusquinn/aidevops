#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Pure metadata predicates for stale worker draft continuation targets.

[[ -n "${_PR_CHECKPOINT_TARGET_LIB_LOADED:-}" ]] && return 0
_PR_CHECKPOINT_TARGET_LIB_LOADED=1
_PCTL_INTERACTIVE_LABEL="origin:interactive"
_PCTL_AUTO_DISPATCH_LABEL="auto-dispatch"
_PCTL_HOLD_LABEL="hold-for-review"
_PCTL_TAKEOVER_LABEL="origin:worker-takeover"
_PCTL_LABELED_EVENT="labeled"

_PCTL_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_PCTL_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _PCTL_SCRIPT_DIR="."
# shellcheck source=pr-closing-link-lib.sh
source "${_PCTL_SCRIPT_DIR}/pr-closing-link-lib.sh"
# shellcheck source=dispatch-claim-trust.sh
source "${_PCTL_SCRIPT_DIR}/dispatch-claim-trust.sh"
_PR_CHECKPOINT_REVISION_VALIDATOR="${_PCTL_SCRIPT_DIR}/pr-checkpoint-revision.py"
# shellcheck source=pr-checkpoint-automatic-lib.sh
source "${_PCTL_SCRIPT_DIR}/pr-checkpoint-automatic-lib.sh"
unset _PCTL_SCRIPT_DIR

# GH#36529: comment hygiene can bump REST updated_at without editing the body.
# Share this proof across discovery, approval templates and claim admission.
# Only an explicit GraphQL lastEditedAt:null permits normalization; missing,
# malformed or unavailable metadata and real edits retain the strict edit fence.
# Args: $1=flat comments or slurped pages JSON. Preserve the input shape.
_pr_checkpoint_normalise_hidden_unedited() {
	local raw="$1" ids="" chunk="" resp="" clean="[]" id=""
	local query="query(\$ids: [ID!]!) { nodes(ids: \$ids) { ... on IssueComment { id lastEditedAt } } }"
	local -a args=()
	# GH#36622: portable 50-ID chunking; jq 1.8 removed the internal _nwise.
	ids=$(jq -r '[flatten[] | select((.updated_at // .created_at) != .created_at and
		((.node_id // empty) | test("^[A-Za-z0-9_=-]+$"))) | .node_id] | unique | . as $a |
		range(0; length; 50) | $a[.:.+50] | join(" ")' \
		<<<"$raw" 2>/dev/null) || ids=""
	if [[ -z "$ids" ]]; then
		printf '%s' "$raw"
		return 0
	fi
	while IFS= read -r chunk; do
		[[ -n "$chunk" ]] || continue
		args=()
		for id in $chunk; do
			args+=(-f "ids[]=${id}")
		done
		resp=$(gh api graphql -f query="$query" "${args[@]}" 2>/dev/null) || continue
		clean=$(jq -c --argjson prev "$clean" \
			'$prev + [(.data.nodes // [])[] | objects |
			select(.id != null and has("lastEditedAt") and .lastEditedAt == null) | .id]' \
			<<<"$resp" 2>/dev/null) || continue
	done <<<"$ids"
	jq -c --argjson clean "$clean" '
		def normalise:
			if .node_id as $n | $n != null and ($clean | index($n)) != null
			then .updated_at = .created_at else . end;
		if (.[0] | type) == "array" then map(map(normalise)) else map(normalise) end
	' <<<"$raw" 2>/dev/null || printf '%s' "$raw"
	return 0
}

# Resolve each ambiguous API author once, including paginated comment snapshots.
_pr_checkpoint_trusted_logins() {
	local comments="$1" repo="$2" flat=""
	flat=$(jq -c 'flatten' <<<"$comments") || return 1
	_claim_permission_trusted_authors "$flat" "$repo"
	return $?
}

# GH#34008: the pulse's own orphan-recovery drafts (`checkpoint: recover dirty
# worker worktree for #N`, shared-claim-lifecycle.sh) carry a non-closing
# `For #N` line by design (GH#32933), so closingIssuesReferences is empty. One
# shared rule links such a draft to issue N for continuation and stale
# recovery: no closing identity at all, an exact `For #N` line, an open
# same-repository draft labelled origin:worker-takeover, and no
# origin:worker or protective label. Bare `#N` mentions without a For/Ref
# keyword, ready PRs and conflicting closing links never match. The worker
# rule below also accepts inline For/Ref references (GH#37915).
#
# Ordinary worker checkpoint drafts link the same way: full-loop deliberately
# keeps `For #N`/`Ref #N` on incomplete work (GH#33374), and has-open-pr already
# treats such a draft as the issue's WORKER_DRAFT_CHECKPOINT, which blocks
# ordinary redispatch. Requiring a closing link here left those drafts with no
# continuation, stale-recovery or approval path, so the issue stalled
# permanently. worker_checkpoint_draft_links accepts an open same-repository
# origin:worker/origin:worker-takeover draft with no closing identity and no
# protective label whose explicit `For #N` references (anywhere in the body,
# word-bounded, case-insensitive, matching dispatch-dedup-pr.sh) name exactly
# issue N or, without any `For` reference, whose `Ref(s) #N` references do.
# `For` keeps precedence (GH#38111) so a `For #N ... Ref #M` checkpoint still
# links N, as it did before GH#37915. Several targets are ambiguous and match
# only through dispatch identity (GH#38124): the same-repository head branch
# the dispatcher created (`...-gh<N>` or `...-gh<N>-r<k>`, numeric boundary)
# must name exactly one of them. Without headRefName or a proven identity the
# draft never matches. Continuation turns that reference into a closing link
# only once the issue criteria are met (_prrts_write_prompt_file).
#aidevops:trust-boundary — GH#38124: identity reuses the same-repository,
# worker-origin and no-protective-label gates above; a head ref on a
# same-repository PR requires push access, so it adds no new writer.
#aidevops:trust-boundary — GH#39908: origin:interactive protects a draft only
# until the pulse hands it over. The stale-handover gates (collaborator author,
# idle PR, no live claim; pulse-merge-conflict.sh _interactive_pr_is_stale)
# apply origin:worker-takeover, and removing that label reclaims the PR, as
# feedback routing already treats it (_feedback_route_labels_block_routing).
# Every other protective label, including no-takeover, still rejects.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
_PR_CHECKPOINT_FOR_LINK_JQ_DEFS='
	def checkpoint_label_names: [.labels[]? | (.name? // .) | strings];
	def worker_origin_label: "origin:worker";
	def takeover_origin_label: "origin:worker-takeover";
	def checkpoint_has_label($name): checkpoint_label_names | any(. == $name);
	def for_issue_line($issue):
		(.body // "") | test("(?m)^For #" + ($issue | tostring) + "([.]([ \\t]|$)|[ \\t]*$)");
	def checkpoint_interactive_handed_over: checkpoint_has_label(takeover_origin_label);
	def checkpoint_protected:
		checkpoint_interactive_handed_over as $handed_over |
		checkpoint_label_names | any(
			test("^(hold-for-review|no-auto-dispatch|no-takeover|needs-maintainer-review|persistent)$") or
			(. == "origin:interactive" and ($handed_over | not))
		);
	def recovery_draft_links($issue):
		(.closingIssuesReferences == []) and
		(.isDraft == true) and (.isCrossRepository == false) and
		checkpoint_has_label(takeover_origin_label) and
		(checkpoint_has_label(worker_origin_label) | not) and
		(checkpoint_protected | not) and
		for_issue_line($issue);
	def checkpoint_line_issues($keyword):
		[(.body // "") | scan("(?i)(?:^|[^a-z0-9_])" + $keyword + "[ \\t]+#([1-9][0-9]*)(?![a-z0-9_])") | .[0] | tonumber] | unique;
	def checkpoint_reference_issues:
		checkpoint_line_issues("For") as $for |
		if ($for | length) > 0 then $for else checkpoint_line_issues("Refs?") end;
	def checkpoint_dispatch_identity:
		[(.headRefName // "") | strings |
			capture("(?:^|[/-])gh(?<n>[1-9][0-9]*)(?:-r[0-9]+)?$") | .n | tonumber] | first;
	def checkpoint_reference_links($issue):
		checkpoint_reference_issues as $refs |
		($refs == [$issue]) or
		(($refs | length) > 1 and any($refs[]; . == $issue) and checkpoint_dispatch_identity == $issue);
	def worker_checkpoint_draft_links($issue):
		(.closingIssuesReferences == []) and
		(.isDraft == true) and (.isCrossRepository == false) and
		(checkpoint_has_label(worker_origin_label) or checkpoint_has_label(takeover_origin_label)) and
		(checkpoint_protected | not) and
		checkpoint_reference_links($issue);
	def checkpoint_draft_links($issue):
		recovery_draft_links($issue) or worker_checkpoint_draft_links($issue);
'

# Args: $1=PR JSON (needs body, labels, isDraft, isCrossRepository and
#       closingIssuesReferences), $2=linked issue number
# Returns: 0 when the PR is an orphan-recovery draft for exactly this issue
_pr_checkpoint_recovery_draft_links_issue() {
	local pr_json="$1"
	local linked_issue="$2"
	[[ "$linked_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	jq -e --argjson issue "$linked_issue" \
		"${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS} recovery_draft_links(\$issue)" \
		<<<"$pr_json" >/dev/null 2>&1 || return 1
	return 0
}

# Args: $1=PR JSON (same fields as above), $2=linked issue number
# Returns: 0 when the PR is a non-closing checkpoint draft for exactly this
#          issue: an orphan-recovery draft or a worker For/Ref checkpoint
_pr_checkpoint_nonclosing_draft_links_issue() {
	local pr_json="$1"
	local linked_issue="$2"
	[[ "$linked_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	jq -e --argjson issue "$linked_issue" \
		"${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS} checkpoint_draft_links(\$issue)" \
		<<<"$pr_json" >/dev/null 2>&1 || return 1
	return 0
}

# Exact checkpoint linkage: one same-repository closing identity, or one of the
# non-closing checkpoint draft rules above (GH#34008 and worker For/Ref drafts).
# Args: $1=PR JSON, $2=repo slug, $3=linked issue number
_pr_checkpoint_pr_links_issue() {
	local pr_json="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	if _pr_closing_link_matches_issue "$pr_json" "$repo_slug" "$linked_issue"; then
		return 0
	fi
	_pr_checkpoint_nonclosing_draft_links_issue "$pr_json" "$linked_issue" || return 1
	return 0
}

#aidevops:trust-boundary — GH#36138: a worker that needs brief-owner input may
# label its own draft hold-for-review. The owner's validated exact-head approval
# is that input, so it supersedes only a hold the approved runner applied to its
# own draft before the approval. A hold from any other actor, a reapplication
# after the approval, a PR-only merge contract (fail-safe on any marker), a
# feedback-route automation hold or a release approval gate keeps protecting
# the checkpoint. Unreadable label history fails closed.
# Args: $1=repo slug, $2=PR JSON, $3=issue JSON, $4=comments JSON (paginated or
#       flat), $5=validated approval JSON (pr, runner, approval_id)
# Returns: 0 when the PR hold is superseded, 1 otherwise, 2 history unreadable
_pr_checkpoint_self_hold_superseded() {
	local repo_slug="$1" pr_json="$2" issue_json="$3" comments_json="$4" approval="$5"
	local pr_number="" runner="" approval_id="" approved_at=""
	pr_number=$(jq -er '.pr | numbers' <<<"$approval" 2>/dev/null) || return 1
	runner=$(jq -er '.runner | strings' <<<"$approval" 2>/dev/null) || return 1
	approval_id=$(jq -er '.approval_id | numbers' <<<"$approval" 2>/dev/null) || return 1
	approved_at=$(jq -er --argjson id "$approval_id" '
		[arrays | flatten[] | objects | select(.id == $id) | .created_at | strings] | first // empty
	' <<<"$comments_json" 2>/dev/null) || return 1
	_pr_checkpoint_runner_hold_before "$repo_slug" "$pr_json" "$issue_json" "$comments_json" \
		"$pr_number" "$runner" "$approved_at"
	return $?
}

#aidevops:trust-boundary — GH#36138 and t19293 (GH#39919): one rule for when a
# hold-for-review on a worker draft is only that runner's own request for input
# made before a trusted answer (an exact approval, or a terminal-blocker re-arm
# receipt) at $7. Every labelled hold event must be by the runner and before
# the cutoff. A PR-only contract, release approval gate or feedback-route
# automation hold keeps protecting the draft.
# Args: $1=repo slug, $2=PR JSON, $3=issue JSON, $4=comments JSON (paginated or
#       flat), $5=PR number, $6=runner login, $7=cutoff ISO time
# Returns: 0 when the hold is the runner's own and older, 1 otherwise,
#          2 when the PR label history is unreadable (fail closed)
_pr_checkpoint_runner_hold_before() {
	local repo_slug="$1" pr_json="$2" issue_json="$3" comments_json="$4" pr_number="$5" runner="$6"
	local cutoff="$7" pr_events=""
	jq -e --arg hold "$_PCTL_HOLD_LABEL" '
		[.labels[]? | (.name? // .) | strings] as $names |
		($names | index($hold)) != null and ($names | index("release-approval-required")) == null
	' <<<"$pr_json" >/dev/null 2>&1 || return 1
	[[ "$pr_number" =~ ^[1-9][0-9]*$ && "$runner" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]] || return 1
	[[ "$cutoff" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || return 1
	jq -e --arg runner "$runner" '(.author.login // "") == $runner' <<<"$pr_json" >/dev/null 2>&1 || return 1
	jq -e '(.body // "") | contains("<!-- aidevops:completion-contract:pr-only/v1 -->") | not' \
		<<<"$issue_json" >/dev/null 2>&1 || return 1
	jq -e --argjson pr "$pr_number" '
		[arrays | flatten[] | objects] |
		any(.[]; (.body // "") | test("feedback-route:automation-hold:[^:]*:PR" + ($pr | tostring) + ":")) | not
	' <<<"$comments_json" >/dev/null 2>&1 || return 1
	pr_events=$(gh api "repos/${repo_slug}/issues/${pr_number}/events?per_page=100" --paginate --slurp 2>/dev/null) || return 2
	jq -e --arg hold "$_PCTL_HOLD_LABEL" --arg labeled "$_PCTL_LABELED_EVENT" \
		--arg runner "$runner" --arg cutoff "$cutoff" '
		arrays | [flatten[] | objects | select(.event == $labeled and (.label.name // "") == $hold)] as $holds |
		($holds | length) > 0 and
		all($holds[]; (.actor.login // "") == $runner and
			((.created_at // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")) and (.created_at < $cutoff))
	' <<<"$pr_events" >/dev/null 2>&1 || return 1
	return 0
}

#aidevops:trust-boundary — only an authenticated exact revision envelope may
# relax provenance/absent assignment; every other protective label remains
# enforced (a runner's own superseded draft hold: GH#36138).
_pr_checkpoint_revised_target() {
	local repo_slug="$1" pr_json="$2" issue_json="$3" comments_json="$4"
	local assignee="$5" lease="${6:-}" session="${7:-}" claiming="${8:-false}"
	local approval="" linked_issue="" pr_number="" normalized_issue="" normalized_pr=""
	local status_prefix="status:" blocked_status="status:blocked"
	local trusted_logins=""
	# Claim producers reread raw REST comments before and after consensus. Apply
	# the same verified-unedited proof used by discovery at this shared boundary.
	comments_json=$(_pr_checkpoint_normalise_hidden_unedited "$comments_json") || return 2
	# 2 denotes unavailable metadata; callers must not diagnose consumed approval.
	trusted_logins=$(_pr_checkpoint_trusted_logins "$comments_json" "$repo_slug") || return 2
	# Keep complete metadata off exec argv (GH#35632), including the potentially
	# large trusted-author list. Slurp all four documents before emitting input;
	# malformed or incomplete metadata must never authorize a continuation.
	approval=$(printf '%s\n' "$pr_json" "$issue_json" "$comments_json" "$trusted_logins" |
		jq -se --arg repo "$repo_slug" \
		--arg assignee "$assignee" --arg lease "$lease" --arg session "$session" --argjson claiming "$claiming" \
		--arg prelaunch "${AIDEVOPS_PR_CHECKPOINT_REQUIRE_PRELAUNCH:-0}" \
		'select(length == 4 and (.[0] | type) == "object" and (.[1] | type) == "object" and
			(.[2] | type) == "array" and (.[3] | type) == "array") |
		{repo:$repo,pr:.[0],issue:.[1],comments:.[2],trusted_logins:.[3],assignee:$assignee,lease:$lease,session:$session,
		claiming:$claiming,require_prelaunch:($prelaunch == "1")}' |
		python3 "$_PR_CHECKPOINT_REVISION_VALIDATOR") || return 1
	local approval_actor="" permission=""
	approval_actor=$(jq -er '.approval_actor' <<<"$approval") || return 1
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$approval_actor" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	permission=$(gh api "repos/${repo_slug}/collaborators/${approval_actor}/permission" --jq '.permission') || return 2
	case "$permission" in admin | maintain | write) ;; *) return 1 ;; esac
	linked_issue=$(jq -r '.issue' <<<"$approval") || return 1
	pr_number=$(jq -r '.pr' <<<"$approval") || return 1
	if jq -e --arg prefix "$status_prefix" --arg blocked "$blocked_status" \
		'[.labels[].name | select(startswith($prefix))] == [$blocked]' <<<"$issue_json" >/dev/null; then
		# Comments update issue.updated_at as well, including our own claim during
		# consensus. Check lifecycle events so that claim remains valid but a later
		# label removal/reapplication cannot revive the approved blocked snapshot.
		local lifecycle_events="" blocked_snapshot=""
		blocked_snapshot=$(jq -er '.blocked_issue_updated_at' <<<"$approval") || return 1
		lifecycle_events=$(gh api "repos/${repo_slug}/issues/${linked_issue}/events?per_page=100" --paginate --slurp) || return 2
		jq -e --arg snapshot "$blocked_snapshot" --arg prefix "$status_prefix" --arg blocked "$blocked_status" \
			--arg labeled "$_PCTL_LABELED_EVENT" '
			arrays | flatten |
			[.[] | select(.event == $labeled or .event == "unlabeled") |
				select(.label.name | startswith($prefix))] |
			any(.event == $labeled and .label.name == $blocked) and
			all(.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T") and . <= $snapshot)
		' <<<"$lifecycle_events" >/dev/null || return 1
	fi
	normalized_pr="$pr_json"
	if ! _pr_closing_link_matches_issue "$pr_json" "$repo_slug" "$linked_issue"; then
		# A signed exact pair can recover a partial For/Ref-only checkpoint,
		# never conflicting closing links or an arbitrary bare mention.
		normalized_pr=$(jq -e --argjson issue "$linked_issue" --arg repo "$repo_slug" "${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS}"'
			select((.closingIssuesReferences | type) == "array" and (.closingIssuesReferences | length) == 0) |
			select(for_issue_line($issue) or (checkpoint_reference_issues == [$issue])) |
			($repo | split("/")) as $parts |
			.closingIssuesReferences = [{number:$issue,repository:{name:$parts[1],owner:{login:$parts[0]}}}]
		' <<<"$pr_json") || return 1
	fi
	# The exact approval supplies missing provenance only in this local view.
	# Keep all real labels so protective labels still reject the checkpoint,
	# except the runner's own pre-approval draft hold it answers (GH#36138).
	local self_hold_superseded=false
	if _pr_checkpoint_self_hold_superseded "$repo_slug" "$pr_json" "$issue_json" "$comments_json" "$approval"; then
		self_hold_superseded=true
	else
		local hold_rc=$?
		[[ "$hold_rc" -ne 2 ]] || return 2
	fi
	normalized_pr=$(jq -e --argjson drop_hold "$self_hold_superseded" --arg hold "$_PCTL_HOLD_LABEL" \
		"${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS}"'
		select((.labels | type) == "array") |
		(if $drop_hold then .labels |= map(select((.name? // .) != $hold)) else . end) |
		.labels += [{name:worker_origin_label}]
	' <<<"$normalized_pr") || return 1
	approval=$(jq -ec --argjson superseded "$self_hold_superseded" \
		'. + {self_hold_superseded:$superseded}' <<<"$approval") || return 1
	# The validator requires an approval-time blocked snapshot; the event fence
	# above rejects later lifecycle changes before this sole-blocked normalization.
	# Conflicting statuses and every other hold remain visible to the predicate.
	normalized_issue=$(jq --arg interactive_label "$_PCTL_INTERACTIVE_LABEL" \
		--arg prefix "$status_prefix" --arg blocked "$blocked_status" \
		'.labels |= map(select(.name != $interactive_label)) |
		if [.labels[].name | select(startswith($prefix))] == [$blocked] then
			(if (.assignees | length) == 0 then "status:available" else "status:in-review" end) as $status |
			.labels |= map(if .name == $blocked then .name = $status else . end)
		else . end' <<<"$issue_json") || return 1
	_pr_checkpoint_pr_metadata_is_eligible "$normalized_pr" "$repo_slug" "$pr_number" \
		"$linked_issue" "" "" "$(jq -r '.runner' <<<"$approval")" || return 1
	# The revision validator above authorizes the original owner or an unassigned
	# issue before this claim transfers ownership to the successor.
	_pr_checkpoint_issue_metadata_is_eligible "$normalized_issue" "$linked_issue" "" "[]" "" true || return 1
	printf '%s\n' "$approval"
	return 0
}

# Args: $1=PR JSON, $2=repo slug, $3=PR number, $4=linked issue,
#       $5=expected SHA (optional), $6=expected ref (optional),
#       $7=expected checkpoint author (optional)
_pr_checkpoint_pr_metadata_is_eligible() {
	local pr_json="$1"
	local repo_slug="$2"
	local pr_number="$3"
	local linked_issue="$4"
	local expected_head_sha="${5:-}"
	local expected_head_ref="${6:-}"
	local expected_author="${7:-}"

	[[ "$pr_number" =~ ^[1-9][0-9]*$ && "$linked_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	_pr_checkpoint_pr_links_issue "$pr_json" "$repo_slug" "$linked_issue" || return 1

	printf '%s' "$pr_json" | jq -e --argjson pr "$pr_number" \
		--arg expected_head_sha "$expected_head_sha" --arg expected_head_ref "$expected_head_ref" \
		--arg expected_author "$expected_author" --arg interactive_label "$_PCTL_INTERACTIVE_LABEL" \
		--arg hold_label "$_PCTL_HOLD_LABEL" --arg takeover_label "$_PCTL_TAKEOVER_LABEL" '
		def names: [.labels[]? | if type == "string" then . else (.name // empty) end];
		def worker_owned: names | any(. == "origin:worker" or . == $takeover_label);
		# GH#39908: the pulse handover label releases interactive provenance only.
		def handed_over: names | any(. == $takeover_label);
		def protected: handed_over as $handed_over | names | any(
			(. == $interactive_label and ($handed_over | not)) or . == $hold_label or
			. == "no-auto-dispatch" or . == "no-takeover" or
			. == "needs-maintainer-review" or . == "persistent"
		);
		(.number == $pr) and (((.state // "") | ascii_upcase) == "OPEN") and
		(.isDraft == true) and (.isCrossRepository == false) and
		worker_owned and (protected | not) and
		(($expected_author | length) == 0 or (.author.login // "") == $expected_author) and
		(((.headRefName // "") | length) > 0) and (((.headRefOid // "") | length) > 0) and
		(($expected_head_sha | length) == 0 or .headRefOid == $expected_head_sha) and
		(($expected_head_ref | length) == 0 or .headRefName == $expected_head_ref)
	' >/dev/null 2>&1 || return 1
	return 0
}

# One trust and ordering rule for issue coordination comments, whether raw
# `gh api --paginate --slurp` pages or a flat array: the newest trusted release,
# claim, launch or interactive-claim event decides who owns the issue now.
# Every jq consumer in this library uses these definitions so the rule cannot
# drift between them. `flatten` merges page nesting and keeps comment objects.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
_PCTL_COORDINATION_JQ_DEFS='
	def pctl_comments: if type == "array" then flatten else [] end;
	def pctl_trusted_comments:
		[pctl_comments[]? | select((.author_association // "") as $association |
			$association == "OWNER" or $association == "MEMBER" or $association == "COLLABORATOR")];
	def pctl_newest_coordination_body:
		[pctl_trusted_comments[]
			| select((.body // "") | test("(^|\\n)(CLAIM_RELEASED reason=|DISPATCH_CLAIM |Dispatching worker|Interactive session claimed)"))
			| {body: (.body // ""), created_at: (.created_at // ""), id: ((.id // 0) | tonumber? // 0)}]
		| sort_by(.created_at, .id)
		| last
		| (.body // "");
	# GH#37779: an approval comment fences scheduling only inside the same
	# 24-hour window pr-checkpoint-revision.py accepts. An unreadable creation
	# time fails closed (still unexpired).
	def pctl_approval_unexpired($ttl):
		((.created_at // "") | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $created |
		($created == null or (now - $created) <= $ttl);
	def pctl_field($key):
		[split(" ")[] | select(startswith($key + "=")) | ltrimstr($key + "=")] | if length == 1 then .[0] else "" end;
	# Duplicated identity fields are ambiguous evidence, never consumption.
	def pctl_unambiguous:
		[split(" ")[] | select(contains("=")) | split("=")[0]] | group_by(.) | all(length == 1);
	# An explicit _release_body_unedited=false (collector saw a possible
	# same-second body edit) is edited evidence; absent means raw REST input.
	def pctl_unedited:
		([.created_at | strings] | length) == 1 and (.updated_at // .created_at) == .created_at and
		(._release_body_unedited != false);
	def pctl_approval_owns_scheduling($ttl):
		(pctl_trusted_comments | sort_by(.created_at, .id)) as $comments |
		([$comments[] | select((.body // "") | test("(^|\\n)CHECKPOINT_CONTINUATION_APPROVED "))] | last) as $approval |
		if $approval == null then false
		elif ($approval | pctl_approval_unexpired($ttl) | not) then false
		else
			([ $comments[] | select(.id > $approval.id and pctl_unedited) as $claim |
			  ($claim.body // "" | split("\n")[] | select(startswith("DISPATCH_CLAIM ") and pctl_unambiguous)) as $line |
			  select(($line | pctl_field("checkpoint_approval")) == ($approval.id | tostring)) |
			  ($line | pctl_field("nonce")) as $nonce |
			  $comments[] | select(.id > $claim.id and pctl_unedited) |
			  (.body // "" | split("\n")[] | select(startswith("CLAIM_RELEASED ") and pctl_unambiguous)) as $release |
			  ($release | pctl_field("claim_id")) as $release_claim |
			  ($release | pctl_field("nonce")) as $release_nonce |
			  select(($release | pctl_field("reason")) != "" and
			         ($release_claim != "" or ($nonce != "" and $release_nonce != "")) and
			         ($release_claim == "" or $release_claim == ($claim.id | tostring)) and
			         ($release_nonce == "" or ($nonce != "" and $release_nonce == $nonce))) ] | length == 0)
		end;
'
# Revision approvals expire after this many seconds (pr-checkpoint-revision.py).
_PCTL_APPROVAL_TTL_SECONDS=86400

#######################################
# Verify that the newest trusted coordination event is the worker's explicit
# draft-checkpoint release. This prevents old checkpoint markers from
# overriding a later human claim or worker dispatch.
# GH#33545: worker_merged_partial is intentionally not accepted — it means the
# partial PR merged and no draft remains to continue on an exact head.
# Args: $1=raw paginated comments JSON, $2=checkpoint runner
# Returns: 0 when exact trusted evidence is current, 1 otherwise
#######################################
_pr_checkpoint_comments_have_verified_release() {
	local comments_json="$1"
	local checkpoint_runner="$2"
	local marker="CLAIM_RELEASED reason=worker_draft_checkpoint runner=${checkpoint_runner} "
	[[ "$checkpoint_runner" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]] || return 1

	# GH#43983: the exemption survives the admitted continuation's own chain.
	# The newest trusted release is the checkpoint marker, or every trusted
	# coordination event after the newest such marker is a DISPATCH_CLAIM or
	# CLAIM_RELEASED posted by the same runner. Any other runner, a dispatch
	# launch line or an "Interactive session claimed" event ends the exemption.
	printf '%s' "$comments_json" | jq -e --arg marker "$marker" \
		--arg runner_tag " runner=${checkpoint_runner} " \
		"${_PCTL_COORDINATION_JQ_DEFS}"'
		def events: [pctl_trusted_comments[]
			| select((.body // "") | test("(^|\\n)(CLAIM_RELEASED reason=|DISPATCH_CLAIM |Dispatching worker|Interactive session claimed)"))
			| {body: (.body // ""), created_at: (.created_at // ""), id: ((.id // 0) | tonumber? // 0)}]
			| sort_by(.created_at, .id);
		def own_chain: (.body | split("\n")[0] + " ") as $first |
			($first | (startswith("DISPATCH_CLAIM ") or startswith("CLAIM_RELEASED reason="))) and
			($first | contains($runner_tag)) and
			((.body | test("(^|\\n)(Dispatching worker|Interactive session claimed)")) | not);
		events as $ev |
		([range(0; $ev | length) | select($ev[.].body | contains($marker))] | last) as $idx |
		$idx != null and ($ev[$idx + 1:] | all(own_chain))' \
		>/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Report whether the newest trusted coordination event is an interactive
# session claim: a human session then owns the objective, whatever the labels.
# Args: $1=raw paginated or flat comments JSON
# Returns: 0 when a trusted interactive claim is the newest event, 1 otherwise
#######################################
_pr_checkpoint_comments_newest_is_interactive_claim() {
	local comments_json="$1"

	printf '%s' "$comments_json" | jq -e \
		"${_PCTL_COORDINATION_JQ_DEFS}"' pctl_newest_coordination_body | test("(^|\\n)Interactive session claimed")' \
		>/dev/null 2>&1 || return 1
	return 0
}

# Args: $1=REST issue JSON, $2=linked issue number, $3=expected assignee (optional),
#       $4=raw trusted-comments source JSON (optional), $5=checkpoint runner (optional)
_pr_checkpoint_issue_metadata_is_eligible() {
	local issue_json="$1"
	local linked_issue="$2"
	local expected_assignee="${3:-}"
	local comments_json="${4:-[]}"
	local checkpoint_runner="${5:-$expected_assignee}"
	# JSON booleans for jq --argjson: the runner's own draft-checkpoint release
	# is the newest event, or a trusted interactive session claim is.
	local interactive_checkpoint=false
	local interactive_claimed=false
	local allow_released="${6:-false}"

	[[ "$linked_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	# A blocked release requires the revised envelope regardless of provenance.
	# It must not fall back to legacy eligibility by dropping origin:interactive.
	# GH#34758/GH#41043: runner-local capability and transient shared contention
	# need a capable runner or bounded retry rather than a brief change. That holds
	# after the released-issue continuation claims the issue. The successor's
	# worker fence runs with the issue assigned to it while the capability
	# release is still the newest coordination event, so an exception limited to
	# the released state stopped every capability continuation before launch.
	# Assignment, lifecycle and protective labels are still enforced below.
	# GH#37779: only an unexpired approval owns scheduling. Past its 24-hour
	# expiry the revision route can no longer launch, so the legacy route and
	# its re-arm windows apply again; a newer approval re-fences it.
	if jq -e --argjson ttl "$_PCTL_APPROVAL_TTL_SECONDS" "${_PCTL_COORDINATION_JQ_DEFS}"'
		pctl_approval_owns_scheduling($ttl) or
		(pctl_newest_coordination_body |
			test("(^|\\n)CLAIM_RELEASED reason=blocked ") and
			(test("(^|\\n)Terminal blocker: reason=(runner_capability_unmet|resource_contended) ") | not))
	' <<<"$comments_json" >/dev/null 2>&1; then
		return 1
	fi
	if _pr_checkpoint_comments_have_verified_release "$comments_json" "$checkpoint_runner"; then
		interactive_checkpoint=true
	fi
	if _pr_checkpoint_comments_newest_is_interactive_claim "$comments_json"; then
		interactive_claimed=true
	fi
	printf '%s' "$issue_json" | jq -e --argjson issue "$linked_issue" \
		--arg expected_assignee "$expected_assignee" \
		--argjson interactive_checkpoint "$interactive_checkpoint" --arg interactive_label "$_PCTL_INTERACTIVE_LABEL" \
		--argjson interactive_claimed "$interactive_claimed" --arg auto_dispatch_label "$_PCTL_AUTO_DISPATCH_LABEL" \
		--argjson allow_released "$allow_released" --arg hold_label "$_PCTL_HOLD_LABEL" '
		def names: [.labels[]? | if type == "string" then . else (.name // empty) end];
		def has_label($name): names | any(. == $name);
		def lifecycle_statuses: [names[] | select(startswith("status:"))];
		def runnable_status:
			lifecycle_statuses as $statuses |
			(($statuses | length) == 1) and
			($statuses[0] == "status:queued" or
				$statuses[0] == "status:in-progress" or
				$statuses[0] == "status:in-review" or
				($allow_released and $statuses[0] == "status:available" and ((.assignees // []) | length) == 0));
		# GH#35883: origin:* labels are provenance and auto-dispatch authorizes
		# worker pickup (reference/task-lifecycle.md), as _dispatch_has_interactive_hold
		# applies it. Interactive provenance holds a worker draft only without
		# auto-dispatch, or while a newer trusted interactive claim owns the issue.
		def interactive_hold:
			($interactive_checkpoint | not) and
			((has_label($auto_dispatch_label) | not) or $interactive_claimed);
		def protected: interactive_hold as $hold | names | any(
			. == "needs-maintainer-review" or . == "needs-maintainer-permissions" or
			. == "no-auto-dispatch" or . == $hold_label or . == "persistent" or
			(. == $interactive_label and $hold) or
			. == "parent-task" or . == "research" or
			. == "research-task" or . == "blocked" or . == "on hold"
		);
		(.number == $issue) and (((.state // "") | ascii_downcase) == "open") and
		((.pull_request // null) == null) and runnable_status and (protected | not) and
		(((.assignees // []) | length) == 1 or
			($allow_released and ((.assignees // []) | length) == 0)) and
		(($allow_released and ((.assignees // []) | length) == 0) or
			(((.assignees[0].login // "") | length) > 0 and
			(($expected_assignee | length) == 0 or .assignees[0].login == $expected_assignee)))
	' >/dev/null 2>&1 || return 1
	return 0
}
