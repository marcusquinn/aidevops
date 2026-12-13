#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#42718: preview and migrate saved Tabby OpenCode V1 tabs on isolated synthetic snapshots.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIGRATE_PY="${SCRIPTS}/opencode_v2_history_migrate.py"
SWITCH_HELPER="${SCRIPTS}/opencode-runtime-switch-helper.sh"
MARKER_MJS="${SCRIPTS}/../plugins/opencode-aidevops/session-recovery-marker.mjs"

PASS=0
FAIL=0
pass() {
	local message="$1"
	printf '  PASS: %s\n' "$message"
	PASS=$((PASS + 1))
	return 0
}
fail() {
	local message="$1"
	printf '  FAIL: %s\n' "$message" >&2
	FAIL=$((FAIL + 1))
	return 0
}

if command -v shasum >/dev/null 2>&1; then
	SHA256=(shasum -a 256)
else
	SHA256=(sha256sum)
fi
sha256() {
	"${SHA256[@]}" "$@" || return 1
	return 0
}

TMP_DIR="$(mktemp -d)"
SERVER_PID=""
cleanup() {
	if [[ -n "$SERVER_PID" ]]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$TMP_DIR"
	return 0
}
trap cleanup EXIT

export HOME="${TMP_DIR}/home"
export AIDEVOPS_WORK_DIR="${HOME}/.aidevops/.agent-workspace/work"
export AIDEVOPS_OPENCODE_V2_ROOT="${HOME}/.aidevops/runtimes/opencode-v2"
V2_DATA="${AIDEVOPS_OPENCODE_V2_ROOT}/data"
V2_DB="${V2_DATA}/opencode/opencode.db"
V2_SVC="${AIDEVOPS_OPENCODE_V2_ROOT}/state/opencode/service.json"
RECOVERY_ROOT="${AIDEVOPS_WORK_DIR}/opencode-tabby-recovery"
RECOVERY_JSON="${TMP_DIR}/tabs-recovery.json"
FIXTURE_PY="${TMP_DIR}/fixture.py"
SERVER_PY="${TMP_DIR}/server.py"
mkdir -p "${HOME}/.local/share/opencode" "$(dirname "$V2_DB")" "$(dirname "$V2_SVC")" "$RECOVERY_ROOT"
chmod 700 "$RECOVERY_ROOT" "${AIDEVOPS_WORK_DIR}"

cat >"$FIXTURE_PY" <<'PY'
import json, os, sqlite3, sys
from pathlib import Path

home, recovery_json = Path(sys.argv[1]), Path(sys.argv[2])
work = Path(os.environ["AIDEVOPS_WORK_DIR"])
v2_db = Path(sys.argv[3])
root = work / "opencode-tabby-recovery"
v1_dir = home / ".local" / "share" / "opencode"
projects = {n: home / "proj" / n for n in "abcdef"}
for p in projects.values():
    p.mkdir(parents=True)
v2_root = Path(os.environ["AIDEVOPS_OPENCODE_V2_ROOT"])
for path, value in (
    (v2_root / "config/opencode/opencode.json", {"model": "anthropic/test-model"}),
    (v2_root / "auth/oauth-pool.json", {"providers": {"anthropic": {"accounts": [{"email": "synthetic@example.com", "enabled": True}]}}}),
):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value))

SCHEMA = """
CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT,
 time_created INTEGER, time_updated INTEGER, agent TEXT, model TEXT, cost REAL, tokens_input INTEGER,
 tokens_output INTEGER, tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, metadata TEXT);
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
"""

def add_session(conn, sid, directory, title, created):
    conn.execute("INSERT INTO session VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                 (sid, "p1", None, str(directory), title, created, created + 900, "build", None, 0.0, 1, 1, 0, 0, 0, "{}"))
    conn.execute("INSERT INTO message VALUES (?,?,?,?,?)",
                 (f"msg_u_{sid}", sid, created + 1, created + 1, json.dumps({"role": "user", "time": {"created": created + 1}})))
    conn.execute("INSERT INTO part VALUES (?,?,?,?,?,?)",
                 (f"prt_u_{sid}", f"msg_u_{sid}", sid, created + 1, created + 1, json.dumps({"type": "text", "text": f"question for {sid}"})))
    conn.execute("INSERT INTO message VALUES (?,?,?,?,?)",
                 (f"msg_a_{sid}", sid, created + 2, created + 400,
                  json.dumps({"role": "assistant", "agent": "build", "modelID": "m", "providerID": "p", "finish": "stop", "time": {"created": created + 2}})))
    conn.execute("INSERT INTO part VALUES (?,?,?,?,?,?)",
                 (f"prt_a_{sid}", f"msg_a_{sid}", sid, created + 3, created + 3, json.dumps({"type": "text", "text": f"answer for {sid}"})))

with sqlite3.connect(v1_dir / "opencode.db") as c:
    c.executescript(SCHEMA)
    add_session(c, "ses_exact0000001", projects["a"], "Exact marker session", 1700000001000)
    add_session(c, "ses_suffix00AAAA1234BB", projects["b"], "Suffix session", 1700000002000)
    add_session(c, "ses_title0000003", projects["c"], "Refactor the widget pipeline", 1700000003000)
    add_session(c, "ses_titleother003", projects["c"], "Refactor the widget pipeline", 1700000003500)
    add_session(c, "ses_defect000006", projects["f"], "Defect session", 1700000006000)
with sqlite3.connect(v1_dir / "opencode-archive-2026-01.db") as c:
    c.executescript(SCHEMA)
    add_session(c, "ses_arch0000004", projects["d"], "Old archived thing", 1600000004000)

with sqlite3.connect(v2_db) as c:
    c.executescript("""
    CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER);
    CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
    """)
    # Pre-existing V2 import made before the assistant-completion fix: no time.completed.
    sid = "ses_defect000006"
    c.execute("INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?)", (sid, "p1", None, str(projects["f"]), "Defect session", 1700000006000, 1700000006900))
    c.execute("INSERT INTO session_message VALUES (?,?,?,?,?)",
              (f"msg_u_{sid}", sid, "user", 1700000006001, json.dumps({"id": f"msg_u_{sid}", "type": "user", "text": f"question for {sid}", "time": {"created": 1700000006001}})))
    c.execute("INSERT INTO session_message VALUES (?,?,?,?,?)",
              (f"msg_a_{sid}", sid, "assistant", 1700000006002,
               json.dumps({"id": f"msg_a_{sid}", "type": "assistant", "time": {"created": 1700000006002}, "content": [{"type": "text", "text": f"answer for {sid}"}]})))

def marker(sid, directory):
    d = root / sid
    d.mkdir(mode=0o700)
    f = d / "recovery.json"
    f.write_text(json.dumps({"schema_version": 1, "session_id": sid, "directory": str(directory),
                             "data_dir": str(home), "owner_pid": 1, "owner_start": "x"}) + "\n")
    f.chmod(0o600)
    return d

m_exact = marker("ses_exact0000001", projects["a"])
m_stale = marker("ses_gone00000005", projects["e"])
m_defect = marker("ses_defect000006", projects["f"])

def tab(name, cwd, title, args="exec aidevops opencode --tabby-shell", extra=None):
    token = {"type": "app:local-tab", "cwd": str(cwd), "tabTitle": title,
             "profile": {"name": name, "color": "#123456", "options": {"command": "/bin/zsh", "args": ["-l", "-c", args], "cwd": str(cwd), "env": {"SECRET_TOKEN": "do-not-print"}}}}
    token.update(extra or {})
    return token

tokens = [
    tab("Exact", m_exact, "OC | whatever"),
    tab("ExactDup", m_exact, "OC | whatever again"),
    tab("Suffix", projects["b"], "OC | b work AAAA1234BB"),
    {"type": "app:split-tab", "recoveryState": {"type": "split", "orientation": "h", "children": [
        tab("SplitTitle", projects["c"], "OC | Refactor the widget pip\u2026"),
        tab("Plain", projects["a"], "zsh", args="exec zsh -l")]}},
    tab("Archive", projects["d"], "OC | d work ARCH0000004".replace("ARCH", "arch")),
    tab("DirOnly", projects["a"], "OC | totally unrelated words"),
    tab("Stale", m_stale, "OC | gone"),
    tab("AlreadyV2", projects["b"], "OC | v2", args="exec aidevops opencode2 --tabby-shell"),
    tab("Defect", m_defect, "OC | defect"),
]
recovery_json.with_name("ambiguous.json").write_text(json.dumps(tokens))
tokens[-2] = tab("AlreadyV2", projects["e"], "OC | v2", args="exec aidevops opencode2 --tabby-shell")
tokens.extend([
    tab("Busy", projects["e"], "OC | no matching busy session", extra={"savedState": {"busy": True, "pid": os.getpid()}}),
    tab("Suspended", projects["e"], "OC | no matching suspended session", extra={"suspended": True, "lazy": True}),
])
recovery_json.write_text(json.dumps(tokens))
PY

cat >"$SERVER_PY" <<'PY'
import base64, http.server, json, sqlite3, sys
from pathlib import Path

port_file, v2_db = Path(sys.argv[1]), sys.argv[2]
auth = "Basic " + base64.b64encode(b"opencode:pw-42718").decode()

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_POST(self):
        if self.headers.get("Authorization") != auth:
            self.send_response(401); self.end_headers(); return
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        info = body["info"]
        with sqlite3.connect(v2_db) as conn:
            if conn.execute("SELECT 1 FROM session_v2 WHERE id=?", (info["id"],)).fetchone():
                self.send_response(409); self.end_headers(); return
            conn.execute("INSERT INTO session_v2 VALUES (?,?,?,?,?,?,?)",
                         (info["id"], info["projectID"], info.get("parentID"), info["location"]["directory"], info.get("title", ""), info["time"]["created"], info["time"]["updated"]))
            for m in body["messages"]:
                conn.execute("INSERT INTO session_message VALUES (?,?,?,?,?)", (m["id"], info["id"], m["type"], m["time"]["created"], json.dumps(m)))
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(b"{}")

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
port_file.write_text(str(srv.server_address[1]))
srv.serve_forever()
PY

python3 "$FIXTURE_PY" "$HOME" "$RECOVERY_JSON" "$V2_DB"
python3 "$SERVER_PY" "${TMP_DIR}/port" "$V2_DB" &
SERVER_PID=$!
for _ in $(seq 1 30); do
	[[ -s "${TMP_DIR}/port" ]] && break
	sleep 0.1
done
python3 - "$V2_SVC" "$(cat "${TMP_DIR}/port")" "$SERVER_PID" <<'PY'
import json, os, sys
path, port, pid = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(path, "w") as fh:
    json.dump({"url": f"http://127.0.0.1:{port}", "password": "pw-42718", "pid": pid, "version": "2.4.6"}, fh)
os.chmod(path, 0o600)
PY

mig() {
	python3 "$MIGRATE_PY" "$@"
	return $?
}
ref_of() { # ref_of <profile-name> from preview output
	local profile="$1" line=""
	while IFS= read -r line; do
		if [[ "$line" =~ ^\ \ (t[0-9]+-[0-9a-f]{6})\ \ ${profile}\  ]]; then
			printf '%s\n' "${BASH_REMATCH[1]}"
			return 0
		fi
	done <<<"$PREVIEW"
	return 0
}

printf 'Test 1: preview is read-only, classifies kinds and hides tab data\n'
rec_hash=$(sha256 "$RECOVERY_JSON" | awk '{print $1}')
v2_hash=$(sha256 "$V2_DB" | awk '{print $1}')
PREVIEW=$(mig tabby preview --recovery-json "$RECOVERY_JSON" 2>&1)
if grep -q 'already-v2=1' <<<"$PREVIEW" && grep -q 'exact=3' <<<"$PREVIEW" && grep -q 'suffix=1' <<<"$PREVIEW" &&
	grep -q 'title=1' <<<"$PREVIEW" && grep -q 'archive=1' <<<"$PREVIEW" && grep -q 'stale-marker=1' <<<"$PREVIEW" &&
	grep -q 'none=3' <<<"$PREVIEW" && grep -q 'unrelated=1' <<<"$PREVIEW"; then
	pass "preview classifies exact/suffix/title/archive/stale/none/unrelated/already-v2"
else
	fail "preview classification unexpected: $PREVIEW"
fi
if ! grep -qE 'do-not-print|widget|whatever' <<<"$PREVIEW"; then
	pass "preview omits env, titles and other tab data"
else
	fail "preview leaked tab data: $PREVIEW"
fi
if grep -q 'duplicate of' <<<"$PREVIEW" && [[ "$rec_hash" == "$(sha256 "$RECOVERY_JSON" | awk '{print $1}')" && "$v2_hash" == "$(sha256 "$V2_DB" | awk '{print $1}')" ]]; then
	pass "duplicate tabs flagged; recovery data and V2 database unchanged"
else
	fail "duplicate flag missing or data modified"
fi

printf 'Test 2: explicit selection rules\n'
TITLE_REF=$(ref_of SplitTitle)
ARCH_REF=$(ref_of Archive)
DIR_REF=$(ref_of DirOnly)
ambiguous=$(mig tabby apply --recovery-json "${TMP_DIR}/ambiguous.json" --select "$(ref_of Suffix)" 2>&1 || true)
if grep -q 'ambiguous OpenCode launch directory' <<<"$ambiguous"; then
	pass "an unselected V2 tab sharing the launch directory prevents a claim"
else
	fail "shared launch directory not rejected: $ambiguous"
fi
if mig tabby apply --recovery-json "$RECOVERY_JSON" >/dev/null 2>&1; then
	fail "apply without a selection succeeded"
else
	pass "apply without a selection is refused"
fi
sel_err=$(mig tabby apply --recovery-json "$RECOVERY_JSON" --select "$TITLE_REF" --select "$ARCH_REF" 2>&1 || true)
if grep -q 'needs explicit REF=SESSION_ID' <<<"$sel_err" && ! grep -q 'Redirected' <<<"$sel_err"; then
	pass "title-only and archive matches require REF=SESSION_ID"
else
	fail "title/archive selection not enforced: $sel_err"
fi
if [[ -n "$DIR_REF" ]]; then
	fail "directory-only tab produced a candidate"
elif ! mig tabby apply --recovery-json "$RECOVERY_JSON" --select "t99-000000=ses_exact0000001" >/dev/null 2>&1; then
	pass "directory alone never matches a session; unknown refs rejected"
fi
[[ ! -e "${RECOVERY_ROOT}/v2-migration" ]] && pass "rejected selections wrote nothing" || fail "rejected selections wrote state"

printf 'Test 3: parity failure blocks redirect (pre-fix incomplete assistant message)\n'
EXACT_BEFORE=$(sha256 "${RECOVERY_ROOT}/ses_exact0000001/recovery.json" | awk '{print $1}')
DEFECT_REF=$(ref_of Defect)
fail_out=$(mig tabby apply --recovery-json "$RECOVERY_JSON" --select "$DEFECT_REF" 2>&1 || true)
if grep -q 'Parity check failed for ses_defect000006: assistant-incomplete' <<<"$fail_out" &&
	[[ ! -e "${RECOVERY_ROOT}/v2-migration" ]] && grep -q '"schema_version": 1\|"schema_version":1' "${RECOVERY_ROOT}/ses_defect000006/recovery.json"; then
	pass "incomplete V2 transcript fails closed before any tab is redirected"
else
	fail "parity failure not enforced: $fail_out"
fi

printf 'Test 4: apply selected tabs\n'
EXACT_REF=$(ref_of Exact)
SUFFIX_REF=$(ref_of Suffix)
SELECTIONS=(--select "$EXACT_REF" --select "$SUFFIX_REF" --select "${TITLE_REF}=ses_title0000003" --select "${ARCH_REF}=ses_arch0000004")
dry_out=$(mig tabby apply --recovery-json "$RECOVERY_JSON" --select-confident --dry-run 2>&1 || true)
if grep -q 'Dry run: nothing written' <<<"$dry_out"; then
	pass "--select-confident --dry-run shows the plan and writes nothing"
else
	fail "dry run did not report"
fi
apply_out=$(mig tabby apply --recovery-json "$RECOVERY_JSON" "${SELECTIONS[@]}" 2>&1 || true)
if grep -q 'Redirected 4 tab(s) to V2 after full transcript parity' <<<"$apply_out" && grep -q 'V2 SQLite backup written' <<<"$apply_out"; then
	pass "4 tabs (exact, suffix, title, archive) imported, verified and redirected with V2 backup"
else
	fail "apply output unexpected: $apply_out"
fi
if python3 - "$RECOVERY_ROOT" "$V2_DB" <<'PY'; then
import json, os, sqlite3, stat, sys
from pathlib import Path
root, v2 = Path(sys.argv[1]), sys.argv[2]
for sid in ("ses_exact0000001", "ses_suffix00AAAA1234BB", "ses_title0000003", "ses_arch0000004"):
    m = json.loads((root / sid / "recovery.json").read_text())
    assert m["schema_version"] == 2 and m["runtime"] == "v2" and m["session_id"] == sid, m
    assert stat.S_IMODE(os.stat(root / sid / "recovery.json").st_mode) == 0o600
claims = sorted((root / "launch-claims").glob("*.claim"))
assert len(claims) == 3, claims
assert all("runtime=v2" in c.read_text() for c in claims)
receipts = list((root / "v2-migration" / "receipts").glob("*.json"))
assert len(receipts) == 1 and stat.S_IMODE(os.stat(receipts[0]).st_mode) == 0o600
text = receipts[0].read_text()
assert "do-not-print" not in text and "widget" not in text
backups = list((root / "v2-migration" / "backups").glob("*/ses_exact0000001.recovery.json"))
assert len(backups) == 1
with sqlite3.connect(v2) as c:
    rows = c.execute("SELECT data FROM session_message WHERE session_id='ses_title0000003' AND type='assistant'").fetchall()
    assert rows and "completed" in json.loads(rows[0][0])["time"]
PY
	pass "V2 markers, 3 one-shot claims, 0600 receipt without tab data, V1 marker backup, assistant completion present"
else
	fail "post-apply state assertions failed"
fi
if command -v node >/dev/null 2>&1; then
	resolved_ok=1
	for sid in ses_exact0000001 ses_suffix00AAAA1234BB ses_title0000003 ses_arch0000004; do
		line=$(node "$MARKER_MJS" resolve --cwd "${RECOVERY_ROOT}/${sid}" --work-dir "$AIDEVOPS_WORK_DIR" --runtime v2 --data-dir "$V2_DATA" 2>&1 || true)
		[[ "$line" == *"	${sid}" ]] || resolved_ok=0
	done
	[[ "$resolved_ok" -eq 1 ]] && pass "launcher resolver yields the exact V2 resume ID for every redirected tab" || fail "V2 resolver did not return exact IDs"
else
	pass "node unavailable: resolver dry run skipped"
fi

if python3 - "$SCRIPTS" "$RECOVERY_JSON" <<'PY'; then
import json, os, subprocess, sys
from pathlib import Path
scripts, snapshot = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(scripts / "lib"))
from tabby_recovery_tabs import extract_tabs
from tabby_opencode_recovery import classify_tab
before = snapshot.read_bytes()
tokens = json.loads(before)
leaves = extract_tabs(tokens)
for name in ("Busy", "Suspended"):
    tab = next(t for t in leaves if t.profile == name)
    assert classify_tab(tab, [], Path(os.environ["AIDEVOPS_WORK_DIR"]))["kind"] == "none"
assert tokens[-2]["savedState"]["busy"] and tokens[-1]["suspended"] and tokens[-1]["lazy"]
stub = snapshot.parent / "bin"
stub.mkdir()
for binary, version in (("opencode", "1.19.6"), ("opencode2", "2.4.6")):
    p = stub / binary
    p.write_text("#!/bin/sh\nprintf '%s\\n' '" + version + "'\n")
    p.chmod(0o700)
env = dict(os.environ, PATH=str(stub) + os.pathsep + os.environ["PATH"],
           OPENCODE_BIN=str(stub / "opencode"), OPENCODE_V2_BIN=str(stub / "opencode2"))
env.pop("AIDEVOPS_OPENCODE_PROFILE", None)
root = Path(os.environ["AIDEVOPS_WORK_DIR"]) / "opencode-tabby-recovery"
for sid in ("ses_exact0000001", "ses_suffix00AAAA1234BB", "ses_title0000003", "ses_arch0000004"):
    out = subprocess.check_output(["bash", str(scripts / "opencode-launcher-helper.sh"),
                                   "--tabby-shell", "--dry-run"], cwd=root / sid, env=env, text=True)
    assert "opencode2" in out and "--session" in out and sid in out, out
assert snapshot.read_bytes() == before
PY
	pass "busy/suspended tabs remain unmatched and unchanged; actual launcher dry runs use exact V2 resume IDs"
else
	fail "busy/suspended or exact launcher dry-run assertions failed"
fi

printf 'Test 5: idempotence and status\n'
markers_before=$(sha256 "${RECOVERY_ROOT}"/ses_*/recovery.json | sha256 | awk '{print $1}')
again=$(mig tabby apply --recovery-json "$RECOVERY_JSON" "${SELECTIONS[@]}" 2>&1 || true)
markers_after=$(sha256 "${RECOVERY_ROOT}"/ses_*/recovery.json | sha256 | awk '{print $1}')
receipt_count=$(find "${RECOVERY_ROOT}/v2-migration/receipts" -name '*.json' | wc -l | tr -d ' ')
if grep -q 'Idempotent no-op' <<<"$again" && [[ "$markers_before" == "$markers_after" && "$receipt_count" -eq 1 ]]; then
	pass "second apply is a no-op (no new receipt, markers unchanged)"
else
	fail "apply not idempotent: $again"
fi
status_out=$(bash "$SWITCH_HELPER" migrate-tabby-sessions status 2>&1)
if [[ "$(grep -c ': pending' <<<"$status_out")" -eq 3 ]] && grep -q 'marker-redirected' <<<"$status_out"; then
	pass "status (via runtime-switch helper) reports 3 pending claims"
else
	fail "status output unexpected: $status_out"
fi
rm -f "${RECOVERY_ROOT}"/launch-claims/*ses_title0000003.claim
status2=$(bash "$SWITCH_HELPER" migrate-tabby-sessions status 2>&1)
if grep -q 'ses_title0000003 title: consumed' <<<"$status2"; then
	pass "a claim taken by a launch is reported consumed"
else
	fail "consumed claim not reported"
fi

printf 'Test 6: rollback restores V1 markers and removes claims\n'
python3 - "$RECOVERY_ROOT" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]) / "ses_exact0000001" / "recovery.json"
data = json.loads(p.read_text())
data.update(owner_pid=123456, owner_start="normal V2 launch")
p.write_text(json.dumps(data))
PY
touch "${RECOVERY_ROOT}/ses_suffix00AAAA1234BB/.interrupted.tmp"
rb_out=$(bash "$SWITCH_HELPER" migrate-tabby-sessions rollback 2>&1)
if [[ -f "${RECOVERY_ROOT}/ses_suffix00AAAA1234BB/.interrupted.tmp" && ! -e "${RECOVERY_ROOT}/ses_suffix00AAAA1234BB/recovery.json" ]]; then
	pass "rollback preserves unrelated files while removing the migration marker"
else
	fail "nonempty marker directory mishandled"
fi
if [[ "$(sha256 "${RECOVERY_ROOT}/ses_exact0000001/recovery.json" | awk '{print $1}')" == "$EXACT_BEFORE" ]] &&
	[[ ! -e "${RECOVERY_ROOT}/ses_title0000003" && ! -e "${RECOVERY_ROOT}/ses_arch0000004" ]] &&
	[[ -z "$(find "${RECOVERY_ROOT}/launch-claims" -name '*.claim' 2>/dev/null)" ]] && grep -q 'V1 marker restored' <<<"$rb_out"; then
	pass "rollback restores the original V1 marker byte-for-byte and removes created markers and claims"
else
	fail "rollback state unexpected: $rb_out"
fi
rb2=$(bash "$SWITCH_HELPER" migrate-tabby-sessions rollback 2>&1)
if grep -q 'No active receipt' <<<"$rb2"; then
	pass "second rollback is a no-op"
else
	fail "second rollback not a no-op"
fi

printf 'Test 7: fail-closed selection and recovery edge cases\n'
if python3 - "$SCRIPTS" "$RECOVERY_JSON" "$V2_DB" <<'PY'; then
import argparse, json, os, sys, time
from pathlib import Path
scripts, snapshot, db = map(Path, sys.argv[1:])
sys.path.insert(0, str(scripts))
sys.path.insert(0, str(scripts / "lib"))
import opencode_v2_tabby_redirect as r
from opencode_v2_tabby_cli import _plan_error
from opencode_v2_tabby_select import Ctx, resolve_selection
from tabby_opencode_recovery import SessionRow, _suffix_match, classify_tab
from tabby_recovery_tabs import TabLeaf
from tabby_recovery_storage import load_recovery
from opencode_v2_tabby_parity import verify_transcript_parity
import sqlite3
args = argparse.Namespace(select_confident=True, select=[], dry_run=False)
item = {"ref": "t1-000000", "kind": "exact", "candidates": [{"id": "ses_archive123456", "archived": True}]}
assert resolve_selection(args, [item]) == ([], [])
args.select = [item["ref"]]
assert resolve_selection(args, [item])[1]
args.select = [item["ref"] + "=ses_archive123456"]
assert len(resolve_selection(args, [item])[0]) == 1
tab = TabLeaf("ref", 1, "profile", "/different", "OC | unrelated ABCDEF123", "opencode", "v1", False)
assert not _suffix_match(tab, [SessionRow("ses_ABCDEF123", "/repo/related", "", False, "db")])
assert classify_tab(tab, [], r.recovery_root())["kind"] == "unsupported-launch"
for launch in ("opencode2", "opencode AIDEVOPS_OPENCODE_PROFILE=v2"):
    direct = tab._replace(cwd=str(r.recovery_root() / "ses_exact0000001"), launch=launch, runtime="v2")
    row = SessionRow("ses_exact0000001", str(snapshot.parent), "Exact", False, "db")
    classified = classify_tab(direct, [row], r.recovery_root())
    assert classified["kind"] == "unsupported-launch"
    assert resolve_selection(argparse.Namespace(select_confident=True, select=[]), [classified]) == ([], [])
unsupported = {"ref": "direct", "kind": "unsupported-launch", "candidates": []}
args.select = ["direct"]
assert resolve_selection(args, [unsupported])[1]
v1 = Path.home() / ".local/share/opencode/opencode.db"
sid = "ses_exact0000001"
assert verify_transcript_parity(v1, db, sid)[0]
with sqlite3.connect(db) as conn:
    mid, raw, created = conn.execute("SELECT id, data, time_created FROM session_message WHERE session_id=? AND type='user'", (sid,)).fetchone()
    data = json.loads(raw)
    data["time"]["created"] += 1
    conn.execute("UPDATE session_message SET data=? WHERE id=?", (json.dumps(data), mid))
assert not verify_transcript_parity(v1, db, sid)[0]
with sqlite3.connect(db) as conn:
    conn.execute("UPDATE session_message SET data=?, time_created=? WHERE id=?", (raw, created + 1, mid))
assert not verify_transcript_parity(v1, db, sid)[0]
with sqlite3.connect(db) as conn:
    conn.execute("UPDATE session_message SET time_created=? WHERE id=?", (created, mid))
assert verify_transcript_parity(v1, db, sid)[0]
try:
    load_recovery("", str(snapshot.parent))
    raise AssertionError("raw storage must be rejected")
except ValueError as exc:
    assert "--recovery-json" in str(exc)
ctx = Ctx([], [], db.with_name("other.db"), Path("service.json"), db.parent.parent)
assert "data home" in _plan_error(args, ctx, [{"directory": str(snapshot.parent), "session_id": "ses_test123456"}], False)
root = r.recovery_root()
sid = "ses_edgecase123456"
entry = {"ref": "edge", "kind": "exact", "session_id": sid, "directory": str(snapshot.parent), "claim_directory": ""}
with r.migration_lock():
    path = r.apply_plan("edge-test", "backup", [entry], db.parent.parent, 1)
    receipt = next(x for x in r.load_receipts() if x["run_id"] == "edge-test")
    marker = root / sid / "recovery.json"
    original = marker.read_bytes()
    marker.write_text("{}")
    r.rollback_receipt(receipt)
    assert receipt["state"] == "applying" and marker.read_text() == "{}"
    marker.write_bytes(original)
    r.rollback_receipt(receipt)
    assert receipt["state"] == "rolled_back" and not marker.exists()
claim = root / "launch-claims" / "expired.claim"
claim.write_text("created=" + str(int(time.time()) - 121))
assert r.entry_status({"claim_file": str(claim)}) == "expired"
claim.unlink()
# A journal prepared before the first mutation must also be reversible.
receipt = {"run_id": "prepared-test", "state": "applying", "entries": [{
    **entry, "progress": "prepared", "marker_action": "created", "marker_sha256": "unused", "claim_file": ""}]}
r.rollback_receipt(receipt)
assert receipt["state"] == "rolled_back"
PY
	pass "archive consent, project identity, raw-storage refusal, runtime path binding, expiry and retryable rollback"
else
	fail "fail-closed edge-case assertions failed"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
