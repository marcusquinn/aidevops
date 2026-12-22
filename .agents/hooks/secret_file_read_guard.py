#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Claude Code PreToolUse guard: block secret/private-key file reads."""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess  # nosec B404 - fixed git argv, no shell
import sys

SECRET_BASENAME_RE = re.compile(
    r"^(id_(rsa|dsa|ecdsa|ed25519)|\.env(\..*)?|credentials(\.sh|\.json|\.ya?ml)?|service-account(\.json)?|kubeconfig|config\.json|op-vault-export.*|.*password.*|.*passwd.*|.*secret.*)$",
    re.IGNORECASE,
)
SECRET_EXTENSION_RE = re.compile(r"\.(pem|key|p12|pfx|kdbx|age|asc|gpg)$", re.IGNORECASE)
PUBLIC_KEY_RE = re.compile(r"\.pub$", re.IGNORECASE)
HOST_RUNTIME_CONFIG_RE = re.compile(
    r"(^|[/\\])\.config[/\\]opencode[/\\]opencode\.jsonc?$",
    re.IGNORECASE,
)
HOST_CREDENTIAL_FILE_RE = re.compile(
    r"(^|[/\\])(\.config[/\\]aidevops[/\\]credentials\.sh|\.config[/\\]gh[/\\]hosts\.ya?ml|\.netrc|\.git-credentials)$",
    re.IGNORECASE,
)
SECRET_PATH_RE = re.compile(
    r"(^|[/\\])(\.ssh|\.gnupg|\.aws|\.azure|\.config[/\\]gcloud|\.kube|1password|op-vault|password-store)([/\\]|$)",
    re.IGNORECASE,
)
READ_TOOLS = {
    "Read", "read", "Glob", "glob", "Grep", "grep", "List", "list", "LS", "ls",
    "NotebookRead", "notebook_read",
}
GREP_TOOLS = {"Grep", "grep"}
GLOB_TOOLS = {"Glob", "glob"}
READ_PATH_KEYS = ("filePath", "file_path", "path", "directory", "pattern")
GREP_FILTER_KEYS = ("include", "glob")
PATH_ONLY_KEYS = ("filePath", "file_path", "path", "directory")
# GH#32526: loose name hints (secret/password/passwd) are routine in framework
# source and docs. Tracked code/doc files carrying only these hints are
# readable; strong credential names and every other extension stay blocked.
# GH#37601: the allowlist covers common code languages (managed repos are not
# all shell/JS/Python). Data, config and template formats (json, yaml, toml,
# ini, env, conf, cfg, properties, txt, xml, html) stay excluded. Keep this
# list identical to TRACKED_SOURCE_EXTENSION_RE in quality-hooks-secret-read.mjs.
LOOSE_SECRET_BASENAME_RE = re.compile(r"(secret|password|passwd)", re.IGNORECASE)
STRONG_SECRET_HINT_RE = re.compile(
    r"(^\.env|^id_(rsa|dsa|ecdsa|ed25519)|credential|service-account|kubeconfig|op-vault)",
    re.IGNORECASE,
)
TRACKED_SOURCE_EXTENSION_RE = re.compile(
    r"\.(sh|bash|zsh|mjs|cjs|js|jsx|ts|tsx|mts|cts|py|md|php|rb|go|rs|java|kt|swift|c|h|cc|cpp|hpp|cs|lua|pl|vue|svelte)$",
    re.IGNORECASE,
)
# GH#41860: secretlint's own scanner config/ignore files contain "secret" in
# the tool name, not credentials. Keep identical to quality-hooks-secret-read.mjs.
TRACKED_SCANNER_CONFIG_BASENAME_RE = re.compile(
    r"^\.secretlint(rc(\.(json|ya?ml|c?js|mjs))?|ignore)$",
    re.IGNORECASE,
)
GIT_ENV_OVERRIDES = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_CEILING_DIRECTORIES",
)


def _git_environment() -> dict:
    env = {key: value for key, value in os.environ.items() if key not in GIT_ENV_OVERRIDES}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def is_tracked_source_with_loose_secret_name(path: str) -> bool:
    """True for a regular, single-link, git-tracked code/doc file whose
    basename carries only loose secret hints.

    #aidevops:trust-boundary - tracked status comes from git in the file's own
    repository, never from path text; symlinks and hard links are refused.
    """
    absolute = os.path.abspath(os.path.normpath(path)) if path else ""
    try:
        tracked = bool(absolute) and _has_loose_secret_source_name(absolute) and _git_tracked_regular_file(absolute)
    except (OSError, subprocess.SubprocessError):
        tracked = False
    return tracked


def _has_loose_secret_source_name(absolute: str) -> bool:
    base = os.path.basename(absolute)
    loose_only = bool(LOOSE_SECRET_BASENAME_RE.search(base)) and not STRONG_SECRET_HINT_RE.search(base)
    allowed_name = bool(
        TRACKED_SOURCE_EXTENSION_RE.search(base) or TRACKED_SCANNER_CONFIG_BASENAME_RE.search(base)
    )
    source_outside_stores = allowed_name and not SECRET_PATH_RE.search(absolute)
    return loose_only and source_outside_stores


def _git_tracked_regular_file(absolute: str) -> bool:
    info = os.lstat(absolute)
    directory = os.path.realpath(os.path.dirname(absolute))
    git = shutil.which("git") or ""
    single_regular = stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    eligible = single_regular and bool(git) and not SECRET_PATH_RE.search(directory)
    if eligible:
        result = subprocess.run(  # nosec B603 - fixed git argv, no shell
            [git, "--literal-pathspecs", "-c", "core.fsmonitor=false", "-C", directory, "ls-files", "--error-unmatch", "--",
             os.path.basename(absolute)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            env=_git_environment(),
            check=False,
        )
        eligible = result.returncode == 0
    return eligible


def extract_path(tool_input: dict) -> str:
    """Extract the first path-like argument from a Claude Code read tool payload."""
    return str(next((tool_input[key] for key in READ_PATH_KEYS if tool_input.get(key)), ""))


def _resolve_filter_against_root(root: str, value: str) -> str:
    if not root or value.startswith("~") or os.path.isabs(value):
        return value
    return os.path.join(root, value)


def extract_rooted_targets(
    args: dict, base_keys: tuple[str, ...], filter_keys: tuple[str, ...]
) -> list[str]:
    """Extract path arguments and resolve relative filter arguments against the first root."""
    def _strings(keys: tuple[str, ...]) -> list[str]:
        raw = [args.get(key) for key in keys]
        flat = [item for val in raw for item in (val if isinstance(val, list) else [val])]
        return [item for item in flat if isinstance(item, str) and item.strip()]

    base_paths = _strings(base_keys)
    root = base_paths[0] if base_paths else ""
    return base_paths + [_resolve_filter_against_root(root, val) for val in _strings(filter_keys)]


def extract_paths(tool_name: str, tool_input: dict) -> list[str]:
    """Extract all path-bearing arguments for a read/search tool payload.

    For grep, inspect path/include/glob keys only — never the search regex `pattern`.
    Relative filters are resolved against the search root so tracked source basenames
    are checked at their real repository path without weakening wildcard checks.
    """
    if tool_name in GREP_TOOLS:
        filter_keys: tuple[str, ...] = GREP_FILTER_KEYS
    elif tool_name in GLOB_TOOLS:
        filter_keys = ("pattern",)
    else:
        filter_keys = ()
    return extract_rooted_targets(tool_input, PATH_ONLY_KEYS, filter_keys)


def _single_path_block_reason(normalized: str) -> str:
    base = os.path.basename(normalized)
    if not normalized or PUBLIC_KEY_RE.search(base):
        return ""
    rules = (
        (
            "secret-bearing basename",
            lambda: SECRET_BASENAME_RE.search(base) and not is_tracked_source_with_loose_secret_name(normalized),
        ),
        ("secret-bearing file extension", lambda: SECRET_EXTENSION_RE.search(base)),
        ("host runtime config path", lambda: HOST_RUNTIME_CONFIG_RE.search(normalized)),
        (
            "credential-store path",
            lambda: SECRET_PATH_RE.search(normalized) or HOST_CREDENTIAL_FILE_RE.search(normalized),
        ),
    )
    return next((reason for reason, matches in rules if matches()), "")


def secret_read_block_reason(path: str) -> str:
    """Return a deny reason for high-risk secret paths, or empty string."""
    if not isinstance(path, str) or not path:
        return ""
    raw_expanded = os.path.expanduser(path)
    expanded = os.path.normpath(raw_expanded)
    reason = _single_path_block_reason(expanded)
    if reason:
        return reason
    try:
        real_target = os.path.normpath(os.path.realpath(raw_expanded))
        if real_target != os.path.abspath(expanded):
            return _single_path_block_reason(real_target)
    except OSError:
        return ""
    return ""


def deny(path: str, reason: str) -> dict:
    """Build a Claude Code PreToolUse deny response."""
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": (
                "BLOCKED by secret_file_read_guard.py (aidevops)\n\n"
                f"Reason: {reason}\n\n"
                f"Path: {path}\n\n"
                "Secret/private-key files must not be read into model context. "
                "Use a synthetic fixture or ask the user to inspect the file locally. "
                "Public key files ending .pub are allowed."
            ),
        }
    }


def main() -> None:
    """Read Claude hook payload from stdin and deny unsafe file reads."""
    try:
        data = json.load(sys.stdin)
    except json.JSONDecodeError:
        return

    tool_name = data.get("tool_name", "")
    if tool_name not in READ_TOOLS:
        return

    tool_input = data.get("tool_input") or {}
    for path in extract_paths(tool_name, tool_input):
        reason = secret_read_block_reason(path)
        if reason:
            print(json.dumps(deny(path, reason)))
            return


if __name__ == "__main__":
    main()
