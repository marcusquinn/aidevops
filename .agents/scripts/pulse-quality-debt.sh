#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-quality-debt.sh — Quality-debt PR lifecycle — worktree creation, stale PR closure, enrichment worker dispatch.
#
# Extracted from pulse-wrapper.sh in Phase 10 (FINAL) of the phased
# decomposition (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
#
# This is the final extraction. After Phase 10 merges, pulse-wrapper.sh
# drops below the 2,000-line simplification gate.
#
# Functions in this module (in source order):
#   - create_quality_debt_worktree
#   - close_stale_quality_debt_prs
#   - _enrichment_resolve_model        (private helper)
#   - _enrichment_resolve_repo_path    (private helper)
#   - _enrichment_fetch_issue_data     (private helper)
#   - _enrichment_build_prompt         (private helper)
#   - _enrichment_run_worker           (private helper)
#   - dispatch_enrichment_workers

[[ -n "${_PULSE_QUALITY_DEBT_LOADED:-}" ]] && return 0
_PULSE_QUALITY_DEBT_LOADED=1
_PQD_PRIOR_SOURCE_NONE="none"
_PQD_PRIOR_OUTCOME_UNKNOWN="unknown"
_PQD_DEFAULT_PRIOR_ATTEMPT='{"source":"none","effective_outcome":"unknown"}'

#######################################
# Create a pre-isolated worktree for a quality-debt worker
#
# Generates a branch name from the issue number + title slug, creates the
# worktree under the same parent directory as the canonical repo, and prints
# the worktree path to stdout. Idempotent — reuses an existing worktree if
# the branch already exists.
#
# Arguments:
#   $1 - canonical repo path
#   $2 - issue number
#   $3 - issue title (used for branch slug)
#
# Outputs: worktree path (stdout)
# Exit codes:
#   0 - worktree path printed to stdout
#   1 - failed to create worktree
#######################################
create_quality_debt_worktree() {
	local repo_path="$1"
	local issue_number="$2"
	local issue_title="$3"

	local qd_branch_slug="" qd_branch="" qd_wt_path=""
	qd_branch_slug=$(printf '%s' "$issue_title" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g' | cut -c1-30)
	qd_branch="bugfix/qd-${issue_number}-${qd_branch_slug}"

	# Check if worktree already exists for this branch
	qd_wt_path=$(git -C "$repo_path" worktree list --porcelain |
		grep -B2 "branch refs/heads/${qd_branch}$" |
		grep "^worktree " | cut -d' ' -f2- 2>/dev/null || true)

	if [[ -z "$qd_wt_path" ]]; then
		local repo_name="" parent_dir="" qd_wt_slug=""
		repo_name=$(basename "$repo_path")
		parent_dir=$(dirname "$repo_path")
		qd_wt_slug=$(printf '%s' "$qd_branch" | tr '/' '-' | tr '[:upper:]' '[:lower:]')
		qd_wt_path="${parent_dir}/${repo_name}-${qd_wt_slug}"
		(
			# shellcheck source=shared-worktree-create.sh
			source "${BASH_SOURCE[0]%/*}/shared-worktree-create.sh" || exit 1
			worktree_create_registered "$repo_path" "$qd_wt_path" HEAD -b "$qd_branch"
		) >/dev/null || {
			echo "[create_quality_debt_worktree] Failed to create worktree for #${issue_number}" >>"${LOGFILE:-/dev/null}"
			return 1
		}
	fi

	if [[ -z "$qd_wt_path" || ! -d "$qd_wt_path" ]]; then
		return 1
	fi

	printf '%s\n' "$qd_wt_path"
	return 0
}

#######################################
# Close stale quality-debt PRs that have been CONFLICTING for 24+ hours
#
# Arguments:
#   $1 - repo slug (owner/repo)
#
# Exit code: always 0
#######################################
close_stale_quality_debt_prs() {
	local repo_slug="$1"
	local cutoff_epoch
	cutoff_epoch=$(date -v-24H +%s 2>/dev/null || date -d '24 hours ago' +%s 2>/dev/null || echo 0)

	local pr_json
	pr_json=$(pulse_pr_list_get --repo "$repo_slug" --state open \
		--json number,title,labels,mergeable,updatedAt \
		--jq '[.[] | select(.mergeable == "CONFLICTING") | select(.labels[]?.name == "quality-debt" or (.title | test("quality.debt|fix:.*batch|fix:.*harden"; "i")))]' \
		2>/dev/null) || pr_json="[]"

	local pr_count
	pr_count=$(printf '%s' "$pr_json" | jq 'length' 2>/dev/null || echo 0)
	[[ "$pr_count" =~ ^[0-9]+$ ]] || pr_count=0
	[[ "$pr_count" -gt 0 ]] || return 0

	local i
	for i in $(seq 0 $((pr_count - 1))); do
		local pr_num="" pr_updated_at="" pr_epoch=""
		pr_num=$(printf '%s' "$pr_json" | jq -r ".[$i].number" 2>/dev/null) || continue
		pr_updated_at=$(printf '%s' "$pr_json" | jq -r ".[$i].updatedAt" 2>/dev/null) || continue
		# GH#17699: TZ=UTC required — macOS date interprets input as local time
		pr_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$pr_updated_at" +%s 2>/dev/null ||
			date -d "$pr_updated_at" +%s 2>/dev/null || echo 0)

		if [[ "$pr_epoch" -lt "$cutoff_epoch" ]]; then
			gh pr close "$pr_num" --repo "$repo_slug" \
				-c "Closing — this PR has merge conflicts and touches too many files (blast radius issue, see t1422). The underlying fixes will be re-created as smaller PRs (max 5 files each) to prevent conflict cascades." \
				2>/dev/null || true
			# Relabel linked issue status:available
			local issue_num
			issue_num=$(gh pr view "$pr_num" --repo "$repo_slug" --json body \
				--jq '.body | match("(?i)(closes|fixes|resolves)[[:space:]]+#([0-9]+)").captures[1].string' \
				2>/dev/null || true)
			if [[ -n "$issue_num" ]]; then
				# t2033: atomic transition — clears all sibling status labels,
				# not just status:in-review.
				set_issue_status "$issue_num" "$repo_slug" "available" 2>/dev/null || true
			fi
		fi
	done
	return 0
}

#######################################
# Resolve the best available enrichment model (opus preferred, sonnet fallback)
#
# Outputs: model identifier string (stdout) if resolved
# Exit codes:
#   0 - model resolved and printed to stdout
#   1 - no thinking-tier model available
#######################################
_enrichment_resolve_model() {
	local resolved_model=""
	resolved_model=$("$MODEL_AVAILABILITY_HELPER" resolve thinking || echo "")
	if [[ -z "$resolved_model" ]]; then
		resolved_model=$("$MODEL_AVAILABILITY_HELPER" resolve standard || echo "")
	fi
	if [[ -z "$resolved_model" ]]; then
		echo "[pulse-wrapper] dispatch_enrichment_workers: no thinking-tier model available — skipping" >>"$LOGFILE"
		return 1
	fi
	printf '%s\n' "$resolved_model"
	return 0
}

#######################################
# Resolve the canonical source path for a repo slug (never the worker --dir)
#
# Arguments:
#   $1 - repo slug (owner/repo)
#   $2 - repos.json path (optional; defaults to $REPOS_JSON or ~/.config/aidevops/repos.json)
#
# Outputs: absolute repo path (stdout) if found
# Exit codes:
#   0 - path resolved and printed to stdout
#   1 - slug not found or directory does not exist
#######################################
_enrichment_resolve_repo_path() {
	local repo_slug="$1"
	local repos_json="${2:-${REPOS_JSON:-$HOME/.config/aidevops/repos.json}}"

	local repo_path
	repo_path=$(jq -r --arg s "$repo_slug" \
		'.initialized_repos[]? | select(.slug == $s) | .path' \
		"$repos_json" 2>/dev/null || echo "")
	repo_path="${repo_path/#\~/$HOME}"
	[[ -n "$repo_path" && -d "$repo_path" ]] || return 1

	printf '%s\n' "$repo_path"
	return 0
}

#######################################
# Check whether reconciled objective state makes enrichment unnecessary.
# Returns 0 when enrichment should be skipped, 1 when it remains actionable.
_enrichment_should_skip_for_objective() {
	local issue_number="$1"
	local repo_slug="$2"
	if declare -F _objective_disposition_suppresses >/dev/null 2>&1 && \
		_objective_disposition_suppresses suppress_enrichment "$issue_number" "$repo_slug"; then
		return 0
	fi
	return 1
}

_enrichment_parse_fast_fail_key() {
	local ff_key="$1"
	local issue_number=""
	local repo_slug=""

	case "$ff_key" in
	*:* )
		# Legacy format retained for existing state files.
		issue_number="${ff_key%%:*}"
		repo_slug="${ff_key#*:}"
		;;
	*/* )
		# Canonical _ff_key format: owner/repo/issue_number.
		issue_number="${ff_key##*/}"
		repo_slug="${ff_key%/*}"
		;;
	*) return 1 ;;
	esac
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && "$repo_slug" == */* ]] || return 1
	printf '%s\t%s' "$issue_number" "$repo_slug"
	return 0
}

#######################################
# Fetch issue body, title, state, and validated prior-attempt state.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug (owner/repo)
#
# Outputs: JSON object {title, body, state, prior_attempt} (stdout)
# Exit codes:
#   0 - data fetched (partial data is acceptable; fields may be empty strings)
#######################################
_enrichment_fetch_issue_data() {
	local issue_number="$1"
	local repo_slug="$2"

	local issue_json="" issue_body="" issue_title="" issue_state="" issue_labels="[]" prior_attempt=""
	issue_json=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json title,body,state,labels 2>/dev/null) || issue_json="{}"
	issue_title=$(printf '%s' "$issue_json" | jq -r '.title // ""')
	issue_body=$(printf '%s' "$issue_json" | jq -r '.body // ""')
	issue_state=$(printf '%s' "$issue_json" | jq -r '.state // ""')
	issue_labels=$(printf '%s' "$issue_json" | jq -c '[.labels[]? | if type == "object" then (.name // empty) else . end | strings]' 2>/dev/null) || issue_labels="[]"

	prior_attempt="$_PQD_DEFAULT_PRIOR_ATTEMPT"
	if declare -F _objective_disposition_json >/dev/null 2>&1; then
		prior_attempt=$(_objective_disposition_json "$issue_number" "$repo_slug" 2>/dev/null) || prior_attempt="$_PQD_DEFAULT_PRIOR_ATTEMPT"
	fi

	jq -n \
		--arg title "$issue_title" \
		--arg body "$issue_body" \
		--arg state "$issue_state" \
		--argjson labels "$issue_labels" \
		--arg source_none "$_PQD_PRIOR_SOURCE_NONE" \
		--arg outcome_unknown "$_PQD_PRIOR_OUTCOME_UNKNOWN" \
		--argjson prior_attempt "$prior_attempt" \
		'{title: $title, body: $body, state: $state, labels: $labels, prior_attempt: {
			source: ($prior_attempt.source // $source_none),
			attempt_id: ($prior_attempt.attempt_id // ""),
			effective_outcome: ($prior_attempt.effective_outcome // $outcome_unknown),
			raw_result: ($prior_attempt.raw_result // ""),
			status: ($prior_attempt.status // ""),
			classification: ($prior_attempt.classification // ""),
			next_action: ($prior_attempt.next_action // "")
		}}'
	return 0
}

#######################################
# Emit issue data only when enrichment remains actionable.
# Closed/reconciled/terminal entries are retired; active/held or unknown states
# remain retryable without launching an enrichment worker against live work.
_enrichment_fetch_actionable_issue_data() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_data="" issue_state="" label_action=""

	if _enrichment_should_skip_for_objective "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] Enrichment: skipping #${issue_number} in ${repo_slug}; reconciled outcome is non-failure" >>"$LOGFILE"
		_ff_with_lock _ff_mark_enrichment_done "$issue_number" "$repo_slug" || true
		return 1
	fi
	issue_data=$(_enrichment_fetch_issue_data "$issue_number" "$repo_slug")
	issue_state=$(printf '%s' "$issue_data" | jq -r '.state // ""')
	case "$issue_state" in
	CLOSED)
		echo "[pulse-wrapper] Enrichment: skipping #${issue_number}; issue closed (${repo_slug})" >>"$LOGFILE"
		_ff_with_lock _ff_mark_enrichment_done "$issue_number" "$repo_slug" || true
		return 1
		;;
	OPEN) ;;
	*)
		echo "[pulse-wrapper] Enrichment: deferring #${issue_number} in ${repo_slug}; issue state unavailable" >>"$LOGFILE"
		return 1
		;;
	esac
	label_action=$(printf '%s' "$issue_data" | jq -r '
		([.labels[]? | if type == "object" then (.name // empty) else . end | strings]) as $l
		| ([$l[] | select(. == "status:done" or . == "parent-task" or . == "no-auto-dispatch")] | first // "") as $retire
		| ([$l[] | select(. == "status:in-progress" or . == "status:queued" or . == "status:in-review" or . == "status:claimed" or . == "hold-for-review")] | first // "") as $defer
		| if $retire != "" then "retire:" + $retire
		  elif $defer != "" then "defer:" + $defer
		  else "ok"
		  end
	' 2>/dev/null) || label_action="ok"
	case "$label_action" in
	retire:*)
		echo "[pulse-wrapper] Enrichment: skipping #${issue_number} in ${repo_slug}; non-enrichable label ${label_action#retire:}" >>"$LOGFILE"
		_ff_with_lock _ff_mark_enrichment_done "$issue_number" "$repo_slug" || true
		return 1
		;;
	defer:*)
		echo "[pulse-wrapper] Enrichment: deferring #${issue_number} in ${repo_slug}; active/held label ${label_action#defer:}" >>"$LOGFILE"
		return 1
		;;
	esac
	printf '%s\n' "$issue_data"
	return 0
}

#######################################
# Build the enrichment analysis prompt and write it to a temp file
#
# Arguments:
#   $1 - issue number
#   $2 - issue title
#   $3 - issue body
#   $4 - validated prior-attempt state (JSON object string)
#   $5 - repo slug (owner/repo)
#
# Outputs: path to the temporary prompt file (stdout)
# Exit codes:
#   0 - prompt file created and path printed to stdout
#   1 - failed to create temp file
#######################################
_enrichment_build_prompt() {
	local issue_number="$1"
	local issue_title="$2"
	local issue_body="$3"
	local prior_attempt="$4"
	local repo_slug="$5"

	local prompt_file
	prompt_file=$(mktemp) || return 1

	cat >"$prompt_file" <<ENRICHMENT_PROMPT_EOF
You are a thinking-tier analyst. A worker attempted to implement issue #${issue_number} but failed.
Your job: analyze the issue and codebase, then edit the issue body to add concrete implementation guidance.

## Issue Title
${issue_title}

## Current Issue Body
${issue_body}

## Validated Prior-Attempt State
${prior_attempt}

## Instructions

1. Read the issue body to understand the task
2. If the body is an auto-generated "Unactioned Review Feedback" / quality-debt issue, treat Source PR + captured review text as implementation context even when no file path is named. Verify whether the review is actually actionable. Positive-only or already-actioned reviews should produce guidance that resolves the false positive with evidence (for the aidevops repo, prefer a scanner regression in .agents/scripts/quality-feedback-findings-lib.sh and its tests rather than inventing unrelated target files).
3. Search the codebase (use Bash with rg/git ls-files, Read, Grep) to identify:
   - Exact file paths that need modification
   - Reference patterns in similar existing code
   - The verification command to confirm completion
4. Edit the issue body on GitHub using the safe wrapper: gh_issue_edit_safe ${issue_number} --repo ${repo_slug} --body "\$NEW_BODY"
   - Preserve the existing body content
   - Append a new section:

## Worker Guidance

**Files to modify:**
- EDIT: path/to/file.ext:LINE_RANGE — description
- NEW: path/to/new-file.ext — model on path/to/reference.ext

**Reference pattern:** Follow the pattern at path/to/similar.ext:LINES

**What the previous worker likely struggled with:** (your analysis)

**Verification:** command to verify completion

5. Do not read or reuse prior model prose, issue comments, dispatch comments, or watchdog comments as retry context. The validated state above is the only prior-attempt context.
6. Keep analysis focused — spend at most 5 minutes. If the task is genuinely ambiguous, say so in the guidance rather than guessing.
7. Do NOT implement the solution. Only analyze and document guidance.
ENRICHMENT_PROMPT_EOF

	printf '%s\n' "$prompt_file"
	return 0
}

#######################################
# Prepare an isolated enrichment worktree using the dispatcher's helper.
# A unique branch avoids reusing an implementation worker's owned worktree.
_enrichment_prepare_worktree() {
	local repo_path="$1"
	local issue_number="$2"
	local session_key="$3"
	local branch="feature/${session_key}" worktree_path="" prepare_status=0
	local wt_helper="${SCRIPT_DIR}/worktree-helper.sh"
	(cd "$repo_path" && AIDEVOPS_SESSION_ORIGIN=worker \
		AIDEVOPS_SKIP_AUTO_CLAIM=1 WORKTREE_NODE_MODULES_RESTORE_ENABLED=0 \
		"$wt_helper" add "$branch" --issue "$issue_number") >>"$LOGFILE" 2>&1 || prepare_status=$?
	worktree_path=$(git -C "$repo_path" worktree list --porcelain |
		awk -v branch="refs/heads/${branch}" '/^worktree / {path = substr($0, 10)} /^branch / && substr($0, 8) == branch && !found {print path; found=1}') || worktree_path=""
	if [[ -z "$worktree_path" || ! -d "$worktree_path" || "$worktree_path" == "$repo_path" ]]; then
		# The helper also accepts exact branch names for guarded rollback when
		# creation partly succeeded but porcelain path discovery failed.
		_enrichment_release_worktree "$repo_path" "$branch"
		return 1
	fi
	if [[ "$prepare_status" -ne 0 ]]; then
		_enrichment_release_worktree "$repo_path" "$worktree_path"
		return 1
	fi
	if ! register_worktree "$worktree_path" "$branch" --task "$issue_number" \
		--session "$session_key" --owner-pid "$$"; then
		_enrichment_release_worktree "$repo_path" "$worktree_path"
		return 1
	fi
	printf '%s\n' "$worktree_path"
	return 0
}

# Release only our registry ownership; guarded removal preserves unexpected work.
_enrichment_release_worktree() {
	local repo_path="$1"
	local worktree_path="$2"
	# The managed invocation is still alive here. Its post-seal callback owns
	# cleanup, including rollback of partially prepared worktrees.
	[[ "${AIDEVOPS_MANAGED_WORKTREE_RUN:-0}" != 1 ]] || return 0
	unregister_worktree_if_owner_pid "$worktree_path" "$$" >>"$LOGFILE" 2>&1 || true
	(cd "$repo_path" && "${SCRIPT_DIR}/worktree-helper.sh" remove "$worktree_path") >>"$LOGFILE" 2>&1 || {
		echo "[pulse-wrapper] Enrichment: guarded worktree cleanup deferred" >>"$LOGFILE"
	}
	return 0
}

# Bare cleanup callbacks run in the current shell. These two variables are
# dynamically scoped locals of _enrichment_run_worker, still live in RETURN.
_enrichment_cleanup_worktree() {
	_enrichment_release_worktree "$repo_path" "$worktree_path"
	return 0
}

# Uses the launch arguments dynamically scoped by _enrichment_run_worker.
# Creation and exec share the managed service leader PID. The headless runtime
# can renew ownership without admitting an unrelated supervisor/child lifetime.
_enrichment_launch() {
	local status=0
	if [[ "$(uname -s)" == Linux ]]; then
		local runner="${SCRIPT_DIR}/worktree-managed-run.py"
		local helper="${SCRIPT_DIR}/pulse-enrichment-run-helper.sh"
		python3 "$runner" --check-backend >/dev/null 2>&1 || return 2
		local -x LOGFILE="$LOGFILE"
		local -x HEADLESS_RUNTIME_HELPER="$HEADLESS_RUNTIME_HELPER"
		python3 "$runner" --timeout-seconds 1800 \
			--after bash --after "$helper" --after cleanup --after "$repo_path" \
			-- bash "$helper" run "$prompt_file" "$issue_number" "$repo_slug" \
			"$repo_path" "$resolved_model" "$session_key" || status=$?
	else
		# Select the existing non-systemd contract before creating anything.
		local -x AIDEVOPS_WORKTREE_MANAGER=legacy-guards
		worktree_path=$(_enrichment_prepare_worktree "$repo_path" "$issue_number" "$session_key") || return 2
		push_cleanup _enrichment_cleanup_worktree
		AIDEVOPS_WORKER_ENRICHMENT_TARGET=1 \
			WORKER_ISSUE_NUMBER="$issue_number" WORKER_REPO_SLUG="$repo_slug" \
			WORKER_WORKTREE_PATH="$worktree_path" "$HEADLESS_RUNTIME_HELPER" run \
			--role worker --session-key "$session_key" --dir "$worktree_path" \
			--model "$resolved_model" --title "Enrichment analysis: Issue #${issue_number}" \
			--prompt-file "$prompt_file" || status=$?
	fi
	return "$status"
}

#######################################
# Run the enrichment worker for a single issue and check whether it succeeded
#
# Runs a thinking-tier headless worker using the provided prompt file, then
# verifies that "Worker Guidance" was added to the issue body on GitHub.
# Cleans up the prompt file and worker output regardless of result.
#
# Arguments:
#   $1 - prompt file path (deleted by this function on completion)
#   $2 - issue number
#   $3 - repo slug (owner/repo)
#   $4 - canonical repo path (source for the linked worktree only)
#   $5 - resolved model identifier
#
# Exit codes:
#   0 - enrichment succeeded (body changed and gained a Worker Guidance heading)
#   1 - enrichment ran but no new Worker Guidance was added
#   2 - preparation failed; caller must leave enrichment eligible for retry
#######################################
_enrichment_run_worker() {
	local prompt_file="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local repo_path="$4"
	local resolved_model="$5"

	_save_cleanup_scope
	trap '_run_cleanups' RETURN

	local enrichment_output="" cleanup="" worktree_path=""
	printf -v cleanup 'rm -f -- %q' "$prompt_file"
	push_cleanup "$cleanup"
	enrichment_output=$(mktemp) || return 2
	printf -v cleanup 'rm -f -- %q' "$enrichment_output"
	push_cleanup "$cleanup"
	local session_key=""
	session_key="enrichment-${issue_number}-$(date +%Y%m%d-%H%M%S)-$$-${RANDOM}"

	# Snapshot the body before the run so success means this run added guidance.
	local pre_body="" pre_count=0 post_count=0
	pre_body=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json body --jq '.body // ""' 2>/dev/null) || {
		pre_body=""
		echo "[pulse-wrapper] Enrichment: pre-run body fetch failed for #${issue_number} in ${repo_slug}; success check degrades to post-run heading count" >>"$LOGFILE"
	}
	pre_count=$(printf '%s\n' "$pre_body" | grep -c '^#\{1,6\} Worker Guidance' || true)

	local enrichment_exit=0
	_enrichment_launch </dev/null >"$enrichment_output" 2>&1 || enrichment_exit=$?
	if [[ "$enrichment_exit" -ne 0 ]]; then
		echo "[pulse-wrapper] Enrichment: worker failed (exit=${enrichment_exit}); last 20 output lines:" >>"$LOGFILE"
		tail -n 20 "$enrichment_output" >>"$LOGFILE"
	fi
	[[ "$enrichment_exit" -ne 2 ]] || return 2

	# Check if enrichment succeeded (issue body was edited)
	local post_body
	post_body=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json body --jq '.body // ""' 2>/dev/null) || post_body=""

	post_count=$(printf '%s\n' "$post_body" | grep -c '^#\{1,6\} Worker Guidance' || true)

	if [[ "$post_body" != "$pre_body" && "$post_count" -gt "$pre_count" ]]; then
		echo "[pulse-wrapper] Enrichment: successfully added Worker Guidance to #${issue_number} in ${repo_slug}" >>"$LOGFILE"
		return 0
	else
		echo "[pulse-wrapper] Enrichment: worker ran (exit=${enrichment_exit}) but no new Worker Guidance in #${issue_number} body (${#post_body} chars)" >>"$LOGFILE"
		return 1
	fi
}

#######################################
# Dispatch enrichment workers for issues that failed and need implementation guidance
#
# Reads the fast-fail state to find issues with enrichment_needed=true, resolves
# a thinking-tier model, then dispatches a headless worker per issue to add a
# "Worker Guidance" section to the issue body on GitHub.
#
# Arguments:
#   $1 - available worker slots (integer)
#
# Outputs: updated available slot count (stdout)
# Exit code: always 0
#######################################
dispatch_enrichment_workers() {
	local available="$1"
	local enrichment_count=0

	[[ "$available" =~ ^[0-9]+$ ]] || available=0
	[[ "$available" -gt 0 ]] || {
		printf '%d\n' "$available"
		return 0
	}

	# Read fast-fail state for issues needing enrichment
	local state
	state=$(_ff_load)
	[[ -n "$state" && "$state" != "{}" && "$state" != "null" ]] || {
		printf '%d\n' "$available"
		return 0
	}

	# Extract keys with enrichment_needed=true
	local enrichment_keys
	enrichment_keys=$(printf '%s' "$state" | jq -r 'to_entries[] | select(.value.enrichment_needed == true) | .key' 2>/dev/null) || enrichment_keys=""

	[[ -n "$enrichment_keys" ]] || {
		printf '%d\n' "$available"
		return 0
	}

	local repos_json="${REPOS_JSON:-$HOME/.config/aidevops/repos.json}"
	local enriched_total=0
	local resolved_model=""

	while IFS= read -r ff_key; do
		[[ -n "$ff_key" ]] || continue
		[[ "$enrichment_count" -lt "$ENRICHMENT_MAX_PER_CYCLE" ]] || break
		[[ "$available" -gt 0 ]] || break
		[[ -f "$STOP_FLAG" ]] && break

		# Parse canonical owner/repo/issue keys plus the legacy issue:owner/repo form.
		local parsed_key="" issue_number="" repo_slug=""
		parsed_key=$(_enrichment_parse_fast_fail_key "$ff_key") || continue
		IFS=$'\t' read -r issue_number repo_slug <<<"$parsed_key"
		# Confirm eligibility before model resolution or worker/worktree creation.
		local issue_data="" issue_title="" issue_body="" prior_attempt=""
		issue_data=$(_enrichment_fetch_actionable_issue_data "$issue_number" "$repo_slug") || continue
		if [[ -z "$resolved_model" ]]; then
			resolved_model=$(_enrichment_resolve_model) || break
		fi

		# Resolve repo path
		local repo_path
		repo_path=$(_enrichment_resolve_repo_path "$repo_slug" "$repos_json") || continue

		echo "[pulse-wrapper] Enrichment: analyzing #${issue_number} in ${repo_slug} after worker failure" >>"$LOGFILE"

		# Use the fetched issue data and bounded machine-generated prior-attempt state.
		issue_title=$(printf '%s' "$issue_data" | jq -r '.title // ""')
		issue_body=$(printf '%s' "$issue_data" | jq -r '.body // ""')
		prior_attempt=$(printf '%s' "$issue_data" | jq -c \
			--arg source_none "$_PQD_PRIOR_SOURCE_NONE" --arg outcome_unknown "$_PQD_PRIOR_OUTCOME_UNKNOWN" \
			'.prior_attempt // {source:$source_none,effective_outcome:$outcome_unknown}')

		# Build enrichment prompt file
		local prompt_file
		prompt_file=$(_enrichment_build_prompt \
			"$issue_number" "$issue_title" "$issue_body" "$prior_attempt" "$repo_slug") || continue

		if ! _ff_with_lock _ff_reserve_enrichment_attempt "$issue_number" "$repo_slug"; then
			rm -f -- "$prompt_file"
			continue
		fi
		enrichment_count=$((enrichment_count + 1))
		available=$((available - 1))

		# Run enrichment worker; prompt_file is deleted inside helper
		local enrichment_status=0
		if _enrichment_run_worker \
			"$prompt_file" "$issue_number" "$repo_slug" "$repo_path" "$resolved_model"; then
			enriched_total=$((enriched_total + 1))
		else
			enrichment_status=$?
		fi
		[[ "$enrichment_status" -eq 2 ]] && continue

		# Mark enrichment complete in fast-fail state (regardless of success —
		# don't retry enrichment, let normal escalation handle persistent failures)
		_ff_with_lock _ff_mark_enrichment_done "$issue_number" "$repo_slug" || true

	done <<<"$enrichment_keys"

	if [[ "$enrichment_count" -gt 0 ]]; then
		echo "[pulse-wrapper] dispatch_enrichment_workers: processed ${enrichment_count} issues (${enriched_total} enriched), ${available} slots remaining" >>"$LOGFILE"
	fi

	printf '%d\n' "$available"
	return 0
}
