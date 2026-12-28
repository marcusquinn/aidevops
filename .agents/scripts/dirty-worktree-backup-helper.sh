#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

# The explicit repository owns all reads, temporary indexes and backup refs.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
	GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
if [[ -f "${SCRIPT_DIR}/portable-stat.sh" ]]; then
	# shellcheck source=portable-stat.sh
	source "${SCRIPT_DIR}/portable-stat.sh"
fi

BACKUP_ROOT="${AIDEVOPS_DIRTY_BACKUP_ROOT:-${HOME}/.aidevops/.agent-workspace/tmp/dirty-main-backups}"
DEFAULT_RETENTION_DAYS="${AIDEVOPS_DIRTY_BACKUP_RETENTION_DAYS:-30}"
REAL_GIT="${AIDEVOPS_REAL_GIT_BIN:-aidevops-native-git-not-found}"
BACKUP_SCHEMA="dirty-worktree-backup-v3"
NESTED_BACKUP_SCHEMA="dirty-worktree-backup-v4"
LEGACY_BACKUP_SCHEMA="dirty-worktree-backup-v2"
UNTRACKED_LIST_NAME="untracked-files.nul"
MAX_UNTRACKED_FILES="${AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES:-10000}"
MAX_UNTRACKED_BYTES="${AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_BYTES:-1073741824}"

CAPTURE_HEAD=""
CAPTURE_BRANCH=""
CAPTURE_INDEX_TREE=""
CAPTURE_WORKTREE_TREE=""
CAPTURE_STATUS_HASH=""
CAPTURE_UNTRACKED_HASH=""
CAPTURE_FINGERPRINT=""

usage() {
	cat <<'USAGE'
Usage: dirty-worktree-backup-helper.sh <command> [options]

Commands:
  backup [--repo PATH] [--reason TEXT] [--pr N] [--issue N] [--session KEY]
         [--task ID] [--operation-id ID] [--machine]
      Preserve tracked, staged, and untracked state without changing the worktree.
  verify --repo PATH --backup ID
      Verify hashes, Git objects, and the stable backup ref.
  matches --repo PATH --backup ID
      Verify that the current worktree still byte-matches a backup.
  clean --repo PATH --backup ID --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP
      Transactionally remove only state that exactly matches the verified backup.
  recover-clean --repo PATH --backup ID --confirm RECOVER_DIRTY_WORKTREE_CLEAN
      Resume rollback after an interrupted clean, restoring the pre-clean state.
  restore --repo PATH --backup ID --confirm RESTORE_DIRTY_WORKTREE_BACKUP
      Restore the original HEAD, index, worktree, and untracked state. This is a
      full pre-operation rollback: it also rewinds the branch to the captured
      HEAD. Untracked files already reinstated from the same backup are accepted.
  acknowledge --backup ID --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP
      Mark an open backup eligible for retention pruning.
  list
      List recorded dirty-worktree backups.
  prune [--dry-run] [--force] [--retention-days N]
      Remove only acknowledged/restored backups that are terminal or stale.
      Dry-run is the default; --dry-run always overrides --force.
      --force also removes stale .capture.*/.verify.* scratch directories.
  delete --backup ID --confirm DELETE_DIRTY_WORKTREE_BACKUP [--dry-run]
      Remove one acknowledged/restored backup (no .keep marker) by ID.
  orphans [--repo PATH] [--dry-run]
      List backup refs whose backup directory (manifest.tsv) no longer exists.
  delete-orphan --repo PATH --ref REF --confirm DELETE_ORPHAN_DIRTY_BACKUP_REF
      Compare-and-delete one orphan backup ref. Confirmation may be omitted only
      when the snapshot adds nothing but zero-byte untracked files.

Environment:
  AIDEVOPS_DIRTY_BACKUP_ROOT            Override backup directory.
  AIDEVOPS_DIRTY_BACKUP_RETENTION_DAYS Override stale-backup retention (default: 30).
  AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES Maximum captured paths (default: 10000).
  AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_BYTES Maximum captured payload bytes (default: 1 GiB).
USAGE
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

safe_slug() {
	local raw="$1"
	printf '%s' "$raw" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-' | cut -c 1-80
	return 0
}

hash_file() {
	local file_path="$1"
	python3 - "$file_path" <<'PY'
import hashlib
import pathlib
import sys

digest = hashlib.sha256()
with pathlib.Path(sys.argv[1]).open("rb") as handle:
    for block in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(block)
print(digest.hexdigest())
PY
	return $?
}

fingerprint_values() {
	local head_sha="$1"
	local index_tree="$2"
	local worktree_tree="$3"
	local status_hash="$4"
	local untracked_hash="$5"
	python3 - "$head_sha" "$index_tree" "$worktree_tree" "$status_hash" "$untracked_hash" <<'PY'
import hashlib
import sys

payload = "".join(f"{value}\n" for value in sys.argv[1:]).encode()
print(hashlib.sha256(payload).hexdigest())
PY
	return $?
}

legacy_fingerprint_values() {
	local head_sha="$1"
	local index_tree="$2"
	local worktree_tree="$3"
	local status_hash="$4"
	python3 - "$head_sha" "$index_tree" "$worktree_tree" "$status_hash" <<'PY'
import hashlib
import sys

payload = "".join(f"{value}\n" for value in sys.argv[1:]).encode()
print(hashlib.sha256(payload).hexdigest())
PY
	return $?
}

inventory_untracked_files() {
	local repo_path="$1"
	local capture_dir="$2"
	local visible_path="$capture_dir/untracked-visible.nul"
	local ignore_dirs_path="$capture_dir/untracked-ignore-dirs.nul"
	local combined_path="$capture_dir/untracked-combined.nul"
	local ignore_dir=""

	"$REAL_GIT" -C "$repo_path" ls-files --others --exclude-standard -z >"$visible_path" || return 1
	python3 - "$visible_path" "$ignore_dirs_path" 2>/dev/null <<'PY'
import pathlib
import sys

paths = pathlib.Path(sys.argv[1]).read_bytes().split(b"\0")
directories = {
    raw.rpartition(b"/")[0] or b"."
    for raw in paths
    if raw and raw.rpartition(b"/")[2] == b".gitignore"
}
pathlib.Path(sys.argv[2]).write_bytes(b"".join(path + b"\0" for path in sorted(directories)))
PY
	cp "$visible_path" "$combined_path" || return 1
	while IFS= read -r -d '' ignore_dir; do
		"$REAL_GIT" -C "$repo_path" ls-files --others --ignored --exclude-standard -z -- "$ignore_dir" \
			>>"$combined_path" || return 1
	done <"$ignore_dirs_path"
	python3 - "$combined_path" "$capture_dir/$UNTRACKED_LIST_NAME" "$capture_dir/nested-roots.nul" <<'PY'
import pathlib
import sys

source = pathlib.Path(sys.argv[1]).read_bytes().split(b"\0")
paths = set()
roots = set()
for raw in source:
    if not raw:
        continue
    path = pathlib.PurePosixPath(raw.decode("utf-8", "surrogateescape"))
    if path.is_absolute() or ".." in path.parts:
        raise SystemExit("invalid combined inventory")
    if raw.endswith(b"/"):
        roots.add(raw[:-1])
    else:
        paths.add(raw)
for target, entries in ((sys.argv[2], paths), (sys.argv[3], roots)):
    if entries or target == sys.argv[2]:
        pathlib.Path(target).write_bytes(b"".join(path + b"\0" for path in sorted(entries)))
PY
	return $?
}

backup_clean_state() {
	local repo_path="$1"
	local backup_dir="$2"
	local status=""
	if [[ -s "$backup_dir/nested-roots.nul" ]]; then
		python3 "$SCRIPT_DIR/dirty_worktree_nested.py" clean "$REAL_GIT" "$repo_path" "$backup_dir" || return 1
	else
		status=$(repo_status "$repo_path") || return 1
		[[ -z "$status" ]] || return 1
	fi
	return 0
}

hash_untracked_payload() {
	local payload_root="$1"
	local nul_path="$2"
	python3 - "$payload_root" "$nul_path" "$MAX_UNTRACKED_FILES" "$MAX_UNTRACKED_BYTES" 2>/dev/null <<'PY'
import hashlib
import os
import pathlib
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
paths = pathlib.Path(sys.argv[2]).read_bytes().split(b"\0")
max_files = int(sys.argv[3])
max_bytes = int(sys.argv[4])
digest = hashlib.sha256()
backup = root.parent
roots = backup / "nested-roots.nul"
if roots.exists():
    digest.update(b"nested-v4\0")
    for target in (roots, backup / "nested.tar"):
        info = target.lstat()
        if not stat.S_ISREG(info.st_mode) or not info.st_size:
            raise SystemExit("invalid nested backup")
        digest.update(info.st_size.to_bytes(8, "big"))
        with target.open("rb") as handle:
            for block in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(block)
count = 0
total = 0
for raw in paths:
    if not raw:
        continue
    relative = pathlib.Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit("invalid payload inventory")
    parent = (root / relative.parent).resolve(strict=False)
    if os.path.commonpath((str(root), str(parent))) != str(root):
        raise SystemExit("untracked inventory escaped repository")
    target = parent / relative.name
    metadata = target.lstat()
    if stat.S_ISLNK(metadata.st_mode):
        kind = b"l"
        payload = os.fsencode(os.readlink(target))
    elif stat.S_ISREG(metadata.st_mode):
        kind = b"f"
        payload = None
    else:
        raise SystemExit("unsupported untracked file type")
    count += 1
    size = len(payload) if payload is not None else metadata.st_size
    total += size
    if count > max_files or total > max_bytes:
        raise SystemExit("untracked backup inventory exceeds configured limit")
    digest.update(len(raw).to_bytes(8, "big"))
    digest.update(raw)
    digest.update(kind)
    digest.update(stat.S_IMODE(metadata.st_mode).to_bytes(4, "big"))
    digest.update(size.to_bytes(8, "big"))
    if payload is not None:
        digest.update(payload)
    else:
        with target.open("rb") as handle:
            for block in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(block)
print(digest.hexdigest())
PY
	return $?
}

manifest_write() {
	local manifest_path="$1"
	local key="$2"
	local value="$3"
	value="${value//$'\t'/ }"
	value="${value//$'\n'/ }"
	value="${value//$'\r'/ }"
	printf '%s\t%s\n' "$key" "$value" >>"$manifest_path"
	return 0
}

manifest_value() {
	local manifest_path="$1"
	local key="$2"
	awk -F '\t' -v wanted="$key" '$1 == wanted { print substr($0, length($1) + 2); exit }' "$manifest_path" 2>/dev/null || true
	return 0
}

manifest_set() {
	local manifest_path="$1"
	local key="$2"
	local value="$3"
	local temp_path="${manifest_path}.tmp.$$"
	awk -F '\t' -v wanted="$key" -v replacement="$value" '
		BEGIN { found = 0 }
		$1 == wanted { print wanted "\t" replacement; found = 1; next }
		{ print }
		END { if (!found) print wanted "\t" replacement }
	' "$manifest_path" >"$temp_path" || return 1
	mv "$temp_path" "$manifest_path" || return 1
	return 0
}

repo_slug_from_remote() {
	local repo_path="$1"
	local remote_url=""
	remote_url=$("$REAL_GIT" -C "$repo_path" remote get-url origin 2>/dev/null || true)
	remote_url=${remote_url%.git}
	case "$remote_url" in
	https://github.com/*/*)
		printf '%s\n' "${remote_url#https://github.com/}"
		return 0
		;;
	git@github.com:*/*)
		printf '%s\n' "${remote_url#git@github.com:}"
		return 0
		;;
	esac
	return 1
}

repo_status() {
	local repo_path="$1"
	"$REAL_GIT" -C "$repo_path" status --porcelain=v1 --untracked-files=normal 2>/dev/null
	return $?
}

resolve_repo_path() {
	local repo_path="$1"
	[[ -n "$repo_path" && -d "$repo_path" ]] || return 1
	(cd "$repo_path" && pwd -P) || return 1
	return 0
}

# GH#40957: a repository moved behind a symlink keeps its old path in the
# manifest. Accept the recorded path when it resolves to the same physical
# repository; verify_backup_dir's ref, commit and tree checks still bind the
# backup to that repository's object database.
same_repo_path() {
	local recorded_path="$1"
	local resolved_repo="$2"
	local recorded_resolved=""
	[[ -n "$recorded_path" && -n "$resolved_repo" ]] || return 1
	[[ "$recorded_path" == "$resolved_repo" ]] && return 0
	# Manifests record absolute paths; never resolve one against the caller's cwd.
	[[ "$recorded_path" == /* ]] || return 1
	recorded_resolved=$(resolve_repo_path "$recorded_path" 2>/dev/null) || return 1
	[[ "$recorded_resolved" == "$resolved_repo" ]] || return 1
	return 0
}

# Name the failing verification check on stderr instead of failing silently.
verify_fail() {
	local backup_dir="$1"
	local check="$2"
	print_error "Backup $(basename "$backup_dir") failed verification: ${check}"
	return 0
}

resolve_backup_dir() {
	local backup_id="$1"
	[[ -n "$backup_id" ]] || return 1
	[[ "$backup_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
	local backup_dir="${BACKUP_ROOT}/${backup_id}"
	[[ -d "$backup_dir" && -f "$backup_dir/manifest.tsv" ]] || return 1
	printf '%s\n' "$backup_dir"
	return 0
}

# GH#40967: newest open/acknowledged backup of the same repository, whose
# unchanged payload files a new capture may hard-link instead of copying.
# The glob never matches dot-prefixed .capture.*/.verify.* scratch directories.
find_payload_link_backup() {
	local repo_path="$1"
	local candidate="" state="" created_at="" best="" best_created=""
	[[ -d "$BACKUP_ROOT" ]] || return 1
	for candidate in "$BACKUP_ROOT"/*/; do
		candidate="${candidate%/}"
		[[ -f "$candidate/manifest.tsv" && -d "$candidate/untracked" ]] || continue
		state=$(manifest_value "$candidate/manifest.tsv" state)
		[[ "$state" == "open" || "$state" == "acknowledged" ]] || continue
		same_repo_path "$(manifest_value "$candidate/manifest.tsv" repo_path)" "$repo_path" || continue
		created_at=$(manifest_value "$candidate/manifest.tsv" created_at)
		[[ -z "$best" || "$created_at" > "$best_created" ]] || continue
		best="$candidate"
		best_created="$created_at"
	done
	[[ -n "$best" ]] || return 1
	printf '%s\n' "$best"
	return 0
}

copy_untracked_files() {
	local repo_path="$1"
	local backup_dir="$2"
	local link_root="${3:-}"
	local nul_path="$backup_dir"/"$UNTRACKED_LIST_NAME"
	python3 - "$repo_path" "$backup_dir/untracked" "$nul_path" "$MAX_UNTRACKED_FILES" "$MAX_UNTRACKED_BYTES" "$link_root" 2>/dev/null <<'PY'
import filecmp
import os
import pathlib
import shutil
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
destination = pathlib.Path(sys.argv[2]).resolve()
paths = pathlib.Path(sys.argv[3]).read_bytes().split(b"\0")
max_files = int(sys.argv[4])
max_bytes = int(sys.argv[5])
link_root = pathlib.Path(sys.argv[6]).resolve() if sys.argv[6] else None
destination_device = destination.stat().st_dev


def link_unchanged(source, metadata, relative, target):
    # Share an inode with the previous backup only for a byte-, size-, mode-
    # and mtime-identical regular file on the same device. Backups are never
    # modified after capture and restore copies out, so the shared inode stays
    # immutable. Any doubt or OSError (EXDEV, EMLINK, EPERM) means a full copy.
    if link_root is None:
        return False
    try:
        candidate_parent = (link_root / relative.parent).resolve(strict=True)
        if os.path.commonpath((str(link_root), str(candidate_parent))) != str(link_root):
            return False
        candidate = candidate_parent / relative.name
        candidate_meta = candidate.lstat()
        if (not stat.S_ISREG(candidate_meta.st_mode)
                or candidate_meta.st_dev != destination_device
                or candidate_meta.st_size != metadata.st_size
                or candidate_meta.st_mode != metadata.st_mode
                or candidate_meta.st_mtime_ns != metadata.st_mtime_ns):
            return False
        if not filecmp.cmp(source, candidate, shallow=False):
            return False
        os.link(candidate, target, follow_symlinks=False)
    except (OSError, NotImplementedError):
        return False
    return True


count = 0
total = 0
for raw in paths:
    if not raw:
        continue
    relative = pathlib.Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit("invalid copy inventory")
    source_parent = (root / relative.parent).resolve(strict=False)
    if os.path.commonpath((str(root), str(source_parent))) != str(root):
        raise SystemExit("untracked source escaped repository")
    source = source_parent / relative.name
    metadata = source.lstat()
    if not (stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode)):
        raise SystemExit("unsupported untracked file type")
    count += 1
    total += len(os.fsencode(os.readlink(source))) if source.is_symlink() else metadata.st_size
    if count > max_files or total > max_bytes:
        raise SystemExit("untracked backup inventory exceeds configured limit")
    target = destination / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    if source.is_symlink():
        target.symlink_to(os.readlink(source))
    elif not link_unchanged(source, metadata, relative, target):
        shutil.copy2(source, target, follow_symlinks=False)
PY
	return $?
}

capture_state() {
	local repo_path="$1"
	local capture_dir="$2"
	local index_path=""
	local temp_index="$capture_dir/worktree.index"
	local link_backup=""
	local -a stage_args=(-A -- .)

	mkdir -p "$capture_dir/untracked"
	CAPTURE_HEAD=$("$REAL_GIT" -C "$repo_path" rev-parse --verify 'HEAD^{commit}') || return 1
	CAPTURE_BRANCH=$("$REAL_GIT" -C "$repo_path" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
	[[ -n "$CAPTURE_BRANCH" ]] || CAPTURE_BRANCH="detached"
	CAPTURE_INDEX_TREE=$("$REAL_GIT" -C "$repo_path" write-tree) || return 1
	index_path=$("$REAL_GIT" -C "$repo_path" rev-parse --git-path index) || return 1
	[[ "$index_path" == /* ]] || index_path="$repo_path/$index_path"
	cp -p "$index_path" "$temp_index" || return 1
	# In v4 the filesystem payload owns all untracked data. Git only records
	# tracked edits: no unborn staging, gitlinks, or duplicate sibling writes.
	inventory_untracked_files "$repo_path" "$capture_dir" || return 1
	# No pathspec: an empty index has nothing matching "." for add -u.
	[[ ! -s "$capture_dir/nested-roots.nul" ]] || stage_args=(-u)
	GIT_INDEX_FILE="$temp_index" "$REAL_GIT" -C "$repo_path" add "${stage_args[@]}" || return 1
	CAPTURE_WORKTREE_TREE=$(GIT_INDEX_FILE="$temp_index" "$REAL_GIT" -C "$repo_path" write-tree) || return 1
	rm -f "$temp_index"

	"$REAL_GIT" -C "$repo_path" status --short --branch >"$capture_dir/git-status.txt"
	"$REAL_GIT" -C "$repo_path" status --porcelain=v1 -z >"$capture_dir/git-status.nul"
	"$REAL_GIT" -C "$repo_path" diff --binary >"$capture_dir/tracked.patch"
	"$REAL_GIT" -C "$repo_path" diff --cached --binary >"$capture_dir/staged.patch"
	link_backup=$(find_payload_link_backup "$repo_path" || true)
	copy_untracked_files "$repo_path" "$capture_dir" "${link_backup:+$link_backup/untracked}" || return 1
	if [[ -s "$capture_dir/nested-roots.nul" ]]; then
		python3 "$SCRIPT_DIR/dirty_worktree_nested.py" capture "$REAL_GIT" "$repo_path" "$capture_dir" "$CAPTURE_WORKTREE_TREE" || return 1
	fi
	CAPTURE_UNTRACKED_HASH=$(hash_untracked_payload "$capture_dir/untracked" \
		"$capture_dir/$UNTRACKED_LIST_NAME") || return 1
	CAPTURE_STATUS_HASH=$(hash_file "$capture_dir/git-status.nul") || return 1
	CAPTURE_FINGERPRINT=$(fingerprint_values "$CAPTURE_HEAD" "$CAPTURE_INDEX_TREE" \
		"$CAPTURE_WORKTREE_TREE" "$CAPTURE_STATUS_HASH" "$CAPTURE_UNTRACKED_HASH") || return 1
	return 0
}

create_snapshot_commits() {
	local repo_path="$1"
	local backup_ref="$2"
	local index_commit=""
	local worktree_commit=""
	local zero_sha="0000000000000000000000000000000000000000"
	local identity_name="aidevops recovery"
	local identity_email="recovery@localhost"

	index_commit=$(printf 'aidevops dirty backup index\n' |
		GIT_AUTHOR_NAME="$identity_name" GIT_AUTHOR_EMAIL="$identity_email" \
			GIT_COMMITTER_NAME="$identity_name" GIT_COMMITTER_EMAIL="$identity_email" \
			"$REAL_GIT" -C "$repo_path" commit-tree "$CAPTURE_INDEX_TREE" -p "$CAPTURE_HEAD") || return 1
	worktree_commit=$(printf 'aidevops dirty backup worktree\n' |
		GIT_AUTHOR_NAME="$identity_name" GIT_AUTHOR_EMAIL="$identity_email" \
			GIT_COMMITTER_NAME="$identity_name" GIT_COMMITTER_EMAIL="$identity_email" \
			"$REAL_GIT" -C "$repo_path" commit-tree "$CAPTURE_WORKTREE_TREE" -p "$index_commit") || return 1
	"$REAL_GIT" -C "$repo_path" update-ref "$backup_ref" "$worktree_commit" "$zero_sha" || return 1
	printf '%s\t%s\n' "$index_commit" "$worktree_commit"
	return 0
}

delete_backup_ref() {
	local repo_path="$1"
	local backup_ref="$2"
	local expected_commit="$3"
	"$REAL_GIT" -C "$repo_path" update-ref -d "$backup_ref" "$expected_commit" 2>/dev/null || true
	return 0
}

write_backup_manifest() {
	local manifest_path="$1"
	local repo_path="$2"
	local reason="$3"
	local pr_number="$4"
	local issue_number="$5"
	local session_key="$6"
	local task_id="$7"
	local backup_id="$8"
	local backup_ref="$9"
	local index_commit="${10}"
	local worktree_commit="${11}"
	local repo_slug=""
	local manifest_dir=""
	local created_at=""
	local tracked_patch_hash=""
	local staged_patch_hash=""
	local untracked_list_hash=""
	repo_slug=$(repo_slug_from_remote "$repo_path" || true)
	manifest_dir=$(dirname "$manifest_path") || return 1
	created_at=$(iso_utc) || return 1
	tracked_patch_hash=$(hash_file "$manifest_dir/tracked.patch") || return 1
	staged_patch_hash=$(hash_file "$manifest_dir/staged.patch") || return 1
	untracked_list_hash=$(hash_file "$manifest_dir"/"$UNTRACKED_LIST_NAME") || return 1

	: >"$manifest_path"
	local schema="$BACKUP_SCHEMA"
	[[ ! -s "$manifest_dir/nested-roots.nul" ]] || schema="$NESTED_BACKUP_SCHEMA"
	manifest_write "$manifest_path" schema "$schema"
	manifest_write "$manifest_path" created_at "$created_at"
	manifest_write "$manifest_path" state open
	manifest_write "$manifest_path" backup_id "$backup_id"
	manifest_write "$manifest_path" repo_path "$repo_path"
	manifest_write "$manifest_path" repo_slug "$repo_slug"
	manifest_write "$manifest_path" branch "$CAPTURE_BRANCH"
	manifest_write "$manifest_path" head "$CAPTURE_HEAD"
	manifest_write "$manifest_path" index_tree "$CAPTURE_INDEX_TREE"
	manifest_write "$manifest_path" worktree_tree "$CAPTURE_WORKTREE_TREE"
	manifest_write "$manifest_path" index_commit "$index_commit"
	manifest_write "$manifest_path" worktree_commit "$worktree_commit"
	manifest_write "$manifest_path" backup_ref "$backup_ref"
	manifest_write "$manifest_path" status_sha256 "$CAPTURE_STATUS_HASH"
	manifest_write "$manifest_path" fingerprint "$CAPTURE_FINGERPRINT"
	manifest_write "$manifest_path" tracked_patch_sha256 "$tracked_patch_hash"
	manifest_write "$manifest_path" staged_patch_sha256 "$staged_patch_hash"
	manifest_write "$manifest_path" untracked_list_sha256 "$untracked_list_hash"
	manifest_write "$manifest_path" untracked_payload_sha256 "$CAPTURE_UNTRACKED_HASH"
	manifest_write "$manifest_path" session "$session_key"
	manifest_write "$manifest_path" task "$task_id"
	manifest_write "$manifest_path" pr "$pr_number"
	manifest_write "$manifest_path" issue "$issue_number"
	manifest_write "$manifest_path" reason "$reason"
	manifest_write "$manifest_path" restore_confirm RESTORE_DIRTY_WORKTREE_BACKUP
	return 0
}

verify_backup_dir() {
	local repo_path="$1"
	local backup_dir="$2"
	local manifest_path="$backup_dir/manifest.tsv"
	local backup_id=""
	local backup_ref=""
	local head_sha=""
	local index_commit=""
	local worktree_commit=""
	local index_tree=""
	local worktree_tree=""
	local status_hash=""
	local expected_fingerprint=""
	local actual=""
	local expected_hash=""
	local schema=""

	schema=$(manifest_value "$manifest_path" schema)
	[[ "$schema" == "$BACKUP_SCHEMA" || "$schema" == "$LEGACY_BACKUP_SCHEMA" || "$schema" == "$NESTED_BACKUP_SCHEMA" ]] ||
		{ verify_fail "$backup_dir" "unsupported schema '${schema}'"; return 1; }
	if [[ "$schema" == "$NESTED_BACKUP_SCHEMA" ]]; then
		[[ -s "$backup_dir/nested-roots.nul" && -s "$backup_dir/nested.tar" ]] ||
			{ verify_fail "$backup_dir" "missing nested repository evidence"; return 1; }
	elif [[ -e "$backup_dir/nested-roots.nul" || -e "$backup_dir/nested.tar" ]]; then
		verify_fail "$backup_dir" "unexpected nested repository evidence"
		return 1
	fi
	actual=$(manifest_value "$manifest_path" repo_path)
	same_repo_path "$actual" "$repo_path" ||
		{ verify_fail "$backup_dir" "manifest repo_path '${actual}' does not resolve to '${repo_path}'"; return 1; }
	backup_id=$(manifest_value "$manifest_path" backup_id)
	backup_ref=$(manifest_value "$manifest_path" backup_ref)
	head_sha=$(manifest_value "$manifest_path" head)
	index_commit=$(manifest_value "$manifest_path" index_commit)
	worktree_commit=$(manifest_value "$manifest_path" worktree_commit)
	index_tree=$(manifest_value "$manifest_path" index_tree)
	worktree_tree=$(manifest_value "$manifest_path" worktree_tree)
	status_hash=$(manifest_value "$manifest_path" status_sha256)
	[[ "$backup_id" == "$(basename "$backup_dir")" ]] || { verify_fail "$backup_dir" "manifest backup_id mismatch"; return 1; }
	[[ "$backup_ref" == "refs/aidevops/dirty-worktree-backups/${backup_id}" ]] ||
		{ verify_fail "$backup_dir" "manifest backup_ref mismatch"; return 1; }
	for actual in "$head_sha" "$index_commit" "$worktree_commit" "$index_tree" "$worktree_tree"; do
		[[ "$actual" =~ ^[0-9a-f]{40}$ || "$actual" =~ ^[0-9a-f]{64}$ ]] ||
			{ verify_fail "$backup_dir" "malformed object ID in manifest"; return 1; }
	done
	[[ "$status_hash" =~ ^[0-9a-f]{64}$ ]] || { verify_fail "$backup_dir" "malformed status_sha256"; return 1; }
	actual=$("$REAL_GIT" -C "$repo_path" rev-parse --verify "${backup_ref}^{commit}" 2>/dev/null || true)
	[[ "$actual" == "$worktree_commit" ]] ||
		{ verify_fail "$backup_dir" "${backup_ref} is missing or moved in ${repo_path}"; return 1; }
	actual=$("$REAL_GIT" -C "$repo_path" rev-parse "${worktree_commit}^{tree}") || { verify_fail "$backup_dir" "worktree commit unreadable"; return 1; }
	[[ "$actual" == "$worktree_tree" ]] || { verify_fail "$backup_dir" "worktree tree mismatch"; return 1; }
	actual=$("$REAL_GIT" -C "$repo_path" rev-parse "${worktree_commit}^1") || { verify_fail "$backup_dir" "worktree commit parent unreadable"; return 1; }
	[[ "$actual" == "$index_commit" ]] || { verify_fail "$backup_dir" "index commit mismatch"; return 1; }
	actual=$("$REAL_GIT" -C "$repo_path" rev-parse "${index_commit}^{tree}") || { verify_fail "$backup_dir" "index commit unreadable"; return 1; }
	[[ "$actual" == "$index_tree" ]] || { verify_fail "$backup_dir" "index tree mismatch"; return 1; }
	actual=$("$REAL_GIT" -C "$repo_path" rev-parse "${index_commit}^1") || { verify_fail "$backup_dir" "index commit parent unreadable"; return 1; }
	[[ "$actual" == "$head_sha" ]] || { verify_fail "$backup_dir" "captured HEAD mismatch"; return 1; }
	actual=$(hash_file "$backup_dir/git-status.nul") || { verify_fail "$backup_dir" "git-status.nul unreadable"; return 1; }
	[[ "$actual" == "$status_hash" ]] || { verify_fail "$backup_dir" "git-status.nul hash mismatch"; return 1; }
	actual=$(hash_file "$backup_dir/tracked.patch") || { verify_fail "$backup_dir" "tracked.patch unreadable"; return 1; }
	expected_hash=$(manifest_value "$manifest_path" tracked_patch_sha256)
	[[ "$actual" == "$expected_hash" ]] || { verify_fail "$backup_dir" "tracked.patch hash mismatch"; return 1; }
	actual=$(hash_file "$backup_dir/staged.patch") || { verify_fail "$backup_dir" "staged.patch unreadable"; return 1; }
	expected_hash=$(manifest_value "$manifest_path" staged_patch_sha256)
	[[ "$actual" == "$expected_hash" ]] || { verify_fail "$backup_dir" "staged.patch hash mismatch"; return 1; }
	actual=$(hash_file "$backup_dir"/"$UNTRACKED_LIST_NAME") || { verify_fail "$backup_dir" "${UNTRACKED_LIST_NAME} unreadable"; return 1; }
	expected_hash=$(manifest_value "$manifest_path" untracked_list_sha256)
	[[ "$actual" == "$expected_hash" ]] || { verify_fail "$backup_dir" "${UNTRACKED_LIST_NAME} hash mismatch"; return 1; }
	if [[ "$schema" != "$LEGACY_BACKUP_SCHEMA" ]]; then
		actual=$(hash_untracked_payload "$backup_dir/untracked" "$backup_dir/$UNTRACKED_LIST_NAME") ||
			{ verify_fail "$backup_dir" "untracked payload unreadable"; return 1; }
		expected_hash=$(manifest_value "$manifest_path" untracked_payload_sha256)
		[[ "$actual" == "$expected_hash" ]] || { verify_fail "$backup_dir" "untracked payload hash mismatch"; return 1; }
		expected_fingerprint=$(fingerprint_values "$head_sha" "$index_tree" "$worktree_tree" "$status_hash" "$expected_hash") ||
			{ verify_fail "$backup_dir" "failed to compute backup fingerprint"; return 1; }
	else
		expected_fingerprint=$(legacy_fingerprint_values "$head_sha" "$index_tree" "$worktree_tree" "$status_hash") ||
			{ verify_fail "$backup_dir" "failed to compute legacy backup fingerprint"; return 1; }
	fi
	[[ "$expected_fingerprint" == "$(manifest_value "$manifest_path" fingerprint)" ]] ||
		{ verify_fail "$backup_dir" "fingerprint mismatch"; return 1; }
	return 0
}

current_state_matches_backup() {
	local repo_path="$1"
	local backup_dir="$2"
	local manifest_path="$backup_dir/manifest.tsv"
	local capture_dir=""
	local expected_fingerprint=""
	local actual_fingerprint=""
	local schema=""
	expected_fingerprint=$(manifest_value "$manifest_path" fingerprint)
	schema=$(manifest_value "$manifest_path" schema)
	capture_dir=$(mktemp -d "${BACKUP_ROOT}/.verify.XXXXXXXX") || return 1
	if ! capture_state "$repo_path" "$capture_dir"; then
		rm -rf "$capture_dir"
		return 1
	fi
	rm -rf "$capture_dir"
	if [[ "$schema" == "$LEGACY_BACKUP_SCHEMA" ]]; then
		actual_fingerprint=$(legacy_fingerprint_values "$CAPTURE_HEAD" "$CAPTURE_INDEX_TREE" \
			"$CAPTURE_WORKTREE_TREE" "$CAPTURE_STATUS_HASH") || return 1
	else
		actual_fingerprint="$CAPTURE_FINGERPRINT"
	fi
	[[ "$actual_fingerprint" == "$expected_fingerprint" ]]
	return $?
}

require_option_value() {
	local opt="$1"
	local remaining="$2"
	[[ "$remaining" -ge 2 ]] || {
		print_error "Option ${opt} requires a value"
		return 1
	}
	return 0
}

require_repo_path() {
	local raw_path="$1"
	resolve_repo_path "$raw_path" || {
		print_error "Repository path is not a readable directory: ${raw_path}"
		return 1
	}
	return 0
}

require_backup_dir() {
	local raw_id="$1"
	resolve_backup_dir "$raw_id" || {
		print_error "Unknown or invalid backup ID: ${raw_id}"
		return 1
	}
	return 0
}

parse_repo_backup_args() {
	PARSED_REPO_PATH=""
	PARSED_BACKUP_ID=""
	PARSED_CONFIRMATION=""
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--repo)
			require_option_value "$arg" "$#" || return 1
			PARSED_REPO_PATH="${2:-}"
			shift 2
			;;
		--backup)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_ID="${2:-}"
			shift 2
			;;
		--confirm)
			require_option_value "$arg" "$#" || return 1
			PARSED_CONFIRMATION="${2:-}"
			shift 2
			;;
		*)
			print_error "Unknown option: ${arg} (expected --repo, --backup, or --confirm)"
			return 1
			;;
		esac
	done
	return 0
}

parse_backup_args() {
	PARSED_BACKUP_REPO="$PWD"
	PARSED_BACKUP_REASON="dirty worktree preservation"
	PARSED_BACKUP_PR=""
	PARSED_BACKUP_ISSUE=""
	PARSED_BACKUP_SESSION="${AIDEVOPS_SESSION_KEY:-${WORKER_SESSION_KEY:-}}"
	PARSED_BACKUP_TASK="${AIDEVOPS_TASK_ID:-${WORKER_TASK_NUMBER:-}}"
	PARSED_BACKUP_OPERATION=""
	PARSED_BACKUP_MACHINE=false
	PARSED_BACKUP_HELP=false
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--repo)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_REPO="${2:-}"
			shift 2
			;;
		--reason)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_REASON="${2:-}"
			shift 2
			;;
		--pr)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_PR="${2:-}"
			shift 2
			;;
		--issue)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_ISSUE="${2:-}"
			shift 2
			;;
		--session)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_SESSION="${2:-}"
			shift 2
			;;
		--task)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_TASK="${2:-}"
			shift 2
			;;
		--operation-id)
			require_option_value "$arg" "$#" || return 1
			PARSED_BACKUP_OPERATION="${2:-}"
			shift 2
			;;
		--machine)
			PARSED_BACKUP_MACHINE=true
			shift
			;;
		--help | -h)
			usage
			PARSED_BACKUP_HELP=true
			shift
			;;
		*)
			print_error "Unknown backup option: $arg"
			return 1
			;;
		esac
	done
	return 0
}

agent_artifact_paths() {
	# GH#35159: list untracked paths that look like agent-generated artifacts.
	local nul_path="$1"
	tr '\0' '\n' <"$nul_path" | grep -E '(^|/)\.playwright-mcp(/|$)|\.(png|jpe?g|webp|pdf|webm)$' || true
	return 0
}

# GH#35159: find an open/acknowledged backup of the same repo that holds a
# byte-identical untracked payload and no tracked/staged changes. A canonical
# fast-forward changes HEAD each time, so the full fingerprint never matches;
# one stray file therefore produced a new backup per merge, silently.
find_identical_untracked_backup() {
	local repo_path="$1"
	local capture_dir="$2"
	local candidate="" state=""
	[[ -s "$capture_dir/tracked.patch" || -s "$capture_dir/staged.patch" ]] && return 1
	[[ -s "$capture_dir/$UNTRACKED_LIST_NAME" && -n "${CAPTURE_UNTRACKED_HASH:-}" ]] || return 1
	[[ -d "$BACKUP_ROOT" ]] || return 1
	for candidate in "$BACKUP_ROOT"/*/; do
		candidate="${candidate%/}"
		[[ -f "$candidate/manifest.tsv" ]] || continue
		state=$(manifest_value "$candidate/manifest.tsv" state)
		[[ "$state" == "open" || "$state" == "acknowledged" ]] || continue
		[[ "$(manifest_value "$candidate/manifest.tsv" untracked_payload_sha256)" == "$CAPTURE_UNTRACKED_HASH" ]] || continue
		same_repo_path "$(manifest_value "$candidate/manifest.tsv" repo_path)" "$repo_path" || continue
		[[ -s "$candidate/tracked.patch" || -s "$candidate/staged.patch" ]] && continue
		printf '%s\n' "$candidate"
		return 0
	done
	return 1
}

# Emit one owner notice per reused backup, then record it in the manifest.
notify_stray_untracked() {
	local repo_path="$1"
	local backup_dir="$2"
	local capture_dir="$3"
	local manifest_path="$backup_dir/manifest.tsv"
	[[ -z "$(manifest_value "$manifest_path" stray_notice_at)" ]] || return 0
	local backup_id="" likely=""
	backup_id=$(manifest_value "$manifest_path" backup_id)
	likely=$(agent_artifact_paths "$capture_dir/$UNTRACKED_LIST_NAME")
	print_warning "Identical untracked files in $repo_path were already backed up in $backup_id and have reappeared; they are not cleaned automatically."
	if [[ -n "$likely" ]]; then
		print_warning "Likely agent artifacts (screenshots/PDFs/.playwright-mcp) at a canonical root:"
		printf '%s\n' "$likely" | sed 's/^/  /' >&2
	fi
	print_warning "Remove them (verified backup exists) with: $0 clean --repo $repo_path --backup $backup_id --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP"
	manifest_set "$manifest_path" stray_notice_at "$(iso_utc)" || return 1
	return 0
}

cmd_backup() {
	parse_backup_args "$@" || return 1
	[[ "$PARSED_BACKUP_HELP" == true ]] && return 0
	local repo_path="$PARSED_BACKUP_REPO"
	local reason="$PARSED_BACKUP_REASON"
	local pr_number="$PARSED_BACKUP_PR"
	local issue_number="$PARSED_BACKUP_ISSUE"
	local session_key="$PARSED_BACKUP_SESSION"
	local task_id="$PARSED_BACKUP_TASK"
	local operation_id="$PARSED_BACKUP_OPERATION"
	local machine="$PARSED_BACKUP_MACHINE"
	repo_path=$(resolve_repo_path "$repo_path") || return 1
	local status_output=""
	status_output=$(repo_status "$repo_path") || {
		print_error "Cannot read worktree status safely: $repo_path"
		return 1
	}
	if [[ -z "$status_output" ]]; then
		print_info "No dirty worktree changes to back up: $repo_path"
		return 0
	fi

	(umask 0077 && mkdir -p "$BACKUP_ROOT") || return 1
	local capture_dir=""
	capture_dir=$(mktemp -d "${BACKUP_ROOT}/.capture.XXXXXXXX") || return 1
	trap 'rm -rf "${capture_dir:-}"' RETURN
	capture_state "$repo_path" "$capture_dir" || return 1
	local repo_name=""
	repo_name=$(basename "$repo_path")
	local id_component="${operation_id:-$(timestamp_utc)-$$}"
	local backup_id=""
	backup_id="$(safe_slug "$repo_name")-$(safe_slug "$CAPTURE_BRANCH")-$(safe_slug "$id_component")-${CAPTURE_FINGERPRINT:0:16}"
	local backup_dir="${BACKUP_ROOT}/${backup_id}"
	if [[ -d "$backup_dir" ]]; then
		verify_backup_dir "$repo_path" "$backup_dir" || return 1
		current_state_matches_backup "$repo_path" "$backup_dir" || return 1
		# An operation may reuse a restored/acknowledged content-addressed
		# backup before deleting its source. Reopen it before returning so the
		# only remaining copy cannot be pruned after that deletion.
		if [[ -n "$operation_id" ]]; then
			manifest_set "$backup_dir/manifest.tsv" state open || return 1
		fi
		rm -rf "$capture_dir"
		capture_dir=""
		[[ "$machine" == true ]] && printf '%s|%s\n' "$backup_id" "$backup_dir" || printf '%s\n' "$backup_dir"
		return 0
	fi
	# GH#35159: the same stray untracked payload re-appearing across tip moves
	# is surfaced to the owner once. A new backup is still created because
	# clean/matches/restore are bound to the HEAD captured in the backup.
	local existing_dir=""
	existing_dir=$(find_identical_untracked_backup "$repo_path" "$capture_dir" || true)
	if [[ -n "$existing_dir" ]]; then
		notify_stray_untracked "$repo_path" "$existing_dir" "$capture_dir" || true
	fi
	local backup_ref="refs/aidevops/dirty-worktree-backups/${backup_id}"
	"$REAL_GIT" check-ref-format "$backup_ref" >/dev/null 2>&1 || return 1
	local commit_pair=""
	commit_pair=$(create_snapshot_commits "$repo_path" "$backup_ref") || return 1
	local index_commit="${commit_pair%%$'\t'*}"
	local worktree_commit="${commit_pair#*$'\t'}"
	write_backup_manifest "$capture_dir/manifest.tsv" "$repo_path" "$reason" "$pr_number" \
		"$issue_number" "$session_key" "$task_id" "$backup_id" "$backup_ref" \
		"$index_commit" "$worktree_commit" || {
		delete_backup_ref "$repo_path" "$backup_ref" "$worktree_commit"
		return 1
	}
	if ! chmod 700 "$capture_dir" || ! chmod 600 "$capture_dir/manifest.tsv" ||
		! mv "$capture_dir" "$backup_dir"; then
		delete_backup_ref "$repo_path" "$backup_ref" "$worktree_commit"
		return 1
	fi
	capture_dir=""
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	if [[ "$machine" == true ]]; then
		printf '%s|%s\n' "$backup_id" "$backup_dir"
	else
		print_success "Backed up dirty worktree state: $backup_id"
		printf 'RESTORE_COMMAND=%q restore --repo %q --backup %q --confirm RESTORE_DIRTY_WORKTREE_BACKUP\n' "$0" "$repo_path" "$backup_id"
		printf '%s\n' "$backup_dir"
	fi
	return 0
}

cmd_verify() {
	parse_repo_backup_args "$@" || return 1
	local repo_path=""
	repo_path=$(require_repo_path "$PARSED_REPO_PATH") || return 1
	local backup_dir=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	printf 'VERIFIED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID"
	return 0
}

cmd_matches() {
	parse_repo_backup_args "$@" || return 1
	local repo_path=""
	repo_path=$(require_repo_path "$PARSED_REPO_PATH") || return 1
	local backup_dir=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	current_state_matches_backup "$repo_path" "$backup_dir" || {
		print_error "Current worktree state in ${repo_path} does not match backup ${PARSED_BACKUP_ID}"
		return 1
	}
	printf 'BACKUP_MATCH=true\n'
	return 0
}

remove_preserved_untracked() {
	local repo_path="$1"
	local nul_path="$2"
	python3 - "$repo_path" "$nul_path" 2>/dev/null <<'PY'
import os
import pathlib
import sys

root = pathlib.Path(sys.argv[1]).resolve()
paths = pathlib.Path(sys.argv[2]).read_bytes().split(b"\0")
for raw in paths:
    if not raw:
        continue
    relative = pathlib.Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit("untracked path escaped repository")
    target_parent = (root / relative.parent).resolve(strict=False)
    if os.path.commonpath((str(root), str(target_parent))) != str(root):
        raise SystemExit("untracked path parent escaped repository")
    target = target_parent / relative.name
    if target.is_symlink() or target.is_file():
        target.unlink()
    elif target.exists():
        raise SystemExit("refusing unexpected untracked directory")
    parent = target.parent
    while parent != root:
        try:
            parent.rmdir()
        except OSError:
            break
        parent = parent.parent
PY
	return $?
}

restore_preserved_untracked() {
	local repo_path="$1"
	local backup_dir="$2"
	local create_only="$3"
	python3 - "$repo_path" "$backup_dir/untracked" "$backup_dir/$UNTRACKED_LIST_NAME" "$create_only" <<'PY'
import os
import pathlib
import shutil
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
source_root = pathlib.Path(sys.argv[2]).resolve()
paths = pathlib.Path(sys.argv[3]).read_bytes().split(b"\0")
for raw in paths:
    if not raw:
        continue
    relative = pathlib.Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit("invalid restore inventory")
    source_parent = (source_root / relative.parent).resolve(strict=False)
    target_parent = (root / relative.parent).resolve(strict=False)
    if os.path.commonpath((str(source_root), str(source_parent))) != str(source_root):
        raise SystemExit("untracked backup escaped payload root")
    if os.path.commonpath((str(root), str(target_parent))) != str(root):
        raise SystemExit("untracked restore escaped repository")
    source = source_parent / relative.name
    metadata = source.lstat()
    if not (stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode)):
        raise SystemExit("unsupported untracked backup file type")
    if sys.argv[4] == "true" and target_parent != root / relative.parent:
        raise SystemExit("refusing redirected sibling restore")
    target_parent.mkdir(parents=True, exist_ok=True)
    target = target_parent / relative.name
    if sys.argv[4] == "true":
        # A Git index hook may have changed a sibling since preflight.
        # Never replace one. The final fingerprint verifies existing copies.
        if os.path.lexists(target):
            continue
        if stat.S_ISLNK(metadata.st_mode):
            target.symlink_to(os.readlink(source))
        else:
            with source.open("rb") as saved, target.open("xb") as restored:
                os.fchmod(restored.fileno(), stat.S_IMODE(metadata.st_mode))
                shutil.copyfileobj(saved, restored)
        continue
    if target.is_symlink() or target.is_file():
        target.unlink()
    elif target.exists():
        raise SystemExit("refusing unexpected untracked restore directory")
    if stat.S_ISLNK(metadata.st_mode):
        target.symlink_to(os.readlink(source))
    else:
        shutil.copy2(source, target, follow_symlinks=False)
PY
	return $?
}

restore_backup_state() {
	local repo_path="$1"
	local backup_dir="$2"
	local prior_head="${3:-}"
	local index_tree=""
	local worktree_tree=""
	local create_only=false
	if [[ -n "$prior_head" ]]; then
		verify_backup_dir "$repo_path" "$backup_dir" || return 1
	fi
	index_tree=$(manifest_value "$backup_dir/manifest.tsv" index_tree)
	worktree_tree=$(manifest_value "$backup_dir/manifest.tsv" worktree_tree)
	if [[ -s "$backup_dir/nested-roots.nul" ]]; then
		create_only=true
		python3 "$SCRIPT_DIR/dirty_worktree_nested.py" preflight "$REAL_GIT" "$repo_path" "$backup_dir" "$worktree_tree" "$index_tree" || return 1
	fi
	if [[ -n "$prior_head" ]]; then
		# A ref transaction can run hooks. The index and files must still
		# match the pre-transaction tip, not the newly selected HEAD.
		untracked_state_is_backup_copy "$repo_path" "$backup_dir" "$prior_head" || return 1
	fi
	"$REAL_GIT" -C "$repo_path" read-tree --reset -u "$worktree_tree" || return 1
	restore_preserved_untracked "$repo_path" "$backup_dir" "$create_only" || return 1
	"$REAL_GIT" -C "$repo_path" read-tree "$index_tree" || return 1
	current_state_matches_backup "$repo_path" "$backup_dir" || return 1
	return 0
}

rollback_clean() {
	local repo_path="$1"
	local backup_dir="$2"
	local rolled_back_at=""
	local already_restored=false
	# The mutable clean marker is a recovery hint, not permission to reset
	# newer edits. Accept an intact snapshot or a safe, verified clean target.
	if [[ -s "$backup_dir/nested-roots.nul" ]]; then
		local manifest="$backup_dir/manifest.tsv"
		local current_branch=""
		verify_backup_dir "$repo_path" "$backup_dir" || return 1
		current_branch=$("$REAL_GIT" -C "$repo_path" symbolic-ref --quiet --short HEAD) || {
			[[ "$?" -eq 1 ]] || return 1
			current_branch="detached"
		}
		if [[ "$("$REAL_GIT" -C "$repo_path" rev-parse --verify HEAD)" != "$(manifest_value "$manifest" head)" ||
			"$current_branch" != "$(manifest_value "$manifest" branch)" ]]; then
			print_error "Refusing interrupted nested clean recovery: branch or HEAD changed"
			return 1
		fi
		if "$REAL_GIT" -C "$repo_path" diff --cached --quiet "$(manifest_value "$manifest" index_tree)" -- &&
			"$REAL_GIT" -C "$repo_path" diff --quiet "$(manifest_value "$manifest" worktree_tree)" --; then
			# Interrupted before reset: the captured edits are still present.
			# Fill only missing files, then verify the entire snapshot.
			python3 "$SCRIPT_DIR/dirty_worktree_nested.py" preflight "$REAL_GIT" "$repo_path" "$backup_dir" || return 1
			restore_preserved_untracked "$repo_path" "$backup_dir" true || return 1
			current_state_matches_backup "$repo_path" "$backup_dir" || return 1
			already_restored=true
		elif ! untracked_state_is_backup_copy "$repo_path" "$backup_dir"; then
			printf 'CLEAN_ROLLBACK_REQUIRED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID" >&2
			return 1
		fi
	fi
	if [[ "$already_restored" == false ]] && ! restore_backup_state "$repo_path" "$backup_dir"; then
		manifest_set "$backup_dir/manifest.tsv" clean_state rollback_failed || true
		printf 'CLEAN_ROLLBACK_REQUIRED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID" >&2
		return 1
	fi
	rolled_back_at=$(iso_utc) || return 1
	manifest_set "$backup_dir/manifest.tsv" clean_rolled_back_at "$rolled_back_at" || return 1
	manifest_set "$backup_dir/manifest.tsv" clean_state rolled_back || return 1
	printf 'CLEAN_ROLLED_BACK_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID" >&2
	return 0
}

recover_interrupted_clean() {
	local repo_path="$1"
	local backup_dir="$2"
	local clean_state=""
	clean_state=$(manifest_value "$backup_dir/manifest.tsv" clean_state)
	case "$clean_state" in
	in_progress | rollback_failed)
		rollback_clean "$repo_path" "$backup_dir" || return 1
		;;
	esac
	return 0
}

cmd_clean() {
	parse_repo_backup_args "$@" || return 1
	[[ "$PARSED_CONFIRMATION" == "CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP" ]] || {
		print_error "clean requires --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP"
		return 1
	}
	local repo_path=""
	repo_path=$(require_repo_path "$PARSED_REPO_PATH") || return 1
	local backup_dir=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	local backup_schema=""
	backup_schema=$(manifest_value "$backup_dir/manifest.tsv" schema)
	[[ "$backup_schema" == "$BACKUP_SCHEMA" || "$backup_schema" == "$NESTED_BACKUP_SCHEMA" ]] || {
		print_error "Refusing to clean backup ${PARSED_BACKUP_ID}: unsupported schema '${backup_schema}'"
		return 1
	}
	recover_interrupted_clean "$repo_path" "$backup_dir" || return 1
	current_state_matches_backup "$repo_path" "$backup_dir" || {
		print_error "Refusing to clean ${repo_path}: current worktree state no longer matches backup ${PARSED_BACKUP_ID}"
		return 1
	}
	local original_head=""
	local cleaned_at=""
	original_head=$(manifest_value "$backup_dir/manifest.tsv" head)
	manifest_set "$backup_dir/manifest.tsv" clean_started_at "$(iso_utc)" || return 1
	manifest_set "$backup_dir/manifest.tsv" clean_state in_progress || return 1
	# Remove the captured inventory before reset can restore HEAD-tracked paths
	# that were staged as deleted and recreated as untracked (GH#35149).
	# rollback_restore uses the same ordering to avoid deleting restored files.
	if ! remove_preserved_untracked "$repo_path" "$backup_dir"/"$UNTRACKED_LIST_NAME" ||
		! "$REAL_GIT" -C "$repo_path" read-tree --reset -u "$original_head" ||
		{ [[ -n "${AIDEVOPS_DIRTY_BACKUP_AFTER_REMOVE_HOOK:-}" ]] &&
			! bash "$AIDEVOPS_DIRTY_BACKUP_AFTER_REMOVE_HOOK"; } ||
		! backup_clean_state "$repo_path" "$backup_dir"; then
		print_error "Clean failed for backup ${PARSED_BACKUP_ID}; rolling back to captured state"
		rollback_clean "$repo_path" "$backup_dir" || return 1
		return 1
	fi
	cleaned_at=$(iso_utc) || {
		rollback_clean "$repo_path" "$backup_dir" || return 1
		return 1
	}
	if ! manifest_set "$backup_dir/manifest.tsv" cleaned_at "$cleaned_at" ||
		! manifest_set "$backup_dir/manifest.tsv" clean_state cleaned; then
		rollback_clean "$repo_path" "$backup_dir" || return 1
		return 1
	fi
	printf 'CLEANED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID"
	return 0
}

cmd_recover_clean() {
	parse_repo_backup_args "$@" || return 1
	[[ "$PARSED_CONFIRMATION" == "RECOVER_DIRTY_WORKTREE_CLEAN" ]] || {
		print_error "recover-clean requires --confirm RECOVER_DIRTY_WORKTREE_CLEAN"
		return 1
	}
	local repo_path=""
	repo_path=$(require_repo_path "$PARSED_REPO_PATH") || return 1
	local backup_dir=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	local clean_state=""
	clean_state=$(manifest_value "$backup_dir/manifest.tsv" clean_state)
	case "$clean_state" in
	in_progress | rollback_failed) ;;
	*)
		print_error "Backup ${PARSED_BACKUP_ID} is not in an interrupted clean state (clean_state='${clean_state:-none}')"
		return 1
		;;
	esac
	rollback_clean "$repo_path" "$backup_dir" || return 1
	printf 'RECOVERED_CLEAN_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID"
	return 0
}

# Accept a restore target whose only state is untracked files reinstated from
# this backup: tracked/index state must be clean, every visible untracked file
# must be listed in the backup inventory, and every existing untracked
# inventory path (including ones the current tip ignores) must be byte-, type-
# and mode-identical to its preserved copy, so restore can lose nothing
# (GH#34770).
untracked_state_is_backup_copy() {
	local repo_path="$1"
	local backup_dir="$2"
	local prior_head="${3:-}"
	local tracked_status=""
	local visible_path=""
	local tracked_path=""
	if [[ -n "$prior_head" ]]; then
		[[ "$("$REAL_GIT" -C "$repo_path" rev-parse --verify HEAD)" == "$(manifest_value "$backup_dir/manifest.tsv" head)" ]] || return 1
		[[ "$("$REAL_GIT" -C "$repo_path" symbolic-ref --quiet --short HEAD)" == "$(manifest_value "$backup_dir/manifest.tsv" branch)" ]] || return 1
		"$REAL_GIT" -C "$repo_path" diff --cached --quiet "$prior_head" -- || return 1
		"$REAL_GIT" -C "$repo_path" diff --quiet -- || return 1
	elif ! tracked_status=$("$REAL_GIT" -C "$repo_path" status --porcelain=v1 --untracked-files=no); then
		print_error "Unable to read tracked Git status in ${repo_path}"
		return 1
	fi
	[[ -z "$tracked_status" ]] || {
		print_error "Refusing restore into ${repo_path}: tracked or staged modifications exist (worktree must be clean of tracked changes)"
		return 1
	}
	# The post-ref caller just checked both destination trees and live roots.
	if [[ -z "$prior_head" && -s "$backup_dir/nested-roots.nul" ]]; then
		python3 "$SCRIPT_DIR/dirty_worktree_nested.py" preflight "$REAL_GIT" "$repo_path" "$backup_dir" || return 1
	fi
	visible_path=$(mktemp) || return 1
	tracked_path=$(mktemp) || {
		rm -f "$visible_path"
		return 1
	}
	if ! "$REAL_GIT" -C "$repo_path" ls-files --others --exclude-standard -z >"$visible_path" ||
		! "$REAL_GIT" -C "$repo_path" ls-files --cached -z >"$tracked_path"; then
		rm -f "$visible_path" "$tracked_path"
		print_error "Unable to enumerate untracked or cached files in ${repo_path}"
		return 1
	fi
	local check_rc=0
	local py_err=""
	py_err=$(python3 - "$repo_path" "$backup_dir/untracked" "$backup_dir/$UNTRACKED_LIST_NAME" "$visible_path" "$tracked_path" 2>&1 <<'PY'
import filecmp
import os
import pathlib
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
source_root = pathlib.Path(sys.argv[2]).resolve()
inventory_path = pathlib.Path(sys.argv[3])
inventory = set()
if inventory_path.exists():
    inventory = {raw for raw in inventory_path.read_bytes().split(b"\0") if raw}
visible = {raw for raw in pathlib.Path(sys.argv[4]).read_bytes().split(b"\0") if raw}
tracked = {raw for raw in pathlib.Path(sys.argv[5]).read_bytes().split(b"\0") if raw}
roots = inventory_path.parent / "nested-roots.nul"
if roots.exists():
    visible -= {raw + b"/" for raw in roots.read_bytes().split(b"\0") if raw}
extra = sorted(visible - inventory)
if extra:
    sample = ", ".join(os.fsdecode(p) for p in extra[:5])
    raise SystemExit(f"unexpected untracked file(s) not in backup: {sample}")
for raw in sorted(inventory - tracked):
    relative = pathlib.Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts:
        raise SystemExit(f"invalid untracked inventory path: {relative}")
    if not os.path.lexists(root / relative):
        continue
    current = root / relative
    preserved = source_root / relative
    current_meta = current.lstat()
    preserved_meta = preserved.lstat()
    if stat.S_IFMT(current_meta.st_mode) != stat.S_IFMT(preserved_meta.st_mode):
        raise SystemExit(f"untracked file type differs from backup: {relative}")
    if stat.S_ISLNK(current_meta.st_mode):
        if os.readlink(current) != os.readlink(preserved):
            raise SystemExit(f"untracked symlink target differs from backup: {relative}")
        continue
    if not stat.S_ISREG(current_meta.st_mode):
        raise SystemExit(f"unsupported untracked file type: {relative}")
    if stat.S_IMODE(current_meta.st_mode) != stat.S_IMODE(preserved_meta.st_mode):
        raise SystemExit(f"untracked file permissions differ from backup: {relative}")
    if not filecmp.cmp(current, preserved, shallow=False):
        raise SystemExit(f"untracked file contents differ from backup: {relative}")
PY
	) || check_rc=$?
	rm -f "$visible_path" "$tracked_path"
	if [[ "$check_rc" -ne 0 ]]; then
		print_error "Refusing restore into ${repo_path}: ${py_err:-untracked files differ from backup}"
		return 1
	fi
	return 0
}

rollback_restore() {
	local repo_path="$1"
	local branch_ref="$2"
	local original_head="$3"
	local rollback_head="$4"
	local untracked_nul="$5"
	"$REAL_GIT" -C "$repo_path" update-ref "$branch_ref" "$rollback_head" "$original_head" || return 1
	# Never turn a failed nested preflight into an unconditional unlink or
	# reset. Only the ref transition can safely be undone after live drift.
	if [[ -z "$untracked_nul" ]]; then
		print_error "Ref restored; inspect the checkout and backup ${PARSED_BACKUP_ID} before retrying"
		return 0
	fi
	remove_preserved_untracked "$repo_path" "$untracked_nul" || return 1
	"$REAL_GIT" -C "$repo_path" read-tree --reset -u "$rollback_head" || return 1
	return 0
}

cmd_restore() {
	parse_repo_backup_args "$@" || return 1
	[[ "$PARSED_CONFIRMATION" == "RESTORE_DIRTY_WORKTREE_BACKUP" ]] || {
		print_error "restore requires --confirm RESTORE_DIRTY_WORKTREE_BACKUP"
		return 1
	}
	local repo_path=""
	repo_path=$(require_repo_path "$PARSED_REPO_PATH") || return 1
	local backup_dir=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	verify_backup_dir "$repo_path" "$backup_dir" || return 1
	untracked_state_is_backup_copy "$repo_path" "$backup_dir" || return 1
	local branch=""
	local expected_branch=""
	branch=$("$REAL_GIT" -C "$repo_path" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
	expected_branch=$(manifest_value "$backup_dir/manifest.tsv" branch)
	[[ "$branch" == "$expected_branch" ]] || {
		print_error "Refusing restore into ${repo_path}: current branch '${branch:-HEAD detached}' does not match backup branch '${expected_branch}'"
		return 1
	}
	local rollback_head=""
	local original_head=""
	local restored_at=""
	rollback_head=$("$REAL_GIT" -C "$repo_path" rev-parse --verify 'HEAD^{commit}') || {
		print_error "Unable to resolve current HEAD commit in ${repo_path}"
		return 1
	}
	original_head=$(manifest_value "$backup_dir/manifest.tsv" head)
	local branch_ref="refs/heads/${branch}"
	local prior_head=""
	local rollback_inventory="$backup_dir/$UNTRACKED_LIST_NAME"
	if [[ -s "$backup_dir/nested-roots.nul" ]]; then
		prior_head="$rollback_head"
		rollback_inventory=""
	fi
	"$REAL_GIT" -C "$repo_path" update-ref "$branch_ref" "$original_head" "$rollback_head" || {
		print_error "Failed to update ${branch_ref} to backup HEAD ${original_head}"
		return 1
	}
	if ! restore_backup_state "$repo_path" "$backup_dir" "$prior_head"; then
		print_error "Failed to restore backup state for ${PARSED_BACKUP_ID}; rolling back to ${rollback_head}"
		rollback_restore "$repo_path" "$branch_ref" "$original_head" "$rollback_head" "$rollback_inventory" || return 1
		return 1
	fi
	manifest_set "$backup_dir/manifest.tsv" state restored || return 1
	restored_at=$(iso_utc) || return 1
	manifest_set "$backup_dir/manifest.tsv" restored_at "$restored_at" || return 1
	printf 'RESTORED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID"
	return 0
}

cmd_acknowledge() {
	parse_repo_backup_args "$@" || return 1
	[[ -z "$PARSED_REPO_PATH" ]] || {
		print_error "acknowledge does not accept --repo (pass --backup ID --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP)"
		return 1
	}
	[[ "$PARSED_CONFIRMATION" == "ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP" ]] || {
		print_error "acknowledge requires --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP"
		return 1
	}
	local backup_dir=""
	local acknowledged_at=""
	backup_dir=$(require_backup_dir "$PARSED_BACKUP_ID") || return 1
	manifest_set "$backup_dir/manifest.tsv" state acknowledged || return 1
	acknowledged_at=$(iso_utc) || return 1
	manifest_set "$backup_dir/manifest.tsv" acknowledged_at "$acknowledged_at" || return 1
	printf 'ACKNOWLEDGED_BACKUP_ID=%s\n' "$PARSED_BACKUP_ID"
	return 0
}

cmd_list() {
	local backup_dir=""
	local manifest_path=""
	[[ -d "$BACKUP_ROOT" ]] || {
		print_info "No dirty-worktree backups found."
		return 0
	}
	for backup_dir in "$BACKUP_ROOT"/*; do
		[[ -d "$backup_dir" ]] || continue
		manifest_path="$backup_dir/manifest.tsv"
		[[ -f "$manifest_path" ]] || continue
		printf '%s\tstate=%s\tpr=%s\ttask=%s\treason=%s\n' \
			"$(manifest_value "$manifest_path" backup_id)" \
			"$(manifest_value "$manifest_path" state)" \
			"$(manifest_value "$manifest_path" pr)" \
			"$(manifest_value "$manifest_path" task)" \
			"$(manifest_value "$manifest_path" reason)"
	done
	return 0
}

backup_age_days() {
	local backup_dir="$1"
	local now_epoch=""
	local backup_epoch=""
	now_epoch=$(date +%s)
	if command -v _file_mtime_epoch >/dev/null 2>&1; then
		backup_epoch=$(_file_mtime_epoch "$backup_dir" 2>/dev/null || printf '%s' "$now_epoch")
	else
		backup_epoch="$now_epoch"
	fi
	[[ "$backup_epoch" =~ ^[0-9]+$ ]] || backup_epoch="$now_epoch"
	printf '%s\n' $(((now_epoch - backup_epoch) / 86400))
	return 0
}

pr_is_terminal() {
	local repo_slug="$1"
	local pr_number="$2"
	local pr_state=""
	[[ -n "$repo_slug" && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	command -v gh >/dev/null 2>&1 || return 1
	pr_state=$(gh pr view "$pr_number" --repo "$repo_slug" --json state --jq '.state // ""' 2>/dev/null || true)
	case "$pr_state" in
	CLOSED | MERGED) return 0 ;;
	esac
	return 1
}

remove_backup_dir() {
	local backup_dir="$1"
	local force="$2"
	local reason="$3"
	local manifest_path="$backup_dir/manifest.tsv"
	if [[ "$force" != true ]]; then
		print_info "[dry-run] Would remove backup ($reason): $(basename "$backup_dir")"
		return 0
	fi
	# Revalidate eligibility immediately before mutation: a restore/acknowledge
	# or .keep marker may have changed state since the prune scan selected it.
	[[ -f "$manifest_path" && ! -f "$backup_dir/.keep" ]] || return 0
	case "$(manifest_value "$manifest_path" state)" in
	acknowledged | restored) ;;
	*) return 0 ;;
	esac
	local repo_path=""
	local backup_ref=""
	local worktree_commit=""
	repo_path=$(manifest_value "$manifest_path" repo_path)
	backup_ref=$(manifest_value "$manifest_path" backup_ref)
	worktree_commit=$(manifest_value "$manifest_path" worktree_commit)
	if [[ -n "$backup_ref" && -d "$repo_path" ]]; then
		repo_path=$(resolve_repo_path "$repo_path") || {
			print_error "Refusing to remove backup $(basename "$backup_dir"): cannot resolve repository ${repo_path}"
			return 1
		}
		verify_backup_dir "$repo_path" "$backup_dir" || {
			print_error "Refusing to remove backup $(basename "$backup_dir"): verification failed"
			return 1
		}
		"$REAL_GIT" -C "$repo_path" update-ref -d "$backup_ref" "$worktree_commit" || {
			print_error "Refusing to remove backup $(basename "$backup_dir"): could not delete ${backup_ref}"
			return 1
		}
	fi
	rm -rf "$backup_dir"
	print_info "Removed backup ($reason): $(basename "$backup_dir")"
	return 0
}

cmd_prune() {
	local force=false
	local dry_run=false
	local retention_days="$DEFAULT_RETENTION_DAYS"
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--force)
			force=true
			shift
			;;
		--dry-run)
			dry_run=true
			shift
			;;
		--retention-days)
			require_option_value "$arg" "$#" || return 1
			retention_days="${2:-}"
			shift 2
			;;
		*)
			print_error "Unknown prune option: $arg"
			return 1
			;;
		esac
	done
	[[ "$retention_days" =~ ^[0-9]+$ ]] || {
		print_error "Invalid --retention-days value '${retention_days}': expected a non-negative integer"
		return 1
	}
	# --dry-run is a safety guard: it always wins over --force, in any order.
	if [[ "$dry_run" == true && "$force" == true ]]; then
		print_info "[dry-run] --dry-run overrides --force; no backups will be removed"
		force=false
	fi
	[[ -d "$BACKUP_ROOT" ]] || return 0
	local backup_dir=""
	# GH#40957: one unverifiable backup must not stop retention for the rest;
	# keep going and report the failures once the pass completes.
	local failed=0
	for backup_dir in "$BACKUP_ROOT"/*; do
		[[ -d "$backup_dir" && -f "$backup_dir/manifest.tsv" ]] || continue
		[[ -f "$backup_dir/.keep" ]] && continue
		local state=""
		state=$(manifest_value "$backup_dir/manifest.tsv" state)
		case "$state" in
		acknowledged | restored) ;;
		*) continue ;;
		esac
		local repo_slug=""
		local pr_number=""
		local prune_reason=""
		repo_slug=$(manifest_value "$backup_dir/manifest.tsv" repo_slug)
		pr_number=$(manifest_value "$backup_dir/manifest.tsv" pr)
		if pr_is_terminal "$repo_slug" "$pr_number"; then
			prune_reason="linked PR terminal"
		else
			local age_days=""
			age_days=$(backup_age_days "$backup_dir")
			[[ "$age_days" -ge "$retention_days" ]] || continue
			prune_reason="age ${age_days}d >= ${retention_days}d"
		fi
		remove_backup_dir "$backup_dir" "$force" "$prune_reason" || failed=$((failed + 1))
	done
	prune_scratch_dirs "$force" "$retention_days" || return 1
	if [[ "$failed" -gt 0 ]]; then
		print_warning "Prune left ${failed} eligible backup(s) in place; see the errors above"
		return 1
	fi
	return 0
}

# Remove interrupted .capture.*/.verify.* scratch directories past retention.
prune_scratch_dirs() {
	local force="$1"
	local retention_days="$2"
	local scratch_dir=""
	local age_days=""
	for scratch_dir in "$BACKUP_ROOT"/.capture.* "$BACKUP_ROOT"/.verify.*; do
		[[ -d "$scratch_dir" && ! -L "$scratch_dir" ]] || continue
		age_days=$(backup_age_days "$scratch_dir")
		[[ "$age_days" -ge "$retention_days" ]] || continue
		if [[ "$force" != true ]]; then
			print_info "[dry-run] Would remove scratch dir (age ${age_days}d): $(basename "$scratch_dir")"
			continue
		fi
		rm -rf "$scratch_dir"
		print_info "Removed scratch dir (age ${age_days}d): $(basename "$scratch_dir")"
	done
	return 0
}

ORPHAN_REF_PREFIX="refs/aidevops/dirty-worktree-backups/"
EMPTY_BLOB_SHA="e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
EMPTY_TREE_SHA="4b825dc642cb6eb9a060e54bf8d69288fbb2cd1b"

# Snapshot layout: HEAD <- index commit <- worktree commit (the ref).
orphan_base_commit() {
	local repo_path="$1"
	local sha="$2"
	local base=""
	base=$("$REAL_GIT" -C "$repo_path" rev-parse --verify -q "${sha}^^" 2>/dev/null) ||
		base=$("$REAL_GIT" -C "$repo_path" rev-parse --verify -q "${sha}^" 2>/dev/null) ||
		base="$EMPTY_TREE_SHA"
	printf '%s\n' "$base"
	return 0
}

# Echo "<sha> <date> <paths>" for an orphan ref; return 1 if it is not orphaned.
orphan_ref_info() {
	local repo_path="$1"
	local ref_name="$2"
	local backup_id="${ref_name#"$ORPHAN_REF_PREFIX"}"
	local sha=""
	local base=""
	local date_str=""
	local count=""
	[[ "$ref_name" == "$ORPHAN_REF_PREFIX"* && -n "$backup_id" ]] || return 1
	[[ "$backup_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
	[[ -f "$BACKUP_ROOT/$backup_id/manifest.tsv" ]] && return 1
	sha=$("$REAL_GIT" -C "$repo_path" rev-parse --verify -q "${ref_name}^{commit}") || return 1
	date_str=$("$REAL_GIT" -C "$repo_path" log -1 --format=%cI "$sha" 2>/dev/null || true)
	base=$(orphan_base_commit "$repo_path" "$sha")
	count=$("$REAL_GIT" -C "$repo_path" diff-tree -r --no-commit-id --name-only "$base" "$sha" 2>/dev/null | wc -l | tr -d ' ')
	printf '%s %s %s\n' "$sha" "${date_str:-unknown}" "${count:-0}"
	return 0
}

# True when the snapshot only adds zero-byte files relative to its base.
orphan_is_empty_untracked_only() {
	local repo_path="$1"
	local sha="$2"
	local base=""
	local line=""
	local found=false
	local old_mode="" new_mode="" old_sha="" new_sha="" status=""
	base=$(orphan_base_commit "$repo_path" "$sha")
	while IFS=$'\t' read -r line _; do
		[[ -n "$line" ]] || continue
		found=true
		read -r old_mode new_mode old_sha new_sha status <<<"$line"
		[[ "$status" == "A" && "$new_sha" == "$EMPTY_BLOB_SHA" ]] || return 1
	done < <("$REAL_GIT" -C "$repo_path" diff-tree -r --no-commit-id --raw "$base" "$sha" 2>/dev/null)
	[[ "$found" == true ]] || return 1
	return 0
}

cmd_orphans() {
	local repo_arg="."
	local dry_run=false
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--repo)
			require_option_value "$arg" "$#" || return 1
			repo_arg="${2:-}"
			shift 2
			;;
		--dry-run)
			dry_run=true
			shift
			;;
		*)
			print_error "Unknown orphans option: $arg"
			return 1
			;;
		esac
	done
	local repo_path=""
	repo_path=$(resolve_repo_path "$repo_arg") || {
		print_error "Invalid repo path"
		return 1
	}
	local ref_name=""
	local info=""
	local sha=""
	local date_str=""
	local count=""
	local found=0
	while IFS= read -r ref_name; do
		[[ -n "$ref_name" ]] || continue
		info=$(orphan_ref_info "$repo_path" "$ref_name") || continue
		read -r sha date_str count <<<"$info"
		found=$((found + 1))
		printf '%s\tsha=%s\tdate=%s\tpaths=%s\n' "$ref_name" "$sha" "$date_str" "$count"
	done < <("$REAL_GIT" -C "$repo_path" for-each-ref --format='%(refname)' "$ORPHAN_REF_PREFIX")
	if [[ "$dry_run" == true ]]; then
		print_info "[dry-run] orphans only lists; nothing is modified"
	fi
	if [[ "$found" -eq 0 ]]; then
		print_info "No orphan dirty-worktree backup refs found."
	fi
	return 0
}

cmd_delete_orphan() {
	local repo_arg=""
	local ref_name=""
	local confirmation=""
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--repo)
			require_option_value "$arg" "$#" || return 1
			repo_arg="${2:-}"
			shift 2
			;;
		--ref)
			require_option_value "$arg" "$#" || return 1
			ref_name="${2:-}"
			shift 2
			;;
		--confirm)
			require_option_value "$arg" "$#" || return 1
			confirmation="${2:-}"
			shift 2
			;;
		*)
			print_error "Unknown delete-orphan option: $arg"
			return 1
			;;
		esac
	done
	local repo_path=""
	repo_path=$(resolve_repo_path "$repo_arg") || {
		print_error "delete-orphan requires a valid --repo"
		return 1
	}
	local info=""
	local sha=""
	info=$(orphan_ref_info "$repo_path" "$ref_name") || {
		print_error "Not an orphan dirty-worktree backup ref (or its backup directory exists): $ref_name"
		return 1
	}
	sha="${info%% *}"
	if [[ "$confirmation" != "DELETE_ORPHAN_DIRTY_BACKUP_REF" ]]; then
		if [[ -n "$confirmation" ]] || ! orphan_is_empty_untracked_only "$repo_path" "$sha"; then
			print_error "delete-orphan requires --confirm DELETE_ORPHAN_DIRTY_BACKUP_REF"
			return 1
		fi
	fi
	"$REAL_GIT" -C "$repo_path" update-ref -d "$ref_name" "$sha" || return 1
	print_info "Removed orphan backup ref: $ref_name"
	return 0
}

cmd_delete() {
	local backup_id=""
	local confirmation=""
	local dry_run=false
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--backup)
			require_option_value "$arg" "$#" || return 1
			backup_id="${2:-}"
			shift 2
			;;
		--confirm)
			require_option_value "$arg" "$#" || return 1
			confirmation="${2:-}"
			shift 2
			;;
		--dry-run)
			dry_run=true
			shift
			;;
		*)
			print_error "Unknown delete option: $arg"
			return 1
			;;
		esac
	done
	[[ "$confirmation" == "DELETE_DIRTY_WORKTREE_BACKUP" ]] || {
		print_error "delete requires --confirm DELETE_DIRTY_WORKTREE_BACKUP"
		return 1
	}
	local backup_dir=""
	local state=""
	backup_dir=$(resolve_backup_dir "$backup_id") || {
		print_error "Unknown or invalid backup ID"
		return 1
	}
	if [[ -f "$backup_dir/.keep" ]]; then
		print_error "Refusing to delete backup with .keep marker: $backup_id"
		return 1
	fi
	state=$(manifest_value "$backup_dir/manifest.tsv" state)
	case "$state" in
	acknowledged | restored) ;;
	*)
		print_error "Refusing to delete backup in state '${state}' (must be acknowledged or restored): $backup_id"
		return 1
		;;
	esac
	if [[ "$dry_run" == true ]]; then
		remove_backup_dir "$backup_dir" false "explicit delete" || return 1
		return 0
	fi
	remove_backup_dir "$backup_dir" true "explicit delete" || return 1
	[[ ! -d "$backup_dir" ]] || return 1
	return 0
}

main() {
	local command_name="${1:-help}"
	[[ $# -eq 0 ]] || shift
	case "$command_name" in
	backup)
		cmd_backup "$@"
		return $?
		;;
	verify)
		cmd_verify "$@"
		return $?
		;;
	matches)
		cmd_matches "$@"
		return $?
		;;
	clean)
		cmd_clean "$@"
		return $?
		;;
	recover-clean)
		cmd_recover_clean "$@"
		return $?
		;;
	restore)
		cmd_restore "$@"
		return $?
		;;
	acknowledge)
		cmd_acknowledge "$@"
		return $?
		;;
	list)
		cmd_list "$@"
		return $?
		;;
	prune)
		cmd_prune "$@"
		return $?
		;;
	delete)
		cmd_delete "$@"
		return $?
		;;
	orphans)
		cmd_orphans "$@"
		return $?
		;;
	delete-orphan)
		cmd_delete_orphan "$@"
		return $?
		;;
	help | --help | -h)
		usage
		return 0
		;;
	*)
		print_error "Unknown command: $command_name"
		usage
		return 1
		;;
	esac
}

main "$@"
