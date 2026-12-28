#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../dirty-worktree-backup-helper.sh"
# shellcheck source=.agents/scripts/portable-stat.sh
source "${SCRIPT_DIR}/../portable-stat.sh"

print_result() {
	local name="$1"
	local rc="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$detail"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

teardown() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

setup_repo() {
	local repo_dir="$1"
	mkdir -p "$repo_dir"
	"$TEST_NATIVE_GIT" -C "$repo_dir" init -q -b main || return 1
	"$TEST_NATIVE_GIT" -C "$repo_dir" config user.email test@example.invalid || return 1
	"$TEST_NATIVE_GIT" -C "$repo_dir" config user.name Test || return 1
	"$TEST_NATIVE_GIT" -C "$repo_dir" config commit.gpgsign false || return 1
	printf 'base\n' >"$repo_dir/README.md"
	"$TEST_NATIVE_GIT" -C "$repo_dir" add README.md || return 1
	"$TEST_NATIVE_GIT" -C "$repo_dir" commit -q -m init || return 1
	return 0
}

test_round_trip_preserves_exact_state() {
	local repo_dir="${TEST_ROOT}/round-trip-repo"
	local backup_root="${TEST_ROOT}/round-trip-backups"
	local output=""
	local backup_dir=""
	local backup_id=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'staged\n' >"$repo_dir/staged.txt"
	"$TEST_NATIVE_GIT" -C "$repo_dir" add staged.txt || return 1
	printf 'unstaged\n' >>"$repo_dir/staged.txt"
	# GH#35149: the original untracked inventory overlaps a HEAD-tracked path.
	"$TEST_NATIVE_GIT" -C "$repo_dir" rm -q README.md || return 1
	printf 'recreated untracked\n' >"$repo_dir/README.md"
	mkdir -p "$repo_dir/todo/tasks"
	printf 'brief\n' >"$repo_dir/todo/tasks/t1-brief.md"
	ln -s ../../README.md "$repo_dir/todo/tasks/readme-link"

	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --reason $'roundtrip\twith\nmetadata' \
		--task t1 --operation-id round-trip --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	[[ -n "$backup_id" && -d "$backup_dir" ]] || return 1
	[[ -s "$backup_dir/tracked.patch" ]] || rc=1
	[[ -f "$backup_dir/untracked/todo/tasks/t1-brief.md" ]] || rc=1
	[[ -L "$backup_dir/untracked/todo/tasks/readme-link" ]] || rc=1
	[[ -f "$backup_dir/manifest.tsv" ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	local repeated_output=""
	repeated_output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id round-trip --machine 2>/dev/null) || rc=1
	[[ "$repeated_output" == "$output" ]] || rc=1
	if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup ../escape >/dev/null 2>&1; then
		rc=1
	fi

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$backup_id" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ -z "$("$TEST_NATIVE_GIT" -C "$repo_dir" status --porcelain=v1)" ]] || rc=1
	[[ ! -e "$repo_dir/todo/tasks/t1-brief.md" ]] || rc=1
	[[ "$(<"$repo_dir/README.md")" == "base" ]] || rc=1
	[[ "$(<"$backup_dir/untracked/README.md")" == "recreated untracked" ]] || rc=1

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" \
		--confirm RESTORE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	[[ -L "$repo_dir/todo/tasks/readme-link" ]] || rc=1
	[[ "$("$TEST_NATIVE_GIT" -C "$repo_dir" show :staged.txt)" == "staged" ]] || rc=1
	[[ "$("$TEST_NATIVE_GIT" -C "$repo_dir" diff --cached --name-only --diff-filter=D)" == "README.md" ]] || rc=1
	[[ "$(<"$repo_dir/README.md")" == "recreated untracked" ]] || rc=1
	[[ "$("$TEST_NATIVE_GIT" -C "$repo_dir" ls-files --others --exclude-standard -- README.md)" == "README.md" ]] || rc=1

	print_result "backup-clean-restore round trip preserves HEAD, index, tracked, untracked, and symlink state" "$rc" "backup_id=$backup_id"
	return 0
}

test_clean_refuses_changed_state() {
	local repo_dir="${TEST_ROOT}/changed-repo"
	local backup_root="${TEST_ROOT}/changed-backups"
	local output=""
	local backup_id=""
	local backup_dir=""
	local verification_output=""
	local limit_output=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'first\n' >>"$repo_dir/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id changed --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	printf 'second\n' >>"$repo_dir/README.md"
	if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$backup_id" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1; then
		rc=1
	fi
	grep -q '^second$' "$repo_dir/README.md" || rc=1
	[[ -d "$backup_dir" ]] || rc=1
	print_result "clean refuses state changed after preservation" "$rc"
	return 0
}

test_ignored_descendants_and_clean_rollback() {
	local repo_dir="${TEST_ROOT}/ignored-repo"
	local backup_root="${TEST_ROOT}/ignored-backups"
	local failure_hook="${TEST_ROOT}/fail-clean.sh"
	local output=""
	local backup_id=""
	local backup_dir=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	"$TEST_NATIVE_GIT" -C "$repo_dir" rm -q README.md || return 1
	printf 'rollback overlap\n' >"$repo_dir/README.md"
	mkdir -p "$repo_dir/local-state/runtime/nested"
	printf 'runtime/\n' >"$repo_dir/local-state/.gitignore"
	printf 'metadata\n' >"$repo_dir/local-state/metadata.txt"
	printf '\001ignored\000payload\377' >"$repo_dir/local-state/runtime/nested/payload.bin"
	chmod 640 "$repo_dir/local-state/runtime/nested/payload.bin"
	ln -s payload.bin "$repo_dir/local-state/runtime/nested/payload-link"
	printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"$failure_hook"
	chmod +x "$failure_hook"

	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id ignored --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	[[ -f "$backup_dir/untracked/local-state/runtime/nested/payload.bin" ]] || rc=1
	[[ -L "$backup_dir/untracked/local-state/runtime/nested/payload-link" ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	chmod 600 "$backup_dir/untracked/local-state/runtime/nested/payload.bin"
	if verification_output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup "$backup_id" 2>&1); then
		rc=1
	fi
	[[ "$verification_output" != *"payload.bin"* ]] || rc=1
	chmod 640 "$backup_dir/untracked/local-state/runtime/nested/payload.bin"
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	if limit_output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES=2 \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id bounded --machine 2>&1); then
		rc=1
	fi
	[[ "$limit_output" != *"payload.bin"* ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1

	if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		AIDEVOPS_DIRTY_BACKUP_AFTER_REMOVE_HOOK="$failure_hook" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$backup_id" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1; then
		rc=1
	fi
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	[[ "$(awk -F '\t' '$1 == "clean_state" { print $2 }' "$backup_dir/manifest.tsv")" == "rolled_back" ]] || rc=1
	[[ "$(_file_perms "$repo_dir/local-state/runtime/nested/payload.bin")" == "640" ]] || rc=1

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$backup_id" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ -z "$("$TEST_NATIVE_GIT" -C "$repo_dir" status --porcelain=v1)" ]] || rc=1
	[[ ! -e "$repo_dir/local-state/.gitignore" ]] || rc=1
	[[ ! -e "$repo_dir/local-state/runtime/nested/payload.bin" ]] || rc=1

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" \
		--confirm RESTORE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" >/dev/null || rc=1
	[[ "$("$TEST_NATIVE_GIT" -C "$repo_dir" check-ignore local-state/runtime/nested/payload.bin)" == "local-state/runtime/nested/payload.bin" ]] || rc=1
	[[ "$(readlink "$repo_dir/local-state/runtime/nested/payload-link")" == "payload.bin" ]] || rc=1

	print_result "ignored descendants are integrity-protected and failed clean rolls back before safe retry" "$rc" "backup_id=$backup_id"
	return 0
}

test_prune_requires_terminal_state() {
	local repo_dir="${TEST_ROOT}/prune-repo"
	local backup_root="${TEST_ROOT}/prune-backups"
	local output=""
	local backup_id=""
	local backup_dir=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'open backup\n' >>"$repo_dir/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id prune --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" prune --force --retention-days 0 >/dev/null || rc=1
	[[ -d "$backup_dir" ]] || rc=1
	AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" acknowledge \
		--backup "$backup_id" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" prune --force --retention-days 0 >/dev/null || rc=1
	[[ ! -d "$backup_dir" ]] || rc=1
	print_result "prune retains open evidence and removes only acknowledged backups" "$rc"
	return 0
}

test_prune_dry_run_overrides_force() {
	local repo_dir="${TEST_ROOT}/dry-run-repo"
	local backup_root="${TEST_ROOT}/dry-run-backups"
	local output=""
	local backup_id=""
	local backup_dir=""
	local backup_ref=""
	local manifest_before=""
	local list_before=""
	local prune_output=""
	local flags=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'dry-run backup\n' >>"$repo_dir/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id dry-run --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" acknowledge \
		--backup "$backup_id" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	backup_ref=$(awk -F '\t' '$1 == "backup_ref" { print $2 }' "$backup_dir/manifest.tsv")
	[[ -n "$backup_ref" ]] || rc=1
	manifest_before=$(cat "$backup_dir/manifest.tsv")
	list_before=$(AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" list 2>&1)

	for flags in "--dry-run --force" "--force --dry-run"; do
		# shellcheck disable=SC2086 # intentional word splitting of flag pairs
		prune_output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
			bash "$HELPER" prune $flags --retention-days 0 2>&1) || rc=1
		[[ "$prune_output" == *"Would remove"* ]] || rc=1
		[[ "$prune_output" != *"Removed backup"* ]] || rc=1
		[[ -d "$backup_dir" ]] || rc=1
		[[ "$(cat "$backup_dir/manifest.tsv")" == "$manifest_before" ]] || rc=1
		"$TEST_NATIVE_GIT" -C "$repo_dir" rev-parse --verify --quiet "$backup_ref" >/dev/null || rc=1
		[[ "$(AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" list 2>&1)" == "$list_before" ]] || rc=1
	done
	print_result "prune --dry-run never mutates, regardless of --force order" "$rc" "backup_id=$backup_id"
	return 0
}

test_delete_targets_single_backup() {
	local repo_dir="${TEST_ROOT}/delete-repo"
	local backup_root="${TEST_ROOT}/delete-backups"
	local output=""
	local id_a="" dir_a="" id_b="" dir_b="" ref_a="" ref_b=""
	local out=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'first\n' >>"$repo_dir/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id del-a --machine 2>/dev/null) || return 1
	IFS='|' read -r id_a dir_a <<<"$output"
	printf 'second\n' >>"$repo_dir/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id del-b --machine 2>/dev/null) || return 1
	IFS='|' read -r id_b dir_b <<<"$output"
	[[ "$id_a" != "$id_b" ]] || rc=1
	ref_a=$(awk -F '\t' '$1 == "backup_ref" { print $2 }' "$dir_a/manifest.tsv")
	ref_b=$(awk -F '\t' '$1 == "backup_ref" { print $2 }' "$dir_b/manifest.tsv")

	# Open backup is refused.
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$id_a" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 && rc=1
	[[ -d "$dir_a" ]] || rc=1

	for id in "$id_a" "$id_b"; do
		AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" acknowledge \
			--backup "$id" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	done

	# Missing confirmation is refused.
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$id_a" >/dev/null 2>&1 && rc=1

	# Dry-run does not mutate.
	out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --dry-run --backup "$id_a" --confirm DELETE_DIRTY_WORKTREE_BACKUP 2>&1) || rc=1
	[[ "$out" == *"Would remove"* ]] || rc=1
	[[ -d "$dir_a" ]] || rc=1

	# .keep marker is refused.
	: >"$dir_a/.keep"
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$id_a" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 && rc=1
	[[ -d "$dir_a" ]] || rc=1
	rm -f "$dir_a/.keep"

	# Real delete removes only the target.
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$id_a" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ ! -d "$dir_a" ]] || rc=1
	"$TEST_NATIVE_GIT" -C "$repo_dir" rev-parse --verify --quiet "$ref_a" >/dev/null && rc=1
	[[ -d "$dir_b" ]] || rc=1
	"$TEST_NATIVE_GIT" -C "$repo_dir" rev-parse --verify --quiet "$ref_b" >/dev/null || rc=1

	# Path traversal is rejected.
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "../$id_b" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 && rc=1
	[[ -d "$dir_b" ]] || rc=1
	print_result "delete removes exactly one acknowledged backup and refuses open/kept/untargeted" "$rc"
	return 0
}

# GH#40957: a repository moved to a new location with a symlink left at the
# recorded path must stay verifiable, restorable and deletable.
test_moved_repo_behind_symlink() {
	local old_dir="${TEST_ROOT}/moved-old/repo"
	local new_dir="${TEST_ROOT}/moved-new/repo"
	local backup_root="${TEST_ROOT}/moved-backups"
	local output=""
	local backup_id=""
	local backup_dir=""
	local backup_ref=""
	local rc=0

	setup_repo "$old_dir" || return 1
	printf 'moved change\n' >>"$old_dir/README.md"
	printf 'moved untracked\n' >"$old_dir/notes.txt"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$old_dir" --operation-id moved --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id backup_dir <<<"$output"
	backup_ref=$(awk -F '\t' '$1 == "backup_ref" { print $2 }' "$backup_dir/manifest.tsv")
	mkdir -p "${TEST_ROOT}/moved-new"
	mv "$old_dir" "$new_dir" || return 1
	ln -s "$new_dir" "$old_dir" || return 1

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$new_dir" --backup "$backup_id" >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$old_dir" --backup "$backup_id" >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$new_dir" --backup "$backup_id" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ ! -e "$new_dir/notes.txt" ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$new_dir" --backup "$backup_id" \
		--confirm RESTORE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ "$(<"$new_dir/notes.txt")" == "moved untracked" ]] || rc=1

	# A different repository is still refused, with the reason on stderr.
	local other_dir="${TEST_ROOT}/moved-other"
	local refusal=""
	setup_repo "$other_dir" || return 1
	if refusal=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$other_dir" --backup "$backup_id" 2>&1); then
		rc=1
	fi
	[[ "$refusal" == *"failed verification"*"repo_path"* ]] || rc=1

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$backup_id" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	[[ ! -d "$backup_dir" ]] || rc=1
	"$TEST_NATIVE_GIT" -C "$new_dir" rev-parse --verify --quiet "$backup_ref" >/dev/null && rc=1
	print_result "backup of a repo moved behind a symlink verifies, restores and deletes" "$rc" "backup_id=$backup_id"
	return 0
}

# GH#40957: an unverifiable backup is reported and skipped; prune still
# removes the remaining eligible backups and exits non-zero.
test_prune_continues_past_unverifiable_backup() {
	local repo_a="${TEST_ROOT}/aaa-prune-repo"
	local repo_b="${TEST_ROOT}/zzz-prune-repo"
	local backup_root="${TEST_ROOT}/prune-continue-backups"
	local output=""
	local id_a="" dir_a="" id_b="" dir_b="" ref_a=""
	local prune_output=""
	local rc=0

	setup_repo "$repo_a" || return 1
	setup_repo "$repo_b" || return 1
	printf 'a\n' >>"$repo_a/README.md"
	printf 'b\n' >>"$repo_b/README.md"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_a" --operation-id prune-a --machine 2>/dev/null) || return 1
	IFS='|' read -r id_a dir_a <<<"$output"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_b" --operation-id prune-b --machine 2>/dev/null) || return 1
	IFS='|' read -r id_b dir_b <<<"$output"
	for id in "$id_a" "$id_b"; do
		AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" acknowledge \
			--backup "$id" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	done
	ref_a=$(awk -F '\t' '$1 == "backup_ref" { print $2 }' "$dir_a/manifest.tsv")
	"$TEST_NATIVE_GIT" -C "$repo_a" update-ref -d "$ref_a" || return 1

	if prune_output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" prune --force --retention-days 0 2>&1); then
		rc=1
	fi
	[[ "$prune_output" == *"$id_a"*"failed verification"* ]] || rc=1
	[[ -d "$dir_a" ]] || rc=1
	[[ ! -d "$dir_b" ]] || rc=1
	print_result "prune reports an unverifiable backup and still prunes the rest" "$rc" "ids=$id_a,$id_b"
	return 0
}

file_inode() {
	local file_path="$1"
	python3 -c 'import os, sys; print(os.lstat(sys.argv[1]).st_ino)' "$file_path"
	return $?
}

# GH#40967: consecutive backups share inodes for unchanged untracked files;
# restore copies out, and deleting the older backup keeps the newer one whole.
test_unchanged_payload_shares_inodes() {
	local repo_dir="${TEST_ROOT}/dedup-repo"
	local backup_root="${TEST_ROOT}/dedup-backups"
	local output=""
	local id_a="" dir_a="" id_b="" dir_b=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	mkdir -p "$repo_dir/work"
	printf '\001stable\000payload\377' >"$repo_dir/work/stable.bin"
	printf 'first\n' >"$repo_dir/work/changing.txt"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id dedup-a --machine 2>/dev/null) || return 1
	IFS='|' read -r id_a dir_a <<<"$output"
	printf 'second\n' >"$repo_dir/work/changing.txt"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id dedup-b --machine 2>/dev/null) || return 1
	IFS='|' read -r id_b dir_b <<<"$output"
	[[ -n "$id_a" && -n "$id_b" && "$id_a" != "$id_b" ]] || return 1

	[[ "$(file_inode "$dir_a/untracked/work/stable.bin")" == "$(file_inode "$dir_b/untracked/work/stable.bin")" ]] || rc=1
	[[ "$(file_inode "$dir_a/untracked/work/changing.txt")" != "$(file_inode "$dir_b/untracked/work/changing.txt")" ]] || rc=1
	for id in "$id_a" "$id_b"; do
		AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
			bash "$HELPER" verify --repo "$repo_dir" --backup "$id" >/dev/null 2>&1 || rc=1
	done

	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$id_b" \
		--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 || rc=1
	[[ ! -e "$repo_dir/work/stable.bin" ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$id_b" \
		--confirm RESTORE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 || rc=1
	cmp -s "$repo_dir/work/stable.bin" "$dir_b/untracked/work/stable.bin" || rc=1
	[[ "$(file_inode "$repo_dir/work/stable.bin")" != "$(file_inode "$dir_b/untracked/work/stable.bin")" ]] || rc=1

	AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" bash "$HELPER" acknowledge \
		--backup "$id_a" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP >/dev/null || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" delete --backup "$id_a" --confirm DELETE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 || rc=1
	[[ ! -d "$dir_a" ]] || rc=1
	AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" verify --repo "$repo_dir" --backup "$id_b" >/dev/null 2>&1 || rc=1
	cmp -s "$repo_dir/work/stable.bin" "$dir_b/untracked/work/stable.bin" || rc=1

	print_result "unchanged untracked files share inodes across backups and survive deleting the older one" "$rc" "ids=$id_a,$id_b"
	return 0
}

# GH#43396: unknown flags, missing option values, and failed preconditions must
# emit clear stderr diagnostics instead of exiting 1 silently.
test_stderr_diagnostics_on_invalid_args_and_preconditions() {
	local repo_dir="${TEST_ROOT}/diag-repo"
	local backup_root="${TEST_ROOT}/diag-backups"
	local output="" backup_id="" err_out=""
	local rc=0

	setup_repo "$repo_dir" || return 1
	printf 'tracked edit\n' >>"$repo_dir/README.md"
	printf 'untracked payload\n' >"$repo_dir/stray.txt"
	output=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" backup --repo "$repo_dir" --operation-id diag --machine 2>/dev/null) || return 1
	IFS='|' read -r backup_id _ <<<"$output"

	# 1. Unknown flag (--backup-id) emits stderr error (keeps --backup canonical).
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup-id "$backup_id" --confirm RESTORE_DIRTY_WORKTREE_BACKUP 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"Unknown option: --backup-id"* ]] || rc=1

	# 2. Missing option value does not crash silently on shift 2.
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"Option --backup requires a value"* ]] || rc=1

	# 3. Missing confirmation token on restore, clean, recover-clean, acknowledge.
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"RESTORE_DIRTY_WORKTREE_BACKUP"* ]] || rc=1

	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" clean --repo "$repo_dir" --backup "$backup_id" 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP"* ]] || rc=1

	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" recover-clean --repo "$repo_dir" --backup "$backup_id" 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"RECOVER_DIRTY_WORKTREE_CLEAN"* ]] || rc=1

	if err_out=$(AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" acknowledge --repo "$repo_dir" --backup "$backup_id" --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"acknowledge does not accept --repo"* ]] || rc=1

	# 4. Restore precondition failures explain tracked dirty, unexpected untracked, and branch mismatch.
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" --confirm RESTORE_DIRTY_WORKTREE_BACKUP 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"tracked or staged modifications exist"* ]] || rc=1

	"$TEST_NATIVE_GIT" -C "$repo_dir" checkout -- README.md || return 1
	printf 'extra\n' >"$repo_dir/extra-untracked.txt"
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" --confirm RESTORE_DIRTY_WORKTREE_BACKUP 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"unexpected untracked file(s) not in backup: extra-untracked.txt"* ]] || rc=1

	rm -f "$repo_dir/extra-untracked.txt"
	"$TEST_NATIVE_GIT" -C "$repo_dir" checkout -q -b other-branch || return 1
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" restore --repo "$repo_dir" --backup "$backup_id" --confirm RESTORE_DIRTY_WORKTREE_BACKUP 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"current branch 'other-branch' does not match backup branch 'main'"* ]] || rc=1

	# 5. Matches mismatch and prune invalid args emit stderr errors.
	"$TEST_NATIVE_GIT" -C "$repo_dir" checkout -q main || return 1
	if err_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" matches --repo "$repo_dir" --backup "$backup_id" 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"does not match backup"* ]] || rc=1

	if err_out=$(AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" prune --bogus-flag 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"Unknown prune option: --bogus-flag"* ]] || rc=1

	if err_out=$(AIDEVOPS_DIRTY_BACKUP_ROOT="$backup_root" \
		bash "$HELPER" prune --retention-days abc 2>&1 >/dev/null); then
		rc=1
	fi
	[[ "$err_out" == *"Invalid --retention-days value"* ]] || rc=1

	print_result "GH#43396 invalid args and failed preconditions emit clear stderr diagnostics" "$rc" "last_err=$err_out"
	return 0
}

test_nested_backup() {
	local repo="$TEST_ROOT/nested-outer"
	local child="$repo/local/[new repo]"
	local saved="$TEST_ROOT/saved.bin"
	local output="" id="" dir=""
	local -x AIDEVOPS_DIRTY_BACKUP_ROOT="$TEST_ROOT/nested-backups"
	local -x AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT"
	setup_repo "$repo" || return 1
	"$TEST_NATIVE_GIT" -C "$repo" switch -q --detach HEAD || return 1
	setup_repo "$repo/committed" || return 1
	"$TEST_NATIVE_GIT" init -q "$child" || return 1
	printf 'ignored.bin\n' >"$child/.gitignore"
	printf '\001ignored\000payload\377' >"$saved"
	cp "$saved" "$child/ignored.bin" || return 1
	chmod 640 "$child/ignored.bin" || return 1
	ln -s "$saved" "$child/link" || return 1
	printf 'ordinary\n' >"$repo/local/sibling"
	printf 'dirty\n' >>"$repo/README.md"
	if AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES=2 bash "$HELPER" backup --repo "$repo" --machine 2>/dev/null; then
		return 1
	fi
	output=$(GIT_DIR="$repo/committed/.git" GIT_INDEX_FILE="$repo/committed/.git/index" \
		bash "$HELPER" backup --repo "$repo" --machine) || return 1
	IFS='|' read -r id dir <<<"$output"
	[[ -s "$dir/nested.tar" && -s "$dir/nested-roots.nul" ]] || return 1
	bash "$HELPER" verify --repo "$repo" --backup "$id" || return 1
	GIT_DIR="$repo/committed/.git" GIT_INDEX_FILE="$repo/committed/.git/index" \
		python3 "${HELPER%/*}/dirty_worktree_nested.py" preflight "$TEST_NATIVE_GIT" "$repo" "$dir" || return 1
	printf 'PASS GH#43778 backup and preflight use the explicit repository despite foreign Git selectors\n'
	bash "$HELPER" matches --repo "$repo" --backup "$id" || return 1
	python3 - "$dir/nested.tar" "$saved" <<'PY' || return 1
import pathlib
import sys
import tarfile

with tarfile.open(sys.argv[1]) as saved:
    prefix = "local/[new repo]/"
    assert saved.getmember(prefix + ".git/HEAD").isfile()
    assert saved.getmember("committed/.git/HEAD").isfile()
    assert saved.getmember(prefix + "link").issym()
    assert saved.getmember(prefix + "ignored.bin").mode == 0o640
    assert saved.extractfile(prefix + "ignored.bin").read() == pathlib.Path(sys.argv[2]).read_bytes()
PY
	printf 'drift' >>"$child/ignored.bin"
	if bash "$HELPER" clean --repo "$repo" --backup "$id" --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP 2>/dev/null; then
		return 1
	fi
	[[ -f "$repo/local/sibling" ]] || return 1
	cp "$saved" "$child/ignored.bin" || return 1
	chmod 640 "$child/ignored.bin" || return 1
	# Interruption between sibling removal and tracked reset, on detached HEAD.
	printf 'clean_state\tin_progress\n' >>"$dir/manifest.tsv"
	rm "$repo/local/sibling" || return 1
	"$TEST_NATIVE_GIT" -C "$repo" switch -qc alternate || return 1
	if bash "$HELPER" recover-clean --repo "$repo" --backup "$id" --confirm RECOVER_DIRTY_WORKTREE_CLEAN 2>/dev/null; then
		return 1
	fi
	[[ ! -e "$repo/local/sibling" ]] || return 1
	"$TEST_NATIVE_GIT" -C "$repo" switch -q --detach HEAD || return 1
	bash "$HELPER" recover-clean --repo "$repo" --backup "$id" --confirm RECOVER_DIRTY_WORKTREE_CLEAN || return 1
	grep -qx 'ordinary' "$repo/local/sibling" && grep -qx 'dirty' "$repo/README.md" || return 1
	printf 'PASS GH#43778 detached partial clean recovers captured edits and refuses a branch change\n'
	bash "$HELPER" clean --repo "$repo" --backup "$id" --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP || return 1
	[[ ! -e "$repo/local/sibling" && -d "$child/.git" && -d "$repo/committed/.git" ]] || return 1
	# Simulate interruption after reset but before recording completion.
	awk -F '\t' 'BEGIN { OFS="\t" } $1 == "clean_state" { $2="in_progress" } { print }' \
		"$dir/manifest.tsv" >"$dir/interrupted" || return 1
	mv "$dir/interrupted" "$dir/manifest.tsv" || return 1
	printf 'new sibling\n' >"$repo/local/sibling"
	if bash "$HELPER" clean --repo "$repo" --backup "$id" --confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP 2>/dev/null; then
		return 1
	fi
	grep -qx 'new sibling' "$repo/local/sibling" || return 1
	rm "$repo/local/sibling" || return 1
	cp "$repo/README.md" "$TEST_ROOT/clean-readme" || return 1
	printf 'new tracked edit\n' >>"$repo/README.md"
	if bash "$HELPER" recover-clean --repo "$repo" --backup "$id" --confirm RECOVER_DIRTY_WORKTREE_CLEAN 2>/dev/null; then
		return 1
	fi
	grep -qx 'new tracked edit' "$repo/README.md" || return 1
	cp "$TEST_ROOT/clean-readme" "$repo/README.md" || return 1
	bash "$HELPER" recover-clean --repo "$repo" --backup "$id" --confirm RECOVER_DIRTY_WORKTREE_CLEAN || return 1
	printf 'PASS GH#43778 interrupted nested clean protects newer sibling and tracked edits before safe recovery\n'
	bash "$HELPER" matches --repo "$repo" --backup "$id" || return 1
	cmp -s "$saved" "$child/ignored.bin" || return 1
	printf 'changed' >>"$dir/nested.tar"
	if bash "$HELPER" verify --repo "$repo" --backup "$id" 2>/dev/null; then
		return 1
	fi
	return 0
}

main() {
	TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dirty-backup-test.XXXXXX") || exit 1
	trap teardown EXIT

	test_nested_backup
	print_result "GH#43778 nested repositories are bounded, verified and never unlinked" "$?" ""
	test_round_trip_preserves_exact_state
	test_clean_refuses_changed_state
	test_ignored_descendants_and_clean_rollback
	test_prune_requires_terminal_state
	test_prune_dry_run_overrides_force
	test_delete_targets_single_backup
	test_moved_repo_behind_symlink
	test_prune_continues_past_unverifiable_backup
	test_unchanged_payload_shares_inodes
	test_stderr_diagnostics_on_invalid_args_and_preconditions

	printf '\nTests run: %s, failed: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
