#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Dual-signed Ed25519 + ML-DSA-65 release manifest, checkpoint, and SSH binding helpers."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import stat
import subprocess  # nosec B404 -- fixed trusted ssh-keygen argv list, never a shell
import tempfile
import time
from pathlib import Path
from typing import Any

from pq_signature_lib import (
    ARMOR_BEGIN,
    CHECKPOINT_NAMESPACE,
    CHECKPOINT_SCHEMA,
    DUAL_SIG_ALGORITHM,
    MANIFEST_NAMESPACE,
    MANIFEST_SCHEMA,
    PqSignatureError,
    _temp_root,
    _write_file_atomic,
    canonical_json,
    fingerprint_public_key,
    parse_armored,
    sign_bytes,
    verify_envelope,
    verify_envelope_bytes,
)
from trusted_executable import require_trusted_executable

MANIFEST_ENVELOPE_KEYS = frozenset({"manifest", "ed25519_signature", "pq_signature"})
CHECKPOINT_ENVELOPE_KEYS = frozenset({"checkpoint", "ed25519_signature", "pq_signature"})


def _validate_ed25519_pub_line(ssh_pub: Path) -> str:
    pub_line = ssh_pub.read_text(encoding="utf-8").strip()
    if "\n" in pub_line or "\r" in pub_line or not pub_line.startswith("ssh-ed25519 "):
        raise PqSignatureError("SSH_PUB_INVALID", "Ed25519 public key must be a single ssh-ed25519 line", 3)
    return pub_line


def _ssh_sign(ssh_key: Path, namespace: str, payload: bytes) -> str:
    ssh_keygen = require_trusted_executable("ssh-keygen")
    res = subprocess.run(  # nosec B603 -- fixed ssh-keygen signing args.
        [ssh_keygen, "-Y", "sign", "-f", str(ssh_key), "-n", namespace, "-q", "-"],
        input=payload,
        capture_output=True,
        timeout=10,
        check=False,
    )
    if res.returncode != 0 or not res.stdout:
        raise PqSignatureError("SSH_SIGN_FAILED", "Ed25519 SSH signing failed", 4)
    return res.stdout.decode("utf-8").strip()


def _ssh_verify(
    ssh_pub: Path,
    target: tuple[str, str],
    payload: bytes,
    signature: str,
) -> bool:
    identity, namespace = target
    pub_line = _validate_ed25519_pub_line(ssh_pub)
    ssh_keygen = require_trusted_executable("ssh-keygen")
    with tempfile.TemporaryDirectory(prefix="ssh-verify-", dir=_temp_root()) as tmp_dir:
        os.chmod(tmp_dir, 0o700)
        signers = Path(tmp_dir) / "allowed_signers"
        sig_file = Path(tmp_dir) / "sig"
        signers.write_text(f'{identity} namespaces="{namespace}" {pub_line}\n', encoding="utf-8")
        sig_file.write_text(signature + "\n", encoding="utf-8")
        res = subprocess.run(  # nosec B603 -- fixed ssh-keygen verify args.
            [ssh_keygen, "-Y", "verify", "-f", str(signers), "-I", identity, "-n", namespace, "-s", str(sig_file)],
            input=payload,
            capture_output=True,
            timeout=10,
            check=False,
        )
        return res.returncode == 0


def _assert_no_symlink_components(repo_root: Path, rel: str) -> Path:
    candidate = repo_root
    for part in Path(rel).parts:
        if part in ("", ".", ".."):
            raise PqSignatureError("MANIFEST_FILE_INVALID", f"Invalid relative manifest path: {rel}", 2)
        candidate = candidate / part
        if os.path.islink(candidate):
            raise PqSignatureError("MANIFEST_FILE_INVALID", f"Symlink component refused in manifest: {rel}", 2)
    return candidate


def _hash_files(repo_root: Path, rel_paths: list[str]) -> dict[str, str]:
    digests: dict[str, str] = {}
    resolved_root = repo_root.resolve(strict=True)
    for rel in sorted(set(rel_paths)):
        candidate = _assert_no_symlink_components(resolved_root, rel)
        target = candidate.resolve(strict=True)
        if resolved_root not in target.parents or not stat.S_ISREG(target.lstat().st_mode):
            raise PqSignatureError("MANIFEST_FILE_INVALID", f"Invalid manifest file: {rel}", 2)
        digests[rel] = hashlib.sha256(target.read_bytes()).hexdigest()
    return digests


def cmd_sign_manifest(args: argparse.Namespace) -> int:
    repo_root = Path(args.repo).resolve()
    files = _hash_files(repo_root, args.file)
    record = {
        "schema": MANIFEST_SCHEMA,
        "version": args.version,
        "tag": args.tag or f"v{args.version}",
        "commit": args.commit,
        "signed_at": int(time.time()),
        "signature_algorithm": DUAL_SIG_ALGORITHM,
        "pq_key_fingerprint": fingerprint_public_key(Path(args.pq_pub)),
        "files": files,
    }
    payload = canonical_json(record)
    envelope = {
        "manifest": record,
        "ed25519_signature": _ssh_sign(Path(args.ssh_key), MANIFEST_NAMESPACE, payload),
        "pq_signature": sign_bytes(Path(args.pq_key), MANIFEST_NAMESPACE, payload),
    }
    _write_file_atomic(
        Path(args.output),
        (json.dumps(envelope, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        0o644,
    )
    print(args.output)
    return 0


def _validate_manifest_metadata(record: Any, args: argparse.Namespace) -> dict[str, Any]:
    if not isinstance(record, dict) or record.get("schema") != MANIFEST_SCHEMA:
        raise PqSignatureError("MANIFEST_UNSUPPORTED", "Unsupported release manifest schema", 3)
    if record.get("signature_algorithm") != DUAL_SIG_ALGORITHM:
        raise PqSignatureError("MANIFEST_UNSUPPORTED", "Unsupported release manifest signature algorithm", 3)
    if record.get("pq_key_fingerprint") != fingerprint_public_key(Path(args.pq_pub)):
        raise PqSignatureError("MANIFEST_KEY_MISMATCH", "Release manifest ML-DSA-65 fingerprint mismatch", 4)
    if args.expected_commit and record.get("commit") != args.expected_commit:
        raise PqSignatureError("MANIFEST_COMMIT_MISMATCH", "Release manifest commit mismatch", 4)
    if args.expected_version and record.get("version") != args.expected_version:
        raise PqSignatureError("MANIFEST_VERSION_MISMATCH", "Release manifest version mismatch", 4)
    if args.expected_tag and record.get("tag") != args.expected_tag:
        raise PqSignatureError("MANIFEST_TAG_MISMATCH", "Release manifest tag mismatch", 4)
    return record


def cmd_verify_manifest(args: argparse.Namespace) -> int:
    doc = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    if not isinstance(doc, dict) or set(doc) != MANIFEST_ENVELOPE_KEYS:
        raise PqSignatureError("MANIFEST_UNSUPPORTED", "Unsupported release manifest envelope fields", 3)
    record = _validate_manifest_metadata(doc.get("manifest"), args)
    ed_sig = doc.get("ed25519_signature")
    if not isinstance(ed_sig, str):
        raise PqSignatureError("MANIFEST_BAD_ED25519", "Release manifest Ed25519 signature is missing", 4)
    payload = canonical_json(record)
    if not _ssh_verify(Path(args.ssh_pub), (args.signer_identity, MANIFEST_NAMESPACE), payload, ed_sig):
        raise PqSignatureError("MANIFEST_BAD_ED25519", "Release manifest Ed25519 signature failed", 4)
    if not verify_envelope(Path(args.pq_pub), MANIFEST_NAMESPACE, payload, doc.get("pq_signature")):
        raise PqSignatureError("MANIFEST_BAD_PQ", "Release manifest ML-DSA-65 signature failed", 4)
    if args.repo:
        manifest_files = record.get("files")
        if not isinstance(manifest_files, dict) or not manifest_files:
            raise PqSignatureError("MANIFEST_DIGEST_MISMATCH", "Release manifest file map is empty", 4)
        actual = _hash_files(Path(args.repo).resolve(), list(manifest_files.keys()))
        if actual != manifest_files:
            raise PqSignatureError(
                "MANIFEST_DIGEST_MISMATCH",
                "Release manifest file checksums do not match repository",
                4,
            )
    print("VERIFIED")
    return 0


def cmd_write_checkpoint(args: argparse.Namespace) -> int:
    checkpoint_at = int(args.checkpoint_at) if args.checkpoint_at else int(time.time())
    if checkpoint_at <= 0:
        raise PqSignatureError("CHECKPOINT_INVALID", "Checkpoint timestamp must be positive", 3)
    pub_line = _validate_ed25519_pub_line(Path(args.ssh_pub))
    record = {
        "schema": CHECKPOINT_SCHEMA,
        "checkpoint_at": checkpoint_at,
        "signature_algorithm": DUAL_SIG_ALGORITHM,
        "ed25519_public_key": pub_line,
        "pq_key_fingerprint": fingerprint_public_key(Path(args.pq_pub)),
    }
    payload = canonical_json(record)
    envelope = {
        "checkpoint": record,
        "ed25519_signature": _ssh_sign(Path(args.ssh_key), CHECKPOINT_NAMESPACE, payload),
        "pq_signature": sign_bytes(Path(args.pq_key), CHECKPOINT_NAMESPACE, payload),
    }
    _write_file_atomic(
        Path(args.output),
        (json.dumps(envelope, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        0o644,
        owner_uid=getattr(args, "owner_uid", None),
    )
    print(checkpoint_at)
    return 0


def _validate_checkpoint_record(record: Any, args: argparse.Namespace) -> tuple[dict[str, Any], int]:
    if not isinstance(record, dict) or record.get("schema") != CHECKPOINT_SCHEMA:
        raise PqSignatureError("CHECKPOINT_INVALID", "Unsupported PQ checkpoint schema", 3)
    if record.get("signature_algorithm") != DUAL_SIG_ALGORITHM:
        raise PqSignatureError("CHECKPOINT_INVALID", "Unsupported PQ checkpoint algorithm", 3)
    checkpoint_at = record.get("checkpoint_at")
    if type(checkpoint_at) is not int or checkpoint_at <= 0:
        raise PqSignatureError("CHECKPOINT_INVALID", "Checkpoint timestamp must be a positive integer", 3)
    if record.get("ed25519_public_key") != _validate_ed25519_pub_line(Path(args.ssh_pub)):
        raise PqSignatureError("CHECKPOINT_KEY_MISMATCH", "Checkpoint Ed25519 key mismatch", 4)
    if record.get("pq_key_fingerprint") != fingerprint_public_key(Path(args.pq_pub)):
        raise PqSignatureError("CHECKPOINT_KEY_MISMATCH", "Checkpoint ML-DSA-65 fingerprint mismatch", 4)
    return record, checkpoint_at


def cmd_verify_checkpoint(args: argparse.Namespace) -> int:
    doc = json.loads(Path(args.checkpoint).read_text(encoding="utf-8"))
    if not isinstance(doc, dict) or set(doc) != CHECKPOINT_ENVELOPE_KEYS:
        raise PqSignatureError("CHECKPOINT_INVALID", "Unsupported PQ checkpoint envelope fields", 3)
    record, checkpoint_at = _validate_checkpoint_record(doc.get("checkpoint"), args)
    ed_sig = doc.get("ed25519_signature")
    if not isinstance(ed_sig, str):
        raise PqSignatureError("CHECKPOINT_BAD_SIG", "Checkpoint Ed25519 signature is missing", 4)
    payload = canonical_json(record)
    if not _ssh_verify(Path(args.ssh_pub), ("approval@aidevops.sh", CHECKPOINT_NAMESPACE), payload, ed_sig):
        raise PqSignatureError("CHECKPOINT_BAD_SIG", "Checkpoint Ed25519 signature invalid", 4)
    if not verify_envelope(Path(args.pq_pub), CHECKPOINT_NAMESPACE, payload, doc.get("pq_signature")):
        raise PqSignatureError("CHECKPOINT_BAD_PQ_SIG", "Checkpoint ML-DSA-65 signature invalid", 4)
    print(checkpoint_at)
    return 0


def verify_pq_binding_file(
    path: Path,
    grant: dict[str, Any],
    raw: bytes,
    target: tuple[str, Any],
) -> None:
    namespace, read_public_fn = target
    sig_alg = grant.get("signature_algorithm")
    if sig_alg is not None and sig_alg != DUAL_SIG_ALGORITHM:
        raise ValueError("unsupported SSH grant signature algorithm")
    pq_pub = Path.home() / ".aidevops/approval-keys/approval-mldsa65.pub"
    pq_sig_path = Path(str(path) + ".pqsig")
    require_pq = os.environ.get("AIDEVOPS_REQUIRE_PQ_SIGNATURES") == "1"
    pq_anchor_present = os.path.lexists(pq_pub)
    pq_sig_present = os.path.lexists(pq_sig_path)
    if not any((require_pq, pq_anchor_present, pq_sig_present, sig_alg == DUAL_SIG_ALGORITHM)):
        return
    if not pq_anchor_present:
        raise ValueError("owner ML-DSA-65 approval key is missing")
    pq_pub_bytes = read_public_fn(pq_pub)
    if not pq_sig_present:
        raise ValueError("SSH grant ML-DSA-65 signature is required")
    pq_sig_text = read_public_fn(pq_sig_path).decode("utf-8")
    try:
        envelope = parse_armored(pq_sig_text) if ARMOR_BEGIN in pq_sig_text else json.loads(pq_sig_text)
        verified = verify_envelope_bytes(pq_pub_bytes, namespace, raw, envelope)
    except (PqSignatureError, json.JSONDecodeError) as exc:
        raise ValueError(f"SSH grant ML-DSA-65 signature is invalid: {exc}") from exc
    if not verified:
        raise ValueError("SSH grant ML-DSA-65 signature is invalid")
