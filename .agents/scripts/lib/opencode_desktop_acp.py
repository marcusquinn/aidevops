# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Policy and isolated process environment for the optional Desktop ACP panel."""
import json
import os
from pathlib import Path

from .opencode_v2_service_io import read_regular_json


def check_roots(file, directory):
    if not file.exists() and not file.is_symlink():
        return
    info = file.lstat()
    if info.st_uid != os.getuid() or info.st_mode & 0o777 != 0o600 or info.st_size > 65536:
        raise ValueError("Unsafe private roots policy")
    roots = (read_regular_json(file) or {}).get("roots")
    if not isinstance(roots, list) or len(roots) > 256:
        raise ValueError("Invalid private roots policy")
    for root in roots:
        if not isinstance(root, str) or not Path(root).is_absolute():
            raise ValueError("Invalid private root")
        if directory.is_relative_to(Path(root).resolve()):
            raise ValueError("Protected workspace")


def check_cloud(directory):
    # #aidevops:trust-boundary — never pass private workspaces or host credentials to ACP.
    if (os.getenv("AIDEVOPS_RUNTIME_POLICY") or os.getenv("AIDEVOPS_PRIVATE_WORKLOAD", "0") != "0"
            or os.getenv("AIDEVOPS_SESSION_ORIGIN") in ("triage", "model-replay")
            or not Path(directory).is_absolute()):
        raise ValueError("Cloud agent unavailable for this context")
    default = Path.home() / ".config"
    for config in {default, Path(os.getenv("XDG_CONFIG_HOME") or default)}:
        check_roots(config / "aidevops/local-only-roots.json", Path(directory).resolve())


def antigravity(action, directory):
    check_cloud(directory)
    from _agy_consultant_io import find_agy_bin
    from _agy_consultant_probe import probe_status

    binary = find_agy_bin()
    if not binary or not os.path.isabs(binary):
        raise ValueError("Install and sign in to agy first")
    if action == "quota":
        status = probe_status(agy_bin=binary)
        return {name: group.get("min_remaining_fraction") for name, group in status["groups"].items()}
    scratch = Path.home() / ".aidevops/.agent-workspace/work/desktop-acp"
    scratch.mkdir(parents=True, exist_ok=True, mode=0o700)
    if scratch.is_symlink() or scratch.stat().st_uid != os.getuid() or scratch.stat().st_mode & 0o077:
        raise ValueError("Unsafe ACP directory")
    check_cloud(scratch)
    os.chdir(scratch)
    env = {k: os.environ[k] for k in ("HOME", "USER", "LANG", "PATH", "SHELL", "TMPDIR") if k in os.environ}
    print(json.dumps({"workspace": str(scratch)}), flush=True)
    os.execve(binary, [binary, "acp", "--stdio", "--disable-telemetry", "--sandbox",
                       "--include-default-customizations=false"], env)
