#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Root-safe OpenSSL 3.5+ ML-DSA-65 fallback, atomic file I/O, and SSH binding signer."""

from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess  # nosec B404 -- fixed trusted OpenSSL binary argv list, never a shell
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from trusted_executable import trusted_executable

_CLEAN_OPENSSL_ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}


def _is_trusted_openssl(candidate: str) -> bool:
    try:
        resolved = Path(candidate).resolve(strict=True)
        info = resolved.stat()
    except OSError:
        return False
    if not stat.S_ISREG(info.st_mode) or (info.st_mode & 0o022):
        return False
    if os.geteuid() == 0 and info.st_uid != 0:
        return False
    probe = subprocess.run(  # nosec B603 -- fixed read-only OpenSSL capability probe.
        [str(resolved), "list", "-signature-algorithms"],
        env=_CLEAN_OPENSSL_ENV,
        capture_output=True,
        text=True,
        timeout=5,
        check=False,
    )
    return probe.returncode == 0 and "ML-DSA-65" in probe.stdout


def openssl_executable() -> str | None:
    candidates = [
        trusted_executable("openssl"),
        "/usr/bin/openssl",
        "/usr/local/bin/openssl",
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/opt/homebrew/bin/openssl",
    ]
    for candidate in candidates:
        if candidate and _is_trusted_openssl(candidate):
            return str(Path(candidate).resolve(strict=True))
    return None


def temp_root() -> Path:
    if os.geteuid() == 0:
        return Path("/tmp")  # nosec B108 -- mkdtemp subdir enforces 0o700 under root
    root = Path(os.environ.get("AIDEVOPS_TEMP_DIR") or Path.home() / ".aidevops/.agent-workspace/tmp")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    return root


def write_file_atomic(path: Path, data: bytes, mode: int, owner_uid: int | None = None) -> None:
    if os.path.lexists(path) and os.path.islink(path):
        raise ValueError(f"Refusing to replace symlink: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp = Path(tmp_name)
    try:
        os.fchmod(fd, mode)
        if owner_uid is not None and os.geteuid() == 0:
            os.fchown(fd, owner_uid, -1)
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        tmp.replace(path)
    except Exception:
        if fd >= 0:
            os.close(fd)
        tmp.unlink(missing_ok=True)
        raise


def generate_keypair_openssl(
    openssl: str,
    private_path: Path,
    public_path: Path,
    public_owner_uid: int | None = None,
) -> None:
    with tempfile.TemporaryDirectory(prefix="pq-keygen-", dir=temp_root()) as tmp_dir:
        os.chmod(tmp_dir, 0o700)
        tmp_priv = Path(tmp_dir) / "priv.pem"
        tmp_pub = Path(tmp_dir) / "pub.pem"
        subprocess.run(  # nosec B603 -- fixed OpenSSL ML-DSA-65 keygen args.
            [openssl, "genpkey", "-provparam", "ml-dsa.output_formats=seed-only", "-algorithm", "ML-DSA-65", "-out", str(tmp_priv)],
            env=_CLEAN_OPENSSL_ENV, capture_output=True, timeout=10, check=True,
        )
        subprocess.run(  # nosec B603 -- fixed OpenSSL public key export args.
            [openssl, "pkey", "-in", str(tmp_priv), "-pubout", "-out", str(tmp_pub)],
            env=_CLEAN_OPENSSL_ENV, capture_output=True, timeout=10, check=True,
        )
        write_file_atomic(private_path, tmp_priv.read_bytes(), 0o600)
        write_file_atomic(public_path, tmp_pub.read_bytes(), 0o644, owner_uid=public_owner_uid)


def sign_raw_openssl(openssl: str, private_key_path: Path, message: bytes) -> bytes | None:
    with tempfile.TemporaryDirectory(prefix="pq-sign-", dir=temp_root()) as tmp_dir:
        os.chmod(tmp_dir, 0o700)
        msg_file = Path(tmp_dir) / "msg.bin"
        sig_file = Path(tmp_dir) / "sig.bin"
        msg_file.write_bytes(message)
        res = subprocess.run(  # nosec B603 -- fixed OpenSSL ML-DSA-65 signing args.
            [openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(private_key_path), "-in", str(msg_file), "-out", str(sig_file)],
            env=_CLEAN_OPENSSL_ENV, capture_output=True, timeout=10, check=False,
        )
        return sig_file.read_bytes() if res.returncode == 0 and sig_file.is_file() else None


def verify_raw_openssl(public_key_pem: bytes, message: bytes, signature: bytes) -> bool:
    openssl = openssl_executable()
    if openssl is None:
        return False
    with tempfile.TemporaryDirectory(prefix="pq-verify-", dir=temp_root()) as tmp_dir:
        os.chmod(tmp_dir, 0o700)
        pub_file, msg_file, sig_file = Path(tmp_dir) / "pub.pem", Path(tmp_dir) / "msg.bin", Path(tmp_dir) / "sig.bin"
        pub_file.write_bytes(public_key_pem)
        msg_file.write_bytes(message)
        sig_file.write_bytes(signature)
        res = subprocess.run(  # nosec B603 -- fixed OpenSSL ML-DSA-65 verify args.
            [openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(pub_file), "-in", str(msg_file), "-sigfile", str(sig_file)],
            env=_CLEAN_OPENSSL_ENV, capture_output=True, timeout=10, check=False,
        )
        return res.returncode == 0


def _effective_home_and_uid() -> tuple[Path, int | None]:
    sudo_user = os.environ.get("SUDO_USER", "")
    if os.geteuid() == 0 and sudo_user and sudo_user != "root":
        import pwd
        entry = pwd.getpwnam(sudo_user)
        return Path(entry.pw_dir), entry.pw_uid
    return Path.home(), None


def _validate_private_pq_key(pq_key: Path) -> None:
    info = pq_key.lstat()
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        raise ValueError("ML-DSA-65 private key must be a regular non-symlink file")
    if info.st_mode & 0o077:
        raise ValueError("ML-DSA-65 private key must be mode 0600")
    if os.geteuid() == 0 and info.st_uid != 0:
        raise ValueError("ML-DSA-65 private key must be root-owned under sudo")


def sign_pq_ssh_grant(
    expected: dict[str, Any],
    read_public_fn: Any,
    sign_helpers: tuple[Any, Any, str],
    pq_key_override: str | None,
) -> Path:
    sign_fn, format_fn, dual_alg = sign_helpers
    eff_home, owner_uid = _effective_home_and_uid()
    identity = json.dumps([expected["repository"], expected["argv"]], separators=(",", ":"), ensure_ascii=True)
    path = eff_home / ".aidevops/ssh-bindings" / (hashlib.sha256(identity.encode()).hexdigest() + ".json")
    raw = read_public_fn(path)
    grant = json.loads(raw)
    valid_grant = isinstance(grant, dict) and all((
        grant.get("schema") == expected["namespace"],
        grant.get("repository") == expected["repository"],
        grant.get("argv") == expected["argv"],
        grant.get("binding") == expected["binding"],
        grant.get("common_dir") == expected["common_dir"],
        grant.get("signature_algorithm") in (None, dual_alg),
    ))
    if not valid_grant:
        raise ValueError("SSH grant failed validation before ML-DSA-65 signing")
    now = datetime.now(timezone.utc)
    issued = datetime.fromisoformat(grant["issued_at"])
    expires = datetime.fromisoformat(grant["expires_at"])
    if issued.tzinfo is None or expires.tzinfo is None or not issued <= now < expires <= issued + timedelta(hours=4):
        raise ValueError("SSH grant is expired or outside its four-hour window")
    pq_key = (
        Path(pq_key_override)
        if pq_key_override and os.geteuid() != 0
        else eff_home / ".aidevops/approval-keys/private/approval-mldsa65.key"
    )
    _validate_private_pq_key(pq_key)
    envelope = sign_fn(pq_key, expected["namespace"], raw)
    pq_sig_path = Path(str(path) + ".pqsig")
    write_file_atomic(pq_sig_path, (format_fn(envelope) + "\n").encode("utf-8"), 0o644, owner_uid=owner_uid)
    return pq_sig_path
