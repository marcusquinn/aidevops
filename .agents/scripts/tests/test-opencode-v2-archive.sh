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

# 9. OpenCode 2.4.6 V2 schema (project.time_active/time_archived, session_v2.time_busy,
#    session_inbox.wake_on_restart, session_part, blob/blob_ref, blob_v2,
#    codemode_repl_*, job, plus project-scoped artifact/automation preservation)
_seed_v2_246_core_tables() {
	local db="$1"
	sqlite3 "$db" <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE project (
  id text PRIMARY KEY, worktree text NOT NULL, vcs text, name text,
  icon_url text, icon_url_override text, icon_color text,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  time_initialized integer, sandboxes text NOT NULL, commands text,
  time_active integer DEFAULT 0 NOT NULL, time_archived integer
);
CREATE TABLE session_v2 (
  id text PRIMARY KEY, project_id text NOT NULL, workspace_id text, parent_id text,
  fork_session_id text, fork_boundary text, slug text NOT NULL, directory text NOT NULL,
  path text, title text, version text NOT NULL, share_url text,
  summary_additions integer, summary_deletions integer, summary_files integer,
  summary_diffs text, metadata text, cost real DEFAULT 0 NOT NULL,
  tokens_input integer DEFAULT 0 NOT NULL, tokens_output integer DEFAULT 0 NOT NULL,
  tokens_reasoning integer DEFAULT 0 NOT NULL, tokens_cache_read integer DEFAULT 0 NOT NULL,
  tokens_cache_write integer DEFAULT 0 NOT NULL, revert text, permission text,
  agent text, model text, time_created integer NOT NULL, time_updated integer NOT NULL,
  time_idle integer, time_viewed integer, idle_outcome text, time_compacting integer,
  time_archived integer, time_suspended integer, resume_attempts integer DEFAULT 0 NOT NULL,
  time_busy integer,
  FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
);
CREATE TABLE session_message (
  id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE session_part (
  message_id text NOT NULL, session_id text NOT NULL, ordinal integer NOT NULL,
  type text NOT NULL, call_id text, time_created integer NOT NULL,
  time_updated integer NOT NULL, data text NOT NULL,
  PRIMARY KEY(message_id, ordinal),
  FOREIGN KEY (message_id) REFERENCES session_message(id) ON DELETE CASCADE,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE session_inbox (
  id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, payload text NOT NULL,
  delivery text NOT NULL, enqueued_seq integer NOT NULL, time_created integer NOT NULL,
  wake_on_restart integer DEFAULT 0 NOT NULL,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE instruction_entry (
  session_id text NOT NULL, key text NOT NULL, value text, removed integer DEFAULT 0 NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  PRIMARY KEY(session_id, key),
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE instruction_state (
  session_id text PRIMARY KEY, epoch_start integer NOT NULL, through_seq integer NOT NULL,
  initial_values text NOT NULL, current_values text NOT NULL,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
SQL
	return 0
}

_seed_v2_246_ext_tables() {
	local db="$1"
	sqlite3 "$db" <<'SQL'
CREATE TABLE blob (
  hash text PRIMARY KEY, mime text NOT NULL, bytes integer NOT NULL,
  width integer, height integer, data blob NOT NULL, time_created integer NOT NULL
);
CREATE TABLE blob_ref (
  session_id text NOT NULL, message_id text NOT NULL, hash text NOT NULL, seq integer NOT NULL,
  PRIMARY KEY(session_id, message_id, hash),
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE,
  FOREIGN KEY (hash) REFERENCES blob(hash) ON DELETE CASCADE
);
CREATE TABLE blob_v2 (
  id text PRIMARY KEY, session_id text, hash text NOT NULL, mime text NOT NULL,
  bytes integer NOT NULL, name text, width integer, height integer, duration_ms integer,
  metadata text, time_created integer NOT NULL, time_updated integer NOT NULL
);
CREATE TABLE codemode_repl_blob (
  hash text PRIMARY KEY, bytes integer NOT NULL, data blob NOT NULL
);
CREATE TABLE codemode_repl_blob_ref (
  session_id text NOT NULL, hash text NOT NULL,
  PRIMARY KEY(session_id, hash),
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE codemode_repl_session (
  session_id text PRIMARY KEY, visible_seq integer NOT NULL, root_blob blob NOT NULL,
  bytes integer NOT NULL, time_updated integer NOT NULL, metadata text,
  FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
);
CREATE TABLE job (
  notification_id text PRIMARY KEY, id text NOT NULL, session_id text NOT NULL,
  child_session_id text, kind text NOT NULL, title text, status text NOT NULL,
  output text, error text, recovery text NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL
);
CREATE TABLE artifact (
  id text PRIMARY KEY, project_id text NOT NULL, session_id text,
  directory text NOT NULL, provider text NOT NULL, title text NOT NULL,
  entry text NOT NULL, url text NOT NULL, time_created integer NOT NULL,
  time_updated integer NOT NULL
);
CREATE TABLE automation (
  id text PRIMARY KEY, project_id text NOT NULL, session_id text,
  directory text NOT NULL, name text NOT NULL, trigger text NOT NULL,
  tz text NOT NULL, action text NOT NULL, status text DEFAULT 'active' NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL
);
CREATE TABLE event_sequence (aggregate_id text PRIMARY KEY, seq integer NOT NULL, owner_id text);
CREATE TABLE event (
  id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL,
  created integer DEFAULT 0 NOT NULL, type text NOT NULL, data text NOT NULL
);
SQL
	return 0
}

_seed_v2_246_active_db() {
	local db="$1"
	local old_ms="1700000000000"
	local newer_old_ms="1704067200000"
	local fresh_ms=$(($(date +%s) * 1000))
	_seed_v2_246_core_tables "$db"
	_seed_v2_246_ext_tables "$db"
	sqlite3 "$db" <<SQL
INSERT INTO project VALUES ('proj_246', '/repo/v246', 'git', 'V246 Repo', NULL, NULL, NULL, ${old_ms}, ${fresh_ms}, NULL, '[]', NULL, ${fresh_ms}, NULL);
INSERT INTO session_v2 VALUES ('ses_old_1', 'proj_246', NULL, NULL, NULL, NULL, 's1', '/repo/v246', NULL, 'Old 246 1', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.1, 100, 50, 0, 0, 0, NULL, NULL, 'build', NULL, ${old_ms}, ${old_ms}, ${old_ms}, NULL, 'succeeded', NULL, NULL, NULL, 0, ${old_ms});
INSERT INTO session_v2 VALUES ('ses_old_child', 'proj_246', NULL, 'ses_old_1', NULL, NULL, 's1c', '/repo/v246', NULL, 'Old 246 Child', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.05, 50, 20, 0, 0, 0, NULL, NULL, 'build', NULL, ${old_ms}, ${old_ms}, ${old_ms}, NULL, 'succeeded', NULL, NULL, NULL, 0, ${old_ms});
INSERT INTO session_v2 VALUES ('ses_old_2', 'proj_246', NULL, NULL, NULL, NULL, 's2', '/repo/v246', NULL, 'Old 246 2', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.2, 200, 80, 0, 0, 0, NULL, NULL, 'build', NULL, ${newer_old_ms}, ${newer_old_ms}, ${newer_old_ms}, NULL, 'succeeded', NULL, NULL, NULL, 0, ${newer_old_ms});
INSERT INTO session_v2 VALUES ('ses_fresh', 'proj_246', NULL, NULL, NULL, NULL, 'sf', '/repo/v246', NULL, 'Fresh 246', '2.4.6', NULL, 0, 0, 0, NULL, NULL, 0.0, 10, 5, 0, 0, 0, NULL, NULL, 'build', NULL, ${fresh_ms}, ${fresh_ms}, ${fresh_ms}, NULL, 'succeeded', NULL, NULL, NULL, 0, ${fresh_ms});
INSERT INTO session_message VALUES ('m1', 'ses_old_1', 'assistant', 1, ${old_ms}, ${old_ms}, '{"outcome":"succeeded"}');
INSERT INTO session_message VALUES ('m2', 'ses_old_child', 'assistant', 1, ${old_ms}, ${old_ms}, '{"outcome":"succeeded"}');
INSERT INTO session_message VALUES ('m3', 'ses_old_2', 'assistant', 1, ${newer_old_ms}, ${newer_old_ms}, '{"outcome":"succeeded"}');
INSERT INTO session_message VALUES ('m4', 'ses_fresh', 'assistant', 1, ${fresh_ms}, ${fresh_ms}, '{"outcome":"succeeded"}');
INSERT INTO session_part VALUES ('m1', 'ses_old_1', 0, 'text', NULL, ${old_ms}, ${old_ms}, '{"type":"text","text":"part 1"}');
INSERT INTO session_part VALUES ('m2', 'ses_old_child', 0, 'tool', 'call_1', ${old_ms}, ${old_ms}, '{"type":"tool","name":"shell"}');
INSERT INTO session_part VALUES ('m3', 'ses_old_2', 0, 'text', NULL, ${newer_old_ms}, ${newer_old_ms}, '{"type":"text","text":"part 2"}');
INSERT INTO session_part VALUES ('m4', 'ses_fresh', 0, 'text', NULL, ${fresh_ms}, ${fresh_ms}, '{"type":"text","text":"fresh part"}');
INSERT INTO session_inbox VALUES ('in1', 'ses_old_1', 'user', '{"k":"v"}', 'immediate', 1, ${old_ms}, 1);
INSERT INTO instruction_state VALUES ('ses_old_1', 0, 1, '[]', '[]');
INSERT INTO blob VALUES ('sha_shared', 'text/plain', 5, NULL, NULL, X'68656c6c6f', ${old_ms});
INSERT INTO blob_ref VALUES ('ses_old_1', 'm1', 'sha_shared', 1);
INSERT INTO blob_ref VALUES ('ses_old_2', 'm3', 'sha_shared', 1);
INSERT INTO blob_v2 VALUES ('bv2_1', 'ses_old_1', 'sha_shared', 'text/plain', 5, 'a.txt', NULL, NULL, NULL, NULL, ${old_ms}, ${old_ms});
INSERT INTO codemode_repl_blob VALUES ('repl_shared', 4, X'deadbeef');
INSERT INTO codemode_repl_blob_ref VALUES ('ses_old_1', 'repl_shared');
INSERT INTO codemode_repl_blob_ref VALUES ('ses_old_2', 'repl_shared');
INSERT INTO codemode_repl_session VALUES ('ses_old_1', 1, X'0102', 2, ${old_ms}, '{"lang":"js"}');
INSERT INTO job VALUES ('notif_1', 'job_1', 'ses_old_1', 'ses_old_child', 'subagent', 'Sub', 'completed', 'ok', NULL, 'none', ${old_ms}, ${old_ms});
INSERT INTO artifact VALUES ('art_1', 'proj_246', 'ses_old_1', '/repo/v246', 'local', 'Built App', 'index.html', 'https://example.test', ${old_ms}, ${old_ms});
INSERT INTO automation VALUES ('auto_1', 'proj_246', 'ses_old_1', '/repo/v246', 'Nightly', 'cron', 'UTC', 'run', 'active', ${old_ms}, ${old_ms});
INSERT INTO event_sequence VALUES ('ses_old_1', 1, 'owner1');
INSERT INTO event_sequence VALUES ('ses_old_2', 1, 'owner1');
INSERT INTO event_sequence VALUES ('ses_fresh', 1, 'owner1');
INSERT INTO event VALUES ('ev1', 'ses_old_1', 1, ${old_ms}, 'session.updated', '{"payload":"old1"}');
INSERT INTO event VALUES ('ev2', 'ses_old_2', 1, ${newer_old_ms}, 'session.updated', '{"payload":"old2"}');
INSERT INTO event VALUES ('ev3', 'ses_fresh', 1, ${fresh_ms}, 'session.updated', '{"payload":"fresh"}');
SQL
	return 0
}

_reset_v2_dbs
_seed_v2_246_active_db "$ACTIVE_DB"
out=$(_run_archive stats)
if [[ "$out" == *"Sessions:       4"* && "$out" == *"Session parts:  4"* ]]; then
	_pass "2.4.6 stats reports session_v2 and session_part counts"
else
	_fail "2.4.6 stats mismatch: $out"
fi

out=$(_run_archive archive --retention-days 30 --dry-run)
if [[ "$out" == *"Sessions:       3"* && "$out" == *"session_part: 3"* && "$out" == *"blob_ref: 2"* && "$out" == *"job: 1"* ]]; then
	_pass "2.4.6 archive --dry-run accepts full 2.4.6 schema and reports V2 session tables"
else
	_fail "2.4.6 archive --dry-run mismatch: $out"
fi

out=$(_run_archive archive --retention-days 30)
act_s=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")
act_parts=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_part;")
act_art=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM artifact;")
act_auto=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM automation;")
arch_parts=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_part;")
arch_blobs=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM blob;")
arch_refs=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM blob_ref;")
arch_bv2=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM blob_v2;")
arch_repl=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM codemode_repl_session;")
arch_jobs=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM job;")
arch_wake=$(sqlite3 "$ARCHIVE_DB" "SELECT wake_on_restart FROM session_inbox WHERE id='in1';")
arch_busy=$(sqlite3 "$ARCHIVE_DB" "SELECT time_busy FROM session_v2 WHERE id='ses_old_1';")
arch_proj_active=$(sqlite3 "$ARCHIVE_DB" "SELECT time_active FROM project WHERE id='proj_246';")
if [[ "$act_s" == "ses_fresh" && "$act_parts" == "1" && "$act_art" == "1" && "$act_auto" == "1" &&
	"$arch_parts" == "3" && "$arch_blobs" == "1" && "$arch_refs" == "2" && "$arch_bv2" == "1" &&
	"$arch_repl" == "1" && "$arch_jobs" == "1" && "$arch_wake" == "1" &&
	"$arch_busy" == "1700000000000" && "$arch_proj_active" -gt 0 ]]; then
	_pass "2.4.6 archive moves session_part, blobs, repl, job + new columns and preserves artifact/automation"
else
	_fail "2.4.6 archive mismatch: act_s=$act_s act_parts=$act_parts art=$act_art auto=$act_auto arch_parts=$arch_parts blobs=$arch_blobs refs=$arch_refs bv2=$arch_bv2 repl=$arch_repl jobs=$arch_jobs wake=$arch_wake busy=$arch_busy proj_active=$arch_proj_active out=$out"
fi

# Restore on 2.4.6 brings session_part, blob, blob_ref, blob_v2, repl, job, inbox back
out=$(_run_archive restore --session ses_old_1)
restored_parts=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_part WHERE session_id IN ('ses_old_1','ses_old_child');")
restored_refs=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM blob_ref WHERE session_id='ses_old_1';")
restored_repl=$(sqlite3 "$ACTIVE_DB" "SELECT metadata FROM codemode_repl_session WHERE session_id='ses_old_1';")
restored_job=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM job WHERE session_id='ses_old_1';")
restored_wake=$(sqlite3 "$ACTIVE_DB" "SELECT wake_on_restart FROM session_inbox WHERE id='in1';")
if [[ "$restored_parts" == "2" && "$restored_refs" == "1" && "$restored_repl" == '{"lang":"js"}' && "$restored_job" == "1" && "$restored_wake" == "1" ]]; then
	_pass "2.4.6 restore returns session_part, blob_ref, repl, job, and wake_on_restart intact"
else
	_fail "2.4.6 restore mismatch: parts=$restored_parts refs=$restored_refs repl=$restored_repl job=$restored_job wake=$restored_wake out=$out"
fi

# Re-archive and test migrate-segments with shared content-addressed blob & codemode_repl_blob across months
_run_archive archive --retention-days 30 >/dev/null
out=$(_run_archive migrate-segments --apply)
seg1="${SANDBOX}/opencode-archive-2023-11.db"
seg2="${SANDBOX}/opencode-archive-2024-01.db"
if [[ -f "$seg1" && -f "$seg2" && ! -f "$ARCHIVE_DB" &&
	"$(sqlite3 -readonly "$seg1" "SELECT COUNT(*) FROM session_part;")" == "2" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM session_part;")" == "1" &&
	"$(sqlite3 -readonly "$seg1" "SELECT COUNT(*) FROM blob;")" == "1" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM blob;")" == "1" ]]; then
	_pass "2.4.6 migrate-segments preserves session_part and shared content-addressed blobs across months"
else
	_fail "2.4.6 migrate-segments mismatch: out=$out"
fi

# 2.4.6 prune deletes expired session_part/job/repl rows while preserving artifact/automation
_reset_v2_dbs
_seed_v2_246_active_db "$ACTIVE_DB"
out=$(_run_archive prune --older-than-days 30 --apply)
if [[ "$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")" == "ses_fresh" &&
"$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_part;")" == "1" &&
"$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM job;")" == "0" &&
"$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM artifact;")" == "1" &&
"$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM automation;")" == "1" ]]; then
	_pass "2.4.6 prune deletes expired V2 dependents and leaves project artifact/automation intact"
else
	_fail "2.4.6 prune mismatch: out=$out"
fi

# 10. Pre-2.4.6 V2 archive DB migrates in place when archiving from a 2.4.6 active DB
_reset_v2_dbs
_seed_v2_core_tables "$ARCHIVE_DB"
sqlite3 "$ARCHIVE_DB" "INSERT INTO project VALUES ('proj_legacy', '/repo/legacy', 'git', 'Legacy', NULL, NULL, NULL, 1600000000000, 1600000000000, NULL, '[]', NULL); INSERT INTO session_v2 VALUES ('ses_legacy', 'proj_legacy', NULL, NULL, NULL, NULL, 'sl', '/repo/legacy', NULL, 'Legacy V2', '2.2.0', NULL, 0, 0, 0, NULL, NULL, 0.0, 1, 1, 0, 0, 0, NULL, NULL, 'build', NULL, 1600000000000, 1600000000000, NULL, NULL, NULL, NULL, NULL, NULL, 0);"
_seed_v2_246_active_db "$ACTIVE_DB"
out=$(_run_archive archive --retention-days 30)
if [[ "$out" == *"Migrated V2 archive schema columns"* &&
	"$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_v2 WHERE id IN ('ses_legacy','ses_old_1','ses_old_child','ses_old_2');")" == "4" &&
	"$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_part;")" == "3" ]]; then
	_pass "pre-2.4.6 V2 archive DB migrates columns and tables in place without losing existing rows"
else
	_fail "pre-2.4.6 V2 archive migration mismatch: out=$out"
fi

# 11. Resident V2 service idle gate (GH#43026): loopback /api/info + /api/session/active
#     when no location plugin heartbeat exists, with fail-closed security checks.
if command -v python3 >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
	v2_svc_root="${SANDBOX}/v2-service-fixture"
	v2_svc_db="${v2_svc_root}/data/opencode/opencode.db"
	v2_svc_state="${v2_svc_root}/state/opencode"
	v2_svc_file="${v2_svc_state}/service.json"
	v2_empty_activity="${SANDBOX}/empty-activity"
	mkdir -p "${v2_svc_db%/*}" "$v2_svc_state" "$v2_empty_activity"

	v2_mock_holder="${SANDBOX}/mock-lsof-v2svc"
	cat >"$v2_mock_holder" <<'SH'
#!/usr/bin/env bash
printf '43026\n'
SH
	chmod +x "$v2_mock_holder"

	v2_mock_ps="${SANDBOX}/mock-ps-v2svc"
	cat >"$v2_mock_ps" <<'SH'
#!/usr/bin/env bash
if [[ "${2:-}" == "etime=" ]]; then
	printf '02:00:00\n'
else
	printf '/opt/test/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode.exe\n'
fi
SH
	chmod +x "$v2_mock_ps"

	v2_srv_mode_file="${SANDBOX}/v2-srv-mode"
	v2_srv_port_file="${SANDBOX}/v2-srv-port"
	printf 'idle\n' >"$v2_srv_mode_file"
	python3 - "$v2_srv_mode_file" "$v2_srv_port_file" <<'PY' &
import base64
import http.server
import json
import sys

mode_file, port_file = sys.argv[1], sys.argv[2]
expected_auth = "Basic " + base64.b64encode(b"opencode:test-secret-43026").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass
    def do_GET(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return
        with open(mode_file, "r", encoding="utf-8") as fh:
            mode = fh.read().strip()
        if self.path == "/api/info":
            pid = 99999 if mode == "wrong-pid" else 43026
            payload = {"version": "2.4.6", "pid": pid}
        elif self.path == "/api/session/active":
            if mode == "busy":
                payload = {"data": {"ses_old_1": {"status": "busy"}}}
            elif mode == "unsafe-id":
                payload = {"data": {"../bad": {"status": "busy"}}}
            else:
                payload = {"data": {}}
        else:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
	v2_srv_pid=$!
	trap 'kill "$v2_srv_pid" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
	for _ in $(seq 1 50); do
		[[ -s "$v2_srv_port_file" ]] && break
		sleep 0.1
	done
	v2_srv_port=$(<"$v2_srv_port_file")

	_run_v2_held_archive() {
		local rc=0
		env OPENCODE_DB_PATH="$v2_svc_db" OPENCODE_ARCHIVE_DB="${v2_svc_db%/*}/opencode-archive.db" \
			OPENCODE_DB_HOLDER_COMMAND="$v2_mock_holder" OPENCODE_DB_PS_COMMAND="$v2_mock_ps" \
			OPENCODE_DB_ACTIVITY_DIR="$v2_empty_activity" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
			OPENCODE_DB_ARCHIVE_USER_IDLE_SECONDS=0 "$@" \
			bash "$ARCHIVE_HELPER" archive --retention-days 30 2>&1 || rc=$?
		return "$rc"
	}

	# 11a. Heartbeat-less idle V2 service passes in held mode (also tests 0.0.0.0 loopback normalization)
	rm -f "$v2_svc_db" "${v2_svc_db}-wal" "${v2_svc_db}-shm" "${v2_svc_db%/*}/opencode-archive.db"*
	_seed_v2_246_active_db "$v2_svc_db"
	printf '{"pid":43026,"url":"http://0.0.0.0:%s","password":"test-secret-43026"}\n' "$v2_srv_port" >"$v2_svc_file"
	printf 'idle\n' >"$v2_srv_mode_file"
	out=$(_run_v2_held_archive)
	if [[ "$out" == *"Idle gate passed"* && "$out" == *"VACUUM skipped"* &&
		"$(sqlite3 "$v2_svc_db" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")" == "ses_fresh" ]]; then
		_pass "heartbeat-less idle V2 service passes idle gate in held mode (including 0.0.0.0 loopback normalization)"
	else
		_fail "heartbeat-less idle V2 service mismatch: out=$out"
	fi

	# 11b. Busy session reported by /api/session/active is excluded (plus child) under per-session gate
	rm -f "$v2_svc_db" "${v2_svc_db}-wal" "${v2_svc_db}-shm" "${v2_svc_db%/*}/opencode-archive.db"*
	_seed_v2_246_active_db "$v2_svc_db"
	printf '{"pid":43026,"url":"http://127.0.0.1:%s","password":"test-secret-43026"}\n' "$v2_srv_port" >"$v2_svc_file"
	printf 'busy\n' >"$v2_srv_mode_file"
	out=$(_run_v2_held_archive)
	rem=$(sqlite3 "$v2_svc_db" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session_v2 ORDER BY id);")
	arch_ids=$(sqlite3 "${v2_svc_db%/*}/opencode-archive.db" "SELECT GROUP_CONCAT(id, ',') FROM session_v2;")
	if [[ "$rem" == "ses_fresh,ses_old_1,ses_old_child" && "$arch_ids" == "ses_old_2" ]]; then
		_pass "V2 service /api/session/active excludes active session and subagent child while archiving idle ones"
	else
		_fail "V2 service active-session exclusion mismatch: rem=$rem arch=$arch_ids out=$out"
	fi

	# 11c. With per-session gate disabled, busy V2 service defers (rc=2)
	rm -f "$v2_svc_db" "${v2_svc_db}-wal" "${v2_svc_db}-shm" "${v2_svc_db%/*}/opencode-archive.db"*
	_seed_v2_246_active_db "$v2_svc_db"
	set +e
	out=$(_run_v2_held_archive OPENCODE_DB_ARCHIVE_PER_SESSION_GATE=0)
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"has 1 busy session(s)"* && "$(sqlite3 "$v2_svc_db" "SELECT COUNT(*) FROM session_v2;")" == "4" ]]; then
		_pass "V2 service defers (rc=2) on active session when per-session gate is disabled"
	else
		_fail "V2 service busy defer mismatch: rc=$rc out=$out"
	fi

	# 11d. Fail-closed checks: wrong PID, 401 auth, non-loopback URL, unsafe active ID, symlinked service.json
	printf 'wrong-pid\n' >"$v2_srv_mode_file"
	set +e
	out=$(_run_v2_held_archive)
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"V2 service API probe unavailable"* ]]; then
		_pass "V2 service idle gate fails closed (rc=2) when /api/info PID mismatches holder PID"
	else
		_fail "V2 service wrong-PID fail-closed mismatch: rc=$rc out=$out"
	fi

	printf 'idle\n' >"$v2_srv_mode_file"
	printf '{"pid":43026,"url":"http://127.0.0.1:%s","password":"wrong-password"}\n' "$v2_srv_port" >"$v2_svc_file"
	set +e
	out=$(_run_v2_held_archive)
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"V2 service API probe unavailable"* ]]; then
		_pass "V2 service idle gate fails closed (rc=2) on HTTP 401 auth failure"
	else
		_fail "V2 service 401 fail-closed mismatch: rc=$rc out=$out"
	fi

	printf '{"pid":43026,"url":"http://192.0.2.1:%s","password":"test-secret-43026"}\n' "$v2_srv_port" >"$v2_svc_file"
	set +e
	out=$(_run_v2_held_archive)
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"V2 service API probe unavailable"* ]]; then
		_pass "V2 service idle gate fails closed (rc=2) on non-loopback service URL"
	else
		_fail "V2 service non-loopback fail-closed mismatch: rc=$rc out=$out"
	fi

	printf '{"pid":43026,"url":"http://127.0.0.1:%s","password":"test-secret-43026"}\n' "$v2_srv_port" >"$v2_svc_file"
	printf 'unsafe-id\n' >"$v2_srv_mode_file"
	set +e
	out=$(_run_v2_held_archive)
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"unparseable ID"* ]]; then
		_pass "V2 service idle gate fails closed (rc=2) when active session ID is unsafe"
	else
		_fail "V2 service unsafe-ID fail-closed mismatch: rc=$rc out=$out"
	fi

	mv "$v2_svc_file" "${v2_svc_file}.real"
	ln -s "${v2_svc_file}.real" "$v2_svc_file"
	printf 'idle\n' >"$v2_srv_mode_file"
	set +e
	out=$(_run_v2_held_archive OPENCODE_V2_SERVICE_FILE="$v2_svc_file")
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"has no activity heartbeat"* ]]; then
		_pass "V2 service idle gate refuses symlinked service.json and fails closed"
	else
		_fail "V2 service symlink fail-closed mismatch: rc=$rc out=$out"
	fi

	kill "$v2_srv_pid" 2>/dev/null || true
fi

# 12. OpenCode 2.6.4 native blob_ref_v2 schema (GH#43291): event expiry, archive,
#     shared-blob preservation for active sessions, restore, segmented migration,
#     prune, in-place upgrade of 2.4.6 archives, and fail-closed unknown tables.
_seed_v2_264_active_db() {
	local db="$1"
	local old_ms="1700000000000"
	_seed_v2_246_active_db "$db"
	sqlite3 "$db" <<SQL
CREATE TABLE blob_ref_v2 (
  session_id text NOT NULL,
  message_id text NOT NULL,
  blob_id text NOT NULL,
  seq integer NOT NULL,
  CONSTRAINT blob_ref_v2_pk PRIMARY KEY(session_id, message_id, blob_id),
  CONSTRAINT fk_blob_ref_v2_session_id_session_v2_id_fk FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE,
  CONSTRAINT fk_blob_ref_v2_blob_id_blob_v2_id_fk FOREIGN KEY (blob_id) REFERENCES blob_v2(id) ON DELETE CASCADE
);
CREATE INDEX blob_ref_v2_blob_idx ON blob_ref_v2 (blob_id);
CREATE INDEX blob_ref_v2_session_seq_idx ON blob_ref_v2 (session_id, seq);
-- Owned by ses_old_1, also referenced by active ses_fresh (must stay in active)
INSERT INTO blob_v2 VALUES ('bv2_shared_active', 'ses_old_1', 'sha_b2_active', 'image/png', 12, 'shared.png', 10, 10, NULL, NULL, ${old_ms}, ${old_ms});
-- Unowned (session_id IS NULL) blob shared across two archived months
INSERT INTO blob_v2 VALUES ('bv2_null_shared', NULL, 'sha_b2_null', 'text/plain', 8, 'null.txt', NULL, NULL, NULL, NULL, ${old_ms}, ${old_ms});
INSERT INTO blob_ref_v2 VALUES ('ses_old_1', 'm1', 'bv2_1', 1);
INSERT INTO blob_ref_v2 VALUES ('ses_old_1', 'm1', 'bv2_shared_active', 2);
INSERT INTO blob_ref_v2 VALUES ('ses_old_1', 'm1', 'bv2_null_shared', 3);
INSERT INTO blob_ref_v2 VALUES ('ses_old_2', 'm3', 'bv2_null_shared', 1);
INSERT INTO blob_ref_v2 VALUES ('ses_fresh', 'm4', 'bv2_shared_active', 1);
SQL
	return 0
}

_reset_v2_dbs
_seed_v2_264_active_db "$ACTIVE_DB"

# 12a. Event expiry accepts 2.6.4 blob_ref_v2 schema (no rc=3)
out=$(_run_archive archive --worker-events-only --worker-event-expiry-minutes 60)
if [[ "$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM event;")" == "ev3" ]]; then
	_pass "2.6.4 worker-events-only accepts native blob_ref_v2 schema"
else
	_fail "2.6.4 worker-events-only mismatch: out=$out"
fi
sqlite3 "$ACTIVE_DB" "INSERT INTO event VALUES ('ev1','ses_old_1',1,1700000000000,'session.updated','{\"payload\":\"old1\"}'),('ev2','ses_old_2',1,1704067200000,'session.updated','{\"payload\":\"old2\"}');"

# 12b. Full archive copies blob_ref_v2 + referenced blob_v2 (including NULL session_id)
#      and preserves active session's shared blob_v2 + blob_ref_v2
out=$(_run_archive archive --retention-days 30)
act_bv2=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 ORDER BY id);")
act_brv2=$(sqlite3 "$ACTIVE_DB" "SELECT session_id || ':' || blob_id || ':' || seq FROM blob_ref_v2 ORDER BY session_id, seq;")
arch_bv2=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 ORDER BY id);")
arch_brv2=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(session_id || ':' || blob_id || ':' || seq, ',') FROM (SELECT session_id, blob_id, seq FROM blob_ref_v2 ORDER BY session_id, seq);")
if [[ "$act_bv2" == "bv2_null_shared,bv2_shared_active" &&
	"$act_brv2" == "ses_fresh:bv2_shared_active:1" &&
	"$arch_bv2" == "bv2_1,bv2_null_shared,bv2_shared_active" &&
	"$arch_brv2" == "ses_old_1:bv2_1:1,ses_old_1:bv2_shared_active:2,ses_old_1:bv2_null_shared:3,ses_old_2:bv2_null_shared:1" ]]; then
	_pass "2.6.4 archive preserves blob_ref_v2 seq and protects active session shared blob_v2"
else
	_fail "2.6.4 archive mismatch: act_bv2=$act_bv2 act_brv2=$act_brv2 arch_bv2=$arch_bv2 arch_brv2=$arch_brv2 out=$out"
fi

# 12c. Restore returns ses_old_1 blob_ref_v2 + blob_v2 (keeping ses_old_2 archive refs intact)
out=$(_run_archive restore --session ses_old_1)
restored_brv2=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(session_id || ':' || blob_id || ':' || seq, ',') FROM (SELECT session_id, blob_id, seq FROM blob_ref_v2 WHERE session_id='ses_old_1' ORDER BY seq);")
restored_bv2=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 ORDER BY id);")
arch_rem_brv2=$(sqlite3 "$ARCHIVE_DB" "SELECT session_id || ':' || blob_id || ':' || seq FROM blob_ref_v2;")
arch_rem_bv2=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 ORDER BY id);")
if [[ "$restored_brv2" == "ses_old_1:bv2_1:1,ses_old_1:bv2_shared_active:2,ses_old_1:bv2_null_shared:3" &&
	"$restored_bv2" == "bv2_1,bv2_null_shared,bv2_shared_active" &&
	"$arch_rem_brv2" == "ses_old_2:bv2_null_shared:1" &&
	"$arch_rem_bv2" == *"bv2_null_shared"* ]]; then
	_pass "2.6.4 restore preserves blob_ref_v2 seq, shared blob_v2, and remaining archive refs"
else
	_fail "2.6.4 restore mismatch: restored_brv2=$restored_brv2 restored_bv2=$restored_bv2 arch_rem_brv2=$arch_rem_brv2 arch_rem_bv2=$arch_rem_bv2 out=$out"
fi

# 12d. Re-archive + migrate-segments + seal preserves shared blob_v2 across monthly segments
_run_archive archive --retention-days 30 >/dev/null
out=$(_run_archive migrate-segments --apply)
seg1="${SANDBOX}/opencode-archive-2023-11.db"
seg2="${SANDBOX}/opencode-archive-2024-01.db"
if [[ -f "$seg1" && -f "$seg2" &&
	"$(sqlite3 -readonly "$seg1" "SELECT COUNT(*) FROM blob_ref_v2;")" == "3" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM blob_ref_v2;")" == "1" &&
	"$(sqlite3 -readonly "$seg1" "SELECT COUNT(*) FROM blob_v2 WHERE id='bv2_null_shared';")" == "1" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM blob_v2 WHERE id='bv2_null_shared';")" == "1" ]]; then
	_pass "2.6.4 migrate-segments preserves blob_ref_v2 and shared blob_v2 across monthly segments"
else
	_fail "2.6.4 migrate-segments mismatch: out=$out"
fi

# 12e. Prune deletes expired blob_ref_v2/unshared blob_v2 while protecting active shared blob_v2
_reset_v2_dbs
_seed_v2_264_active_db "$ACTIVE_DB"
out=$(_run_archive prune --older-than-days 30 --apply)
prune_bv2=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 ORDER BY id);")
prune_brv2=$(sqlite3 "$ACTIVE_DB" "SELECT session_id || ':' || blob_id || ':' || seq FROM blob_ref_v2;")
if [[ "$prune_bv2" == "bv2_null_shared,bv2_shared_active" && "$prune_brv2" == "ses_fresh:bv2_shared_active:1" ]]; then
	_pass "2.6.4 prune removes expired blob_ref_v2/unshared blob_v2 and keeps active shared blob_v2"
else
	_fail "2.6.4 prune mismatch: bv2=$prune_bv2 brv2=$prune_brv2 out=$out"
fi

# 12f. Unknown session_id table on 2.6.4 DB still fails closed (rc=3)
sqlite3 "$ACTIVE_DB" "CREATE TABLE blob_ref_v3_unknown (session_id text NOT NULL, blob_id text NOT NULL);"
set +e
out=$(_run_archive archive --retention-days 30)
rc=$?
set -e
if [[ "$rc" -eq 3 && "$out" == *"table=blob_ref_v3_unknown"* && "$out" == *"unknown-session-table"* ]]; then
	_pass "2.6.4 archive still fails closed (rc=3) on genuinely unknown session_id table"
else
	_fail "2.6.4 unknown-table fail-closed mismatch: rc=$rc out=$out"
fi

# 13. OpenCode 2.6.6 doorbell + session_asset schema (GH#43485): archive,
#     shared blob_v2 protection via session_asset, restore, migrate-segments,
#     and prune.
_seed_v2_266_active_db() {
	local db="$1"
	local old_ms="1700000000000"
	_seed_v2_264_active_db "$db"
	sqlite3 "$db" <<SQL
ALTER TABLE session_v2 ADD COLUMN doorbell integer DEFAULT false NOT NULL;
CREATE INDEX session_v2_doorbell_idx ON session_v2 (id) WHERE "session_v2"."doorbell" = 1;
UPDATE session_v2 SET doorbell = 1 WHERE id = 'ses_old_1';
CREATE TABLE session_asset (
  id text PRIMARY KEY,
  session_id text NOT NULL,
  message_id text NOT NULL,
  seq integer NOT NULL,
  position integer NOT NULL,
  call_id text,
  source text NOT NULL,
  type text NOT NULL,
  mime text NOT NULL,
  name text,
  key text NOT NULL,
  blob_id text,
  path text,
  environment_id text,
  bytes integer,
  width integer,
  height integer,
  duration_ms integer,
  text text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  CONSTRAINT fk_session_asset_session_id_session_v2_id_fk FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE,
  CONSTRAINT fk_session_asset_blob_id_blob_v2_id_fk FOREIGN KEY (blob_id) REFERENCES blob_v2(id) ON DELETE SET NULL
);
CREATE INDEX session_asset_session_seq_idx ON session_asset (session_id, seq, position);
CREATE INDEX session_asset_session_key_idx ON session_asset (session_id, key);
CREATE INDEX session_asset_blob_idx ON session_asset (blob_id);
INSERT INTO blob_v2 VALUES ('bv2_asset_shared', 'ses_old_1', 'sha_asset_shared', 'image/png', 16, 'asset.png', 16, 16, NULL, NULL, ${old_ms}, ${old_ms});
INSERT INTO blob_v2 VALUES ('bv2_asset_null', NULL, 'sha_asset_null', 'text/plain', 9, 'null_asset.txt', NULL, NULL, NULL, NULL, ${old_ms}, ${old_ms});
INSERT INTO session_asset VALUES ('sa_old_1', 'ses_old_1', 'm1', 1, 0, NULL, 'tool', 'image', 'image/png', 'asset.png', 'k1', 'bv2_asset_shared', NULL, NULL, 16, 16, 16, NULL, NULL, ${old_ms}, ${old_ms});
INSERT INTO session_asset VALUES ('sa_old_2', 'ses_old_2', 'm3', 1, 0, NULL, 'tool', 'text', 'text/plain', 'null_asset.txt', 'k2', 'bv2_asset_null', NULL, NULL, 9, NULL, NULL, NULL, 'hello', ${old_ms}, ${old_ms});
INSERT INTO session_asset VALUES ('sa_fresh', 'ses_fresh', 'm4', 1, 0, NULL, 'tool', 'image', 'image/png', 'asset.png', 'k3', 'bv2_asset_shared', NULL, NULL, 16, 16, 16, NULL, NULL, ${old_ms}, ${old_ms});
SQL
	return 0
}

_reset_v2_dbs
_seed_v2_266_active_db "$ACTIVE_DB"

# 13a. Archive preserves doorbell + session_asset + protects active session_asset shared blob_v2
out=$(_run_archive archive --retention-days 30)
arch_doorbell=$(sqlite3 "$ARCHIVE_DB" "SELECT doorbell FROM session_v2 WHERE id='ses_old_1';")
act_sa=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session_asset ORDER BY id);")
arch_sa=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session_asset ORDER BY id);")
act_asset_blob=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM blob_v2 WHERE id='bv2_asset_shared';")
arch_asset_blobs=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM blob_v2 WHERE id LIKE 'bv2_asset_%' ORDER BY id);")
if [[ "$arch_doorbell" == "1" && "$act_sa" == "sa_fresh" && "$arch_sa" == "sa_old_1,sa_old_2" &&
	"$act_asset_blob" == "1" && "$arch_asset_blobs" == "bv2_asset_null,bv2_asset_shared" ]]; then
	_pass "2.6.6 archive carries doorbell, moves session_asset, and protects active shared blob_v2"
else
	_fail "2.6.6 archive mismatch: doorbell=$arch_doorbell act_sa=$act_sa arch_sa=$arch_sa act_asset_blob=$act_asset_blob arch_asset_blobs=$arch_asset_blobs out=$out"
fi

# 13b. Restore returns doorbell + session_asset + referenced blob_v2 cleanly
out=$(_run_archive restore --session ses_old_1)
restored_doorbell=$(sqlite3 "$ACTIVE_DB" "SELECT doorbell FROM session_v2 WHERE id='ses_old_1';")
restored_sa=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session_asset WHERE id='sa_old_1';")
arch_rem_sa=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session_asset ORDER BY id);")
if [[ "$restored_doorbell" == "1" && "$restored_sa" == "1" && "$arch_rem_sa" == "sa_old_2" ]]; then
	_pass "2.6.6 restore brings back doorbell and session_asset rows intact"
else
	_fail "2.6.6 restore mismatch: doorbell=$restored_doorbell restored_sa=$restored_sa arch_rem_sa=$arch_rem_sa out=$out"
fi

# 13c. Re-archive + migrate-segments preserves session_asset and its referenced NULL-owner blob_v2
_run_archive archive --retention-days 30 >/dev/null
out=$(_run_archive migrate-segments --apply)
seg1="${SANDBOX}/opencode-archive-2023-11.db"
seg2="${SANDBOX}/opencode-archive-2024-01.db"
if [[ -f "$seg1" && -f "$seg2" &&
	"$(sqlite3 -readonly "$seg1" "SELECT COUNT(*) FROM session_asset WHERE id='sa_old_1';")" == "1" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM session_asset WHERE id='sa_old_2';")" == "1" &&
	"$(sqlite3 -readonly "$seg2" "SELECT COUNT(*) FROM blob_v2 WHERE id='bv2_asset_null';")" == "1" ]]; then
	_pass "2.6.6 migrate-segments preserves session_asset and its referenced blob_v2"
else
	_fail "2.6.6 migrate-segments mismatch: out=$out"
fi

# 13d. Prune removes expired session_asset while keeping blob_v2 referenced by active session_asset
_reset_v2_dbs
_seed_v2_266_active_db "$ACTIVE_DB"
out=$(_run_archive prune --older-than-days 30 --apply)
prune_sa=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session_asset ORDER BY id);")
prune_asset_blob=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM blob_v2 WHERE id='bv2_asset_shared';")
if [[ "$prune_sa" == "sa_fresh" && "$prune_asset_blob" == "1" ]]; then
	_pass "2.6.6 prune removes expired session_asset and protects active shared blob_v2"
else
	_fail "2.6.6 prune mismatch: prune_sa=$prune_sa prune_asset_blob=$prune_asset_blob out=$out"
fi

# OpenCode 2.7.0: tool_state is session-owned, not just a schema exception.
_reset_v2_dbs
_seed_v2_266_active_db "$ACTIVE_DB"
sqlite3 "$ACTIVE_DB" <<'SQL'
CREATE TABLE tool_state (
  session_id text PRIMARY KEY REFERENCES session_v2(id) ON DELETE CASCADE,
  model text NOT NULL, epoch_start integer NOT NULL,
  baseline text NOT NULL, changes text NOT NULL
);
INSERT INTO tool_state VALUES ('ses_old_1','model-a',17,'{"read":true}','["edit"]'),
                              ('ses_fresh','model-b',23,'{}','[]');
SQL
tool_query="SELECT model,epoch_start,baseline,changes FROM tool_state WHERE session_id='ses_old_1';"
tool_before=$(sqlite3 "$ACTIVE_DB" "$tool_query")
_run_archive archive --retention-days 30 >/dev/null
if [[ "$(sqlite3 "$ARCHIVE_DB" "$tool_query")" == "$tool_before" &&
	"$(sqlite3 "$ACTIVE_DB" 'SELECT session_id FROM tool_state;')" == "ses_fresh" ]]; then
	_pass "2.7.0 moves only archived tool state"
else
	_fail "2.7.0 tool state was lost or moved across sessions"
fi
_run_archive restore --session ses_old_1 >/dev/null
if [[ "$(sqlite3 "$ACTIVE_DB" "$tool_query")" == "$tool_before" &&
	"$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM tool_state;')" == "0" ]]; then
	_pass "2.7.0 restores all tool state columns intact"
else
	_fail "2.7.0 tool state restore mismatch"
fi

# 14. Mixed V1+V2 databases (GH#43485): empty V2 residue passes as V1;
#     empty V1 residue passes as V2; both populated fails closed (rc=3).
_reset_v2_dbs
_seed_v2_266_active_db "$ACTIVE_DB"
sqlite3 "$ACTIVE_DB" <<'SQL'
CREATE TABLE session (
  id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
  directory text NOT NULL, title text NOT NULL, version text NOT NULL, share_url text,
  summary_additions integer, summary_deletions integer, summary_files integer, summary_diffs text,
  revert text, permission text, time_created integer NOT NULL, time_updated integer NOT NULL,
  time_compacting integer, time_archived integer, workspace_id text, path text, agent text,
  model text, cost real DEFAULT 0 NOT NULL, tokens_input integer DEFAULT 0 NOT NULL,
  tokens_output integer DEFAULT 0 NOT NULL, tokens_reasoning integer DEFAULT 0 NOT NULL,
  tokens_cache_read integer DEFAULT 0 NOT NULL, tokens_cache_write integer DEFAULT 0 NOT NULL,
  metadata text
);
SQL
# 14a. Mixed DB with empty V1 session table and populated session_v2 archives cleanly as V2
out=$(_run_archive archive --retention-days 30)
if [[ "$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session_v2;")" == "3" ]]; then
	_pass "mixed DB with empty session table and populated session_v2 archives cleanly as V2"
else
	_fail "mixed V2-populated DB mismatch: out=$out"
fi

# 14b. Mixed DB with BOTH session and session_v2 populated fails closed (rc=3)
_reset_v2_dbs
_seed_v2_266_active_db "$ACTIVE_DB"
sqlite3 "$ACTIVE_DB" <<'SQL'
CREATE TABLE session (
  id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
  directory text NOT NULL, title text NOT NULL, version text NOT NULL, share_url text,
  summary_additions integer, summary_deletions integer, summary_files integer, summary_diffs text,
  revert text, permission text, time_created integer NOT NULL, time_updated integer NOT NULL,
  time_compacting integer, time_archived integer, workspace_id text, path text, agent text,
  model text, cost real DEFAULT 0 NOT NULL, tokens_input integer DEFAULT 0 NOT NULL,
  tokens_output integer DEFAULT 0 NOT NULL, tokens_reasoning integer DEFAULT 0 NOT NULL,
  tokens_cache_read integer DEFAULT 0 NOT NULL, tokens_cache_write integer DEFAULT 0 NOT NULL,
  metadata text
);
INSERT INTO session (id, project_id, slug, directory, title, version, time_created, time_updated)
VALUES ('ses_v1_live', 'p1', 'v1', '/tmp/p1', 'V1 live', '1.19.6', 1700000000000, 1700000000000);
SQL
set +e
out=$(_run_archive archive --retention-days 30)
rc=$?
set -e
if [[ "$rc" -eq 3 && "$out" == *"mixed-v1-v2-populated"* ]]; then
	_pass "mixed DB with both session and session_v2 populated fails closed (rc=3)"
else
	_fail "mixed both-populated fail-closed mismatch: rc=$rc out=$out"
fi

# 14c. Mixed DB with populated V1 session and empty V2 residue + artifact table passes validation
sqlite3 "$ACTIVE_DB" <<'SQL'
DELETE FROM session_asset;
DELETE FROM blob_ref_v2;
DELETE FROM blob_v2;
DELETE FROM blob_ref;
DELETE FROM codemode_repl_blob_ref;
DELETE FROM codemode_repl_session;
DELETE FROM job;
DELETE FROM session_part;
DELETE FROM session_message;
DELETE FROM session_v2;
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE todo (session_id text NOT NULL, content text NOT NULL, status text NOT NULL, priority text NOT NULL, position integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE session_share (session_id text PRIMARY KEY, id text NOT NULL, secret text NOT NULL, url text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
SQL
if bash -c 'source "$1" && opencode_archive_schema_supported "$2" optional' _ "${SCRIPT_DIR}/../opencode-db-safety-lib.sh" "$ACTIVE_DB"; then
	_pass "mixed DB with populated V1 session and empty V2 residue + artifact passes validation"
else
	_fail "mixed V1-populated DB with empty V2 residue failed validation"
fi

# 14d. Emptied mixed V2 DB (both session_v2 and session empty, V2 companion tables present, no V1 message/part) stays classified as v2
EMPTY_MIXED_V2="${SANDBOX}/empty-mixed-v2.db"
sqlite3 "$EMPTY_MIXED_V2" <<'SQL'
CREATE TABLE project (id text PRIMARY KEY, worktree text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE session (id text PRIMARY KEY, project_id text NOT NULL, title text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE session_v2 (id text PRIMARY KEY, project_id text NOT NULL, title text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, doorbell integer);
CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, data text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE session_asset (id text PRIMARY KEY, session_id text NOT NULL, text text);
SQL
empty_v2_kind=$(bash -c 'source "$1" && _opencode_db_session_schema_kind "$2"' _ "${SCRIPT_DIR}/../opencode-db-safety-lib.sh" "$EMPTY_MIXED_V2")
if [[ "$empty_v2_kind" == "v2" ]]; then
	_pass "emptied mixed V2 DB preserves v2 schema classification after last session archived"
else
	_fail "emptied mixed V2 DB classified as '${empty_v2_kind}' instead of v2"
fi

printf '\nV2 archive tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
