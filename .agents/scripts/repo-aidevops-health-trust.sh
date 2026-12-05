#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Repo AIDevOps Health -- Trust workflows
# =============================================================================
# Drift check #4: required trust-workflow installation (GH#36907).
# Sourced by repo-aidevops-health-helper.sh; function bodies moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/repo-aidevops-health-trust.sh"
#
# Dependencies:
#   - repo-aidevops-health-helper.sh (constants, log_*, state helpers)
#   - shared-constants.sh (print_error, print_info, etc.)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_REPO_AIDEVOPS_HEALTH_TRUST_LIB_LOADED:-}" ]] && return 0
_REPO_AIDEVOPS_HEALTH_TRUST_LIB_LOADED=1

#######################################
# Drift check #4 — required trust workflows (GH#36907).
# Installs each REQUIRED_TRUST_WORKFLOWS entry on public, pulse-enabled,
# maintainer-role repos that classify as NO-WORKFLOW, via a tracking issue
# plus sync-workflows-helper.sh --apply --install-missing. Idempotent:
# sync-workflows-helper.sh skips repos with an open sync PR, the tracking
# issue is looked up before creation, and attempts are rate-limited in state.
# Repos where the runner lacks ADMIN/MAINTAIN are skipped before filing, and
# an existing undeliverable tracking issue is held (GH#38702).
#######################################
readonly REQUIRED_TRUST_WORKFLOWS=("issue-triage-gate")
readonly TRUST_WORKFLOW_ISSUE_TITLE="chore: install aidevops issue triage gate"
readonly TRUST_VISIBILITY_TTL_SECONDS=604800
readonly TRUST_ATTEMPT_INTERVAL_SECONDS=72000
readonly TRUST_PERMISSION_CAUSE="the runner account lacks admin or maintain permission on this repository"

#######################################
# Read one value from the keeper state file (empty when absent).
# Args: $1 — jq filter
#######################################
_trust_state_get() {
	local filter="$1"
	[[ -f "$STATE_FILE" ]] || return 0
	jq -r "$filter // empty" "$STATE_FILE" 2>/dev/null || true
	return 0
}

#######################################
# Set a numeric value under a state map key.
# Args: $1 — map name, $2 — key (slug or slug|workflow), $3 — value
#######################################
_trust_state_set() {
	local map="$1"
	local key="$2"
	local value="$3"
	local tmp_state
	tmp_state=$(mktemp)
	if [[ -f "$STATE_FILE" ]]; then
		jq --arg map "$map" --arg key "$key" --argjson value "$value" \
			'.[$map] = ((.[$map] // {}) + {($key): $value})' "$STATE_FILE" >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
	else
		jq -n --arg map "$map" --arg key "$key" --argjson value "$value" \
			'{($map): {($key): $value}}' >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
	fi
	rm -f "$tmp_state"
	return 0
}

#######################################
# Echo "public", "private" or "unknown" for a slug. Cached weekly in state.
# Args: $1 — slug, $2 — dry_run flag (dry run never writes the cache)
#######################################
_trust_repo_visibility() {
	local slug="$1"
	local dry_run="$2"
	local now cached_at cached_vis
	now=$(date +%s)
	cached_at=$(_trust_state_get ".visibility_checked[\"$slug\"]")
	cached_vis=$(_trust_state_get ".visibility[\"$slug\"]")
	if [[ -n "$cached_at" && -n "$cached_vis" ]] && [[ "$cached_at" =~ ^[0-9]+$ ]] &&
		((now - cached_at < TRUST_VISIBILITY_TTL_SECONDS)); then
		echo "$cached_vis"
		return 0
	fi
	local private vis
	private=$(gh api "repos/${slug}" --jq '.private' 2>/dev/null || true)
	case "$private" in
	false) vis="public" ;;
	true) vis="private" ;;
	*)
		echo "unknown"
		return 0
		;;
	esac
	if [[ "$dry_run" != "1" ]]; then
		local vis_json
		vis_json=$(jq -n --arg v "$vis" '$v')
		_trust_state_set "visibility_checked" "$slug" "$now"
		# visibility values are strings; store via a dedicated jq update
		local tmp_state
		tmp_state=$(mktemp)
		jq --arg key "$slug" --argjson v "$vis_json" \
			'.visibility = ((.visibility // {}) + {($key): $v})' "$STATE_FILE" >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
		rm -f "$tmp_state"
	fi
	echo "$vis"
	return 0
}

#######################################
# Echo the open rollout tracking issue number, or nothing when none exists.
# Args: $1 — slug
#######################################
_trust_find_tracking_issue() {
	local slug="$1"
	local existing
	existing=$(gh issue list --repo "$slug" --state open --search "\"${TRUST_WORKFLOW_ISSUE_TITLE}\" in:title" \
		--json number,title --jq "[.[] | select(.title == \"${TRUST_WORKFLOW_ISSUE_TITLE}\")] | first | .number // empty" 2>/dev/null || true)
	[[ "$existing" =~ ^[0-9]+$ ]] && echo "$existing"
	return 0
}

#######################################
# Echo rollout eligibility from one REST read (GH#38702), mirroring
# sync-workflows-helper.sh _install_missing_skip_reason: eligible | archived |
# insufficient-permission | unknown. The sync helper only opens a PR for
# ADMIN/MAINTAIN, so a tracking issue filed without that permission is an
# undeliverable worker dispatch.
# Args: $1 — slug
#######################################
_trust_repo_eligibility() {
	local slug="$1"
	local state
	# A response without a permissions object proves nothing: emit nothing so
	# it maps to unknown and the caller skips without holding an existing issue.
	state=$(gh api "repos/${slug}" --jq 'if .archived == true then "archived"
		elif (.permissions | type) != "object" then empty
		elif ((.permissions.admin // false) or (.permissions.maintain // false)) then "eligible"
		else "insufficient-permission" end' 2>/dev/null || true)
	case "$state" in
	eligible | archived | insufficient-permission) echo "$state" ;;
	*) echo unknown ;;
	esac
	return 0
}

#######################################
# Hold an undeliverable tracking issue (GH#38702): status:blocked with the
# reason's needs-* companion, plus one comment naming the human step.
# Idempotent: an issue already carrying status:blocked is left unchanged.
# Args: $1 — slug, $2 — issue number, $3 — workflow,
#       $4 — reason class (blocked_needs_label_for_reason), $5 — cause text
#######################################
_trust_hold_tracking_issue() {
	local slug="$1"
	local issue_number="$2"
	local workflow="$3"
	local reason_class="$4"
	local cause="$5"
	local blocked
	blocked=$(gh api "repos/${slug}/issues/${issue_number}" \
		--jq 'any(.labels[]?; .name == "status:blocked")' 2>/dev/null || true)
	case "$blocked" in
	true)
		# Hold already applied; repair a recovery comment lost to an earlier failure.
		_trust_post_hold_comment "$slug" "$issue_number" "$workflow" "$cause" repair
		return 0
		;;
	false) ;;
	*)
		log_warn "trust-workflows: $slug — could not read #${issue_number} labels; hold not applied"
		return 0
		;;
	esac
	if ! declare -F set_issue_status >/dev/null 2>&1 || ! declare -F blocked_needs_label_for_reason >/dev/null 2>&1; then
		log_warn "trust-workflows: $slug — status wrappers unavailable; #${issue_number} left unchanged"
		return 0
	fi
	if ! set_issue_status "$issue_number" "$slug" blocked \
		--add-label "$(blocked_needs_label_for_reason "$reason_class")" >/dev/null 2>&1; then
		log_warn "trust-workflows: $slug — could not block #${issue_number}"
		return 0
	fi
	_trust_post_hold_comment "$slug" "$issue_number" "$workflow" "$cause" new
	log_info "trust-workflows: $slug — #${issue_number} blocked: ${cause}"
	return 0
}

#######################################
# Post the hold recovery comment once, identified by a stable marker.
# Mode "repair" first checks for the marker and posts only when it is absent
# (and only when the comment list was readable); mode "new" posts directly.
# Args: $1 slug, $2 issue, $3 workflow, $4 cause, $5 mode (new|repair)
#######################################
_trust_post_hold_comment() {
	local slug="$1"
	local issue_number="$2"
	local workflow="$3"
	local cause="$4"
	local mode="$5"
	local marker='<!-- aidevops:trust-hold-recovery -->'
	if [[ "$mode" == "repair" ]]; then
		local found
		if ! found=$(gh api --paginate "repos/${slug}/issues/${issue_number}/comments?per_page=100" \
			--jq '.[] | select(.body | contains("aidevops:trust-hold-recovery")) | .id' 2>/dev/null); then
			log_warn "trust-workflows: $slug — could not read #${issue_number} comments; recovery comment not verified"
			return 0
		fi
		[[ -z "$found" ]] || return 0
	fi
	local body_file
	body_file=$(mktemp)
	cat >"$body_file" <<EOF
The aidevops repo health keeper (r914) cannot install \`${workflow}\` here: ${cause}. A worker using the same account cannot push \`.github/workflows/\` changes either, so dispatch is paused.

Needed: from an account with admin or maintain permission on this repository and the \`workflow\` token scope, run:

\`aidevops sync-workflows --repo ${slug} --workflow ${workflow} --install-missing --apply --issue ${issue_number}\`

The resulting sync PR resolves this issue when it merges.

${marker}
EOF
	gh_issue_comment "$issue_number" --repo "$slug" --body-file "$body_file" >/dev/null 2>&1 ||
		log_warn "trust-workflows: $slug — could not comment on #${issue_number}"
	rm -f "$body_file"
	return 0
}

#######################################
# Find or create the single tracking issue for a rollout.
# Echoes the issue number on stdout; returns 1 on failure.
# Args: $1 — slug
#######################################
_trust_ensure_tracking_issue() {
	local slug="$1"
	local existing
	existing=$(_trust_find_tracking_issue "$slug")
	if [[ -n "$existing" ]]; then
		echo "$existing"
		return 0
	fi
	local body_file out number
	body_file=$(mktemp)
	cat >"$body_file" <<'EOF'
Automated rollout by the aidevops repo health keeper (r914): install the issue triage gate caller workflow so external issue authors get trust labels at creation time.

Closed by the sync PR (`Resolves` link). No manual step is required.

Files: `.github/workflows/issue-triage-gate.yml` (rendered from `issue-triage-gate-caller.yml`).
Reference: `.agents/scripts/sync-workflows-helper.sh --apply --install-missing --workflow issue-triage-gate`.
Verification: `gh api repos/<slug>/contents/.github/workflows/issue-triage-gate.yml` succeeds after merge.
EOF
	# Origin is derived by the wrapper from AIDEVOPS_SESSION_ORIGIN (origin:worker);
	# an explicit --label would bypass its absent-label fallback (GH#35954).
	out=$(AIDEVOPS_SESSION_ORIGIN=worker gh_create_issue --repo "$slug" \
		--title "$TRUST_WORKFLOW_ISSUE_TITLE" --body-file "$body_file" 2>&1) || {
		rm -f "$body_file"
		log_warn "trust-workflows: $slug — could not create tracking issue: ${out}"
		return 1
	}
	rm -f "$body_file"
	number=$(printf '%s\n' "$out" | grep -oE '/issues/[0-9]+' | tail -1 | grep -oE '[0-9]+' || true)
	[[ "$number" =~ ^[0-9]+$ ]] || {
		log_warn "trust-workflows: $slug — tracking issue number not parsed from wrapper output"
		return 1
	}
	echo "$number"
	return 0
}

#######################################
# Confirm a workflow caller on the remote default branch (GH#37510).
# check-workflows-helper.sh is a no-network local audit, so a canonical
# checkout behind its upstream reports NO-WORKFLOW for a caller that is
# already merged remotely. Only an explicit HTTP 404 proves absence.
# Echoes: present | absent | unknown
# Args: $1 slug, $2 workflow
#######################################
_trust_remote_workflow_state() {
	local slug="$1"
	local workflow="$2"
	local err_file rc=0
	err_file=$(mktemp)
	gh api "repos/${slug}/contents/.github/workflows/${workflow}.yml" --silent 2>"$err_file" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		rm -f "$err_file"
		echo present
		return 0
	fi
	if grep -q 'HTTP 404' "$err_file"; then
		rm -f "$err_file"
		echo absent
		return 0
	fi
	rm -f "$err_file"
	echo unknown
	return 0
}

#######################################
# Install one required workflow on one repo.
# Echoes: installed-pr | present | skipped | failed
# Args: $1 slug, $2 workflow, $3 dry_run
#######################################
_trust_install_one() {
	local slug="$1"
	local workflow="$2"
	local dry_run="$3"
	local check_helper="${SCRIPT_DIR}/check-workflows-helper.sh"
	local class
	class=$("$check_helper" --json --repo "$slug" --workflow "$workflow" 2>/dev/null |
		jq -r 'select(.workflow == "'"$workflow"'") | .classification // empty' 2>/dev/null | sed -n '1p' || true)
	if [[ -z "$class" ]]; then
		log_warn "trust-workflows: $slug — no classification returned for $workflow"
		echo failed
		return 0
	fi
	if [[ "$class" != "NO-WORKFLOW" ]]; then
		echo present
		return 0
	fi
	# Never file a tracking issue (and a worker dispatch) on stale local evidence.
	local remote_state
	remote_state=$(_trust_remote_workflow_state "$slug" "$workflow")
	case "$remote_state" in
	present)
		log_info "trust-workflows: $slug — $workflow present on remote default branch; local checkout is stale"
		echo present
		return 0
		;;
	absent) ;;
	*)
		log_warn "trust-workflows: $slug — remote $workflow state unverified; not filing this run"
		echo skipped
		return 0
		;;
	esac

	local now last
	now=$(date +%s)
	last=$(_trust_state_get ".trust_workflow_attempted[\"${slug}|${workflow}\"]")
	if [[ "$last" =~ ^[0-9]+$ ]] && ((now - last < TRUST_ATTEMPT_INTERVAL_SECONDS)); then
		log_info "trust-workflows: $slug — $workflow attempted recently, skipping (rate limit)"
		echo skipped
		return 0
	fi
	[[ "$dry_run" == "1" ]] || _trust_state_set "trust_workflow_attempted" "${slug}|${workflow}" "$now"

	# GH#38702: decide eligibility before any side effect. Only ADMIN/MAINTAIN
	# can receive the sync PR; any other filing is an undeliverable dispatch.
	local eligibility
	eligibility=$(_trust_repo_eligibility "$slug")
	case "$eligibility" in
	eligible) ;;
	insufficient-permission)
		log_info "trust-workflows: $slug — insufficient permission (needs admin or maintain), skipping $workflow"
		if [[ "$dry_run" != "1" ]]; then
			local open_issue
			open_issue=$(_trust_find_tracking_issue "$slug")
			[[ -n "$open_issue" ]] && _trust_hold_tracking_issue "$slug" "$open_issue" "$workflow" \
				permission_required "$TRUST_PERMISSION_CAUSE"
		fi
		echo skipped
		return 0
		;;
	archived)
		log_info "trust-workflows: $slug — archived, skipping $workflow"
		echo skipped
		return 0
		;;
	*)
		log_warn "trust-workflows: $slug — repository permission unverified; not filing this run"
		echo skipped
		return 0
		;;
	esac
	if [[ "$dry_run" == "1" ]]; then
		log_info "trust-workflows (dry-run): $slug — would install $workflow"
		echo installed-pr
		return 0
	fi

	local issue_number
	if ! issue_number=$(_trust_ensure_tracking_issue "$slug"); then
		echo failed
		return 0
	fi
	_trust_sync_tracked "$slug" "$workflow" "$issue_number"
	return 0
}

#######################################
# Run the install sync for a filed tracking issue and classify its result.
# Holds the issue when the sync proves it undeliverable (GH#38702).
# Echoes: installed-pr | skipped | failed
# Args: $1 slug, $2 workflow, $3 tracking issue number
#######################################
_trust_sync_tracked() {
	local slug="$1"
	local workflow="$2"
	local issue_number="$3"
	local sync_helper="${SCRIPT_DIR}/sync-workflows-helper.sh"
	local sync_out sync_rc=0
	sync_out=$("$sync_helper" --apply --install-missing --workflow "$workflow" \
		--repo "$slug" --issue "$issue_number" --json 2>&1) || sync_rc=$?
	# --json emits one object per result ({outcome, detail, ...}); diagnostics
	# that are not valid JSON objects are ignored. Rows become "OUTCOME<TAB>detail".
	local result_rows
	result_rows=$(printf '%s\n' "$sync_out" |
		jq -rR 'fromjson? | select(type == "object" and (.outcome | type) == "string") | "\(.outcome)\t\(.detail // "")"' 2>/dev/null || true)
	if [[ "$sync_rc" -eq 0 ]] && grep -qE '^APPLIED'$'\t' <<<"$result_rows"; then
		log_info "trust-workflows: $slug — $workflow sync PR opened (issue #${issue_number})"
		echo installed-pr
		return 0
	fi
	if grep -qiE 'workflow.*scope|refusing to allow.*workflow' <<<"$sync_out"; then
		log_warn "trust-workflows: $slug — blocked: token lacks 'workflow' scope (run gh auth refresh -s workflow)"
		_trust_hold_tracking_issue "$slug" "$issue_number" "$workflow" credentials \
			"the runner token lacks the \`workflow\` scope"
		echo failed
		return 0
	fi
	if [[ "$sync_rc" -ne 0 ]]; then
		log_warn "trust-workflows: $slug — sync-workflows-helper failed for $workflow: $(printf '%s' "$sync_out" | tail -n 3 | tr '\n\t' '  ')"
		echo failed
		return 0
	fi
	if grep -qE '^FAILED'$'\t' <<<"$result_rows"; then
		log_warn "trust-workflows: $slug — $workflow sync reported failure: $(printf '%s' "$sync_out" | tail -n 3 | tr '\n\t' '  ')"
		echo failed
		return 0
	fi
	local skip_row
	skip_row=$(printf '%s\n' "$result_rows" | grep -E '^SKIPPED'$'\t' | tail -n 1 || true)
	log_info "trust-workflows: $slug — $workflow sync made no PR: $(printf '%s' "$skip_row" | tr '\t' ' ')"
	if [[ "$skip_row" == *'eligibility: insufficient-permission'* ]]; then
		_trust_hold_tracking_issue "$slug" "$issue_number" "$workflow" permission_required \
			"$TRUST_PERMISSION_CAUSE"
	fi
	echo skipped
	return 0
}

#######################################
# Persist the last trust-workflow counts so `status` can show them.
# Args: $1 installed-pr, $2 present, $3 skipped, $4 failed
#######################################
_trust_state_record_counts() {
	local installed="$1"
	local present="$2"
	local skipped="$3"
	local failed="$4"
	[[ -f "$STATE_FILE" ]] || return 0
	local tmp_state
	tmp_state=$(mktemp)
	jq --argjson i "$installed" --argjson p "$present" --argjson s "$skipped" --argjson f "$failed" \
		'.last_trust_workflows = {installed_pr: $i, present: $p, skipped: $s, failed: $f}' \
		"$STATE_FILE" >"$tmp_state" 2>/dev/null &&
		mv "$tmp_state" "$STATE_FILE"
	rm -f "$tmp_state"
	return 0
}

_check_required_trust_workflows() {
	local dry_run="$1"
	_R914_TRUST_INSTALLED=0
	_R914_TRUST_PRESENT=0
	_R914_TRUST_SKIPPED=0
	_R914_TRUST_FAILED=0

	if ! command -v gh >/dev/null 2>&1; then
		log_warn "trust-workflows: gh not installed — skipping"
		return 0
	fi

	local slugs_raw slug vis workflow outcome
	slugs_raw=$(jq -r '
		.initialized_repos[]? |
		select(.pulse == true and .maintenance != false and (.local_only // false) != true
			and ((.role // "maintainer") == "maintainer")) |
		.slug // empty
	' "$CONFIG_FILE" 2>/dev/null || true)

	{
		while IFS= read -r slug; do
			[[ -z "$slug" ]] && continue
			vis=$(_trust_repo_visibility "$slug" "$dry_run")
			if [[ "$vis" != "public" ]]; then
				[[ "$vis" == "unknown" ]] && log_warn "trust-workflows: $slug — visibility unknown, skipped"
				_R914_TRUST_SKIPPED=$((_R914_TRUST_SKIPPED + 1))
				continue
			fi
			for workflow in "${REQUIRED_TRUST_WORKFLOWS[@]}"; do
				outcome=$(_trust_install_one "$slug" "$workflow" "$dry_run")
				case "$outcome" in
				installed-pr) _R914_TRUST_INSTALLED=$((_R914_TRUST_INSTALLED + 1)) ;;
				present) _R914_TRUST_PRESENT=$((_R914_TRUST_PRESENT + 1)) ;;
				skipped) _R914_TRUST_SKIPPED=$((_R914_TRUST_SKIPPED + 1)) ;;
				*) _R914_TRUST_FAILED=$((_R914_TRUST_FAILED + 1)) ;;
				esac
			done
		done
	} <<<"$slugs_raw"
	log_info "trust-workflows: ${_R914_TRUST_INSTALLED} installed-pr, ${_R914_TRUST_PRESENT} present, ${_R914_TRUST_SKIPPED} skipped, ${_R914_TRUST_FAILED} failed"
	return 0
}
