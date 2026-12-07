#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for disable_ondemand_mcps (jq false//"true" bug, GH#41965).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
MIGRATIONS_MODULE="${SCRIPT_DIR}/../setup/modules/migrations.sh"

TESTS_RUN=0
TESTS_FAILED=0

assert_ok() {
	local name="$1"
	local cond="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$cond" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name" >&2
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
TEST_CFG="${TEST_DIR}/opencode.json"
BACKUP_COUNT=0

print_info() { return 0; }
print_warning() { return 0; }
print_error() { return 0; }
find_opencode_config() {
	printf '%s\n' "$TEST_CFG"
	return 0
}
create_backup_with_rotation() {
	BACKUP_COUNT=$((BACKUP_COUNT + 1))
	return 0
}

# shellcheck disable=SC1090
source "$MIGRATIONS_MODULE"

# 1. Already-disabled MCPs must cause zero backups and zero edits.
printf '{"mcp":{"context7":{"type":"local","command":["/bin/echo"],"enabled":false},"playwright":{"type":"local","command":["/bin/bash"],"enabled":false}}}\n' >"$TEST_CFG"
BACKUP_COUNT=0
disable_ondemand_mcps
assert_ok "already-disabled MCPs trigger zero backups" "$([[ "$BACKUP_COUNT" -eq 0 ]] && echo 0 || echo 1)"

# 2. Enabled, omitted-enabled, and invalid MCPs are updated once with one backup.
printf '{"mcp":{"context7":{"type":"stdio","command":["foo"],"enabled":true},"playwright":{"type":"local","command":["/bin/bash"],"enabled":true},"shadcn":{"type":"local","command":["/bin/npx"]},"websearch":{"type":"local","command":["echo","disabled"],"enabled":false},"custom":{"type":"local","command":["/bin/cat"],"enabled":true}}}\n' >"$TEST_CFG"
BACKUP_COUNT=0
disable_ondemand_mcps
assert_ok "needed mutations trigger one backup" "$([[ "$BACKUP_COUNT" -eq 1 ]] && echo 0 || echo 1)"
jq -e '(.mcp | has("context7") | not) and (.mcp | has("websearch") | not) and .mcp.playwright.enabled == false and .mcp.shadcn.enabled == false and .mcp.custom.enabled == true' "$TEST_CFG" >/dev/null
assert_ok "enabled/omitted MCPs disabled and invalid entries removed" "$?"

# 3. Immediate re-run is idempotent (zero backups).
BACKUP_COUNT=0
disable_ondemand_mcps
assert_ok "re-run after disable triggers zero backups" "$([[ "$BACKUP_COUNT" -eq 0 ]] && echo 0 || echo 1)"

# 4. Config without an mcp object is a clean no-op.
printf '{"theme":"dark"}\n' >"$TEST_CFG"
BACKUP_COUNT=0
disable_ondemand_mcps
assert_ok "config without mcp object triggers zero backups" "$([[ "$BACKUP_COUNT" -eq 0 ]] && echo 0 || echo 1)"

printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
