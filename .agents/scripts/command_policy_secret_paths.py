#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Path and inline-code secret classification for command-policy-helper.py."""

from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess  # nosec B404 - fixed git argv, no shell
from collections.abc import Callable

RULE_CREDENTIAL_PATH = "secret.credential-path"
RULE_FILE_READ = "secret.file-read"

PUBLIC_KEY_RE = re.compile(r"\.pub$", re.IGNORECASE)
SECRET_PATH_RE = re.compile(
    r"(^|[/\\])(\.ssh|\.gnupg|\.aws|\.azure|\.config[/\\]gcloud|\.kube|1password|op-vault|password-store)([/\\]|$)",
    re.IGNORECASE,
)
HOST_RUNTIME_CONFIG_RE = re.compile(
    r"(^|[/\\])\.config[/\\]opencode[/\\]opencode\.jsonc?$",
    re.IGNORECASE,
)
HOST_CREDENTIAL_FILE_RE = re.compile(
    r"(^|[/\\])(\.config[/\\]aidevops[/\\]credentials\.sh|\.config[/\\]gh[/\\]hosts\.ya?ml|\.netrc|\.git-credentials)$",
    re.IGNORECASE,
)
STRONG_SECRET_BASENAME_RE = re.compile(
    r"^(id_(rsa|dsa|ecdsa|ed25519)|\.env(\..*)?|credentials(\.sh|\.json|\.ya?ml)?|"
    r"service-account(\.json)?|kubeconfig|op-vault-export.*)$",
    re.IGNORECASE,
)
LOOSE_SECRET_BASENAME_RE = re.compile(r"(secret|password|passwd)", re.IGNORECASE)
STRONG_SECRET_HINT_RE = re.compile(
    r"(^\.env|^id_(rsa|dsa|ecdsa|ed25519)|credential|service-account|kubeconfig|op-vault)",
    re.IGNORECASE,
)
SECRET_EXTENSION_RE = re.compile(r"\.(pem|key|p12|pfx|kdbx|age|asc|gpg)$", re.IGNORECASE)
TRACKED_SOURCE_EXTENSION_RE = re.compile(
    r"\.(sh|bash|zsh|mjs|cjs|js|jsx|ts|tsx|mts|cts|py|md|php|rb|go|rs|java|kt|swift|c|h|cc|cpp|hpp|cs|lua|pl|vue|svelte)$",
    re.IGNORECASE,
)
TRACKED_SCANNER_CONFIG_BASENAME_RE = re.compile(
    r"^\.secretlint(rc(\.(json|ya?ml|c?js|mjs))?|ignore)$",
    re.IGNORECASE,
)
INLINE_CREDENTIAL_PATH_RE = re.compile(
    r"""(?:^|[\s"'`(=:@,;])((?:~?[/\\]|[^\s"'`(=:@,;]*[/\\])?(?:\.ssh|\.gnupg|\.aws|\.azure|\.config[/\\]gcloud|\.kube|1password|op-vault|password-store)(?:[/\\][^\s"'`)\],;]*)?|[^\s"'`(=:@,;]*[/\\](?:\.config[/\\]opencode[/\\]opencode\.jsonc?|\.config[/\\]aidevops[/\\]credentials\.sh|\.config[/\\]gh[/\\]hosts\.ya?ml|\.netrc|\.git-credentials))""",
    re.IGNORECASE,
)
INLINE_FILE_OPEN_RE = re.compile(
    r"""(?:open|read|readfile|readfilesync|read_text|read_bytes|load|file_get_contents|slurp|getline)\s*\([^)]*["']([^"']+)["']""",
    re.IGNORECASE,
)
ATTACHED_SHORT_PATH_RE = re.compile(r"^-[A-Za-z]([~/].+)$")

GIT_ENV_OVERRIDES = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_CEILING_DIRECTORIES",
)

# Prose-carrying long flags on non-content helpers (commit/PR/memory metadata).
PROSE_VALUE_FLAGS = frozenset({
    "--message", "--summary", "--testing", "--decisions",
    "--regression-evidence", "--title", "--body", "--notes", "--prompt",
    "--query", "--reason", "--replacement-reason", "--content",
})

PathChecker = Callable[[str, str], "tuple[str, str] | None"]


def _git_environment() -> dict[str, str]:
    env = {key: value for key, value in os.environ.items() if key not in GIT_ENV_OVERRIDES}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def _is_credential_store_path(path: str) -> bool:
    if not path or PUBLIC_KEY_RE.search(os.path.basename(path)):
        return False
    return bool(
        SECRET_PATH_RE.search(path)
        or HOST_RUNTIME_CONFIG_RE.search(path)
        or HOST_CREDENTIAL_FILE_RE.search(path)
    )


def _expand_and_resolve(raw_path: str, cwd: str) -> tuple[str, str]:
    expanded = os.path.normpath(os.path.expanduser(raw_path))
    absolute = expanded if os.path.isabs(expanded) else os.path.normpath(os.path.join(cwd, expanded))
    try:
        real = os.path.realpath(absolute) if os.path.lexists(absolute) else ""
    except OSError:
        real = ""
    return absolute, real


def _has_loose_source_name(absolute: str) -> bool:
    base = os.path.basename(absolute)
    loose_only = bool(LOOSE_SECRET_BASENAME_RE.search(base)) and not STRONG_SECRET_HINT_RE.search(base)
    allowed_name = bool(
        TRACKED_SOURCE_EXTENSION_RE.search(base) or TRACKED_SCANNER_CONFIG_BASENAME_RE.search(base)
    )
    return loose_only and allowed_name and not SECRET_PATH_RE.search(absolute)


def _is_tracked_source_with_loose_secret_name(absolute: str) -> bool:
    """True for a regular, single-link, git-tracked code/doc file with loose secret hints.

    #aidevops:trust-boundary — tracked status comes from git in the file's own
    repository, never from path text; symlinks and hard links are refused.
    """
    if not _has_loose_source_name(absolute):
        return False
    try:
        info = os.lstat(absolute)
        directory = os.path.realpath(os.path.dirname(absolute))
        git = shutil.which("git") or ""
        eligible = stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and bool(git) and not SECRET_PATH_RE.search(directory)
        if not eligible:
            return False
        result = subprocess.run(  # nosec B603 - fixed git argv, no shell
            [git, "-c", "core.fsmonitor=false", "-C", directory, "ls-files", "--error-unmatch", "--", os.path.basename(absolute)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            env=_git_environment(),
            check=False,
        )
        return result.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def credential_path_reason(raw_path: str, cwd: str) -> tuple[str, str] | None:
    """Return a block tuple when raw_path or its realpath targets a credential store."""
    if not raw_path or "\x00" in raw_path:
        return None
    normalized_raw = os.path.normpath(raw_path)
    if PUBLIC_KEY_RE.search(os.path.basename(normalized_raw)):
        return None
    absolute, real = _expand_and_resolve(raw_path, cwd)
    if any(candidate and _is_credential_store_path(candidate) for candidate in (normalized_raw, absolute, real)):
        return RULE_CREDENTIAL_PATH, f"credential-store path ({raw_path})"
    return None


def _basename_secret_reason(candidate: str, raw_path: str) -> tuple[str, str] | None:
    base = os.path.basename(candidate)
    if PUBLIC_KEY_RE.search(base):
        return None
    if STRONG_SECRET_BASENAME_RE.search(base):
        return RULE_FILE_READ, f"secret-bearing filename ({raw_path})"
    if SECRET_EXTENSION_RE.search(base):
        return RULE_FILE_READ, f"secret-bearing file extension ({raw_path})"
    if LOOSE_SECRET_BASENAME_RE.search(base) and not _is_tracked_source_with_loose_secret_name(candidate):
        return RULE_FILE_READ, f"secret-bearing filename ({raw_path})"
    return None


def secret_file_reason(raw_path: str, cwd: str) -> tuple[str, str] | None:
    """Return a block tuple for credential-store paths or secret-bearing filenames."""
    cred_hit = credential_path_reason(raw_path, cwd)
    if cred_hit:
        return cred_hit
    if not raw_path or "\x00" in raw_path or PUBLIC_KEY_RE.search(os.path.basename(os.path.normpath(raw_path))):
        return None
    absolute, real = _expand_and_resolve(raw_path, cwd)
    for candidate in (absolute, real):
        hit = _basename_secret_reason(candidate, raw_path) if candidate else None
        if hit:
            return hit
    return None


def extract_path_candidates(token: str) -> list[str]:
    """Extract path-like candidates from a shell token, including flag=path and @path."""
    if not token or token == "--":
        return []
    candidates: list[str] = []
    if not token.startswith("-"):
        candidates.append(token)
        if token.startswith("@") and len(token) > 1:
            candidates.append(token[1:])
    else:
        attached = ATTACHED_SHORT_PATH_RE.match(token)
        if attached:
            candidates.append(attached.group(1))
    if "=" in token:
        rhs = token.split("=", 1)[1].lstrip("@<")
        if rhs:
            candidates.append(rhs)
    return candidates


def check_inline_code(code: str, cwd: str) -> tuple[str, str] | None:
    """Inspect an inline script/expression string for credential-store or secret file reads."""
    for match in INLINE_CREDENTIAL_PATH_RE.finditer(code):
        candidate = match.group(1).strip("'\"`")
        if candidate and not PUBLIC_KEY_RE.search(os.path.basename(candidate)):
            return RULE_CREDENTIAL_PATH, f"inline command references credential-store path ({candidate})"
    for match in INLINE_FILE_OPEN_RE.finditer(code):
        hit = secret_file_reason(match.group(1), cwd)
        if hit:
            return hit
    return None


def check_tokens(
    tokens: list[str],
    cwd: str,
    checker: PathChecker,
    *,
    skip_prose_flags: bool = False,
) -> tuple[str, str] | None:
    """Check every extracted path candidate across tokens with the given classifier."""
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if skip_prose_flags and token in PROSE_VALUE_FLAGS:
            index += 2
            continue
        if not (skip_prose_flags and any(token.startswith(f"{flag}=") for flag in PROSE_VALUE_FLAGS)):
            hit = next(
                (result for candidate in extract_path_candidates(token) for result in (checker(candidate, cwd),) if result),
                None,
            )
            if hit:
                return hit
        index += 1
    return None
