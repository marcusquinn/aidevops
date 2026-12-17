# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Resolve and validate managed OpenCode packages without mutating the live prefix."""

from __future__ import annotations

from pathlib import Path
import re
import shutil
import subprocess
import tempfile

BIN = Path("node_modules/.bin/opencode2")
VERSION = re.compile(r"2\.[0-9]+\.[0-9]+")


def _npm() -> str:
    executable = shutil.which("npm")
    if not executable or not Path(executable).is_absolute():
        raise ValueError("npm missing or not on an absolute PATH")
    return executable


def latest() -> str:
    # No project .npmrc, shell expansion or floating version at install time.
    result = subprocess.run(  # nosec B603 -- absolute npm and fixed registry query
        [_npm(), "view", "@opencode/cli@latest", "version", "--fetch-retries=1", "--fetch-timeout=10000"],
        cwd=Path.home(), capture_output=True, text=True, timeout=35, check=True,
    )
    version = result.stdout.strip()
    if not VERSION.fullmatch(version):
        raise ValueError("npm latest is not a stable OpenCode 2 release")
    return version


def version_at(prefix: Path) -> str | None:
    binary = prefix / BIN
    if not binary.is_file():
        return None
    if prefix.resolve() not in binary.resolve().parents:
        raise ValueError(f"refusing external executable in {prefix.name}")
    output = subprocess.check_output(  # nosec B603 -- verified prefix, fixed version argument
        [binary.absolute(), "--version"], cwd=prefix, text=True, timeout=15,
    ).strip()
    match = re.fullmatch(r"(?:opencode )?v?(2\.[0-9]+\.[0-9]+)", output, re.I)
    if not match:
        raise ValueError(f"invalid OpenCode 2 version in {prefix.name}")
    return match[1]


def prepare(staged: Path, target: str) -> None:
    if not VERSION.fullmatch(target):
        raise ValueError("expected exact stable V2 version")
    if version_at(staged) == target:
        return
    # npm failure or an incorrect binary must not touch the active service.
    with tempfile.TemporaryDirectory(prefix=".stage-", dir=staged.parent) as tmp:
        package = Path(tmp).absolute() / "prefix"
        package.mkdir()
        subprocess.run(  # nosec B603 -- absolute npm, private prefix, validated semver
            [_npm(), "install", "--no-audit", "--no-fund", "--prefix", package, f"@opencode/cli@{target}"],
            cwd=staged.parent, timeout=180, check=True,
        )
        if version_at(package) != target:
            raise ValueError("candidate failed exact-version verification")
        if staged.exists():
            staged.rename(Path(tmp) / "obsolete")
        package.rename(staged)
