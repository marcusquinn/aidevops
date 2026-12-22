# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Static, read-only pre-install analyzers for Python and Rust build hooks."""

from __future__ import annotations

import ast
import re
from pathlib import Path

from _preinstall_analyzers import CheckState, read_capped_text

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

PYTHON_INSTALL_CMD_CLASSES = frozenset({
    "install",
    "develop",
    "build_py",
    "egg_info",
    "sdist",
    "bdist_wheel",
})


def _ast_call_name(node: ast.expr) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        parent = _ast_call_name(node.value)
        return f"{parent}.{node.attr}" if parent else node.attr
    return ""


def _class_overrides_install_cmd(node: ast.ClassDef) -> bool:
    return any(
        _ast_call_name(base).split(".")[-1] in PYTHON_INSTALL_CMD_CLASSES
        for base in node.bases
    )


def _collect_setup_signals(tree: ast.AST) -> tuple[list[str], bool]:
    dangerous_calls: list[str] = []
    has_cmdclass = False
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            name = _ast_call_name(node.func)
            if name in PYTHON_DANGEROUS_CALLS:
                dangerous_calls.append(name)
            if any(kw.arg == "cmdclass" for kw in node.keywords):
                has_cmdclass = True
        elif isinstance(node, ast.ClassDef) and _class_overrides_install_cmd(node):
            has_cmdclass = True
    return dangerous_calls, has_cmdclass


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
    dangerous_calls, has_cmdclass = _collect_setup_signals(tree)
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


def _report_backend_paths(
    backend: str,
    backend_paths: list[str],
    rel_path: str,
    state: CheckState,
) -> None:
    suspicious = [p for p in backend_paths if p.startswith("/") or ".." in Path(p).parts]
    if suspicious:
        state.add_finding(
            "python_pyproject_backend_path_escape",
            "high",
            "pyproject.toml [build-system] backend-path escapes the package root",
            rel_path,
            ", ".join(suspicious),
        )
        return
    state.add_finding(
        "python_pyproject_custom_backend_path",
        "medium",
        "pyproject.toml [build-system] loads a local in-tree build backend via backend-path",
        rel_path,
        f"build-backend={backend or 'unspecified'} backend-path={backend_paths}",
    )


def check_pyproject_toml(path: Path, rel_path: str, max_bytes: int, state: CheckState) -> None:
    text = read_capped_text(path, rel_path, max_bytes, state)
    if text is None:
        return
    state.add_coverage("python_pyproject_toml")
    backend, backend_paths = _extract_pyproject_build_system(text)
    if backend_paths:
        _report_backend_paths(backend, backend_paths, rel_path, state)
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
        return
    state.add_finding(
        "rust_build_rs_present",
        "medium",
        "Rust build.rs runs arbitrary build-time Rust code during cargo build",
        rel_path,
    )
