#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-throttle-report-helper.sh — regression guard for GH#41948 / this issue.
#
# `_resolve_requester` must never interpolate a failed `gh api user --jq .login`
# JSON error body into the public report. It validates a single-line GitHub
# login and falls back to "unknown" for any non-conforming value.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../throttle-report-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  PASS %s\n' "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  FAIL %s\n' "$1" >&2
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2" >&2
	fi
	return 0
}

assert_contains() {
	local label="$1"
	local expected="$2"
	local actual="$3"
	if grep -qF -- "$expected" <<<"$actual"; then
		pass "$label"
	else
		fail "$label" "expected to find: ${expected}"
	fi
	return 0
}

assert_not_contains() {
	local label="$1"
	local unexpected="$2"
	local actual="$3"
	if grep -qF -- "$unexpected" <<<"$actual"; then
		fail "$label" "unexpectedly found: ${unexpected}"
	else
		pass "$label"
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/agent-tmp"
mkdir -p "$AIDEVOPS_TEMP_DIR" "${TEST_ROOT}/bin"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

# Isolated `gh` stub. Behaviour of `gh api user` is controlled by
# STUB_GH_USER_MODE so each case can exercise a different failure shape.
cat >"${TEST_ROOT}/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
	printf 'gh version 2.60.0 (stub)\n'
	exit 0
fi
if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	case "${STUB_GH_USER_MODE:-success}" in
	success)
		printf 'octocat\n'
		exit 0
		;;
	rate_limit)
		printf '{\n\t"message": "RATE_LIMIT_LEAK_MARKER API rate limit exceeded for user ID 123",\n\t"status": "403"\n}\n'
		exit 1
		;;
	multiline)
		printf 'octocat\nMULTILINE_LEAK_MARKER extra line\n'
		exit 0
		;;
	empty)
		printf '\n'
		exit 0
		;;
	esac
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
	exit 0
fi
exit 0
GHEOF
chmod +x "${TEST_ROOT}/bin/gh"

export PATH="${TEST_ROOT}/bin:${PATH}"

run_report() {
	OUTPUT=""
	LAST_EXIT=0
	set +e
	OUTPUT=$("$HELPER" report \
		--request "reduce worker concurrency" \
		--root-cause "root cause not addressed" \
		--systemic-fix "fix the underlying cause" \
		--dry-run "$@" 2>&1)
	LAST_EXIT=$?
	set -e
	return 0
}

echo "test-throttle-report-helper.sh"

# (a) Valid single-line gh api login renders the @login.
STUB_GH_USER_MODE=success run_report
assert_contains "valid gh api login renders @octocat" "**Requested by:** @octocat" "$OUTPUT"

# (b) Non-zero gh api printing a 403 JSON body renders @unknown, no JSON leaks.
STUB_GH_USER_MODE=rate_limit run_report
assert_contains "403 JSON falls back to @unknown" "**Requested by:** @unknown" "$OUTPUT"
assert_not_contains "403 JSON body does not leak" "RATE_LIMIT_LEAK_MARKER" "$OUTPUT"

# (c) Zero-exit multiline stdout is rejected as @unknown.
STUB_GH_USER_MODE=multiline run_report
assert_contains "multiline stdout falls back to @unknown" "**Requested by:** @unknown" "$OUTPUT"
assert_not_contains "multiline stdout does not leak" "MULTILINE_LEAK_MARKER" "$OUTPUT"

# (d) Explicit --requester @alice is preserved.
run_report --requester "@alice"
assert_contains "explicit --requester @alice renders @alice" "**Requested by:** @alice" "$OUTPUT"

# (e) Explicit --requester without @ is normalised to @login.
run_report --requester "bob"
assert_contains "explicit --requester bob renders @bob" "**Requested by:** @bob" "$OUTPUT"

# (f) Explicit --requester with invalid multiline text falls back to @unknown.
run_report --requester $'eve\nEVIL_LEAK_MARKER'
assert_contains "invalid explicit requester falls back to @unknown" "**Requested by:** @unknown" "$OUTPUT"
assert_not_contains "invalid explicit requester does not leak" "EVIL_LEAK_MARKER" "$OUTPUT"

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	printf '\n%d of %d checks failed\n' "$TESTS_FAILED" "$TESTS_RUN" >&2
	exit 1
fi

printf '\nAll %d checks passed\n' "$TESTS_RUN"
exit 0
