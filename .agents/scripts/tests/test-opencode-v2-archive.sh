#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for OpenCode 2 (session_v2 / session_message) archive,
# restore, prune, event expiry, segmented migration, sealing, inventory, and
# fail-closed schema validation.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIVE_HELPER="${SCRIPT_DIR}/../opencode-db-archive.sh"

if ! command -v sqlite3 >/dev/null 2>&1; then
	printf 'SKIP: sqlite3 not available\n'
	exit 0
fi

PASS=0
FAIL=0

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

ACTIVE_DB="${SANDBOX}/opencode.db"
ARCHIVE_DB="${SANDBOX}/opencode-archive.db"
MOCK_LSOF="${SANDBOX}/mock-lsof"
cat >"$MOCK_LSOF" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$MOCK_LSOF"

export OPENCODE_DB_HEADLESS_LEDGER="${SANDBOX}/headless-ledger.db"
export OPENCODE_DB_ARCHIVE_STATE_DIR="${SANDBOX}/archive-state"
export AIDEVOPS_PULSE_TMP_DIR="${SANDBOX}/pulse"
export OPENCODE_DB_HOLDER_COMMAND="$MOCK_LSOF"
export OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0

_reset_v2_dbs() {
	rm -rf "$OPENCODE_DB_ARCHIVE_STATE_DIR"
	rm -f "$ACTIVE_DB" "${ACTIVE_DB}-wal" "${ACTIVE_DB}-shm"
	rm -f "${SANDBOX}"/opencode-archive*.db "${SANDBOX}"/opencode-archive*.db-wal "${SANDBOX}"/opencode-archive*.db-shm
	rm -f "${SANDBOX}"/opencode-archive-manifest.tsv "${SANDBOX}"/opencode-archive-index.db
	return 0
}

_seed_v2_core_tables() {
	local db="$1"
	sqlite3 "$db" <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE project (
  id text PRIMARY KEY, worktree text NOT NULL, vcs text, name text,
  icon_url text, icon_url_override text, icon_color text,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  time_initialized integer, sandboxes text NOT NULL, commands text
);
CREATE TABLE session_v2 (
  id text PRIMARY KEY, project_id text NOT NULL, workspace_id text, parent_id text,
  fork_session_id text, fork_boundary text, slug text NOT NULL, directory text NOT NULL,
  path text, title text NOT NULL, version text NOT NULL, share_url text,
  summary_additions integer, summary_deletions integer, summary_files integer,
  summary_diffs text, metadata text, cost real NOT NULL DEFAULT 0,
  tokens_input integer NOT NULL DEFAULT 0, tokens_output integer NOT NULL DEFAULT 0,
  tokens_reasoning integer NOT NULL DEFAULT 0, tokens_cache_read integer NOT NULL DEFAULT 0,
  tokens_cache_write integer NOT NULL DEFAULT 0, revert text, permission text,
  agent text, model text, time_created integer NOT NULL, time_updated integer NOT NULL,
  time_idle integer, time_viewed integer, idle_outcome text, time_compacting integer,
  time_archived integer, time_suspended integer, resume_attempts integer NOT NULL DEFAULT 0,
  FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
);
CREATE TABLE session_message (
  id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE session_inbox (
  id text PRIMARY KEY, session_id text NOT NULL, type text, payload text,
  delivery text, enqueued_seq integer, time_created integer,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE session_pending (
  id text PRIMARY KEY, session_id text NOT NULL, type text, data text,
  delivery text, admitted_seq integer, time_created integer,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE instruction_entry (
  session_id text NOT NULL, key text NOT NULL, value text, removed integer,
  time_created integer, time_updated integer, PRIMARY KEY(session_id, key),
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE instruction_state (
  session_id text PRIMARY KEY, epoch_start integer, through_seq integer,
  initial_values text, current_values text,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE event_sequence (aggregate_id text PRIMARY KEY, seq integer NOT NULL, owner_id text);
CREATE TABLE event (
  id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL,
  type text NOT NULL, data text NOT NULL, created integer DEFAULT 0 NOT NULL
);
CREATE TABLE kv (key text PRIMARY KEY, value text NOT NULL);
SQL
	return 0
}

_seed_v2_active_db() {
	local db="$1"
	local old_ms="1700000000000"
	local newer_old_ms="1704067200000"
	local fresh_ms=$(($(date +%s) * 1000))
	_seed_v2_core_tables "$db"
	sqlite3 "$db" <<SQL
INSERT INTO project VALUES ('proj_v2', '/repo/v2', 'git', 'V2 Repo', NULL, NULL, NULL, ${old_ms}, ${fresh_ms}, NULL, '[]', NULL);
INSERT INTO session_v2 VALUES ('ses_old_1', 'proj_v2', NULL, NULL, NULL, NULL, 's1', '/repo/v2', NULL, 'Old V2 Session 1', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.1, 100, 50, 0, 0, 0, NULL, NULL, 'build', NULL, ${old_ms}, ${old_ms}, NULL, NULL, NULL, NULL, NULL, NULL, 0);
INSERT INTO session_v2 VALUES ('ses_old_child', 'proj_v2', NULL, 'ses_old_1', NULL, NULL, 's1c', '/repo/v2', NULL, 'Old V2 Child', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.05, 50, 20, 0, 0, 0, NULL, NULL, 'build', NULL, ${old_ms}, ${old_ms}, NULL, NULL, NULL, NULL, NULL, NULL, 0);
INSERT INTO session_v2 VALUES ('ses_old_2', 'proj_v2', NULL, NULL, NULL, NULL, 's2', '/repo/v2', NULL, 'Old V2 Session 2', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.2, 200, 80, 0, 0, 0, NULL, NULL, 'build', NULL, ${newer_old_ms}, ${newer_old_ms}, NULL, NULL, NULL, NULL, NULL, NULL, 0);
INSERT INTO session_v2 VALUES ('ses_fresh', 'proj_v2', NULL, NULL, NULL, NULL, 'sf', '/repo/v2', NULL, 'Fresh V2 Session', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.0, 10, 5, 0, 0, 0, NULL, NULL, 'build', NULL, ${fresh_ms}, ${fresh_ms}, NULL, NULL, NULL, NULL, NULL, NULL, 0);
INSERT INTO session_message VALUES ('m1', 'ses_old_1', 'user', 1, ${old_ms}, ${old_ms}, '{"text":"hello v2"}');
INSERT INTO session_message VALUES ('m2', 'ses_old_child', 'assistant', 1, ${old_ms}, ${old_ms}, '{"content":[{"type":"text","text":"child reply"}]}');
INSERT INTO session_message VALUES ('m3', 'ses_old_2', 'user', 1, ${newer_old_ms}, ${newer_old_ms}, '{"text":"month 2"}');
INSERT INTO session_message VALUES ('m4', 'ses_fresh', 'user', 1, ${fresh_ms}, ${fresh_ms}, '{"text":"fresh msg"}');
INSERT INTO session_inbox VALUES ('in1', 'ses_old_1', 'user', '{"k":"v"}', 'immediate', 1, ${old_ms});
INSERT INTO session_pending VALUES ('pend1', 'ses_old_1', 'tool', '{}', 'immediate', 1, ${old_ms});
INSERT INTO instruction_entry VALUES ('ses_old_1', 'k1', 'rule', 0, ${old_ms}, ${old_ms});
INSERT INTO instruction_state VALUES ('ses_old_1', 0, 1, '[]', '[]');
INSERT INTO event_sequence VALUES ('ses_old_1', 1, 'owner1');
INSERT INTO event_sequence VALUES ('ses_old_2', 1, 'owner1');
INSERT INTO event_sequence VALUES ('ses_fresh', 1, 'owner1');
INSERT INTO event VALUES ('ev1', 'ses_old_1', 1, 'session.updated', '{"payload":"old1"}', ${old_ms});
INSERT INTO event VALUES ('ev2', 'ses_old_2', 1, 'session.updated', '{"payload":"old2"}', ${newer_old_ms});
INSERT INTO event VALUES ('ev3', 'ses_fresh', 1, 'session.updated', '{"payload":"fresh"}', ${fresh_ms});
INSERT INTO kv VALUES ('theme', 'dark');
SQL
	return 0
}

_run_archive() {
	local rc=0
	OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
		bash "$ARCHIVE_HELPER" "$@" 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		return 0
	fi
	return "$rc"
}

# 1. stats and dry-run on pure V2 DB
_reset_v2_dbs
_seed_v2_active_db "$ACTIVE_DB"
out=$(_run_archive stats)
if [[ "$out" == *"Sessions:       4"* && "$out" == *"Session msgs:   4"* && "$out" == *"Events:         3"* ]]; then
	_pass "stats reports V2 session_v2, session_message, and event counts"
else
	_fail "stats mismatch on V2 DB: $out"
fi

out=$(_run_archive archive --retention-days 30 --dry-run)
if [[ "$out" == *"Sessions:       3"* && "$out" == *"Session msgs:   3"* && "$out" == *"session_inbox: 1"* ]]; then
	_pass "archive --dry-run counts V2 eligible sessions, messages, and inbox tables"
else
	_fail "archive --dry-run mismatch on V2 DB: $out"
fi

# 2. worker-events-only expires idle V2 events while preserving transcripts and fresh events
out=$(_run_archive archive --worker-events-only --worker-event-expiry-minutes 60)
ev_rem=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM event;")
msg_rem=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_message;")
if [[ "$ev_rem" == "ev3" && "$msg_rem" == "4" ]]; then
	_pass "worker-events-only expires idle V2 events and preserves fresh event + transcripts"
else
	_fail "worker-events-only V2 mismatch: ev_rem=$ev_rem msg_rem=$msg_rem out=$out"
fi

# Re-seed events for full archive/restore test
sqlite3 "$ACTIVE_DB" "INSERT INTO event VALUES ('ev1','ses_old_1',1,'session.updated','{\"payload\":\"old1\"}',1700000000000),('ev2','ses_old_2',1,'session.updated','{\"payload\":\"old2\"}',1704067200000);"

# 3. Full V2 archive moves old sessions + children + inbox + events and preserves kv/fresh
out=$(_run_archive archive --retention-days 30)
act_s=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")
arch_s=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_v2;")
arch_m=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_message;")
arch_in=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_inbox;")
kv_val=$(sqlite3 "$ACTIVE_DB" "SELECT value FROM kv WHERE key='theme';")
if [[ "$act_s" == "ses_fresh" && "$arch_s" == "3" && "$arch_m" == "3" && "$arch_in" == "1" && "$kv_val" == "dark" ]]; then
	_pass "full V2 archive moves old sessions + dependents cleanly and preserves fresh + kv"
else
	_fail "full V2 archive mismatch: act_s=$act_s arch_s=$arch_s arch_m=$arch_m arch_in=$arch_in kv=$kv_val out=$out"
fi

# 4. V2 restore brings parent + subagent child + inbox + events back into active DB
out=$(_run_archive restore --session ses_old_1)
act_restored=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_v2 WHERE id IN ('ses_old_1','ses_old_child');")
act_inbox=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_inbox WHERE session_id='ses_old_1';")
arch_left=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")
if [[ "$act_restored" == "2" && "$act_inbox" == "1" && "$arch_left" == "ses_old_2" ]]; then
	_pass "V2 restore returns parent + child session and dependent rows to active DB"
else
	_fail "V2 restore mismatch: act_restored=$act_restored act_inbox=$act_inbox arch_left=$arch_left out=$out"
fi

# 5. Re-archive and test migrate-segments + seal on V2 archive DB
_run_archive archive --retention-days 30 >/dev/null
out=$(_run_archive migrate-segments --apply)
seg1="${SANDBOX}/opencode-archive-2023-11.db"
seg2="${SANDBOX}/opencode-archive-2024-01.db"
if [[ -f "$seg1" && -f "$seg2" && ! -f "$ARCHIVE_DB" ]]; then
	_pass "migrate-segments splits V2 legacy archive into monthly segments"
else
	_fail "migrate-segments V2 mismatch: seg1=$(test -f "$seg1" && echo yes || echo no) seg2=$(test -f "$seg2" && echo yes || echo no) out=$out"
fi

out=$(_run_archive seal)
if [[ -f "${SANDBOX}/opencode-archive-manifest.tsv" && "$(grep -c 'opencode-archive-202' "${SANDBOX}/opencode-archive-manifest.tsv")" -eq 2 ]]; then
	_pass "seal seals completed V2 monthly segments"
else
	_fail "seal V2 mismatch: $out"
fi

# Restore from a sealed V2 segment copies back without modifying sealed segment
out=$(_run_archive restore --session ses_old_2)
act_has_2=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_v2 WHERE id='ses_old_2';")
seg_has_2=$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM session_v2 WHERE id='ses_old_2';")
if [[ "$act_has_2" == "1" && "$seg_has_2" == "1" ]]; then
	_pass "V2 restore copies from sealed segment without mutating immutable segment"
else
	_fail "V2 sealed restore mismatch: act=$act_has_2 seg=$seg_has_2 out=$out"
fi

# 6. Prune on pure V2 DB (dry-run + apply)
_reset_v2_dbs
_seed_v2_active_db "$ACTIVE_DB"
out=$(_run_archive prune --older-than-days 30 --dry-run)
if [[ "$out" == *"would permanently delete 3 session(s) from active DB"* ]]; then
	_pass "V2 prune --dry-run counts eligible V2 sessions"
else
	_fail "V2 prune --dry-run mismatch: $out"
fi
out=$(_run_archive prune --older-than-days 30 --apply)
act_after_prune=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")
if [[ "$act_after_prune" == "ses_fresh" ]]; then
	_pass "V2 prune --apply deletes expired V2 sessions and keeps fresh session"
else
	_fail "V2 prune --apply mismatch: act=$act_after_prune out=$out"
fi

# 7. Fail-closed unknown session_id table in V2 DB refuses archive (rc=3)
_reset_v2_dbs
_seed_v2_active_db "$ACTIVE_DB"
sqlite3 "$ACTIVE_DB" "CREATE TABLE session_future_secret (id text PRIMARY KEY, session_id text NOT NULL);"
set +e
out=$(_run_archive archive --retention-days 30)
rc=$?
set -e
if [[ "$rc" -eq 3 && "$out" == *"table=session_future_secret"* && "$out" == *"unknown-session-table"* ]]; then
	_pass "V2 archive fails closed (rc=3) when unknown session_id table is present"
else
	_fail "V2 fail-closed mismatch: rc=$rc out=$out"
fi

# 8. Inventory discovers isolated V2 DB when AIDEVOPS_OPENCODE_V2_ROOT is set
v2_root="${SANDBOX}/v2-runtime"
v2_db="${v2_root}/data/opencode/opencode.db"
mkdir -p "${v2_db%/*}"
_seed_v2_active_db "$v2_db"
# shellcheck source=../opencode-db-inventory-lib.sh
source "${SCRIPT_DIR}/../opencode-db-inventory-lib.sh"
inv_found=0
while IFS= read -r -d '' inv_db; do
	[[ "$inv_db" == "$v2_db" ]] && inv_found=1
done < <(AIDEVOPS_OPENCODE_V2_ROOT="$v2_root" AIDEVOPS_OPENCODE_V2_DATA_HOME="" \
	OPENCODE_INTERACTIVE_ROOT="${SANDBOX}/empty-int" OPENCODE_SERVER_ROOT="${SANDBOX}/empty-srv" \
	opencode_db_inventory "$ACTIVE_DB")
if [[ "$inv_found" -eq 1 ]]; then
	_pass "opencode_db_inventory discovers isolated OpenCode 2 DB"
else
	_fail "opencode_db_inventory missed isolated V2 DB: $v2_db"
fi

printf '\nV2 archive tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
