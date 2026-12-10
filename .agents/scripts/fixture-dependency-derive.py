#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Derive transitive shell/JS fixture copy sets from literal source/import graphs (GH#41328)."""

import argparse
from collections import deque
import os
import shutil
import sys
from typing import Deque, List, Optional, Sequence, Set, Tuple

from fixture_dependency_scan import (
    JS_IMPORT_RE,
    SHELLCHECK_SOURCE_RE,
    ScanCtx,
    check_resolved,
    extract_source_target,
    iter_shell_lines,
    normalise_rel,
    parse_sc_hint,
    resolve_shell_target,
)


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="fixture-dependency-derive")
    parser.add_argument("cmd", choices=("list", "copy", "check"))
    parser.add_argument("--root", required=True)
    parser.add_argument("--dest")
    parser.add_argument("--extra", action="append", default=[])
    parser.add_argument("--strict-dynamic", action="store_true")
    parser.add_argument("entries", nargs="*")
    ns = parser.parse_args(argv)
    if ns.cmd == "copy" and not ns.dest:
        parser.error("--dest is required for copy")
    if not ns.entries and not ns.extra:
        parser.error("at least one entry file is required")
    return ns


def _append_opt(items: List[str], val: Optional[str]) -> None:
    if val is not None:
        items.append(val)


def scan_shell_file(ctx: ScanCtx) -> Tuple[List[str], List[str]]:
    deps: List[str] = []
    errors: List[str] = []
    pending_sc: Optional[Tuple[str, int]] = None

    for lineno, line, stripped in iter_shell_lines(ctx.file_abs):
        if stripped.startswith("#"):
            if SHELLCHECK_SOURCE_RE.match(line):
                pending_sc = parse_sc_hint(line, lineno)
            continue
        target = extract_source_target(line)
        if target is None:
            continue
        sc_hint = pending_sc[0] if pending_sc and (lineno - pending_sc[1]) <= 4 else None
        pending_sc = None
        dep, err = resolve_shell_target(ctx, lineno, target, sc_hint)
        _append_opt(deps, dep)
        _append_opt(errors, err)
    return deps, errors


def scan_js_file(ctx: ScanCtx) -> Tuple[List[str], List[str]]:
    deps: List[str] = []
    errors: List[str] = []
    with open(ctx.file_abs, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, raw_line in enumerate(fh, 1):
            match = JS_IMPORT_RE.match(raw_line)
            if not match:
                continue
            dep, err = check_resolved(ctx, lineno, "JS import", match.group(1), "relative")
            _append_opt(deps, dep)
            _append_opt(errors, err)
    return deps, errors


def _seed_queue(
    root_abs: str, items: Sequence[str]
) -> Tuple[Deque[str], Set[str], List[str]]:
    queue: Deque[str] = deque()
    seen: Set[str] = set()
    errors: List[str] = []
    for item in items:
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
    return queue, seen, errors


def derive(
    root_abs: str, entries: Sequence[str], extras: Sequence[str], strict_dynamic: bool
) -> Tuple[List[str], List[str]]:
    queue, seen, errors = _seed_queue(root_abs, list(entries) + list(extras))
    while queue:
        current = queue.popleft()
        ctx = ScanCtx(root_abs, current, os.path.join(root_abs, current), strict_dynamic)
        deps, file_errors = scan_js_file(ctx) if current.endswith((".mjs", ".js")) else scan_shell_file(ctx)
        errors.extend(file_errors)
        for dep_rel in deps:
            if dep_rel not in seen:
                seen.add(dep_rel)
                queue.append(dep_rel)
    return sorted(seen), errors


def _copy_files(root_abs: str, dest_abs: str, files: Sequence[str]) -> None:
    os.makedirs(dest_abs, exist_ok=True)
    for rel in files:
        dst = os.path.join(dest_abs, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(os.path.join(root_abs, rel), dst)


def main(argv: Sequence[str]) -> int:
    ns = parse_args(argv)
    root_abs = os.path.abspath(ns.root)
    if not os.path.isdir(root_abs):
        sys.stderr.write(f"[fixture-dependency-derive] ERROR: --root directory not found: {root_abs}\n")
        return 2
    files, errors = derive(root_abs, ns.entries, ns.extra, ns.strict_dynamic)
    if errors:
        sys.stderr.write("\n".join(errors) + "\n")
        return 1
    if ns.cmd == "list":
        sys.stdout.write("\n".join(files) + "\n")
    elif ns.cmd == "check":
        sys.stdout.write(
            f"[fixture-dependency-derive] OK: {len(files)} file(s) resolved from {len(ns.entries)} entry file(s)\n"
        )
    else:
        _copy_files(root_abs, os.path.abspath(ns.dest), files)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
