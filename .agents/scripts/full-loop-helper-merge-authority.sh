#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Merge Authority -- external/fork merge authority gates
# =============================================================================
# Extracted verbatim from full-loop-helper-merge.sh (GH#30748). Resolves
# needs-maintainer-review holds, cryptographic approvals, trusted issue-sync
# PRs, author write authority and PR label holds, then exposes the common
# final authority guard (_merge_guard_admin_merge_maintainer_review) used by
# every full-loop merge mode before the GitHub merge API is invoked.
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-merge-authority.sh"
#        (sourced by full-loop-helper-merge.sh; do not execute directly)
#
# Dependencies:
#   - shared-constants.sh (print_error, print_warning, print_info)
#   - full-loop-helper-merge.sh (_flm_gh_read, _merge_linked_issue_numbers,
#     FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS and _APPROVAL_TARGETS globals)
#   - trusted-dependabot-lib.sh (_is_trusted_dependabot_update_pr)
#   - approval-helper.sh, review-bot-gate-helper.sh (resolved at call time)
#   - Globals: SCRIPT_DIR
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_FULL_LOOP_MERGE_AUTHORITY_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_MERGE_AUTHORITY_LIB_LOADED=1

_merge_issue_requires_maintainer_review() {
	local issue_number="$1"
	local repo="$2"
	local labels_csv=""
	local labels_padded=""

	labels_csv=$(_flm_gh_read gh issue view "$issue_number" --repo "$repo" \
		--json labels --jq '[.labels[].name] | join(",")') || return 2
	printf -v labels_padded ',%s,' "$labels_csv"
	if [[ "$labels_padded" == *",needs-maintainer-review,"* ]]; then
		return 0
	fi
	return 1
}

# Resolve the verifier from the current framework tree first so worktree fixes
# are exercised before deployment. The public key remains in the user's
# root-protected aidevops approval-key directory and is read by the helper.
_merge_approval_helper_path() {
	local approval_helper="${SCRIPT_DIR}/approval-helper.sh"
	if [[ ! -f "$approval_helper" ]]; then
		approval_helper="${HOME}/.aidevops/agents/scripts/approval-helper.sh"
	fi
	[[ -f "$approval_helper" ]] || return 1
	printf '%s\n' "$approval_helper"
	return 0
}

_merge_target_crypto_approved() {
	local target_type="$1"
	local target_number="$2"
	local repo="$3"
	local expected_head_sha="${4:-}"
	local approval_helper=""
	local result=""

	approval_helper=$(_merge_approval_helper_path) || return 1
	if [[ "$target_type" == "pr" ]]; then
		[[ -n "$expected_head_sha" ]] || return 1
		result=$(bash "$approval_helper" verify pr "$target_number" "$repo" \
			--expect-head "$expected_head_sha" 2>/dev/null) || result=""
	else
		result=$(bash "$approval_helper" verify issue "$target_number" "$repo" 2>/dev/null) || result=""
	fi
	[[ "$result" == "VERIFIED" ]]
	return $?
}

# GH#34052: classify trusted per-task PR-only scope from issue REST JSON.
# Only an OWNER/MEMBER-authored issue body establishes scope; comments and
# contributor-authored bodies never add or remove it, so the original brief
# stays authoritative. A spoofed marker could only add a hold (fail-safe).
# Returns: 0 trusted PR-only scope, 1 absent/untrusted, 2 malformed evidence.
_issue_json_has_trusted_pr_only_contract() {
	local issue_json="$1"
	local marker='<!-- aidevops:completion-contract:pr-only/v1 -->'
	local verdict=""
	#aidevops:trust-boundary GH#34052 -- author association gates the marker.
	verdict=$(printf '%s' "$issue_json" | jq -r --arg marker "$marker" '
		if type != "object" or (.author_association | type) != "string" then "invalid"
		elif (.author_association == "OWNER" or .author_association == "MEMBER")
			and ((.body // "") | type == "string" and contains($marker)) then "trusted"
		else "absent" end' 2>/dev/null) || return 2
	case "$verdict" in
	trusted) return 0 ;;
	absent) return 1 ;;
	*) return 2 ;;
	esac
}

# Returns: 0 trusted PR-only scope, 1 absent/untrusted, 2 lookup failed.
_issue_pr_only_contract_state() {
	local issue_number="$1"
	local repo="$2"
	local issue_json=""
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && "$repo" == */* ]] || return 2
	issue_json=$(_flm_gh_read gh api "repos/${repo}/issues/${issue_number}") || return 2
	_issue_json_has_trusted_pr_only_contract "$issue_json"
	return $?
}

# GH#34052: headless workers never hold merge authority for a trusted PR-only
# task, even when the PR lacks its hold label (for example a PR created outside
# commit-and-pr). Interactive maintainers are governed by the live PR
# hold-for-review label instead, which they remove to authorise a merge.
# Checks the dispatched issue plus every linked issue; unknown state fails closed.
_merge_headless_pr_only_scope_clear() {
	local issue_numbers="$1"
	local repo="$2"
	local issue_number="" state_rc=0

	if declare -F detect_session_origin >/dev/null 2>&1; then
		[[ "$(detect_session_origin)" == "worker" ]] || return 0
	elif [[ "${FULL_LOOP_HEADLESS:-}" != "true" && "${AIDEVOPS_HEADLESS:-}" != "true" ]]; then
		return 0
	fi
	# The dispatched task may belong to a different repository than the PR.
	if [[ -n "${WORKER_ISSUE_NUMBER:-}" ]]; then
		_issue_pr_only_contract_state "$WORKER_ISSUE_NUMBER" "${WORKER_REPO_SLUG:-$repo}" || state_rc=$?
		case "$state_rc" in
		0)
			print_error "Merge blocked: dispatched issue #${WORKER_ISSUE_NUMBER} has a trusted PR-only completion contract; stop at the verified ready PR and emit POST_PR_HANDOFF"
			return 1
			;;
		1) ;;
		*)
			print_error "Merge blocked: unable to verify PR-only completion scope for dispatched issue #${WORKER_ISSUE_NUMBER}"
			return 1
			;;
		esac
	fi
	while IFS= read -r issue_number; do
		[[ -n "$issue_number" ]] || continue
		state_rc=0
		_issue_pr_only_contract_state "$issue_number" "$repo" || state_rc=$?
		case "$state_rc" in
		0)
			print_error "Merge blocked: issue #${issue_number} has a trusted PR-only completion contract; stop at the verified ready PR and emit POST_PR_HANDOFF"
			return 1
			;;
		1) ;;
		*)
			print_error "Merge blocked: unable to verify PR-only completion scope for issue #${issue_number}"
			return 1
			;;
		esac
	done <<<"$issue_numbers"
	return 0
}

# GH#34904: a merge must never close a parent-task issue that still has open
# sub-issues. Labels and sub-issues are read live; an unreadable verdict fails
# closed. Issues without the parent-task label are unaffected.
_merge_parent_task_open_children_clear() {
	local issue_numbers="$1"
	local repo="$2"
	local issue_number="" labels="" subs="" open_count=""

	while IFS= read -r issue_number; do
		[[ "$issue_number" =~ ^[0-9]+$ ]] || continue
		labels=$(_flm_gh_read gh issue view "$issue_number" --repo "$repo" \
			--json labels --jq '[.labels[].name] | join(",")') || {
			print_error "Merge blocked: unable to read labels of linked issue #${issue_number}"
			return 1
		}
		[[ ",${labels}," == *",parent-task,"* ]] || continue
		subs=$(_flm_gh_read gh api "repos/${repo}/issues/${issue_number}/sub_issues?per_page=100") || {
			print_error "Merge blocked: unable to read sub-issues of parent-task #${issue_number}"
			return 1
		}
		open_count=$(printf '%s' "$subs" | jq -r '[.[] | select(.state == "open")] | length') || open_count=""
		if [[ ! "$open_count" =~ ^[0-9]+$ ]]; then
			print_error "Merge blocked: malformed sub-issue data for parent-task #${issue_number}"
			return 1
		fi
		if [[ "$open_count" -gt 0 ]]; then
			print_error "Merge blocked: PR would close parent-task #${issue_number} with ${open_count} open sub-issue(s); reference it with 'For #${issue_number}' and remove the closing link"
			return 1
		fi
	done <<<"$issue_numbers"
	return 0
}

_merge_is_trusted_issue_sync_pr() {
	local pr_number="$1"
	local repo="$2"
	local expected_head_sha="$3"
	local rbg_helper=""

	[[ -n "$expected_head_sha" ]] || return 1
	rbg_helper=$(_full_loop_review_bot_gate_helper_path) || return 1
	#aidevops:trust-boundary -- bind the exact generated Issue Sync identity to
	# the already verified merge head; helper/API failures remain external.
	bash "$rbg_helper" is-trusted-issue-sync-pr \
		"$pr_number" "$repo" "$expected_head_sha" >/dev/null 2>&1
	return $?
}

# GH#43884: exact-head authenticity proof for a non-Dependabot dependency bot
# configured in maintainer-local repos.json (`trusted_dependency_bots`,
# GH#39280). Grants no zero-crypto merge authority: callers still require
# current-head V2 PR maintainer crypto-approval and preserve every live
# NMR/hold gate (GH#17671).
_merge_is_authentic_configured_dependency_bot_pr() {
	local pr_number="$1"
	local repo="$2"
	local pr_author="$3"
	local expected_head_sha="$4"
	local bot_slug=""

	[[ -n "$expected_head_sha" ]] || return 1
	declare -F _trusted_dependency_bot_for_author >/dev/null 2>&1 || return 1
	declare -F _is_authentic_dependency_bot_pr >/dev/null 2>&1 || return 1
	#aidevops:trust-boundary GH#43884/GH#39280 -- maintainer-local repos.json
	# allowlist + exact-head GraphQL Bot identity, same-repository head, and
	# commit-authorship proof.
	bot_slug=$(_trusted_dependency_bot_for_author "$pr_author" "$repo") || return 1
	_is_authentic_dependency_bot_pr "$pr_number" "$repo" "$pr_author" "$expected_head_sha" "$bot_slug"
	return $?
}

# Returns 0 for live admin/maintain/write authority, 1 for a confirmed external
# author, 2 when GitHub cannot provide a trustworthy verdict, or 75 on deferral.
_merge_author_has_write_authority() {
	local author="$1"
	local repo="$2"
	local permission="" merge_read_timeout=""
	#aidevops:trust-boundary GH#43884 -- GitHub App identities are not user
	# collaborators. Classify both GraphQL (`app/<slug>`) and REST (`<slug>[bot]`)
	# bot logins as confirmed non-collaborators before API lookup so a malformed
	# `app/<slug>` REST route never fails closed as a lookup error (parity with
	# pulse-merge-author-checks.sh). Grants zero trust: exact-head proof and
	# maintainer approval gates still apply.
	case "$author" in
	app/* | *'[bot]') return 1 ;;
	esac
	# GH#38535: resolve before the local shadows the sourced generic default.
	merge_read_timeout=$(_flm_merge_read_timeout)
	local AIDEVOPS_GH_READ_TIMEOUT="$merge_read_timeout"
	export AIDEVOPS_GH_READ_TIMEOUT
	local permission_rc=0

	# shared-constants.sh loads the App-aware helper in normal full-loop use. It
	# distinguishes a confirmed 404 non-collaborator (permission=none) from API
	# uncertainty; the direct gh fallback keeps this library sourceable in tests.
	if declare -F _gh_collaborator_permission_lookup >/dev/null 2>&1; then
		_merge_with_admission_retry _gh_collaborator_permission_lookup "$repo" "$author" permission || permission_rc=$?
	else
		permission=$(_flm_gh_read gh api "repos/${repo}/collaborators/${author}/permission" \
			--jq '.permission // "none"') || permission_rc=$?
	fi
	[[ "$permission_rc" -ne 75 ]] || return 75
	[[ "$permission_rc" -eq 0 ]] || return 2
	case "$permission" in
	admin | maintain | write) return 0 ;;
	none | read | triage) return 1 ;;
	*) return 2 ;;
	esac
}

_merge_collect_linked_issue_authority_gaps() {
	local issue_numbers="$1"
	local repo="$2"
	local require_crypto="$3"
	local cross_repo_refs="${4:-}"
	local diagnostic_only="${5:-0}"
	local issue_number=""
	local cross_ref=""
	local verify_rc=0

	# GH#34466: other-repository closing references are checked against their
	# own repository's labels. They are excluded from the crypto approval
	# targets (`issue:N` is bound to this PR's repository, so reusing it for a
	# foreign issue would verify an unrelated local issue).
	#aidevops:trust-boundary GH#17671 -- foreign references stay fail-closed.
	while IFS= read -r cross_ref; do
		[[ -n "$cross_ref" ]] || continue
		verify_rc=0
		_merge_issue_requires_maintainer_review "${cross_ref##*#}" "${cross_ref%#*}" || verify_rc=$?
		if [[ "$verify_rc" -eq 0 ]]; then
			print_error "Merge blocked: linked issue ${cross_ref} still requires maintainer review"
			return 1
		elif [[ "$verify_rc" -ne 1 ]]; then
			print_error "Merge blocked: unable to verify maintainer-review labels on issue ${cross_ref}"
			return 1
		fi
	done <<<"$cross_repo_refs"

	while IFS= read -r issue_number; do
		[[ -n "$issue_number" ]] || continue
		verify_rc=0
		_merge_issue_requires_maintainer_review "$issue_number" "$repo" || verify_rc=$?
		if [[ "$verify_rc" -eq 0 ]]; then
			#aidevops:trust-boundary GH#34568 -- only the failed-check diagnostic
			# may report a local external issue hold as an approval target. Merge
			# transports omit this flag and remain unconditionally blocked.
			if [[ "$diagnostic_only" == "1" && "$require_crypto" -eq 1 ]]; then
				FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS+=("issue:${issue_number}")
				FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS+=("issue:${issue_number}")
				continue
			fi
			print_error "Merge blocked: linked issue #${issue_number} still requires maintainer review"
			return 1
		elif [[ "$verify_rc" -ne 1 ]]; then
			print_error "Merge blocked: unable to verify maintainer-review labels on issue #${issue_number}"
			return 1
		fi
		if [[ "$require_crypto" -eq 1 ]]; then
			FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS+=("issue:${issue_number}")
			if ! _merge_target_crypto_approved issue "$issue_number" "$repo"; then
				FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS+=("issue:${issue_number}")
			fi
		fi
	done <<<"$issue_numbers"
	return 0
}

# Report a non-verdict author permission lookup: 75 is a deferral, not a denial.
_merge_report_author_lookup_failure() {
	local author_rc="$1"
	local pr_author="$2"

	if [[ "$author_rc" -eq 75 ]]; then
		print_warning "Merge deferred: GitHub permission read admission deferred for PR author ${pr_author}; retry when capacity returns"
	else
		print_error "Merge blocked: unable to verify live repository permission for PR author ${pr_author}"
	fi
	return 0
}

# Live PR labels that hold every merge transport before any trust exception or
# approval target is evaluated. Returns 1 when a hold is present.
_merge_pr_label_holds_clear() {
	local pr_number="$1"
	local labels_padded="$2"
	local repo="${3:-}" head="${4:-}" diagnostic_only="${5:-0}" advisory="${6:-0}"
	#aidevops:trust-boundary — a release hold survives removal of the ordinary
	# PR hold, and an unlabelled Cloudron manifest version bump (GH#37955) is a
	# release too. Every merge caller must prove authorization for this head.
	# Diagnostic preflights evaluate the same gate without applying holds.
	if ! CLOUDRON_RELEASE_GUARD_READ_ONLY="$diagnostic_only" \
		cloudron_release_merge_guard "$repo" "$pr_number" "$head" "$labels_padded"; then
		print_error "Merge blocked: no verified exact-head Cloudron release approval"
		return 1
	fi
	#aidevops:trust-boundary GH#17671/GH#28622 -- a live PR NMR label is an
	# explicit hold. Marker text is never merge authority at this boundary.
	# GH#38007: only the read-only preflight (advisory=1) continues, so it can
	# report the PR as an approval target; the caller records the hold and the
	# merge transports (which never pass advisory) stay blocked.
	if [[ "$labels_padded" == *",needs-maintainer-review,"* && "$advisory" != "1" ]]; then
		print_error "Merge blocked: PR #${pr_number} still requires maintainer review"
		return 1
	fi
	#aidevops:trust-boundary GH#33775 -- a live PR hold-for-review label is an
	# explicit primary-review hold, matching pulse merge (t2411/t2449). It is
	# never resolved by signed approval, so callers must stop before collecting
	# approval targets.
	if [[ "$labels_padded" == *",hold-for-review,"* ]]; then
		print_error "Merge blocked: PR #${pr_number} carries \`hold-for-review\` (maintainer review hold). Remove the label when the hold is resolved."
		return 1
	fi
	return 0
}

_merge_authority_metadata_valid() {
	local pr_number="$1"
	local pr_json="$2"
	if ! printf '%s' "$pr_json" | jq -e '
		def is_string: type == "string";
		type == "object"
		and (.author.login | is_string and length > 0)
		and (.headRefOid | is_string and length > 0)
		and (.labels | type == "array")
		and (.isCrossRepository | type == "boolean")
		and (.closingIssuesReferences | type == "array")
		and ((.body == null) or (.body | is_string))
	' >/dev/null 2>&1; then
		print_error "Merge blocked: PR #${pr_number} returned malformed authority metadata"
		return 1
	fi
	return 0
}

# Reuse Pulse's preference resolution rather than letting a supervisor bypass
# the deterministic pass through another merge transport (GH#36847).
_merge_interactive_preference_clear() {
	local pr_number="$1"
	local repo="$2"
	local labels_csv="$3"
	[[ ",${labels_csv}," == *",origin:interactive,"* ]] || return 0
	if ! _merge_is_headless_session; then
		if ! declare -F detect_session_origin >/dev/null 2>&1 ||
			[[ "$(detect_session_origin)" != "worker" ]]; then
			return 0
		fi
	fi

	#aidevops:trust-boundary -- headless callers have no human merge authority.
	# Pulse's logging destination may not exist in standalone full-loop sessions.
	local LOGFILE="/dev/null"
	# shellcheck source=./pulse-merge-author-checks.sh
	source "${SCRIPT_DIR}/pulse-merge-author-checks.sh" || return 1
	if ! _interactive_pr_auto_merge_allowed "$pr_number" "$repo" "$labels_csv"; then
		print_error "Merge blocked by GH#23238 interactive manual-merge preference: PR #${pr_number} requires allow-auto-merge or a repository/global opt-in"
		return 1
	fi
	return 0
}

# GH#33374: a native sidebar/development closing link must not override a
# For/Ref checkpoint. Fail closed before any merge write; do not silently
# unlink issues or infer completion from GitHub's closing metadata alone.
_merge_closing_link_consistent() {
	local pr_number="$1"
	local repo="$2"
	local pr_json="$3"

	if ! printf '%s' "$pr_json" | jq -e --arg repo "$repo" '
		(.body // "") as $body
		| all(.closingIssuesReferences[]
			| select(((.repository.owner.login // "") + "/" + (.repository.name // "")) | ascii_downcase == ($repo | ascii_downcase)); .number as $num
			| if ($body | test("\\b(for|ref)[[:space:]]+#" + ($num | tostring) + "\\b"; "i"))
			then ($body | test("\\b(close[ds]?|fix(es|ed)?|resolve[ds]?)[[:space:]]+#" + ($num | tostring) + "\\b"; "i"))
			else true end)' >/dev/null 2>&1; then
		print_error "Merge blocked: PR #${pr_number} has a closing link contradicting its For/Ref-only issue reference"
		return 1
	fi
	return 0
}

_merge_collect_external_authority_gaps() {
	local pr_number="$1"
	local repo="$2"
	local expected_head_sha="${3:-}"
	local diagnostic_only="${4:-0}"
	local advisory="${5:-0}" pr_nmr_hold=0
	local pr_json="" pr_author="" current_head_sha="" labels_csv="" labels_padded="" is_fork="false"
	local issue_numbers="" cross_repo_refs=""
	local author_rc=0 treat_as_external=0 trusted_dependabot=0 trusted_issue_sync=0

	FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS=()
	FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS=()
	if ! pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" \
		--json author,labels,isCrossRepository,headRefOid,closingIssuesReferences,body); then
		print_error "Merge blocked: unable to verify PR #${pr_number} authority metadata"
		return 1
	fi
	_merge_authority_metadata_valid "$pr_number" "$pr_json" || return 1

	pr_author=$(printf '%s' "$pr_json" | jq -r '.author.login') || return 1
	current_head_sha=$(printf '%s' "$pr_json" | jq -r '.headRefOid') || return 1
	labels_csv=$(printf '%s' "$pr_json" | jq -r '[.labels[].name] | join(",")') || return 1
	printf -v labels_padded ',%s,' "$labels_csv"
	is_fork=$(printf '%s' "$pr_json" | jq -r '.isCrossRepository') || return 1
	if [[ -n "$expected_head_sha" && "$current_head_sha" != "$expected_head_sha" ]]; then
		print_error "Merge blocked: PR #${pr_number} head changed before the final authority check"
		return 1
	fi
	_merge_closing_link_consistent "$pr_number" "$repo" "$pr_json" || return 1

	_merge_pr_label_holds_clear "$pr_number" "$labels_padded" "$repo" "$current_head_sha" "$diagnostic_only" "$advisory" || return 1
	if [[ "$advisory" == "1" && "$labels_padded" == *",needs-maintainer-review,"* ]]; then
		pr_nmr_hold=1
	fi
	_merge_interactive_preference_clear "$pr_number" "$repo" "$labels_csv" || return 1

	#aidevops:trust-boundary -- repository-generated Issue Sync and Dependabot
	# PRs may lack collaborator permission. Both narrow predicates bind immutable
	# bot identity and repository ownership to the exact current head. Live PR and
	# linked-issue NMR labels remain unconditional holds.
	if [[ "$pr_author" == "app/github-actions" || "$pr_author" == "github-actions[bot]" ]] &&
		_merge_is_trusted_issue_sync_pr "$pr_number" "$repo" "$current_head_sha"; then
		trusted_issue_sync=1
	elif _is_trusted_dependabot_update_pr "$pr_number" "$repo" "$pr_author" "$current_head_sha"; then
		trusted_dependabot=1
	else
		_merge_author_has_write_authority "$pr_author" "$repo" || author_rc=$?
		if [[ "$author_rc" -eq 75 || "$author_rc" -eq 2 ]]; then
			_merge_report_author_lookup_failure "$author_rc" "$pr_author"
			return 1
		fi
		if [[ "$labels_padded" == *",external-contributor,"* ]] ||
			[[ "$is_fork" == "true" ]] || [[ "$author_rc" -ne 0 ]]; then
			treat_as_external=1
		fi
	fi

	issue_numbers=$(_merge_linked_issue_numbers "$pr_number" "$repo" "$pr_json") || {
		print_error "Merge blocked: unable to verify linked issues for PR #${pr_number}"
		return 1
	}

	cross_repo_refs=$(_merge_linked_cross_repo_references "$pr_number" "$repo" "$pr_json") || {
		print_error "Merge blocked: unable to verify linked issues for PR #${pr_number}"
		return 1
	}

	_merge_headless_pr_only_scope_clear "$issue_numbers" "$repo" || return 1
	_merge_parent_task_open_children_clear "$issue_numbers" "$repo" || return 1
	_merge_collect_linked_issue_authority_gaps "$issue_numbers" "$repo" "$treat_as_external" "$cross_repo_refs" "$diagnostic_only" || return 1
	if [[ "$trusted_dependabot" -eq 1 || "$trusted_issue_sync" -eq 1 || "$treat_as_external" -eq 0 ]]; then
		# A PR hold that no external approval target can clear stays a hard stop.
		if [[ "$pr_nmr_hold" -eq 1 ]]; then
			print_error "Merge blocked: PR #${pr_number} still requires maintainer review"
			return 1
		fi
		return 0
	fi
	if [[ -z "$issue_numbers" ]]; then
		if [[ "$is_fork" == "true" ]] ||
			! _merge_is_authentic_configured_dependency_bot_pr "$pr_number" "$repo" "$pr_author" "$current_head_sha"; then
			print_error "Merge blocked: external/fork PR #${pr_number} has no linked issue"
			return 1
		fi
	fi
	FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS+=("pr:${pr_number}")
	# GH#38007: `approve pr` clears the live label, so a held PR is always a target.
	if [[ "$pr_nmr_hold" -eq 1 ]] ||
		! _merge_target_crypto_approved pr "$pr_number" "$repo" "$current_head_sha"; then
		FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS+=("pr:${pr_number}")
	fi

	return 0
}

# Legacy name retained for sourced callers and tests. This is now the common
# final authority guard for every full-loop merge mode, not only --admin.
_merge_linked_issue_authority_clear() {
	local issue_numbers="$1"
	local repo="$2"
	local require_crypto="$3"
	local target=""

	FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS=()
	FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS=()
	_merge_collect_linked_issue_authority_gaps "$issue_numbers" "$repo" "$require_crypto" || return 1
	for target in "${FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS[@]}"; do
		print_error "Merge blocked: external/fork PR linked issue #${target#issue:} lacks current cryptographic development authority"
		return 1
	done
	return 0
}

# Legacy name retained for sourced callers and tests. This is now the common
# final authority guard for every full-loop merge mode, not only --admin.
_merge_guard_admin_merge_maintainer_review() {
	local pr_number="$1"
	local repo="$2"
	local expected_head_sha="${3:-}"
	local target=""

	_merge_collect_external_authority_gaps "$pr_number" "$repo" "$expected_head_sha" || return 1
	for target in "${FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS[@]}"; do
		case "$target" in
		issue:*)
			print_error "Merge blocked: external/fork PR linked issue #${target#issue:} lacks current cryptographic development authority"
			;;
		pr:*)
			print_error "Merge blocked: external/fork PR #${target#pr:} lacks V2 merge authority for the current head"
			;;
		esac
		return 1
	done

	return 0
}
