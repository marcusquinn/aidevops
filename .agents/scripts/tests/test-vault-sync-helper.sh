#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
SYNC_HELPER="$REPO_ROOT/.agents/scripts/vault-sync-helper.sh"
GIT_TRANSPORT_HELPER="$REPO_ROOT/.agents/scripts/vault-git-transport-helper.sh"

tmp_root="$(mktemp -d)"
trap 'rm -rf "$tmp_root"' EXIT

ensure_vault_test_python() {
	local runtime_check="$REPO_ROOT/.agents/scripts/vault-runtime-check.py"
	local requirements="$REPO_ROOT/.agents/configs/vault-requirements.txt"
	local candidate=""
	for candidate in \
		"${AIDEVOPS_VAULT_PYTHON:-}" \
		"${HOME}/.aidevops/.agent-workspace/python-env/vault/bin/python3" \
		"$(command -v python3)"; do
		if [[ -n "$candidate" && -x "$candidate" ]] && "$candidate" "$runtime_check" >/dev/null 2>&1; then
			export AIDEVOPS_VAULT_PYTHON="$candidate"
			export PATH="${candidate%/*}:${PATH}"
			return 0
		fi
	done
	local test_env="$tmp_root/python-env"
	(umask 077 && python3 -m venv --copies "$test_env")
	"$test_env/bin/python3" -m pip install --quiet --disable-pip-version-check --no-input --only-binary=:all: -r "$requirements"
	"$test_env/bin/python3" "$runtime_check" >/dev/null
	export AIDEVOPS_VAULT_PYTHON="$test_env/bin/python3"
	export PATH="${test_env}/bin:${PATH}"
	return 0
}
ensure_vault_test_python

vault_dir="$tmp_root/vault"
transport_repo="$tmp_root/public-transport"
collected_dir="$tmp_root/collected"
record_file="$tmp_root/record.json"
revoked_file="$tmp_root/revoked.json"

mkdir -p "$vault_dir" "$transport_repo"
chmod 700 "$vault_dir"

python3 - "$vault_dir" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

vault_dir = Path(sys.argv[1])
store = {
    "entries": {
        "client/private/path.txt": {
            "aead": "AES-256-GCM",
            "nonce": "opaque-nonce",
            "ciphertext": "opaque-ciphertext-without-client-secret",
        }
    }
}
(vault_dir / "vault-store.json").write_text(json.dumps(store, sort_keys=True) + "\n", encoding="utf-8")
PY

"$SYNC_HELPER" init --vault-dir "$vault_dir" >/dev/null
record_id="$("$SYNC_HELPER" export --vault-dir "$vault_dir" --collection memory --namespace "client/private namespace" --entry "client/private/path.txt" --output "$record_file" --pad-bytes 32)"

if [[ ! "$record_id" =~ ^[0-9a-f]{64}$ ]]; then
	printf '%s\n' "record id is not opaque hex" >&2
	exit 1
fi

if grep -R "client/private" "$record_file" "$transport_repo" >/dev/null 2>&1; then
	printf '%s\n' "export leaked a private path or namespace" >&2
	exit 1
fi

staged_path="$("$GIT_TRANSPORT_HELPER" stage --repo "$transport_repo" --record "$record_file")"
case "$staged_path" in
	.vault/records/[0-9a-f][0-9a-f]/*.json) ;;
	*)
		printf '%s\n' "transport path is not opaque: $staged_path" >&2
		exit 1
		;;
esac

"$GIT_TRANSPORT_HELPER" collect --repo "$transport_repo" --output "$collected_dir" >/dev/null
"$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$collected_dir/$record_id.json" >/dev/null

if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$collected_dir/$record_id.json" >/dev/null 2>"$tmp_root/replay.err"; then
	printf '%s\n' "replay import unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_REPLAY" "$tmp_root/replay.err"; then
	printf '%s\n' "replay failure did not use stable error code" >&2
	exit 1
fi

python3 - "$collected_dir/$record_id.json" "$tmp_root/tampered.json" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

source = Path(sys.argv[1])
target = Path(sys.argv[2])
data = json.loads(source.read_text(encoding="utf-8"))
data["record"]["collection"] = "knowledge"
target.write_text(json.dumps(data, sort_keys=True) + "\n", encoding="utf-8")
PY

rm -f "$vault_dir/sync-manifest.json"
if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$tmp_root/tampered.json" >/dev/null 2>"$tmp_root/tampered.err"; then
	printf '%s\n' "tampered import unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_BAD_SIGNATURE" "$tmp_root/tampered.err"; then
	printf '%s\n' "tampered failure did not use stable error code" >&2
	exit 1
fi

python3 - "$record_file" "$tmp_root/impersonated.json" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

source = Path(sys.argv[1])
target = Path(sys.argv[2])
data = json.loads(source.read_text(encoding="utf-8"))
data["record"]["author_device"] = "0" * 64
target.write_text(json.dumps(data, sort_keys=True) + "\n", encoding="utf-8")
PY

if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$tmp_root/impersonated.json" >/dev/null 2>"$tmp_root/impersonated.err"; then
	printf '%s\n' "impersonated author import unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_BAD_SIGNATURE" "$tmp_root/impersonated.err"; then
	printf '%s\n' "impersonated author failure did not use stable error code" >&2
	exit 1
fi

wrong_key_vault_dir="$tmp_root/wrong-key-vault"
mkdir -p "$wrong_key_vault_dir"
chmod 700 "$wrong_key_vault_dir"
"$SYNC_HELPER" init --vault-dir "$wrong_key_vault_dir" >/dev/null
if "$SYNC_HELPER" import --vault-dir "$wrong_key_vault_dir" --input "$record_file" >/dev/null 2>"$tmp_root/decrypt.err"; then
	printf '%s\n' "wrong-key import unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_DECRYPT_FAILED" "$tmp_root/decrypt.err"; then
	printf '%s\n' "wrong-key decrypt failure did not use stable error code" >&2
	exit 1
fi

python3 - "$record_file" "$revoked_file" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

record = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["record"]
Path(sys.argv[2]).write_text(json.dumps({"revoked_devices": [record["author_device"]]}, sort_keys=True) + "\n", encoding="utf-8")
PY

rm -f "$vault_dir/sync-manifest.json"
if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$record_file" --revoked-devices "$revoked_file" >/dev/null 2>"$tmp_root/revoked.err"; then
	printf '%s\n' "revoked-device import unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_REVOKED_DEVICE" "$tmp_root/revoked.err"; then
	printf '%s\n' "revoked-device failure did not use stable error code" >&2
	exit 1
fi

if "$SYNC_HELPER" rekey >/dev/null 2>"$tmp_root/rekey.err"; then
	printf '%s\n' "non-TTY rekey unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_TTY_REQUIRED\|VAULT_UNINITIALIZED" "$tmp_root/rekey.err"; then
	printf '%s\n' "rekey did not fail closed through Vault helper" >&2
	exit 1
fi

# Phase 4a ML-DSA-65 dual-signature, anti-downgrade, upgrade, and unsupported-algorithm checks
# 1. Stripping pq_signature while keeping valid Ed25519 signature MUST fail closed.
rm -f "$vault_dir/sync-manifest.json"
python3 - "$record_file" "$vault_dir/sync-device.json" "$tmp_root/pq-stripped.json" <<'PY'
import base64
import json
import sys
from pathlib import Path
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def b64d(v):
    return base64.urlsafe_b64decode(v + "=" * (-len(v) % 4))


def b64e(v):
    return base64.urlsafe_b64encode(v).decode().rstrip("=")


def canonical(v):
    return json.dumps(v, sort_keys=True, separators=(",", ":")).encode()


env = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
dev = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
rec = dict(env["record"])
rec.pop("signature_algorithm", None)
rec.pop("author_pq_public_key", None)
ed = Ed25519PrivateKey.from_private_bytes(b64d(dev["signing_private_key"]))
Path(sys.argv[3]).write_text(json.dumps({"record": rec, "signature": b64e(ed.sign(canonical(rec)))}, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$tmp_root/pq-stripped.json" >/dev/null 2>"$tmp_root/pq-strip.err"; then
	printf '%s\n' "classical-only Ed25519 sync record unexpectedly bypassed PQ verification" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_PQ_SIGNATURE_REQUIRED" "$tmp_root/pq-strip.err"; then
	printf '%s\n' "stripped ML-DSA sync signature did not fail with VAULT_SYNC_PQ_SIGNATURE_REQUIRED" >&2
	exit 1
fi

# 2. Corrupted ML-DSA-65 signature with valid Ed25519 MUST fail closed.
python3 - "$record_file" "$tmp_root/pq-bad.json" <<'PY'
import json
import sys
from pathlib import Path

env = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
sig = env["pq_signature"]
env["pq_signature"] = ("A" if sig[0] != "A" else "B") + sig[1:]
Path(sys.argv[2]).write_text(json.dumps(env, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$tmp_root/pq-bad.json" >/dev/null 2>"$tmp_root/pq-bad.err"; then
	printf '%s\n' "corrupted ML-DSA-65 sync signature unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_BAD_PQ_SIGNATURE" "$tmp_root/pq-bad.err"; then
	printf '%s\n' "corrupted ML-DSA sync signature did not fail with VAULT_SYNC_BAD_PQ_SIGNATURE" >&2
	exit 1
fi

# 3. Unsupported signature_algorithm MUST fail closed.
python3 - "$record_file" "$vault_dir/sync-device.json" "$tmp_root/pq-unsup.json" <<'PY'
import base64
import json
import sys
from pathlib import Path
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def b64d(v):
    return base64.urlsafe_b64decode(v + "=" * (-len(v) % 4))


def b64e(v):
    return base64.urlsafe_b64encode(v).decode().rstrip("=")


def canonical(v):
    return json.dumps(v, sort_keys=True, separators=(",", ":")).encode()


env = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
dev = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
rec = dict(env["record"])
rec["signature_algorithm"] = "ed25519+ml-dsa-999"
ed = Ed25519PrivateKey.from_private_bytes(b64d(dev["signing_private_key"]))
Path(sys.argv[3]).write_text(json.dumps({"record": rec, "signature": b64e(ed.sign(canonical(rec)))}, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$SYNC_HELPER" import --vault-dir "$vault_dir" --input "$tmp_root/pq-unsup.json" >/dev/null 2>"$tmp_root/pq-unsup.err"; then
	printf '%s\n' "unsupported sync signature_algorithm unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_UNSUPPORTED_ALGORITHM" "$tmp_root/pq-unsup.err"; then
	printf '%s\n' "unsupported sync algorithm did not fail with VAULT_SYNC_UNSUPPORTED_ALGORITHM" >&2
	exit 1
fi

# 4. Legacy classical sync device imports historically, refuses --require-pq-signatures,
#    then upgrades cleanly via upgrade without changing device_id and ratchets to PQ.
legacy_sync_dir="$tmp_root/legacy-sync"
mkdir -p "$legacy_sync_dir"
chmod 700 "$legacy_sync_dir"
cp "$vault_dir/vault-store.json" "$legacy_sync_dir/vault-store.json"
"$SYNC_HELPER" init --vault-dir "$legacy_sync_dir" >/dev/null
python3 - "$legacy_sync_dir/sync-device.json" <<'PY'
import json
import sys
from pathlib import Path

p = Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d.pop("pq_signing_private_seed", None)
d.pop("pq_signing_public_key", None)
p.write_text(json.dumps(d, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
legacy_rec="$tmp_root/legacy-sync-rec.json"
"$SYNC_HELPER" export --vault-dir "$legacy_sync_dir" --collection memory --namespace "ns" --entry "client/private/path.txt" --output "$legacy_rec" >/dev/null
if "$SYNC_HELPER" import --vault-dir "$legacy_sync_dir" --input "$legacy_rec" --require-pq-signatures >/dev/null 2>"$tmp_root/legacy-req-pq.err"; then
	printf '%s\n' "classical sync record unexpectedly satisfied --require-pq-signatures" >&2
	exit 1
fi
if ! grep -q "VAULT_SYNC_PQ_SIGNATURE_REQUIRED" "$tmp_root/legacy-req-pq.err"; then
	printf '%s\n' "--require-pq-signatures did not fail with VAULT_SYNC_PQ_SIGNATURE_REQUIRED" >&2
	exit 1
fi
"$SYNC_HELPER" import --vault-dir "$legacy_sync_dir" --input "$legacy_rec" >/dev/null
upgrade_sync_out="$("$SYNC_HELPER" upgrade --vault-dir "$legacy_sync_dir")"
if [[ "$upgrade_sync_out" != *'"upgraded": true'* ]]; then
	printf '%s\n' "sync upgrade did not report upgraded true: $upgrade_sync_out" >&2
	exit 1
fi
upgraded_rec="$tmp_root/upgraded-sync-rec.json"
"$SYNC_HELPER" export --vault-dir "$legacy_sync_dir" --collection memory --namespace "ns" --entry "client/private/path.txt" --output "$upgraded_rec" >/dev/null
"$SYNC_HELPER" import --vault-dir "$legacy_sync_dir" --input "$upgraded_rec" --require-pq-signatures >/dev/null

printf '%s\n' "vault sync helper tests passed"
