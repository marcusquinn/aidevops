#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fast single-process Agent Skills SKILL.md generator.

Produces byte-identical output to the pure-bash generator in generate-skills.sh
while eliminating per-character shell loops across fresh immutable bundles.
"""

from pathlib import Path
import os
import re
import sys

PATTERN1_SKIP = frozenset({"scripts", "memory", "templates"})
PATTERN3_SKIP_TOP = frozenset({
    "scripts", "memory", "templates", "configs", "prompts", "plugins",
})
SKIP_FILENAMES = frozenset({"SKILL.md", "AGENTS.md", "README.md"})
SKIP_NAMES = frozenset({"SKILL", "AGENTS", "README"})
ASCII_LOWER = str.maketrans(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
    "abcdefghijklmnopqrstuvwxyz",
)
NON_ALNUM_RE = re.compile(r"[^a-z0-9]+")
FM_SPLIT_RE = re.compile(r"(?m)^---$")
FM_DESC_RE = re.compile(r"(?m)^description:[ \t\v\f\r]*(.*)$")
H1_RE = re.compile(r"(?m)^# (.*)$")


def to_skill_name(name: str) -> str:
    """Convert a file or folder stem into a lowercase hyphenated skill name."""
    return NON_ALNUM_RE.sub("-", name.translate(ASCII_LOWER)).strip("-")


def capitalize_ascii(text: str) -> str:
    """Uppercase an ASCII leading character while keeping the rest verbatim."""
    if not text:
        return ""
    first = text[0].upper() if "a" <= text[0] <= "z" else text[0]
    return first + text[1:]


def strip_outer_quotes(val: str) -> str:
    """Strip one matching layer of outer double then single quotes."""
    val = re.sub(r'"$', "", val)
    val = re.sub(r'^"', "", val)
    val = re.sub(r"'$", "", val)
    return re.sub(r"^'", "", val)


def extract_description(md_file: Path) -> str:
    """Extract description from frontmatter, first H1 heading, or filename fallback."""
    try:
        text = "\n".join(
            md_file.read_text(encoding="utf-8", errors="replace").splitlines()
        )
    except OSError:
        return f"{md_file.stem} skill"
    parts = FM_SPLIT_RE.split(text, maxsplit=2)
    fm_match = FM_DESC_RE.search(parts[1]) if len(parts) > 1 else None
    if fm_match:
        return strip_outer_quotes(fm_match.group(1))
    h1_match = H1_RE.search(text)
    return h1_match.group(1).split(" - ", 1)[-1] if h1_match else f"{md_file.stem} skill"


def write_if_changed(path: Path, content: str) -> None:
    """Write UTF-8 content only when missing or bytes changed."""
    payload = content.encode("utf-8")
    try:
        if path.is_file() and path.read_bytes() == payload:
            return
    except OSError:
        pass
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)


def format_pointer_skill(stem: str, md_file: Path) -> str:
    """Render a pure-pointer SKILL.md document for a source markdown file."""
    return (
        f"---\nname: {to_skill_name(stem)}\n"
        f"description: {extract_description(md_file)}\n---\n\n"
        f"# {capitalize_ascii(stem)}\n\n"
        f"See [{stem}.md](../{stem}.md) for full instructions.\n"
    )


def format_folder_skill(folder_name: str) -> str:
    """Render a folder-index SKILL.md document."""
    title = capitalize_ascii(folder_name)
    return (
        f"---\nname: {to_skill_name(folder_name)}\n"
        f"description: {title} tools and utilities\n---\n\n"
        f"# {title}\n\n"
        "Browse the .md files in this directory for full instructions.\n"
    )


def emit_skill(
    skill_file: Path, content: str, dry_run: bool, verbose: bool, dry_note: str
) -> None:
    """Write or log one generated SKILL.md."""
    if dry_run:
        print(f"FILE\tWould generate: {skill_file} ({dry_note})")
        return
    write_if_changed(skill_file, content)
    if verbose:
        print(f"FILE\tGenerated: {skill_file}")


def log_section(title: str, verbose: bool) -> None:
    """Print a section heading when verbose output is enabled."""
    if verbose:
        print("INFO\t")
        print(f"INFO\t{title}")


def generate_pattern1(agents_dir: Path, dry_run: bool, verbose: bool) -> int:
    """Pattern 1: top-level folders with matching parent .md files."""
    log_section("Pattern 1: Folders with parent .md files", verbose)
    folders = sorted(
        (
            p for p in agents_dir.iterdir()
            if p.is_dir() and not p.is_symlink() and p.name not in PATTERN1_SKIP
        ),
        key=str,
    )
    count = 0
    for folder in folders:
        parent_md = agents_dir / f"{folder.name}.md"
        if parent_md.is_file():
            content = "" if dry_run else format_pointer_skill(folder.name, parent_md)
            emit_skill(folder / "SKILL.md", content, dry_run, verbose, f"from {parent_md}")
            count += 1
    return count


def is_candidate_md(root_path: Path, fname: str) -> bool:
    """Return True for regular non-symlink markdown source files."""
    if not fname.endswith(".md") or fname in SKIP_FILENAMES:
        return False
    fpath = root_path / fname
    return fpath.is_file() and not fpath.is_symlink()


def walk_nested_tree(agents_dir: Path) -> tuple[list[Path], list[Path]]:
    """Collect nested directories (depth >= 2) and nested source .md files."""
    nested_dirs: list[Path] = []
    nested_mds: list[Path] = []
    for root, _, files in os.walk(agents_dir, followlinks=False):
        root_path = Path(root)
        depth = len(root_path.relative_to(agents_dir).parts)
        if depth >= 2:
            nested_dirs.append(root_path)
        if depth >= 1:
            nested_mds.extend(
                root_path / f for f in files if is_candidate_md(root_path, f)
            )
    return sorted(nested_dirs, key=str), sorted(nested_mds, key=str)


def has_immediate_md(folder: Path) -> bool:
    """Return True if folder directly contains at least one markdown file."""
    try:
        return any(c.name.endswith(".md") and c.is_file() for c in folder.iterdir())
    except OSError:
        return False


def generate_pattern2(nested_dirs: list[Path], dry_run: bool, verbose: bool) -> int:
    """Pattern 2: nested folders without SKILL.md that contain immediate .md files."""
    log_section("Pattern 2: Nested folders with child .md files", verbose)
    count = 0
    for folder in nested_dirs:
        skill_file = folder / "SKILL.md"
        if not skill_file.is_file() and has_immediate_md(folder):
            content = "" if dry_run else format_folder_skill(folder.name)
            emit_skill(skill_file, content, dry_run, verbose, "folder index")
            count += 1
    return count


def is_standalone_candidate(agents_dir: Path, md_file: Path) -> bool:
    """Return True if md_file qualifies for a Pattern 3 standalone SKILL.md."""
    if md_file.stem in SKIP_NAMES or md_file.parent == agents_dir:
        return False
    if md_file.relative_to(agents_dir).parts[0] in PATTERN3_SKIP_TOP:
        return False
    return not (md_file.parent / md_file.stem / "SKILL.md").is_file()


def generate_pattern3(
    agents_dir: Path, nested_mds: list[Path], dry_run: bool, verbose: bool
) -> int:
    """Pattern 3: standalone .md files in nested dirs without matching SKILL.md."""
    log_section("Pattern 3: Standalone .md files without matching folders", verbose)
    candidates = [m for m in nested_mds if is_standalone_candidate(agents_dir, m)]
    for md_file in candidates:
        skill_file = md_file.parent / md_file.stem / "SKILL.md"
        content = "" if dry_run else format_pointer_skill(md_file.stem, md_file)
        emit_skill(skill_file, content, dry_run, verbose, "standalone")
    return len(candidates)


def main(argv: list[str]) -> int:
    """CLI entrypoint: <agents_dir> <dry_run> <verbose>."""
    if len(argv) != 4:
        return 1
    agents_dir = Path(argv[1])
    dry_run = argv[2] == "true"
    verbose = argv[3] == "true" or dry_run
    total = generate_pattern1(agents_dir, dry_run, verbose)
    nested_dirs, nested_mds = walk_nested_tree(agents_dir)
    total += generate_pattern2(nested_dirs, dry_run, verbose)
    total += generate_pattern3(agents_dir, nested_mds, dry_run, verbose)
    print(f"COUNT\t{total}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
