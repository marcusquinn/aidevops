#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
VAULT_AUDIT_HELPER="$REPO_ROOT/.agents/scripts/vault-audit-helper.sh"
VAULT_HELPER="$REPO_ROOT/.agents/scripts/vault-helper.sh"

tmp_root="$(mktemp -d 2>/dev/null || mktemp -d -t aidevops-vault-audit-test)"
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

vault_dir="$tmp_root/vault-audit"
peer_dir="$tmp_root/peer-audit"
replica_dir="$tmp_root/replica"
mkdir -p "$vault_dir" "$peer_dir" "$replica_dir"

"$VAULT_AUDIT_HELPER" init --vault-dir "$vault_dir" >/dev/null
first_head="$("$VAULT_AUDIT_HELPER" append --vault-dir "$vault_dir" --actor worker --action vault.lock --target-collection audit --result attempt --session-id test-session --reason "lock requested")"
second_head="$("$VAULT_AUDIT_HELPER" append --vault-dir "$vault_dir" --actor worker --action vault.lock --target-collection audit --result success --session-id test-session --reason "lock completed")"

if [[ ! "$first_head" =~ ^[0-9a-f]{64}$ || ! "$second_head" =~ ^[0-9a-f]{64}$ ]]; then
	printf '%s\n' "audit heads are not stable hex hashes" >&2
	exit 1
fi

verify_output="$("$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir")"
case "$verify_output" in
	*"sequence=2"*"head=$second_head"*) ;;
	*)
		printf '%s\n' "verify output did not report expected head" >&2
		exit 1
		;;
esac

missing_log="$tmp_root/missing.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$missing_log" <<'PY'
from pathlib import Path
import sys

source = Path(sys.argv[1])
target = Path(sys.argv[2])
lines = source.read_text(encoding="utf-8").splitlines()
target.write_text(lines[1] + "\n", encoding="utf-8")
PY

if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$missing_log" >/dev/null 2>"$tmp_root/missing.err"; then
	printf '%s\n' "missing sequence unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_SEQUENCE_GAP\|VAULT_AUDIT_CHAIN_BROKEN" "$tmp_root/missing.err"; then
	printf '%s\n' "missing sequence did not use a stable error code" >&2
	exit 1
fi

corrupted_sequence_log="$tmp_root/corrupted-sequence.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$corrupted_sequence_log" <<'PY'
from pathlib import Path
import json
import sys

source = Path(sys.argv[1])
target = Path(sys.argv[2])
records = [json.loads(line) for line in source.read_text(encoding="utf-8").splitlines()]
records[0]["sequence"] = "not-an-integer"
target.write_text("\n".join(json.dumps(record, sort_keys=True) for record in records) + "\n", encoding="utf-8")
PY

if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$corrupted_sequence_log" >/dev/null 2>"$tmp_root/corrupted-sequence.err"; then
	printf '%s\n' "corrupted sequence unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_CORRUPTED" "$tmp_root/corrupted-sequence.err"; then
	printf '%s\n' "corrupted sequence did not use a stable corruption error code" >&2
	exit 1
fi

tampered_log="$tmp_root/tampered.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$tampered_log" <<'PY'
from pathlib import Path
import json
import sys

source = Path(sys.argv[1])
target = Path(sys.argv[2])
records = [json.loads(line) for line in source.read_text(encoding="utf-8").splitlines()]
records[0]["encrypted_event"]["payload"] = records[0]["encrypted_event"]["payload"][::-1]
target.write_text("\n".join(json.dumps(record, sort_keys=True) for record in records) + "\n", encoding="utf-8")
PY

if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$tampered_log" >/dev/null 2>"$tmp_root/tampered.err"; then
	printf '%s\n' "tampered event unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_EVENT_TAMPERED" "$tmp_root/tampered.err"; then
	printf '%s\n' "tampered event did not use a stable error code" >&2
	exit 1
fi

"$VAULT_AUDIT_HELPER" init --vault-dir "$peer_dir" >/dev/null
malicious_head="$($VAULT_AUDIT_HELPER append --vault-dir "$peer_dir" --actor worker --action vault.lock --target-collection audit --result success --session-id test-session --reason "untrusted peer event")"
if [[ ! "$malicious_head" =~ ^[0-9a-f]{64}$ ]]; then
	printf '%s\n' "malicious peer head is not a stable hex hash" >&2
	exit 1
fi
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$peer_dir/audit-events.jsonl" >/dev/null 2>"$tmp_root/untrusted-record.err"; then
	printf '%s\n' "untrusted audit record unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_UNTRUSTED_DEVICE\|VAULT_AUDIT_UNTRUSTED_KEY" "$tmp_root/untrusted-record.err"; then
	printf '%s\n' "untrusted audit record did not use a stable error code" >&2
	exit 1
fi

receipt_file="$tmp_root/receipt.json"
"$VAULT_AUDIT_HELPER" receipt --vault-dir "$peer_dir" --head "$second_head" --sequence 2 --observer-device peer-one --output "$receipt_file" >/dev/null
trusted_peers="$tmp_root/trusted-peers.json"
python3 - "$peer_dir/audit-device.json" "$trusted_peers" <<'PY'
from pathlib import Path
import json
import sys

device = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
Path(sys.argv[2]).write_text(json.dumps({"trusted_observers": {"peer-one": device["audit_signing_public_key"]}}, sort_keys=True) + "\n", encoding="utf-8")
PY

if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --receipt "$receipt_file" >/dev/null 2>"$tmp_root/untrusted-receipt.err"; then
	printf '%s\n' "untrusted receipt unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_TRUSTED_PEER_REQUIRED" "$tmp_root/untrusted-receipt.err"; then
	printf '%s\n' "untrusted receipt did not require a trusted peer key" >&2
	exit 1
fi
"$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --receipt "$receipt_file" --trusted-peer-keys "$trusted_peers" >/dev/null

bad_receipt="$tmp_root/bad-receipt.json"
python3 - "$receipt_file" "$bad_receipt" <<'PY'
from pathlib import Path
import json
import sys

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
data["receipt"]["observed_head"] = "0" * 64
Path(sys.argv[2]).write_text(json.dumps(data, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --receipt "$bad_receipt" --trusted-peer-keys "$trusted_peers" >/dev/null 2>"$tmp_root/bad-receipt.err"; then
	printf '%s\n' "mismatched receipt unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_RECEIPT_MISMATCH" "$tmp_root/bad-receipt.err"; then
	printf '%s\n' "mismatched receipt did not use a stable error code" >&2
	exit 1
fi

anchor_file="$tmp_root/public-anchor.json"
"$VAULT_AUDIT_HELPER" anchor --vault-dir "$vault_dir" --head "$second_head" --sequence 2 --output "$anchor_file" >/dev/null
if grep -E "actor|action|target_collection|reason|encrypted_event|payload|session" "$anchor_file" >/dev/null; then
	printf '%s\n' "public anchor leaked event metadata" >&2
	exit 1
fi
if ! grep -q "$second_head" "$anchor_file"; then
	printf '%s\n' "public anchor does not include the checkpoint head" >&2
	exit 1
fi

"$VAULT_AUDIT_HELPER" replicate --vault-dir "$vault_dir" --output-dir "$replica_dir" >/dev/null
if [[ ! -s "$replica_dir/audit-events.jsonl" ]]; then
	printf '%s\n' "replication did not copy encrypted audit records" >&2
	exit 1
fi

export AIDEVOPS_VAULT_AUDIT_DIR="$tmp_root/wrapped-audit"
"$VAULT_HELPER" audit init >/dev/null
"$VAULT_HELPER" audit append --actor worker --action vault.status --target-collection vault --result success --reason "wrapper command" >/dev/null
"$VAULT_HELPER" audit verify >/dev/null

# Phase 4a ML-DSA-65 dual-signature, migration checkpoint, rollback & no-downgrade tests
"$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --require-pq-signatures >/dev/null

# 1. Stripping pq_signature while keeping valid Ed25519 signature MUST fail closed.
stripped_log="$tmp_root/pq-stripped.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$vault_dir/audit-device.json" "$stripped_log" <<'PY'
import base64
import hashlib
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


records = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
key = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
ed = Ed25519PrivateKey.from_private_bytes(b64d(key["audit_signing_private_key"]))
rec = dict(records[1])
rec.pop("signature_algorithm", None)
rec.pop("audit_pq_public_key", None)
rec.pop("pq_signature", None)
rec.pop("signature", None)
rec.pop("record_hash", None)
rec["record_hash"] = hashlib.sha256(canonical(rec)).hexdigest()
rec["signature"] = b64e(ed.sign(canonical(rec)))
records[1] = rec
Path(sys.argv[3]).write_text("\n".join(json.dumps(r, sort_keys=True) for r in records) + "\n", encoding="utf-8")
PY
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$stripped_log" >/dev/null 2>"$tmp_root/pq-stripped.err"; then
	printf '%s\n' "classical-only Ed25519 record unexpectedly satisfied PQ audit policy" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_PQ_DOWNGRADE" "$tmp_root/pq-stripped.err"; then
	printf '%s\n' "classical-only audit record did not fail with VAULT_AUDIT_PQ_DOWNGRADE" >&2
	exit 1
fi

# 2. Corrupted ML-DSA-65 signature with valid Ed25519 MUST fail closed.
bad_pq_log="$tmp_root/pq-bad.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$bad_pq_log" <<'PY'
import json
import sys
from pathlib import Path

records = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
sig = records[1]["pq_signature"]
records[1]["pq_signature"] = ("A" if sig[0] != "A" else "B") + sig[1:]
Path(sys.argv[2]).write_text("\n".join(json.dumps(r, sort_keys=True) for r in records) + "\n", encoding="utf-8")
PY
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$bad_pq_log" >/dev/null 2>"$tmp_root/pq-bad.err"; then
	printf '%s\n' "corrupted ML-DSA-65 audit signature unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_BAD_PQ_SIGNATURE" "$tmp_root/pq-bad.err"; then
	printf '%s\n' "corrupted ML-DSA audit signature did not fail with VAULT_AUDIT_BAD_PQ_SIGNATURE" >&2
	exit 1
fi

# 3. Unsupported signature_algorithm MUST fail closed.
unsup_log="$tmp_root/pq-unsup.jsonl"
python3 - "$vault_dir/audit-events.jsonl" "$vault_dir/audit-device.json" "$unsup_log" <<'PY'
import base64
import hashlib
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


records = [json.loads(line) for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()]
key = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
ed = Ed25519PrivateKey.from_private_bytes(b64d(key["audit_signing_private_key"]))
rec = dict(records[1])
rec["signature_algorithm"] = "ed25519+ml-dsa-999"
rec.pop("signature", None)
rec.pop("pq_signature", None)
rec.pop("record_hash", None)
rec["record_hash"] = hashlib.sha256(canonical(rec)).hexdigest()
rec["signature"] = b64e(ed.sign(canonical(rec)))
records[1] = rec
Path(sys.argv[3]).write_text("\n".join(json.dumps(r, sort_keys=True) for r in records) + "\n", encoding="utf-8")
PY
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --log "$unsup_log" >/dev/null 2>"$tmp_root/pq-unsup.err"; then
	printf '%s\n' "unsupported audit signature algorithm unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_UNSUPPORTED_ALGORITHM" "$tmp_root/pq-unsup.err"; then
	printf '%s\n' "unsupported audit algorithm did not fail with VAULT_AUDIT_UNSUPPORTED_ALGORITHM" >&2
	exit 1
fi

# 4. Legacy Ed25519-only device upgrade preserves historical pre-checkpoint verification
#    while enforcing ML-DSA-65 from the authenticated migration checkpoint onward
#    and rejecting pre-checkpoint truncation rollback.
legacy_dir="$tmp_root/legacy-audit"
mkdir -p "$legacy_dir"
"$VAULT_AUDIT_HELPER" init --vault-dir "$legacy_dir" >/dev/null
python3 - "$legacy_dir/audit-device.json" <<'PY'
import json
import sys
from pathlib import Path

p = Path(sys.argv[1])
k = json.loads(p.read_text(encoding="utf-8"))
for f in ("audit_pq_signing_private_seed", "audit_pq_signing_public_key", "pq_checkpoint_sequence"):
    k.pop(f, None)
p.write_text(json.dumps(k, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
"$VAULT_AUDIT_HELPER" append --vault-dir "$legacy_dir" --actor worker --action vault.lock --target-collection audit --result attempt --reason "pre-pq historical entry" >/dev/null
upgrade_out="$("$VAULT_AUDIT_HELPER" upgrade --vault-dir "$legacy_dir")"
if [[ "$upgrade_out" != *'"checkpoint_sequence": 2'* || "$upgrade_out" != *'"upgraded": true'* ]]; then
	printf '%s\n' "audit upgrade did not emit authenticated checkpoint at sequence 2: $upgrade_out" >&2
	exit 1
fi
"$VAULT_AUDIT_HELPER" append --vault-dir "$legacy_dir" --actor worker --action vault.lock --target-collection audit --result success --reason "post-pq entry" >/dev/null
"$VAULT_AUDIT_HELPER" verify --vault-dir "$legacy_dir" >/dev/null

# Truncating log before authenticated migration checkpoint MUST fail closed.
truncated_log="$tmp_root/legacy-truncated.jsonl"
head -n 1 "$legacy_dir/audit-events.jsonl" >"$truncated_log"
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$legacy_dir" --log "$truncated_log" >/dev/null 2>"$tmp_root/pq-rollback.err"; then
	printf '%s\n' "truncated audit log before PQ migration checkpoint unexpectedly verified" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_PQ_ROLLBACK" "$tmp_root/pq-rollback.err"; then
	printf '%s\n' "pre-checkpoint truncation did not fail with VAULT_AUDIT_PQ_ROLLBACK" >&2
	exit 1
fi

# 5. Pinned PQ peer receipt verification rejects classical-only forgery even with valid Ed25519.
pq_trusted_peers="$tmp_root/pq-trusted-peers.json"
python3 - "$peer_dir/audit-device.json" "$pq_trusted_peers" <<'PY'
import json
import sys
from pathlib import Path

dev = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
Path(sys.argv[2]).write_text(
    json.dumps(
        {
            "trusted_observers": {
                "peer-one": {
                    "public_key": dev["audit_signing_public_key"],
                    "pq_public_key": dev["audit_pq_signing_public_key"],
                }
            }
        },
        sort_keys=True,
    )
    + "\n",
    encoding="utf-8",
)
PY
"$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --receipt "$receipt_file" --trusted-peer-keys "$pq_trusted_peers" --require-pq-signatures >/dev/null
classical_receipt="$tmp_root/classical-forged-receipt.json"
python3 - "$receipt_file" "$peer_dir/audit-device.json" "$classical_receipt" <<'PY'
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


rec = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
dev = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
body = dict(rec["receipt"])
body.pop("signature_algorithm", None)
body.pop("observer_pq_public_key", None)
ed = Ed25519PrivateKey.from_private_bytes(b64d(dev["audit_signing_private_key"]))
Path(sys.argv[3]).write_text(json.dumps({"receipt": body, "signature": b64e(ed.sign(canonical(body)))}, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$VAULT_AUDIT_HELPER" verify --vault-dir "$vault_dir" --receipt "$classical_receipt" --trusted-peer-keys "$pq_trusted_peers" >/dev/null 2>"$tmp_root/pq-receipt-downgrade.err"; then
	printf '%s\n' "classical-only receipt unexpectedly satisfied pinned PQ peer anchor" >&2
	exit 1
fi
if ! grep -q "VAULT_AUDIT_PQ_DOWNGRADE" "$tmp_root/pq-receipt-downgrade.err"; then
	printf '%s\n' "classical-only receipt did not fail with VAULT_AUDIT_PQ_DOWNGRADE" >&2
	exit 1
fi

printf '%s\n' "vault audit helper tests passed"
