#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-setup-stats-wave6.sh — Regression tests for GH#42011:
#   - scan_imported_skills content+TTL clean-pass cache
#   - generate-runtime-config.sh AIDEVOPS_RUNTIME_SOURCE_HASH reuse
#   - _cross_repo_person_stats_collect_cached_json single-pass Python cache reader
#   - install-hooks-helper.sh _run_or_skip_hook_self_test fingerprint cache

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT=""

cleanup() {
	[[ -n "$TMP_ROOT" && -d "$TMP_ROOT" ]] && rm -rf "$TMP_ROOT"
	return 0
}
trap cleanup EXIT

TMP_ROOT=$(mktemp -d)

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$label"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi
	return 0
}

test_skill_scan_cache() {
	local home_dir="${TMP_ROOT}/skill-home"
	local agents_dir="${home_dir}/.aidevops/agents"
	local bin_dir="${TMP_ROOT}/skill-bin"
	local count_file="${TMP_ROOT}/skill-scan-count"
	local fail_flag="${TMP_ROOT}/skill-scan-fail"
	local cache_file="${TMP_ROOT}/skill-scan.state"
	mkdir -p "${agents_dir}/configs" "${agents_dir}/scripts" "${agents_dir}/tools/demo" "$bin_dir"
	printf '0\n' >"$count_file"

	cat >"${agents_dir}/configs/skill-sources.json" <<'JSON'
{"skills":[{"name":"demo-skill","local_path":".agents/tools/demo/demo-skill.md"}]}
JSON
	printf '# Demo skill v1\n' >"${agents_dir}/tools/demo/demo-skill.md"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${bin_dir}/skill-scanner"
	chmod +x "${bin_dir}/skill-scanner"
	cat >"${agents_dir}/scripts/security-helper.sh" <<SH
#!/usr/bin/env bash
c=\$(cat "${count_file}")
printf '%s\n' "\$((c + 1))" >"${count_file}"
[[ -f "${fail_flag}" ]] && exit 1
exit 0
SH
	chmod +x "${agents_dir}/scripts/security-helper.sh"

	run_scan() {
		local force="${1:-0}" ttl="${2:-86400}"
		HOME="$home_dir" AIDEVOPS_SKILL_SCAN_CACHE_FILE="$cache_file" \
			AIDEVOPS_FORCE_SKILL_SCAN="$force" AIDEVOPS_SKILL_SCAN_CACHE_TTL="$ttl" \
			bash -c '
				set -euo pipefail
				print_info() { :; }
				print_success() { :; }
				print_warning() { :; }
				print_skip() { :; }
				setup_track_skipped() { :; }
				source "'"${SCRIPT_DIR}/setup/modules/plugins.sh"'"
				_find_skill_scanner_bin() { printf "%s\n" "'"${bin_dir}/skill-scanner"'"; }
				scan_imported_skills
			'
		return $?
	}

	run_scan 0 86400
	assert_eq "skill scan runs on cold cache" "1" "$(cat "$count_file")"
	assert_eq "skill scan writes cache state on pass" "0" "$(test -f "$cache_file" && echo 0 || echo 1)"

	run_scan 0 86400
	assert_eq "skill scan skips on warm unchanged cache" "1" "$(cat "$count_file")"

	touch -t 203001010000 "${agents_dir}/tools/demo/demo-skill.md" "${agents_dir}/scripts/security-helper.sh"
	run_scan 0 86400
	assert_eq "skill scan skips after bundle mtime bump with identical content" "1" "$(cat "$count_file")"

	printf '# Demo skill v2\n' >"${agents_dir}/tools/demo/demo-skill.md"
	run_scan 0 86400
	assert_eq "skill scan re-runs after skill content change" "2" "$(cat "$count_file")"

	run_scan 1 86400
	assert_eq "skill scan honors AIDEVOPS_FORCE_SKILL_SCAN=1" "3" "$(cat "$count_file")"

	run_scan 0 0
	assert_eq "skill scan re-runs when TTL expires" "4" "$(cat "$count_file")"

	touch "$fail_flag"
	run_scan 1 86400
	assert_eq "failed skill scan removes cache state" "1" "$(test -f "$cache_file" && echo 0 || echo 1)"
	return 0
}

test_runtime_source_hash_env() {
	local out=""
	out=$(AIDEVOPS_RUNTIME_SOURCE_HASH="abc123precomputed" bash -c '
		set -euo pipefail
		source "'"${SCRIPT_DIR}/generate-runtime-config.sh"'"
		compute_runtime_source_hash
	')
	assert_eq "compute_runtime_source_hash reuses precomputed hash" "abc123precomputed" "$out"

	local sentinel_out=""
	sentinel_out=$(AIDEVOPS_RUNTIME_SOURCE_HASH="no-cache-99" bash -c '
		set -euo pipefail
		source "'"${SCRIPT_DIR}/generate-runtime-config.sh"'"
		compute_runtime_source_hash
	')
	assert_eq "compute_runtime_source_hash ignores no-cache sentinel" "0" "$([[ "$sentinel_out" != "no-cache-99" && -n "$sentinel_out" ]] && echo 0 || echo 1)"
	return 0
}

test_cached_cross_repo_person_stats() {
	local repo_a="${TMP_ROOT}/repo-a"
	local repo_b="${TMP_ROOT}/repo-b"
	local repo_wt="${TMP_ROOT}/repo-wt"
	local cache_dir="${TMP_ROOT}/ps-cache"
	mkdir -p "$repo_a" "$repo_b" "$cache_dir"

	git -C "$repo_a" init -q
	git -C "$repo_a" remote add origin https://github.com/example/alpha.git
	git -C "$repo_a" config user.email "test@example.com"
	git -C "$repo_a" config user.name "Test"
	printf 'a\n' >"${repo_a}/README.md"
	git -C "$repo_a" add README.md
	git -C "$repo_a" commit -q -m "init"
	git -C "$repo_a" worktree add -q "$repo_wt" -b wt-branch

	git -C "$repo_b" init -q
	git -C "$repo_b" remote add origin git@github.com:example/beta.git

	cat >"${cache_dir}/person-stats-cache-example-alpha.json" <<'JSON'
{"period":"month","data":[{"login":"alice","issues_created":2,"prs_created":3,"prs_merged":3,"commented_on":4}],"partial":false}
JSON

	local out_file="${TMP_ROOT}/cr-out"
	local err_file="${TMP_ROOT}/cr-err"
	PERSON_STATS_CACHE_ONLY=1 PERSON_STATS_JSON_CACHE_DIR="$cache_dir" \
		bash -c '
			set -euo pipefail
			source "'"${SCRIPT_DIR}/contributor-activity-helper-person.sh"'"
			_cross_repo_person_stats_collect_json month "" "'"$repo_wt"'" "'"$repo_b"'"
		' >"$out_file" 2>"$err_file"

	local login=""
	login=$(jq -r '.[0].login // ""' "$out_file")
	assert_eq "cached cross-repo reader resolves worktree slug and reads JSON" "alice" "$login"
	assert_eq "cached cross-repo reader reports REPO_COUNT=2" "0" "$(grep -q '^REPO_COUNT=2$' "$err_file" && echo 0 || echo 1)"
	assert_eq "cached cross-repo reader marks PARTIAL=true when a repo cache is missing" "0" "$(grep -q '^PARTIAL=true$' "$err_file" && echo 0 || echo 1)"
	return 0
}

test_hook_self_test_cache() {
	local hook_dir="${TMP_ROOT}/hooks"
	local cache_file="${hook_dir}/.self-test-verified.sha256"
	local runs_file="${TMP_ROOT}/hook-runs"
	mkdir -p "$hook_dir"
	printf '# hook v1\n' >"${hook_dir}/git_safety_guard.py"
	printf '# life v1\n' >"${hook_dir}/git_safety_lifecycle.py"
	printf '0\n' >"$runs_file"

	run_hook_gate() {
		local force_flag="$1" env_force="$2"
		AIDEVOPS_HOOK_TEST_CACHE_FILE="$cache_file" AIDEVOPS_FORCE_HOOK_VERIFY="$env_force" \
			bash -c '
				set -euo pipefail
				SCRIPT_DIR="'"${SCRIPT_DIR}"'"
				eval "$(sed "/^set -euo pipefail\$/d; /^SCRIPT_DIR=/d; /^# Main\$/,\$ d" "'"${SCRIPT_DIR}/install-hooks-helper.sh"'")"
				HOOKS_DIR="'"${hook_dir}"'"
				HOOK_SCRIPT="'"${hook_dir}/git_safety_guard.py"'"
				_hook_self_test_fingerprint() {
					shasum -a 256 "$HOOK_SCRIPT" "$HOOKS_DIR/git_safety_lifecycle.py" "${SCRIPT_DIR}/canonical-git-command-guard.py" | shasum -a 256 | awk "{print \$1}"
				}
				test_hook() {
					local n
					n=$(cat "'"${runs_file}"'")
					printf "%s\n" "$((n + 1))" >"'"${runs_file}"'"
					return 0
				}
				_run_or_skip_hook_self_test "'"${force_flag}"'"
			' >/dev/null
		return $?
	}

	run_hook_gate false 0
	assert_eq "hook self-test runs on cold cache" "1" "$(cat "$runs_file")"

	run_hook_gate false 0
	assert_eq "hook self-test skips when hook files unchanged" "1" "$(cat "$runs_file")"

	printf '# hook v2\n' >"${hook_dir}/git_safety_guard.py"
	run_hook_gate false 0
	assert_eq "hook self-test re-runs after hook modification" "2" "$(cat "$runs_file")"

	run_hook_gate false 1
	assert_eq "hook self-test honors AIDEVOPS_FORCE_HOOK_VERIFY=1" "3" "$(cat "$runs_file")"

	run_hook_gate true 0
	assert_eq "hook self-test honors --force-install" "4" "$(cat "$runs_file")"
	return 0
}

test_skill_scan_cache
test_runtime_source_hash_env
test_cached_cross_repo_person_stats
test_hook_self_test_cache

printf '\nResults: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
