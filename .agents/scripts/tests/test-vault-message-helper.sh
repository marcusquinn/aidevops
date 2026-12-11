#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
MESSAGE_HELPER="$REPO_ROOT/.agents/scripts/vault-message-helper.sh"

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
			export AIDEVOPS_VAULT_TEST_MODE=1
			export PATH="${candidate%/*}:${PATH}"
			return 0
		fi
	done
	local test_env="$tmp_root/python-env"
	(umask 077 && python3 -m venv --copies "$test_env")
	"$test_env/bin/python3" -m pip install --quiet --disable-pip-version-check --no-input --only-binary=:all: -r "$requirements"
	"$test_env/bin/python3" "$runtime_check"
	export AIDEVOPS_VAULT_PYTHON="$test_env/bin/python3"
	export AIDEVOPS_VAULT_TEST_MODE=1
	export PATH="${test_env}/bin:${PATH}"
	return 0
}
ensure_vault_test_python

sender_dir="$tmp_root/sender-vault"
recipient_dir="$tmp_root/recipient-vault"
transport_repo="$tmp_root/public-transport"
recipient_public="$tmp_root/recipient-public.json"
message_body="$tmp_root/body.txt"
revoked_file="$tmp_root/revoked.json"

mkdir -p "$sender_dir" "$recipient_dir" "$transport_repo"
chmod 700 "$sender_dir" "$recipient_dir"

"$MESSAGE_HELPER" init --vault-dir "$sender_dir" >/dev/null
"$MESSAGE_HELPER" init --vault-dir "$recipient_dir" >/dev/null
"$MESSAGE_HELPER" public --vault-dir "$recipient_dir" --output "$recipient_public"

printf '%s\n' "operator message with private payload" >"$message_body"
message_id="$("$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$transport_repo" --pad-bytes 48)"

if [[ ! "$message_id" =~ ^[0-9a-f]{64}$ ]]; then
	printf '%s\n' "message id is not opaque hex" >&2
	exit 1
fi

if grep -R "operator message\|private payload\|human" "$transport_repo" >/dev/null 2>&1; then
	printf '%s\n' "public transport leaked plaintext body or subject/class" >&2
	exit 1
fi

if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" >/dev/null 2>"$tmp_root/untrusted.err"; then
	printf '%s\n' "message from unpinned sender unexpectedly accepted" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_UNTRUSTED_SENDER" "$tmp_root/untrusted.err"; then
	printf '%s\n' "unpinned sender failure did not use stable error code" >&2
	exit 1
fi

sender_public="$tmp_root/sender-public.json"
"$MESSAGE_HELPER" public --vault-dir "$sender_dir" --output "$sender_public"
"$MESSAGE_HELPER" trust --vault-dir "$recipient_dir" --descriptor "$sender_public" >/dev/null

locked_result="$("$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo")"
if [[ "$locked_result" != *'"locked": true'* || "$locked_result" != *'"decrypted": 0'* ]]; then
	printf '%s\n' "locked receive did not preserve encrypted-only inbox" >&2
	exit 1
fi

locked_inbox="$("$MESSAGE_HELPER" inbox --vault-dir "$recipient_dir" --json)"
if [[ "$locked_inbox" != *'"encrypted_count": 1'* || "$locked_inbox" != *'"decrypted_count": 0'* ]]; then
	printf '%s\n' "locked inbox counts are incorrect" >&2
	exit 1
fi

rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
unlocked_result="$(AIDEVOPS_VAULT_MESSAGE_UNLOCKED=1 "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo")"
if [[ "$unlocked_result" != *'"locked": false'* || "$unlocked_result" != *'"decrypted": 1'* ]]; then
	printf '%s\n' "unlocked receive did not decrypt exactly one message" >&2
	exit 1
fi

if ! AIDEVOPS_VAULT_MESSAGE_UNLOCKED=1 "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" >/dev/null; then
	printf '%s\n' "replay receive should be ignored idempotently" >&2
	exit 1
fi

ack_id="$("$MESSAGE_HELPER" ack --vault-dir "$recipient_dir" --message-id "$message_id" --repo "$transport_repo")"
if [[ ! "$ack_id" =~ ^[0-9a-f]{64}$ ]]; then
	printf '%s\n' "ack id is not opaque hex" >&2
	exit 1
fi

python3 - "$sender_dir/message-device.json" "$revoked_file" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

device = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
Path(sys.argv[2]).write_text(json.dumps({"revoked_devices": [device["device_id"]]}, sort_keys=True) + "\n", encoding="utf-8")
PY

rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" --revoked-devices "$revoked_file" >/dev/null 2>"$tmp_root/revoked.err"; then
	printf '%s\n' "revoked sender receive unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_REVOKED_DEVICE" "$tmp_root/revoked.err"; then
	printf '%s\n' "revoked sender failure did not use stable error code" >&2
	exit 1
fi

python3 - "$transport_repo" "$sender_dir/message-device.json" "$tmp_root/revoked-key.json" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

import base64
import hashlib
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

transport_repo = Path(sys.argv[1])
device = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))


def canonical(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode("utf-8")


def b64d(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


message_file = next((transport_repo / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
envelope = json.loads(message_file.read_text(encoding="utf-8"))
envelope["message"]["sender_device"] = hashlib.sha256(b"other").hexdigest()
signer = Ed25519PrivateKey.from_private_bytes(b64d(device["signing_private_key"]))
envelope["signature"] = base64.urlsafe_b64encode(signer.sign(canonical(envelope["message"]))).decode("ascii").rstrip("=")
message_file.write_text(json.dumps(envelope, sort_keys=True) + "\n", encoding="utf-8")
Path(sys.argv[3]).write_text(json.dumps({"revoked_signing_keys": [device["signing_public_key"]]}) + "\n", encoding="utf-8")
PY

rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" --revoked-devices "$revoked_file" >/dev/null 2>"$tmp_root/altered.err"; then
	printf '%s\n' "revoked sender with altered sender_device unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_REVOKED_DEVICE" "$tmp_root/altered.err"; then
	printf '%s\n' "altered sender_device bypassed revocation" >&2
	exit 1
fi
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" --revoked-devices "$tmp_root/revoked-key.json" >/dev/null 2>"$tmp_root/revoked-key.err"; then
	printf '%s\n' "signing-key revocation unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_REVOKED_DEVICE" "$tmp_root/revoked-key.err"; then
	printf '%s\n' "signing-key revocation did not use stable error code" >&2
	exit 1
fi
# Without revocation, the altered sender_device must still be rejected (id recomputed from keys).
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" >/dev/null 2>"$tmp_root/mismatch.err"; then
	printf '%s\n' "sender_device not matching sender keys unexpectedly accepted" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_UNTRUSTED_SENDER" "$tmp_root/mismatch.err"; then
	printf '%s\n' "sender_device mismatch did not use stable error code" >&2
	exit 1
fi

# Replay poisoning: an unauthorized sender's cache entry must not suppress the genuine message.
python3 - "$recipient_dir/message-replay-cache.json" "$message_id" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

Path(sys.argv[1]).write_text(json.dumps({"schema_version": 1, "messages": {sys.argv[2]: {"sender_device": "attacker"}}}) + "\n", encoding="utf-8")
PY
rm -f "$recipient_dir/message-inbox.json" "$recipient_dir"/message-encrypted-inbox/*.json
poison_repo="$tmp_root/poison-transport"
mkdir -p "$poison_repo"
poison_id="$("$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$poison_repo")"
python3 - "$recipient_dir/message-replay-cache.json" "$poison_id" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

Path(sys.argv[1]).write_text(json.dumps({"schema_version": 1, "messages": {sys.argv[2]: {"sender_device": "attacker"}}}) + "\n", encoding="utf-8")
PY
poison_result="$("$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$poison_repo")"
if [[ "$poison_result" != *'"received": 1'* ]]; then
	printf '%s\n' "pre-registered message id suppressed the genuine message" >&2
	exit 1
fi

# Exercise legacy migration and a real second sender encrypting the same message id.
python3 - "$MESSAGE_HELPER" "$tmp_root" "$poison_repo" "$poison_id" <<'PY'
import base64
import json
import os
import subprocess
import sys
from pathlib import Path

from cryptography.hazmat.primitives import hpke
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.mldsa import MLDSA65PrivateKey
from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey

helper, root, repo, message_id = sys.argv[1:]
root = Path(root)
recipient = root / "recipient-vault"
env = {**os.environ, "AIDEVOPS_VAULT_MESSAGE_UNLOCKED": "1"}


def run(*args, check=True):
    return subprocess.run([helper, *map(str, args)], check=check, capture_output=True, text=True, env=env)


def read(path):
    return json.loads(path.read_text())


def write(path, data):
    path.write_text(json.dumps(data))


def b64d(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def b64e(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


# Current entries can be represented as the pre-upgrade ID-only schema.
inbox_path = recipient / "message-inbox.json"
replay_path = recipient / "message-replay-cache.json"
inbox = read(inbox_path)
identity, original = next(iter(inbox["encrypted"].items()))
inbox["encrypted"] = {message_id: original}
write(inbox_path, inbox)
write(replay_path, {"messages": {message_id: {"sender_device": original["sender_device"], "received_at": 1}}})
result = json.loads(run("receive", "--vault-dir", recipient, "--repo", repo).stdout)
assert result["received"] == 0 and result["decrypted"] == 0, result
assert identity in read(replay_path)["messages"]
assert identity in read(inbox_path)["encrypted"]

# Receive A unlocked, then replace the transport envelope with B's valid PQ message.
write(replay_path, {"messages": {}})
run("receive", "--vault-dir", recipient, "--repo", repo)
original_body = read(inbox_path)["decrypted"][identity]["body"]
second = root / "second-sender"
run("init", "--vault-dir", second)
descriptor = root / "second-public.json"
run("public", "--vault-dir", second, "--output", descriptor)
run("trust", "--vault-dir", recipient, "--descriptor", descriptor)
device = read(second / "message-device.json")
target = read(root / "recipient-public.json")
message_file = next(Path(repo).glob(".vault/messages/inbox/*/*/*/*.json"))
envelope = read(message_file)
message = envelope["message"]
message.update(sender_device=device["device_id"], sender_mailbox_id=device["mailbox_id"],
               sender_public_key=device["signing_public_key"], sender_encryption_public_key=device["encryption_public_key"])
# First verify that re-signing sender A's PQ ciphertext as pinned sender B fails decryption (HPKE info binds sender).
ed_key = Ed25519PrivateKey.from_private_bytes(b64d(device["signing_private_key"]))
pq_key = MLDSA65PrivateKey.from_seed_bytes(b64d(device["pq_signing_private_seed"]))
resigned_envelope = {
    "message": dict(message),
    "signature": b64e(ed_key.sign(canonical(message))),
    "pq_signature": b64e(pq_key.sign(b"aidevops-vault-message-mldsa65-v1\n" + canonical(message))),
}
write(message_file, resigned_envelope)
resigned = run("receive", "--vault-dir", recipient, "--repo", repo, check=False)
assert resigned.returncode and "VAULT_MESSAGE_DECRYPT_FAILED" in resigned.stderr, resigned.stderr
# Now encrypt legitimately from sender B under the same message_id using HPKE schema 2.
info_context = {
    "message_class_hash": message.get("message_class_hash"),
    "message_id": message.get("message_id"),
    "sender_device": message.get("sender_device"),
    "sender_mailbox_id": message.get("sender_mailbox_id"),
    "sender_public_key": message.get("sender_public_key"),
    "recipient_device": message.get("recipient_device"),
    "recipient_mailbox_id": target["mailbox_id"],
    "sequence": message.get("sequence"),
    "created_at": message.get("created_at"),
    "expires_at": message.get("expires_at"),
    "kem_algorithm": message.get("kem_algorithm"),
    "signature_algorithm": message.get("signature_algorithm"),
}
info = b"aidevops-vault-device-message-v2\n" + canonical(info_context)
target_pq_pub = hpke.MLKEM768X25519PublicKey(
    MLKEM768PublicKey.from_public_bytes(b64d(target["kem_public_key"])),
    X25519PublicKey.from_public_bytes(b64d(target["encryption_public_key"])),
)
suite = hpke.Suite(hpke.KEM.MLKEM768_X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.AES_256_GCM)
message["ciphertext"] = b64e(suite.encrypt(canonical({"class": "human", "body": b64e(b"second body")}), target_pq_pub, info=info))
envelope["signature"] = b64e(ed_key.sign(canonical(message)))
envelope["pq_signature"] = b64e(pq_key.sign(b"aidevops-vault-message-mldsa65-v1\n" + canonical(message)))
write(message_file, envelope)
run("receive", "--vault-dir", recipient, "--repo", repo)
inbox = read(inbox_path)
assert len(inbox["encrypted"]) == len(inbox["decrypted"]) == 2, inbox
assert inbox["decrypted"][identity]["body"] == original_body
assert len({entry["path"] for entry in inbox["encrypted"].values()}) == 2
ambiguous = run("ack", "--vault-dir", recipient, "--repo", repo, "--message-id", message_id, check=False)
assert ambiguous.returncode and "VAULT_MESSAGE_ACK_AMBIGUOUS" in ambiguous.stderr
run("ack", "--vault-dir", recipient, "--repo", repo, "--message-id", message_id, "--sender-device", device["device_id"])
assert json.loads(run("receive", "--vault-dir", recipient, "--repo", repo).stdout)["received"] == 0
PY

if "$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$transport_repo" --transport simplex >/dev/null 2>"$tmp_root/simplex.err"; then
	printf '%s\n' "SimpleX transport unexpectedly succeeded without adapter" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_SIMPLEX_UNAVAILABLE" "$tmp_root/simplex.err"; then
	printf '%s\n' "SimpleX failure did not use stable error code" >&2
	exit 1
fi

python3 - "$transport_repo" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

transport_repo = Path(sys.argv[1])
message_file = next((transport_repo / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
envelope = json.loads(message_file.read_text(encoding="utf-8"))
envelope["message"].pop("sender_public_key", None)
message_file.write_text(json.dumps(envelope, sort_keys=True) + "\n", encoding="utf-8")
PY

rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$transport_repo" >/dev/null 2>"$tmp_root/invalid.err"; then
	printf '%s\n' "invalid transport message unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_INVALID" "$tmp_root/invalid.err"; then
	printf '%s\n' "invalid transport message failure did not use stable error code" >&2
	exit 1
fi

# Post-quantum (hybrid ML-KEM-768 + X25519) envelopes, legacy reads and downgrade refusal.
pq_repo="$tmp_root/pq-transport"
legacy_repo="$tmp_root/legacy-transport"
legacy_public="$tmp_root/recipient-legacy-public.json"
mkdir -p "$pq_repo" "$legacy_repo"
rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
rm -rf "$recipient_dir/message-encrypted-inbox"

"$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$pq_repo" >/dev/null
python3 - "$pq_repo" "$recipient_public" "$legacy_public" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

message_file = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
message = json.loads(message_file.read_text(encoding="utf-8"))["message"]
if message["schema_version"] != 2 or message["kem_algorithm"] != "hpke-mlkem768x25519-hkdfsha256-aes256gcm" or "nonce" in message:
    raise SystemExit("send did not produce a hybrid post-quantum envelope")
descriptor = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
if "kem_public_key" not in descriptor:
    raise SystemExit("public descriptor has no ML-KEM key")
swapped = dict(descriptor)
kem = bytearray(swapped["kem_public_key"].encode("ascii"))
kem[10] = ord("A") if kem[10] != ord("A") else ord("B")
swapped["kem_public_key"] = kem.decode("ascii")
Path(sys.argv[3] + ".swapped").write_text(json.dumps(swapped, sort_keys=True) + "\n", encoding="utf-8")
descriptor.pop("kem_public_key")
descriptor.pop("kem_algorithm")
descriptor.pop("kem_binding_signature")
descriptor.pop("kem_binding_pq_signature", None)
Path(sys.argv[3]).write_text(json.dumps(descriptor, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$legacy_public.swapped" --class human --body-file "$message_body" --repo "$legacy_repo" >/dev/null 2>"$tmp_root/swapped.err"; then
	printf '%s\n' "send accepted a descriptor whose ML-KEM key was swapped" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_RECIPIENT_INVALID" "$tmp_root/swapped.err"; then
	printf '%s\n' "swapped ML-KEM key did not fail with a stable error code" >&2
	exit 1
fi
if "$MESSAGE_HELPER" trust --vault-dir "$sender_dir" --descriptor "$legacy_public.swapped" >/dev/null 2>"$tmp_root/trust-swapped.err"; then
	printf '%s\n' "trust accepted a descriptor whose ML-KEM key was swapped" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_DESCRIPTOR_INVALID" "$tmp_root/trust-swapped.err"; then
	printf '%s\n' "trust swapped ML-KEM key did not fail with a stable error code" >&2
	exit 1
fi
pq_result="$(AIDEVOPS_VAULT_MESSAGE_UNLOCKED=1 "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$pq_repo")"
if [[ "$pq_result" != *'"decrypted": 1'* ]]; then
	printf '%s\n' "post-quantum message did not decrypt" >&2
	exit 1
fi

if "$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$legacy_public" --class human --body-file "$message_body" --repo "$legacy_repo" >/dev/null 2>"$tmp_root/legacy.err"; then
	printf '%s\n' "send to a legacy recipient was not refused" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_RECIPIENT_NOT_PQ" "$tmp_root/legacy.err"; then
	printf '%s\n' "legacy recipient refusal did not use stable error code" >&2
	exit 1
fi
"$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$legacy_public" --class human --body-file "$message_body" --repo "$legacy_repo" --allow-legacy-recipient >/dev/null 2>&1
rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
rm -rf "$recipient_dir/message-encrypted-inbox"
legacy_result="$(AIDEVOPS_VAULT_MESSAGE_UNLOCKED=1 "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$legacy_repo")"
if [[ "$legacy_result" != *'"decrypted": 1'* ]]; then
	printf '%s\n' "legacy X25519 message was not readable after the upgrade" >&2
	exit 1
fi

python3 - "$pq_repo" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

message_file = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
envelope = json.loads(message_file.read_text(encoding="utf-8"))
envelope["message"]["schema_version"] = 1
message_file.write_text(json.dumps(envelope, sort_keys=True) + "\n", encoding="utf-8")
PY
rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
rm -rf "$recipient_dir/message-encrypted-inbox"
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$pq_repo" >/dev/null 2>"$tmp_root/downgrade.err"; then
	printf '%s\n' "schema-downgraded post-quantum message was accepted" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_INVALID" "$tmp_root/downgrade.err"; then
	printf '%s\n' "schema downgrade did not fail with a stable error code" >&2
	exit 1
fi

upgrade_dir="$tmp_root/upgrade-vault"
mkdir -p "$upgrade_dir"
chmod 700 "$upgrade_dir"
"$MESSAGE_HELPER" init --vault-dir "$upgrade_dir" >/dev/null
python3 - "$upgrade_dir/message-device.json" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
key = json.loads(path.read_text(encoding="utf-8"))
key.pop("kem_private_seed")
key.pop("kem_public_key")
path.write_text(json.dumps(key, sort_keys=True) + "\n", encoding="utf-8")
PY
before_ids="$("$MESSAGE_HELPER" public --vault-dir "$upgrade_dir")"
if [[ "$before_ids" == *kem_public_key* ]]; then
	printf '%s\n' "legacy key unexpectedly advertises an ML-KEM key" >&2
	exit 1
fi
after_ids="$("$MESSAGE_HELPER" upgrade --vault-dir "$upgrade_dir")"
python3 - "$before_ids" "$after_ids" <<'PY'
from __future__ import annotations

import json
import sys

before = json.loads(sys.argv[1])
after = json.loads(sys.argv[2])
if after.get("kem_algorithm") != "hpke-mlkem768x25519-hkdfsha256-aes256gcm":
    raise SystemExit("upgrade did not add an ML-KEM key")
for field in ("device_id", "mailbox_id", "signing_public_key", "encryption_public_key"):
    if before[field] != after[field]:
        raise SystemExit(f"upgrade changed {field}")
PY
if [[ "$("$MESSAGE_HELPER" upgrade --vault-dir "$upgrade_dir")" != *already-post-quantum* ]]; then
	printf '%s\n' "second upgrade was not idempotent" >&2
	exit 1
fi
python3 - "$upgrade_dir/message-device.json" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
key = json.loads(path.read_text(encoding="utf-8"))
key.pop("kem_private_seed")
path.write_text(json.dumps(key, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" upgrade --vault-dir "$upgrade_dir" >/dev/null 2>"$tmp_root/rotate.err"; then
	printf '%s\n' "upgrade silently replaced a published ML-KEM key whose seed was missing" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_KEY_CORRUPTED" "$tmp_root/rotate.err"; then
	printf '%s\n' "missing ML-KEM seed did not fail with a stable error code" >&2
	exit 1
fi

# Phase 4a ML-DSA-65 dual-signature verification, anti-downgrade, and unsupported-algorithm checks
mldsa_repo="$tmp_root/mldsa-transport"
mkdir -p "$mldsa_repo"
rm -f "$recipient_dir/message-replay-cache.json" "$recipient_dir/message-inbox.json"
rm -rf "$recipient_dir/message-encrypted-inbox"
"$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$mldsa_repo" >/dev/null

# 1. Stripping pq_signature while keeping valid Ed25519 signature MUST fail closed.
python3 - "$mldsa_repo" "$sender_dir/message-device.json" <<'PY'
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


msg_file = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
env = json.loads(msg_file.read_text(encoding="utf-8"))
dev = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
env["message"].pop("signature_algorithm", None)
env.pop("pq_signature", None)
env["signature"] = b64e(Ed25519PrivateKey.from_private_bytes(b64d(dev["signing_private_key"])).sign(canonical(env["message"])))
msg_file.write_text(json.dumps(env, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$mldsa_repo" >/dev/null 2>"$tmp_root/mldsa-strip.err"; then
	printf '%s\n' "classical-only Ed25519 message from PQ-pinned sender unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_PQ_SIGNATURE_REQUIRED" "$tmp_root/mldsa-strip.err"; then
	printf '%s\n' "stripped ML-DSA signature did not fail with VAULT_MESSAGE_PQ_SIGNATURE_REQUIRED" >&2
	exit 1
fi

# 2. Corrupted ML-DSA-65 signature with valid Ed25519 signature MUST fail closed.
rm -rf "$mldsa_repo" "$recipient_dir/message-encrypted-inbox"
mkdir -p "$mldsa_repo"
"$MESSAGE_HELPER" send --vault-dir "$sender_dir" --recipient "$recipient_public" --class human --body-file "$message_body" --repo "$mldsa_repo" >/dev/null
python3 - "$mldsa_repo" <<'PY'
import json
import sys
from pathlib import Path

msg_file = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
env = json.loads(msg_file.read_text(encoding="utf-8"))
pq_sig = env["pq_signature"]
env["pq_signature"] = ("A" if pq_sig[0] != "A" else "B") + pq_sig[1:]
msg_file.write_text(json.dumps(env, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$mldsa_repo" >/dev/null 2>"$tmp_root/mldsa-bad.err"; then
	printf '%s\n' "corrupted ML-DSA-65 signature with valid Ed25519 unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_BAD_PQ_SIGNATURE" "$tmp_root/mldsa-bad.err"; then
	printf '%s\n' "corrupted ML-DSA signature did not fail with VAULT_MESSAGE_BAD_PQ_SIGNATURE" >&2
	exit 1
fi

# 3. Unsupported signature_algorithm MUST be rejected.
rm -rf "$recipient_dir/message-encrypted-inbox"
python3 - "$mldsa_repo" <<'PY'
import json
import sys
from pathlib import Path

msg_file = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
env = json.loads(msg_file.read_text(encoding="utf-8"))
env["message"]["signature_algorithm"] = "ed25519+ml-dsa-999"
msg_file.write_text(json.dumps(env, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" receive --vault-dir "$recipient_dir" --repo "$mldsa_repo" >/dev/null 2>"$tmp_root/mldsa-unsup.err"; then
	printf '%s\n' "unsupported signature_algorithm unexpectedly succeeded" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_UNSUPPORTED" "$tmp_root/mldsa-unsup.err"; then
	printf '%s\n' "unsupported signature_algorithm did not fail with VAULT_MESSAGE_UNSUPPORTED" >&2
	exit 1
fi

# 4. Re-trusting a PQ-pinned sender with a classical-only descriptor MUST refuse downgrade.
downgrade_desc="$tmp_root/sender-downgraded.json"
python3 - "$sender_dir/message-device.json" "$downgrade_desc" <<'PY'
import json
import sys
from pathlib import Path

dev = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
desc = {
    "schema_version": 1,
    "device_id": dev["device_id"],
    "mailbox_id": dev["mailbox_id"],
    "signing_public_key": dev["signing_public_key"],
    "encryption_public_key": dev["encryption_public_key"],
    "message_classes": ["human"],
}
Path(sys.argv[2]).write_text(json.dumps(desc, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" trust --vault-dir "$recipient_dir" --descriptor "$downgrade_desc" >/dev/null 2>"$tmp_root/mldsa-downgrade.err"; then
	printf '%s\n' "trust allowed silent downgrade of PQ-pinned sender" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_DOWNGRADE_REFUSED" "$tmp_root/mldsa-downgrade.err"; then
	printf '%s\n' "silent downgrade did not fail with VAULT_MESSAGE_DOWNGRADE_REFUSED" >&2
	exit 1
fi

printf '%s\n' "vault message helper tests passed"

# Hardening regressions: FIPS-203 key validation, lock-command legacy fallback,
# receive DoS isolation and managed-runtime fail-closed verification.
hard_sender="$tmp_root/hard-sender"
hard_recipient="$tmp_root/hard-recipient"
hard_repo="$tmp_root/hard-transport"
mkdir -p "$hard_sender" "$hard_recipient" "$hard_repo"
chmod 700 "$hard_sender" "$hard_recipient"
"$MESSAGE_HELPER" init --vault-dir "$hard_sender" >/dev/null
"$MESSAGE_HELPER" init --vault-dir "$hard_recipient" >/dev/null
hard_sender_public="$tmp_root/hard-sender-public.json"
hard_recipient_public="$tmp_root/hard-recipient-public.json"
"$MESSAGE_HELPER" public --vault-dir "$hard_sender" --output "$hard_sender_public"
"$MESSAGE_HELPER" public --vault-dir "$hard_recipient" --output "$hard_recipient_public"
"$MESSAGE_HELPER" trust --vault-dir "$hard_recipient" --descriptor "$hard_sender_public" >/dev/null

# (a) FIPS-203 invalid ML-KEM key is rejected cleanly by trust and send.
invalid_kem_public="$tmp_root/hard-invalid-kem.json"
python3 - "$hard_recipient_public" "$invalid_kem_public" "$tmp_root/hard-legacy.json" <<'PY'
from __future__ import annotations

import base64
import json
import sys
from pathlib import Path

descriptor = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
bad = dict(descriptor)
bad["kem_public_key"] = base64.urlsafe_b64encode(b"\xff" * 1184).decode("ascii").rstrip("=")
Path(sys.argv[2]).write_text(json.dumps(bad, sort_keys=True) + "\n", encoding="utf-8")
for field in ("kem_public_key", "kem_algorithm", "kem_binding_signature", "kem_binding_pq_signature"):
    descriptor.pop(field, None)
Path(sys.argv[3]).write_text(json.dumps(descriptor, sort_keys=True) + "\n", encoding="utf-8")
PY
if "$MESSAGE_HELPER" trust --vault-dir "$hard_sender" --descriptor "$invalid_kem_public" >/dev/null 2>"$tmp_root/hard-trust-invalid.err"; then
	printf '%s\n' "trust accepted a FIPS-203 invalid ML-KEM key" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_DESCRIPTOR_INVALID" "$tmp_root/hard-trust-invalid.err" || grep -q "Traceback" "$tmp_root/hard-trust-invalid.err"; then
	printf '%s\n' "trust of invalid ML-KEM key did not fail cleanly" >&2
	exit 1
fi
if "$MESSAGE_HELPER" send --vault-dir "$hard_sender" --recipient "$invalid_kem_public" --class human --body-file "$message_body" --repo "$hard_repo" >/dev/null 2>"$tmp_root/hard-send-invalid.err"; then
	printf '%s\n' "send accepted a FIPS-203 invalid ML-KEM key" >&2
	exit 1
fi
if ! grep -q "VAULT_MESSAGE_RECIPIENT_INVALID" "$tmp_root/hard-send-invalid.err" || grep -q "Traceback" "$tmp_root/hard-send-invalid.err"; then
	printf '%s\n' "send to invalid ML-KEM key did not fail cleanly" >&2
	exit 1
fi

# (c) lock-command falls back to classical encryption automatically, with a warning.
legacy_lock_repo="$tmp_root/hard-legacy-lock"
mkdir -p "$legacy_lock_repo"
if ! "$MESSAGE_HELPER" send --vault-dir "$hard_sender" --recipient "$tmp_root/hard-legacy.json" --class lock-command --body-file "$message_body" --repo "$legacy_lock_repo" >/dev/null 2>"$tmp_root/hard-lock-fallback.err"; then
	printf '%s\n' "lock-command did not fall back to a legacy recipient" >&2
	exit 1
fi
if ! grep -qi "legacy\|classical\|X25519" "$tmp_root/hard-lock-fallback.err"; then
	printf '%s\n' "lock-command legacy fallback did not warn" >&2
	exit 1
fi

# (b) A poisoned unauthenticated envelope sorting first must not block a genuine lock-command.
"$MESSAGE_HELPER" send --vault-dir "$hard_sender" --recipient "$hard_recipient_public" --class lock-command --body-file "$message_body" --repo "$hard_repo" >/dev/null
python3 - "$hard_repo" <<'PY'
from __future__ import annotations

import json
import sys
from pathlib import Path

genuine = next((Path(sys.argv[1]) / ".vault" / "messages" / "inbox").glob("*/*/*/*.json"))
envelope = json.loads(genuine.read_text(encoding="utf-8"))
for index, mutate in enumerate((
    lambda m: m.update({"schema_version": 99}),
    lambda m: m.update({"kem_algorithm": "hpke-unknown"}),
)):
    poisoned = json.loads(json.dumps(envelope))
    mutate(poisoned["message"])
    poisoned["message"]["message_id"] = f"{index}" * 64
    (genuine.parent / (f"{index}" * 64 + ".json")).write_text(json.dumps(poisoned, sort_keys=True) + "\n", encoding="utf-8")
PY
poison_result="$("$MESSAGE_HELPER" receive --vault-dir "$hard_recipient" --repo "$hard_repo" --allow-rejected 2>"$tmp_root/hard-poison.err")"
if [[ "$poison_result" != *'"received": 1'* ]]; then
	printf '%s\n' "poisoned envelope blocked genuine lock-command under --allow-rejected: $poison_result" >&2
	exit 1
fi

# (d) Runtime verification fails closed for a missing, unmarked or tampered managed runtime.
fake_home="$tmp_root/fake-home"
fake_env="$fake_home/.aidevops/.agent-workspace/python-env/vault"
mkdir -p "$fake_env/bin"
chmod 700 "$fake_home"
ln -s "$(command -v python3)" "$fake_env/bin/python3"
for marker_state in missing wrong; do
	rm -f "$fake_env/.aidevops-managed-runtime"
	if [[ "$marker_state" == "wrong" ]]; then
		printf '%s\n' "tampered" >"$fake_env/.aidevops-managed-runtime"
	fi
	if env -u AIDEVOPS_VAULT_TEST_MODE -u AIDEVOPS_VAULT_PYTHON HOME="$fake_home" "$MESSAGE_HELPER" public --vault-dir "$hard_sender" >/dev/null 2>"$tmp_root/hard-runtime-$marker_state.err"; then
		printf '%s\n' "unverified managed runtime ($marker_state marker) was accepted" >&2
		exit 1
	fi
	if ! grep -q "managed Vault crypto runtime" "$tmp_root/hard-runtime-$marker_state.err"; then
		printf '%s\n' "runtime verification ($marker_state marker) did not fail closed with a clear error" >&2
		exit 1
	fi
done
