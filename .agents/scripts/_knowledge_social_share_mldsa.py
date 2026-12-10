#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Post-quantum ML-DSA-65 dual-signature helpers for encrypted social sharing."""

from __future__ import annotations

import os
from typing import Any, Callable

from cryptography.exceptions import InvalidSignature

from _knowledge_social_share_pq import KEM_ALGORITHM, parse_identity_kem

try:
    from cryptography.hazmat.primitives.asymmetric.mldsa import (
        MLDSA65PrivateKey,
        MLDSA65PublicKey,
    )
except ImportError:
    MLDSA65PrivateKey = None
    MLDSA65PublicKey = None

SIG_ALGORITHM_PQ = "ed25519+ml-dsa-65"
MLDSA65_SEED_BYTES = 32
MLDSA65_PUBLIC_BYTES = 1952
MLDSA65_SIG_BYTES = 3309
PQ_DOMAIN_IDENTITY = b"aidevops-social-share-identity-mldsa65-v1\n"
PQ_DOMAIN_RECORD = b"aidevops-social-share-record-mldsa65-v1\n"
PQ_SIG_IDENTITY_FIELDS = frozenset({"pq_signature_algorithm", "pq_signing_public_key"})
KEM_IDENTITY_FIELDS = frozenset({"kem_algorithm", "kem_public_key"})


def require_mldsa_runtime(error_cls: type[Exception]) -> None:
    if MLDSA65PrivateKey is None or MLDSA65PublicKey is None:
        raise error_cls(
            "SOCIAL_SHARE_PQ_UNAVAILABLE",
            "ML-DSA-65 sharing signatures require the managed Vault runtime (cryptography 50+)",
            5,
        )


def load_device_pq_signing(
    key: dict[str, Any],
    encode_b64: Callable[[bytes], str],
    decode_b64: Callable[[str, str, int | None], bytes],
    error_cls: type[Exception],
) -> tuple[str | None, bytes | None, Any | None]:
    seed_raw = key.get("pq_signing_private_seed")
    pub_raw = key.get("pq_signing_public_key")
    if seed_raw is None and pub_raw is None:
        return None, None, None
    if not isinstance(seed_raw, str) or not isinstance(pub_raw, str):
        raise error_cls(
            "SOCIAL_SHARE_IDENTITY_INVALID",
            "Vault message ML-DSA-65 key fields are incomplete",
            3,
        )
    require_mldsa_runtime(error_cls)
    pq_private = MLDSA65PrivateKey.from_seed_bytes(
        decode_b64(seed_raw, "ML-DSA-65 private seed", MLDSA65_SEED_BYTES)
    )
    pq_public = pq_private.public_key().public_bytes_raw()
    if encode_b64(pq_public) != pub_raw:
        raise error_cls(
            "SOCIAL_SHARE_IDENTITY_INVALID",
            "Vault message ML-DSA-65 key pair mismatch",
            3,
        )
    return SIG_ALGORITHM_PQ, pq_public, pq_private


def append_identity_pq_fields(
    payload: dict[str, Any],
    identity: Any,
    encode_b64: Callable[[bytes], str],
) -> dict[str, Any]:
    if identity.kem_public_key is not None:
        payload["kem_algorithm"] = identity.kem_algorithm or KEM_ALGORITHM
        payload["kem_public_key"] = encode_b64(identity.kem_public_key)
    if identity.pq_signing_public_key is not None:
        payload["pq_signature_algorithm"] = identity.pq_signature_algorithm or SIG_ALGORITHM_PQ
        payload["pq_signing_public_key"] = encode_b64(identity.pq_signing_public_key)
    return payload


def parse_identity_pq_fields(
    payload: dict[str, Any],
    base_fields: set[str],
    decode_b64: Callable[[str, str, int | None], bytes],
    error_cls: type[Exception],
) -> tuple[str | None, bytes | None, str | None, bytes | None]:
    allowed = (
        base_fields,
        base_fields | KEM_IDENTITY_FIELDS,
        base_fields | PQ_SIG_IDENTITY_FIELDS,
        base_fields | KEM_IDENTITY_FIELDS | PQ_SIG_IDENTITY_FIELDS,
    )
    if set(payload) not in allowed:
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "sharing identity fields are invalid", 3)
    kem_payload = {k: v for k, v in payload.items() if k not in PQ_SIG_IDENTITY_FIELDS}
    kem_alg, kem_pub = parse_identity_kem(kem_payload, base_fields, decode_b64, error_cls)
    if "pq_signing_public_key" not in payload:
        return kem_alg, kem_pub, None, None
    pq_alg = payload.get("pq_signature_algorithm")
    pq_pub_raw = payload.get("pq_signing_public_key")
    if pq_alg != SIG_ALGORITHM_PQ or not isinstance(pq_pub_raw, str):
        raise error_cls(
            "SOCIAL_SHARE_IDENTITY_INVALID",
            "unsupported sharing ML-DSA-65 signature algorithm",
            3,
        )
    require_mldsa_runtime(error_cls)
    pq_pub = decode_b64(pq_pub_raw, "ML-DSA-65 public key", MLDSA65_PUBLIC_BYTES)
    try:
        MLDSA65PublicKey.from_public_bytes(pq_pub)
    except ValueError as error:
        raise error_cls(
            "SOCIAL_SHARE_IDENTITY_INVALID",
            "sharing ML-DSA-65 public key is invalid",
            3,
        ) from error
    return kem_alg, kem_pub, SIG_ALGORITHM_PQ, pq_pub


def _verify_mldsa(
    domain: bytes,
    value: dict[str, Any],
    signature: Any,
    context: tuple[bytes, Callable[[str, str, int | None], bytes], Callable[[Any], bytes], type[Exception]],
) -> None:
    public_key, decode_b64, canonical_fn, error_cls = context
    if not isinstance(signature, str):
        raise error_cls(
            "SOCIAL_SHARE_PQ_SIGNATURE_REQUIRED",
            "post-quantum ML-DSA-65 signature is required",
            4,
        )
    require_mldsa_runtime(error_cls)
    try:
        MLDSA65PublicKey.from_public_bytes(public_key).verify(
            decode_b64(signature, "ML-DSA-65 signature", MLDSA65_SIG_BYTES),
            domain + canonical_fn(value),
        )
    except (InvalidSignature, ValueError) as error:
        raise error_cls(
            "SOCIAL_SHARE_SIGNATURE_INVALID",
            "sharing ML-DSA-65 signature is invalid",
            4,
        ) from error


def sign_identity_envelope(
    descriptor: dict[str, Any],
    identity: Any,
    ed_sig: str,
    helpers: tuple[Callable[[bytes], str], Callable[[Any], bytes], type[Exception]],
) -> dict[str, Any]:
    encode_b64, canonical_fn, error_cls = helpers
    envelope: dict[str, Any] = {"identity": descriptor, "signature": ed_sig}
    if identity.pq_signing_private_key is not None:
        require_mldsa_runtime(error_cls)
        pq_sig = identity.pq_signing_private_key.sign(
            PQ_DOMAIN_IDENTITY + canonical_fn(descriptor)
        )
        envelope["signature_algorithm"] = SIG_ALGORITHM_PQ
        envelope["pq_signature"] = encode_b64(pq_sig)
    return envelope


def verify_identity_envelope_pq(
    envelope: dict[str, Any],
    descriptor: dict[str, Any],
    identity: Any,
    helpers: tuple[Callable[[str, str, int | None], bytes], Callable[[Any], bytes], type[Exception]],
) -> None:
    decode_b64, canonical_fn, error_cls = helpers
    keys = set(envelope)
    if keys not in ({"identity", "signature"}, {"identity", "signature", "signature_algorithm", "pq_signature"}):
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "sharing identity envelope fields are invalid", 3)
    sig_alg = envelope.get("signature_algorithm")
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise error_cls("SOCIAL_SHARE_UNSUPPORTED_ALGORITHM", "unsupported identity signature algorithm", 3)
    must_verify = (
        identity.pq_signing_public_key is not None
        or "pq_signature" in envelope
        or sig_alg is not None
        or os.environ.get("AIDEVOPS_REQUIRE_PQ_SIGNATURES") == "1"
    )
    if not must_verify:
        return
    if identity.pq_signing_public_key is None or sig_alg != SIG_ALGORITHM_PQ:
        raise error_cls("SOCIAL_SHARE_PQ_SIGNATURE_REQUIRED", "identity ML-DSA-65 signature is required", 4)
    _verify_mldsa(
        PQ_DOMAIN_IDENTITY,
        descriptor,
        envelope.get("pq_signature"),
        (identity.pq_signing_public_key, decode_b64, canonical_fn, error_cls),
    )


def sign_record_envelope(
    record: dict[str, Any],
    sender: Any,
    sign_ed: Callable[[dict[str, Any], Any], str],
    helpers: tuple[Callable[[bytes], str], Callable[[Any], bytes], type[Exception]],
) -> dict[str, Any]:
    encode_b64, canonical_fn, error_cls = helpers
    if sender.pq_signing_private_key is not None and sender.public.pq_signing_public_key is not None:
        require_mldsa_runtime(error_cls)
        record = {
            **record,
            "signature_algorithm": SIG_ALGORITHM_PQ,
            "sender_pq_signing_public_key": encode_b64(sender.public.pq_signing_public_key),
        }
        ed_sig = sign_ed(record, sender.signing_private_key)
        pq_sig = sender.pq_signing_private_key.sign(PQ_DOMAIN_RECORD + canonical_fn(record))
        return {"record": record, "signature": ed_sig, "pq_signature": encode_b64(pq_sig)}
    return {"record": record, "signature": sign_ed(record, sender.signing_private_key)}


def verify_record_envelope_pq(
    envelope: dict[str, Any],
    record: dict[str, Any],
    sender: Any,
    helpers: tuple[
        Callable[[bytes], str],
        Callable[[str, str, int | None], bytes],
        Callable[[Any], bytes],
        type[Exception],
    ],
) -> None:
    encode_b64, decode_b64, canonical_fn, error_cls = helpers
    if set(envelope) not in ({"record", "signature"}, {"record", "signature", "pq_signature"}):
        raise error_cls("SOCIAL_SHARE_INVALID", "sharing envelope fields are invalid", 3)
    sig_alg = record.get("signature_algorithm")
    if sig_alg is not None and sig_alg != SIG_ALGORITHM_PQ:
        raise error_cls("SOCIAL_SHARE_UNSUPPORTED_ALGORITHM", "unsupported sharing signature algorithm", 3)
    must_verify = (
        sender.pq_signing_public_key is not None
        or "pq_signature" in envelope
        or "signature_algorithm" in record
        or "sender_pq_signing_public_key" in record
        or os.environ.get("AIDEVOPS_REQUIRE_PQ_SIGNATURES") == "1"
    )
    if not must_verify:
        return
    if (
        sender.pq_signing_public_key is None
        or sig_alg != SIG_ALGORITHM_PQ
        or record.get("sender_pq_signing_public_key") != encode_b64(sender.pq_signing_public_key)
    ):
        raise error_cls(
            "SOCIAL_SHARE_PQ_SIGNATURE_REQUIRED",
            "post-quantum ML-DSA-65 signature is required for this sharing record",
            4,
        )
    _verify_mldsa(
        PQ_DOMAIN_RECORD,
        record,
        envelope.get("pq_signature"),
        (sender.pq_signing_public_key, decode_b64, canonical_fn, error_cls),
    )


def verify_pinned_pq_signing(
    trusted_row: Any,
    sender: Any,
    encode_b64: Callable[[bytes], str],
    error_cls: type[Exception],
) -> None:
    pinned_pq_pub = trusted_row["pq_signing_public_key"] if trusted_row is not None else None
    pinned_pq_alg = trusted_row["pq_signature_algorithm"] if trusted_row is not None else None
    if pinned_pq_pub is None:
        return
    if (
        sender.pq_signing_public_key is None
        or sender.pq_signature_algorithm != str(pinned_pq_alg)
        or encode_b64(sender.pq_signing_public_key) != str(pinned_pq_pub)
    ):
        raise error_cls(
            "SOCIAL_SHARE_SENDER_MISMATCH",
            "workspace sender ML-DSA-65 key does not match pinned catalog entry",
            4,
        )


def decode_stored_pq_signing(
    row: Any,
    decode_b64: Callable[[str, str, int | None], bytes],
    error_cls: type[Exception],
) -> tuple[str | None, bytes | None]:
    pq_pub_raw = row["pq_signing_public_key"]
    pq_alg = str(row["pq_signature_algorithm"]) if row["pq_signature_algorithm"] is not None else None
    if pq_pub_raw is None:
        return None, None
    if pq_alg != SIG_ALGORITHM_PQ:
        raise error_cls("SOCIAL_SHARE_IDENTITY_INVALID", "unsupported stored ML-DSA-65 algorithm", 3)
    return pq_alg, decode_b64(str(pq_pub_raw), "ML-DSA-65 public key", MLDSA65_PUBLIC_BYTES)
