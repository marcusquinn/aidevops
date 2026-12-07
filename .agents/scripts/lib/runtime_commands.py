#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Single-process command deployment and OpenCode parity check (GH#41894).

Replaces the per-file awk/sed/mktemp/cmp subprocess loops in
generate-runtime-config-commands.sh and generate-runtime-config.sh with one
Python pass per runtime while keeping byte-for-byte identical output and
bare-alias ownership semantics.
"""

from datetime import datetime
import glob
import hashlib
import os
import re
import shutil
import sys
import tempfile
from typing import Dict, List, Optional, Set, Tuple

_CMD_PREFIX = "aidevops-"
_OPENCODE_TIERS = frozenset(("model: simple", "model: standard", "model: thinking"))
_OPENCODE_STRIP_RE = re.compile(r"^(?:agent|subtask|mode):")
_BARE_ALIAS_RUNTIMES = frozenset(("opencode", "claude-code"))
_STRIP_OPENCODE_RUNTIMES = frozenset(("claude-code", "codex", "droid", "amp", "qwen"))
_NOOP_RUNTIMES = frozenset(("kilo", "windsurf", "aider"))


def _read_text_lines(src_path: str) -> List[str]:
    with open(src_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        raw = handle.read()
    if not raw:
        return []
    if raw.endswith("\n"):
        return raw[:-1].split("\n")
    return raw.split("\n")


def _render_opencode(lines: List[str]) -> str:
    out: List[str] = []
    in_fm = False
    for idx, line in enumerate(lines):
        if idx == 0 and line == "---":
            in_fm = True
            out.append(line)
            continue
        if in_fm and line == "---":
            in_fm = False
            out.append(line)
            continue
        if in_fm and line in _OPENCODE_TIERS:
            continue
        out.append(line)
    return "".join(f"{line}\n" for line in out)


def _strip_opencode_fields(lines: List[str]) -> List[str]:
    out: List[str] = []
    in_range = False
    for line in lines:
        if not in_range:
            if line == "---":
                in_range = True
            out.append(line)
        elif line == "---":
            in_range = False
            out.append(line)
        elif not _OPENCODE_STRIP_RE.match(line):
            out.append(line)
    return out


def _strip_all_frontmatter(lines: List[str]) -> List[str]:
    out: List[str] = []
    in_fm = False
    for idx, line in enumerate(lines):
        if idx == 0 and line == "---":
            in_fm = True
            continue
        if in_fm and line == "---":
            in_fm = False
            continue
        if in_fm:
            continue
        out.append(line)
    return out


def _insert_after_opening_fm(lines: List[str], header_line: str) -> List[str]:
    if lines and lines[0] == "---":
        return [lines[0], header_line] + lines[1:]
    return list(lines)


def _render_frontmatter_field(lines: List[str], prefix: str, default_line: str) -> str:
    cleaned = _strip_opencode_fields(lines)
    if not any(line.startswith(prefix) for line in cleaned):
        cleaned = _insert_after_opening_fm(cleaned, default_line)
    return "".join(f"{line}\n" for line in cleaned)


def _extract_fm_description(lines: List[str]) -> str:
    in_fm = False
    for line in lines:
        if line == "---":
            if in_fm:
                break
            in_fm = True
            continue
        if in_fm and line.startswith("description:"):
            return line[len("description:") :].strip()
    return ""


def _render_gemini_toml(lines: List[str]) -> str:
    description = _extract_fm_description(lines)
    body_lines = _strip_all_frontmatter(lines)
    body = "\n".join(body_lines).rstrip("\n")
    delim = '"""'
    warning_line = ""
    if '"""' in body:
        delim = "'''"
        if "'''" in body:
            warning_line = (
                "# WARNING: body contains both \"\"\" and '''"
                " -- prompt string may need manual fix-up"
            )
    parts: List[str] = []
    if warning_line:
        parts.append(f"{warning_line}\n")
    if description:
        escaped = description.replace("\\", "\\\\").replace('"', '\\"')
        parts.append(f'description = "{escaped}"\n')
    parts.append(f"prompt = {delim}\n{body}\n{delim}\n")
    return "".join(parts)


def _render_kimi_skill(lines: List[str], name: str) -> str:
    cleaned = _strip_opencode_fields(lines)
    if any(line.startswith("name:") for line in cleaned):
        cleaned = [f"name: {name}" if line.startswith("name:") else line for line in cleaned]
    else:
        cleaned = _insert_after_opening_fm(cleaned, f"name: {name}")
    if not any(line.startswith("description:") for line in cleaned):
        cleaned = _insert_after_opening_fm(
            cleaned, f"description: aidevops primary agent routing command: {name}"
        )
    return "".join(f"{line}\n" for line in cleaned)


def _render_for_runtime(runtime_id: str, src_path: str, cmd_dir: str, name: str) -> Optional[Tuple[str, bytes]]:
    if runtime_id in _NOOP_RUNTIMES:
        return None
    if runtime_id == "opencode":
        text = _render_opencode(_read_text_lines(src_path))
        return os.path.join(cmd_dir, f"{name}.md"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id in _STRIP_OPENCODE_RUNTIMES:
        lines = _strip_opencode_fields(_read_text_lines(src_path))
        text = "".join(f"{line}\n" for line in lines)
        return os.path.join(cmd_dir, f"{name}.md"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id == "cursor":
        lines = _strip_all_frontmatter(_read_text_lines(src_path))
        text = "".join(f"{line}\n" for line in lines)
        return os.path.join(cmd_dir, f"{name}.md"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id == "kiro":
        text = _render_frontmatter_field(_read_text_lines(src_path), "inclusion:", "inclusion: manual")
        return os.path.join(cmd_dir, f"{name}.md"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id == "continue":
        text = _render_frontmatter_field(_read_text_lines(src_path), "invokable:", "invokable: true")
        return os.path.join(cmd_dir, f"{name}.prompt"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id == "gemini-cli":
        text = _render_gemini_toml(_read_text_lines(src_path))
        return os.path.join(cmd_dir, f"{name}.toml"), text.encode("utf-8", errors="surrogateescape")
    if runtime_id == "kimi":
        text = _render_kimi_skill(_read_text_lines(src_path), name)
        return os.path.join(cmd_dir, name, "SKILL.md"), text.encode("utf-8", errors="surrogateescape")
    with open(src_path, "rb") as handle:
        return os.path.join(cmd_dir, f"{name}.md"), handle.read()


def _body_digest(file_path: str) -> str:
    lines = _strip_all_frontmatter(_read_text_lines(file_path))
    first = 0
    last = len(lines) - 1
    while first <= last and lines[first] == "":
        first += 1
    while last >= first and lines[last] == "":
        last -= 1
    payload = "".join(f"{lines[idx]}\n" for idx in range(first, last + 1))
    return hashlib.sha256(payload.encode("utf-8", errors="surrogateescape")).hexdigest()


def _parse_legacy_table(raw_stdin: str) -> Dict[str, Set[str]]:
    table: Dict[str, Set[str]] = {}
    for raw_line in raw_stdin.splitlines():
        if ":" not in raw_line:
            continue
        name, fps = raw_line.split(":", 1)
        table.setdefault(name, set()).update(fp for fp in fps.split("|") if fp)
    return table


def _write_if_changed(dest_path: str, content: bytes) -> None:
    parent = os.path.dirname(dest_path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    if os.path.isfile(dest_path) and not os.path.islink(dest_path):
        try:
            with open(dest_path, "rb") as handle:
                if handle.read() == content:
                    return
        except OSError:
            pass
    with open(dest_path, "wb") as handle:
        handle.write(content)


def _atomic_replace(dest_path: str, content: bytes) -> None:
    parent = os.path.dirname(dest_path) or "."
    fd, tmp_path = tempfile.mkstemp(prefix=".cmd-alias.", dir=parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
        os.replace(tmp_path, dest_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _deploy_bare_alias(
    runtime_id: str,
    name: str,
    content: bytes,
    cmd_dir: str,
    main_src_dir: str,
    hardcoded: Set[str],
    legacy_table: Dict[str, Set[str]],
    backup_root: str,
) -> None:
    if runtime_id not in _BARE_ALIAS_RUNTIMES:
        return
    if name in hardcoded or os.path.exists(os.path.join(main_src_dir, f"{name}.md")):
        return
    dest_path = os.path.join(cmd_dir, f"{name}.md")
    if os.path.islink(dest_path) or (os.path.lexists(dest_path) and not os.path.isfile(dest_path)):
        print(f"WARN\tKeeping non-regular command entry {dest_path}; use /{_CMD_PREFIX}{name}")
        return
    if os.path.isfile(dest_path):
        with open(dest_path, "rb") as handle:
            if handle.read() == content:
                return
        digest = _body_digest(dest_path)
        if digest not in legacy_table.get(name, ()):
            backup_dir = os.path.join(backup_root, runtime_id)
            stamp = datetime.now().strftime("%Y%m%dT%H%M%S")
            backup_file = os.path.join(backup_dir, f"{name}.md.{stamp}")
            os.makedirs(backup_dir, exist_ok=True)
            shutil.copy2(dest_path, backup_file)
            print(f"INFO\tBacked up replaced command {dest_path} -> {backup_file}")
    _atomic_replace(dest_path, content)


def _cmd_deploy(argv: List[str]) -> int:
    if len(argv) != 6:
        print("ERROR\tdeploy expects 6 args", file=sys.stderr)
        return 2
    runtime_id, cmd_dir, main_src_dir, skills_src_dir, hardcoded_raw, backup_root = argv
    hardcoded = set(hardcoded_raw.split())
    legacy_table = _parse_legacy_table(sys.stdin.read()) if runtime_id in _BARE_ALIAS_RUNTIMES else {}
    os.makedirs(cmd_dir, exist_ok=True)

    count = 0
    skipped = 0
    if os.path.isdir(main_src_dir):
        for src_path in sorted(glob.glob(os.path.join(main_src_dir, "*.md"))):
            if not os.path.exists(src_path):
                continue
            cmd_name = os.path.splitext(os.path.basename(src_path))[0]
            try:
                rendered = _render_for_runtime(runtime_id, src_path, cmd_dir, cmd_name)
                if rendered is not None:
                    _write_if_changed(rendered[0], rendered[1])
                count += 1
            except FileNotFoundError:
                print(f"WARN\tSkipping main-agent command {cmd_name}: source disappeared")
                skipped += 1

    if os.path.isdir(skills_src_dir):
        for src_path in sorted(glob.glob(os.path.join(skills_src_dir, "*.md"))):
            if not os.path.isfile(src_path):
                continue
            cmd_name = os.path.splitext(os.path.basename(src_path))[0]
            if cmd_name == "SKILL":
                continue
            deployed_name = f"{_CMD_PREFIX}{cmd_name}"
            try:
                rendered = _render_for_runtime(runtime_id, src_path, cmd_dir, deployed_name)
                if rendered is not None:
                    _write_if_changed(rendered[0], rendered[1])
                    _deploy_bare_alias(
                        runtime_id,
                        cmd_name,
                        rendered[1],
                        cmd_dir,
                        main_src_dir,
                        hardcoded,
                        legacy_table,
                        backup_root,
                    )
                count += 1
            except FileNotFoundError:
                print(f"WARN\tSkipping command {cmd_name}: source disappeared")
                skipped += 1

    print(f"SUMMARY\t{count}\t{skipped}")
    return 0


def _bytes_match(dest_path: str, expected: bytes) -> bool:
    if not os.path.isfile(dest_path):
        return False
    try:
        with open(dest_path, "rb") as handle:
            return handle.read() == expected
    except OSError:
        return False


def _cmd_verify_opencode(argv: List[str]) -> int:
    if len(argv) != 3:
        return 2
    agents_dir, cmd_dir, hardcoded_raw = argv
    if not os.path.isdir(cmd_dir):
        return 1
    hardcoded = set(hardcoded_raw.split())
    main_src_dir = os.path.join(agents_dir, "commands")
    skills_src_dir = os.path.join(agents_dir, "scripts", "commands")

    for src_path in sorted(glob.glob(os.path.join(main_src_dir, "*.md"))):
        if not os.path.exists(src_path):
            continue
        expected = _render_opencode(_read_text_lines(src_path)).encode("utf-8", errors="surrogateescape")
        if not _bytes_match(os.path.join(cmd_dir, os.path.basename(src_path)), expected):
            return 1

    for src_path in sorted(glob.glob(os.path.join(skills_src_dir, "*.md"))):
        if not os.path.isfile(src_path):
            continue
        cmd_name = os.path.splitext(os.path.basename(src_path))[0]
        if cmd_name == "SKILL":
            continue
        expected = _render_opencode(_read_text_lines(src_path)).encode("utf-8", errors="surrogateescape")
        if not _bytes_match(os.path.join(cmd_dir, f"{_CMD_PREFIX}{cmd_name}.md"), expected):
            return 1
        if cmd_name in hardcoded or os.path.exists(os.path.join(main_src_dir, f"{cmd_name}.md")):
            continue
        bare_path = os.path.join(cmd_dir, f"{cmd_name}.md")
        if os.path.islink(bare_path) or (os.path.lexists(bare_path) and not os.path.isfile(bare_path)):
            continue
        if not _bytes_match(bare_path, expected):
            return 1

    return 0


def main(argv: List[str]) -> int:
    if len(argv) < 2:
        return 2
    subcommand = argv[1]
    if subcommand == "deploy":
        return _cmd_deploy(argv[2:])
    if subcommand == "verify-opencode":
        return _cmd_verify_opencode(argv[2:])
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
