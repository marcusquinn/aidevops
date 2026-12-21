# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Static, read-only pre-install analyzers for npm, Python, Rust, and shell scripts."""

from __future__ import annotations

import ast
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

STANDARD_PYTHON_BUILD_BACKENDS = frozenset({
    "setuptools.build_meta",
    "setuptools.build_meta:__legacy__",
    "hatchling.build",
    "flit_core.buildapi",
    "poetry.core.masonry.api",
    "pdm.backend",
    "maturin",
    "scikit_build_core.build",
    "mesonpy",
    "whey",
    "uv_build",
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

RUST_DANGEROUS_RE = re.compile(
    r"(?:"
    r"Command::new\s*\(\s*\"(?:sh|bash|zsh|cmd|powershell|pwsh|curl|wget|python3?|perl|ruby|node)\""
    r"|\b(?:reqwest|ureq|surf|isahc|TcpStream::connect)\b"
    r"|(?:\.ssh|\.aws|\.config/aidevops|/etc/shadow)"
    r")"
)

PYTHON_DANGEROUS_CALLS = frozenset({
    "os.system",
    "os.popen",
    "os.execv",
    "os.execve",
    "os.execvp",
    "os.spawnv",
    "subprocess.run",
    "subprocess.Popen",
    "subprocess.call",
    "subprocess.check_call",
    "subprocess.check_output",
    "urllib.request.urlopen",
    "requests.get",
    "requests.post",
    "socket.create_connection",
    "eval",
    "exec",
    "compile",
    "__import__",
})

PYTHON_INSTALL_CMD_CLASSES = frozenset({"install", "develop", "build_py", "egg_info", "sdist", "bdist_wheel"})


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
        if hook_name not in NPM_LIFECYCLE_HOOKS or not isinstance(command, str):
            continue
        trimmed = command.strip()
        if not trimmed:
            continue
        if DOWNLOAD_EXEC_RE.search(trimmed) or ENCODED_EXEC_RE.search(trimmed) or NPM_DANGEROUS_HOOK_RE.search(trimmed):
            state.add_finding(
                "npm_lifecycle_dangerous_hook",
                "high",
                f"npm lifecycle script '{hook_name}' executes risky shell/network/inline code at install time",
                rel_path,
                f"{hook_name}={trimmed}",
            )
        else:
            state.add_finding(
                "npm_lifecycle_hook",
                "medium",
                f"npm lifecycle script '{hook_name}' runs automatically at install time",
                rel_path,
                f"{hook_name}={trimmed}",
            )


def _ast_call_name(node: ast.expr) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        parent = _ast_call_name(node.value)
        return f"{parent}.{node.attr}" if parent else node.attr
    return ""


def check_setup_py(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    try:
        tree = ast.parse(text, filename=rel_path)
    except SyntaxError as exc:
        state.skipped.append(f"setup_py_parse_error:{rel_path}:{exc.msg}")
        return
    state.add_coverage("python_setup_py")
    dangerous_calls: list[str] = []
    has_cmdclass = False
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            name = _ast_call_name(node.func)
            if name in PYTHON_DANGEROUS_CALLS:
                dangerous_calls.append(name)
            for kw in node.keywords:
                if kw.arg == "cmdclass":
                    has_cmdclass = True
        elif isinstance(node, ast.ClassDef):
            for base in node.bases:
                base_name = _ast_call_name(base).split(".")[-1]
                if base_name in PYTHON_INSTALL_CMD_CLASSES:
                    has_cmdclass = True
    if dangerous_calls:
        unique_calls = ", ".join(sorted(set(dangerous_calls)))
        state.add_finding(
            "python_setup_py_exec_hook",
            "high",
            f"setup.py invokes process/network/dynamic execution ({unique_calls}) during package install",
            rel_path,
            unique_calls,
        )
    elif has_cmdclass:
        state.add_finding(
            "python_setup_py_cmdclass",
            "medium",
            "setup.py defines custom install/build command hooks (cmdclass)",
            rel_path,
        )


def _extract_pyproject_build_system(text: str) -> tuple[str, list[str]]:
    in_section = False
    backend = ""
    backend_paths: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            in_section = line == "[build-system]"
            continue
        if not in_section or "=" not in line:
            continue
        key, val = (part.strip() for part in line.split("=", 1))
        if key == "build-backend":
            backend = val.strip().strip("\"'")
        elif key == "backend-path":
            backend_paths = re.findall(r"[\"']([^\"']+)[\"']", val)
    return backend, backend_paths


def check_pyproject_toml(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    state.add_coverage("python_pyproject_toml")
    backend, backend_paths = _extract_pyproject_build_system(text)
    if backend_paths:
        suspicious = [p for p in backend_paths if p.startswith("/") or ".." in Path(p).parts]
        if suspicious:
            state.add_finding(
                "python_pyproject_backend_path_escape",
                "high",
                "pyproject.toml [build-system] backend-path escapes the package root",
                rel_path,
                ", ".join(suspicious),
            )
        else:
            state.add_finding(
                "python_pyproject_custom_backend_path",
                "medium",
                "pyproject.toml [build-system] loads a local in-tree build backend via backend-path",
                rel_path,
                f"build-backend={backend or 'unspecified'} backend-path={backend_paths}",
            )
    if backend and backend not in STANDARD_PYTHON_BUILD_BACKENDS:
        state.add_finding(
            "python_pyproject_custom_backend",
            "medium",
            f"pyproject.toml uses non-standard build-backend '{backend}'",
            rel_path,
            backend,
        )


def check_rust_build_rs(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    state.add_coverage("rust_build_rs")
    match = RUST_DANGEROUS_RE.search(text)
    if match:
        state.add_finding(
            "rust_build_rs_command_or_network",
            "high",
            "Rust build.rs invokes shell/network/sensitive-path operations at compile time",
            rel_path,
            match.group(0),
        )
    else:
        state.add_finding(
            "rust_build_rs_present",
            "medium",
            "Rust build.rs runs arbitrary build-time Rust code during cargo build",
            rel_path,
        )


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
