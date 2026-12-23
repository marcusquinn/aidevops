#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

ARCHIVE_ROOT="${AIDEVOPS_WORKTREE_ARCHIVE_ROOT:-${HOME}/.aidevops/recovery/archives}"
MAX_UNTRACKED_FILES="${AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES:-10000}"
MAX_UNTRACKED_BYTES="${AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES:-1073741824}"
ARCHIVE_SCHEMA="aidevops-worktree-archive-v1"
FINGERPRINT_UNAVAILABLE="worktree fingerprint unavailable"
# GH#36607 head already on origin: no bundle unless --bundle-commits (GH#38394).
REMOTE_STATE_PUBLISHED="published"

usage() {
	cat <<'USAGE'
Usage: worktree-archive-helper.sh <command> [options]

Commands:
  archive WORKTREE --repo OWNER/REPO (--issue N|--unattributed)
	  --reason failed-worker|post-pr-cleanup|unattributed-worktree --base-branch BRANCH
      [--base-sha SHA] [--output-root DIR] [--failure-log FILE]
      [--bundle-commits]                Always bundle commits since the base, even
                                        when already on origin (records "bundled")
  restore ARCHIVE_DIR --target NEW_WORKTREE_PATH
  list [--repo OWNER/REPO] [--issue N] [--output-root DIR]
  verify ARCHIVE_DIR
  verify-local ARCHIVE_DIR              Verify deltas against the retained local base
  verify-structure ARCHIVE_DIR          Check schema, inventory and artifact hashes
                                        only (no Git import, no restore)
  source-matches ARCHIVE_DIR WORKTREE   Exit 0 only if WORKTREE is unchanged since capture
  prune-wip-base --repo DIR --state-dir DIR [--output-root DIR] [--dry-run|--apply]
                                        Delete refs/aidevops/wip-base/* pins that no
                                        archive or unretired registry receipt needs;
                                        unreadable state deletes nothing.
  prune --older-than 14d --max-total-size 20G [--dry-run|--apply]
      [--output-root DIR] [--budget-seconds N] [--producer-ttl-days 30]
                                        Producer archives expire only once their
                                        source is gone: empty deltas at once,
                                        others after the TTL; .keep retains.
                                        Structure-checks only selected archives;
                                        stops cleanly within N seconds (0 =
                                        unbounded) and reclaims dead verification scratch
  sweep-scratch                         Reclaim only dead verification scratch
                                        and orphaned restore-proof slots
                                        under the archive root
  sweep-restore-slots --dry-run|--apply [--output-root DIR] [--budget-seconds N]
                                        Reclaim .restore-* slots left by dead
                                        canonical restore proofs; retains any
                                        slot that fails the proof's own checks
  sweep-partials --dry-run|--apply [--output-root DIR]
                                        One-time removal of manifest-less,
                                        unpinned producer partial captures whose
                                        reservation is reserved/capturing and
                                        whose source is intact

Environment:
  AIDEVOPS_WORKTREE_ARCHIVE_ROOT                Override the archive root.
  AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES Maximum untracked paths (10000).
  AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES Maximum untracked bytes (1 GiB).
  AIDEVOPS_WORKTREE_ARCHIVE_RESERVE_BYTES       Free space kept beyond the
                                                estimated archive (512 MiB).
USAGE
	return 0
}

die() {
	local message="$1"
	printf 'Error: %s\n' "$message" >&2
	return 1
}

require_value() {
	local option="$1"
	local value="${2:-}"
	if [[ -z "$value" ]]; then
		die "$option requires a value"
		return 1
	fi
	return 0
}

validate_repo() {
	local repo="$1"
	if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		die "invalid repository slug: $repo"
		return 1
	fi
	return 0
}

validate_issue() {
	local issue="$1"
	if [[ ! "$issue" =~ ^[1-9][0-9]*$ ]]; then
		die "issue must be a positive integer"
		return 1
	fi
	return 0
}

validate_branch() {
	local branch="$1"
	if ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
		die "invalid base branch: $branch"
		return 1
	fi
	return 0
}

validate_archive_dir() {
	local archive_dir="$1"
	if [[ ! -d "$archive_dir" || ! -f "$archive_dir/manifest.json" ]]; then
		die "archive manifest not found: $archive_dir"
		return 1
	fi
	return 0
}

timestamp_utc() {
	date -u '+%Y%m%dT%H%M%SZ'
	return 0
}

iso_utc() {
	date -u '+%Y-%m-%dT%H:%M:%SZ'
	return 0
}

resolve_base_sha() {
	local worktree="$1"
	local base_branch="$2"
	local requested_sha="$3"
	local resolved=""
	if [[ -n "$requested_sha" ]]; then
		resolved=$(git -C "$worktree" rev-parse --verify "${requested_sha}^{commit}" 2>/dev/null) || return 1
	else
		resolved=$(git -C "$worktree" rev-parse --verify "refs/remotes/origin/${base_branch}^{commit}" 2>/dev/null || true)
		if [[ -z "$resolved" ]]; then
			resolved=$(git -C "$worktree" rev-parse --verify "refs/heads/${base_branch}^{commit}" 2>/dev/null) || return 1
		fi
		resolved=$(git -C "$worktree" merge-base --all HEAD "$resolved") || return 1
		[[ "$resolved" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || { die "ambiguous base; supply --base-sha"; return 1; }
	fi
	printf '%s\n' "$resolved"
	return 0
}

# Print the remote default branch name, or the fallback when origin/HEAD is unset.
# GH#41243: read the full refname; `--short` prints `remotes/origin/<b>` under a
# stray local `origin/<b>` branch and would record that as the default branch.
resolve_default_branch() {
	local worktree="$1"
	local fallback="$2"
	local head_ref=""
	head_ref=$(git -C "$worktree" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
	if [[ "$head_ref" == refs/remotes/origin/* && -n "${head_ref#refs/remotes/origin/}" ]]; then
		printf '%s\n' "${head_ref#refs/remotes/origin/}"
	else
		printf '%s\n' "$fallback"
	fi
	return 0
}

# Print a one-line JSON fingerprint of the recoverable source state: HEAD,
# branch, unstaged and staged binary diffs, and every untracked path with its
# type and content (GH#34943). Compact archives record it so removal can
# prove nothing changed between capture and deletion. Index entries flagged
# skip-worktree or assume-unchanged hide edits from the diffs, so they fail
# closed. Ignored files are excluded by default; each one's lstat stamp (mode,
# inode, size, mtime_ns, ctime_ns, as Git's own index stat check) is
# fingerprinted so a late ignored write still blocks removal. Explicit ignored
# capture additionally hashes their contents and modes with the untracked data.
# More than
# AIDEVOPS_WORKTREE_FINGERPRINT_MAX_IGNORED (default 200000) files fails
# closed. Unreadable entries raise, which also fails closed.
source_fingerprint() {
	local worktree="$1"
	local include_ignored="${2:-0}"
	local preserve_git_admin="${3:-0}"
	local git_only="${4:-0}" patches="${5:-}" git_state="${6:-}"
	local -x GIT_OPTIONAL_LOCKS=0
	python3 - "$worktree" "$include_ignored" "$MAX_UNTRACKED_FILES" "$MAX_UNTRACKED_BYTES" "$preserve_git_admin" "$SCRIPT_DIR" "$git_only" "$patches" "$git_state" <<'PY'
import hashlib
import json
import os
import pathlib
import subprocess
import sys

root = pathlib.Path(sys.argv[1]).resolve()
include_ignored = sys.argv[2] == '1'
if sys.argv[7] in ('1', '2'):
    sys.path.insert(0, sys.argv[6])
    from worktree_archive_snapshot import git_snapshot
    patches = pathlib.Path(sys.argv[8]) if sys.argv[8] else None
    metadata = json.loads(sys.argv[9]) if sys.argv[9] else None
    print(json.dumps(git_snapshot(root, patches, metadata, include_untracked=sys.argv[7] == '1'), sort_keys=True))
    sys.exit(0)


def git(*args):
    return subprocess.run(["git", "-c", "diff.autoRefreshIndex=false", "-C", str(root), *args], check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout


def listed(*args):
    """Sorted, NUL-delimited `git ls-files` output."""
    return sorted(p for p in git("ls-files", "-z", *args).split(b"\0") if p)


lock = os.fsdecode(git('rev-parse', '--path-format=absolute', '--git-path', 'index.lock').rstrip(b'\n'))
if os.path.lexists(lock):
    raise SystemExit('git_admin:index_locked:index.lock')
try:
    branch = git("symbolic-ref", "--short", "-q", "HEAD").decode().strip()
except subprocess.CalledProcessError:
    branch = "detached"
untracked = hashlib.sha256()
capture_options = () if include_ignored else ("--exclude-standard",)
untracked_paths = listed("--others", *capture_options)
payload_limit_error = "untracked payload exceeds configured limit"
max_payload_bytes = int(sys.argv[4])
if include_ignored:
    # Refuse oversized ignored trees before reading their file contents.
    if len(untracked_paths) > int(sys.argv[3]):
        raise SystemExit(payload_limit_error)
    payload_bytes = sum(root.joinpath(os.fsdecode(raw)).lstat().st_size
                        for raw in untracked_paths)
    if payload_bytes > max_payload_bytes:
        raise SystemExit(payload_limit_error)
hashed_bytes = 0
for raw in untracked_paths:
    target = root.joinpath(os.fsdecode(raw))
    untracked.update(raw + b"\0")
    if include_ignored:
        untracked.update(str(target.lstat().st_mode).encode() + b"\0")
    if target.is_symlink():
        untracked.update(b"L" + os.fsencode(os.readlink(target)))
    elif target.is_file():
        untracked.update(b"F")
        with target.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1048576), b""):
                hashed_bytes += len(chunk)
                if include_ignored and hashed_bytes > max_payload_bytes:
                    raise SystemExit(payload_limit_error)
                untracked.update(chunk)
    else:
        untracked.update(b"?")
    untracked.update(b"\0")
for entry in listed("-v"):
    if entry[:1] == b"S" or entry[:1].islower():
        raise SystemExit("index has skip-worktree/assume-unchanged entries")
ignored = hashlib.sha256()
ignored_paths = listed("--others", "--ignored", "--exclude-standard")
if len(ignored_paths) > int(os.environ.get("AIDEVOPS_WORKTREE_FINGERPRINT_MAX_IGNORED", "200000")):
    raise SystemExit("too many ignored files to fingerprint")
for raw in ignored_paths:
    info = os.lstat(root.joinpath(os.fsdecode(raw.rstrip(b"/"))))
    stamp = "%o:%d:%d:%d:%d" % (info.st_mode, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
    ignored.update(raw + b"\0" + stamp.encode() + b"\0")
result = {
    "head": git("rev-parse", "--verify", "HEAD").decode().strip(),
    'branch': branch,
    "diff_sha256": hashlib.sha256(git("diff", "--no-ext-diff", "--binary")).hexdigest(),
    "staged_sha256": hashlib.sha256(git("diff", "--no-ext-diff", "--cached", "--binary")).hexdigest(),
    "untracked_sha256": untracked.hexdigest(),
    "ignored_sha256": ignored.hexdigest(),
}
if sys.argv[5] == '1':
    sys.path.insert(0, sys.argv[6])
    from worktree_archive_snapshot import administration, administration_digest, supported_state
    supported_state(root, True, include_ignored)
    result['git_admin'] = administration_digest(administration(root))
print(json.dumps(result, sort_keys=True))
PY
	return $?
}

# Succeed only when WORKTREE is the archive's recorded source and its current
# fingerprint equals the one captured at archive time. Missing fingerprints
# (older archives) or any unreadable evidence fail closed so callers preserve.
source_matches() {
	local archive_dir="${1:-}"
	local worktree="${2:-}"
	local current=""
	local include_ignored=""
	local preserve_git_admin=""
	local git_only=""
	[[ -n "$archive_dir" && -n "$worktree" ]] || { usage >&2; return 1; }
	validate_archive_dir "$archive_dir" || return 1
	[[ -d "$worktree" ]] || { die "worktree does not exist: $worktree"; return 1; }
	worktree=$(cd "$worktree" && pwd -P) || return 1
	include_ignored=$(python3 - "$archive_dir/manifest.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as handle:
    value = json.load(handle).get('include_ignored', False)
if not isinstance(value, bool):
    raise SystemExit('invalid ignored capture policy')
print(int(value))
PY
	) || return 1
	preserve_git_admin=$(python3 - "$archive_dir/manifest.json" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding='utf-8')).get('git_admin_policy')
if value not in (None, 'preserve-v1'):
    raise SystemExit('invalid Git administration policy')
print(int(value == 'preserve-v1'))
PY
	) || return 1
	git_only=$(python3 - "$archive_dir/manifest.json" <<'PY'
import json, sys
manifest = json.load(open(sys.argv[1], encoding='utf-8'))
policy = manifest.get('capture_policy')
if policy not in (None, 'git-only'):
    raise SystemExit('unknown capture policy')
print((2 if manifest.get('source_fingerprint', {}).get('schema') == 2 else 1) if policy == 'git-only' else 0)
PY
	) || return 1
	current=$(source_fingerprint "$worktree" "$include_ignored" "$preserve_git_admin" "$git_only") || { die "$FINGERPRINT_UNAVAILABLE"; return 1; }
	python3 - "$archive_dir" "$worktree" "$current" <<'PY'
import json
import pathlib
import sys

manifest = json.loads((pathlib.Path(sys.argv[1]) / "manifest.json").read_text(encoding="utf-8"))
recorded = manifest.get('source_fingerprint')
if not isinstance(recorded, dict) or not recorded:
    raise SystemExit("archive has no recorded fingerprint")
if manifest.get('source_worktree') != sys.argv[2]:
    raise SystemExit("archive worktree path mismatch")
if json.loads(sys.argv[3]) != recorded:
    raise SystemExit("worktree changed since archive capture")
print("worktree matches archive")
PY
	return $?
}

capture_untracked() {
	local worktree="$1"
	local archive_dir="$2"
	local include_ignored="${3:-0}"
	local fingerprint="${4:-}"
	python3 - "$worktree" "$include_ignored" "$archive_dir" "$MAX_UNTRACKED_FILES" "$MAX_UNTRACKED_BYTES" "$SCRIPT_DIR" "$fingerprint" <<'PY'
import json
import os
import pathlib
import sys
import tarfile

sys.path.insert(0, sys.argv[6])
from worktree_archive_fingerprint import default_gitignore, untracked_paths

root = pathlib.Path(sys.argv[1]).resolve()
archive = pathlib.Path(sys.argv[3])
limit_files = int(sys.argv[4])
limit_bytes = int(sys.argv[5])
include_ignored = sys.argv[2] == "1"
blob = None
if not include_ignored:
    blob = json.loads(sys.argv[7]).get("default_gitignore_blob") if sys.argv[7] else default_gitignore(root)
raw_paths = untracked_paths(root, blob, include_ignored=include_ignored)
display = []
total = 0
paths = []
for raw in raw_paths:
    rel = pathlib.PurePosixPath(os.fsdecode(raw))
    if rel.is_absolute() or ".." in rel.parts or '.git' in rel.parts:
        raise SystemExit("unsafe untracked path")
    target = root.joinpath(*rel.parts)
    if not target.is_file() and not target.is_symlink():
        raise SystemExit("unsupported untracked path type")
    total += target.lstat().st_size
    paths.append((raw, rel, target))
    display.append(os.fsdecode(raw).replace("\\", "\\\\").replace("\n", "\\n"))
if len(paths) > limit_files or total > limit_bytes:
    raise SystemExit("untracked payload exceeds configured limit")
(archive / "untracked-files.txt").write_text("".join(path + "\n" for path in display), encoding='utf-8')
if paths:
    with tarfile.open(archive / "untracked.tar.gz", "w:gz", format=tarfile.PAX_FORMAT) as output:
        for _, rel, target in paths:
            output.add(target, arcname=str(rel), recursive=False)
PY
	return $?
}

write_manifest() {
	local archive_dir="$1"
	local repo="$2"
	local issue="$3"
	local reason="$4"
	local created_at="$5"
	local worktree="$6"
	local branch="$7"
	local head_sha="$8"
	local base_branch="$9"
	local base_sha="${10}"
	local default_branch="${11}"
	local remote_state="${12}"
	local dirty_state="${13}"
	local git_common_dir="${14}"
	local source_fingerprint_json="${15}"
	local self_contained="${16:-0}"
	local include_ignored="${17:-0}"
	local preserve_git_admin="${18:-0}"
	local git_only="${19:-0}"
	python3 - "$archive_dir" "$repo" "$issue" "$reason" "$created_at" "$worktree" "$branch" "$head_sha" "$base_branch" "$base_sha" "$default_branch" "$remote_state" "$dirty_state" "$git_common_dir" "$ARCHIVE_SCHEMA" "$source_fingerprint_json" "$self_contained" "$include_ignored" "$preserve_git_admin" "$git_only" <<'PY'
import hashlib
import json
import pathlib
import sys

archive = pathlib.Path(sys.argv[1])
names = sorted(path.name for path in archive.iterdir() if path.name != 'manifest.json')
artifacts = []
for name in names:
    path = archive / name
    if not path.is_file():
        continue
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    artifacts.append({'name': name, "size": path.stat().st_size, "sha256": digest})
manifest = {
    'schema': sys.argv[15],
    'repo': sys.argv[2],
    'issue': None if sys.argv[3] == 'unattributed' else int(sys.argv[3]),
    "reason": sys.argv[4],
    "created_at": sys.argv[5],
    "source_worktree": sys.argv[6],
    'source_git_common_dir': sys.argv[14],
    'self_contained': sys.argv[17] == '1',
    'include_ignored': sys.argv[18] == '1',
    "branch": sys.argv[7],
    "head_sha": sys.argv[8],
    "base_branch": sys.argv[9],
    "base_sha": sys.argv[10],
    "default_branch": sys.argv[11],
    "remote_branch_state": sys.argv[12],
    "dirty_state": sys.argv[13],
    'source_fingerprint': json.loads(sys.argv[16]),
    "artifacts": artifacts,
    "restore_instructions": f"worktree-archive-helper.sh restore {archive} --target <new-worktree-path>",
}
if sys.argv[19] == '1':
    manifest['git_admin_policy'] = 'preserve-v1'
if sys.argv[20] == '1':
    manifest['capture_policy'] = 'git-only'
if manifest['source_fingerprint'].get('schema') == 4:
    manifest['merge_policy'] = 'structured-v1'
    manifest['self_contained'] = True
if (archive / 'deletions-v1.json').is_file():
    manifest['deletion_policy'] = 'compact-v1'
(archive / 'manifest.json').write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding='utf-8')
PY
	return $?
}

# GH#36607: classify whether HEAD's commits since the base already live on a
# origin remote-tracking ref. "published" archives omit the HEAD bundle and record the
# pushed head as their restore dependency; merge captures always keep their own
# bundle, so they stay "unknown". Prints published|unpublished|unknown.
archive_remote_state() {
	local worktree="$1" head_sha="$2" base_sha="$3" admin_dir="${4:-}"
	local unpublished=""
	# Callers pass the admin dir resolved earlier in this invocation.
	[[ -n "$admin_dir" ]] || admin_dir=$(git -C "$worktree" rev-parse --absolute-git-dir) || return 1
	if [[ "$head_sha" == "$base_sha" || -e "$admin_dir/MERGE_HEAD" ]]; then
		printf 'unknown\n'
		return 0
	fi
	unpublished=$(git -C "$worktree" rev-list --count "$head_sha" --not --remotes=origin 2>/dev/null) || unpublished=""
	if [[ "$unpublished" == "0" ]]; then
		printf 'published\n'
	else
		printf 'unpublished\n'
	fi
	return 0
}

capture_archive_identity() {
	local worktree="$1" archive_dir="$2" admin_dir="$3"
	# GH#36883: runtime-local config.worktree bytes are kept, never restored.
	python3 "${SCRIPT_DIR}/worktree_archive_runtime_config.py" capture "$worktree" "$archive_dir" "$admin_dir" || return 1
	# GH#43525: Codex archive identity bytes are kept as evidence, never restored.
	python3 "${SCRIPT_DIR}/worktree_archive_codex_identity.py" capture "$worktree" "$archive_dir" "$admin_dir" || return 1
	return 0
}

bind_archive_identity() {
	local archive_dir="$1" fingerprint_after="$2"
	python3 "${SCRIPT_DIR}/worktree_archive_codex_identity.py" bind "$archive_dir" "$fingerprint_after" || return 1
	python3 "${SCRIPT_DIR}/worktree_archive_runtime_config.py" bind "$archive_dir" "$fingerprint_after" || return 1
	return 0
}

capture_archive_payload() {
	local worktree="$1" archive_dir="$2" head_sha="$3" base_sha="$4"
	local failure_log="$5" remote_state="${6:-unknown}" admin_dir="${7:-}"
	local fingerprint="$8" commit_count
	[[ -n "$admin_dir" ]] || admin_dir=$(git -C "$worktree" rev-parse --absolute-git-dir) || return 1
	if [[ -e "$admin_dir/MERGE_HEAD" ]]; then
		: >"$archive_dir/diff.patch"
		: >"$archive_dir/staged.patch"
		python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" merge-capture "$worktree" "$archive_dir" || return 1
	else
		# diff must not refresh the source index while capturing it.
		python3 "${SCRIPT_DIR}/worktree_archive_deletions.py" capture "$worktree" "$archive_dir" || return 1
		commit_count=$(git -C "$worktree" rev-list --count "${base_sha}..${head_sha}") || return 1
		# A published head is already reachable from origin: no bundle.
		if [[ "$commit_count" -gt 0 && "$remote_state" != "$REMOTE_STATE_PUBLISHED" ]]; then
			git -C "$worktree" bundle create "$archive_dir/commits.bundle" HEAD "^${base_sha}" || return 1
		fi
		# Both reuse the admin dir resolved above instead of another rev-parse.
		python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" auto-merge-capture "$worktree" "$archive_dir" "$base_sha" "$admin_dir" || return 1
		capture_archive_identity "$worktree" "$archive_dir" "$admin_dir" || return 1
	fi
	capture_untracked "$worktree" "$archive_dir" 0 "$fingerprint" || return 1
	if [[ -n "$failure_log" ]]; then
		[[ -f "$failure_log" ]] || { die "failure log does not exist"; return 1; }
		python3 - "$failure_log" "$archive_dir/failure.log" <<'PY'
import pathlib
import sys
source = pathlib.Path(sys.argv[1])
target = pathlib.Path(sys.argv[2])
with source.open("rb") as handle:
    handle.seek(max(0, source.stat().st_size - 262144))
    target.write_bytes(handle.read())
PY
	fi
	return 0
}

# GH#36564: reserve the maximum untracked payload, tracked patches and estimated
# Git payload before allocating. Commit estimation failure (old Git) is not a refusal.
# Python decimal integers avoid Bash octal parsing and signed overflow.
archive_capacity_check() {
	local worktree="$1" output_root="$2" head_sha="$3" base_sha="$4" remote_state="${5:-unknown}"
	local reserve="${AIDEVOPS_WORKTREE_ARCHIVE_RESERVE_BYTES:-536870912}"
	local estimate=""
	if [[ "$remote_state" == "$REMOTE_STATE_PUBLISHED" ]]; then
		estimate=0 # GH#36607: published commits are not bundled.
	else
		estimate=$(git -C "$worktree" rev-list --objects --disk-usage "$head_sha" "^${base_sha}" 2>/dev/null) || estimate=0
	fi
	python3 - "$output_root" "$estimate" "$reserve" "$MAX_UNTRACKED_BYTES" "$worktree" "$SCRIPT_DIR" <<'PY'
import pathlib
import re
import shutil
import subprocess
import sys

sys.path.insert(0, sys.argv[6])
from worktree_archive_deletions import OPTIONS

def decimal(value):
    if not re.fullmatch(r"[0-9]+", value):
        raise ValueError("invalid capacity operand")
    return int(value, 10)

try:
    estimate, reserve, untracked = map(decimal, sys.argv[2:5])
    path = pathlib.Path(sys.argv[1]).absolute()
    while not path.exists():
        path = path.parent
    free = decimal(str(shutil.disk_usage(path).free))
    for flags in (("--cached",), ()):
        # Sizing must not refresh the source's cached index stats.
        command = ("git", "-c", "diff.autoRefreshIndex=false", "-C", sys.argv[5], "diff", *flags, *OPTIONS, "--diff-filter=d")
        with subprocess.Popen(command, stdout=subprocess.PIPE) as process:
            for chunk in iter(lambda: process.stdout.read(65536), b""):
                estimate += len(chunk)
            if process.wait() != 0:
                raise ValueError("patch estimate failed")
except (OSError, ValueError):
    raise SystemExit("Error: archive capacity unavailable") from None
estimate += untracked
if estimate + reserve > free:
    raise SystemExit(
        f"Error: producer:insufficient-capacity; estimate={estimate}; reserve={reserve}; "
        f"free={free}; no archive written; source retained")
PY
	return $?
}

# GH#36564: this invocation created archive_dir (mkdir without -p), so a
# failed capture owns it outright. It has no manifest or pin and can never be
# restored; keeping it only leaks disk on every refused cleanup attempt.
discard_failed_archive() {
	local archive_dir="$1"
	[[ -n "$archive_dir" && -d "$archive_dir" && ! -L "$archive_dir" ]] || return 0
	rm -rf -- "$archive_dir"
	return 0
}

archive_worktree() {
	local worktree="${1:-}"
	shift || true
	local repo="" issue="" unattributed="false" reason="" base_branch="" base_sha="" output_root="$ARCHIVE_ROOT" failure_log=""
	local created_at timestamp repo_path archive_dir branch head_sha default_branch remote_state dirty_state git_common_dir
	local fingerprint_before="" fingerprint_after="" bundle_commits=0
	local -x GIT_OPTIONAL_LOCKS=0
	[[ -n "$worktree" ]] || { usage >&2; return 1; }
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo) require_value "$1" "${2:-}" || return 1; repo="$2"; shift 2 ;;
		--issue) require_value "$1" "${2:-}" || return 1; issue="$2"; shift 2 ;;
		--unattributed) unattributed="true"; shift ;;
		--reason) require_value "$1" "${2:-}" || return 1; reason="$2"; shift 2 ;;
		--base-branch) require_value "$1" "${2:-}" || return 1; base_branch="$2"; shift 2 ;;
		--base-sha) require_value "$1" "${2:-}" || return 1; base_sha="$2"; shift 2 ;;
		--output-root) require_value "$1" "${2:-}" || return 1; output_root="$2"; shift 2 ;;
		--failure-log) require_value "$1" "${2:-}" || return 1; failure_log="$2"; shift 2 ;;
		--bundle-commits) bundle_commits=1; shift ;;
		--git-only) shift ;; # Compatibility alias; all new archives use the same path.
		*) die "unknown archive option: $1"; return 1 ;;
		esac
	done
	validate_repo "$repo" || return 1
	if [[ "$unattributed" == "true" ]]; then
		[[ -z "$issue" && "$reason" == "unattributed-worktree" ]] || { die "unattributed archive cannot have an issue"; return 1; }
		issue="unattributed"
	else
		validate_issue "$issue" || return 1
		[[ "$reason" == "failed-worker" || "$reason" == "post-pr-cleanup" ]] || { die "invalid archive reason"; return 1; }
	fi
	validate_branch "$base_branch" || return 1
	[[ -d "$worktree" ]] || { die "worktree does not exist: $worktree"; return 1; }
	# One spawn answers the work-tree check, the admin dir (whose MERGE_HEAD is
	# still tested live where needed) and the common dir (used once, for the manifest).
	# --absolute-git-dir is absolute before the --path-format switch.
	local inside_probe="" inside_state="" admin_dir="" probe_rest=""
	inside_probe=$(git -C "$worktree" rev-parse --is-inside-work-tree --absolute-git-dir --path-format=absolute --git-common-dir 2>/dev/null) || inside_probe=""
	inside_state=${inside_probe%%$'\n'*}
	[[ "$inside_state" =~ ^true$ ]] || { die "not a Git worktree: $worktree"; return 1; }
	probe_rest=${inside_probe#*$'\n'}
	admin_dir=${probe_rest%%$'\n'*}
	git_common_dir=${probe_rest#*$'\n'}
	# Exactly three lines: a newline inside either path must not shift the fields.
	[[ "$probe_rest" != "$inside_probe" && "$admin_dir" == /* && "$git_common_dir" == /* &&
		"$git_common_dir" != "$probe_rest" && "$git_common_dir" != *$'\n'* ]] || {
		die "cannot resolve git common dir: $worktree"
		return 1
	}
	worktree=$(cd "$worktree" && pwd -P) || return 1
	fingerprint_before=$(source_fingerprint "$worktree" 0 0 1) || { die "$FINGERPRINT_UNAVAILABLE"; return 1; }
	base_sha=$(resolve_base_sha "$worktree" "$base_branch" "$base_sha") || { die "cannot resolve base SHA"; return 1; }
	head_sha=$(git -C "$worktree" rev-parse HEAD) || return 1
	branch=$(git -C "$worktree" symbolic-ref --short -q HEAD 2>/dev/null || printf 'detached')
	default_branch=$(resolve_default_branch "$worktree" "$base_branch")
	remote_state=$(archive_remote_state "$worktree" "$head_sha" "$base_sha" "$admin_dir") || return 1
	# GH#38394: a published head's remote branch is deleted by the merge flow, so
	# --bundle-commits carries the commits and depends only on the base.
	if [[ "$bundle_commits" -eq 1 && "$remote_state" == "$REMOTE_STATE_PUBLISHED" ]]; then
		remote_state="bundled"
	fi
	dirty_state="clean"
	timestamp=$(timestamp_utc)
	created_at=$(iso_utc)
	repo_path="${repo//\//__}"
	archive_dir="${output_root%/}/${repo_path}/${issue}/${timestamp}"
	if [[ -e "$archive_dir" ]]; then archive_dir="${archive_dir}-$$"; fi
	archive_capacity_check "$worktree" "$output_root" "$head_sha" "$base_sha" "$remote_state" || return 1
	mkdir -p "${archive_dir%/*}" || return 1
	mkdir -m 700 "$archive_dir" || return 1
	capture_archive_payload "$worktree" "$archive_dir" "$head_sha" "$base_sha" "$failure_log" "$remote_state" "$admin_dir" "$fingerprint_before" || {
		discard_failed_archive "$archive_dir"
		return 1
	}
	if [[ -s "$archive_dir/staged.patch" || -s "$archive_dir/diff.patch" || -s "$archive_dir/untracked-files.txt" || -f "$archive_dir/merge-state-v1.json" || -f "$archive_dir/deletions-v1.json" ]]; then
		dirty_state="dirty"
	fi
	# GH#34943: a capture that raced a late writer is not a faithful copy.
	# Compare live diffs, not the saved patches: a late tracked write must fail.
	fingerprint_after=$(source_fingerprint "$worktree" 0 0 1) || {
		discard_failed_archive "$archive_dir"
		return 1
	}
	if [[ "$fingerprint_before" != "$fingerprint_after" ]]; then
		discard_failed_archive "$archive_dir"
		die "worktree changed during archive capture: $worktree"
		return 1
	fi
	bind_archive_identity "$archive_dir" "$fingerprint_after" || {
		discard_failed_archive "$archive_dir"
		return 1
	}
	write_manifest "$archive_dir" "$repo" "$issue" "$reason" "$created_at" "$worktree" "$branch" "$head_sha" "$base_branch" "$base_sha" "$default_branch" "$remote_state" "$dirty_state" "$git_common_dir" "$fingerprint_after" 0 0 0 1 || {
		discard_failed_archive "$archive_dir"
		return 1
	}
	printf '%s\n' "$archive_dir"
	return 0
}

verify_archive() {
	local archive_dir="$1"
	local verification_mode="${2:-full}"
	validate_archive_dir "$archive_dir" || return 1
	python3 - "$archive_dir" "$ARCHIVE_SCHEMA" "$SCRIPT_DIR" "$verification_mode" <<'PY'
import hashlib
import json
import pathlib
import posixpath
import subprocess
import sys
import tarfile
import tempfile

archive = pathlib.Path(sys.argv[1]).resolve()
manifest = json.loads((archive / 'manifest.json').read_text(encoding='utf-8'))
required = ('repo', 'issue', "reason", 'created_at', "source_worktree", "branch", "head_sha", "base_branch", "base_sha", "default_branch", "remote_branch_state", "dirty_state", 'artifacts', "restore_instructions")
if not isinstance(manifest, dict):
    raise SystemExit("manifest must be an object")
missing = [key for key in required if key not in manifest]
if manifest.get('schema') != sys.argv[2] or missing:
    raise SystemExit("invalid manifest schema or missing fields: " + ", ".join(missing))
sys.path.insert(0, sys.argv[3])
from worktree_archive_snapshot import archive_policies
capture_policy, policy = archive_policies(manifest)
artifacts = manifest['artifacts']
if not isinstance(artifacts, list) or not all(isinstance(item, dict) for item in artifacts):
    raise SystemExit("invalid artifact inventory")
names = [item.get('name') for item in artifacts]
mandatory = {'diff.patch', 'staged.patch', 'untracked-files.txt'}
allowed = mandatory | {'commits.bundle', 'untracked.tar.gz', 'failure.log'}
if 'deletion_policy' in manifest:
    if (manifest['deletion_policy'] != 'compact-v1' or capture_policy != 'git-only'
            or manifest.get('merge_policy') or policy is not None):
        raise SystemExit('unsupported deletion policy')
    mandatory.add('deletions-v1.json')
    allowed.add('deletions-v1.json')
if manifest.get('merge_policy') == 'structured-v1':
    mandatory.update({'merge-state-v1.json', 'commits.bundle'})
    allowed.update({'merge-state-v1.json', 'commits.bundle'})
    if (archive / 'diff.patch').stat().st_size or (archive / 'staged.patch').stat().st_size:
        raise SystemExit('merge archive cannot apply patches')
if manifest.get('source_fingerprint', {}).get('auto_merge') is not None:
    mandatory.add('auto-merge-v1.json')
    allowed.add('auto-merge-v1.json')
from worktree_archive_runtime_config import inventory as runtime_config  # GH#36883
mandatory |= runtime_config(archive, manifest, capture_policy); allowed |= mandatory
from worktree_archive_codex_identity import inventory as codex_identity  # GH#43525
mandatory |= codex_identity(archive, manifest, capture_policy); allowed |= mandatory
if capture_policy == 'git-only' and manifest.get('source_fingerprint', {}).get('schema') == 2:
    allowed.discard('untracked.tar.gz')
    if (archive / 'untracked-files.txt').stat().st_size:
        raise SystemExit('Git-only archive contains untracked paths')
if policy is not None:
    mandatory.add('git-admin.json')
    allowed.add('git-admin.json')
if (not all(isinstance(name, str) and name in allowed for name in names) or
        len(set(names)) != len(names) or not mandatory.issubset(names)):
    raise SystemExit("incomplete or unsafe artifact inventory")
actual = {path.name for path in archive.iterdir()}
if actual - {'manifest.json', '.aidevops-archive-pin'} != set(names):
    raise SystemExit("unlisted or missing archive contents")
if (archive / 'manifest.json').is_symlink():
    raise SystemExit("symlinked manifest")
for artifact in manifest['artifacts']:
    path = archive / artifact['name']
    if path.parent != archive or path.is_symlink() or not path.is_file():
        raise SystemExit("missing or unsafe artifact: " + artifact['name'])
    if path.stat().st_size != artifact["size"] or hashlib.sha256(path.read_bytes()).hexdigest() != artifact["sha256"]:
        raise SystemExit("artifact integrity mismatch: " + artifact['name'])
if sys.argv[4] == 'structural':
    # Retention identity check: proves a compact archive (never a full recovery
    # copy) without importing base objects; restorability is irrelevant to expiry.
    print(f"structure-verified {archive}")
    raise SystemExit(0)
if sys.argv[4] == 'local':
    from worktree_archive_local_verify import verify_local
    verify_local(archive, manifest)
else:
    from worktree_archive_snapshot import verify_git_objects
    verify_git_objects(archive, manifest)
if manifest.get('deletion_policy'):
    from worktree_archive_deletions import load
    load(archive)
payload = archive / "untracked.tar.gz"
if payload.exists():
    with tarfile.open(payload, "r:gz") as source:
        for member in source.getmembers():
            path = pathlib.PurePosixPath(member.name)
            link = pathlib.PurePosixPath(member.linkname) if member.issym() else None
            resolved_link = pathlib.PurePosixPath(posixpath.normpath(str(path.parent / link))) if link else None
            if (not path.parts or '.git' in path.parts or path.is_absolute() or ".." in path.parts or member.isdev() or
                    (link and link.is_absolute()) or
                    (resolved_link and ".." in resolved_link.parts)):
                raise SystemExit("unsafe untracked archive member")
from worktree_archive_snapshot import verify_untracked_payload
verify_untracked_payload(archive, manifest)
print(f"verified {archive}")
PY
	return $?
}

# Set by prepare_restore_repository: "--preserved" only when preparation imported
# this archive's complete bundle into the new target (GH#39560).
RESTORE_PRESERVED_OPTION=""

prepare_restore_repository() {
	local archive_dir="$1"
	local target="$2"
	local verification_copy="${3:-0}"
	local common_dir head_sha self_contained git_only restore_branch prepared=""
	RESTORE_PRESERVED_OPTION=""
	IFS=$'\t' read -r common_dir head_sha self_contained git_only < <(python3 - "$archive_dir/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding='utf-8'))
print(m.get('source_git_common_dir', ""), m["head_sha"],
      int(m.get('self_contained') is True), int(m.get('capture_policy') == 'git-only'), sep=chr(9))
PY
	)
	# `exec` keeps each preparation step a direct child of this shell, so the
	# creation receipt's owner (its getppid) stays this live helper process.
	if [[ "$git_only" -eq 1 && "$verification_copy" -eq 2 ]]; then
		# Same registered creation primitive as ordinary recovery, with an explicit
		# purpose and detached HEAD; no issue claim or dependency bootstrap.
		prepared=$(exec python3 "${SCRIPT_DIR}/worktree_archive_restore.py" "$archive_dir" "$target" --verification-copy) || return 1
	elif [[ "$git_only" -eq 1 && ( "$self_contained" -eq 1 || "$verification_copy" -eq 1 ) ]]; then
		prepared=$(exec python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" admin-prepare-restore "$archive_dir" "$target") || return 1
	elif [[ "$git_only" -eq 1 ]]; then
		prepared=$(exec python3 "${SCRIPT_DIR}/worktree_archive_restore.py" "$archive_dir" "$target") || return 1
	elif [[ "$self_contained" -eq 1 ]]; then
		git -c gc.auto=0 -c maintenance.auto=false -c core.hooksPath=/dev/null \
			clone --quiet --no-checkout -- "$archive_dir/commits.bundle" "$target" || return 1
		git -C "$target" -c core.hooksPath=/dev/null checkout --quiet --detach "$head_sha" || return 1
	elif [[ -f "$archive_dir/git-admin.json" ]]; then
		prepared=$(exec python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" admin-prepare-restore "$archive_dir" "$target") || return 1
	else
		[[ -d "$common_dir" ]] || { die "source Git repository is unavailable: $common_dir"; return 1; }
		if [[ -f "$archive_dir/commits.bundle" ]]; then
			git --git-dir="$common_dir" fetch "$archive_dir/commits.bundle" HEAD >/dev/null || return 1
		fi
		restore_branch="archive-restore-$(date -u '+%Y%m%d%H%M%S')-$$"
		(
			# shellcheck source=shared-worktree-create.sh
			source "${SCRIPT_DIR}/shared-worktree-create.sh" || exit 1
			worktree_create_registered "$common_dir" "$target" "$head_sha" -b "$restore_branch"
		) >/dev/null || return 1
	fi
	# Later steps skip only the repeat import into this same new target; their
	# object-closure checks still run. Anything else keeps the full import.
	if [[ "$prepared" == "aidevops-archive-preservation-imported" ]]; then
		RESTORE_PRESERVED_OPTION="--preserved"
	fi
	return 0
}

restore_untracked_payload() {
	local archive_dir="$1"
	local target="$2"
	if [[ -f "$archive_dir/untracked.tar.gz" ]]; then
		python3 - "$archive_dir/untracked.tar.gz" "$target" "$SCRIPT_DIR" <<'PY' || return 1
import pathlib
import os
import posixpath
import shutil
import stat
import sys
import tarfile
source = pathlib.Path(sys.argv[1])
target = pathlib.Path(sys.argv[2]).resolve()
sys.path.insert(0, sys.argv[3])
from worktree_archive_untracked import restore_symlink

def open_parent(parts):
    descriptor = os.open(target, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for name in parts:
            try:
                os.mkdir(name, dir_fd=descriptor)
            except FileExistsError:
                pass
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise

created_regular = set()
with tarfile.open(source, "r:gz") as payload:
    for member in payload.getmembers():
        path = pathlib.PurePosixPath(member.name)
        link = pathlib.PurePosixPath(member.linkname) if member.issym() else None
        resolved_link = pathlib.PurePosixPath(posixpath.normpath(str(path.parent / link))) if link else None
        if (not path.parts or '.git' in path.parts or
                path.is_absolute() or ".." in path.parts or member.isdev() or
                (link and link.is_absolute()) or
                (resolved_link and ".." in resolved_link.parts)):
            raise SystemExit("unsafe untracked archive member")
        parent = open_parent(path.parts[:-1])
        try:
            name = path.parts[-1]
            if member.isdir():
                os.mkdir(name, dir_fd=parent)
            elif member.issym():
                restore_symlink(member, parent, name)
            elif member.islnk():
                if member.linkname not in created_regular:
                    raise SystemExit("hard link target is not a restored payload file")
                original = pathlib.PurePosixPath(member.linkname)
                source_parent = open_parent(original.parts[:-1])
                try:
                    observed = os.stat(original.name, dir_fd=source_parent, follow_symlinks=False)
                    if not stat.S_ISREG(observed.st_mode):
                        raise SystemExit("hard link target changed")
                    os.link(original.name, name, src_dir_fd=source_parent,
                            dst_dir_fd=parent, follow_symlinks=False)
                finally:
                    os.close(source_parent)
            elif member.isfile():
                source_file = payload.extractfile(member)
                if source_file is None:
                    raise SystemExit("missing untracked file payload")
                descriptor = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                                     os.O_NOFOLLOW, 0o600, dir_fd=parent)
                with os.fdopen(descriptor, 'wb') as output:
                    shutil.copyfileobj(source_file, output)
                    output.flush()
                    os.fchmod(output.fileno(), member.mode & 0o7777)
                created_regular.add(member.name)
            else:
                raise SystemExit("unsupported untracked archive member")
        finally:
            os.close(parent)
PY
	fi
	return 0
}

restore_archive() {
	local archive_dir="${1:-}"
	shift || true
	local target="" verification_copy=0
	validate_archive_dir "$archive_dir" || return 1
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--target) require_value "$1" "${2:-}" || return 1; target="$2"; shift 2 ;;
		--verification-copy) verification_copy=1; shift ;;
		--registered-verification-copy) verification_copy=2; shift ;;
		*) die "unknown restore option: $1"; return 1 ;;
		esac
	done
	[[ -n "$target" && ! -e "$target" ]] || { die "restore target must not exist"; return 1; }
	verify_archive "$archive_dir" >/dev/null || return 1
	prepare_restore_repository "$archive_dir" "$target" "$verification_copy" || return 1
	if [[ -f "$archive_dir/merge-state-v1.json" ]]; then
		python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" merge-restore "$target" "$archive_dir" \
			${RESTORE_PRESERVED_OPTION:+"$RESTORE_PRESERVED_OPTION"} || return 1
	fi
	python3 "${SCRIPT_DIR}/worktree_archive_deletions.py" restore "$target" "$archive_dir" staged || return 1
	if [[ -s "$archive_dir/staged.patch" ]]; then git -C "$target" apply --index "$archive_dir/staged.patch" || return 1; fi
	python3 "${SCRIPT_DIR}/worktree_archive_deletions.py" restore "$target" "$archive_dir" unstaged || return 1
	if [[ -s "$archive_dir/diff.patch" ]]; then git -C "$target" apply "$archive_dir/diff.patch" || return 1; fi
	restore_untracked_payload "$archive_dir" "$target" || return 1
	if [[ -f "$archive_dir/git-admin.json" ]]; then
		python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" admin-restore "$target" "$archive_dir" \
			${RESTORE_PRESERVED_OPTION:+"$RESTORE_PRESERVED_OPTION"} || return 1
	fi
	python3 "${SCRIPT_DIR}/worktree_archive_snapshot.py" auto-merge-restore "$target" "$archive_dir" \
		${RESTORE_PRESERVED_OPTION:+"$RESTORE_PRESERVED_OPTION"} || return 1
	python3 "${SCRIPT_DIR}/worktree_archive_runtime_config.py" restore-sparse "$target" "$archive_dir" || return 1
	python3 "${SCRIPT_DIR}/worktree_archive_runtime_config.py" restore-note "$archive_dir" || return 1
	printf '%s\n' "$target"
	return 0
}

list_archives() {
	local repo="" issue="" output_root="$ARCHIVE_ROOT"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo) require_value "$1" "${2:-}" || return 1; repo="$2"; shift 2 ;;
		--issue) require_value "$1" "${2:-}" || return 1; issue="$2"; shift 2 ;;
		--output-root) require_value "$1" "${2:-}" || return 1; output_root="$2"; shift 2 ;;
		*) die "unknown list option: $1"; return 1 ;;
		esac
	done
	[[ -z "$repo" ]] || validate_repo "$repo" || return 1
	[[ -z "$issue" ]] || validate_issue "$issue" || return 1
	python3 - "$output_root" "$repo" "$issue" "$ARCHIVE_SCHEMA" <<'PY'
import json
import pathlib
import re
import sys
root = pathlib.Path(sys.argv[1])
repo_filter, issue_filter, schema = sys.argv[2:]
if root.is_dir():
    candidates = list(root.glob("*/*/*/manifest.json"))
    candidates.extend(root.glob(".producer-archives/*/*/*/*/manifest.json"))
    for manifest_path in sorted(candidates):
        parts = manifest_path.relative_to(root).parts
        if len(parts) == 4:
            if parts[0].startswith('.'):
                continue
        elif len(parts) != 6 or parts[0] != '.producer-archives' or not re.fullmatch(r'[0-9a-f]{64}', parts[1]):
            continue
        if any(root.joinpath(*parts[:n]).is_symlink() for n in range(1, len(parts) + 1)):
            continue
        if not manifest_path.is_file():
            continue
        try:
            manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            continue
        if not isinstance(manifest, dict) or manifest.get('schema') != schema:
            continue
        repo = manifest.get('repo')
        issue = manifest.get('issue')
        if not isinstance(repo, str) or not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo):
            continue
        if issue is not None and (type(issue) is not int or issue < 1):
            continue
        if parts[-4] != repo.replace('/', '__'):
            continue
        if parts[-3] != ('unattributed' if issue is None else str(issue)):
            continue
        if repo_filter and manifest.get('repo') != repo_filter:
            continue
        if issue_filter and str(manifest.get('issue')) != issue_filter:
            continue
        print(f"{manifest.get('created_at', '-')}\t{manifest.get('repo', '-')}#{manifest.get('issue', '-')}\t{manifest.get('reason', '-')}\t{manifest_path.parent}")
PY
	return $?
}

prune_archives() {
	local older_than="" max_total="" mode="" output_root="$ARCHIVE_ROOT" budget="0" producer_ttl="30"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--older-than) require_value "$1" "${2:-}" || return 1; older_than="$2"; shift 2 ;;
		--producer-ttl-days) producer_ttl="${2:-}"; shift; shift || true ;;
		--budget-seconds) budget="${2:-}"; shift; shift || true ;;
		--max-total-size) require_value "$1" "${2:-}" || return 1; max_total="$2"; shift 2 ;;
		--dry-run) [[ -z "$mode" ]] || { die "choose only one prune mode"; return 1; }; mode="dry-run"; shift ;;
		--apply) [[ -z "$mode" ]] || { die "choose only one prune mode"; return 1; }; mode="apply"; shift ;;
		--output-root) require_value "$1" "${2:-}" || return 1; output_root="$2"; shift 2 ;;
		*) die "unknown prune option: $1"; return 1 ;;
		esac
	done
	[[ "$older_than" =~ ^[1-9][0-9]*d$ ]] || { die "--older-than must use positive day syntax such as 14d"; return 1; }
	[[ "$max_total" =~ ^[1-9][0-9]*([KMGTP])?$ ]] || { die "invalid --max-total-size"; return 1; }
	[[ -n "$mode" ]] || { die "prune requires --dry-run or --apply"; return 1; }
	[[ "$budget" =~ ^[0-9]+$ ]] || { die "--budget-seconds must be a non-negative integer"; return 1; }
	[[ "$producer_ttl" =~ ^[1-9][0-9]*$ ]] || { die "--producer-ttl-days must be a positive integer"; return 1; }
	python3 "${SCRIPT_DIR}/worktree_archive_prune.py" "$output_root" "${older_than%d}" \
		"$max_total" "$mode" "${SCRIPT_DIR}/worktree-archive-helper.sh" "$budget" "$producer_ttl"
	return $?
}

# GH#42539: prune expired refs/aidevops/wip-base pins (CAS delete, fail closed).
prune_wip_base() {
	local repo="" state_dir="" mode="" output_root="$ARCHIVE_ROOT"
	local option="" expect=""
	for option in "$@"; do
		case "$expect" in
		repo) repo="$option"; expect=""; continue ;;
		state) state_dir="$option"; expect=""; continue ;;
		output-root) output_root="$option"; expect=""; continue ;;
		esac
		case "$option" in
		--dry-run | --apply)
			[[ -z "$mode" ]] || { die "choose one wip-base mode"; return 1; }
			mode="${option#--}"
			;;
		--repo) expect="repo" ;;
		--state-dir) expect="state" ;;
		--output-root) expect="output-root" ;;
		*) die "unknown prune-wip-base option: ${option}"; return 1 ;;
		esac
	done
	[[ -z "$expect" ]] || { die "prune-wip-base option requires a value"; return 1; }
	[[ -n "$repo" && -n "$state_dir" ]] || { die "prune-wip-base requires --repo and --state-dir"; return 1; }
	[[ -n "$mode" ]] || { die "prune-wip-base requires --dry-run or --apply"; return 1; }
	python3 "${SCRIPT_DIR}/worktree_wip_base_prune.py" "$repo" "$output_root" "$state_dir" "$mode"
	return $?
}

# GH#36607: one-time cleanup of partial producer captures leaked by earlier
# versions. Removes only manifest-less, unpinned <repo>/<issue>/<stamp>
# directories of reserved/capturing reservations whose source is intact,
# rechecked under each producer operation lock. Dry-run lists candidates.
sweep_partials() {
	local mode="" output_root="$ARCHIVE_ROOT" option="" expect_root=0
	for option in "$@"; do
		if [[ "$expect_root" -eq 1 ]]; then
			output_root="$option"
			expect_root=0
			continue
		fi
		case "$option" in
		--dry-run | --apply)
			[[ -z "$mode" ]] || { die "choose only one sweep mode"; return 1; }
			mode="${option#--}"
			;;
		--output-root) expect_root=1 ;;
		*) die "unknown sweep-partials option: $option"; return 1 ;;
		esac
	done
	[[ "$expect_root" -eq 0 && -n "$output_root" ]] || { die "--output-root requires a value"; return 1; }
	[[ -n "$mode" ]] || { die "sweep-partials requires --dry-run or --apply"; return 1; }
	[[ "$output_root" == /* ]] || { die "--output-root must be absolute"; return 1; }
	python3 "${SCRIPT_DIR}/worktree_recovery_producer.py" sweep-partials "$output_root" "$mode"
	return $?
}

# GH#41661: reclaim .restore-* slots left by canonical restore proofs that died
# before cleanup, through the proof's own fail-closed rules and under each
# producer operation lock (busy transactions are skipped). Dry-run lists
# candidates; apply re-verifies every slot and retains any it cannot prove.
sweep_restore_slots() {
	local mode="" output_root="$ARCHIVE_ROOT" budget="0" option="" expect=""
	for option in "$@"; do
		case "$expect" in
		root) output_root="$option"; expect=""; continue ;;
		budget) budget="$option"; expect=""; continue ;;
		esac
		case "$option" in
		--dry-run | --apply)
			[[ -z "$mode" ]] || { die "choose only one sweep mode"; return 1; }
			mode="${option#--}"
			;;
		--output-root) expect="root" ;;
		--budget-seconds) expect="budget" ;;
		*) die "unknown sweep-restore-slots option: $option"; return 1 ;;
		esac
	done
	[[ "$expect" != "root" ]] || { die "--output-root requires a value"; return 1; }
	[[ "$expect" != "budget" ]] || { die "--budget-seconds requires a value"; return 1; }
	[[ -n "$mode" ]] || { die "sweep-restore-slots requires --dry-run or --apply"; return 1; }
	[[ "$output_root" == /* ]] || { die "--output-root must be absolute"; return 1; }
	[[ "$budget" =~ ^[0-9]+$ ]] || { die "--budget-seconds must be a whole number"; return 1; }
	python3 "${SCRIPT_DIR}/worktree_recovery_producer.py" sweep-restore-slots "$output_root" "$mode" "$budget"
	return $?
}

# Verification scratch is derived data: reclaim dead copies regardless of the
# archive retention mode. Live (flock-held) scratch is never touched.
# Orphaned restore-proof slots are derived scratch too (GH#41661); their pass
# stops within 30 s of the caller's 60 s backstop and resumes next pass.
sweep_scratch() {
	local rc=0
	python3 "${SCRIPT_DIR}/worktree_archive_scratch.py" sweep "$ARCHIVE_ROOT" || rc=$?
	if [[ "$ARCHIVE_ROOT" == /* ]]; then
		python3 "${SCRIPT_DIR}/worktree_recovery_producer.py" sweep-restore-slots "$ARCHIVE_ROOT" apply 30 ||
			printf 'restore-slot sweep retained slots (reasons above); retrying next pass\n' >&2
	fi
	# GH#41680: bounded prune of legacy creation rows for removed worktrees.
	python3 "${SCRIPT_DIR}/worktree_archive_registration.py" prune-legacy 20 ||
		printf 'legacy creation-row prune retained rows (reasons above); retrying next pass\n' >&2
	return "$rc"
}

main() {
	local command="${1:-help}"
	shift || true
	case "$command" in
	archive) archive_worktree "$@" ;;
	restore) restore_archive "$@" ;;
	list) list_archives "$@" ;;
	verify) [[ $# -eq 1 ]] || { usage >&2; return 1; }; verify_archive "$1" ;;
	verify-local) [[ $# -eq 1 ]] || { usage >&2; return 1; }; verify_archive "$@" local ;;
	verify-structure) [[ $# -eq 1 ]] || { usage >&2; return 1; }; verify_archive "$@" structural ;;
	source-matches) [[ $# -eq 2 ]] || { usage >&2; return 1; }; source_matches "$@" ;;
	prune) prune_archives "$@" ;;
	prune-wip-base) prune_wip_base "$@" ;;
	sweep-scratch) [[ $# -eq 0 ]] || { usage >&2; return 1; }; sweep_scratch ;;
	sweep-partials) sweep_partials "$@" ;;
	sweep-restore-slots) sweep_restore_slots "$@" ;;
	help|-h|--help) usage ;;
	*) usage >&2; return 1 ;;
	esac
	return $?
}

main "$@"
