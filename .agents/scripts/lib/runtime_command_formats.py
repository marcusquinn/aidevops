#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Per-runtime slash command format transforms (GH#41894)."""

import os
import re
from typing import Callable, Dict, List, Optional, Tuple

_OPENCODE_TIERS = frozenset(("model: simple", "model: standard", "model: thinking"))
_OPENCODE_STRIP_RE = re.compile(r"^(?:agent|subtask|mode):")
_STRIP_OPENCODE_RUNTIMES = frozenset(("claude-code", "codex", "droid", "amp", "qwen"))
_NOOP_RUNTIMES = frozenset(("kilo", "windsurf", "aider"))


def read_text_lines(src_path: str) -> List[str]:
    """Read lines splitting strictly on LF to match awk/sed line semantics."""
    with open(src_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        raw = handle.read()
    if not raw:
        return []
    return raw[:-1].split("\n") if raw.endswith("\n") else raw.split("\n")


def _encode(text: str) -> bytes:
    return text.encode("utf-8", errors="surrogateescape")


def _join_lines(lines: List[str]) -> str:
    return "".join(f"{line}\n" for line in lines)


def render_opencode_lines(lines: List[str]) -> str:
    """Strip canonical workload tiers from leading frontmatter for OpenCode."""
    out: List[str] = []
    in_fm = False
    for idx, line in enumerate(lines):
        if idx == 0 and line == "---":
            in_fm = True
            out.append(line)
        elif in_fm and line == "---":
            in_fm = False
            out.append(line)
        elif not (in_fm and line in _OPENCODE_TIERS):
            out.append(line)
    return _join_lines(out)


def strip_opencode_fields(lines: List[str]) -> List[str]:
    """Strip agent/subtask/mode keys inside fenced --- blocks (matches sed)."""
    out: List[str] = []
    in_range = False
    for line in lines:
        if not in_range:
            in_range = line == "---"
            out.append(line)
        elif line == "---":
            in_range = False
            out.append(line)
        elif not _OPENCODE_STRIP_RE.match(line):
            out.append(line)
    return out


def strip_all_frontmatter(lines: List[str]) -> List[str]:
    """Remove the leading YAML frontmatter block."""
    out: List[str] = []
    in_fm = False
    for idx, line in enumerate(lines):
        if idx == 0 and line == "---":
            in_fm = True
        elif in_fm and line == "---":
            in_fm = False
        elif not in_fm:
            out.append(line)
    return out


def _insert_after_opening_fm(lines: List[str], header_line: str) -> List[str]:
    if lines and lines[0] == "---":
        return [lines[0], header_line] + lines[1:]
    return list(lines)


def _render_with_field(lines: List[str], prefix: str, default_line: str) -> str:
    cleaned = strip_opencode_fields(lines)
    if not any(line.startswith(prefix) for line in cleaned):
        cleaned = _insert_after_opening_fm(cleaned, default_line)
    return _join_lines(cleaned)


def _extract_fm_description(lines: List[str]) -> str:
    in_fm = False
    for line in lines:
        if line == "---":
            if in_fm:
                break
            in_fm = True
        elif in_fm and line.startswith("description:"):
            return line[len("description:") :].strip()
    return ""


def _render_gemini_toml(lines: List[str]) -> str:
    description = _extract_fm_description(lines)
    body = "\n".join(strip_all_frontmatter(lines)).rstrip("\n")
    delim = "'''" if '"""' in body else '"""'
    parts: List[str] = []
    if '"""' in body and "'''" in body:
        parts.append(
            "# WARNING: body contains both \"\"\" and '''"
            " -- prompt string may need manual fix-up\n"
        )
    if description:
        escaped = description.replace("\\", "\\\\").replace('"', '\\"')
        parts.append(f'description = "{escaped}"\n')
    parts.append(f"prompt = {delim}\n{body}\n{delim}\n")
    return "".join(parts)


def _render_kimi_skill(lines: List[str], name: str) -> str:
    cleaned = strip_opencode_fields(lines)
    if any(line.startswith("name:") for line in cleaned):
        cleaned = [f"name: {name}" if line.startswith("name:") else line for line in cleaned]
    else:
        cleaned = _insert_after_opening_fm(cleaned, f"name: {name}")
    if not any(line.startswith("description:") for line in cleaned):
        cleaned = _insert_after_opening_fm(
            cleaned, f"description: aidevops primary agent routing command: {name}"
        )
    return _join_lines(cleaned)


def _fmt_opencode(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    return os.path.join(cmd_dir, f"{name}.md"), _encode(render_opencode_lines(read_text_lines(src)))


def _fmt_strip_opencode(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    return os.path.join(cmd_dir, f"{name}.md"), _encode(_join_lines(strip_opencode_fields(read_text_lines(src))))


def _fmt_cursor(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    return os.path.join(cmd_dir, f"{name}.md"), _encode(_join_lines(strip_all_frontmatter(read_text_lines(src))))


def _fmt_kiro(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    text = _render_with_field(read_text_lines(src), "inclusion:", "inclusion: manual")
    return os.path.join(cmd_dir, f"{name}.md"), _encode(text)


def _fmt_continue(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    text = _render_with_field(read_text_lines(src), "invokable:", "invokable: true")
    return os.path.join(cmd_dir, f"{name}.prompt"), _encode(text)


def _fmt_gemini(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    return os.path.join(cmd_dir, f"{name}.toml"), _encode(_render_gemini_toml(read_text_lines(src)))


def _fmt_kimi(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    return os.path.join(cmd_dir, name, "SKILL.md"), _encode(_render_kimi_skill(read_text_lines(src), name))


def _fmt_raw(src: str, cmd_dir: str, name: str) -> Tuple[str, bytes]:
    with open(src, "rb") as handle:
        return os.path.join(cmd_dir, f"{name}.md"), handle.read()


_Renderer = Callable[[str, str, str], Tuple[str, bytes]]
_RENDERERS: Dict[str, _Renderer] = {
    "opencode": _fmt_opencode,
    "cursor": _fmt_cursor,
    "kiro": _fmt_kiro,
    "continue": _fmt_continue,
    "gemini-cli": _fmt_gemini,
    "kimi": _fmt_kimi,
}


def render_for_runtime(runtime_id: str, src_path: str, cmd_dir: str, name: str) -> Optional[Tuple[str, bytes]]:
    """Render one command source for runtime_id, returning (dest_path, bytes) or None."""
    if runtime_id in _NOOP_RUNTIMES:
        return None
    if runtime_id in _STRIP_OPENCODE_RUNTIMES:
        return _fmt_strip_opencode(src_path, cmd_dir, name)
    renderer = _RENDERERS.get(runtime_id, _fmt_raw)
    return renderer(src_path, cmd_dir, name)
