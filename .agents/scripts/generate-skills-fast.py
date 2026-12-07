#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fast single-process Agent Skills SKILL.md generator.

Produces byte-identical output to the pure-bash generator in generate-skills.sh
while eliminating per-character shell loops across fresh immutable bundles.
"""

from pathlib import Path
import os
import sys

PATTERN1_SKIP = frozenset({"scripts", "memory", "templates"})
PATTERN3_SKIP_TOP = frozenset({
    "scripts", "memory", "templates", "configs", "prompts", "plugins",
})
SKIP_NAMES = frozenset({"SKILL", "AGENTS", "README"})


def to_skill_name(name: str) -> str:
    """Convert a file or folder stem into a lowercase hyphenated skill name."""
    out = []
    last_dash = False
    for ch in name:
        c = ch.lower() if "A" <= ch <= "Z" else ch
        if ("a" <= c <= "z") or ("0" <= c <= "9"):
            out.append(c)
            last_dash = False
        elif not last_dash:
            out.append("-")
            last_dash = True
    return "".join(out).strip("-")


def capitalize_ascii(text: str) -> str:
    """Uppercase an ASCII leading character while keeping the rest verbatim."""
    if not text:
        return ""
    first = text[0].upper() if "a" <= text[0] <= "z" else text[0]
    return first + text[1:]


def extract_frontmatter_description(lines: list[str]) -> str:
    """Extract description: from leading YAML frontmatter, matching bash quoting."""
    in_fm = False
    for line in lines:
        if line == "---":
            if in_fm:
                return ""
            in_fm = True
            continue
        if in_fm and line.startswith("description:"):
            val = line[len("description:"):].lstrip()
            for quote in ('"', "'"):
                if val.endswith(quote):
                    val = val[:-1]
                if val.startswith(quote):
                    val = val[1:]
            return val
    return ""


def extract_description(md_file: Path) -> str:
    """Extract description from frontmatter, first H1 heading, or filename fallback."""
    try:
        lines = md_file.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return f"{md_file.stem} skill"
    desc = extract_frontmatter_description(lines)
    if desc:
        return desc
    for line in lines:
        if line.startswith("# "):
            heading = line[2:]
            return heading.split(" - ", 1)[1] if " - " in heading else heading
    return f"{md_file.stem} skill"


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


def format_pointer_skill(name: str, desc: str, title: str, target_md: str) -> str:
    """Render a pure-pointer SKILL.md document."""
    return (
        f"---\nname: {name}\ndescription: {desc}\n---\n\n"
        f"# {title}\n\n"
        f"See [{target_md}](../{target_md}) for full instructions.\n"
    )


def generate_pattern1(agents_dir: Path, dry_run: bool, verbose: bool) -> int:
    """Pattern 1: top-level folders with matching parent .md files."""
    if verbose:
        print("INFO\t")
        print("INFO\tPattern 1: Folders with parent .md files")
    count = 0
    top_dirs = sorted(
        (p for p in agents_dir.iterdir() if p.is_dir() and not p.is_symlink()),
        key=str,
    )
    for folder in top_dirs:
        if folder.name in PATTERN1_SKIP:
            continue
        parent_md = agents_dir / f"{folder.name}.md"
        if not parent_md.is_file():
            continue
        skill_file = folder / "SKILL.md"
        if dry_run:
            print(f"FILE\tWould generate: {skill_file} (from {parent_md})")
        else:
            content = format_pointer_skill(
                to_skill_name(folder.name),
                extract_description(parent_md),
                capitalize_ascii(folder.name),
                f"{folder.name}.md",
            )
            write_if_changed(skill_file, content)
            if verbose:
                print(f"FILE\tGenerated: {skill_file}")
        count += 1
    return count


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
            for fname in files:
                if not fname.endswith(".md") or fname in ("SKILL.md", "AGENTS.md", "README.md"):
                    continue
                fpath = root_path / fname
                if fpath.is_file() and not fpath.is_symlink():
                    nested_mds.append(fpath)
    nested_dirs.sort(key=str)
    nested_mds.sort(key=str)
    return nested_dirs, nested_mds


def generate_pattern2(nested_dirs: list[Path], dry_run: bool, verbose: bool) -> int:
    """Pattern 2: nested folders without SKILL.md that contain immediate .md files."""
    if verbose:
        print("INFO\t")
        print("INFO\tPattern 2: Nested folders with child .md files")
    count = 0
    for folder in nested_dirs:
        skill_file = folder / "SKILL.md"
        if skill_file.is_file():
            continue
        try:
            has_md = any(c.name.endswith(".md") and c.is_file() for c in folder.iterdir())
        except OSError:
            has_md = False
        if not has_md:
            continue
        if dry_run:
            print(f"FILE\tWould generate: {skill_file} (folder index)")
        else:
            title = capitalize_ascii(folder.name)
            content = (
                f"---\nname: {to_skill_name(folder.name)}\n"
                f"description: {title} tools and utilities\n---\n\n"
                f"# {title}\n\n"
                "Browse the .md files in this directory for full instructions.\n"
            )
            write_if_changed(skill_file, content)
            if verbose:
                print(f"FILE\tGenerated: {skill_file}")
        count += 1
    return count


def generate_pattern3(
    agents_dir: Path, nested_mds: list[Path], dry_run: bool, verbose: bool
) -> int:
    """Pattern 3: standalone .md files in nested dirs without matching SKILL.md."""
    if verbose:
        print("INFO\t")
        print("INFO\tPattern 3: Standalone .md files without matching folders")
    count = 0
    for md_file in nested_mds:
        stem = md_file.stem
        if stem in SKIP_NAMES or md_file.parent == agents_dir:
            continue
        if md_file.relative_to(agents_dir).parts[0] in PATTERN3_SKIP_TOP:
            continue
        skill_file = md_file.parent / stem / "SKILL.md"
        if skill_file.is_file():
            continue
        if dry_run:
            print(f"FILE\tWould generate: {skill_file} (standalone)")
        else:
            content = format_pointer_skill(
                to_skill_name(stem),
                extract_description(md_file),
                capitalize_ascii(stem),
                f"{stem}.md",
            )
            write_if_changed(skill_file, content)
            if verbose:
                print(f"FILE\tGenerated: {skill_file}")
        count += 1
    return count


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
