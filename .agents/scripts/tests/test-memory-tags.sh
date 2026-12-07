#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#41872: memory tags are never absent. store derives a default project tag,
# and backfill-tags repairs rows written before default tagging so the audit
# pulse's untagged-memory opportunity converges.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

export AIDEVOPS_MEMORY_DIR="$TEST_DIR/memory"
export AIDEVOPS_MEMORY_AUDIT_LOG_DIR="$TEST_DIR/audit"
mkdir -p "$AIDEVOPS_MEMORY_DIR" "$AIDEVOPS_MEMORY_AUDIT_LOG_DIR"

MEMORY_HELPER="$REPO_ROOT/.agents/scripts/memory-helper.sh"
AUDIT_PULSE="$REPO_ROOT/.agents/scripts/memory-audit-pulse.sh"
TEST_DB="$AIDEVOPS_MEMORY_DIR/memory.db"

fail() {
	local message="$1"
	printf 'FAIL: %s\n' "$message" >&2
	return 1
}

tags_for() {
	local memory_id="$1"
	sqlite3 "$TEST_DB" "SELECT tags FROM learnings WHERE id = '$memory_id';"
	return 0
}

# Initialize the schema through the helper so the test uses the real DDL.
"$MEMORY_HELPER" stats >/dev/null

# 1. Default tag is derived from the project basename.
stored_id=$("$MEMORY_HELPER" store --content "Default tag derivation check" \
	--type WORKING_SOLUTION --project "/srv/work/MyApp" 2>/dev/null | tail -1)
[[ -n "$stored_id" ]] || fail "store without --tags returned no memory id"
[[ "$(tags_for "$stored_id")" == "myapp" ]] ||
	fail "expected default tag 'myapp', got '$(tags_for "$stored_id")'"

# 2. Explicit tags always win over the derived default.
explicit_id=$("$MEMORY_HELPER" store --content "Explicit tag precedence check" \
	--type ERROR_FIX --tags "cors,nginx" --project "/srv/work/MyApp" 2>/dev/null | tail -1)
[[ "$(tags_for "$explicit_id")" == "cors,nginx" ]] ||
	fail "explicit tags were overwritten: '$(tags_for "$explicit_id")'"

# 3. Seed legacy rows the way pre-fix stores left them.
legacy_project_id="mem_20260101_legacyproject01"
legacy_empty_id="mem_20260101_legacyempty0001"
sqlite3 "$TEST_DB" \
	"INSERT INTO learnings (id, session_id, content, type, tags, confidence, created_at, event_date, project_path, source) VALUES ('$legacy_project_id', 'test-session', 'Legacy project memory', 'CONTEXT', '', 'medium', datetime('now'), datetime('now'), '/srv/work/Legacy App', 'test');"
sqlite3 "$TEST_DB" \
	"INSERT INTO learnings (id, session_id, content, type, tags, confidence, created_at, event_date, project_path, source) VALUES ('$legacy_empty_id', 'test-session', 'Legacy unscoped memory', 'CONTEXT', '   ', 'medium', datetime('now'), datetime('now'), '', 'test');"

# 4. Dry-run counts the debt without mutating rows.
dry_output=$("$MEMORY_HELPER" backfill-tags --dry-run 2>&1) ||
	fail "backfill-tags --dry-run exited non-zero: $dry_output"
[[ "$dry_output" =~ Would[[:space:]]+backfill[[:space:]]+2[[:space:]]+memories ]] ||
	fail "dry-run did not report two untagged memories: $dry_output"
[[ -z "$(tags_for "$legacy_project_id")" ]] || fail "dry-run mutated project-scoped legacy row"
[[ -z "$(tags_for "$legacy_empty_id" | tr -d ' ')" ]] || fail "dry-run mutated unscoped legacy row"

# 5. Live backfill applies the same derivation as store.
live_output=$("$MEMORY_HELPER" backfill-tags 2>&1) ||
	fail "backfill-tags exited non-zero: $live_output"
[[ "$live_output" =~ Backfilled[[:space:]]+2[[:space:]]+memories ]] ||
	fail "live backfill did not report two memories: $live_output"
[[ "$(tags_for "$legacy_project_id")" == "legacy-app" ]] ||
	fail "expected legacy project tag 'legacy-app', got '$(tags_for "$legacy_project_id")'"
[[ "$(tags_for "$legacy_empty_id")" == "general" ]] ||
	fail "expected unscoped tag 'general', got '$(tags_for "$legacy_empty_id")'"

# 6. Backfill is idempotent.
idempotent_output=$("$MEMORY_HELPER" backfill-tags 2>&1) ||
	fail "second backfill-tags exited non-zero: $idempotent_output"
[[ "$idempotent_output" == *"No untagged memories to backfill"* ]] ||
	fail "second backfill was not a no-op: $idempotent_output"

# 7. The audit pulse no longer reports untagged-memory debt.
audit_output=$("$AUDIT_PULSE" run --force --dry-run 2>&1) ||
	fail "audit dry-run exited non-zero: $audit_output"
if [[ "$audit_output" == *"memories have no tags"* ]]; then
	fail "audit pulse still reports untagged-memory debt: $audit_output"
fi
if [[ "$audit_output" != *"Tags backfilled:"* ]]; then
	fail "audit pulse report omitted the tags backfilled action: $audit_output"
fi

printf 'PASS: memory tags default, backfill, and audit debt convergence\n'
exit 0
