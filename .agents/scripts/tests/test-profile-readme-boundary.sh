#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#39344: 31 fixture scenarios; about 470s observed on a loaded macOS host.
# aidevops:suite-timeout=900

set -euo pipefail

export GIT_AUTHOR_NAME="Fixture"
export GIT_AUTHOR_EMAIL="fixture@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=commit.gpgsign
export GIT_CONFIG_VALUE_0=false
# GH#39344: Bash 3.2 ignores -p with -v, so search the default PATH explicitly.
REAL_GIT=$(PATH=$(command -p getconf PATH) command -v git 2>/dev/null || command -v git)
export REAL_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
SOURCE_HELPER="${SCRIPT_DIR}/../profile-readme-helper.sh"
SOURCE_DATA_LIB="${SCRIPT_DIR}/../profile-readme-data-lib.sh"
SOURCE_RENDER_LIB="${SCRIPT_DIR}/../profile-readme-render-lib.sh"
# shellcheck source=./lib/test-helpers.sh
source "${SCRIPT_DIR}/lib/test-helpers.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly RESET='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

TEST_DIR=""

# macOS mktemp returns /var/... (a symlink to /private/var/...); lifecycle state
# requires a canonical parent (state-parent-must-be-canonical), so resolve it.
make_canonical_temp_dir() {
	local raw_dir=""
	local canonical_dir=""
	raw_dir=$(mktemp -d) || return 1
	if ! canonical_dir=$(cd "$raw_dir" && pwd -P); then
		rmdir -- "$raw_dir" || return 1
		return 1
	fi
	printf '%s\n' "$canonical_dir"
	return 0
}

print_result() {
	local test_name="$1"
	local result="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$result" -eq 0 ]]; then
		echo -e "${TEST_GREEN}PASS${RESET} ${test_name}"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo -e "${TEST_RED}FAIL${RESET} ${test_name}"
		if [[ -n "$message" ]]; then
			echo "       ${message}"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi

	return 0
}

print_helper_failure() {
	local test_name="$1"
	local message="$2"
	local output_file="$3"

	print_result "$test_name" 1 "$message"
	if [[ ! -s "$output_file" ]]; then
		echo "       Captured helper output: <empty>"
		return 0
	fi

	echo "       Captured helper output:"
	sed -E \
		-e "s#${TEST_DIR}#<fixture>#g" \
		-e 's#(https?://)[^/@[:space:]]+@#\1<redacted>@#g' \
		"$output_file" |
		while IFS= read -r output_line; do
			printf '       | %s\n' "$output_line"
		done
	return 0
}

install_helper_with_libs() {
	local helper_dir="$1"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	cp "${SOURCE_HELPER}" "${helper_path}"
	chmod +x "${helper_path}"
	# Copy the profile-readme module family as a unit so helper splits cannot
	# leave the isolated fixture without a sourced sub-library.
	cp "${SOURCE_HELPER%/*}"/profile-readme-*-lib.sh "${helper_dir}/" || return 1
	cp "${SOURCE_HELPER%/*}/profile-contribution-chart.py" "${helper_dir}/profile-contribution-chart.py"
	cp "${SOURCE_HELPER%/*}/profile_contribution_data.py" "${helper_dir}/profile_contribution_data.py"
	cp "${SOURCE_HELPER%/*}/profile-harness-usage.py" "${helper_dir}/profile-harness-usage.py"
	chmod +x "${helper_dir}/profile-harness-usage.py"
	cp -R "${SOURCE_HELPER%/*}/profile_harness_metrics" "${helper_dir}/profile_harness_metrics"
	_test_copy_shared_deps "${SOURCE_HELPER%/*}" "${helper_dir}" shared-worktree-registry.sh shared-worktree-create.sh worker-lifecycle-state.sh gh-closing-reference-lib.sh || return 1
	# Stage the same native resolver used by enrollment in an installed runtime.
	local scripts_dir="${helper_dir%/*}/scripts"
	mkdir -p "$scripts_dir" || return 1
	cp "${SOURCE_HELPER%/*}/native_git.py" "$scripts_dir/" || return 1
	# Creation and managed producers need the registry, launcher and Python package.
	local lifecycle_dir="${helper_dir%/*}/worker-lifecycle"
	mkdir -p "$lifecycle_dir" || return 1
	cp "${SOURCE_HELPER%/*}/../worker-lifecycle/worker-registry.py" \
		"${SOURCE_HELPER%/*}/../worker-lifecycle/worker-launch.py" "$lifecycle_dir/" || return 1
	cp -R "${SOURCE_HELPER%/*}/../worker-lifecycle/worker_lifecycle" "$lifecycle_dir/" || return 1
	cp "${SOURCE_HELPER%/*}/audit-worktree-removal-helper.sh" \
		"${SOURCE_HELPER%/*}/audit-worktree-removal-recovery.sh" \
		"${SOURCE_HELPER%/*}/shared-sqlite-backup.sh" \
		"${SOURCE_HELPER%/*}/portable-stat.sh" \
		"${SOURCE_HELPER%/*}/screen-time-interval-engine.py" \
		"${SOURCE_HELPER%/*}/screen_time_interval_common.py" \
		"${SOURCE_HELPER%/*}/screen_time_macos.py" \
		"${SOURCE_HELPER%/*}/screen_time_macos_apps.py" \
		"${SOURCE_HELPER%/*}/screen_time_macos_input.py" \
		"${SOURCE_HELPER%/*}/screen_time_macos_pmset.py" \
		"${SOURCE_HELPER%/*}/screen_time_linux.py" \
		"${SOURCE_HELPER%/*}/screen_time_linux_activity.py" \
		"${SOURCE_HELPER%/*}/screen_time_sources.py" \
		"${SOURCE_HELPER%/*}/screen_time_history.py" "$helper_dir/"
	# Copy the worktree module family as a unit, not a second hand-maintained
	# dependency list that breaks whenever the runtime splits a module.
	cp "${SOURCE_HELPER%/*}"/worktree-*.sh "${SOURCE_HELPER%/*}"/worktree-*.py \
		"${SOURCE_HELPER%/*}"/worktree_*.py "$helper_dir/" || return 1
	# Keep this profile-boundary fixture independent of host /proc visibility.
	# Shared worktree-removal guard behaviour has dedicated tests; this stub proves
	# the profile helper invokes cleanup from the canonical checkout after its
	# publication child exits.
	cat >"${helper_dir}/worktree-helper.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

operation="${1:-}"
target="${2:-}"
[[ "$operation" == "remove" && -n "$target" ]] || exit 1
"${REAL_GIT:?}" worktree remove --force "$target"
exit 0
EOF
	chmod +x "${helper_dir}/worktree-helper.sh"
	return 0
}

write_stub_dependencies() {
	local stub_dir="$1"

	cat >"${stub_dir}/screen-time-helper.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "profile-stats" ]]; then
	printf '%s\n' '{"today_hours":1.0,"week_hours":2.0,"month_hours":3.0,"year_hours":4.0}'
else
	printf '%s\n' '{}'
fi
return 0 2>/dev/null || exit 0
EOF

	cat >"${stub_dir}/contributor-activity-helper.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "session-time" ]]; then
	if [[ " $* " == *" --period profile "* ]]; then
		printf '%s\n' '{"day":{"interactive_human_hours":1.0,"interactive_machine_hours":1.0,"worker_human_hours":2.0,"worker_machine_hours":3.0,"total_human_hours":3.0,"total_machine_hours":4.0,"interactive_sessions":6,"worker_sessions":7},"week":{"interactive_human_hours":1.0,"interactive_machine_hours":1.0,"worker_human_hours":2.0,"worker_machine_hours":3.0,"total_human_hours":3.0,"total_machine_hours":4.0,"interactive_sessions":6,"worker_sessions":7},"28d":{"interactive_human_hours":1.0,"interactive_machine_hours":1.0,"worker_human_hours":2.0,"worker_machine_hours":3.0,"total_human_hours":3.0,"total_machine_hours":4.0,"interactive_sessions":6,"worker_sessions":7},"year":{"interactive_human_hours":1.0,"interactive_machine_hours":1.0,"worker_human_hours":2.0,"worker_machine_hours":3.0,"total_human_hours":3.0,"total_machine_hours":4.0,"interactive_sessions":6,"worker_sessions":7}}'
	else
		printf '%s\n' '{"interactive_human_hours":1.0,"interactive_machine_hours":1.0,"worker_human_hours":2.0,"worker_machine_hours":3.0,"total_human_hours":3.0,"total_machine_hours":4.0,"interactive_sessions":6,"worker_sessions":7}'
	fi
else
	printf '%s\n' '{}'
fi
return 0 2>/dev/null || exit 0
EOF

	chmod +x "${stub_dir}/screen-time-helper.sh" "${stub_dir}/contributor-activity-helper.sh"
	return 0
}

create_profile_repo_fixture() {
	local fixture_home="$1"
	local profile_repo="$2"
	local remote_repo="$3"

	mkdir -p "${fixture_home}/.config/aidevops"
	mkdir -p "${fixture_home}/.aidevops/.agent-workspace/observability"

	cat >"${fixture_home}/.config/aidevops/repos.json" <<EOF
{
  "initialized_repos": [
    {
      "path": "${profile_repo}",
      "slug": "fixture/fixture",
      "priority": "profile",
      "pulse": false,
      "maintainer": "fixture"
    }
  ]
}
EOF

	git init --bare --initial-branch=main "${remote_repo}" >/dev/null
	git init -b main "${profile_repo}" >/dev/null
	git -C "${profile_repo}" remote add origin "${remote_repo}"

	cat >"${profile_repo}/README.md" <<'EOF'
# Fixture Profile

![ManualBadgeA](https://example.com/a.svg)
![ManualBadgeB](https://example.com/b.svg)

Manual preface block that must not be rewritten.

<!-- STATS-START -->
Old stats block
<!-- STATS-END -->

Manual suffix block that must not be rewritten.

## Connect

- Stay in touch

<!-- UPDATED-START -->
Old timestamp
<!-- UPDATED-END -->
EOF

	git -C "${profile_repo}" add README.md
	git -C "${profile_repo}" commit -m "feat: seed fixture readme" >/dev/null
	git -C "${profile_repo}" push -u origin main >/dev/null

	return 0
}

read_remote_readme() {
	local remote_repo="$1"
	local output_file="$2"
	git --git-dir="$remote_repo" show main:README.md >"$output_file"
	return $?
}

strip_dynamic_sections() {
	local file_path="$1"
	awk '
		/<!-- STATS-START -->/ { print; skip_stats = 1; next }
		/<!-- STATS-END -->/ { skip_stats = 0; print; next }
		/<!-- UPDATED-START -->/ { print; skip_updated = 1; next }
		/<!-- UPDATED-END -->/ { skip_updated = 0; print; next }
		!skip_stats && !skip_updated { print }
	' "$file_path"
	return 0
}

test_update_recovers_dirty_profile_publication_worktree() {
	local fixture_mode="${1:-0644}"
	local test_name="legacy profile recovery retains source and canonical files with fixture mode $fixture_mode"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fixture_home="${TEST_DIR}/home"
	local fixture_repo="${TEST_DIR}/profile-repo"
	local fixture_remote="${TEST_DIR}/profile-remote.git"
	local helper_dir="${TEST_DIR}/helper"
	local helper_path="${helper_dir}/profile-readme-helper.sh"
	local refusing_helper="${helper_dir}/refusing-worktree-helper.sh"
	local recovery_root="${TEST_DIR}/recovery"
	local output_file="${TEST_DIR}/update-output"
	local marker_evidence="${TEST_DIR}/marker-evidence"
	local canonical_status_before=""
	local update_rc=0

	mkdir -p "$helper_dir" "$fixture_home"
	install_helper_with_libs "$helper_dir"
	write_stub_dependencies "$helper_dir"
	create_profile_repo_fixture "$fixture_home" "$fixture_repo" "$fixture_remote"
	printf '%s\n' 'unrelated work must survive recovery' >"${fixture_repo}/unrelated-local-work"
	canonical_status_before=$(git -C "$fixture_repo" status --porcelain --untracked-files=all)
	cat >"$refusing_helper" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

target="${2:-}"
[[ -n "$target" ]] || exit 1
git_dir=$(git -C "$target" rev-parse --path-format=absolute --git-dir)
marker_path="${git_dir}/aidevops-profile-publication.json"
resolved_target=$(cd "$target" && pwd -P)
jq -e --arg target "$resolved_target" '
    .schema == "aidevops-profile-publication/v1"
    and .producer == "profile-readme"
    and .worktree_path == $target
' "$marker_path" >/dev/null
# shellcheck source=../shared-constants.sh
source "$(cd "$(dirname "$0")" && pwd)/shared-constants.sh"
if owner_snapshot=$(check_worktree_owner_snapshot "$target"); then
    IFS='|' read -r owner_pid _ _ owner_task _ owner_process_start <<<"$owner_snapshot"
    [[ "$owner_pid" =~ ^[1-9][0-9]*$ && "$owner_task" == "profile-readme" && -n "$owner_process_start" ]]
else
    [[ "$?" -eq 1 ]] || exit 1
    # Managed cleanup releases the completed lease before invoking removal.
    # Its durable receipt must still prove the original creation and completion.
    python3 "$(dirname "$0")/worktree-managed-lifetime.py" proof "$target"
fi
printf 'verified\n' >"$PROFILE_MARKER_EVIDENCE"
printf '%s\n' "recoverable fixture state" >"${target}/.profile-publication-fixture"
# Tracked README permissions follow Git's model: both ordinary and private
# modes must remain recoverable without fixture permission repair.
if [[ "$PROFILE_RECOVERY_FIXTURE_MODE" == "0600" ]]; then
    chmod 0600 "${target}/README.md"
fi
exit 1
EOF
	chmod +x "$refusing_helper"

	HOME="$fixture_home" \
		PATH="${REAL_GIT%/*}:${PATH}:${SOURCE_HELPER%/*}" \
		AIDEVOPS_REPOS_FILE="${fixture_home}/.config/aidevops/repos.json" \
		AIDEVOPS_WORKTREE_BASE_DIR="${TEST_DIR}/worktrees" \
		AIDEVOPS_WORKTREE_TRASH_ROOT="$recovery_root" \
		AIDEVOPS_PROFILE_WORKTREE_HELPER="$refusing_helper" \
		PROFILE_MARKER_EVIDENCE="$marker_evidence" \
		PROFILE_RECOVERY_FIXTURE_MODE="$fixture_mode" \
		bash "$helper_path" update >"$output_file" 2>&1 || update_rc=$?
	# The injected helper supplies legacy evidence only. An archive and a sealed
	# managed run cannot replace registry-authorized retirement of the source.
	if [[ "$update_rc" -eq 0 ]]; then
		print_helper_failure "$test_name" "legacy cleanup unexpectedly succeeded" "$output_file"
		return 0
	fi

	if [[ "$(git -C "$fixture_repo" worktree list --porcelain | grep -c '^worktree ' || true)" != "2" ]] ||
		[[ ! -d "$recovery_root" ]] ||
		! jq -e '.phase == "archived" and .caller == "profile-readme-helper.sh" and .source_removal_outcome == "pending"' \
			"$recovery_root"/.producer-transactions/*/journal.json >/dev/null ||
		[[ "$(cat "$marker_evidence" 2>/dev/null)" != "verified" ]] ||
		[[ "$(git -C "$fixture_repo" status --porcelain --untracked-files=all)" != "$canonical_status_before" ]] ||
		[[ "$(cat "${fixture_repo}/unrelated-local-work")" != 'unrelated work must survive recovery' ]]; then
		print_helper_failure "$test_name" "source or archive missing, false removal receipt, or canonical checkout changed" "$output_file"
		return 0
	fi

	print_result "$test_name" 0
	return 0
}

teardown() {
	if [[ -n "${TEST_DIR}" && -d "${TEST_DIR}" ]]; then
		rm -rf "${TEST_DIR}"
	fi
	TEST_DIR=""
	return 0
}

# shellcheck source=./test-profile-readme-boundary-publication.sh
source "${SCRIPT_DIR}/test-profile-readme-boundary-publication.sh"
# shellcheck source=./test-profile-readme-boundary-markers.sh
source "${SCRIPT_DIR}/test-profile-readme-boundary-markers.sh"
# shellcheck source=./test-profile-readme-boundary-model-usage.sh
source "${SCRIPT_DIR}/test-profile-readme-boundary-model-usage.sh"

_boundary_integration_case_specs() {
	cat <<'EOF'
test_update_recovers_dirty_profile_publication_worktree
test_update_recovers_dirty_profile_publication_worktree 0600
test_update_sweeps_prior_publication_worktrees
test_update_bounds_recovery_with_retained_backlog
test_chart_assets_publish_and_chart_only_changes_are_not_skipped
test_update_preserves_manual_sections
test_update_dry_run_is_canonical_safe
test_update_prepublication_failure_is_canonical_safe
test_internal_override_rejects_canonical_checkout
test_canonical_cleanliness_ignores_untracked_files
test_update_migrates_generated_readme_with_commit_history_chart
test_inject_markers_into_existing_readme
test_diverged_history_recovery
test_default_template_replaced_with_rich_readme
test_default_template_with_existing_markers_replaced
EOF
	return 0
}

_run_boundary_unit_cases() {
	test_archive_capture_python39_zip_compatibility
	teardown
	test_session_time_vars_default_missing_null_values
	teardown
	test_work_with_ai_worker_counts_above_thousand
	teardown
	test_work_with_ai_unavailable_is_not_zero
	teardown
	test_model_usage_renders_activity_metrics_without_costs
	teardown
	test_observability_model_usage_calculates_sessions_and_hours
	teardown
	test_opencode_model_usage_deduplicates_variants_and_rejects_partial_duration
	teardown
	test_jsonl_model_usage_rejects_partial_duration
	teardown
	test_screen_json_paths_are_optional_and_fail_visibly
	teardown
	test_top_apps_batches_jq_processing
	teardown
	test_profile_update_lock_is_bounded
	teardown
	test_all_time_model_usage_prefers_larger_complete_source
	teardown
	test_model_usage_undercut_handles_missing_candidate_model
	teardown
	test_all_time_token_totals_prefers_largest_population
	teardown
	test_token_totals_from_selected_model_population_are_equivalent
	teardown
	test_profile_model_bundle_scans_each_population_once
	teardown
	test_incomplete_observability_keeps_published_model_usage
	teardown
	test_incomplete_session_time_keeps_published_work_section
	teardown
	test_opencode_usage_upper_bound_and_incomplete_warning
	teardown
	test_usage_rollup_message_replays
	teardown
	test_harness_usage_table_and_synthetic_model_filter
	teardown
	test_profile_model_bundle_merges_multi_harness_fixtures
	teardown
	test_multi_harness_failure_preserves_published_google_models
	teardown
	return 0
}

_boundary_case_specs() {
	local mode="$1"
	if [[ "$mode" != "--unit-only" ]]; then
		_boundary_integration_case_specs
	fi
	printf '%s\n' "_run_boundary_unit_cases"
	return 0
}

_boundary_worker_count() {
	local requested="${PROFILE_BOUNDARY_WORKERS:-}"
	local detected=4
	if [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	detected=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
	if ! [[ "$detected" =~ ^[1-9][0-9]*$ ]]; then
		detected=4
	fi
	if [[ "$detected" -gt 8 ]]; then
		detected=8
	fi
	printf '%s\n' "$detected"
	return 0
}

_run_single_boundary_case() {
	local result_dir="$1"
	local case_spec="$2"
	local fn="" arg="" rc=0
	mkdir -p "$result_dir" || return 1
	# Keep lifecycle state dir absent so the registry creates it privately (0700).
	export AIDEVOPS_LIFECYCLE_STATE_DIR="${result_dir}/lifecycle"
	cd "$result_dir" || return 1
	read -r fn arg <<<"$case_spec"
	TESTS_RUN=0
	TESTS_PASSED=0
	TESTS_FAILED=0
	if [[ -n "$arg" ]]; then
		"$fn" "$arg" >"${result_dir}/output.log" 2>&1 || rc=$?
	else
		"$fn" >"${result_dir}/output.log" 2>&1 || rc=$?
	fi
	teardown
	printf '%s %s %s\n' "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED" >"${result_dir}/counts"
	printf '%s\n' "$rc" >"${result_dir}/rc"
	return 0
}

_aggregate_boundary_cases() {
	local suite_root="$1"
	local cases_file="$2"
	local case_count="$3"
	local idx=0 case_dir="" spec="" rc="" c_run=0 c_pass=0 c_fail=0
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
		read -r c_run c_pass c_fail <"${case_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ ]]; then
			print_result "${spec} (zero tests reported)" 1 "expected at least one assertion"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_PASSED=$((TESTS_PASSED + c_pass))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

main() {
	local mode="${1:-all}"
	if [[ "$mode" == "--run-case" ]]; then
		_run_single_boundary_case "${2:-}" "${3:-}"
		return $?
	fi
	if [[ ! -x "${SOURCE_HELPER}" ]]; then
		echo "Helper script not found or not executable: ${SOURCE_HELPER}" >&2
		return 1
	fi
	# Keep managed launches independent of the invoking worktree and registry.
	SUITE_ROOT=$(make_canonical_temp_dir) || return 1
	trap 'rm -rf -- "$SUITE_ROOT"' EXIT
	local cases_file="${SUITE_ROOT}/cases.txt"
	local ids_file="${SUITE_ROOT}/cases.ids"
	local case_count=0 workers=1 idx=0 spec=""
	_boundary_case_specs "$mode" >"$cases_file"
	case_count=$(wc -l <"$cases_file" | tr -d ' ')
	workers=$(_boundary_worker_count)
	if [[ "$workers" -gt "$case_count" ]]; then
		workers="$case_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$cases_file")
			_run_single_boundary_case "${SUITE_ROOT}/case-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		BOUNDARY_CASES_FILE="$cases_file" \
			BOUNDARY_SELF_SCRIPT="${SCRIPT_DIR}/test-profile-readme-boundary.sh" \
			BOUNDARY_SUITE_ROOT="$SUITE_ROOT" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$BOUNDARY_CASES_FILE"); bash "$BOUNDARY_SELF_SCRIPT" --run-case "${BOUNDARY_SUITE_ROOT}/case-${idx}" "$spec"' \
			_ <"$ids_file" || true
	fi
	_aggregate_boundary_cases "$SUITE_ROOT" "$cases_file" "$case_count"

	echo ""
	echo "Tests run: ${TESTS_RUN}"
	echo "Passed:    ${TESTS_PASSED}"
	echo "Failed:    ${TESTS_FAILED}"

	if [[ "${TESTS_FAILED}" -gt 0 ]]; then
		return 1
	fi

	return 0
}

main "$@"
