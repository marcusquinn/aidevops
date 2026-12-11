#!/usr/bin/env python3
"""Core policy and request handling for temporary source access."""

from __future__ import annotations

import base64
import ctypes
import fcntl
import hashlib
import http.client
import json
import math
import multiprocessing
import os
import pwd
import re
import secrets
import select
import shutil
import socket
import ssl
import stat
import struct
import subprocess
import sys
import tempfile
import time
import types
from contextlib import contextmanager
from dataclasses import dataclass, field
from operator import itemgetter
from pathlib import Path
from typing import Any, Callable, Iterator

SCHEMA_REQUEST = "aidevops-source-access-request/v1"
SCHEMA_MANIFEST_REQUEST = "aidevops-source-access-request/v2"
SCHEMA_PROPOSAL = "aidevops-source-access-proposal/v1"
SCHEMA_RECEIPT = "aidevops-source-access-receipt/v1"
SCHEMA_MANIFEST_RECEIPT = "aidevops-source-access-receipt/v2"
SCHEMA_PAYLOAD = "aidevops-source-access-approval/v1"
SCHEMA_MANIFEST_PAYLOAD = "aidevops-source-access-approval/v2"
SCHEMA_BOUND_PAYLOAD = "aidevops-source-access-approval/v3"
SCHEMA_BOUND_RECEIPT = "aidevops-source-access-receipt/v3"
SCHEMA_TRUST = "aidevops-source-access-trust/v1"
SCHEMA_TRUST_PQ = "aidevops-source-access-trust/v2"
SIGNATURE_NAMESPACE = "aidevops-source-access-v1"
DUAL_SIG_ALGORITHM = "ed25519+ml-dsa-65"
PQ_SIG_SCHEMA = "aidevops-pq-signature/v1"
PQ_SIG_ALGORITHM = "ml-dsa-65"
MLDSA65_SIG_BYTES = 3309
PQ_DOMAIN_PREFIX = b"aidevops-mldsa65-v1\n"
PQ_ARMOR_BEGIN = "-----BEGIN AIDEVOPS ML-DSA-65 SIGNATURE-----"
PQ_ARMOR_END = "-----END AIDEVOPS ML-DSA-65 SIGNATURE-----"
_CLEAN_OPENSSL_ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
_MLDSA_OPENSSL_STATE: dict[str, str | None] = {"path": None, "probed": None}
SIGNER_IDENTITY = "source-access@aidevops.sh"
TRUST_KEY_SOURCE_DEDICATED = "dedicated"
OVERRIDABLE_REASON = "secret-bearing basename"
MAX_TTL_SECONDS = 12 * 60 * 60
REQUEST_REUSE_SECONDS = 60 * 60
MAX_SOURCE_BYTES = 10 * 1024 * 1024
MAX_MANIFEST_ENTRIES = 32
MAX_REQUEST_BYTES = 256 * 1024
MAX_PENDING_PROPOSALS = 128
ID_PATTERN = re.compile(r"^[a-f0-9]{32,64}$")
SESSION_PATTERN = re.compile(r"^[A-Za-z0-9._:-]{6,256}$")
ALLOWED_SUFFIXES = frozenset(
    ".c .cjs .cpp .go .h .hpp .java .js .json .jsx .kt .md .mjs .php .py .rb "
    ".rs .sh .swift .toml .ts .tsx .yaml .yml".split()
)
DENIED_NAMES = frozenset(
    ".netrc .npmrc .pypirc auth.json credentials credentials.json id_dsa id_ecdsa "
    "id_ed25519 id_rsa kubeconfig".split()
)
DENIED_SUFFIXES = frozenset(".jks .key .keystore .p12 .pem .pfx".split())
_ANCHORED_OPEN_SUPPORTED = all((
    hasattr(os, "O_NOFOLLOW"),
    hasattr(os, "O_DIRECTORY"),
    os.open in os.supports_dir_fd,
    os.stat in os.supports_dir_fd,
    os.stat in os.supports_follow_symlinks,
))


def _root_controlled(path: str, *, directory: bool) -> bool:
    """True when only root can modify ``path`` (sticky dirs may be group/world writable)."""
    try:
        status = os.stat(path)
    except OSError:
        return False
    if status.st_uid != 0:
        return False
    writable_by_others = status.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
    if not writable_by_others:
        return True
    return directory and bool(status.st_mode & stat.S_ISVTX)


def _trusted_chain(path: str) -> bool:
    """True when ``path`` and every ancestor directory are root-controlled."""
    current = Path(path)
    if not _root_controlled(str(current), directory=current.is_dir()):
        return False
    for ancestor in current.parents:
        if not _root_controlled(str(ancestor), directory=True):
            return False
    return True


def _system_executable(name: str) -> str:
    """Resolve a privileged tool through PATH without trusting caller-owned files.

    Accept the first PATH entry whose real executable, real parent chain and
    PATH directory chain are root-controlled. No distro-specific roots: the same
    rule covers macOS, FHS Linux and Nix store symlinks.
    """
    for directory in (os.environ.get("PATH") or os.defpath).split(os.pathsep):
        if not os.path.isabs(directory):
            continue
        candidate = os.path.join(directory, name)
        if not (os.path.isfile(candidate) and os.access(candidate, os.X_OK)):
            continue
        real = os.path.realpath(candidate)
        real_directory = os.path.realpath(directory)
        # Sticky shared dirs (e.g. /nix/store) are only acceptable as
        # ancestors, never as the directory holding the tool or PATH entry.
        if not (_root_controlled(os.path.dirname(real), directory=False)
                and _root_controlled(real_directory, directory=False)):
            continue
        if _trusted_chain(real) and _trusted_chain(real_directory):
            return candidate
    # Fail closed with a non-existent, non-PATH name rather than trusting PATH.
    return f"/nonexistent/aidevops-untrusted-{name}"


GIT = _system_executable("git")
SSH_KEYGEN = _system_executable("ssh-keygen")
OPENSSL = _system_executable("openssl")
GITHUB_API_HOST = "api.github.com"
GITHUB_RESPONSE_BYTES = 2 * 1024 * 1024
GITHUB_COLLECTION_BYTES = 8 * 1024 * 1024
GITHUB_MAX_PAGES = 32
GITHUB_OPERATION_SECONDS = 20
GITHUB_SNAPSHOT_BYTES = 20 * 1024 * 1024
ATOMIC_BUNDLE_LAYOUT = "atomic-directory/v1"
ISSUE_SIGNATURE_NAMESPACE = "aidevops-approve"


def _current_timestamp() -> int:
    return int(time.time())


def _load_documents() -> Any:
    """Load only the broker's sibling bytes, including under isolated Python."""
    path = Path(__file__).resolve().with_name("source_access_documents.py")
    if os.geteuid() == 0:
        # #aidevops:trust-boundary — no search-path imports or writable ancestors.
        for node in (path, *path.parents):
            metadata = node.lstat()
            expected_type = stat.S_ISREG if node == path else stat.S_ISDIR
            if not (expected_type(metadata.st_mode) and metadata.st_uid == 0
                    and metadata.st_mode & 0o022 == 0):
                raise RuntimeError("refusing privileged source-access startup from untrusted broker files")
    module = types.ModuleType("_aidevops_source_access_documents")
    module.__file__ = str(path)
    module.__package__ = ""
    source = path.read_bytes()
    previous_module = sys.modules.get(module.__name__)
    sys.modules[module.__name__] = module
    try:
        exec(compile(source, str(path), "exec", dont_inherit=True), module.__dict__)
    except BaseException:
        if previous_module is None:
            sys.modules.pop(module.__name__, None)
        else:
            sys.modules[module.__name__] = previous_module
        raise
    return module


_DOCUMENTS = _load_documents()
SourceAccessError = _DOCUMENTS.SourceAccessError
canonical_json = _DOCUMENTS.canonical_json
_require_source = _DOCUMENTS._require_source
_issue_fields = _DOCUMENTS._issue_fields
_issue_actor = _DOCUMENTS._issue_actor
_issue_timestamp = _DOCUMENTS._issue_timestamp
_issue_ignored_comment = _DOCUMENTS._issue_ignored_comment
_issue_comments = _DOCUMENTS._issue_comments


def _github_tls_context() -> ssl.SSLContext:
    """Use system-owned trust, never caller SSL_CERT_FILE/DIR or proxy settings."""
    bundles = ("/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt",
               "/etc/pki/tls/certs/ca-bundle.crt")
    for candidate in bundles:
        try:
            bundle = Path(candidate).resolve(strict=True)
            nodes = (bundle, *bundle.parents)
            if not all(node.stat().st_uid == 0 and node.stat().st_mode & 0o022 == 0 for node in nodes):
                continue
            if not bundle.is_file():
                continue
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            context.minimum_version = ssl.TLSVersion.TLSv1_2
            context.load_verify_locations(cafile=str(bundle))
            return context
        except (OSError, ssl.SSLError):
            continue
    raise SourceAccessError("trusted system TLS roots are unavailable; GitHub verification is disabled")


def _github_json_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result = dict(pairs)
    _require_source(len(result) == len(pairs), "GitHub verification returned ambiguous JSON")
    return result


def _github_json_constant(_value: str) -> None:
    raise SourceAccessError("GitHub verification returned invalid JSON")


def _github_json_float(raw: str) -> float:
    value = float(raw)
    _require_source(math.isfinite(value), "GitHub verification returned invalid JSON")
    return value


def _github_response_json(response: http.client.HTTPResponse) -> Any:
    # Never expose response bodies, Location, authentication errors or credentials.
    _require_source(response.status == 200, "GitHub verification failed; no authority was issued")
    _require_source(response.getheader("Content-Encoding", "identity") == "identity",
                    "encoded GitHub verification responses are unsupported")
    _require_source(response.getheader("Content-Type", "").split(";")[0].strip().lower() == "application/json",
                    "GitHub verification requires a JSON response")
    content = response.read(GITHUB_RESPONSE_BYTES + 1)
    _require_source(len(content) <= GITHUB_RESPONSE_BYTES, "GitHub verification response exceeds the limit")
    return json.loads(content.decode("utf-8"), object_pairs_hook=_github_json_object,
                      parse_constant=_github_json_constant, parse_float=_github_json_float)


@dataclass(frozen=True)
class GitHubIssueReader:
    """Trusted read transport, NOT an approval verdict or a signing capability.

    Authentication is opaque data used only with the fixed HTTPS origin. No gh,
    jq, netrc, redirects, Link URLs, environment proxy or shell callback is used.
    The ceremony must separately validate snapshot semantics and current state.
    The socket timeout is an inactivity limit, not a whole-operation deadline.
    """

    repository: str
    number: int
    credential: str = field(default="", repr=False, compare=False)

    def __post_init__(self) -> None:
        _require_source(isinstance(self.repository, str) and re.fullmatch(
            r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}", self.repository) is not None,
            "invalid GitHub issue repository")
        _require_source(self.repository.split("/")[1] not in (".", ".."), "invalid GitHub issue repository")
        _require_source(type(self.number) is int and 0 < self.number < 2**53, "invalid GitHub issue number")
        _require_source(isinstance(self.credential, str) and re.fullmatch(
            r"[A-Za-z0-9_.-]{0,4096}", self.credential) is not None, "invalid GitHub authentication data")

    def _read(self, collection: str = "", page: int = 1) -> Any:
        _require_source(collection in ("", "comments", "timeline"), "unsupported GitHub verification route")
        _require_source(type(page) is int and 1 <= page <= GITHUB_MAX_PAGES, "invalid GitHub verification page")
        route = f"/repos/{self.repository}/issues/{self.number}"
        if collection:
            route += f"/{collection}?per_page=100&page={page}"
        headers = {"Accept": "application/vnd.github+json", "Accept-Encoding": "identity",
                   "User-Agent": "aidevops-source-access", "X-GitHub-Api-Version": "2022-11-28"}
        if self.credential:
            headers["Authorization"] = f"Bearer {self.credential}"
        connection = http.client.HTTPSConnection(GITHUB_API_HOST, timeout=10, context=_github_tls_context())
        try:
            connection.request("GET", route, headers=headers)
            return _github_response_json(connection.getresponse())
        except (OSError, http.client.HTTPException, ValueError, RecursionError):
            raise SourceAccessError("GitHub verification failed; no authority was issued") from None
        finally:
            connection.close()

    def issue(self) -> dict[str, Any]:
        issue = self._read()
        _require_source(isinstance(issue, dict), "invalid GitHub issue response")
        _require_source(type(issue.get("number")) is int and issue["number"] == self.number,
                        "GitHub issue identity changed")
        _require_source("pull_request" not in issue, "source proposals require an issue, not a pull request")
        return issue

    def collection(self, kind: str) -> list[dict[str, Any]]:
        _require_source(kind in ("comments", "timeline"), "unsupported GitHub verification collection")
        result = []
        total_bytes = 0
        for page in range(1, GITHUB_MAX_PAGES + 1):
            records = self._read(kind, page)
            _require_source(isinstance(records, list) and len(records) <= 100,
                            "invalid GitHub verification collection")
            _require_source(all(isinstance(record, dict) for record in records),
                            "invalid GitHub verification records")
            total_bytes += len(canonical_json(records))
            _require_source(total_bytes <= GITHUB_COLLECTION_BYTES, "GitHub verification collection exceeds the limit")
            result.extend(records)
            if len(records) < 100:
                return result
        raise SourceAccessError("GitHub verification collection exceeds the page limit")


_TRUSTED_SOURCE_ASSOCIATIONS = ("OWNER", "MEMBER", "COLLABORATOR")


def _issue_reference(event: dict[str, Any], target_repository: str) -> dict[str, Any]:
    result = _issue_fields(event, "event node_id created_at commit_id commit_url", "id")
    result.update(updated_at=event.get("updated_at") or event.get("created_at") or "",
                  actor=_issue_actor(event.get("actor")), source=None)
    source = (event.get("source") or {}).get("issue")
    if source is not None:
        repository = ((source.get("repository") or {}).get("full_name") or "").lower()
        association = source.get("author_association") or ""
        # #aidevops:trust-boundary — mirrors the GH#34266 source-state-unbound
        # profile in approval-snapshot-v2.sh: same-repository sources authored
        # by write-trusted associations bind identity, not mutable content;
        # other sources bind title/body (scope-bearing) but not open/closed state.
        if repository == target_repository.lower() and association in _TRUSTED_SOURCE_ASSOCIATIONS:
            projection = _issue_fields(source, "node_id", "number id")
            projection.update(author_association=association, content_bound=False)
        else:
            projection = _issue_fields(source, "node_id title body", "number id")
            projection.update(author_association=association, content_bound=True)
        projection.update(kind="pr" if source.get("pull_request") is not None else "issue",
                          repository=repository, author=_issue_actor(source.get("user")))
        result["source"] = projection
    return result


def _issue_references(timeline: list[dict[str, Any]], cutoff: str, target_repository: str) -> list[dict[str, Any]]:
    result = []
    for event in timeline:
        if event.get("event") not in ("cross-referenced", "connected", "disconnected", "referenced"):
            continue
        timestamp = _issue_timestamp(event.get("created_at"))
        if timestamp <= cutoff:
            result.append(_issue_reference(event, target_repository))
    return sorted(result, key=lambda item: (item["created_at"], item["event"], item["id"] or 0))


def _issue_lock_anchor(issue: dict[str, Any], timeline: list[dict[str, Any]]) -> dict[str, Any] | None:
    locks = [event for event in timeline if event.get("event") in ("locked", "unlocked")]
    if issue.get("locked") is not True or not locks:
        return None
    for event in locks:
        _issue_timestamp(event.get("created_at"))
        _require_source(type(event.get("id")) is int and event["id"] > 0, "invalid issue lock identity")
    anchor = max(locks, key=lambda event: (event["created_at"], event["id"]))
    actor = anchor.get("actor") or {}
    _require_source(actor.get("type") == "User" and type(actor.get("id")) is int and actor["id"] > 0,
                    "issue lock has no authoritative actor")
    _require_source(isinstance(actor.get("login"), str) and re.fullmatch(r"[A-Za-z0-9_.-]+", actor["login"]) is not None,
                    "issue lock has no authoritative actor")
    if anchor["event"] != "locked":
        return None
    result = _issue_fields(anchor, "node_id created_at", "id")
    result["actor"] = {key: actor[key] for key in ("id", "login", "type")}
    return result


def _issue_lifecycle(issue: dict[str, Any], timeline: list[dict[str, Any]]) -> dict[str, Any]:
    result = _issue_fields(issue, "state", "state_reason active_lock_reason")
    result.update(locked=issue.get("locked") or False, lock_anchor=_issue_lock_anchor(issue, timeline))
    labels = [_issue_fields(label, "node_id name", "id") for label in issue.get("labels") or []]
    assignees = [_issue_actor(actor) for actor in issue.get("assignees") or []]
    result["labels"] = sorted(labels, key=lambda label: (label["name"], label["id"] or 0))
    result["assignees"] = sorted(assignees, key=lambda actor: (actor["login"], actor["id"] or 0))
    milestone = issue.get("milestone")
    result["milestone"] = None if milestone is None else _issue_fields(milestone, "node_id title", "id number")
    return result


def build_issue_signing_snapshot(reader: GitHubIssueReader, issued_at: str,
                                 excluded_comment_id: int | None = None) -> dict[str, Any]:
    """Reconstruct the V2 signing snapshot from trusted REST, never a caller verdict.

    Additional post-signing worker activity is retained conservatively. This is
    not the permissive historical lifecycle-continuity verifier.
    """
    _require_source(excluded_comment_id is None or (type(excluded_comment_id) is int and excluded_comment_id > 0),
                    "invalid excluded approval comment identity")
    cutoff = _issue_timestamp(issued_at)
    issue = reader.issue()
    comments = reader.collection("comments")
    timeline = reader.collection("timeline")
    _require_source(issue == reader.issue(), "issue changed while collecting its signing snapshot")
    _require_source(type(issue.get("id")) is int and issue["id"] > 0 and isinstance(issue.get("node_id"), str),
                    "issue has no authoritative identity")
    actor = _issue_actor(issue.get("user"))
    actor["association"] = issue.get("author_association") or ""
    return {
        "schema": "aidevops-approval-snapshot/v2",
        "target": {"kind": "issue", "repository": reader.repository.lower(), "number": reader.number,
                   "id": issue["id"], "node_id": issue["node_id"]},
        "author": actor, **_issue_fields(issue, "created_at title body"),
        "comments": _issue_comments(comments, excluded_comment_id),
        "linked_references": _issue_references(timeline, cutoff, reader.repository),
        "lifecycle": _issue_lifecycle(issue, timeline),
    }


def issue_snapshot_bytes(snapshot: dict[str, Any]) -> bytes:
    """V2 uses jq's UTF-8 JSON encoding, unlike the source proposal's ASCII JSON."""
    return json.dumps(snapshot, sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                      allow_nan=False).replace("\x7f", "\\u007f").encode("utf-8")


def _issue_snapshot_child(descriptors: tuple[int, int], reader: GitHubIssueReader, issued_at: str,
                          excluded: int | None, approval_body: str | None) -> None:
    receiver, sender = descriptors
    os.close(receiver)
    try:
        if approval_body is not None:
            matches = [comment for comment in reader.collection("comments")
                       if isinstance(comment.get("body"), str) and comment["body"].startswith(approval_body)
                       and comment.get("author_association") in ("OWNER", "MEMBER", "COLLABORATOR")]
            _require_source(len(matches) == 1 and type(matches[0].get("id")) is int and matches[0]["id"] > 0,
                            "issue publication is unconfirmed or ambiguous")
            excluded = matches[0]["id"]
        snapshot = build_issue_signing_snapshot(reader, issued_at, excluded)
        result = snapshot if approval_body is None else {"snapshot": snapshot, "comment_id": excluded}
        content = issue_snapshot_bytes(result)
        _require_source(len(content) <= GITHUB_SNAPSHOT_BYTES, "issue snapshot exceeds the limit")
        content = b"OK\n" + content
    except Exception:
        content = b"ERROR"
    try:
        remaining = memoryview(content)
        while remaining:
            remaining = remaining[os.write(sender, remaining[:65536]):]
    finally:
        os.close(sender)


def _stop_issue_reader(process: Any) -> None:
    if process.pid is not None:
        if process.is_alive():
            process.terminate()
        process.join(1)
        if process.is_alive():
            process.kill()
            process.join(1)
        _require_source(not process.is_alive(), "issue reader cleanup failed; no authority was issued")
    process.close()


def _issue_reader_bytes(descriptor: int) -> bytes:
    deadline = time.monotonic() + GITHUB_OPERATION_SECONDS
    content = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        _require_source(remaining > 0 and bool(select.select([descriptor], [], [], max(0, remaining))[0]),
                        "issue verification timed out; no authority was issued")
        chunk = os.read(descriptor, 65536)
        if not chunk:
            return bytes(content)
        content.extend(chunk)
        _require_source(len(content) <= GITHUB_SNAPSHOT_BYTES + 3, "issue snapshot exceeds the limit")


def collect_issue_signing_snapshot(reader: GitHubIssueReader, issued_at: str,
                                   excluded_comment_id: int | None = None, *,
                                   approval_body: str | None = None) -> dict[str, Any]:
    """Bound DNS, headers, pagination and parsing in an owned, non-daemon child.

    Only bytes cross the return pipe; no pickle is accepted from the child.
    Fork runs the already-validated core, not a mutable executable or callback.
    """
    _require_source(type(reader) is GitHubIssueReader, "unsupported issue reader")
    context = multiprocessing.get_context("fork")
    receiver, sender = os.pipe()
    process = context.Process(target=_issue_snapshot_child,
                              args=((receiver, sender), reader, issued_at, excluded_comment_id, approval_body), daemon=False)
    try:
        process.start()
        os.close(sender)
        sender = -1
        content = _issue_reader_bytes(receiver)
        _require_source(content.startswith(b"OK\n"), "issue verification failed; no authority was issued")
        return json.loads(content[3:].decode("utf-8"), object_pairs_hook=_github_json_object,
                          parse_constant=_github_json_constant, parse_float=_github_json_float)
    except (OSError, EOFError, ValueError):
        raise SourceAccessError("issue verification failed; no authority was issued") from None
    finally:
        os.close(receiver)
        if sender >= 0:
            os.close(sender)
        _stop_issue_reader(process)


def _credential_output(process: subprocess.Popen, deadline: float) -> str:
    content = bytearray()
    _require_source(process.stdout is not None, "GitHub authentication is unavailable")
    descriptor = process.stdout.fileno()
    while True:
        remaining = deadline - time.monotonic()
        _require_source(remaining > 0, "GitHub authentication timed out")
        ready, _, _ = select.select([descriptor], [], [], remaining)
        _require_source(bool(ready), "GitHub authentication timed out")
        chunk = os.read(descriptor, 4098 - len(content))
        if not chunk:
            break
        content.extend(chunk)
        _require_source(len(content) <= 4097, "GitHub authentication output exceeds the limit")
    _require_source(process.wait(timeout=max(0.01, deadline - time.monotonic())) == 0,
                    "GitHub authentication is unavailable")
    credential = bytes(content).decode("ascii").strip()
    _require_source(re.fullmatch(r"[A-Za-z0-9_.-]{1,4096}", credential) is not None,
                    "GitHub authentication is unavailable")
    return credential


def _github_user_context(uid: int) -> tuple[Any, dict[str, str], dict[str, Any]]:
    _require_source(type(uid) is int and uid > 0, "GitHub authentication requires a non-root owner")
    account = pwd.getpwuid(uid)
    environment = {"HOME": account.pw_dir, "USER": account.pw_name, "LOGNAME": account.pw_name,
                   "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                   "GH_PROMPT_DISABLED": "1", "GH_HOST": "github.com"}
    identity = {"user": uid, "group": account.pw_gid, "extra_groups": []} if os.geteuid() == 0 else {}
    _require_source(os.geteuid() in (0, uid), "GitHub authentication user mismatch")
    return account, environment, identity


def github_credential_for_user(uid: int) -> str:
    """Read existing gh authentication as that user; never execute gh as root.

    The token is only data for the fixed TLS peer, not proof of issue approval.
    Credential values never enter argv, logs, errors or a persistent artifact.
    """
    account, environment, identity = _github_user_context(uid)
    # #aidevops:trust-boundary — Popen drops all root/group authority in its
    # fork/exec implementation BEFORE env resolves or executes user-managed gh.
    process = subprocess.Popen(  # nosec B603 -- fixed argv; user/group drop precedes exec
        ["/usr/bin/env", "gh", "auth", "token", "--hostname", "github.com"],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        cwd=account.pw_dir, env=environment, close_fds=True, **identity,
    )
    try:
        return _credential_output(process, time.monotonic() + 10)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        raise SourceAccessError("GitHub authentication is unavailable") from None
    finally:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=2)
        if process.stdout is not None:
            process.stdout.close()


def github_issue_action(uid: int, reader: GitHubIssueReader, action: str, body: bytes = b"") -> bool:
    """Unprivileged mutation transport. Its exit status NEVER proves approval."""
    _require_source(type(reader) is GitHubIssueReader and len(body) <= MAX_REQUEST_BYTES,
                    "invalid issue action")
    account, environment, identity = _github_user_context(uid)
    environment["AIDEVOPS_SESSION_ORIGIN"] = "interactive"
    wrapper = str(Path(account.pw_dir) / ".aidevops" / "agents" / "scripts" / "gh-write-helper.sh")
    commands = {
        "lock": ["/usr/bin/env", "gh", "issue", "lock", str(reader.number), "--repo", reader.repository, "--reason", "resolved"],
        "unlock": ["/usr/bin/env", "gh", "issue", "unlock", str(reader.number), "--repo", reader.repository],
        "publish": ["/usr/bin/env", "bash", wrapper, "issue", "comment", str(reader.number),
                    "--repo", reader.repository, "--body-file", "-"],
    }
    _require_source(action in commands, "unsupported issue action")
    # #aidevops:trust-boundary — execute wrappers only after dropping privilege;
    # the broker independently reads GitHub over trusted TLS before granting.
    process = subprocess.Popen(  # nosec B603 -- enumerated user-only operations, never a caller command
        commands[action], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        cwd=account.pw_dir, env=environment, close_fds=True, **identity,
    )
    try:
        process.communicate(input=body, timeout=20)
        return process.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False
    finally:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=2)


# GH#32834: macOS ships /private/var/run as 0775 root:daemon, which the strict
# root_data_directory() ancestry rule correctly refuses. /private/var/db is
# 0755 root:wheel. Keep this in sync with DEFAULT_STATE_DIR in
# plugins/opencode-aidevops/source-access-{approval,manifest-approval}.mjs.
DEFAULT_STATE_DIR = Path(
    "/private/var/db/aidevops/source-access" if sys.platform == "darwin" else "/var/run/aidevops/source-access"
)


@dataclass(frozen=True)
class Config:
    config_dir: Path = Path("/etc/aidevops/source-access")
    state_dir: Path = DEFAULT_STATE_DIR
    request_root: Path | None = None
    trust_uid: int = 0

    @property
    def private_key(self) -> Path:
        return self.config_dir / "private" / "source-access.key"

    @property
    def public_key(self) -> Path:
        return self.config_dir / "source-access.pub"

    @property
    def trust_marker(self) -> Path:
        return self.config_dir / "source-access.trust"

    @property
    def pq_private_key(self) -> Path:
        return self.config_dir / "private" / "source-access-mldsa65.key"

    @property
    def pq_public_key(self) -> Path:
        return self.config_dir / "source-access-mldsa65.pub"


@dataclass(frozen=True)
class RequestSpec:
    session_id: str
    uid: int
    home: Path
    path: str
    reason: str
    now: int | None = None


@dataclass(frozen=True)
class ManifestRequestSpec:
    session_id: str
    uid: int
    home: Path
    paths: tuple[str, ...]
    reason: str
    now: int = field(default_factory=_current_timestamp)


@dataclass(frozen=True)
class ApprovalSpec:
    request_id: str
    home: Path
    expected_uid: int
    ttl_seconds: int
    now: int | None = None
    confirm: Callable[[dict[str, Any]], bool] | None = None


@dataclass(frozen=True)
class VerificationSpec:
    session_id: str
    uid: int
    path: str
    reason: str
    now: int | None = None
    context_socket: str = ""


@dataclass(frozen=True)
class ApprovalBinding:
    approval_id: str
    checked_at: int
    path: str
    reason: str
    receipt_path: Path
    session_id: str
    snapshot_path: Path
    uid: int


def _git_user_identity() -> dict[str, Any]:
    """Subprocess identity for Git: the authenticated requester when running as root.

    #aidevops:trust-boundary — GH#32816: root Git rejects user-owned
    repositories as "dubious ownership", and trusting them as root would let
    repository-local config (include/includeIf, extensions) steer a root
    process. Git therefore runs with the requesting user's uid/gid and no
    supplementary groups, exactly like the gh credential read. A root caller
    without an authenticated non-root requester keeps the legacy root identity,
    for which Git still refuses non-root-owned repositories.
    """
    if os.geteuid() != 0:
        return {}
    uid, _home = real_user()
    if uid <= 0:
        return {}
    account = pwd.getpwuid(uid)
    return {"user": uid, "group": account.pw_gid, "extra_groups": []}


def _probe_mldsa_openssl(candidate: str) -> str:
    if not candidate or not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
        return ""
    real = os.path.realpath(candidate)
    trusted = os.geteuid() != 0 or (_root_controlled(os.path.dirname(real), directory=False) and _trusted_chain(real))
    try:
        probe = subprocess.run(  # nosec B603 -- fixed read-only OpenSSL ML-DSA capability probe
            [real, "list", "-signature-algorithms"], env=_CLEAN_OPENSSL_ENV,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=5,
        ) if trusted else None
    except (OSError, subprocess.TimeoutExpired):
        probe = None
    return real if probe is not None and probe.returncode == 0 and b"ML-DSA-65" in probe.stdout else ""


def _mldsa_openssl_executable() -> str:
    if _MLDSA_OPENSSL_STATE["probed"] is None:
        candidates = [OPENSSL] + ([] if os.geteuid() == 0 else [
            "/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl",
        ])
        _MLDSA_OPENSSL_STATE["path"] = next((found for c in candidates if (found := _probe_mldsa_openssl(c))), "")
        _MLDSA_OPENSSL_STATE["probed"] = "1"
    return _MLDSA_OPENSSL_STATE["path"] or ""


def _run(command: list[str], *, input_bytes: bytes | None = None) -> subprocess.CompletedProcess[bytes]:
    mldsa_openssl = _mldsa_openssl_executable()
    allowed = {GIT, SSH_KEYGEN, OPENSSL} | ({mldsa_openssl} if mldsa_openssl else set())
    _require_source(bool(command) and command[0] in allowed, "required command is not approved")
    environment = None
    identity: dict[str, Any] = {}
    if command[0] == GIT:
        # #aidevops:trust-boundary — even ls-files runs core.fsmonitor. Never
        # execute repository hooks or inherit a caller's Git scope as the broker.
        command = [GIT, "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false",
                   "-c", "core.hooksPath=/dev/null", *command[1:]]
        environment = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
                       "GIT_CONFIG_GLOBAL": os.devnull, "GIT_OPTIONAL_LOCKS": "0"}
        identity = _git_user_identity()
    elif command[0] in (OPENSSL, mldsa_openssl):
        # #aidevops:trust-boundary — scrub OPENSSL_CONF/OPENSSL_MODULES/TMPDIR before invoking OpenSSL.
        environment = dict(_CLEAN_OPENSSL_ENV)
    try:
        return subprocess.run(  # nosec B603 -- fixed system binary allowlist, argv only, Git hooks disabled; privileges dropped first
            command,
            input=input_bytes,
            env=environment,
            cwd="/" if identity else None,
            **identity,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            timeout=15,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise SourceAccessError(f"required command failed: {command[0]}") from exc


def _ensure_directory(path: Path, mode: int, owner_uid: int | None = None) -> None:
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(path, mode)
    if owner_uid is not None and os.geteuid() == 0:
        os.chown(path, owner_uid, 0)


def atomic_write(
    path: Path,
    content: bytes,
    mode: int,
    owner_uid: int | None = None,
    directory_mode: int | None = None,
) -> None:
    parent_mode = directory_mode if directory_mode is not None else (0o755 if mode == 0o644 else 0o700)
    _ensure_directory(path.parent, parent_mode, owner_uid)
    descriptor, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
            os.fchmod(handle.fileno(), mode)
            if owner_uid is not None and os.geteuid() == 0:
                os.fchown(handle.fileno(), owner_uid, 0)
        os.replace(temp_name, path)
    finally:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass


def _private_descriptor_acl_safe(descriptor: int) -> bool:
    # POSIX ACL masks are covered by the mode check. Darwin extended ACLs can
    # independently grant access even at 0600/0700; inspect the held object.
    if sys.platform != "darwin":
        return True
    library = ctypes.CDLL(None, use_errno=True)
    library.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
    library.acl_get_fd_np.restype = ctypes.c_void_p
    library.acl_to_text.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ssize_t)]
    library.acl_to_text.restype = ctypes.c_void_p
    library.acl_free.argtypes = [ctypes.c_void_p]
    ctypes.set_errno(0)
    acl = library.acl_get_fd_np(descriptor, 0x100)  # ACL_TYPE_EXTENDED, Darwin SDK sys/acl.h
    if not acl:
        return ctypes.get_errno() in (2, 93)  # ENOENT/ENOATTR: no ACL on a valid held descriptor
    text = None
    try:
        length = ctypes.c_ssize_t()
        text = library.acl_to_text(acl, ctypes.byref(length))
        if not text or not 0 <= length.value <= 65536:
            return False
        return ctypes.string_at(text, length.value).rstrip(b"\x00\r\n\t ") in (b"", b"!#acl 1")
    finally:
        if text:
            library.acl_free(text)
        library.acl_free(acl)


@contextmanager
def protected_key_descriptor(path: Path, owner_uid: int) -> Iterator[int]:
    """Hold the validated original key object even if its pathname is replaced."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise SourceAccessError("signing key is unavailable or unsafe") from None
    try:
        metadata = os.fstat(descriptor)
        _require_source(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == owner_uid
                        and metadata.st_nlink == 1 and metadata.st_mode & 0o077 == 0,
                        "issue signing key ownership or permissions are unsafe")
        _require_source(_private_descriptor_acl_safe(descriptor), "signing key has an unexpected extended ACL")
        _require_source(metadata.st_size <= 32768, "unsupported signing key size")
        content = os.read(descriptor, 32769)
        lines = content.strip().splitlines()
        _require_source(len(content) <= 32768 and len(lines) >= 3
                        and lines[0] == b"-----BEGIN OPENSSH PRIVATE KEY-----"
                        and lines[-1] == b"-----END OPENSSH PRIVATE KEY-----", "unsupported signing key format")
        binary = base64.b64decode(b"".join(lines[1:-1]), validate=True)
        _require_source(binary.startswith(b"openssh-key-v1\x00\x00\x00\x00\x04none\x00\x00\x00\x04none\x00\x00\x00\x00\x00\x00\x00\x01"),
                        "signing requires one unencrypted, root-protected OpenSSH key")
        os.lseek(descriptor, 0, os.SEEK_SET)
        yield descriptor
        final = os.fstat(descriptor)
        current = path.lstat()
        fields = ("st_dev", "st_ino", "st_uid", "st_mode", "st_nlink", "st_size", "st_mtime_ns", "st_ctime_ns")
        _require_source((current.st_dev, current.st_ino) == (metadata.st_dev, metadata.st_ino)
                        and all(getattr(final, name) == getattr(metadata, name) for name in fields),
                        "signing key changed during approval")
    except (OSError, ValueError):
        raise SourceAccessError("signing key is unavailable or unsafe") from None
    finally:
        os.close(descriptor)


def _descriptor_key_command(descriptor: int, arguments: list[str], content: bytes = b"") -> bytes:
    os.lseek(descriptor, 0, os.SEEK_SET)
    environment = {"PATH": "/usr/bin:/bin", "HOME": "/var/empty", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"}
    try:
        result = subprocess.run(  # nosec B603 -- fixed system signer; descriptor-pinned key and no askpass/agent environment
            [SSH_KEYGEN, *arguments], input=content, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=environment, pass_fds=(descriptor,), check=False, timeout=15,
        )
        _require_source(result.returncode == 0, "descriptor-bound signing operation failed")
        return result.stdout
    except (OSError, subprocess.TimeoutExpired):
        raise SourceAccessError("descriptor-bound signing operation failed") from None


def descriptor_public_key(descriptor: int) -> bytes:
    parts = _descriptor_key_command(descriptor, ["-y", "-P", "", "-f", f"/dev/fd/{descriptor}"]).split()
    _require_source(len(parts) >= 2 and parts[0] == b"ssh-ed25519", "approval requires an Ed25519 signing key")
    return b" ".join(parts[:2])


def descriptor_signature(config: Config, descriptor: int, namespace: str, content: bytes) -> str:
    _require_source(namespace in (SIGNATURE_NAMESPACE, ISSUE_SIGNATURE_NAMESPACE), "unsupported signing namespace")
    signing_root = root_data_directory(config.config_dir / "private" / "signing", config.trust_uid)
    _require_source(len(list(signing_root.iterdir())) < 128, "private signing workspace requires cleanup")
    # macOS /dev/fd shares offsets across ssh-keygen's repeated private-key opens.
    # Copy only from the held object, inside immutable root-owned ancestry; the
    # signed payload stays on stdin and no caller-selected scratch path is used.
    with tempfile.TemporaryDirectory(prefix="key-", dir=signing_root) as temporary:
        key_path = Path(temporary) / "key"
        os.lseek(descriptor, 0, os.SEEK_SET)
        key = os.read(descriptor, 32769)
        _require_source(len(key) <= 32768, "signing key changed")
        atomic_write(key_path, key, 0o600, config.trust_uid)
        return _descriptor_key_command(descriptor,
                                       ["-Y", "sign", "-f", str(key_path), "-n", namespace, "-q", "-"],
                                       content).decode("ascii")


def root_data_directory(path: Path, owner_uid: int, mode: int = 0o700) -> Path:
    """Create only under trusted existing ancestry; never chown foreign state."""
    parent = path.parent.resolve(strict=False)
    existing = parent
    while not existing.exists():
        existing = existing.parent
    for ancestor in (existing, *existing.parents):
        metadata = ancestor.stat()
        _require_source(metadata.st_uid in (0, owner_uid) and metadata.st_mode & 0o022 == 0,
                        "broker state ancestry is unsafe")
    if not path.parent.exists():
        root_data_directory(path.parent, owner_uid, 0o755)
    path.mkdir(mode=mode, exist_ok=True)
    _require_source(_trusted_directory(path, owner_uid), "broker state ownership or permissions are unsafe")
    if mode == 0o700:
        _require_source(path.stat().st_mode & 0o077 == 0, "broker private directory is not private")
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            _require_source(_private_descriptor_acl_safe(descriptor), "broker private directory has an extended ACL")
        finally:
            os.close(descriptor)
    return path


def _darwin_acl_principal(uid: int) -> str:
    """GH#32858: Darwin chmod -E accepts a user name or UUID, never a numeric uid.

    The name must round-trip to the same uid so an aliased or malformed account
    cannot redirect the grant; macOS binds the ACE to that account's UUID.
    """
    try:
        name = pwd.getpwuid(uid).pw_name
        round_trip = pwd.getpwnam(name).pw_uid
    except KeyError:
        raise SourceAccessError("bundle owner has no local account") from None
    _require_source(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}", name) is not None and round_trip == uid,
                    "bundle owner account name is unsafe for an ACL entry")
    return name


def private_bundle_parent(config: Config, uid: int) -> Path:
    _require_source(type(uid) is int and uid > 0, "bundle requires a non-root owner")
    parent = root_data_directory(config.state_dir / "bundles" / str(uid), config.trust_uid, 0o755)
    if uid == config.trust_uid:
        os.chmod(parent, 0o700)
        return parent
    if sys.platform == "darwin":
        command = ["/bin/chmod", "-E", str(parent)]
        principal = _darwin_acl_principal(uid)
        content = f"user:{principal} allow list,search,readattr,readextattr,readsecurity\n".encode("ascii")
    else:
        _require_source(sys.platform.startswith("linux"), "private bundle ACLs are unsupported on this platform")
        command = ["/usr/bin/setfacl", "--set", f"u::rwx,u:{uid}:r-x,g::---,m::r-x,o::---", "--", str(parent)]
        content = b""
    executable = Path(command[0]).resolve(strict=True)
    _require_source(_trusted_file(executable, 0) and all(_trusted_directory(item, 0) for item in executable.parents),
                    "private publication requires a trusted system ACL tool")
    result = subprocess.run(  # nosec B603 -- fixed platform ACL executable; uid or round-tripped name; no caller command
        command, input=content, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, check=False, timeout=5,
    )
    _require_source(result.returncode == 0, "private bundle ACL setup failed")
    if sys.platform == "darwin":
        os.chmod(parent, 0o700)
    return parent


def atomic_bundle_directory(config: Config, uid: int, approval_id: str) -> Path:
    _require_source(type(uid) is int and uid > 0 and re.fullmatch(r"[a-f0-9]{64}", approval_id) is not None,
                    "invalid bundle identity")
    return config.state_dir / "bundles" / str(uid) / approval_id


def bundle_journal_path(config: Config, uid: int, proposal_id: str) -> Path:
    _require_source(type(uid) is int and uid > 0 and re.fullmatch(r"[a-f0-9]{64}", proposal_id) is not None,
                    "invalid transaction identity")
    directory = root_data_directory(config.config_dir / "transactions" / str(uid), config.trust_uid)
    return directory / f"{proposal_id}.json"


@contextmanager
def bundle_transaction_lock(config: Config, uid: int, proposal_id: str, kind: str) -> Iterator[None]:
    _require_source(kind in ("operation", "commit"), "invalid transaction lock")
    path = bundle_journal_path(config, uid, proposal_id).with_suffix(f".{kind}.lock")
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        metadata = os.fstat(descriptor)
        _require_source(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == config.trust_uid
                        and metadata.st_mode & 0o077 == 0 and metadata.st_nlink == 1, "unsafe transaction lock")
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    except BlockingIOError:
        raise SourceAccessError("bundle transaction is already in progress") from None
    finally:
        os.close(descriptor)


def withdraw_atomic_bundle(config: Config, uid: int, approval_id: str) -> bool:
    if len(approval_id) != 64 or type(uid) is not int or uid <= 0:
        return False
    directory = atomic_bundle_directory(config, uid, approval_id)
    if not os.path.lexists(directory):
        return _trusted_file(config.state_dir / "revocations" / str(uid) / f"{approval_id}.json", config.trust_uid)
    _require_source(_trusted_directory(directory, config.trust_uid), "bundle directory is unsafe")
    original = approval_id
    try:
        receipt_path = directory / "receipt.json"
        _require_source(_trusted_file(receipt_path, config.trust_uid), "bundle receipt is unsafe")
        _require_source(receipt_path.stat().st_size <= 1024 * 1024, "bundle receipt exceeds the limit")
        receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
        candidate = receipt.get("payload", {}).get("original_proposal_id", "")
        if isinstance(candidate, str) and re.fullmatch(r"[a-f0-9]{64}", candidate):
            original = candidate
    except (OSError, ValueError, AttributeError, SourceAccessError):
        pass  # Revocation must also withdraw a corrupted, root-owned bundle.
    with bundle_transaction_lock(config, uid, original, "commit"):
        revocations = root_data_directory(config.state_dir / "revocations" / str(uid), config.trust_uid, 0o755)
        atomic_write(revocations / f"{approval_id}.json", b'{"revoked":true}\n', 0o644, config.trust_uid)
        private = root_data_directory(config.state_dir / ".revoked" / str(uid), config.trust_uid)
        destination = private / f"{approval_id}-{secrets.token_hex(16)}"
        os.replace(directory, destination)
        journal_path = bundle_journal_path(config, uid, original)
        try:
            if journal_path.exists():
                journal = _read_request_record(journal_path, config.trust_uid)
                if journal.get("approval_id") == approval_id:
                    journal["state"] = "REVOKED"
                    atomic_write(journal_path, canonical_json(journal), 0o600, config.trust_uid)
        finally:
            shutil.rmtree(destination)
    return True


def manifest_receipt_paths(config: Config, uid: int) -> list[Path]:
    result = []
    legacy = config.state_dir / "approvals" / str(uid)
    if _trusted_directory(legacy, config.trust_uid):
        result.extend(sorted(legacy.glob("*.json")))
    bundles = config.state_dir / "bundles" / str(uid)
    if _trusted_directory(bundles, config.trust_uid):
        for candidate in sorted(bundles.iterdir()):
            if re.fullmatch(r"[a-f0-9]{64}", candidate.name) and _trusted_directory(candidate, config.trust_uid):
                result.append(candidate / "receipt.json")
    return result


def _validate_session_id(session_id: str) -> str:
    _require_source(SESSION_PATTERN.fullmatch(session_id) is not None, "invalid runtime session identifier")
    return session_id


def _validate_reason(reason: str) -> str:
    _require_source(reason == OVERRIDABLE_REASON, "only the basename-only source guard can be approved")
    return reason


def _path_components(path: Path) -> list[Path]:
    current = Path(path.anchor)
    components = []
    for part in path.parts[1:]:
        current /= part
        components.append(current)
    return components


def _is_symlink(path: Path) -> bool:
    try:
        return stat.S_ISLNK(os.lstat(path).st_mode)
    except FileNotFoundError:
        return False


def _has_symlink_component(path: Path) -> bool:
    return any(_is_symlink(component) for component in _path_components(path))


def canonical_tracked_source(raw_path: str) -> str:
    _require_source(bool(raw_path), "source path is empty or contains control characters")
    _require_source(
        all(ord(character) >= 32 for character in raw_path),
        "source path is empty or contains control characters",
    )
    absolute = Path(os.path.abspath(os.path.expanduser(raw_path)))
    _require_source(not _has_symlink_component(absolute), "symlinked source paths cannot be approved")
    try:
        resolved = absolute.resolve(strict=True)
        file_stat = resolved.stat()
    except OSError as exc:
        raise SourceAccessError("source path is unavailable") from exc
    _require_source(stat.S_ISREG(file_stat.st_mode), "source path is not a regular file")

    basename = resolved.name.lower()
    _require_source(
        not basename.startswith(".env") and basename not in DENIED_NAMES,
        "credential-like source paths cannot be approved",
    )
    suffix = resolved.suffix.lower()
    _require_source(suffix not in DENIED_SUFFIXES, "private key and credential containers cannot be approved")
    _require_source(suffix in ALLOWED_SUFFIXES, "path is not an approved source or documentation type")

    root_result = _run([GIT, "-C", str(resolved.parent), "rev-parse", "--show-toplevel"])
    _require_source(root_result.returncode == 0, "source path is not inside a Git worktree")
    git_root = Path(root_result.stdout.decode("utf-8").strip()).resolve()
    try:
        relative_path = resolved.relative_to(git_root)
    except ValueError as exc:
        raise SourceAccessError("source path escapes its Git worktree") from exc
    tracked_result = _run(
        [GIT, "-C", str(git_root), "ls-files", "--error-unmatch", "--", str(relative_path)]
    )
    _require_source(tracked_result.returncode == 0, "only Git-tracked source files can be approved")
    return str(resolved)


def tracked_source_identity(raw_path: str) -> tuple[str, str, str]:
    path = canonical_tracked_source(raw_path)
    resolved = Path(path)
    root_result = _run([GIT, "-C", str(resolved.parent), "rev-parse", "--show-toplevel"])
    _require_source(root_result.returncode == 0, "source path is not inside a Git worktree")
    repo_root = str(Path(root_result.stdout.decode("utf-8").strip()).resolve())
    relative_path = str(resolved.relative_to(Path(repo_root)))
    return path, repo_root, relative_path


def scope_id(session_id: str, uid: int, path: str, reason: str) -> str:
    scope = f"{session_id}\0{uid}\0{path}\0{reason}".encode("utf-8")
    return hashlib.sha256(scope).hexdigest()


def repository_id(repo_root: str) -> str:
    return hashlib.sha256(repo_root.encode("utf-8")).hexdigest()


def manifest_scope_id(
    session_id: str, uid: int, repo_root: str, reason: str, paths: list[str]
) -> str:
    scope = "\0".join([session_id, str(uid), repo_root, reason, *paths]).encode("utf-8")
    return hashlib.sha256(scope).hexdigest()


def _open_anchored(path: str) -> tuple[int, int, str]:
    """Open an absolute path one component at a time from ``/``.

    #aidevops:trust-boundary — every directory is opened relative to the
    already-held parent descriptor with O_NOFOLLOW, so no component (not only
    the leaf) is resolved through a symlink and the opened file is the one the
    walk reached. Returns ``(file_descriptor, parent_descriptor, leaf_name)``;
    the caller closes both descriptors.
    """
    _require_source(_ANCHORED_OPEN_SUPPORTED, "this platform cannot open source paths safely")
    _require_source(os.path.isabs(path), "source path must be absolute")
    parts = Path(path).parts[1:]
    _require_source(bool(parts) and not any(part in ("", ".", "..") for part in parts),
                    "source path is not canonical")
    cloexec = getattr(os, "O_CLOEXEC", 0)
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | cloexec
    file_flags = os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_NONBLOCK", 0) | cloexec
    parent = os.open("/", os.O_RDONLY | os.O_DIRECTORY | cloexec)
    try:
        for part in parts[:-1]:
            child = os.open(part, directory_flags, dir_fd=parent)
            os.close(parent)
            parent = child
        return os.open(parts[-1], file_flags, dir_fd=parent), parent, parts[-1]
    except BaseException:
        os.close(parent)
        raise


def _source_owner_requirement() -> int | None:
    """Owner a source file must have when the broker reads it with root privileges.

    #aidevops:trust-boundary — as root, only read files owned by the
    authenticated non-root requester, so an approved read never exceeds what
    that user could already read. Unprivileged callers read with their own
    credentials and need no extra owner rule.
    """
    if os.geteuid() != 0:
        return None
    uid, _home = real_user()
    _require_source(uid > 0, "privileged source reads require an authenticated non-root requester")
    return uid


def _file_identity(metadata: os.stat_result) -> dict[str, int]:
    return {"device": metadata.st_dev, "inode": metadata.st_ino}


def secure_source_read(path: str) -> tuple[bytes, str, dict[str, int]]:
    """Read a source file through an anchored walk; return content, digest and identity."""
    return _secure_read(path, _source_owner_requirement())


def secure_source_content(path: str) -> tuple[bytes, str]:
    content, digest, _identity = secure_source_read(path)
    return content, digest


def secure_state_content(path: str, owner_uid: int) -> tuple[bytes, str]:
    """Read a broker-owned file below the root-controlled state directory.

    Platform aliases above the state directory (for example ``/var/run`` ->
    ``/run``) are root-owned, so resolve them before the same anchored,
    no-symlink read used for sources; the opened file must be owned by the
    broker trust owner.
    """
    content, digest, _identity = _secure_read(os.path.realpath(path), owner_uid)
    return content, digest


def _secure_read(path: str, required_owner: int | None) -> tuple[bytes, str, dict[str, int]]:
    try:
        descriptor, parent, name = _open_anchored(path)
    except OSError as exc:
        raise SourceAccessError("source path could not be opened safely") from exc
    digest = hashlib.sha256()
    content = bytearray()
    total = 0
    try:
        opened_stat = os.fstat(descriptor)
        _require_source(
            stat.S_ISREG(opened_stat.st_mode) and opened_stat.st_nlink == 1,
            "hard-linked or non-regular source files cannot be approved",
        )
        _require_source(
            required_owner is None or opened_stat.st_uid == required_owner,
            "file owner does not match the requesting user or broker owner",
        )
        _require_source(
            opened_stat.st_size <= MAX_SOURCE_BYTES,
            "source file exceeds the approval size limit",
        )
        while chunk := os.read(descriptor, 64 * 1024):
            total += len(chunk)
            _require_source(total <= MAX_SOURCE_BYTES, "source file exceeds the approval size limit")
            content.extend(chunk)
            digest.update(chunk)
        # The leaf under the held parent and the full path must both still name
        # the opened file; any concurrent rename fails closed.
        anchored_stat = os.stat(name, dir_fd=parent, follow_symlinks=False)
        current_stat = os.lstat(path)
        final_stat = os.fstat(descriptor)
        identity_fields = (
            "st_dev", "st_ino", "st_mode", "st_nlink", "st_uid",
            "st_size", "st_mtime_ns", "st_ctime_ns",
        )
        opened_identity = _file_identity(opened_stat)
        same_file = all(
            stat.S_ISREG(observed.st_mode) and _file_identity(observed) == opened_identity
            for observed in (anchored_stat, current_stat)
        )
        unchanged = all(getattr(final_stat, field) == getattr(opened_stat, field) for field in identity_fields)
        _require_source(same_file, "source path changed during approval")
        _require_source(unchanged, "source path changed during approval")
    except OSError as exc:
        raise SourceAccessError("source path changed during approval") from exc
    finally:
        try:
            os.close(descriptor)
        finally:
            os.close(parent)
    return bytes(content), digest.hexdigest(), _file_identity(opened_stat)


def require_source_only_content(content: bytes) -> None:
    """Reject binary data and credential indicators, without returning matched bytes.

    This is conservative screening, not proof that arbitrary text has no secret.
    The tracked-path, exact-byte binding and explicit human review remain required;
    no content finding is overridable by the basename-only approval mechanism.
    """
    _require_source(len(content) <= MAX_SOURCE_BYTES, "source exceeds the classification limit")
    try:
        text = content.decode("utf-8")
    except UnicodeDecodeError:
        raise SourceAccessError("only UTF-8 source text can be approved") from None
    _require_source(not any(ord(character) < 32 and character not in "\t\n\r" for character in text),
                    "binary or control-bearing source cannot be approved")
    patterns = (
        r"-----BEGIN (?:[A-Z0-9 ]*PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----",
        r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[A-Z0-9]{16})\b",
        r"\b(?:sk-(?:proj-)?[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{15,})\b",
        r"(?i)\b(?:https?|postgres(?:ql)?|mysql|mongodb(?:\+srv)?)://[^\s/:]+:[^\s/@]+@",
        r'''(?im)(?:^|[\s{,])['"]?(?:[a-z0-9]+_)*(?:password|passwd|secret|token|api_key|private_key)['"]?\s*[:=]\s*['"][^'"\r\n$]+['"]''',
        r"(?im)^\s*(?:export\s+)?(?:[a-z0-9]+_)*(?:password|passwd|secret|token|api_key|private_key)\s*=\s*[a-z0-9+/][^\s;]*",
    )
    _require_source(not any(re.search(pattern, text) for pattern in patterns),
                    "credential indicators cannot be approved as a basename-only source exception")


def request_directory(config: Config, home: Path) -> Path:
    return config.request_root or home / ".aidevops" / ".agent-workspace" / "source-access" / "requests"


def _reusable_request_id(
    existing: dict[str, Any], spec: RequestSpec, path: str, issued_at: int
) -> str | None:
    created_at = existing.get("created_at")
    if isinstance(created_at, bool) or not isinstance(created_at, int):
        return None
    expected = {
        "schema": SCHEMA_REQUEST,
        "session_id": spec.session_id,
        "uid": spec.uid,
        "path": path,
        "reason": spec.reason,
    }
    if any(existing.get(key) != value for key, value in expected.items()):
        return None
    request_age = issued_at - created_at
    if request_age < 0 or request_age > REQUEST_REUSE_SECONDS:
        return None
    request_id = str(existing.get("request_id", ""))
    return request_id if ID_PATTERN.fullmatch(request_id) else None


def create_request(config: Config, spec: RequestSpec) -> str:
    issued_at = int(time.time() if spec.now is None else spec.now)
    session_id = _validate_session_id(spec.session_id)
    reason = _validate_reason(spec.reason)
    path = canonical_tracked_source(spec.path)
    normalized_spec = RequestSpec(session_id, spec.uid, spec.home, path, reason, spec.now)
    directory = request_directory(config, spec.home)
    _ensure_directory(directory, 0o700)

    for candidate in directory.glob("*.json"):
        try:
            existing = json.loads(candidate.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        reusable_id = _reusable_request_id(existing, normalized_spec, path, issued_at)
        if reusable_id is not None:
            return reusable_id

    request_id = secrets.token_hex(16)
    request = {
        "schema": SCHEMA_REQUEST,
        "request_id": request_id,
        "session_id": session_id,
        "uid": spec.uid,
        "path": path,
        "reason": reason,
        "created_at": issued_at,
    }
    atomic_write(directory / f"{request_id}.json", canonical_json(request) + b"\n", 0o600)
    return request_id


def create_manifest_request(config: Config, spec: ManifestRequestSpec) -> str:
    issued_at = spec.now
    session_id = _validate_session_id(spec.session_id)
    reason = _validate_reason(spec.reason)
    _require_source(
        2 <= len(spec.paths) <= MAX_MANIFEST_ENTRIES,
        f"source-access manifests require 2 to {MAX_MANIFEST_ENTRIES} paths",
    )
    identities = list(map(tracked_source_identity, spec.paths))
    repo_roots = set(map(itemgetter(1), identities))
    _require_source(len(repo_roots) == 1, "all manifest paths must belong to one Git worktree")
    entries = sorted(map(_manifest_entry, identities), key=itemgetter("relative_path"))
    paths = list(map(itemgetter("path"), entries))
    _require_source(len(paths) == len(set(paths)), "source-access manifest paths must be unique")
    repo_root = repo_roots.pop()
    request_id = manifest_scope_id(session_id, spec.uid, repo_root, reason, paths)
    request = {
        "schema": SCHEMA_MANIFEST_REQUEST,
        "request_id": request_id,
        "session_id": session_id,
        "uid": spec.uid,
        "repo_root": repo_root,
        "repository_id": repository_id(repo_root),
        "reason": reason,
        "entries": entries,
        "created_at": issued_at,
    }
    directory = request_directory(config, spec.home)
    _ensure_directory(directory, 0o700)
    request_path = directory / f"{request_id}.json"
    atomic_write(request_path, canonical_json(request) + b"\n", 0o600)
    return request_id


def _manifest_entry(identity: tuple[str, str, str]) -> dict[str, str]:
    path, _repo_root, relative_path = identity
    return {"path": path, "relative_path": relative_path}


def proposal_directory(config: Config, home: Path) -> Path:
    return request_directory(config, home) / "proposals"


def _source_context_socket(path: Path, uid: int) -> dict[str, int]:
    _require_source(path.is_absolute() and not _has_symlink_component(path), "unsafe context socket")
    for ancestor in path.parents:
        metadata = ancestor.lstat()
        _require_source(
            stat.S_ISDIR(metadata.st_mode) and metadata.st_uid in (0, uid)
            and metadata.st_mode & 0o022 == 0,
            "unsafe context socket ancestry",
        )
    _require_source(_trusted_private_directory(path.parent, uid), "unsafe context socket directory")
    metadata = path.lstat()
    _require_source(
        stat.S_ISSOCK(metadata.st_mode) and metadata.st_uid == uid
        and metadata.st_mode & 0o077 == 0 and metadata.st_nlink == 1,
        "unsafe context socket",
    )
    return {"device": metadata.st_dev, "inode": metadata.st_ino}


def _context_peer_identity(connection: socket.socket) -> tuple[int, int]:
    if sys.platform == "darwin":
        # Darwin sys/un.h: SOL_LOCAL=0, LOCAL_PEERCRED=1, LOCAL_PEERPID=2.
        # sys/ucred.h: xucred begins with cr_version and effective cr_uid.
        credentials = connection.getsockopt(0, 1, 128)
        version, uid = struct.unpack_from("=II", credentials)
        _require_source(version == 0, "unsupported context peer credential layout")
        return connection.getsockopt(0, 2), uid
    _require_source(hasattr(socket, "SO_PEERCRED"), "context peer credentials are unsupported")
    credentials = connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
    pid, uid, _gid = struct.unpack("=iII", credentials)
    return pid, uid


def _validated_context_reply(
    reply: Any, query: dict[str, Any], pid: int, uid: int
) -> dict[str, Any]:
    _require_source(isinstance(reply, dict), "invalid source context response")
    # Never surface peer-controlled error text; an error reply has no challenge proof.
    _require_source("error" not in reply,
                    "source context unavailable: worktree owner/session not verified; retry source preflight to reclaim a dead owner")
    expected = {"schema": "aidevops-source-context-reply/v1", "authority": "none",
                "nonce": query["nonce"], "session_id": query["session_id"],
                "repo_root": query["repo_root"], "runtime_pid": pid, "uid": uid}
    _require_source(
        all(reply.get(key) == value for key, value in expected.items())
        and type(reply.get("runtime_pid")) is int and type(reply.get("uid")) is int,
        "source context peer identity or challenge did not match",
    )
    generation_error = "source context generation is invalid"
    _require_source(
        isinstance(reply.get("runtime_instance_id"), str)
        and re.fullmatch(r"[a-f0-9]{32}", reply["runtime_instance_id"]) is not None,
        generation_error,
    )
    _require_source(
        type(reply.get("session_created_at")) is int and reply["session_created_at"] >= 0,
        generation_error,
    )
    _require_source(
        isinstance(reply.get("project_id"), str) and 0 < len(reply["project_id"]) <= 256,
        generation_error,
    )
    fields = ("session_id", "repo_root", "runtime_pid", "uid", "runtime_instance_id",
              "session_created_at", "project_id")
    return {key: reply[key] for key in fields}


def _context_timeout(deadline: float) -> float:
    remaining = deadline - time.monotonic()
    _require_source(remaining > 0, "source context deadline exceeded")
    return remaining


def query_source_context(socket_path: str, session_id: str, repo_root: str, uid: int,
                         source_read: dict[str, Any] | None = None) -> dict[str, Any]:
    """Challenge a live peer. This metadata alone never authorizes source reads."""
    query = {"schema": "aidevops-source-context-query/v1", "nonce": secrets.token_hex(32),
             "session_id": _validate_session_id(session_id), "repo_root": repo_root}
    if source_read is not None:
        query["source_read"] = source_read
    _require_source(len(canonical_json(query)) < 8192, "source context query is too large")
    path = Path(socket_path)
    try:
        identity = _source_context_socket(path, uid)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            deadline = time.monotonic() + 5
            connection.settimeout(_context_timeout(deadline))
            connection.connect(str(path))
            pid, peer_uid = _context_peer_identity(connection)
            _require_source(pid > 0 and peer_uid == uid, "source context belongs to another user")
            connection.settimeout(_context_timeout(deadline))
            connection.sendall(canonical_json(query) + b"\n")
            response = bytearray()
            while True:
                connection.settimeout(_context_timeout(deadline))
                chunk = connection.recv(4096)
                if not chunk:
                    break
                response.extend(chunk)
                _require_source(len(response) <= 8192, "source context response is too large")
            reply = json.loads(response.decode("utf-8"))
        _require_source(identity == _source_context_socket(path, uid), "source context socket changed")
        context = _validated_context_reply(reply, query, pid, peer_uid)
        if source_read is not None:
            context["source_read"] = reply.get("source_read")
        return {**context, "socket_path": str(path), "socket_identity": identity}
    except (OSError, ValueError, struct.error, RecursionError) as exc:
        raise SourceAccessError("source context is unavailable; no authority was issued") from exc


@contextmanager
def _proposal_store(config: Config, home: Path, uid: int) -> Iterator[Path]:
    """Serialize user-space proposal metadata; never run this writer as sudo."""
    _require_source(type(uid) is int and uid > 0 and os.geteuid() == uid,
                    "prepare or withdraw proposals as their non-root owning user")
    directory = proposal_directory(config, home)
    _require_source(not _has_symlink_component(directory), "unsafe proposal directory")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    _require_source(_trusted_private_directory(directory, uid), "unsafe proposal directory")
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(directory / ".lock", flags, 0o600)
    except OSError as exc:
        raise SourceAccessError("unsafe or unavailable proposal lock") from exc
    try:
        metadata = os.fstat(descriptor)
        _require_source(
            stat.S_ISREG(metadata.st_mode) and metadata.st_uid == uid
            and metadata.st_nlink == 1 and metadata.st_mode & 0o077 == 0,
            "unsafe proposal lock",
        )
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield directory
    except OSError as exc:
        raise SourceAccessError("proposal store unavailable or busy; no authority was changed") from exc
    finally:
        os.close(descriptor)


def _proposal_file_identity(path: Path) -> dict[str, int]:
    metadata = path.lstat()
    return {"device": metadata.st_dev, "inode": metadata.st_ino}


def _proposal_repository_identity(repo_root: str) -> dict[str, Any]:
    root = Path(repo_root)
    values = []
    for option in ("--absolute-git-dir", "--git-common-dir", "HEAD"):
        result = _run([GIT, "-C", repo_root, "rev-parse", option])
        _require_source(result.returncode == 0, "proposal requires an existing committed worktree")
        values.append(result.stdout.decode("utf-8").strip())
    git_dir = (root / values[0]).resolve(strict=True)
    common_dir = (root / values[1]).resolve(strict=True)
    _require_source(git_dir != common_dir, "proposal requires a linked implementation worktree")
    listing = _run([GIT, "-C", repo_root, "worktree", "list", "--porcelain", "-z"])
    _require_source(
        listing.returncode == 0 and b"worktree " + os.fsencode(root) in listing.stdout.split(b"\0"),
        "proposal worktree is no longer registered",
    )
    return {
        "root": repo_root, "head": values[2], "git_dir": str(git_dir),
        "common_dir": str(common_dir), "root_identity": _proposal_file_identity(root),
        "git_identity": _proposal_file_identity(git_dir),
        "common_identity": _proposal_file_identity(common_dir),
    }


def _proposal_source_snapshot(spec: ManifestRequestSpec) -> dict[str, Any]:
    _require_source(1 <= len(spec.paths) <= MAX_MANIFEST_ENTRIES, "invalid proposal entry count")
    identities = [tracked_source_identity(path) for path in spec.paths]
    roots = {identity[1] for identity in identities}
    paths = [identity[0] for identity in identities]
    _require_source(len(roots) == 1, "proposal paths must share one worktree")
    _require_source(len(set(paths)) == len(paths), "proposal paths must be unique")
    repository = _proposal_repository_identity(roots.pop())
    entries = []
    total_bytes = 0
    for path, _root, relative in sorted(identities):
        before = _proposal_file_identity(Path(path))
        content, digest, opened = secure_source_read(path)
        _require_source(before == opened == _proposal_file_identity(Path(path)), "proposal source was replaced")
        total_bytes += len(content)
        _require_source(total_bytes <= MAX_SOURCE_BYTES, "proposal exceeds the total source size limit")
        entries.append({"path": path, "relative_path": relative, "content_sha256": digest,
                        "size": len(content), "identity": before})
    _require_source(
        repository == _proposal_repository_identity(repository["root"]),
        "proposal repository changed while collecting metadata",
    )
    return {"repository": repository, "entries": entries}


def _proposal_records(directory: Path) -> list[Path]:
    records = []
    with os.scandir(directory) as iterator:
        for entry in iterator:
            if entry.name.endswith(".json"):
                records.append(Path(entry.path))
                _require_source(len(records) <= MAX_PENDING_PROPOSALS, "proposal store is over capacity")
    return sorted(records)


def proposal_candidate_paths(paths: list[str]) -> tuple[str, ...]:
    """Include conventional existing regression tests, never directory grants."""
    result = list(paths)
    for raw in paths:
        path, _repo, _relative = tracked_source_identity(raw)
        source = Path(path)
        candidate = source.parent / "tests" / f"test-{source.name}"
        if not source.name.startswith("test-") and candidate.is_file():
            test_path = canonical_tracked_source(str(candidate))
            if test_path not in result:
                result.append(test_path)
    _require_source(len(result) <= MAX_MANIFEST_ENTRIES, "source and regression-test manifest exceeds the limit")
    return tuple(result)


def classify_source_snapshot(snapshot: dict[str, Any]) -> None:
    for entry in snapshot["entries"]:
        content, digest = secure_source_content(entry["path"])
        _require_source(digest == entry["content_sha256"], "source changed during classification")
        require_source_only_content(content)


def create_source_proposal(
    config: Config, spec: ManifestRequestSpec, *, issue_snapshot_sha256: str,
    context_socket: str | None = None,
) -> str:
    """Persist candidate identities, not approval, ownership or liveness evidence."""
    _require_source(type(spec.uid) is int and spec.uid > 0 and os.geteuid() == spec.uid,
                    "prepare proposals as their non-root owning user")
    _require_source(type(spec.now) is int and spec.now >= 0, "invalid proposal timestamp")
    _require_source(
        isinstance(issue_snapshot_sha256, str)
        and re.fullmatch(r"[a-f0-9]{64}", issue_snapshot_sha256) is not None,
        "proposal requires an exact issue snapshot digest",
    )
    body = {
        "session_id": _validate_session_id(spec.session_id), "uid": spec.uid,
        "reason": _validate_reason(spec.reason), "created_at": spec.now,
        "nonce": secrets.token_hex(16), "issue_snapshot_sha256": issue_snapshot_sha256,
        **_proposal_source_snapshot(spec),
    }
    classify_source_snapshot(body)
    if context_socket is not None:
        body["runtime_context"] = query_source_context(
            context_socket, spec.session_id, body["repository"]["root"], spec.uid,
        )
    proposal_id = hashlib.sha256(canonical_json(body)).hexdigest()
    record = {"schema": SCHEMA_PROPOSAL, "proposal_id": proposal_id, "state": "pending", "body": body}
    content = canonical_json(record) + b"\n"
    _require_source(len(content) <= MAX_REQUEST_BYTES, "proposal metadata exceeds the storage limit")
    with _proposal_store(config, spec.home, spec.uid) as directory:
        records = _proposal_records(directory)
        for candidate in records:
            try:
                existing = load_source_proposal(config, spec.home, candidate.stem, spec.uid)
            except SourceAccessError:
                continue
            comparable = {**body, "nonce": existing.get("nonce"), "created_at": existing["created_at"]}
            if existing["created_at"] <= spec.now and canonical_json(comparable) == canonical_json(existing):
                return candidate.stem
        _require_source(
            len(records) < MAX_PENDING_PROPOSALS,
            "proposal store is full; explicitly withdraw an unused proposal",
        )
        _require_source(not os.path.lexists(directory / f"{proposal_id}.json"), "proposal already exists")
        atomic_write(directory / f"{proposal_id}.json", content, 0o600)
    return proposal_id


def load_source_proposal(config: Config, home: Path, proposal_id: str, uid: int) -> dict[str, Any]:
    """Load a content-bound, powerless proposal; elapsed age is not authority."""
    _require_source(re.fullmatch(r"[a-f0-9]{64}", proposal_id) is not None, "invalid proposal identifier")
    directory = proposal_directory(config, home)
    _require_source(
        not _has_symlink_component(directory) and _trusted_private_directory(directory, uid),
        "proposal was withdrawn, removed or is unavailable",
    )
    record = _read_request_record(directory / f"{proposal_id}.json", uid)
    body = record.get("body")
    identity_error = "proposal identity is invalid or was changed"
    _require_source(
        record.get("schema") == SCHEMA_PROPOSAL and record.get("proposal_id") == proposal_id
        and record.get("state") == "pending" and isinstance(body, dict),
        identity_error,
    )
    _require_source(type(body.get("uid")) is int and body["uid"] == uid, identity_error)
    _require_source(
        hashlib.sha256(canonical_json(body)).hexdigest() == proposal_id,
        identity_error,
    )
    _require_source(
        type(body.get("created_at")) is int and body["created_at"] >= 0,
        "proposal timestamp is invalid",
    )
    return body


def revalidate_source_proposal_metadata(
    config: Config, spec: ManifestRequestSpec, proposal_id: str, *, issue_snapshot_sha256: str
) -> dict[str, Any]:
    """Check candidate metadata only. This MUST NOT be used as approval admission."""
    body = load_source_proposal(config, spec.home, proposal_id, spec.uid)
    _require_source(
        body.get("session_id") == _validate_session_id(spec.session_id)
        and body.get("reason") == _validate_reason(spec.reason)
        and body.get("issue_snapshot_sha256") == issue_snapshot_sha256,
        "proposal context changed; new explicit context consent is required",
    )
    created_at = body.get("created_at")
    _require_source(type(spec.now) is int and spec.now >= created_at, "proposal clock moved backwards")
    snapshot = _proposal_source_snapshot(spec)
    _require_source(
        all(body.get(key) == value for key, value in snapshot.items()),
        "proposal source or worktree changed; do not silently refresh it",
    )
    return body


def revalidate_source_proposal_context(body: dict[str, Any], uid: int) -> dict[str, Any]:
    """Re-challenge the recorded endpoint; never silently rebind its generation."""
    recorded = body.get("runtime_context")
    error = "proposal has no actionable runtime context; new explicit context consent is required"
    _require_source(
        isinstance(recorded, dict) and isinstance(recorded.get("socket_path"), str), error,
    )
    _require_source(
        isinstance(body.get("repository"), dict)
        and isinstance(body["repository"].get("root"), str)
        and type(body.get("uid")) is int and body["uid"] == uid, error,
    )
    current = query_source_context(
        recorded["socket_path"], body.get("session_id", ""), body["repository"]["root"], uid,
    )
    _require_source(current == recorded, "proposal runtime changed; new explicit context consent is required")
    return current


def withdraw_source_proposal(config: Config, home: Path, proposal_id: str, uid: int) -> None:
    """Remove pending metadata, freeing capacity; never revoke a signed capability."""
    with _proposal_store(config, home, uid) as directory:
        load_source_proposal(config, home, proposal_id, uid)
        (directory / f"{proposal_id}.json").unlink()


def parse_ttl(value: str) -> int:
    match = re.fullmatch(r"([1-9][0-9]*)([mh])", value)
    _require_source(match is not None, "TTL must use minutes or hours, for example 30m or 12h")
    amount = int(match.group(1))
    seconds = amount * (60 if match.group(2) == "m" else 3600)
    _require_source(60 <= seconds <= MAX_TTL_SECONDS, "TTL must be between 1 minute and 12 hours")
    return seconds


def _trusted_node(
    path: Path,
    owner_uid: int,
    expected_kind: Callable[[int], bool],
    forbidden_mode: int,
) -> bool:
    try:
        metadata = path.lstat()
    except OSError:
        return False
    return (
        expected_kind(metadata.st_mode)
        and not stat.S_ISLNK(metadata.st_mode)
        and metadata.st_uid == owner_uid
        and metadata.st_mode & forbidden_mode == 0
    )


def _trusted_file(path: Path, owner_uid: int) -> bool:
    return _trusted_node(path, owner_uid, stat.S_ISREG, 0o022)


def _trusted_private_key(path: Path, owner_uid: int) -> bool:
    return _trusted_node(path, owner_uid, stat.S_ISREG, 0o077)


def _trusted_directory(path: Path, owner_uid: int) -> bool:
    return _trusted_node(path, owner_uid, stat.S_ISDIR, 0o022)


def _trusted_private_directory(path: Path, owner_uid: int) -> bool:
    return _trusted_node(path, owner_uid, stat.S_ISDIR, 0o077)


def _derive_public_key(config: Config) -> bytes:
    _require_source(
        _trusted_private_directory(config.private_key.parent, config.trust_uid),
        "source-access signing key directory ownership or permissions are unsafe",
    )
    _require_source(
        _trusted_private_key(config.private_key, config.trust_uid),
        "source-access signing key ownership or permissions are unsafe",
    )
    result = _run(
        [
            SSH_KEYGEN,
            "-y",
            "-f",
            str(config.private_key),
        ]
    )
    _require_source(result.returncode == 0, "failed to derive the source-access verification key")
    public_key_output = result.stdout.strip()
    public_key_parts = public_key_output.split()
    key_error = "failed to derive a valid source-access verification key"
    _require_source(len(public_key_parts) >= 2, key_error)
    _require_source(public_key_parts[0] == b"ssh-ed25519", key_error)
    _require_source(bool(public_key_parts[1]), key_error)
    _require_source(b"\n" not in public_key_output, key_error)
    _require_source(b"\r" not in public_key_output, key_error)
    return b" ".join(public_key_parts[:2])


def _trust_marker_content(public_key: bytes) -> bytes:
    return (
        b"schema="
        + SCHEMA_TRUST.encode("ascii")
        + b"\nkey_source="
        + TRUST_KEY_SOURCE_DEDICATED.encode("ascii")
        + b"\npublic_key="
        + public_key
        + b"\n"
    )


def _pq_trust_marker_content(public_key: bytes, pq_public_key: bytes, checkpoint_at: int) -> bytes:
    pq_sha = hashlib.sha256(pq_public_key).hexdigest().encode("ascii")
    return (
        b"schema="
        + SCHEMA_TRUST_PQ.encode("ascii")
        + b"\nkey_source="
        + TRUST_KEY_SOURCE_DEDICATED.encode("ascii")
        + b"\npublic_key="
        + public_key
        + b"\npq_public_key_sha256="
        + pq_sha
        + b"\npq_checkpoint_at="
        + str(int(checkpoint_at)).encode("ascii")
        + b"\n"
    )


def _pq_b64e(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def _pq_b64d(value: str) -> bytes:
    if not isinstance(value, str) or not value:
        return b""
    try:
        return base64.b64decode(
            (value + ("=" * (-len(value) % 4))).encode("ascii"),
            altchars=b"-_",
            validate=True,
        )
    except (ValueError, UnicodeEncodeError):
        return b""


def _try_python_mldsa() -> tuple[Any, Any, Any, Any] | None:
    try:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.mldsa import (
            MLDSA65PrivateKey,
            MLDSA65PublicKey,
        )
        return InvalidSignature, serialization, MLDSA65PrivateKey, MLDSA65PublicKey
    except ImportError:
        return None


def _pq_domain_message(namespace: str, content: bytes) -> bytes:
    return PQ_DOMAIN_PREFIX + namespace.encode("utf-8") + b"\n" + content


def _pq_work_root(config: Config, subdir: str = "signing") -> Path:
    return root_data_directory(config.config_dir / "private" / subdir, config.trust_uid)


def _read_protected_pq_key_bytes(path: Path, trust_uid: int) -> bytes:
    """Read an unencrypted PKCS8 PEM ML-DSA-65 private key through a validated nofollow fd."""
    _require_source(
        _trusted_private_directory(path.parent, trust_uid),
        "ML-DSA-65 signing key directory ownership or permissions are unsafe",
    )
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise SourceAccessError("ML-DSA-65 signing key is unavailable or unsafe") from None
    try:
        metadata = os.fstat(descriptor)
        _require_source(
            all((
                stat.S_ISREG(metadata.st_mode),
                metadata.st_uid == trust_uid,
                metadata.st_nlink == 1,
                metadata.st_mode & 0o077 == 0,
                _private_descriptor_acl_safe(descriptor),
                metadata.st_size <= 32768,
            )),
            "ML-DSA-65 signing key ownership or permissions are unsafe",
        )
        content = os.read(descriptor, 32769)
        final = os.fstat(descriptor)
        current = path.lstat()
        _require_source(
            all((
                len(content) <= 32768,
                b"-----BEGIN " + b"PRIVATE KEY-----" in content,
                (current.st_dev, current.st_ino) == (metadata.st_dev, metadata.st_ino),
                (final.st_size, final.st_mtime_ns) == (metadata.st_size, metadata.st_mtime_ns),
            )),
            "ML-DSA-65 signing key is invalid or changed during read",
        )
        return content
    except OSError:
        raise SourceAccessError("ML-DSA-65 signing key is unavailable or unsafe") from None
    finally:
        os.close(descriptor)


def pq_derive_public_from_key(config: Config, key_path: Path) -> bytes:
    key_bytes = _read_protected_pq_key_bytes(key_path, config.trust_uid)
    py_mldsa = _try_python_mldsa()
    if py_mldsa is not None:
        _inv, serialization, priv_cls, _pub_cls = py_mldsa
        try:
            key = serialization.load_pem_private_key(key_bytes, password=None)
            _require_source(isinstance(key, priv_cls), "source-access PQ key is not ML-DSA-65")
            return key.public_key().public_bytes(
                serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
            )
        except (OSError, ValueError) as exc:
            raise SourceAccessError("failed to derive ML-DSA-65 verification key") from exc
    mldsa_openssl = _mldsa_openssl_executable()
    _require_source(bool(mldsa_openssl), "failed to derive ML-DSA-65 verification key")
    with tempfile.TemporaryDirectory(prefix="pq-pub-", dir=_pq_work_root(config)) as temp_dir:
        tmp_key = Path(temp_dir) / "pq.key"
        atomic_write(tmp_key, key_bytes, 0o600, config.trust_uid)
        result = _run([mldsa_openssl, "pkey", "-in", str(tmp_key), "-pubout"])
        _require_source(result.returncode == 0 and b"BEGIN PUBLIC KEY" in result.stdout,
                        "failed to derive ML-DSA-65 verification key")
        return result.stdout


def _derive_pq_public_key(config: Config) -> bytes:
    return pq_derive_public_from_key(config, config.pq_private_key)


def _pq_sign_raw_bytes(config: Config, key_path: Path, message: bytes) -> bytes:
    key_bytes = _read_protected_pq_key_bytes(key_path, config.trust_uid)
    py_mldsa = _try_python_mldsa()
    if py_mldsa is not None:
        _inv, serialization, priv_cls, _pub_cls = py_mldsa
        key = serialization.load_pem_private_key(key_bytes, password=None)
        _require_source(isinstance(key, priv_cls), "source-access PQ key is not ML-DSA-65")
        signature = key.sign(message)
    else:
        mldsa_openssl = _mldsa_openssl_executable()
        _require_source(bool(mldsa_openssl), "failed to sign with ML-DSA-65")
        with tempfile.TemporaryDirectory(prefix="pq-sign-", dir=_pq_work_root(config)) as temp_dir:
            tmp_key = Path(temp_dir) / "pq.key"
            msg_path = Path(temp_dir) / "msg.bin"
            sig_path = Path(temp_dir) / "sig.bin"
            atomic_write(tmp_key, key_bytes, 0o600, config.trust_uid)
            msg_path.write_bytes(message)
            result = _run([mldsa_openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(tmp_key),
                           "-in", str(msg_path), "-out", str(sig_path)])
            _require_source(result.returncode == 0 and sig_path.is_file(), "failed to sign with ML-DSA-65")
            signature = sig_path.read_bytes()
    _require_source(len(signature) == MLDSA65_SIG_BYTES, "unexpected ML-DSA-65 signature length")
    return signature


def pq_sign_bytes(config: Config, namespace: str, content: bytes) -> dict[str, str]:
    _require_source(namespace == SIGNATURE_NAMESPACE, "unsupported PQ signing namespace")
    signature = _pq_sign_raw_bytes(config, config.pq_private_key, _pq_domain_message(namespace, content))
    return {"schema": PQ_SIG_SCHEMA, "algorithm": PQ_SIG_ALGORITHM, "namespace": namespace, "signature": _pq_b64e(signature)}


def pq_sign_issue_approval(config: Config, key_path: Path, content: bytes) -> str:
    signature = _pq_sign_raw_bytes(config, key_path, _pq_domain_message(ISSUE_SIGNATURE_NAMESPACE, content))
    return "\n".join([
        PQ_ARMOR_BEGIN,
        f"schema: {PQ_SIG_SCHEMA}",
        f"algorithm: {PQ_SIG_ALGORITHM}",
        f"namespace: {ISSUE_SIGNATURE_NAMESPACE}",
        f"signature: {_pq_b64e(signature)}",
        PQ_ARMOR_END,
    ])


def _pq_extract_sig_bytes(namespace: str, envelope: Any) -> bytes | None:
    valid_shape = isinstance(envelope, dict) and all((
        set(envelope) == {"schema", "algorithm", "namespace", "signature"},
        envelope.get("schema") == PQ_SIG_SCHEMA,
        envelope.get("algorithm") == PQ_SIG_ALGORITHM,
        envelope.get("namespace") == namespace,
        isinstance(envelope.get("signature"), str),
    ))
    sig_bytes = _pq_b64d(envelope["signature"]) if valid_shape else b""
    return sig_bytes if len(sig_bytes) == MLDSA65_SIG_BYTES else None


def _pq_verify_raw_pem(config: Config, pub_pem: bytes, message: bytes, sig_bytes: bytes) -> bool:
    py_mldsa = _try_python_mldsa()
    if py_mldsa is not None:
        inv_sig, serialization, _priv_cls, pub_cls = py_mldsa
        try:
            pub = serialization.load_pem_public_key(pub_pem)
            if isinstance(pub, pub_cls):
                pub.verify(sig_bytes, message)
                return True
        except (inv_sig, ValueError, OSError):
            return False
        return False
    mldsa_openssl = _mldsa_openssl_executable()
    if not mldsa_openssl:
        return False
    verify_dir = _pq_work_root(config, "verification") if os.geteuid() == config.trust_uid else None
    with tempfile.TemporaryDirectory(prefix="aidevops-sa-pq-verify-", dir=verify_dir) as temp_dir:
        pub_path = Path(temp_dir) / "pub.pem"
        msg_path = Path(temp_dir) / "msg.bin"
        sig_path = Path(temp_dir) / "sig.bin"
        pub_path.write_bytes(pub_pem)
        msg_path.write_bytes(message)
        sig_path.write_bytes(sig_bytes)
        result = _run([mldsa_openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(pub_path),
                       "-in", str(msg_path), "-sigfile", str(sig_path)])
        return result.returncode == 0


def pq_verify_envelope(config: Config, namespace: str, content: bytes, envelope: Any) -> bool:
    sig_bytes = _pq_extract_sig_bytes(namespace, envelope)
    trusted_pub = (
        sig_bytes is not None
        and _trusted_directory(config.pq_public_key.parent, config.trust_uid)
        and _trusted_file(config.pq_public_key, config.trust_uid)
    )
    if not trusted_pub or sig_bytes is None:
        return False
    try:
        pub_pem = config.pq_public_key.read_bytes()
    except OSError:
        return False
    return _pq_verify_raw_pem(config, pub_pem, _pq_domain_message(namespace, content), sig_bytes)


def pq_verify_armored_issue(config: Config, pub_pem: bytes, content: bytes, armored: str) -> bool:
    lines = [line.strip() for line in armored.strip().splitlines() if line.strip()] if isinstance(armored, str) else []
    if len(lines) != 6 or lines[0] != PQ_ARMOR_BEGIN or lines[-1] != PQ_ARMOR_END:
        return False
    parsed = dict(line.split(": ", 1) for line in lines[1:-1] if ": " in line)
    sig_bytes = _pq_extract_sig_bytes(ISSUE_SIGNATURE_NAMESPACE, parsed) if len(parsed) == 4 else None
    return sig_bytes is not None and _pq_verify_raw_pem(
        config, pub_pem, _pq_domain_message(ISSUE_SIGNATURE_NAMESPACE, content), sig_bytes
    )


def read_pq_checkpoint_at(config: Config) -> int | None:
    if not (_trusted_file(config.trust_marker, config.trust_uid) and _trusted_file(config.pq_public_key, config.trust_uid)):
        return None
    try:
        lines = config.trust_marker.read_text(encoding="utf-8").splitlines()
        expected_sha = hashlib.sha256(config.pq_public_key.read_bytes()).hexdigest()
    except OSError:
        return None
    valid = len(lines) == 5 and all((
        lines[0] == f"schema={SCHEMA_TRUST_PQ}",
        lines[1] == f"key_source={TRUST_KEY_SOURCE_DEDICATED}",
        lines[2].startswith("public_key=ssh-ed25519 "),
        lines[3] == f"pq_public_key_sha256={expected_sha}",
        re.fullmatch(r"pq_checkpoint_at=[1-9][0-9]*", lines[4]) is not None,
    ))
    return int(lines[4].split("=", 1)[1]) if valid else None


def validate_key_material(config: Config) -> None:
    trust_error = "source-access signing trust ownership, permissions, or key binding are unsafe"
    _require_source(_trusted_directory(config.config_dir, config.trust_uid), trust_error)
    _require_source(_trusted_file(config.public_key, config.trust_uid), trust_error)
    _require_source(_trusted_file(config.trust_marker, config.trust_uid), trust_error)
    derived_public_key = _derive_public_key(config)
    try:
        public_key = config.public_key.read_bytes()
        trust_marker = config.trust_marker.read_bytes()
    except OSError as exc:
        raise SourceAccessError(trust_error) from exc
    _require_source(public_key == derived_public_key + b"\n", trust_error)
    has_pq = os.path.lexists(config.pq_public_key) or os.path.lexists(config.pq_private_key)
    if not has_pq and trust_marker.startswith(b"schema=" + SCHEMA_TRUST.encode("ascii") + b"\n"):
        _require_source(trust_marker == _trust_marker_content(derived_public_key), trust_error)
        return
    _require_source(_trusted_file(config.pq_public_key, config.trust_uid), trust_error)
    derived_pq_pub = _derive_pq_public_key(config)
    try:
        stored_pq_pub = config.pq_public_key.read_bytes()
    except OSError as exc:
        raise SourceAccessError(trust_error) from exc
    _require_source(stored_pq_pub == derived_pq_pub, trust_error)
    checkpoint_at = read_pq_checkpoint_at(config)
    _require_source(checkpoint_at is not None, trust_error)
    _require_source(
        trust_marker == _pq_trust_marker_content(derived_public_key, derived_pq_pub, checkpoint_at),
        trust_error,
    )


def _read_request_record(request_path: Path, expected_uid: int) -> dict[str, Any]:
    """Read bounded untrusted metadata through the descriptor we validate."""
    trust_error = "source-access request ownership or permissions are unsafe"
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(request_path, flags)
    except OSError as exc:
        raise SourceAccessError(trust_error) from exc
    try:
        metadata = os.fstat(descriptor)
        _require_source(
            stat.S_ISREG(metadata.st_mode)
            and metadata.st_nlink == 1
            and metadata.st_uid == expected_uid
            and metadata.st_mode & 0o022 == 0,
            trust_error,
        )
        _require_source(metadata.st_size <= MAX_REQUEST_BYTES, "source-access request is too large")
        with os.fdopen(descriptor, "rb", closefd=False) as handle:
            content = handle.read(MAX_REQUEST_BYTES + 1)
        _require_source(len(content) <= MAX_REQUEST_BYTES, "source-access request is too large")
        current = request_path.lstat()
        final = os.fstat(descriptor)
        identity_fields = (
            "st_dev", "st_ino", "st_mode", "st_nlink", "st_uid",
            "st_size", "st_mtime_ns", "st_ctime_ns",
        )
        _require_source(
            (current.st_dev, current.st_ino) == (metadata.st_dev, metadata.st_ino)
            and all(getattr(final, field) == getattr(metadata, field) for field in identity_fields),
            "source-access request changed while reading",
        )
        request = json.loads(content.decode("utf-8"))
    except (OSError, ValueError, RecursionError) as exc:
        raise SourceAccessError("source-access request was not found or is malformed") from exc
    finally:
        os.close(descriptor)
    _require_source(isinstance(request, dict), "source-access request must be an object")
    return request


def _load_request(
    config: Config, home: Path, request_id: str, expected_uid: int
) -> dict[str, Any]:
    _require_source(ID_PATTERN.fullmatch(request_id) is not None, "invalid request identifier")
    request_path = request_directory(config, home) / f"{request_id}.json"
    trust_error = "source-access request ownership or permissions are unsafe"
    _require_source(_trusted_directory(request_path.parent, expected_uid), trust_error)
    _require_source(_trusted_file(request_path, expected_uid), trust_error)
    request = _read_request_record(request_path, expected_uid)
    schema_error = "source-access request schema or identifier is invalid"
    _require_source(
        request.get("schema") in (SCHEMA_REQUEST, SCHEMA_MANIFEST_REQUEST), schema_error
    )
    _require_source(request.get("request_id") == request_id, schema_error)
    return request


def _create_trusted_directory(path: Path, mode: int, owner_uid: int) -> None:
    try:
        path.mkdir(mode=mode)
    except OSError as exc:
        raise SourceAccessError("failed to create the source-access signing key directory") from exc
    if os.geteuid() == 0:
        os.chown(path, owner_uid, 0)


def _prepare_trusted_directory(path: Path, mode: int, owner_uid: int) -> None:
    trust_error = "source-access signing key directory ownership or permissions are unsafe"
    if not os.path.lexists(path):
        _create_trusted_directory(path, mode, owner_uid)
    _require_source(_trusted_directory(path, owner_uid), trust_error)
    os.chmod(path, mode)
    _require_source(_trusted_directory(path, owner_uid), trust_error)


def _generate_dedicated_signing_key(config: Config) -> None:
    public_companion = Path(f"{config.private_key}.pub")
    _prepare_trusted_directory(config.config_dir, 0o755, config.trust_uid)
    _prepare_trusted_directory(config.private_key.parent, 0o700, config.trust_uid)
    _require_source(
        not os.path.lexists(config.private_key) and not os.path.lexists(public_companion),
        "source-access signing key path already exists or is unsafe",
    )
    result = _run(
        [
            SSH_KEYGEN,
            "-q",
            "-t",
            "ed25519",
            "-N",
            "",
            "-C",
            "aidevops-source-access-signing",
            "-f",
            str(config.private_key),
        ]
    )
    _require_source(result.returncode == 0, "failed to create the source-access signing key")
    for key_path in (config.private_key, public_companion):
        if os.geteuid() == 0:
            os.chown(key_path, config.trust_uid, 0)
        os.chmod(key_path, 0o600)
        _require_source(
            _trusted_private_key(key_path, config.trust_uid),
            "failed to create the source-access signing key",
        )


def setup_key_material(config: Config) -> None:
    if not os.path.lexists(config.private_key):
        _generate_dedicated_signing_key(config)
    _prepare_trusted_directory(config.config_dir, 0o755, config.trust_uid)
    public_key = _derive_public_key(config)
    atomic_write(config.public_key, public_key + b"\n", 0o644, config.trust_uid)
    if os.path.lexists(config.pq_private_key):
        pq_public = _derive_pq_public_key(config)
        checkpoint_at = read_pq_checkpoint_at(config) or _current_timestamp()
        atomic_write(config.pq_public_key, pq_public, 0o644, config.trust_uid)
        atomic_write(
            config.trust_marker,
            _pq_trust_marker_content(public_key, pq_public, checkpoint_at),
            0o644,
            config.trust_uid,
        )
    else:
        atomic_write(
            config.trust_marker,
            _trust_marker_content(public_key),
            0o644,
            config.trust_uid,
        )
    validate_key_material(config)


def setup_pq_key_material(config: Config, *, checkpoint_at: int | None = None) -> None:
    """Provision companion ML-DSA-65 signing key and v2 trust marker with migration checkpoint."""
    if not os.path.lexists(config.private_key):
        _generate_dedicated_signing_key(config)
    _prepare_trusted_directory(config.config_dir, 0o755, config.trust_uid)
    _prepare_trusted_directory(config.pq_private_key.parent, 0o700, config.trust_uid)
    if not os.path.lexists(config.pq_private_key):
        py_mldsa = _try_python_mldsa()
        if py_mldsa is not None:
            _inv, serialization, priv_cls, _pub_cls = py_mldsa
            key = priv_cls.generate()
            priv_pem = key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
            atomic_write(config.pq_private_key, priv_pem, 0o600, config.trust_uid, directory_mode=0o700)
        else:
            mldsa_openssl = _mldsa_openssl_executable()
            _require_source(
                bool(mldsa_openssl),
                "ML-DSA-65 key generation requires managed Vault Python or OpenSSL 3.5+",
            )
            with tempfile.TemporaryDirectory(prefix="pq-keygen-", dir=_pq_work_root(config)) as temp_dir:
                tmp_key = Path(temp_dir) / "pq.key"
                result = _run([mldsa_openssl, "genpkey", "-provparam", "ml-dsa.output_formats=seed-only",
                               "-algorithm", "ML-DSA-65", "-out", str(tmp_key)])
                _require_source(result.returncode == 0 and tmp_key.is_file(),
                                "ML-DSA-65 key generation requires managed Vault Python or OpenSSL 3.5+")
                atomic_write(config.pq_private_key, tmp_key.read_bytes(), 0o600, config.trust_uid, directory_mode=0o700)
    public_key = _derive_public_key(config)
    pq_public = _derive_pq_public_key(config)
    effective_checkpoint = int(checkpoint_at if checkpoint_at is not None else (read_pq_checkpoint_at(config) or _current_timestamp()))
    atomic_write(config.public_key, public_key + b"\n", 0o644, config.trust_uid)
    atomic_write(config.pq_public_key, pq_public, 0o644, config.trust_uid)
    atomic_write(
        config.trust_marker,
        _pq_trust_marker_content(public_key, pq_public, effective_checkpoint),
        0o644,
        config.trust_uid,
    )
    validate_key_material(config)


def _single_approval_path(payload: dict[str, Any]) -> str:
    return str(payload["path"])


def _manifest_approval_path(payload: dict[str, Any]) -> str:
    entries = payload["entries"]
    _require_source(isinstance(entries, list), "source-access manifest is malformed")
    return f"{payload['repo_root']} ({len(entries)} exact paths)"


_APPROVAL_PATH_READERS = {
    SCHEMA_PAYLOAD: _single_approval_path,
    SCHEMA_MANIFEST_PAYLOAD: _manifest_approval_path,
    SCHEMA_BOUND_PAYLOAD: _manifest_approval_path,
}


def list_approvals(config: Config, *, uid: int, now: int | None = None) -> list[dict[str, Any]]:
    checked_at = int(time.time() if now is None else now)
    results: list[dict[str, Any]] = []
    for receipt_path in manifest_receipt_paths(config, uid):
        try:
            if not _trusted_file(receipt_path, config.trust_uid) or receipt_path.stat().st_size > 1024 * 1024:
                continue
            receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
            payload = receipt["payload"]
            path = _APPROVAL_PATH_READERS[payload["schema"]](payload)
            results.append(
                {
                    "approval_id": payload["approval_id"],
                    "session_id": payload["session_id"],
                    "path": path,
                    "expires_at": payload["expires_at"],
                    "status": "active" if checked_at < int(payload["expires_at"]) else "expired",
                }
            )
        except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError):
            continue
    return results


def real_user() -> tuple[int, Path]:
    sudo_user = os.environ.get("SUDO_USER", "")
    if os.geteuid() == 0 and sudo_user:
        account = pwd.getpwnam(sudo_user)
        return account.pw_uid, Path(account.pw_dir)
    return os.getuid(), Path.home()
