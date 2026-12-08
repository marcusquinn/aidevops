#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for `opencode-db-maintenance-helper.sh sessions` (GH#24411).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../opencode-db-maintenance-helper.sh"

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
	local message="$1"
	PASS=$((PASS + 1))
	printf '  \033[0;32mPASS\033[0m %s\n' "$message"
	return 0
}

_fail() {
	local message="$1"
	FAIL=$((FAIL + 1))
	printf '  \033[0;31mFAIL\033[0m %s\n' "$message"
	return 0
}

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

ACTIVE_DB="${SANDBOX}/opencode.db"
ARCHIVE_DB="${SANDBOX}/opencode-archive.db"

_run_helper() {
	if HOME="${SANDBOX}/home" OPENCODE_DB_PATH="$ACTIVE_DB" OPENCODE_ARCHIVE_DB="$ARCHIVE_DB" "$HELPER" sessions "$@"; then
		return 0
	fi
	return 1
}

_make_db() {
	local db="$1"
	sqlite3 "$db" <<'SQL'
CREATE TABLE session (
  id text PRIMARY KEY,
  directory text,
  title text,
  project_id text,
  parent_id text,
  time_created integer,
  time_updated integer
);
SQL
	return 0
}

_make_db "$ACTIVE_DB"
_make_db "$ARCHIVE_DB"

sqlite3 "$ACTIVE_DB" <<'SQL'
INSERT INTO session VALUES ('ses_parent', '/repo/demo', 'Issue 24411 parent', 'proj-new', '', 10, 20);
INSERT INTO session VALUES ('ses_child', '/repo/demo', 'Issue 24411 child', 'proj-new', 'ses_parent', 11, 21);
INSERT INTO session VALUES ('ses_old_project', '/repo/demo', 'Old project id session', 'proj-old', '', 5, 6);
SQL

sqlite3 "$ARCHIVE_DB" <<'SQL'
INSERT INTO session VALUES ('ses_archived', '/repo/demo', 'Archived issue 24411', 'proj-old', '', 1, 2);
SQL

out=$(_run_helper --query "24411" --include-archive 2>&1)
if grep -q 'active-top-level' <<<"$out" && grep -q 'active-child' <<<"$out" && grep -q 'archived' <<<"$out"; then
	_pass "table lookup includes active top-level, active child, and archived sessions"
else
	_fail "table lookup missed expected statuses: $out"
fi

if grep -q 'ses_parent (Issue 24411 pare' <<<"$out"; then
	_pass "child session output includes parent title"
else
	_fail "child session output missing parent title: $out"
fi

out=$(_run_helper --directory "/repo/demo" 2>&1)
if grep -q 'possible-project-id-mismatch' <<<"$out"; then
	_pass "directory lookup reports possible project-id mismatch"
else
	_fail "directory lookup missing project-id mismatch guidance: $out"
fi

rm -f "$ARCHIVE_DB"
set +e
out=$(_run_helper --query "24411" --include-archive 2>&1)
rc=$?
set -e
if [[ "$rc" -eq 0 ]] && grep -q 'archive DB not found' <<<"$out" && grep -q 'active-child' <<<"$out"; then
	_pass "missing archive DB falls back to active lookup"
else
	_fail "missing archive DB should not fail active lookup (rc=$rc): $out"
fi

json=$(_run_helper --id "ses_child" --json 2>&1)
if python3 -c 'import json,sys; data=json.load(sys.stdin); assert data[0]["status"] == "active-child"; assert data[0]["parent_title"] == "Issue 24411 parent"' <<<"$json"; then
	_pass "JSON output is valid and includes expected fields"
else
	_fail "JSON output invalid or missing expected fields: $json"
fi

# -----------------------------------------------------------------------------
# GH#40642: --text searches message text, read-only and role-filtered.
# -----------------------------------------------------------------------------

_add_message_tables() {
	local db="$1"
	sqlite3 "$db" <<'SQL'
CREATE TABLE message (id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
CREATE TABLE part (id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
SQL
	return 0
}

ACTIVE_DB="${SANDBOX}/text/opencode.db"
mkdir -p "${ACTIVE_DB%/*}"
_make_db "$ACTIVE_DB"
_add_message_tables "$ACTIVE_DB"
sqlite3 "$ACTIVE_DB" <<'SQL'
INSERT INTO session VALUES ('ses_long', '/repo/demo', 'continue from checkpoint', 'proj', '', 100, 300);
INSERT INTO message VALUES ('msg_1', 'ses_long', 1700000000000, 1700000000000, '{"role":"user"}');
INSERT INTO part VALUES ('prt_1', 'msg_1', 'ses_long', 1700000000000, 1700000000000, '{"type":"text","text":"continue from checkpoint"}');
INSERT INTO message VALUES ('msg_2', 'ses_long', 1700200000000, 1700200000000, '{"role":"user"}');
INSERT INTO part VALUES ('prt_2', 'msg_2', 'ses_long', 1700200000000, 1700200000000, '{"type":"text","text":"please rotate the zebra-quokka credentials"}');
INSERT INTO session VALUES ('ses_tool', '/repo/demo', 'tool only', 'proj', '', 100, 200);
INSERT INTO message VALUES ('msg_3', 'ses_tool', 1700100000000, 1700100000000, '{"role":"assistant"}');
INSERT INTO part VALUES ('prt_3', 'msg_3', 'ses_tool', 1700100000000, 1700100000000, '{"type":"tool","state":{"output":"zebra-quokka in tool output"}}');
INSERT INTO message VALUES ('msg_4', 'ses_tool', 1700100001000, 1700100001000, '{"role":"user"}');
INSERT INTO part VALUES ('prt_4', 'msg_4', 'ses_tool', 1700100001000, 1700100001000, '{"type":"text","synthetic":true,"text":"zebra-quokka synthetic reminder"}');
SQL

PROJECT_DB_DIR="${SANDBOX}/home/.aidevops/.agent-workspace/work/opencode-interactive/project-demo/opencode"
mkdir -p "$PROJECT_DB_DIR"
_make_db "${PROJECT_DB_DIR}/opencode.db"
_add_message_tables "${PROJECT_DB_DIR}/opencode.db"
sqlite3 "${PROJECT_DB_DIR}/opencode.db" <<'SQL'
INSERT INTO session VALUES ('ses_uk', '/repo/uk', 'Generic title', 'proj', '', 100, 200);
INSERT INTO message VALUES ('msg_uk', 'ses_uk', 1700300000000, 1700300000000, '{"role":"user"}');
INSERT INTO part VALUES ('prt_uk', 'msg_uk', 'ses_uk', 1700300000000, 1700300000000, '{"type":"text","text":"Пошук сесії про звіт"}');
SQL

out=$(_run_helper --query "zebra-quokka" 2>&1)
json=$(_run_helper --text "zebra-quokka" --json 2>&1)
if ! grep -q 'ses_long' <<<"$out" && python3 -c 'import json,sys; d=json.load(sys.stdin); ids=[r["id"] for r in d["results"]]; assert ids == ["ses_long"], ids; assert "zebra-quokka" in d["results"][0]["excerpt"]; assert d["results"][0]["source"] == "active"' <<<"$json"; then
	_pass "--text finds a later user message that --query misses, with excerpt"
else
	_fail "--text later-message lookup failed: query=$out text=$json"
fi

if python3 -c 'import json,sys; d=json.load(sys.stdin); assert "ses_tool" not in [r["id"] for r in d["results"]]' <<<"$json"; then
	_pass "--text excludes tool output and synthetic parts by default"
else
	_fail "--text matched tool output or synthetic parts: $json"
fi

json=$(_run_helper --text "ПОШУК СЕСІЇ" --json 2>&1)
if python3 -c 'import json,sys; d=json.load(sys.stdin); r=d["results"]; assert [x["id"] for x in r] == ["ses_uk"]; assert r[0]["source"] == "project:project-demo"' <<<"$json"; then
	_pass "--text matches Cyrillic case-insensitively in per-project databases"
else
	_fail "--text Cyrillic/per-project lookup failed: $json"
fi

json=$(_run_helper --text "zebra-quokka" --text "absent-term" --match all --json 2>&1)
if python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["results"] == []' <<<"$json"; then
	_pass "--match all requires every term"
else
	_fail "--match all returned unexpected results: $json"
fi

# GH#42160: launcher-style XDG_DATA_HOME still searches shared ~/.local/share/opencode DB and archive.
SHARED_DB_DIR="${SANDBOX}/home/.local/share/opencode"
mkdir -p "$SHARED_DB_DIR"
_make_db "${SHARED_DB_DIR}/opencode.db"
_add_message_tables "${SHARED_DB_DIR}/opencode.db"
sqlite3 "${SHARED_DB_DIR}/opencode.db" <<'SQL'
INSERT INTO session VALUES ('ses_shared', '/repo/shared', 'Shared session', 'proj', '', 100, 200);
INSERT INTO message VALUES ('msg_sh', 'ses_shared', 1700400000000, 1700400000000, '{"role":"assistant"}');
INSERT INTO part VALUES ('prt_sh', 'msg_sh', 'ses_shared', 1700400000000, 1700400000000, '{"type":"text","text":"shared-narwhal-needle"}');
SQL

_make_db "${SHARED_DB_DIR}/opencode-archive.db"
_add_message_tables "${SHARED_DB_DIR}/opencode-archive.db"
sqlite3 "${SHARED_DB_DIR}/opencode-archive.db" <<'SQL'
INSERT INTO session VALUES ('ses_shared_arch', '/repo/shared', 'Shared archived session', 'proj', '', 50, 60);
INSERT INTO message VALUES ('msg_sha', 'ses_shared_arch', 1700050000000, 1700050000000, '{"role":"user"}');
INSERT INTO part VALUES ('prt_sha', 'msg_sha', 'ses_shared_arch', 1700050000000, 1700050000000, '{"type":"text","text":"shared-archive-narwhal"}');
SQL

LAUNCHER_XDG="${SANDBOX}/home/.aidevops/.agent-workspace/work/opencode-interactive/project-demo"
json=$(HOME="${SANDBOX}/home" XDG_DATA_HOME="$LAUNCHER_XDG" "$HELPER" sessions --text "shared-narwhal-needle" --role any --json 2>&1)
if python3 -c 'import json,sys; d=json.load(sys.stdin); r=d["results"]; srcs=[s["source"] for s in d.get("databases",[])]; assert "shared" in srcs, srcs; assert [x["id"] for x in r] == ["ses_shared"], r; assert r[0]["source"] == "shared"' <<<"$json"; then
	_pass "--text searches shared ~/.local/share/opencode DB under launcher XDG_DATA_HOME (GH#42160)"
else
	_fail "--text missed shared DB under launcher XDG_DATA_HOME: $json"
fi

json=$(HOME="${SANDBOX}/home" XDG_DATA_HOME="$LAUNCHER_XDG" "$HELPER" sessions --text "shared-archive-narwhal" --include-archive --role any --json 2>&1)
if python3 -c 'import json,sys; d=json.load(sys.stdin); r=d["results"]; srcs=[s["source"] for s in d.get("databases",[])]; assert "shared-archive" in srcs, srcs; assert [x["id"] for x in r] == ["ses_shared_arch"], r; assert r[0]["source"] == "shared-archive"' <<<"$json"; then
	_pass "--text --include-archive searches shared opencode-archive.db under launcher XDG_DATA_HOME (GH#42160)"
else
	_fail "--text --include-archive missed shared archive DB: $json"
fi

json=$(HOME="${SANDBOX}/home" XDG_DATA_HOME="${SANDBOX}/home/.local/share" "$HELPER" sessions --text "shared-narwhal-needle" --role any --json 2>&1)
if python3 -c 'import json,sys; d=json.load(sys.stdin); srcs=[s["source"] for s in d.get("databases",[])]; assert "active" in srcs and "shared" not in srcs, srcs; assert [x["id"] for x in d["results"]] == ["ses_shared"]' <<<"$json"; then
	_pass "--text deduplicates shared DB when it is already the active DB (GH#42160)"
else
	_fail "--text duplicated shared DB when active: $json"
fi

# Live WAL database with an open writer: the search must not change it.
WAL_DB="${SANDBOX}/wal/opencode.db"
mkdir -p "${WAL_DB%/*}"
if WAL_DB="$WAL_DB" HELPER="$HELPER" SANDBOX="$SANDBOX" ARCHIVE_DB="$ARCHIVE_DB" python3 - <<'PY'; then
import hashlib, json, os, sqlite3, subprocess, sys
db = os.environ["WAL_DB"]
conn = sqlite3.connect(db)
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("PRAGMA wal_autocheckpoint=0")
conn.executescript("""
CREATE TABLE session (id text PRIMARY KEY, directory text, title text, project_id text, parent_id text, time_created integer, time_updated integer);
CREATE TABLE message (id text PRIMARY KEY, session_id text, time_created integer, time_updated integer, data text);
CREATE TABLE part (id text PRIMARY KEY, message_id text, session_id text, time_created integer, time_updated integer, data text);
INSERT INTO session VALUES ('ses_wal', '/repo/wal', 'wal', '', '', 1, 2);
INSERT INTO message VALUES ('m', 'ses_wal', 1700000000000, 1700000000000, '{"role":"user"}');
INSERT INTO part VALUES ('p', 'm', 'ses_wal', 1700000000000, 1700000000000, '{"type":"text","text":"walrus-needle"}');
""")
conn.commit()
digest = lambda: [hashlib.sha256(open(p, "rb").read()).hexdigest() for p in (db, db + "-wal")]
before = digest()
env = dict(os.environ, HOME=os.environ["SANDBOX"] + "/home", OPENCODE_DB_PATH=db,
           OPENCODE_ARCHIVE_DB=os.environ["ARCHIVE_DB"])
out = subprocess.run([os.environ["HELPER"], "sessions", "--text", "walrus-needle", "--json"],
                     env=env, capture_output=True, text=True, check=False)
after = digest()
conn.close()
data = json.loads(out.stdout)
ok = [r["id"] for r in data["results"]] == ["ses_wal"] and before == after
sys.exit(0 if ok else 1)
PY
	_pass "--text reads a live WAL database without writing to it"
else
	_fail "--text WAL read failed or modified the database"
fi

printf '\nOpenCode session lookup tests: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -ne 0 ]]; then
	exit 1
fi
exit 0
