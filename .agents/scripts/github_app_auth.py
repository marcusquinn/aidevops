#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Shared GitHub.com App signing, exchange and scoped token cache.

Secrets travel only in memory, stdin, private cache files or child environments.
HTTP failures expose status codes, never response bodies or request headers.
"""

import base64
import contextlib
import datetime
import errno
import fcntl
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import stat
import shutil
import subprocess
import sys
import tempfile
import time


class AuthError(Exception):
    """A diagnostic safe to display without revealing credentials."""


# #aidevops:trust-boundary — mirror worker_lifecycle.permissions UPG rule so
# non-secret configs (repos.json) on Linux umask 0002 hosts pass only when no
# other principal or POSIX access ACL can write them.
def _user_private_group(gid):
    try:
        owner = pwd.getpwuid(os.getuid())
        group = grp.getgrgid(gid)
    except KeyError:
        return False
    if gid != owner.pw_gid or group.gr_name != owner.pw_name:
        return False
    if any(member != owner.pw_name for member in group.gr_mem):
        return False
    return all(entry.pw_gid != gid or entry.pw_uid == owner.pw_uid for entry in pwd.getpwall())


def _no_extended_access_acl(fd):
    if sys.platform != "linux" or not hasattr(os, "getxattr"):
        return False
    try:
        os.getxattr(fd, "system.posix_acl_access")
    except OSError as error:
        return error.errno == errno.ENODATA
    return False


def _group_write_is_private(fd, info):
    return (info.st_uid == os.getuid() and _user_private_group(info.st_gid)
            and _no_extended_access_acl(fd))


def private_read(path, secret=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags)) as stream:
        fd = stream.fileno()
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise AuthError("Unsafe ownership or permissions on auth input")
        if secret:
            if info.st_mode & 0o077:
                raise AuthError("Unsafe ownership or permissions on auth input")
        elif info.st_mode & 0o002 or (info.st_mode & 0o020 and not _group_write_is_private(fd, info)):
            raise AuthError("Unsafe ownership or permissions on auth input")
        return stream.read()


def atomic_json(path, value):
    fd, temporary = tempfile.mkstemp(prefix=".app-auth-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def __getattr__(name):
    # Preserve the manifest caller's class import without loading HTTP on reads
    # that keep existing auth or use an already-cached installation token.
    if name != "NoRedirect":
        raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
    import urllib.request

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *_args, **_kwargs):
            return None

    NoRedirect.__qualname__ = "NoRedirect"
    globals()[name] = NoRedirect
    return NoRedirect


def api(method, endpoint, credential, body=None):
    if not endpoint.startswith("/") or endpoint.startswith("//"):
        raise AuthError("Invalid GitHub API endpoint")
    import urllib.error
    import urllib.request

    redirect_handler = getattr(sys.modules[__name__], "NoRedirect")
    request = urllib.request.Request(
        "https://api.github.com" + endpoint,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + credential,
                 "Accept": "application/vnd.github+json",
                 "Content-Type": "application/json",
                 "User-Agent": "aidevops-github-app"}, method=method)
    try:
        with urllib.request.build_opener(redirect_handler()).open(request, timeout=30) as response:
            data = response.read()
            return json.loads(data) if data else {}
    except urllib.error.HTTPError as error:
        raise AuthError(f"GitHub App API HTTP {error.code}") from None
    except (OSError, ValueError):
        raise AuthError("GitHub App API transport/JSON failure") from None


def jwt(profile):
    issuer = str(profile.get("client_id") or profile.get("app_id") or "")
    if not issuer:
        raise AuthError("App identity is missing")
    path = Path(os.path.expandvars(profile["private_key_path"])).expanduser()
    # Validate without copying the key to stdout or to an additional file.
    private_read(path, secret=True)
    def encode(value):
        return base64.urlsafe_b64encode(value).rstrip(b"=")

    now = int(time.time())
    # External provider contract (GH#41231): GitHub Apps require RS256 JWTs;
    # keep short lifetimes (9m), scoped installation permissions, and 0600 key files.
    unsigned = encode(b'{"alg":"RS256","typ":"JWT"}') + b"." + encode(
        json.dumps({"iat": now - 60, "exp": now + 540, "iss": issuer}).encode())
    openssl = shutil.which("openssl")
    if not openssl:
        raise AuthError("OpenSSL is required for GitHub App signing")
    # Resolved executable, fixed signer flags, validated local key, no shell.
    result = subprocess.run(  # nosec B603
        [openssl, "dgst", "-sha256", "-sign", str(path), "-binary"],
        input=unsigned, capture_output=True, timeout=15, check=False)
    if result.returncode or not result.stdout:
        raise AuthError("GitHub App JWT signing failed")
    return (unsigned + b"." + encode(result.stdout)).decode()


def installation_permissions(profile, installation, repo):
    """Read installation grants without first requesting a scoped token."""
    if not str(installation).isdigit():
        raise AuthError("Invalid installation ID")
    identity = api("GET", f"/app/installations/{installation}", jwt(profile))
    if (str(identity.get("app_id")) != str(profile["app_id"])
            or identity.get("account", {}).get("login", "").lower() != repo.split("/")[0].lower()
            or identity.get("suspended_at")):
        raise AuthError("App/installation/repository ownership mismatch or suspension")
    return identity.get("permissions", {})


def exchange(profile, installation, repo=None, permissions=None):
    if not str(installation).isdigit():
        raise AuthError("Invalid installation ID")
    credential = jwt(profile)
    body = {}
    if repo:
        granted = installation_permissions(profile, installation, repo)
        # Never request grants the installation lacks; narrower installations
        # must retain usable read tokens. `check` diagnoses Pulse requirements.
        available = {name: level for name, level in permissions.items()
                     if granted.get(name) in ("read", "write", "admin")}
        if not available:
            raise AuthError("Installation lacks all requested read permissions")
        body = {"repositories": [repo.split("/")[1]], "permissions": available}
    response = api("POST", f"/app/installations/{installation}/access_tokens", credential, body)
    try:
        expiry = datetime.datetime.fromisoformat(response["expires_at"].replace("Z", "+00:00")).timestamp()
        if not isinstance(response["token"], str) or not response["token"] or expiry <= time.time() + 60:
            raise ValueError()
    except (KeyError, TypeError, ValueError):
        raise AuthError("Invalid installation-token response") from None
    response["expires_at_epoch"] = expiry
    return response


@contextlib.contextmanager
def lock(path, timeout=100):
    # Python descriptors are non-inheritable; this lock never survives exec.
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise AuthError("Unsafe token lock")
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise AuthError("Token refresh lock timed out") from None
                time.sleep(0.1)
        yield
    finally:
        os.close(fd)


# Read permissions Pulse dispatch needs; `contents` backs the open-PR commits query.
REQUIRED_PULSE_PERMISSIONS = ("contents", "pull_requests", "issues", "metadata", "checks", "statuses")
OPTIONAL_PULSE_PERMISSIONS = ("actions",)
DEFAULT_PULSE_READ_PERMISSIONS = REQUIRED_PULSE_PERMISSIONS + OPTIONAL_PULSE_PERMISSIONS


def missing_permissions(granted):
    """Names from REQUIRED_PULSE_PERMISSIONS the token lacks at read level or above."""
    granted = granted if isinstance(granted, dict) else {}
    return [name for name in REQUIRED_PULSE_PERMISSIONS if granted.get(name) not in ("read", "write", "admin")]


def cached_token(profile, installation, repo, cache):
    default = {name: "read" for name in DEFAULT_PULSE_READ_PERMISSIONS}
    permissions = profile.get("permissions", default)
    # Migrate historical generated defaults in memory. Other explicit maps
    # remain unchanged; actual token grants are capped by the installation.
    if permissions in ({"metadata": "read", "issues": "read", "pull_requests": "read"},
                       {name: "read" for name in REQUIRED_PULSE_PERMISSIONS}):
        permissions = default
    if (not isinstance(permissions, dict) or not permissions
            or any(value != "read" for value in permissions.values())):
        raise AuthError("Pulse App profiles support read-only permissions")
    key_path = Path(os.path.expandvars(profile["private_key_path"])).expanduser()
    # Invalidate when the key rotates, even if the file name stays unchanged.
    key_digest = hashlib.sha256(private_read(key_path, secret=True).encode()).hexdigest()
    scope = json.dumps(["github.com", profile["app_id"], installation, repo.lower(), permissions, key_digest], sort_keys=True)
    digest = hashlib.sha256(scope.encode()).hexdigest()
    cache.mkdir(parents=True, exist_ok=True, mode=0o700)
    info = cache.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise AuthError("Unsafe token cache directory")
    path = cache / f"scoped-{digest}.json"
    with lock(cache / f"scoped-{digest}.lock"):
        if path.exists() or path.is_symlink():
            try:
                value = json.loads(private_read(path, secret=True))
                if value["expires_at_epoch"] > time.time() + 120 and isinstance(value["token"], str) and value["token"]:
                    return value
            except (ValueError, KeyError, TypeError):
                pass
        value = exchange(profile, installation, repo, permissions)
        atomic_json(path, value)
        return value


def legacy_main():
    """Internal backend for the existing shell helper; stdout is captured there."""
    profile = {"app_id": os.environ.get("AIDEVOPS_GITHUB_APP_ID", ""),
               "private_key_path": os.environ.get("AIDEVOPS_GITHUB_APP_PRIVATE_KEY_PATH", "")}
    command = sys.argv[1]
    if command == "jwt":
        print(jwt(profile))
    elif command == "installation":
        print(api("GET", f"/repos/{sys.argv[2]}/installation", jwt(profile))["id"])
    elif command == "exchange":
        print(json.dumps(exchange(profile, sys.argv[2])))
    else:
        raise AuthError("Unknown internal auth operation")


if __name__ == "__main__":
    try:
        legacy_main()
    except (AuthError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print(str(error) if isinstance(error, AuthError) else "GitHub App authentication failed", file=sys.stderr)
        sys.exit(1)
