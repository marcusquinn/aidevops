#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dispatch-dedup-layers.sh — Dedup layer functions for dispatch — 7-layer duplicate-detection chain plus stale-recovery crash classifier.
#
# Extracted from pulse-dispatch-core.sh (GH#18832) to bring that file
# below the 2000-line simplification gate.
#
# This module is sourced by pulse-dispatch-core.sh. Depends on
# shared-constants.sh and worker-lifecycle-common.sh being sourced first.
#
# Functions in this module (in source order):
#   - _classify_stale_recovery_crash_type
#   - _stale_recovery_has_worker_evidence
#   - _dedup_layer1_ledger_check
#   - _dedup_layer2_process_match
#   - _dedup_layer3_title_match
#   - _dedup_layer4_timing_enabled
#   - _dedup_layer4_step
#   - _dedup_layer4_pr_evidence
#   - _dedup_layer5_dispatch_comment
#   - _dispatch_blocked_checkpoint_attention
#   - _dispatch_stalled_checkpoint_continuation
#   - _dispatch_stalled_checkpoint_signal
#   - _dispatch_interactive_hold_gate
#   - _dedup_layer6_assignee_and_stale
#   - _dedup_layer7_claim_lock

[[ -n "${_PULSE_DISPATCH_DEDUP_LAYERS_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_DEDUP_LAYERS_LOADED=1

#######################################
# Classify a stale-recovered worker by what (if anything) it produced
# before stalling. Used by the STALE_RECOVERED branch in
# _dispatch_dedup_check_layers to give escalate_issue_tier a meaningful
# crash_type instead of leaving it empty.
#
# t2042: addresses the diagnostic gap on #18418 where two stale-recovered
# workers escalated to tier:thinking with reason="stale_timeout" and no
# crash_type, so the cascade comment couldn't tell the next worker
# whether it was a no-work infra failure or a partial implementation
# stall.
#
# Returns one of:
#   "partial"  — open PR or remote branch references this issue
#                (worker reached at least the worktree/PR stage)
#   "no_work"  — successful lookups found no PR or branch
#   "unknown"  — lookup failed or returned invalid data; not failure evidence
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
# Output: crash_type string on stdout
#######################################
_classify_stale_recovery_crash_type() {
	local issue_number="$1"
	local repo_slug="$2"

	[[ "$issue_number" =~ ^[0-9]+$ ]] || {
		printf 'unknown'
		return 0
	}
	[[ -n "$repo_slug" ]] || {
		printf 'unknown'
		return 0
	}

	# Fast path: open PR exists referencing the issue. Worker got far
	# enough to produce a PR — definitely "partial".
	local _open_pr_count
	_open_pr_count=$(gh_pr_list --repo "$repo_slug" --state open \
		--search "#${issue_number} in:body" --limit 1 \
		--json number --jq 'length' 2>/dev/null) || _open_pr_count=""
	local lookup_unknown=0
	[[ "$_open_pr_count" =~ ^[0-9]+$ ]] || lookup_unknown=1
	if [[ "$_open_pr_count" =~ ^[0-9]+$ && "$_open_pr_count" -gt 0 ]]; then
		printf 'partial'
		return 0
	fi

	# Second check: any remote branch whose name references the issue
	# number. Workers create branches like `bugfix/t1992-...`,
	# `feature/auto-...-issue-18418`, or contain `gh-18418`. If we find
	# anything, the worker reached the worktree-creation stage.
	local branches_json="" _branch_count=""
	branches_json=$(gh api "repos/${repo_slug}/branches" --paginate --slurp \
		2>/dev/null) || lookup_unknown=1
	# Count once across all pages. Per-page --jq yields "0\n1", which the
	# old numeric guard silently coerced to zero and fed into the no_work breaker.
	_branch_count=$(printf '%s' "$branches_json" | jq -er --arg issue "$issue_number" '
		if type == "array" and length > 0 and all(.[]; type == "array") then
			[.[][] | if (.name | type) == "string" then . else error("invalid branch") end
			| select(.name | test("(t|gh-?|issue-)" + $issue + "([^0-9]|$)"))] | length
		else error("invalid branch pages") end
	' 2>/dev/null) || lookup_unknown=1
	if [[ "$_branch_count" =~ ^[0-9]+$ && "$_branch_count" -gt 0 ]]; then
		printf 'partial'
		return 0
	fi
	if [[ "$lookup_unknown" -eq 1 ]]; then
		printf 'unknown'
		return 0
	fi

	# No PR, no branch — the worker died before producing any durable
	# artifact. Classify as no_work so the cascade tier escalation
	# comment renders the "Likely infrastructure/transient failure" line.
	printf 'no_work'
	return 0
}

#######################################
# Decide whether a stale-recovery event is evidence of a worker failure.
#
# GH#4011/GH#4012: pre-launch abort cleanup can leave an old active label +
# assignee without any dispatch claim comment because no worker ever started
# and the claim comment was deleted as audit noise. Stale recovery should clean
# that orphaned state, but it must not feed the no_work fast-fail counter: a
# missing dispatch claim proves there is no worker artifact to classify.
#
# Args: $1 - captured dispatch-dedup-helper output
# Returns: 0 if stale recovery found worker evidence, 1 otherwise
#######################################
_stale_recovery_has_worker_evidence() {
	local assigned_output="$1"
	[[ "$assigned_output" == *STALE_RECOVERED* ]] || return 1
	[[ "$assigned_output" != *"no dispatch claim comment found"* ]] || return 1
	return 0
}

#######################################
# Check if dispatching a worker would be a duplicate (GH#4400, GH#5210, GH#6696, GH#11086)
#
# Seven-layer dedup:
#   1. dispatch-ledger-helper.sh check-issue — in-flight ledger (GH#6696)
#   2. has_worker_for_repo_issue() — exact repo+issue process match
#   3. dispatch-dedup-helper.sh is-duplicate — normalized title key match
#   4. dispatch-dedup-helper.sh has-open-pr — merged PR evidence for issue/task
#   5. dispatch-dedup-helper.sh has-dispatch-comment — cross-machine dispatch comment (GH#11141)
#   6. dispatch-dedup-helper.sh is-assigned — cross-machine assignee guard (GH#6891)
#   7. dispatch-dedup-helper.sh claim — cross-machine optimistic lock (GH#11086)
#
# Layer 1 (ledger) is checked first because it's the fastest (local file
# read, no process scanning or GitHub API calls) and catches the primary
# failure mode: workers dispatched but not yet visible in process lists
# or GitHub PRs (the 10-15 minute gap between dispatch and PR creation).
#
# Layer 6 (claim) is last because it's the slowest (posts a GitHub comment,
# sleeps DISPATCH_CLAIM_WINDOW seconds, re-reads comments). It's the final
# cross-machine safety net: two runners that pass layers 1-5 simultaneously
# will both post a claim, but only the oldest claim wins. Previously this
# was an LLM-instructed step in pulse.md that runners could skip — the
# GH#11086 incident showed both marcusquinn and johnwaldo dispatching on
# the same issue 45 seconds apart because the LLM skipped the claim step.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug (owner/repo)
#   $3 - dispatch title (e.g., "Issue #42: Fix auth")
#   $4 - issue title (optional; used for merged-PR task-id fallback)
#   $5 - self login (optional; runner's GitHub login for assignee check)
# Exit codes:
#   0 - duplicate detected (do NOT dispatch)
#   1 - no duplicate (safe to dispatch)
#######################################
#######################################
# Block all but one runnable issue for an authoritative Dependabot PR target.
# Intake creation is locally serialized, but separate Pulse hosts can still
# create issues concurrently. Elect an existing live owner first, otherwise the
# lowest issue number. Unknown repository reads fail closed.
# GH#32979: a consolidation-task child inlines its parent's body verbatim, so
# it carries the parent's intake marker without being an intake. It rewrites
# the parent issue and never works the Dependabot PR; gating it on the parent's
# target ownership deadlocked both (the parent waits for the consolidation).
# Arguments: issue_number, repo_slug, issue_body, [issue_meta_json]
# Exit: 0 = blocked, 1 = current issue owns the target or is not an intake
# Sets _DEDUP_DEPENDABOT_BLOCK on block: owned | repo_mismatch |
#   lookup_unavailable | invalid_evidence (empty when not blocked).
#######################################
_DEDUP_DEPENDABOT_BLOCK=""
_dedup_dependabot_intake_target() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body="$3"
	local issue_meta_json="${4:-}"
	local target_repo=""
	local target_pr=""
	local marker=""
	local issues_json=""
	local owner_issue=""

	_DEDUP_DEPENDABOT_BLOCK=""
	if [[ -n "$issue_meta_json" ]] && printf '%s' "$issue_meta_json" |
		jq -e '[.labels[]?.name] | index("consolidation-task") != null' >/dev/null 2>&1; then
		return 1
	fi
	if [[ "$issue_body" =~ aidevops:dependabot-pr-intake[[:space:]]repo=([^[:space:]]+)[[:space:]]pr=([0-9]+) ]]; then
		target_repo="${BASH_REMATCH[1]}"
		target_pr="${BASH_REMATCH[2]}"
	else
		return 1
	fi
	[[ "$target_repo" == "$repo_slug" ]] || {
		echo "[pulse-wrapper] Dedup: Dependabot intake #${issue_number} target repository mismatch; blocking dispatch" >>"$LOGFILE"
		_DEDUP_DEPENDABOT_BLOCK="repo_mismatch"
		return 0
	}
	marker="<!-- aidevops:dependabot-pr-intake repo=${target_repo} pr=${target_pr} -->"
	issues_json=$(gh_issue_list --repo "$repo_slug" --state open --label dependencies \
		--limit 501 --json number,body,labels,assignees 2>/dev/null) || {
		echo "[pulse-wrapper] Dedup: authoritative Dependabot intake lookup unavailable for #${issue_number}; blocking dispatch" >>"$LOGFILE"
		_DEDUP_DEPENDABOT_BLOCK="lookup_unavailable"
		return 0
	}
	owner_issue=$(printf '%s' "$issues_json" | jq -er --arg marker "$marker" '
		if length >= 501 then error("intake lookup truncated") else [.[]
			| ([.labels[]?.name // ""] | unique) as $labels
			| select(($labels | index("origin:worker")) != null)
			| select(($labels | index("dependencies")) != null)
			| select((.body // "") | contains($marker))] as $matches
		| if ($matches | length) == 0 then error("missing current intake") else
			([$matches[]
				| select(((.assignees // []) | length) > 0 or
					([.labels[]?.name // ""] | any(. == "status:in-progress" or . == "status:in-review")))
				| .number] | min) // ([$matches[].number] | min)
		end end' 2>/dev/null) || {
		echo "[pulse-wrapper] Dedup: invalid Dependabot intake evidence for #${issue_number}; blocking dispatch" >>"$LOGFILE"
		_DEDUP_DEPENDABOT_BLOCK="invalid_evidence"
		return 0
	}
	if [[ "$owner_issue" != "$issue_number" ]]; then
		echo "[pulse-wrapper] Dedup: Dependabot PR #${target_pr} intake #${issue_number} blocked by target owner #${owner_issue}" >>"$LOGFILE"
		_DEDUP_DEPENDABOT_BLOCK="owned"
		return 0
	fi
	return 1
}

#######################################
# Layer 1 (GH#6696): in-flight dispatch ledger check.
# Catches workers in the 10-15 min gap between dispatch and PR creation.
# Arguments: issue_number, repo_slug
# Exit: 0 = blocked (duplicate), 1 = continue to next layer
#######################################
_dedup_layer1_ledger_check() {
	local issue_number="$1"
	local repo_slug="$2"
	local ledger_helper="${SCRIPT_DIR}/dispatch-ledger-helper.sh"
	if [[ -x "$ledger_helper" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		if "$ledger_helper" check-issue --issue "$issue_number" --repo "$repo_slug" >/dev/null 2>&1; then
			echo "[pulse-wrapper] Dedup: in-flight ledger entry for #${issue_number} in ${repo_slug} (GH#6696)" >>"$LOGFILE"
			return 0
		fi
	fi
	return 1
}

#######################################
# Layer 2: exact repo+issue process match.
# Arguments: issue_number, repo_slug
# Exit: 0 = blocked, 1 = continue
#######################################
_dedup_layer2_process_match() {
	local issue_number="$1"
	local repo_slug="$2"
	if has_worker_for_repo_issue "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] Dedup: worker already running for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# Layer 3: normalized title key match via dispatch-dedup-helper.
# Arguments: title
# Exit: 0 = blocked, 1 = continue
#######################################
_dedup_layer3_title_match() {
	local title="$1"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	if [[ -x "$dedup_helper" ]] && [[ -n "$title" ]]; then
		if "$dedup_helper" is-duplicate "$title" >/dev/null 2>&1; then
			echo "[pulse-wrapper] Dedup: title match for '${title}' — worker already running" >>"$LOGFILE"
			return 0
		fi
	fi
	return 1
}

#######################################
# Layer 3b (GH#38770): GH audit anomaly alerts are runner-local.
# The evidence (~/.aidevops/logs/gh-audit.log) exists only on the runner that
# filed the alert (the issue author), so every other runner must skip it
# (GH#34499/#34495). Applies to open issues labelled `monitoring` whose body
# carries the scanner marker. Fails closed: an unreadable issue or unknown
# self_login blocks dispatch of anything titled as an audit alert.
# Stale fallback: the maintainer runner (self_login == repo owner) labels an
# unclaimed alert needs-maintainer-input after AIDEVOPS_AUDIT_ALERT_STALE_HOURS
# (default 72) so alerts never sit open with no owner.
# Arguments: issue_number, repo_slug, issue_title, self_login
# Exit: 0 = blocked (not this runner's alert), 1 = continue
#######################################
_dedup_audit_alert_locality() {
	local issue_number="$1" repo_slug="$2" issue_title="$3" self_login="$4"
	case "$issue_title" in
	"GH Audit Anomaly Alert:"* | "GH Audit Log Integrity Alert:"*) ;;
	*) return 1 ;;
	esac
	local meta="" fields="" author="" created="" assigned="" marker="" monitoring="" needs=""
	meta=$(gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null) || meta=""
	if [[ -z "$meta" ]] || [[ -z "$self_login" ]]; then
		echo "[pulse-wrapper] Dedup: audit alert #${issue_number} in ${repo_slug} unreadable or self_login unknown; blocking (GH#38770)" >>"$LOGFILE"
		return 0
	fi
	fields=$(printf '%s' "$meta" | jq -r '[
		(.user.login // ""),
		(.created_at // ""),
		((.assignees // []) | length | tostring),
		(((.body // "") | contains("<!-- gh-audit-anomaly-scanner:")) | tostring),
		(([.labels[]? | (.name? // .)] | index("monitoring") != null) | tostring),
		(([.labels[]? | (.name? // .)] | map(select(. == "needs-maintainer-input")) | length) | tostring)
	] | join("\t")' 2>/dev/null) || fields=""
	if [[ -z "$fields" ]]; then
		return 0
	fi
	IFS=$'\t' read -r author created assigned marker monitoring needs <<<"$fields"
	[[ "$marker" == "true" && "$monitoring" == "true" ]] || return 1
	# aidevops:trust-boundary - only the producing runner may claim an alert.
	if [[ "$author" != "$self_login" ]]; then
		echo "[pulse-wrapper] Dedup: audit alert #${issue_number} in ${repo_slug} authored by ${author}; runner ${self_login} skips (GH#38770)" >>"$LOGFILE"
		_dedup_audit_alert_stale_fallback "$issue_number" "$repo_slug" "$self_login" "$created" "$assigned" "$needs"
		return 0
	fi
	return 1
}

#######################################
# Stale fallback for unclaimed audit alerts (GH#38770). Only the maintainer
# runner (self_login equals the repo owner) acts, once per alert.
# Arguments: issue_number, repo_slug, self_login, created_at, assignee_count, needs_label_count
# Exit: 0 always
#######################################
_dedup_audit_alert_stale_fallback() {
	local issue_number="$1" repo_slug="$2" self_login="$3" created="$4" assigned="$5" needs="$6"
	local stale_hours="${AIDEVOPS_AUDIT_ALERT_STALE_HOURS:-72}"
	[[ "$stale_hours" =~ ^[0-9]+$ ]] || stale_hours=72
	[[ "$self_login" == "${repo_slug%%/*}" && "$assigned" == "0" && "$needs" == "0" ]] || return 0
	local created_epoch="" now_epoch=""
	created_epoch=$(date -d "$created" +%s 2>/dev/null || date -j -f '%Y-%m-%dT%H:%M:%SZ' "$created" +%s 2>/dev/null) || return 0
	now_epoch=$(date +%s)
	((now_epoch - created_epoch >= stale_hours * 3600)) || return 0
	gh issue edit "$issue_number" --repo "$repo_slug" --add-label "needs-maintainer-input" >/dev/null 2>&1 || return 0
	gh issue comment "$issue_number" --repo "$repo_slug" --body "Audit alert unclaimed by its producing runner for over ${stale_hours}h (runner may be retired or offline). Flagged \`needs-maintainer-input\`: review the alert's author runner log, or close it if that runner no longer exists." >/dev/null 2>&1 || true
	echo "[pulse-wrapper] Dedup: audit alert #${issue_number} in ${repo_slug} stale >${stale_hours}h; labelled needs-maintainer-input (GH#38770)" >>"$LOGFILE"
	return 0
}

#######################################
# GH#38101: layer-4 steps are timed only when the dispatcher loaded both the
# stage recorder and _dedup_layer_timed; other callers run them unchanged.
# Returns: 0 when timing is available
#######################################
_dedup_layer4_timing_enabled() {
	declare -F _dedup_layer_timed >/dev/null 2>&1 || return 1
	declare -F _ds_record >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Run one layer-4 step as a dedup.layer4.<name> sub-stage when timing is
# enabled. Runs in the current shell, so output, exit status and globals set
# by the step pass through unchanged. Locals use a _dl4_ prefix.
# Args: issue number, repo slug, step name, command and arguments
#######################################
_dedup_layer4_step() {
	local _dl4_issue="$1" _dl4_repo="$2" _dl4_name="$3"
	shift 3
	local _dl4_rc=0
	if _dedup_layer4_timing_enabled; then
		_dedup_layer_timed "$_dl4_issue" "$_dl4_repo" "dedup.layer4.${_dl4_name}" "$@" || _dl4_rc=$?
		return "$_dl4_rc"
	fi
	"$@" || _dl4_rc=$?
	return "$_dl4_rc"
}

#######################################
# Layer 4: open or merged PR evidence for this issue/task.
# If a worker already produced a PR (open or merged), do not dispatch another.
# Previously only checked --state merged, missing open PRs entirely.
# Arguments: issue_number, repo_slug, issue_title
# Exit: 0 = blocked, 1 = continue, 2 = worker draft needs stale-assignment routing
#######################################
_dedup_layer4_pr_evidence() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="$3"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	local dedup_helper_output=""
	local dedup_helper_rc=0
	if [[ -x "$dedup_helper" ]]; then
		# GH#38163: read through the canonical snapshot interface, retaining its
		# auth/projection/invalidation checks. Pass a private file, not large JSON
		# on argv; the helper only uses fresh complete evidence for all three
		# open-PR checks together. Missing/partial snapshots stay on the live path.
		local layer4_snapshot="" layer4_snapshot_reader="${SCRIPT_DIR}/pulse-batch-prefetch-helper.sh"
		if [[ -x "$layer4_snapshot_reader" ]]; then
			layer4_snapshot=$(umask 077; mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/layer4-prs.XXXXXX") || layer4_snapshot=""
			if [[ -n "$layer4_snapshot" ]] &&
				! "$layer4_snapshot_reader" read-snapshot --kind prs --slug "$repo_slug" >"$layer4_snapshot" 2>/dev/null; then
				rm -f "$layer4_snapshot"
				layer4_snapshot=""
			fi
		fi
		# GH#38101: under a dispatcher, hand the helper the stage context so its
		# parallel checks record dedup.layer4.<check> sub-stages.
		local -a layer4_cmd=("$dedup_helper" has-open-pr "$issue_number" "$repo_slug" "$issue_title")
		if _dedup_layer4_timing_enabled; then
			layer4_cmd=(env AIDEVOPS_DISPATCH_STAGE_ISSUE="$issue_number"
				AIDEVOPS_DISPATCH_STAGE_REPO="$repo_slug" "${layer4_cmd[@]}")
		fi
		dedup_helper_output=$(AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE="$layer4_snapshot" \
			_dedup_layer4_step "$issue_number" "$repo_slug" has_open_pr \
			"${layer4_cmd[@]}" 2>>"$LOGFILE") || dedup_helper_rc=$?
		[[ -z "$layer4_snapshot" ]] || rm -f "$layer4_snapshot"
		if [[ "$dedup_helper_output" == *"PR_LOOKUP_RESULT=uncertain"* ]]; then
			echo "[pulse-wrapper] Dedup: ${dedup_helper_output} issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
			printf 'pr_lookup_uncertain\n'
			return 0
		fi
		if [[ "$dedup_helper_rc" -eq 0 ]]; then
			# Recover an exact approved draft before treating existing PR evidence
			# as terminal. Failure still blocks replacement implementation workers.
			if _dedup_layer4_step "$issue_number" "$repo_slug" revised_checkpoint \
				_dispatch_revised_checkpoint "$issue_number" "$repo_slug" "${self_login:-}"; then
				return 0
			fi
			if [[ -n "$dedup_helper_output" ]]; then
				echo "[pulse-wrapper] Dedup: ${dedup_helper_output} issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
			else
				echo "[pulse-wrapper] Dedup: PR evidence already exists for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
			fi
			if [[ "$dedup_helper_output" == WORKER_DRAFT_CHECKPOINT:* ]]; then
				if _dedup_layer4_step "$issue_number" "$repo_slug" stalled_checkpoint \
					_dispatch_stalled_checkpoint_continuation "$issue_number" "$repo_slug" \
					"$dedup_helper_output" "${self_login:-}"; then
					# The continuation helper verifies released/expired ownership;
					# preserve that distinction through the outer dedup classifier.
					# GH#37779: name a re-arm block or terminal action in the signal.
					printf 'stale_draft_checkpoint: %s%s\n' \
						"${_DEDUP_STALLED_CHECKPOINT_SIGNAL:+${_DEDUP_STALLED_CHECKPOINT_SIGNAL} }" "$dedup_helper_output"
					return 0
				fi
				printf '%s\n' "$dedup_helper_output"
				_dispatch_blocked_checkpoint_attention "$issue_number" "$repo_slug" "$dedup_helper_output"
				return 2
			fi
			if [[ "$dedup_helper_output" == WORKER_DRAFT_SELF_HELD:* ]] &&
				_dedup_layer4_step "$issue_number" "$repo_slug" rearmed_held_checkpoint \
					_dispatch_rearmed_held_checkpoint "$issue_number" "$repo_slug" \
					"$dedup_helper_output" "${self_login:-}"; then
				return 0
			fi
			# GH#38142: name PR evidence as its own block, not an active claim, so
			# the pulse can cache it while the issue and exact PR are unchanged.
			printf 'pr_evidence_block: %s\n' "${dedup_helper_output%%$'\n'*}"
			return 0
		fi
		if [[ "$dedup_helper_rc" -ne 1 ]]; then
			echo "[pulse-wrapper] Dedup: PR_LOOKUP_RESULT=uncertain reason=helper_exit_${dedup_helper_rc} scope=aggregate" >>"$LOGFILE"
			printf 'pr_lookup_uncertain\n'
			return 0
		fi
	fi
	return 1
}

#######################################
# Layer 5 (GH#11141): cross-machine dispatch comment check.
# Detects "Dispatching worker" comments posted by other runners — the
# persistent cross-machine signal that survives beyond the claim lock's
# 8-second window. See GH#11141 incident for rationale.
# Arguments: issue_number, repo_slug, self_login
# Exit: 0 = blocked, 1 = continue
#######################################
_dedup_layer5_dispatch_comment() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	if [[ -x "$dedup_helper" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		local dispatch_comment_output=""
		if dispatch_comment_output=$(ISSUE_META_JSON="${ISSUE_META_JSON:-}" \
			DISPATCH_REPO_PATH="${DISPATCH_REPO_PATH:-}" \
			AIDEVOPS_DDH_UNTRIED_STAMP_FILE="${AIDEVOPS_DDH_UNTRIED_STAMP_FILE:-}" \
			"$dedup_helper" has-dispatch-comment "$issue_number" "$repo_slug" "$self_login" 2>>"$LOGFILE"); then
			echo "[pulse-wrapper] Dedup: #${issue_number} in ${repo_slug} has active dispatch comment — ${dispatch_comment_output}" >>"$LOGFILE"
			printf '%s\n' "$dispatch_comment_output"
			return 0
		fi
	fi
	return 1
}

#######################################
# Route a preserved stale worker draft to the bounded exact-PR continuation
# helper. Any lookup or launch failure remains a hard duplicate-dispatch block;
# the existing draft is never replaced by a competing implementation.
# Arguments: issue_number, repo_slug, stale helper output, authenticated login
# Exit: 0 when continuation launched/deduplicated, 1 when routing unavailable
#######################################
_dispatch_stale_pr_checkpoint_continuation() {
	local issue_number="$1"
	local repo_slug="$2"
	local assigned_output="$3"
	local self_login="$4"
	local pr_number=""
	local checkpoint_assignee=""
	local repo_path=""
	local continuation_helper="${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh"

	if [[ "$assigned_output" =~ PR[[:space:]]#([0-9]+) ]]; then
		pr_number="${BASH_REMATCH[1]}"
	fi
	if [[ "$assigned_output" =~ assignee=([^[:space:]]+) ]]; then
		checkpoint_assignee="${BASH_REMATCH[1]}"
	fi
	if [[ -z "$pr_number" || -z "$self_login" ||
		! "$checkpoint_assignee" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ||
		"$checkpoint_assignee" == *,* || ! -x "$continuation_helper" ]]; then
		echo "[pulse-wrapper] Dedup: stale draft continuation unavailable for #${issue_number} in ${repo_slug} (pr=${pr_number:-unknown}, assignee=${checkpoint_assignee:-unknown}, helper=${continuation_helper})" >>"$LOGFILE"
		return 1
	fi
	if ! declare -F _pulse_merge_repo_path_for_slug >/dev/null 2>&1; then
		echo "[pulse-wrapper] Dedup: stale draft continuation cannot resolve repository path for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
		return 1
	fi
	repo_path=$(_pulse_merge_repo_path_for_slug "$repo_slug" 2>/dev/null) || repo_path=""
	if [[ -z "$repo_path" || ! -d "$repo_path" ]]; then
		echo "[pulse-wrapper] Dedup: stale draft continuation repository path unavailable for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
		return 1
	fi
	if "$continuation_helper" dispatch "$repo_slug" "$repo_path" "$pr_number" \
		"$issue_number" "$checkpoint_assignee" "$self_login" >>"$LOGFILE" 2>&1; then
		echo "[pulse-wrapper] Dedup: routed stale draft PR #${pr_number} for issue #${issue_number} to exact-head continuation" >>"$LOGFILE"
		return 0
	fi
	echo "[pulse-wrapper] Dedup: exact-head continuation deferred for stale draft PR #${pr_number} on issue #${issue_number}; preserving duplicate-dispatch block" >>"$LOGFILE"
	return 1
}

#######################################
# Route the exact worker draft checkpoint produced by an interactive-provenance
# issue before the generic interactive hold consumes the candidate. The direct
# continuation helper independently verifies trusted terminal evidence, exact
# PR linkage/head, worker ownership, issue ownership, and retry bounds.
# Args: issue number, repo slug, issue title, authenticated login, issue JSON
# Exit: 0=routed/deduplicated, 1=not a machine checkpoint, 2=verified candidate blocked
#######################################
_dispatch_revised_checkpoint() {
	local issue="$1" repo="$2" login="$3" path=""
	local attempt_log=""
	[[ -n "$login" ]] || return 1
	if declare -F has_worker_for_repo_issue >/dev/null 2>&1 && has_worker_for_repo_issue "$issue" "$repo"; then
		return 1
	fi
	declare -F _pulse_merge_repo_path_for_slug >/dev/null 2>&1 || return 1
	path=$(_pulse_merge_repo_path_for_slug "$repo" 2>/dev/null) || return 1
	[[ -d "$path" ]] || return 1
	if ! declare -F _hrw_create_detached_log >/dev/null 2>&1; then
		# shellcheck source=./headless-runtime-worker-prepare.sh
		source "${BASH_SOURCE[0]%/*}/headless-runtime-worker-prepare.sh"
	fi
	attempt_log=$(_hrw_create_detached_log "pr-checkpoint-continuation-${repo}-${issue}") || return 2
	printf '[pulse-wrapper] revision dispatch issue=%s repo=%s attempt_log=%s\n' "$issue" "$repo" "$attempt_log" >>"$LOGFILE"
	local -x AIDEVOPS_WORKER_ATTEMPT_LOG="$attempt_log"
	"${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh" dispatch-approved \
		"$repo" "$path" "$issue" "$login" >>"$attempt_log" 2>&1
	return $?
}

#######################################
# GH#33132: a worker that released as `blocked` after opening a draft leaves
# the objective held here by WORKER_DRAFT_CHECKPOINT with no approval prompt.
# Ask the continuation helper for one deduplicated attention record per PR
# head and blocked release. Best-effort: it never dispatches, relabels or
# reassigns, and the draft remains a hard duplicate-dispatch block.
# Arguments: issue_number, repo_slug, WORKER_DRAFT_CHECKPOINT output
#######################################
_dispatch_blocked_checkpoint_attention() {
	local issue_number="$1"
	local repo_slug="$2"
	local checkpoint_output="$3"
	local pr_number=""
	[[ "$checkpoint_output" =~ WORKER_DRAFT_CHECKPOINT:[[:space:]]draft[[:space:]]PR[[:space:]]#([0-9]+) ]] || return 0
	pr_number="${BASH_REMATCH[1]}"
	"${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh" blocked-attention \
		"$repo_slug" "$issue_number" "$pr_number" >>"$LOGFILE" 2>&1 || true
	return 0
}

#######################################
# t19293 (GH#39919): a worker that labelled its own blocked draft
# hold-for-review stays held even after a trusted terminal-blocker re-arm
# answers it, because dedup never offers that draft to the re-arm route. Ask the
# helper's narrow rearm-held route to publish the revision-bound approval, then
# retry the approved-revision dispatch in this cycle. Any refusal leaves the
# draft a plain duplicate-dispatch block.
# Arguments: issue_number, repo_slug, WORKER_DRAFT_SELF_HELD output, login
# Exit: 0 when the approved revision was routed, non-zero otherwise
#######################################
_dispatch_rearmed_held_checkpoint() {
	local issue_number="$1"
	local repo_slug="$2"
	local checkpoint_output="$3"
	local self_login="$4"
	local pr_number=""
	[[ -n "$self_login" ]] || return 1
	[[ "$checkpoint_output" =~ WORKER_DRAFT_SELF_HELD:[[:space:]]draft[[:space:]]PR[[:space:]]#([0-9]+) ]] || return 1
	pr_number="${BASH_REMATCH[1]}"
	"${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh" rearm-held \
		"$repo_slug" "$issue_number" "$pr_number" >>"$LOGFILE" 2>&1 || return 1
	_dispatch_revised_checkpoint "$issue_number" "$repo_slug" "$self_login"
	return $?
}

#######################################
# GH#33654: a worker killed by a stall/timeout after opening its draft releases
# the issue unassigned, so stale-assignment recovery never emits
# STALE_PR_CONTINUATION and the blocked-release attention path skips it. Ask
# the continuation helper to verify the stall release and launch the bounded
# exact-head continuation (or record attention once a continuation of the same
# head also stalled). The draft stays a hard duplicate-dispatch block.
# Arguments: issue_number, repo_slug, WORKER_DRAFT_CHECKPOINT output, login
# Exit: 0 when routed/deduplicated/attention recorded, 1 when not applicable
#######################################
_dispatch_stalled_checkpoint_continuation() {
	local issue_number="$1"
	local repo_slug="$2"
	local checkpoint_output="$3"
	local self_login="$4"
	local pr_number="" repo_path=""
	_DEDUP_STALLED_CHECKPOINT_SIGNAL=""
	[[ -n "$self_login" ]] || return 1
	[[ "$checkpoint_output" =~ WORKER_DRAFT_CHECKPOINT:[[:space:]]draft[[:space:]]PR[[:space:]]#([0-9]+) ]] || return 1
	pr_number="${BASH_REMATCH[1]}"
	if declare -F has_worker_for_repo_issue >/dev/null 2>&1 && has_worker_for_repo_issue "$issue_number" "$repo_slug"; then
		return 1
	fi
	declare -F _pulse_merge_repo_path_for_slug >/dev/null 2>&1 || return 1
	repo_path=$(_pulse_merge_repo_path_for_slug "$repo_slug" 2>/dev/null) || return 1
	[[ -n "$repo_path" && -d "$repo_path" ]] || return 1
	# GH#37779: keep the helper output in a file, never a pipe: a detached
	# continuation worker may inherit the descriptor. The output names the
	# re-arm block or terminal action so the dispatch signal can carry it.
	local output_file="" helper_rc=0 helper_output=""
	output_file=$(mktemp "${TMPDIR:-/tmp}/pcc-dispatch-stalled.XXXXXX") || output_file=""
	if [[ -z "$output_file" ]]; then
		"${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh" dispatch-stalled \
			"$repo_slug" "$repo_path" "$issue_number" "$pr_number" "$self_login" >>"$LOGFILE" 2>&1 || helper_rc=$?
	else
		"${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh" dispatch-stalled \
			"$repo_slug" "$repo_path" "$issue_number" "$pr_number" "$self_login" >"$output_file" 2>&1 || helper_rc=$?
		helper_output=$(<"$output_file") || helper_output=""
		rm -f "$output_file"
		[[ -z "$helper_output" ]] || printf '%s\n' "$helper_output" >>"$LOGFILE"
		_DEDUP_STALLED_CHECKPOINT_SIGNAL=$(_dispatch_stalled_checkpoint_signal "$helper_output")
	fi
	if [[ "$helper_rc" -eq 0 ]]; then
		echo "[pulse-wrapper] Dedup: routed stall-released worker draft PR #${pr_number} for issue #${issue_number} in ${repo_slug} (GH#33654)${_DEDUP_STALLED_CHECKPOINT_SIGNAL:+ ${_DEDUP_STALLED_CHECKPOINT_SIGNAL}}" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# GH#37779: summarise why a routed stalled checkpoint is still held, so the
# DISPATCH_BLOCK_REASON signal distinguishes the per-PR fuse, a pending
# all-runners-tried window and a terminal action from a silent hold.
# Arguments: dispatch-stalled helper output
# Output: terminal_action=<action> | terminal_deferred=<reason> |
#         rearm_blocked=<reason> | empty
#######################################
_dispatch_stalled_checkpoint_signal() {
	local output="$1"
	local line="" rearm="" terminal=""
	local action_re='^STALLED_CHECKPOINT_TERMINAL_ACTION: .* action=([a-z_]+)'
	local held_re='^STALLED_CHECKPOINT_TERMINAL_(DEFERRED|SKIPPED): .* reason=([a-z_]+)'
	local rearm_re='^STALLED_CHECKPOINT_REARM_BLOCKED: .* reason=([a-z_]+)( window=([0-9]+s|unknowns))?'
	while IFS= read -r line; do
		if [[ "$line" =~ $action_re ]]; then
			terminal="terminal_action=${BASH_REMATCH[1]}"
		elif [[ "$line" =~ $held_re ]]; then
			terminal="terminal_skipped=${BASH_REMATCH[2]}"
			[[ "${BASH_REMATCH[1]}" != DEFERRED ]] || terminal="terminal_deferred=${BASH_REMATCH[2]}"
		elif [[ "$line" =~ $rearm_re ]]; then
			rearm="rearm_blocked=${BASH_REMATCH[1]}${BASH_REMATCH[3]:+:${BASH_REMATCH[3]}}"
		fi
	done <<<"$output"
	# A terminal outcome is the more specific signal for the same sweep.
	[[ -z "${terminal:-$rearm}" ]] || printf '%s\n' "${terminal:-$rearm}"
	return 0
}

_dispatch_interactive_worker_checkpoint_continuation() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="$3"
	local self_login="$4"
	local issue_meta_json="$5"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	local checkpoint_output=""
	local checkpoint_assignee=""
	local pr_number=""
	local continuation_signal=""

	if _dispatch_revised_checkpoint "$issue_number" "$repo_slug" "$self_login"; then
		return 0
	fi
	printf '%s' "$issue_meta_json" | jq -e '
		([.labels[]?.name]) as $labels |
		((.state // "") | ascii_upcase) == "OPEN" and
		($labels | index("origin:interactive")) != null and
		($labels | index("status:in-review")) != null and
		($labels | index("auto-dispatch")) == null and
		($labels | any(. == "hold-for-review" or . == "no-auto-dispatch" or
			. == "needs-maintainer-review" or . == "needs-maintainer-permissions" or
			. == "persistent" or . == "parent-task" or . == "blocked" or . == "on hold" or
			. == "research" or . == "research-task") | not) and
		((.assignees // []) | length) == 1
	' >/dev/null 2>&1 || return 1
	checkpoint_assignee=$(printf '%s' "$issue_meta_json" | jq -er '.assignees[0].login' 2>/dev/null) || return 1
	[[ "$checkpoint_assignee" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]] || return 1
	if has_worker_for_repo_issue "$issue_number" "$repo_slug"; then
		echo "[dispatch_with_dedup] Verified interactive-provenance candidate #${issue_number} retains a live worker; preserving genuine hold" >>"$LOGFILE"
		return 1
	fi
	[[ -x "$dedup_helper" ]] || return 2
	checkpoint_output=$("$dedup_helper" has-open-pr "$issue_number" "$repo_slug" "$issue_title" 2>>"$LOGFILE") || return 1
	if [[ "$checkpoint_output" =~ WORKER_DRAFT_CHECKPOINT:[[:space:]]draft[[:space:]]PR[[:space:]]#([0-9]+) ]]; then
		pr_number="${BASH_REMATCH[1]}"
	else
		return 1
	fi
	continuation_signal="STALE_PR_CONTINUATION: issue #${issue_number} in ${repo_slug} — PR #${pr_number} preserved for exact-head continuation assignee=${checkpoint_assignee}"
	if _dispatch_stale_pr_checkpoint_continuation "$issue_number" "$repo_slug" \
		"$continuation_signal" "$self_login"; then
		return 0
	fi
	return 2
}

#######################################
# Consume an interactive hold. A verified machine checkpoint gets one guarded
# exact-PR continuation attempt; every other interactive/human hold is unchanged.
# Args: issue number, repo slug, issue title, authenticated login, issue JSON
# Exit: 0=hold consumed, 1=no interactive hold
#######################################
_dispatch_interactive_hold_gate() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="$3"
	local self_login="$4"
	local issue_meta_json="$5"
	local checkpoint_rc=0

	_dispatch_has_interactive_hold "$issue_meta_json" || return 1
	_dispatch_interactive_worker_checkpoint_continuation "$issue_number" "$repo_slug" \
		"$issue_title" "$self_login" "$issue_meta_json" || checkpoint_rc=$?
	case "$checkpoint_rc" in
	0)
		echo "[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=worker_draft_checkpoint_continuation signal=checkpoint_routed issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
		return 0
		;;
	2)
		echo "[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=worker_draft_checkpoint_blocked signal=exact_head_continuation_unavailable issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
		return 0
		;;
	esac
	echo "[dispatch_with_dedup] Dispatch blocked for #${issue_number} in ${repo_slug}: interactive review hold label present (GH#22948)" >>"$LOGFILE"
	echo "[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=interactive_review_hold signal=interactive_review_hold issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
	return 0
}

#######################################
# Log and emit a layer-6 assignment block. The helper classifies its own block
# into a private reason file (GH#38180); fall back to classify-blocker.
# Arguments: issue_number, repo_slug, helper output, reason file (may be empty)
#######################################
_dedup_layer6_report_block() {
	local issue_number="$1" repo_slug="$2" assigned_output="$3" reason_file="$4"
	local assigned_reason=""
	if [[ -n "$reason_file" && -s "$reason_file" ]]; then
		IFS= read -r assigned_reason <"$reason_file" || true
	fi
	[[ "$assigned_reason" =~ ^[a-z0-9_]+$ ]] || assigned_reason=""
	if [[ -z "$assigned_reason" ]]; then
		assigned_reason=$("${SCRIPT_DIR}/dispatch-dedup-helper.sh" classify-blocker "$assigned_output" 2>/dev/null) || assigned_reason="unknown"
	fi
	[[ -z "$reason_file" ]] || rm -f "$reason_file"
	echo "[pulse-wrapper] Dedup: #${issue_number} in ${repo_slug} already assigned — DISPATCH_BLOCK_REASON reason=${assigned_reason} signal=${assigned_output}" >>"$LOGFILE"
	printf '%s\n' "$assigned_output"
	return 0
}

#######################################
# GH#38352: path of the private layer-6 free-verdict hint for this pulse
# process ($$ is stable across the dispatch subshells), repository and issue.
# Layer 7 hands it to dispatch-claim-helper.sh, which validates the directory.
# t19022: hints live in their own private directory. In the shared temp root
# every free verdict's age prune stat-ed every root entry; with ~100k entries
# that took 100-450s of layer 6 per candidate.
# Arguments: issue_number, repo_slug
# Output: hint path; returns 1 for malformed input
#######################################
_dedup_assignment_verdict_path() {
	local issue_number="$1" repo_slug="$2"
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/dispatch-assignment-verdicts/%s.%s--%s.%s\n' \
		"${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" "$$" \
		"${repo_slug%%/*}" "${repo_slug##*/}" "$issue_number"
	return 0
}

#######################################
# t19022: the hint directory must be a real, user-owned directory with no
# group or other write bits before a hint in it is removed, written or
# trusted. A find error prints nothing, so the check fails closed.
# Arguments: hint directory
# Returns: 0 when private, 1 otherwise
#######################################
_dedup_assignment_verdict_dir_private() {
	local dir="$1"
	[[ -n "$dir" && -d "$dir" && ! -L "$dir" && -O "$dir" ]] || return 1
	[[ "$(find "$dir" -maxdepth 0 ! -perm -020 ! -perm -002 -print 2>/dev/null)" == "$dir" ]] || return 1
	return 0
}

#######################################
# GH#38352: record a plain layer-6 "not assigned" verdict so the pre-claim
# assignment guard can skip a repeated is-assigned call. Only the metadata the
# verdict evaluated (the ISSUE_META_JSON bundle) may vouch for it; without
# that bundle nothing is written. The claim helper reuses the hint only when a
# fresh issue read shows the same state/assignees/labels and its comment
# snapshot shows no comment created or edited since layer 6 started. The
# post-consensus final assignment guard always performs its own fresh read.
# Arguments: issue_number, repo_slug, self_login, layer-6 start epoch
# Returns: 0 always (a failed write only loses the hint)
#######################################
_dedup_assignment_verdict_record() {
	local issue_number="$1" repo_slug="$2" self_login="$3" started="$4"
	local path="" dir="" meta="" tmp=""
	path=$(_dedup_assignment_verdict_path "$issue_number" "$repo_slug") || return 0
	dir="${path%/*}"
	# A non-private directory is never written to; the reader rejects it too.
	if _dedup_assignment_verdict_dir_private "$dir"; then
		rm -f "$path" 2>/dev/null || true
	fi
	[[ "$started" =~ ^[0-9]+$ && "$self_login" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*(\[bot\])?$ ]] || return 0
	meta=$(jq -cSe --arg list array 'select((.assignees | type) == $list and (.labels | type) == $list and (.state | type) == "string") |
		{state: (.state | ascii_upcase),
		assignees: ([.assignees[] | (.login? // .) | strings | ascii_downcase] | sort),
		labels: ([.labels[] | (.name? // .) | strings] | sort)}' <<<"${ISSUE_META_JSON:-}" 2>/dev/null) || return 0
	[[ "$meta" != *$'\t'* && "$meta" != *$'\n'* ]] || return 0
	[[ -d "$dir" ]] || (umask 077 && mkdir -p "$dir") 2>/dev/null || return 0
	_dedup_assignment_verdict_dir_private "$dir" || return 0
	# Hints from launches that stopped before the claim are inert (keyed by
	# pulse PID and age-bounded by the reader); prune them here. The directory
	# holds only hints, so this scan stays small (t19022).
	find "$dir" -maxdepth 1 -type f -mmin +30 -delete 2>/dev/null || true
	tmp=$(umask 077; mktemp "${path}.XXXXXX" 2>/dev/null) || return 0
	if printf 'v1\t%s\t%s\t%s\t%s\t%s\n' "$started" "$issue_number" "$repo_slug" "$self_login" "$meta" >"$tmp" &&
		mv -f "$tmp" "$path"; then
		return 0
	fi
	rm -f "$tmp"
	return 0
}

#######################################
# Layer 6 (GH#6891): cross-machine assignee guard + stale recovery.
# Prevents runners from dispatching workers for issues already assigned to
# another login. On STALE_RECOVERED with worker evidence, records fast-fail
# (t1927/t2042).
# Arguments: issue_number, repo_slug, self_login
# Exit: 0 = blocked, 1 = continue
#######################################
_dedup_layer6_assignee_and_stale() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	if [[ -x "$dedup_helper" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		local assigned_output="" assigned_rc=0
		# GH#38180: the helper classifies its own block into a private file, so
		# a block no longer starts a second helper process for classify-blocker.
		local layer6_reason_file=""
		layer6_reason_file=$(umask 077; mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/layer6-reason.XXXXXX" 2>/dev/null) || layer6_reason_file=""
		# Under a dispatcher, hand the helper the stage context so it records
		# dedup.layer6.<sub_gate> rows (same pattern as layer 4, GH#38101).
		local -a layer6_cmd=("$dedup_helper" is-assigned "$issue_number" "$repo_slug" "$self_login")
		if _dedup_layer4_timing_enabled; then
			layer6_cmd=(env AIDEVOPS_DISPATCH_STAGE_ISSUE="$issue_number"
				AIDEVOPS_DISPATCH_STAGE_REPO="$repo_slug" "${layer6_cmd[@]}")
		fi
		local verdict_started="" verdict_path=""
		# GH#38352: only this run's plain free verdict may reach layer 7.
		if verdict_path=$(_dedup_assignment_verdict_path "$issue_number" "$repo_slug") &&
			_dedup_assignment_verdict_dir_private "${verdict_path%/*}"; then
			rm -f "$verdict_path" 2>/dev/null || true
		fi
		verdict_started=$(date +%s)
		assigned_output=$(AIDEVOPS_DDH_BLOCKER_REASON_FILE="$layer6_reason_file" \
			"${layer6_cmd[@]}" 2>>"$LOGFILE") || assigned_rc=$?
		if [[ "$assigned_rc" -eq 0 ]]; then
			_dedup_layer6_report_block "$issue_number" "$repo_slug" "$assigned_output" "$layer6_reason_file"
			return 0
		fi
		[[ -z "$layer6_reason_file" ]] || rm -f "$layer6_reason_file"
		if [[ "$assigned_rc" -eq 1 && -z "$assigned_output" ]]; then
			# GH#38352: a plain free verdict is a hint for the pre-claim guard.
			_dedup_assignment_verdict_record "$issue_number" "$repo_slug" "$self_login" "$verdict_started"
			return 1
		fi
		if [[ "$assigned_output" == *STALE_PR_CONTINUATION* ]]; then
			_dispatch_stale_pr_checkpoint_continuation "$issue_number" "$repo_slug" "$assigned_output" "$self_login" || true
			return 0
		fi
		if [[ "$assigned_output" == *STALE_RECHECK_BLOCKED* ]]; then
			echo "[pulse-wrapper] Dedup: stale evidence changed for #${issue_number} in ${repo_slug}; preserving assignment and blocking this cycle" >>"$LOGFILE"
			return 0
		fi
		# GH#27853: exhausted stale-recovery paths are terminal outcomes. Route
		# them through the same idempotent consolidation dispatcher used by
		# substantive-thread triage, then block this cycle so a stale candidate
		# snapshot cannot launch a competing worker after a structural block.
		if [[ "$assigned_output" == *STALE_ESCALATED* || "$assigned_output" == *STALE_PR_ESCALATED* ]]; then
			local _stale_breaker_source="stale-recovery-threshold"
			[[ "$assigned_output" == *STALE_PR_ESCALATED* ]] && _stale_breaker_source="stale-pr-checkpoint"
			if declare -F _route_terminal_breaker_to_consolidation >/dev/null 2>&1; then
				_route_terminal_breaker_to_consolidation "$issue_number" "$repo_slug" \
					"$_stale_breaker_source" "$assigned_output" || true
			else
				echo "[pulse-wrapper] Dedup: terminal stale breaker for #${issue_number} in ${repo_slug} could not route to consolidation because bridge is unavailable" >>"$LOGFILE"
			fi
			echo "[pulse-wrapper] Dedup: terminal stale breaker blocked redispatch for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
			return 0
		fi
		# t1927: Stale recovery must record fast-fail. When _is_stale_assignment()
		# recovers a stale assignment (silent worker timeout), the dedup helper
		# outputs STALE_RECOVERED on stdout. Without recording this as a failure,
		# the fast-fail counter stays at 0 and the issue loops through unlimited
		# dispatch→timeout→stale-recovery cycles. Observed: 8+ dispatches in 6h
		# with 0 PRs and 0 fast-fail entries (GH#17700, GH#17701, GH#17702).
		if [[ "$assigned_output" == *STALE_RECOVERED* ]]; then
			if ! _stale_recovery_has_worker_evidence "$assigned_output"; then
				echo "[pulse-wrapper] Dedup: stale recovery detected for #${issue_number} in ${repo_slug} without worker evidence — skipping fast-fail record (GH#4011/GH#4012)" >>"$LOGFILE"
				return 1
			fi
			# t2042: classify what (if anything) the dead worker produced
			# before stalling so the cascade tier escalation comment can
			# render a "Crash type: no_work | partial" diagnostic line
			# instead of a bare "Reason: stale_timeout" with no signal.
			local _stale_crash_type
			_stale_crash_type=$(_classify_stale_recovery_crash_type "$issue_number" "$repo_slug")
			if [[ "$_stale_crash_type" != "no_work" && "$_stale_crash_type" != "partial" ]]; then
				echo "[pulse-wrapper] Dedup: stale recovery crash evidence unavailable for #${issue_number} in ${repo_slug} — skipping fast-fail record" >>"$LOGFILE"
				return 1
			fi
			echo "[pulse-wrapper] Dedup: stale recovery detected for #${issue_number} in ${repo_slug} crash_type=${_stale_crash_type} — recording fast-fail (t1927/t2042)" >>"$LOGFILE"
			fast_fail_record "$issue_number" "$repo_slug" "stale_timeout" "" "$_stale_crash_type" || true
		fi
		if [[ "$assigned_output" == *STALE_BLOCKED_BY_DEPENDENCY* ]]; then
			echo "[pulse-wrapper] Dedup: stale recovery for #${issue_number} in ${repo_slug} found unresolved blocked-by dependency — blocking re-dispatch (GH#23932)" >>"$LOGFILE"
			return 0
		fi
	fi
	return 1
}

#######################################
# Layer 7 (GH#11086): cross-machine optimistic claim lock.
# Final safety net for multi-runner environments. Posts a plain-text claim
# comment, sleeps the consensus window, and checks if this runner's claim
# is the oldest. See the GH#11086 incident (23:07:43 vs 23:08:28 race).
#
# GH#15317: Captures claim output to extract comment_id for audit-trail
# retention. The caller-caller (dispatch_with_dedup) reads _claim_comment_id
# via bash dynamic scoping — this helper assigns without `local` so the
# value propagates up two stack frames.
#
# Arguments: issue_number, repo_slug, self_login
# Exit: 0 = blocked, 1 = continue (won claim)
#######################################
_dedup_layer7_claim_lock() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	local claim_helper="${SCRIPT_DIR}/dispatch-claim-helper.sh"
	# GH#15317: reset the dynamically-scoped _claim_comment_id unconditionally
	# so the dispatch_with_dedup caller always sees a fresh value. Do NOT
	# declare local here — see function header.
	_claim_comment_id=""
	_claim_lease_token=""
	_claim_lease_device=""
	_DEDUP_LAYER7_BLOCK_REASON=""
	if [[ -x "$dedup_helper" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		if [[ ! -x "$claim_helper" ]]; then
			echo "[pulse-wrapper] Dedup: claim helper unavailable — blocking dispatch (fail-closed)" >>"$LOGFILE"
			return 0
		fi
		# GH#17590: Pre-check for existing claims BEFORE posting our own.
		# Without this, two runners both post claims within seconds, then
		# the consensus window resolves the race — but the losing claim
		# comment is left on the issue, wasting a GitHub API call and
		# cluttering the issue. The pre-check is cheap (read-only) and
		# catches the common case where another runner already claimed.
		# Private, attempt-local snapshot is only for takeover annotation. The
		# post-consensus claim read must always fetch the live GitHub timeline.
		# GH#33202: these must stay in this function; set -u aborts dispatch
		# when they are declared anywhere else.
		local claim_snapshot=""
		claim_snapshot=$(umask 077; mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-claim.XXXXXX") || claim_snapshot=""
		local _claim_started_ns=""
		_claim_started_ns=$(_ds_now_ns)
		# Bypass the CLI forwarding wrapper, not its assignment guard: cmd_claim
		# runs the same recovery-enabled guard before publishing the claim.
		# One process retains the precheck snapshot and sources libraries once.
		local claim_exit=0 claim_output=""
		# GH#38352: offer this launch's layer-6 free verdict to the pre-claim
		# guard; the helper validates it and the final guard stays fresh.
		local assignment_verdict=""
		assignment_verdict=$(_dedup_assignment_verdict_path "$issue_number" "$repo_slug") || assignment_verdict=""
		if [[ -z "$assignment_verdict" || ! -f "$assignment_verdict" || -L "$assignment_verdict" ]] ||
			! _dedup_assignment_verdict_dir_private "${assignment_verdict%/*}"; then
			assignment_verdict=""
		fi
		# shellcheck disable=SC2094 # LOGFILE is an output-only diagnostic sink, not an input.
		claim_output=$(AIDEVOPS_DISPATCH_CLAIM_CALL_LOG="$LOGFILE" DISPATCH_CLAIM_SNAPSHOT_FILE="$claim_snapshot" \
			DISPATCH_ASSIGNMENT_VERDICT_FILE="$assignment_verdict" \
			"$claim_helper" check-and-claim "$issue_number" "$repo_slug" "$self_login" 2>>"$LOGFILE") || claim_exit=$?
		[[ -z "$claim_snapshot" ]] || rm -f "$claim_snapshot"
		# Re-validate after the claim: the directory must still be private.
		if [[ -n "$assignment_verdict" ]] && _dedup_assignment_verdict_dir_private "${assignment_verdict%/*}"; then
			rm -f "$assignment_verdict"
		fi
		_ds_record "$issue_number" "$repo_slug" "claim_consensus" "$_claim_started_ns"
		echo "$claim_output" >>"$LOGFILE"
		if [[ "$claim_exit" -eq 1 ]]; then
			# GH#41242 / GH#41326: resolve the claim-block reason token through
			# ownership-resolver.sh (falling back to substring match if absent).
			local block_reason=""
			local or_path="${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/ownership-resolver.sh"
			if ! declare -F ownership_extract_claim_block_reason >/dev/null 2>&1 && [[ -r "$or_path" ]]; then
				# shellcheck source=ownership-resolver.sh
				source "$or_path" || true
			fi
			if declare -F ownership_extract_claim_block_reason >/dev/null 2>&1; then
				block_reason=$(ownership_extract_claim_block_reason "$claim_output" 2>/dev/null || true)
			fi
			if [[ "$block_reason" == "live_interactive_owner" || "$block_reason" == "live_remote_owner" || "$claim_output" == *"CLAIM_BLOCKED: live_interactive_owner"* ]]; then
				_DEDUP_LAYER7_BLOCK_REASON="${block_reason:-live_interactive_owner}"
				echo "[pulse-wrapper] Dedup: claim blocked for #${issue_number} in ${repo_slug} — ${_DEDUP_LAYER7_BLOCK_REASON} (interactive ownership record owns the issue)" >>"$LOGFILE"
				return 0
			fi
			echo "[pulse-wrapper] Dedup: claim lost for #${issue_number} in ${repo_slug} — another runner claimed first (GH#11086)" >>"$LOGFILE"
			return 0
		fi
		if [[ "$claim_exit" -eq 2 ]]; then
			echo "[pulse-wrapper] Dedup: claim error for #${issue_number} in ${repo_slug} — blocking dispatch for this cycle (fail-closed)" >>"$LOGFILE"
			return 0
		fi
		# Extract claim comment_id for post-dispatch cleanup (GH#15317)
		_claim_comment_id=$(printf '%s' "$claim_output" | sed -n 's/.*comment_id=\([0-9]*\).*/\1/p')
		_claim_lease_token=$(printf '%s' "$claim_output" | sed -n 's/.*lease_token=\([^ ]*\).*/\1/p')
		_claim_lease_device=$(printf '%s' "$claim_output" | sed -n 's/.*device=\([^ ]*\).*/\1/p')
		# claim_exit 0 = won, proceed to dispatch
	fi
	return 1
}
