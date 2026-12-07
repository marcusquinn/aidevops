#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42042: automated sessions with a PTY must not block on a sudo prompt.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

check() {
	local name="$1"
	local rc="$2"
	if [[ "$rc" -eq 0 ]]; then
		PASS=$((PASS + 1))
		echo "PASS: $name"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL: $name"
	fi
	return 0
}

# Extract the two functions under test from aidevops.sh
sed -n '/^_update_source_access_automated_session() {/,/^}/p;/^_run_update_source_access_reconciliation() {/,/^}/p' \
	"$REPO_ROOT/aidevops.sh" >"$TMP/funcs.sh"

mkdir -p "$TMP/home/.aidevops/agents/scripts"
: >"$TMP/home/.aidevops/agents/scripts/source_access_core.py"
: >"$TMP/home/.aidevops/agents/scripts/source-access-helper.py"

cat >"$TMP/driver.sh" <<'EOF'
_AIDEVOPS_REAL_HOME="$1"
INSTALL_DIR="$2/nonexistent-install"
print_info() { return 0; }
print_success() { return 0; }
print_warning() { echo "WARN: $*"; return 0; }
sudo() { echo "SUDO_CALLED"; return 1; }
# shellcheck disable=SC1090
source "$3"
_run_update_source_access_reconciliation
echo "RC=$?"
EOF

run_case() {
	local env_assign="$1"
	local -a clean_env=(
		env
		-u AIDEVOPS_NON_INTERACTIVE
		-u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE
		-u CI
		-u AIDEVOPS_HEADLESS
		-u OPENCODE
		-u CLAUDECODE
		-u CODEX_SANDBOX
		-u ANTIGRAVITY_AGENT
		-u CURSOR_AGENT
		-u GEMINI_CLI
	)
	if [[ -n "$env_assign" ]]; then
		clean_env+=("$env_assign")
	fi
	if command -v script >/dev/null 2>&1; then
		if [[ "$(uname -s)" == "Darwin" ]]; then
			"${clean_env[@]}" script -q /dev/null bash "$TMP/driver.sh" "$TMP/home" "$TMP" "$TMP/funcs.sh"
		else
			"${clean_env[@]}" script -qec "bash $TMP/driver.sh $TMP/home $TMP $TMP/funcs.sh" /dev/null
		fi
	else
		"${clean_env[@]}" bash "$TMP/driver.sh" "$TMP/home" "$TMP" "$TMP/funcs.sh"
	fi
	return 0
}

for marker in AIDEVOPS_NON_INTERACTIVE=true AIDEVOPS_SOURCE_ACCESS_INTERACTIVE=false CI=true AIDEVOPS_HEADLESS=1 ANTIGRAVITY_AGENT=1; do
	out="$(run_case "$marker" 2>&1)"
	rc=0
	[[ "$out" == *"RC=0"* && "$out" == *"WARN:"* && "$out" != *"Password"* ]] || rc=1
	check "defers without prompting ($marker)" "$rc"
done

# Negative case: plain human session (no automation markers) is not treated as automated.
neg_rc=0
if env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
	-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
	bash -c 'source "$1"; _update_source_access_automated_session' _ "$TMP/funcs.sh"; then
	neg_rc=1
fi
check "plain human session is not classified as automated" "$neg_rc"

echo "Passed: $PASS Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
