#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Merge Policy -- readiness, approval and closing-reference guards
# =============================================================================
# Extracted verbatim from full-loop-helper-merge.sh (GH#40972).
# Owns preflight policy, release holds, runtime/closure guards and audit records.
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-merge-policy.sh"
# Dependencies: full-loop-helper-merge.sh and its transport/message libraries;
# shared-constants.sh for diagnostics and GitHub write wrappers.

# Include guard
[[ -n "${_FULL_LOOP_MERGE_POLICY_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_MERGE_POLICY_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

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

# GH#34790: ci-gate-policy rule 14 requires a PR-body note when a qlty check is
# skipped as out of credits on a limited repository. The note is written after
# the merge so the body edit cannot retrigger `edited` workflows behind
# required checks before the merge write. Best-effort: never changes the
# merge outcome.
_merge_read_qlty_billing_skips() {
	local pr_number="$1"
	local repo="$2"
	local budget="" rc=0
	budget=$(_flm_merge_read_timeout)
	print_info "POST_MERGE_STEP=qlty_observation timeout=${budget}s" >&2
	timeout_sec "$budget" "${SCRIPT_DIR}/gh-checks-wait-helper.sh" qlty-skips "$pr_number" --repo "$repo" 2>/dev/null || rc=$?
	if [[ "$rc" -eq 124 ]]; then
		print_warning "Qlty observation timed out for PR #${pr_number}" >&2
	fi
	return "$rc"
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
	if [[ "${FULL_LOOP_PRE_MERGE_BLOCKER_KIND:-}" == github-api-read-deferred ]]; then
		if [[ "${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL:-}" =~ ^[0-9]{1,10}([.][0-9]+)?$ ]]; then
			printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' \
				"$FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL" >&2
		elif [[ -z "${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL:-}" ]]; then
			# Read-ramp deferral has no deadline; the shared retry uses a fixed wait.
			printf '[gh-cooldown] read-ramp active=true action=defer\n' >&2
		fi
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
	local sig_footer="" body="" sig_helper="${SCRIPT_DIR}/gh-signature-helper.sh"
	if [[ -x "$sig_helper" ]]; then
		sig_footer=$("$sig_helper" footer ${AIDEVOPS_MODEL:+--model "$AIDEVOPS_MODEL"} 2>/dev/null) || sig_footer=""
	else
		sig_footer=$(gh-signature-helper.sh footer ${AIDEVOPS_MODEL:+--model "$AIDEVOPS_MODEL"} 2>/dev/null) || sig_footer=""
	fi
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
	local reason="$_FULL_LOOP_RUNTIME_WAIVER_REASON" body="" sig_footer="" sig_helper="${SCRIPT_DIR}/gh-signature-helper.sh"
	if [[ -x "$sig_helper" ]]; then
		sig_footer=$("$sig_helper" footer ${AIDEVOPS_MODEL:+--model "$AIDEVOPS_MODEL"} 2>/dev/null) || sig_footer=""
	else
		sig_footer=$(gh-signature-helper.sh footer ${AIDEVOPS_MODEL:+--model "$AIDEVOPS_MODEL"} 2>/dev/null) || sig_footer=""
	fi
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
	print_info "POST_MERGE_STEP=audits read_timeout=$(_flm_merge_read_timeout)s"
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

# Read closing-reference metadata into FULL_LOOP_MERGE_CLOSURE_READ. On failure,
# a local cooldown/read-ramp deferral is reported as "Merge deferred"; any other
# failure keeps the closing-reference-unavailable error. Both return 1.
_merge_read_closing_metadata() {
	local pr_number="$1" repo="$2"
	local err_file="" diagnostics="" rc=0
	FULL_LOOP_MERGE_CLOSURE_READ=""
	err_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-closure-read.XXXXXX") || return 1
	FULL_LOOP_MERGE_CLOSURE_READ=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body,closingIssuesReferences 2>"$err_file") || rc=$?
	diagnostics=$(<"$err_file")
	rm -f "$err_file"
	[[ "$rc" -ne 0 ]] || return 0
	FULL_LOOP_MERGE_CLOSURE_READ=""
	FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
	FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""
	if declare -F _full_loop_classify_gh_read_failure >/dev/null 2>&1 &&
		_full_loop_classify_gh_read_failure "$diagnostics"; then
		_merge_report_pre_merge_gate_failure
		return 1
	fi
	[[ -z "$diagnostics" ]] || printf '%s\n' "$diagnostics" >&2
	print_error "Merge blocked for PR #${pr_number}: closing-reference metadata unavailable"
	return 1
}

# GH#36174: enforce the creation-time closure invariant for existing PRs too.
_merge_check_closure_metadata() {
	local pr_number="$1" repo="$2"
	local closure_json="" closure_reason=""
	_merge_read_closing_metadata "$pr_number" "$repo" || return 1
	closure_json="$FULL_LOOP_MERGE_CLOSURE_READ"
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
		_merge_read_closing_metadata "$pr_number" "$repo" || return 1
		metadata="$FULL_LOOP_MERGE_CLOSURE_READ"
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

# GH#41423: a PR whose Runtime Testing section lacks the Risk level or
# Verification line stalled silently at the merge gate. Post one actionable
# comment (deduplicated by marker) so the author or pulse can repair the body.
# Risk is never defaulted here: it is a trust input, so the author declares it.
_merge_flag_runtime_metadata_gap() {
	local pr_number="$1" repo="$2" reason="$3"
	local marker="<!-- aidevops:runtime-metadata-gap:v1 -->"
	local existing="" body=""
	case "$reason" in
	*"no recognized risk level"* | *"no recognized verification level"*) ;;
	*) return 0 ;;
	esac
	# Read every comment page; --jq runs per page, so empty output means no match.
	existing=$(_flm_gh_read gh api -X GET --paginate "repos/${repo}/issues/${pr_number}/comments?per_page=100" \
		--jq ".[] | select(.body | contains(\"${marker}\")) | .id") || return 0
	[[ -z "$existing" ]] || return 0
	body="${marker}
## Merge blocked: Runtime Testing metadata incomplete

${reason}

Edit the PR body so its \`## Runtime Testing\` section has both lines (Low is typical for data-only or script-only changes):

- **Risk level:** <Low|Medium|High|Critical>
- **Verification:** self-assessed — <commands run and observed result>

For High or Critical risk, \`self-assessed\` is not enough: a verifier exercises the exact PR head, then runs \`full-loop-helper.sh verify-runtime <PR> --testing \"<evidence>\"\` to record runtime-verified evidence.

The merge pass retries once the body is repaired."
	gh_pr_comment "$pr_number" --repo "$repo" --body "$body" >/dev/null 2>&1 ||
		print_warning "Failed to post runtime metadata gap comment on PR #${pr_number}"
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
		_merge_flag_runtime_metadata_gap "$pr_number" "$repo" "$reason"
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
