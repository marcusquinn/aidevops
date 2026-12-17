#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for GH#42527: V1 -> V2 session history migration and cross-DB search dedup.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIGRATE_PY="${AGENTS_SCRIPTS_DIR}/opencode_v2_history_migrate.py"
SEARCH_PY="${AGENTS_SCRIPTS_DIR}/session_text_search.py"
SWITCH_HELPER="${AGENTS_SCRIPTS_DIR}/opencode-runtime-switch-helper.sh"

PASS=0
FAIL=0

pass() {
	local msg="$1"
	printf '  PASS: %s\n' "$msg"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local msg="$1"
	printf '  FAIL: %s\n' "$msg" >&2
	FAIL=$((FAIL + 1))
	return 0
}

TMP_DIR="$(mktemp -d)"
SERVER_PID=""
SEL_SERVER_PID=""
cleanup() {
	for pid in "$SERVER_PID" "$SEL_SERVER_PID"; do
		if [[ -n "$pid" ]]; then
			kill "$pid" 2>/dev/null || true
			wait "$pid" 2>/dev/null || true
		fi
	done
	rm -rf "$TMP_DIR"
	return 0
}
trap cleanup EXIT

HOME_DIR="${TMP_DIR}/home"
WORK_DIR="${HOME_DIR}/.aidevops/.agent-workspace/work"
V1_DIR="${HOME_DIR}/.local/share/opencode"
V1_DB="${V1_DIR}/opencode.db"
V1_ARCHIVE="${V1_DIR}/opencode-archive-2026-01.db"
V1_PROJ_DIR="${WORK_DIR}/opencode-interactive/proj-a/opencode"
V1_PROJ_DB="${V1_PROJ_DIR}/opencode.db"
V2_ROOT="${HOME_DIR}/.aidevops/runtimes/opencode-v2"
V2_DB="${V2_ROOT}/data/opencode/opencode.db"
V2_STATE="${V2_ROOT}/data/opencode/aidevops-maintenance/v1-history-migration-state.json"
V2_SVC="${V2_ROOT}/state/opencode/service.json"
mkdir -p "$V1_DIR" "$V1_PROJ_DIR" "$(dirname "$V2_DB")" "$(dirname "$V2_SVC")" "${HOME_DIR}/.local/bin"

# Build fixture V1 default DB, per-project V1 DB, sealed archive DB, and V2 DB
python3 - "$V1_DB" "$V1_PROJ_DB" "$V1_ARCHIVE" "$V2_DB" <<'PY'
import json, sqlite3, sys

v1_db, v1_proj, v1_arc, v2_db = sys.argv[1:5]

V1_SCHEMA = """
CREATE TABLE session (
    id TEXT PRIMARY KEY,
    project_id TEXT,
    parent_id TEXT,
    directory TEXT,
    title TEXT,
    time_created INTEGER,
    time_updated INTEGER,
    agent TEXT,
    model TEXT,
    cost REAL,
    tokens_input INTEGER,
    tokens_output INTEGER,
    tokens_reasoning INTEGER,
    tokens_cache_read INTEGER,
    tokens_cache_write INTEGER,
    metadata TEXT
);
CREATE TABLE message (
    id TEXT PRIMARY KEY,
    session_id TEXT,
    time_created INTEGER,
    time_updated INTEGER,
    data TEXT
);
CREATE TABLE part (
    id TEXT PRIMARY KEY,
    message_id TEXT,
    session_id TEXT,
    time_created INTEGER,
    time_updated INTEGER,
    data TEXT
);
"""

# 1. Default V1 DB: child intentionally has earlier timestamp than parent to verify topological sort
with sqlite3.connect(v1_db) as c:
    c.executescript(V1_SCHEMA)
    c.execute(
        "INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("ses_child_01", "proj_1", "ses_parent_01", "/tmp/work", "Child task", 1700000001000, 1700000002000, "build", '{"id":"claude-opus-4-6","providerID":"anthropic"}', 0.12, 100, 50, 10, 5, 2, "{}"),
    )
    c.execute(
        "INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("ses_parent_01", "proj_1", None, "/tmp/work", "Parent task", 1700000005000, 1700000009000, "build", '{"id":"claude-opus-4-6","providerID":"anthropic"}', 0.25, 200, 80, 20, 10, 4, "{}"),
    )
    c.execute(
        "INSERT INTO message VALUES (?,?,?,?,?)",
        ("msg_u1", "ses_parent_01", 1700000005100, 1700000005100, json.dumps({"role": "user", "time": {"created": 1700000005100}})),
    )
    c.execute(
        "INSERT INTO part VALUES (?,?,?,?,?,?)",
        ("prt_u1", "msg_u1", "ses_parent_01", 1700000005100, 1700000005100, json.dumps({"type": "text", "text": "find xylophone-needle-42527 in repo"})),
    )
    c.execute(
        "INSERT INTO message VALUES (?,?,?,?,?)",
        ("msg_a1", "ses_parent_01", 1700000005200, 1700000005300, json.dumps({"role": "assistant", "agent": "build", "modelID": "claude-opus-4-6", "providerID": "anthropic", "finish": "stop", "time": {"created": 1700000005200, "completed": 1700000005300}})),
    )
    c.execute(
        "INSERT INTO part VALUES (?,?,?,?,?,?)",
        ("prt_r1", "msg_a1", "ses_parent_01", 1700000005210, 1700000005210, json.dumps({"type": "reasoning", "text": "checking files"})),
    )
    c.execute(
        "INSERT INTO part VALUES (?,?,?,?,?,?)",
        ("prt_t1", "msg_a1", "ses_parent_01", 1700000005220, 1700000005220, json.dumps({"type": "tool", "callID": "call_1", "tool": "bash", "state": {"status": "completed", "input": {"cmd": "ls"}, "output": "ok", "time": {"start": 1700000005220}}})),
    )
    c.execute(
        "INSERT INTO part VALUES (?,?,?,?,?,?)",
        ("prt_x1", "msg_a1", "ses_parent_01", 1700000005230, 1700000005230, json.dumps({"type": "text", "text": "Done checking."})),
    )

# 2. Per-project V1 DB
with sqlite3.connect(v1_proj) as c:
    c.executescript(V1_SCHEMA)
    c.execute(
        "INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("ses_proj_01", "proj_a", None, "/tmp/proj-a", "Project A session", 1700000010000, 1700000011000, "build", None, 0.0, 10, 5, 0, 0, 0, None),
    )

# 3. Sealed archive DB (must NOT be imported by default)
with sqlite3.connect(v1_arc) as c:
    c.executescript(V1_SCHEMA)
    c.execute(
        "INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("ses_archived_01", "proj_old", None, "/tmp/old", "Archived session", 1600000000000, 1600000001000, "build", None, 0.0, 0, 0, 0, 0, 0, None),
    )

# 4. Empty isolated V2 DB with session_v2 + session_message tables
with sqlite3.connect(v2_db) as c:
    c.executescript("""
    CREATE TABLE session_v2 (
        id TEXT PRIMARY KEY,
        project_id TEXT,
        parent_id TEXT,
        directory TEXT,
        title TEXT,
        time_created INTEGER,
        time_updated INTEGER
    );
    CREATE TABLE session_message (
        id TEXT PRIMARY KEY,
        session_id TEXT,
        type TEXT,
        time_created INTEGER,
        data TEXT
    );
    """)
PY

# ---------------------------------------------------------------------------
# Test 1: Audit and --dry-run enumerate active DBs and exclude sealed archives
# ---------------------------------------------------------------------------
printf 'Test 1: Audit and --dry-run discovery + archive exclusion\n'
audit_json=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" audit --format json)
if python3 - "$audit_json" <<'PY'; then
import json, sys
data = json.loads(sys.argv[1])
assert data["database_count"] == 2, data
assert data["total_sessions"] == 3, data
assert data["imported_sessions"] == 0, data
assert data["pending_sessions"] == 3, data
assert len(data["sealed_archives"]) == 1, data
PY
	pass "Audit finds 3 active sessions across 2 V1 DBs and keeps 1 sealed archive separate"
else
	fail "Audit JSON unexpected: $audit_json"
fi

v1_hash_before=$(shasum -a 256 "$V1_DB" | awk '{print $1}')
v1_proj_hash_before=$(shasum -a 256 "$V1_PROJ_DB" | awk '{print $1}')
dry_out=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" migrate --dry-run 2>&1)
if grep -q '3 active session(s) across 2 database(s)' <<<"$dry_out" && grep -q 'Dry run: no V1 or V2 databases modified' <<<"$dry_out"; then
	pass "--dry-run reports active counts and sealed archives without modifying DBs"
else
	fail "--dry-run output unexpected: $dry_out"
fi

# ---------------------------------------------------------------------------
# Start mock loopback V2 /api/experimental/session/import server
# ---------------------------------------------------------------------------
ORDER_LOG="${TMP_DIR}/import-order.log"
PORT_FILE="${TMP_DIR}/port.txt"
python3 - "$PORT_FILE" "$ORDER_LOG" "$V2_DB" <<'PY' &
import base64, http.server, json, sqlite3, sys
from pathlib import Path

port_file = Path(sys.argv[1])
order_log = Path(sys.argv[2])
v2_db = sys.argv[3]
expected_auth = "Basic " + base64.b64encode(b"opencode:test-pw-42527").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_POST(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return
        if self.path != "/api/experimental/session/import":
            self.send_response(404)
            self.end_headers()
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        info = body["info"]
        sid = info["id"]
        parent_id = info.get("parentID")
        with sqlite3.connect(v2_db) as conn:
            if conn.execute("SELECT 1 FROM session_v2 WHERE id = ?", (sid,)).fetchone():
                self.send_response(409)
                self.end_headers()
                return
            if parent_id and not conn.execute("SELECT 1 FROM session_v2 WHERE id = ?", (parent_id,)).fetchone():
                self.send_response(404)
                self.end_headers()
                return
            conn.execute(
                "INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?)",
                (sid, info["projectID"], parent_id, info["location"]["directory"], info.get("title", ""), info["time"]["created"], info["time"]["updated"]),
            )
            for msg in body.get("messages", []):
                conn.execute(
                    "INSERT OR REPLACE INTO session_message VALUES (?,?,?,?,?)",
                    (msg["id"], sid, msg["type"], msg["time"]["created"], json.dumps(msg)),
                )
        with order_log.open("a", encoding="utf-8") as fh:
            fh.write(sid + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(info).encode("utf-8"))

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
SERVER_PID=$!

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
PORT="$(cat "$PORT_FILE")"
cat >"$V2_SVC" <<JSON
{
  "url": "http://127.0.0.1:${PORT}",
  "password": "test-pw-42527",
  "pid": ${SERVER_PID},
  "version": "2.4.6"
}
JSON
chmod 600 "$V2_SVC"

# ---------------------------------------------------------------------------
# Test 2: Live migration orders parent before child, backs up V2, keeps V1 untouched
# ---------------------------------------------------------------------------
printf 'Test 2: Live migration with parent-first ordering, V2 backup, and V1 immutability\n'
mig_out=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" migrate 2>&1)
if grep -q 'V2 SQLite backup written:' <<<"$mig_out" && grep -q 'Migrated 3 V1 session(s) into V2' <<<"$mig_out"; then
	pass "Migrated 3 active V1 sessions with V2 SQLite backup"
else
	fail "Live migration output unexpected: $mig_out"
fi

v1_hash_after=$(shasum -a 256 "$V1_DB" | awk '{print $1}')
v1_proj_hash_after=$(shasum -a 256 "$V1_PROJ_DB" | awk '{print $1}')
if [[ "$v1_hash_before" == "$v1_hash_after" && "$v1_proj_hash_before" == "$v1_proj_hash_after" ]]; then
	pass "V1 SQLite databases remain byte-identical after migration"
else
	fail "V1 SQLite database checksum changed during migration"
fi

if python3 - "$ORDER_LOG" "$V2_ROOT" "$V2_STATE" <<'PY'; then
import json, os, sqlite3, stat, sys
from pathlib import Path

order = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
v2_root = Path(sys.argv[2])
state_file = Path(sys.argv[3])

assert order.index("ses_parent_01") < order.index("ses_child_01"), order
assert "ses_proj_01" in order and "ses_archived_01" not in order, order

backups = sorted((v2_root / "data" / "opencode" / "aidevops-maintenance" / "backups").glob("opencode.db.v1-history-backup-*"))
assert len(backups) == 1, backups
assert stat.S_IMODE(os.stat(backups[0]).st_mode) == 0o600
with sqlite3.connect(str(backups[0])) as conn:
    assert conn.execute("PRAGMA quick_check").fetchone()[0].lower() == "ok"

assert stat.S_IMODE(os.stat(state_file).st_mode) == 0o600
state = json.loads(state_file.read_text(encoding="utf-8"))
assert set(state["imported_ids"]) == {"ses_parent_01", "ses_child_01", "ses_proj_01"}, state
PY
	pass "Parent imported before child, archive excluded, 0600 backup/state verified"
else
	fail "Post-migration order, backup, or state assertions failed"
fi

# ---------------------------------------------------------------------------
# Test 3: Idempotent rerun + incremental new V1 session after rollback
# ---------------------------------------------------------------------------
printf 'Test 3: Idempotent rerun and incremental rollback session import\n'
rerun_out=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" migrate 2>&1)
if grep -q '0 active V1 sessions need migration' <<<"$rerun_out"; then
	pass "Second run is an idempotent no-op"
else
	fail "Second run output unexpected: $rerun_out"
fi

python3 - "$V1_DB" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as c:
    c.execute(
        "INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("ses_new_04", "proj_1", None, "/tmp/work", "New rollback session", 1700000020000, 1700000021000, "build", None, 0.0, 1, 1, 0, 0, 0, None),
    )
PY
inc_out=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" migrate 2>&1)
if grep -q 'Migrated 1 V1 session(s) into V2' <<<"$inc_out"; then
	pass "Incremental rerun imports only newly created V1 session"
else
	fail "Incremental rerun unexpected: $inc_out"
fi

# ---------------------------------------------------------------------------
# Test 4: session_text_search.py deduplicates same session_id across V1 + V2 DBs
# ---------------------------------------------------------------------------
printf 'Test 4: Cross-DB search deduplication between V1 and V2\n'
search_json=$(python3 "$SEARCH_PY" --json --db "v1-default=${V1_DB}" --db "opencode-v2=${V2_DB}" --term "xylophone-needle-42527")
if python3 - "$search_json" <<'PY'; then
import json, sys
data = json.loads(sys.argv[1])
results = data["results"]
assert len(results) == 1, results
assert results[0]["id"] == "ses_parent_01", results
assert results[0]["source"] == "opencode-v2", results
PY
	pass "session_text_search.py returns 1 deduplicated hit preferring opencode-v2"
else
	fail "session_text_search.py dedup failed: $search_json"
fi

# ---------------------------------------------------------------------------
# Test 5: opencode-runtime-switch-helper.sh status and migrate-history CLI
# ---------------------------------------------------------------------------
printf 'Test 5: opencode-runtime status and migrate-history CLI\n'
cat >"${HOME_DIR}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "${HOME_DIR}/.local/bin/opencode2"

status_out=$(HOME="$HOME_DIR" AIDEVOPS_WORK_DIR="$WORK_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	OPENCODE_V2_BIN="${HOME_DIR}/.local/bin/opencode2" \
	bash "$SWITCH_HELPER" status 2>&1)
if grep -q 'V1 history:' <<<"$status_out" && grep -q '4 session(s) in 2 V1 DB(s), imported 4' <<<"$status_out"; then
	pass "opencode-runtime status reports V1 history import counts"
else
	fail "opencode-runtime status output unexpected: $status_out"
fi

# ---------------------------------------------------------------------------
# Test 6: assistant completion preserved; transcript verification catches drops
# ---------------------------------------------------------------------------
printf 'Test 6: Assistant completion projection and transcript verification\n'
if PYTHONPATH="${AGENTS_SCRIPTS_DIR}/lib:${AGENTS_SCRIPTS_DIR}" python3 - <<'PY'; then
import json
from opencode_v2_history_schema import build_import_payload
from opencode_v2_history_verify import compare_transcript, expected_transcript

sess = {"id": "ses_x1", "time_created": 10, "time_updated": 99}
u = ({"id": "msg_u", "time_created": 11, "data": json.dumps({"role": "user"})},
     [{"id": "p1", "data": json.dumps({"type": "text", "text": "hi"})}])
done = ({"id": "msg_a", "time_created": 12, "time_updated": 20,
         "data": json.dumps({"role": "assistant", "time": {"created": 12, "completed": 15}})},
        [{"id": "p2", "data": json.dumps({"type": "text", "text": "yo"})}])
cut = ({"id": "msg_b", "time_created": 13, "time_updated": 30,
        "data": json.dumps({"role": "assistant", "time": {"created": 13}})},
       [{"id": "p3", "data": json.dumps({"type": "tool", "callID": "c", "tool": "bash", "state": {"status": "running", "input": {}}})}])
payload = build_import_payload(sess, [u, done, cut])
msgs = {m["id"]: m for m in payload["messages"]}
assert msgs["msg_a"]["time"]["completed"] == 15, msgs["msg_a"]
assert msgs["msg_b"]["time"]["completed"] == 30, msgs["msg_b"]
assert msgs["msg_b"]["content"] == [], "pending tool must not be projected"

exp = expected_transcript(payload)
full = [{"id": m["id"], "type": m["type"], "data": m} for m in payload["messages"]]
assert compare_transcript(exp, full) == ""
users_only = [f for f in full if f["type"] == "user"]
assert compare_transcript(exp, users_only).startswith("message-mismatch"), "dropped assistants undetected"
swapped = [dict(f) for f in full]
swapped[0]["type"] = "assistant"
assert compare_transcript(exp, swapped).startswith("role-mismatch")
for role, field, empty in (("user", "text", ""), ("assistant", "content", [])):
    expected = [{"id": "m", "type": role, field: empty}]
    for data in (None, {}, {field: None}):
        assert compare_transcript(expected, [{"id": "m", "type": role, "data": data}]).startswith("content-mismatch")
    assert compare_transcript(expected, [{"id": "m", "type": role, "data": {field: empty}}]) == ""
PY
	pass "Assistant time.completed preserved; dropped assistant replies detected"
else
	fail "Assistant completion / transcript verification assertions failed"
fi

printf 'Test 7: Prior imports audited and repaired status cleared with no pending sessions\n'
if python3 - "$MIGRATE_PY" "$V1_DB" "$V2_DB" "$V2_STATE" <<'PY'; then
import json, sqlite3, subprocess, sys
from pathlib import Path

script, v1, v2, state_path = sys.argv[1:]
state_file = Path(state_path)
sid = "ses_parent_01"
base = [sys.executable, script, "--source", v1, "--v2-db", v2, "--state-file", state_path]
with sqlite3.connect(v2) as conn:
    original = conn.execute("SELECT * FROM session_message WHERE id = 'msg_a1'").fetchone()
    conn.execute("DELETE FROM session_message WHERE id = 'msg_a1'")
state_before = state_file.read_bytes()
audit = json.loads(subprocess.check_output(base + ["audit", "--format", "json"], text=True))
assert audit["pending_sessions"] == 0, audit
assert sid in audit["partial_sessions"], audit
for fmt in ("text", "summary"):
    assert sid in subprocess.check_output(base + ["audit", "--format", fmt], text=True)
assert sid in subprocess.check_output(base + ["migrate", "--dry-run"], text=True)
assert state_file.read_bytes() == state_before, "read-only inspection changed state"
subprocess.check_call(base + ["migrate"])
assert sid in json.loads(state_file.read_text())["partial_sessions"]
with sqlite3.connect(v2) as conn:
    conn.execute("INSERT INTO session_message VALUES (?,?,?,?,?)", original)
subprocess.check_call(base + ["migrate"])
assert sid not in json.loads(state_file.read_text())["partial_sessions"]

# Unavailable verification must not clear an existing recovery entry.
state = json.loads(state_file.read_text())
state["partial_sessions"][sid] = "previous failure"
state_file.write_text(json.dumps(state))
unavailable = [sys.executable, script, "--source", v1, "--v2-db", v2 + ".missing", "--state-file", state_path]
subprocess.check_call(unavailable + ["migrate"])
assert json.loads(state_file.read_text())["partial_sessions"][sid] == "previous failure"
PY
	pass "Audit/dry-run detect partial imports; successful no-op recheck clears status, unavailable retains it"
else
	fail "Prior-import audit or recovery-state assertions failed"
fi

# ---------------------------------------------------------------------------
# Test 8: GH#43211 selective filters, category dry-run counts, state preservation,
#         and --archive-automated PATCH /api/session/{id}
# ---------------------------------------------------------------------------
printf 'Test 8: Selective history migration filters and --archive-automated (GH#43211)\n'
SEL_DIR="${TMP_DIR}/selective"
SEL_V1="${SEL_DIR}/v1.db"
SEL_V2="${SEL_DIR}/v2.db"
SEL_STATE="${SEL_DIR}/state.json"
SEL_SVC="${SEL_DIR}/service.json"
SEL_LEDGER="${SEL_DIR}/ledger.db"
SEL_PATCH_LOG="${SEL_DIR}/patch.log"
SEL_PORT_FILE="${SEL_DIR}/port.txt"
mkdir -p "$SEL_DIR"

python3 - "$SEL_V1" "$SEL_V2" "$SEL_LEDGER" "$HOME_DIR" <<'PY'
import json, sqlite3, sys
v1_db, v2_db, ledger_db, home_dir = sys.argv[1:5]

with sqlite3.connect(ledger_db) as c:
    c.execute("CREATE TABLE worker_sessions (session_id TEXT PRIMARY KEY)")
    c.execute("INSERT INTO worker_sessions VALUES ('ses_ledger_01')")

with sqlite3.connect(v1_db) as c:
    c.executescript("""
    CREATE TABLE session (
        id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT,
        time_created INTEGER, time_updated INTEGER, agent TEXT, model TEXT, cost REAL,
        tokens_input INTEGER, tokens_output INTEGER, tokens_reasoning INTEGER,
        tokens_cache_read INTEGER, tokens_cache_write INTEGER, metadata TEXT
    );
    CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
    CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
    """)
    rows = [
        ("ses_int_old", "p1", None, f"{home_dir}/Git/app", "Old interactive chat", 1700000000000, 1700000005000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_int_new", "p1", None, f"{home_dir}/Git/app", "Recent interactive chat", 1767225600000, 1767225605000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_int_child", "p1", "ses_int_new", f"{home_dir}/Git/app", "Child interactive", 1767225606000, 1767225607000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_int_skip", "p1", None, f"{home_dir}/Git/app", "Scratchpad: ignore me", 1767225610000, 1767225611000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_eval_01", "p1", None, f"{home_dir}/Git/app", "skill-eval run 42", 1767225620000, 1767225621000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_ws_01", "p1", None, f"{home_dir}/.aidevops/.agent-workspace/work/job1", "Workspace task", 1767225630000, 1767225631000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_tmp_01", "p1", None, "/tmp/scratch-run", "Temp dir run", 1767225640000, 1767225641000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
        ("ses_run_01", "p1", None, f"{home_dir}/Git/app", "opencode run extract", 1767225650000, 1767225651000, "build", None, 0.0, 1, 1, 0, 0, 0, json.dumps({"mode": "run"})),
        ("ses_ledger_01", "p1", None, f"{home_dir}/Git/app", "Worker ledger run", 1767225660000, 1767225661000, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"),
    ]
    c.executemany("INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", rows)

with sqlite3.connect(v2_db) as c:
    c.executescript("""
    CREATE TABLE session_v2 (
        id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT,
        time_created INTEGER, time_updated INTEGER, time_archived INTEGER
    );
    CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
    """)
PY

SEL_SERVER_PID=""
python3 - "$SEL_PORT_FILE" "$SEL_PATCH_LOG" "$SEL_V2" <<'PY' &
import base64, http.server, json, sqlite3, sys
from pathlib import Path
port_file, patch_log, v2_db = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
expected_auth = "Basic " + base64.b64encode(b"opencode:sel-pw").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_POST(self):
        if self.headers.get("Authorization") != expected_auth or self.path != "/api/experimental/session/import":
            self.send_response(404)
            self.end_headers()
            return
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("utf-8"))
        info = body["info"]
        sid = info["id"]
        parent_id = info.get("parentID")
        with sqlite3.connect(v2_db) as conn:
            if conn.execute("SELECT 1 FROM session_v2 WHERE id = ?", (sid,)).fetchone():
                self.send_response(409)
                self.end_headers()
                return
            if parent_id and not conn.execute("SELECT 1 FROM session_v2 WHERE id = ?", (parent_id,)).fetchone():
                self.send_response(404)
                self.end_headers()
                return
            conn.execute(
                "INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?,NULL)",
                (sid, info["projectID"], parent_id, info["location"]["directory"], info.get("title", ""), info["time"]["created"], info["time"]["updated"]),
            )
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"{}")
    def do_PATCH(self):
        if self.headers.get("Authorization") != expected_auth or not self.path.startswith("/api/session/"):
            self.send_response(404)
            self.end_headers()
            return
        sid = self.path.rsplit("/", 1)[-1]
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("utf-8"))
        with patch_log.open("a", encoding="utf-8") as fh:
            fh.write(f"{sid}:{json.dumps(body, sort_keys=True)}\n")
        if body.get("archived") is True:
            with sqlite3.connect(v2_db) as conn:
                conn.execute("UPDATE session_v2 SET time_archived = 1767229999000 WHERE id = ?", (sid,))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"{}")

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
SEL_SERVER_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$SEL_PORT_FILE" ]] && break
	sleep 0.1
done
SEL_PORT="$(cat "$SEL_PORT_FILE")"
printf '{"url":"http://127.0.0.1:%s","password":"sel-pw","pid":%s,"version":"2.4.6"}\n' "$SEL_PORT" "$SEL_SERVER_PID" >"$SEL_SVC"
chmod 600 "$SEL_SVC"

sel_dry=$(HOME="$HOME_DIR" OPENCODE_DB_HEADLESS_LEDGER="$SEL_LEDGER" \
	bash "$SWITCH_HELPER" migrate-history --dry-run --source "$SEL_V1" --v2-db "$SEL_V2" --state-file "$SEL_STATE" \
	--interactive-only --since 2026-01-01 --exclude-title 'Scratchpad:*' 2>&1)
if grep -q 'Categories:' <<<"$sel_dry" && grep -q 'interactive=4' <<<"$sel_dry" && grep -q 'skill-eval=1' <<<"$sel_dry" &&
	grep -q 'agent-workspace=1' <<<"$sel_dry" && grep -q 'scratch-dir=1' <<<"$sel_dry" && grep -q 'headless-run=1' <<<"$sel_dry" &&
	grep -q 'headless-ledger=1' <<<"$sel_dry" && grep -q 'Selection filter: 2 matched, 7 filtered out, 2 pending to import' <<<"$sel_dry"; then
	pass "migrate-history --dry-run reports per-category counts and filter selection via switch helper"
else
	fail "migrate-history selective --dry-run output unexpected: $sel_dry"
fi

HOME="$HOME_DIR" OPENCODE_DB_HEADLESS_LEDGER="$SEL_LEDGER" \
	bash "$SWITCH_HELPER" migrate-history --source "$SEL_V1" --v2-db "$SEL_V2" --state-file "$SEL_STATE" \
	--service-json "$SEL_SVC" --interactive-only --since 2026-01-01 --exclude-title 'Scratchpad:*' >/dev/null
if python3 - "$SEL_V2" "$SEL_STATE" <<'PY'; then
import json, sqlite3, sys
v2_db, state_path = sys.argv[1:3]
with sqlite3.connect(v2_db) as c:
    got = {r[0] for r in c.execute("SELECT id FROM session_v2")}
assert got == {"ses_int_new", "ses_int_child"}, got
state = json.loads(open(state_path, encoding="utf-8").read())
assert set(state["imported_ids"]) == {"ses_int_new", "ses_int_child"}, state
PY
	pass "--interactive-only + --since + --exclude-title imports only matching sessions and excludes filtered IDs from state"
else
	fail "Selective migration imported wrong rows or polluted state file"
fi

# Later explicit --session import succeeds for a previously filtered-out session AND --archive-automated marks it archived.
HOME="$HOME_DIR" OPENCODE_DB_HEADLESS_LEDGER="$SEL_LEDGER" \
	bash "$SWITCH_HELPER" migrate-history --source "$SEL_V1" --v2-db "$SEL_V2" --state-file "$SEL_STATE" \
	--service-json "$SEL_SVC" --session ses_eval_01 --session ses_int_old --archive-automated >/dev/null
if python3 - "$SEL_V2" "$SEL_PATCH_LOG" <<'PY'; then
import sqlite3, sys
v2_db, patch_log = sys.argv[1:3]
with sqlite3.connect(v2_db) as c:
    rows = {r[0]: r[1] for r in c.execute("SELECT id, time_archived FROM session_v2")}
assert "ses_eval_01" in rows and rows["ses_eval_01"] is not None, rows
assert "ses_int_old" in rows and rows["ses_int_old"] is None, rows
patched = open(patch_log, encoding="utf-8").read().splitlines()
assert patched == ['ses_eval_01:{"archived": true}'], patched
PY
	pass "Explicit --session imports previously filtered sessions and --archive-automated archives only automated ones"
else
	fail "Explicit --session / --archive-automated assertions failed"
fi

kill "$SEL_SERVER_PID" 2>/dev/null || true
wait "$SEL_SERVER_PID" 2>/dev/null || true

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
