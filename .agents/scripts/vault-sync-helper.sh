#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

resolve_sync_python() {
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
Usage: vault-sync-helper.sh <command> [options]

Commands:
  init [vault directory option] [--force]
      Create a local sync device key file (Ed25519 + ML-DSA-65) with 0600 permissions.
  upgrade [vault directory option]
      Add an ML-DSA-65 signing key to an existing classical sync device key without changing device_id.
  export --collection NAME --namespace NAME --entry NAME --output FILE [vault directory option] [--pad-bytes N]
      Export one encrypted Vault entry as an append-only dual-signed sync record.
  import --input FILE [vault directory option] [--revoked-devices FILE] [--trusted-devices FILE] [--require-pq-signatures]
      Verify (Ed25519 + ML-DSA-65 with anti-downgrade ratchet), decrypt, and stage one sync record.
  rekey
      Delegate to vault-helper.sh change-passphrase; passphrases stay in TTY prompts.

The helper never accepts passphrases in arguments or environment variables. Git,
object storage, and message relays are untrusted transports; records contain only
opaque ids, hashes, signatures, padding, and ciphertext.
EOF
	exit 0
fi

command_name="${1-}"
shift || true

case "$command_name" in
	init | upgrade | export | import)
		SYNC_PYTHON="$(resolve_sync_python)" || exit 1
		"$SYNC_PYTHON" - "$command_name" "$@" <<'PY'
from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import hmac
import json
import os
import secrets
import sys
import time
from pathlib import Path
from typing import Any

from cryptography.exceptions import InvalidSignature
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat, PublicFormat

try:
    from cryptography.hazmat.primitives.asymmetric.mldsa import MLDSA65PrivateKey, MLDSA65PublicKey
except ImportError:
    MLDSA65PrivateKey = None
    MLDSA65PublicKey = None


SCHEMA_VERSION = 1
SIG_ALGORITHM_PQ = "ed25519+ml-dsa-65"
MLDSA65_SEED_BYTES = 32
MLDSA65_PUBLIC_BYTES = 1952
MLDSA65_SIG_BYTES = 3309
PQ_SIG_DOMAIN = b"aidevops-vault-sync-mldsa65-v1\n"
ARG_VAULT_DIR = "--vault-dir"
ENCODING = "utf-8"
KEY_FILE = "sync-device.json"
MANIFEST_FILE = "sync-manifest.json"
INBOX_FILE = "sync-inbox.json"
NONCE_LEN = 12
FIELD_AUTHOR_DEVICE = "author_device"
FIELD_AUTHOR_PQ_PUBLIC_KEY = "author_pq_public_key"
FIELD_COLLECTION = "collection"
FIELD_CONTENT_HASH = "content_hash"
FIELD_DEVICE_ID = "device_id"
FIELD_DEVICE_PQ_KEYS = "device_pq_keys"
FIELD_DEVICE_SEQUENCES = "device_sequences"
FIELD_ENTRY = "entry"
FIELD_IMPORTED_RECORDS = "imported_records"
FIELD_LAST_SEQUENCE = "last_sequence"
FIELD_NAMESPACE_HASH = "namespace_hash"
FIELD_PQ_SIGNATURE = "pq_signature"
FIELD_PQ_SIGNING_PRIVATE_SEED = "pq_signing_private_seed"
FIELD_PQ_SIGNING_PUBLIC_KEY = "pq_signing_public_key"
FIELD_RECORDS = "records"
FIELD_SCHEMA_VERSION = "schema_version"
FIELD_SEQUENCE = "sequence"
FIELD_SIG_ALGORITHM = "signature_algorithm"
FIELD_MANIFEST_MAC = "manifest_mac"
FIELD_PQ_SIGNED = "pq_signed"
FIELD_SIGNING_PRIVATE_KEY = "signing_private_key"
FIELD_TRANSPORT_KEY = "transport_key"
ERR_KEY_CORRUPTED = "VAULT_SYNC_KEY_CORRUPTED"
ERR_TRUSTED_INVALID = "VAULT_SYNC_TRUSTED_INVALID"
ERR_MANIFEST_CORRUPTED = "VAULT_SYNC_MANIFEST_CORRUPTED"
MANIFEST_MAC_DOMAIN = b"aidevops-vault-sync-manifest-v1\n"


class SyncError(Exception):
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


def sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode(ENCODING)).hexdigest()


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
    payload = (json.dumps(data, indent=2, sort_keys=True) + "\n").encode(ENCODING)
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(tmp, flags, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(payload)
    tmp.replace(path)


def load_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding=ENCODING))
    except FileNotFoundError as exc:
        raise SyncError("VAULT_SYNC_MISSING", f"Missing file: {path.name}", 2) from exc
    except json.JSONDecodeError as exc:
        raise SyncError("VAULT_SYNC_CORRUPTED", f"Invalid JSON: {path.name}", 3) from exc
    if not isinstance(data, dict):
        raise SyncError("VAULT_SYNC_CORRUPTED", f"Invalid JSON shape: {path.name}", 3)
    return data


def key_path(vault_dir: Path) -> Path:
    return vault_dir / KEY_FILE


def load_key(vault_dir: Path) -> dict[str, Any]:
    key = load_json(key_path(vault_dir))
    if key.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise SyncError(ERR_KEY_CORRUPTED, "Unsupported sync key schema", 3)
    return key


def require_pq_runtime() -> None:
    if MLDSA65PrivateKey is None or MLDSA65PublicKey is None:
        raise SyncError(
            "VAULT_SYNC_PQ_UNAVAILABLE",
            "Post-quantum sync signatures require the managed Vault runtime (cryptography 50+)",
            5,
        )


def new_pq_fields() -> dict[str, str]:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.generate()
    return {
        FIELD_PQ_SIGNING_PRIVATE_SEED: b64e(pq_key.private_bytes_raw()),
        FIELD_PQ_SIGNING_PUBLIC_KEY: b64e(pq_key.public_key().public_bytes_raw()),
    }


def own_pq_seed(key: dict[str, Any]) -> str | None:
    seed_b64 = key.get(FIELD_PQ_SIGNING_PRIVATE_SEED)
    pub_b64 = key.get(FIELD_PQ_SIGNING_PUBLIC_KEY)
    if seed_b64 is None and pub_b64 is None:
        return None
    if not isinstance(seed_b64, str) or not isinstance(pub_b64, str):
        raise SyncError(ERR_KEY_CORRUPTED, "Vault sync ML-DSA-65 key fields are incomplete", 3)
    require_pq_runtime()
    try:
        seed = b64d(seed_b64)
        pq_key = MLDSA65PrivateKey.from_seed_bytes(seed)
    except (binascii.Error, ValueError) as exc:
        raise SyncError(ERR_KEY_CORRUPTED, "Vault sync ML-DSA-65 private seed is invalid", 3) from exc
    if len(seed) != MLDSA65_SEED_BYTES or b64e(pq_key.public_key().public_bytes_raw()) != pub_b64:
        raise SyncError(ERR_KEY_CORRUPTED, "Vault sync ML-DSA-65 key pair does not match", 3)
    return seed_b64


def cmd_init(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    path = key_path(vault_dir)
    if path.exists() and not args.force:
        raise SyncError("VAULT_SYNC_KEY_EXISTS", "Vault sync device key already exists", 2)
    signing_key = Ed25519PrivateKey.generate()
    public_key = signing_key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    device_id = hashlib.sha256(public_key).hexdigest()
    payload = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "created_at": int(time.time()),
        FIELD_DEVICE_ID: device_id,
        FIELD_SIGNING_PRIVATE_KEY: b64e(signing_key.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())),
        "signing_public_key": b64e(public_key),
        FIELD_TRANSPORT_KEY: b64e(secrets.token_bytes(32)),
        FIELD_LAST_SEQUENCE: 0,
    }
    payload.update(new_pq_fields())
    private_write_json(path, payload)
    print(f"Vault sync device initialized: {device_id[:16]}")
    return 0


def cmd_upgrade(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    if own_pq_seed(key) is not None:
        print(json.dumps({"upgraded": False, "reason": "already-post-quantum", FIELD_DEVICE_ID: key[FIELD_DEVICE_ID]}, sort_keys=True))
        return 0
    key.update(new_pq_fields())
    private_write_json(key_path(vault_dir), key)
    print(json.dumps({"upgraded": True, FIELD_DEVICE_ID: key[FIELD_DEVICE_ID], FIELD_PQ_SIGNING_PUBLIC_KEY: key[FIELD_PQ_SIGNING_PUBLIC_KEY]}, sort_keys=True))
    return 0


def read_store_entry(vault_dir: Path, entry: str) -> dict[str, Any]:
    store = load_json(vault_dir / "vault-store.json")
    entries = store.get("entries")
    if not isinstance(entries, dict) or entry not in entries:
        raise SyncError("VAULT_SYNC_ENTRY_MISSING", "Encrypted Vault entry is missing", 7)
    value = entries[entry]
    if not isinstance(value, (dict, str)):
        raise SyncError("VAULT_SYNC_ENTRY_INVALID", "Encrypted Vault entry has invalid shape", 3)
    return {"entry_hash": sha256_text(entry), "encrypted_entry": value}


def sign_record(record: dict[str, Any], private_key_b64: str) -> str:
    signing_key = Ed25519PrivateKey.from_private_bytes(b64d(private_key_b64))
    return b64e(signing_key.sign(canonical(record)))


def sign_record_pq(record: dict[str, Any], seed_b64: str) -> str:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.from_seed_bytes(b64d(seed_b64))
    return b64e(pq_key.sign(PQ_SIG_DOMAIN + canonical(record)))


def verify_pq_signature(record: dict[str, Any], signature: str, pq_public_key_b64: str) -> None:
    require_pq_runtime()
    try:
        pub_bytes = b64d(pq_public_key_b64)
        sig_bytes = b64d(signature)
        if len(pub_bytes) != MLDSA65_PUBLIC_BYTES or len(sig_bytes) != MLDSA65_SIG_BYTES:
            raise ValueError("length")
        MLDSA65PublicKey.from_public_bytes(pub_bytes).verify(sig_bytes, PQ_SIG_DOMAIN + canonical(record))
    except (InvalidSignature, binascii.Error, ValueError) as exc:
        raise SyncError("VAULT_SYNC_BAD_PQ_SIGNATURE", "Vault sync record ML-DSA-65 signature is invalid", 4) from exc


def load_trusted_devices(path_value: str | None) -> dict[str, dict[str, str]] | None:
    if not path_value:
        return None
    data = load_json(Path(path_value))
    raw = data.get("trusted_devices", data)
    if not isinstance(raw, dict):
        raise SyncError(ERR_TRUSTED_INVALID, "Trusted sync device map has invalid shape", 3)
    devices: dict[str, dict[str, str]] = {}
    for device_id, entry in raw.items():
        if not isinstance(entry, dict):
            raise SyncError(ERR_TRUSTED_INVALID, "Trusted sync device entry must be an object", 3)
        pq_pub = entry.get("pq_public_key")
        if pq_pub is not None and (not isinstance(pq_pub, str) or not pq_pub):
            raise SyncError(ERR_TRUSTED_INVALID, "Trusted sync device pq_public_key must be a non-empty string", 3)
        devices[str(device_id)] = {str(k): str(v) for k, v in entry.items() if v is not None}
    return devices


def verify_record(
    record: dict[str, Any],
    signature: str,
    pq_signature: Any = None,
    has_pq_sig_field: bool = False,
    pinned_pq_key: str | None = None,
    require_pq: bool = False,
) -> str | None:
    if record.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise SyncError("VAULT_SYNC_RECORD_INVALID", "Unsupported sync record schema version", 3)
    try:
        author_public_key = b64d(str(record["author_public_key"]))
        public_key = Ed25519PublicKey.from_public_bytes(author_public_key)
    except (KeyError, binascii.Error, ValueError) as exc:
        raise SyncError("VAULT_SYNC_BAD_SIGNATURE", "Vault sync record author public key is invalid", 4) from exc
    author_device = str(record.get(FIELD_AUTHOR_DEVICE, ""))
    if hashlib.sha256(author_public_key).hexdigest() != author_device:
        raise SyncError("VAULT_SYNC_BAD_SIGNATURE", "Vault sync record author device does not match public key", 4)
    sig_alg = record.get(FIELD_SIG_ALGORITHM)
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise SyncError("VAULT_SYNC_UNSUPPORTED_ALGORITHM", "Unsupported sync record signature algorithm", 3)
    try:
        public_key.verify(b64d(signature), canonical(record))
    except (InvalidSignature, binascii.Error, ValueError) as exc:
        raise SyncError("VAULT_SYNC_BAD_SIGNATURE", "Vault sync record signature is invalid", 4) from exc
    must_verify_pq = (
        require_pq
        or pinned_pq_key is not None
        or sig_alg == SIG_ALGORITHM_PQ
        or has_pq_sig_field
        or FIELD_AUTHOR_PQ_PUBLIC_KEY in record
    )
    if not must_verify_pq:
        return None
    author_pq_pub = record.get(FIELD_AUTHOR_PQ_PUBLIC_KEY)
    if sig_alg != SIG_ALGORITHM_PQ or not isinstance(pq_signature, str) or not isinstance(author_pq_pub, str):
        raise SyncError("VAULT_SYNC_PQ_SIGNATURE_REQUIRED", "Post-quantum ML-DSA-65 signature is required for this sync record", 4)
    if require_pq and pinned_pq_key is None:
        raise SyncError("VAULT_SYNC_TRUSTED_PQ_KEY_REQUIRED", "Pinned ML-DSA-65 sync device key is required under PQ signature policy", 4)
    if pinned_pq_key is not None and author_pq_pub != pinned_pq_key:
        raise SyncError("VAULT_SYNC_UNTRUSTED_PQ_KEY", "Vault sync record PQ key does not match pinned device key", 4)
    verify_pq_signature(record, pq_signature, author_pq_pub)
    return author_pq_pub


def cmd_export(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    sequence = int(key.get(FIELD_LAST_SEQUENCE, 0)) + 1
    entry_payload = read_store_entry(vault_dir, args.entry)
    pad_bytes = max(0, int(args.pad_bytes))
    plaintext = {FIELD_ENTRY: entry_payload, "padding": b64e(secrets.token_bytes(pad_bytes)) if pad_bytes else ""}
    nonce = secrets.token_bytes(NONCE_LEN)
    ciphertext = AESGCM(b64d(str(key[FIELD_TRANSPORT_KEY]))).encrypt(nonce, canonical(plaintext), b"aidevops-vault-sync-record")
    record_id = secrets.token_hex(32)
    record: dict[str, Any] = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "record_id": record_id,
        FIELD_COLLECTION: args.collection,
        FIELD_NAMESPACE_HASH: sha256_text(args.namespace),
        FIELD_AUTHOR_DEVICE: str(key[FIELD_DEVICE_ID]),
        "author_public_key": str(key["signing_public_key"]),
        FIELD_SEQUENCE: sequence,
        "vector": {str(key[FIELD_DEVICE_ID]): sequence},
        FIELD_CONTENT_HASH: hashlib.sha256(canonical(entry_payload)).hexdigest(),
        "tombstone": False,
        "created_at": int(time.time()),
        "expires_at": int(args.expires_at) if args.expires_at else None,
        "ciphertext": {"aead": "AES-256-GCM", "nonce": b64e(nonce), "payload": b64e(ciphertext)},
    }
    pq_seed = own_pq_seed(key)
    if pq_seed is not None:
        record[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
        record[FIELD_AUTHOR_PQ_PUBLIC_KEY] = str(key[FIELD_PQ_SIGNING_PUBLIC_KEY])
    envelope: dict[str, Any] = {"record": record, "signature": sign_record(record, str(key[FIELD_SIGNING_PRIVATE_KEY]))}
    if pq_seed is not None:
        envelope[FIELD_PQ_SIGNATURE] = sign_record_pq(record, pq_seed)
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    tmp.write_text(json.dumps(envelope, indent=2, sort_keys=True) + "\n", encoding=ENCODING)
    tmp.replace(output)
    key[FIELD_LAST_SEQUENCE] = sequence
    private_write_json(key_path(vault_dir), key)
    print(record_id)
    return 0


def _manifest_mac(body: dict[str, Any], local_key: dict[str, Any]) -> str:
    mac_key = hashlib.sha256(MANIFEST_MAC_DOMAIN + b64d(str(local_key[FIELD_SIGNING_PRIVATE_KEY]))).digest()
    return hmac.new(mac_key, canonical(body), hashlib.sha256).hexdigest()


def load_manifest(vault_dir: Path, local_key: dict[str, Any]) -> dict[str, Any]:
    path = vault_dir / MANIFEST_FILE
    if not path.exists():
        return {
            FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
            FIELD_IMPORTED_RECORDS: {},
            FIELD_DEVICE_SEQUENCES: {},
            FIELD_DEVICE_PQ_KEYS: {},
        }
    manifest = load_json(path)
    if manifest.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise SyncError(ERR_MANIFEST_CORRUPTED, "Unsupported sync manifest schema version", 3)
    imported = manifest.get(FIELD_IMPORTED_RECORDS)
    sequences = manifest.get(FIELD_DEVICE_SEQUENCES)
    pq_keys = manifest.get(FIELD_DEVICE_PQ_KEYS, {})
    if not isinstance(imported, dict) or not isinstance(sequences, dict) or not isinstance(pq_keys, dict):
        raise SyncError(ERR_MANIFEST_CORRUPTED, "Sync manifest structure is invalid", 3)
    if FIELD_MANIFEST_MAC in manifest:
        stored_mac = manifest.get(FIELD_MANIFEST_MAC)
        body = {k: manifest[k] for k in manifest if k != FIELD_MANIFEST_MAC}
        if not isinstance(stored_mac, str) or not hmac.compare_digest(stored_mac, _manifest_mac(body, local_key)):
            raise SyncError(ERR_MANIFEST_CORRUPTED, "Sync manifest integrity check failed", 4)
    for item in imported.values():
        if isinstance(item, dict) and item.get(FIELD_PQ_SIGNED) is True:
            item_author = str(item.get(FIELD_AUTHOR_DEVICE, ""))
            pinned = pq_keys.get(item_author)
            if not isinstance(pinned, str) or not pinned:
                raise SyncError("VAULT_SYNC_PQ_DOWNGRADE", "Sync manifest lost pinned ML-DSA-65 key for PQ-signed peer", 4)
    return manifest


def load_revoked(path_value: str | None) -> set[str]:
    if not path_value:
        return set()
    data = load_json(Path(path_value))
    revoked = data.get("revoked_devices", [])
    if not isinstance(revoked, list):
        raise SyncError("VAULT_SYNC_REVOKED_INVALID", "Revoked device list is invalid", 3)
    return {str(item) for item in revoked}


def _resolve_pinned_pq_key(
    author: str,
    local_key: dict[str, Any],
    manifest_pq_keys: dict[str, str],
    trusted_devices: dict[str, dict[str, str]] | None,
) -> str | None:
    if trusted_devices is not None and author in trusted_devices:
        trusted_pq = trusted_devices[author].get("pq_public_key")
        if trusted_pq is not None:
            return str(trusted_pq)
    if author == str(local_key.get(FIELD_DEVICE_ID, "")) and local_key.get(FIELD_PQ_SIGNING_PUBLIC_KEY):
        return str(local_key[FIELD_PQ_SIGNING_PUBLIC_KEY])
    if author in manifest_pq_keys:
        return str(manifest_pq_keys[author])
    return None


def cmd_import(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    envelope = load_json(Path(args.input))
    record = envelope.get("record")
    if not isinstance(record, dict):
        raise SyncError("VAULT_SYNC_RECORD_INVALID", "Vault sync record is invalid", 3)
    author = str(record.get(FIELD_AUTHOR_DEVICE, ""))
    manifest = load_manifest(vault_dir, key)
    device_pq_keys = {str(k): str(v) for k, v in dict(manifest.get(FIELD_DEVICE_PQ_KEYS, {})).items()}
    trusted_devices = load_trusted_devices(args.trusted_devices)
    if trusted_devices is not None and author not in trusted_devices:
        raise SyncError("VAULT_SYNC_UNTRUSTED_DEVICE", "Vault sync record author is not in trusted devices list", 4)
    pinned_pq_key = _resolve_pinned_pq_key(author, key, device_pq_keys, trusted_devices)
    signature = str(envelope.get("signature", ""))
    verified_pq_pub = verify_record(
        record,
        signature,
        envelope.get(FIELD_PQ_SIGNATURE),
        has_pq_sig_field=FIELD_PQ_SIGNATURE in envelope,
        pinned_pq_key=pinned_pq_key,
        require_pq=bool(args.require_pq_signatures),
    )
    now = int(time.time())
    expires_at = record.get("expires_at")
    if expires_at is not None and int(expires_at) < now:
        raise SyncError("VAULT_SYNC_EXPIRED", "Vault sync record is expired", 4)
    if author in load_revoked(args.revoked_devices):
        raise SyncError("VAULT_SYNC_REVOKED_DEVICE", "Vault sync record author is revoked", 4)
    imported = dict(manifest.get(FIELD_IMPORTED_RECORDS, {}))
    record_id = str(record.get("record_id", ""))
    if record_id in imported:
        raise SyncError("VAULT_SYNC_REPLAY", "Vault sync record was already imported", 4)
    device_sequences = dict(manifest.get(FIELD_DEVICE_SEQUENCES, {}))
    sequence = int(record.get(FIELD_SEQUENCE, 0))
    if sequence <= int(device_sequences.get(author, 0)):
        raise SyncError("VAULT_SYNC_ROLLBACK", "Vault sync sequence rolls back", 4)
    ciphertext = record.get("ciphertext", {})
    if not isinstance(ciphertext, dict):
        raise SyncError("VAULT_SYNC_RECORD_INVALID", "Vault sync record ciphertext is invalid", 3)
    try:
        plaintext = AESGCM(b64d(str(key[FIELD_TRANSPORT_KEY]))).decrypt(
            b64d(str(ciphertext["nonce"])), b64d(str(ciphertext["payload"])), b"aidevops-vault-sync-record"
        )
    except (KeyError, binascii.Error, InvalidTag, ValueError) as exc:
        raise SyncError("VAULT_SYNC_DECRYPT_FAILED", "Failed to decrypt sync record payload", 4) from exc
    try:
        payload = json.loads(plaintext.decode(ENCODING))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise SyncError("VAULT_SYNC_RECORD_INVALID", "Failed to parse sync record payload", 3) from exc
    if not isinstance(payload, dict):
        raise SyncError("VAULT_SYNC_RECORD_INVALID", "Vault sync record payload is invalid", 3)
    inbox = load_json(vault_dir / INBOX_FILE) if (vault_dir / INBOX_FILE).exists() else {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_RECORDS: {}}
    records = dict(inbox.get(FIELD_RECORDS, {}))
    records[record_id] = {FIELD_COLLECTION: record.get(FIELD_COLLECTION), FIELD_NAMESPACE_HASH: record.get(FIELD_NAMESPACE_HASH), FIELD_ENTRY: payload.get(FIELD_ENTRY)}
    private_write_json(vault_dir / INBOX_FILE, {FIELD_SCHEMA_VERSION: SCHEMA_VERSION, FIELD_RECORDS: records})
    imported[record_id] = {FIELD_AUTHOR_DEVICE: author, FIELD_SEQUENCE: sequence, FIELD_CONTENT_HASH: record.get(FIELD_CONTENT_HASH), "imported_at": now, FIELD_PQ_SIGNED: verified_pq_pub is not None}
    device_sequences[author] = sequence
    if verified_pq_pub is not None:
        device_pq_keys[author] = verified_pq_pub
    manifest_body = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_IMPORTED_RECORDS: imported,
        FIELD_DEVICE_SEQUENCES: device_sequences,
        FIELD_DEVICE_PQ_KEYS: device_pq_keys,
    }
    manifest_body[FIELD_MANIFEST_MAC] = _manifest_mac(manifest_body, key)
    private_write_json(vault_dir / MANIFEST_FILE, manifest_body)
    print(record_id)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="vault-sync-helper.sh")
    sub = parser.add_subparsers(dest="command", required=True)
    init_p = sub.add_parser("init")
    init_p.add_argument(ARG_VAULT_DIR)
    init_p.add_argument("--force", action="store_true")
    init_p.set_defaults(func=cmd_init)
    upgrade_p = sub.add_parser("upgrade")
    upgrade_p.add_argument(ARG_VAULT_DIR)
    upgrade_p.set_defaults(func=cmd_upgrade)
    export_p = sub.add_parser("export")
    export_p.add_argument(ARG_VAULT_DIR)
    export_p.add_argument("--collection", required=True)
    export_p.add_argument("--namespace", required=True)
    export_p.add_argument("--entry", required=True)
    export_p.add_argument("--output", required=True)
    export_p.add_argument("--pad-bytes", default="0")
    export_p.add_argument("--expires-at")
    export_p.set_defaults(func=cmd_export)
    import_p = sub.add_parser("import")
    import_p.add_argument(ARG_VAULT_DIR)
    import_p.add_argument("--input", required=True)
    import_p.add_argument("--revoked-devices")
    import_p.add_argument("--trusted-devices")
    import_p.add_argument("--require-pq-signatures", action="store_true")
    import_p.set_defaults(func=cmd_import)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args(sys.argv[1:])
    try:
        return int(args.func(args))
    except SyncError as exc:
        print(f"{exc.code}: {exc}", file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
PY
		;;
	rekey)
		"$SCRIPT_DIR/vault-helper.sh" change-passphrase "$@"
		;;
	*)
		printf '%s\n' "[ERROR] Unknown Vault sync command: $command_name" >&2
		exit 2
		;;
esac
