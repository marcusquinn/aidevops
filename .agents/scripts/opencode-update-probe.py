#!/usr/bin/env python3
"""Check a configured model through OpenCode's registered shared service."""

import json
import subprocess
import sys
from tempfile import TemporaryDirectory


def check(model):
    # Default V2 discovery authenticates to the registered service. Passing
    # --server explicitly requires a password; --standalone tests the wrong process.
    with TemporaryDirectory() as directory:
        result = subprocess.run(
            ["opencode", "run", "--archived", "--format", "json",
             "--model", model, "--title", "Post-update provider check",
             "Reply exactly UPDATE_OK on its own line. Do not use tools."],
            cwd=directory, capture_output=True, text=True, timeout=90, check=True,
        )
    for line in result.stdout.splitlines():
        event = json.loads(line)
        if event.get("type") == "text" and "UPDATE_OK" in event["part"]["text"].splitlines():
            return True
    return False


if __name__ == "__main__":
    try:
        passed = check(sys.argv[1])
    except (OSError, ValueError, subprocess.SubprocessError):
        passed = False
    if not passed:
        sys.exit("Shared-service model check failed. Check the OpenCode plugin log before renewing credentials.")
