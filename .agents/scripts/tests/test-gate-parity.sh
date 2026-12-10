#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Parity check and unit tests for GH#41328 (t19516):
# Verifies every ShellCheck enforcement point consumes the shared gate definition
# (.agents/configs/gate-definitions.conf via .agents/scripts/gate-definition-helper.sh)
# and fails loudly when any consumer hardcodes raw divergent severity flags.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
CONF_FILE="${REPO_ROOT}/.agents/configs/gate-definitions.conf"
HELPER_FILE="${REPO_ROOT}/.agents/scripts/gate-definition-helper.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
cleanup() {
	rm -rf "$TMP_ROOT"
	return 0
}
trap cleanup EXIT

pass() {
	local msg="$1"
	PASS_COUNT=$((PASS_COUNT + 1))
	printf '  PASS: %s\n' "$msg"
	return 0
}

fail() {
	local msg="$1"
	FAIL_COUNT=$((FAIL_COUNT + 1))
	printf '  FAIL: %s\n' "$msg" >&2
	return 0
}

assert_eq() {
	local actual="$1" expected="$2" msg="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$msg"
	else
		fail "${msg} (expected='${expected}', actual='${actual}')"
	fi
	return 0
}

# Verify a consumer file references gate-definition-helper.sh and does NOT
# hardcode raw divergent `shellcheck -S error` or `shellcheck --severity=warning`.
check_consumer_parity() {
	local file="$1"
	local label="$2"
	if [[ ! -r "$file" ]]; then
		printf 'missing consumer: %s\n' "$file" >&2
		return 1
	fi
	if ! grep -q 'gate-definition-helper\.sh' "$file"; then
		printf 'consumer %s (%s) does not reference gate-definition-helper.sh\n' "$label" "$file" >&2
		return 1
	fi
	local raw_hits=""
	raw_hits=$(grep -nE '^[[:space:]]*[^#]*shellcheck[[:space:]]+(-S[[:space:]]+(error|warning)|--severity=(error|warning))' "$file" || true)
	if [[ -n "$raw_hits" ]]; then
		printf 'consumer %s (%s) hardcodes raw shellcheck severity:\n%s\n' "$label" "$file" "$raw_hits" >&2
		return 1
	fi
	return 0
}

printf '=== GH#41328 Gate Definition & Enforcement Parity Tests ===\n'

# 1. Shared definition file exists and defines all required fields
[[ -r "$CONF_FILE" ]] && pass "gate-definitions.conf exists and is readable" || fail "gate-definitions.conf missing"
[[ -x "$HELPER_FILE" ]] && pass "gate-definition-helper.sh exists and is executable" || fail "gate-definition-helper.sh missing or not executable"

for key in \
	GATE_SHELLCHECK_CHECK \
	GATE_SHELLCHECK_RELEASE_SEVERITY \
	GATE_SHELLCHECK_FULL_SEVERITY \
	GATE_SHELLCHECK_MIN_VERSION \
	GATE_SHELLCHECK_PINNED_VERSION \
	GATE_SHELLCHECK_LINUX_X64_SHA256 \
	GATE_SHELLCHECK_RELEASE_SCOPE \
	GATE_SHELLCHECK_PR_SCOPE \
	GATE_NODE_MIN_VERSION \
	GATE_PYTHON_MIN_VERSION; do
	val=$(bash "$HELPER_FILE" get "$key" 2>/dev/null || true)
	if [[ -n "$val" ]]; then
		pass "gate-definitions.conf declares ${key}=${val}"
	else
		fail "gate-definitions.conf missing ${key}"
	fi
done

# 2. Release preflight strictness is unchanged (warning severity, >= 0.12.0)
assert_eq "$(bash "$HELPER_FILE" shellcheck-severity release-preflight)" "warning" "release-preflight severity remains warning"
assert_eq "$(bash "$HELPER_FILE" shellcheck-severity pr-warning)" "warning" "pr-warning severity matches release-preflight"
assert_eq "$(bash "$HELPER_FILE" shellcheck-severity pre-commit)" "warning" "pre-commit severity matches release-preflight"
assert_eq "$(bash "$HELPER_FILE" shellcheck-severity pr-error)" "error" "pr-error full-repo severity is error"
assert_eq "$(bash "$HELPER_FILE" shellcheck-severity monitoring)" "error" "monitoring advisory severity is error"

# 3. Version comparison logic
(
	# shellcheck source=../gate-definition-helper.sh
	source "$HELPER_FILE"
	gate_def_version_ge "0.12.0" "0.12.0"
	gate_def_version_ge "0.13.1" "0.12.0"
	! gate_def_version_ge "0.11.0" "0.12.0"
	! gate_def_version_ge "0.10.9" "0.12.0"
) && pass "gate_def_version_ge handles equal, newer, and older semver cleanly" || fail "gate_def_version_ge failed"

# 4. Every enforcement point consumes the shared gate definition with no raw severity overrides
for pair in \
	"${REPO_ROOT}/.github/workflows/code-quality.yml:PR CI (code-quality.yml)" \
	"${REPO_ROOT}/.agents/scripts/version-manager-preflight.sh:Release preflight" \
	"${REPO_ROOT}/.agents/scripts/pre-commit-hook.sh:Pre-commit hook" \
	"${REPO_ROOT}/.github/workflows/code-review-monitoring.yml:Advisory monitoring"; do
	cpath="${pair%%:*}"
	clabel="${pair#*:}"
	if check_consumer_parity "$cpath" "$clabel"; then
		pass "parity upheld: ${clabel}"
	else
		fail "parity violated: ${clabel}"
	fi
done

# 5. PR CI triggers full-repo scan when gate-definitions.conf changes
if grep -q 'gate-definitions\.conf' "${REPO_ROOT}/.github/workflows/code-quality.yml"; then
	pass "code-quality.yml watches gate-definitions.conf for pin/rule changes"
else
	fail "code-quality.yml does not watch gate-definitions.conf for pin/rule changes"
fi

# 6. Negative test: parity check MUST fail on a consumer invoking raw shellcheck -S error
bad_consumer="${TMP_ROOT}/divergent-consumer.sh"
cat >"$bad_consumer" <<'EOF'
#!/usr/bin/env bash
shellcheck -S error "$1"
EOF
if check_consumer_parity "$bad_consumer" "synthetic divergent consumer" 2>/dev/null; then
	fail "parity check failed to reject synthetic consumer without shared definition"
else
	pass "parity check rejects synthetic consumer invoking raw shellcheck -S error"
fi

# 7. Negative test: parity check MUST fail even if helper is referenced but raw severity remains
bad_mixed="${TMP_ROOT}/mixed-consumer.sh"
cat >"$bad_mixed" <<'EOF'
#!/usr/bin/env bash
source .agents/scripts/gate-definition-helper.sh
shellcheck --severity=warning "$1"
EOF
if check_consumer_parity "$bad_mixed" "synthetic mixed consumer" 2>/dev/null; then
	fail "parity check failed to reject synthetic consumer hardcoding --severity=warning"
else
	pass "parity check rejects synthetic consumer hardcoding --severity=warning"
fi

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
	exit 1
fi
exit 0
