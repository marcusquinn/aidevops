#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)" || exit 1
MESSAGE_HELPER="$REPO_ROOT/.agents/scripts/vault-message-helper.sh"

tmp_root="$(mktemp -d)"
trap 'rm -rf "$tmp_root"' EXIT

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

printf '%s\n' "vault message helper tests passed"
