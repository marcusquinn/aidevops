#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Join protected failure paths to issue workers, never to a number alone."""

import json
import os
import re
import sys
from pathlib import Path


ISSUE_LOG = re.compile(r"issue-([1-9][0-9]*)-[0-9]{8}T[0-9]{6}Z-[0-9]+\.log")


def record_owner(owners, directory, row):
    path = row.get("output_file") if isinstance(row, dict) else None
    if not isinstance(path, str):
        return
    file = Path(path)
    match = ISSUE_LOG.fullmatch(file.name)
    if not match or file.parent != directory:
        return
    number = match[1]
    repo, stamp = row.get("repo_slug"), row.get("ts")
    identity = row.get("role"), str(row.get("issue_number")), row.get("session_key")
    valid_metadata = isinstance(repo, str) and bool(repo) and type(stamp) is int
    if not valid_metadata or identity != ("worker", number, f"issue-{number}"):
        owners[file.name] = None
        return
    key = f"{repo.lower()}#{number}"
    prior = owners.get(file.name, (key, stamp))
    # Conflicting bindings make the path unusable for either repository.
    if prior is not None:
        owners[file.name] = (key, max(stamp, prior[1])) if prior[0] == key else None


def build_index(directory):
    """Read the current metrics stream once per pending pass, without opening logs."""
    metrics = os.environ.get("AIDEVOPS_HEADLESS_METRICS_FILE") or Path.home() / (
        ".aidevops/logs/headless-runtime-metrics.jsonl"
    )
    owners = {}
    with open(metrics, "rb") as stream:
        for line in stream:
            if b'"output_file"' not in line:
                continue
            try:
                row = json.loads(line)
            except (ValueError, RecursionError):
                continue
            record_owner(owners, directory, row)
    index = {}
    for name, owner in owners.items():
        if owner:
            index.setdefault(owner[0], []).append((owner[1], name))
    return index


def select(directory, entries, number):
    paths = []
    for _, name in sorted(entries, reverse=True):
        match = ISSUE_LOG.fullmatch(name)
        if not match or match[1] != number:
            continue
        file = directory / name
        if not file.is_symlink() and file.is_file():
            paths.append(str(file))
            if len(paths) == 3:
                break
    return paths[::-1]


def main():
    directory = Path(sys.argv[1])
    if len(sys.argv) == 2:
        return build_index(directory) if directory.is_dir() else {}
    repo, number, snapshot = sys.argv[2:]
    if snapshot:
        with open(snapshot, encoding="utf-8") as stream:
            index = json.load(stream)
    else:
        index = build_index(directory)
    return select(directory, index.get(f"{repo.lower()}#{number}", []), number)


if __name__ == "__main__":
    try:
        print(json.dumps(main(), separators=(",", ":")))
    except (OSError, ValueError, TypeError, AttributeError, RecursionError):
        # Evidence is optional. Never fall back to guessing from filenames.
        print("{}" if len(sys.argv) == 2 else "[]")
