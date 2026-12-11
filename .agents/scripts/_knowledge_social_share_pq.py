#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Post-quantum hybrid ML-KEM-768+X25519 HPKE helpers for social sharing."""

from __future__ import annotations

from typing import Any, Callable

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey

try:
    from cryptography.hazmat.primitives import hpke
    from cryptography.hazmat.primitives.asymmetric.mlkem import (
        MLKEM768PrivateKey,
        MLKEM768PublicKey,
    )
except ImportError:
    hpke = None
    MLKEM768PrivateKey = None
    MLKEM768PublicKey = None

KEM_ALGORITHM = "hpke-mlkem768x25519-hkdfsha256-aes256gcm"
MLKEM768_SEED_BYTES = 64
MLKEM768_PUBLIC_BYTES = 1184
BATCH_SCHEMA_PQ = 2
WRAP_INFO_PQ = b"aidevops-social-shared-key-wrap-v2"
PQ_WRAP_FIELDS = frozenset(
    {"recipient_principal_id", "recipient_device_id", "kem_algorithm", "ciphertext"}
)


def require_pq_runtime(error_cls: type[Exception]) -> None:
    if hpke is None or MLKEM768PrivateKey is None or MLKEM768PublicKey is None:
        raise error_cls(
            "SOCIAL_SHARE_PQ_UNAVAILABLE",
            "post-quantum sharing requires the managed Vault runtime (cryptography 50+)",
            5,
        )


def _pq_suite(error_cls: type[Exception]) -> Any:
    require_pq_runtime(error_cls)
    return hpke.Suite(hpke.KEM.MLKEM768_X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.AES_256_GCM)


def append_identity_kem(
    payload: dict[str, Any],
    identity: Any,
    encode_b64: Callable[[bytes], str],
) -> dict[str, Any]:
    if identity.kem_public_key is not None:
        payload["kem_algorithm"] = identity.kem_algorithm or KEM_ALGORITHM
        payload["kem_public_key"] = encode_b64(identity.kem_public_key)
    return payload


def parse_identity_kem(
    payload: dict[str, Any],
    base_fields: set[str],
    decode_b64: Callable[[str, str, int | None], bytes],
    error_cls: type[Exception],
) -> tuple[str | None, bytes | None]:
    pq_fields = base_fields | {"kem_algorithm", "kem_public_key"}
    if set(payload) not in (base_fields, pq_fields):
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "sharing identity fields are invalid", 3)
    if "kem_public_key" not in payload:
        return None, None
    kem_alg = payload.get("kem_algorithm")
    kem_pub_raw = payload.get("kem_public_key")
    if kem_alg != KEM_ALGORITHM or not isinstance(kem_pub_raw, str):
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "unsupported sharing KEM algorithm", 3)
    require_pq_runtime(error_cls)
    kem_public = decode_b64(kem_pub_raw, "KEM public key", MLKEM768_PUBLIC_BYTES)
    try:
        MLKEM768PublicKey.from_public_bytes(kem_public)
    except ValueError as error:
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "sharing KEM public key is invalid", 3) from error
    return KEM_ALGORITHM, kem_public


def load_seed_keypair(
    key: dict[str, Any],
    spec: tuple[str, str, str, str, int, Any, Callable[[type[Exception]], None]],
    codecs: tuple[Callable[[bytes], str], Callable[[str, str, int | None], bytes], type[Exception]],
) -> tuple[str | None, bytes | None, Any | None]:
    seed_field, pub_field, algorithm, label, seed_len, key_cls, require_fn = spec
    encode_b64, decode_b64, error_cls = codecs
    seed_raw = key.get(seed_field)
    pub_raw = key.get(pub_field)
    if seed_raw is None and pub_raw is None:
        return None, None, None
    if not isinstance(seed_raw, str) or not isinstance(pub_raw, str):
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", f"Vault message {label} key fields are incomplete", 3)
    require_fn(error_cls)
    private_key = key_cls.from_seed_bytes(decode_b64(seed_raw, f"{label} private seed", seed_len))
    public_key = private_key.public_key().public_bytes_raw()
    if encode_b64(public_key) != pub_raw:
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", f"Vault message {label} key pair mismatch", 3)
    return algorithm, public_key, private_key


def load_device_kem(
    key: dict[str, Any],
    encode_b64: Callable[[bytes], str],
    decode_b64: Callable[[str, str, int | None], bytes],
    error_cls: type[Exception],
) -> tuple[str | None, bytes | None, Any | None]:
    return load_seed_keypair(
        key,
        ("kem_private_seed", "kem_public_key", KEM_ALGORITHM, "ML-KEM", MLKEM768_SEED_BYTES, MLKEM768PrivateKey, require_pq_runtime),
        (encode_b64, decode_b64, error_cls),
    )


def pq_wrap_info(
    header: dict[str, Any],
    recipient: Any,
    canonical_fn: Callable[[Any], bytes],
) -> bytes:
    context = {
        "schema_version": header["schema_version"],
        "distribution_id": header["distribution_id"],
        "workspace_id": header["workspace_id"],
        "corpus_id": header["corpus_id"],
        "key_generation": header["key_generation"],
        "batch_sequence": header["batch_sequence"],
        "sender_principal_id": header["sender_principal_id"],
        "sender_device_id": header["sender_device_id"],
        "sender_signing_public_key": header["sender_signing_public_key"],
        "recipient_principal_id": recipient.principal_id,
        "recipient_device_id": recipient.device_id,
        "kem_algorithm": KEM_ALGORITHM,
    }
    return WRAP_INFO_PQ + b"\n" + canonical_fn(context)


def select_batch_schema(
    recipients: Any,
    allow_legacy: bool,
    base_schema: int,
    error_cls: type[Exception],
) -> int:
    all_pq = all(item.kem_public_key is not None for item in recipients)
    if not all_pq and not allow_legacy:
        raise error_cls(
            "SOCIAL_SHARE_RECIPIENT_NOT_PQ",
            "sharing recipient identity has no ML-KEM key; upgrade and re-grant or pass --allow-legacy-recipients",
            3,
        )
    return BATCH_SCHEMA_PQ if all_pq else base_schema


def validate_pq_batch_wraps(
    header: dict[str, Any],
    wraps: list[dict[str, Any]],
    error_cls: type[Exception],
) -> None:
    if int(header["schema_version"]) == BATCH_SCHEMA_PQ and any(
        item.get("kem_algorithm") != KEM_ALGORITHM for item in wraps
    ):
        raise error_cls(
            "SOCIAL_SHARE_INVALID",
            "schema 2 post-quantum batch requires hybrid ML-KEM wraps for every recipient",
            3,
        )


def dispatch_wrap_content_key(
    content_key: bytes,
    header: dict[str, Any],
    recipient: Any,
    callbacks: tuple[Any, ...],
) -> dict[str, Any]:
    classical_wrap, encode_b64, canonical_fn, error_cls = callbacks
    if recipient.kem_public_key is not None:
        return wrap_content_key_pq(content_key, header, recipient, (encode_b64, canonical_fn, error_cls))
    return classical_wrap(content_key, header, recipient)


def dispatch_unwrap_content_key(
    wrap: dict[str, Any],
    header: dict[str, Any],
    recipient: Any,
    callbacks: tuple[Any, ...],
) -> bytes:
    classical_unwrap, decode_b64, canonical_fn, error_cls = callbacks
    if "kem_algorithm" in wrap:
        return unwrap_content_key_pq(wrap, header, recipient, (decode_b64, canonical_fn, error_cls))
    if int(header["schema_version"]) == BATCH_SCHEMA_PQ:
        raise error_cls(
            "SOCIAL_SHARE_INVALID",
            "schema 2 post-quantum batch refuses classical key wrap",
            3,
        )
    return classical_unwrap(wrap, header, recipient)


def wrap_content_key_pq(
    content_key: bytes,
    header: dict[str, Any],
    recipient: Any,
    helpers: tuple[Callable[[bytes], str], Callable[[Any], bytes], type[Exception]],
) -> dict[str, Any]:
    encode_b64, canonical_fn, error_cls = helpers
    require_pq_runtime(error_cls)
    if recipient.kem_public_key is None or recipient.kem_algorithm != KEM_ALGORITHM:
        raise error_cls("SOCIAL_SHARE_RECIPIENT_NOT_PQ", "recipient has no ML-KEM key", 3)
    recipient_pq_pub = hpke.MLKEM768X25519PublicKey(
        MLKEM768PublicKey.from_public_bytes(recipient.kem_public_key),
        X25519PublicKey.from_public_bytes(recipient.encryption_public_key),
    )
    ciphertext = _pq_suite(error_cls).encrypt(
        content_key, recipient_pq_pub, info=pq_wrap_info(header, recipient, canonical_fn)
    )
    return {
        "recipient_principal_id": recipient.principal_id,
        "recipient_device_id": recipient.device_id,
        "kem_algorithm": KEM_ALGORITHM,
        "ciphertext": encode_b64(ciphertext),
    }


def unwrap_content_key_pq(
    wrap: dict[str, Any],
    header: dict[str, Any],
    recipient: Any,
    helpers: tuple[Callable[[str, str, int | None], bytes], Callable[[Any], bytes], type[Exception]],
) -> bytes:
    decode_b64, canonical_fn, error_cls = helpers
    if set(wrap) != PQ_WRAP_FIELDS or wrap.get("kem_algorithm") != KEM_ALGORITHM:
        raise error_cls("SOCIAL_SHARE_INVALID", "unsupported sharing key-wrap algorithm", 3)
    if recipient.kem_private_key is None:
        raise error_cls(
            "SOCIAL_SHARE_PQ_KEY_MISSING",
            "local device has no ML-KEM key; run vault-message-helper.sh upgrade",
            3,
        )
    require_pq_runtime(error_cls)
    own_pq = hpke.MLKEM768X25519PrivateKey(
        recipient.kem_private_key, recipient.encryption_private_key
    )
    ciphertext = decode_b64(str(wrap.get("ciphertext", "")), "wrapped content key", None)
    try:
        return _pq_suite(error_cls).decrypt(
            ciphertext,
            own_pq,
            info=pq_wrap_info(header, recipient.public, canonical_fn),
        )
    except Exception as error:
        raise error_cls("SOCIAL_SHARE_DECRYPT_FAILED", "content-key unwrap failed", 4) from error


def require_consistent_stored_kem(
    kem_alg: str | None, kem_pub: bytes | None, error_cls: type[Exception]
) -> None:
    """Fail closed on half-populated or unsupported stored KEM catalog columns."""
    if bool(kem_alg) != bool(kem_pub) or (kem_pub is not None and kem_alg != KEM_ALGORITHM):
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "invalid stored KEM identity", 3)
