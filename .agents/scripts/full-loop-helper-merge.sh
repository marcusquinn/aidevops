#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Merge -- merge execution, admin fallback, resource unlocking
# =============================================================================
# Sub-library for full-loop-helper.sh orchestrator. Contains merge repo
# resolution, admin-merge fallback signaling, merge execution, resource
# unlocking (PR/issue), stacked PR retargeting, and the cmd_merge command.
#
# Focused sub-libraries (sourced below; GH#30748):
#   - full-loop-helper-merge-worktree.sh    -- worktree identity, cleanup targets
#   - full-loop-helper-merge-authority.sh   -- external/fork merge authority gates
#   - full-loop-helper-merge-prospective.sh -- pinned PR refs, isolated object store
#   - full-loop-helper-merge-cleanup.sh     -- canonical sync, post-merge cleanup
#   - full-loop-helper-merge-transport.sh   -- bounded gh reads/writes, REST
#     fallback, timed-out/transient write reconciliation (GH#36968)
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-merge.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_success, print_warning,
#     gh_pr_comment, release_interactive_claim_on_merge)
#   - shared-claim-lifecycle.sh (release_interactive_claim_on_merge)
#   - shared-phase-filing.sh (auto_file_next_phase)
#   - full-loop-helper-commit.sh (cmd_pre_merge_gate)
#   - full-loop-helper-evidence.sh (fresh merged-PR evidence)
#   - Globals: SCRIPT_DIR
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_FULL_LOOP_MERGE_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_MERGE_LIB_LOADED=1
FULL_LOOP_MERGE_SUBJECT_FLAG="--subject"
FULL_LOOP_MERGE_BODY_FILE_FLAG="--body-file"
FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS=()
FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS=()

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# GH#39027: printed approval commands need approval_cli_prefix even when this
# module is sourced without shared-constants.sh.
if ! declare -F approval_cli_prefix >/dev/null 2>&1; then
	# shellcheck source=./shared-approval-cli.sh
	source "$(dirname "${BASH_SOURCE[0]}")/shared-approval-cli.sh"
fi

# Sequential phase auto-filing parity with pulse-merge.sh (t2740/GH#22629).
# shellcheck source=./shared-phase-filing.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/shared-phase-filing.sh"

# Targeted remediation for stale GitHub CLI HTTP cache entries that can make
# `gh pr merge` return a cached 401 even after live gh auth succeeds (GH#24656).
# shellcheck source=./gh-merge-cache-remediation-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/gh-merge-cache-remediation-lib.sh"

# shellcheck source=./release-lane-helper.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/release-lane-helper.sh"

# shellcheck source=./manual-release-hold-helper.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/manual-release-hold-helper.sh"

# GH#37955: Cloudron manifest version bumps require release authority.
# shellcheck source=./cloudron-release-merge-guard-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/cloudron-release-merge-guard-lib.sh"

if [[ -f "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh" ]]; then
	# shellcheck source=./full-loop-cleanup-receipt.sh
	source "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh"
fi

# shellcheck source=./full-loop-helper-evidence.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-evidence.sh"

# shellcheck source=./full-loop-helper-subject.sh
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/full-loop-helper-subject.sh"

# Runtime Testing parser and merge-readiness rules (GH#39558); load-guarded.
# shellcheck source=./full-loop-helper-risk.sh
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/full-loop-helper-risk.sh"

# Canonical TODO task/issue mapping parser shared with issue-sync and pre-push.
# shellcheck source=./issue-sync-pr-task-resolver.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/issue-sync-pr-task-resolver.sh"

# Shared exact-head dependency-bot trust boundary. Keep interactive full-loop
# authority decisions identical to Pulse instead of recreating bot policy here.
# shellcheck source=./trusted-dependabot-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/trusted-dependabot-lib.sh"

# Worktree identity and current-session cleanup target resolution.
# shellcheck source=./full-loop-helper-merge-worktree.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-merge-worktree.sh"

# External/fork authority gates applied before every merge mode (GH#28622).
# shellcheck source=./full-loop-helper-merge-authority.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-merge-authority.sh"

# Pinned PR refs and the isolated object store for the prospective TODO guard.
# shellcheck source=./full-loop-helper-merge-prospective.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-merge-prospective.sh"

# Post-merge canonical synchronization and linked-worktree cleanup.
# shellcheck source=./full-loop-helper-merge-cleanup.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-merge-cleanup.sh"

# Bounded GitHub read/write adapters, REST fallback and write reconciliation.
# shellcheck source=./full-loop-helper-merge-transport.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-helper-merge-transport.sh"

# --- Repo Resolution ---

# _merge_resolve_repo — resolve repo slug from argument or auto-detect from git remote.
# Echoes the resolved repo slug. Returns 1 when detection fails.
_merge_resolve_repo() {
	local repo_arg="${1:-}"
	if [[ -n "$repo_arg" ]]; then
		printf '%s\n' "$repo_arg"
		return 0
	fi
	local detected=""
	detected=$(_flm_gh_read gh repo view --json nameWithOwner -q '.nameWithOwner' || true)
	if [[ -z "$detected" ]]; then
		print_error "Cannot detect repo. Pass REPO as second argument."
		return 1
	fi
	printf '%s\n' "$detected"
	return 0
}

# --- Admin Merge Fallback Signaling ---

# _signal_admin_merge_fallback — post PR comment, audit log, and label after --admin fallback merge.
#
# t2247: When `_merge_execute` falls back to `--admin` because branch protection
# blocked a plain merge, this function records three signaling artifacts so the
# fallback is visible at PR level (not just in session logs).
#
# Args: pr_number repo merge_method original_error_output
# Returns: 0 always (signaling failures are non-fatal — the merge already succeeded)
_signal_admin_merge_fallback() {
	local pr_number="$1"
	local repo="$2"
	local merge_method="$3"
	local original_error="$4"

	# (a) PR comment with error context, ops markers, and remediation
	local _sig_footer=""
	_sig_footer=$(gh-signature-helper.sh footer --model "${AIDEVOPS_MODEL:-unknown}" 2>/dev/null) || _sig_footer=""

	local _admin_comment="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
## Admin Merge Fallback (t2247)

Branch protection blocked the plain \`gh pr merge\` for PR #${pr_number}. The merge succeeded using \`--admin\` fallback (per GH#18538 — workers share the maintainer's \`gh auth\`).

**Merge method:** \`${merge_method}\`

<details>
<summary>Original branch-protection error</summary>

\`\`\`text
${original_error}
\`\`\`

</details>

**Remediation:** If this bypass was unintended, revert with \`gh pr revert ${pr_number} --repo ${repo}\` and investigate why review bots did not approve.
<!-- ops:end -->
${_sig_footer}"

	if gh_pr_comment "$pr_number" --repo "$repo" --body "$_admin_comment" >/dev/null 2>&1; then
		print_info "Admin-merge fallback comment posted on PR #${pr_number}"
	else
		print_warning "Failed to post admin-merge fallback comment on PR #${pr_number}"
	fi

	# (b) Audit log entry
	if command -v audit-log-helper.sh >/dev/null 2>&1; then
		audit-log-helper.sh log merge-admin-fallback \
			"PR #${pr_number} in ${repo} — ${merge_method} — branch protection blocked plain merge" \
			2>/dev/null || true
	fi

	# (c) admin-merge label for cross-PR filtering
	gh pr edit "$pr_number" --repo "$repo" --add-label "admin-merge" 2>/dev/null || true

	return 0
}

# --- Merge Execution ---

# _merge_output_is_graphql_rate_limit — classify GitHub CLI GraphQL quota failures.
#
# Args: merge_output
# Returns: 0 when the failure is specifically a GraphQL rate-limit/transport
# exhaustion class; 1 for policy, checks, conflict, and generic merge errors.
_merge_output_is_graphql_rate_limit() {
	local merge_output="$1"

	grep -qiE 'GraphQL:.*API rate limit|GraphQL.*rate limit|rateLimitExceeded' <<<"$merge_output"
	return $?
}

_merge_output_is_transient_server_error() {
	local merge_output="$1"

	if grep -qiE '(^|[^[:alnum:]_])(HTTP(/[0-9.]+)?[[:space:]]+|status code:[[:space:]]*)(502|503|504)([^0-9]|$)|Something went wrong while executing your query' <<<"$merge_output"; then
		return 0
	fi
	return 1
}

_merge_output_is_review_policy_block() {
	local merge_output="$1"

	grep -qiE 'At least [0-9]+ approving review|approving review is required|review required|cannot approve your own pull request|can not approve your own pull request|self-approval' <<<"$merge_output"
	return $?
}

_merge_report_admin_fallback_failure() {
	local pr_number="$1"
	local admin_output="$2"

	[[ -n "$admin_output" ]] && printf '%s\n' "$admin_output"
	#aidevops:trust-boundary -- GitHub error text may select only a safer deferred
	# outcome; it never grants authority, retries a mutation, or reports success.
	if _merge_output_is_review_policy_block "$admin_output"; then
		print_error "Merge deferred for PR #${pr_number}: a native approving review is required; hand off to Pulse."
		return 0
	fi
	print_error "Merge failed for PR #${pr_number} (even with --admin — maintainer gate or admin rights missing)"
	return 0
}

_merge_is_headless_session() {
	# Supervisor sweep must never inherit the interactive --admin exception.
	[[ "${WORKER_SESSION_KEY:-}" != "supervisor-pulse" ]] || return 0
	case "${FULL_LOOP_HEADLESS:-}${AIDEVOPS_HEADLESS:-}${Claude_HEADLESS:-}${GITHUB_ACTIONS:-}" in
	*true* | *1*) return 0 ;;
	*) return 1 ;;
	esac
}

_merge_pr_ready_for_interactive_admin_bypass() {
	local pr_number="$1"
	local repo="$2"
	local pr_json="${3:-}"

	if [[ -z "$pr_json" ]]; then
		pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" \
			--json isDraft,reviewDecision,statusCheckRollup) || return 1
	fi

	printf '%s' "$pr_json" | jq -e '
		def up(v): (v // "" | ascii_upcase);
		def passish: (up(.conclusion) == "SUCCESS" or up(.conclusion) == "NEUTRAL" or up(.conclusion) == "SKIPPED" or up(.state) == "SUCCESS");
		(.isDraft != true)
		and ((.reviewDecision // "") != "CHANGES_REQUESTED")
		and ([.statusCheckRollup[]? | select(passish | not)] | length) == 0
	' >/dev/null
	return $?
}

# Recover an interactive auto-merge review-policy block after fresh gate checks.
# Args: pr_number repo merge_method merge_output expected_head_sha
#       [squash_subject] [merge_body_file]
# Returns 0 for an already-completed exact-head merge or an accepted admin write;
# returns 1 when ineligible or unsuccessful. Headless sessions cannot issue this
# fallback write, and live authority and readiness checks remain mandatory.
_merge_try_interactive_admin_auto_fallback() {
	local pr_number="$1"
	local repo="$2"
	local merge_method="$3"
	local merge_output="$4"
	local expected_head_sha="$5"
	local squash_subject="${6:-}"
	local merge_body_file="${7:-}"

	_merge_report_already_merged_at_head "$pr_number" "$repo" "$expected_head_sha" && return 0
	[[ "$pr_number" =~ ^[0-9]+$ && -n "$repo" ]] || return 1
	! _merge_is_headless_session || return 1
	_merge_output_is_review_policy_block "$merge_output" || return 1
	_merge_pr_ready_for_interactive_admin_bypass "$pr_number" "$repo" || return 1

	#aidevops:trust-boundary -- interactive admin fallback refreshes every mutable
	# authority input immediately before bypassing review-count protection.
	_merge_revalidate_transport_authority "$pr_number" "$repo" "$expected_head_sha" || return 2
	print_info "Auto-merge is blocked only by review-required branch policy/self-approval; interactive maintainer session is using --admin merge after gates passed."
	local subject_flags=()
	[[ -n "$squash_subject" ]] && subject_flags+=("$FULL_LOOP_MERGE_SUBJECT_FLAG" "$squash_subject")
	[[ -n "$merge_body_file" ]] && subject_flags+=("$FULL_LOOP_MERGE_BODY_FILE_FLAG" "$merge_body_file")
	local admin_rc=0 admin_output=""
	_MERGE_WRITE_OUTPUT=""
	_merge_run_bounded_write "$pr_number" "$repo" "$expected_head_sha" \
		gh pr merge "$pr_number" --repo "$repo" "$merge_method" --admin --match-head-commit "$expected_head_sha" ${subject_flags[@]+"${subject_flags[@]}"} || admin_rc=$?
	admin_output="$_MERGE_WRITE_OUTPUT"
	if [[ "$admin_rc" -eq 0 ]]; then
		[[ -n "$admin_output" ]] && printf '%s\n' "$admin_output"
		print_success "PR #${pr_number} merged with interactive --admin fallback"
		_signal_admin_merge_fallback "$pr_number" "$repo" "$merge_method" "$merge_output"
		return 0
	fi

	_merge_report_admin_fallback_failure "$pr_number" "$admin_output"
	return 2
}

# GH#34466: succeed only when every closing reference names its repository.
_merge_closing_refs_have_repository() {
	local pr_json="$1"
	printf '%s' "$pr_json" | jq -e '
		all(.closingIssuesReferences[]?;
			[.repository.owner.login, .repository.name] | all(. != null))' >/dev/null 2>&1
	return $?
}

_merge_linked_issue_numbers() {
	local pr_number="$1"
	local repo="$2"
	local pr_json="${3:-}"
	local authoritative_only="${4:-}"
	local issue_numbers=""

	if [[ -z "$pr_json" ]]; then
		pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" \
			--json closingIssuesReferences,body) || return 1
	fi

	# GH#34466: a closing reference carries its own repository. Only references
	# in this PR's repository are same-repo issue numbers; a reference with no
	# repository data cannot be bound to a target, so fail closed.
	_merge_closing_refs_have_repository "$pr_json" || return 1
	issue_numbers=$(printf '%s' "$pr_json" | jq -r --arg repo "$repo" '
		.closingIssuesReferences[]?
		| select(((.repository.owner.login + "/" + .repository.name) | ascii_downcase) == ($repo | ascii_downcase))
		| .number // empty') || return 1
	if printf '%s' "$pr_json" | jq -e '(.closingIssuesReferences | length) > 0' >/dev/null 2>&1; then
		printf '%s\n' "$issue_numbers" | grep -E '^[0-9]+$' | sort -u || true
		return 0
	fi

	# Title repair must not trust body text (fenced examples, quoted prose).
	if [[ "$authoritative_only" == "authoritative" ]]; then
		return 0
	fi

	if [[ -z "$issue_numbers" ]]; then
		issue_numbers=$(printf '%s' "$pr_json" | jq -r '.body // ""' |
			grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?)\s+#[0-9]+' |
			grep -oE '[0-9]+' || true)
	fi

	printf '%s\n' "$issue_numbers" | grep -E '^[0-9]+$' | sort -u || true
	return 0
}

# GH#34466: closing references that live in another repository, as owner/name#N.
# Same fail-closed repository binding as _merge_linked_issue_numbers.
_merge_linked_cross_repo_references() {
	local pr_number="$1"
	local repo="$2"
	local pr_json="${3:-}"

	if [[ -z "$pr_json" ]]; then
		pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" \
			--json closingIssuesReferences) || return 1
	fi
	_merge_closing_refs_have_repository "$pr_json" || return 1
	printf '%s' "$pr_json" | jq -r --arg repo "$repo" '
		.closingIssuesReferences[]?
		| (.repository.owner.login + "/" + .repository.name) as $slug
		| select(($slug | ascii_downcase) != ($repo | ascii_downcase))
		| "\($slug)#\(.number)"' | sort -u || true
	return 0
}

# Return every repository-bound issue that GitHub confirms this merged PR
# closed. A truncated, internally inconsistent, or not-yet-closed connection is
# ambiguous and fails closed so callers perform no partial reconciliation.
_merge_confirmed_closing_issue_numbers() {
	local pr_number="$1"
	local repo="$2"
	local owner="${repo%%/*}"
	local name="${repo#*/}"
	local result=""
	[[ "$repo" == */* && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	# shellcheck disable=SC2016
	result=$(_flm_gh_read gh api graphql -f query='
query($owner:String!,$name:String!,$number:Int!) {
  repository(owner:$owner,name:$name) {
    nameWithOwner
    pullRequest(number:$number) {
      state merged
      closingIssuesReferences(first:100) {
        totalCount pageInfo { hasNextPage }
        nodes { number state repository { nameWithOwner } }
      }
    }
  }
}' -F owner="$owner" -F name="$name" -F number="$pr_number") || return 1
	printf '%s' "$result" | jq -e --arg repo "$repo" '
      .data.repository as $r
      | $r.pullRequest.closingIssuesReferences as $refs
      | $r.nameWithOwner == $repo
        and $r.pullRequest.state == "MERGED" and $r.pullRequest.merged == true
        and (($refs.totalCount | type) == "number" and $refs.totalCount <= 100)
        and $refs.pageInfo.hasNextPage == false
        and (($refs.nodes | length) == $refs.totalCount)
        and all($refs.nodes[]; .repository.nameWithOwner == $repo and .state == "CLOSED")' >/dev/null 2>&1 || return 1
	printf '%s' "$result" | jq -r '.data.repository.pullRequest.closingIssuesReferences.nodes[]?.number' 2>/dev/null || return 1
	return 0
}

_merge_reconcile_closing_issues() {
	local pr_number="$1"
	local repo="$2"
	local max_attempts="${FULL_LOOP_CLOSING_RECONCILE_ATTEMPTS:-4}"
	local retry_delay="${FULL_LOOP_CLOSING_RECONCILE_DELAY_SECONDS:-2}"
	local attempt=1 closing_issues="" closing_issue=""
	[[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=4
	[[ "$retry_delay" =~ ^[0-9]+$ ]] || retry_delay=2

	while [[ "$attempt" -le "$max_attempts" ]]; do
		if closing_issues=$(_merge_confirmed_closing_issue_numbers "$pr_number" "$repo"); then
			while IFS= read -r closing_issue; do
				[[ "$closing_issue" =~ ^[0-9]+$ ]] || continue
				reconcile_dependants_after_verified_closure "$repo" "$closing_issue" || true
			done <<<"$closing_issues"
			print_info "CLOSING_ISSUE_RECONCILIATION=converged pr=${pr_number} attempts=${attempt} references=$(printf '%s\n' "$closing_issues" | grep -cE '^[0-9]+$' || true)"
			return 0
		fi
		print_warning "CLOSING_ISSUE_RECONCILIATION=pending pr=${pr_number} attempt=${attempt}/${max_attempts}"
		[[ "$attempt" -lt "$max_attempts" && "$retry_delay" -gt 0 ]] && sleep "$retry_delay"
		attempt=$((attempt + 1))
	done
	print_warning "CLOSING_ISSUE_RECONCILIATION=deferred pr=${pr_number} attempts=${max_attempts}; periodic pulse reconciliation will recover stale blocked dependants"
	return 1
}

# Fail closed unless the exact current PR head can be merged prospectively into
# the live base-branch tip without introducing duplicate TODO task IDs or issue
# mappings. The PR's recorded base.sha can lag the tip (GH#38703) and is kept
# for diagnostics only.
_merge_guard_prospective_todo() (
	local pr_number="$1"
	local repo="$2"
	local refs=""
	local base_ref=""
	local base_sha=""
	local recorded_base_sha=""
	local head_sha=""
	local target_repo=""
	local normalized_repo=""
	local normalized_target_repo=""
	local merge_tree_output=""
	local merge_tree_sha=""
	local temp_root=""
	local temp_dir=""
	local object_repo=""
	local remote_url=""
	local real_git="${AIDEVOPS_REAL_GIT_BIN:-aidevops-native-git-not-found}"
	local report=""
	local report_rc="0"

	refs=$(_merge_fetch_pr_refs_rest "$pr_number" "$repo") || {
		print_error "Merge blocked: unable to pin fresh PR base/head evidence for prospective TODO validation"
		return 1
	}
	IFS=$'\t' read -r base_ref recorded_base_sha head_sha target_repo remote_url <<<"$refs"
	if [[ -z "$base_ref" || -z "$recorded_base_sha" || -z "$head_sha" || -z "$target_repo" || -z "$remote_url" ]]; then
		print_error "Merge blocked: incomplete PR base/head evidence for prospective TODO validation"
		return 1
	fi
	normalized_repo=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')
	normalized_target_repo=$(printf '%s' "$target_repo" | tr '[:upper:]' '[:lower:]')
	if [[ "$normalized_repo" != "$normalized_target_repo" ]]; then
		print_error "Merge blocked: prospective TODO repository evidence does not match the explicit target"
		return 1
	fi
	if ! _merge_validate_target_remote_url "$target_repo" "$remote_url"; then
		print_error "Merge blocked: prospective TODO remote URL does not match the explicit target"
		return 1
	fi
	if [[ -n "${FULL_LOOP_VERIFIED_PR_HEAD_SHA:-}" && "$head_sha" != "$FULL_LOOP_VERIFIED_PR_HEAD_SHA" ]]; then
		print_error "Merge blocked: PR head changed before prospective TODO validation"
		return 1
	fi
	# GH#38703: validate against the commit the merge will land on, not the
	# base recorded on the PR, so rows the base gained later are visible.
	base_sha=$(_merge_fetch_base_tip_rest "$target_repo" "$base_ref") || {
		print_error "Merge blocked: unable to resolve the current ${base_ref} tip for prospective TODO validation"
		return 1
	}
	if [[ "$base_sha" != "$recorded_base_sha" ]]; then
		print_info "PR #${pr_number} recorded base ${recorded_base_sha} differs from current ${base_ref} tip ${base_sha}; validating against the tip" >&2
	fi
	if [[ -n "${AIDEVOPS_TEMP_DIR:-}" ]]; then
		temp_root="$AIDEVOPS_TEMP_DIR"
	elif [[ -n "${HOME:-}" ]]; then
		temp_root="${HOME}/.aidevops/.agent-workspace/tmp"
	else
		print_error "Merge blocked: no approved temporary root is available"
		return 1
	fi
	[[ -x "$real_git" ]] || {
		print_error "Merge blocked: native Git executable is unavailable"
		return 1
	}
	local git_version_output=""
	local git_version=""
	local git_major=""
	local git_minor=""
	git_version_output=$("$real_git" --version 2>/dev/null) || git_version_output=""
	if [[ "$git_version_output" =~ ^git\ version\ ([0-9]+)\.([0-9]+)(\.[0-9]+)?([[:space:]]|$) ]]; then
		git_version="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
		git_major="${BASH_REMATCH[1]}"
		git_minor="${BASH_REMATCH[2]}"
	else
		git_version="unknown (unparseable version: ${git_version_output:-no output})"
	fi
	# merge-tree --write-tree needs Git 2.38; fetch --stdin needs 2.29. Lazy
	# fetch is prevented by store configuration, not by Git version (GH#33752).
	if [[ -z "$git_major" ]] || ((git_major < 2 || (git_major == 2 && git_minor < 38))); then
		print_error "Merge blocked: native Git ${git_version} at ${real_git} is too old (Git 2.38+ required for prospective TODO validation: git merge-tree --write-tree); set AIDEVOPS_REAL_GIT_BIN to a newer Git"
		return 1
	fi
	mkdir -p "$temp_root" || {
		print_error "Merge blocked: unable to prepare approved temporary root"
		return 1
	}
	temp_dir=$(mktemp -d "${temp_root%/}/aidevops-prospective-todo.XXXXXX") || {
		print_error "Merge blocked: unable to create isolated prospective Git context"
		return 1
	}
	# Signals must terminate after cleanup; a handler that returns would resume
	# the guard after a cancellation (GH#33514).
	trap 'rm -rf "$temp_dir"' EXIT
	trap 'rm -rf "$temp_dir"; exit 129' HUP
	trap 'rm -rf "$temp_dir"; exit 130' INT
	trap 'rm -rf "$temp_dir"; exit 143' TERM
	object_repo=$(_merge_create_prospective_object_context "$temp_dir" "$real_git") || {
		print_error "Merge blocked: unable to initialize isolated prospective Git context"
		return 1
	}
	_merge_fetch_pinned_commit_objects "$pr_number" "$base_ref" "$base_sha" "$head_sha" \
		"$object_repo" "$remote_url" "$real_git" || {
		print_error "Merge blocked: unable to materialize pinned PR commits for prospective TODO validation"
		return 1
	}

	if ! merge_tree_output=$(_merge_run_config_isolated_git "$real_git" "$temp_dir" \
		-C "$object_repo" -c core.attributesFile=/dev/null \
		merge-tree --write-tree "$base_sha" "$head_sha" 2>&1); then
		print_error "Merge blocked: prospective merge-tree evidence is indeterminate"
		printf '%s\n' "$merge_tree_output" >&2
		return 1
	fi
	merge_tree_sha=$(printf '%s\n' "$merge_tree_output" | sed -n '1p')
	if ! [[ "$merge_tree_sha" =~ ^[0-9a-fA-F]{40,64}$ ]] ||
		! _merge_run_config_isolated_git "$real_git" "$temp_dir" -C "$object_repo" \
			cat-file -e "${merge_tree_sha}^{tree}" 2>/dev/null; then
		print_error "Merge blocked: prospective merge-tree did not produce a verifiable tree"
		return 1
	fi

	# Repositories without TODO.md have no task mapping surface to validate.
	if ! _merge_run_config_isolated_git "$real_git" "$temp_dir" -C "$object_repo" \
		cat-file -e "${merge_tree_sha}:TODO.md" 2>/dev/null; then
		return 0
	fi
	if ! _merge_run_config_isolated_git "$real_git" "$temp_dir" -C "$object_repo" \
		show "${merge_tree_sha}:TODO.md" >"${temp_dir}/merged"; then
		print_error "Merge blocked: unable to read prospective TODO evidence"
		return 1
	fi
	if _merge_run_config_isolated_git "$real_git" "$temp_dir" -C "$object_repo" \
		cat-file -e "${base_sha}:TODO.md" 2>/dev/null; then
		if ! _merge_run_config_isolated_git "$real_git" "$temp_dir" -C "$object_repo" \
			show "${base_sha}:TODO.md" >"${temp_dir}/base"; then
			print_error "Merge blocked: unable to read base TODO evidence"
			return 1
		fi
	else
		: >"${temp_dir}/base"
	fi
	report=$(todo_duplicate_report "${temp_dir}/merged" "${temp_dir}/base" 2>&1) || report_rc=$?
	if [[ "$report_rc" -eq 0 ]]; then
		return 0
	fi
	if [[ "$report_rc" -eq 1 ]]; then
		print_error "Merge blocked: prospective merge introduces duplicate TODO mappings"
		printf '%s\n' "$report" >&2
		return 1
	fi
	print_error "Merge blocked: prospective TODO duplicate evidence is indeterminate (resolver exit ${report_rc})"
	[[ -n "$report" ]] && printf '%s\n' "$report" >&2
	return 1
)

# Standalone entry point so Pulse's deterministic merge runs the same guard in
# an isolated process (GH#38703). Optional EXPECTED_HEAD pins the reviewed head.
# Usage: full-loop-helper.sh prospective-todo-guard <PR> <owner/repo> [EXPECTED_HEAD]
# Returns: 0 = no duplicate TODO mappings, 1 = blocked or indeterminate
cmd_prospective_todo_guard() {
	local pr_number="${1:-}"
	local repo="${2:-}"
	local expected_head="${3:-}"
	if [[ ! "$pr_number" =~ ^[1-9][0-9]*$ || ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		print_error "Usage: full-loop-helper.sh prospective-todo-guard <PR> <owner/repo> [EXPECTED_HEAD]"
		return 1
	fi
	if [[ -n "$expected_head" ]] && ! _merge_is_pinned_object_id "$expected_head"; then
		print_error "Merge blocked: expected head must be a full commit SHA"
		return 1
	fi
	FULL_LOOP_VERIFIED_PR_HEAD_SHA="$expected_head" _merge_guard_prospective_todo "$pr_number" "$repo" || return 1
	return 0
}

# Resolve one authoritative Conventional Commit type from the reviewed PR's
# commit metadata. Every commit must be conventional and use the same type;
# mixed, WIP, or otherwise ambiguous histories deliberately produce no type.
_merge_resolve_conventional_type_from_commits() {
	local pr_json="$1"
	printf '%s\n' "$pr_json" | jq -r '
		[.commits[]?.messageHeadline // empty] as $headlines
		| [$headlines[]
			| try capture("^(?<type>feat|fix|docs|refactor|perf|test|chore|style|build|ci|security)(\\([^()[:cntrl:]]+\\))?!?:[[:space:]]+[^[:space:]]").type catch empty
		] as $types
		| ($types | unique) as $unique
		| if ($headlines | length) > 0
			and ($types | length) == ($headlines | length)
			and ($unique | length) == 1
		then $unique[0]
		else empty
		end
	'
	return 0
}

# Preserve an audit entry in the canonical summary before repairing a legacy
# prefix. Never overwrite a foreign comment or fabricate verification evidence.
_merge_record_subject_repair() {
	local pr_number="$1" repo="$2" issue="$3"
	local login="" comments="" summary="" comment_id="" body_file="" rc=0
	local note="Title repair: replaced an invalid task prefix with GH#${issue}:; description unchanged."
	login=$(_flm_gh_read gh api user --jq .login) || return 1
	comments=$(_flm_gh_read gh api "repos/${repo}/issues/${pr_number}/comments?per_page=100" --paginate --slurp) || return 1
	# A previous runner may own the canonical comment, or a raw-created legacy
	# PR may have none. Do not make either case another permanent title stall.
	if jq -e --arg login "$login" --arg note "$note" '
		any(.[][]; .user.login == $login and (.body | contains($note)))' <<<"$comments" >/dev/null; then
		return 0
	fi
	summary=$(jq -r --arg login "$login" '
		[.[][] | select(.user.login == $login and (.body | contains("<!-- MERGE_SUMMARY -->")))]
		| if length == 1 then .[0] else empty end' <<<"$comments") || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/subject-repair.XXXXXXXX") || return 1
	if [[ -n "$summary" ]]; then
		comment_id=$(jq -er '.id' <<<"$summary") || rc=1
		jq -r --arg note "$note" '.body + "\n\n" + $note' <<<"$summary" >"$body_file" || rc=1
		if [[ "$rc" -eq 0 ]]; then
			bash "${SCRIPT_DIR}/gh-write-helper.sh" pr comment-edit "$comment_id" --repo "$repo" \
				--target "$pr_number" --body-file "$body_file" >/dev/null || rc=1
		fi
	else
		printf '### Merge summary: title repair\n\n%s\n\nNo implementation or verification evidence is changed; all merge gates are rechecked.\n' "$note" >"$body_file"
		gh_pr_comment "$pr_number" --repo "$repo" --body-file "$body_file" >/dev/null || rc=1
	fi
	rm -f "$body_file"
	return "$rc"
}

# Resolve the reviewed PR title used as the explicit squash-commit subject.
# Accepted forms match this repository's PR/commit history: a task-prefixed
# title (tNNN:/GH#NNN:) or a Conventional Commit type with optional scope and
# breaking marker. A task-prefixed prose title inherits a category only when
# every reviewed PR commit carries the same authoritative conventional type.
# Legacy invented prefixes may be repaired with a single linked local issue;
# all other invalid titles fail before any merge mutation.
_merge_resolve_squash_subject() {
	local pr_number="$1"
	local repo="$2"
	local pr_json=""
	local subject=""
	local task_body=""
	local conventional_type=""
	local commit_pages=""
	local linked_issue="" repaired_subject=""
	local conventional_ere='^(feat|fix|docs|refactor|perf|test|chore|style|build|ci|security|plan)(\([^()[:cntrl:]]+\))?!?:[[:space:]]+[^[:space:]].*$'
	local task_ere='^(t[0-9]+|GH#[0-9]+):[[:space:]]+[^[:space:]].*$'

	# GraphQL commit nodes can require Git database authority beyond PR read
	# access. Use the same repo-routed PR surface as the exact-head guard below,
	# without switching credentials or retrying a denied GraphQL read.
	pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json title) || {
		print_error "Could not retrieve PR #${pr_number} title and commit metadata for squash-subject validation"
		return 1
	}
	subject=$(printf '%s\n' "$pr_json" | jq -r '.title // empty') || return 1
	if ! _full_loop_valid_squash_subject "$subject"; then
		linked_issue=$(_merge_linked_issue_numbers "$pr_number" "$repo" "" authoritative) || return 1
		if ! repaired_subject=$(_full_loop_normalize_subject "$subject" "$linked_issue"); then
			print_error "PR #${pr_number} title is not a valid squash subject; refusing merge"
			print_error "Use GH#<linked issue>: or a conventional title before retrying."
			return 1
		fi
		_merge_record_subject_repair "$pr_number" "$repo" "$linked_issue" || return 1
		gh_pr_edit_safe "$pr_number" --repo "$repo" --title "$repaired_subject" >/dev/null || return 1
		print_info "Repaired PR #${pr_number} task prefix to GH#${linked_issue}:" >&2
		# Title metadata may be approval-bound. A repair is not authority to
		# merge under the old approval or skip title-triggered CI/review gates.
		_merge_pre_merge_gate_with_admission_retry "$pr_number" "$repo" >&2 || return 1
		subject="$repaired_subject"
	fi
	commit_pages=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}/commits?per_page=100" \
		--paginate --slurp) || {
		print_error "Could not retrieve PR #${pr_number} commit metadata for squash-subject validation"
		return 1
	}
	# Incomplete/malformed evidence must not silently become an untyped history.
	# Commit messages can exceed argv limits; keep the unbounded pages on stdin.
	pr_json=$(jq -e --arg title "$subject" '
		def is_array: [arrays] | length == 1;
		def is_string: type == "string";
		. as $pages
		| if ($pages | is_array | not) or ($pages | length) == 0
			or any($pages[]; is_array | not) then
			error("invalid PR commit pages")
		else [$pages[][]] as $commits
			| if ($commits | length) == 0 or any($commits[];
				(.sha | is_string | not) or (.sha | length) == 0
				or (.commit.message | is_string | not)) then
				error("invalid PR commit metadata")
			else {title: $title, commits: [$commits[] |
				{messageHeadline: (.commit.message | split("\n")[0])}]}
			end
		end' <<<"$commit_pages") || {
		print_error "Invalid PR #${pr_number} commit metadata for squash-subject validation"
		return 1
	}
	if [[ "$subject" =~ $task_ere ]]; then
		task_body="${subject#*: }"
		if [[ ! "$task_body" =~ $conventional_ere ]]; then
			conventional_type=$(_merge_resolve_conventional_type_from_commits "$pr_json")
			if [[ -n "$conventional_type" ]]; then
				subject="${subject%%:*}: ${conventional_type}: ${task_body}"
				task_body="${conventional_type}: ${task_body}"
			fi
		fi
	fi
	if ! _full_loop_valid_squash_subject "$subject"; then
		print_error "PR #${pr_number} title is not a valid squash subject; refusing merge"
		print_error "Use a task-prefixed or conventional title before retrying."
		return 1
	fi
	# Match GitHub's default squash subject: the `(#PR)` suffix is the verified
	# hint release snapshots use when GitHub drops the commit-to-PR association.
	[[ "$subject" == *"(#${pr_number})" ]] || subject+=" (#${pr_number})"

	printf '%s\n' "$subject"
	return 0
}

_merge_resolve_subject_for_method() {
	local pr_number="$1"
	local repo="$2"
	local merge_method="$3"
	[[ "$merge_method" == "--squash" ]] || return 0
	_merge_resolve_squash_subject "$pr_number" "$repo"
	return $?
}

_merge_describe_flags() {
	local merge_method="$1"
	local has_admin="$2"
	local has_auto="$3"
	local squash_subject="$4"
	local merge_body_file="$5"
	local merge_desc="$merge_method"
	[[ "$has_admin" -eq 1 ]] && merge_desc+=" --admin"
	[[ "$has_auto" -eq 1 ]] && merge_desc+=" --auto"
	[[ -n "$squash_subject" ]] && merge_desc+=" ${FULL_LOOP_MERGE_SUBJECT_FLAG} <validated>"
	[[ -n "$merge_body_file" ]] && merge_desc+=" ${FULL_LOOP_MERGE_BODY_FILE_FLAG} <validated>"
	printf '%s\n' "$merge_desc"
	return 0
}

_merge_snapshot_body_file() {
	local source_file="$1"
	local temp_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local snapshot_file=""
	[[ -f "$source_file" && -r "$source_file" ]] || {
		print_error "Merge body file changed or became unreadable before transport"
		return 1
	}
	(umask 077 && mkdir -p "$temp_dir") || return 1
	snapshot_file=$(umask 077 && mktemp "${temp_dir%/}/full-loop-merge-body.XXXXXX") || return 1
	if ! cp -- "$source_file" "$snapshot_file"; then
		rm -f "$snapshot_file"
		return 1
	fi
	printf '%s\n' "$snapshot_file"
	return 0
}

_merge_remove_body_snapshot() {
	local snapshot_file="$1"
	[[ -z "$snapshot_file" ]] || rm -f "$snapshot_file"
	return 0
}

# Release provenance later reads merge commit trailers with `git
# interpret-trailers --parse`. Reject aggregation content whose raw trailers
# would be hidden by a non-terminal signature divider before it reaches any
# merge transport.
_merge_validate_release_aggregation_content() {
	local content="$1"
	local expected_pr="${2:-}"
	local raw_aggregator=""
	local raw_aggregates=""
	local parsed_trailers=""
	local parsed_aggregator=""
	local parsed_aggregates=""

	raw_aggregator=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$content") || return 1
	raw_aggregates=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$content") || return 1
	[[ -n "$raw_aggregator" || -n "$raw_aggregates" ]] || return 0

	parsed_trailers=$(git interpret-trailers --parse <<<"$content") || return 1
	parsed_aggregator=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$parsed_trailers") || return 1
	parsed_aggregates=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$parsed_trailers") || return 1
	if ! awk '
		/^[0-9]+@[0-9a-f]{40}$/ {
			if (seen[$0]++) exit 2
			next
		}
		{ exit 2 }
	' <<<"$raw_aggregates"; then
		print_error "Release-aggregation source trailers must be unique immutable PR@MERGE_SHA entries."
		return 1
	fi
	if [[ "$raw_aggregator" != "$parsed_aggregator" || "$raw_aggregates" != "$parsed_aggregates" ||
		! "$parsed_aggregator" =~ ^[0-9]+$ || -z "$parsed_aggregates" ||
		(-n "$expected_pr" && "$parsed_aggregator" != "$expected_pr") ]]; then
		print_error "Release-aggregation trailers must be a terminal parseable block; place any signature footer and --- before the Aidevops-Release trailers."
		return 1
	fi
	return 0
}

_merge_validate_release_aggregation_body() {
	local body_file="$1"
	local expected_pr="${2:-}"
	local content=""
	content=$(<"$body_file") || return 1
	_merge_validate_release_aggregation_content "$content" "$expected_pr"
	return $?
}

_merge_release_aggregation_manifest() {
	local content="$1"
	awk '/^Aidevops-Release-Aggregator-PR: |^Aidevops-Release-Aggregates: / { print }' <<<"$content"
	return 0
}

# Bind an aggregation merge body to the immutable manifest on the exact PR
# head verified by the pre-merge gate. Select that SHA from the PR commit read
# surface: Git database reads require Contents authority that a PR reader need
# not have. Keep the same repo-routed identity, with no credential fallback.
_merge_validate_verified_head_aggregation_binding() {
	local pr_number="$1"
	local repo="$2"
	local verified_head_sha="$3"
	local merge_body_file="${4:-}"
	local commit_pages=""
	local head_message=""
	local head_manifest=""
	local body_content=""
	local body_manifest=""

	commit_pages=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}/commits?per_page=100" \
		--paginate --slurp) || {
		print_error "Merge blocked: unable to inspect the exact verified PR head commit for a release-aggregation manifest; refresh remote evidence and retry."
		return 1
	}
	# A moved PR, truncated list, ambiguous match or malformed response is not
	# evidence of an absent manifest. Never substitute the latest commit/message.
	head_message=$(jq -er --arg sha "$verified_head_sha" '
		if type != "array" or any(.[]; type != "array") then
			error("invalid PR commit pages")
		else
			[.[][] | select(.sha == $sha)] |
			if length == 1 and (.[0].commit.message | type) == "string" then
				.[0].commit.message
			else error("missing or ambiguous verified PR head message") end
		end' <<<"$commit_pages") || {
		print_error "Merge blocked: PR commit evidence does not identify one exact verified head message; refresh remote evidence and retry."
		return 1
	}
	head_manifest=$(_merge_release_aggregation_manifest "$head_message") || return 1
	[[ -n "$head_manifest" ]] || return 0

	if ! _merge_validate_release_aggregation_content "$head_message" "$pr_number"; then
		print_error "Merge blocked: the exact verified PR head contains an invalid release-aggregation manifest; repair the head manifest and refresh review evidence."
		return 1
	fi
	if [[ -z "$merge_body_file" ]]; then
		print_error "Merge blocked: the exact verified PR head contains a release-aggregation manifest, but no --body-file was supplied; provide the identical terminal manifest and retry."
		return 1
	fi
	body_content=$(<"$merge_body_file") || {
		print_error "Merge blocked: the immutable merge body snapshot became unreadable before manifest binding."
		return 1
	}
	body_manifest=$(_merge_release_aggregation_manifest "$body_content") || return 1
	if [[ "$head_manifest" != "$body_manifest" ]]; then
		print_error "Merge blocked: the exact verified PR head and squash merge body release-aggregation manifests differ; regenerate --body-file from the verified head manifest and retry."
		return 1
	fi
	return 0
}

_merge_prepare_verified_head_aggregation_body() {
	local pr_number="$1"
	local repo="$2"
	local source_body_file="${3:-}"
	local binding_head_sha=""
	FULL_LOOP_MERGE_PREPARED_BODY_FILE=""
	FULL_LOOP_MERGE_BODY_SNAPSHOT=""

	if [[ -n "$source_body_file" ]]; then
		FULL_LOOP_MERGE_BODY_SNAPSHOT=$(_merge_snapshot_body_file "$source_body_file") || return 1
		FULL_LOOP_MERGE_PREPARED_BODY_FILE="$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		if ! _merge_validate_release_aggregation_body "$FULL_LOOP_MERGE_PREPARED_BODY_FILE" "$pr_number"; then
			_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
			return 1
		fi
	fi
	if [[ -z "${FULL_LOOP_VERIFIED_PR_HEAD_SHA:-}" && -z "$FULL_LOOP_MERGE_PREPARED_BODY_FILE" ]]; then
		return 0
	fi
	binding_head_sha=$(_merge_resolve_match_head "$pr_number" "$repo") || {
		_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		print_error "Merge blocked: cannot bind the merge body to an exact remotely verified PR head."
		return 1
	}
	if ! _merge_validate_verified_head_aggregation_binding \
		"$pr_number" "$repo" "$binding_head_sha" "$FULL_LOOP_MERGE_PREPARED_BODY_FILE"; then
		_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		return 1
	fi
	return 0
}

# Re-read required-check state immediately before an implicit admin fallback.
# An empty PR rollup is not proof that the base branch has no required contexts.
_merge_admin_fallback_required_checks_clear() {
	local pr_number="$1"
	local repo="$2"
	local checks_rc=0
	AIDEVOPS_ACTIONS_NATIVE_CHECKS_ONLY=1 _merge_with_admission_retry "${SCRIPT_DIR}/gh-checks-wait-helper.sh" wait "$pr_number" --repo "$repo" --timeout 0 --initial-interval 1 --max-interval 1 || checks_rc=$?
	case "$checks_rc" in
	0) return 0 ;;
	8)
		print_error "LIFECYCLE_STATE=CHECKS_PENDING required checks are not terminal on the verified PR head; refusing admin fallback"
		return 8
		;;
	*)
		print_error "Could not re-verify required checks before admin fallback; refusing admin fallback"
		return 1
		;;
	esac
}

# Generic "base branch policy prohibits the merge" text carries no review
# evidence. Confirm from live state: the PR still needs review and the base
# branch protection requires at least one approving review.
_merge_pr_api_path() {
	local repo="$1" pr_number="$2"
	printf 'repos/%s/pulls/%s\n' "$repo" "$pr_number"
	return 0
}

_merge_generic_block_is_review_only() {
	local pr_number="$1" repo="$2"
	local decision="" base_branch="" review_count=""
	decision=$(_merge_with_admission_retry gh pr view "$pr_number" --repo "$repo" --json reviewDecision --jq '.reviewDecision // ""') || return 1
	[[ "$decision" == "REVIEW_REQUIRED" ]] || return 1
	base_branch=$(_merge_with_admission_retry gh api "$(_merge_pr_api_path "$repo" "$pr_number")" --jq '.base.ref // empty') || return 1
	[[ -n "$base_branch" ]] || return 1
	review_count=$(_merge_with_admission_retry gh api "repos/${repo}/branches/${base_branch}/protection/required_pull_request_reviews" --jq '.required_approving_review_count // 0') || return 1
	[[ "$review_count" =~ ^[0-9]+$ && "$review_count" -ge 1 ]] || return 1
	return 0
}

# Only a review block after a fresh required-check read permits an implicit
# admin retry. A generic branch-policy error needs live review evidence.
_merge_try_review_only_admin_fallback() {
	local pr_number="$1" repo="$2" merge_method="$3" match_head_sha="$4"
	local squash_subject="$5" merge_body_file="$6" merge_output="$7"
	local review_block=0
	_merge_report_already_merged_at_head "$pr_number" "$repo" "$match_head_sha" && return 0
	if grep -qE 'At least [0-9]+ approving review' <<<"$merge_output"; then
		review_block=1
	elif grep -qE 'base branch policy prohibits' <<<"$merge_output" &&
		_merge_generic_block_is_review_only "$pr_number" "$repo"; then
		review_block=1
	fi
	if [[ "$review_block" -ne 1 ]]; then
		# Still re-read required checks so pending/missing contexts report
		# their lifecycle state before the generic refusal.
		_merge_admin_fallback_required_checks_clear "$pr_number" "$repo" || return $?
		print_error "Merge remains blocked by branch policy; refusing admin fallback without a review-only block"
		return 1
	fi
	_merge_admin_fallback_required_checks_clear "$pr_number" "$repo" || return $?
	_merge_revalidate_transport_authority "$pr_number" "$repo" "$match_head_sha" || return 1
	print_info "Review count blocked plain merge; retrying with --admin (workers share the maintainer's gh auth per GH#18538)..."
	local subject_flags=() admin_rc=0 admin_output=""
	[[ -n "$squash_subject" ]] && subject_flags+=("$FULL_LOOP_MERGE_SUBJECT_FLAG" "$squash_subject")
	[[ -n "$merge_body_file" ]] && subject_flags+=("$FULL_LOOP_MERGE_BODY_FILE_FLAG" "$merge_body_file")
	_MERGE_WRITE_OUTPUT=""
	_merge_run_bounded_write "$pr_number" "$repo" "$match_head_sha" \
		gh pr merge "$pr_number" --repo "$repo" "$merge_method" --admin --match-head-commit "$match_head_sha" ${subject_flags[@]+"${subject_flags[@]}"} || admin_rc=$?
	admin_output="$_MERGE_WRITE_OUTPUT"
	if [[ "$admin_rc" -eq 0 ]]; then
		[[ -n "$admin_output" ]] && printf '%s\n' "$admin_output"
		print_success "PR #${pr_number} merged with --admin fallback"
		_signal_admin_merge_fallback "$pr_number" "$repo" "$merge_method" "$merge_output"
		return 0
	fi
	_merge_report_admin_fallback_failure "$pr_number" "$admin_output"
	return 1
}

_merge_check_admin_capability() {
	local pr_number="$1" repo="$2" has_admin="$3"
	if [[ "$has_admin" -eq 1 ]]; then
		# shellcheck source=repo-actions-capability-lib.sh
		source "${BASH_SOURCE[0]%/*}/repo-actions-capability-lib.sh"
		#aidevops:trust-boundary -- local evidence never authorizes an explicit
		# admin bypass of unavailable native required checks.
		if repo_actions_unavailable "$repo"; then
			_merge_admin_fallback_required_checks_clear "$pr_number" "$repo" || return 1
		fi
	fi
	return 0
}

# _merge_execute — attempt `gh pr merge` with optional --admin fallback on branch-protection errors.
#
# GH#18538: branch protection that requires an approving review rejects plain
# `gh pr merge`. Workers share the owner's gh auth, so --admin works when the
# authed user has admin rights. We only fall back to --admin when the caller
# did not explicitly pass --admin or --auto (explicit intent is never overridden).
#
# GH#18731: --admin / --auto are explicit caller intents; when present, the
# error-retry path is skipped entirely.
#
# Bash 3.2 note: `"${arr[@]}"` raises "unbound variable" under set -u when the
# array is empty. The `${arr[@]+"${arr[@]}"}` form expands to zero words safely.
#
# Args: pr_number repo merge_method has_admin has_auto [merge_body_file]
# Returns: 0 = merged or queued, 1 = failed
_merge_execute() {
	local pr_number="$1" repo="$2" merge_method="$3"
	local has_admin="$4" has_auto="$5" squash_subject=""
	local merge_body_file="${6:-}"
	_merge_check_admin_capability "$pr_number" "$repo" "$has_admin" || return 1
	_merge_verify_rbg_override_approval "$pr_number" "$repo" || return 1
	[[ -z "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]] || _merge_verify_runtime_waiver_approval "$pr_number" "$repo" || return 1
	squash_subject=$(_merge_resolve_subject_for_method "$pr_number" "$repo" "$merge_method") || return 1
	local merge_flags=()
	[[ "$has_admin" -eq 1 ]] && merge_flags+=("--admin")
	[[ "$has_auto" -eq 1 ]] && merge_flags+=("--auto")
	[[ -n "$squash_subject" ]] && merge_flags+=("$FULL_LOOP_MERGE_SUBJECT_FLAG" "$squash_subject")
	[[ -n "$merge_body_file" ]] && merge_flags+=("$FULL_LOOP_MERGE_BODY_FILE_FLAG" "$merge_body_file")

	local merge_desc=""
	merge_desc=$(_merge_describe_flags "$merge_method" "$has_admin" "$has_auto" "$squash_subject" "$merge_body_file") || return 1
	print_info "Merging PR #${pr_number} in ${repo} (${merge_desc})..."

	local match_head_sha=""
	match_head_sha=$(_merge_resolve_match_head "$pr_number" "$repo") || {
		print_error "Cannot bind merge to a remotely verified PR head SHA"
		return 1
	}
	#aidevops:trust-boundary GH#17671/GH#28622 -- all merge modes pass the same
	# live external/fork and exact-head cryptographic authority check.
	local authority_rc=0
	_merge_revalidate_transport_authority "$pr_number" "$repo" "$match_head_sha" || authority_rc=$?
	if [[ "$authority_rc" -eq 3 ]]; then
		# GH#33567: auto-merge may have completed after readiness verification.
		_merge_report_already_merged_at_head "$pr_number" "$repo" "$match_head_sha" && return 0
		print_error "PR #${pr_number} is MERGED but not proven merged at verified head ${match_head_sha}; refusing"
		return 1
	fi
	[[ "$authority_rc" -eq 0 ]] || return 1
	merge_flags+=("--match-head-commit" "$match_head_sha")

	local _merge_out="" _merge_rc=0 _MERGE_WRITE_OUTPUT=""
	_merge_run_bounded_write "$pr_number" "$repo" "$match_head_sha" \
		gh pr merge "$pr_number" --repo "$repo" "$merge_method" ${merge_flags[@]+"${merge_flags[@]}"} || _merge_rc=$?
	_merge_out="$_MERGE_WRITE_OUTPUT"
	if [[ $_merge_rc -ne 0 ]] && gh_merge_remediate_stale_auth_cache "$_merge_out" "full-loop PR #${pr_number} in ${repo}" ""; then
		local _merge_retry_out="" _merge_original_out="$_merge_out"
		print_info "gh pr merge returned 401 while live gh auth succeeds; quarantined stale gh cache entries and retrying once..."
		_merge_revalidate_transport_authority "$pr_number" "$repo" "$match_head_sha" || return 1
		_MERGE_WRITE_OUTPUT=""
		_merge_rc=0
		_merge_run_bounded_write "$pr_number" "$repo" "$match_head_sha" \
			gh pr merge "$pr_number" --repo "$repo" "$merge_method" ${merge_flags[@]+"${merge_flags[@]}"} || _merge_rc=$?
		_merge_retry_out="$_MERGE_WRITE_OUTPUT"
		if [[ $_merge_rc -eq 0 ]]; then
			_merge_out="$_merge_retry_out"
		else
			_merge_out="${_merge_original_out}

[retry after stale gh cache remediation]
${_merge_retry_out}"
		fi
	fi

	if [[ $_merge_rc -ne 0 ]]; then
		printf '%s\n' "$_merge_out"
		# Only use REST fallback for GraphQL quota transport failures after the
		# caller reached the merge execution stage (cmd_merge runs review-bot-gate
		# first). Do not turn --auto into an immediate REST merge.
		if [[ $has_auto -eq 0 ]] && _merge_output_is_graphql_rate_limit "$_merge_out"; then
			_merge_rest_fallback "$pr_number" "$repo" "$merge_method" "$match_head_sha" "$squash_subject" "$merge_body_file" && return 0
			return 1
		elif [[ $has_auto -eq 0 ]] && _merge_output_is_transient_server_error "$_merge_out"; then
			_merge_recover_transient_server_error "$pr_number" "$repo" "$merge_method" "$match_head_sha" "$squash_subject" "$merge_body_file" || return 1
			return 0
		elif [[ $has_admin -eq 0 && $has_auto -eq 1 ]]; then
			local auto_admin_rc=0
			_merge_try_interactive_admin_auto_fallback "$pr_number" "$repo" "$merge_method" "$_merge_out" "$match_head_sha" "$squash_subject" "$merge_body_file" || auto_admin_rc=$?
			[[ "$auto_admin_rc" -eq 0 ]] && return 0
			[[ "$auto_admin_rc" -eq 2 ]] && return 1
			print_error "Merge failed for PR #${pr_number}"
			return 1
		# Only fall back to --admin when caller passed neither --admin nor --auto.
		elif [[ $has_admin -eq 0 && $has_auto -eq 0 ]] &&
			grep -qE 'At least [0-9]+ approving review' <<<"$_merge_out"; then
			_merge_try_review_only_admin_fallback "$pr_number" "$repo" "$merge_method" "$match_head_sha" "$squash_subject" "$merge_body_file" "$_merge_out" || return $?
			return 0
		elif [[ $has_admin -eq 0 && $has_auto -eq 0 ]] &&
			grep -qE 'base branch policy prohibits|Required status checks? (is|are) expected' <<<"$_merge_out"; then
			_merge_try_review_only_admin_fallback "$pr_number" "$repo" "$merge_method" "$match_head_sha" "$squash_subject" "$merge_body_file" "$_merge_out" || return $?
			return 0
		else
			print_error "Merge failed for PR #${pr_number}"
			return 1
		fi
	fi

	printf '%s\n' "$_merge_out"
	if [[ $has_auto -eq 1 ]]; then
		print_success "PR #${pr_number} queued for auto-merge"
	else
		print_success "PR #${pr_number} merged successfully"
	fi
	return 0
}

_merge_verify_completed_state() {
	local pr_number="$1"
	local repo="$2"
	local pr_json=""
	pr_json=$(_full_loop_read_fresh_merged_pr_json "$pr_number" "$repo") || return 1

	FULL_LOOP_MERGE_SHA=$(printf '%s' "$pr_json" | jq -r '.mergeCommit.oid')
	export FULL_LOOP_MERGE_SHA
	return 0
}

# --- Resource Unlocking ---

# _merge_unlock_resources — guarded linked-issue cleanup after worker self-merge.
#
# t1934 / GH#30180: auto-dispatch issue conversations stay locked across worker
# handoffs. Linked PR conversations are not worker-owned locks and must remain
# untouched so this cleanup cannot remove an independent safety lock.
#
# Args: pr_number repo
_merge_unlock_resources() {
	local pr_number="$1"
	local repo="$2"

	local _linked_issue=""
	_linked_issue=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body \
		--jq '.body' |
		grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?)\s+#[0-9]+' |
		grep -oE '[0-9]+' | sed -n '1p') || _linked_issue=""
	[[ -n "$_linked_issue" && "$_linked_issue" =~ ^[0-9]+$ ]] || return 0

	local labels=""
	if ! labels=$(_flm_gh_read gh api "repos/${repo}/issues/${_linked_issue}" --jq '[.labels[]? | .name] | join(",")'); then
		print_warning "Could not verify linked issue labels for #${_linked_issue}; retaining conversation lock"
		return 0
	fi
	# #aidevops:trust-boundary — never reopen a retryable auto-dispatch
	# instruction surface during merge cleanup.
	if [[ ",$labels," == *,auto-dispatch,* && ",$labels," != *,no-auto-dispatch,* ]]; then
		return 0
	fi
	gh issue unlock "$_linked_issue" --repo "$repo" >/dev/null 2>&1 || true

	return 0
}

# --- Stacked PR Retargeting ---

# _retarget_stacked_children_interactive — retarget open PRs stacked on the
# head branch of the PR that is about to be merged. GitHub auto-closes stacked
# children when their base branch disappears after the delete-on-merge step.
# This runs before every interactive merge (cmd_merge). The pulse equivalent
# is _retarget_stacked_children in pulse-merge.sh. (t2412 / GH#20005)
#
# Limitation: only direct children are retargeted; grandchildren are handled
# when their own parent merges and fires this function in turn.
#
# Args: pr_number repo
_retarget_stacked_children_interactive() {
	local pr_number="$1"
	local repo="$2"
	local parent_head_ref
	parent_head_ref=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json headRefName -q '.headRefName') || parent_head_ref=""
	if [[ -z "$parent_head_ref" ]]; then
		return 0
	fi

	local children
	children=$(_flm_gh_read gh pr list --repo "$repo" --base "$parent_head_ref" --state open --json number -q '.[].number') || children=""
	if [[ -z "$children" ]]; then
		return 0
	fi

	# GH#39167: children follow the parent into its own base, never `main`.
	local target_base=""
	target_base=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json baseRefName -q '.baseRefName') || target_base=""
	if [[ -z "$target_base" ]]; then
		print_warning "Cannot resolve PR #${pr_number} base; stacked children of '${parent_head_ref}' not retargeted (GH#39167)"
		return 0
	fi

	local child
	while IFS= read -r child; do
		[[ -z "$child" ]] && continue
		print_info "Retargeting stacked PR #${child} from '${parent_head_ref}' to '${target_base}' before merging PR #${pr_number} (t2412)"
		gh pr edit "$child" --repo "$repo" --base "$target_base" 2>&1 || true
	done <<<"$children"
	return 0
}

cmd_adopt_merged_receipt() {
	local pr_number="${1:-}"
	local repo=""
	local cleanup_target=""
	local cleanup_target_rc=0
	local release_status=""

	if [[ $# -lt 1 || $# -gt 2 || ! "$pr_number" =~ ^[0-9]+$ ]]; then
		print_error "Usage: full-loop-helper.sh adopt-merged-receipt <PR> [REPO]"
		return 1
	fi
	repo=$(_merge_resolve_repo "${2:-}") || {
		print_error "Adoption blocked: repository identity is unavailable"
		return 1
	}
	cleanup_target=$(_merge_fresh_adopted_worktree_cleanup_target "$pr_number" "$repo") || cleanup_target_rc=$?
	case "$cleanup_target_rc" in
	0) ;;
	2)
		print_error "Adoption blocked: unable to query merged PR metadata with the supported GitHub CLI field set"
		return 1
		;;
	3)
		print_error "Adoption blocked: merged PR metadata is incomplete or invalid"
		return 1
		;;
	*)
		print_error "Adoption blocked: merged PR head does not match this registered linked worktree and repository"
		return 1
		;;
	esac
	if ! declare -F _full_loop_terminal_release_status >/dev/null 2>&1; then
		print_error "Adoption blocked: terminal release verifier is unavailable"
		return 1
	fi
	release_status=$(_full_loop_terminal_release_status "$repo" "$pr_number") || {
		print_error "Adoption blocked: terminal release evidence is missing or invalid"
		return 1
	}
	_merge_record_deferred_cleanup_owner "$pr_number" "$repo" "$cleanup_target" \
		"$release_status" "FINALIZATION_PENDING" || {
		print_error "Adoption blocked: cleanup receipt conflicts with existing owner, lease, or lifecycle evidence"
		return 1
	}
	print_success "Adopted merged PR #${pr_number} into deferred cleanup (release:${release_status})"
	return 0
}

_merge_capture_session_distill_provenance() {
	local pr_number="$1"
	local repo="$2"
	local cleanup_target="$3"
	local worktree_path branch_name delete_remote_branch
	IFS=$'\t' read -r worktree_path branch_name delete_remote_branch <<<"$cleanup_target"
	: "$delete_remote_branch"
	local distill_helper="${SCRIPT_DIR}/session-distill-helper.sh"
	[[ -x "$distill_helper" ]] || return 0
	local session_id="${AIDEVOPS_SESSION_ID:-${OPENCODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}}"
	[[ -n "$session_id" ]] || return 0
	AIDEVOPS_SESSION_ID="$session_id" \
		"$distill_helper" provenance --pr "$pr_number" --repo "$repo" \
		--worktree "$worktree_path" --branch "$branch_name" >/dev/null 2>&1 || true
	return 0
}

# A merged protected release PR resumes only the matching active source lane.
# Run in a subshell: release helpers must not alter merge/cleanup globals.
_merge_reconcile_provenance_release() (
	local pr_number="$1"
	local repo="$2"
	local pr_json="" head_ref="" tag_name="" source_pr="" reconcile_rc=0 lane_rc=0
	pr_json=$(_flm_gh_read gh api "$(_merge_pr_api_path "$repo" "$pr_number")") || return 1
	head_ref=$(jq -r '.head.ref // ""' <<<"$pr_json") || return 1
	[[ "$head_ref" =~ ^chore/release-(v[0-9]+\.[0-9]+\.[0-9]+)-provenance$ ]] || return 0
	tag_name="${BASH_REMATCH[1]}"
	#aidevops:trust-boundary
	jq -e --arg repo "$repo" '.merged == true and .head.repo.full_name == $repo
		and .base.repo.full_name == $repo and .base.ref == "main"' <<<"$pr_json" >/dev/null || return 1
	# shellcheck source=./release-lane-helper.sh
	source "${SCRIPT_DIR}/release-lane-helper.sh"
	release_lane_read "$repo" || lane_rc=$?
	case "$lane_rc" in 0) ;; 2) return 0 ;; *) return 1 ;; esac
	source_pr=$(jq -er --arg tag "$tag_name" 'select(.active == true
		and .phase == "remote-publication" and .tag == $tag and .terminal_receipt == null)
		| .source_pr | select(type == "number" and . > 0 and floor == .)' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 0
	AIDEVOPS_FULL_LOOP_REPO="$repo" bash "${SCRIPT_DIR}/full-loop-release-helper.sh" \
		reconcile "$source_pr" || reconcile_rc=$?
	case "$reconcile_rc" in 0 | 8) return 0 ;; *) return "$reconcile_rc" ;; esac
)

_merge_finalize_post_merge() {
	local pr_number="$1"
	local repo="$2"
	local has_auto="$3"
	local cleanup_target="$4"
	_merge_capture_session_distill_provenance "$pr_number" "$repo" "$cleanup_target"
	local linked_issue=""
	linked_issue=$(gh pr view "$pr_number" --repo "$repo" --json body \
		--jq '.body' 2>/dev/null |
		grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?)\s+#[0-9]+' |
		grep -oE '[0-9]+' | sed -n '1p') || linked_issue=""
	if [[ -n "$linked_issue" ]]; then
		release_interactive_claim_on_merge "$pr_number" "$repo" "$linked_issue" || true
	fi
	_merge_reconcile_closing_issues "$pr_number" "$repo" || true
	_merge_reconcile_provenance_release "$pr_number" "$repo" ||
		print_warning "Protected release reconciliation deferred; inspect the matching source lane with aidevops release status"
	if declare -F _full_loop_record_merged_pr >/dev/null 2>&1; then
		_full_loop_record_merged_pr "$pr_number" "$repo" || return 1
	fi
	if [[ "$has_auto" -eq 0 && -n "$linked_issue" ]]; then
		auto_file_next_phase "$linked_issue" "$repo" || true
	fi

	_merge_unlock_resources "$pr_number" "$repo"
	if [[ "$has_auto" -eq 0 && -n "$cleanup_target" ]]; then
		if _merge_record_deferred_cleanup_owner "$pr_number" "$repo" "$cleanup_target"; then
			print_info "LIFECYCLE_STATE=CLEANUP_DEFERRED; guarded cleanup ownership persisted outside the worktree"
		else
			print_warning "Post-merge worktree cleanup deferred, but durable handoff evidence could not be recorded (reason: ${_FULL_LOOP_CLEANUP_FAILURE_REASON:-unknown})"
			print_info "Recovery: full-loop-helper.sh adopt-merged-receipt ${pr_number} ${repo}, then finalize-receipt (or record-no-release) once release status is known"
		fi
	fi
	return 0
}

# --- Merge Command ---

# Merge wrapper (GH#17541) — enforces review-bot-gate then merges.
# Single command that replaces the multi-step protocol (wait + merge).
# Workers call this instead of bare `gh pr merge`.
#
# Usage: full-loop-helper.sh merge <PR_NUMBER> [REPO] [--squash|--merge|--rebase] [--admin] [--auto] [--body-file PATH]
#   --admin  pass --admin to gh pr merge (GH#18731 — owner-only bypass of
#            branch protection for self-authored PRs on personal-account
#            repos; skips the error-retry path since intent is explicit)
#   --auto   pass --auto to gh pr merge (GH#18731 — queues auto-merge to
#            run when required checks pass, rather than merging now)
#   --body-file pass an exact caller-supplied merge commit body through every
#               merge transport; the path must name a readable regular file
# Note: --admin and --auto are mutually exclusive at the gh CLI level
# (GH#19310 / t2141). When both are passed, --admin wins (it already implies
# "merge now", so --auto adds no value); --auto is dropped silently with an
# informational message rather than failing the merge.
# Exit codes: 0 = merged (or queued, with --auto), 1 = gate failed or merge failed

# Protected release PRs (version-manager-protected-main.sh) carry a signed
# release commit that the tag points at. Squash or rebase rewrites it, so the
# tag is never reachable from main and reconciliation fails. Prints the method
# to use: always --merge for release provenance branches, else the request.
_merge_release_provenance_method() {
	local pr_number="$1"
	local repo="$2"
	local merge_method="$3"
	local head_ref="${4:-}"
	if [[ -z "$head_ref" ]]; then
		head_ref=$(_flm_gh_read gh api "$(_merge_pr_api_path "$repo" "$pr_number")" --jq '.head.ref // ""') || {
			print_error "Merge blocked: cannot read PR #${pr_number} head ref for release provenance check"
			return 1
		}
	fi
	if [[ "$head_ref" =~ ^chore/release-v[0-9]+\.[0-9]+\.[0-9]+-provenance$ && "$merge_method" != "--merge" ]]; then
		print_info "PR #${pr_number} is a protected release provenance PR; using --merge (not ${merge_method}) to keep the signed release commit reachable from main"
		merge_method="--merge"
	fi
	printf '%s\n' "$merge_method"
	return 0
}

_merge_parse_command_args() {
	FULL_LOOP_MERGE_PARSED_REPO=""
	FULL_LOOP_MERGE_PARSED_METHOD="--squash"
	FULL_LOOP_MERGE_PARSED_ADMIN=0
	FULL_LOOP_MERGE_PARSED_AUTO=0
	FULL_LOOP_MERGE_PARSED_ALLOW_PARENT_CLOSE=0
	FULL_LOOP_MERGE_PARSED_BODY_FILE=""
	FULL_LOOP_MERGE_PARSED_RBG_OVERRIDE_REASON=""
	FULL_LOOP_MERGE_PARSED_RUNTIME_WAIVER_REASON=""
	local arg=""
	while [[ $# -gt 0 ]]; do
		arg="$1"
		shift
		case "$arg" in
		--squash | --merge | --rebase)
			FULL_LOOP_MERGE_PARSED_METHOD="$arg"
			;;
		--override-review-bot-gate=*)
			if [[ -n "$FULL_LOOP_MERGE_PARSED_RBG_OVERRIDE_REASON" || -z "${arg#--override-review-bot-gate=}" ]]; then
				print_error "--override-review-bot-gate=REASON requires exactly one non-empty reason"
				return 1
			fi
			FULL_LOOP_MERGE_PARSED_RBG_OVERRIDE_REASON="${arg#--override-review-bot-gate=}"
			;;
		--override-review-bot-gate)
			print_error "Use --override-review-bot-gate=\"<reason, 20+ characters>\""
			return 1
			;;
		--waive-runtime-verification=*)
			if [[ -n "$FULL_LOOP_MERGE_PARSED_RUNTIME_WAIVER_REASON" || -z "${arg#--waive-runtime-verification=}" ]]; then
				print_error "--waive-runtime-verification=REASON requires exactly one non-empty reason"
				return 1
			fi
			FULL_LOOP_MERGE_PARSED_RUNTIME_WAIVER_REASON="${arg#--waive-runtime-verification=}"
			;;
		--waive-runtime-verification)
			print_error "Use --waive-runtime-verification=\"<reason, 20+ characters>\""
			return 1
			;;
		--admin)
			FULL_LOOP_MERGE_PARSED_ADMIN=1
			;;
		--auto)
			FULL_LOOP_MERGE_PARSED_AUTO=1
			;;
		--allow-parent-close)
			FULL_LOOP_MERGE_PARSED_ALLOW_PARENT_CLOSE=1
			;;
		"$FULL_LOOP_MERGE_BODY_FILE_FLAG")
			if [[ $# -eq 0 || "$1" == -* || -n "$FULL_LOOP_MERGE_PARSED_BODY_FILE" ]]; then
				print_error "--body-file requires exactly one path"
				[[ $# -gt 0 && "$1" == -* ]] && print_error "Use --body-file=PATH for filenames beginning with a hyphen"
				return 1
			fi
			FULL_LOOP_MERGE_PARSED_BODY_FILE="$1"
			shift
			;;
		--body-file=*)
			if [[ -n "$FULL_LOOP_MERGE_PARSED_BODY_FILE" || -z "${arg#--body-file=}" ]]; then
				print_error "--body-file requires exactly one path"
				return 1
			fi
			FULL_LOOP_MERGE_PARSED_BODY_FILE="${arg#--body-file=}"
			;;
		*)
			if [[ -z "$FULL_LOOP_MERGE_PARSED_REPO" ]]; then
				FULL_LOOP_MERGE_PARSED_REPO="$arg"
			else
				print_error "Unknown argument: $arg"
				return 1
			fi
			;;
		esac
	done

	if [[ -n "$FULL_LOOP_MERGE_PARSED_BODY_FILE" &&
		(! -f "$FULL_LOOP_MERGE_PARSED_BODY_FILE" || ! -r "$FULL_LOOP_MERGE_PARSED_BODY_FILE") ]]; then
		print_error "Merge body file must be a readable regular file: ${FULL_LOOP_MERGE_PARSED_BODY_FILE}"
		return 1
	fi
	_merge_prepare_rbg_override "$FULL_LOOP_MERGE_PARSED_RBG_OVERRIDE_REASON" || return 1
	_merge_prepare_runtime_waiver "$FULL_LOOP_MERGE_PARSED_RUNTIME_WAIVER_REASON" || return 1
	return 0
}

# GH#34790: ci-gate-policy rule 14 requires a PR-body note when a qlty check is
# skipped as out of credits on a limited repository. The note is written after
# the merge so the body edit cannot retrigger `edited` workflows behind
# required checks before the merge write. Best-effort: never changes the
# merge outcome.
_merge_read_qlty_billing_skips() {
	local pr_number="$1"
	local repo="$2"
	"${SCRIPT_DIR}/gh-checks-wait-helper.sh" qlty-skips "$pr_number" --repo "$repo" 2>/dev/null
	return $?
}

# Print the body with the skipped-check note inserted, or return 1 when the
# note marker is already present. Lines go under an existing
# "## Skipped checks" heading, else in a new section just before the
# signature footer, else at the end of the body.
_merge_body_with_qlty_skips() {
	local body="$1"
	local skips="$2"
	local marker='<!-- aidevops:skipped-check:qlty-out-of-credits -->'
	grep -Fq -- "$marker" <<<"$body" && return 1
	local lines="$marker" name="" link=""
	while IFS=$'\t' read -r name link; do
		[[ -n "$name" ]] || continue
		lines+=$'\n'"- \`${name}\`: skipped, Qlty is out of credits on this limited repository (\`reference/ci-gate-policy.md\` rule 14).${link:+ ${link}}"
	done <<<"$skips"
	printf '%s\n' "$body" | QLTY_SKIP_LINES="$lines" awk '
		BEGIN {
			lines = ENVIRON["QLTY_SKIP_LINES"]
			section = "\n## Skipped checks\n\n" lines "\n"
		}
		{ row[NR] = $0 }
		$0 == "## Skipped checks" && !heading { heading = NR }
		$0 == "<!-- aidevops:sig -->" && !sig { sig = NR }
		END {
			for (i = 1; i <= NR; i++) {
				if (!heading && sig && i == sig) printf "%s\n", section
				print row[i]
				if (heading && i == heading) printf "\n%s\n", lines
			}
			if (!heading && !sig) printf "%s", section
		}'
	return 0
}

_merge_record_qlty_billing_skips() {
	local pr_number="$1"
	local repo="$2"
	local skips="" body="" new_body="" body_file=""
	skips=$(_merge_read_qlty_billing_skips "$pr_number" "$repo") || {
		print_warning "Could not observe qlty credit status for PR #${pr_number}; skipped-check note not recorded"
		return 0
	}
	[[ -n "$skips" ]] || return 0
	body=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body --jq '.body // ""') || {
		print_warning "Could not read PR #${pr_number} body; skipped-check note not recorded"
		return 0
	}
	new_body=$(_merge_body_with_qlty_skips "$body" "$skips") || {
		print_info "QLTY_SKIP_NOTE=present pr=${pr_number}"
		return 0
	}
	body_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-qlty-skip-body.XXXXXX") || return 0
	printf '%s\n' "$new_body" >"$body_file"
	if declare -F gh_pr_edit_safe >/dev/null 2>&1 &&
		gh_pr_edit_safe "$pr_number" --repo "$repo" --body-file "$body_file" >/dev/null; then
		print_info "QLTY_SKIP_NOTE=recorded pr=${pr_number} (ci-gate-policy rule 14; policy-decided, not a user ask)"
	else
		print_warning "Could not record the qlty skipped-check note in PR #${pr_number} body"
	fi
	rm -f "$body_file"
	return 0
}

_merge_report_pre_merge_gate_failure() {
	case "${FULL_LOOP_PRE_MERGE_BLOCKER_KIND:-}" in
	github-api-cooldown)
		if [[ "${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL:-}" =~ ^[0-9]+$ ]]; then
			print_error "Merge deferred: GitHub API cooldown is active; retry after epoch ${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL}."
		else
			print_error "Merge deferred: GitHub API cooldown is active; retry after the cooldown expires."
		fi
		;;
	github-api-read-deferred)
		if [[ "${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
			print_error "Merge deferred by GitHub read admission; retry_at=${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL}. ${FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL:-retry when capacity returns}"
		else
			print_error "Merge deferred by GitHub read admission: ${FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL:-retry when capacity returns}"
		fi
		;;
	review-bot)
		print_error "Merge blocked by review bot gate. Address bot findings or wait for reviews."
		;;
	*)
		print_error "Merge blocked by the pre-merge safety gate. Address the diagnostic above before retrying."
		;;
	esac
	return 0
}

_merge_pre_merge_gate_with_admission_retry() {
	local pr_number="$1"
	local repo="$2"
	_merge_with_admission_retry _merge_pre_merge_gate_once "$pr_number" "$repo"
	return $?
}

# Required-check readers retain diagnostics in globals. Re-emit only the
# deadline established by their local-admission parser for shared recovery.
_merge_pre_merge_gate_once() {
	local pr_number="$1"
	local repo="$2"
	cmd_pre_merge_gate "$pr_number" "$repo" && return 0
	if [[ "${FULL_LOOP_PRE_MERGE_BLOCKER_KIND:-}" == github-api-read-deferred &&
		"${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL:-}" =~ ^[0-9]{1,10}([.][0-9]+)?$ ]]; then
		printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' \
			"$FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL" >&2
	fi
	return 1
}

# A protected release PR already merged by native auto-merge skips the open-PR
# readiness gate, verifies the merge, and runs the same source-lane reconcile
# as a helper-driven merge. Returns 0 handled, 1 handled-but-failed, 2 not
# applicable (ordinary PRs keep failing closed on state != OPEN).
_merge_handle_already_merged_provenance() {
	local pr_number="$1"
	local repo="$2"
	local pr_json="" head_ref=""
	pr_json=$(_flm_gh_read gh api "$(_merge_pr_api_path "$repo" "$pr_number")" 2>/dev/null) || return 2
	#aidevops:trust-boundary
	jq -e --arg repo "$repo" '.merged == true and .head.repo.full_name == $repo
		and .base.repo.full_name == $repo and .base.ref == "main"' <<<"$pr_json" >/dev/null 2>&1 || return 2
	head_ref=$(jq -r '.head.ref // ""' <<<"$pr_json") || return 2
	[[ "$head_ref" =~ ^chore/release-v[0-9]+\.[0-9]+\.[0-9]+-provenance$ ]] || return 2
	if ! _merge_verify_completed_state "$pr_number" "$repo"; then
		print_error "PR #${pr_number} is a release provenance PR but GitHub has not reported a merge SHA"
		return 1
	fi
	print_success "LIFECYCLE_STATE=MERGED merge_sha=${FULL_LOOP_MERGE_SHA} (already merged; no merge write)"
	_merge_reconcile_provenance_release "$pr_number" "$repo" || {
		print_error "Protected release reconciliation failed for already-merged PR #${pr_number}; inspect with aidevops release status"
		return 1
	}
	return 0
}

# Return 2 when the release was reconciled, so the caller skips merge writes.
_merge_gate_or_reconcile() {
	local pr_number="$1" repo="$2" rc=0
	_merge_pre_merge_gate_with_admission_retry "$pr_number" "$repo" && return 0
	_merge_handle_already_merged_provenance "$pr_number" "$repo" || rc=$?
	[[ "$rc" -eq 0 ]] && return 2
	[[ "$rc" -eq 1 ]] && return 1
	_merge_report_pre_merge_gate_failure
	return 1
}

# Verify release-lane PR identity and guard; sets _release_lane_head_ref in the
# caller (dynamic scope) for the provenance merge-method check.
_merge_release_lane_check() {
	local pr_number="$1"
	local repo="$2"
	if [[ "$repo" != "${AIDEVOPS_RELEASE_LANE_COORDINATED_REPO:-marcusquinn/aidevops}" ]]; then
		# Advisory manual-release hold: refuse other PRs while a release PR is in flight.
		manual_release_hold_check "$repo" "$pr_number" || {
			print_error "Merge deferred by active manual release hold"
			return 1
		}
		return 0
	fi
	local pr_refs="" base_ref=""
	pr_refs=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}" --jq '[.base.ref, .head.ref] | @tsv') || {
		print_error "Merge blocked: cannot verify release-lane PR identity"
		return 1
	}
	IFS=$'\t' read -r base_ref _release_lane_head_ref <<<"$pr_refs"
	release_lane_merge_guard "$repo" "$pr_number" "$base_ref" "$_release_lane_head_ref" || {
		print_error "Merge deferred by active exact-tip release lane"
		return 1
	}
	return 0
}

# --- Review-bot-gate maintainer override (GH#36901) ---

_FULL_LOOP_RBG_OVERRIDE_MIN_REASON_CHARS=20

#aidevops:trust-boundary GH#36901 -- an explicit interactive maintainer may
# admin-merge past a stuck review-bot-gate. Headless sessions, short reasons and
# --auto are refused. Every other required check, the external/fork authority
# gate and exact-head binding stay enforced; the PR approval is re-verified
# immediately before the merge write.
_merge_prepare_rbg_override() {
	local reason="$1"
	_FULL_LOOP_RBG_OVERRIDE_REASON=""
	[[ -n "$reason" ]] || return 0
	if _merge_is_headless_session; then
		print_error "--override-review-bot-gate is interactive-only; headless sessions must wait for review evidence"
		return 1
	fi
	if [[ "${#reason}" -lt "$_FULL_LOOP_RBG_OVERRIDE_MIN_REASON_CHARS" ]]; then
		print_error "--override-review-bot-gate reason must be at least ${_FULL_LOOP_RBG_OVERRIDE_MIN_REASON_CHARS} characters"
		return 1
	fi
	_FULL_LOOP_RBG_OVERRIDE_REASON="$reason"
	# The override merges now with --admin; it never queues auto-merge.
	FULL_LOOP_MERGE_PARSED_ADMIN=1
	FULL_LOOP_MERGE_PARSED_AUTO=0
	return 0
}

# Requires a cryptographic maintainer approval of the PR that still verifies.
_merge_verify_rbg_override_approval() {
	local pr_number="$1" repo="$2"
	local verdict=""
	[[ -n "${_FULL_LOOP_RBG_OVERRIDE_REASON:-}" ]] || return 0
	verdict=$("${SCRIPT_DIR}/approval-helper.sh" verify pr "$pr_number" "$repo" 2>/dev/null | tail -1) || verdict=""
	if [[ "$verdict" != "VERIFIED" ]]; then
		print_error "Review-bot-gate override refused: PR #${pr_number} approval is ${verdict:-unverifiable}; run: $(approval_cli_prefix) approve pr ${pr_number} ${repo}"
		return 1
	fi
	print_info "Review-bot-gate override: PR #${pr_number} maintainer approval VERIFIED"
	return 0
}

# Post-merge audit trail. Posting earlier would stale the PR approval snapshot.
_merge_record_rbg_override() {
	local pr_number="$1" repo="$2" merge_sha="$3"
	local head_sha="${FULL_LOOP_VERIFIED_PR_HEAD_SHA:-unknown}"
	local reason="$_FULL_LOOP_RBG_OVERRIDE_REASON"
	local sig_footer="" body=""
	sig_footer=$(gh-signature-helper.sh footer --model "${AIDEVOPS_MODEL:-unknown}" 2>/dev/null) || sig_footer=""
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
## Review-bot-gate maintainer override (GH#36901)

An interactive maintainer session merged this PR with \`--admin\` while \`review-bot-gate\` was failing. All other required checks passed, and the maintainer approval verified at head \`${head_sha}\`.

**Reason:** ${reason}
**Merge commit:** \`${merge_sha}\`
<!-- ops:end -->
${sig_footer}"
	if gh_pr_comment "$pr_number" --repo "$repo" --body "$body" >/dev/null 2>&1; then
		print_info "Review-bot-gate override comment posted on PR #${pr_number}"
	else
		print_warning "Failed to post review-bot-gate override comment on PR #${pr_number}"
	fi
	"${SCRIPT_DIR}/audit-log-helper.sh" log security.event \
		"review-bot-gate maintainer override: PR #${pr_number} in ${repo} head ${head_sha} merge ${merge_sha}" \
		--detail "reason=${reason}" 2>/dev/null || print_warning "Audit log entry for review-bot-gate override failed"
	gh pr edit "$pr_number" --repo "$repo" --add-label "admin-merge" >/dev/null 2>&1 || true
	return 0
}

#aidevops:trust-boundary GH#40444 -- a waiver accepts missing runtime evidence,
# never malformed metadata, other holds, CI failures, or review/authority gates.
_merge_prepare_runtime_waiver() {
	local reason="$1"
	_FULL_LOOP_RUNTIME_WAIVER_REASON=""
	[[ -n "$reason" ]] || return 0
	if _merge_is_headless_session; then
		print_error "--waive-runtime-verification is interactive-only"
		return 1
	fi
	if [[ "${#reason}" -lt 20 || -z "${reason//[[:space:]]/}" ]]; then
		print_error "--waive-runtime-verification reason must be at least 20 characters and not blank"
		return 1
	fi
	if [[ "$FULL_LOOP_MERGE_PARSED_AUTO" -eq 1 ]]; then
		print_error "--waive-runtime-verification cannot queue --auto; approval must verify at merge time"
		return 1
	fi
	_FULL_LOOP_RUNTIME_WAIVER_REASON="$reason"
	return 0
}

_merge_verify_runtime_waiver_approval() {
	local pr_number="$1" repo="$2"
	local verdict="" head=""
	[[ -n "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]] || return 0
	_merge_is_headless_session && return 1
	head=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json headRefOid --jq '.headRefOid') || return 1
	[[ "$head" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
	if [[ -n "${FULL_LOOP_EXPECTED_PR_HEAD_SHA:-}" && "$FULL_LOOP_EXPECTED_PR_HEAD_SHA" != "$head" ]]; then
		print_error "Runtime waiver refused: PR #${pr_number} head moved"
		return 1
	fi
	verdict=$("${SCRIPT_DIR}/approval-helper.sh" verify pr "$pr_number" "$repo" --expect-head "$head" 2>/dev/null | tail -1) || verdict=""
	if [[ "$verdict" != VERIFIED ]]; then
		print_error "Runtime waiver refused: PR #${pr_number} approval is ${verdict:-unverifiable}; run: $(approval_cli_prefix) approve pr ${pr_number} ${repo}"
		return 1
	fi
	FULL_LOOP_EXPECTED_PR_HEAD_SHA="$head"
	export FULL_LOOP_EXPECTED_PR_HEAD_SHA
	return 0
}

# Reuse the verifier's trusted scope, linked PR-only contract and head-race
# checks without rewriting runtime metadata or claiming a live test occurred.
_merge_lift_runtime_waiver_hold() {
	local pr_number="$1" repo="$2"
	[[ -n "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]] || return 0
	_merge_verify_runtime_waiver_approval "$pr_number" "$repo" || return 1
	local vr_pr="$pr_number" vr_head="$FULL_LOOP_EXPECTED_PR_HEAD_SHA"
	_verify_runtime_lift_hold "$repo" || return 1
	return 0
}

_merge_record_runtime_waiver() {
	local pr_number="$1" repo="$2" merge_sha="$3"
	local head_sha="${FULL_LOOP_VERIFIED_PR_HEAD_SHA:-$FULL_LOOP_EXPECTED_PR_HEAD_SHA}"
	local reason="$_FULL_LOOP_RUNTIME_WAIVER_REASON" body="" sig_footer=""
	sig_footer=$(gh-signature-helper.sh footer --model "${AIDEVOPS_MODEL:-unknown}" 2>/dev/null) || sig_footer=""
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
## Runtime-verification maintainer waiver (GH#40444)

An interactive maintainer accepted missing live runtime verification. Cryptographic PR approval verified; the declared risk and verification metadata were not changed.

**PR:** ${repo}#${pr_number}
**Head:** \`${head_sha}\`
**Merge commit:** \`${merge_sha}\`
**Reason:** ${reason}
<!-- ops:end -->
${sig_footer}"
	gh_pr_comment "$pr_number" --repo "$repo" --body "$body" >/dev/null 2>&1 ||
		print_warning "Failed to post runtime-verification waiver comment on PR #${pr_number}"
	"${SCRIPT_DIR}/audit-log-helper.sh" log security.event \
		"runtime-verification maintainer waiver: PR #${pr_number} in ${repo} head ${head_sha} merge ${merge_sha}" \
		--detail "reason=${reason}" 2>/dev/null || print_warning "Audit log entry for runtime-verification waiver failed"
	return 0
}

# Best-effort post-merge records; never change the merge outcome.
_merge_record_post_merge_audits() {
	local pr_number="$1" repo="$2" merge_sha="$3"
	[[ -z "${_FULL_LOOP_RBG_OVERRIDE_REASON:-}" ]] || _merge_record_rbg_override "$pr_number" "$repo" "$merge_sha"
	[[ -z "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]] || _merge_record_runtime_waiver "$pr_number" "$repo" "$merge_sha"
	_merge_record_qlty_billing_skips "$pr_number" "$repo"
	return 0
}

# GH#36922/GH#39785: planning-checkpoint and routine-scope verdicts are valid
# for one head only; pin it via FULL_LOOP_EXPECTED_PR_HEAD_SHA so a later push
# is refused at merge.
_merge_worker_briefed_gate_pinned() {
	local pr_number="$1" repo="$2" has_admin="$3"
	local head_file="" pinned_head=""
	head_file=$(mktemp "${TMPDIR:-/tmp}/worker-briefed-head.XXXXXX") || return 1
	WORKER_BRIEFED_PLANNING_HEAD_FILE="$head_file" \
		_merge_worker_briefed_trust_gate "$pr_number" "$repo" "$has_admin" || {
		rm -f "$head_file"
		return 1
	}
	pinned_head=$(tr -d '[:space:]' <"$head_file")
	rm -f "$head_file"
	[[ -n "$pinned_head" ]] || return 0
	if [[ -n "${FULL_LOOP_EXPECTED_PR_HEAD_SHA:-}" && "$FULL_LOOP_EXPECTED_PR_HEAD_SHA" != "$pinned_head" ]]; then
		print_error "Merge blocked by GH#36922: PR head moved since head-pinned trust check"
		return 1
	fi
	FULL_LOOP_EXPECTED_PR_HEAD_SHA="$pinned_head"
	export FULL_LOOP_EXPECTED_PR_HEAD_SHA
	return 0
}

# GH#36174: enforce the creation-time closure invariant for existing PRs too.
_merge_check_closure_metadata() {
	local pr_number="$1" repo="$2"
	local closure_json="" closure_reason=""
	closure_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body,closingIssuesReferences) || {
		print_error "Merge blocked for PR #${pr_number}: closing-reference metadata unavailable"
		return 1
	}
	if ! closure_reason=$(_gh_pr_merge_closure_check "$closure_json" "$repo"); then
		print_error "Merge blocked for PR #${pr_number}: ${closure_reason}"
		return 1
	fi
	FULL_LOOP_MERGE_CLOSURE_JSON="$closure_json"
	return 0
}

# GH#37690: re-run the parent-task closing-keyword guard at merge time. PRs
# opened outside create-pr/commit-and-pr (raw `gh pr create`, web UI, a later
# body edit) otherwise merge and let GitHub auto-close a parent-task issue
# before post-merge reconciliation can react. Checks the body and GitHub's
# repository-qualified closingIssuesReferences; unverifiable labels refuse.
_merge_check_parent_task_keywords() {
	local pr_number="$1" repo="$2" allow="$3" metadata="${4:-}"
	local refs="" ref_repo="" ref_number="" tmp="" rc=0
	[[ "$allow" -eq 1 ]] && return 0
	local guard="${SCRIPT_DIR}/parent-task-keyword-guard.sh"
	if [[ ! -x "$guard" ]]; then
		print_error "Merge blocked for PR #${pr_number}: parent-task keyword guard unavailable"
		return 1
	fi
	if [[ -z "$metadata" ]]; then
		metadata=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body,closingIssuesReferences) || {
			print_error "Merge blocked for PR #${pr_number}: closing-reference metadata unavailable"
			return 1
		}
	fi
	refs=$(printf '%s' "$metadata" | jq -r '
		if ([.body // "" | strings] | length) != 1 or ([.closingIssuesReferences | arrays] | length) != 1 then error("invalid metadata") else
		.closingIssuesReferences[] | select(.number != null and .repository.owner.login != null and .repository.name != null)
		| "\(.repository.owner.login)/\(.repository.name) \(.number)" end') || {
		print_error "Merge blocked for PR #${pr_number}: invalid closing-reference metadata"
		return 1
	}
	_merge_closing_refs_have_repository "$metadata" || return 1
	tmp=$(mktemp) || return 1
	printf '%s' "$metadata" | jq -r '.body // ""' >"$tmp"
	"$guard" check-body --body-file "$tmp" --repo "$repo" --strict --fail-on-uncertain || rc=$?
	while read -r ref_repo ref_number; do
		[[ -n "$ref_repo" && "$ref_number" =~ ^[0-9]+$ ]] || continue
		printf 'Resolves #%s\n' "$ref_number" >"$tmp"
		"$guard" check-body --body-file "$tmp" --repo "$ref_repo" --strict --fail-on-uncertain || rc=$?
	done <<<"$refs"
	rm -f "$tmp"
	if [[ "$rc" -ne 0 ]]; then
		print_error "Merge blocked for PR #${pr_number}: closing keyword targets a parent-task issue (edit the body to 'For #N'/'Ref #N', or pass --allow-parent-close for the verified final phase)"
		return 1
	fi
	return 0
}

# GH#39558: re-run the creation-time runtime gate at merge time. A body edited
# after commit-and-pr must not merge a declared Critical/High change without
# runtime-verified evidence, and runtime-pending stays unmergeable until a
# verifier records evidence. The hold-for-review label is checked separately.
_merge_check_runtime_evidence() {
	local pr_number="$1" repo="$2" metadata="${3:-}"
	local runtime_metadata="" reason="" runtime_waived=false
	if [[ -n "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]]; then
		_merge_verify_runtime_waiver_approval "$pr_number" "$repo" || return 1
		runtime_waived=true
	fi
	if [[ -z "$metadata" ]]; then
		metadata=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body) || {
			print_error "Merge blocked for PR #${pr_number}: runtime testing metadata unavailable"
			return 1
		}
	fi
	if ! runtime_metadata=$(printf '%s' "$metadata" | jq -er '.body // "" | strings' |
		_runtime_testing_metadata_from_body); then
		print_error "Merge blocked for PR #${pr_number}: runtime testing metadata unreadable"
		return 1
	fi
	if ! reason=$(_runtime_testing_merge_refusal "$runtime_metadata" "$runtime_waived"); then
		print_error "Merge blocked for PR #${pr_number}: ${reason}"
		return 1
	fi
	return 0
}

# Closure invariant (GH#36174), parent-task keyword guard (GH#37690) and
# runtime evidence recheck (GH#39558), sharing one PR metadata read.
_merge_check_closing_guards() {
	local pr_number="$1" repo="$2"
	FULL_LOOP_MERGE_CLOSURE_JSON=""
	_merge_check_closure_metadata "$pr_number" "$repo" || return 1
	_merge_check_parent_task_keywords "$pr_number" "$repo" \
		"${FULL_LOOP_MERGE_PARSED_ALLOW_PARENT_CLOSE:-0}" "$FULL_LOOP_MERGE_CLOSURE_JSON" || return 1
	_merge_check_runtime_evidence "$pr_number" "$repo" "$FULL_LOOP_MERGE_CLOSURE_JSON" || return 1
	return 0
}

cmd_merge() {
	local pr_number="${1:-}"
	if [[ -z "$pr_number" ]]; then
		print_error "Usage: full-loop-helper.sh merge <PR_NUMBER> [REPO] [--squash|--merge|--rebase] [--admin] [--auto] [--allow-parent-close] [--body-file PATH] [--override-review-bot-gate=REASON] [--waive-runtime-verification=REASON]"
		return 1
	fi
	shift

	# Parse optional repo, merge method, and gh pass-through flags.
	# --admin / --auto (GH#18731) pass straight through to `gh pr merge`.
	_merge_parse_command_args "$@" || return 1
	local repo="$FULL_LOOP_MERGE_PARSED_REPO"
	local merge_method="$FULL_LOOP_MERGE_PARSED_METHOD"
	local has_admin="$FULL_LOOP_MERGE_PARSED_ADMIN"
	local has_auto="$FULL_LOOP_MERGE_PARSED_AUTO"
	local merge_body_file="$FULL_LOOP_MERGE_PARSED_BODY_FILE"

	# GH#19310 (t2141): `gh pr merge` rejects --admin and --auto together with:
	#   "specify only one of `--auto`, `--disable-auto`, or `--admin`"
	# Resolve in favour of --admin: it already implies "merge now via owner
	# override", so --auto (queue and wait) is functionally redundant when
	# --admin is set. Silent resolution (with info message) is friendlier than
	# erroring on an obvious-feeling combination of flags.
	if [[ "$has_admin" -eq 1 && "$has_auto" -eq 1 ]]; then
		print_info "Both --admin and --auto were specified; gh pr merge rejects this combination."
		print_info "Resolving in favour of --admin (overrides branch protection now); dropping --auto."
		has_auto=0
	fi

	repo=$(_merge_resolve_repo "$repo") || return 1

	local _already_merged_rc=0
	_merge_handle_already_merged_provenance "$pr_number" "$repo" || _already_merged_rc=$?
	if [[ "$_already_merged_rc" -ne 2 ]]; then
		return "$_already_merged_rc"
	fi

	_merge_check_closing_guards "$pr_number" "$repo" || return 1
	[[ -z "${_FULL_LOOP_RUNTIME_WAIVER_REASON:-}" ]] || _merge_lift_runtime_waiver_hold "$pr_number" "$repo" || return 1

	# t2449: use the deterministic worker-briefed linked-issue trust verdict
	# before pre-merge checks or any native/admin merge transport.
	# shellcheck disable=SC1091
	source "${SCRIPT_DIR}/pulse-merge-process-worker-briefed.sh" || return 1
	_merge_worker_briefed_gate_pinned "$pr_number" "$repo" "$has_admin" || return 1

	# Gate: enforce review-bot-gate before merge.
	local _gate_rc=0
	_merge_gate_or_reconcile "$pr_number" "$repo" || _gate_rc=$?
	[[ "$_gate_rc" -eq 2 ]] && return 0
	[[ "$_gate_rc" -eq 0 ]] || return 1
	local _release_lane_head_ref=""
	_merge_release_lane_check "$pr_number" "$repo" || return 1
	merge_method=$(_merge_release_provenance_method "$pr_number" "$repo" "$merge_method" "$_release_lane_head_ref") || return 1
	local _cleanup_target=""
	local _cleanup_worktree=""
	local _cleanup_branch=""
	local _cleanup_delete_remote_branch=""
	local _canonical_dir=""
	_canonical_dir=$(_merge_canonical_dir_for_sync 2>/dev/null || true)
	if [[ "$has_auto" -eq 0 ]]; then
		_cleanup_target=$(_merge_fresh_worktree_cleanup_target "$pr_number" "$repo" 2>/dev/null || true)
		if [[ -n "$_cleanup_target" ]]; then
			IFS=$'\t' read -r _cleanup_worktree _cleanup_branch _cleanup_delete_remote_branch <<<"$_cleanup_target"
			: "$_cleanup_branch" "$_cleanup_delete_remote_branch"
			_canonical_dir=$(_merge_current_canonical_dir_for_cleanup "$_cleanup_worktree" 2>/dev/null || true)
		fi
	fi
	_merge_prepare_verified_head_aggregation_body "$pr_number" "$repo" "$merge_body_file" || return 1
	local _merge_body_snapshot="$FULL_LOOP_MERGE_BODY_SNAPSHOT"
	merge_body_file="$FULL_LOOP_MERGE_PREPARED_BODY_FILE"
	# Retarget any open PRs stacked on this branch before the head branch is
	# deleted post-merge. GitHub auto-closes stacked children when their base
	# branch disappears; retargeting to the default branch prevents this.
	# (t2412 / GH#20005)
	_retarget_stacked_children_interactive "$pr_number" "$repo"

	local _merge_execute_rc=0
	_merge_execute "$pr_number" "$repo" "$merge_method" "$has_admin" "$has_auto" "$merge_body_file" || _merge_execute_rc=$?
	_merge_remove_body_snapshot "$_merge_body_snapshot"
	[[ "$_merge_execute_rc" -eq 0 ]] || return 1
	if ! _merge_verify_completed_state "$pr_number" "$repo"; then
		if [[ "$has_auto" -eq 1 ]]; then
			print_info "LIFECYCLE_STATE=REMOTE_VERIFIED"
			print_info "AUTO_MERGE_QUEUED=true"
			return 0
		fi
		print_error "Merge command returned success, but GitHub has not reported PR #${pr_number} as MERGED with a merge SHA"
		return 1
	fi
	print_success "LIFECYCLE_STATE=MERGED merge_sha=${FULL_LOOP_MERGE_SHA}"
	_merge_restore_partial_continuation "$pr_number" "$repo" || print_warning "Partial continuation restore could not run for PR #${pr_number}"
	_merge_record_post_merge_audits "$pr_number" "$repo" "$FULL_LOOP_MERGE_SHA"
	_merge_sync_canonical_then_reconcile "$pr_number" "$repo" "$_canonical_dir"
	if declare -F is_loop_active >/dev/null 2>&1 && is_loop_active; then
		_full_loop_record_phase "postflight" "$pr_number" "$repo" || return 1
	fi
	_merge_finalize_post_merge "$pr_number" "$repo" "$has_auto" "$_cleanup_target"

	return 0
}

# Isolate pulse globals; the restore itself checks worker origin, closing refs,
# merged state and ownership before any writes. It is best-effort after merge.
_merge_restore_partial_continuation() (
	local pr_number="$1" repo="$2" LOGFILE="" line=""
	LOGFILE=$(mktemp "${TMPDIR:-/tmp}/partial-restore.XXXXXX") || return 1
	trap 'rm -f "$LOGFILE"' EXIT
	# shellcheck disable=SC1091
	source "${SCRIPT_DIR}/pulse-merge.sh" || return 1
	_pm_restore_partial_continuation "$pr_number" "$repo" "" "" || return 1
	if [[ -s "$LOGFILE" ]]; then
		while IFS= read -r line; do print_info "$line"; done <"$LOGFILE"
	else
		print_info "Partial continuation restore checked for PR #${pr_number}"
	fi
	return 0
)
