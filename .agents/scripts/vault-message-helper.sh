#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit 1
GIT_TRANSPORT_HELPER="${AIDEVOPS_VAULT_GIT_TRANSPORT_HELPER:-${SCRIPT_DIR}/vault-git-transport-helper.sh}"

resolve_message_python() {
	local runtime_check="${SCRIPT_DIR}/vault-runtime-check.py"
	local candidate=""
	if [[ "${AIDEVOPS_VAULT_TEST_MODE:-0}" == "1" && -n "${AIDEVOPS_VAULT_PYTHON:-}" && -x "${AIDEVOPS_VAULT_PYTHON}" ]]; then
		printf '%s\n' "${AIDEVOPS_VAULT_PYTHON}"
		return 0
	fi
	if command -v python3 >/dev/null 2>&1 && [[ -r "$runtime_check" ]]; then
		candidate=$(command -v python3)
		if "$candidate" "$runtime_check" >/dev/null 2>&1; then
			printf '%s\n' "$candidate"
			return 0
		fi
	fi
	local managed="${HOME}/.aidevops/.agent-workspace/python-env/vault/bin/python3"
	local env_dir="${managed%/bin/python3}"
	local marker="${env_dir}/.aidevops-managed-runtime"
	if [[ -x "$managed" && -f "$marker" && ! -L "$marker" && -r "$runtime_check" ]]; then
		if "$managed" "$runtime_check" --check-ancestors "$HOME" "$env_dir" >/dev/null 2>&1 &&
			"$managed" "$runtime_check" --check-path "$env_dir" "$marker" >/dev/null 2>&1 &&
			"$managed" "$runtime_check" >/dev/null 2>&1; then
			printf '%s\n' "$managed"
			return 0
		fi
	fi
	command -v python3
	return $?
}

if [[ "${1:-}" == "help" || "${1:-}" == "--help" || "${1:-}" == "-h" || $# -eq 0 ]]; then
	cat <<'EOF'
Usage: vault-message-helper.sh <command> [options]

Commands:
  init [--vault-dir DIR] [--force]
      Create local-only message signing/encryption keys and print a public descriptor.
  upgrade [--vault-dir DIR]
      Add post-quantum ML-KEM-768 and ML-DSA-65 keys to an existing device key. Device and
      mailbox ids stay the same; re-share the public descriptor afterwards.
  public [--vault-dir DIR] [--output FILE]
      Print or write the public descriptor for another trusted device.
  send --recipient FILE --class CLASS --body-file FILE --repo DIR [--vault-dir DIR]
       [--transport git|simplex] [--expires-at EPOCH] [--pad-bytes N]
       [--allow-legacy-recipient]
      Encrypt and sign a device message, then stage it on the selected transport.
      Messages use hybrid ML-KEM-768 + X25519 (HPKE) key establishment. A
      recipient descriptor without an ML-KEM key is refused unless
      --allow-legacy-recipient accepts classical X25519-only encryption
      (lock-command messages fall back automatically, with a warning).
  trust --descriptor FILE [--vault-dir DIR]
      Pin another device's public descriptor after verifying its device and mailbox ids.
      Receive accepts messages only from pinned devices.
  receive --repo DIR [--vault-dir DIR] [--revoked-devices FILE] [--allow-rejected]
          [--require-pq-signatures]
      Collect encrypted messages. Decrypt only when AIDEVOPS_VAULT_MESSAGE_UNLOCKED=1.
      Revocation file keys: revoked_devices (device ids), revoked_signing_keys.
      --allow-rejected reports sender rejections but allows batches with new authorized messages to proceed.
      --require-pq-signatures rejects senders or messages without valid ML-DSA-65 dual signatures.
  inbox [--vault-dir DIR] [--json]
      Show encrypted/decrypted inbox counts without exposing plaintext message bodies.
  outbox [--vault-dir DIR] [--json]
      Show sent message ids and acknowledgement state.
  ack --message-id ID --repo DIR [--vault-dir DIR] [--sender-device ID]
      Stage a signed acknowledgement for a received message.
  prune [--vault-dir DIR] [--before EPOCH]
      Remove expired decrypted cache entries and old transport staging files.

Message classes: human, sync-request, audit-receipt, lock-command,
  unlock-request, unlock-grant, unlock-grant-envelope-placeholder.

Passphrases, recovery material, and Vault data keys are never accepted through
arguments, environment variables, logs, issue bodies, chat, or fixtures. Git and
SimpleX are untrusted transports; message files contain opaque ids, signatures,
expiry, nonces, padding, and ciphertext only.
EOF
	exit 0
fi

command_name="${1-}"
shift || true

case "$command_name" in
	init | upgrade | public | trust | send | receive | inbox | outbox | ack | prune)
		MESSAGE_PYTHON="$(resolve_message_python)" || exit 1
		"$MESSAGE_PYTHON" - "$command_name" "$GIT_TRANSPORT_HELPER" "$@" <<'PY'
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

try:
    from cryptography.hazmat.primitives import hpke
    from cryptography.hazmat.primitives.asymmetric.mldsa import MLDSA65PrivateKey, MLDSA65PublicKey
    from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PrivateKey, MLKEM768PublicKey
except ImportError:  # Older cryptography builds: legacy-only until the managed Vault runtime is used.
    hpke = None
    MLDSA65PrivateKey = None
    MLDSA65PublicKey = None
    MLKEM768PrivateKey = None
    MLKEM768PublicKey = None


SCHEMA_VERSION = 1
# Schema 2 messages use HPKE (RFC 9180) base mode with the hybrid
# ML-KEM-768 + X25519 KEM, HKDF-SHA256 and AES-256-GCM. The X25519 half reuses
# the existing device encryption key, so device and mailbox ids do not change.
MESSAGE_SCHEMA_PQ = 2
KEM_ALGORITHM = "hpke-mlkem768x25519-hkdfsha256-aes256gcm"
SIG_ALGORITHM_PQ = "ed25519+ml-dsa-65"
MLKEM768_SEED_BYTES = 64
MLKEM768_PUBLIC_BYTES = 1184
MLDSA65_SEED_BYTES = 32
MLDSA65_PUBLIC_BYTES = 1952
MLDSA65_SIG_BYTES = 3309
AAD_PQ = b"aidevops-vault-device-message-v2"
PQ_DOMAIN_MESSAGE = b"aidevops-vault-message-mldsa65-v1\n"
PQ_DOMAIN_ACK = b"aidevops-vault-message-ack-mldsa65-v1\n"
PQ_DOMAIN_KEM_BINDING = b"aidevops-vault-message-kem-binding-mldsa65-v1\n"
PQ_DOMAIN_PQ_BINDING = b"aidevops-vault-message-pq-binding-mldsa65-v1\n"
ERR_DOWNGRADE_REFUSED = "VAULT_MESSAGE_DOWNGRADE_REFUSED"
FIELD_KEM_ALGORITHM = "kem_algorithm"
FIELD_KEM_PUBLIC_KEY = "kem_public_key"
FIELD_KEM_SEED = "kem_private_seed"
FIELD_SIG_ALGORITHM = "signature_algorithm"
FIELD_PQ_SIG_ALGORITHM = "pq_signature_algorithm"
FIELD_PQ_SIG_PUBLIC_KEY = "pq_signing_public_key"
FIELD_PQ_SIG_SEED = "pq_signing_private_seed"
FIELD_PQ_SIGNATURE = "pq_signature"
FIELD_PQ_BINDING_SIGNATURE = "pq_binding_signature"
FIELD_PQ_BINDING_PQ_SIGNATURE = "pq_binding_pq_signature"
FIELD_KEM_BINDING_PQ_SIGNATURE = "kem_binding_pq_signature"
FIELD_CLASS_HASH = "message_class_hash"
FIELD_EXPIRES_AT = "expires_at"
FIELD_RECIPIENT_DEVICE = "recipient_device"
FIELD_SEQUENCE = "sequence"
ERR_KEY_CORRUPTED = "VAULT_MESSAGE_KEY_CORRUPTED"
ERR_RECIPIENT_INVALID = "VAULT_MESSAGE_RECIPIENT_INVALID"
ERR_UNSUPPORTED = "VAULT_MESSAGE_UNSUPPORTED"
FIELD_KEM_BINDING_SIGNATURE = "kem_binding_signature"
LEGACY_TOLERANT_CLASSES = {"lock-command"}
ENCODING = "utf-8"
KEY_FILE = "message-device.json"
INBOX_FILE = "message-inbox.json"
OUTBOX_FILE = "message-outbox.json"
REPLAY_FILE = "message-replay-cache.json"
TRUSTED_FILE = "message-trusted-devices.json"
LOCAL_ENCRYPTED_DIR = "message-encrypted-inbox"
LOCAL_OUTBOX_DIR = "message-outbox-files"
LOCAL_ACK_DIR = "message-acks"
AAD = b"aidevops-vault-device-message-v1"
FIELD_BODY = "body"
FIELD_CLASS = "class"
FIELD_CREATED_AT = "created_at"
FIELD_PATH = "path"
FIELD_DECRYPTED = "decrypted"
FIELD_DEVICE_ID = "device_id"
FIELD_ENCRYPTED = "encrypted"
FIELD_ENCRYPTION_PRIVATE_KEY = "encryption_private_key"
FIELD_ENCRYPTION_PUBLIC_KEY = "encryption_public_key"
FIELD_LAST_SEQUENCE = "last_sequence"
FIELD_MAILBOX_ID = "mailbox_id"
FIELD_MESSAGE = "message"
FIELD_MESSAGE_ID = "message_id"
FIELD_MESSAGES = "messages"
FIELD_RECIPIENT_MAILBOX_ID = "recipient_mailbox_id"
FIELD_SCHEMA_VERSION = "schema_version"
FIELD_SENDER_DEVICE = "sender_device"
FIELD_SENDER_MAILBOX_ID = "sender_mailbox_id"
FIELD_SIGNING_PUBLIC_KEY = "signing_public_key"
ARG_REPO = "--repo"
ARG_VAULT_DIR = "--vault-dir"
ACTION_STORE_TRUE = "store_true"
MESSAGE_CLASSES = {
    "human",
    "sync-request",
    "audit-receipt",
    "lock-command",
    "unlock-request",
    "unlock-grant",
    "unlock-grant-envelope-placeholder",
}


class MessageError(Exception):
    def __init__(self, code: str, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.code = code
        self.exit_code = exit_code


def b64e(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def b64d(data: str) -> bytes:
    return base64.urlsafe_b64decode((data + ("=" * (-len(data) % 4))).encode("ascii"))


def canonical(data: dict[str, Any]) -> bytes:
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode(ENCODING)


def vault_dir_from(value: str | None) -> Path:
    if value:
        return Path(value).expanduser()
    configured = os.environ.get("AIDEVOPS_VAULT_DIR")
    if configured:
        return Path(configured).expanduser()
    return Path.home() / ".config" / "aidevops" / "vault"


def private_write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(path.parent, 0o700)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding=ENCODING)
    os.chmod(tmp, 0o600)
    tmp.replace(path)


def public_write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding=ENCODING)
    tmp.replace(path)


def load_json(path: Path, code: str = "VAULT_MESSAGE_MISSING") -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding=ENCODING))
    except FileNotFoundError as exc:
        raise MessageError(code, f"Missing file: {path.name}", 2) from exc
    except json.JSONDecodeError as exc:
        raise MessageError("VAULT_MESSAGE_CORRUPTED", f"Invalid JSON: {path.name}", 3) from exc
    if not isinstance(data, dict):
        raise MessageError("VAULT_MESSAGE_CORRUPTED", f"Invalid JSON shape: {path.name}", 3)
    return data


def key_path(vault_dir: Path) -> Path:
    return vault_dir / KEY_FILE


def load_key(vault_dir: Path) -> dict[str, Any]:
    key = load_json(key_path(vault_dir), "VAULT_MESSAGE_UNINITIALIZED")
    if key.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise MessageError(ERR_KEY_CORRUPTED, "Unsupported message key schema", 3)
    return key


def public_descriptor(key: dict[str, Any]) -> dict[str, Any]:
    descriptor = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_DEVICE_ID: str(key[FIELD_DEVICE_ID]),
        FIELD_MAILBOX_ID: str(key[FIELD_MAILBOX_ID]),
        FIELD_SIGNING_PUBLIC_KEY: str(key[FIELD_SIGNING_PUBLIC_KEY]),
        FIELD_ENCRYPTION_PUBLIC_KEY: str(key[FIELD_ENCRYPTION_PUBLIC_KEY]),
        "message_classes": sorted(MESSAGE_CLASSES),
    }
    pq_seed = own_pq_signing_seed(key)
    if key.get(FIELD_KEM_PUBLIC_KEY):
        descriptor[FIELD_KEM_ALGORITHM] = KEM_ALGORITHM
        descriptor[FIELD_KEM_PUBLIC_KEY] = str(key[FIELD_KEM_PUBLIC_KEY])
        descriptor[FIELD_KEM_BINDING_SIGNATURE] = sign_payload(kem_binding(descriptor), str(key["signing_private_key"]))
        if pq_seed is not None:
            descriptor[FIELD_KEM_BINDING_PQ_SIGNATURE] = sign_pq_payload(kem_binding(descriptor), pq_seed, domain=PQ_DOMAIN_KEM_BINDING)
    if pq_seed is not None:
        descriptor[FIELD_PQ_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
        descriptor[FIELD_PQ_SIG_PUBLIC_KEY] = str(key[FIELD_PQ_SIG_PUBLIC_KEY])
        descriptor[FIELD_PQ_BINDING_SIGNATURE] = sign_payload(pq_signing_binding(descriptor), str(key["signing_private_key"]))
        descriptor[FIELD_PQ_BINDING_PQ_SIGNATURE] = sign_pq_payload(pq_signing_binding(descriptor), pq_seed, domain=PQ_DOMAIN_PQ_BINDING)
    return descriptor


def kem_binding(descriptor: dict[str, Any]) -> dict[str, Any]:
    """Statement, signed by the device Ed25519 key, that ties the ML-KEM key to the device identity.

    device_id and mailbox_id only hash the Ed25519 and X25519 keys, so without this
    signature a modified descriptor could swap in another ML-KEM key under the same ids.
    """
    return {
        "purpose": "aidevops-vault-device-kem-binding-v1",
        FIELD_DEVICE_ID: descriptor.get(FIELD_DEVICE_ID),
        FIELD_MAILBOX_ID: descriptor.get(FIELD_MAILBOX_ID),
        FIELD_SIGNING_PUBLIC_KEY: descriptor.get(FIELD_SIGNING_PUBLIC_KEY),
        FIELD_ENCRYPTION_PUBLIC_KEY: descriptor.get(FIELD_ENCRYPTION_PUBLIC_KEY),
        FIELD_KEM_ALGORITHM: descriptor.get(FIELD_KEM_ALGORITHM),
        FIELD_KEM_PUBLIC_KEY: descriptor.get(FIELD_KEM_PUBLIC_KEY),
    }


def pq_signing_binding(descriptor: dict[str, Any]) -> dict[str, Any]:
    """Dual-signed statement binding an ML-DSA-65 public key to the device identity."""
    return {
        "purpose": "aidevops-vault-device-pq-signing-binding-v1",
        FIELD_DEVICE_ID: descriptor.get(FIELD_DEVICE_ID),
        FIELD_MAILBOX_ID: descriptor.get(FIELD_MAILBOX_ID),
        FIELD_SIGNING_PUBLIC_KEY: descriptor.get(FIELD_SIGNING_PUBLIC_KEY),
        FIELD_ENCRYPTION_PUBLIC_KEY: descriptor.get(FIELD_ENCRYPTION_PUBLIC_KEY),
        FIELD_PQ_SIG_ALGORITHM: descriptor.get(FIELD_PQ_SIG_ALGORITHM),
        FIELD_PQ_SIG_PUBLIC_KEY: descriptor.get(FIELD_PQ_SIG_PUBLIC_KEY),
    }


def verify_recipient_identity(recipient: dict[str, Any]) -> None:
    signing_public = b64d(str(recipient.get(FIELD_SIGNING_PUBLIC_KEY, "")))
    encryption_public = b64d(str(recipient.get(FIELD_ENCRYPTION_PUBLIC_KEY, "")))
    if recipient.get(FIELD_DEVICE_ID) != hashlib.sha256(signing_public + encryption_public).hexdigest():
        raise MessageError(ERR_RECIPIENT_INVALID, "Recipient device id does not match its keys", 3)
    if recipient.get(FIELD_MAILBOX_ID) != hashlib.sha256(b"mailbox:" + encryption_public).hexdigest():
        raise MessageError(ERR_RECIPIENT_INVALID, "Recipient mailbox id does not match its key", 3)
    signature = recipient.get(FIELD_KEM_BINDING_SIGNATURE)
    if not isinstance(signature, str):
        raise MessageError(ERR_RECIPIENT_INVALID, "Recipient ML-KEM key is not signed by the device key", 3)
    verify_payload(kem_binding(recipient), signature, str(recipient[FIELD_SIGNING_PUBLIC_KEY]), ERR_RECIPIENT_INVALID)
    if recipient.get(FIELD_PQ_SIG_PUBLIC_KEY) is not None:
        kem_pq_sig = recipient.get(FIELD_KEM_BINDING_PQ_SIGNATURE)
        if not isinstance(kem_pq_sig, str):
            raise MessageError(ERR_RECIPIENT_INVALID, "Recipient ML-KEM key requires ML-DSA-65 binding signature", 3)
        verify_pq_payload(
            kem_binding(recipient),
            kem_pq_sig,
            str(recipient[FIELD_PQ_SIG_PUBLIC_KEY]),
            ERR_RECIPIENT_INVALID,
            domain=PQ_DOMAIN_KEM_BINDING,
        )


def require_pq_runtime() -> None:
    if hpke is None or MLKEM768PrivateKey is None or MLDSA65PrivateKey is None or MLDSA65PublicKey is None:
        raise MessageError(
            "VAULT_MESSAGE_PQ_UNAVAILABLE",
            "Post-quantum message crypto needs the managed Vault runtime (cryptography 50+); run aidevops setup and put it first on PATH",
            5,
        )


def pq_suite() -> Any:
    require_pq_runtime()
    return hpke.Suite(hpke.KEM.MLKEM768_X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.AES_256_GCM)


def new_kem_fields() -> dict[str, str]:
    require_pq_runtime()
    kem_key = MLKEM768PrivateKey.generate()
    return {
        FIELD_KEM_SEED: b64e(kem_key.private_bytes_raw()),
        FIELD_KEM_PUBLIC_KEY: b64e(kem_key.public_key().public_bytes_raw()),
    }


def new_pq_signing_fields() -> dict[str, str]:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.generate()
    return {
        FIELD_PQ_SIG_SEED: b64e(pq_key.private_bytes_raw()),
        FIELD_PQ_SIG_PUBLIC_KEY: b64e(pq_key.public_key().public_bytes_raw()),
    }


def own_pq_signing_seed(key: dict[str, Any]) -> str | None:
    seed_b64 = key.get(FIELD_PQ_SIG_SEED)
    pub_b64 = key.get(FIELD_PQ_SIG_PUBLIC_KEY)
    if seed_b64 is None and pub_b64 is None:
        return None
    if not isinstance(seed_b64, str) or not isinstance(pub_b64, str):
        raise MessageError(ERR_KEY_CORRUPTED, "ML-DSA-65 signing key fields are incomplete", 3)
    require_pq_runtime()
    try:
        seed = b64d(seed_b64)
        pq_key = MLDSA65PrivateKey.from_seed_bytes(seed)
    except ValueError as exc:
        raise MessageError(ERR_KEY_CORRUPTED, "ML-DSA-65 private seed is invalid", 3) from exc
    if len(seed) != MLDSA65_SEED_BYTES or b64e(pq_key.public_key().public_bytes_raw()) != pub_b64:
        raise MessageError(ERR_KEY_CORRUPTED, "ML-DSA-65 signing key pair does not match", 3)
    return seed_b64


def recipient_pq_public_key(recipient: dict[str, Any]) -> Any:
    """Return the recipient hybrid HPKE public key, or None for a legacy descriptor."""
    kem_public_b64 = recipient.get(FIELD_KEM_PUBLIC_KEY)
    if kem_public_b64 is None:
        return None
    if recipient.get(FIELD_KEM_ALGORITHM) != KEM_ALGORITHM or not isinstance(kem_public_b64, str):
        raise MessageError(ERR_RECIPIENT_INVALID, "Unsupported recipient key algorithm", 3)
    require_pq_runtime()
    kem_public = b64d(kem_public_b64)
    if len(kem_public) != MLKEM768_PUBLIC_BYTES:
        raise MessageError(ERR_RECIPIENT_INVALID, "Recipient ML-KEM public key has an invalid length", 3)
    verify_recipient_identity(recipient)
    x25519_public = X25519PublicKey.from_public_bytes(b64d(str(recipient[FIELD_ENCRYPTION_PUBLIC_KEY])))
    return hpke.MLKEM768X25519PublicKey(MLKEM768PublicKey.from_public_bytes(kem_public), x25519_public)


def own_pq_private_key(key: dict[str, Any]) -> Any:
    seed_b64 = key.get(FIELD_KEM_SEED)
    if not isinstance(seed_b64, str):
        raise MessageError("VAULT_MESSAGE_PQ_KEY_MISSING", "This device has no ML-KEM key; run vault-message-helper.sh upgrade", 3)
    require_pq_runtime()
    seed = b64d(seed_b64)
    if len(seed) != MLKEM768_SEED_BYTES:
        raise MessageError(ERR_KEY_CORRUPTED, "ML-KEM private seed has an invalid length", 3)
    kem_private = MLKEM768PrivateKey.from_seed_bytes(seed)
    if b64e(kem_private.public_key().public_bytes_raw()) != key.get(FIELD_KEM_PUBLIC_KEY):
        raise MessageError(ERR_KEY_CORRUPTED, "ML-KEM key pair does not match", 3)
    x25519_private = X25519PrivateKey.from_private_bytes(b64d(str(key[FIELD_ENCRYPTION_PRIVATE_KEY])))
    return hpke.MLKEM768X25519PrivateKey(kem_private, x25519_private)


def pq_info(message: dict[str, Any], recipient_mailbox_id: str) -> bytes:
    """HPKE info: binds the ciphertext to the signed header and the intended recipient.

    Including the sender signing key stops a relay from stripping the signature and
    re-signing the ciphertext as a different sender.
    """
    context = {
        FIELD_CLASS_HASH: message.get(FIELD_CLASS_HASH),
        FIELD_MESSAGE_ID: message.get(FIELD_MESSAGE_ID),
        FIELD_SENDER_DEVICE: message.get(FIELD_SENDER_DEVICE),
        FIELD_SENDER_MAILBOX_ID: message.get(FIELD_SENDER_MAILBOX_ID),
        "sender_public_key": message.get("sender_public_key"),
        FIELD_RECIPIENT_DEVICE: message.get(FIELD_RECIPIENT_DEVICE),
        FIELD_RECIPIENT_MAILBOX_ID: recipient_mailbox_id,
        FIELD_SEQUENCE: message.get(FIELD_SEQUENCE),
        FIELD_CREATED_AT: message.get(FIELD_CREATED_AT),
        FIELD_EXPIRES_AT: message.get(FIELD_EXPIRES_AT),
        FIELD_KEM_ALGORITHM: message.get(FIELD_KEM_ALGORITHM),
    }
    if message.get(FIELD_SIG_ALGORITHM) is not None:
        context[FIELD_SIG_ALGORITHM] = message.get(FIELD_SIG_ALGORITHM)
    return AAD_PQ + b"\n" + canonical(context)


def cmd_init(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    path = key_path(vault_dir)
    if path.exists() and not args.force:
        raise MessageError("VAULT_MESSAGE_KEY_EXISTS", "Vault message device key already exists", 2)
    signing_key = Ed25519PrivateKey.generate()
    encryption_key = X25519PrivateKey.generate()
    signing_public = signing_key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    encryption_public = encryption_key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    device_id = hashlib.sha256(signing_public + encryption_public).hexdigest()
    mailbox_id = hashlib.sha256(b"mailbox:" + encryption_public).hexdigest()
    payload = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_CREATED_AT: int(time.time()),
        FIELD_DEVICE_ID: device_id,
        FIELD_MAILBOX_ID: mailbox_id,
        "signing_private_key": b64e(signing_key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())),
        FIELD_SIGNING_PUBLIC_KEY: b64e(signing_public),
        FIELD_ENCRYPTION_PRIVATE_KEY: b64e(encryption_key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())),
        FIELD_ENCRYPTION_PUBLIC_KEY: b64e(encryption_public),
        FIELD_LAST_SEQUENCE: 0,
    }
    payload.update(new_kem_fields())
    payload.update(new_pq_signing_fields())
    private_write_json(path, payload)
    print(json.dumps(public_descriptor(payload), sort_keys=True))
    return 0


def cmd_upgrade(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    upgraded = False
    if key.get(FIELD_KEM_SEED):
        own_pq_private_key(key)
    elif key.get(FIELD_KEM_PUBLIC_KEY):
        # Peers already encrypt to this public key; silently replacing it would make
        # their messages undecryptable. Rotation must be an explicit re-init.
        raise MessageError(ERR_KEY_CORRUPTED, "ML-KEM public key exists without its private seed; restore the key file or re-run init --force and re-share the descriptor", 3)
    else:
        key.update(new_kem_fields())
        upgraded = True
    if own_pq_signing_seed(key) is None:
        key.update(new_pq_signing_fields())
        upgraded = True
    if not upgraded:
        print(json.dumps({"upgraded": False, "reason": "already-post-quantum"}, sort_keys=True))
        return 0
    private_write_json(key_path(vault_dir), key)
    print(json.dumps(public_descriptor(key), sort_keys=True))
    return 0


def cmd_public(args: argparse.Namespace) -> int:
    key = load_key(vault_dir_from(args.vault_dir))
    descriptor = public_descriptor(key)
    if args.output:
        public_write_json(Path(args.output), descriptor)
    else:
        print(json.dumps(descriptor, sort_keys=True))
    return 0


def sign_payload(payload: dict[str, Any], private_key_b64: str) -> str:
    signing_key = Ed25519PrivateKey.from_private_bytes(b64d(private_key_b64))
    return b64e(signing_key.sign(canonical(payload)))


def sign_pq_payload(payload: dict[str, Any], seed_b64: str, domain: bytes = PQ_DOMAIN_MESSAGE) -> str:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.from_seed_bytes(b64d(seed_b64))
    return b64e(pq_key.sign(domain + canonical(payload)))


def verify_payload(payload: dict[str, Any], signature: str, public_key_b64: str, code: str = "VAULT_MESSAGE_BAD_SIGNATURE") -> None:
    try:
        public_key = Ed25519PublicKey.from_public_bytes(b64d(public_key_b64))
        public_key.verify(b64d(signature), canonical(payload))
    except (InvalidSignature, ValueError) as exc:
        raise MessageError(code, "Vault message signature is invalid", 4) from exc


def verify_pq_payload(
    payload: dict[str, Any],
    signature: str,
    public_key_b64: str,
    code: str = "VAULT_MESSAGE_BAD_PQ_SIGNATURE",
    domain: bytes = PQ_DOMAIN_MESSAGE,
) -> None:
    require_pq_runtime()
    try:
        pub_bytes = b64d(public_key_b64)
        sig_bytes = b64d(signature)
        if len(pub_bytes) != MLDSA65_PUBLIC_BYTES or len(sig_bytes) != MLDSA65_SIG_BYTES:
            raise ValueError("length")
        MLDSA65PublicKey.from_public_bytes(pub_bytes).verify(sig_bytes, domain + canonical(payload))
    except (InvalidSignature, ValueError) as exc:
        raise MessageError(code, "Vault message ML-DSA-65 signature is invalid", 4) from exc


def derive_message_key(private_key: X25519PrivateKey, public_key: X25519PublicKey, message_id: str) -> bytes:
    shared = private_key.exchange(public_key)
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=message_id.encode(ENCODING), info=AAD).derive(shared)


def load_revoked(path_value: str | None) -> tuple[set[str], set[str]]:
    """Return (revoked device ids, revoked signing public keys as raw-byte hex)."""
    if not path_value:
        return set(), set()
    data = load_json(Path(path_value))
    revoked = data.get("revoked_devices", [])
    revoked_keys = data.get("revoked_signing_keys", [])
    if not isinstance(revoked, list) or not isinstance(revoked_keys, list):
        raise MessageError("VAULT_MESSAGE_REVOKED_INVALID", "Revoked device list is invalid", 3)
    try:
        key_hex = {b64d(str(item)).hex() for item in revoked_keys}
    except ValueError as exc:
        raise MessageError("VAULT_MESSAGE_REVOKED_INVALID", "Revoked signing key list is invalid", 3) from exc
    return {str(item) for item in revoked}, key_hex


def derive_device_id(signing_public_b64: str, encryption_public_b64: str) -> str:
    return hashlib.sha256(b64d(signing_public_b64) + b64d(encryption_public_b64)).hexdigest()


def derive_mailbox_id(encryption_public_b64: str) -> str:
    return hashlib.sha256(b"mailbox:" + b64d(encryption_public_b64)).hexdigest()


def _enforce_pinned_pq_upgrade(existing: dict[str, str], fields: dict[str, str]) -> None:
    if existing.get(FIELD_KEM_PUBLIC_KEY) and fields.get(FIELD_KEM_PUBLIC_KEY) != existing.get(FIELD_KEM_PUBLIC_KEY):
        raise MessageError(ERR_DOWNGRADE_REFUSED, "Refusing to downgrade or silently replace pinned ML-KEM key", 4)
    if existing.get(FIELD_PQ_SIG_PUBLIC_KEY) and fields.get(FIELD_PQ_SIG_PUBLIC_KEY) != existing.get(FIELD_PQ_SIG_PUBLIC_KEY):
        raise MessageError(ERR_DOWNGRADE_REFUSED, "Refusing to downgrade or silently replace pinned ML-DSA-65 key", 4)


def validate_descriptor(descriptor: dict[str, Any], error_code: str = "VAULT_MESSAGE_DESCRIPTOR_INVALID") -> dict[str, str]:
    """Check a public descriptor is well formed and its ids derive from its keys."""
    if descriptor.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise MessageError(error_code, "Unsupported device descriptor schema version", 3)
    try:
        names = (FIELD_DEVICE_ID, FIELD_MAILBOX_ID, FIELD_SIGNING_PUBLIC_KEY, FIELD_ENCRYPTION_PUBLIC_KEY)
        fields = {name: descriptor[name] for name in names}
        if not all(isinstance(value, str) for value in fields.values()):
            raise KeyError("type")
        if len(b64d(fields[FIELD_SIGNING_PUBLIC_KEY])) != 32 or len(b64d(fields[FIELD_ENCRYPTION_PUBLIC_KEY])) != 32:
            raise ValueError("length")
        if fields[FIELD_DEVICE_ID] != derive_device_id(fields[FIELD_SIGNING_PUBLIC_KEY], fields[FIELD_ENCRYPTION_PUBLIC_KEY]):
            raise ValueError("device")
        if fields[FIELD_MAILBOX_ID] != derive_mailbox_id(fields[FIELD_ENCRYPTION_PUBLIC_KEY]):
            raise ValueError("mailbox")
    except (KeyError, ValueError) as exc:
        raise MessageError(error_code, "Device descriptor is invalid or ids do not match its keys", 3) from exc
    kem_fields = (FIELD_KEM_PUBLIC_KEY, FIELD_KEM_ALGORITHM, FIELD_KEM_BINDING_SIGNATURE)
    present_kem = [field for field in kem_fields if field in descriptor and descriptor.get(field) is not None]
    if present_kem or any(field in descriptor for field in kem_fields):
        if len(present_kem) != len(kem_fields) or not all(isinstance(descriptor[field], str) for field in kem_fields):
            raise MessageError(error_code, "Device descriptor ML-KEM fields are incomplete", 3)
        if descriptor[FIELD_KEM_ALGORITHM] != KEM_ALGORITHM:
            raise MessageError(error_code, "Unsupported device ML-KEM algorithm", 3)
        try:
            kem_public = b64d(str(descriptor[FIELD_KEM_PUBLIC_KEY]))
        except ValueError as exc:
            raise MessageError(error_code, "Device ML-KEM public key is malformed", 3) from exc
        if len(kem_public) != MLKEM768_PUBLIC_BYTES:
            raise MessageError(error_code, "Device ML-KEM public key has an invalid length", 3)
        verify_payload(kem_binding(descriptor), str(descriptor[FIELD_KEM_BINDING_SIGNATURE]), fields[FIELD_SIGNING_PUBLIC_KEY], error_code)
        for field in kem_fields:
            fields[field] = str(descriptor[field])
    pq_sig_fields = (FIELD_PQ_SIG_ALGORITHM, FIELD_PQ_SIG_PUBLIC_KEY, FIELD_PQ_BINDING_SIGNATURE, FIELD_PQ_BINDING_PQ_SIGNATURE)
    has_any_pq_field = any(field in descriptor for field in (*pq_sig_fields, FIELD_KEM_BINDING_PQ_SIGNATURE))
    present_pq_sig = [field for field in pq_sig_fields if descriptor.get(field) is not None]
    if has_any_pq_field:
        if len(present_pq_sig) != len(pq_sig_fields) or not all(isinstance(descriptor[field], str) for field in pq_sig_fields):
            raise MessageError(error_code, "Device descriptor ML-DSA-65 fields are incomplete", 3)
        if descriptor[FIELD_PQ_SIG_ALGORITHM] != SIG_ALGORITHM_PQ:
            raise MessageError(error_code, "Unsupported device ML-DSA-65 signature algorithm", 3)
        try:
            pq_pub = b64d(str(descriptor[FIELD_PQ_SIG_PUBLIC_KEY]))
        except ValueError as exc:
            raise MessageError(error_code, "Device ML-DSA-65 public key is malformed", 3) from exc
        if len(pq_pub) != MLDSA65_PUBLIC_BYTES:
            raise MessageError(error_code, "Device ML-DSA-65 public key has an invalid length", 3)
        binding_doc = pq_signing_binding(descriptor)
        verify_payload(binding_doc, str(descriptor[FIELD_PQ_BINDING_SIGNATURE]), fields[FIELD_SIGNING_PUBLIC_KEY], error_code)
        verify_pq_payload(binding_doc, str(descriptor[FIELD_PQ_BINDING_PQ_SIGNATURE]), str(descriptor[FIELD_PQ_SIG_PUBLIC_KEY]), error_code, domain=PQ_DOMAIN_PQ_BINDING)
        for field in pq_sig_fields:
            fields[field] = str(descriptor[field])
        if present_kem:
            kem_pq_sig = descriptor.get(FIELD_KEM_BINDING_PQ_SIGNATURE)
            if not isinstance(kem_pq_sig, str):
                raise MessageError(error_code, "Device descriptor ML-KEM binding requires ML-DSA-65 signature", 3)
            verify_pq_payload(kem_binding(descriptor), kem_pq_sig, fields[FIELD_PQ_SIG_PUBLIC_KEY], error_code, domain=PQ_DOMAIN_KEM_BINDING)
            fields[FIELD_KEM_BINDING_PQ_SIGNATURE] = kem_pq_sig
    return fields


def load_trusted(vault_dir: Path) -> dict[str, dict[str, str]]:
    path = vault_dir / TRUSTED_FILE
    if not path.exists():
        return {}
    raw_doc = load_json(path)
    if raw_doc.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise MessageError("VAULT_MESSAGE_TRUSTED_INVALID", "Unsupported trusted device store schema", 3)
    devices = raw_doc.get("devices", {})
    if not isinstance(devices, dict):
        raise MessageError("VAULT_MESSAGE_TRUSTED_INVALID", "Trusted device store is invalid", 3)
    return {str(k): dict(v) for k, v in devices.items() if isinstance(v, dict)}


def cmd_trust(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    fields = validate_descriptor(load_json(Path(args.descriptor)))
    devices = load_trusted(vault_dir)
    existing = devices.get(fields[FIELD_DEVICE_ID])
    if existing is not None:
        _enforce_pinned_pq_upgrade(existing, fields)
    devices[fields[FIELD_DEVICE_ID]] = fields
    private_write_json(vault_dir / TRUSTED_FILE, {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, "devices": devices})
    print(json.dumps({FIELD_DEVICE_ID: fields[FIELD_DEVICE_ID], "trusted": True}, sort_keys=True))
    return 0


def authorize_sender(
    message: dict[str, Any],
    signature: str,
    trusted: dict[str, dict[str, str]],
    revoked: set[str],
    revoked_keys: set[str],
    pq_signature: Any = None,
    has_pq_sig_field: bool = False,
    require_pq_signatures: bool = False,
) -> dict[str, str]:
    """Authorize against pinned descriptors only; never trust message-supplied identity."""
    signing_b64 = str(message["sender_public_key"])
    encryption_b64 = str(message["sender_encryption_public_key"])
    try:
        device_id = derive_device_id(signing_b64, encryption_b64)
        signing_hex = b64d(signing_b64).hex()
    except ValueError as exc:
        raise MessageError("VAULT_MESSAGE_INVALID", "Sender keys are malformed", 3) from exc
    if device_id in revoked or signing_hex in revoked_keys or str(message.get(FIELD_SENDER_DEVICE, "")) in revoked:
        raise MessageError("VAULT_MESSAGE_REVOKED_DEVICE", "Vault message sender is revoked", 4)
    pinned = trusted.get(device_id)
    if (
        pinned is None
        or b64d(pinned[FIELD_SIGNING_PUBLIC_KEY]).hex() != signing_hex
        or b64d(pinned[FIELD_ENCRYPTION_PUBLIC_KEY]) != b64d(encryption_b64)
        or message.get(FIELD_SENDER_DEVICE) != device_id
    ):
        raise MessageError("VAULT_MESSAGE_UNTRUSTED_SENDER", "Vault message sender is not a pinned trusted device", 4)
    pinned_pq_key = pinned.get(FIELD_PQ_SIG_PUBLIC_KEY)
    if pinned_pq_key and b64d(pinned_pq_key).hex() in revoked_keys:
        raise MessageError("VAULT_MESSAGE_REVOKED_DEVICE", "Vault message sender ML-DSA-65 key is revoked", 4)
    sig_alg = message.get(FIELD_SIG_ALGORITHM)
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise MessageError(ERR_UNSUPPORTED, "Unsupported Vault message signature algorithm", 3)
    verify_payload(message, signature, pinned[FIELD_SIGNING_PUBLIC_KEY])
    must_verify_pq = require_pq_signatures or bool(pinned_pq_key) or sig_alg == SIG_ALGORITHM_PQ or has_pq_sig_field
    if must_verify_pq:
        if not pinned_pq_key:
            raise MessageError("VAULT_MESSAGE_PQ_SIGNATURE_REQUIRED", "Pinned sender has no ML-DSA-65 key; re-trust upgraded descriptor", 4)
        if sig_alg != SIG_ALGORITHM_PQ or not isinstance(pq_signature, str):
            raise MessageError("VAULT_MESSAGE_PQ_SIGNATURE_REQUIRED", "Post-quantum ML-DSA-65 signature is required for this sender", 4)
        verify_pq_payload(message, pq_signature, pinned_pq_key, domain=PQ_DOMAIN_MESSAGE)
    return pinned


def ensure_transport_available(transport: str) -> None:
    if transport == "git":
        return
    if transport == "simplex":
        adapter = os.environ.get("AIDEVOPS_VAULT_SIMPLEX_ADAPTER")
        if not adapter or not shutil.which(adapter):
            raise MessageError("VAULT_MESSAGE_SIMPLEX_UNAVAILABLE", "SimpleX adapter is unavailable; message was not sent", 6)
        return
    raise MessageError("VAULT_MESSAGE_TRANSPORT_UNKNOWN", "Unknown Vault message transport", 2)


def cmd_send(args: argparse.Namespace) -> int:
    ensure_transport_available(args.transport)
    if args.message_class not in MESSAGE_CLASSES:
        raise MessageError("VAULT_MESSAGE_CLASS_INVALID", "Unsupported Vault message class", 2)
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    recipient = load_json(Path(args.recipient))
    validated_recipient = validate_descriptor(recipient, ERR_RECIPIENT_INVALID)
    pinned_recipient = load_trusted(vault_dir).get(validated_recipient[FIELD_DEVICE_ID])
    if pinned_recipient is not None:
        _enforce_pinned_pq_upgrade(pinned_recipient, validated_recipient)
    body = Path(args.body_file).read_bytes()
    message_id = secrets.token_hex(32)
    sequence = int(key.get(FIELD_LAST_SEQUENCE, 0)) + 1
    pad_bytes = max(0, int(args.pad_bytes))
    plaintext = {
        FIELD_CLASS: args.message_class,
        FIELD_BODY: b64e(body),
        "padding": b64e(secrets.token_bytes(pad_bytes)) if pad_bytes else "",
    }
    recipient_pq_public = recipient_pq_public_key(recipient)
    # A remote lock carries no secret and must still reach a device that has not
    # upgraded yet, so it is the one class that falls back without an override.
    legacy_allowed = args.allow_legacy_recipient or args.message_class in LEGACY_TOLERANT_CLASSES
    if recipient_pq_public is None and not legacy_allowed:
        raise MessageError(
            "VAULT_MESSAGE_RECIPIENT_NOT_PQ",
            "Recipient descriptor has no ML-KEM key; ask the recipient to run upgrade and re-share it, or pass --allow-legacy-recipient",
            3,
        )
    message = {
        FIELD_SCHEMA_VERSION: MESSAGE_SCHEMA_PQ if recipient_pq_public is not None else SCHEMA_VERSION,
        FIELD_MESSAGE_ID: message_id,
        FIELD_CLASS_HASH: hashlib.sha256(args.message_class.encode(ENCODING)).hexdigest(),
        FIELD_SENDER_DEVICE: str(key[FIELD_DEVICE_ID]),
        FIELD_SENDER_MAILBOX_ID: str(key[FIELD_MAILBOX_ID]),
        "sender_public_key": str(key[FIELD_SIGNING_PUBLIC_KEY]),
        "sender_encryption_public_key": str(key[FIELD_ENCRYPTION_PUBLIC_KEY]),
        FIELD_RECIPIENT_DEVICE: str(recipient["device_id"]),
        FIELD_RECIPIENT_MAILBOX_ID: str(recipient[FIELD_MAILBOX_ID]),
        FIELD_SEQUENCE: sequence,
        FIELD_CREATED_AT: int(time.time()),
        FIELD_EXPIRES_AT: int(args.expires_at) if args.expires_at else None,
    }
    pq_seed = own_pq_signing_seed(key)
    if pq_seed is not None:
        message[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
    if recipient_pq_public is not None:
        message[FIELD_KEM_ALGORITHM] = KEM_ALGORITHM
        info = pq_info(message, str(recipient[FIELD_MAILBOX_ID]))
        message["ciphertext"] = b64e(pq_suite().encrypt(canonical(plaintext), recipient_pq_public, info=info))
    else:
        print("[WARN] Sending with classical X25519 only: recipient has no ML-KEM key", file=sys.stderr)
        sender_private = X25519PrivateKey.from_private_bytes(b64d(str(key[FIELD_ENCRYPTION_PRIVATE_KEY])))
        recipient_public = X25519PublicKey.from_public_bytes(b64d(str(recipient[FIELD_ENCRYPTION_PUBLIC_KEY])))
        nonce = secrets.token_bytes(12)
        ciphertext = AESGCM(derive_message_key(sender_private, recipient_public, message_id)).encrypt(nonce, canonical(plaintext), AAD)
        message["nonce"] = b64e(nonce)
        message["ciphertext"] = b64e(ciphertext)
    envelope: dict[str, Any] = {FIELD_MESSAGE: message, "signature": sign_payload(message, str(key["signing_private_key"]))}
    if pq_seed is not None:
        envelope[FIELD_PQ_SIGNATURE] = sign_pq_payload(message, pq_seed)
    outbox_dir = vault_dir / LOCAL_OUTBOX_DIR
    message_file = outbox_dir / f"{message_id}.json"
    public_write_json(message_file, envelope)
    if args.transport == "git":
        subprocess.run(["bash", args.git_helper, "stage-message", ARG_REPO, args.repo, "--message", str(message_file)], check=True, stdout=subprocess.PIPE, text=True)
    else:
        subprocess.run([os.environ["AIDEVOPS_VAULT_SIMPLEX_ADAPTER"], "send", str(message_file)], check=True)
    outbox = load_json(vault_dir / OUTBOX_FILE) if (vault_dir / OUTBOX_FILE).exists() else {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_MESSAGES: {}}
    messages = dict(outbox.get(FIELD_MESSAGES, {}))
    messages[message_id] = {FIELD_CLASS: args.message_class, FIELD_RECIPIENT_MAILBOX_ID: str(recipient[FIELD_MAILBOX_ID]), FIELD_CREATED_AT: message[FIELD_CREATED_AT], "acked": False}
    private_write_json(vault_dir / OUTBOX_FILE, {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_MESSAGES: messages})
    key[FIELD_LAST_SEQUENCE] = sequence
    private_write_json(key_path(vault_dir), key)
    print(message_id)
    return 0


def local_unlocked() -> bool:
    return os.environ.get("AIDEVOPS_VAULT_MESSAGE_UNLOCKED") == "1"


def load_replay(vault_dir: Path) -> dict[str, Any]:
    path = vault_dir / REPLAY_FILE
    if not path.exists():
        return {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_MESSAGES: {}}
    return load_json(path)


def require_message_string_fields(message: dict[str, Any], fields: tuple[str, ...]) -> None:
    for field in fields:
        if field not in message or not isinstance(message[field], str):
            raise MessageError("VAULT_MESSAGE_INVALID", f"Message is missing or has invalid field: {field}", 3)


def message_schema(message: dict[str, Any]) -> int:
    schema = message.get(FIELD_SCHEMA_VERSION)
    if schema == MESSAGE_SCHEMA_PQ:
        if message.get(FIELD_KEM_ALGORITHM) != KEM_ALGORITHM:
            raise MessageError(ERR_UNSUPPORTED, "Unsupported Vault message key algorithm", 3)
        require_message_string_fields(message, (FIELD_MESSAGE_ID, "sender_public_key", "sender_encryption_public_key", "ciphertext"))
        return MESSAGE_SCHEMA_PQ
    if schema == SCHEMA_VERSION:
        require_message_string_fields(message, (FIELD_MESSAGE_ID, "sender_public_key", "sender_encryption_public_key", "nonce", "ciphertext"))
        return SCHEMA_VERSION
    raise MessageError(ERR_UNSUPPORTED, "Unsupported Vault message schema", 3)


def decrypt_message(key: dict[str, Any], message: dict[str, Any]) -> dict[str, Any]:
    if message_schema(message) == MESSAGE_SCHEMA_PQ:
        info = pq_info(message, str(key[FIELD_MAILBOX_ID]))
        try:
            plaintext = pq_suite().decrypt(b64d(str(message["ciphertext"])), own_pq_private_key(key), info=info)
        except MessageError:
            raise
        except Exception as exc:
            raise MessageError("VAULT_MESSAGE_DECRYPT_FAILED", "Vault message could not be decrypted for this device", 4) from exc
        return json.loads(plaintext.decode(ENCODING))
    recipient_private = X25519PrivateKey.from_private_bytes(b64d(str(key[FIELD_ENCRYPTION_PRIVATE_KEY])))
    sender_public = X25519PublicKey.from_public_bytes(b64d(str(message["sender_encryption_public_key"])))
    plaintext = AESGCM(derive_message_key(recipient_private, sender_public, str(message[FIELD_MESSAGE_ID]))).decrypt(
        b64d(str(message["nonce"])), b64d(str(message["ciphertext"])), AAD
    )
    return json.loads(plaintext.decode(ENCODING))


def legacy_authenticated(encrypted_dir: Path, entry: Any, pinned: dict[str, Any], trusted: Any, revoked: Any, revoked_keys: Any) -> bool:
    """True only if the legacy entry's stored envelope verifies to the same pinned signing key."""
    if not isinstance(entry, dict) or not isinstance(entry.get(FIELD_PATH), str):
        return False
    try:
        root = encrypted_dir.resolve()
        path = (encrypted_dir / entry[FIELD_PATH]).resolve()
        if root not in path.parents or not path.is_file():
            return False
        stored = load_json(path)
        stored_message = stored.get(FIELD_MESSAGE)
        stored_signature = stored.get("signature")
        if not isinstance(stored_message, dict) or not isinstance(stored_signature, str):
            return False
        stored_pinned = authorize_sender(
            stored_message,
            stored_signature,
            trusted,
            revoked,
            revoked_keys,
            pq_signature=stored.get(FIELD_PQ_SIGNATURE),
            has_pq_sig_field=FIELD_PQ_SIGNATURE in stored,
        )
    except Exception:  # any parse/verification failure means unauthenticated
        return False
    return stored_pinned[FIELD_SIGNING_PUBLIC_KEY] == pinned[FIELD_SIGNING_PUBLIC_KEY]


def cmd_receive(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    encrypted_dir = vault_dir / LOCAL_ENCRYPTED_DIR
    encrypted_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(encrypted_dir, 0o700)
    subprocess.run(["bash", args.git_helper, "collect-messages", ARG_REPO, args.repo, "--mailbox-id", str(key[FIELD_MAILBOX_ID]), "--output", str(encrypted_dir)], check=True, stdout=subprocess.PIPE, text=True)
    revoked, revoked_keys = load_revoked(args.revoked_devices)
    trusted = load_trusted(vault_dir)
    replay = load_replay(vault_dir)
    seen = dict(replay.get(FIELD_MESSAGES, {}))
    inbox = load_json(vault_dir / INBOX_FILE) if (vault_dir / INBOX_FILE).exists() else {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_ENCRYPTED: {}, FIELD_DECRYPTED: {}}
    encrypted = dict(inbox.get(FIELD_ENCRYPTED, {}))
    decrypted = dict(inbox.get(FIELD_DECRYPTED, {}))
    now = int(time.time())
    received = 0
    decrypted_count = 0
    deferred_error: MessageError | None = None
    authorized_keys: list[str] = []
    for message_file in sorted(encrypted_dir.glob("*.json")):
        envelope = load_json(message_file)
        message = envelope.get(FIELD_MESSAGE)
        if not isinstance(message, dict):
            raise MessageError("VAULT_MESSAGE_INVALID", "Vault message envelope is invalid", 3)
        schema = message_schema(message)
        signature = envelope.get("signature")
        if not isinstance(signature, str):
            raise MessageError("VAULT_MESSAGE_INVALID", "Message is missing or has invalid field: signature", 3)
        try:
            pinned = authorize_sender(
                message,
                signature,
                trusted,
                revoked,
                revoked_keys,
                pq_signature=envelope.get(FIELD_PQ_SIGNATURE),
                has_pq_sig_field=FIELD_PQ_SIGNATURE in envelope,
                require_pq_signatures=bool(args.require_pq_signatures),
            )
        except MessageError as exc:
            # Unauthorized messages never touch the replay cache or inbox, and must not
            # block genuine messages; report the first failure after processing the rest.
            deferred_error = deferred_error or exc
            continue
        message_id = str(message[FIELD_MESSAGE_ID])
        sender = pinned[FIELD_DEVICE_ID]
        replay_key = f"{pinned[FIELD_SIGNING_PUBLIC_KEY]}:{message_id}"
        stored_file = encrypted_dir / "authorized" / f"{hashlib.sha256(replay_key.encode(ENCODING)).hexdigest()}.json"
        # Migrate only entries tied to this authorized sender, never an ID alone.
        # A legacy sender_device is attacker-supplied; require the stored original
        # envelope to authenticate to this same pinned signing key before migrating.
        if legacy_authenticated(encrypted_dir, encrypted.get(message_id), pinned, trusted, revoked, revoked_keys):
            legacy = seen.get(message_id)
            if isinstance(legacy, dict) and legacy.get(FIELD_SENDER_DEVICE) == sender:
                seen.setdefault(replay_key, seen.pop(message_id))
            for entries in (encrypted, decrypted):
                legacy_entry = entries.get(message_id)
                if isinstance(legacy_entry, dict) and legacy_entry.get(FIELD_SENDER_DEVICE) == sender:
                    entries.setdefault(replay_key, {**entries.pop(message_id), FIELD_MESSAGE_ID: message_id})
                    if entries is encrypted:
                        private_write_json(stored_file, envelope)
                        entries[replay_key][FIELD_PATH] = str(stored_file.relative_to(encrypted_dir))
        authorized_keys.append(replay_key)
        if replay_key in seen:
            continue
        expires_at = message.get(FIELD_EXPIRES_AT)
        if expires_at is not None and int(expires_at) < now:
            raise MessageError("VAULT_MESSAGE_EXPIRED", "Vault message is expired", 4)
        # Preserve the envelope even if collection later reuses the message-id filename.
        private_write_json(stored_file, envelope)
        encrypted[replay_key] = {
            FIELD_MESSAGE_ID: message_id,
            "class_hash": message.get(FIELD_CLASS_HASH),
            FIELD_SENDER_DEVICE: sender,
            FIELD_SENDER_MAILBOX_ID: pinned[FIELD_MAILBOX_ID],
            FIELD_CREATED_AT: message.get(FIELD_CREATED_AT),
            FIELD_PATH: str(stored_file.relative_to(encrypted_dir)),
            "post_quantum": schema == MESSAGE_SCHEMA_PQ,
            "post_quantum_signed": message.get(FIELD_SIG_ALGORITHM) == SIG_ALGORITHM_PQ,
        }
        if local_unlocked():
            payload = decrypt_message(key, message)
            decrypted[replay_key] = {FIELD_MESSAGE_ID: message_id, FIELD_CLASS: payload.get(FIELD_CLASS), FIELD_BODY: payload.get(FIELD_BODY), FIELD_SENDER_DEVICE: sender, "decrypted_at": now}
            decrypted_count += 1
        seen[replay_key] = {FIELD_SENDER_DEVICE: sender, "received_at": now}
        received += 1
    private_write_json(vault_dir / INBOX_FILE, {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_ENCRYPTED: encrypted, FIELD_DECRYPTED: decrypted})
    private_write_json(vault_dir / REPLAY_FILE, {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_MESSAGES: seen})
    print(json.dumps({"received": received, FIELD_DECRYPTED: decrypted_count, "locked": not local_unlocked(), "authorized": sorted(set(authorized_keys))}, sort_keys=True))
    if deferred_error is not None:
        if not args.allow_rejected or not received:
            raise deferred_error
        print(f"{deferred_error.code}: {deferred_error}", file=sys.stderr)
    return 0


def cmd_inbox(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    inbox = load_json(vault_dir / INBOX_FILE) if (vault_dir / INBOX_FILE).exists() else {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_ENCRYPTED: {}, FIELD_DECRYPTED: {}}
    encrypted = dict(inbox.get(FIELD_ENCRYPTED, {}))
    decrypted = dict(inbox.get(FIELD_DECRYPTED, {}))
    summary = {"encrypted_count": len(encrypted), "decrypted_count": len(decrypted), "locked": not local_unlocked()}
    print(json.dumps(summary, sort_keys=True) if args.json else f"encrypted={summary['encrypted_count']} decrypted={summary['decrypted_count']} locked={str(summary['locked']).lower()}")
    return 0


def cmd_outbox(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    outbox = load_json(vault_dir / OUTBOX_FILE) if (vault_dir / OUTBOX_FILE).exists() else {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_MESSAGES: {}}
    print(json.dumps(outbox, sort_keys=True) if args.json else f"messages={len(dict(outbox.get(FIELD_MESSAGES, {})))}")
    return 0


def cmd_ack(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    inbox = load_json(vault_dir / INBOX_FILE)
    encrypted = dict(inbox.get(FIELD_ENCRYPTED, {}))
    matches = [entry for identity, entry in encrypted.items()
               if entry.get(FIELD_MESSAGE_ID, identity) == args.message_id
               and (not args.sender_device or entry.get(FIELD_SENDER_DEVICE) == args.sender_device)]
    if not matches:
        raise MessageError("VAULT_MESSAGE_ACK_UNKNOWN", "Cannot acknowledge an unknown message", 2)
    if len(matches) != 1:
        raise MessageError("VAULT_MESSAGE_ACK_AMBIGUOUS", "Select a sender device for this message id", 2)
    ack_id = secrets.token_hex(32)
    ack = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "ack_id": ack_id,
        FIELD_MESSAGE_ID: args.message_id,
        FIELD_SENDER_DEVICE: str(key[FIELD_DEVICE_ID]),
        FIELD_SENDER_MAILBOX_ID: str(key[FIELD_MAILBOX_ID]),
        FIELD_RECIPIENT_MAILBOX_ID: str(matches[0].get(FIELD_SENDER_MAILBOX_ID, "")),
        "status": "received",
        FIELD_CREATED_AT: int(time.time()),
    }
    if len(str(ack[FIELD_RECIPIENT_MAILBOX_ID])) != 64:
        raise MessageError("VAULT_MESSAGE_ACK_INVALID", "Cannot acknowledge message without an opaque sender mailbox", 3)
    pq_seed = own_pq_signing_seed(key)
    if pq_seed is not None:
        ack[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
    envelope: dict[str, Any] = {"ack": ack, "signature": sign_payload(ack, str(key["signing_private_key"]))}
    if pq_seed is not None:
        envelope[FIELD_PQ_SIGNATURE] = sign_pq_payload(ack, pq_seed, domain=PQ_DOMAIN_ACK)
    ack_dir = vault_dir / LOCAL_ACK_DIR
    ack_file = ack_dir / f"{ack_id}.json"
    public_write_json(ack_file, envelope)
    subprocess.run(["bash", args.git_helper, "stage-ack", ARG_REPO, args.repo, "--ack", str(ack_file)], check=True, stdout=subprocess.PIPE, text=True)
    print(ack_id)
    return 0


def cmd_prune(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    before = int(args.before or time.time())
    removed = 0
    for directory_name in (LOCAL_ENCRYPTED_DIR, f"{LOCAL_ENCRYPTED_DIR}/authorized", LOCAL_OUTBOX_DIR, LOCAL_ACK_DIR):
        directory = vault_dir / directory_name
        if not directory.exists():
            continue
        for path in directory.glob("*.json"):
            if int(path.stat().st_mtime) < before:
                path.unlink()
                removed += 1
    print(json.dumps({"removed": removed}, sort_keys=True))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="vault-message-helper.sh")
    sub = parser.add_subparsers(dest="command", required=True)
    init_p = sub.add_parser("init")
    init_p.add_argument(ARG_VAULT_DIR)
    init_p.add_argument("--force", action=ACTION_STORE_TRUE)
    init_p.set_defaults(func=cmd_init)
    upgrade_p = sub.add_parser("upgrade")
    upgrade_p.add_argument(ARG_VAULT_DIR)
    upgrade_p.set_defaults(func=cmd_upgrade)
    public_p = sub.add_parser("public")
    public_p.add_argument(ARG_VAULT_DIR)
    public_p.add_argument("--output")
    public_p.set_defaults(func=cmd_public)
    trust_p = sub.add_parser("trust")
    trust_p.add_argument(ARG_VAULT_DIR)
    trust_p.add_argument("--descriptor", required=True)
    trust_p.set_defaults(func=cmd_trust)
    send_p = sub.add_parser("send")
    send_p.add_argument(ARG_VAULT_DIR)
    send_p.add_argument("--recipient", required=True)
    send_p.add_argument("--class", dest="message_class", required=True)
    send_p.add_argument("--body-file", required=True)
    send_p.add_argument(ARG_REPO, required=True)
    send_p.add_argument("--transport", choices=["git", "simplex"], default="git")
    send_p.add_argument("--expires-at")
    send_p.add_argument("--pad-bytes", default="0")
    send_p.add_argument("--allow-legacy-recipient", action=ACTION_STORE_TRUE)
    send_p.set_defaults(func=cmd_send)
    receive_p = sub.add_parser("receive")
    receive_p.add_argument(ARG_VAULT_DIR)
    receive_p.add_argument(ARG_REPO, required=True)
    receive_p.add_argument("--revoked-devices")
    receive_p.add_argument("--allow-rejected", action=ACTION_STORE_TRUE)
    receive_p.add_argument("--require-pq-signatures", action=ACTION_STORE_TRUE)
    receive_p.set_defaults(func=cmd_receive)
    inbox_p = sub.add_parser("inbox")
    inbox_p.add_argument(ARG_VAULT_DIR)
    inbox_p.add_argument("--json", action=ACTION_STORE_TRUE)
    inbox_p.set_defaults(func=cmd_inbox)
    outbox_p = sub.add_parser("outbox")
    outbox_p.add_argument(ARG_VAULT_DIR)
    outbox_p.add_argument("--json", action=ACTION_STORE_TRUE)
    outbox_p.set_defaults(func=cmd_outbox)
    ack_p = sub.add_parser("ack")
    ack_p.add_argument(ARG_VAULT_DIR)
    ack_p.add_argument("--message-id", required=True)
    ack_p.add_argument("--sender-device")
    ack_p.add_argument(ARG_REPO, required=True)
    ack_p.set_defaults(func=cmd_ack)
    prune_p = sub.add_parser("prune")
    prune_p.add_argument(ARG_VAULT_DIR)
    prune_p.add_argument("--before")
    prune_p.set_defaults(func=cmd_prune)
    return parser


def main() -> int:
    command = sys.argv[1]
    git_helper = sys.argv[2]
    args = build_parser().parse_args([command] + sys.argv[3:])
    args.git_helper = git_helper
    try:
        return int(args.func(args))
    except MessageError as exc:
        print(f"{exc.code}: {exc}", file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
PY
		;;
	*)
		printf '%s\n' "[ERROR] Unknown Vault message command: $command_name" >&2
		exit 2
		;;
esac
