#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression checks for routines-health-helper.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)" || exit 1
HELPER="${REPO_ROOT}/scripts/routines-health-helper.sh"

failures=0

print_result() {
	local name="$1"
	local status="$2"
	local detail="${3:-}"
	if [[ "$status" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$detail" >&2
		failures=$((failures + 1))
	fi
	return 0
}

test_json_check_outputs_expected_keys() {
	local tmp_home
	local output
	tmp_home="$(mktemp -d)"
	mkdir -p "${tmp_home}/Git/aidevops-routines" "${tmp_home}/.aidevops/agents"
	printf '%s\n' '## Routines' '' '- [x] r901 Supervisor pulse repeat:daily(@09:00)' >"${tmp_home}/Git/aidevops-routines/TODO.md"
	printf '%s\n' '9.9.9' >"${tmp_home}/.aidevops/agents/VERSION"
	output="$(HOME="$tmp_home" "$HELPER" check --json)"
	rm -rf "$tmp_home"
	if [[ "$output" == *'"platform"'* && "$output" == *'"enabled_routines":1'* && "$output" == *'"deployed_version":"9.9.9"'* ]]; then
		print_result "json check outputs expected keys" 0
		return 0
	fi
	print_result "json check outputs expected keys" 1 "$output"
	return 0
}

write_truncated_registry() {
	local todo_file="$1"
	printf '%s\n' '# Routines' '' '## Core Routines (framework-managed)' \
		'- [x] r901 Supervisor pulse repeat:daily(@09:00)' \
		'- [x] r920 Memory audit repeat:daily(@09:00)' '<!-- truncated' >"$todo_file"
	return 0
}

test_rejected_registry_is_reported_as_failure() {
	local tmp_home text_out json_out text_rc=0 json_rc=0
	tmp_home="$(mktemp -d)"
	mkdir -p "${tmp_home}/Git/aidevops-routines" "${tmp_home}/.aidevops/agents"
	write_truncated_registry "${tmp_home}/Git/aidevops-routines/TODO.md"
	text_out="$(HOME="$tmp_home" "$HELPER" explain)" || text_rc=$?
	json_out="$(HOME="$tmp_home" "$HELPER" check --json)" || json_rc=$?
	rm -rf "$tmp_home"
	if [[ "$text_rc" -ne 0 && "$json_rc" -ne 0 &&
		"$text_out" == *'FAILURE: routines registry REJECTED'* &&
		"$text_out" == *'unterminated HTML comment (line 6)'* &&
		"$text_out" == *'Enabled routines: 0 (2 declared'* &&
		"$json_out" == *'"registry":"rejected"'* &&
		"$json_out" == *'"enabled_routines":0'* &&
		"$json_out" == *'"declared_routines":2'* ]]; then
		print_result "rejected registry is reported as failure in text and json" 0
		return 0
	fi
	print_result "rejected registry is reported as failure in text and json" 1 "rc=${text_rc}/${json_rc} ${text_out} ${json_out}"
	return 0
}

test_absent_registry_stays_silent() {
	local tmp_home out rc=0
	tmp_home="$(mktemp -d)"
	mkdir -p "${tmp_home}/Git/aidevops-routines" "${tmp_home}/.aidevops/agents"
	printf '%s\n' '# Project' '' '## Tasks' '- [ ] t1 Something' >"${tmp_home}/Git/aidevops-routines/TODO.md"
	out="$(HOME="$tmp_home" "$HELPER" explain)" || rc=$?
	rm -rf "$tmp_home"
	if [[ "$rc" -eq 0 && "$out" != *'REJECTED'* && "$out" == *'Enabled routines: 0'* ]]; then
		print_result "absent registry stays silent (GH#34169)" 0
		return 0
	fi
	print_result "absent registry stays silent (GH#34169)" 1 "rc=${rc} ${out}"
	return 0
}

test_unavailable_validation_is_reported_as_failure() {
	local tmp_home todo_file text_out json_out text_rc=0 json_rc=0
	tmp_home="$(mktemp -d)"
	mkdir -p "${tmp_home}/Git/aidevops-routines"
	todo_file="${tmp_home}/Git/aidevops-routines/TODO.md"
	write_truncated_registry "$todo_file"
	# A regular file cannot be used as the temporary directory, even as root.
	text_out="$(HOME="$tmp_home" AIDEVOPS_TEMP_DIR="$todo_file" "$HELPER" explain)" || text_rc=$?
	json_out="$(HOME="$tmp_home" AIDEVOPS_TEMP_DIR="$todo_file" "$HELPER" check --json)" || json_rc=$?
	rm -rf "$tmp_home"
	if [[ "$text_rc" -ne 0 && "$json_rc" -ne 0 &&
		"$text_out" == *'FAILURE: routines registry validation unavailable'* &&
		"$text_out" == *'cannot create temporary reasons file'* &&
		"$text_out" == *'Enabled routines: 0 (2 declared but not validated)'* &&
		"$text_out" == *'r920 memory audit routine: unvalidated'* &&
		"$json_out" == *'"registry":"unknown"'* &&
		"$json_out" == *'"enabled_routines":0'* &&
		"$json_out" == *'"declared_routines":2'* ]]; then
		print_result "unavailable validation fails text and json reports" 0
		return 0
	fi
	print_result "unavailable validation fails text and json reports" 1 "rc=${text_rc}/${json_rc} ${text_out} ${json_out}"
	return 0
}

test_repair_safe_is_gated_by_r912() {
	local snippet
	snippet="$(sed -n '/repair_legacy_dashboard_systemd()/,/^}/p' "$HELPER")"
	if grep -qF 'DASHBOARD_ROUTINE_ID' <<<"$snippet" && \
		grep -qF 'systemctl --user disable --now' <<<"$snippet" && \
		grep -qF 'daemon-reload' <<<"$snippet"; then
		print_result "repair-safe is gated by r912 and reloads systemd" 0
		return 0
	fi
	print_result "repair-safe is gated by r912 and reloads systemd" 1
	return 0
}

test_script_version_prefers_deployed_agents_version() {
	local snippet
	snippet="$(sed -n '/script_version()/,/^}/p' "$HELPER")"
	if grep -qF 'SCRIPT_DIR}/../VERSION' <<<"$snippet" && \
		grep -qF 'SCRIPT_DIR}/../../VERSION' <<<"$snippet"; then
		print_result "script version prefers deployed agents VERSION" 0
		return 0
	fi
	print_result "script version prefers deployed agents VERSION" 1
	return 0
}

test_descriptive_and_numeric_ids_counted_without_task_false_positives() {
	local tmp_dir todo_file json_out text_out
	tmp_dir="$(mktemp -d)"
	todo_file="${tmp_dir}/TODO.md"
	cat <<'EOF' >"$todo_file"
# Project

## Tasks
- [x] review PR #42
- [x] refactor helper

## Routines
- [x] r901 Supervisor pulse repeat:daily(@09:00)
- [x] r-adu-copy-refresh Copy refresh repeat:weekly(Mon@09:00)
- [x] r-adu-dhca-carry Carry check repeat:weekly(Fri@10:00)
- [ ] r-disabled Disabled routine repeat:daily(@09:00)
EOF
	printf '%s\n' '- [x] r-no-schedule Missing schedule repeat:' >>"$todo_file"
	json_out="$(HOME="$tmp_dir" ROUTINES_TODO="$todo_file" "$HELPER" check --json)"
	text_out="$(HOME="$tmp_dir" ROUTINES_TODO="$todo_file" "$HELPER" check)"
	rm -rf "$tmp_dir"
	if [[ "$json_out" == *'"registry":"valid"'* &&
		"$json_out" == *'"declared_routines":3'* &&
		"$json_out" == *'"enabled_routines":3'* &&
		"$text_out" == *'- Enabled routines: 3'* ]]; then
		print_result "descriptive and numeric routine IDs counted without task false positives" 0
		return 0
	fi
	print_result "descriptive and numeric routine IDs counted without task false positives" 1 "${json_out} | ${text_out}"
	return 0
}

test_per_repo_routines_from_repos_json() {
	local tmp_home repos_file json_out text_out
	tmp_home="$(mktemp -d)"
	repos_file="${tmp_home}/.config/aidevops/repos.json"
	mkdir -p "${tmp_home}/.config/aidevops" "${tmp_home}/Git/aidevops-routines" \
		"${tmp_home}/Git/project-a" "${tmp_home}/Git/project-disabled" \
		"${tmp_home}/Git/project-no-maint" "${tmp_home}/Git/project-empty" \
		"${tmp_home}/Git/project-symlink"
	printf '%s\n' '## Routines' '' '- [x] r901 Supervisor pulse repeat:daily(@09:00)' >"${tmp_home}/Git/aidevops-routines/TODO.md"
	ln -s "${tmp_home}/Git/aidevops-routines/TODO.md" "${tmp_home}/Git/project-symlink/TODO.md"
	printf '%s\n' '## Routines' '' '- [x] r-adu-copy-refresh Copy refresh repeat:weekly(Mon@09:00)' '- [x] r-adu-dhca-carry Carry check repeat:weekly(Fri@10:00)' >"${tmp_home}/Git/project-a/TODO.md"
	printf '%s\n' '## Routines' '' '- [x] r-ignored Ignored repeat:daily(@09:00)' >"${tmp_home}/Git/project-disabled/TODO.md"
	printf '%s\n' '## Routines' '' '- [x] r-nomaint Ignored repeat:daily(@09:00)' >"${tmp_home}/Git/project-no-maint/TODO.md"
	printf '%s\n' '# Empty' '' '## Tasks' '- [ ] t1 Regular task' >"${tmp_home}/Git/project-empty/TODO.md"
	local tilde='~'
	cat <<EOF >"$repos_file"
{
  "initialized_repos": [
    {"slug": "owner/routines-default", "path": "${tmp_home}/Git/aidevops-routines", "pulse": true},
    {"slug": "owner/project-symlink", "path": "${tmp_home}/Git/project-symlink", "pulse": true},
    {"slug": "owner/project-a", "path": "${tilde}/Git/project-a", "pulse": true},
    {"slug": "owner/project-disabled", "path": "${tmp_home}/Git/project-disabled", "pulse": false},
    {"slug": "owner/project-no-maint", "path": "${tmp_home}/Git/project-no-maint", "pulse": true, "maintenance": false},
    {"slug": "owner/project-empty", "path": "${tmp_home}/Git/project-empty", "pulse": true}
  ]
}
EOF
	json_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check --json)"
	text_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check)"
	rm -rf "$tmp_home"
	if [[ "$json_out" == *'"registry":"valid"'* &&
		"$json_out" == *'"enabled_routines":3'* &&
		"$json_out" == *'"repo":"owner/project-a","registry":"valid","declared_routines":2,"enabled_routines":2'* &&
		"$json_out" != *'project-symlink'* &&
		"$json_out" != *'project-disabled'* &&
		"$json_out" != *'project-no-maint'* &&
		"$text_out" == *'- Enabled routines: 3'* &&
		"$text_out" == *'owner/project-a: 2 enabled'* ]]; then
		print_result "per-repo routines discovered from repos.json without double counting" 0
		return 0
	fi
	print_result "per-repo routines discovered from repos.json without double counting" 1 "${json_out} | ${text_out}"
	return 0
}

test_per_repo_rejected_registry_fails_check() {
	local tmp_home repos_file json_out text_out json_rc=0 text_rc=0 jq_ok=1
	tmp_home="$(mktemp -d)"
	repos_file="${tmp_home}/.config/aidevops/repos.json"
	mkdir -p "${tmp_home}/.config/aidevops" "${tmp_home}/Git/aidevops-routines" "${tmp_home}/Git/project-bad"
	printf '%s\n' '## Routines' '' '- [x] r920 Memory audit repeat:daily(@09:00)' >"${tmp_home}/Git/aidevops-routines/TODO.md"
	printf '%s\n' '## Routines' '' '- [x] r-bad-one Broken repeat:daily(@09:00)' '<!-- truncated' >"${tmp_home}/Git/project-bad/TODO.md"
	cat <<EOF >"$repos_file"
{
  "initialized_repos": [
    {"slug": "owner/project-bad", "path": "${tmp_home}/Git/project-bad", "pulse": true}
  ]
}
EOF
	json_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check --json)" || json_rc=$?
	text_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check)" || text_rc=$?
	rm -rf "$tmp_home"
	if command -v jq >/dev/null 2>&1; then
		if jq -e '
			.registry == "rejected" and
			.declared_routines == 2 and
			.enabled_routines == 1 and
			.r920 == "enabled" and
			(.repos | any(.repo == "owner/project-bad" and .registry == "rejected" and .declared_routines == 1 and .enabled_routines == 0))
		' <<<"$json_out" >/dev/null 2>&1; then
			jq_ok=0
		fi
	elif [[ "$json_out" == *'"registry":"rejected"'* && "$json_out" == *'"declared_routines":2'* && "$json_out" == *'"enabled_routines":1'* ]]; then
		jq_ok=0
	fi
	if [[ "$json_rc" -ne 0 && "$text_rc" -ne 0 && "$jq_ok" -eq 0 &&
		"$text_out" == *'FAILURE: routines registry REJECTED'* &&
		"$text_out" == *'routines in rejected registries will not be dispatched'* &&
		"$text_out" == *'owner/project-bad: rejected (1 declared)'* ]]; then
		print_result "per-repo rejected registry fails check with repo attribution" 0
		return 0
	fi
	print_result "per-repo rejected registry fails check with repo attribution" 1 "rc=${json_rc}/${text_rc} ${json_out} | ${text_out}"
	return 0
}

test_malformed_repos_json_fails_check() {
	local tmp_home repos_file json_out text_out json_rc=0 text_rc=0
	tmp_home="$(mktemp -d)"
	repos_file="${tmp_home}/.config/aidevops/repos.json"
	mkdir -p "${tmp_home}/.config/aidevops" "${tmp_home}/Git/aidevops-routines"
	printf '%s\n' '## Routines' '' '- [x] r901 Supervisor pulse repeat:daily(@09:00)' >"${tmp_home}/Git/aidevops-routines/TODO.md"
	printf '%s\n' '{"initialized_repos": [' >"$repos_file"
	json_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check --json)" || json_rc=$?
	text_out="$(HOME="$tmp_home" ROUTINES_TODO="" REPOS_JSON="$repos_file" "$HELPER" check)" || text_rc=$?
	rm -rf "$tmp_home"
	if [[ "$json_rc" -ne 0 && "$text_rc" -ne 0 &&
		"$json_out" == *'"registry":"unknown"'* &&
		"$json_out" == *'failed to parse repos config'* &&
		"$text_out" == *'FAILURE: routines registry validation unavailable'* ]]; then
		print_result "malformed repos.json fails check instead of silent fallback" 0
		return 0
	fi
	print_result "malformed repos.json fails check instead of silent fallback" 1 "rc=${json_rc}/${text_rc} ${json_out} | ${text_out}"
	return 0
}

main() {
	test_json_check_outputs_expected_keys
	test_rejected_registry_is_reported_as_failure
	test_absent_registry_stays_silent
	test_unavailable_validation_is_reported_as_failure
	test_repair_safe_is_gated_by_r912
	test_script_version_prefers_deployed_agents_version
	test_descriptive_and_numeric_ids_counted_without_task_false_positives
	test_per_repo_routines_from_repos_json
	test_per_repo_rejected_registry_fails_check
	test_malformed_repos_json_fails_check
	if [[ "$failures" -ne 0 ]]; then
		printf 'Tests failed: %s\n' "$failures" >&2
		return 1
	fi
	printf 'All routines-health-helper tests passed\n'
	return 0
}

main "$@"
