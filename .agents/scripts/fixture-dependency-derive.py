#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Derive transitive shell/JS fixture copy sets from literal source/import graphs (GH#41328)."""

from collections import deque
import os
import re
import shutil
import sys
from typing import Dict, List, Optional, Sequence, Set, Tuple

HEREDOC_START_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
SHELLCHECK_SOURCE_RE = re.compile(r"^\s*#\s*shellcheck\s+source=([^\s#]+)")
SOURCE_STMT_RE = re.compile(
    r"""(?:^\s*|[;&|]\s*|&&\s*|\|\|\s*|\bthen\s+|\belse\s+|\bdo\s+)"""
    r"""(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)*"""
    r"""(?:(source|_source_shared_module_with_retry)\s+|(\.)\s+)"""
    r"""(?:"([^"]+)"|'([^']+)'|([^\s;|&)#]+))"""
)
JS_IMPORT_RE = re.compile(
    r"""(?:^\s*(?:import|export)\s+(?:[^'"]+\s+from\s+)?['"](\.\.?/[^'"]+)['"])"""
)

EXTERNAL_PREFIXES = (
    "$HOME/",
    "${HOME",
    "~/",
    "/etc/",
    "/usr/",
    "/opt/",
    "/dev/",
    "/var/",
    "/tmp/",
    "$CONFIG_DIR/",
    "${CONFIG_DIR",
    "$AIDEVOPS_CONFIG_DIR/",
    "${AIDEVOPS_CONFIG_DIR",
    "$XDG_",
    "${XDG_",
    "$TMPDIR/",
    "${TMPDIR",
    "$TEST_",
    "${TEST_",
    "$NVM_DIR/",
    "${NVM_DIR",
    "$PYENV_ROOT/",
    "${PYENV_ROOT",
    "$SDKMAN_DIR/",
    "${SDKMAN_DIR",
    "$CARGO_HOME/",
    "${CARGO_HOME",
)


def _usage_error(msg: str) -> None:
    sys.stderr.write(f"[fixture-dependency-derive] ERROR: {msg}\n")
    sys.exit(2)


def _consume_value(argv: Sequence[str], idx: int, flag: str) -> Tuple[str, int]:
    nxt = idx + 1
    if nxt >= len(argv):
        _usage_error(f"missing value for {flag}")
    return argv[nxt], nxt + 1


def parse_args(
    argv: Sequence[str],
) -> Tuple[str, str, Optional[str], List[str], List[str], bool]:
    if not argv:
        _usage_error("command is required (list|copy|check)")
    cmd = argv[0]
    if cmd not in ("list", "copy", "check"):
        _usage_error(f"unknown command '{cmd}'")
    opts: Dict[str, Optional[str]] = {"root": None, "dest": None}
    extras: List[str] = []
    entries: List[str] = []
    strict_dynamic = False
    i = 1
    while i < len(argv):
        arg = argv[i]
        if arg in ("--root", "--dest"):
            val, i = _consume_value(argv, i, arg)
            opts[arg[2:]] = val
        elif arg == "--extra":
            val, i = _consume_value(argv, i, arg)
            extras.append(val)
        elif arg == "--strict-dynamic":
            strict_dynamic = True
            i += 1
        elif arg == "--":
            entries.extend(argv[i + 1 :])
            break
        elif arg.startswith("-"):
            _usage_error(f"unknown option '{arg}'")
        else:
            entries.append(arg)
            i += 1
    root = opts["root"]
    dest = opts["dest"]
    if not root:
        _usage_error("--root is required")
    if cmd == "copy" and not dest:
        _usage_error("--dest is required for copy")
    if not entries and not extras:
        _usage_error("at least one entry file is required")
    assert root is not None
    return cmd, os.path.abspath(root), (os.path.abspath(dest) if dest else None), entries, extras, strict_dynamic


def normalise_rel(root_abs: str, candidate_abs: str) -> Optional[str]:
    rel = os.path.relpath(candidate_abs, root_abs)
    if rel == ".." or rel.startswith(".." + os.sep):
        return None
    return rel.replace(os.sep, "/")


def is_external_target(raw: str) -> bool:
    if raw == "/dev/null" or any(raw.startswith(p) for p in EXTERNAL_PREFIXES):
        return True
    return False


def _strip_braced_prefix(raw: str) -> Optional[str]:
    if not raw.startswith("${"):
        return None
    depth = 0
    i = 0
    while i < len(raw):
        if raw[i : i + 2] == "${":
            depth += 1
            i += 2
            continue
        if raw[i] == "}":
            depth -= 1
            if depth == 0:
                if i + 1 < len(raw) and raw[i + 1] == "/":
                    return raw[i + 2 :]
                return None
        i += 1
    return None


def _classify_suffix(suffix: str) -> Optional[Tuple[str, str]]:
    if any(ch in suffix for ch in ("$", "`", "*", "?")):
        return None
    if suffix.startswith(".agents/scripts/"):
        return suffix[len(".agents/scripts/") :], "root"
    return suffix, "relative"


def extract_literal_suffix(raw: str) -> Tuple[Optional[str], str]:
    if "$" not in raw and "`" not in raw:
        return raw, "literal"
    braced = _strip_braced_prefix(raw)
    if braced is not None:
        classified = _classify_suffix(braced)
        if classified is not None:
            return classified
    match = re.match(
        r"""^(?:\$[A-Za-z_][A-Za-z0-9_]*|\$\(dirname\s+[^)]+\))/(.+)$""",
        raw,
    )
    if match:
        classified = _classify_suffix(match.group(1))
        if classified is not None:
            return classified
    return None, "dynamic"


def resolve_under_root(
    root_abs: str, current_file_abs: str, rel_target: str, mode: str
) -> Tuple[Optional[str], str]:
    current_dir = os.path.dirname(current_file_abs)
    candidates: List[str] = []
    if mode == "root":
        candidates.append(os.path.normpath(os.path.join(root_abs, rel_target)))
    else:
        candidates.append(os.path.normpath(os.path.join(current_dir, rel_target)))
        root_cand = os.path.normpath(os.path.join(root_abs, rel_target))
        if root_cand not in candidates:
            candidates.append(root_cand)
    for cand in candidates:
        rel = normalise_rel(root_abs, cand)
        if rel is not None and os.path.isfile(cand):
            return rel, cand
    primary = candidates[0]
    return normalise_rel(root_abs, primary), primary


def _resolve_shell_target(
    root_abs: str,
    file_rel: str,
    file_abs: str,
    lineno: int,
    target: str,
    sc_hint: Optional[str],
    strict_dynamic: bool,
) -> Tuple[Optional[str], Optional[str]]:
    if is_external_target(target):
        return None, None
    suffix, mode = extract_literal_suffix(target)
    if suffix is not None:
        rel, abs_path = resolve_under_root(root_abs, file_abs, suffix, mode)
        if rel is not None and os.path.isfile(abs_path):
            return rel, None
        if rel is None and os.path.isfile(abs_path):
            return None, None
        return None, (
            f"[fixture-dependency-derive] ERROR: missing dependency '{suffix}' "
            f"referenced by {file_rel}:{lineno} (resolved: {abs_path})"
        )
    if sc_hint is not None and not is_external_target(sc_hint):
        rel, abs_path = resolve_under_root(root_abs, file_abs, sc_hint, "relative")
        if rel is not None and os.path.isfile(abs_path):
            return rel, None
        if rel is None and os.path.isfile(abs_path):
            return None, None
        return None, (
            f"[fixture-dependency-derive] ERROR: missing shellcheck-annotated dependency "
            f"'{sc_hint}' referenced by {file_rel}:{lineno} (resolved: {abs_path})"
        )
    if strict_dynamic:
        return None, (
            f"[fixture-dependency-derive] ERROR: unresolved dynamic source '{target}' "
            f"at {file_rel}:{lineno} — declare it with --extra or a '# shellcheck source=' hint"
        )
    return None, None


def scan_shell_file(
    root_abs: str, file_rel: str, strict_dynamic: bool
) -> Tuple[List[str], List[str]]:
    file_abs = os.path.join(root_abs, file_rel)
    deps: List[str] = []
    errors: List[str] = []
    heredoc_delim: Optional[str] = None
    pending_sc: Optional[Tuple[str, int]] = None

    with open(file_abs, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, raw_line in enumerate(fh, 1):
            line = raw_line.rstrip("\r\n")
            if heredoc_delim is not None:
                if line.lstrip("\t") == heredoc_delim or line == heredoc_delim:
                    heredoc_delim = None
                continue
            stripped = line.lstrip()
            if not stripped:
                continue
            if stripped.startswith("#"):
                sc_m = SHELLCHECK_SOURCE_RE.match(line)
                if sc_m:
                    sc_val = sc_m.group(1).strip()
                    pending_sc = (sc_val, lineno) if sc_val != "/dev/null" else None
                continue

            hd_m = HEREDOC_START_RE.search(line)
            code_part = re.sub(r"\s+#.*$", "", line)
            match = SOURCE_STMT_RE.search(code_part)
            if match:
                dot_cmd = match.group(2)
                target = next(g for g in match.groups()[2:] if g is not None)
                if not (
                    dot_cmd == "."
                    and "/" not in target
                    and not target.endswith((".sh", ".bash", ".conf", ".env"))
                ):
                    sc_hint = pending_sc[0] if pending_sc and (lineno - pending_sc[1]) <= 4 else None
                    pending_sc = None
                    dep, err = _resolve_shell_target(
                        root_abs, file_rel, file_abs, lineno, target, sc_hint, strict_dynamic
                    )
                    if dep is not None:
                        deps.append(dep)
                    if err is not None:
                        errors.append(err)
            elif pending_sc is not None and (lineno - pending_sc[1]) > 4:
                pending_sc = None

            if hd_m and not stripped.startswith(("echo ", "printf ")):
                heredoc_delim = hd_m.group(2)
    return deps, errors


def scan_js_file(root_abs: str, file_rel: str) -> Tuple[List[str], List[str]]:
    file_abs = os.path.join(root_abs, file_rel)
    deps: List[str] = []
    errors: List[str] = []
    with open(file_abs, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, raw_line in enumerate(fh, 1):
            match = JS_IMPORT_RE.match(raw_line)
            if not match:
                continue
            target = match.group(1)
            rel, abs_path = resolve_under_root(root_abs, file_abs, target, "relative")
            if rel is not None and os.path.isfile(abs_path):
                deps.append(rel)
            else:
                errors.append(
                    f"[fixture-dependency-derive] ERROR: missing JS import '{target}' "
                    f"referenced by {file_rel}:{lineno} (resolved: {abs_path})"
                )
    return deps, errors


def derive(
    root_abs: str, entries: Sequence[str], extras: Sequence[str], strict_dynamic: bool
) -> Tuple[List[str], List[str]]:
    queue: deque = deque()
    seen: Set[str] = set()
    errors: List[str] = []

    for item in list(entries) + list(extras):
        item_abs = item if os.path.isabs(item) else os.path.normpath(os.path.join(root_abs, item))
        rel = normalise_rel(root_abs, item_abs)
        if rel is None or not os.path.isfile(item_abs):
            errors.append(
                f"[fixture-dependency-derive] ERROR: entry file not found under --root: '{item}' "
                f"(expected: {item_abs})"
            )
            continue
        if rel not in seen:
            seen.add(rel)
            queue.append(rel)

    while queue:
        current = queue.popleft()
        if current.endswith((".mjs", ".js")):
            deps, file_errors = scan_js_file(root_abs, current)
        else:
            deps, file_errors = scan_shell_file(root_abs, current, strict_dynamic)
        errors.extend(file_errors)
        for dep_rel in deps:
            if dep_rel not in seen:
                seen.add(dep_rel)
                queue.append(dep_rel)
    return sorted(seen), errors


def main(argv: Sequence[str]) -> int:
    cmd, root_abs, dest_abs, entries, extras, strict_dynamic = parse_args(argv)
    if not os.path.isdir(root_abs):
        _usage_error(f"--root directory not found: {root_abs}")
    files, errors = derive(root_abs, entries, extras, strict_dynamic)
    if errors:
        for err in errors:
            sys.stderr.write(err + "\n")
        return 1
    if cmd == "list":
        for rel in files:
            sys.stdout.write(rel + "\n")
        return 0
    if cmd == "check":
        sys.stdout.write(
            f"[fixture-dependency-derive] OK: {len(files)} file(s) resolved from {len(entries)} entry file(s)\n"
        )
        return 0
    assert dest_abs is not None
    os.makedirs(dest_abs, exist_ok=True)
    for rel in files:
        src = os.path.join(root_abs, rel)
        dst = os.path.join(dest_abs, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
