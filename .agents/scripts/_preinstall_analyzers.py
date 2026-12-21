# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Static, read-only pre-install analyzers for npm manifests and shell scripts."""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

DEFAULT_MAX_FILE_BYTES = 512 * 1024
DEFAULT_MAX_FILES = 2000

SKIP_DIR_NAMES = frozenset({
    ".git",
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    "target",
    ".tox",
    ".mypy_cache",
    ".ruff_cache",
})

NPM_LIFECYCLE_HOOKS = frozenset({
    "preinstall",
    "install",
    "postinstall",
    "prepare",
    "prepublish",
    "prepublishOnly",
    "preuninstall",
    "postuninstall",
})

SHELL_EXTENSIONS = frozenset({".sh", ".bash", ".zsh", ".ksh"})
SCRIPT_FILENAMES = frozenset({"Makefile", "GNUmakefile", "Dockerfile", "install", "bootstrap"})

DOWNLOAD_EXEC_RE = re.compile(
    r"(?:"
    r"\b(?:curl|wget|fetch)\b[^\n|;&]{0,240}\|\s*(?:sudo\s+)?(?:env\s+)?(?:sh|bash|zsh|dash|ksh|python3?|node|perl|ruby)\b"
    r"|\b(?:sh|bash|zsh)\s+<\(\s*(?:curl|wget)\b"
    r"|\b(?:eval|sh\s+-c|bash\s+-c)\b[^\n]{0,80}\$\(\s*(?:curl|wget)\b"
    r")",
    re.IGNORECASE,
)

ENCODED_EXEC_RE = re.compile(
    r"\bbase64\b[^\n|;&]{0,80}(?:-d|--decode|-D)[^\n|;&]{0,80}\|\s*(?:sudo\s+)?(?:sh|bash|zsh|python3?|node|eval)\b",
    re.IGNORECASE,
)

NPM_DANGEROUS_HOOK_RE = re.compile(
    r"(?:"
    r"\b(?:curl|wget)\b"
    r"|\b(?:node|python3?|perl|ruby)\s+-[ec]\b"
    r"|\b(?:powershell|pwsh|cmd(?:\.exe)?)\b"
    r"|\bbase64\b[^\n]{0,60}(?:-d|--decode)"
    r"|\beval\b"
    r"|(?:\.ssh|\.aws|\.config/aidevops|/etc/shadow)"
    r")",
    re.IGNORECASE,
)

CREDENTIAL_PATH_RE = re.compile(
    r"(?:~/\.ssh/id_|~/\.aws/credentials|~/\.config/aidevops/credentials\.sh|/etc/shadow|\$HOME/\.ssh/id_)"
)
EXFIL_CMD_RE = re.compile(
    r"\b(?:curl\s+[^\n]*(?:-d|--data|-F|--form|-T|--upload-file)|wget\s+[^\n]*--post|nc\s|ncat\s|scp\s)",
    re.IGNORECASE,
)


@dataclass
class CheckState:
    """Accumulated static inspection findings, coverage, skipped checks, and suppressions."""

    findings: list[dict[str, str]] = field(default_factory=list)
    coverage: list[str] = field(default_factory=list)
    skipped: list[str] = field(default_factory=list)
    suppressed: list[dict[str, str]] = field(default_factory=list)

    def add_finding(
        self,
        finding_id: str,
        severity: str,
        message: str,
        rel_path: str = "",
        evidence: str = "",
    ) -> None:
        entry: dict[str, str] = {"id": finding_id, "severity": severity, "message": message}
        if rel_path:
            entry["file"] = rel_path
        if evidence:
            entry["evidence"] = evidence[:240]
        self.findings.append(entry)

    def add_coverage(self, name: str) -> None:
        if name not in self.coverage:
            self.coverage.append(name)


def read_capped_text(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> str | None:
    try:
        size = path.stat().st_size
    except OSError as exc:
        state.skipped.append(f"stat_failed:{rel_path}:{exc.strerror or exc}")
        return None
    if size > max_bytes:
        state.skipped.append(f"file_byte_cap_exceeded:{rel_path}:{size}>{max_bytes}")
        return None
    try:
        raw = path.read_bytes()
    except OSError as exc:
        state.skipped.append(f"read_failed:{rel_path}:{exc.strerror or exc}")
        return None
    return raw.decode("utf-8", errors="replace")


def _is_dangerous_npm_command(command: str) -> bool:
    return bool(
        DOWNLOAD_EXEC_RE.search(command)
        or ENCODED_EXEC_RE.search(command)
        or NPM_DANGEROUS_HOOK_RE.search(command)
    )


def _record_npm_hook(hook_name: str, command: str, rel_path: str, state: CheckState) -> None:
    if _is_dangerous_npm_command(command):
        state.add_finding(
            "npm_lifecycle_dangerous_hook",
            "high",
            f"npm lifecycle script '{hook_name}' executes risky shell/network/inline code at install time",
            rel_path,
            f"{hook_name}={command}",
        )
        return
    state.add_finding(
        "npm_lifecycle_hook",
        "medium",
        f"npm lifecycle script '{hook_name}' runs automatically at install time",
        rel_path,
        f"{hook_name}={command}",
    )


def check_package_json(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    try:
        parsed: Any = json.loads(text)
    except json.JSONDecodeError as exc:
        state.skipped.append(f"package_json_parse_error:{rel_path}:{exc.msg}")
        return
    if not isinstance(parsed, dict):
        state.skipped.append(f"package_json_not_object:{rel_path}")
        return
    state.add_coverage("npm_package_json")
    scripts = parsed.get("scripts")
    if not isinstance(scripts, dict):
        return
    for hook_name, command in scripts.items():
        if hook_name in NPM_LIFECYCLE_HOOKS and isinstance(command, str) and command.strip():
            _record_npm_hook(hook_name, command.strip(), rel_path, state)


def check_shell_or_script(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    state.add_coverage("shell_scripts")
    dl_match = DOWNLOAD_EXEC_RE.search(text)
    if dl_match:
        state.add_finding(
            "shell_download_and_execute",
            "high",
            "Script downloads remote content and pipes/executes it directly",
            rel_path,
            dl_match.group(0),
        )
    enc_match = ENCODED_EXEC_RE.search(text)
    if enc_match:
        state.add_finding(
            "shell_encoded_exec",
            "high",
            "Script decodes base64 payload directly into a shell/interpreter",
            rel_path,
            enc_match.group(0),
        )
    cred_match = CREDENTIAL_PATH_RE.search(text)
    if cred_match and EXFIL_CMD_RE.search(text):
        state.add_finding(
            "script_credential_exfiltration",
            "high",
            "Script references sensitive credential path alongside outbound transfer command",
            rel_path,
            cred_match.group(0),
        )


def is_script_candidate(path: Path) -> bool:
    if path.suffix.lower() in SHELL_EXTENSIONS or path.name in SCRIPT_FILENAMES:
        return True
    try:
        with path.open("rb") as handle:
            head = handle.read(64)
    except OSError:
        return False
    return head.startswith(b"#!") and any(tok in head for tok in (b"sh", b"bash", b"zsh"))
