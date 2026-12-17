# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Scaffolding allowlist for added-only lines in file-split-verify.py."""

import collections
import re

TS_JS_SUFFIXES = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs")

RESIDUE_RES = tuple(
    re.compile(pattern)
    for pattern in (
        r"^$",
        r"^#",
        # Include guards: a complete test or assignment of a guard variable.
        r"^(?:readonly\s+|export\s+|declare\s+-\S+\s+)?[A-Za-z0-9_]*_(?:LOADED|INCLUDED|SOURCED)=[\w\"']*;?$",
        r"^(?:if\s+)?\[\[?(?!.*(?:\$\(|`))[^;&|]*_(?:LOADED|INCLUDED|SOURCED)\b[^;&|]*\]\]?"
        r"(?:\s*&&\s*(?:return|exit)\s+\d+(?:\s+2>\s*/dev/null)?)?(?:;\s*then)?;?$",
        r"^(?:if\s+!?\s*)?(?:source|\.)\s+(?!.*(?:\$\(|`))[^;&|<>]+(?:\s+2>\s*/dev/null)?"
        r"(?:\s*\|\|\s*(?:return|exit)\s+\d+)?(?:;\s*then)?;?$",
        # Directory resolution: `X="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"`.
        r"^(?:readonly\s+|local\s+|export\s+)?[A-Za-z_]\w*=\"?\$\(\s*cd\s+\"?\$\(\s*dirname\s+\"?"
        r"\$\{BASH_SOURCE(?:\[0\])?(?::-[^}]*)?\}\"?\s*\)\"?\s*(?:&>\s*/dev/null\s*)?&&\s*pwd(?:\s+-P)?\s*\)\"?"
        r"(?:\s*\|\|\s*(?:return|exit)\s+\d+)?;?$",
        # Plain *_DIR assignment of a literal/variable-only value.
        r"^(?:readonly\s+|local\s+|export\s+)?[A-Za-z0-9_]*(?:_DIR|_dir)="
        r"(?:\"(?:[^\"`$]|\$\{[A-Za-z_]\w*\}|\$[A-Za-z_]\w*)*\"|[^\s;&|<>`$()\"']*);?$",
        # Directory existence tests.
        r"^(?:if\s+)?\[\[?\s+-[a-z]\s+\"\$\{?\w+_DIR\}?[^\"`$;&|]*\"\s+\]\]?(?:;\s*then)?;?$",
        r"^unset\s+[^;&|<>`$()]+;?$",
        r"^(?:fi|then|else)$",
        r"^(?:return|exit)\s+\d+(?:\s+2>\s*/dev/null\s*\|\|\s*exit\s+\d+)?;?$",
        r"^(?:printf|echo)\b(?!.*\$\()[^;&|<>`]*\b(?:failed to (?:load|source)|cannot (?:load|source))\b"
        r"[^;&|<>`]*>&2;?$",
    )
)

_IDENT = r"[A-Za-z_$][\w$]*"
_SPEC = rf"(?:type\s+)?{_IDENT}(?:\s+as\s+{_IDENT})?"
_SPEC_LIST = rf"(?:\s*{_SPEC}(?:\s*,\s*{_SPEC})*,?\s*)?"
_BRACED_SPECS = rf"\{{{_SPEC_LIST}\}}"
_MODULE_LIT = r"(?:\"[^\"\n]+\"|'[^'\n]+')"

_TS_COMMENT_ONLY_RE = re.compile(
    r"^(?:(?:/\*(?:[^*]|\*(?!/))*\*/\s*)+(?://.*)?|//.*)$"
)

_TS_SINGLE_RES = (
    _TS_COMMENT_ONLY_RE,
    *(
        re.compile(pattern)
        for pattern in (
            r"^$",
            rf"^import\s+{_MODULE_LIT}\s*;?$",
            rf"^import(?:\s+type)?\s+(?:(?:\*\s+as\s+{_IDENT})|(?:{_IDENT}(?:\s*,\s*(?:\*\s+as\s+{_IDENT}|{_BRACED_SPECS}))?)|{_BRACED_SPECS})\s+from\s+{_MODULE_LIT}\s*;?$",
            rf"^export(?:\s+type)?\s+\*(?:\s+as\s+{_IDENT})?\s+from\s+{_MODULE_LIT}\s*;?$",
            rf"^export(?:\s+type)?\s+{_BRACED_SPECS}(?:\s+from\s+{_MODULE_LIT})?\s*;?$",
        )
    ),
)

_TS_BLOCK_COMMENT_OPEN_RE = re.compile(r"^/\*(?!.*\*/)")
_TS_IMPORT_OPEN_RE = re.compile(
    rf"^import(?:\s+type)?(?:\s+{_IDENT}\s*,)?\s*\{{(?:\s*{_SPEC}(?:\s*,\s*{_SPEC})*,?)?(?:\s*//.*)?$"
)
_TS_IMPORT_CLOSE_RE = re.compile(
    rf"^(?:{_SPEC}(?:\s*,\s*{_SPEC})*,?\s*)?\}}\s*from\s+{_MODULE_LIT}\s*;?(?:\s*//.*)?$"
)
_TS_EXPORT_OPEN_RE = re.compile(
    rf"^export(?:\s+type)?\s*\{{(?:\s*{_SPEC}(?:\s*,\s*{_SPEC})*,?)?(?:\s*//.*)?$"
)
_TS_EXPORT_CLOSE_RE = re.compile(
    rf"^(?:{_SPEC}(?:\s*,\s*{_SPEC})*,?\s*)?\}}(?:\s*from\s+{_MODULE_LIT})?\s*;?(?:\s*//.*)?$"
)
_TS_SPEC_LINE_RE = re.compile(
    rf"^(?:{_SPEC}(?:\s*,\s*{_SPEC})*,?)(?:\s*//.*)?$"
)
_TS_EXPORT_DECL_RE = re.compile(
    r"^([ \t]*)(export\s+)(?:(?:async\s+)?function\b|const\s+enum\b|const\b|let\b|var\b|"
    r"abstract\s+class\b|class\b|interface\b|type\b|enum\b|declare\b)"
)


def is_ts_js_path(path):
    """Return True when path is a TypeScript or JavaScript source file."""
    return bool(path) and path.lower().endswith(TS_JS_SUFFIXES)


def is_residue(content, path=None):
    """Return True when an added-only line is split scaffolding."""
    stripped = content.strip()
    if is_ts_js_path(path):
        return any(pattern.search(stripped) for pattern in _TS_SINGLE_RES)
    return any(pattern.search(stripped) for pattern in RESIDUE_RES)


def _scan_comment_block(entries, start):
    """Consume a contiguous added /* ... */ block; return (end_idx, matched)."""
    path = entries[start][0]
    prev_no = entries[start][1]
    idx = start + 1
    while idx < len(entries):
        cur_path, cur_no, cur_content = entries[idx]
        if cur_path != path or cur_no != prev_no + 1:
            return start, False
        if "*/" in cur_content:
            tail = cur_content.split("*/", 1)[1].strip()
            if not tail or _TS_COMMENT_ONLY_RE.search(tail):
                return idx, True
            return start, False
        prev_no = cur_no
        idx += 1
    return start, False


def _scan_spec_block(entries, start, close_re):
    """Consume a contiguous added multi-line import/export brace block."""
    path = entries[start][0]
    prev_no = entries[start][1]
    idx = start + 1
    while idx < len(entries):
        cur_path, cur_no, cur_content = entries[idx]
        if cur_path != path or cur_no != prev_no + 1:
            return start, False
        stripped = cur_content.strip()
        if close_re.search(stripped):
            return idx, True
        if stripped and not stripped.startswith("//") and not _TS_SPEC_LINE_RE.search(stripped):
            return start, False
        prev_no = cur_no
        idx += 1
    return start, False


def ts_block_residue_positions(added_entries):
    """Return {(path, line_no)} for complete added TS/JS comment or import/export blocks."""
    positions = set()
    idx = 0
    while idx < len(added_entries):
        path, _line_no, content = added_entries[idx]
        if not is_ts_js_path(path):
            idx += 1
            continue
        stripped = content.strip()
        end_idx, matched = idx, False
        if _TS_BLOCK_COMMENT_OPEN_RE.search(stripped):
            end_idx, matched = _scan_comment_block(added_entries, idx)
        elif _TS_IMPORT_OPEN_RE.search(stripped):
            end_idx, matched = _scan_spec_block(added_entries, idx, _TS_IMPORT_CLOSE_RE)
        elif _TS_EXPORT_OPEN_RE.search(stripped):
            end_idx, matched = _scan_spec_block(added_entries, idx, _TS_EXPORT_CLOSE_RE)
        if matched:
            for pos_idx in range(idx, end_idx + 1):
                positions.add((added_entries[pos_idx][0], added_entries[pos_idx][1]))
            idx = end_idx + 1
        else:
            idx += 1
    return positions


def pair_ts_export_promotions(removed_only, added_only):
    """Match verbatim moved TS/JS declarations that only gained a leading `export `."""
    removed_by_content = collections.defaultdict(collections.deque)
    for idx, entry in enumerate(removed_only):
        if is_ts_js_path(entry[0]):
            removed_by_content[entry[2]].append(idx)

    consumed_removed = set()
    remaining_added = []
    promoted = 0
    for entry in added_only:
        path, _line_no, content = entry
        match = _TS_EXPORT_DECL_RE.match(content) if is_ts_js_path(path) else None
        if match:
            unexported = match.group(1) + content[match.end(2):]
            bucket = removed_by_content.get(unexported)
            if bucket:
                consumed_removed.add(bucket.popleft())
                promoted += 1
                continue
        remaining_added.append(entry)

    remaining_removed = [
        entry for idx, entry in enumerate(removed_only) if idx not in consumed_removed
    ]
    return remaining_removed, remaining_added, promoted
