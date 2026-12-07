#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Conservative setup optimization: receipts never replace installer policy.

[[ -n "${_AIDEVOPS_GUARD_CACHE_LOADED:-}" ]] && return 0
_AIDEVOPS_GUARD_CACHE_LOADED=1
GUARD_CACHE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=git-hooks-path-lib.sh
source "${GUARD_CACHE_LIB_DIR}/git-hooks-path-lib.sh"

guard_rollout_hash() {
	local digest=""
	if command -v sha256sum >/dev/null 2>&1; then
		digest=$(sha256sum "$@" 2>/dev/null) || return 1
	else
		digest=$(shasum -a 256 "$@" 2>/dev/null) || return 1
	fi
	printf '%s\n' "$digest"
	return 0
}

# Once per rollout stage, not per repository. Hash contents and basenames (not
# mtimes or absolute bundle paths) so receipts stay valid across immutable
# versioned runtime bundles while still invalidating on any content change.
guard_rollout_fingerprint() {
	local installer="$1"
	local dir="${installer%/*}" raw_inputs="" inputs=""
	dir=$(cd "$dir" && pwd) || return 1
	installer="$dir/${installer##*/}"
	raw_inputs=$(guard_rollout_hash "$installer" \
		"$GUARD_CACHE_LIB_DIR/guard-rollout-cache-lib.sh" \
		"$dir/git-hooks-path-lib.sh" "$dir"/../hooks/*.sh \
		"$dir/pre-commit-hook.sh") || return 1
	inputs=$(printf '%s\n' "$raw_inputs" | awk '{sub(/^.*\//, "", $2); print $1, $2}') || return 1
	printf '%s\n' "$inputs" | guard_rollout_hash | awk '{print $1}'
	return "${PIPESTATUS[1]}"
}

# A receipt binds the entire executable dispatcher, not just a copyable header.
# Rewrites by another installer invalidate it safely. Never source receipts.
guard_rollout_record() {
	local hook="$1" installer="$2"
	local fingerprint="" digest="" staged=""
	[[ -f "$hook" && ! -L "$hook" && -x "$hook" ]] || return 1
	fingerprint=$(guard_rollout_fingerprint "$installer") || return 1
	digest=$(guard_rollout_hash "$hook" | awk '{print $1}') || return 1
	[[ -n "$digest" ]] || return 1
	staged=$(mktemp "${hook}.aidevops-current.XXXXXX") || return 1
	if ! printf '%s\n%s\n' "$fingerprint" "$digest" >"$staged" ||
		! mv -f "$staged" "${hook}.aidevops-current"; then
		rm -f "$staged"
		return 1
	fi
	return 0
}

# Batch file reads and hashing in one process per stage. Git itself resolves
# hooksPath (including includes/worktrees); old Git or any uncertainty is a miss.
# Without Python the original installers remain the sole execution path.
guard_rollout_scan() {
	local registry="$1" hook_name="$2" marker="$3" fingerprint="$4"
	local registrations="${5:-$1}"
	[[ -n "$fingerprint" ]] && command -v python3 >/dev/null 2>&1 || return 1
	python3 - "$registry" "$hook_name" "$marker" "$fingerprint" "$registrations" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

registry, name, marker, fingerprint, registrations = sys.argv[1:]
try:
    entries = json.loads(Path(registry).read_text())["initialized_repos"]
    registered = {entry["path"] for entry in json.loads(Path(registrations).read_text())["initialized_repos"]
                  if "code-quality" in entry.get("features", [])}
except (OSError, ValueError, KeyError, TypeError, AttributeError):
    sys.exit(1)

def resolve_native_git():
    env_git = os.environ.get("AIDEVOPS_REAL_GIT_BIN", "")
    if env_git and os.path.isfile(env_git) and os.access(env_git, os.X_OK):
        return env_git
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        candidate = os.path.join(directory, "git")
        if not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
            continue
        if (
            candidate.endswith("/.aidevops/bin/git")
            or candidate.endswith("/.aidevops/agents/scripts/git")
            or candidate.endswith("/.agents/scripts/git")
            or "/.aidevops/runtime-bundles/" in candidate
        ):
            continue
        return candidate
    return "git"

NATIVE_GIT = resolve_native_git()

def current(entry):
    try:
        repo = entry["path"]
        if not isinstance(repo, str) or "\n" in repo:
            return None
        # Match the existing rollout's leading-tilde expansion, not ~username.
        if name != "pre-push" or marker != "# guard:repo-verify":
            repo = os.environ["HOME"] + repo[1:] if repo.startswith("~") else repo
        if not (Path(repo) / ".git").exists():
            return None
        if marker == "# guard:repo-verify":
            if repo not in registered:
                return None
            cfg_path = Path(repo) / ".aidevops.json"
            if cfg_path.exists():
                config = json.loads(cfg_path.read_text())
                if (config.get("features", {}).get("code_quality") is not True
                        or config.get("verify", {}).get("enabled") is False):
                    return None
        result = subprocess.run([NATIVE_GIT, "-C", repo, "rev-parse", "--path-format=absolute", "--git-path", "hooks"],
                                capture_output=True, text=True, timeout=5, check=True)
        directory = result.stdout.rstrip("\n")
        if not directory.startswith("/") or "\n" in directory:
            return None
        hook = Path(directory) / name
        if hook.is_symlink() or not hook.is_file() or not os.access(hook, os.X_OK):
            return None
        receipt = Path(str(hook) + ".aidevops-current").read_text().rstrip("\n")
        if not receipt.startswith(fingerprint + "\n"):
            return None
        data = hook.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        if marker.encode() in data.splitlines() and receipt == fingerprint + "\n" + digest:
            return repo
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        return None
    return None

# Bound read-only Git resolution concurrency: installed Git may itself be a
# policy wrapper, so serial startup can dominate otherwise cheap file checks.
with ThreadPoolExecutor(max_workers=8) as pool:
    for repo in pool.map(current, entries):
        if repo is not None:
            print(repo)
PY
	return $?
}

# Conservative batch pre-classification for setup_repo_verify_guard: emits
# repositories that definitely skip without spawning per-repo jq/git probes
# (explicit opt-out in valid .aidevops.json, or unregistered repos with no
# .aidevops.json, package.json, or repo-verify-defaults.conf evidence file).
guard_rollout_repo_verify_skip_scan() {
	local registry="$1" registrations="${2:-$1}" defaults_file="${3:-}"
	command -v python3 >/dev/null 2>&1 || return 1
	python3 - "$registry" "$registrations" "$defaults_file" <<'PY'
import json
from pathlib import Path
import sys

registry, registrations, defaults_file = sys.argv[1:]
KEY_REPOS = 'initialized_repos'
KEY_PATH = 'path'
KEY_FEATURES = 'features'
try:
    entries = json.loads(Path(registry).read_text())[KEY_REPOS]
    registered = {
        entry[KEY_PATH]
        for entry in json.loads(Path(registrations).read_text())[KEY_REPOS]
        if 'code-quality' in entry.get(KEY_FEATURES, [])
    }
except (OSError, ValueError, KeyError, TypeError, AttributeError):
    sys.exit(1)

pred_files = None
if defaults_file:
    df = Path(defaults_file)
    if df.is_file():
        pred_files = set()
        try:
            for raw in df.read_text().splitlines():
                line = raw.strip()
                if not line or line.startswith('#') or '|' not in line:
                    continue
                pred = line.split('|', 2)[1].strip()
                if pred.startswith('file:'):
                    pred_files.add(pred[5:])
                elif pred.startswith('contains:') or pred.startswith('section:'):
                    parts = pred.split(':', 2)
                    if len(parts) >= 2 and parts[1]:
                        pred_files.add(parts[1])
                elif pred:
                    pred_files.add(pred)
        except OSError:
            pred_files = None

for entry in entries:
    try:
        repo = entry[KEY_PATH]
        if not isinstance(repo, str) or '\n' in repo:
            continue
        root = Path(repo)
        if not (root / '.git').exists():
            continue
        cfg_path = root / '.aidevops.json'
        if cfg_path.exists():
            cfg = json.loads(cfg_path.read_text())
            if isinstance(cfg, dict):
                features = cfg.get(KEY_FEATURES)
                verify = cfg.get('verify')
                if (isinstance(features, dict) and features.get('code_quality') is False) or (
                    isinstance(verify, dict) and verify.get('enabled') is False
                ):
                    print(repo)
            continue
        if repo in registered or pred_files is None:
            continue
        if (root / 'package.json').exists():
            continue
        if any((root / rel).exists() for rel in pred_files):
            continue
        print(repo)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        continue
PY
	return $?
}

# The caller owns a stage-local snapshot, never a persistent path-resolution cache.
guard_rollout_current() {
	local repo="$1" current_repos="$2"
	case $'\n'"$current_repos"$'\n' in
	*$'\n'"$repo"$'\n'*) return 0 ;;
	esac
	return 1
}
