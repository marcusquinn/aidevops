#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# aidevops:suite-timeout=600
# Regression suite for merge transport, readiness, and prospective TODO safety.
# Shared harness and merge cases live in the cases module; planning cases keep
# checkout-free publication and isolated prospective-merge fixtures together.

set -euo pipefail

# The suite exercises synthetic PRs, not the issue that dispatched the runner.
unset WORKER_ISSUE_NUMBER

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit

test_prospective_todo_requires_supported_native_git() {
	local fixture_dir="" base_sha="" head_sha="" wrapper="" output="" rc=0
	fixture_dir=$(create_prospective_fixture unique)
	base_sha=$(<"${fixture_dir}/base.sha")
	head_sha=$(<"${fixture_dir}/head.sha")
	wrapper="${fixture_dir}/old-git-wrapper"
	cat >"$wrapper" <<'WRAPPER_EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
	printf '%s\n' 'git version 2.37.0'
	exit 0
fi
exec "$TEST_NATIVE_GIT" "$@"
WRAPPER_EOF
	chmod +x "$wrapper"
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" stub \
		'https://github.com/testorg/testrepo.git' 'testorg/testrepo' "$fixture_dir" "$wrapper") || rc=$?
	print_result "prospective TODO: Git without merge-tree --write-tree fails with actionable version guidance" \
		"$([[ "$rc" -ne 0 && "$output" == *"2.37.0"* && "$output" == *"Git 2.38+ required"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	return 0
}

# Git before 2.44 ignores GIT_NO_LAZY_FETCH. Simulate it with a 2.43 banner and
# the variable removed: validation must still pass, and a missed blob must fail
# closed instead of being lazily fetched (GH#33752).
test_prospective_todo_pre_lazy_fetch_env_git() {
	local fixture_dir="" fixture_root="${TEST_ROOT}/prospective-crisscross"
	local base_sha="" head_sha="" remote_url="" git_probe="" wrapper="" output="" rc=0
	if [[ -f "${fixture_root}/base.sha" ]]; then
		fixture_dir="${fixture_root}/caller"
	else
		fixture_dir=$(create_prospective_crisscross_fixture) || {
			print_result "prospective TODO: Git 2.43 fixture" 1
			return 0
		}
	fi
	base_sha=$(<"${fixture_root}/base.sha")
	head_sha=$(<"${fixture_root}/head.sha")
	remote_url=$(<"${fixture_root}/remote.url")
	git_probe=$(create_prospective_git_probe) || return 0
	wrapper="${fixture_root}/git-2.43-wrapper"
	cat >"$wrapper" <<WRAPPER_EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then
	printf '%s\n' 'git version 2.43.0'
	exit 0
fi
exec env -u GIT_NO_LAZY_FETCH '${git_probe}' "\$@"
WRAPPER_EOF
	chmod +x "$wrapper"
	output=$(run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" \
		'testorg/testrepo' "$fixture_dir" "$wrapper") || rc=$?
	print_result "prospective TODO: Git 2.43 without GIT_NO_LAZY_FETCH validates (GH#33752)" "$rc" "output=$output"

	rc=0
	output=$(AIDEVOPS_TEST_SKIP_BLOB_FETCH=1 \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" \
		'testorg/testrepo' "$fixture_dir" "$wrapper") || rc=$?
	print_result "prospective TODO: Git 2.43 missed blob fails closed without lazy fetch (GH#33752)" \
		"$([[ "$rc" -ne 0 && "$output" == *"required prospective blobs were not materialized"* ]] && printf '0' || printf '1')" \
		"rc=$rc output=$output"
	rc=0
	prospective_contexts_clean "$fixture_dir" || rc=$?
	print_result "prospective TODO: Git 2.43 checks clean isolated contexts" "$rc"
	return 0
}

# Fixture remotes are local paths, which never consult credential helpers. The
# probe replays the HTTPS credential exchange (fill, then approve) with the
# exact config and environment the guard gives its fetch, then runs the real
# fetch. A fake global helper stands in for osxkeychain; system config is
# excluded so a regression fails the test instead of opening a Keychain
# dialog (GH#33904).
test_prospective_todo_fetch_credential_routing() {
	local fixture_dir="" fixture_root="${TEST_ROOT}/prospective-crisscross"
	local base_sha="" head_sha="" remote_url="" output="" rc=0
	local auth_root="${TEST_ROOT}/prospective-auth" probe="" inherited_log="" gh_log=""
	if [[ -f "${fixture_root}/base.sha" ]]; then
		fixture_dir="${fixture_root}/caller"
	else
		fixture_dir=$(create_prospective_crisscross_fixture) || {
			print_result "prospective TODO: credential routing fixture" 1
			return 0
		}
	fi
	base_sha=$(<"${fixture_root}/base.sha")
	head_sha=$(<"${fixture_root}/head.sha")
	remote_url=$(<"${fixture_root}/remote.url")
	inherited_log="${auth_root}/inherited.log"
	gh_log="${auth_root}/gh.log"
	mkdir -p "${auth_root}/bin" "${fixture_dir}/attacker-home" || return 0
	cat >"${auth_root}/inherited-helper" <<HELPER_EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >>'${inherited_log}'
printf 'username=inherited\npassword=inherited-synthetic\n'
HELPER_EOF
	cat >"${auth_root}/bin/gh" <<GH_EOF
#!/usr/bin/env bash
[[ "\${1:-} \${2:-}" == "auth git-credential" ]] || exit 1
printf '%s\n' "\${3:-}" >>'${gh_log}'
cat >/dev/null
[[ "\${3:-}" == "get" && -z "\${AIDEVOPS_TEST_GH_NO_TOKEN:-}" ]] || exit 0
printf 'username=x-access-token\npassword=managed-synthetic\n'
GH_EOF
	probe="${auth_root}/credential-probe-git"
	cat >"$probe" <<'PROBE_EOF'
#!/usr/bin/env bash
config_args=() prev="" arg="" subcommand="" credential=""
for arg in "$@"; do
	if [[ "$prev" == "-c" ]]; then
		config_args+=(-c "$arg")
	elif [[ -z "$subcommand" && "$prev" != "-C" && "$arg" != -* ]]; then
		subcommand="$arg"
	fi
	prev="$arg"
done
if [[ "$subcommand" == "fetch" ]]; then
	[[ "${GIT_TERMINAL_PROMPT:-}" == "0" && -z "${GIT_ASKPASS:-}" ]] || {
		printf 'fatal: fetch environment allows interactive prompts\n' >&2
		exit 128
	}
	request=$'protocol=https\nhost=github.com\npath=testorg/testrepo.git\n\n'
	# Never reach a real OS keyring, even when the code under test regresses:
	# the fake global helper is the only inherited helper in scope. Run outside
	# every repository too, because a developer checkout's local config can
	# name osxkeychain and system/global isolation does not hide it (GH#34511).
	no_repo=$(mktemp -d) || exit 128
	credential=$(cd "$no_repo" && env -u XDG_CONFIG_HOME GIT_CONFIG_NOSYSTEM=1 \
		GIT_CEILING_DIRECTORIES="$no_repo" \
		"$TEST_NATIVE_GIT" "${config_args[@]}" credential fill <<<"$request") || { rmdir "$no_repo"; exit 128; }
	(cd "$no_repo" && env -u XDG_CONFIG_HOME GIT_CONFIG_NOSYSTEM=1 \
		GIT_CEILING_DIRECTORIES="$no_repo" \
		"$TEST_NATIVE_GIT" "${config_args[@]}" credential approve <<<"${credential}"$'\n') || { rmdir "$no_repo"; exit 128; }
	rmdir "$no_repo"
fi
exec "$TEST_NATIVE_GIT" "$@"
PROBE_EOF
	chmod +x "${auth_root}/inherited-helper" "${auth_root}/bin/gh" "$probe" || return 0
	HOME="${fixture_dir}/attacker-home" "$TEST_NATIVE_GIT" config --global credential.helper \
		"${auth_root}/inherited-helper" || return 0
	HOME="${fixture_dir}/attacker-home" "$TEST_NATIVE_GIT" config --global \
		credential.https://github.com.helper "${auth_root}/inherited-helper" || return 0
	: >"$inherited_log"
	: >"$gh_log"
	output=$(GIT_ASKPASS=/bin/echo \
		AIDEVOPS_TEST_GUARD_PATH="${auth_root}/bin:${TEST_ROOT}/bin:${SCRIPT_DIR}/..:/usr/bin:/bin:${PATH}" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" \
		'testorg/testrepo' "$fixture_dir" "$probe") || rc=$?
	print_result "prospective TODO: fetch authenticates through gh, never an inherited helper (GH#33904)" \
		"$([[ "$rc" -eq 0 && ! -s "$inherited_log" && "$(<"$gh_log")" == *get*store* ]] && printf '0' || printf '1')" \
		"rc=$rc inherited=$(<"$inherited_log") gh=$(<"$gh_log") output=$output"

	rc=0
	: >"$inherited_log"
	output=$(AIDEVOPS_TEST_GH_NO_TOKEN=1 \
		AIDEVOPS_TEST_GUARD_PATH="${auth_root}/bin:${TEST_ROOT}/bin:${SCRIPT_DIR}/..:/usr/bin:/bin:${PATH}" \
		run_prospective_todo_guard "$fixture_dir" "$base_sha" "$head_sha" live "$remote_url" \
		'testorg/testrepo' "$fixture_dir" "$probe") || rc=$?
	print_result "prospective TODO: missing managed credential fails promptly with redacted guidance (GH#33904)" \
		"$([[ "$rc" -ne 0 && ! -s "$inherited_log" && "$output" == *"gh auth status"* &&
			"$output" != *synthetic* ]] && printf '0' || printf '1')" \
		"rc=$rc inherited=$(<"$inherited_log") output=$output"
	HOME="${fixture_dir}/attacker-home" "$TEST_NATIVE_GIT" config --global --unset-all credential.helper || true
	HOME="${fixture_dir}/attacker-home" "$TEST_NATIVE_GIT" config --global --unset-all \
		credential.https://github.com.helper || true
	rc=0
	prospective_contexts_clean "$fixture_dir" || rc=$?
	print_result "prospective TODO: credential routing checks clean isolated contexts" "$rc"
	return 0
}

test_protected_release_merge_reconciles_matching_lane() {
	local rc=0
	(
		SCRIPT_DIR="${SCRIPT_DIR}/.."
		# shellcheck source=../full-loop-helper-merge.sh
		source "${SCRIPT_DIR}/full-loop-helper-merge.sh"
		_AIDEVOPS_RELEASE_LANE_LOADED=1
		fixture_pr='{"merged":true,"head":{"ref":"chore/release-v8.0.0-provenance","repo":{"full_name":"test/repo"}},"base":{"ref":"main","repo":{"full_name":"test/repo"}}}'
		fixture_lane='{"active":true,"source_pr":89,"phase":"remote-publication","tag":"v8.0.0","terminal_receipt":null}'
		_flm_gh_read() {
			printf '%s\n' "$fixture_pr"
			return 0
		}
		release_lane_read() {
			_AIDEVOPS_RELEASE_LANE_JSON="$fixture_lane"
			return 0
		}
		bash() {
			[[ "$AIDEVOPS_FULL_LOOP_REPO" == test/repo && "$*" == *'full-loop-release-helper.sh reconcile 89' ]] || return 1
			printf 'reconcile\n' >>"${TEST_ROOT}/protected-reconcile.log"
			return 8
		}
		_merge_reconcile_provenance_release 77 test/repo || exit 1
		[[ "$(wc -l <"${TEST_ROOT}/protected-reconcile.log")" -eq 1 ]] || exit 1
		fixture_lane=$(jq '.tag="v9.0.0"' <<<"$fixture_lane")
		_merge_reconcile_provenance_release 77 test/repo || exit 1
		[[ "$(wc -l <"${TEST_ROOT}/protected-reconcile.log")" -eq 1 ]] || exit 1
		fixture_pr=$(jq '.merged=false' <<<"$fixture_pr")
		if _merge_reconcile_provenance_release 77 test/repo; then exit 1; fi
		fixture_pr=$(jq '.head.ref="feature/ordinary"' <<<"$fixture_pr")
		_merge_reconcile_provenance_release 77 test/repo || exit 1
		[[ "$(wc -l <"${TEST_ROOT}/protected-reconcile.log")" -eq 1 ]] || exit 1
	) || rc=$?
	print_result "protected release merge resumes only its matching active source lane once" "$rc"
	return 0
}

test_provenance_merge_during_readiness() {
	local scenario="" rc=0
	for scenario in merged ordinary closed verify_failure reconcile_failure; do
		rc=0
		(
			SCRIPT_DIR="${SCRIPT_DIR}/.."
			# shellcheck source=../full-loop-helper-merge.sh
			builtin source "${SCRIPT_DIR}/shared-constants.sh"
			builtin source "${SCRIPT_DIR}/full-loop-helper-merge.sh"
			local state_file="${TEST_ROOT}/race-state" log="${TEST_ROOT}/race-log" output="${TEST_ROOT}/race-output"
			printf 'open' >"$state_file"
			: >"$log"
			_flm_gh_read() {
				local merged=false ref='chore/release-v8.0.0-provenance'
				[[ "$(<"$state_file")" == merged && "$scenario" != closed ]] && merged=true
				[[ "$scenario" == ordinary ]] && ref='feature/ordinary'
				printf '{"merged":%s,"head":{"ref":"%s","repo":{"full_name":"test/repo"}},"base":{"ref":"main","repo":{"full_name":"test/repo"}}}\n' "$merged" "$ref"
				return 0
			}
			_merge_check_closing_guards() { return 0; }
			source() { _merge_worker_briefed_gate_pinned() { return 0; }; return 0; }
			_merge_pre_merge_gate_with_admission_retry() { printf 'merged' >"$state_file"; printf 'PR #77 is not open\n'; return 1; }
			_merge_verify_completed_state() { FULL_LOOP_MERGE_SHA=abc123; [[ "$scenario" != verify_failure ]]; }
			_merge_reconcile_provenance_release() { printf 'reconcile\n' >>"$log"; [[ "$scenario" != reconcile_failure ]]; }
			_merge_execute() { printf 'merge write\n' >>"$log"; return 1; }
			local result=0
			cmd_merge 77 test/repo >"$output" 2>&1 || result=$?
			case "$scenario" in
			merged) [[ "$result" -eq 0 && "$(<"$output")" == *'already merged; no merge write'* && "$(<"$log")" == reconcile ]] ;;
			ordinary|closed) [[ "$result" -eq 1 && "$(<"$output")" == *'is not open'* && ! -s "$log" ]] ;;
			verify_failure) [[ "$result" -eq 1 && ! -s "$log" ]] ;;
			reconcile_failure) [[ "$result" -eq 1 && "$(<"$log")" == reconcile ]] ;;
			esac
		) || rc=$?
		print_result "mid-readiness provenance race: ${scenario}" "$rc"
	done
	return 0
}

test_qlty_billing_skip_note_is_idempotent() {
	local rc=0
	(
		SCRIPT_DIR="${SCRIPT_DIR}/.."
		# shellcheck source=../full-loop-helper-merge.sh
		source "${SCRIPT_DIR}/full-loop-helper-merge.sh"
		body_store="${TEST_ROOT}/qlty-skip-body.md"
		edit_log="${TEST_ROOT}/qlty-skip-edits.log"
		printf 'Summary\n\n<!-- aidevops:sig -->\n---\nfooter\n' >"$body_store"
		: >"$edit_log"
		fixture_skips=$'qlty check\thttps://example.invalid/qlty'
		print_info() { return 0; }
		print_warning() { return 0; }
		_merge_read_qlty_billing_skips() {
			printf '%s\n' "$fixture_skips"
			return 0
		}
		_flm_gh_read() {
			cat "$body_store"
			return 0
		}
		gh_pr_edit_safe() {
			local -a args=("$@")
			cp "${args[4]}" "$body_store"
			printf 'edit\n' >>"$edit_log"
			return 0
		}
		_merge_record_qlty_billing_skips 77 test/repo >/dev/null || exit 1
		_merge_record_qlty_billing_skips 77 test/repo >/dev/null || exit 1
		[[ "$(wc -l <"$edit_log")" -eq 1 ]] || exit 1
		[[ "$(grep -c 'aidevops:skipped-check:qlty-out-of-credits' "$body_store")" -eq 1 ]] || exit 1
		[[ "$(grep -c '^## Skipped checks$' "$body_store")" -eq 1 ]] || exit 1
		grep -q '^- .qlty check.: skipped.*rule 14).*https://example.invalid/qlty$' "$body_store" || exit 1
		[[ "$(tail -n 1 "$body_store")" == footer ]] || exit 1
		# An existing heading is reused rather than duplicated.
		printf 'Summary\n\n## Skipped checks\n\n- other\n' >"$body_store"
		_merge_record_qlty_billing_skips 77 test/repo >/dev/null || exit 1
		[[ "$(grep -c '^## Skipped checks$' "$body_store")" -eq 1 ]] || exit 1
		grep -q 'aidevops:skipped-check:qlty-out-of-credits' "$body_store" || exit 1
		# No skip, no edit.
		fixture_skips=""
		: >"$edit_log"
		_merge_record_qlty_billing_skips 78 test/repo >/dev/null || exit 1
		[[ ! -s "$edit_log" ]] || exit 1
	) || rc=$?
	print_result "qlty out-of-credits skip is recorded once in the PR body (GH#34790)" "$rc"
	return 0
}

# shellcheck source=./test-full-loop-merge-cases.sh
# shellcheck disable=SC1091  # Sibling test module resolved at runtime.
source "${SCRIPT_DIR}/test-full-loop-merge-cases.sh"
# shellcheck source=./test-full-loop-merge-planning.sh
# shellcheck disable=SC1091  # Sibling test module resolved at runtime.
source "${SCRIPT_DIR}/test-full-loop-merge-planning.sh"

test_parent_task_merge_guard() {
	local scripts_dir="${SCRIPT_DIR}/.." rc=0 output=""
	cat >"${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1 $2" == "issue view" ]]; then
	printf '%s\n' '{"labels":[{"name":"parent-task"}]}'
	return_code=0
else
	return_code=1
fi
exit "$return_code"
STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	output=$(PATH="${TEST_ROOT}/bin:${PATH}" bash -c '
		SCRIPT_DIR="$1"
		source "$SCRIPT_DIR/shared-constants.sh"
		source "$SCRIPT_DIR/full-loop-helper-merge.sh"
		_flm_gh_read() { printf "%s\n" '\''{"body":"Resolves #123","closingIssuesReferences":[{"number":123,"repository":{"owner":{"login":"test"},"name":"repo"}}]}'\''; return 0; }
		_merge_check_parent_task_keywords 42 test/repo 0
	' _ "$scripts_dir" 2>&1) || rc=$?
	print_result "parent-task closing keyword blocks merge guard with remedy" \
		"$([[ "$rc" -ne 0 && "$output" == *'For #123'* ]] && printf '0' || printf '1')" "$output"
	rc=0
	output=$(PATH="${TEST_ROOT}/bin:${PATH}" bash -c '
		SCRIPT_DIR="$1"
		source "$SCRIPT_DIR/shared-constants.sh"
		source "$SCRIPT_DIR/full-loop-helper-merge.sh"
		_merge_handle_already_merged_provenance() { return 2; }
		_merge_check_closure_metadata() { return 0; }
		_flm_gh_read() { printf "%s\n" '\''{"body":"Resolves #123","closingIssuesReferences":[{"number":123,"repository":{"owner":{"login":"test"},"name":"repo"}}]}'\''; return 0; }
		cmd_merge 42 test/repo
	' _ "$scripts_dir" 2>&1) || rc=$?
	print_result "cmd_merge rejects parent before merge transport" \
		"$([[ "$rc" -ne 0 && "$output" == *'For #123'* ]] && printf '0' || printf '1')" "$output"
	rc=0
	PATH="${TEST_ROOT}/bin:${PATH}" bash -c '
		SCRIPT_DIR="$1"
		source "$SCRIPT_DIR/shared-constants.sh"
		source "$SCRIPT_DIR/full-loop-helper-merge.sh"
		_merge_parse_command_args test/repo --allow-parent-close || exit 1
		_merge_check_parent_task_keywords 42 test/repo "$FULL_LOOP_MERGE_PARSED_ALLOW_PARENT_CLOSE"
	' _ "$scripts_dir" || rc=$?
	print_result "explicit parent close override passes merge guard" "$rc"
	rc=0
	output=$(PATH="${TEST_ROOT}/bin:${PATH}" bash -c '
		SCRIPT_DIR="$1"
		source "$SCRIPT_DIR/shared-constants.sh"
		source "$SCRIPT_DIR/full-loop-helper-merge.sh"
		_merge_handle_already_merged_provenance() { return 2; }
		_merge_check_closure_metadata() { return 0; }
		# GH#39558 runtime evidence recheck: test-full-loop-runtime-risk.sh.
		_merge_check_runtime_evidence() { return 0; }
		source() { _merge_worker_briefed_gate_pinned() { return 0; }; return 0; }
		_merge_pre_merge_gate_with_admission_retry() { return 0; }
		_merge_release_lane_check() { return 0; }
		_merge_release_provenance_method() { printf "%s\n" "$3"; return 0; }
		_merge_canonical_dir_for_sync() { return 1; }
		_merge_fresh_worktree_cleanup_target() { return 1; }
		_merge_prepare_verified_head_aggregation_body() { FULL_LOOP_MERGE_BODY_SNAPSHOT=""; FULL_LOOP_MERGE_PREPARED_BODY_FILE=""; return 0; }
		_retarget_stacked_children_interactive() { return 0; }
		_merge_execute() { printf "%s\n" "merge transport reached"; return 1; }
		_merge_remove_body_snapshot() { return 0; }
		cmd_merge 42 test/repo --allow-parent-close
	' _ "$scripts_dir" 2>&1) || rc=$?
	print_result "parent close override reaches merge transport" \
		"$([[ "$rc" -ne 0 && "$output" == *'merge transport reached'* ]] && printf '0' || printf '1')" "$output"
	return 0
}

_run_prospective_crisscross_cases() {
	test_prospective_todo_crisscross_fetch_guard
	test_prospective_todo_pre_lazy_fetch_env_git
	test_prospective_todo_fetch_credential_routing
	return 0
}

_merge_case_specs() {
	# Order heavier Git/prospective fixtures first so parallel workers avoid tail stragglers.
	printf '%s\n' \
		_run_prospective_crisscross_cases \
		test_prospective_todo_live_fetch_guard \
		test_prospective_todo_merge_guard \
		test_prospective_todo_stale_base_guard \
		test_prospective_todo_base_tip_reader \
		test_prospective_todo_requires_supported_native_git \
		test_checkout_free_publication_readiness_handoff \
		test_todo_duplicate_report_large_baseline \
		test_transient_server_error_recovery \
		test_parent_task_merge_guard \
		test_admin_fallback_signals \
		test_admin_fallback_native_review_handoff \
		test_admin_timeout_reconciles_without_replay \
		test_admin_fallback_blocks_needs_maintainer_review_issue \
		test_admin_fallback_blocks_pending_required_checks \
		test_explicit_admin_no_signaling \
		test_other_error_no_fallback \
		test_late_review_blocks_every_merge_transport \
		test_graphql_rate_limit_rest_fallback \
		test_protected_release_merge_reconciles_matching_lane \
		test_provenance_merge_during_readiness \
		test_qlty_billing_skip_note_is_idempotent \
		test_graphql_rate_limit_cmd_merge_phase_autofile \
		test_graphql_rate_limit_auto_no_rest_fallback \
		test_review_gate_failure_blocks_rest_fallback \
		test_cooldown_gate_failure_reports_cooldown \
		test_local_admission_gate_failure_reports_retry_deadline \
		test_post_verification_read_admission_window \
		test_bounded_local_admission_recovery \
		test_shared_merge_read_admission_recovery \
		test_final_head_sha_read_admission_recovery \
		test_required_checks_use_actual_base \
		test_local_deferral_survives_context_resolution \
		test_exact_check_deferral_preserves_retry_deadline \
		test_nonrequired_check_failure_parity \
		test_auto_review_required_interactive_admin_fallback \
		test_auto_review_required_admin_rejection_handoff \
		test_auto_review_required_headless_no_admin_fallback \
		test_stale_cache_401_retry \
		test_auth_401_detection_avoids_numeric_false_positives \
		test_pr_ready_accepts_prefetched_json \
		test_pr_ready_blocks_nonpassing_rollup \
		test_verified_head_lookup_failure_is_not_reported_as_drift \
		test_post_merge_stale_evidence_retries_fresh_read \
		test_post_merge_unmerged_evidence_fails_closed \
		test_post_merge_api_indeterminate_fails_closed \
		test_wip_draft_takeover_uses_reviewed_pr_title \
		test_gh_prefixed_feature_inherits_commit_category \
		test_gh_prefixed_prose_without_evidence_is_not_guessed \
		test_invalid_squash_title_blocks_before_merge \
		test_non_squash_skips_subject_override \
		test_timeout_sec_fallback_preserves_stdin
	return 0
}

_merge_worker_count() {
	local requested="${AIDEVOPS_TEST_JOBS:-}" detected=""
	if [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	if command -v nproc >/dev/null 2>&1; then
		detected=$(nproc 2>/dev/null || true)
	elif command -v sysctl >/dev/null 2>&1; then
		detected=$(sysctl -n hw.ncpu 2>/dev/null || true)
	fi
	if [[ ! "$detected" =~ ^[1-9][0-9]*$ ]]; then
		detected=4
	fi
	if [[ "$detected" -gt 8 ]]; then
		detected=8
	fi
	printf '%s\n' "$detected"
	return 0
}

_run_single_merge_case() {
	local result_dir="$1"
	local case_fn="$2"
	local rc=0 orig_home="$HOME" orig_tmpdir="${TMPDIR:-}"
	mkdir -p "${result_dir}/home" "${result_dir}/tmp" || return 1
	export HOME="${result_dir}/home"
	export TMPDIR="${result_dir}/tmp"
	TESTS_RUN=0
	TESTS_FAILED=0
	setup_test_env
	"$case_fn" >"${result_dir}/output.log" 2>&1 || rc=$?
	teardown_test_env
	export HOME="$orig_home"
	if [[ -n "$orig_tmpdir" ]]; then
		export TMPDIR="$orig_tmpdir"
	else
		unset TMPDIR
	fi
	printf '%s %s\n' "$TESTS_RUN" "$TESTS_FAILED" >"${result_dir}/counts"
	printf '%s\n' "$rc" >"${result_dir}/rc"
	return 0
}

_aggregate_merge_cases() {
	local suite_root="$1"
	local cases_file="$2"
	local case_count="$3"
	local idx=0 case_dir="" spec="" rc="" c_run=0 c_fail=0
	while [[ "$idx" -lt "$case_count" ]]; do
		idx=$((idx + 1))
		case_dir="${suite_root}/case-${idx}"
		spec=$(sed -n "${idx}p" "$cases_file")
		if [[ -f "${case_dir}/output.log" ]]; then
			cat "${case_dir}/output.log"
		fi
		rc=$(cat "${case_dir}/rc" 2>/dev/null || echo "missing")
		if [[ "$rc" != "0" || ! -f "${case_dir}/counts" ]]; then
			print_result "${spec} (runner exit=${rc})" 1 "case subprocess did not complete cleanly"
			continue
		fi
		read -r c_run c_fail <"${case_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ || ! "$c_fail" =~ ^[0-9]+$ ]]; then
			print_result "${spec} (invalid counts)" 1 "expected positive test count"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

SUITE_ROOT=""

main() {
	if [[ "${1:-}" == "--run-case" ]]; then
		_run_single_merge_case "${2:-}" "${3:-}"
		return $?
	fi

	echo "=== Admin merge fallback signaling tests (t2247) ==="
	echo ""

	local cases_file="" ids_file="" case_count=0 workers=1 idx=0 spec=""
	SUITE_ROOT=$(mktemp -d) || return 1
	trap 'rm -rf -- "${SUITE_ROOT:-}"' EXIT
	cases_file="${SUITE_ROOT}/cases.txt"
	ids_file="${SUITE_ROOT}/cases.ids"
	_merge_case_specs >"$cases_file"
	case_count=$(wc -l <"$cases_file" | tr -d ' ')
	workers=$(_merge_worker_count)
	if [[ "$workers" -gt "$case_count" ]]; then
		workers="$case_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$cases_file")
			_run_single_merge_case "${SUITE_ROOT}/case-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		MERGE_CASES_FILE="$cases_file" \
			MERGE_SELF_SCRIPT="${SCRIPT_DIR}/test-full-loop-merge.sh" \
			MERGE_SUITE_ROOT="$SUITE_ROOT" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$MERGE_CASES_FILE"); bash "$MERGE_SELF_SCRIPT" --run-case "${MERGE_SUITE_ROOT}/case-${idx}" "$spec"' \
			_ <"$ids_file" || true
	fi
	_aggregate_merge_cases "$SUITE_ROOT" "$cases_file" "$case_count"

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
