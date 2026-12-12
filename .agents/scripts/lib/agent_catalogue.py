"""On-demand TOON view of the installed roster. No host or provider calls."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

from pathlib import Path
import re
import sys

# V1 compatibility: these guides are subagents, not direct worker profiles.
SKIP_PRIMARY_AGENTS = {"plan-plus.md", "aidevops.md", "browser-extension-dev.md", "mobile-app-dev.md"}


def catalogued_profiles(agents_dir):
    """Read the portable roster, not every file in a user's agents directory."""
    try:
        index = (Path(agents_dir) / "subagent-index.toon").read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return []
    block = re.search(r"<!--TOON:agents\[(\d+)\]\{name,file,purpose,model_tier,triggers\}:\n(.*?)\n-->", index, re.S)
    if not block:
        return []
    rows = [line.split(",", 4) for line in block[2].splitlines()]
    if len(rows) != int(block[1]) or any(len(row) != 5 or not re.fullmatch(r"[a-z0-9-]+\.md", row[1]) for row in rows):
        return []
    sources = {row[0]: row[1] for row in rows}
    if len(sources) != len(rows) or sources.get("Build+") != "build-plus.md":
        return []
    return rows


def declared_routes(path):
    """Expose candidate routes only, never a claim of installed tools or permission."""
    from discovery_utils import parse_frontmatter

    if path.is_symlink() or not path.is_file():
        sys.exit(f"Unavailable canonical guide: {path.name}")
    routes = parse_frontmatter(path).get("subagents", [])
    if not isinstance(routes, list):
        return ""
    return "|".join(r for r in routes if re.fullmatch(r"[a-zA-Z0-9_.+-]+", r))


def print_catalogue(agents_dir, query=""):
    rows = catalogued_profiles(agents_dir)
    if not rows:
        sys.exit("No valid profile catalogue; use reference/domain-index.md")
    selected = []
    for name, filename, purpose, tier, triggers in rows:
        if query.casefold() not in f"{name} {filename} {purpose} {triggers}".casefold():
            continue
        role = "coordinator" if name == "Build+" else "specialist"
        worker = "v2" if filename in SKIP_PRIMARY_AGENTS else "v1|v2"
        routes = declared_routes(Path(agents_dir) / filename) if query else ""
        selected.append(f"  {name},{filename},{purpose},{tier},{triggers},{role},{worker},{routes}")
    print(f"profiles[{len(selected)}]{{name,file,purpose,model_tier,triggers,role,opencode_worker,declared_routes}}:")
    for record in selected:
        print(record)


if __name__ == "__main__":
    print_catalogue(*sys.argv[1:])
