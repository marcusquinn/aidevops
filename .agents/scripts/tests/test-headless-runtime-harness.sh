#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-headless-runtime-harness.sh - Shared fixtures, case modules and groups
# for the test-headless-runtime-helper*.sh root suites.
#
# Sourced only: each root suite selects its own cases so the affected-tests
# gate runs them in parallel, each under the per-suite timeout (GH#39968).

[[ -n "${_TEST_HEADLESS_RUNTIME_HARNESS_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_HARNESS_LOADED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER_SCRIPT="${SCRIPT_DIR}/../headless-runtime-helper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

# Bypass the aidevops git policy shim for disposable repositories created under
# this test's isolated temporary HOME.
git() {
	command -p git "$@"
	return $?
}

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
ORIGINAL_HOME="${HOME}"

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

# Finish-path fixtures model a run whose runtime launched (GH#37669). Spawn
# intent alone is not launch proof (GH#37708): _hrw_runtime_launch_confirmed
# also needs this invocation's result session ID, so supply a fixture one.
# Not-launched cases set _WORKER_RUNTIME_LAUNCH_STARTED=0 explicitly.
mark_fixture_runtime_launched() {
	_WORKER_RUNTIME_LAUNCH_STARTED=1
	_run_metric_session_id="ses_fixture"
	return 0
}

setup_test_env() {
	local raw_root=""
	raw_root=$(mktemp -d)
	# macOS mktemp returns /var/... (a symlink to /private/var/...); worker
	# lifecycle admission requires a canonical state parent
	# (state-parent-must-be-canonical), so resolve the root physically.
	TEST_ROOT=$(cd "$raw_root" && pwd -P)
	export HOME="${TEST_ROOT}/home"
	# A headless worker running this suite exports its real workspace,
	# lifecycle session and prewarm state; keep fixtures independent of them.
	unset AIDEVOPS_WORKSPACE_DIR AIDEVOPS_TEMP_DIR AIDEVOPS_WORKER_PREWARM_DIR \
		AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID \
		AIDEVOPS_LIFECYCLE_WORKTREE AIDEVOPS_MANAGED_WORKTREE
	# Recovery validates the authoritative issue against the branch name. A real
	# dispatch identity must not override fixture issue numbers or emit terminal
	# lease events for the worker that is running this suite (GH#41048).
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_TARGET_BRANCH \
		AIDEVOPS_DISPATCH_LEASE_TOKEN AIDEVOPS_DISPATCH_LEASE_DEVICE \
		AIDEVOPS_DISPATCH_LEASE_SESSION
	mkdir -p "${HOME}/.aidevops/logs"
	# An unavailable OpenCode executable is now fatal (GH#43651); CI runners
	# have none installed, so provide a minimal v1 stub for default-name lookups.
	mkdir -p "${TEST_ROOT}/stub-bin"
	printf '#!/bin/sh\necho "1.0.0"\n' >"${TEST_ROOT}/stub-bin/opencode"
	chmod +x "${TEST_ROOT}/stub-bin/opencode"
	PATH="${TEST_ROOT}/stub-bin:${PATH}"
	set +e
	# shellcheck source=/dev/null
	source "$HELPER_SCRIPT" >/dev/null 2>&1
	set -e
	mark_fixture_runtime_launched
	return 0
}

teardown_test_env() {
	export HOME="$ORIGINAL_HOME"
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

init_git_worktree() {
	local worktree_dir="$1"
	git -C "$worktree_dir" init -q
	git -C "$worktree_dir" remote add origin "https://github.com/owner/repo.git"
	git -C "$worktree_dir" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
		commit --allow-empty -q -m "initial"
	git -C "$worktree_dir" update-ref refs/remotes/origin/main HEAD
	git -C "$worktree_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
	return 0
}

# shellcheck source=./test-headless-runtime-contract-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-contract-tests.sh"

# shellcheck source=./test-headless-runtime-worktree-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests.sh"

# shellcheck source=./test-headless-runtime-provider-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-provider-tests.sh"

# shellcheck source=./test-headless-runtime-database-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-database-tests.sh"

# shellcheck source=./test-headless-runtime-completion-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-completion-tests.sh"

# shellcheck source=./test-headless-runtime-checkpoint-tests.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-checkpoint-tests.sh"

run_worker_db_persistence_tests() {
	test_seed_worker_db_session_context_copies_only_selected_session
	test_seed_worker_db_session_context_restores_archived_session
	test_seed_worker_db_session_context_restores_from_monthly_segment
	test_seed_worker_db_session_context_rebinds_replacement_worktree
	test_seed_worker_db_session_context_copies_migration_metadata
	test_seed_worker_db_session_context_uses_schema_only_fresh_db
	test_fresh_worker_db_uses_shared_schema_before_launch
	test_seed_worker_db_session_context_vacuums_pruned_backup
	test_seed_worker_db_session_context_copies_complete_graph
	test_merge_worker_db_replaces_complete_session_graph_atomically
	test_fresh_worker_db_initializes_shared_schema_before_session_merge
	test_fresh_worker_isolation_prepares_and_finalizes_first_session
	test_fresh_worker_schema_initialization_replaces_runtime_drift
	test_worker_db_schema_template_seeds_locked_fresh_init
	test_merge_worker_db_maps_columns_by_name
	test_merge_worker_db_rejects_missing_required_destination_column
	test_merge_worker_db_failure_preserves_recovery_db_without_auth
	test_replay_preserved_worker_db_verifies_before_deletion
	test_replay_corrupt_worker_db_quarantines_evidence_and_finalizes_healthy
	test_replay_schema_failure_remains_retryable_without_mutating_evidence
	test_quarantine_worker_db_preserves_existing_metadata
	test_quarantine_worker_db_retries_failed_move
	test_worker_db_replay_lock_recovers_stale_owner_and_waits_for_pid
	test_sync_worker_db_migration_metadata_repairs_prewarmed_project_table
	test_sync_worker_db_migration_metadata_replaces_stale_ledgers
	test_copy_worker_db_migration_ledger_preserves_rows_when_attach_fails
	test_copy_worker_db_migration_ledger_stops_when_schema_query_fails
	test_sync_worker_db_migration_metadata_archives_unrepairable_project_table
	test_sync_worker_db_migration_metadata_preserves_worker_db_when_shared_query_fails
	test_sync_worker_db_migration_metadata_repeated_launch_reaches_seed
	return 0
}

run_private_workload_security_tests() {
	test_private_workload_arguments_are_fail_closed
	test_private_workload_uses_minimal_lifecycle
	test_private_workload_directory_lock_blocks_distinct_sessions
	test_private_workload_lock_is_cross_process_atomic
	test_private_output_filter_removes_content
	test_private_workload_requires_task_complete
	test_model_replay_requires_task_complete
	test_private_workload_skips_persistent_failure_output
	test_sandbox_private_output_avoids_raw_capture
	test_sandbox_passthrough_scopes_provider_env
	test_sandbox_passthrough_rejects_unvalidated_git_config
	test_sandbox_passthrough_accepts_validated_git_auth_contract
	test_triage_sandbox_passthrough_excludes_github_and_worker_authority
	test_model_replay_sandbox_passthrough_is_bounded
	test_model_replay_requires_trusted_runtime_profile
	test_model_replay_rejects_generic_canary
	test_model_replay_captures_concrete_runtime_request_evidence
	test_model_replay_ignores_ambient_variant_defaults
	test_model_replay_never_attaches_to_ambient_server
	test_metric_path_overrides_and_replay_usage_fields
	test_model_replay_does_not_clear_shared_session_state
	test_model_replay_rate_limit_does_not_mutate_shared_backoff
	test_model_replay_skips_shared_oauth_pool_rotation
	test_model_replay_explicit_model_ignores_shared_backoff
	test_model_replay_failures_do_not_mutate_shared_provider_state
	test_public_triage_egress_mode_is_capability_aware
	test_public_triage_always_requires_isolated_sandbox
	test_strict_scoped_auth_rejects_malformed_source
	test_triage_runtime_directory_is_framework_owned_and_empty
	test_ai_research_runtime_directory_stages_inference_only_agent
	test_private_sandbox_passthrough_excludes_parent_credentials
	test_sandbox_passthrough_preserves_gopass_location_for_trusted_workers_only
	test_copy_scoped_opencode_auth_keeps_selected_provider_only
	return 0
}

run_worker_finish_tests() {
	test_release_dispatch_claim_ignores_non_issue_session_key_digits
	test_session_terminal_reconciliation_preserves_null_issue_scope
	test_rate_limit_fast_reconciles_session_blockers
	test_cmd_run_finish_emits_noop_for_zero_output
	test_cmd_run_finish_preserves_terminal_blocked_outcome
	test_blocked_signal_accepts_labelled_outcome_lines
	test_cmd_run_finish_emits_complete_for_real_output
	test_cmd_run_finish_unchanged_continuation_keeps_draft_checkpoint
	test_cmd_run_finish_appends_reconciled_attempt_outcome
	test_cmd_run_finish_rejects_unverified_post_pr_handoff
	test_cmd_run_finish_accepts_verified_post_pr_handoff
	test_permission_finish_failure_recovers_draft_and_runs_cleanup
	test_permission_finish_failure_without_output_releases_and_cleans_up
	test_null_issue_permission_failure_reconciles_terminal_blockers
	test_issue_permission_handoff_skips_post_persistence_reconciliation
	test_post_merge_permission_uses_cleanup_receipt_without_blocking_issue
	test_pre_merge_permission_remains_blocking
	test_begin_worker_runtime_run_refreshes_run_id
	test_internal_opencode_retries_refresh_run_id
	test_reconciled_outcome_persistence_retries
	test_reconciled_outcome_persistence_has_deadline
	test_reconciled_outcome_requires_explicit_issue
	test_cmd_run_finish_emits_complete_when_no_workdir
	test_attempt_orphan_recovery_pr_calls_gh_create
	test_attempt_orphan_recovery_pr_uses_authoritative_worker_issue
	test_ensure_orphan_recovery_rejects_empty_branch
	test_build_orphan_recovery_pr_body_tolerates_missing_publish_flag
	test_cmd_run_finish_orphan_recovery_success_emits_worker_complete
	test_cmd_run_finish_local_unpushed_pushes_and_recovers_pr
	test_handle_worker_branch_orphan_empty_branch_issue_search_is_not_complete
	test_cmd_run_finish_orphan_recovery_failure_emits_branch_orphan
	test_cmd_run_finish_local_unpushed_push_failure_emits_distinct_reason
	test_cmd_run_finish_fail_recovers_branch_orphan_output
	test_cmd_run_finish_fail_closed_issue_without_merged_pr_fails
	test_cmd_run_finish_fail_existing_pr_recovery_remains_complete
	test_cmd_run_finish_fail_confirmed_terminal_state_releases_complete
	test_cmd_run_finish_post_merge_commit_recovers_via_pr
	test_cmd_run_finish_closed_issue_ahead_of_base_recovers_via_pr
	test_cmd_run_finish_post_terminal_push_failure_keeps_worktree_and_comments
	test_post_terminal_recovery_ignores_delivered_and_ambiguous_state
	return 0
}

run_issue_worker_env_contract_tests() {
	test_issue_worker_env_contract_rejects_missing_env
	test_issue_worker_env_contract_rejects_invalid_or_mismatched_issue
	test_issue_worker_env_contract_rejects_missing_worktree
	test_issue_worker_env_contract_accepts_valid_precreated_worktree
	test_triage_env_contract_does_not_require_worker_authority
	test_standalone_prompt_skips_only_prose_issue_classification
	test_standalone_prompt_args_refuse_issue_identity
	return 0
}

run_worker_worktree_ownership_tests() {
	test_worker_worktree_claim_transfers_to_runtime_pid
	test_worker_worktree_claim_reclaims_stale_live_same_task_owner
	test_worker_worktree_claim_claims_after_dead_owner_vacated
	test_worker_worktree_claim_reclaims_dispatch_precreate_owner
	test_worker_worktree_claim_transfers_dispatch_precreate_task_state
	test_worker_worktree_claim_rejects_dispatch_precreate_task_mismatch
	test_worker_worktree_claim_classifies_dispatch_precreate_concurrent_mutation
	test_worker_worktree_continuation_transfers_dirty_same_task_owner
	test_worker_worktree_continuation_transfers_ahead_same_task_owner
	test_worker_worktree_continuation_claims_absent_expected_owner
	test_worker_worktree_continuation_absent_owner_race_fails_closed
	test_worker_worktree_continuation_rejects_unavailable_snapshot
	test_worker_worktree_continuation_classifies_task_mismatch
	test_worker_worktree_continuation_classifies_owner_mismatch
	test_worker_worktree_continuation_classifies_concurrent_mutation
	test_worker_worktree_continuation_classifies_invalid_state
	test_worker_worktree_clean_without_upstream_blocks_local_commits
	test_opencode_lockfile_runtime_drift_restores_and_rebases
	test_opencode_lockfile_real_changes_are_preserved
	test_worker_worktree_claim_classifies_unreclaimed_live_owner
	test_worker_worktree_release_uses_generation_contract
	test_worker_role_context_inherits_matching_pending_permission
	test_worker_prepare_clears_cross_issue_pending_permission
	test_worker_role_context_clears_cross_session_pending_permission
	test_worker_role_context_rejects_legacy_pending_permission
	return 0
}

run_cmd_run_orchestration_tests() {
	test_cmd_run_aborts_issue_worker_before_canary_when_env_missing
	test_cmd_run_preserves_worker_origin_overrides_before_canary
	test_worker_canary_accepts_exact_dispatcher_soft_bypass
	test_cmd_run_aborts_before_canary_when_opencode_pin_repair_fails
	test_cmd_canary_propagates_opencode_pin_repair_failure
	test_cmd_run_clears_triage_worker_authority_and_skips_generic_canary
	test_cmd_run_preserves_validated_ai_research_origin
	test_cmd_run_attempt_loop_preserves_attempt_exit
	test_deleted_launch_cwd_recovers_to_work_dir
	test_detached_worker_log_uses_managed_root
	run_worker_tool_concurrency_tests
	return 0
}

run_runtime_ownership_fence_tests() {
	test_worker_runtime_ownership_fence_rejects_takeover
	test_worker_runtime_ownership_fence_retries_unknown_then_proceeds
	test_worker_runtime_ownership_fence_classifies_persistent_unknown
	test_worker_runtime_ownership_fence_rereads_loss_once
	test_worker_runtime_ownership_fence_unparseable_state_is_unknown
	test_worker_runtime_ownership_unknown_reason_is_classified_at_rc85
	test_direct_pr_runtime_target_fence_uses_exact_head_without_runner
	test_direct_pr_runtime_target_fence_fails_closed
	test_pr_checkpoint_runtime_fence_uses_exact_envelope
	test_linked_issue_pr_repair_allows_trusted_peer_runner
	test_mismatched_pr_repair_contract_fails_closed
	return 0
}

run_private_workload_attempt_identity_tests() {
	test_sensitive_temp_preflight_aborts_before_worker_ownership
	test_external_outcome_identity_survives_private_sanitization
	test_private_sanitization_rejects_mismatched_attempt_state
	test_headless_temp_initialization_preserves_process_scratch
	run_private_workload_security_tests
	return 0
}

# Exercise the real attempt/result/metric chain, not only the classifier API.
test_terminal_attempt_evidence_preserves_classification() {
	local evidence=""
	evidence=$(
		local role="worker" provider="openai" session_key="issue-31676"
		local selected_model="openai/fixture" output_file="${TEST_ROOT}/terminal-evidence.out"
		local permission_request_file="${TEST_ROOT}/terminal-permission.json"
		local work_dir="$TEST_ROOT" metric_work_dir="$TEST_ROOT"
		local _metric_kill_reason="natural" _metric_session_id="" _metric_output_file="" _metric_excerpt_candidate=""
		local resource_sampler_pid="" start_ms=0 end_ms=0 duration_ms=0
		local exit_code=1 status=0 backoff_reason="" backoff_model=""
		local _rl_fast_sentinel="${TEST_ROOT}/terminal-fast"
		_hrw_reconcile_session_permission_blockers() { return 0; }
		attempt_pool_recovery() { return 1; }
		record_provider_backoff() {
			backoff_reason="$2"
			backoff_model="$4"
			return 0
		}
		append_runtime_metric() {
			printf '%s|%s|%s|%s|%s|%s\n' "$5" "$6" "${15}" "${16}" "${18}" "${19}"
			if [[ -f "${13}" ]]; then
				if grep -q 'cause=rate_limit .*provider_status=429' "${13}"; then printf 'classified-diagnostic\n'; fi
				if grep -q 'cause=unknown' "${13}"; then printf 'incorrect-unknown\n'; fi
				if grep -q 'WORKER_BLOCKER_EVIDENCE.*Restore directory access' "${13}"; then printf 'actionable-blocker\n'; fi
			fi
			return 0
		}
		print_info() { return 0; }
		print_warning() { return 0; }
		for exit_code in 1 124; do
			printf '%s\n' 'OpenAI error: You have hit your usage limit. HTTP 429 Too Many Requests' >"$output_file"
			_append_run_attempt_diagnostics
			status=0
			_finish_run_attempt_result || status=$?
			printf 'exit=%s backoff=%s model=%s\n' "$status" "$backoff_reason" "$backoff_model"
		done
		printf 'unexpected local failure\n' >"$output_file"
		_handle_run_result 1 "$output_file" "$role" "$provider" "$session_key" "$selected_model" "$work_dir" || true
		printf 'reset=%s|%s|%s\n' "${_run_result_label:-}" "${_run_provider_status:-}" "${_run_classification_source:-}"
		printf 'OpenAI error: HTTP 429 Too Many Requests\n' >"$output_file"
		_finish_run_attempt_rate_limit_fast || status=$?
		printf 'fast-exit=%s\n' "$status"
		exit_code=0
		printf '%s\n' '{"type":"text","part":{"text":"BLOCKED: Restore directory access before retrying."}}' >"$output_file"
		_append_run_attempt_diagnostics
		_finish_run_attempt_result || status=$?
		printf 'blocked-exit=%s\n' "$status"
	)
	if [[ "$evidence" == *"rate_limit|1|rate_limit|429|trusted_provider|"* &&
		"$evidence" == *"rate_limit|124|rate_limit|429|trusted_provider|"* &&
		"$evidence" == *"classified-diagnostic"* && "$evidence" != *"incorrect-unknown"* &&
		"$evidence" == *"exit=1 backoff=rate_limit model=openai/fixture"* &&
		"$evidence" == *"reset=local_error||default_local"* &&
		"$evidence" == *"rate_limit_fast|0|rate_limit|429|rate_limit_fast_monitor|rate_limit_fast_sentinel"* &&
		"$evidence" == *"fast-exit=80"* && "$evidence" == *"blocked|83|||model_blocked_signal|terminal_blocked"* &&
		"$evidence" == *"actionable-blocker"* && "$evidence" == *"blocked-exit=83"* ]]; then
		print_result "terminal attempts retain provider classification, diagnostics and fast-path parity" 0
	else
		print_result "terminal attempts retain provider classification, diagnostics and fast-path parity" 1 "$evidence"
	fi
	return 0
}

# GH#34556: run the production _detach_worker with a stub launcher as $0 so no
# provider runs. Prints "rc=<n>" plus the launcher's stderr.
_detach_with_stub() {
	local temp_dir="$1"
	local session_key="$2"
	local stub="${TEST_ROOT}/stub launcher"
	local rc=0 out=""
	if [[ ! -x "$stub" ]]; then
		cat >"$stub" <<'STUB'
#!/usr/bin/env bash
printf 'stub-run %s\n' "$*"
: >"$STUB_MARKER"
STUB
		chmod 700 "$stub"
	fi
	# Clear positional args before sourcing so the helper's main sees none.
	out=$(STUB_MARKER="${TEST_ROOT}/stub-spawned" bash -c '
		helper="$1" temp_dir="$2" session_key="$3"
		set --
		source "$helper" >/dev/null 2>&1
		export AIDEVOPS_TEMP_DIR="$temp_dir"
		_dlw_systemd_user_service_available() { return 1; }
		_detach_worker "$session_key" --role worker --detach' "$stub" "$HELPER_SCRIPT" "$temp_dir" "$session_key" 2>&1) || rc=$?
	printf 'rc=%s\n%s\n' "$rc" "$out"
	return 0
}

test_detached_worker_log_uses_managed_root() {
	local root="${TEST_ROOT}/approved logs" out="" second="" path="" path2="" escape_path="" attempt=0 bad_root=""
	local failures=""
	mkdir -p "$root" "${TEST_ROOT}/unwritable"
	chmod 700 "$root"
	chmod 500 "${TEST_ROOT}/unwritable"
	ln -s "$root" "${TEST_ROOT}/linked-root"
	rm -f "${TEST_ROOT}/stub-spawned"
	out=$(_detach_with_stub "$root" "gh34556-key")
	path=$(printf '%s\n' "$out" | sed -n 's/^\[INFO\] Detaching worker (log: \(.*\))$/\1/p')
	for ((attempt = 0; attempt < 50; attempt++)); do
		[[ -s "$path" ]] && grep -q 'Dispatched PID' <<<"$out" && grep -q '^stub-run run --role worker$' "$path" && break
		sleep 0.1
	done
	[[ "$out" == rc=0* && "${path%/*}" == "$root" && "${path##*/}" == worker-gh34556-key.log.* ]] || failures+=" configured-root"
	grep -q '^stub-run run --role worker$' "$path" 2>/dev/null || failures+=" log-content"
	[[ -n "$(find "$path" -perm 600 2>/dev/null)" ]] || failures+=" mode"
	[[ ! -e /tmp/worker-gh34556-key.log ]] || failures+=" host-tmp"
	second=$(_detach_with_stub "$root" "gh34556-key")
	path2=$(printf '%s\n' "$second" | sed -n 's/^\[INFO\] Detaching worker (log: \(.*\))$/\1/p')
	[[ -n "$path2" && "$path2" != "$path" && -f "$path" ]] || failures+=" separate-attempts"
	out=$(_detach_with_stub "$root" "../../escape/x")
	escape_path=$(printf '%s\n' "$out" | sed -n 's/^\[INFO\] Detaching worker (log: \(.*\))$/\1/p')
	[[ -n "$escape_path" && "${escape_path%/*}" == "$root" ]] || failures+=" path-escape"
	sleep 0.3
	rm -f "${TEST_ROOT}/stub-spawned"
	for bad_root in "relative/root" "${TEST_ROOT}/linked-root" "${TEST_ROOT}/unwritable" "${TEST_ROOT}/missing"; do
		second=$(_detach_with_stub "$bad_root" "gh34556-refused")
		[[ "$second" == rc=1* && "$second" == *"log root is unusable"* && "$second" != *"Dispatched PID"* ]] || failures+=" refuse:${bad_root}"
	done
	[[ ! -e "${TEST_ROOT}/stub-spawned" ]] || failures+=" spawned-after-refusal"
	# GH#37718: pulse-side callers have no root yet, so an unset root is
	# initialised from the managed workspace contract instead of refused.
	second=$(_detach_with_stub "" "gh37718-unset")
	path2=$(printf '%s\n' "$second" | sed -n 's/^\[INFO\] Detaching worker (log: \(.*\))$/\1/p')
	[[ "$second" == rc=0* && "${path2%/*}" == "${HOME}/.aidevops/.agent-workspace/tmp" ]] || failures+=" unset-root-init"
	sleep 0.3
	chmod 700 "${TEST_ROOT}/unwritable"
	print_result "detached worker log uses approved managed root, unique private files, and fails before spawn" \
		"$([[ -z "$failures" ]] && printf 0 || printf 1)" "failed:${failures}"
	return 0
}

# _signing_probe_case <name> <gpgsign:true|unset> <signer:ok|fail>
# Prints "<status>:<signer-invoked yes|no>" for one real-git probe run.
_signing_probe_case() {
	local case_name="$1"
	local gpgsign="$2"
	local signer_mode="$3"
	local case_root="${TEST_ROOT}/signing-probe-${case_name}"
	local repo_dir="${case_root}/repo"
	local signer="${case_root}/fake-gpg.sh"
	local marker="${case_root}/signer-invoked"
	local status=0 tree_id="" commit_id=""
	mkdir -p "$repo_dir"
	# Stub OpenPGP signer: records the call, then signs or refuses (an
	# unusable key that cannot sign without a prompt).
	{
		printf '%s\n' '#!/usr/bin/env bash'
		printf ': >%q\n' "$marker"
		if [[ "$signer_mode" == "ok" ]]; then
			printf '%s\n' "printf '\\n[GNUPG:] SIG_CREATED D 1 8 00 0 FIXTURE\\n' >&2" \
				"printf '%s\\n' '-----BEGIN PGP SIGNATURE-----' 'fixture' '-----END PGP SIGNATURE-----'" \
				'exit 0'
		else
			printf '%s\n' 'exit 1'
		fi
	} >"$signer"
	chmod 700 "$signer"
	(
		unset GIT_CONFIG_COUNT
		export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
		git -C "$repo_dir" init -q || exit 2
		git -C "$repo_dir" config user.name "aidevops-test"
		git -C "$repo_dir" config user.email "aidevops-test@example.invalid"
		tree_id=$(git -C "$repo_dir" hash-object -w -t tree --stdin </dev/null) || exit 2
		commit_id=$(git -C "$repo_dir" commit-tree "$tree_id" -m initial </dev/null) || exit 2
		git -C "$repo_dir" update-ref HEAD "$commit_id" || exit 2
		git -C "$repo_dir" config gpg.format openpgp
		git -C "$repo_dir" config gpg.program "$signer"
		git -C "$repo_dir" config user.signingkey FIXTURE
		[[ "$gpgsign" == "true" ]] && git -C "$repo_dir" config commit.gpgsign true
		headless_signing_commit_probe "$repo_dir" 1
	) >/dev/null 2>&1 || status=$?
	printf '%s:%s\n' "$status" "$([[ -f "$marker" ]] && printf yes || printf no)"
	return 0
}

# GH#36515: commit-tree ignores commit.gpgsign, so the worker probe must pass
# -S to prove signing; repositories without required signing stay unsigned.
test_worker_signing_probe_signs_with_real_git() {
	local unusable="" usable="" unsigned=""
	unusable=$(_signing_probe_case unusable true fail)
	usable=$(_signing_probe_case usable true ok)
	unsigned=$(_signing_probe_case unsigned unset fail)
	if [[ "$unusable" == "1:yes" && "$usable" == "0:yes" && "$unsigned" == "0:no" ]]; then
		print_result "worker signing probe signs when required and fails on an unusable key" 0
	else
		print_result "worker signing probe signs when required and fails on an unusable key" 1 \
			"unusable=${unusable} usable=${usable} unsigned=${unsigned}"
	fi
	return 0
}

_non_git_signing_probe_case() {
	local case_name="$1"
	local dir_kind="$2"
	local signer_mode="$3"
	local case_root="${TEST_ROOT}/signing-nongit-${case_name}"
	local target_dir="${case_root}/workspace"
	local global_cfg="${case_root}/gitconfig"
	local signer="${case_root}/fake-gpg.sh"
	local marker="${case_root}/signer-invoked"
	local status=0 kind=""
	mkdir -p "$case_root"
	case "$dir_kind" in
	non-git) mkdir -p "$target_dir" ;;
	broken-worktree)
		mkdir -p "$target_dir"
		printf 'gitdir: %s/missing-gitdir\n' "$case_root" >"${target_dir}/.git"
		;;
	missing) target_dir="${case_root}/does-not-exist" ;;
	esac
	{
		printf '%s\n' '#!/usr/bin/env bash'
		printf ': >%q\n' "$marker"
		if [[ "$signer_mode" == "ok" ]]; then
			printf '%s\n' "printf '\\n[GNUPG:] SIG_CREATED D 1 8 00 0 FIXTURE\\n' >&2" \
				"printf '%s\\n' '-----BEGIN PGP SIGNATURE-----' 'fixture' '-----END PGP SIGNATURE-----'" \
				'exit 0'
		else
			printf '%s\n' 'exit 1'
		fi
	} >"$signer"
	chmod 700 "$signer"
	printf '[user]\n\tname = aidevops-test\n\temail = aidevops-test@example.invalid\n\tsigningkey = FIXTURE\n[gpg]\n\tformat = openpgp\n\tprogram = %s\n[commit]\n\tgpgsign = true\n' "$signer" >"$global_cfg"
	(
		unset GIT_CONFIG_COUNT
		export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$global_cfg"
		headless_signing_commit_probe "$target_dir" 1
	) >/dev/null 2>&1 || status=$?
	if [[ "$status" -ne 0 ]]; then
		kind=$(
			unset GIT_CONFIG_COUNT
			export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$global_cfg"
			_headless_worker_signing_probe_failure_kind "$target_dir" 1
		)
	fi
	printf '%s:%s:%s\n' "$status" "$([[ -f "$marker" ]] && printf yes || printf no)" "${kind:-none}"
	return 0
}

# GH#43787: non-git routine folders use the isolated probe when global signing
# is on, while broken linked worktrees and missing folders keep failing closed.
test_worker_signing_probe_non_git_directory() {
	local usable="" unusable="" broken="" missing=""
	usable=$(_non_git_signing_probe_case usable non-git ok)
	unusable=$(_non_git_signing_probe_case unusable non-git fail)
	broken=$(_non_git_signing_probe_case broken broken-worktree ok)
	missing=$(_non_git_signing_probe_case missing missing ok)
	if [[ "$usable" == "0:yes:none" && "$unusable" == "1:yes:isolated_sign_failed" &&
		"$broken" == "1:no:head_tree_unresolved" && "$missing" == "1:no:worktree_missing" ]]; then
		print_result "worker signing probe uses isolated repo for non-git dirs and keeps broken/missing closed (GH#43787)" 0
	else
		print_result "worker signing probe uses isolated repo for non-git dirs and keeps broken/missing closed (GH#43787)" 1 \
			"usable=${usable} unusable=${unusable} broken=${broken} missing=${missing}"
	fi
	return 0
}

run_failure_evidence_tests() {
	test_fast_rate_limit_classifier_requires_trusted_provider_evidence
	test_fast_rate_limit_monitor_ignores_uuid_metadata
	test_fast_rate_limit_monitor_stops_attributable_429
	test_failure_classifier_records_provenance
	test_terminal_attempt_evidence_preserves_classification
	test_failure_classifier_distinguishes_quota_exhaustion
	test_failure_classifier_distinguishes_anthropic_credit_exhaustion
	test_codex_quota_exhaustion_backoff_and_watchdog
	return 0
}

run_post_pr_handoff_signal_tests() {
	test_post_pr_handoff_completion_signal_is_exact
	test_post_pr_handoff_accepts_labelled_line_forms
	test_private_task_complete_requires_exact_model_text_line
	test_post_pr_handoff_records_distinct_result_label
	return 0
}

run_provider_session_tests() {
	test_provider_sessions_scope_issue_keys_by_repo_slug
	test_provider_sessions_keep_pulse_unscoped
	test_terminal_delivery_release_clears_persisted_session
	test_prepare_attempt_skips_resume_for_merged_recorded_head
	test_routine_session_keys_start_fresh_every_run
	return 0
}

# Tear down the fixture root and report; non-zero when any case failed.
finish_test_run() {
	teardown_test_env
	printf '\nTests run: %d\n' "$TESTS_RUN"
	printf 'Failures: %d\n' "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -eq 0 ]]; then
		return 0
	fi
	return 1
}
