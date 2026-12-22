#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for GH#43390:
#   - Phase 1: HF revision pinning, streaming SHA-256 verification, and
#     model_inventory (revision, sha256) SQLite migration & persistence.
#   - Phase 2: read-only byte-capped static checker (model-artifact-check.py)
#     for GGUF chat templates, safetensors headers, pickle magic, and HF repo
#     auto_map / Python siblings.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."
CHECKER="${SCRIPTS_DIR}/model-artifact-check.py"
HELPER="${SCRIPTS_DIR}/local-model-helper.sh"

PASS=0
FAIL=0
SERVER_PID=""

SANDBOX="$(mktemp -d)"
cleanup() {
	if [[ -n "$SERVER_PID" ]]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$SANDBOX"
	return 0
}
trap cleanup EXIT

assert_eq() {
	local desc="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf '  PASS: %s\n' "$desc"
		PASS=$((PASS + 1))
	else
		printf '  FAIL: %s (expected=%s actual=%s)\n' "$desc" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

# Build synthetic binary fixtures offline using stdlib Python.
FIXTURES="${SANDBOX}/fixtures"
mkdir -p "$FIXTURES"
python3 - "$FIXTURES" <<'PY'
import hashlib
import json
import struct
import sys
import zipfile
from pathlib import Path

root = Path(sys.argv[1])


def make_gguf(path: Path, chat_template: str) -> str:
    def enc_str(s: str) -> bytes:
        raw = s.encode("utf-8")
        return struct.pack("<Q", len(raw)) + raw

    buf = bytearray()
    buf += b"GGUF"
    buf += struct.pack("<I", 3)  # version 3
    buf += struct.pack("<QQ", 0, 2)  # 0 tensors, 2 kv pairs
    # KV 1: general.architecture = "llama"
    buf += enc_str("general.architecture") + struct.pack("<I", 8) + enc_str("llama")
    # KV 2: tokenizer.chat_template
    buf += enc_str("tokenizer.chat_template") + struct.pack("<I", 8) + enc_str(chat_template)
    buf += b"\x00" * 64
    path.write_bytes(bytes(buf))
    return hashlib.sha256(bytes(buf)).hexdigest()


benign_sha = make_gguf(
    root / "benign-q4_k_m.gguf",
    "{% for m in messages %}{{ m['role'] }}: {{ m['content'] }}\n{% endfor %}",
)
evil_sha = make_gguf(
    root / "evil-q4_k_m.gguf",
    "{{ ''.__class__.__mro__[1].__subclasses__() }}",
)
# Truncated GGUF (declares 5 KVs but EOFs immediately)
(root / "truncated.gguf").write_bytes(b"GGUF" + struct.pack("<IQQ", 3, 0, 5))

# Valid safetensors
st_header = json.dumps({"__metadata__": {"format": "pt"}, "w": {"dtype": "F16", "shape": [2], "data_offsets": [0, 4]}}).encode("utf-8")
(root / "benign.safetensors").write_bytes(struct.pack("<Q", len(st_header)) + st_header + b"\x00\x00\x00\x00")

# Oversized safetensors header (> 2048 byte test cap)
big_hdr = json.dumps({"__metadata__": {"pad": "A" * 4096}}).encode("utf-8")
(root / "oversized.safetensors").write_bytes(struct.pack("<Q", len(big_hdr)) + big_hdr + b"\x00" * 8)

# Raw pickle magic (.bin)
(root / "weights.bin").write_bytes(b"\x80\x04\x95\x05\x00\x00\x00\x00\x00\x00\x00\x8c\x01a.")

# PyTorch ZIP containing archive/data.pkl (.pt)
with zipfile.ZipFile(root / "model.pt", "w") as zf:
    zf.writestr("archive/data.pkl", b"\x80\x02}")

# HF config.json with auto_map + repo metadata with Python file
(root / "config-automap.json").write_text(json.dumps({"auto_map": {"AutoModel": "modeling_custom.CustomModel"}}), encoding="utf-8")
(root / "repo-with-py.json").write_text(json.dumps({"sha": "a" * 40, "siblings": [{"rfilename": "modeling_custom.py"}]}), encoding="utf-8")

(root / "benign.sha256").write_text(benign_sha + "\n", encoding="utf-8")
(root / "evil.sha256").write_text(evil_sha + "\n", encoding="utf-8")
PY

BENIGN_SHA="$(tr -d '[:space:]' <"${FIXTURES}/benign.sha256")"
EVIL_SHA="$(tr -d '[:space:]' <"${FIXTURES}/evil.sha256")"

printf 'Test 1: model-artifact-check.py static format and security coverage\n'
rc=0
out="$(python3 "$CHECKER" --json --expected-sha256 "$BENIGN_SHA" "${FIXTURES}/benign-q4_k_m.gguf")" || rc=$?
assert_eq "benign GGUF with matching SHA-256 exits 0" "0" "$rc"
assert_eq "benign GGUF decision is clean" "clean" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json --require-sha256 "${FIXTURES}/benign-q4_k_m.gguf")" || rc=$?
assert_eq "missing expected SHA-256 with --require-sha256 exits 3" "3" "$rc"
assert_eq "missing expected SHA-256 decision is insufficient (never clean)" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json --expected-sha256 "0000000000000000000000000000000000000000000000000000000000000000" "${FIXTURES}/benign-q4_k_m.gguf")" || rc=$?
assert_eq "corrupted/mismatched SHA-256 exits 2" "2" "$rc"
assert_eq "corrupted/mismatched SHA-256 decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json --expected-sha256 "$EVIL_SHA" "${FIXTURES}/evil-q4_k_m.gguf")" || rc=$?
assert_eq "malicious GGUF chat_template exits 2" "2" "$rc"
assert_eq "malicious GGUF chat_template decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"
assert_eq "malicious GGUF records gguf_suspicious_chat_template" "gguf_suspicious_chat_template" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/truncated.gguf")" || rc=$?
assert_eq "truncated GGUF exits 3" "3" "$rc"
assert_eq "truncated GGUF decision is insufficient" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/benign.safetensors")" || rc=$?
assert_eq "valid safetensors exits 0" "0" "$rc"
assert_eq "valid safetensors decision is clean" "clean" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json --max-header-bytes 2048 "${FIXTURES}/oversized.safetensors")" || rc=$?
assert_eq "oversized safetensors header exceeds byte cap with exit 3" "3" "$rc"
assert_eq "oversized safetensors decision is insufficient" "insufficient" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/weights.bin")" || rc=$?
assert_eq "raw pickle .bin exits 2" "2" "$rc"
assert_eq "raw pickle .bin decision is block" "block" "$(printf '%s' "$out" | jq -r '.decision')"

rc=0
out="$(python3 "$CHECKER" --json "${FIXTURES}/model.pt")" || rc=$?
assert_eq "PyTorch ZIP pickle .pt exits 2" "2" "$rc"
assert_eq "PyTorch ZIP pickle .pt format detected" "pytorch_zip_pickle" "$(printf '%s' "$out" | jq -r '.format')"

rc=0
out="$(python3 "$CHECKER" --json --config-json "${FIXTURES}/config-automap.json" "${FIXTURES}/benign-q4_k_m.gguf")" || rc=$?
assert_eq "config.json auto_map exits 2" "2" "$rc"
assert_eq "config.json auto_map finding recorded" "hf_config_auto_map" "$(printf '%s' "$out" | jq -r '.findings[0].id')"

rc=0
out="$(python3 "$CHECKER" --json --repo-metadata "${FIXTURES}/repo-with-py.json" "${FIXTURES}/benign-q4_k_m.gguf")" || rc=$?
assert_eq "repo metadata with .py sibling exits 0 with warn" "0" "$rc"
assert_eq "repo metadata with .py sibling decision is warn" "warn" "$(printf '%s' "$out" | jq -r '.decision')"

printf 'Test 2: local-model-helper.sh download pinning, SHA-256 verification, and SQLite schema migration\n'
PORT_FILE="${SANDBOX}/mock-hf.port"
COMMIT_SHA="11223344556677889900aabbccddeeff00112233"
python3 - "$PORT_FILE" "$COMMIT_SHA" "$BENIGN_SHA" "$EVIL_SHA" <<'PY' &
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port_file, commit_sha, benign_sha, evil_sha = sys.argv[1:5]

RESPONSES = {
    "/api/models/org/good-gguf": {
        "sha": commit_sha,
        "siblings": [{"rfilename": "benign-q4_k_m.gguf"}],
    },
    "/api/models/org/good-gguf?blobs=true": {
        "sha": commit_sha,
        "siblings": [
            {
                "rfilename": "benign-q4_k_m.gguf",
                "lfs": {"sha256": benign_sha, "size": 128},
            }
        ],
    },
    "/api/models/org/badhash-gguf?blobs=true": {
        "sha": commit_sha,
        "siblings": [
            {
                "rfilename": "benign-q4_k_m.gguf",
                "lfs": {"sha256": "f" * 64, "size": 128},
            }
        ],
    },
    "/api/models/org/nodigest-gguf?blobs=true": {
        "sha": commit_sha,
        "siblings": [{"rfilename": "benign-q4_k_m.gguf"}],
    },
    f"/api/models/org/nodigest-gguf/tree/{commit_sha}?recursive=true": [
        {"path": "benign-q4_k_m.gguf"},
    ],
    "/api/models/org/evil-gguf?blobs=true": {
        "sha": commit_sha,
        "siblings": [{"rfilename": "evil-q4_k_m.gguf"}],
    },
    f"/api/models/org/evil-gguf/tree/{commit_sha}?recursive=true": [
        {"path": "evil-q4_k_m.gguf", "lfs": {"oid": evil_sha, "size": 128}},
    ],
}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        payload = RESPONSES.get(self.path)
        if payload is None:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        return


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
SERVER_PID=$!
for _ in $(seq 1 40); do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
MOCK_PORT="$(<"$PORT_FILE")"
MOCK_HF_API="http://127.0.0.1:${MOCK_PORT}/api"

FAKE_HOME="${SANDBOX}/home"
FAKE_BIN="${SANDBOX}/bin"
HF_LOG="${SANDBOX}/hf-calls.log"
mkdir -p "$FAKE_HOME/.aidevops/.agent-workspace/memory" "$FAKE_BIN"

# Seed an older-schema SQLite DB lacking revision/sha256 columns to verify idempotent migration.
DB_PATH="${FAKE_HOME}/.aidevops/.agent-workspace/memory/local-models.db"
sqlite3 "$DB_PATH" <<'SQL'
CREATE TABLE model_inventory (
	model TEXT PRIMARY KEY,
	file_path TEXT NOT NULL DEFAULT '',
	repo_source TEXT DEFAULT '',
	size_bytes INTEGER DEFAULT 0,
	quantization TEXT DEFAULT '',
	first_seen TEXT NOT NULL DEFAULT (datetime('now')),
	last_used TEXT NOT NULL DEFAULT (datetime('now')),
	total_requests INTEGER DEFAULT 0
);
SQL

# Fake `hf` CLI that records argv and copies the matching synthetic fixture.
cat >"${FAKE_BIN}/hf" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${HF_LOG}"
filename="\$3"
local_dir=""
shift 3
while [[ \$# -gt 0 ]]; do
	case "\$1" in
	--local-dir) local_dir="\$2"; shift 2 ;;
	--revision) shift 2 ;;
	*) shift ;;
	esac
done
cp "${FIXTURES}/\${filename}" "\${local_dir}/\${filename}"
exit 0
EOF
chmod +x "${FAKE_BIN}/hf"

# 2a. Happy path: pins --revision, verifies LFS SHA-256, migrates schema, records revision + sha256.
rc=0
HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" AIDEVOPS_HF_API="$MOCK_HF_API" \
	bash "$HELPER" download org/good-gguf --quant Q4_K_M >/dev/null 2>&1 || rc=$?
assert_eq "happy-path download exits 0" "0" "$rc"
assert_eq "hf download passed pinned --revision" "1" "$(grep -c -- "--revision ${COMMIT_SHA}" "$HF_LOG" || true)"
db_row="$(sqlite3 "$DB_PATH" "SELECT revision || '|' || sha256 FROM model_inventory WHERE model='benign-q4_k_m.gguf';")"
assert_eq "SQLite model_inventory stores revision and sha256 after migration" "${COMMIT_SHA}|${BENIGN_SHA}" "$db_row"

# 2b. Corrupted/mismatched SHA-256 fails closed even with --allow-unverified and removes file.
rm -f "${FAKE_HOME}/.aidevops/local-models/models/benign-q4_k_m.gguf"
sqlite3 "$DB_PATH" "DELETE FROM model_inventory;"
rc=0
HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" AIDEVOPS_HF_API="$MOCK_HF_API" \
	bash "$HELPER" download org/badhash-gguf --file benign-q4_k_m.gguf --allow-unverified >/dev/null 2>&1 || rc=$?
assert_eq "SHA-256 mismatch fails closed even with --allow-unverified" "1" "$rc"
assert_eq "SHA-256 mismatch removes unverified file" "0" "$([[ -e "${FAKE_HOME}/.aidevops/local-models/models/benign-q4_k_m.gguf" ]] && echo 1 || echo 0)"
assert_eq "SHA-256 mismatch does not register in model_inventory" "0" "$(sqlite3 "$DB_PATH" "SELECT count(*) FROM model_inventory;")"

# 2c. Missing Hub digest fails closed by default; succeeds with --allow-unverified.
rc=0
HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" AIDEVOPS_HF_API="$MOCK_HF_API" \
	bash "$HELPER" download org/nodigest-gguf --file benign-q4_k_m.gguf >/dev/null 2>&1 || rc=$?
assert_eq "missing Hub digest fails closed by default" "1" "$rc"
assert_eq "missing Hub digest does not register by default" "0" "$(sqlite3 "$DB_PATH" "SELECT count(*) FROM model_inventory;")"

rc=0
HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" AIDEVOPS_HF_API="$MOCK_HF_API" \
	bash "$HELPER" download org/nodigest-gguf --file benign-q4_k_m.gguf --allow-unverified >/dev/null 2>&1 || rc=$?
assert_eq "missing Hub digest succeeds with --allow-unverified" "0" "$rc"
assert_eq "missing Hub digest registers computed sha256 when allowed" "$BENIGN_SHA" "$(sqlite3 "$DB_PATH" "SELECT sha256 FROM model_inventory WHERE model='benign-q4_k_m.gguf';")"

# 2d. Malicious GGUF chat_template blocks download and refuses registration.
rc=0
HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" AIDEVOPS_HF_API="$MOCK_HF_API" \
	bash "$HELPER" download org/evil-gguf --file evil-q4_k_m.gguf >/dev/null 2>&1 || rc=$?
assert_eq "malicious GGUF chat_template blocks download" "1" "$rc"
assert_eq "malicious GGUF file removed on block" "0" "$([[ -e "${FAKE_HOME}/.aidevops/local-models/models/evil-q4_k_m.gguf" ]] && echo 1 || echo 0)"
assert_eq "malicious GGUF not registered in model_inventory" "0" "$(sqlite3 "$DB_PATH" "SELECT count(*) FROM model_inventory WHERE model='evil-q4_k_m.gguf';")"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
