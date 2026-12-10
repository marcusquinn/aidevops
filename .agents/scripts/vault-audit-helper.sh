#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

resolve_audit_python() {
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

usage() {
	cat <<'EOF'
Usage: vault-audit-helper.sh <command> [options]

Commands:
  init [--force] [--vault-dir DIR]
      Create a local device audit key (Ed25519 + ML-DSA-65) separate from Vault data/sync/control keys.
  upgrade [--vault-dir DIR]
      Add an ML-DSA-65 signing key to a legacy Ed25519 audit device and append an
      authenticated dual-signed migration checkpoint record.
  append --actor ID --action NAME --target-collection NAME --result RESULT [options]
      Append an encrypted, dual-signed, hash-chained Vault audit event.
  verify [--log FILE] [--receipt FILE ...] [--trusted-public-key B64]
         [--trusted-pq-public-key B64] [--trusted-peer-keys FILE] [--require-pq-signatures]
      Verify hash-chain continuity, Ed25519 + ML-DSA-65 signatures, migration checkpoints,
      sequence ordering, and peer receipts against trusted local or explicit audit keys.
  receipt --head HASH --sequence N --observer-device ID [--output FILE]
      Sign a peer receipt proving another trusted device observed a checkpoint.
  anchor --head HASH --sequence N [--output FILE]
      Emit a public-safe signed checkpoint containing hashes and sequence only.
  replicate --output-dir DIR
      Copy encrypted audit records plus public anchors/receipts to a peer/private repo staging dir.
  report [--json]
      Summarise local audit health without decrypting or printing event contents.

Full event payloads are encrypted for trusted audit readers. Public anchors expose
only schema, device id, sequence, head hash, timestamp, and signature. Passphrases,
secret values, decrypted content, and full prompt/session text are never accepted
or printed by this helper.
EOF
	return 0
}

command="${1:-help}"
case "$command" in
help | --help | -h)
	usage
	exit 0
	;;
init | upgrade | append | verify | receipt | anchor | replicate | report)
	shift || true
	AUDIT_PYTHON="$(resolve_audit_python)" || exit 1
	"$AUDIT_PYTHON" - "$command" "$@" <<'PY'
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import secrets
import shutil
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from cryptography.exceptions import InvalidSignature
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
PQ_DOMAIN_RECORD = b"aidevops-vault-audit-record-mldsa65-v1\n"
PQ_DOMAIN_RECEIPT = b"aidevops-vault-audit-receipt-mldsa65-v1\n"
PQ_DOMAIN_ANCHOR = b"aidevops-vault-audit-anchor-mldsa65-v1\n"
FIELD_PQ_UPGRADED_CHECKPOINT = "pq_upgraded_checkpoint_sequence"
FIELD_PUBLIC_KEY = "public_key"
ERR_PQ_DOWNGRADE = "VAULT_AUDIT_PQ_DOWNGRADE"
ERR_UNSUPPORTED_ALG = "VAULT_AUDIT_UNSUPPORTED_ALGORITHM"
GENESIS_HASH = "0" * 64
ENCODING = "utf-8"
KEY_FILE = "audit-device.json"
LOG_FILE = "audit-events.jsonl"
RECEIPTS_DIR = "receipts"
ANCHORS_DIR = "anchors"
NONCE_LEN = 12
CMD_APPEND = "append"
CMD_ANCHOR = "anchor"
CMD_RECEIPT = "receipt"
CMD_UPGRADE = "upgrade"
FIELD_AUDIT_PRIVATE_KEY = "audit_signing_private_key"
FIELD_AUDIT_PUBLIC_KEY = "audit_signing_public_key"
FIELD_AUDIT_PQ_PRIVATE_SEED = "audit_pq_signing_private_seed"
FIELD_AUDIT_PQ_PUBLIC_KEY = "audit_pq_signing_public_key"
FIELD_AUDIT_PAYLOAD_KEY = "audit_payload_key"
FIELD_AUDIT_RECORD_PUBLIC_KEY = "audit_public_key"
FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY = "audit_pq_public_key"
FIELD_ACTION = "action"
FIELD_ACTOR = "actor"
FIELD_ANCHOR = "anchor"
FIELD_DEVICE_ID = "device_id"
FIELD_EVENT_ID = "event_id"
FIELD_HEAD = "head"
FIELD_MIGRATION_CHECKPOINT = "migration_checkpoint"
FIELD_OBSERVED_HEAD = "observed_head"
FIELD_OBSERVER_DEVICE = "observer_device"
FIELD_OBSERVER_PUBLIC_KEY = "observer_public_key"
FIELD_OBSERVER_PQ_PUBLIC_KEY = "observer_pq_public_key"
FIELD_PQ_CHECKPOINT_SEQUENCE = "pq_checkpoint_sequence"
FIELD_PQ_SIGNATURE = "pq_signature"
FIELD_PREV_HASH = "prev_hash"
FIELD_REASON = "reason"
FIELD_RECEIPT = "receipt"
FIELD_RECORD_HASH = "record_hash"
FIELD_RESULT = "result"
FIELD_SCHEMA_VERSION = "schema_version"
FIELD_SEQUENCE = "sequence"
FIELD_SIG_ALGORITHM = "signature_algorithm"
FIELD_SIGNATURE = "signature"
FIELD_TIMESTAMP = "timestamp"
FIELD_TRUSTED_OBSERVERS = "trusted_observers"
ACTION_STORE_TRUE = "store_true"
CHECKPOINT_ACTION = "vault.audit.pq_migration_checkpoint"
JSON_GLOB = "*.json"
ERR_CORRUPTED = "VAULT_AUDIT_CORRUPTED"
ERR_KEY_CORRUPTED = "VAULT_AUDIT_KEY_CORRUPTED"
ERR_TRUSTED_KEYS_INVALID = "VAULT_AUDIT_TRUSTED_KEYS_INVALID"
SAFE_RESULTS = {"attempt", "success", "failure", "denied", "warning"}
SENSITIVE_REJECTIONS = ("passphrase", "password", "secret", "token", "private_key", "recovery", "decrypted", "prompt")


class AuditError(Exception):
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


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def now() -> int:
    return int(time.time())


def vault_dir_from(value: str | None) -> Path:
    if value:
        return Path(value).expanduser()
    configured = os.environ.get("AIDEVOPS_VAULT_AUDIT_DIR") or os.environ.get("AIDEVOPS_VAULT_DIR")
    if configured:
        return Path(configured).expanduser()
    return Path.home() / ".config" / "aidevops" / "vault" / "audit"


def private_write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(path.parent, 0o700)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding=ENCODING)
    os.chmod(tmp, 0o600)
    tmp.replace(path)


def write_public_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding=ENCODING)
    tmp.replace(path)


def load_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding=ENCODING))
    except FileNotFoundError as exc:
        raise AuditError("VAULT_AUDIT_MISSING", f"Missing file: {path.name}", 2) from exc
    except json.JSONDecodeError as exc:
        raise AuditError(ERR_CORRUPTED, f"Invalid JSON: {path.name}", 3) from exc
    if not isinstance(data, dict):
        raise AuditError(ERR_CORRUPTED, f"Invalid JSON shape: {path.name}", 3)
    return data


def key_path(vault_dir: Path) -> Path:
    return vault_dir / KEY_FILE


def log_path(vault_dir: Path) -> Path:
    return vault_dir / LOG_FILE


def load_key(vault_dir: Path) -> dict[str, Any]:
    key = load_json(key_path(vault_dir))
    if key.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise AuditError("VAULT_AUDIT_KEY_CORRUPTED", "Unsupported audit key schema", 3)
    return key


def ensure_key(vault_dir: Path) -> dict[str, Any]:
    if key_path(vault_dir).exists():
        return load_key(vault_dir)
    cmd_init(argparse.Namespace(vault_dir=str(vault_dir), force=False, quiet=True))
    return load_key(vault_dir)


def read_records(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    records: list[dict[str, Any]] = []
    for line_no, line in enumerate(path.read_text(encoding=ENCODING).splitlines(), start=1):
        if not line.strip():
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError as exc:
            raise AuditError(ERR_CORRUPTED, f"Invalid JSONL at line {line_no}", 3) from exc
        if not isinstance(item, dict):
            raise AuditError(ERR_CORRUPTED, f"Invalid record shape at line {line_no}", 3)
        records.append(item)
    return records


def require_pq_runtime() -> None:
    if MLDSA65PrivateKey is None or MLDSA65PublicKey is None:
        raise AuditError(
            "VAULT_AUDIT_PQ_UNAVAILABLE",
            "Post-quantum audit signatures require the managed Vault runtime (cryptography 50+)",
            5,
        )


def new_pq_fields() -> dict[str, str]:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.generate()
    return {
        FIELD_AUDIT_PQ_PRIVATE_SEED: b64e(pq_key.private_bytes_raw()),
        FIELD_AUDIT_PQ_PUBLIC_KEY: b64e(pq_key.public_key().public_bytes_raw()),
    }


def own_pq_seed(key: dict[str, Any]) -> str | None:
    seed_b64 = key.get(FIELD_AUDIT_PQ_PRIVATE_SEED)
    pub_b64 = key.get(FIELD_AUDIT_PQ_PUBLIC_KEY)
    if seed_b64 is None and pub_b64 is None:
        return None
    if not isinstance(seed_b64, str) or not isinstance(pub_b64, str):
        raise AuditError(ERR_KEY_CORRUPTED, "Vault audit ML-DSA-65 key fields are incomplete", 3)
    require_pq_runtime()
    try:
        seed = b64d(seed_b64)
        pq_key = MLDSA65PrivateKey.from_seed_bytes(seed)
    except ValueError as exc:
        raise AuditError(ERR_KEY_CORRUPTED, "Vault audit ML-DSA-65 private seed is invalid", 3) from exc
    if len(seed) != MLDSA65_SEED_BYTES or b64e(pq_key.public_key().public_bytes_raw()) != pub_b64:
        raise AuditError(ERR_KEY_CORRUPTED, "Vault audit ML-DSA-65 key pair does not match", 3)
    return seed_b64


def sign_payload(payload: dict[str, Any], private_key_b64: str) -> str:
    private_key = Ed25519PrivateKey.from_private_bytes(b64d(private_key_b64))
    return b64e(private_key.sign(canonical(payload)))


def sign_pq_payload(payload: dict[str, Any], seed_b64: str, domain: bytes = PQ_DOMAIN_RECORD) -> str:
    require_pq_runtime()
    pq_key = MLDSA65PrivateKey.from_seed_bytes(b64d(seed_b64))
    return b64e(pq_key.sign(domain + canonical(payload)))


def verify_signature(payload: dict[str, Any], signature: str, public_key_b64: str, code: str = "VAULT_AUDIT_BAD_SIGNATURE") -> None:
    try:
        public_key = Ed25519PublicKey.from_public_bytes(b64d(public_key_b64))
        public_key.verify(b64d(signature), canonical(payload))
    except (InvalidSignature, ValueError) as exc:
        raise AuditError(code, "Vault audit signature is invalid", 4) from exc


def verify_pq_signature(
    payload: dict[str, Any],
    signature: str,
    public_key_b64: str,
    code: str = "VAULT_AUDIT_BAD_PQ_SIGNATURE",
    domain: bytes = PQ_DOMAIN_RECORD,
) -> None:
    require_pq_runtime()
    try:
        pub_bytes = b64d(public_key_b64)
        sig_bytes = b64d(signature)
        if len(pub_bytes) != MLDSA65_PUBLIC_BYTES or len(sig_bytes) != MLDSA65_SIG_BYTES:
            raise ValueError("length")
        MLDSA65PublicKey.from_public_bytes(pub_bytes).verify(sig_bytes, domain + canonical(payload))
    except (InvalidSignature, ValueError) as exc:
        raise AuditError(code, "Vault audit ML-DSA-65 signature is invalid", 4) from exc


def reject_sensitive(label: str, value: str) -> None:
    lowered = value.lower()
    if any(marker in lowered for marker in SENSITIVE_REJECTIONS):
        raise AuditError("VAULT_AUDIT_SENSITIVE_FIELD", f"Refusing to log sensitive {label}", 5)


def validate_safe_name(label: str, value: str) -> str:
    if not value or len(value) > 160:
        raise AuditError("VAULT_AUDIT_INVALID_FIELD", f"Invalid {label}", 2)
    reject_sensitive(label, value)
    return value


def last_state(records: list[dict[str, Any]]) -> tuple[int, str]:
    if not records:
        return 0, GENESIS_HASH
    last = records[-1]
    return int(last[FIELD_SEQUENCE]), str(last[FIELD_RECORD_HASH])


def record_hash(public_record: dict[str, Any]) -> str:
    return sha256_bytes(canonical(public_record))


def cmd_init(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    path = key_path(vault_dir)
    if path.exists() and not args.force:
        if not getattr(args, "quiet", False):
            print("Vault audit device key already exists")
        return 0
    signing_key = Ed25519PrivateKey.generate()
    public_key = signing_key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    device_id = "audit-" + hashlib.sha256(public_key).hexdigest()[:32]
    payload = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "created_at": now(),
        FIELD_DEVICE_ID: device_id,
        FIELD_AUDIT_PRIVATE_KEY: b64e(signing_key.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())),
        FIELD_AUDIT_PUBLIC_KEY: b64e(public_key),
        FIELD_AUDIT_PAYLOAD_KEY: b64e(secrets.token_bytes(32)),
        FIELD_PQ_CHECKPOINT_SEQUENCE: 1,
    }
    payload.update(new_pq_fields())
    private_write_json(path, payload)
    log_path(vault_dir).parent.mkdir(parents=True, exist_ok=True)
    log_path(vault_dir).touch(mode=0o600, exist_ok=True)
    os.chmod(log_path(vault_dir), 0o600)
    if not getattr(args, "quiet", False):
        print(device_id)
    return 0


def _append_signed_record(
    vault_dir: Path,
    key: dict[str, Any],
    event_payload: dict[str, Any],
    migration_checkpoint: dict[str, str] | None = None,
) -> dict[str, Any]:
    nonce = secrets.token_bytes(NONCE_LEN)
    ciphertext = AESGCM(b64d(str(key[FIELD_AUDIT_PAYLOAD_KEY]))).encrypt(
        nonce, canonical(event_payload), b"aidevops-vault-audit-event"
    )
    encrypted_event = {"aead": "AES-256-GCM", "nonce": b64e(nonce), "payload": b64e(ciphertext)}
    public_record: dict[str, Any] = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_EVENT_ID: str(event_payload[FIELD_EVENT_ID]),
        FIELD_DEVICE_ID: str(key[FIELD_DEVICE_ID]),
        FIELD_SEQUENCE: int(event_payload[FIELD_SEQUENCE]),
        FIELD_PREV_HASH: str(event_payload[FIELD_PREV_HASH]),
        FIELD_TIMESTAMP: int(event_payload[FIELD_TIMESTAMP]),
        "event_hash": sha256_bytes(canonical(encrypted_event)),
        "encrypted_event": encrypted_event,
        FIELD_AUDIT_RECORD_PUBLIC_KEY: str(key[FIELD_AUDIT_PUBLIC_KEY]),
    }
    pq_seed = own_pq_seed(key)
    if pq_seed is not None:
        public_record[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
        public_record[FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY] = str(key[FIELD_AUDIT_PQ_PUBLIC_KEY])
    if migration_checkpoint is not None:
        public_record[FIELD_MIGRATION_CHECKPOINT] = migration_checkpoint
    public_record[FIELD_RECORD_HASH] = record_hash(public_record)
    signature_payload = {k: public_record[k] for k in sorted(public_record) if k not in {FIELD_SIGNATURE, FIELD_PQ_SIGNATURE}}
    public_record[FIELD_SIGNATURE] = sign_payload(signature_payload, str(key[FIELD_AUDIT_PRIVATE_KEY]))
    if pq_seed is not None:
        public_record[FIELD_PQ_SIGNATURE] = sign_pq_payload(signature_payload, pq_seed)
    log_path(vault_dir).parent.mkdir(parents=True, exist_ok=True)
    with log_path(vault_dir).open("a", encoding=ENCODING) as handle:
        handle.write(json.dumps(public_record, sort_keys=True, separators=(",", ":")) + "\n")
    os.chmod(log_path(vault_dir), 0o600)
    return public_record


def cmd_upgrade(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = load_key(vault_dir)
    if own_pq_seed(key) is not None:
        print(json.dumps({"upgraded": False, "reason": "already-post-quantum"}, sort_keys=True))
        return 0
    records = read_records(log_path(vault_dir))
    verify_records(records, RecordVerifyPolicy(str(key[FIELD_DEVICE_ID]), str(key[FIELD_AUDIT_PUBLIC_KEY])))
    sequence, prev_hash = last_state(records)
    sequence += 1
    previous_key = dict(key)
    key.update(new_pq_fields())
    key[FIELD_PQ_CHECKPOINT_SEQUENCE] = sequence
    key[FIELD_PQ_UPGRADED_CHECKPOINT] = sequence
    checkpoint = {
        FIELD_SIG_ALGORITHM: SIG_ALGORITHM_PQ,
        FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY: str(key[FIELD_AUDIT_PQ_PUBLIC_KEY]),
    }
    event_payload = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_EVENT_ID: secrets.token_hex(16),
        FIELD_DEVICE_ID: str(key[FIELD_DEVICE_ID]),
        FIELD_SEQUENCE: sequence,
        FIELD_PREV_HASH: prev_hash,
        FIELD_TIMESTAMP: now(),
        FIELD_ACTOR: "vault-audit",
        FIELD_ACTION: CHECKPOINT_ACTION,
        "target_collection": "audit",
        FIELD_RESULT: "success",
        "session_id": "none",
        FIELD_REASON: "authenticated ML-DSA-65 migration checkpoint",
    }
    # Persist new key material first so an append failure never leaves an
    # unrecoverable PQ-signed record in the log; roll back key file on failure.
    private_write_json(key_path(vault_dir), key)
    try:
        record = _append_signed_record(vault_dir, key, event_payload, migration_checkpoint=checkpoint)
    except Exception:
        private_write_json(key_path(vault_dir), previous_key)
        raise
    print(json.dumps({"upgraded": True, "checkpoint_sequence": sequence, FIELD_HEAD: record[FIELD_RECORD_HASH]}, sort_keys=True))
    return 0


def cmd_append(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = ensure_key(vault_dir)
    action = validate_safe_name(FIELD_ACTION, args.action)
    actor = validate_safe_name(FIELD_ACTOR, args.actor)
    target_collection = validate_safe_name("target collection", args.target_collection)
    result = validate_safe_name(FIELD_RESULT, args.result)
    if result not in SAFE_RESULTS:
        raise AuditError("VAULT_AUDIT_INVALID_RESULT", "Invalid audit result", 2)
    session_id = validate_safe_name("session id", args.session_id) if args.session_id else "none"
    reason = args.reason or ""
    if len(reason) > 240:
        raise AuditError("VAULT_AUDIT_INVALID_FIELD", "Audit reason is too long", 2)
    reject_sensitive(FIELD_REASON, reason)
    records = read_records(log_path(vault_dir))
    sequence, prev_hash = last_state(records)
    sequence += 1
    event_payload = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        FIELD_EVENT_ID: secrets.token_hex(16),
        FIELD_DEVICE_ID: str(key[FIELD_DEVICE_ID]),
        FIELD_SEQUENCE: sequence,
        FIELD_PREV_HASH: prev_hash,
        FIELD_TIMESTAMP: now(),
        FIELD_ACTOR: actor,
        FIELD_ACTION: action,
        "target_collection": target_collection,
        FIELD_RESULT: result,
        "session_id": session_id,
        FIELD_REASON: reason,
    }
    public_record = _append_signed_record(vault_dir, key, event_payload)
    print(public_record[FIELD_RECORD_HASH])
    return 0


@dataclass(frozen=True)
class RecordVerifyPolicy:
    trusted_device_id: str | None
    trusted_public_key: str
    trusted_pq_public_key: str | None = None
    pq_checkpoint_seq: int | None = None
    pq_upgraded_checkpoint_seq: int | None = None
    require_pq: bool = False


def trusted_record_policy(
    vault_dir: Path,
    explicit_public_key: str | None,
    explicit_pq_public_key: str | None = None,
    require_pq: bool = False,
) -> RecordVerifyPolicy:
    if explicit_public_key:
        return RecordVerifyPolicy(None, explicit_public_key, explicit_pq_public_key, None, None, require_pq)
    key = load_key(vault_dir)
    pq_pub = explicit_pq_public_key or (str(key[FIELD_AUDIT_PQ_PUBLIC_KEY]) if key.get(FIELD_AUDIT_PQ_PUBLIC_KEY) else None)
    raw_checkpoint = key.get(FIELD_PQ_CHECKPOINT_SEQUENCE)
    checkpoint_seq = int(raw_checkpoint) if raw_checkpoint is not None else (1 if pq_pub else None)
    raw_upgraded = key.get(FIELD_PQ_UPGRADED_CHECKPOINT)
    upgraded_seq = int(raw_upgraded) if raw_upgraded is not None else (checkpoint_seq if checkpoint_seq and checkpoint_seq > 1 else None)
    return RecordVerifyPolicy(str(key[FIELD_DEVICE_ID]), str(key[FIELD_AUDIT_PUBLIC_KEY]), pq_pub, checkpoint_seq, upgraded_seq, require_pq)


def _verify_record_pq(
    record: dict[str, Any],
    signature_payload: dict[str, Any],
    policy: RecordVerifyPolicy,
    state: tuple[int, bool, str | None],
) -> tuple[bool, str | None]:
    sequence, pq_enforced, active_pq_key = state
    sig_alg = record.get(FIELD_SIG_ALGORITHM)
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise AuditError(ERR_UNSUPPORTED_ALG, "Unsupported audit signature algorithm", 3)
    checkpoint = record.get(FIELD_MIGRATION_CHECKPOINT)
    if checkpoint is not None:
        if (
            not isinstance(checkpoint, dict)
            or checkpoint.get(FIELD_SIG_ALGORITHM) != SIG_ALGORITHM_PQ
            or not isinstance(checkpoint.get(FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY), str)
            or checkpoint.get(FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY) != record.get(FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY)
        ):
            raise AuditError(ERR_CORRUPTED, "Vault audit migration checkpoint is invalid", 3)
        pq_enforced = True
    has_pq_marker = (
        sig_alg == SIG_ALGORITHM_PQ
        or FIELD_PQ_SIGNATURE in record
        or FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY in record
    )
    must_verify_pq = (
        policy.require_pq
        or pq_enforced
        or has_pq_marker
        or (policy.pq_checkpoint_seq is not None and sequence >= policy.pq_checkpoint_seq)
    )
    if not must_verify_pq:
        return False, active_pq_key
    if policy.require_pq and policy.trusted_pq_public_key is None:
        raise AuditError("VAULT_AUDIT_TRUSTED_PQ_KEY_REQUIRED", "Pinned ML-DSA-65 audit key is required under PQ signature policy", 4)
    pq_sig = record.get(FIELD_PQ_SIGNATURE)
    rec_pq_pub = record.get(FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY)
    if sig_alg != SIG_ALGORITHM_PQ or not isinstance(pq_sig, str) or not isinstance(rec_pq_pub, str):
        raise AuditError(ERR_PQ_DOWNGRADE, "Post-quantum ML-DSA-65 signature is required for this audit record", 4)
    expected_pq = policy.trusted_pq_public_key if policy.trusted_pq_public_key is not None else (active_pq_key if active_pq_key is not None else rec_pq_pub)
    if rec_pq_pub != expected_pq:
        raise AuditError("VAULT_AUDIT_UNTRUSTED_PQ_KEY", "Vault audit record PQ key is not trusted", 4)
    verify_pq_signature(signature_payload, pq_sig, expected_pq, domain=PQ_DOMAIN_RECORD)
    return True, expected_pq


def verify_records(records: list[dict[str, Any]], policy: RecordVerifyPolicy) -> tuple[int, str]:
    expected_prev = GENESIS_HASH
    expected_sequence = 1
    last_hash = GENESIS_HASH
    pq_enforced = policy.require_pq
    active_pq_key = policy.trusted_pq_public_key
    for record in records:
        if record.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
            raise AuditError(ERR_CORRUPTED, "Unsupported audit record schema version", 3)
        try:
            sequence = int(record.get(FIELD_SEQUENCE, -1))
        except (TypeError, ValueError) as exc:
            raise AuditError(ERR_CORRUPTED, "Vault audit sequence is not a valid integer", 3) from exc
        if sequence != expected_sequence:
            raise AuditError("VAULT_AUDIT_SEQUENCE_GAP", "Vault audit sequence is missing or reordered", 6)
        if record.get(FIELD_PREV_HASH) != expected_prev:
            raise AuditError("VAULT_AUDIT_CHAIN_BROKEN", "Vault audit hash chain is broken", 6)
        if policy.trusted_device_id and record.get(FIELD_DEVICE_ID) != policy.trusted_device_id:
            raise AuditError("VAULT_AUDIT_UNTRUSTED_DEVICE", "Vault audit record device is not trusted", 4)
        if record.get(FIELD_AUDIT_RECORD_PUBLIC_KEY) != policy.trusted_public_key:
            raise AuditError("VAULT_AUDIT_UNTRUSTED_KEY", "Vault audit record key is not trusted", 4)
        encrypted_event = record.get("encrypted_event")
        if not isinstance(encrypted_event, dict):
            raise AuditError(ERR_CORRUPTED, "Encrypted event is missing", 3)
        if record.get("event_hash") != sha256_bytes(canonical(encrypted_event)):
            raise AuditError("VAULT_AUDIT_EVENT_TAMPERED", "Vault audit encrypted payload hash changed", 6)
        stored_hash = str(record.get(FIELD_RECORD_HASH, ""))
        public_without_hash = {k: record[k] for k in record if k not in {FIELD_SIGNATURE, FIELD_PQ_SIGNATURE, FIELD_RECORD_HASH}}
        if record_hash(public_without_hash) != stored_hash:
            raise AuditError("VAULT_AUDIT_RECORD_TAMPERED", "Vault audit record hash changed", 6)
        signature_payload = {k: record[k] for k in sorted(record) if k not in {FIELD_SIGNATURE, FIELD_PQ_SIGNATURE}}
        verify_signature(signature_payload, str(record.get(FIELD_SIGNATURE, "")), policy.trusted_public_key)
        pq_enforced, active_pq_key = _verify_record_pq(
            record, signature_payload, policy, (sequence, pq_enforced, active_pq_key)
        )
        expected_prev = stored_hash
        last_hash = stored_hash
        expected_sequence += 1
    if policy.pq_upgraded_checkpoint_seq is not None and (expected_sequence - 1) < policy.pq_upgraded_checkpoint_seq:
        raise AuditError("VAULT_AUDIT_PQ_ROLLBACK", "Audit log was truncated before its authenticated PQ migration checkpoint", 6)
    if policy.trusted_pq_public_key is not None and records and not pq_enforced:
        raise AuditError(ERR_PQ_DOWNGRADE, "Pinned ML-DSA-65 audit key requires post-quantum signatures in log", 4)
    return expected_sequence - 1, last_hash


def load_trusted_observers(path_value: str | None) -> dict[str, tuple[str, str | None]]:
    if not path_value:
        return {}
    data = load_json(Path(path_value))
    raw = data.get(FIELD_TRUSTED_OBSERVERS, data)
    if not isinstance(raw, dict):
        raise AuditError(ERR_TRUSTED_KEYS_INVALID, "Trusted observer keys file has invalid shape", 3)
    observers: dict[str, tuple[str, str | None]] = {}
    for device, entry in raw.items():
        if isinstance(entry, str) and entry:
            observers[str(device)] = (entry, None)
        elif isinstance(entry, dict) and isinstance(entry.get(FIELD_PUBLIC_KEY), str) and entry.get(FIELD_PUBLIC_KEY):
            pq_key = entry.get("pq_public_key")
            if pq_key is not None and (not isinstance(pq_key, str) or not pq_key):
                raise AuditError(ERR_TRUSTED_KEYS_INVALID, "Trusted observer PQ key must be a non-empty string", 3)
            observers[str(device)] = (str(entry[FIELD_PUBLIC_KEY]), pq_key)
        else:
            raise AuditError(ERR_TRUSTED_KEYS_INVALID, "Trusted observer key entry has invalid shape", 3)
    return observers


def verify_receipt(
    path: Path,
    expected_head: str | None,
    trusted_observers: dict[str, tuple[str, str | None]],
    require_pq: bool = False,
) -> None:
    receipt = load_json(path)
    body = receipt.get(FIELD_RECEIPT)
    if not isinstance(body, dict) or body.get(FIELD_SCHEMA_VERSION) != SCHEMA_VERSION:
        raise AuditError("VAULT_AUDIT_RECEIPT_CORRUPTED", "Receipt body is missing or unsupported", 3)
    if expected_head and body.get(FIELD_OBSERVED_HEAD) != expected_head:
        raise AuditError("VAULT_AUDIT_RECEIPT_MISMATCH", "Receipt does not match audit head", 6)
    observer_device = str(body.get(FIELD_OBSERVER_DEVICE, ""))
    trusted_entry = trusted_observers.get(observer_device)
    if trusted_entry is None:
        raise AuditError("VAULT_AUDIT_TRUSTED_PEER_REQUIRED", "Trusted peer audit key is required for receipt verification", 4)
    trusted_public_key, trusted_pq_key = trusted_entry
    if body.get(FIELD_OBSERVER_PUBLIC_KEY) != trusted_public_key:
        raise AuditError("VAULT_AUDIT_UNTRUSTED_RECEIPT_KEY", "Receipt public key does not match trusted peer key", 4)
    sig_alg = body.get(FIELD_SIG_ALGORITHM)
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise AuditError(ERR_UNSUPPORTED_ALG, "Unsupported receipt signature algorithm", 3)
    verify_signature(body, str(receipt.get(FIELD_SIGNATURE, "")), trusted_public_key, "VAULT_AUDIT_BAD_RECEIPT_SIGNATURE")
    must_verify_pq = (
        require_pq
        or trusted_pq_key is not None
        or sig_alg == SIG_ALGORITHM_PQ
        or FIELD_PQ_SIGNATURE in receipt
        or FIELD_OBSERVER_PQ_PUBLIC_KEY in body
    )
    if must_verify_pq:
        if require_pq and trusted_pq_key is None:
            raise AuditError("VAULT_AUDIT_TRUSTED_PQ_PEER_REQUIRED", "Pinned ML-DSA-65 peer key is required under PQ signature policy", 4)
        pq_sig = receipt.get(FIELD_PQ_SIGNATURE)
        obs_pq_pub = body.get(FIELD_OBSERVER_PQ_PUBLIC_KEY)
        if sig_alg != SIG_ALGORITHM_PQ or not isinstance(pq_sig, str) or not isinstance(obs_pq_pub, str):
            raise AuditError(ERR_PQ_DOWNGRADE, "Post-quantum ML-DSA-65 signature is required for this receipt", 4)
        expected_pq = trusted_pq_key if trusted_pq_key is not None else obs_pq_pub
        if obs_pq_pub != expected_pq:
            raise AuditError("VAULT_AUDIT_UNTRUSTED_RECEIPT_KEY", "Receipt PQ key does not match trusted peer key", 4)
        verify_pq_signature(body, pq_sig, expected_pq, "VAULT_AUDIT_BAD_RECEIPT_PQ_SIGNATURE", domain=PQ_DOMAIN_RECEIPT)


def cmd_verify(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    records = read_records(Path(args.log) if args.log else log_path(vault_dir))
    policy = trusted_record_policy(vault_dir, args.trusted_public_key, args.trusted_pq_public_key, bool(args.require_pq_signatures))
    sequence, head = verify_records(records, policy)
    trusted_observers = load_trusted_observers(args.trusted_peer_keys)
    for receipt_file in args.receipt or []:
        verify_receipt(Path(receipt_file), head, trusted_observers, bool(args.require_pq_signatures))
    print(f"ok sequence={sequence} head={head}")
    return 0


def cmd_receipt(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = ensure_key(vault_dir)
    observer_device = validate_safe_name("observer device", args.observer_device)
    body: dict[str, Any] = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "receipt_id": secrets.token_hex(16),
        FIELD_OBSERVER_DEVICE: observer_device,
        "observer_audit_device": str(key[FIELD_DEVICE_ID]),
        FIELD_OBSERVER_PUBLIC_KEY: str(key[FIELD_AUDIT_PUBLIC_KEY]),
        FIELD_OBSERVED_HEAD: validate_safe_name(FIELD_HEAD, args.head),
        "observed_sequence": int(args.sequence),
        "observed_at": now(),
    }
    pq_seed = own_pq_seed(key)
    if pq_seed is not None:
        body[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
        body[FIELD_OBSERVER_PQ_PUBLIC_KEY] = str(key[FIELD_AUDIT_PQ_PUBLIC_KEY])
    envelope: dict[str, Any] = {FIELD_RECEIPT: body, FIELD_SIGNATURE: sign_payload(body, str(key[FIELD_AUDIT_PRIVATE_KEY]))}
    if pq_seed is not None:
        envelope[FIELD_PQ_SIGNATURE] = sign_pq_payload(body, pq_seed, domain=PQ_DOMAIN_RECEIPT)
    output = Path(args.output) if args.output else vault_dir / RECEIPTS_DIR / f"{body['receipt_id']}.json"
    write_public_json(output, envelope)
    print(str(output))
    return 0


def cmd_anchor(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    key = ensure_key(vault_dir)
    anchor: dict[str, Any] = {
        FIELD_SCHEMA_VERSION: SCHEMA_VERSION,
        "anchor_id": secrets.token_hex(16),
        FIELD_DEVICE_ID: str(key[FIELD_DEVICE_ID]),
        FIELD_SEQUENCE: int(args.sequence),
        FIELD_HEAD: validate_safe_name(FIELD_HEAD, args.head),
        "created_at": now(),
        "public_safe": True,
    }
    pq_seed = own_pq_seed(key)
    if pq_seed is not None:
        anchor[FIELD_SIG_ALGORITHM] = SIG_ALGORITHM_PQ
        anchor[FIELD_AUDIT_RECORD_PQ_PUBLIC_KEY] = str(key[FIELD_AUDIT_PQ_PUBLIC_KEY])
    envelope: dict[str, Any] = {FIELD_ANCHOR: anchor, FIELD_SIGNATURE: sign_payload(anchor, str(key[FIELD_AUDIT_PRIVATE_KEY]))}
    if pq_seed is not None:
        envelope[FIELD_PQ_SIGNATURE] = sign_pq_payload(anchor, pq_seed, domain=PQ_DOMAIN_ANCHOR)
    output = Path(args.output) if args.output else vault_dir / ANCHORS_DIR / f"{anchor['anchor_id']}.json"
    write_public_json(output, envelope)
    print(str(output))
    return 0


def cmd_replicate(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    output_dir = Path(args.output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    copied = 0
    if log_path(vault_dir).exists():
        shutil.copy2(log_path(vault_dir), output_dir / LOG_FILE)
        copied += 1
    for child_dir_name in (RECEIPTS_DIR, ANCHORS_DIR):
        source_dir = vault_dir / child_dir_name
        if source_dir.exists():
            target_dir = output_dir / child_dir_name
            target_dir.mkdir(parents=True, exist_ok=True)
            for source in source_dir.glob(JSON_GLOB):
                shutil.copy2(source, target_dir / source.name)
                copied += 1
    print(f"copied={copied}")
    return 0


def cmd_report(args: argparse.Namespace) -> int:
    vault_dir = vault_dir_from(args.vault_dir)
    records = read_records(log_path(vault_dir))
    policy = trusted_record_policy(vault_dir, None)
    sequence, head = verify_records(records, policy)
    receipt_count = len(list((vault_dir / RECEIPTS_DIR).glob(JSON_GLOB))) if (vault_dir / RECEIPTS_DIR).exists() else 0
    anchor_count = len(list((vault_dir / ANCHORS_DIR).glob(JSON_GLOB))) if (vault_dir / ANCHORS_DIR).exists() else 0
    data = {
        "status": "ok",
        FIELD_SEQUENCE: sequence,
        FIELD_HEAD: head,
        "receipts": receipt_count,
        "anchors": anchor_count,
        "post_quantum_signatures": policy.trusted_pq_public_key is not None,
    }
    if args.json:
        print(json.dumps(data, sort_keys=True))
    else:
        print(f"status=ok sequence={sequence} head={head} receipts={receipt_count} anchors={anchor_count}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="vault-audit-helper.sh")
    sub = parser.add_subparsers(dest="command", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--vault-dir")
    init = sub.add_parser("init", parents=[common])
    init.add_argument("--force", action=ACTION_STORE_TRUE)
    sub.add_parser(CMD_UPGRADE, parents=[common])
    append = sub.add_parser(CMD_APPEND, parents=[common])
    append.add_argument("--actor", required=True)
    append.add_argument("--action", required=True)
    append.add_argument("--target-collection", required=True)
    append.add_argument("--result", required=True)
    append.add_argument("--session-id")
    append.add_argument("--reason")
    verify = sub.add_parser("verify", parents=[common])
    verify.add_argument("--log")
    verify.add_argument("--receipt", action="append")
    verify.add_argument("--trusted-public-key")
    verify.add_argument("--trusted-pq-public-key")
    verify.add_argument("--trusted-peer-keys")
    verify.add_argument("--require-pq-signatures", action=ACTION_STORE_TRUE)
    receipt = sub.add_parser(CMD_RECEIPT, parents=[common])
    receipt.add_argument("--head", required=True)
    receipt.add_argument("--sequence", required=True, type=int)
    receipt.add_argument("--observer-device", required=True)
    receipt.add_argument("--output")
    anchor = sub.add_parser(CMD_ANCHOR, parents=[common])
    anchor.add_argument("--head", required=True)
    anchor.add_argument("--sequence", required=True, type=int)
    anchor.add_argument("--output")
    replicate = sub.add_parser("replicate", parents=[common])
    replicate.add_argument("--output-dir", required=True)
    report = sub.add_parser("report", parents=[common])
    report.add_argument("--json", action=ACTION_STORE_TRUE)
    return parser


def main(argv: list[str]) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return {
            "init": cmd_init,
            CMD_UPGRADE: cmd_upgrade,
            CMD_APPEND: cmd_append,
            "verify": cmd_verify,
            CMD_RECEIPT: cmd_receipt,
            CMD_ANCHOR: cmd_anchor,
            "replicate": cmd_replicate,
            "report": cmd_report,
        }[args.command](args)
    except AuditError as exc:
        print(f"{exc.code}: {exc}", file=sys.stderr)
        return exc.exit_code


raise SystemExit(main(sys.argv[1:]))
PY
	exit $?
	;;
*)
	printf '%s\n' "[ERROR] Unknown Vault audit command: $command" >&2
	usage >&2
	exit 2
	;;
esac
