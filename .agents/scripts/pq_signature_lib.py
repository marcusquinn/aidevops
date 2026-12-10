#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared FIPS 204 ML-DSA-65 signing, verification, and manifest primitives.

Uses cryptography 50+ when available, with a root-safe OpenSSL 3.5+ CLI fallback
so isolated system Python processes can also sign and verify. All keys use
standard seed-only PKCS8 PEM (private) and SPKI PEM (public) for 3-way
interoperability between Python cryptography, OpenSSL, and Node.js 24+.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import json
import sys
from pathlib import Path
from typing import Any

from _pq_openssl_backend import (
    generate_keypair_openssl,
    openssl_executable,
    sign_raw_openssl,
    temp_root as _temp_root,
    verify_raw_openssl as _verify_raw_openssl,
    write_file_atomic as _write_file_atomic,
)

try:
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.mldsa import (
        MLDSA65PrivateKey,
        MLDSA65PublicKey,
    )
except ImportError:
    InvalidSignature = Exception  # type: ignore[assignment,misc]
    serialization = None  # type: ignore[assignment]
    MLDSA65PrivateKey = None  # type: ignore[assignment]
    MLDSA65PublicKey = None  # type: ignore[assignment]

PQ_SIG_SCHEMA = "aidevops-pq-signature/v1"
PQ_SIG_ALGORITHM = "ml-dsa-65"
DUAL_SIG_ALGORITHM = "ed25519+ml-dsa-65"
MANIFEST_SCHEMA = "aidevops-release-manifest/v1"
MANIFEST_NAMESPACE = "aidevops-release-manifest-v1"
CHECKPOINT_SCHEMA = "aidevops-pq-checkpoint/v1"
CHECKPOINT_NAMESPACE = "aidevops-pq-checkpoint-v1"
MLDSA65_SIG_BYTES = 3309
PQ_DOMAIN_PREFIX = b"aidevops-mldsa65-v1\n"
ARMOR_BEGIN = "-----BEGIN AIDEVOPS ML-DSA-65 SIGNATURE-----"
ARMOR_END = "-----END AIDEVOPS ML-DSA-65 SIGNATURE-----"


class PqSignatureError(RuntimeError):
    """Typed failure for ML-DSA-65 operations."""

    def __init__(self, code: str, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.code = code
        self.exit_code = exit_code


def b64e(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def b64d(value: Any) -> bytes:
    if not isinstance(value, str) or not value:
        raise PqSignatureError("PQ_SIG_INVALID", "ML-DSA-65 signature value is missing", 3)
    try:
        return base64.b64decode(
            (value + ("=" * (-len(value) % 4))).encode("ascii"),
            altchars=b"-_",
            validate=True,
        )
    except (UnicodeEncodeError, binascii.Error, ValueError) as exc:
        raise PqSignatureError("PQ_SIG_INVALID", "ML-DSA-65 base64url data is malformed", 3) from exc


def canonical_json(value: Any) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")


def domain_message(namespace: str, payload: bytes) -> bytes:
    if not namespace or any(ch in namespace for ch in "\n\r\x00"):
        raise PqSignatureError("PQ_NAMESPACE_INVALID", "ML-DSA-65 namespace is invalid", 2)
    return PQ_DOMAIN_PREFIX + namespace.encode("utf-8") + b"\n" + payload


def _has_python_mldsa() -> bool:
    return MLDSA65PrivateKey is not None and MLDSA65PublicKey is not None and serialization is not None


def backend_name() -> str:
    if _has_python_mldsa():
        return "python-cryptography"
    if openssl_executable() is not None:
        return "openssl"
    raise PqSignatureError(
        "PQ_RUNTIME_UNAVAILABLE",
        "ML-DSA-65 requires managed Vault Python (cryptography 50+) or trusted OpenSSL 3.5+",
        5,
    )


def generate_keypair(private_path: Path, public_path: Path, *, public_owner_uid: int | None = None) -> None:
    if _has_python_mldsa():
        key = MLDSA65PrivateKey.generate()
        priv_pem = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        pub_pem = key.public_key().public_bytes(
            serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        _write_file_atomic(private_path, priv_pem, 0o600)
        _write_file_atomic(public_path, pub_pem, 0o644, owner_uid=public_owner_uid)
        return
    openssl = openssl_executable()
    if openssl is None:
        backend_name()
    generate_keypair_openssl(openssl, private_path, public_path, public_owner_uid=public_owner_uid)


def _sign_raw(private_key_path: Path, message: bytes) -> bytes:
    if _has_python_mldsa():
        key = serialization.load_pem_private_key(private_key_path.read_bytes(), password=None)
        if not isinstance(key, MLDSA65PrivateKey):
            raise PqSignatureError("PQ_KEY_INVALID", "Private key is not ML-DSA-65", 3)
        return key.sign(message)
    openssl = openssl_executable()
    if openssl is None:
        backend_name()
    sig = sign_raw_openssl(openssl, private_key_path, message)
    if sig is None:
        raise PqSignatureError("PQ_SIGN_FAILED", "ML-DSA-65 signing failed", 4)
    return sig


def sign_bytes(private_key_path: Path, namespace: str, payload: bytes) -> dict[str, str]:
    sig = _sign_raw(private_key_path, domain_message(namespace, payload))
    if len(sig) != MLDSA65_SIG_BYTES:
        raise PqSignatureError("PQ_SIGN_FAILED", "Unexpected ML-DSA-65 signature length", 4)
    return {
        "schema": PQ_SIG_SCHEMA,
        "algorithm": PQ_SIG_ALGORITHM,
        "namespace": namespace,
        "signature": b64e(sig),
    }


def _verify_raw_python(public_key_pem: bytes, message: bytes, signature: bytes) -> bool:
    try:
        pub = serialization.load_pem_public_key(public_key_pem)
        if isinstance(pub, MLDSA65PublicKey):
            pub.verify(signature, message)
            return True
    except (InvalidSignature, ValueError):
        return False
    return False


def _verify_raw_bytes(public_key_pem: bytes, message: bytes, signature: bytes) -> bool:
    if len(signature) != MLDSA65_SIG_BYTES:
        return False
    if _has_python_mldsa():
        return _verify_raw_python(public_key_pem, message, signature)
    return _verify_raw_openssl(public_key_pem, message, signature)


def validate_envelope_shape(envelope: Any, namespace: str) -> bytes:
    if not isinstance(envelope, dict):
        raise PqSignatureError("PQ_SIG_INVALID", "ML-DSA-65 envelope must be a JSON object", 3)
    if set(envelope) != {"schema", "algorithm", "namespace", "signature"}:
        raise PqSignatureError("PQ_SIG_UNSUPPORTED", "ML-DSA-65 envelope fields are unsupported", 3)
    if envelope.get("schema") != PQ_SIG_SCHEMA or envelope.get("algorithm") != PQ_SIG_ALGORITHM:
        raise PqSignatureError("PQ_SIG_UNSUPPORTED", "Unsupported ML-DSA-65 signature format", 3)
    if envelope.get("namespace") != namespace:
        raise PqSignatureError("PQ_NAMESPACE_MISMATCH", "ML-DSA-65 signature namespace mismatch", 4)
    raw_sig = envelope.get("signature")
    if not isinstance(raw_sig, str):
        raise PqSignatureError("PQ_SIG_INVALID", "ML-DSA-65 signature must be a string", 3)
    sig_bytes = b64d(raw_sig)
    if len(sig_bytes) != MLDSA65_SIG_BYTES:
        raise PqSignatureError("PQ_SIG_INVALID", "ML-DSA-65 signature length is invalid", 3)
    return sig_bytes


def verify_envelope_bytes(public_key_pem: bytes, namespace: str, payload: bytes, envelope: Any) -> bool:
    sig_bytes = validate_envelope_shape(envelope, namespace)
    return _verify_raw_bytes(public_key_pem, domain_message(namespace, payload), sig_bytes)


def verify_envelope(public_key_path: Path, namespace: str, payload: bytes, envelope: Any) -> bool:
    return verify_envelope_bytes(public_key_path.read_bytes(), namespace, payload, envelope)


def format_armored(envelope: dict[str, str]) -> str:
    return "\n".join([
        ARMOR_BEGIN,
        f"schema: {envelope['schema']}",
        f"algorithm: {envelope['algorithm']}",
        f"namespace: {envelope['namespace']}",
        f"signature: {envelope['signature']}",
        ARMOR_END,
    ])


def parse_armored(text: str) -> dict[str, str]:
    lines = [line.strip() for line in text.strip().splitlines() if line.strip()]
    if len(lines) != 6 or lines[0] != ARMOR_BEGIN or lines[-1] != ARMOR_END:
        raise PqSignatureError("PQ_SIG_UNSUPPORTED", "Unsupported armored ML-DSA-65 signature block", 3)
    parsed: dict[str, str] = {}
    for line in lines[1:-1]:
        if ": " not in line:
            raise PqSignatureError("PQ_SIG_INVALID", "Malformed armored ML-DSA-65 header", 3)
        key, val = line.split(": ", 1)
        if key in parsed:
            raise PqSignatureError("PQ_SIG_INVALID", "Duplicate armored ML-DSA-65 field", 3)
        parsed[key] = val
    return parsed


def fingerprint_public_key(public_key_path: Path) -> str:
    pem = public_key_path.read_text(encoding="utf-8").strip().splitlines()
    if len(pem) < 3 or pem[0] != "-----BEGIN PUBLIC KEY-----" or pem[-1] != "-----END PUBLIC KEY-----":
        raise PqSignatureError("PQ_KEY_INVALID", "Public key must be SPKI PEM", 3)
    der = base64.b64decode("".join(pem[1:-1]).encode("ascii"), validate=True)
    digest = base64.b64encode(hashlib.sha256(der).digest()).decode("ascii").rstrip("=")
    return f"SHA256:{digest}"


def _read_payload(path: str | None) -> bytes:
    if path and path != "-":
        return Path(path).read_bytes()
    return sys.stdin.buffer.read()


def _cmd_sign(args: argparse.Namespace) -> int:
    envelope = sign_bytes(Path(args.key), args.namespace, _read_payload(args.payload))
    output = format_armored(envelope) if args.armored else json.dumps(envelope, sort_keys=True)
    if args.output:
        _write_file_atomic(Path(args.output), (output + "\n").encode("utf-8"), 0o644)
    else:
        print(output)
    return 0


def _cmd_verify(args: argparse.Namespace) -> int:
    raw_sig = Path(args.signature).read_text(encoding="utf-8")
    envelope = parse_armored(raw_sig) if ARMOR_BEGIN in raw_sig else json.loads(raw_sig)
    if not verify_envelope(Path(args.pub), args.namespace, _read_payload(args.payload), envelope):
        raise PqSignatureError("PQ_SIG_BAD", "ML-DSA-65 signature verification failed", 4)
    print("VERIFIED")
    return 0


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("runtime-check")
    kg = sub.add_parser("keygen")
    kg.add_argument("--private", required=True)
    kg.add_argument("--public", required=True)
    kg.add_argument("--public-owner-uid", type=int)
    fp = sub.add_parser("fingerprint")
    fp.add_argument("--pub", required=True)
    sn = sub.add_parser("sign")
    sn.add_argument("--key", required=True)
    sn.add_argument("--namespace", required=True)
    sn.add_argument("--payload")
    sn.add_argument("--output")
    sn.add_argument("--armored", action="store_true")
    vf = sub.add_parser("verify")
    vf.add_argument("--pub", required=True)
    vf.add_argument("--namespace", required=True)
    vf.add_argument("--signature", required=True)
    vf.add_argument("--payload")
    sm = sub.add_parser("sign-manifest")
    sm.add_argument("--repo", required=True)
    sm.add_argument("--version", required=True)
    sm.add_argument("--commit", required=True)
    sm.add_argument("--tag")
    sm.add_argument("--ssh-key", required=True)
    sm.add_argument("--pq-key", required=True)
    sm.add_argument("--pq-pub", required=True)
    sm.add_argument("--file", action="append", required=True)
    sm.add_argument("--output", required=True)
    vm = sub.add_parser("verify-manifest")
    vm.add_argument("--manifest", required=True)
    vm.add_argument("--ssh-pub", required=True)
    vm.add_argument("--pq-pub", required=True)
    vm.add_argument("--signer-identity", default="6428977+marcusquinn@users.noreply.github.com")
    vm.add_argument("--expected-commit")
    vm.add_argument("--expected-version")
    vm.add_argument("--expected-tag")
    vm.add_argument("--repo")
    wc = sub.add_parser("write-checkpoint")
    wc.add_argument("--ssh-key", required=True)
    wc.add_argument("--ssh-pub", required=True)
    wc.add_argument("--pq-key", required=True)
    wc.add_argument("--pq-pub", required=True)
    wc.add_argument("--output", required=True)
    wc.add_argument("--checkpoint-at", type=int)
    wc.add_argument("--owner-uid", type=int)
    vc = sub.add_parser("verify-checkpoint")
    vc.add_argument("--checkpoint", required=True)
    vc.add_argument("--ssh-pub", required=True)
    vc.add_argument("--pq-pub", required=True)
    return parser


def _cmd_runtime_check(_args: argparse.Namespace) -> int:
    print(backend_name())
    return 0


def _cmd_keygen(args: argparse.Namespace) -> int:
    generate_keypair(Path(args.private), Path(args.public), public_owner_uid=args.public_owner_uid)
    print(fingerprint_public_key(Path(args.public)))
    return 0


def _cmd_fingerprint(args: argparse.Namespace) -> int:
    print(fingerprint_public_key(Path(args.pub)))
    return 0


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    try:
        from _pq_manifest_checkpoint import (
            cmd_sign_manifest,
            cmd_verify_checkpoint,
            cmd_verify_manifest,
            cmd_write_checkpoint,
        )

        dispatch = {
            "runtime-check": _cmd_runtime_check,
            "keygen": _cmd_keygen,
            "fingerprint": _cmd_fingerprint,
            "sign": _cmd_sign,
            "verify": _cmd_verify,
            "sign-manifest": cmd_sign_manifest,
            "verify-manifest": cmd_verify_manifest,
            "write-checkpoint": cmd_write_checkpoint,
            "verify-checkpoint": cmd_verify_checkpoint,
        }
        return dispatch[args.command](args)
    except (PqSignatureError, OSError, json.JSONDecodeError, ValueError) as exc:
        code = exc.code if isinstance(exc, PqSignatureError) else "PQ_SIG_ERROR"
        exit_code = exc.exit_code if isinstance(exc, PqSignatureError) else 1
        print(f"{code}: {exc}", file=sys.stderr)
        return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
