#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Checkpoint release evidence and attention-comment functions; sourced by the orchestrator.

[[ -n "${_PCC_ATTENTION_LOADED:-}" ]] && return 0
_PCC_ATTENTION_LOADED=1

_pcc_approval_template() {
	local repo="$1" pr="$2" issue="$3" release_id="$4" attempt="$5" pr_json="" issue_json="" comments=""
	local option="" acknowledged="[]" terminal_acknowledged="[]" tooling_commit=""
	local trusted_logins=""
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$pr" =~ ^[1-9][0-9]*$ &&
		"$issue" =~ ^[1-9][0-9]*$ && "$release_id" =~ ^[1-9][0-9]*$ && "$attempt" == attempt:* ]] || return 2
	# Explicit operators only; automatic callers supply neither acknowledgement.
	shift 5
	for option in "$@"; do
		[[ -n "$option" ]] || continue
		if [[ "$option" =~ ^--acknowledge-unattributed=[1-9][0-9]*(,[1-9][0-9]*)*$ && "$acknowledged" == "[]" ]]; then
			acknowledged="[${option#--acknowledge-unattributed=}]"
		elif [[ "$option" =~ ^--acknowledge-terminal-without-release=[1-9][0-9]*(,[1-9][0-9]*)*$ && "$terminal_acknowledged" == "[]" ]]; then
			terminal_acknowledged="[${option#--acknowledge-terminal-without-release=}]"
		elif [[ "$option" =~ ^--diagnostic-tooling-commit=([0-9a-f]{40}|[0-9a-f]{64})$ && -z "$tooling_commit" ]]; then
			tooling_commit="${option#--diagnostic-tooling-commit=}"
		else
			printf 'approval-template: unsupported, duplicate or malformed option\n' >&2
			return 2
		fi
	done
	pr_json=$(gh pr view "$pr" --repo "$repo" --json number,headRefOid,headRefName,author) || return 1
	issue_json=$(gh api "repos/${repo}/issues/${issue}") || return 1
	# GH#33997: the validator refuses releases dispatch-approved would reject.
	comments=$(_pcc_issue_comments "$repo" "$issue") || return 1
	trusted_logins=$(_pr_checkpoint_trusted_logins "$comments" "$repo") || return 1
	local executorless="[]"
	executorless=$(_pcc_executorless_releases "$comments" "$release_id" "$trusted_logins") || executorless="[]"
	printf '%s' "$comments" | jq --arg repo "$repo" --argjson pr "$pr_json" --argjson issue "$issue_json" \
		--argjson release_id "$release_id" --arg attempt "$attempt" --argjson trusted_logins "$trusted_logins" \
		--argjson acknowledged "$acknowledged" --argjson terminal_acknowledged "$terminal_acknowledged" \
		--argjson executorless "$executorless" \
		--arg tooling_commit "$tooling_commit" \
		'{repo:$repo,pr:$pr,issue:$issue,release_id:$release_id,attempt:$attempt,comments:.,trusted_logins:$trusted_logins,acknowledge_unattributed:$acknowledged,acknowledge_terminal_without_release:$terminal_acknowledged,executorless_release_ids:$executorless} +
		 (if $tooling_commit == "" then {} else {diagnostic_tooling_commit:$tooling_commit} end)' |
		python3 "$_PR_CHECKPOINT_REVISION_VALIDATOR" template
	return $?
}

#######################################
# Find the blocked release that owns an open worker draft (GH#33132).
# The newest trusted CLAIM_RELEASED must be reason=blocked, posted by the PR
# author, with no later coordination event (claim, lease, dispatch, release or
# interactive claim) that would mean someone already owns the objective. The
# released attempt's own closing terminal lease is not ownership (GH#33839).
# GH#35683: a ready lease pairs only with a release in the same claim episode
# (after the newest DISPATCH_CLAIM before that release). When the newest blocked
# release closes a claim that never reached ready, report the earlier blocked
# checkpoint release and attempt it follows (approval-template then lists the
# never-ready claim as blocked_before_ready), or mark it unpaired; never pair
# the never-ready release with an older attempt.
# Args: $1=comments JSON (paginated or flat), $2=runner login, $3=dedup key
# Output: release_id<TAB>attempt (or - when absent)<TAB>already_posted(true|false)
#         <TAB>never-ready blocked release id, "unpaired", or -
# Returns: 0 when a blocked checkpoint release owns the draft, 1 otherwise
#######################################
_pcc_blocked_release_evidence() {
	local comments="$1" runner="$2" key="$3"
	local trusted_logins="${4:-[]}"
	jq -er --arg runner "$runner" --arg key "$key" --argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		# GH#35920: no `as` binding after `and`; jq 1.8 would bind the whole
		# conjunction (a boolean) to the variable instead of the release line.
		def blocked_by_runner:
			unedited and login == $runner and (contention_release | not) and
			([body_lines | select(is_release)] | first // ""
				| field("reason") == "blocked" and field("runner") == $runner);
		def episode_attempt($c; $rid):
			episode_attempt($c; $rid; $runner);
		# Walk back over blocked releases that closed never-ready claims.
		def checkpoint($c; $rid):
			episode_attempt($c; $rid) as $attempt
			| episode_start($c; $rid) as $start
			| if $attempt != "" then {id: $rid, attempt: $attempt}
			elif $start < 0 then null
			else ([$c[] | select(.id < $start and any(body_lines; is_release))] | last) as $prior
				| if $prior != null and ($prior | blocked_by_runner) then checkpoint($c; $prior.id) else null end
			end;
		[flatten[] | select(trusted_event)]
		| sort_by(.id) as $c
		| ([$c[] | select(any(body_lines; is_release))] | last) as $release
		| select($release != null and ($release | blocked_by_runner))
		| select([$c[] | select(.id > $release.id and ownership($c))] | length == 0)
		| episode_attempt($c; $release.id) as $own
		| (if $own != "" or episode_start($c; $release.id) < 0 then
				{id: $release.id, attempt: $own, successor: "-"}
			else (checkpoint($c; $release.id) // null) as $found
				| if $found == null then {id: $release.id, attempt: "", successor: "unpaired"}
				else $found + {successor: ($release.id | tostring)} end
			end) as $pick
		| [($pick.id | tostring), (if $pick.attempt == "" then "-" else $pick.attempt end),
			(any($c[]; (.body // "") | contains($key + " release=" + ($pick.id | tostring) + " -->")) | tostring),
			$pick.successor]
		| @tsv
	' <<<"$comments"
	return $?
}

# GH#33850: exit classifications are not proof that a preserved draft landed.
# Other runners may release while the draft author is offline, so bind trust to
# association and current ownership, not PR authorship. GH#36019: continuation-
# eligible reasons (including clean/worker_complete) belong to dispatch-stalled
# and `blocked` to the approval path; every other reason (for example
# capability_limit) gets this record instead of a silent hold.
# Output: release_id<TAB>reason<TAB>already_posted (deduplicated per head).
_pcc_completed_release_evidence() {
	local comments="$1" key="$2"
	local trusted_logins="${3:-[]}"
	jq -er --arg key "$key" --arg pattern "$_PCC_STALL_RELEASE_PATTERN" \
		--argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(trusted_event)]
		| sort_by(.id) as $c
		| ([$c[] | select(ownership($c))] | last) as $release
		| select($release != null and ($release | unedited))
		| ([$release | body_lines | select(is_release)] | first // "") as $line
		| ($line | field("reason")) as $reason
		| select($reason | test("^[a-z][a-z0-9_:.-]*$"))
		| select(($release | blocked_release | not) and ($reason | test($pattern) | not))
		| select(($line | field("runner")) == ($release | login))
		| [($release.id | tostring), $reason,
			(any($c[]; (.body // "") | contains($key + " release=")) | tostring)]
		| @tsv
	' <<<"$comments"
	return $?
}

#######################################
# GH#40725: bounded exit for an attention-only draft. Blocked and non-stall
# releases (for example permission_required) only ever got an attention record,
# and pr-checkpoint-terminal-action.sh was reachable solely from dispatch-stalled,
# so the draft held its issue forever. After the terminal window measured from
# the newest attention record for this release (or the release itself), take
# the existing guarded terminal action (land if landable, else close keeping
# the branch). Every eligibility gate lives in _pcc_terminal_checkpoint_action.
# Args: $1=repo, $2=issue, $3=PR, $4=head, $5=release id, $6=comments JSON,
#       $7=dedup key, $8=trusted logins JSON
# Output: STALLED_CHECKPOINT_TERMINAL_* line when the action ran
# Returns: 0 action taken or already recorded, 1 not due, deferred or skipped
#######################################
_pcc_attention_terminal_action() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" comments="$6" key="$7"
	local trusted_logins="${8:-[]}" epochs="" attention_epoch="" release_epoch=""
	[[ "$release_id" =~ ^[1-9][0-9]*$ ]] || return 1
	epochs=$(jq -r --arg key "${key} release=${release_id}" --argjson rid "$release_id" \
		--argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(trusted_event)] as $c
		| ([$c[] | select(.id == $rid) | .created_at | epoch] | first // 0) as $rel
		| ([$c[] | select((.body // "") | contains($key)) | .created_at | epoch] | max // 0) as $att
		| [($att | tostring), ($rel | tostring)] | @tsv
	' <<<"$comments" 2>/dev/null) || return 1
	IFS=$'\t' read -r attention_epoch release_epoch <<<"$epochs"
	_pcc_terminal_action_due "${attention_epoch:-0}" "${release_epoch:-0}" || return 1
	_pcc_terminal_checkpoint_action "$repo" "$issue" "$pr" "$head" "$release_id" attention_only || return 1
	return 0
}

#######################################
# GH#40725: terminal action for a blocked draft whose approval route is dead
# (no attempt to bind, or the approval template refuses). Capability releases
# and working approval templates keep their existing routes.
# Args: repo, issue, PR, head, release id, attempt (may be empty), comments
#       JSON, dedup key, trusted logins JSON
# Returns: 0 terminal action taken or recorded, 1 otherwise
#######################################
_pcc_blocked_dead_route_terminal() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" attempt="$6"
	local comments="$7" key="$8" trusted_logins="$9"
	local refusal="" token="none" detail=""
	_pcc_is_capability_release "$comments" "$release_id" && return 1
	if [[ -n "$attempt" ]]; then
		refusal=$(_pcc_refusal_token "$repo" "$pr" "$issue" "$release_id" "$attempt") || refusal=""
		IFS=$'\t' read -r token detail <<<"$refusal"
		[[ "$token" =~ ^[a-z][a-z0-9_]*$ && "$token" != none ]] || return 1
	fi
	_pcc_attention_terminal_action "$repo" "$issue" "$pr" "$head" "$release_id" \
		"$comments" "$key" "$trusted_logins" || return 1
	return 0
}

#######################################
# Already-attended blocked draft: each cycle re-checks the template (a changed
# refusal reason gets one new record; unpaired releases never had a template),
# then GH#40725 bounds a dead approval route with the terminal action.
# Args: repo, issue, PR, head, release id, attempt (may be empty), comments
#       JSON, dedup key, trusted logins JSON
# Returns: 0 handled, 1 on post failure
#######################################
_pcc_blocked_posted_attention() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" attempt="$6"
	local comments="$7" key="$8" trusted_logins="$9" recheck_out=""
	if [[ -n "$attempt" ]]; then
		recheck_out=$(_pcc_refusal_recheck "$repo" "$issue" "$pr" "$head" "$release_id" "$attempt" \
			"$key" "$comments" "$trusted_logins") || return 1
		if [[ -n "$recheck_out" ]]; then
			printf '%s\n' "$recheck_out"
			return 0
		fi
	fi
	_pcc_blocked_dead_route_terminal "$repo" "$issue" "$pr" "$head" "$release_id" \
		"$attempt" "$comments" "$key" "$trusted_logins" && return 0
	printf 'BLOCKED_CHECKPOINT_ATTENTION_EXISTS: PR #%s in %s head=%s release=%s issue=#%s\n' \
		"$pr" "$repo" "$head" "$release_id" "$issue"
	return 0
}

# Re-resolve trust on each live page set, including newly arrived peer runners.
_pcc_first_attention_id() {
	local repo="$1" issue="$2" needle="$3" comments="" trusted=""
	comments=$(_pcc_issue_comments "$repo" "$issue") || return 1
	trusted=$(_pr_checkpoint_trusted_logins "$comments" "$repo") || return 1
	jq -er --arg needle "$needle" --argjson trusted_logins "$trusted" "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(trusted_event) | select((.body // "") | contains($needle))
		 | .id | numbers] | min // 0
	' <<<"$comments" || return 1
	return 0
}

# GH#43255: retain the oldest trusted record. The only possible DELETE target
# is the ID returned by this invocation's POST, never an ID from the thread.
_pcc_post_attention_once() {
	local repo="$1" issue="$2" needle="$3" body="$4" detail="$5"
	local first="" own="" receipt="" outcome="EXISTS"
	first=$(_pcc_first_attention_id "$repo" "$issue" "$needle") || return 1
	if [[ "$first" == 0 ]]; then
		# Keep the writer in the caller's shell; capture only its receipt.
		receipt=$(mktemp) || return 1
		if ! gh api "repos/${repo}/issues/${issue}/comments" --method POST --raw-field body="$body" --jq .id >"$receipt"; then
			rm -f "$receipt"
			return 1
		fi
		own=$(<"$receipt")
		rm -f "$receipt"
		outcome="POSTED"
		if [[ "$own" =~ ^[1-9][0-9]*$ ]]; then
			first=$(_pcc_first_attention_id "$repo" "$issue" "$needle") || return 1
			if ((first > 0 && first < own)); then
				gh api "repos/${repo}/issues/comments/${own}" --method DELETE >/dev/null || return 1
				outcome="EXISTS"
			fi
		fi
	fi
	printf 'BLOCKED_CHECKPOINT_ATTENTION_%s: %s\n' "$outcome" "$detail"
	return 0
}

# A conservative attention outcome: neither unique remaining work nor a landed
# replacement can be inferred from an exit reason. Do not grant continuation or
# discard a checkpoint on that evidence alone. Reuse Pulse's existing entrypoint.
_pcc_completed_attention() {
	local repo="$1" issue="$2" pr="$3" head="$4" comments="$5" key="$6"
	local evidence="" release_id="" reason="" posted="" body=""
	local trusted_logins="${7:-[]}"
	evidence=$(_pcc_completed_release_evidence "$comments" "$key" "$trusted_logins") || return 1
	IFS=$'\t' read -r release_id reason posted <<<"$evidence"
	if [[ "$posted" == true ]]; then
		# GH#40725: no approval or continuation path exists for this reason.
		_pcc_attention_terminal_action "$repo" "$issue" "$pr" "$head" "$release_id" \
			"$comments" "$key" "$trusted_logins" && return 0
		printf 'BLOCKED_CHECKPOINT_ATTENTION_EXISTS: PR #%s in %s head=%s release=%s issue=#%s\n' \
			"$pr" "$repo" "$head" "$release_id" "$issue"
		return 0
	fi
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${key} release=${release_id} -->
BLOCKED_CHECKPOINT_ATTENTION pr=${pr} head=${head} release_comment=${release_id} reason=${reason}

A trusted worker released this issue as \`${reason}\` while draft PR #${pr} remains open at head \`${head}\`. This exit classification does not prove the checkpoint is complete or that its changes landed elsewhere. Ordinary redispatch remains held; this record grants no continuation or approval.

Next action for the brief owner (write access required): inspect the exact draft head and the default branch or replacement PR. If unique work remains, recover the exact checkpoint through the guarded continuation workflow, preserving all existing claim, approval and security gates. If complete, mark the draft ready for normal review. If its work already landed, close the draft with a pointer to the verified merged replacement. Do not discard unique work or infer completion from the release reason alone.

See \`reference/checkpoint-revision-recovery.md\`. Posted once per PR head, even if later workers release again.
<!-- ops:end -->"
	_pcc_post_attention_once "$repo" "$issue" "${key} release=" "$body" \
		"PR #${pr} in ${repo} head=${head} release=${release_id} reason=${reason}" || return 1
	return 0
}

#######################################
# Classify the current approval-template refusal for a blocked draft checkpoint.
# Only a validator refusal ("approval-template: ..." on stderr) counts; a
# transient gh/API failure is not a reason change. The diagnostic is metadata
# only (validator output is already sanitized) and is re-filtered here.
# Args: $1=repo, $2=pr, $3=issue, $4=release id, $5=attempt (attempt:<id>)
# Output: reason_token<TAB>sanitized diagnostic (or "none<TAB>-")
#######################################
_pcc_refusal_token() {
	local repo="$1" pr="$2" issue="$3" release_id="$4" attempt="$5"
	local err="" token="none" detail="-"
	[[ "$attempt" == attempt:* ]] || {
		printf 'none\t-\n'
		return 0
	}
	err=$(_pcc_approval_template "$repo" "$pr" "$issue" "$release_id" "$attempt" 2>&1 >/dev/null) && {
		printf 'none\t-\n'
		return 0
	}
	if [[ "$err" == "approval-template: "* ]]; then
		detail="${err#approval-template: }"
		detail="${detail//[^A-Za-z0-9 =_:.,;#\/-]/}"
		detail="${detail:0:300}"
		if [[ "$detail" =~ reason=([a-z][a-z0-9_]*) ]]; then
			token="${BASH_REMATCH[1]}"
		elif [[ "$detail" == "intervening coordination"* ]]; then
			token="intervening_coordination"
		elif [[ "$detail" == "release "* ]]; then
			token="release_not_eligible"
		else
			token="template_refused"
		fi
	fi
	[[ "$token" != none ]] || detail="-"
	printf '%s\t%s\n' "$token" "$detail"
	return 0
}

# Whether a trusted attention record already exists for this exact refusal.
# Args: $1=comments JSON, $2=dedup key, $3=release id, $4=reason token,
#       $5=trusted logins JSON
_pcc_refusal_posted() {
	local comments="$1" key="$2" release_id="$3" token="$4" trusted_logins="${5:-[]}"
	local needle="${key} release=${release_id} refusal=${token} -->"
	jq -e --arg needle "$needle" \
		--argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		any(flatten[] | select(trusted_event); (.body // "") | contains($needle))
	' <<<"$comments" >/dev/null
	return $?
}

# Whether the release comment is a runner-capability release (GH#35788).
_pcc_is_capability_release() {
	local comments="$1" release_id="$2"
	jq -e --argjson id "$release_id" --arg line "$_PCC_CAPABILITY_RELEASE_LINE" \
		'any(flatten[]; .id == $id and ((.body // "") | split("\n") | any(startswith($line))))' <<<"$comments" >/dev/null
	return $?
}

#######################################
# Re-check approval-template for an already-attended blocked draft checkpoint
# and post one new attention record when the refusal reason changes. Records are
# deduplicated per head, release and refusal reason. Grants nothing: no labels,
# approvals, holds or dispatch are touched.
# Args: $1=repo, $2=issue, $3=pr, $4=head, $5=release id, $6=attempt,
#       $7=dedup key, $8=comments JSON, $9=trusted logins JSON
# Returns: 0 always when nothing to do or posted, 1 on post failure
#######################################
_pcc_refusal_recheck() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" attempt="$6"
	local key="$7" comments="$8" trusted_logins="$9"
	local result="" token="" detail="" record=""
	_pcc_is_capability_release "$comments" "$release_id" && return 0
	result=$(_pcc_refusal_token "$repo" "$pr" "$issue" "$release_id" "$attempt") || return 0
	IFS=$'\t' read -r token detail <<<"$result"
	[[ "$token" =~ ^[a-z][a-z0-9_]*$ && "$token" != none ]] || return 0
	_pcc_refusal_posted "$comments" "$key" "$release_id" "$token" "$trusted_logins" && return 0
	record="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${key} release=${release_id} refusal=${token} -->
BLOCKED_CHECKPOINT_ATTENTION pr=${pr} head=${head} release_comment=${release_id} refusal=${token}

The approval template for draft PR #${pr} now refuses with \`${token}\`, so the earlier attention record's approval path no longer works. Diagnostic (metadata only): ${detail}

Next action for the brief owner (write access required): resolve the refusal named above (for example acknowledge or remove the stray release it names), then regenerate and publish the approval line printed by:

   \`pr-checkpoint-continuation-helper.sh approval-template ${repo} ${pr} ${issue} ${release_id} ${attempt}\`

Alternatively close draft PR #${pr} to discard the checkpoint. This record grants no approval and dispatches nothing. Posted once per PR head, release and refusal reason.
<!-- ops:end -->"
	_pcc_post_attention_once "$repo" "$issue" "${key} release=${release_id} refusal=${token} -->" "$record" \
		"PR #${pr} in ${repo} head=${head} release=${release_id} refusal=${token}" || return 1
	return 0
}

#######################################
# GH#35883: per-runner bound for runner_capability_unmet continuations. A
# runner whose own login released this head for a missing capability skips it,
# so the next runner can continue the head. Each login gets one try per head.
# A newer standalone `terminal-blocker-circuit:retry` from OWNER/MEMBER re-arms
# it once the operator has installed the prerequisite; as in
# terminal-blocker-circuit.sh, quoted or circuit-record retry text never does.
# Author identity is GitHub-authenticated, and the result can only withhold
# this runner's own dispatch, so no association trust is needed for the self
# evidence.
# Args: $1=comments JSON (paginated or flat), $2=head commit ISO date,
#       $3=this runner's authenticated login
# Output: id of this runner's newest capability release for the head
# Returns: 0 when this runner must skip the head, 1 otherwise
#######################################
_pcc_self_capability_release() {
	local comments="$1" head_date="$2" self="$3"
	_pcc_login_is_safe "$self" || return 1
	jq -er --arg head_date "$head_date" --arg self "$self" \
		--arg capability "$_PCC_CAPABILITY_RELEASE_LINE" --argjson trusted_logins '[]' "${_PCC_JQ_RELEASE_DEFS}"'
		def numeric_id: (.id | type) == "number";
		def self_capability_release: login == $self and blocked_release and
			any(body_lines; startswith($capability));
		def retry_directive: ((.author_association // "") as $a | $a == "OWNER" or $a == "MEMBER") and
			((.body // "") | test("(?m)^terminal-blocker-circuit:retry[ \\t]*\\r?$")) and
			((.body // "") | contains("aidevops:terminal-blocker-circuit") | not);
		($head_date | epoch) as $head_epoch
		| [flatten[] | select(type == "object" and numeric_id)] as $c
		| ([$c[] | select(retry_directive) | .id] | max // 0) as $retry_id
		| [$c[] | select(self_capability_release and .id > $retry_id and
			((.created_at // "") | (try epoch catch 0)) > $head_epoch) | .id]
		| max // empty
	' <<<"$comments"
	return $?
}

#######################################
# Report whether this runner already took part in the current head: any claim,
# lease, launch or release it authored after the head commit. Like
# _pcc_self_capability_release, the evidence is GitHub-authenticated authorship
# and can only withhold this runner's own dispatch, so association is not needed.
# Args: $1=comments JSON (paginated or flat), $2=head commit ISO date,
#       $3=this runner's authenticated login
# Returns: 0 when this runner has tried the head or the evidence is unreadable
#          (fail closed), 1 when it has not
#######################################
_pcc_runner_tried_head() {
	local comments="$1" head_date="$2" self="$3"
	local tried=""
	_pcc_login_is_safe "$self" || return 0
	tried=$(jq -r --arg head_date "$head_date" --arg self "$self" --argjson trusted_logins '[]' "${_PCC_JQ_RELEASE_DEFS}"'
		($head_date | epoch) as $head_epoch
		| any(flatten[] | objects; login == $self and coordination and
			((.created_at // "") | (try epoch catch 0)) > $head_epoch)
	' <<<"$comments" 2>/dev/null) || return 0
	[[ "$tried" == false ]] && return 1
	return 0
}

#######################################
# Decide whether a per-head attention record has aged into the re-arm window:
# the maintainer had _PCC_ATTENTION_REARM_SECONDS to push, close, mark ready or
# label the draft, and did nothing, so the work stays dispatchable.
# Args: $1=newest attention record epoch (0 when none)
# Returns: 0 when re-arm is allowed, 1 otherwise
#######################################
_pcc_attention_rearm_allowed() {
	local attention_epoch="$1"
	local now=""
	[[ "$_PCC_ATTENTION_REARM_SECONDS" -gt 0 && "$attention_epoch" =~ ^[1-9][0-9]*$ ]] || return 1
	now=$(date +%s) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	((now - attention_epoch >= _PCC_ATTENTION_REARM_SECONDS)) || return 1
	return 0
}

#######################################
# GH#37514: fleet-wide re-arm once every runner has tried the head. Without it
# a two- or three-runner fleet paused the head permanently within a day even
# though the per-PR fuse was not reached, and one runner's local capacity
# decided whether shared work continued. The window starts at the newer of the
# head's attention record and the current stall release and doubles for each
# further stall of the same head: stalls 2 -> 1x, 3 -> 2x, 4 -> 4x, capped at
# 2^_PCC_ATTENTION_REARM_MAX_DOUBLINGS. Every runner sees the same deadline;
# the fenced checkpoint claim admits exactly one, and its claim then owns the
# draft, so later runners see no current stall release.
# Args: $1=newest attention epoch, $2=current release epoch, $3=stalls since head
# Output: effective window in seconds; GH#37779: also printed when the window
#         is computable but not yet due, so the caller can name the wait
# Returns: 0 when the fleet re-arm is due, 1 otherwise
#######################################
_pcc_fleet_rearm_allowed() {
	local attention_epoch="$1" release_epoch="$2" stalls="$3"
	local anchor="" doublings="" window="" now=""
	[[ "$_PCC_ATTENTION_REARM_SECONDS" -gt 0 && "$attention_epoch" =~ ^[1-9][0-9]{0,11}$ &&
		"$stalls" =~ ^[0-9]{1,6}$ ]] || return 1
	[[ "$release_epoch" =~ ^[0-9]{1,12}$ ]] || return 1
	anchor="$attention_epoch"
	((release_epoch <= anchor)) || anchor="$release_epoch"
	doublings=$((stalls > 2 ? stalls - 2 : 0))
	((doublings <= _PCC_ATTENTION_REARM_MAX_DOUBLINGS)) || doublings="$_PCC_ATTENTION_REARM_MAX_DOUBLINGS"
	window=$((_PCC_ATTENTION_REARM_SECONDS << doublings))
	now=$(date +%s) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$window"
	((now - anchor >= window)) || return 1
	return 0
}

#######################################
# GH#37779: name why a paused head did not re-arm, so pulse diagnostics can
# tell the per-PR fuse and the all-runners-tried wait from a missing record.
# Args: $1=releases since PR creation, $2=newest attention epoch,
#       $3=fleet window seconds (empty when not computable)
# Output: per_pr_fuse | rearm_disabled | rearm_window_pending |
#         fleet_window_pending window=<seconds>s
#######################################
_pcc_rearm_block_reason() {
	local pr_releases="$1" attention_epoch="$2" fleet_window="${3:-}" nonprogress="${4:-$1}"
	if [[ "$nonprogress" -ge "$_PCC_MAX_PR_RELEASES" || "$pr_releases" -ge "$_PCC_MAX_PR_PROGRESS_RELEASES" ]]; then
		printf 'per_pr_fuse\n'
	elif [[ "$_PCC_ATTENTION_REARM_SECONDS" -eq 0 ]]; then
		printf 'rearm_disabled\n'
	elif ! _pcc_attention_rearm_allowed "${attention_epoch:-0}"; then
		printf 'rearm_window_pending\n'
	else
		printf 'fleet_window_pending window=%ss\n' "${fleet_window:-unknown}"
	fi
	return 0
}

#######################################
# The per-head attention record is a pause. After the re-arm window with no
# human change, a runner that never tried this head gets one continuation;
# once every runner tried it, the fleet re-arm (GH#37514) continues it on a
# doubling schedule. The per-PR fuse is the one block no re-arm lifts, so
# once its window passes the bounded terminal action ends the hold (GH#37779).
# Args: repo, issue, pr, head, release id, stalls, releases since PR creation,
#       attention epoch, release epoch, comments JSON, head date, login
# Output: STALLED_CHECKPOINT_REARMED, or ATTENTION_EXISTS + REARM_BLOCKED
# Returns: 0 when re-armed (continue the head), 1 when the head stays paused
#######################################
_pcc_stalled_rearm_or_block() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" stalls="$6" pr_releases="$7"
	local attention_epoch="$8" release_epoch="$9" comments="${10}" head_date="${11}" login="${12}"
	local progress="${13:-0}" nonprogress="${14:-$pr_releases}"
	local rearm_mode="" fleet_window="" rearm_block=""
	if [[ "$nonprogress" -lt "$_PCC_MAX_PR_RELEASES" && "$pr_releases" -lt "$_PCC_MAX_PR_PROGRESS_RELEASES" ]]; then
		if _pcc_attention_rearm_allowed "$attention_epoch" &&
			! _pcc_runner_tried_head "$comments" "$head_date" "$login"; then
			rearm_mode="untried_runner"
		elif fleet_window=$(_pcc_fleet_rearm_allowed "$attention_epoch" "$release_epoch" "$stalls"); then
			rearm_mode="fleet window=${fleet_window}s"
		fi
	fi
	if [[ -n "$rearm_mode" ]]; then
		printf 'STALLED_CHECKPOINT_REARMED: PR #%s in %s head=%s runner=%s stalls=%s pr_releases=%s issue=#%s mode=%s\n' \
			"$pr" "$repo" "$head" "$login" "$stalls" "$pr_releases" "$issue" "$rearm_mode"
		return 0
	fi
	rearm_block=$(_pcc_rearm_block_reason "$pr_releases" "$attention_epoch" "$fleet_window" "$nonprogress")
	printf 'STALLED_CHECKPOINT_ATTENTION_EXISTS: PR #%s in %s head=%s\n' "$pr" "$repo" "$head"
	printf 'STALLED_CHECKPOINT_REARM_BLOCKED: PR #%s in %s head=%s reason=%s stalls=%s pr_releases=%s progress_releases=%s nonprogress_releases=%s issue=#%s\n' \
		"$pr" "$repo" "$head" "$rearm_block" "$stalls" "$pr_releases" "$progress" "$nonprogress" "$issue"
	if [[ "$rearm_block" == per_pr_fuse ]] && _pcc_terminal_action_due "$attention_epoch" "$release_epoch"; then
		# A current trusted revision approval owns scheduling; never act then.
		local fuse_logins=""
		if fuse_logins=$(_pr_checkpoint_trusted_logins "$comments" "$repo" 2>/dev/null) &&
			! _pcc_comments_have_revision_approval "$comments" "$fuse_logins"; then
			_pcc_terminal_checkpoint_action "$repo" "$issue" "$pr" "$head" "$release_id" per_pr_fuse || true
		fi
	fi
	return 1
}

#######################################
# Post one attention record when an exact-head continuation of a stall-released
# draft also stalled (GH#33654). Same shape as the GH#33132 blocked record:
# never a coordination-event line, grants nothing, never dispatches.
# GH#37514: like BLOCKED_CHECKPOINT_ATTENTION, it names the approval-template
# command that resumes the preserved head sooner; running it revalidates the
# release, attempt, head and brief, and only a published approval grants.
# Args: repo, issue, pr, head, release_id, reason, stalls, dedup key,
#       fuse (true/false), note, released attempt (attempt:<id>, optional)
#######################################
_pcc_post_stall_attention() {
	local repo="$1" issue="$2" pr="$3" head="$4" release_id="$5" reason="$6" stalls="$7" key="$8"
	local fuse="${9:-false}" note="${10:-}" attempt="${11:-}" approval_release="${12:-$5}"
	local rearm_window="$((_PCC_ATTENTION_REARM_SECONDS / 3600))h"
	[[ "$_PCC_ATTENTION_REARM_SECONDS" -ge 3600 ]] || rearm_window="${_PCC_ATTENTION_REARM_SECONDS}s"
	local scope="after draft PR #${pr} reached head \`${head}\`, including one automatic exact-head continuation. Pulse pauses this head"
	if [[ "$_PCC_ATTENTION_REARM_SECONDS" -gt 0 ]]; then
		scope="${scope}; after ${rearm_window} without a human change, each runner that has not tried this head gets one exact-head continuation, and once every runner has tried it Pulse continues it once per window (${rearm_window}, doubling for each further stall of this head) until ${_PCC_MAX_PR_RELEASES} non-progress releases or ${_PCC_MAX_PR_PROGRESS_RELEASES} total releases"
	fi
	local push_step="2. Push a corrected commit to the PR branch; a new head re-arms one automatic continuation."
	local resume_step=""
	if [[ -n "$attempt" ]] && _pcc_approval_template "$repo" "$pr" "$issue" "$approval_release" "$attempt" >/dev/null 2>&1; then
		resume_step="4. To resume this exact head sooner without changing it, publish the single line printed by
   \`pr-checkpoint-continuation-helper.sh approval-template ${repo} ${pr} ${issue} ${approval_release} ${attempt}\`
   as a new issue comment. The approval binds this head, release and the current brief, expires after 24 hours, and Pulse then continues the head through the fenced claim."
		if [[ "$approval_release" != "$release_id" ]]; then
			resume_step="${resume_step}
   Newer release comment ${release_id} closed a claim that never reached a ready lease; the command names the checkpoint's own release."
		fi
	fi
	local fuse_marker="" posted_scope="Posted once per PR head."
	if [[ "$fuse" == true ]]; then
		scope="since draft PR #${pr} was opened, reaching the per-PR automatic continuation limit (${_PCC_MAX_PR_RELEASES}) for non-progress releases or the total-release ceiling (${_PCC_MAX_PR_PROGRESS_RELEASES}) at head \`${head}\`. Pulse will not continue this draft automatically again"
		push_step="2. Finish or correct the work on the PR branch yourself; a new head does not re-arm automatic continuation once this limit is reached."
		fuse_marker=$'\n'"<!-- ${_PCC_STALL_FUSE_MARKER} pr=${pr} -->"
		posted_scope="Posted once per PR."
	fi
	if [[ "$note" == "$_PCC_APPROVAL_VALIDATION_NOTE" || "$note" == 'Mismatched approval binding fields:'* ]]; then
		# An unconsumed, unexpired approval fences the legacy route, even after a head
		# change. Neither an aged record nor a push bypasses it before expiry.
		scope="for draft PR #${pr} at head \`${head}\`. An unconsumed revision approval owns scheduling until it expires; before then neither a new head nor an aged attention record re-arms automatic continuation"
		push_step="2. Revalidate the existing revision approval after retrying unavailable metadata or permission checks. If it expired or no longer matches the head or brief, generate a fresh approval with \`pr-checkpoint-continuation-helper.sh approval-template\` and publish the generated approval as a new issue comment."
		resume_step=""
	fi
	local body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${key} release=${release_id} -->${fuse_marker}
STALLED_CHECKPOINT_ATTENTION pr=${pr} head=${head} release_comment=${release_id} reason=${reason} stalls=${stalls}

Workers released this issue ${stalls} times (latest reason \`${reason}\`) ${scope}, and ordinary redispatch stays held while the draft exists.
${note:+
${note}
}
Next action for the brief owner (write access required), one of:

1. Review draft PR #${pr}. If the work is complete, mark it ready for review so the normal merge flow takes over.
${push_step}
3. Close draft PR #${pr} to discard the checkpoint; ordinary dispatch then restarts from the current brief.
${resume_step}

See \`reference/checkpoint-revision-recovery.md\`. ${posted_scope}
<!-- ops:end -->"
	gh api "repos/${repo}/issues/${issue}/comments" --method POST --raw-field body="$body" >/dev/null || return 1
	return 0
}

#######################################
# GH#38103: post one maintainer-attention record per PR head when a checkpoint
# continuation reaches its bounded-retry state, so the decision is visible on
# the issue and not only in the runner's local scanner state.
# Args: repo, issue, pr, head, blocker reason
# Returns: 0 posted or already present, 1 lookup or post failed
#######################################
_pcc_exhausted_attention() {
	local repo="$1" issue="$2" pr="$3" head="$4"
	printf 'PR_CHECKPOINT_CONTINUATION_EXHAUSTED: PR #%s in %s reached durable bounded-retry state\n' "$pr" "$repo"
	# The decision must not live only in runner-local scanner state.
	_pcc_post_continuation_attention "$repo" "$issue" "$pr" "$head" \
		"${PRRTS_WORKTREE_FAILURE_REASON:-bounded_retry_exhausted}" || true
	_pcc_exhausted_terminal "$repo" "$issue" "$pr" "$head" || true
	return 0
}

#######################################
# GH#42639: bounded terminal action for an exhausted continuation. Once the
# newest trusted continuation-attention record for this head is older than the
# terminal window, take the guarded terminal action (land if landable, else
# close keeping the branch) against the current ownership event.
# Args: repo, issue, pr, head
# Output: STALLED_CHECKPOINT_TERMINAL_* line when evaluated
# Returns: 0 action taken or recorded, 1 not due, deferred or skipped
#######################################
_pcc_exhausted_terminal() {
	local repo="$1" issue="$2" pr="$3" head="$4"
	local marker="aidevops:checkpoint-continuation-attention pr=${pr} head=${head}"
	local comments="" trusted_logins="" epochs="" attention_epoch="" release_id="" release_epoch=""
	comments=$(_pcc_issue_comments "$repo" "$issue") || return 1
	trusted_logins=$(_pr_checkpoint_trusted_logins "$comments" "$repo") || return 1
	epochs=$(jq -r --arg key "$marker" --argjson trusted_logins "$trusted_logins" \
		"${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(trusted_event)] | sort_by(.id) as $c
		| ([$c[] | select((.body // "") | contains($key)) | .created_at | epoch] | max // 0) as $att
		| ([$c[] | select(ownership($c))] | last) as $rel
		| [($att | tostring), (($rel.id // 0) | tostring), (($rel.created_at // "" | if . == "" then 0 else epoch end) | tostring)]
		| @tsv
	' <<<"$comments" 2>/dev/null) || return 1
	IFS=$'\t' read -r attention_epoch release_id release_epoch <<<"$epochs"
	[[ "$release_id" =~ ^[1-9][0-9]*$ ]] || return 1
	_pcc_terminal_action_due "${attention_epoch:-0}" "${release_epoch:-0}" || return 1
	_pcc_terminal_checkpoint_action "$repo" "$issue" "$pr" "$head" "$release_id" exhausted_attention || return 1
	return 0
}

_pcc_post_continuation_attention() {
	local repo="$1" issue="$2" pr="$3" head="$4" reason="$5"
	local marker="aidevops:checkpoint-continuation-attention pr=${pr} head=${head}"
	local comments=""
	local body=""
	[[ "$issue" =~ ^[1-9][0-9]*$ && "$pr" =~ ^[1-9][0-9]*$ && "$reason" =~ ^[A-Za-z0-9_.:-]+$ ]] || return 1
	comments=$(_pcc_issue_comments "$repo" "$issue") || return 1
	if jq -e --arg marker "$marker" '[flatten[] | select((.body // "") | contains($marker))] | length > 0' \
		<<<"$comments" >/dev/null; then
		return 0
	fi
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${marker} -->
CHECKPOINT_CONTINUATION_ATTENTION pr=${pr} head=${head} reason=${reason}

Automatic exact-head continuation of draft PR #${pr} stopped after bounded retries (latest blocker \`${reason}\`). Pulse holds this head until a maintainer acts: review the draft, push a corrected commit, close the draft, or publish an \`approval-template\` approval (see \`reference/checkpoint-revision-recovery.md\`). Posted once per PR head.
<!-- ops:end -->"
	gh api "repos/${repo}/issues/${issue}/comments" --method POST --raw-field "body=${body}" >/dev/null || return 1
	return 0
}

#######################################
# Find the expired claim of a killed attempt whose orphan-recovery draft was
# left behind with no release (GH#34008). A cgroup/OOM kill runs no release
# path, so the proactive stale sweep resets the issue (unassigned,
# status:available) without CLAIM_RELEASED. Stall evidence is accepted only
# when the newest trusted coordination event is that attempt's own
# DISPATCH_CLAIM or non-terminal DISPATCH_LEASE, posted no later than the
# draft head commit, whose expires_at has passed. Any newer claim, lease,
# release or interactive claim (including a continuation launched from this
# evidence) keeps the hold, so this fires at most once per head.
# Args: $1=comments JSON (paginated or flat), $2=head commit ISO date,
#       $3=current epoch seconds
# Output: comment id of the expired claim
# Returns: 0 when the expired claim is current evidence, 1 otherwise
#######################################
_pcc_expired_claim_evidence() {
	local comments="$1" head_date="$2" now_epoch="$3"
	local trusted_logins="${4:-[]}"
	[[ "$now_epoch" =~ ^[1-9][0-9]*$ ]] || return 1
	jq -er --arg head_date "$head_date" --argjson now "$now_epoch" --argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		($head_date | epoch) as $head_epoch
		| [flatten[] | select(trusted_event)]
		| sort_by(.id) as $c
		| ([$c[] | select(ownership($c))] | last) as $claim
		| select($claim != null and ($claim | unedited))
		| ([$claim | body_lines | select(coordination_line)] | last) as $line
		| select(($line | test("^DISPATCH_(CLAIM|LEASE) ")) and (($line | is_terminal_lease) | not))
		| select(($line | field("expires_at") | tonumber? // 0) as $expires | $expires > 0 and $expires < $now)
		| select(($claim.created_at // "") | (try epoch catch null) | . != null and . <= $head_epoch)
		| $claim.id | tostring
	' <<<"$comments"
	return $?
}

#######################################
# Continue an orphan-recovery `For #N` draft whose killed attempt left only an
# expired claim (GH#34008). Applies only to drafts matching the shared
# recovery linkage rule; ordinary worker drafts still require a stall release.
# Args: repo, repo path, issue, PR, authenticated login, PR author, PR JSON,
#       comments JSON, head commit ISO date
# Returns: 0 dispatched/deduplicated, 1 dispatch failed, 3 not applicable
#######################################
_pcc_dispatch_expired_recovery_draft() {
	local repo="$1" path="$2" issue="$3" pr="$4" login="$5" runner="$6"
	local pr_json="$7" comments="$8" head_date="$9"
	local claim_id="" trusted_logins="${10:-[]}"
	_pr_checkpoint_recovery_draft_links_issue "$pr_json" "$issue" || return 3
	claim_id=$(_pcc_expired_claim_evidence "$comments" "$head_date" "$(date +%s)" "$trusted_logins") || return 3
	[[ "$claim_id" =~ ^[1-9][0-9]*$ ]] || return 3
	printf 'STALE_PR_CONTINUATION: issue #%s in %s — PR #%s preserved for exact-head continuation assignee=%s release=none reason=expired_claim claim_comment=%s\n' \
		"$issue" "$repo" "$pr" "$runner" "$claim_id"
	PCC_ALLOW_RELEASED=true
	_pcc_dispatch "$repo" "$path" "$pr" "$issue" "$runner" "$login" || return 1
	return 0
}

#######################################
# Print the id of the trusted, unedited pulse handover comment that is current
# first-admission evidence for a handed-over interactive draft (GH#39908):
# the newest such PR comment is no older than the head commit (a human push
# after handover is a reclaim, not evidence) and every trusted coordination
# event on the issue since it belongs to a never-launched episode of this PR's
# continuation session. A launched continuation, or any other coordination,
# consumes the evidence; later attempts use the ordinary stall-release, fuse
# and attention logic.
# GH#39920: a launch that never started (`worker_not_launched`, or a claim
# closed without a ready lease) says nothing about the head, and the stall
# route treats it as transparent, so it must not strand the draft here either.
# As in GH#39913, failures count per runner: this runner retries once, a
# second failing runner ends the route ("exhausted").
# Args: $1=PR comments JSON, $2=issue comments JSON, $3=head commit ISO date,
#       $4=trusted logins JSON, $5=continuation session key, $6=this runner login
# Output: handover comment id<TAB>admit|exhausted<TAB>never-launched episodes
# Returns: 0 when the handover is current evidence, 1 otherwise
#######################################
_pcc_interactive_handover_evidence() {
	local pr_comments="$1" issue_comments="$2" head_date="$3"
	local trusted_logins="${4:-[]}" session="${5:-}" self="${6:-}"
	# Comment snapshots travel on stdin; argv cannot carry long threads.
	printf '%s\n%s\n' "$pr_comments" "$issue_comments" | jq -ser \
		--arg head_date "$head_date" --argjson trusted_logins "$trusted_logins" \
		--arg session "$session" --arg self "$self" \
		--arg marker "$_PCC_INTERACTIVE_HANDOVER_MARKER" "${_PCC_JQ_RELEASE_DEFS}${_PCC_JQ_LAUNCH_DEFS}"'
		(.[0] | flatten) as $pr_comments | (.[1] | flatten) as $issue_comments
		| ($head_date | epoch) as $head_epoch
		| ([$pr_comments[] | select(trusted_event and ((.body // "") | startswith($marker)))]
			| sort_by(.id) | last) as $handover
		| select($handover != null and ($handover | unedited))
		| (($handover.created_at // "") | (try epoch catch null)) as $handover_epoch
		| select($handover_epoch != null and $handover_epoch >= $head_epoch)
		| ([$issue_comments[] | select(trusted_event and coordination)] | sort_by(.id)) as $c
		| [$c[] | select(((.created_at // "") | (try epoch catch null)) as $t
			| $t == null or $t >= $handover_epoch)] as $after
		| select(all($after[]; unlaunched_episode($c)))
		| [$after[] | select(any(body_lines; claim_event))] as $failed
		| ([$failed[] | login] | unique | length) as $runners
		| ([$failed[] | select(login == $self)] | length) as $own
		| [($handover.id | tostring),
			(if $runners < 2 and $own < 2 then "admit" else "exhausted" end),
			($failed | length | tostring)] | join("\t")
	'
	return $?
}

#######################################
# Continue a stale origin:interactive draft the pulse handed to the worker
# pipeline (GH#39158). The handover applies origin:worker-takeover and links a
# tracking issue, but a human draft has no worker claim, lease or release, so
# neither the stall-release nor the expired-claim route could ever admit it
# and the PR stayed parked (GH#39908). Requires both provenance labels and
# current handover evidence; _pcc_dispatch re-verifies the exact draft,
# protective labels, released issue state and claims before launch.
# Args: repo, repo path, issue, PR, authenticated login, PR author, PR JSON,
#       issue comments JSON, head commit ISO date, trusted logins JSON
# Returns: 0 dispatched/deduplicated, 1 dispatch failed, 3 not applicable
#######################################
_pcc_dispatch_interactive_handover_draft() {
	local repo="$1" path="$2" issue="$3" pr="$4" login="$5" runner="$6"
	local pr_json="$7" comments="$8" head_date="$9"
	local trusted_logins="${10:-[]}" pr_comments="" handover="" handover_id="" state="" failed=""
	jq -e '[.labels[]? | (.name? // .) | strings] as $names |
		($names | index("origin:interactive")) != null and ($names | index("origin:worker-takeover")) != null' \
		<<<"$pr_json" >/dev/null 2>&1 || return 3
	pr_comments=$(_pcc_issue_comments "$repo" "$pr") || return 3
	handover=$(_pcc_interactive_handover_evidence "$pr_comments" "$comments" "$head_date" \
		"$trusted_logins" "$(_pcc_session_key "$repo" "$pr")" "$login") || return 3
	IFS=$'\t' read -r handover_id state failed <<<"$handover"
	[[ "$handover_id" =~ ^[1-9][0-9]*$ && "$failed" =~ ^[0-9]+$ ]] || return 3
	if [[ "$state" != "admit" ]]; then
		printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s — interactive handover continuation never launched %s time(s); relaunch retries exhausted for runner %s issue=#%s handover_comment=%s (GH#39920)\n' \
			"$pr" "$repo" "$failed" "$login" "$issue" "$handover_id"
		return 1
	fi
	printf 'STALE_PR_CONTINUATION: issue #%s in %s — PR #%s preserved for exact-head continuation assignee=%s release=none reason=interactive_handover handover_comment=%s failed_launches=%s\n' \
		"$issue" "$repo" "$pr" "$runner" "$handover_id" "$failed"
	PCC_ALLOW_RELEASED=true
	_pcc_dispatch "$repo" "$path" "$pr" "$issue" "$runner" "$login" || return 1
	return 0
}

#######################################
# GH#42461: lease-only attempt-end evidence that pulse-draft-checkpoint-unblock.sh
# accepted (`attempt_ended_expired` / `attempt_ended_terminal`) and then
# restored status:available for. The newest trusted ownership event on the
# issue must be an unedited DISPATCH_LEASE that is terminal, or ready with an
# expires_at older than the stale grace period, with no later release or
# claim; and a trusted unedited draft-checkpoint-unblock marker for this PR
# must follow it. A continuation launched from this evidence posts a newer
# claim, so it fires at most once per attempt end.
# Args: $1=comments JSON, $2=PR number, $3=current epoch, $4=trusted logins JSON
# Output: lease comment id
# Returns: 0 when current evidence, 1 otherwise
#######################################
_pcc_attempt_end_unblock_evidence() {
	local comments="$1" pr="$2" now_epoch="$3" trusted_logins="${4:-[]}"
	local age="${PULSE_DRAFT_REVIEW_STALE_SECONDS:-1800}"
	[[ "$now_epoch" =~ ^[1-9][0-9]*$ && "$pr" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$age" =~ ^[1-9][0-9]*$ ]] || age=1800
	jq -er --argjson now "$now_epoch" --argjson age "$age" --argjson trusted_logins "$trusted_logins" \
		--arg marker "kind=draft-checkpoint-unblock pr=${pr} " "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(trusted_event)]
		| sort_by(.id) as $c
		| ([$c[] | select(ownership($c))] | last) as $lease
		| select($lease != null and ($lease | unedited))
		| ([$lease | body_lines | select(coordination_line)] | last) as $line
		| select($line | startswith("DISPATCH_LEASE "))
		| select(($line | is_terminal_lease) or
			(($line | field("expires_at") | tonumber? // 0) as $e | $e > 0 and $e <= ($now - $age)))
		| select(any($c[]; .id > $lease.id and unedited and ((.body // "") | contains($marker))))
		| $lease.id | tostring
	' <<<"$comments"
	return $?
}

#######################################
# Continue a worker draft whose attempt ended without CLAIM_RELEASED and was
# unblocked by pulse-draft-checkpoint-unblock.sh (GH#42461). Without this route
# the unblock restored status:available that continuation never admitted.
# Args: same as _pcc_dispatch_expired_recovery_draft
# Returns: 0 dispatched/deduplicated, 1 dispatch failed, 3 not applicable
#######################################
_pcc_dispatch_attempt_end_unblocked_draft() {
	local repo="$1" path="$2" issue="$3" pr="$4" login="$5" runner="$6"
	local comments="$8" trusted_logins="${10:-[]}" lease_id=""
	lease_id=$(_pcc_attempt_end_unblock_evidence "$comments" "$pr" "$(date +%s)" "$trusted_logins") || return 3
	[[ "$lease_id" =~ ^[1-9][0-9]*$ ]] || return 3
	printf 'STALE_PR_CONTINUATION: issue #%s in %s — PR #%s preserved for exact-head continuation assignee=%s release=none reason=attempt_ended lease_comment=%s\n' \
		"$issue" "$repo" "$pr" "$runner" "$lease_id"
	PCC_ALLOW_RELEASED=true
	_pcc_dispatch "$repo" "$path" "$pr" "$issue" "$runner" "$login" || return 1
	return 0
}

#######################################
# Admission routes for a draft with no current stall release: an expired
# orphan-recovery claim (GH#34008), a lease-only attempt end the unblock pass
# restored (GH#42461), then a pulse interactive handover (GH#39908). Same
# arguments as _pcc_dispatch_interactive_handover_draft.
# Returns: 0 dispatched/deduplicated, 1 not applicable or failed
#######################################
_pcc_dispatch_without_stall_release() {
	local repo="$1" path="$2" issue="$3" pr="$4" login="$5" runner="$6"
	local pr_json="$7" comments="$8" head_date="$9" trusted_logins="${10:-[]}" evidence_rc="${11:-1}" route_rc=0
	if [[ "$evidence_rc" -ne 1 ]]; then
		printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s — stall release evidence evaluation failed (rc=%s) issue=#%s\n' \
			"$pr" "$repo" "$evidence_rc" "$issue"
		return 1
	fi
	_pcc_dispatch_expired_recovery_draft "$repo" "$path" "$issue" "$pr" "$login" \
		"$runner" "$pr_json" "$comments" "$head_date" "$trusted_logins" || route_rc=$?
	[[ "$route_rc" -eq 3 ]] || return "$route_rc"
	route_rc=0
	_pcc_dispatch_attempt_end_unblocked_draft "$repo" "$path" "$issue" "$pr" "$login" \
		"$runner" "$pr_json" "$comments" "$head_date" "$trusted_logins" || route_rc=$?
	[[ "$route_rc" -eq 3 ]] || return "$route_rc"
	route_rc=0
	_pcc_dispatch_interactive_handover_draft "$repo" "$path" "$issue" "$pr" "$login" \
		"$runner" "$pr_json" "$comments" "$head_date" "$trusted_logins" || route_rc=$?
	[[ "$route_rc" -eq 3 ]] || return "$route_rc"
	printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s has no current stall release issue=#%s\n' "$pr" "$repo" "$issue"
	return 1
}

#######################################
# Read a PR's commits through REST, which supplies parent counts that the
# gh pr view commit projection omits. Projects each commit to the fields
# window_progress reads (parent count, author/committer dates, author login)
# to keep large PR histories compact (GH#43740). Callers treat failure as no
# metadata, so no release is credited as progress.
# GH#38185: gh rejects --slurp with --jq, so the pages are flattened with jq.
# Args: $1=repo slug, $2=PR number
# Output: flat JSON commit array; returns 1 when unreadable
#######################################
_pcc_pr_rest_commits() {
	local repo="$1" pr="$2"
	(set -o pipefail
		gh api --paginate --slurp "repos/${repo}/pulls/${pr}/commits?per_page=100" |
			jq -c 'if type == "array" then [flatten[] | {
				parents: (if (.parents | type) == "array" then [.parents[] | {}] else .parents end),
				commit: {author: {date: .commit.author.date}, committer: {date: .commit.committer.date}},
				author: {login: .author.login}
			}] else error("invalid commit pages") end') || return 1
	return 0
}

# GH#41043: wait even on the first shared-contention release. Classification
# uses the structured record, not arbitrary prose; callers already validate
# trust, ownership and fuses. Returns 0 only while contention is cooling down.
_pcc_is_contention_release() {
	local comments="$1" release_id="$2" trusted_logins="$3"
	jq -e --argjson id "$release_id" --argjson trusted_logins "$trusted_logins" "${_PCC_JQ_RELEASE_DEFS}"'
		any(flatten[]; .id == $id and contention_release)
	' <<<"$comments" >/dev/null
	return $?
}

_pcc_contention_cooling_down() {
	local repo="$1" pr="$2" release_id="$3" release_epoch="$4" comments="$5" trusted_logins="$6"
	if _pcc_is_contention_release "$comments" "$release_id" "$trusted_logins" && ! _pcc_attention_rearm_allowed "$release_epoch"; then
		printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s release=%s reason=resource_contended rearm_window_pending\n' \
			"$pr" "$repo" "$release_id"
		return 0
	fi
	return 1
}

#######################################
# Resolve the ISO-8601 committer date of a PR's head commit (GH#42288).
# Uses the already-fetched gh pr view commits list first to avoid extra API
# calls on <=100-commit PRs, and falls back to the direct commit endpoint when
# GitHub's 100-commit GraphQL projection omits the head SHA.
# Args: $1=repo slug, $2=head SHA, $3=pr_json
# Output: non-empty ISO-8601 UTC timestamp; returns 1 when unavailable
#######################################
_pcc_head_commit_date() {
	local repo="$1" head="$2" pr_json="$3"
	local date=""
	date=$(jq -er --arg head "$head" '[.commits[]? | select(.oid == $head) | .committedDate] |
		last | strings | select(length > 0)' <<<"$pr_json" 2>/dev/null) && {
		printf '%s\n' "$date"
		return 0
	}
	date=$(gh api "repos/${repo}/commits/${head}" --jq '.commit.committer.date // ""' 2>/dev/null) || return 1
	date=$(jq -er 'strings | select(length > 0) | select((sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) != null)' \
		<<<"\"${date}\"" 2>/dev/null) || return 1
	printf '%s\n' "$date"
	return 0
}

_pcc_skip_unavailable_head_date() {
	local repo="$1" pr="$2" issue="$3"
	printf 'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #%s in %s — head commit date unavailable issue=#%s\n' \
		"$pr" "$repo" "$issue"
	return 0
}
