#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-pre-dispatch-validator.sh — Test harness for pre-dispatch-validator-helper.sh (GH#19118)
#
# Tests:
#   test_ratchet_down_falsified     — validator returns exit 10 when scan reports no proposals
#   test_ratchet_down_legitimate    — validator returns exit 0 when scan reports proposals
#   test_unregistered_generator     — issue without marker returns exit 0
#   test_validator_error            — scan fails unexpectedly → exit 20
#   test_bypass_env_var             — AIDEVOPS_SKIP_PREDISPATCH_VALIDATOR=1 → exit 0
#   test_zero_progress_meta_recovered_blocks_dispatch — recovered meta issue → exit 10
#   test_zero_progress_meta_active_allows_dispatch    — active meta issue → exit 0
#   test_complexity_stall_recovered_blocks_dispatch   — resumed throughput → exit 10
#   test_complexity_stall_active_allows_dispatch      — zero throughput → exit 0

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER_SCRIPT="${SCRIPT_DIR}/../pre-dispatch-validator-helper.sh"

# GH#38192: under macOS /bin/bash 3.2, the first test subshell that sources
# shared-constants.sh hits its Bash 4 re-exec guard, which execs this whole
# suite again inside that subshell with output discarded. The subshell then
# exits 0 and scope-gate cases see rc=0. Let the guard re-exec the suite once,
# here, before any test runs; no redirect, since exec would inherit it. Bash 4+
# skips this block.
if [[ "${BASH_VERSINFO[0]:-0}" -lt 4 ]]; then
	# shellcheck source=../shared-constants.sh
	source "${SCRIPT_DIR}/../shared-constants.sh" || true
fi

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

# ---------------------------------------------------------------------------
# Test framework helpers
# ---------------------------------------------------------------------------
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

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE="${TEST_ROOT}/gh-secondary-cooldown.json"
	return 0
}

teardown_test_env() {
	unset PULSE_STATS_FILE
	unset AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Stub factories
# ---------------------------------------------------------------------------

# Create a `gh` stub that returns a specific issue body.
create_gh_stub_with_body() {
	local issue_body_file="$1"

	cat >"${TEST_ROOT}/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
set -euo pipefail

# gh api repos/<slug>/issues/<num> --jq '.body // ""'
if [[ "${1:-}" == "api" ]] && printf '%s' "${2:-}" | grep -qE '/issues/[0-9]+$'; then
	# Output a JSON object with the body from the file
	body_file="BODY_FILE_PLACEHOLDER"
	body=$(cat "$body_file" 2>/dev/null || echo "")
	printf '{"body": "%s"}\n' "$(printf '%s' "$body" | sed 's/"/\\"/g; s/\n/\\n/g')"
	exit 0
fi

# gh issue comment / gh issue close — succeed silently
if [[ "${1:-}" == "issue" ]]; then
	exit 0
fi

printf 'unsupported gh invocation in test stub: %s\n' "$*" >&2
exit 1
GHEOF

	# Replace the placeholder with the actual path
	sed -i "s|BODY_FILE_PLACEHOLDER|${issue_body_file}|g" "${TEST_ROOT}/bin/gh"
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

# Create a `gh` stub that returns a body with a ratchet-down generator marker.
# Uses a Python-based stub for reliable JSON escaping.
create_gh_stub_ratchet_body() {
	local marker_present="${1:-true}"

	local body_file="${TEST_ROOT}/issue_body.txt"
	if [[ "$marker_present" == "true" ]]; then
		printf '<!-- aidevops:generator=ratchet-down -->\n## Automated ratchet-down (t1913)\n' >"$body_file"
	else
		printf '## Some issue without a generator marker\n' >"$body_file"
	fi

	# Create a gh stub that uses python3 to safely JSON-encode the body
	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

# gh api repos/<slug>/issues/<num> with --jq '.body // ""'
if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	# Use --jq style: the helper calls gh api ... --jq '.body // ""'
	# so our stub must handle both "output the raw json" and "output the jq result"
	# We output the body directly as a JSON-encoded string
	body_file="${body_file}"
	python3 -c "
import json, sys
body = open('${body_file}').read()
# When --jq is used, gh outputs the jq result directly (unquoted string)
# Simulate that by printing the raw body
sys.stdout.write(body)
" 2>/dev/null
	exit 0
fi

# gh issue comment / gh issue close — succeed silently
if [[ "\${1:-}" == "issue" ]]; then
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

# Create a `gh` stub for generated implementation-brief scope preflight tests.
create_gh_stub_generated_brief_body() {
	local body="$1"
	local body_file="${TEST_ROOT}/issue_body.txt"
	printf '%s\n' "$body" >"$body_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	cat "${body_file}"
	exit 0
fi

printf 'unexpected gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

create_gh_stub_zero_progress_body() {
	local permission_value="${1:-write}"
	local body_file="${TEST_ROOT}/issue_body.txt"
	printf '<!-- merge-stuck:zero-progress -->\n## What\nZero-progress meta issue.\n' >"$body_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	python3 -c "import sys; sys.stdout.write(open('${body_file}').read())" 2>/dev/null
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && [[ "\${2:-}" == "user" ]]; then
	printf 'marcusquinn\n'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$*" | grep -qE '/repos/.*/collaborators/marcusquinn/permission'; then
	printf 'HTTP/2.0 200 OK\n\n{"permission":"${permission_value}"}\n'
	exit 0
fi

if [[ "\${1:-}" == "issue" ]]; then
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

create_gh_stub_complexity_stall_body() {
	local recent_closures="$1"
	local permission_value="${2:-write}"
	local body_file="${TEST_ROOT}/issue_body.txt"
	local actions_file="${TEST_ROOT}/gh-actions.log"
	printf '<!-- aidevops:generator=complexity-stall-sweep stall_hours=6 -->\n## Simplification debt stall\n' >"$body_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	python3 -c "import sys; sys.stdout.write(open('${body_file}').read())" 2>/dev/null
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && [[ "\${2:-}" == "graphql" ]]; then
	printf '%s\n' '${recent_closures}'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && [[ "\${2:-}" == "user" ]]; then
	printf 'marcusquinn\n'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$*" | grep -qE '/repos/.*/collaborators/marcusquinn/permission'; then
	printf 'HTTP/2.0 200 OK\n\n{"permission":"${permission_value}"}\n'
	exit 0
fi

if [[ "\${1:-}" == "issue" ]]; then
	printf '%s\n' "\$*" >>'${actions_file}'
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

write_zero_progress_stats() {
	local gauge_value="$1"
	export PULSE_STATS_FILE="${TEST_ROOT}/pulse-stats.json"
	printf '{"gauges":{"pulse_merge_zero_progress_cycles":{"value":%s}}}\n' "$gauge_value" >"$PULSE_STATS_FILE"
	return 0
}

# Create a `complexity-scan-helper.sh` stub with configurable ratchet-check output.
create_scan_stub() {
	local mode="$1" # "no-proposals", "proposals", "error"

	cat >"${TEST_ROOT}/bin/complexity-scan-helper.sh" <<SCANEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "ratchet-check" ]]; then
	case "${mode}" in
		no-proposals)
			printf 'No ratchet-down available: all thresholds within gap of 5\n'
			exit 1
			;;
		proposals)
			printf 'FUNCTION_COMPLEXITY_THRESHOLD 120 → 110\n'
			exit 0
			;;
		error)
			printf '' >&2
			exit 2
			;;
	esac
fi

printf 'unsupported subcommand: %s\n' "\$*" >&2
exit 1
SCANEOF
	chmod +x "${TEST_ROOT}/bin/complexity-scan-helper.sh"
	return 0
}

# Create a `git` stub that simulates a successful shallow clone.
create_git_stub() {
	local mode="${1:-success}"

	cat >"${TEST_ROOT}/bin/git" <<GITEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "clone" ]]; then
	# Find the target directory (last non-flag argument)
	_target=""
	for _arg in "\$@"; do
		[[ "\$_arg" == --* ]] && continue
		_target="\$_arg"
	done
	if [[ "${mode}" == "success" ]]; then
		mkdir -p "\$_target"
		exit 0
	else
		printf 'fatal: repository not found\n' >&2
		exit 128
	fi
fi

# Pass-through for other git commands
"$TEST_NATIVE_GIT" "\$@"
GITEOF
	chmod +x "${TEST_ROOT}/bin/git"
	return 0
}

# Create a stub complexity-scan-helper.sh and export COMPLEXITY_SCAN_HELPER
# so the validator function uses it (via the env-override path).
setup_scan_stub_at_helper_path() {
	local mode="$1"
	create_scan_stub "$mode"
	export COMPLEXITY_SCAN_HELPER="${TEST_ROOT}/bin/complexity-scan-helper.sh"
	return 0
}

create_gh_stub_review_feedback() {
	local mode="$1"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

args="\$*"
mode="${mode}"

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	if printf '%s' "\$args" | grep -qF '.body // ""'; then
		case "\$mode" in
			extended-extension) printf 'quality debt kotlin coroutine app/src/MainActivity.kt\n' ;;
			review-followup-label) printf 'review followup changelog fixed \`docs/CHANGELOG.md:18\`\n' ;;
			source-review-scanner-label) printf 'review scanner changelog fixed \`docs/CHANGELOG.md:18\`\n' ;;
			whole-word) printf 'quality debt rate cache .agents/scripts/worker.sh\n' ;;
			version-directory) printf 'quality debt setup rollout v3.14.93/setup.sh\n' ;;
			*) printf 'unsupported review-feedback mode: %s\n' "\$mode" >&2; exit 1 ;;
		esac
		exit 0
	fi
	case "\$mode" in
		review-followup-label) printf '2026-05-07T00:00:00Z\tReview followup supersession test\treview-followup,source:review-scanner\n' ;;
		source-review-scanner-label) printf '2026-05-07T00:00:00Z\tReview followup supersession test\tsource:review-scanner\n' ;;
		*) printf '2026-05-07T00:00:00Z\tquality-debt supersession test\tquality-debt,source:review-feedback\n' ;;
	esac
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$args" | grep -qF 'search/issues'; then
	printf '99\n'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$args" | grep -qE 'pulls/99/files'; then
	if printf '%s' "\$args" | grep -qF '.[].filename'; then
		case "\$mode" in
			extended-extension) printf 'app/src/MainActivity.kt\n' ;;
			review-followup-label|source-review-scanner-label) printf 'docs/CHANGELOG.md\n' ;;
			whole-word) printf '.agents/scripts/worker.sh\n' ;;
			version-directory) printf 'v3.14.93/setup.sh\n' ;;
			*) printf 'unsupported review-feedback mode: %s\n' "\$mode" >&2; exit 1 ;;
		esac
	else
		case "\$mode" in
		extended-extension)
			printf 'app/src/MainActivity.kt\nfix kotlin coroutine reliability\n'
			;;
		review-followup-label|source-review-scanner-label)
			printf 'docs/CHANGELOG.md\nmove changelog entries to fixed section\n'
			;;
		whole-word)
			printf '.agents/scripts/worker.sh\ngenerate cache output\n'
			;;
		version-directory)
			printf 'v3.14.93/setup.sh\nfix setup rollout quality debt\n'
			;;
		*)
			printf 'unsupported review-feedback mode: %s\n' "\$mode" >&2
			exit 1
			;;
		esac
	fi
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/pulls/99\$'; then
	case "\$mode" in
		extended-extension)
			printf '2026-05-08T00:00:00Z\tGH#47: fix kotlin coroutine reliability\tUpdates mobile handling\n'
			;;
		review-followup-label|source-review-scanner-label)
			printf '2026-05-08T00:00:00Z\tdocs: clean up changelog duplicates\tMoves changelog fixes under Fixed. Refs #50 #51\n'
			;;
		whole-word)
			printf '2026-05-08T00:00:00Z\tgenerate cache output\tUpdates cache handling\n'
			;;
		version-directory)
			printf '2026-05-08T00:00:00Z\tGH#49: fix setup rollout quality debt\tUpdates setup handling\n'
			;;
		*)
			printf 'unsupported review-feedback mode: %s\n' "\$mode" >&2
			exit 1
			;;
	esac
	exit 0
fi

if [[ "\${1:-}" == "issue" ]]; then
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

create_gh_stub_routed_review_feedback() {
	local candidate_merged_at="$1"
	local candidate_file="$2"
	local issue_metadata_mode="${3:-normal}"
	local actions_file="${TEST_ROOT}/review-actions.log"
	: >"$actions_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

args="\$*"
actions_file="${actions_file}"

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/47\$'; then
	if printf '%s' "\$args" | grep -qF '.body // ""'; then
		if [[ '${issue_metadata_mode}' == "empty-payload" ]]; then
			cat <<'BODYEOF'
Original implementation task.
<!-- feedback-route:start:review:PR73:SHAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:EVIDENCEfixture -->
<!-- feedback-route:complete:review:PR73:SHAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:EVIDENCEfixture -->
BODYEOF
		else
			cat <<'BODYEOF'
Original implementation task mentions broad overlay config work in TODO.md and todo/missions/example/mission.md.
<!-- feedback-route:start:review:PR73:SHAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:EVIDENCEfixture -->
## Review Feedback routed from PR #73 (t2093)

### Finding

The permission boundary escape remains in src/runtime-guard.sh:42; enforce the restricted capability guard.
<!-- feedback-route:complete:review:PR73:SHAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:EVIDENCEfixture -->
BODYEOF
		fi
	else
		case '${issue_metadata_mode}' in
		metadata-failure)
			exit 1
			;;
		missing-created)
			printf '\tOriginal implementation task\t\n'
			;;
		*)
			printf '2026-05-07T00:00:00Z\tOriginal implementation task\t\n'
			;;
		esac
	fi
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/pulls/73\$'; then
	if [[ '${issue_metadata_mode}' == "source-metadata-failure" ]]; then
		exit 1
	fi
	printf 'closed||2026-05-09T00:00:00Z\n'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$args" | grep -qE 'pulls/73/reviews'; then
	if [[ '${issue_metadata_mode}' == "review-sha-mismatch" ]]; then
		printf 'CHANGES_REQUESTED\t2026-05-08T12:00:00Z\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
	else
		printf 'CHANGES_REQUESTED\t2026-05-08T12:00:00Z\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
	fi
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$args" | grep -qF 'search/issues'; then
	printf '99\n'
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\$args" | grep -qE 'pulls/99/files'; then
	if printf '%s' "\$args" | grep -qF '.[].filename'; then
		printf '%s\n' '${candidate_file}'
	else
		printf '%s\npermission boundary escape restricted capability guard\n' '${candidate_file}'
	fi
	exit 0
fi

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/pulls/99\$'; then
	printf '%s\tfix permission boundary escape\tenforce restricted capability guard\n' '${candidate_merged_at}'
	exit 0
fi

if [[ "\${1:-}" == "issue" ]]; then
	printf '%s\n' "\$args" >>"\$actions_file"
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

create_gh_stub_function_complexity_duplicate() {
	local body_file="${TEST_ROOT}/issue_body.txt"
	local actions_file="${TEST_ROOT}/gh-actions.log"
	# shellcheck disable=SC2016 # literal generated issue body
	printf '<!-- aidevops:generator=function-complexity-sweep cited_file=packages/gui-web/src/InventorySurfaces.tsx smell_count=3 -->\n## Qlty Maintainability\n\n### Files Scope\n\n- EDIT: `packages/gui-web/src/InventorySurfaces.tsx`\n' >"$body_file"
	: >"$actions_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

args="\$*"

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	python3 -c "import sys; sys.stdout.write(open('${body_file}').read())" 2>/dev/null
	exit 0
fi

if [[ "\${1:-}" == "issue" && "\${2:-}" == "list" ]] && printf '%s' "\$args" | grep -qF 'cited_file=packages/gui-web/src/InventorySurfaces.tsx'; then
	printf '25757\tstatus:available,function-complexity-debt\n25778\tstatus:available,function-complexity-debt\n'
	exit 0
fi

if [[ "\${1:-}" == "issue" && ( "\${2:-}" == "comment" || "\${2:-}" == "close" ) ]]; then
	printf '%s\n' "\$args" >>'${actions_file}'
	exit 0
fi

printf 'unsupported gh invocation: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

create_gh_stub_function_complexity_missing_cited_file() {
	local body_file="${TEST_ROOT}/issue_body.txt"
	printf '<!-- aidevops:generator=function-complexity-sweep smell_count=3 -->\n## Qlty Maintainability\n' >"$body_file"

	cat >"${TEST_ROOT}/bin/gh" <<GHEOF
#!/usr/bin/env bash
set -euo pipefail

if [[ "\${1:-}" == "api" ]] && printf '%s' "\${2:-}" | grep -qE '/issues/[0-9]+\$'; then
	python3 -c "import sys; sys.stdout.write(open('${body_file}').read())" 2>/dev/null
	exit 0
fi

printf 'unexpected gh invocation for missing cited_file test: %s\n' "\$*" >&2
exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

# test_ratchet_down_falsified — stub scan returns "No ratchet-down available"
# Expected: validator exits 10
test_ratchet_down_falsified() {
	setup_test_env
	create_gh_stub_ratchet_body "true"
	create_git_stub "success"
	setup_scan_stub_at_helper_path "no-proposals"

	local rc=0
	"$HELPER_SCRIPT" validate "42" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "ratchet_down_falsified exits 10" 0
	else
		print_result "ratchet_down_falsified exits 10" 1 "Expected exit 10, got ${rc}"
	fi

	teardown_test_env
	return 0
}

# test_ratchet_down_legitimate — stub scan returns real proposals
# Expected: validator exits 0
test_ratchet_down_legitimate() {
	setup_test_env
	create_gh_stub_ratchet_body "true"
	create_git_stub "success"
	setup_scan_stub_at_helper_path "proposals"

	local rc=0
	"$HELPER_SCRIPT" validate "43" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "ratchet_down_legitimate exits 0" 0
	else
		print_result "ratchet_down_legitimate exits 0" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

# test_unregistered_generator — issue body without any generator marker
# Expected: validator exits 0 (unregistered generator fallback)
test_unregistered_generator() {
	setup_test_env
	create_gh_stub_ratchet_body "false"

	local rc=0
	"$HELPER_SCRIPT" validate "44" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "unregistered_generator exits 0" 0
	else
		print_result "unregistered_generator exits 0" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

# test_validator_error — stub scan fails with non-zero and empty output
# Expected: validator exits 20
test_validator_error() {
	setup_test_env
	create_gh_stub_ratchet_body "true"
	create_git_stub "success"
	setup_scan_stub_at_helper_path "error"

	local rc=0
	"$HELPER_SCRIPT" validate "45" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 20 ]]; then
		print_result "validator_error exits 20" 0
	else
		print_result "validator_error exits 20" 1 "Expected exit 20, got ${rc}"
	fi

	teardown_test_env
	return 0
}

# test_bypass_env_var — AIDEVOPS_SKIP_PREDISPATCH_VALIDATOR=1
# Expected: exits 0 regardless of issue content
test_bypass_env_var() {
	setup_test_env
	create_gh_stub_ratchet_body "true"
	create_git_stub "success"
	setup_scan_stub_at_helper_path "no-proposals"

	local rc=0
	AIDEVOPS_SKIP_PREDISPATCH_VALIDATOR=1 "$HELPER_SCRIPT" validate "46" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "bypass_env_var exits 0" 0
	else
		print_result "bypass_env_var exits 0" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_generated_implementation_brief_without_scope_blocks_dispatch() {
	setup_test_env
	# shellcheck disable=SC2016 # literal generated issue body
	create_gh_stub_generated_brief_body '<!-- aidevops:generator=example-gate cited_file=.agents/scripts/example.sh -->
## What
Implement the generated repair.'

	local rc=0 output=""
	output=$("$HELPER_SCRIPT" validate "31238" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 40 ]] && [[ "$output" == *"brief-defect"* ]] && [[ "$output" == *"Files Scope"* ]]; then
		print_result "generated implementation brief without scope blocks before dispatch" 0
	else
		print_result "generated implementation brief without scope blocks before dispatch" 1 "Expected typed exit 40, got ${rc}: ${output}"
	fi

	teardown_test_env
	return 0
}

test_generated_implementation_brief_with_scope_allows_dispatch() {
	setup_test_env
	# shellcheck disable=SC2016 # literal generated issue body
	create_gh_stub_generated_brief_body '<!-- aidevops:generator=example-gate cited_file=.agents/scripts/example.sh -->
### Files Scope

- EDIT: `.agents/scripts/example.sh`'

	local rc=0
	"$HELPER_SCRIPT" validate "31238" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "generated implementation brief with scope remains dispatchable" 0
	else
		print_result "generated implementation brief with scope remains dispatchable" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_dependabot_intake_without_scope_blocks_before_worker() {
	setup_test_env
	create_gh_stub_generated_brief_body '<!-- aidevops:dependabot-pr-intake repo=marcusquinn/aidevops pr=31609 -->
## Dependabot PR worker intake
Inspect and repair the dependency update.'

	local rc=0 output=""
	output=$("$HELPER_SCRIPT" validate "31652" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 40 ]] && [[ "$output" == *"brief-defect"* ]]; then
		print_result "malformed Dependabot intake blocks before worker launch" 0
	else
		print_result "malformed Dependabot intake blocks before worker launch" 1 "Expected typed exit 40, got ${rc}: ${output}"
	fi

	teardown_test_env
	return 0
}

test_dependabot_intake_with_scope_allows_dispatch() {
	setup_test_env
	# shellcheck disable=SC2016 # Literal Markdown code span in fixture.
	create_gh_stub_generated_brief_body '<!-- aidevops:dependabot-pr-intake repo=marcusquinn/aidevops pr=31609 -->
### Files Scope

- EDIT: `.github/workflows/code-quality.yml`'

	local rc=0
	"$HELPER_SCRIPT" validate "31652" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "Dependabot intake with canonical scope remains dispatchable" 0
	else
		print_result "Dependabot intake with canonical scope remains dispatchable" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_planning_only_generated_brief_without_scope_allows_dispatch() {
	setup_test_env
	# shellcheck disable=SC2016 # literal generated issue body
	create_gh_stub_generated_brief_body '<!-- aidevops:generator=example-gate cited_file=.agents/scripts/example.sh -->
## Plan
Planning-only: document options; no code changes.'

	local rc=0
	"$HELPER_SCRIPT" validate "31238" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "planning-only generated brief is not treated as implementation" 0
	else
		print_result "planning-only generated brief is not treated as implementation" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_auto_dispatch_preclaim_scope_contract() {
	# shellcheck disable=SC2016 # literal Markdown fixture
	local rc=0 body='## What
Implement the repair.

## Files
- EDIT: `src/repair.sh`'
	"$HELPER_SCRIPT" scope-check 32531 "$body" 1 >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 40 ]]; then
		print_result "interactive auto-dispatch legacy Files cannot pass pre-claim scope" 0
	else
		print_result "interactive auto-dispatch legacy Files cannot pass pre-claim scope" 1 "rc=${rc}"
	fi
	if "$HELPER_SCRIPT" scope-check 32531 "$body" 0 >/dev/null 2>&1; then
		print_result "non-auto untagged brief retains legacy validation behavior" 0
	else
		print_result "non-auto untagged brief retains legacy validation behavior" 1
	fi
	if "$HELPER_SCRIPT" scope-check 32531 $'Planning-only: no code changes' 1 >/dev/null 2>&1 &&
		"$HELPER_SCRIPT" scope-check 32531 $'### Files Scope\n- EDIT: `src/repair.sh`' 1 >/dev/null 2>&1 &&
		"$HELPER_SCRIPT" scope-check 32531 $'## Files Scope\n- `src/repair.sh`' 1 >/dev/null 2>&1; then
		print_result "planning briefs and both canonical scope formats remain eligible" 0
	else
		print_result "planning briefs and both canonical scope formats remain eligible" 1
	fi
	local consol=$'## Consolidation target: #1\n\n- **No PR is required.** This is an operational task.\n\n<!-- aidevops:generator=function-complexity-sweep cited_file=src/a.sh -->\nrequires-secrets: FOO\n'
	local crc=0 nrc=0 lrc=0
	"$HELPER_SCRIPT" scope-check 33838 "$consol" 1 "consolidation-task,auto-dispatch" >/dev/null 2>&1 || crc=$?
	"$HELPER_SCRIPT" scope-check 33838 "$consol" 1 "auto-dispatch" >/dev/null 2>&1 || lrc=$?
	"$HELPER_SCRIPT" scope-check 33838 $'## What\nimplement' 1 "consolidation-task" >/dev/null 2>&1 || nrc=$?
	if [[ "$crc" -eq 0 && "$lrc" -eq 40 && "$nrc" -eq 40 ]]; then
		print_result "operational consolidation packets bypass scope only when authenticated and shaped" 0
	else
		print_result "operational consolidation packets bypass scope only when authenticated and shaped" 1 "crc=${crc} lrc=${lrc} nrc=${nrc}"
	fi
	return 0
}

# GH#35345: glob-only canonical scopes must reach every shared presence gate.
test_safe_glob_files_scope() {
	local entry="" body="" rc=0
	# shellcheck disable=SC2016 # literal Markdown fixtures
	local -a safe_entries=(
		'- NEW: `todo/x/specs/lane-a-*.json`'
		'- NEW: `todo/x/log/*/*/*.jsonl`'
		'- EDIT: todo/x/*.json'
		'- todo/*/x.json'
		'- EDIT: `src/repair.sh`'
		'- EDIT: src/app/orders/[id]/page.tsx'
		'- NEW: `src/app/[...all]/page.tsx`'
		'- `pages/[locale]/[slug].astro`'
	)
	# shellcheck disable=SC2016 # literal Markdown fixtures
	local -a unsafe_entries=(
		'- NEW: `*/*.json`'
		'- NEW: `todo/**/x.json`'
		'- NEW: `../x/*.json`'
		'- NEW: `todo/../x/*.json`'
		'- NEW: `/todo/x/*.json`'
		'- NEW: `to*do/x.json`'
		'- EDIT: app/[id/page.tsx'
		'- EDIT: app/[]/page.tsx'
		'- EDIT: app/[id]/../page.tsx'
		'- EDIT: app/[id]/*.tsx'
	)
	for entry in "${safe_entries[@]}"; do
		body=$'### Files Scope\n'"$entry"
		rc=0
		"$HELPER_SCRIPT" scope-check 35345 "$body" 1 "" >/dev/null 2>&1 || rc=$?
		print_result "canonical safe scope accepted: ${entry}" "$rc"
	done
	for entry in "${unsafe_entries[@]}"; do
		body=$'### Files Scope\n'"$entry"
		rc=0
		"$HELPER_SCRIPT" scope-check 35345 "$body" 1 "" >/dev/null 2>&1 || rc=$?
		if [[ "$rc" -eq 40 ]]; then
			print_result "unsafe glob-only scope rejected: ${entry}" 0
		else
			print_result "unsafe glob-only scope rejected: ${entry}" 1 "rc=${rc}"
		fi
	done
	# shellcheck disable=SC2016 # literal Markdown fixture
	body=$'### Files Scope\n- NEW: `todo/x/specs/lane-a-*.json`\n- NEW: `todo/x/log/*/*/*.jsonl`'
	if "$HELPER_SCRIPT" scope-check 35345 "$body" 1 "" >/dev/null 2>&1 && (
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		_gh_ci_validate_dispatch_scope --label auto-dispatch --body "$body"
	) >/dev/null 2>&1; then
		print_result "combined glob-only scope passes dispatch and issue creation" 0
	else
		print_result "combined glob-only scope passes dispatch and issue creation" 1
	fi
	return 0
}

test_scope_gate_precedes_claim() {
	local core="${SCRIPT_DIR}/../pulse-dispatch-core.sh" gate_line="" dedup_line=""
	# shellcheck disable=SC2016 # literal source-code search pattern
	gate_line=$(grep -n '^[[:space:]]*_dispatch_preclaim_brief_scope "\$issue_number"' "$core" | cut -d: -f1)
	dedup_line=$(grep -nE '^[[:space:]]+_dispatch_dedup_check_layers[[:space:]]' "$core" | cut -d: -f1)
	if [[ "$gate_line" =~ ^[0-9]+$ && "$dedup_line" =~ ^[0-9]+$ && "$gate_line" -lt "$dedup_line" ]]; then
		print_result "scope gate runs before dedup and claim comments" 0
	else
		print_result "scope gate runs before dedup and claim comments" 1 "gate=${gate_line} dedup=${dedup_line}"
	fi
	return 0
}

test_issue_creation_legacy_scope_rejected() {
	local rc=0
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		_gh_ci_validate_dispatch_scope --label auto-dispatch --body $'## Files\n- EDIT: `src/repair.sh`'
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "issue creation rejects explicit legacy paths without canonical scope" 0
	else
		print_result "issue creation rejects explicit legacy paths without canonical scope" 1 "rc=${rc}"
	fi
	if (
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		_gh_ci_validate_dispatch_scope --label auto-dispatch --body $'### Files Scope\n- EDIT: `src/repair.sh`' &&
			_gh_ci_validate_dispatch_scope --label auto-dispatch --body 'Planning-only: no code changes'
	) >/dev/null 2>&1; then
		print_result "issue creation preserves canonical and planning issue behavior" 0
	else
		print_result "issue creation preserves canonical and planning issue behavior" 1
	fi
	return 0
}

# GH#32880: agents ignored the warning and published unscoped briefs that the
# pulse then held. The agent-facing PATH shim fails closed; scripted/routine
# callers that source the library keep warn-only.
_run_scope_gate() {
	local strict="$1"
	local label="$2"
	local body="$3"
	# shellcheck source=../shared-constants.sh
	source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
	AIDEVOPS_STRICT_DISPATCH_SCOPE="$strict" \
		_gh_ci_validate_dispatch_scope --label "$label" --body "$body"
	return $?
}

test_issue_creation_unscoped_strict_fails_closed() {
	local unscoped=$'## What\nFix it.\n\nFiles to modify:\n- EDIT: `src/repair.sh` (explain)'
	local rc_strict=0 rc_routine=0 rc_scoped=0 rc_manual=0 rc_shim=0
	local fake_bin="" gh_log=""
	(_run_scope_gate 1 auto-dispatch "$unscoped") >/dev/null 2>&1 || rc_strict=$?
	(_run_scope_gate 0 auto-dispatch "$unscoped") >/dev/null 2>&1 || rc_routine=$?
	(_run_scope_gate 1 auto-dispatch $'### Files Scope\n\n- `src/repair.sh`') >/dev/null 2>&1 || rc_scoped=$?
	(_run_scope_gate 1 no-auto-dispatch "$unscoped") >/dev/null 2>&1 || rc_manual=$?
	if [[ "$rc_strict" -eq 1 && "$rc_routine" -eq 0 && "$rc_scoped" -eq 0 && "$rc_manual" -eq 0 ]]; then
		print_result "strict issue creation rejects only unscoped auto-dispatch briefs" 0
	else
		print_result "strict issue creation rejects only unscoped auto-dispatch briefs" 1 \
			"strict=${rc_strict} routine=${rc_routine} scoped=${rc_scoped} manual=${rc_manual}"
	fi
	# End to end through the agent-facing shim with a recording gh stub.
	fake_bin=$(mktemp -d) || return 1
	gh_log="${fake_bin}/gh.log"
	cat >"${fake_bin}/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${gh_log}"
case "\$*" in
*".private"*) printf 'true\n' ;;
"api user"*) printf 'testuser\n' ;;
"issue create"*) printf 'https://github.com/owner/repo/issues/9991\n' ;;
esac
exit 0
EOF
	chmod +x "${fake_bin}/gh"
	: >"$gh_log"
	PATH="${fake_bin}:${PATH}" AIDEVOPS_SESSION_ORIGIN=interactive \
		"${SCRIPT_DIR}/../../bin/gh_create_issue" --repo owner/repo --title "t0: unscoped" \
		--label auto-dispatch --body "$unscoped" >/dev/null 2>"${fake_bin}/err" || rc_shim=$?
	if [[ "$rc_shim" -ne 0 ]] && grep -q 'auto-dispatch issue not created' "${fake_bin}/err" &&
		! grep -Eq 'issue create|createIssue' "$gh_log"; then
		print_result "gh_create_issue shim refuses unscoped auto-dispatch before publishing" 0
	else
		print_result "gh_create_issue shim refuses unscoped auto-dispatch before publishing" 1 \
			"rc=${rc_shim} err=$(tr '\n' ';' <"${fake_bin}/err")"
	fi
	# Control: the explicit opt-out passes the scope gate with a warning only.
	PATH="${fake_bin}:${PATH}" AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_STRICT_DISPATCH_SCOPE=0 \
		"${SCRIPT_DIR}/../../bin/gh_create_issue" --repo owner/repo --title "t0: unscoped" \
		--label auto-dispatch --body "$unscoped" >/dev/null 2>"${fake_bin}/err" || true
	if grep -q 'auto-dispatch issue has no canonical' "${fake_bin}/err" &&
		! grep -q 'auto-dispatch issue not created' "${fake_bin}/err"; then
		print_result "gh_create_issue shim opt-out keeps warn-only creation" 0
	else
		print_result "gh_create_issue shim opt-out keeps warn-only creation" 1 \
			"err=$(tr '\n' ';' <"${fake_bin}/err")"
	fi
	rm -rf "$fake_bin"
	return 0
}

test_preclaim_hold_once() {
	local calls="" comments="" rc=0
	calls=$(mktemp) || return 1
	comments=$(mktemp) || return 1
	printf '[[]]\n' >"$comments"
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-dispatch-core.sh
		source "${SCRIPT_DIR}/../pulse-dispatch-core.sh" >/dev/null 2>&1
		# Fixture decisions must never reach the live pulse.log (GH#32689).
		LOGFILE=/dev/null
		# GH#33243: the hold is now the opt-out path.
		AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY=0
		gh() {
			if [[ "$*" == *"/comments"* ]]; then
				cat "$comments"
				return 0
			fi
			printf 'write\n'
			return 0
		}
		repo_allows_pulse_write_actions() { return 0; }
		set_issue_status() { printf 'status:%s\n' "$3" >>"$calls"; return 0; }
		gh_issue_comment() {
			local body_file="$5"
			printf 'comment\n' >>"$calls"
			# Record the posted hold as a trusted runner comment.
			jq -n --rawfile body "$body_file" \
				'[[{author_association:"COLLABORATOR", body:$body}]]' >"$comments"
			return 0
		}
		# shellcheck disable=SC2016 # literal JSON fixture
		local meta='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"}],"body":"## Files\n- EDIT: `src/repair.sh`"}'
		_dispatch_preclaim_brief_scope 32531 owner/repo "$meta" && exit 1
		# shellcheck disable=SC2016 # literal JSON fixture
		local blocked='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"},{"name":"status:blocked"}],"body":"## Files\n- EDIT: `src/repair.sh`"}'
		_dispatch_preclaim_brief_scope 32531 owner/repo "$blocked" && exit 1
		[[ "$(wc -l <"$calls")" -eq 2 ]] || exit 2
		# Another path cleared the label but the body is unchanged: relabel only.
		_dispatch_preclaim_brief_scope 32531 owner/repo "$meta" && exit 1
		[[ "$(grep -c '^comment$' "$calls")" -eq 1 ]] || exit 3
		[[ "$(grep -c '^status:blocked$' "$calls")" -eq 2 ]] || exit 4
		# A changed but still unscoped body gets exactly one new action.
		# shellcheck disable=SC2016 # literal JSON fixture
		meta='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"}],"body":"## Files\n- EDIT: `src/other.sh`"}'
		_dispatch_preclaim_brief_scope 32531 owner/repo "$meta" && exit 1
		[[ "$(grep -c '^comment$' "$calls")" -eq 2 ]] || exit 5
		# Unreadable comment history writes nothing.
		gh() {
			[[ "$*" == *"/comments"* ]] && return 1
			printf 'write\n'
			return 0
		}
		# shellcheck disable=SC2016 # literal JSON fixture
		meta='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"}],"body":"## Files\n- EDIT: `src/third.sh`"}'
		_dispatch_preclaim_brief_scope 32531 owner/repo "$meta" && exit 1
		[[ "$(wc -l <"$calls")" -eq 5 ]] || exit 6
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "missing scope holds once per body without a claim or repeated action" 0
	else
		print_result "missing scope holds once per body without a claim or repeated action" 1 "rc=${rc}"
	fi
	rm -f "$calls" "$comments"
	return 0
}

# GH#32689: normalizable briefs are rewritten instead of held, once per body;
# repaired holds release only while the hold is still the newest blocker.
test_brief_scope_self_heal_and_release() {
	local calls="" comments="" rc=0
	calls=$(mktemp) || return 1
	comments=$(mktemp) || return 1
	printf '[[]]\n' >"$comments"
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-dispatch-core.sh
		source "${SCRIPT_DIR}/../pulse-dispatch-core.sh" >/dev/null 2>&1
		LOGFILE=/dev/null
		# GH#33243: exercise the opt-out hold path.
		AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY=0
		gh() {
			if [[ "$*" == *"/comments"* ]]; then
				cat "$comments"
				return 0
			fi
			printf 'write\n'
			return 0
		}
		repo_allows_pulse_write_actions() { return 0; }
		set_issue_status() {
			printf 'status:%s\n' "$3" >>"$calls"
			return 0
		}
		gh_issue_edit_safe() {
			printf 'edit\n' >>"$calls"
			return 0
		}
		gh_issue_comment() {
			local body_file="$5"
			printf 'comment\n' >>"$calls"
			jq -n --rawfile body "$body_file" \
				'[[{author_association:"COLLABORATOR", body:$body}]]' >"$comments"
			return 0
		}
		# shellcheck disable=SC2016 # literal JSON fixture
		local meta='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"}],"body":"## What\nx\n\n### Files to Modify\n- `EDIT: src/repair.sh:10-20` — fix"}'
		_dispatch_preclaim_brief_scope 32689 owner/repo "$meta" && exit 1
		[[ "$(tr '\n' ' ' <"$calls")" == "edit comment " ]] || exit 2
		# The same body coming back (external sync) is held, not re-edited.
		_dispatch_preclaim_brief_scope 32689 owner/repo "$meta" && exit 1
		[[ "$(grep -c '^edit$' "$calls")" -eq 1 && "$(grep -c '^status:blocked$' "$calls")" -eq 1 ]] || exit 3
		: >"$calls"
		# shellcheck disable=SC2016
		local hold='<!-- aidevops:brief-hold reason=missing_files_scope body=aaaaaaaaaaaaaaaaaaaaaaaa -->'
		# shellcheck disable=SC2016
		local scoped=$'## What\nx\n\n### Files Scope\n\n- `src/repair.sh`'
		jq -n --arg b "$hold" '[[{author_association:"COLLABORATOR", body:$b}]]' >"$comments"
		_release_repaired_brief_hold owner/repo 32689 "$scoped" maintainer || exit 4
		[[ "$(tr '\n' ' ' <"$calls")" == "status:available " ]] || exit 5
		: >"$calls"
		# A newer blocker after the hold keeps the issue blocked.
		jq -n --arg b "$hold" '[[{author_association:"COLLABORATOR", body:$b},
			{author_association:"COLLABORATOR", body:"Worker Watchdog Kill"}]]' >"$comments"
		_release_repaired_brief_hold owner/repo 32689 "$scoped" maintainer && exit 6
		# Still-unscoped bodies are skipped without reading comments.
		printf 'not-json\n' >"$comments"
		_release_repaired_brief_hold owner/repo 32689 $'## Files\n- src/x.sh' maintainer && exit 7
		[[ ! -s "$calls" ]] || exit 8
		exit 0
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "brief scope self-heals once per body and releases repaired holds" 0
	else
		print_result "brief scope self-heals once per body and releases repaired holds" 1 "rc=${rc}"
	fi
	rm -f "$calls" "$comments"
	return 0
}

# GH#33243: by default trusted unscoped briefs dispatch for worker-owned scope
# discovery, untrusted ones stay blocked, and existing holds are released.
test_brief_scope_worker_discovery() {
	local calls="" comments="" rc=0
	calls=$(mktemp) || return 1
	comments=$(mktemp) || return 1
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-dispatch-core.sh
		source "${SCRIPT_DIR}/../pulse-dispatch-core.sh" >/dev/null 2>&1
		LOGFILE=/dev/null
		unset AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY
		# Not named "permission": _brief_scope_author_trusted declares that local.
		local fixture_permission="write"
		gh() {
			if [[ "$*" == *"/comments"* ]]; then
				cat "$comments"
				return 0
			fi
			printf '%s\n' "$fixture_permission"
			return 0
		}
		repo_allows_pulse_write_actions() { return 0; }
		set_issue_status() { printf 'status:%s\n' "$3" >>"$calls"; return 0; }
		gh_issue_edit_safe() { printf 'edit\n' >>"$calls"; return 0; }
		gh_issue_comment() { printf 'comment\n' >>"$calls"; return 0; }
		local meta='{"author":{"login":"maintainer"},"labels":[{"name":"auto-dispatch"}],"body":"## What\nUnscoped brief"}'
		_dispatch_preclaim_brief_scope 33243 owner/repo "$meta" || exit 1
		[[ ! -s "$calls" ]] || exit 2
		fixture_permission="read"
		_dispatch_preclaim_brief_scope 33243 owner/repo "$meta" && exit 3
		[[ ! -s "$calls" ]] || exit 4
		fixture_permission="write"
		local hold='<!-- aidevops:brief-hold reason=missing_files_scope body=aaaaaaaaaaaaaaaaaaaaaaaa -->'
		jq -n --arg b "$hold" '[[{author_association:"COLLABORATOR", body:$b}]]' >"$comments"
		_release_repaired_brief_hold owner/repo 33243 $'## What\nUnscoped brief' maintainer || exit 5
		[[ "$(tr '\n' ' ' <"$calls")" == "status:available " ]] || exit 6
		exit 0
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "trusted unscoped briefs dispatch for worker scope discovery and holds release" 0
	else
		print_result "trusted unscoped briefs dispatch for worker scope discovery and holds release" 1 "rc=${rc}"
	fi
	rm -f "$calls" "$comments"
	return 0
}

# GH#37052: external author + verified signed approval dispatches with worker
# scope discovery; no approval or a stale digest stays untrusted_author rc=1.
test_brief_scope_signed_approval_external() {
	local rc=0 tmp="" fake_helper=""
	tmp=$(mktemp -d) || return 1
	fake_helper="${tmp}/approval-helper.sh"
	# shellcheck disable=SC2016 # literal fake-helper source, expanded when it runs
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${FAKE_APPROVAL_RESULT:-NO_APPROVAL}"\n[[ "${FAKE_APPROVAL_RESULT:-}" == "VERIFIED" ]]\n' >"$fake_helper"
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-dispatch-core.sh
		source "${SCRIPT_DIR}/../pulse-dispatch-core.sh" >/dev/null 2>&1
		LOGFILE="${tmp}/log"
		export AIDEVOPS_TEMP_DIR="${tmp}/state"
		export BRIEF_SCOPE_APPROVAL_HELPER="$fake_helper"
		unset AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY
		gh() { printf 'read\n'; return 0; }
		repo_allows_pulse_write_actions() { return 0; }
		local meta='{"author":{"login":"outsider"},"labels":[{"name":"auto-dispatch"},{"name":"external-contributor"}],"body":"## What\nUnscoped external brief"}'
		export PULSE_BRIEF_SCOPE_UNTRUSTED_DEFER_SECS=0
		FAKE_APPROVAL_RESULT=NO_APPROVAL _dispatch_preclaim_brief_scope 37052 owner/repo "$meta" && exit 1
		FAKE_APPROVAL_RESULT=STALE_APPROVAL _dispatch_preclaim_brief_scope 37052 owner/repo "$meta" && exit 2
		FAKE_APPROVAL_RESULT=VERIFIED _dispatch_preclaim_brief_scope 37052 owner/repo "$meta" || exit 3
		rg -q "signed maintainer approval verified" "$LOGFILE" || exit 4
		# An unchanged untrusted body is deferred within the TTL (no re-verification).
		export PULSE_BRIEF_SCOPE_UNTRUSTED_DEFER_SECS=600
		FAKE_APPROVAL_RESULT=NO_APPROVAL _dispatch_preclaim_brief_scope 37052 owner/repo "$meta" && exit 5
		FAKE_APPROVAL_RESULT=VERIFIED _dispatch_preclaim_brief_scope 37052 owner/repo "$meta" && exit 6
		exit 0
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "signed-approved external briefs dispatch for worker scope discovery" 0
	else
		print_result "signed-approved external briefs dispatch for worker scope discovery" 1 "rc=${rc}"
	fi
	rm -rf "$tmp"
	return 0
}

# GH#38178: the release stage runs in a 12 s housekeeping slice. It must yield
# (rc 0, cursor kept, no repo work) at the deadline, rotate from the cursor,
# and stop before the next candidate inside a repo once the deadline is near.
test_brief_hold_release_rotates_and_yields() {
	local rc=0 tmp=""
	tmp=$(mktemp -d) || return 1
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-simplification-review.sh
		source "${SCRIPT_DIR}/../pulse-simplification-review.sh" >/dev/null 2>&1
		# shellcheck source=../pulse-dispatch-brief-scope.sh
		source "${SCRIPT_DIR}/../pulse-dispatch-brief-scope.sh" >/dev/null 2>&1
		declare -F _pulse_scanner_deadline_reached >/dev/null || exit 9
		declare -F release_repaired_brief_holds >/dev/null || exit 11
		LOGFILE="${tmp}/log"
		# Inside a repo: a near deadline stops before the next candidate.
		repo_allows_pulse_write_actions() { return 0; }
		gh() { printf '%s\n' '[{"number":7,"body":"x","author":{"login":"m"},"labels":[]}]'; return 0; }
		_release_repaired_brief_hold() { printf 'released\n' >>"${tmp}/holds"; return 0; }
		[[ "$(PULSE_STAGE_DEADLINE_EPOCH=$(date +%s) _release_repaired_brief_holds_repo o/a 1)" == "0" ]] || exit 7
		[[ ! -s "${tmp}/holds" ]] || exit 8
		[[ "$(PULSE_STAGE_DEADLINE_EPOCH=$(($(date +%s) + 600)) _release_repaired_brief_holds_repo o/a 1)" == "1" ]] || exit 10
		# Across repos: rotate from the cursor and yield with it kept.
		export AIDEVOPS_BRIEF_HOLD_RELEASE_CURSOR_DIR="${tmp}/cursor"
		DEP_GRAPH_CACHE_FILE="${tmp}/graph.json"
		printf '%s\n' '{"repos":{"o/a":{},"o/b":{},"o/c":{}}}' >"$DEP_GRAPH_CACHE_FILE"
		mkdir -p "${tmp}/cursor"
		printf 'o/a\n' >"${tmp}/cursor/repo.cursor"
		_release_repaired_brief_holds_repo() {
			printf '%s ' "$1" >>"${tmp}/visits"
			printf '0\n'
			return 0
		}
		# Deadline already reached: yield before any repo, cursor unchanged.
		PULSE_STAGE_DEADLINE_EPOCH=$(date +%s) release_repaired_brief_holds || exit 1
		[[ ! -s "${tmp}/visits" ]] || exit 2
		[[ "$(sed -n '1p' "${tmp}/cursor/repo.cursor")" == "o/a" ]] || exit 3
		grep -q 'yielded after 0 repo' "$LOGFILE" || exit 4
		# Comfortable deadline: one full rotation after the cursor.
		PULSE_STAGE_DEADLINE_EPOCH=$(($(date +%s) + 600)) release_repaired_brief_holds || exit 5
		[[ "$(cat "${tmp}/visits")" == "o/b o/c o/a " ]] || exit 6
		exit 0
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "brief-hold release rotates repos and yields before the stage deadline" 0
	else
		print_result "brief-hold release rotates repos and yields before the stage deadline" 1 "rc=${rc}"
	fi
	rm -rf "$tmp"
	return 0
}

test_brief_hold_release_is_body_bound() {
	local rc=0
	(
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh" >/dev/null 2>&1
		local body='## What
Unscoped brief'
		local digest="" comments=""
		digest=$(_dispatch_brief_hold_body_hash "$body") || {
			# Core is not required to load the shared predicate.
			digest=$(printf '%s' "$body" | sha256sum | cut -c1-24)
		}
		comments=$(jq -cn --arg marker "<!-- aidevops:brief-hold reason=missing_files_scope body=${digest} -->" \
			'[[{author_association:"COLLABORATOR",body:$marker}]]')
		issue_has_active_brief_hold "$comments" "$body" || exit 1
		issue_has_active_brief_hold "$comments" "${body} edited" && exit 2
		local untrusted=""
		untrusted=$(printf '%s' "$comments" | jq '.[0][0].author_association="NONE"')
		issue_has_active_brief_hold "$untrusted" "$body" && exit 3
		gh() {
			if [[ "$*" == *'/comments?'* ]]; then
				printf '%s\n' "$comments"
			else
				jq -cn --arg body "$body" '{body:$body,labels:[{name:"status:blocked"}]}'
			fi
			return 0
		}
		issue_brief_hold_blocks_auto_release 42 owner/repo || exit 4
		body='## What
Edited brief'
		issue_brief_hold_blocks_auto_release 42 owner/repo && exit 5
		exit 0
	) >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "brief hold blocks only trusted exact-body releases" 0
	else
		print_result "brief hold blocks only trusted exact-body releases" 1 "rc=${rc}"
	fi
	return 0
}

test_zero_progress_meta_recovered_blocks_dispatch() {
	setup_test_env
	create_gh_stub_zero_progress_body "write"
	write_zero_progress_stats "0"

	local rc=0 output=""
	output=$("$HELPER_SCRIPT" validate "52" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "zero_progress meta recovered exits 10" 0
	else
		print_result "zero_progress meta recovered exits 10" 1 "Expected exit 10, got ${rc}: ${output}"
	fi

	teardown_test_env
	return 0
}

test_zero_progress_meta_recovered_readonly_allows_dispatch_without_write() {
	setup_test_env
	create_gh_stub_zero_progress_body "read"
	write_zero_progress_stats "0"

	local rc=0
	"$HELPER_SCRIPT" validate "54" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "zero_progress meta recovered read-only exits 0 without write" 0
	else
		print_result "zero_progress meta recovered read-only exits 0 without write" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_zero_progress_meta_active_allows_dispatch() {
	setup_test_env
	create_gh_stub_zero_progress_body "write"
	write_zero_progress_stats "5"

	local rc=0
	"$HELPER_SCRIPT" validate "53" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "zero_progress meta active exits 0" 0
	else
		print_result "zero_progress meta active exits 0" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_review_feedback_extended_extensions() {
	setup_test_env
	create_gh_stub_review_feedback "extended-extension"

	local rc=0
	"$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "review_feedback detects extended file extensions" 0
	else
		print_result "review_feedback detects extended file extensions" 1 "Expected exit 10, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_review_feedback_keyword_scoring_whole_words() {
	setup_test_env
	create_gh_stub_review_feedback "whole-word"

	local rc=0
	"$HELPER_SCRIPT" validate "48" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "review_feedback keyword scoring uses whole words" 0
	else
		print_result "review_feedback keyword scoring uses whole words" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_review_feedback_preserves_version_directory_paths() {
	setup_test_env
	create_gh_stub_review_feedback "version-directory"

	local rc=0
	"$HELPER_SCRIPT" validate "49" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "review_feedback preserves version-directory file paths" 0
	else
		print_result "review_feedback preserves version-directory file paths" 1 "Expected exit 10, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_review_followup_label_enters_supersession_scope() {
	setup_test_env
	create_gh_stub_review_feedback "review-followup-label"

	local rc=0
	"$HELPER_SCRIPT" validate "50" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "review_followup label enters supersession scope" 0
	else
		print_result "review_followup label enters supersession scope" 1 "Expected exit 10, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_source_review_scanner_label_enters_supersession_scope() {
	setup_test_env
	create_gh_stub_review_feedback "source-review-scanner-label"

	local rc=0
	"$HELPER_SCRIPT" validate "51" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "source_review_scanner label enters supersession scope" 0
	else
		print_result "source_review_scanner label enters supersession scope" 1 "Expected exit 10, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_routed_review_ignores_merge_before_requested_changes() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T11:00:00Z" "TODO.md"

	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "routed_review ignores merge before requested changes" 0
	else
		print_result "routed_review ignores merge before requested changes" 1 "Expected exit 0, got ${rc}"
	fi
	if [[ "$output" == *"source=73 window=routed review window for closed unmerged source PR #73 after 2026-05-08T12:00:00Z"* ]]; then
		print_result "routed_review reports exact source and bounded window" 0
	else
		print_result "routed_review reports exact source and bounded window" 1 "Expected source PR and requested-change timestamp in rationale"
	fi
	if [[ ! -s "${TEST_ROOT}/review-actions.log" ]]; then
		print_result "routed_review leaves valid repair issue open" 0
	else
		print_result "routed_review leaves valid repair issue open" 1 "Unexpected issue mutation"
	fi

	teardown_test_env
	return 0
}

test_routed_review_closes_for_matching_post_review_merge() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T13:00:00Z" "src/runtime-guard.sh"

	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "routed_review closes for matching post-review merge" 0
	else
		print_result "routed_review closes for matching post-review merge" 1 "Expected exit 10, got ${rc}"
	fi
	if [[ "$output" == *"source=73 window=routed review window for closed unmerged source PR #73 after 2026-05-08T12:00:00Z"* ]]; then
		print_result "routed_review close rationale identifies bounded source window" 0
	else
		print_result "routed_review close rationale identifies bounded source window" 1 "Expected exact source PR and bounded window in close rationale"
	fi

	teardown_test_env
	return 0
}

test_routed_review_falls_back_to_requested_change_on_prior_head() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T11:00:00Z" "TODO.md" "review-sha-mismatch"

	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 0 && "$output" == *"routed review window for closed unmerged source PR #73 after 2026-05-08T12:00:00Z"* ]]; then
		print_result "routed_review falls back to requested change on prior head" 0
	else
		print_result "routed_review falls back to requested change on prior head" 1 "Expected review-bounded exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_routed_review_metadata_failure_blocks_dispatch() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T13:00:00Z" "src/runtime-guard.sh" "metadata-failure"

	local rc=0
	"$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 30 && ! -s "${TEST_ROOT}/review-actions.log" ]]; then
		print_result "routed_review metadata failure blocks dispatch without mutation" 0
	else
		print_result "routed_review metadata failure blocks dispatch without mutation" 1 "Expected exit 30 without issue mutation, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_routed_review_missing_created_at_blocks_dispatch() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T13:00:00Z" "src/runtime-guard.sh" "missing-created"

	local rc=0
	"$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 30 && ! -s "${TEST_ROOT}/review-actions.log" ]]; then
		print_result "routed_review missing created_at blocks dispatch without mutation" 0
	else
		print_result "routed_review missing created_at blocks dispatch without mutation" 1 "Expected exit 30 without issue mutation, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_routed_review_source_metadata_failure_blocks_dispatch() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T13:00:00Z" "src/runtime-guard.sh" "source-metadata-failure"

	local rc=0
	"$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 30 && ! -s "${TEST_ROOT}/review-actions.log" ]]; then
		print_result "routed_review source metadata failure blocks dispatch without mutation" 0
	else
		print_result "routed_review source metadata failure blocks dispatch without mutation" 1 "Expected exit 30 without issue mutation, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_routed_review_empty_payload_blocks_dispatch() {
	setup_test_env
	create_gh_stub_routed_review_feedback "2026-05-08T13:00:00Z" "src/runtime-guard.sh" "empty-payload"

	local rc=0
	"$HELPER_SCRIPT" validate "47" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 30 && ! -s "${TEST_ROOT}/review-actions.log" ]]; then
		print_result "routed_review empty payload blocks dispatch without mutation" 0
	else
		print_result "routed_review empty payload blocks dispatch without mutation" 1 "Expected exit 30 without issue mutation, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_function_complexity_sweep_duplicate_closes_later_issue() {
	setup_test_env
	create_gh_stub_function_complexity_duplicate

	local rc=0
	"$HELPER_SCRIPT" validate "25778" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 10 ]]; then
		print_result "function_complexity_sweep duplicate later issue exits 10" 0
	else
		print_result "function_complexity_sweep duplicate later issue exits 10" 1 "Expected exit 10, got ${rc}"
	fi

	if grep -q "close 25778" "${TEST_ROOT}/gh-actions.log" 2>/dev/null; then
		print_result "function_complexity_sweep duplicate closes current issue" 0
	else
		print_result "function_complexity_sweep duplicate closes current issue" 1 "Expected close action for #25778"
	fi

	teardown_test_env
	return 0
}

test_function_complexity_sweep_missing_cited_file_allows_dispatch() {
	setup_test_env
	create_gh_stub_function_complexity_missing_cited_file

	local rc=0
	"$HELPER_SCRIPT" validate "25778" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]]; then
		print_result "function_complexity_sweep missing cited_file allows dispatch" 0
	else
		print_result "function_complexity_sweep missing cited_file allows dispatch" 1 "Expected exit 0, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_complexity_stall_recovered_blocks_dispatch() {
	setup_test_env
	create_gh_stub_complexity_stall_body "2"

	local rc=0 output=""
	output=$("$HELPER_SCRIPT" validate "29393" "marcusquinn/aidevops" 2>&1) || rc=$?

	if [[ "$rc" -eq 10 ]] && grep -q "close 29393" "${TEST_ROOT}/gh-actions.log" 2>/dev/null; then
		print_result "complexity stall recovery closes stale meta issue" 0
	else
		print_result "complexity stall recovery closes stale meta issue" 1 "Expected exit 10 and close action, got ${rc}: ${output}"
	fi

	teardown_test_env
	return 0
}

test_complexity_stall_active_allows_dispatch() {
	setup_test_env
	create_gh_stub_complexity_stall_body "0"

	local rc=0
	"$HELPER_SCRIPT" validate "29393" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 0 ]] && [[ ! -s "${TEST_ROOT}/gh-actions.log" ]]; then
		print_result "active complexity stall remains dispatchable" 0
	else
		print_result "active complexity stall remains dispatchable" 1 "Expected exit 0 without close action, got ${rc}"
	fi

	teardown_test_env
	return 0
}

test_complexity_stall_recovered_readonly_fails_open() {
	setup_test_env
	create_gh_stub_complexity_stall_body "2" "read"

	local rc=0
	"$HELPER_SCRIPT" validate "29393" "marcusquinn/aidevops" >/dev/null 2>&1 || rc=$?

	if [[ "$rc" -eq 20 ]] && [[ ! -s "${TEST_ROOT}/gh-actions.log" ]]; then
		print_result "complexity stall recovery requires live write authority" 0
	else
		print_result "complexity stall recovery requires live write authority" 1 "Expected exit 20 without close action, got ${rc}"
	fi

	teardown_test_env
	return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
	printf 'Running pre-dispatch-validator tests (GH#19118)...\n\n'

	if [[ ! -x "$HELPER_SCRIPT" ]]; then
		printf '%bERROR%b: Helper script not found or not executable: %s\n' \
			"$TEST_RED" "$TEST_RESET" "$HELPER_SCRIPT" >&2
		exit 1
	fi

	test_ratchet_down_falsified
	test_ratchet_down_legitimate
	test_unregistered_generator
	test_validator_error
	test_bypass_env_var
	test_generated_implementation_brief_without_scope_blocks_dispatch
	test_generated_implementation_brief_with_scope_allows_dispatch
	test_dependabot_intake_without_scope_blocks_before_worker
	test_dependabot_intake_with_scope_allows_dispatch
	test_planning_only_generated_brief_without_scope_allows_dispatch
	test_auto_dispatch_preclaim_scope_contract
	test_safe_glob_files_scope
	test_scope_gate_precedes_claim
	test_issue_creation_legacy_scope_rejected
	test_issue_creation_unscoped_strict_fails_closed
	test_preclaim_hold_once
	test_brief_scope_self_heal_and_release
	test_brief_scope_worker_discovery
	test_brief_scope_signed_approval_external
	test_brief_hold_release_rotates_and_yields
	test_brief_hold_release_is_body_bound
	test_zero_progress_meta_recovered_blocks_dispatch
	test_zero_progress_meta_recovered_readonly_allows_dispatch_without_write
	test_zero_progress_meta_active_allows_dispatch
	test_complexity_stall_recovered_blocks_dispatch
	test_complexity_stall_active_allows_dispatch
	test_complexity_stall_recovered_readonly_fails_open
	test_review_feedback_extended_extensions
	test_review_feedback_keyword_scoring_whole_words
	test_review_feedback_preserves_version_directory_paths
	test_review_followup_label_enters_supersession_scope
	test_source_review_scanner_label_enters_supersession_scope
	test_routed_review_ignores_merge_before_requested_changes
	test_routed_review_closes_for_matching_post_review_merge
	test_routed_review_falls_back_to_requested_change_on_prior_head
	test_routed_review_metadata_failure_blocks_dispatch
	test_routed_review_missing_created_at_blocks_dispatch
	test_routed_review_source_metadata_failure_blocks_dispatch
	test_routed_review_empty_payload_blocks_dispatch
	test_function_complexity_sweep_duplicate_closes_later_issue
	test_function_complexity_sweep_missing_cited_file_allows_dispatch

	printf '\n%d test(s) run, %d failed.\n' "$TESTS_RUN" "$TESTS_FAILED"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
}

main "$@"
