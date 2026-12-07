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
	if command -v script >/dev/null 2>&1; then
		env "$env_assign" script -qec "bash $TMP/driver.sh $TMP/home $TMP $TMP/funcs.sh" /dev/null
	else
		env "$env_assign" bash "$TMP/driver.sh" "$TMP/home" "$TMP" "$TMP/funcs.sh"
	fi
	return 0
}

for marker in AIDEVOPS_NON_INTERACTIVE=true AIDEVOPS_SOURCE_ACCESS_INTERACTIVE=false CI=true AIDEVOPS_HEADLESS=1; do
	out="$(run_case "$marker" 2>&1)"
	rc=0
	[[ "$out" == *"RC=0"* && "$out" == *"WARN:"* && "$out" != *"Password"* ]] || rc=1
	check "defers without prompting ($marker)" "$rc"
done

echo "Passed: $PASS Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
