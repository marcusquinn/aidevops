#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Shell/JS source and import scanners for fixture-dependency-derive (GH#41328)."""

import os
import re
from typing import List, NamedTuple, Optional, Tuple

HEREDOC_START_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
SHELLCHECK_SOURCE_RE = re.compile(r"^\s*#\s*shellcheck\s+source=([^\s#]+)")
SOURCE_STMT_RE = re.compile(
    r"""(?:^\s*|[;&|]\s*|&&\s*|\|\|\s*|\bthen\s+|\belse\s+|\bdo\s+)"""
    r"""(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)*"""
    r"""(?:(source|_source_shared_module_with_retry)\s+|(\.)\s+)"""
    r"""(?:"([^"]+)"|'([^']+)'|([^\s;|&)#]+))"""
)
SIMPLE_VAR_PREFIX_RE = re.compile(
    r"""^(?:\$[A-Za-z_][A-Za-z0-9_]*|\$\(dirname\s+[^)]+\))/(.+)$"""
)
JS_IMPORT_RE = re.compile(
    r"""(?:^\s*(?:import|export)\s+(?:[^'"]+\s+from\s+)?['"](\.\.?/[^'"]+)['"])"""
)

EXTERNAL_PREFIXES = (
    "$HOME/", "${HOME", "~/", "/etc/", "/usr/", "/opt/", "/dev/", "/var/",
    os.sep + "tmp" + os.sep,
    "$CONFIG_DIR/", "${CONFIG_DIR", "$AIDEVOPS_CONFIG_DIR/", "${AIDEVOPS_CONFIG_DIR",
    "$XDG_", "${XDG_", "$TMPDIR/", "${TMPDIR", "$TEST_", "${TEST_",
    "$NVM_DIR/", "${NVM_DIR", "$PYENV_ROOT/", "${PYENV_ROOT",
    "$SDKMAN_DIR/", "${SDKMAN_DIR", "$CARGO_HOME/", "${CARGO_HOME",
)
SOURCE_DOT_EXTS = (".sh", ".bash", ".conf", ".env")


class ScanCtx(NamedTuple):
    root_abs: str
    file_rel: str
    file_abs: str
    strict_dynamic: bool


def normalise_rel(root_abs: str, candidate_abs: str) -> Optional[str]:
    rel = os.path.relpath(candidate_abs, root_abs)
    if rel == ".." or rel.startswith(".." + os.sep):
        return None
    return rel.replace(os.sep, "/")


def is_external_target(raw: str) -> bool:
    return raw == "/dev/null" or any(raw.startswith(p) for p in EXTERNAL_PREFIXES)


def _strip_braced_prefix(raw: str) -> Optional[str]:
    if not raw.startswith("${"):
        return None
    depth = 0
    for idx, ch in enumerate(raw):
        if raw[idx : idx + 2] == "${":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return raw[idx + 2 :] if raw[idx + 1 : idx + 2] == "/" else None
    return None


def _classify_suffix(suffix: Optional[str]) -> Optional[Tuple[str, str]]:
    if suffix is None or any(ch in suffix for ch in ("$", "`", "*", "?")):
        return None
    if suffix.startswith(".agents/scripts/"):
        return suffix[len(".agents/scripts/") :], "root"
    return suffix, "relative"


def extract_literal_suffix(raw: str) -> Tuple[Optional[str], str]:
    if "$" not in raw and "`" not in raw:
        return raw, "literal"
    braced = _classify_suffix(_strip_braced_prefix(raw))
    if braced is not None:
        return braced
    match = SIMPLE_VAR_PREFIX_RE.match(raw)
    simple = _classify_suffix(match.group(1) if match else None)
    return simple if simple is not None else (None, "dynamic")


def resolve_under_root(
    root_abs: str, current_file_abs: str, rel_target: str, mode: str
) -> Tuple[Optional[str], str]:
    root_cand = os.path.normpath(os.path.join(root_abs, rel_target))
    rel_cand = os.path.normpath(os.path.join(os.path.dirname(current_file_abs), rel_target))
    candidates = [root_cand] if mode == "root" else [rel_cand, root_cand]
    for cand in candidates:
        rel = normalise_rel(root_abs, cand)
        if rel is not None and os.path.isfile(cand):
            return rel, cand
    return normalise_rel(root_abs, candidates[0]), candidates[0]


def check_resolved(
    ctx: ScanCtx, lineno: int, label: str, target_rel: str, mode: str
) -> Tuple[Optional[str], Optional[str]]:
    rel, abs_path = resolve_under_root(ctx.root_abs, ctx.file_abs, target_rel, mode)
    if os.path.isfile(abs_path):
        return rel, None
    return None, (
        f"[fixture-dependency-derive] ERROR: missing {label} '{target_rel}' "
        f"referenced by {ctx.file_rel}:{lineno} (resolved: {abs_path})"
    )


def resolve_shell_target(
    ctx: ScanCtx, lineno: int, target: str, sc_hint: Optional[str]
) -> Tuple[Optional[str], Optional[str]]:
    if is_external_target(target):
        return None, None
    suffix, mode = extract_literal_suffix(target)
    if suffix is not None:
        return check_resolved(ctx, lineno, "dependency", suffix, mode)
    if sc_hint is not None and not is_external_target(sc_hint):
        return check_resolved(ctx, lineno, "shellcheck-annotated dependency", sc_hint, "relative")
    err = (
        f"[fixture-dependency-derive] ERROR: unresolved dynamic source '{target}' "
        f"at {ctx.file_rel}:{lineno} — declare it with --extra or a '# shellcheck source=' hint"
    )
    return None, (err if ctx.strict_dynamic else None)


def extract_source_target(line: str) -> Optional[str]:
    match = SOURCE_STMT_RE.search(re.sub(r"\s+#.*$", "", line))
    if not match:
        return None
    target = next(g for g in match.groups()[2:] if g is not None)
    is_jq_dot = match.group(2) == "." and "/" not in target and not target.endswith(SOURCE_DOT_EXTS)
    return None if is_jq_dot else target


def next_heredoc_delim(line: str, stripped: str) -> Optional[str]:
    hd_m = None if stripped.startswith(("echo ", "printf ")) else HEREDOC_START_RE.search(line)
    return hd_m.group(2) if hd_m else None


def parse_sc_hint(line: str, lineno: int) -> Optional[Tuple[str, int]]:
    sc_m = SHELLCHECK_SOURCE_RE.match(line)
    val = sc_m.group(1).strip() if sc_m else "/dev/null"
    return (val, lineno) if val != "/dev/null" else None


def iter_shell_lines(file_abs: str) -> List[Tuple[int, str, str]]:
    rows: List[Tuple[int, str, str]] = []
    heredoc_delim: Optional[str] = None
    with open(file_abs, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, raw_line in enumerate(fh, 1):
            line = raw_line.rstrip("\r\n")
            if heredoc_delim is not None:
                if line.lstrip("\t") == heredoc_delim:
                    heredoc_delim = None
                continue
            stripped = line.lstrip()
            if not stripped:
                continue
            rows.append((lineno, line, stripped))
            if not stripped.startswith("#"):
                heredoc_delim = next_heredoc_delim(line, stripped)
    return rows
