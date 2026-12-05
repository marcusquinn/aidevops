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
	if printf '%s' "$snippet" | grep -qF 'DASHBOARD_ROUTINE_ID' && \
		printf '%s' "$snippet" | grep -qF 'systemctl --user disable --now' && \
		printf '%s' "$snippet" | grep -qF 'daemon-reload'; then
		print_result "repair-safe is gated by r912 and reloads systemd" 0
		return 0
	fi
	print_result "repair-safe is gated by r912 and reloads systemd" 1
	return 0
}

test_script_version_prefers_deployed_agents_version() {
	local snippet
	snippet="$(sed -n '/script_version()/,/^}/p' "$HELPER")"
	if printf '%s' "$snippet" | grep -qF 'SCRIPT_DIR}/../VERSION' && \
		printf '%s' "$snippet" | grep -qF 'SCRIPT_DIR}/../../VERSION'; then
		print_result "script version prefers deployed agents VERSION" 0
		return 0
	fi
	print_result "script version prefers deployed agents VERSION" 1
	return 0
}

main() {
	test_json_check_outputs_expected_keys
	test_rejected_registry_is_reported_as_failure
	test_absent_registry_stays_silent
	test_unavailable_validation_is_reported_as_failure
	test_repair_safe_is_gated_by_r912
	test_script_version_prefers_deployed_agents_version
	if [[ "$failures" -ne 0 ]]; then
		printf 'Tests failed: %s\n' "$failures" >&2
		return 1
	fi
	printf 'All routines-health-helper tests passed\n'
	return 0
}

main "$@"
