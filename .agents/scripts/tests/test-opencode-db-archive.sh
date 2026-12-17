#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for opencode-db-archive.sh schema drift handling.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../opencode-db-archive.sh"

if [[ ! -x "$HELPER" ]]; then
	printf 'FAIL: helper not executable at %s\n' "$HELPER"
	exit 1
fi

if ! command -v sqlite3 >/dev/null 2>&1; then
	printf 'SKIP: sqlite3 not available\n'
	exit 0
fi

PASS=0
FAIL=0

_pass() {
	local msg="$1"
	PASS=$((PASS + 1))
	printf '  \033[0;32mPASS\033[0m %s\n' "$msg"
	return 0
}

_fail() {
	local msg="$1"
	FAIL=$((FAIL + 1))
	printf '  \033[0;31mFAIL\033[0m %s\n' "$msg"
	return 0
}

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

ACTIVE_DB="${SANDBOX}/opencode.db"
ARCHIVE_DB="${SANDBOX}/opencode-archive.db"
# Never classify against the host's real headless-runtime ledger.
export OPENCODE_DB_HEADLESS_LEDGER="${SANDBOX}/headless-ledger.db"

# Batch-adaptation state (GH#38590) must never touch the host's real logs dir.
export OPENCODE_DB_ARCHIVE_STATE_DIR="${SANDBOX}/archive-state"

# Never scan the host's live pulse worker logs for active sessions (GH#40443):
# on a busy host that scan made every archive call slower and host-dependent.
export AIDEVOPS_PULSE_TMP_DIR="${SANDBOX}/pulse"

_reset_dbs() {
	rm -rf "$OPENCODE_DB_ARCHIVE_STATE_DIR"
	rm -f "$ACTIVE_DB" "$ARCHIVE_DB" "${ACTIVE_DB}-wal" "${ACTIVE_DB}-shm" "${ARCHIVE_DB}-wal" "${ARCHIVE_DB}-shm"
	return 0
}

_make_active_db_with_session_path() {
	sqlite3 "$ACTIVE_DB" <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE project (
  id text PRIMARY KEY,
  worktree text NOT NULL,
  vcs text,
  name text,
  icon_url text,
  icon_color text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_initialized integer,
  sandboxes text NOT NULL,
  commands text,
  icon_url_override text
);
CREATE TABLE session (
  id text PRIMARY KEY,
  project_id text NOT NULL,
  parent_id text,
  slug text NOT NULL,
  directory text NOT NULL,
  title text NOT NULL,
  version text NOT NULL,
  share_url text,
  summary_additions integer,
  summary_deletions integer,
  summary_files integer,
  summary_diffs text,
  revert text,
  permission text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_compacting integer,
  time_archived integer,
  workspace_id text,
  path text
);
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE todo (session_id text NOT NULL, content text NOT NULL, status text NOT NULL, priority text NOT NULL, position integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, PRIMARY KEY(session_id, position));
CREATE TABLE session_share (session_id text PRIMARY KEY, id text NOT NULL, secret text NOT NULL, url text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE event (id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL, type text NOT NULL, data text NOT NULL);
CREATE UNIQUE INDEX event_aggregate_seq_idx ON event (aggregate_id, seq);
CREATE INDEX event_aggregate_type_seq_idx ON event (aggregate_id, type, seq);
INSERT INTO project VALUES ('proj1', '/tmp/worktree', 'git', 'project', NULL, NULL, 1, 1, NULL, '{}', NULL, NULL);
INSERT INTO session VALUES ('ses1', 'proj1', NULL, 'slug', '/tmp/dir', 'title', '1.0.0', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 1, 1, NULL, NULL, 'workspace1', '/tmp/session-path');
INSERT INTO message VALUES ('msg1', 'ses1', 1, 1, '{}');
INSERT INTO event VALUES ('evt1', 'ses1', 1, 'session.updated.1', '{"ok":true}');
SQL
	return 0
}

_make_legacy_archive_db_without_session_path() {
	sqlite3 "$ARCHIVE_DB" <<'SQL'
CREATE TABLE project (
  id text PRIMARY KEY,
  worktree text NOT NULL,
  vcs text,
  name text,
  icon_url text,
  icon_color text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_initialized integer,
  sandboxes text NOT NULL,
  commands text,
  icon_url_override text
);
CREATE TABLE session (
  id text PRIMARY KEY,
  project_id text NOT NULL,
  parent_id text,
  slug text NOT NULL,
  directory text NOT NULL,
  title text NOT NULL,
  version text NOT NULL,
  share_url text,
  summary_additions integer,
  summary_deletions integer,
  summary_files integer,
  summary_diffs text,
  revert text,
  permission text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_compacting integer,
  time_archived integer,
  workspace_id text
);
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE todo (session_id text NOT NULL, content text NOT NULL, status text NOT NULL, priority text NOT NULL, position integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, PRIMARY KEY(session_id, position));
CREATE TABLE session_share (session_id text PRIMARY KEY, id text NOT NULL, secret text NOT NULL, url text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
SQL
	return 0
}

_make_active_db_1_18_3() {
	sqlite3 "$ACTIVE_DB" <<'SQL'
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE project (
  id text PRIMARY KEY,
  worktree text NOT NULL,
  vcs text,
  name text,
  icon_url text,
  icon_color text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_initialized integer,
  sandboxes text NOT NULL,
  commands text,
  icon_url_override text
);
CREATE TABLE session (
  id text PRIMARY KEY,
  project_id text NOT NULL,
  parent_id text,
  slug text NOT NULL,
  directory text NOT NULL,
  title text NOT NULL,
  version text NOT NULL,
  share_url text,
  summary_additions integer,
  summary_deletions integer,
  summary_files integer,
  summary_diffs text,
  revert text,
  permission text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_compacting integer,
  time_archived integer,
  workspace_id text,
  path text,
  agent text,
  model text,
  cost real DEFAULT 0 NOT NULL,
  tokens_input integer DEFAULT 0 NOT NULL,
  tokens_output integer DEFAULT 0 NOT NULL,
  tokens_reasoning integer DEFAULT 0 NOT NULL,
  tokens_cache_read integer DEFAULT 0 NOT NULL,
  tokens_cache_write integer DEFAULT 0 NOT NULL,
  metadata text,
  FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
);
CREATE INDEX session_project_idx ON session (project_id);
CREATE INDEX session_parent_idx ON session (parent_id);
CREATE INDEX session_workspace_idx ON session (workspace_id);
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE INDEX message_session_time_created_id_idx ON message (session_id, time_created, id);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL, FOREIGN KEY (message_id) REFERENCES message(id) ON DELETE CASCADE);
CREATE INDEX part_session_idx ON part (session_id);
CREATE INDEX part_message_id_id_idx ON part (message_id, id);
CREATE TABLE todo (session_id text NOT NULL, content text NOT NULL, status text NOT NULL, priority text NOT NULL, position integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, PRIMARY KEY(session_id, position), FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE INDEX todo_session_idx ON todo (session_id);
CREATE TABLE session_share (session_id text PRIMARY KEY, id text NOT NULL, secret text NOT NULL, url text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL, seq integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE UNIQUE INDEX session_message_session_seq_idx ON session_message (session_id, seq);
CREATE INDEX session_message_session_time_created_id_idx ON session_message (session_id, time_created, id);
CREATE INDEX session_message_session_type_seq_idx ON session_message (session_id, type, seq);
CREATE INDEX session_message_time_created_idx ON session_message (time_created);
CREATE TABLE session_input (id text PRIMARY KEY, session_id text NOT NULL, prompt text NOT NULL, delivery text NOT NULL, admitted_seq integer NOT NULL, promoted_seq integer, time_created integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE UNIQUE INDEX session_input_session_admitted_seq_idx ON session_input (session_id, admitted_seq);
CREATE INDEX session_input_session_pending_delivery_seq_idx ON session_input (session_id, promoted_seq, delivery, admitted_seq);
CREATE UNIQUE INDEX session_input_session_promoted_seq_idx ON session_input (session_id, promoted_seq);
CREATE TABLE session_context_epoch (session_id text PRIMARY KEY, baseline text NOT NULL, snapshot text NOT NULL, baseline_seq integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE event_sequence (aggregate_id text PRIMARY KEY, seq integer NOT NULL, owner_id text);
CREATE TABLE event (id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL, type text NOT NULL, data text NOT NULL, FOREIGN KEY (aggregate_id) REFERENCES event_sequence(aggregate_id) ON DELETE CASCADE);
CREATE UNIQUE INDEX event_aggregate_seq_idx ON event (aggregate_id, seq);
CREATE INDEX event_aggregate_type_seq_idx ON event (aggregate_id, type, seq);

INSERT INTO project VALUES ('proj-1183', '/fixture/worktree', 'git', 'fixture', NULL, '#abcdef', 10, 20, 15, '{"sandboxes":[]}', '{"build":"run"}', 'fixture-icon');
INSERT INTO session VALUES ('ses-1183', 'proj-1183', NULL, 'slug-1183', '/fixture/directory', 'Fixture title', '1.18.3', NULL, 3, 4, 5, '{"files":["a"]}', '{"snapshot":"r"}', '{"allow":"all"}', 100, 200, 150, NULL, 'workspace-1183', '/fixture/session', 'fixture-agent', 'fixture/model', 12.75, 101, 202, 303, 404, 505, '{"meta":"value"}');
INSERT INTO message VALUES ('msg-1183', 'ses-1183', 101, 201, '{"role":"assistant"}');
INSERT INTO part VALUES ('part-1183', 'msg-1183', 'ses-1183', 102, 202, '{"text":"payload"}');
INSERT INTO todo VALUES ('ses-1183', 'archive fixture', 'pending', 'high', 0, 103, 203);
INSERT INTO session_share VALUES ('ses-1183', 'share-1183', 'fixture-secret', 'fixture-url', 104, 204);
INSERT INTO session_message VALUES ('session-msg-1183', 'ses-1183', 'assistant', 105, 205, '{"content":"session-message"}', 7);
INSERT INTO session_input VALUES ('input-1183', 'ses-1183', 'fixture prompt', 'promoted', 8, 9, 106);
INSERT INTO session_context_epoch VALUES ('ses-1183', '{"baseline":1}', '{"snapshot":2}', 6);
INSERT INTO event_sequence VALUES ('ses-1183', 11, 'owner-1183');
INSERT INTO event VALUES ('event-1183', 'ses-1183', 11, 'session.updated.1', '{"event":"value"}');
SQL
	return 0
}

_add_second_active_1_18_3_session() {
	sqlite3 "$ACTIVE_DB" <<'SQL'
PRAGMA foreign_keys = ON;
INSERT INTO session VALUES ('ses-1183-b', 'proj-1183', NULL, 'slug-1183-b', '/fixture/directory-b', 'Fixture title B', '1.18.3', NULL, 13, 14, 15, '{"files":["b"]}', '{"snapshot":"s"}', '{"allow":"all"}', 110, 210, 160, NULL, 'workspace-1183-b', '/fixture/session-b', 'fixture-agent', 'fixture/model', 22.5, 111, 212, 313, 414, 515, '{"meta":"value-b"}');
INSERT INTO message VALUES ('msg-1183-b', 'ses-1183-b', 111, 211, '{"role":"user"}');
INSERT INTO part VALUES ('part-1183-b', 'msg-1183-b', 'ses-1183-b', 112, 212, '{"text":"payload-b"}');
INSERT INTO todo VALUES ('ses-1183-b', 'archive fixture b', 'pending', 'medium', 0, 113, 213);
INSERT INTO session_share VALUES ('ses-1183-b', 'share-1183-b', 'fixture-secret-b', 'fixture-url-b', 114, 214);
INSERT INTO session_message VALUES ('session-msg-1183-b', 'ses-1183-b', 'user', 115, 215, '{"content":"session-message-b"}', 17);
INSERT INTO session_input VALUES ('input-1183-b', 'ses-1183-b', 'fixture prompt b', 'pending', 18, NULL, 116);
INSERT INTO session_context_epoch VALUES ('ses-1183-b', '{"baseline":11}', '{"snapshot":12}', 16);
INSERT INTO event_sequence VALUES ('ses-1183-b', 21, 'owner-1183-b');
INSERT INTO event VALUES ('event-1183-b', 'ses-1183-b', 21, 'session.updated.1', '{"event":"value-b"}');
SQL
	return 0
}

# Session-inbox schema generation (OpenCode migrations 20260812181746_session_inbox
# .. 20260910120000_clear_v1_session_permission): session_input and
# session_context_epoch are dropped; session_inbox, session_pending,
# instruction_* tables and event.created are added. Synthetic data only.
_make_active_db_inbox_generation() {
	_make_active_db_1_18_3
	sqlite3 "$ACTIVE_DB" <<'SQL'
DROP TABLE session_input;
DROP TABLE session_context_epoch;
ALTER TABLE event ADD COLUMN created integer;
UPDATE event SET created = 777;
CREATE TABLE session_inbox (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, payload text NOT NULL, delivery text NOT NULL, enqueued_seq integer NOT NULL, time_created integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE session_pending (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, data text NOT NULL, delivery text NOT NULL, admitted_seq integer NOT NULL, time_created integer NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE instruction_entry (session_id text NOT NULL, key text NOT NULL, value text NOT NULL, removed integer NOT NULL DEFAULT 0, time_created integer NOT NULL, time_updated integer NOT NULL, PRIMARY KEY(session_id, key), FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE instruction_state (session_id text PRIMARY KEY, epoch_start integer NOT NULL, through_seq integer NOT NULL, initial_values text NOT NULL, current_values text NOT NULL, FOREIGN KEY (session_id) REFERENCES session(id) ON DELETE CASCADE);
CREATE TABLE instruction_blob (hash text PRIMARY KEY, value text NOT NULL);
CREATE TABLE kv (key text PRIMARY KEY, value text NOT NULL);
CREATE TABLE worktree (id text PRIMARY KEY, directory text NOT NULL);
CREATE TABLE session_v2 (id text PRIMARY KEY, project_id text NOT NULL, data text);
INSERT INTO session_inbox VALUES ('inbox-1', 'ses-1183', 'prompt', '{"text":"queued"}', 'immediate', 31, 301);
INSERT INTO session_pending VALUES ('pending-1', 'ses-1183', 'prompt', '{"text":"pending"}', 'deferred', 32, 302);
INSERT INTO instruction_entry VALUES ('ses-1183', 'agents.md', 'instruction text', 0, 303, 304);
INSERT INTO instruction_state VALUES ('ses-1183', 1, 2, '{"initial":1}', '{"current":2}');
INSERT INTO instruction_blob VALUES ('hash-1', 'shared blob');
INSERT INTO kv VALUES ('k', 'v');
SQL
	return 0
}

_inbox_graph_fingerprint() {
	local db_path="$1"

	sqlite3 "$db_path" <<'SQL' || return 1
SELECT row_value FROM (
  SELECT 'session|' || quote(id) || '|' || quote(title) || '|' || quote(time_updated) AS row_value FROM session
  UNION ALL SELECT 'message|' || quote(id) || '|' || quote(data) FROM message
  UNION ALL SELECT 'part|' || quote(id) || '|' || quote(data) FROM part
  UNION ALL SELECT 'session_message|' || quote(id) || '|' || quote(data) FROM session_message
  UNION ALL SELECT 'session_inbox|' || quote(id) || '|' || quote(session_id) || '|' || quote(type) || '|' || quote(payload) || '|' || quote(delivery) || '|' || quote(enqueued_seq) || '|' || quote(time_created) FROM session_inbox
  UNION ALL SELECT 'session_pending|' || quote(id) || '|' || quote(session_id) || '|' || quote(type) || '|' || quote(data) || '|' || quote(delivery) || '|' || quote(admitted_seq) || '|' || quote(time_created) FROM session_pending
  UNION ALL SELECT 'instruction_entry|' || quote(session_id) || '|' || quote(key) || '|' || quote(value) || '|' || quote(removed) || '|' || quote(time_created) || '|' || quote(time_updated) FROM instruction_entry
  UNION ALL SELECT 'instruction_state|' || quote(session_id) || '|' || quote(epoch_start) || '|' || quote(through_seq) || '|' || quote(initial_values) || '|' || quote(current_values) FROM instruction_state
  UNION ALL SELECT 'event_sequence|' || quote(aggregate_id) || '|' || quote(seq) FROM event_sequence
  UNION ALL SELECT 'event|' || quote(id) || '|' || quote(aggregate_id) || '|' || quote(data) || '|' || quote(created) FROM event
) ORDER BY row_value;
SQL
	return 0
}

_fixture_graph_fingerprint() {
	local db_path="$1"

	sqlite3 "$db_path" <<'SQL'
SELECT row_value FROM (
  SELECT 'project|' || quote(id) || '|' || quote(worktree) || '|' || quote(vcs) || '|' || quote(name) || '|' || quote(icon_url) || '|' || quote(icon_color) || '|' || quote(time_created) || '|' || quote(time_updated) || '|' || quote(time_initialized) || '|' || quote(sandboxes) || '|' || quote(commands) || '|' || quote(icon_url_override) AS row_value FROM project
  UNION ALL
  SELECT 'session|' || quote(id) || '|' || quote(project_id) || '|' || quote(parent_id) || '|' || quote(slug) || '|' || quote(directory) || '|' || quote(title) || '|' || quote(version) || '|' || quote(share_url) || '|' || quote(summary_additions) || '|' || quote(summary_deletions) || '|' || quote(summary_files) || '|' || quote(summary_diffs) || '|' || quote(revert) || '|' || quote(permission) || '|' || quote(time_created) || '|' || quote(time_updated) || '|' || quote(time_compacting) || '|' || quote(time_archived) || '|' || quote(workspace_id) || '|' || quote(path) || '|' || quote(agent) || '|' || quote(model) || '|' || quote(cost) || '|' || quote(tokens_input) || '|' || quote(tokens_output) || '|' || quote(tokens_reasoning) || '|' || quote(tokens_cache_read) || '|' || quote(tokens_cache_write) || '|' || quote(metadata) FROM session
  UNION ALL
  SELECT 'message|' || quote(id) || '|' || quote(session_id) || '|' || quote(time_created) || '|' || quote(time_updated) || '|' || quote(data) FROM message
  UNION ALL
  SELECT 'part|' || quote(id) || '|' || quote(message_id) || '|' || quote(session_id) || '|' || quote(time_created) || '|' || quote(time_updated) || '|' || quote(data) FROM part
  UNION ALL
  SELECT 'todo|' || quote(session_id) || '|' || quote(content) || '|' || quote(status) || '|' || quote(priority) || '|' || quote(position) || '|' || quote(time_created) || '|' || quote(time_updated) FROM todo
  UNION ALL
  SELECT 'session_share|' || quote(session_id) || '|' || quote(id) || '|' || quote(secret) || '|' || quote(url) || '|' || quote(time_created) || '|' || quote(time_updated) FROM session_share
  UNION ALL
  SELECT 'session_message|' || quote(id) || '|' || quote(session_id) || '|' || quote(type) || '|' || quote(time_created) || '|' || quote(time_updated) || '|' || quote(data) || '|' || quote(seq) FROM session_message
  UNION ALL
  SELECT 'session_input|' || quote(id) || '|' || quote(session_id) || '|' || quote(prompt) || '|' || quote(delivery) || '|' || quote(admitted_seq) || '|' || quote(promoted_seq) || '|' || quote(time_created) FROM session_input
  UNION ALL
  SELECT 'session_context_epoch|' || quote(session_id) || '|' || quote(baseline) || '|' || quote(snapshot) || '|' || quote(baseline_seq) FROM session_context_epoch
  UNION ALL
  SELECT 'event_sequence|' || quote(aggregate_id) || '|' || quote(seq) || '|' || quote(owner_id) FROM event_sequence
  UNION ALL
  SELECT 'event|' || quote(id) || '|' || quote(aggregate_id) || '|' || quote(seq) || '|' || quote(type) || '|' || quote(data) FROM event
) ORDER BY row_value;
SQL
	return $?
}

_make_active_db_with_sessions() {
	local sessions_csv="$1"

	sqlite3 "$ACTIVE_DB" <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE project (
  id text PRIMARY KEY,
  worktree text NOT NULL,
  vcs text,
  name text,
  icon_url text,
  icon_color text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_initialized integer,
  sandboxes text NOT NULL,
  commands text,
  icon_url_override text
);
CREATE TABLE session (
  id text PRIMARY KEY,
  project_id text NOT NULL,
  parent_id text,
  slug text NOT NULL,
  directory text NOT NULL,
  title text NOT NULL,
  version text NOT NULL,
  share_url text,
  summary_additions integer,
  summary_deletions integer,
  summary_files integer,
  summary_diffs text,
  revert text,
  permission text,
  time_created integer NOT NULL,
  time_updated integer NOT NULL,
  time_compacting integer,
  time_archived integer,
  workspace_id text,
  path text
);
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE todo (session_id text NOT NULL, content text NOT NULL, status text NOT NULL, priority text NOT NULL, position integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, PRIMARY KEY(session_id, position));
CREATE TABLE session_share (session_id text PRIMARY KEY, id text NOT NULL, secret text NOT NULL, url text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL);
CREATE TABLE event (id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL, type text NOT NULL, data text NOT NULL);
CREATE UNIQUE INDEX event_aggregate_seq_idx ON event (aggregate_id, seq);
CREATE INDEX event_aggregate_type_seq_idx ON event (aggregate_id, type, seq);
INSERT INTO project VALUES ('proj1', '/tmp/worktree', 'git', 'project', NULL, NULL, 1, 1, NULL, '{}', NULL, NULL);
SQL

	local session_id created_ms updated_ms
	while IFS=',' read -r session_id created_ms updated_ms; do
		[[ -n "$session_id" ]] || continue
		updated_ms="${updated_ms:-$created_ms}"
		sqlite3 "$ACTIVE_DB" \
			"INSERT INTO session VALUES ('${session_id}', 'proj1', NULL, '${session_id}', '/tmp/dir', '${session_id}', '1.0.0', NULL, NULL, NULL, NULL, NULL, NULL, NULL, ${created_ms}, ${updated_ms}, NULL, NULL, 'workspace1', '/tmp/${session_id}');"
		sqlite3 "$ACTIVE_DB" \
			"INSERT INTO message VALUES ('msg-${session_id}', '${session_id}', ${created_ms}, ${updated_ms}, '{}');"
		sqlite3 "$ACTIVE_DB" \
			"INSERT INTO event VALUES ('evt-${session_id}', '${session_id}', 1, 'session.updated.1', '{\"session\":\"${session_id}\"}');"
	done <<<"$sessions_csv"
	return 0
}

_reset_dbs
_make_active_db_with_session_path
_make_legacy_archive_db_without_session_path

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive succeeds with active session.path and legacy archive schema"
else
	_fail "archive failed with rc=$rc — output: $out"
fi

path_col_count=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM pragma_table_info('session') WHERE name='path';")
if [[ "$path_col_count" == "1" ]]; then
	_pass "legacy archive.session schema migrated with path column"
else
	_fail "archive.session path column missing after migration"
fi

archived_path=$(sqlite3 "$ARCHIVE_DB" "SELECT path FROM session WHERE id='ses1';")
if [[ "$archived_path" == "/tmp/session-path" ]]; then
	_pass "session.path value preserved in archive"
else
	_fail "session.path not preserved (got '${archived_path}')"
fi

active_sessions=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session WHERE id='ses1';")
if [[ "$active_sessions" == "0" ]]; then
	_pass "archived session removed from active DB"
else
	_fail "archived session still present in active DB"
fi

event_table_count=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM pragma_table_info('event') WHERE name='aggregate_id';")
if [[ "$event_table_count" == "1" ]]; then
	_pass "legacy archive schema gains event table"
else
	_fail "archive.event table missing after migration"
fi

archived_event_count=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM event WHERE aggregate_id='ses1';")
active_event_count=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM event WHERE aggregate_id='ses1';")
if [[ "$archived_event_count" == "1" && "$active_event_count" == "0" ]]; then
	_pass "session event rows moved from active DB to archive DB"
else
	_fail "event archive mismatch: archived=${archived_event_count}, active=${active_event_count}"
fi

expected_session_columns="id,project_id,parent_id,slug,directory,title,version,share_url,summary_additions,summary_deletions,summary_files,summary_diffs,revert,permission,time_created,time_updated,time_compacting,time_archived,workspace_id,path,agent,model,cost,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read,tokens_cache_write,metadata"
archive_session_columns=$(sqlite3 "$ARCHIVE_DB" "SELECT group_concat(name, ',') FROM pragma_table_info('session');")
archive_current_table_count=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('session_message','session_input','session_context_epoch','event_sequence');")
legacy_default_count=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session WHERE id='ses1' AND agent IS NULL AND model IS NULL AND cost=0 AND tokens_input=0 AND tokens_output=0 AND tokens_reasoning=0 AND tokens_cache_read=0 AND tokens_cache_write=0 AND metadata IS NULL;")
if [[ "$archive_session_columns" == "$expected_session_columns" && "$archive_current_table_count" == "4" && "$legacy_default_count" == "1" ]]; then
	_pass "legacy archive migrates losslessly to the complete 1.18.3 contract"
else
	_fail "legacy archive migration mismatch: columns=${archive_session_columns}, tables=${archive_current_table_count}, defaults=${legacy_default_count}"
fi

# Exact OpenCode 1.18.3 fixture: dry-run reporting, schema acceptance, full
# session graph movement, value fidelity, and orphan checks.
_reset_dbs
_make_active_db_1_18_3
source_graph=$(_fixture_graph_fingerprint "$ACTIVE_DB")
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --dry-run --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"Session msgs:   1"* && "$out" == *"Session inputs: 1"* && "$out" == *"Context epochs: 1"* && "$out" == *"Event sequences: 1"* && ! -e "$ARCHIVE_DB" ]]; then
	_pass "1.18.3 dry run reports the complete graph without creating an archive"
else
	_fail "1.18.3 dry-run mismatch: rc=${rc}, output=${out}"
fi

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 ]]; then
	_pass "archive accepts the exact populated OpenCode 1.18.3 schema"
else
	_fail "1.18.3 archive failed with rc=${rc} — output: ${out}"
fi

archive_graph=$(_fixture_graph_fingerprint "$ARCHIVE_DB")
if [[ "$archive_graph" == "$source_graph" ]]; then
	_pass "1.18.3 archive preserves every fixture value byte-for-byte"
else
	_fail "1.18.3 archive graph differs from the source fixture"
fi

active_owned_count=$(sqlite3 "$ACTIVE_DB" "SELECT (SELECT COUNT(*) FROM session) + (SELECT COUNT(*) FROM message) + (SELECT COUNT(*) FROM part) + (SELECT COUNT(*) FROM todo) + (SELECT COUNT(*) FROM session_share) + (SELECT COUNT(*) FROM session_message) + (SELECT COUNT(*) FROM session_input) + (SELECT COUNT(*) FROM session_context_epoch) + (SELECT COUNT(*) FROM event_sequence) + (SELECT COUNT(*) FROM event);")
archive_orphan_count=$(sqlite3 "$ARCHIVE_DB" "SELECT (SELECT COUNT(*) FROM message c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM part c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM part c LEFT JOIN message p ON p.id=c.message_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM todo c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM session_share c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM session_message c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM session_input c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM session_context_epoch c LEFT JOIN session p ON p.id=c.session_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM event_sequence c LEFT JOIN session p ON p.id=c.aggregate_id WHERE p.id IS NULL) + (SELECT COUNT(*) FROM event c LEFT JOIN event_sequence p ON p.aggregate_id=c.aggregate_id WHERE p.aggregate_id IS NULL);")
archive_foreign_key_violations=$(sqlite3 "$ARCHIVE_DB" "PRAGMA foreign_key_check;")
if [[ "$active_owned_count" == "0" && "$archive_orphan_count" == "0" && -z "$archive_foreign_key_violations" ]]; then
	_pass "1.18.3 copy/delete ordering leaves no active rows or archive orphans"
else
	_fail "1.18.3 orphan mismatch: active=${active_owned_count}, archive=${archive_orphan_count}, foreign_keys=${archive_foreign_key_violations}"
fi

# Newer builds create icon_url_override beside icon_url rather than appending
# it. Also reorder a child table to exercise the formerly positional copy path.
_reset_dbs
_make_active_db_1_18_3
source_graph=$(_fixture_graph_fingerprint "$ACTIVE_DB")
sqlite3 "$ACTIVE_DB" <<'SQL'
CREATE TABLE reordered_project (
  id text PRIMARY KEY, worktree text NOT NULL, vcs text, name text,
  icon_url text, icon_url_override text, icon_color text,
  time_created integer NOT NULL, time_updated integer NOT NULL,
  time_initialized integer, sandboxes text NOT NULL, commands text
);
INSERT INTO reordered_project SELECT id,worktree,vcs,name,icon_url,icon_url_override,icon_color,time_created,time_updated,time_initialized,sandboxes,commands FROM project;
DROP TABLE project;
ALTER TABLE reordered_project RENAME TO project;
CREATE TABLE reordered_input AS SELECT time_created,promoted_seq,admitted_seq,delivery,prompt,session_id,id FROM session_input;
DROP TABLE session_input;
ALTER TABLE reordered_input RENAME TO session_input;
SQL
# Use SQLite's backup API, as with isolated runtime DB verification, and run
# the actual archive CLI against the copy before testing value-preserving moves.
sqlite3 "$ACTIVE_DB" ".backup '${SANDBOX}/reordered-backup.db'"
set +e
out=$(OPENCODE_DB="${SANDBOX}/reordered-backup.db" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --dry-run --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"Session inputs: 1"* && ! -e "$ARCHIVE_DB" ]]; then
	_pass "reordered project SQLite backup passes archive CLI dry run"
else
	_fail "reordered backup dry-run mismatch: rc=${rc}, output=${out}"
fi
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$(_fixture_graph_fingerprint "$ARCHIVE_DB")" == "$source_graph" ]]; then
	_pass "reordered project and child columns archive every named value unchanged"
else
	_fail "reordered archive mismatch: rc=${rc}, output=${out}"
fi

for schema_change in 'ADD COLUMN future_value text' 'DROP COLUMN commands'; do
	_reset_dbs
	_make_active_db_1_18_3
	sqlite3 "$ACTIVE_DB" "ALTER TABLE project ${schema_change}; PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
	before_checksum=$(cksum "$ACTIVE_DB")
	set +e
	out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
		OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
	rc=$?
	set -e
	after_checksum=$(cksum "$ACTIVE_DB")
	if [[ "$rc" -eq 3 && "$before_checksum" == "$after_checksum" && ! -e "$ARCHIVE_DB" && "$out" == *"table=project"* && "$out" == *"reason=column-mismatch"* ]]; then
		_pass "project ${schema_change} fails closed with structured diagnostic"
	else
		_fail "project ${schema_change} fail-closed mismatch: rc=${rc}, output=${out}"
	fi
done

_reset_dbs
_make_active_db_with_sessions $'s1,1000,5000\ns2,2000,1000\ns3,3000,4000\ns4,4000,2000\ns5,5000,3000'

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" archive --keep-sessions 2 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive succeeds with count-based retention"
else
	_fail "count-based archive failed with rc=$rc — output: $out"
fi

active_kept=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session ORDER BY id);")
if [[ "$active_kept" == "s1,s3" ]]; then
	_pass "count-based retention preserves most recently updated sessions"
else
	_fail "count-based retention kept unexpected active sessions: ${active_kept}"
fi

archived_count_sessions=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session ORDER BY time_updated, id);")
if [[ "$archived_count_sessions" == "s2,s4,s5" ]]; then
	_pass "count-based retention archives sessions outside update-time keep target"
else
	_fail "count-based retention archived unexpected sessions: ${archived_count_sessions}"
fi

archived_count_events=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(aggregate_id, ',') FROM (SELECT aggregate_id FROM event ORDER BY aggregate_id);")
if [[ "$archived_count_events" == "s2,s4,s5" ]]; then
	_pass "count-based retention archives matching event stream rows"
else
	_fail "count-based retention archived unexpected events: ${archived_count_events}"
fi

_reset_dbs
now_seconds=$(date +%s)
old_created_ms=$(((now_seconds - 30 * 86400) * 1000))
recent_updated_ms=$(((now_seconds - 1 * 86400) * 1000))
stale_updated_ms=$old_created_ms
_make_active_db_with_sessions "resumed,${old_created_ms},${recent_updated_ms}
stale,${old_created_ms},${stale_updated_ms}"

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" archive --retention-days 14 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive succeeds with old-created recently updated regression"
else
	_fail "old-created recently updated archive failed with rc=$rc — output: $out"
fi

recent_active=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session WHERE id='resumed';")
stale_archived=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session WHERE id='stale';")
if [[ "$recent_active" == "1" && "$stale_archived" == "1" ]]; then
	_pass "age retention preserves recently updated sessions despite old creation time"
else
	_fail "age retention regression mismatch: resumed_active=${recent_active}, stale_archived=${stale_archived}"
fi

_reset_dbs
now_seconds=$(date +%s)
old_default_ms=$(((now_seconds - 31 * 86400) * 1000))
recent_default_ms=$(((now_seconds - 29 * 86400) * 1000))
worker_old_ms=$(((now_seconds - 8 * 86400) * 1000))
worker_recent_ms=$(((now_seconds - 6 * 86400) * 1000))
_make_active_db_with_sessions "default_old,${old_default_ms}
default_recent,${recent_default_ms}
worker_old,${worker_old_ms}
worker_child,${worker_old_ms}
worker_recent,${worker_recent_ms}
interactive_8d,${worker_old_ms}"
sqlite3 "$ACTIVE_DB" "UPDATE session SET parent_id='worker_old' WHERE id='worker_child';"
sqlite3 "$OPENCODE_DB_HEADLESS_LEDGER" "CREATE TABLE worker_sessions (session_id TEXT PRIMARY KEY, session_key TEXT, provider TEXT, recorded_at TEXT);
INSERT INTO worker_sessions (session_id) VALUES ('worker_old'), ('worker_recent');"

set +e
# Keep worker events so the restore round-trip below can verify event moves.
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_ARCHIVE_WORKER_EVENT_MINUTES=0 \
	"$HELPER" archive --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive succeeds with default split retention"
else
	_fail "default split-retention archive failed with rc=$rc — output: $out"
fi

split_active=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session ORDER BY id);")
split_archived=$(sqlite3 "$ARCHIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session ORDER BY id);")
if [[ "$split_active" == "default_recent,interactive_8d,worker_recent" && "$split_archived" == "default_old,worker_child,worker_old" ]]; then
	_pass "default retention archives workers after 7 days and interactive sessions after 30"
else
	_fail "split retention mismatch: active=${split_active}, archived=${split_archived}"
fi

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session worker_old 2>&1)
rc=$?
set -e
restored_active=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session WHERE id IN ('worker_old','worker_child');")
restored_messages=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM message WHERE session_id IN ('worker_old','worker_child');")
restored_events=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM event WHERE aggregate_id IN ('worker_old','worker_child');")
restored_left=$(sqlite3 "$ARCHIVE_DB" "SELECT COUNT(*) FROM session WHERE id IN ('worker_old','worker_child');")
if [[ "$rc" -eq 0 && "$restored_active" == "2" && "$restored_messages" == "2" && "$restored_events" == "2" && "$restored_left" == "0" ]]; then
	_pass "restore moves an archived worker session and its subagent child back to the active DB"
else
	_fail "restore mismatch: rc=${rc}, active=${restored_active}, messages=${restored_messages}, events=${restored_events}, archive_left=${restored_left} — output: $out"
fi

set +e
OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session missing_session >/dev/null 2>&1
rc=$?
set -e
if [[ "$rc" -eq 4 ]]; then
	_pass "restore reports exit 4 for sessions absent from the archive"
else
	_fail "restore of missing session returned rc=${rc}, expected 4"
fi

# GH#38491: terminated worker sessions lose only their active-DB events after
# the inactivity window; recent workers and interactive sessions keep theirs.
_reset_dbs
now_seconds=$(date +%s)
dead_ms=$(((now_seconds - 2 * 3600) * 1000))
live_ms=$(((now_seconds - 5 * 60) * 1000))
_make_active_db_with_sessions "worker_dead,${dead_ms}
worker_dead_child,${dead_ms}
worker_live,${live_ms}
interactive_old,${dead_ms}"
sqlite3 "$ACTIVE_DB" "INSERT INTO event VALUES ('evt-worker_dead-2', 'worker_dead', 2, 'message.updated.1', '{}');"
sqlite3 "$OPENCODE_DB_HEADLESS_LEDGER" "INSERT OR IGNORE INTO worker_sessions (session_id) VALUES ('worker_dead'), ('worker_dead_child'), ('worker_live');"
transcript_before=$(sqlite3 "$ACTIVE_DB" 'SELECT (SELECT COUNT(*) FROM session), (SELECT COUNT(*) FROM message), (SELECT COUNT(*) FROM part);')
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	"$HELPER" archive --worker-events-only --dry-run 2>&1) || true
if [[ "$out" == *"would expire 4 active-DB events of 3 inactive session(s)"* &&
	"$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM event;')" == 5 ]]; then
	_pass "event expiry dry run reports idle-session events without deleting"
else
	_fail "worker event expiry dry run mismatch: $out"
fi
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_ARCHIVE_WORKER_EVENT_BATCH_BYTES=1 "$HELPER" archive --worker-events-only 2>&1)
rc=$?
set -e
remaining_events=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(aggregate_id, ',') FROM (SELECT aggregate_id FROM event ORDER BY aggregate_id);")
transcript_after=$(sqlite3 "$ACTIVE_DB" 'SELECT (SELECT COUNT(*) FROM session), (SELECT COUNT(*) FROM message), (SELECT COUNT(*) FROM part);')
if [[ "$rc" -eq 0 && "$out" == *"expired 4 active-DB events"* && "$remaining_events" == "worker_live" &&
	"$transcript_before" == "$transcript_after" && ! -e "$ARCHIVE_DB" ]]; then
	_pass "event expiry drops idle interactive and worker events, keeps transcripts and recent sessions (GH#38630)"
else
	_fail "event expiry mismatch: rc=$rc events=$remaining_events transcript=$transcript_before->$transcript_after output=$out"
fi

# GH#38630: over the byte cap the pass warns and still expires only idle sessions.
_reset_dbs
now_seconds=$(date +%s)
dead_ms=$(((now_seconds - 2 * 3600) * 1000))
older_ms=$(((now_seconds - 5 * 3600) * 1000))
live_ms=$(((now_seconds - 5 * 60) * 1000))
_make_active_db_with_sessions "idle_new,${dead_ms}
idle_old,${older_ms}
live_one,${live_ms}"
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_EVENT_MAX_BYTES=1 "$HELPER" archive --worker-events-only 2>&1)
rc=$?
set -e
remaining_events=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(aggregate_id, ',') FROM (SELECT aggregate_id FROM event ORDER BY aggregate_id);")
if [[ "$rc" -eq 0 && "$out" == *"exceeds OPENCODE_DB_EVENT_MAX_BYTES"* && "$remaining_events" == "live_one" ]]; then
	_pass "event expiry above OPENCODE_DB_EVENT_MAX_BYTES warns and never touches live sessions"
else
	_fail "event cap expiry mismatch: rc=$rc events=$remaining_events output=$out"
fi
rm -f "$OPENCODE_DB_HEADLESS_LEDGER"

# GH#41696: statements are clamped to the supervisor's deadline. With no time
# left the pass defers (rc 2) and leaves no halving marker or limit; with time
# it walks a candidate round in literal-ID chunks past one 20-session chunk.
_reset_dbs
now_seconds=$(date +%s)
dead_ms=$(((now_seconds - 2 * 3600) * 1000))
live_ms=$(((now_seconds - 5 * 60) * 1000))
sessions_csv="live_one,${live_ms}"
for ((n = 1; n <= 25; n++)); do
	sessions_csv="${sessions_csv}
idle_${n},${dead_ms}"
done
_make_active_db_with_sessions "$sessions_csv"
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	"$HELPER" archive --worker-events-only --max-duration-seconds 5 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 2 && "$out" == *"per-DB deadline left no time"* && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM event;')" == 26 &&
-z "$(find "$OPENCODE_DB_ARCHIVE_STATE_DIR" -name '*.events.*' 2>/dev/null)" ]]; then
	_pass "event expiry defers at the per-DB deadline without a halving marker (GH#41696)"
else
	_fail "event expiry deadline deferral mismatch: rc=$rc output=$out"
fi
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	"$HELPER" archive --worker-events-only 2>&1)
rc=$?
set -e
remaining_events=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(aggregate_id, ',') FROM event;")
if [[ "$rc" -eq 0 && "$out" == *"expired 25 active-DB events"* && "$remaining_events" == "live_one" &&
	-z "$(find "$OPENCODE_DB_ARCHIVE_STATE_DIR" -name '*.events.inflight' 2>/dev/null)" ]]; then
	_pass "event expiry walks literal-ID chunks across a candidate round (GH#41696)"
else
	_fail "event expiry chunk walk mismatch: rc=$rc events=$remaining_events output=$out"
fi

_reset_dbs
now_seconds=$(date +%s)
old1_ms=$(((now_seconds - 10 * 86400) * 1000))
old2_created_ms=$(((now_seconds - 9 * 86400) * 1000))
old2_updated_ms=$(((now_seconds - 8 * 86400) * 1000))
mid_ms=$(((now_seconds - 3 * 86400) * 1000))
new_created_ms=$(((now_seconds - 20 * 86400) * 1000))
new_updated_ms=$(((now_seconds - 1 * 86400) * 1000))
_make_active_db_with_sessions "old1,${old1_ms}
old2,${old2_created_ms},${old2_updated_ms}
mid,${mid_ms}
new,${new_created_ms},${new_updated_ms}"

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" archive --retention-days 7 --keep-sessions 3 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive succeeds with combined retention targets"
else
	_fail "combined archive failed with rc=$rc — output: $out"
fi

combined_active=$(sqlite3 "$ACTIVE_DB" "SELECT GROUP_CONCAT(id, ',') FROM (SELECT id FROM session ORDER BY time_updated);")
if [[ "$combined_active" == "old2,mid,new" ]]; then
	_pass "combined retention uses conservative update-time intersection"
else
	_fail "combined retention kept unexpected active sessions: ${combined_active}"
fi

xdg_data_home="${SANDBOX}/xdg-data"
mkdir -p "${xdg_data_home}/opencode"
saved_active_db="$ACTIVE_DB"
saved_archive_db="$ARCHIVE_DB"
ACTIVE_DB="${xdg_data_home}/opencode/opencode.db"
ARCHIVE_DB="${xdg_data_home}/opencode/opencode-archive.db"
_make_active_db_with_session_path
ACTIVE_DB="$saved_active_db"
ARCHIVE_DB="$saved_archive_db"

set +e
out=$(XDG_DATA_HOME="$xdg_data_home" "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive honors XDG_DATA_HOME default DB path"
else
	_fail "XDG_DATA_HOME archive failed with rc=$rc — output: $out"
fi

xdg_archived_event_count=$(sqlite3 "${xdg_data_home}/opencode/opencode-archive.db" "SELECT COUNT(*) FROM event WHERE aggregate_id='ses1';")
if [[ "$xdg_archived_event_count" == "1" ]]; then
	_pass "XDG_DATA_HOME archive stores events next to isolated DB"
else
	_fail "XDG_DATA_HOME event archive mismatch: ${xdg_archived_event_count}"
fi

path_override_dir="${SANDBOX}/path-override"
mkdir -p "$path_override_dir"
saved_active_db="$ACTIVE_DB"
saved_archive_db="$ARCHIVE_DB"
ACTIVE_DB="${path_override_dir}/custom-opencode.db"
ARCHIVE_DB="${path_override_dir}/opencode-archive.db"
_make_active_db_with_session_path
ACTIVE_DB="$saved_active_db"
ARCHIVE_DB="$saved_archive_db"

set +e
out=$(OPENCODE_DB_PATH="${path_override_dir}/custom-opencode.db" "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive honors OPENCODE_DB_PATH override"
else
	_fail "OPENCODE_DB_PATH archive failed with rc=$rc — output: $out"
fi

path_override_event_count=$(sqlite3 "${path_override_dir}/opencode-archive.db" "SELECT COUNT(*) FROM event WHERE aggregate_id='ses1';")
if [[ "$path_override_event_count" == "1" ]]; then
	_pass "OPENCODE_DB_PATH archive defaults archive DB next to active DB"
else
	_fail "OPENCODE_DB_PATH event archive mismatch: ${path_override_event_count}"
fi

home_unset_dir="${SANDBOX}/home-unset"
mkdir -p "${home_unset_dir}/opencode"
saved_active_db="$ACTIVE_DB"
saved_archive_db="$ARCHIVE_DB"
ACTIVE_DB="${home_unset_dir}/opencode/opencode.db"
ARCHIVE_DB="${home_unset_dir}/opencode/opencode-archive.db"
_make_active_db_with_session_path
ACTIVE_DB="$saved_active_db"
ARCHIVE_DB="$saved_archive_db"

set +e
out=$(env -u HOME XDG_DATA_HOME="$home_unset_dir" "$HELPER" archive --dry-run --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e

if [[ "$rc" -eq 0 ]]; then
	_pass "archive dry run is safe when HOME is unset and XDG_DATA_HOME is set"
else
	_fail "HOME-unset dry run failed with rc=$rc — output: $out"
fi

set +e
out=$(env -u HOME -u XDG_DATA_HOME "$HELPER" stats 2>&1)
rc=$?
set -e

if [[ "$rc" -ne 0 && "$out" == *"Active DB not found: opencode/opencode.db"* ]]; then
	_pass "archive default path avoids root directory when HOME and XDG_DATA_HOME are unset"
else
	_fail "HOME/XDG unset default path mismatch with rc=$rc — output: $out"
fi

# Active database holders are a hard veto before candidate selection or writes.
_reset_dbs
_make_active_db_with_session_path
mock_holder="${SANDBOX}/mock-holder"
printf '%s\n' '#!/usr/bin/env bash' 'printf "4242\n"' 'exit 0' >"$mock_holder"
chmod +x "$mock_holder"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_HOLDER_COMMAND="$mock_holder" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	"$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
active_sessions=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session;")
if [[ "$rc" -eq 2 && "$active_sessions" == "1" && ! -e "$ARCHIVE_DB" && "$out" == *"hold the active DB open"* ]]; then
	_pass "active DB holder veto leaves logical sessions untouched"
else
	_fail "active-holder veto mismatch: rc=${rc}, active=${active_sessions}, output=${out}"
fi

# A changing WAL is a hard veto even when holder inspection reports idle.
_reset_dbs
_make_active_db_with_session_path
mock_idle_holder="${SANDBOX}/mock-idle-holder"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"$mock_idle_holder"
chmod +x "$mock_idle_holder"
(
	sleep 1
	: >"${ACTIVE_DB}-wal"
) &
wal_writer_pid=$!
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_HOLDER_COMMAND="$mock_idle_holder" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=3 \
	"$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
wait "$wal_writer_pid"
rm -f "${ACTIVE_DB}-wal" "${ACTIVE_DB}-shm"
active_sessions=$(sqlite3 "$ACTIVE_DB" "SELECT COUNT(*) FROM session;")
if [[ "$rc" -eq 2 && "$active_sessions" == "1" && ! -e "$ARCHIVE_DB" && "$out" == *"active WAL changed"* ]]; then
	_pass "changing WAL veto leaves logical sessions untouched"
else
	_fail "changing-WAL veto mismatch: rc=${rc}, active=${active_sessions}, output=${out}"
fi

# Unavailable and future schemas remain unknown and are never partially moved.
_reset_dbs
printf 'not-a-sqlite-database\n' >"$ACTIVE_DB"
before_checksum=$(cksum "$ACTIVE_DB")
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
after_checksum=$(cksum "$ACTIVE_DB")
if [[ "$rc" -eq 3 && "$before_checksum" == "$after_checksum" && ! -e "$ARCHIVE_DB" && "$out" == *"schema"* ]]; then
	_pass "unavailable schema fails closed without creating an archive"
else
	_fail "unavailable-schema fail-closed mismatch: rc=${rc}, output=${out}"
fi

_reset_dbs
_make_active_db_with_session_path
sqlite3 "$ACTIVE_DB" "ALTER TABLE session ADD COLUMN future_payload text; UPDATE session SET future_payload='preserve-me';"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
future_payload=$(sqlite3 "$ACTIVE_DB" "SELECT future_payload FROM session WHERE id='ses1';")
if [[ "$rc" -eq 3 && "$future_payload" == "preserve-me" && ! -e "$ARCHIVE_DB" && "$out" == *"table=session"* && "$out" == *"actual_columns="* && "$out" == *"supported_columns="* && "$out" == *"reason=column-mismatch"* ]]; then
	_pass "future session columns fail closed with structured mismatch diagnostics"
else
	_fail "future-schema fail-closed mismatch: rc=${rc}, payload=${future_payload}, output=${out}"
fi

_reset_dbs
_make_active_db_1_18_3
sqlite3 "$ACTIVE_DB" "CREATE TABLE future_session_data (session_id text NOT NULL, payload blob NOT NULL); INSERT INTO future_session_data VALUES ('ses-1183', X'00FF10');"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
future_table_payload=$(sqlite3 "$ACTIVE_DB" "SELECT hex(payload) FROM future_session_data WHERE session_id='ses-1183';")
if [[ "$rc" -eq 3 && "$future_table_payload" == "00FF10" && ! -e "$ARCHIVE_DB" && "$out" == *"table=future_session_data"* && "$out" == *"actual_columns=[session_id,payload]"* && "$out" == *"supported_columns=[no-additional-session-id-table]"* && "$out" == *"reason=unknown-session-table"* ]]; then
	_pass "unknown future session tables are named and left untouched"
else
	_fail "future-table fail-closed mismatch: rc=${rc}, payload=${future_table_payload}, output=${out}"
fi

# Session-inbox generation: validates, archives, restores and expires events.
_reset_dbs
_make_active_db_inbox_generation
source_graph=$(_inbox_graph_fingerprint "$ACTIVE_DB")
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --dry-run --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"session_inbox: 1"* && "$out" == *"instruction_state: 1"* && ! -e "$ARCHIVE_DB" ]]; then
	_pass "session-inbox generation dry run validates and reports its tables"
else
	_fail "session-inbox dry-run mismatch: rc=${rc}, output=${out}"
fi

set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
archive_graph=$(_inbox_graph_fingerprint "$ARCHIVE_DB" 2>/dev/null || true)
active_inbox_rows=$(sqlite3 "$ACTIVE_DB" "SELECT (SELECT COUNT(*) FROM session) + (SELECT COUNT(*) FROM session_inbox) + (SELECT COUNT(*) FROM session_pending) + (SELECT COUNT(*) FROM instruction_entry) + (SELECT COUNT(*) FROM instruction_state) + (SELECT COUNT(*) FROM event) + (SELECT COUNT(*) FROM event_sequence);")
if [[ "$rc" -eq 0 && "$archive_graph" == "$source_graph" && "$active_inbox_rows" == "0" && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM instruction_blob;')" == 1 && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM kv;')" == 1 ]]; then
	_pass "session-inbox generation archives every session-scoped row and leaves shared tables"
else
	_fail "session-inbox archive mismatch: rc=${rc}, active_rows=${active_inbox_rows}, output=${out}"
fi
if [[ -z "$(sqlite3 "$ARCHIVE_DB" 'PRAGMA foreign_key_check;')" && "$(sqlite3 "$ARCHIVE_DB" 'PRAGMA integrity_check;')" == ok ]]; then
	_pass "session-inbox archive keeps foreign keys and integrity intact"
else
	_fail "session-inbox archive integrity or foreign key violation"
fi

out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1) || true
restored_graph=$(_inbox_graph_fingerprint "$ACTIVE_DB")
if [[ "$restored_graph" == "$source_graph" && "$(sqlite3 "$ARCHIVE_DB" 'SELECT (SELECT COUNT(*) FROM session) + (SELECT COUNT(*) FROM session_inbox) + (SELECT COUNT(*) FROM instruction_entry) + (SELECT COUNT(*) FROM event);')" == 0 ]]; then
	_pass "session-inbox generation restore round-trips every row including event.created"
else
	_fail "session-inbox restore mismatch: $out"
fi

# Events archived from a legacy DB have no created value. When the destination
# requires one (NOT NULL), restore must keep them (never drop-then-delete).
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1) || true
sqlite3 "$ARCHIVE_DB" "UPDATE event SET created = NULL;"
sqlite3 "$ACTIVE_DB" "DROP TABLE event; CREATE TABLE event (id text PRIMARY KEY, aggregate_id text NOT NULL, seq integer NOT NULL, type text NOT NULL, data text NOT NULL, created integer NOT NULL, FOREIGN KEY (aggregate_id) REFERENCES event_sequence(aggregate_id) ON DELETE CASCADE);"
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1) || true
if [[ "$(sqlite3 "$ACTIVE_DB" "SELECT created FROM event WHERE id='event-1183';")" == 200 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM event;')" == 0 ]]; then
	_pass "restore keeps legacy events when the destination requires event.created"
else
	_fail "NOT NULL event.created restore mismatch: $out"
fi
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1) || true

# Retention pruning deletes the new tables with their sessions.
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1) || true
inbox_no_holder="${SANDBOX}/inbox-no-holder"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$inbox_no_holder"
chmod +x "$inbox_no_holder"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_HOLDER_COMMAND="$inbox_no_holder" "$HELPER" prune --older-than-days 1 --apply 2>&1)
rc=$?
set -e
prune_left=$(sqlite3 "$ARCHIVE_DB" "SELECT (SELECT COUNT(*) FROM session) + (SELECT COUNT(*) FROM session_inbox) + (SELECT COUNT(*) FROM session_pending) + (SELECT COUNT(*) FROM instruction_entry) + (SELECT COUNT(*) FROM instruction_state) + (SELECT COUNT(*) FROM event);")
if [[ "$rc" -eq 0 && "$prune_left" == 0 ]]; then
	_pass "retention prune deletes session-inbox generation rows with their sessions"
else
	_fail "session-inbox prune mismatch: rc=${rc}, remaining=${prune_left}, output=${out}"
fi

# A legacy archive (event without created, no inbox tables) migrates additively
# and still accepts a session-inbox generation active DB.
_reset_dbs
_make_active_db_1_18_3
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1) || true
sqlite3 "$ARCHIVE_DB" 'DELETE FROM event; DELETE FROM event_sequence; DELETE FROM session_context_epoch; DELETE FROM session_input; DELETE FROM session_message; DELETE FROM session_share; DELETE FROM todo; DELETE FROM part; DELETE FROM message; DELETE FROM session; DROP TABLE session_inbox; DROP TABLE session_pending; DROP TABLE instruction_entry; DROP TABLE instruction_state; ALTER TABLE event DROP COLUMN created;'
rm -f "$ACTIVE_DB" "${ACTIVE_DB}-wal" "${ACTIVE_DB}-shm"
_make_active_db_inbox_generation
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$(sqlite3 "$ARCHIVE_DB" "SELECT created FROM event WHERE id='event-1183';")" == 777 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM session_inbox;')" == 1 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 ]]; then
	_pass "legacy-shaped archive migrates additively for a session-inbox generation DB"
else
	_fail "legacy archive to inbox generation mismatch: rc=${rc}, output=${out}"
fi

# An unknown extra session_id table on the session-inbox generation still
# fails closed with rc=3 and leaves every row untouched.
_reset_dbs
_make_active_db_inbox_generation
sqlite3 "$ACTIVE_DB" "CREATE TABLE future_session_data (session_id text NOT NULL, payload blob NOT NULL); INSERT INTO future_session_data VALUES ('ses-1183', X'00FF10');"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 3 && ! -e "$ARCHIVE_DB" && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session_inbox;')" == 1 && "$out" == *"table=future_session_data"* && "$out" == *"reason=unknown-session-table"* ]]; then
	_pass "session-inbox generation with an unknown session table fails closed with rc=3"
else
	_fail "session-inbox unknown-table mismatch: rc=${rc}, output=${out}"
fi

# A changed column set on a known inbox table also fails closed.
_reset_dbs
_make_active_db_inbox_generation
sqlite3 "$ACTIVE_DB" "ALTER TABLE session_inbox ADD COLUMN future_column text;"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 3 && ! -e "$ARCHIVE_DB" && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 && "$out" == *"table=session_inbox"* && "$out" == *"reason=column-mismatch"* ]]; then
	_pass "session-inbox table column drift fails closed with rc=3"
else
	_fail "session-inbox column-drift mismatch: rc=${rc}, output=${out}"
fi

# A signal between committed batches leaves both databases queryable and every
# logical session present in exactly one database.
_reset_dbs
_make_active_db_1_18_3
_add_second_active_1_18_3_session
interrupt_output="${SANDBOX}/interrupt-output.log"
OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 OPENCODE_DB_ARCHIVE_BATCH_SIZE=1 \
	OPENCODE_DB_ARCHIVE_BATCH_DELAY_SECONDS=10 \
	"$HELPER" archive --retention-days 0 --max-duration-seconds 60 >"$interrupt_output" 2>&1 &
archive_pid=$!
archive_progress=0
interrupt_log=""
for _attempt in {1..400}; do
	if [[ -f "$interrupt_output" ]]; then
		interrupt_log=$(<"$interrupt_output")
		if [[ "$interrupt_log" == *"Archived 1/2 sessions"* ]]; then
			archive_progress=1
			break
		fi
	fi
	sleep 0.05
done
kill -TERM "$archive_pid" 2>/dev/null || true
set +e
wait "$archive_pid"
rc=$?
set -e
active_quick_check=$(sqlite3 "$ACTIVE_DB" "PRAGMA quick_check;" 2>/dev/null || true)
archive_quick_check=$(sqlite3 "$ARCHIVE_DB" "PRAGMA quick_check;" 2>/dev/null || true)
preserved_sessions=$(sqlite3 "$ACTIVE_DB" "ATTACH DATABASE '$ARCHIVE_DB' AS archive; SELECT COUNT(*) FROM (SELECT id FROM main.session UNION SELECT id FROM archive.session);" 2>/dev/null || printf '0')
preserved_graph_rows=$(sqlite3 "$ACTIVE_DB" "ATTACH DATABASE '$ARCHIVE_DB' AS archive; SELECT (SELECT COUNT(*) FROM main.session) + (SELECT COUNT(*) FROM archive.session) + (SELECT COUNT(*) FROM main.message) + (SELECT COUNT(*) FROM archive.message) + (SELECT COUNT(*) FROM main.part) + (SELECT COUNT(*) FROM archive.part) + (SELECT COUNT(*) FROM main.todo) + (SELECT COUNT(*) FROM archive.todo) + (SELECT COUNT(*) FROM main.session_share) + (SELECT COUNT(*) FROM archive.session_share) + (SELECT COUNT(*) FROM main.session_message) + (SELECT COUNT(*) FROM archive.session_message) + (SELECT COUNT(*) FROM main.session_input) + (SELECT COUNT(*) FROM archive.session_input) + (SELECT COUNT(*) FROM main.session_context_epoch) + (SELECT COUNT(*) FROM archive.session_context_epoch) + (SELECT COUNT(*) FROM main.event_sequence) + (SELECT COUNT(*) FROM archive.event_sequence) + (SELECT COUNT(*) FROM main.event) + (SELECT COUNT(*) FROM archive.event);" 2>/dev/null || printf '0')
if [[ "$archive_progress" -eq 1 && "$rc" -eq 143 && "$active_quick_check" == "ok" && "$archive_quick_check" == "ok" && "$preserved_sessions" == "2" && "$preserved_graph_rows" == "20" ]]; then
	_pass "interrupted archive preserves every 1.18.3 graph row in exactly one database"
else
	_fail "interrupted archive mismatch: progress=${archive_progress}, rc=${rc}, active=${active_quick_check}, archive=${archive_quick_check}, sessions=${preserved_sessions}, graph_rows=${preserved_graph_rows}, output=${interrupt_log}"
fi

# VACUUM is bracketed by idle-only checkpoints and leaves both DBs verified.
_reset_dbs
_make_active_db_with_session_path
sqlite3 "$ACTIVE_DB" "UPDATE message SET data=hex(randomblob(262144));"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
active_quick_check=$(sqlite3 "$ACTIVE_DB" "PRAGMA quick_check;" 2>/dev/null || true)
archive_quick_check=$(sqlite3 "$ARCHIVE_DB" "PRAGMA quick_check;" 2>/dev/null || true)
if [[ "$rc" -eq 0 && "$out" == *"pre-VACUUM wal_checkpoint(TRUNCATE)"* && "$out" == *"post-VACUUM wal_checkpoint(TRUNCATE)"* && "$active_quick_check" == "ok" && "$archive_quick_check" == "ok" ]]; then
	_pass "archive VACUUM uses idle checkpoints and verifies both databases"
else
	_fail "archive VACUUM coordination mismatch: rc=${rc}, active=${active_quick_check}, archive=${archive_quick_check}, output=${out}"
fi

# Exercise the scheduled inventory against actual SQLite fixtures, including a
# project path with spaces, an absent default DB, and a skipped live holder.
isolated_root="$SANDBOX/isolated"
mkdir -p "$isolated_root/project with spaces/opencode" "$isolated_root/project-b/opencode"
cp "$ARCHIVE_DB" "$isolated_root/project with spaces/opencode/opencode.db"
cp "$ARCHIVE_DB" "$isolated_root/project-b/opencode/opencode.db"
out=$(OPENCODE_DB_PATH="$SANDBOX/missing.db" OPENCODE_INTERACTIVE_ROOT="$isolated_root" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive-all --dry-run --retention-days 0 2>&1)
if [[ "$out" == *"project with spaces"* && "$out" == *"project-b"* && "$out" == *"Events:         1"* && ! -f "$isolated_root/project-b/opencode/opencode-archive.db" ]]; then
	_pass "inventory dry run discovers isolated DBs without a default DB and preserves events"
else
	_fail "isolated dry-run mismatch: $out"
fi
set +e
out=$(OPENCODE_DB_PATH="$SANDBOX/missing.db" OPENCODE_INTERACTIVE_ROOT="$isolated_root" \
	OPENCODE_DB_HOLDER_COMMAND="$mock_holder" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	"$HELPER" archive-all --apply --retention-days 0 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 2 && ! -f "$isolated_root/project-b/opencode/opencode-archive.db" && "$out" == *"hold the active DB open"* && "$out" == *"rc=2"* ]]; then
	_pass "scheduled inventory skips live-held isolated DBs"
else
	_fail "isolated holder veto mismatch: $out"
fi
out=$(OPENCODE_DB_PATH="$SANDBOX/missing.db" OPENCODE_INTERACTIVE_ROOT="$isolated_root" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive-all --apply --retention-days 0 2>&1)
isolated_db="$isolated_root/project-b/opencode/opencode.db"
isolated_archive="$isolated_root/project-b/opencode/opencode-archive.db"
if [[ "$(sqlite3 "$isolated_db" 'SELECT COUNT(*) FROM event;')" == 0 && "$(sqlite3 "$isolated_archive" 'SELECT COUNT(*) FROM event;')" == 1 ]]; then
	_pass "scheduled inventory moves isolated events into per-DB archives"
else
	_fail "isolated event move mismatch: $out"
fi
transcript_before=$(sqlite3 "$isolated_archive" 'SELECT (SELECT COUNT(*) FROM session) || (SELECT COUNT(*) FROM message) || (SELECT COUNT(*) FROM part);')
mock_active_only="${SANDBOX}/mock-active-only"
# The argument is expanded by the generated holder command, not this script.
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' 'case "$2" in */opencode.db) printf "4242\n" ;; esac' >"$mock_active_only"
chmod +x "$mock_active_only"
out=$(OPENCODE_DB_PATH="$isolated_db" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_HOLDER_COMMAND="$mock_active_only" "$HELPER" archive --events-only --dry-run --archive-event-retention-days 1 2>&1)
if [[ "$out" == *"would expire 1 archived events"* && "$(sqlite3 "$isolated_archive" 'SELECT COUNT(*) FROM event;')" == 1 ]]; then
	_pass "archived event expiry dry run never deletes rows with no active candidates"
else
	_fail "event expiry preview mismatch: $out"
fi
out=$(OPENCODE_DB_PATH="$isolated_db" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_HOLDER_COMMAND="$mock_active_only" "$HELPER" archive --apply --archive-event-retention-days 1 2>&1) || true
transcript_after=$(sqlite3 "$isolated_archive" 'SELECT (SELECT COUNT(*) FROM session) || (SELECT COUNT(*) FROM message) || (SELECT COUNT(*) FROM part);')
if [[ "$(sqlite3 "$isolated_archive" 'SELECT COUNT(*) FROM event;')" == 0 && "$transcript_before" == "$transcript_after" && "$out" == *"expired 1 events"* && "$out" == *"hold the active DB open"* && "$(sqlite3 "$isolated_archive" 'PRAGMA quick_check;')" == ok ]]; then
	_pass "archived event expiry proceeds with active holder and preserves transcripts"
else
	_fail "event expiry transcript mismatch: $out"
fi
out=$(OPENCODE_DB_PATH="$isolated_db" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_HOLDER_COMMAND="$mock_active_only" "$HELPER" archive --events-only --apply --archive-event-retention-days 1 2>&1)
if [[ "$out" == *"expired 0 events"* ]]; then
	_pass "archived event expiry is idempotent"
else
	_fail "event expiry repeat mismatch: $out"
fi

# Restoring into an active DB that lacks an inbox table the archive populated
# would strand those rows once the archive session is deleted: refuse (rc=3).
_reset_dbs
_make_active_db_inbox_generation
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1) || true
sqlite3 "$ACTIVE_DB" "DROP TABLE session_inbox;"
archive_before=$(_inbox_graph_fingerprint "$ARCHIVE_DB" 2>/dev/null || true)
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 3 && "$(_inbox_graph_fingerprint "$ARCHIVE_DB" 2>/dev/null || true)" == "$archive_before" && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 0 ]]; then
	_pass "restore refuses to strand archive inbox rows the active DB cannot hold"
else
	_fail "stranded inbox restore mismatch: rc=${rc}, output=${out}"
fi

# A persisted old-shape archive must migrate before a new-shape copy, and
# restore must preserve non-default values (not just silently apply defaults).
_reset_dbs
_make_active_db_1_18_3
_make_legacy_archive_db_without_session_path
sqlite3 "$ARCHIVE_DB" "CREATE TABLE session_context_epoch (session_id text PRIMARY KEY, baseline text NOT NULL, snapshot text NOT NULL, baseline_seq integer NOT NULL);"
sqlite3 "$ACTIVE_DB" <<'SQL'
ALTER TABLE session_context_epoch ADD COLUMN replacement_seq integer;
ALTER TABLE session_context_epoch ADD COLUMN revision integer DEFAULT 0 NOT NULL;
ALTER TABLE session_context_epoch ADD COLUMN agent text DEFAULT 'build' NOT NULL;
UPDATE session_context_epoch SET replacement_seq=42, revision=17, agent='plan';
SQL
epoch_before=$(sqlite3 "$ACTIVE_DB" 'SELECT * FROM session_context_epoch;')
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
epoch_archived=$(sqlite3 "$ARCHIVE_DB" 'SELECT * FROM session_context_epoch;')
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1)
epoch_restored=$(sqlite3 "$ACTIVE_DB" 'SELECT * FROM session_context_epoch;')
if [[ "$epoch_before" == "$epoch_archived" && "$epoch_before" == "$epoch_restored" ]]; then
	_pass "new epoch columns survive legacy archive migration and archive/restore round-trip"
else
	_fail "new epoch round-trip mismatch: before=$epoch_before archived=$epoch_archived restored=$epoch_restored"
fi

# A destination downgraded to the old epoch shape must not lose new values.
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
sqlite3 "$ACTIVE_DB" 'ALTER TABLE session_context_epoch DROP COLUMN replacement_seq; ALTER TABLE session_context_epoch DROP COLUMN revision; ALTER TABLE session_context_epoch DROP COLUMN agent;'
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 3 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT * FROM session_context_epoch;')" == "$epoch_before" && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 0 ]]; then
	_pass "restore to legacy epoch shape refuses non-default archive-only values without mutation"
else
	_fail "legacy epoch restore lost values: rc=$rc output=$out"
fi
sqlite3 "$ARCHIVE_DB" "UPDATE session_context_epoch SET replacement_seq=NULL, revision=0, agent='build';"
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1)
if [[ "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session_context_epoch;')" == 1 ]]; then
	_pass "restore to legacy epoch shape allows representable default values"
else
	_fail "legacy default epoch restore failed: $out"
fi

# GH#40452: the deadline cases below give the helper a 10 s budget. A real
# `lsof` holder probe scans every process (1.4-2.7 s per call on a busy host,
# three or more calls per run), so load alone exhausted the budget before the
# first commit. Holder vetoes have their own cases with mock holders; here a
# no-holder stub keeps the budget for the stages under test.
export OPENCODE_DB_HOLDER_COMMAND="$inbox_no_holder"

# Inject delays into actual SQLite candidate execution and between durable
# copy/delete commits. Only this fixture-local executable is interposed.
# GH#40452: the helper makes ~90 sqlite3 calls before its first copy commit.
# A Python interposer paid interpreter start-up on each one, which on a loaded
# host alone exhausted the 10 s budget. Pass through from Bash with exec and
# start Python only for the stdin SQL rewrite.
sqlite_bin=$(command -v sqlite3)
mkdir -p "$SANDBOX/slow-sqlite"
cat >"$SANDBOX/slow-sqlite/sqlite3" <<'SH'
#!/usr/bin/env bash
real="$TEST_REAL_SQLITE"
if [[ "$TEST_SQLITE_STAGE" == candidate ]]; then
	for arg in "$@"; do
		if [[ "$arg" == "SELECT COUNT(*) FROM session WHERE"* ]]; then
			: >>"$TEST_SQLITE_MARKER"
			exec "$real" "$1" "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) FROM n;"
		fi
	done
elif [[ $# -eq 1 ]]; then
	exec python3 -c '
import subprocess, sys
sql = sys.stdin.read().replace("COMMIT;\nBEGIN IMMEDIATE;\nCREATE TEMP TABLE archive_copy_guard", "COMMIT;\n.shell sleep 30\nBEGIN IMMEDIATE;\nCREATE TEMP TABLE archive_copy_guard")
sys.exit(subprocess.run(sys.argv[1:], input=sql, text=True).returncode)
' "$real" "$@"
fi
exec "$real" "$@"
SH
chmod +x "$SANDBOX/slow-sqlite/sqlite3"
for sql_stage in candidate commit_gap; do
	_reset_dbs
	_make_active_db_1_18_3
	before_fingerprint=$(_fixture_graph_fingerprint "$ACTIVE_DB")
	started=$SECONDS
	set +e
	out=$(PATH="$SANDBOX/slow-sqlite:$PATH" TEST_REAL_SQLITE="$sqlite_bin" TEST_SQLITE_STAGE="$sql_stage" \
		TEST_SQLITE_MARKER="$SANDBOX/candidate-started" \
		OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
		"$HELPER" archive --retention-days 0 --max-duration-seconds 10 2>&1)
	rc=$?
	set -e
	elapsed=$((SECONDS - started))
	if [[ "$rc" -eq 2 && "$elapsed" -le 14 && "$(_fixture_graph_fingerprint "$ACTIVE_DB")" == "$before_fingerprint" && -f "$SANDBOX/candidate-started" ]]; then
		_pass "deadline interrupts SQLite $sql_stage without losing the active graph"
	else
		_fail "SQLite deadline $sql_stage mismatch: rc=$rc elapsed=$elapsed output=$out"
	fi
	if [[ "$sql_stage" == commit_gap ]]; then
		if [[ "$(_fixture_graph_fingerprint "$ARCHIVE_DB")" == "$before_fingerprint" ]]; then
			_pass "interrupted copy/delete gap retains a complete durable archive copy"
		else
			_fail "copy/delete gap archive copy mismatch: $out"
		fi
		# These retries test the duplicate guard, not batch adaptation: drop the
		# marker so the killed 1-session batch is not deferred as oversized.
		rm -rf "$OPENCODE_DB_ARCHIVE_STATE_DIR"
		# A changed source must not be deleted in favor of a stale duplicate.
		sqlite3 "$ACTIVE_DB" "UPDATE message SET data='changed';"
		set +e
		out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
			OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 2>&1)
		rc=$?
		set -e
		if [[ "$rc" -eq 0 && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 0 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT data FROM message;')" == changed ]]; then
			_pass "retry refreshes a stale archive copy from active before deleting active rows"
		else
			_fail "stale archive refresh mismatch: rc=$rc output=$out"
		fi
	fi
done

# The deadline covers preflight and batch delays, not just the between-batch
# loop. Fixtures stay queryable and committed batches are preserved.
for budget_stage in preflight batch; do
	_reset_dbs
	_make_active_db_1_18_3
	_add_second_active_1_18_3_session
	wal_delay=0
	batch_delay=0
	if [[ "$budget_stage" == preflight ]]; then wal_delay=20; else batch_delay=20; fi
	started=$SECONDS
	set +e
	out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
		OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS="$wal_delay" OPENCODE_DB_ARCHIVE_BATCH_SIZE=1 \
		OPENCODE_DB_ARCHIVE_BATCH_DELAY_SECONDS="$batch_delay" \
		"$HELPER" archive --retention-days 0 --max-duration-seconds 10 2>&1)
	rc=$?
	set -e
	elapsed=$((SECONDS - started))
	active_check=$(sqlite3 "$ACTIVE_DB" 'PRAGMA quick_check;')
	remaining=$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')
	if [[ "$rc" -eq 2 && "$elapsed" -le 15 && "$active_check" == ok && "$out" == *"deferred/partial"* ]] &&
		{ [[ "$budget_stage" == preflight && "$remaining" == 2 && ! -e "$ARCHIVE_DB" ]] ||
			[[ "$budget_stage" == batch && "$remaining" == 1 && "$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 ]]; }; then
		_pass "per-DB deadline bounds $budget_stage and preserves session ownership"
	else
		_fail "deadline $budget_stage mismatch: rc=$rc elapsed=$elapsed remaining=$remaining output=$out"
	fi
done

# GH#38590: a batch write killed by the deadline leaves an in-flight marker;
# the next run halves the session limit and still archives; a 1-session batch
# that is killed again is deferred as oversized with one warning.
_reset_dbs
_make_active_db_1_18_3
_add_second_active_1_18_3_session
set +e
out=$(PATH="$SANDBOX/slow-sqlite:$PATH" TEST_REAL_SQLITE="$sqlite_bin" TEST_SQLITE_STAGE="commit_gap" \
	TEST_SQLITE_MARKER="$SANDBOX/candidate-started" \
	OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_ARCHIVE_BATCH_SIZE=2 "$HELPER" archive --retention-days 0 --max-duration-seconds 10 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 2 && -n "$(find "$OPENCODE_DB_ARCHIVE_STATE_DIR" -name '*.sessions.inflight' 2>/dev/null)" ]]; then
	_pass "killed batch write leaves an in-flight marker"
else
	_fail "in-flight marker missing after killed batch: rc=$rc output=$out"
fi
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_ARCHIVE_BATCH_SIZE=2 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"halving limits to 1 row"* && "$out" == *"Archived 1/2 sessions [batch 1]"* &&
	"$out" == *"Archived 2/2 sessions [batch 2]"* && "$out" == *"Phase seconds:"* &&
	-z "$(find "$OPENCODE_DB_ARCHIVE_STATE_DIR" -name '*.sessions.inflight' 2>/dev/null)" ]]; then
	_pass "next run halves the batch limit, archives, clears the marker and regrows"
else
	_fail "halved retry mismatch: rc=$rc output=$out"
fi

_reset_dbs
_make_active_db_1_18_3
set +e
out=$(PATH="$SANDBOX/slow-sqlite:$PATH" TEST_REAL_SQLITE="$sqlite_bin" TEST_SQLITE_STAGE="commit_gap" \
	TEST_SQLITE_MARKER="$SANDBOX/candidate-started" \
	OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_ARCHIVE_BATCH_SIZE=1 "$HELPER" archive --retention-days 0 --max-duration-seconds 10 2>&1)
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	OPENCODE_DB_ARCHIVE_BATCH_SIZE=1 "$HELPER" archive --retention-days 0 2>&1)
rc=$?
set -e
if [[ "$out" == *"deferring it as oversized"* && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 ]]; then
	_pass "an interrupted 1-session batch is deferred as oversized"
else
	_fail "oversized deferral mismatch: rc=$rc output=$out"
fi
unset OPENCODE_DB_HOLDER_COMMAND

# Signal the scheduled runner, rather than its foreground SQLite child. Its
# EXIT receipt must include the signal status and it must release its lock.
_reset_dbs
_make_active_db_1_18_3
for signal_name in SIGTERM SIGINT; do
	async_home="$SANDBOX/async-$signal_name"
	mkdir -p "$async_home"
	if HOME="$async_home" OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
		OPENCODE_INTERACTIVE_ROOT="$SANDBOX/no-projects" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=10 \
		python3 - "$SCRIPT_DIR/../opencode-db-archive-async-helper.sh" "$signal_name" <<'PY'; then
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

runner = subprocess.Popen(["bash", sys.argv[1]])
log = Path(os.environ["HOME"]) / ".aidevops/logs/opencode-db-archive.log"
try:
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if log.exists() and "Archive inventory:" in log.read_text():
            break
        time.sleep(0.05)
    else:
        raise AssertionError("archive did not start")
    sig = getattr(signal, sys.argv[2])
    runner.send_signal(sig)
    assert runner.wait(timeout=5) == 128 + sig
    assert f"Terminal: PID={runner.pid} rc={128 + sig}" in log.read_text()
    assert not (log.parent / "opencode-db-archive.lock").exists()
    assert not (log.parent / "opencode-db-archive.last-run").exists()
finally:
    if runner.poll() is None:
        runner.terminate()
        runner.wait(timeout=5)
PY
		_pass "async $signal_name records terminal rc and drains before releasing lock"
	else
		_fail "async $signal_name terminal receipt/lock mismatch"
	fi
done

# Ordinary nonzero archive exits must also reach the terminal receipt.
async_home="$SANDBOX/async-deferred"
mkdir -p "$async_home"
set +e
HOME="$async_home" OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_INTERACTIVE_ROOT="$SANDBOX/no-projects" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=10 OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC=1 \
	bash "$SCRIPT_DIR/../opencode-db-archive-async-helper.sh"
rc=$?
set -e
async_log=$(<"$async_home/.aidevops/logs/opencode-db-archive.log")
if [[ "$rc" -eq 0 && "$async_log" == *"Protected skip/deferred"* && ! -f "$async_home/.aidevops/logs/opencode-db-archive.last-run" &&
	"$(<"$async_home/.aidevops/logs/opencode-db-archive.deferrals")" == 1 ]]; then
	_pass "async deferred outcome exits 0 (no failed unit), counts the deferral and skips last-run"
else
	_fail "async deferred terminal status mismatch: rc=$rc log=$async_log"
fi

# A complete pass today limits later hourly invocations to the worker event
# expiry (GH#35517, GH#38491); that pass never counts as a full-pass deferral.
date +%s >"$async_home/.aidevops/logs/opencode-db-archive.last-run"
set +e
HOME="$async_home" OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_INTERACTIVE_ROOT="$SANDBOX/no-projects" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 bash "$SCRIPT_DIR/../opencode-db-archive-async-helper.sh"
rc=$?
set -e
async_log=$(<"$async_home/.aidevops/logs/opencode-db-archive.log")
if [[ "$rc" -eq 0 && "$async_log" == *"running worker event expiry only"* && "$async_log" == *"Worker event expiry finished rc="* &&
	"$(<"$async_home/.aidevops/logs/opencode-db-archive.deferrals")" == 1 ]]; then
	_pass "async runner only expires worker events after a complete pass today"
else
	_fail "async completed-today worker pass mismatch: rc=$rc log=$async_log"
fi

# --- GH#35517 idle gate: archive DBs held only by idle OpenCode processes ---
activity_dir="$SANDBOX/opencode-activity"
mkdir -p "$activity_dir"
mock_ps="$SANDBOX/mock-ps"
cat >"$mock_ps" <<'SH'
#!/usr/bin/env bash
# Fixture `ps -o comm=|etime= -p PID`. Optionally flips the holder heartbeat to
# busy after MOCK_PS_FLIP_AFTER gate checks, simulating a session waking up.
if [[ "${2:-}" == "etime=" ]]; then
	printf '%s\n' "${MOCK_PS_ETIME:-02:00:00}"
	exit 0
fi
if [[ -n "${MOCK_PS_FLIP_AFTER:-}" ]]; then
	count=$(($(cat "$MOCK_PS_COUNT_FILE" 2>/dev/null || echo 0) + 1))
	printf '%s\n' "$count" >"$MOCK_PS_COUNT_FILE"
	if ((count > MOCK_PS_FLIP_AFTER)); then
		cp "$MOCK_PS_FLIP_SOURCE" "$MOCK_PS_FLIP_TARGET"
	fi
fi
printf '%s\n' "${MOCK_PS_COMM:-opencode}"
exit 0
SH
chmod +x "$mock_ps"

_write_heartbeat() {
	local target="$1"
	local busy="$2"
	local last="$3"
	local sessions="$4"
	printf '{"pid":4242,"instance":"t","busy_sessions":%s,"last_activity_epoch":%s,"updated_epoch":%s,"sessions":%s}\n' \
		"$busy" "$last" "$(date +%s)" "$sessions" >"$target"
	return 0
}

# _held_archive [VAR=value ...] — fixture env first so callers can override.
_held_archive() {
	local rc=0
	env OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
		OPENCODE_DB_HOLDER_COMMAND="$mock_holder" OPENCODE_DB_PS_COMMAND="$mock_ps" \
		OPENCODE_DB_ACTIVITY_DIR="$activity_dir" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
		OPENCODE_DB_ARCHIVE_USER_IDLE_SECONDS=0 "$@" \
		"$HELPER" archive --retention-days 0 2>&1 || rc=$?
	((rc != 0)) || return 0
	return "$rc"
}

# _held_case <label> <expected output> [VAR=value ...]
_held_case() {
	local label="$1"
	local expect="$2"
	shift 2
	local out="" rc=0
	_reset_dbs
	_make_active_db_1_18_3
	_add_second_active_1_18_3_session
	set +e
	out=$(_held_archive "$@")
	rc=$?
	set -e
	if [[ "$rc" -eq 2 && "$out" == *"$expect"* && "$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 2 && ! -e "$ARCHIVE_DB" ]]; then
		_pass "idle gate defers: $label"
	else
		_fail "idle gate $label mismatch: rc=$rc output=$out"
	fi
	return 0
}

hb_file="$activity_dir/4242-t.json"
old_epoch=$(($(date +%s) - 3600))
rm -f "$activity_dir"/*.json
_held_case "holder without heartbeat" "no activity heartbeat"
_write_heartbeat "$hb_file" 1 "$old_epoch" '[]'
_held_case "busy holder" "has 1 busy session"
_write_heartbeat "$hb_file" 0 "$(date +%s)" '[]'
_held_case "recently active holder" "was active"
_write_heartbeat "$hb_file" 0 "$old_epoch" '[]'
_held_case "non-OpenCode holder" "is not an OpenCode process" MOCK_PS_COMM=bash
# Idle heartbeat written 2h ago, but the holder started 1 min ago: PID reuse.
printf '{"pid":4242,"instance":"t","busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s,"sessions":[]}\n' \
	"$((old_epoch - 3600))" "$((old_epoch - 3600))" >"$hb_file"
_held_case "heartbeat from an earlier process with the same PID" "no activity heartbeat" MOCK_PS_ETIME=01:00
_held_case "unknown holder start time" "start time is unknown" MOCK_PS_ETIME=garbage
_write_heartbeat "$hb_file" 0 "$old_epoch" '[]'
user_idle_mock="$SANDBOX/user-idle"
printf '%s\n' '#!/usr/bin/env bash' 'printf "5"' >"$user_idle_mock"
chmod +x "$user_idle_mock"
_held_case "recent user input" "user input 5s ago" OPENCODE_DB_ARCHIVE_USER_IDLE_SECONDS=1800 OPENCODE_DB_USER_IDLE_COMMAND="$user_idle_mock"
_held_case "idle gate disabled" "hold the active DB open" OPENCODE_DB_ARCHIVE_IDLE_GATE=0

# All holders idle: archive in held mode, keep heartbeat-listed sessions, no VACUUM.
_reset_dbs
_make_active_db_1_18_3
_add_second_active_1_18_3_session
_write_heartbeat "$hb_file" 0 "$old_epoch" '["ses-1183-b"]'
set +e
out=$(_held_archive)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"Idle gate passed"* && "$out" == *"VACUUM skipped"* &&
	"$(sqlite3 "$ACTIVE_DB" 'SELECT id FROM session;')" == "ses-1183-b" &&
	"$(sqlite3 "$ARCHIVE_DB" 'SELECT id FROM session;')" == "ses-1183" ]]; then
	_pass "idle holders allow held-mode archive and protect heartbeat-listed sessions"
else
	_fail "held-mode archive mismatch: rc=$rc output=$out"
fi

# Existing archives expire events independently of the held session batch size,
# and a subsequent held run must not rescan the whole archive for integrity.
sqlite3 "$ARCHIVE_DB" "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<25) INSERT INTO event (id, aggregate_id, seq, type, data) SELECT 'expiry-'||x, 'ses-1183', 100+x, 'fixture', '{}' FROM n;"
mkdir -p "$SANDBOX/trace-sqlite"
cat >"$SANDBOX/trace-sqlite/sqlite3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$SQLITE_TRACE_FILE"
exec "$REAL_SQLITE" "$@"
SH
chmod +x "$SANDBOX/trace-sqlite/sqlite3"
: >"$SANDBOX/sqlite-trace"
_write_heartbeat "$hb_file" 0 "$old_epoch" '[]'
set +e
out=$(_held_archive PATH="$SANDBOX/trace-sqlite:$PATH" REAL_SQLITE="$sqlite_bin" SQLITE_TRACE_FILE="$SANDBOX/sqlite-trace" OPENCODE_DB_HOLDER_COMMAND="$mock_active_only")
rc=$?
set -e
trace=$(<"$SANDBOX/sqlite-trace")
if [[ "$rc" -eq 0 && "$out" == *"Idle gate passed"* && "$out" == *"expired 26 events"* &&
	"$trace" == *"LIMIT 500"* && "$trace" != *"PRAGMA integrity_check"* ]]; then
	_pass "held expiry uses archive-sized batches and existing archive skips integrity scan"
else
	_fail "held expiry or repeated integrity scan mismatch: rc=$rc output=$out"
fi

# GH#37656: a busy holder that lists its sessions no longer blocks archiving of
# other inactive sessions; its own sessions stay protected.
_reset_dbs
_make_active_db_1_18_3
_add_second_active_1_18_3_session
_write_heartbeat "$hb_file" 2 "$(date +%s)" '["ses-1183-b"]'
set +e
out=$(_held_archive)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"Idle gate passed"* &&
	"$(sqlite3 "$ACTIVE_DB" 'SELECT id FROM session;')" == "ses-1183-b" &&
	"$(sqlite3 "$ARCHIVE_DB" 'SELECT id FROM session;')" == "ses-1183" ]]; then
	_pass "busy holder with listed sessions archives other sessions and keeps its own"
else
	_fail "busy-holder per-session archive mismatch: rc=$rc output=$out"
fi

# A holder waking up between batches stops the run with committed batches kept.
_reset_dbs
_make_active_db_1_18_3
_add_second_active_1_18_3_session
_write_heartbeat "$hb_file" 0 "$old_epoch" '[]'
_write_heartbeat "$SANDBOX/busy-heartbeat.json" 1 "$(date +%s)" '[]'
rm -f "$SANDBOX/ps-count"
set +e
out=$(_held_archive OPENCODE_DB_ARCHIVE_HELD_BATCH_SIZE=1 \
	MOCK_PS_FLIP_AFTER=1 MOCK_PS_COUNT_FILE="$SANDBOX/ps-count" \
	MOCK_PS_FLIP_SOURCE="$SANDBOX/busy-heartbeat.json" MOCK_PS_FLIP_TARGET="$hb_file")
rc=$?
set -e
if [[ "$rc" -eq 2 && "$out" == *"Archive paused"* &&
	"$(sqlite3 "$ACTIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 &&
	"$(sqlite3 "$ARCHIVE_DB" 'SELECT COUNT(*) FROM session;')" == 1 ]]; then
	_pass "held-mode archive pauses between batches when a holder becomes busy"
else
	_fail "held-mode pause mismatch: rc=$rc output=$out"
fi

# GH#42360: archive-all discovers managed opencode-server shards without duplicating default DB.
server_inv_root="$SANDBOX/server-inv"
server_shard_db="$server_inv_root/managed-default/opencode/opencode.db"
mkdir -p "${server_shard_db%/*}"
cp "$ACTIVE_DB" "$server_shard_db"
cat >"$SANDBOX/mock-lsof-empty" <<'MOCK_LSOF_EMPTY'
#!/usr/bin/env bash
exit 0
MOCK_LSOF_EMPTY
chmod +x "$SANDBOX/mock-lsof-empty"
set +e
out=$(OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_INTERACTIVE_ROOT="$SANDBOX/no-interactive" \
	OPENCODE_SERVER_ROOT="$server_inv_root" \
	OPENCODE_DB_HOLDER_COMMAND="$SANDBOX/mock-lsof-empty" \
	bash "$HELPER" archive-all --dry-run 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 && "$out" == *"Archive inventory: $server_shard_db"* ]]; then
	_pass "archive-all --dry-run discovers managed opencode-server shard"
else
	_fail "archive-all server shard mismatch: rc=$rc output=$out"
fi

# Check discovery's query boundary directly: a payload prefix must not trigger
# sizing of the rest of the candidate window, including oversized sessions.
if python3 - "$HELPER" <<'PY'; then
from pathlib import Path
import subprocess
import sys

source = Path(sys.argv[1]).read_text()
selector = source[source.index('_archive_select_batch() {'):source.index('_archive_run_batches() {')]
setup = '''
has_session_message_table=1 has_event_table=1
has_session_input_table=1 has_session_context_epoch_table=1
candidate_filter=1
_archive_octet_supported() { return 0; }
_archive_len_expr() { printf 'octet_length(%s)\\n' "$1"; return 0; }
_archive_active_query() {
    printf 'query\\n' >&2
    case "$1" in *octet_length*"SUM(b) OVER"*) ;; *) printf 'bad-sql\\n' >&2 ;; esac
    printf 'one\\ntwo\\n'
    return 0
}
'''
for deadline, expected, count, bad, status in [
    (4102444800, 'one\ntwo\n', 1, 0, 0),
    (0, '', 0, 0, 2),
]:
    result = subprocess.run(['bash', '-c', selector + setup + f'_archive_select_batch 500 10 {deadline}'],
                            capture_output=True, text=True, check=False)
    assert (result.returncode, result.stdout, result.stderr.count('query\n'), result.stderr.count('bad-sql')) == (status, expected, count, bad), result
PY
	_pass "candidate sizing uses one window-sum query and honours the deadline"
else
	_fail "candidate sizing issued extra queries or ignored the deadline"
fi

# GH#43207: non-V2 (session) DB with project.time_active and project.time_archived
# archives and restores cleanly while preserving both columns.
_reset_dbs
_make_active_db_1_18_3
sqlite3 "$ACTIVE_DB" <<'SQL'
ALTER TABLE project ADD COLUMN time_active integer DEFAULT 0 NOT NULL;
ALTER TABLE project ADD COLUMN time_archived integer;
UPDATE project SET time_active = 1770000001, time_archived = 1770000009 WHERE id = 'proj-1183';
PRAGMA wal_checkpoint(TRUNCATE);
SQL
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" \
	OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 "$HELPER" archive --retention-days 0 --max-duration-seconds 30 2>&1)
rc=$?
set -e
archived_proj_times=$(sqlite3 "$ARCHIVE_DB" "SELECT time_active || '|' || COALESCE(time_archived, '') FROM project WHERE id = 'proj-1183';" 2>/dev/null || true)
if [[ "$rc" -eq 0 && "$archived_proj_times" == "1770000001|1770000009" ]]; then
	_pass "non-V2 DB with project.time_active/time_archived archives and preserves values (GH#43207)"
else
	_fail "GH#43207 14-column project archive mismatch: rc=$rc times=${archived_proj_times} out=$out"
fi
sqlite3 "$ACTIVE_DB" "DELETE FROM project WHERE id = 'proj-1183';"
set +e
out=$(OPENCODE_DB="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" restore --session ses-1183 2>&1)
rc=$?
set -e
restored_proj_times=$(sqlite3 "$ACTIVE_DB" "SELECT time_active || '|' || COALESCE(time_archived, '') FROM project WHERE id = 'proj-1183';" 2>/dev/null || true)
if [[ "$rc" -eq 0 && "$restored_proj_times" == "1770000001|1770000009" ]]; then
	_pass "non-V2 restore preserves project.time_active/time_archived (GH#43207)"
else
	_fail "GH#43207 14-column project restore mismatch: rc=$rc times=${restored_proj_times} out=$out"
fi

# GH#43207: one unsupported secondary shard skips only that shard so healthy DBs
# complete and async last-run advances; primary DB unsupported still fails closed.
gh43207_root="$SANDBOX/gh43207"
gh43207_home="$gh43207_root/home"
gh43207_primary="$gh43207_root/primary/opencode.db"
gh43207_shards="$gh43207_root/shards"
gh43207_bad_shard="$gh43207_shards/bad-shard/opencode/opencode.db"
gh43207_good_shard="$gh43207_shards/good-shard/opencode/opencode.db"
mkdir -p "$gh43207_home" "${gh43207_primary%/*}" "${gh43207_bad_shard%/*}" "${gh43207_good_shard%/*}"
_reset_dbs
_make_active_db_1_18_3
cp "$ACTIVE_DB" "$gh43207_primary"
cp "$ACTIVE_DB" "$gh43207_bad_shard"
cp "$ACTIVE_DB" "$gh43207_good_shard"
sqlite3 "$gh43207_bad_shard" "ALTER TABLE project ADD COLUMN future_unsupported text; PRAGMA wal_checkpoint(TRUNCATE);"
set +e
HOME="$gh43207_home" OPENCODE_DB_PATH="$gh43207_primary" OPENCODE_INTERACTIVE_ROOT="$gh43207_shards" \
	OPENCODE_DB_HOLDER_COMMAND="$SANDBOX/mock-lsof-empty" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	bash "$SCRIPT_DIR/../opencode-db-archive-async-helper.sh"
rc=$?
set -e
gh43207_log=$(<"$gh43207_home/.aidevops/logs/opencode-db-archive.log")
if [[ "$rc" -eq 0 && -f "$gh43207_home/.aidevops/logs/opencode-db-archive.last-run" &&
	"$gh43207_log" == *"Skipping unsupported secondary shard (rc=3): $gh43207_bad_shard"* &&
	"$gh43207_log" == *"skipped 1 unsupported secondary shard(s)"* &&
	! -f "${gh43207_bad_shard%/*}/opencode-archive.db" ]]; then
	_pass "unsupported secondary shard is skipped while healthy DBs complete and update last-run (GH#43207)"
else
	_fail "GH#43207 secondary shard skip mismatch: rc=$rc log=$gh43207_log"
fi

gh43207_home_primary="$gh43207_root/home-primary"
mkdir -p "$gh43207_home_primary"
sqlite3 "$gh43207_primary" "ALTER TABLE project ADD COLUMN future_unsupported text; PRAGMA wal_checkpoint(TRUNCATE);"
set +e
HOME="$gh43207_home_primary" OPENCODE_DB_PATH="$gh43207_primary" OPENCODE_INTERACTIVE_ROOT="$gh43207_shards" \
	OPENCODE_DB_HOLDER_COMMAND="$SANDBOX/mock-lsof-empty" OPENCODE_DB_WAL_STABILITY_DELAY_SECONDS=0 \
	bash "$SCRIPT_DIR/../opencode-db-archive-async-helper.sh"
rc=$?
set -e
if [[ "$rc" -eq 3 && ! -f "$gh43207_home_primary/.aidevops/logs/opencode-db-archive.last-run" ]]; then
	_pass "unsupported primary DB still exits rc=3 and skips last-run (GH#43207)"
else
	_fail "GH#43207 primary unsupported fail-closed mismatch: rc=$rc"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
